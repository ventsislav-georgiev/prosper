import CLua
import Foundation

/// A sandboxed, budgeted embedding of the Lua 5.4 interpreter.
///
/// One `LuaRuntime` owns one `lua_State`. It is **not** thread-safe — confine it
/// to a single thread/actor (extensions run on a dedicated extension queue). See
/// docs/ADR-002-extensibility.md.
///
/// Safety model:
/// - **Sandbox** (#1125): only the base, `coroutine`, `table`, `string`, `math`
///   and `utf8` libraries are opened, so `io`, `os`, `package` and `debug` never
///   exist in the state (not even in the registry's `_LOADED`). From base,
///   `dofile` and `loadfile` are removed, and `load` too unless `allowLoad`;
///   `string.dump` is removed; `debug` is a table holding `traceback` only.
///   A script cannot touch the filesystem, spawn processes, load native modules,
///   reach the registry or clear its budget hook. Capabilities are granted back
///   explicitly through host functions (task #22).
/// - **Budget** (#1126): an instruction-count debug hook aborts any host call
///   (`run`, `callGlobal`) that runs longer than its budget, so a runaway loop
///   cannot wedge the host. One count per call covers every coroutine of the
///   state; once spent it stays spent until the call returns, so a script's
///   `pcall` cannot keep going. A call a host function makes back into the
///   same runtime runs on the budget of the call it is part of (#1154); `__gc` metamethods are refused and
///   `collectgarbage` only reports (`count`, `isrunning`), so no finalizer runs.
///   Work a library function does inside one instruction (patterns, `string.rep`, `%q`, the table functions,
///   long-string comparisons, large allocations) is charged against the same call's budget (#1145, clua_shim.h).
/// - **Memory** (#1127): a counting allocator in the shim caps what one runtime's
///   Lua holds (`memoryLimit`). The cap is enforced only inside protected calls
///   (compiling a chunk, `run`, `callGlobal`): a growth past it fails that call
///   with "not enough memory" and the runtime stays usable. State setup, the
///   host's own pushes and host functions are counted but never refused (no
///   protected call would catch a refusal there); a host function that leaves the
///   runtime over its cap fails once it has returned. The host reads and writes
///   globals raw, so no script metamethod runs outside a call.
/// - **Stack** (#3544): Lua looks at the stack of the thread it runs on, whichever that is, at each call that takes some
///   of it, and ends a script that nests too deep with "C stack overflow" while more than a quarter is still free. So a
///   queue's thread (512 KB) is as safe as the main one; a script nests less deep there. The JSON helpers look too.
/// - **Stop and clock** (#3523), both off unless the host asks: a `LuaStop` given at `init` ends a call from any
///   thread, and `limit` ends an outermost call after that much real time, host functions included. Either ends the
///   call as a spent budget does, with an error of its own.
public final class LuaRuntime {

    /// Errors thrown by load/run/call.
    public enum LuaError: Error, Equatable {
        case stateCreationFailed
        case compile(String)
        case runtime(String)
        case notAFunction(String)
        /// The host's `LuaStop` ended the call, or refused it before it began (#3523).
        case stopped
        /// The call ran longer than its `limit` (#3523).
        case timeLimit
    }

    /// The default per-call instruction budget (~tens of ms of pure Lua).
    public static let defaultInstructionBudget: Int32 = 10_000_000

    /// The default per-runtime memory cap. 256 MiB: room for the largest value one host call hands a script
    /// (host.shell.run's 64 MiB) plus a full-size transform of it; ~12x the highest built-in suite peak (20 MiB).
    public static let defaultMemoryLimit = 256 << 20

    /// `lua_State *`. Recreated on `reset()`.
    private var L: OpaquePointer!
    /// #1151: the Lua thread whose host call is running (a coroutine's own thread when a coroutine made the call),
    /// nil outside host calls. Set and put back per host call by the trampoline, and put back by `pcall` whatever
    /// unwound; read and written only on the runtime's own lane, like `L`.
    private var caller: OpaquePointer?
    /// The thread the stack helpers act on: the caller's, else the main thread.
    private var thread: OpaquePointer? { caller ?? L }
    /// #1201: host state that lives for ONE entry into the VM (one outermost `run`/`callGlobal`, nested calls
    /// included) and is nil outside one: cleared when that call returns or throws, and by `reset()`. Per runtime,
    /// never shared; read and written only on the runtime's own lane, like `L`.
    /// One slot, one owner: the extension host's secret-path matcher. A second user would overwrite it on every
    /// call and be overwritten by it; key the slot by type before adding one.
    public var entryLocal: AnyObject?
    /// #3523: kept for as long as the state, which reads its flag through a borrowed pointer.
    private let stop: LuaStop?
    private let maxInstructions: Int32
    private let memoryLimit: Int
    /// When true, `load` survives the sandbox, text chunks only (a binary chunk is
    /// refused: Lua byte code is not verified), so a privileged
    /// runtime can compile source it fetched itself — the hammerspoon-compat shim
    /// loads the user's `~/.hammerspoon/init.lua` this way. Still no `io`/`os`/
    /// `require`/`loadfile`, so the only source it can reach is what the host hands it.
    private let allowLoad: Bool

    /// Boxed host closures, retained for the life of the runtime so the C
    /// trampoline's light-userdata upvalue stays valid.
    private final class FnBox {
        let fn: (LuaRuntime) -> Int32
        init(_ fn: @escaping (LuaRuntime) -> Int32) { self.fn = fn }
    }
    private var boxes: [FnBox] = []
    /// Replayed on every `reset()` so a hot-reloaded state keeps its host API.
    private var registrations: [(name: String, fn: (LuaRuntime) -> Int32)] = []

    public init(maxInstructions: Int32 = LuaRuntime.defaultInstructionBudget,
                allowLoad: Bool = false,
                memoryLimit: Int = LuaRuntime.defaultMemoryLimit,
                stop: LuaStop? = nil) throws {
        self.stop = stop
        self.maxInstructions = maxInstructions
        self.allowLoad = allowLoad
        self.memoryLimit = memoryLimit
        try open()
    }

    deinit {
        if let L { clua_close(L) }
    }

    /// Bytes this runtime's Lua holds now, as the allocator counts them. Read it on the runtime's own thread.
    var memoryInUse: Int { clua_mem_of(L).pointee.used }
    /// The highest `memoryInUse` so far. Same thread rule.
    var memoryPeak: Int { clua_mem_of(L).pointee.peak }
    /// The main thread's stack height in its current frame. Same thread rule.
    var mainStackHeight: Int32 { lua_gettop(L) }

    /// Sets this runtime's clock forward (#3523), for rows that must not wait for a real limit. Same thread rule.
    func advanceClock(seconds: UInt32) { clua_mem_of(L).pointee.skew &+= UInt64(seconds) * 1_000_000_000 }

    // MARK: - State lifecycle

    private func open() throws {
        guard let state = clua_newstate(max(0, memoryLimit)) else { throw LuaError.stateCreationFailed }
        L = state
        applySandbox()
        replayRegistrations()
    }

    /// Tear down and rebuild the state (hot reload). Host registrations are
    /// reapplied; the caller is responsible for re-loading script source.
    public func reset() throws {
        if let L { clua_close(L) }
        L = nil
        entryLocal = nil
        boxes.removeAll(keepingCapacity: true)
        try open()
    }

    /// Open only what the sandbox grants (#1125): never `luaL_openlibs`, whose
    /// `io`/`os`/`package`/`debug` stay reachable through the registry even after
    /// their globals are cleared. Capabilities come back only via explicitly
    /// registered host functions.
    private func applySandbox() {
        let libraries: [(String, lua_CFunction)] = [
            ("_G", luaopen_base), ("coroutine", luaopen_coroutine), ("table", luaopen_table),
            ("string", luaopen_string), ("math", luaopen_math), ("utf8", luaopen_utf8),
        ]
        for (name, openLibrary) in libraries {
            luaL_requiref(L, name, openLibrary, 1)
            clua_pop(L, 1)
        }
        // `debug` holds traceback only, for xpcall(f, debug.traceback); luaopen_debug
        // just builds its table (it touches neither the registry nor the globals).
        lua_createtable(L, 0, 1)
        clua_pushcfunction(L, luaopen_debug)
        lua_callk(L, 0, 1, 0, nil)
        lua_getfield(L, -1, "traceback")
        lua_setfield(L, -3, "traceback")
        clua_pop(L, 1)
        clua_rawsetglobal(L, "debug")

        // #1126: no finalizers (they would run outside the budget); the collector stays the host's.
        clua_pushcfunction(L, clua_sandbox_setmetatable)
        clua_rawsetglobal(L, "setmetatable")
        clua_pushcfunction(L, clua_sandbox_collectgarbage)
        clua_rawsetglobal(L, "collectgarbage")

        for global in ["dofile", "loadfile"] + (allowLoad ? [] : ["load"]) {
            lua_pushnil(L)
            clua_rawsetglobal(L, global)
        }
        clua_rawgetglobal(L, "string")
        lua_pushnil(L)
        lua_setfield(L, -2, "dump")
        clua_pop(L, 1)
        if allowLoad {
            // Text chunks only: Lua byte code is not verified. `...` keeps an absent
            // env absent (luaB_load tests lua_isnone on argument 4).
            let wrapper = """
                local load0 = load
                load = function(chunk, name, mode, ...) return load0(chunk, name, "t", ...) end
                """
            // Both calls are protected, so the cap applies to them as to any call.
            let enforced = clua_mem_enforce(L, 1)
            let failed = luaL_loadstring(L, wrapper) != 0 || clua_pcall(L, 0, 0, 0) != 0
            clua_mem_enforce(L, enforced)
            if failed {
                // Fail closed: only an allocation failure reaches here; no load beats the raw one.
                clua_pop(L, 1)
                lua_pushnil(L)
                clua_rawsetglobal(L, "load")
            }
        }
    }

    // MARK: - Loading & running

    /// Compile + run a chunk of Lua source. Throws on syntax or runtime error. `limit` as for `callGlobal`; compiling
    /// counts, but is one piece of work: a stop or the limit is heard once it is done.
    public func run(_ source: String, name: String = "=chunk", limit: Duration? = nil) throws {
        let deadline = try begin(limit)
        try load(source, name: name)
        try pcall(args: 0, results: 0, deadline: deadline)
    }

    /// #3523: what `run` and `callGlobal` do first: refuse the call when the stop is given already, and start its clock.
    /// The time at which the call ends, 0 for no limit.
    private func begin(_ limit: Duration?) throws -> UInt64 {
        if let stop, stop.isStopped { throw LuaError.stopped }
        guard let limit else { return 0 }
        let (seconds, attoseconds) = limit.components
        let now = clua_clock_now(L)
        guard seconds >= 0, attoseconds >= 0 else { return max(now, 1) }   // a negative limit is over at once
        let (whole, tooLong) = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
        let (length, tooLong2) = whole.addingReportingOverflow(UInt64(attoseconds) / 1_000_000_000)
        let (end, tooLong3) = now.addingReportingOverflow(length)
        return tooLong || tooLong2 || tooLong3 ? .max : max(end, 1)
    }

    /// Compile a chunk and leave the resulting function on the stack.
    private func load(_ source: String, name: String) throws {
        let enforced = clua_mem_enforce(L, 1)
        let status = luaL_loadstring(L, source)   // protected (lua_load), so it runs under the cap
        clua_mem_enforce(L, enforced)
        clua_mem_settle(L)
        if status != 0 {
            throw LuaError.compile(takeError())
        }
    }

    /// Call a global Lua function by name with string arguments, returning its
    /// first result as a string (or nil if it returned nothing / non-string).
    /// `budget` overrides the per-VM instruction ceiling for THIS call only — pass a
    /// tighter value for hot-path calls (e.g. a keystroke-time dispatch) so a heavy
    /// callback can't burn the full default budget on a latency-critical thread.
    /// `limit` ends THIS call with `LuaError.timeLimit` after that much real time (nil: no limit), host functions
    /// included: one that returns later than that is the last thing the script did. See `beginWait()` for an exception.
    /// Made from inside a host function, the call runs on the budget and the clock of the call it is part of, and
    /// `budget` and `limit` are unused. A host function that calls back does so on the thread it was called on: how deep a
    /// script may nest is measured against the stack of the thread of the outermost call (#3544).
    @discardableResult
    public func callGlobal(_ name: String, _ args: [String] = [], budget: Int32? = nil,
                           limit: Duration? = nil) throws -> String? {
        let deadline = try begin(limit)
        // R1154-2: room for the lookup's two slots, then the function and every argument (LUAI_MAXSTACK caps the count).
        guard args.count < 1_000_000, lua_checkstack(L, Int32(args.count) + 2) != 0 else {
            throw LuaError.runtime("stack overflow")
        }
        clua_rawgetglobal(L, name)
        if clua_isfunction(L, -1) == 0 {
            clua_pop(L, 1)
            throw LuaError.notAFunction(name)
        }
        for a in args { lua_pushstring(L, a) }
        try pcall(args: Int32(args.count), results: 1, budget: budget, deadline: deadline)
        let result = clua_tostring(L, -1).map { String(cString: $0) }
        clua_pop(L, 1)
        return result
    }

    /// Protected call under an instruction budget shared by every thread of the state and sticky once spent
    /// (#1126, clua_shim.c). The outermost call arms it; a call made from inside a host function runs on it (#1154).
    private func pcall(args: Int32, results: Int32, budget: Int32? = nil, deadline: UInt64) throws {
        // A host call that unwound with a Lua error never ran the trampoline's restore.
        let previousCaller = caller
        defer { caller = previousCaller }
        let armed = clua_budget_arm(L, budget ?? maxInstructions)
        if armed != 0 { clua_watch(L, stop?.flag, deadline) }
        let status: Int32, left: Int32   // what the call leaves on the stack: its error or its results
        if clua_watch_look(L) != 0 {
            // #3523: over before its first instruction (stopped or out of time since `begin`): the function never runs.
            clua_pop(L, args + 1)
            (status, left) = (LUA_OK, 0)
        } else {
            let enforced = clua_mem_enforce(L, 1)
            status = clua_pcall(L, args, results, 0)
            clua_mem_enforce(L, enforced)
            left = status != LUA_OK ? 1 : results
        }
        let spent = clua_budget_disarm(L, armed) != 0
        if armed != 0 { entryLocal = nil }   // #1201: the outermost call ends here, before either throw below
        clua_mem_settle(L)
        if spent {
            // Reported as such whatever unwound last (coroutine.wrap adds a position), and also when a host function
            // caught it and the call then returned without another instruction.
            clua_pop(L, left)
            switch clua_end_reason(L) {
            case CLUA_END_STOP: throw LuaError.stopped
            case CLUA_END_CLOCK: throw LuaError.timeLimit
            default: throw LuaError.runtime("execution budget exceeded")
            }
        }
        if status != 0 {
            throw LuaError.runtime(takeError())
        }
    }

    /// For a host function that waits for a person: the time from `beginWait()` to its `endWait()` does not count
    /// toward the `limit` of the running call. Pairs may be nested; the outermost counts. A pair left open ends when the
    /// host function returns. Without a limit both do nothing. A stop is heard as always: when the host function returns,
    /// so one that waits long asks its `LuaStop` itself. On the runtime's own lane, as every call here.
    public func beginWait() { clua_wait_begin(L) }
    public func endWait() { clua_wait_end(L) }

    /// Pop and return the error message on the top of the stack.
    private func takeError() -> String {
        let msg = clua_tostring(L, -1).map { String(cString: $0) } ?? "unknown Lua error"
        clua_pop(L, 1)
        return msg
    }

    // MARK: - Host function registration

    /// Register a Swift closure as a global Lua function. The closure reads its
    /// arguments and pushes results via the `LuaRuntime` stack helpers, and
    /// returns the number of results it pushed (Lua C-function convention).
    public func register(_ name: String, _ fn: @escaping (LuaRuntime) -> Int32) {
        registrations.append((name, fn))
        install(name: name, fn: fn)
    }

    private func replayRegistrations() {
        for r in registrations { install(name: r.name, fn: r.fn) }
    }

    private func install(name: String, fn: @escaping (LuaRuntime) -> Int32) {
        let box = FnBox(fn)
        boxes.append(box)
        // upvalue 1: the boxed closure; upvalue 2: the owning runtime.
        lua_pushlightuserdata(L, Unmanaged.passUnretained(box).toOpaque())
        lua_pushlightuserdata(L, Unmanaged.passUnretained(self).toOpaque())
        clua_pushhostfunction(L, LuaRuntime.trampoline)
        clua_rawsetglobal(L, name)
    }

    /// C entry point shared by every registered host function. Recovers the box
    /// + runtime from its upvalues and dispatches to the Swift closure.
    private static let trampoline: lua_CFunction = { L in
        guard let L,
              let boxPtr = lua_touserdata(L, clua_upvalueindex(1)),
              let rtPtr = lua_touserdata(L, clua_upvalueindex(2))
        else { return 0 }
        let box = Unmanaged<FnBox>.fromOpaque(boxPtr).takeUnretainedValue()
        let runtime = Unmanaged<LuaRuntime>.fromOpaque(rtPtr).takeUnretainedValue()
        // #1151: the helpers act on the thread that made this call until it returns, then on the previous one again.
        let previousCaller = runtime.caller
        runtime.caller = L
        defer { runtime.caller = previousCaller }
        // The count is applied to the calling thread's frame: never more values than that frame holds.
        return min(max(box.fn(runtime), 0), lua_gettop(L))
    }

    // MARK: - Stack helpers (for use inside registered host functions)
    // They act on the thread that made the running host call (#1151).

    /// Number of arguments passed to the current host function.
    public var argumentCount: Int32 { lua_gettop(thread) }

    /// String argument at 1-based index `i`, or nil if not a string.
    public func stringArgument(_ i: Int32) -> String? {
        clua_tostring(thread, i).map { String(cString: $0) }
    }

    /// Number argument at 1-based index `i`, or nil if not a number.
    public func numberArgument(_ i: Int32) -> Double? {
        var isNum: Int32 = 0
        let v = lua_tonumberx(thread, i, &isNum)
        return isNum != 0 ? v : nil
    }

    /// Whole number argument at 1-based index `i` (#3523): an integer of Lua's own, every digit kept, or a float with an
    /// exact one (1.0, not 1.5). nil for anything else, a text such as "7" included.
    /// An address is a UInt64 and Lua has signed integers only: pass it both ways by its bits,
    /// `push(Int64(bitPattern: address))` and `integerArgument(1).map { UInt64(bitPattern: $0) }`. One above Int64.max
    /// is a negative number in the script; adding, subtracting, ==, `%x` and math.ult are right for it, < and // are not.
    public func integerArgument(_ i: Int32) -> Int64? {
        guard lua_type(thread, i) == LUA_TNUMBER else { return nil }   // lua_tointegerx reads a text as a number
        var isInteger: Int32 = 0
        let v = lua_tointegerx(thread, i, &isInteger)
        return isInteger != 0 ? v : nil
    }

    /// Boolean argument at 1-based index `i` using Lua truthiness (nil/false →
    /// false, everything else → true), or nil if no value occupies the slot.
    public func boolArgument(_ i: Int32) -> Bool? {
        guard lua_type(thread, i) != LUA_TNONE else { return nil }
        return lua_toboolean(thread, i) != 0
    }

    /// Whether nothing was given at 1-based index `i`, or nil (#3597). It looks at the kind only: `stringArgument` turns a number into a
    /// text in its place, and whoever reads it after that gets another value.
    public func isMissingArgument(_ i: Int32) -> Bool { lua_type(thread, i) <= LUA_TNIL }

    /// The thread to push one value on, or nil when its stack cannot grow (the push is then skipped).
    private var pushTarget: OpaquePointer? { lua_checkstack(thread, 1) != 0 ? thread : nil }

    /// Push a string result.
    public func push(_ s: String) { if let T = pushTarget { lua_pushstring(T, s) } }
    /// Push a number result.
    public func push(_ d: Double) { if let T = pushTarget { lua_pushnumber(T, d) } }
    /// Push a whole number, every digit kept (#3523; an address: see `integerArgument`). Disfavored, so a bare literal
    /// stays the float it was before this overload.
    @_disfavoredOverload
    public func push(_ n: Int64) { if let T = pushTarget { lua_pushinteger(T, n) } }
    /// Push a boolean result.
    public func push(_ b: Bool) { if let T = pushTarget { lua_pushboolean(T, b ? 1 : 0) } }
    /// Push nil.
    public func pushNil() { if let T = pushTarget { lua_pushnil(T) } }

    /// Materialise a JSON value (as produced by `JSONSerialization`) on the stack
    /// as the equivalent Lua value, so heavy JSON parsing happens in native code
    /// (Foundation) instead of a char-by-char Lua loop. Mapping:
    /// - object → table with string keys
    /// - array  → 1-based sequence; JSON `null` elements are dropped so the result
    ///   stays a gap-free Lua sequence (matching the in-VM decoder)
    /// - string / number / bool → the corresponding Lua scalar (integers stay
    ///   integers; reals stay floats)
    /// - `null` / anything unsupported → nil
    ///
    /// Net stack effect: +1 (0 when the calling thread's stack is full). Recursion is depth-bounded and grows the C stack so
    /// pathological nesting can't crash the host. A text from outside goes through `pushJSON(text:)` (#3544).
    public func pushJSON(_ value: Any, depth: Int32 = 0) {
        guard depth < 256, lua_checkstack(thread, 3) != 0 else {
            // R1154-2: below the top level the parent's check left room for this nil; at the top a full stack skips
            // it, as the push helpers do.
            if lua_checkstack(thread, 1) != 0 { lua_pushnil(thread) }
            return
        }
        switch value {
        case let s as String:
            lua_pushstring(thread, s)
        case let n as NSNumber:
            if CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID() {
                lua_pushboolean(thread, n.boolValue ? 1 : 0)
            } else {
                pushNumber(n)
            }
        case let dict as [String: Any]:
            lua_createtable(thread, 0, Int32(clamping: dict.count))
            for (k, v) in dict where !(v is NSNull) {
                pushJSON(v, depth: depth + 1)
                lua_setfield(thread, -2, k)
            }
        case let arr as [Any]:
            lua_createtable(thread, Int32(clamping: arr.count), 0)
            var idx: lua_Integer = 0
            for e in arr where !(e is NSNull) {
                pushJSON(e, depth: depth + 1)
                idx += 1
                lua_rawseti(thread, -2, idx)
            }
        default:
            lua_pushnil(thread)   // NSNull or an unexpected type
        }
    }

    /// #3572: which of the arrays Foundation gave were objects, in the order they end: a walk from the last value to the
    /// first takes them from the back.
    private struct JSONOrder {
        private var objects: [UInt8] = []
        /// Writes the objects of `text` as arrays. False if it is malformed.
        mutating func take(_ text: inout Data, _ room: inout Int) -> Bool {
            var wellFormed = false
            text.withUnsafeMutableBytes { raw in
                guard let start = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                objects = [UInt8](unsafeUninitializedCapacity: raw.count / 2 + 1) { places, count in
                    wellFormed = clua_json_flatten(start, raw.count, places.baseAddress, &count, &room) != 0
                    if !wellFormed { count = 0 }
                }
            }
            return wellFormed
        }
        mutating func next() -> Bool { objects.popLast() == 1 }
        /// Leaves out an array that is not built, and all in it.
        mutating func skip(_ array: CFArray) {
            _ = next()
            for case let inner as NSArray in array as NSArray { skip(inner) }
        }
    }

    /// Pushes one value of `pushJSON(text:)`. From the last entry to the first: of two with one key the first counts, as in
    /// Foundation, and it is written last. An entry with null is none, and an element with null is left out.
    private func build(_ value: AnyObject, depth: Int32, _ order: inout JSONOrder) throws {
        try charge(Int(CLUA_WORK_JSON_BUILD))
        let type = CFGetTypeID(value)
        guard type == CFArrayGetTypeID() else {
            guard type == CFNumberGetTypeID(), depth < 256, lua_checkstack(thread, 1) != 0 else { return pushJSON(value, depth: depth) }
            return pushNumber(unsafeDowncast(value, to: NSNumber.self))
        }
        let array = unsafeDowncast(value, to: NSArray.self) as CFArray
        guard depth < 256, lua_checkstack(thread, 3) != 0 else {
            order.skip(array)
            return pushNil()
        }
        var at = CFArrayGetCount(array)
        if order.next() {
            lua_createtable(thread, 0, Int32(clamping: at / 2))
            while at >= 2 {
                at -= 2
                try build(Self.item(array, at + 1), depth: depth + 1, &order)
                lua_setfield(thread, -2, Self.item(array, at) as? String ?? "")
            }
            return
        }
        lua_createtable(thread, Int32(clamping: at), 0)
        let null = UnsafeRawPointer(Unmanaged.passUnretained(NSNull()).toOpaque())   // there is one only
        var place = lua_Integer(at)
        for i in 0..<at where CFArrayGetValueAtIndex(array, i) == null { place -= 1 }
        while at > 0 {
            at -= 1
            if CFArrayGetValueAtIndex(array, at) == null { continue }
            try build(Self.item(array, at), depth: depth + 1, &order)
            lua_rawseti(thread, -2, place)
            place -= 1
        }
    }

    /// Element `i` as it lies in the array: as `Any` each costs several times as much.
    private static func item(_ array: CFArray, _ i: CFIndex) -> AnyObject {
        guard let pointer = CFArrayGetValueAtIndex(array, i) else { return NSNull() }
        return Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
    }

    private func pushNumber(_ n: NSNumber) {
        // objCType 'd' (100) / 'f' (102) are reals; the rest are integral.
        let t = n.objCType.pointee
        if t == 100 || t == 102 {
            lua_pushnumber(thread, n.doubleValue)
        } else {
            lua_pushinteger(thread, lua_Integer(n.int64Value))
        }
    }

    /// #3576: how deep the arrays and objects of `text` stand in each other. nil for a text with a NUL: no JSON has one, and
    /// Foundation would take it for UTF-16 or UTF-32, where the count, made for UTF-8, says too little.
    package static func depth(ofJSON text: String) -> Int? {
        var text = text
        return text.withUTF8 { bytes in
            if bytes.contains(0) { return nil }
            return bytes.withMemoryRebound(to: CChar.self) { clua_json_depth($0.baseAddress, $0.count) }
        }
    }

    /// #3596: the same for bytes, without a copy.
    package static func depth(ofJSON data: Data) -> Int? {
        data.withUnsafeBytes { bytes in
            bytes.contains(0) ? nil : clua_json_depth(bytes.bindMemory(to: CChar.self).baseAddress, bytes.count)
        }
    }

    /// The levels of JSON the running thread's stack holds, a quarter of it kept free.
    package static var levelsLeftForJSON: Int { clua_stack_left() / Int(CLUA_STACK_JSON_LEVEL) }

    package enum JSONRefusal: Error { case tooLong, tooDeep, malformed }

    /// For a host function that does not read the JSON text it was given: the call fails with an error when it returns.
    package func refuseJSON(_ why: JSONRefusal) {
        switch why {
        case .tooLong: clua_host_refuse(L, CLUA_REFUSED_JSON_BYTES)
        case .tooDeep: clua_host_refuse(L, CLUA_REFUSED_JSON_DEPTH)
        case .malformed: break   // as the function takes any malformed text
        }
    }

    /// Push the value of a JSON text (see `pushJSON`), nil for a malformed one. #3544: Foundation goes one call deeper for
    /// each array or object inside another, up to 512, which a 512 KB stack does not hold: a text too deep for the stack
    /// left is not read, and the running host call fails with an error when it returns.
    ///
    /// #3572: the text is charged to the running call by its bytes before it is looked at, and each value when it is built,
    /// where a stop is heard too. A value that surely takes more than the memory limit is refused before Foundation sees
    /// the text. Then too the host call fails when it returns, and a script never sees the nil.
    package func pushJSON(text: String) {
        let bytes = text.utf8.count
        guard clua_host_work(L, bytes * Int(CLUA_WORK_JSON_READ)) == 0 else { return pushNil() }
        guard let depth = Self.depth(ofJSON: text), depth <= 512 else { return pushNil() }   // Foundation reads no deeper
        guard depth <= clua_stack_left() / Int(CLUA_STACK_JSON_LEVEL) else {
            clua_host_refuse(L, CLUA_REFUSED_STACK)
            return pushNil()
        }
        var data = Data(text.utf8), order = JSONOrder(), room = 0
        guard order.take(&data, &room) else { return pushNil() }
        guard room <= max(0, memoryLimit) - bytes else {   // the text is the script's, and stays while this runs
            clua_host_refuse(L, CLUA_REFUSED_MEMORY)
            return pushNil()
        }
        // #3576: what Foundation leaves for later would stay until the whole call ends, outside the memory limit: 8 MB for a
        // text of 1 MB.
        autoreleasepool {
            guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            else { return pushNil() }
            let top = lua_gettop(thread)
            clua_host_chains(L, 1)
            defer { clua_host_chains(L, 0) }
            do { try build(value as AnyObject, depth: 0, &order) } catch {
                lua_settop(thread, top)   // the tables it was at
                pushNil()
            }
        }
    }

    /// Serialise the Lua value at stack `index` to a JSON string, so heavy
    /// encoding happens in native code (Foundation) rather than a char-by-char
    /// Lua loop. Mirrors the in-VM encoder's shape rules: a table with keys
    /// exactly `1..#t` becomes a JSON array, anything else (including the empty
    /// table) a JSON object; non-finite numbers and unsupported values become
    /// `null`. Returns `"null"` if the value can't be represented. Read-only:
    /// leaves the stack as it found it.
    ///
    /// #3552: one walk takes at most `CLUA_JSON_VALUES` values and no more text than the memory limit, is charged to the
    /// running call and hears its stop. Past any of these it returns `"null"` at once, and the host call it was made
    /// from fails with an error when it returns: a script never sees that `"null"`. So does a value that nests deeper
    /// than the stack left allows (#3544).
    public func encodeJSON(at index: Int32) -> String {
        let top = lua_gettop(thread)
        var walk = JSONWalk(levels: clua_stack_left() / Int(CLUA_STACK_JSON_LEVEL))
        guard let obj = try? toJSONValue(at: index, depth: 0, &walk) else {
            lua_settop(thread, top)   // the keys and values it was at
            return "null"
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed]),
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        return "null"
    }

    /// #3552: what one `encodeJSON` has met so far.
    private struct JSONWalk {
        struct Over: Error {}
        /// #3544: how deep the stack left lets the walk go, and Foundation after it.
        let levels: Int
        var values = 0
        var bytes = 0
    }

    private func charge(_ units: Int) throws {
        if clua_host_work(L, units) != 0 { throw JSONWalk.Over() }
    }

    /// Read the Lua value at `index` into a Foundation JSON value (recursively).
    private func toJSONValue(at index: Int32, depth: Int32, _ walk: inout JSONWalk) throws -> Any {
        try charge(Int(CLUA_WORK_JSON_VALUE))
        guard depth < 256 else { return NSNull() }
        guard depth < walk.levels else {
            clua_host_refuse(L, CLUA_REFUSED_STACK)
            throw JSONWalk.Over()
        }
        let t = lua_type(thread, index)
        if t == LUA_TBOOLEAN {
            return lua_toboolean(thread, index) != 0
        }
        if t == LUA_TNUMBER {
            if lua_isinteger(thread, index) != 0 {
                return Int(lua_tointegerx(thread, index, nil))
            }
            let d = lua_tonumberx(thread, index, nil)
            return d.isFinite ? d : NSNull()
        }
        if t == LUA_TSTRING {
            return try luaString(at: index, &walk) ?? ""
        }
        if t == LUA_TTABLE {
            return try tableToJSON(at: index, depth: depth, &walk)
        }
        // LUA_TNIL / function / userdata / thread → JSON null.
        return NSNull()
    }

    /// Binary-safe read of a Lua string at `index` (handles embedded NULs).
    private func luaString(at index: Int32, _ walk: inout JSONWalk) throws -> String? {
        var len = 0
        guard let cs = lua_tolstring(thread, index, &len) else { return nil }
        // Before the copy. The JSON goes back to the script, so text past the memory limit could not reach it anyway.
        let written = clua_json_bytes(cs, len)
        guard written <= max(0, memoryLimit) - walk.bytes else {
            clua_host_refuse(L, CLUA_REFUSED_MEMORY)
            throw JSONWalk.Over()
        }
        walk.bytes += written
        try charge(written / Int(CLUA_WORK_JSON_BYTES))
        return cs.withMemoryRebound(to: UInt8.self, capacity: len) {
            String(decoding: UnsafeBufferPointer(start: $0, count: len), as: UTF8.self)
        }
    }

    /// #3572: both walks go by places (`clua_table_count`, `clua_table_next`), never by keys: `lua_next` searches its key at
    /// each step, and keys on one chain would cost the square of their number. Nothing here writes to the table or runs a
    /// metamethod.
    private func tableToJSON(at index: Int32, depth: Int32, _ walk: inout JSONWalk) throws -> Any {
        guard lua_checkstack(thread, 4) != 0 else { return NSNull() }
        // Absolute index so the pushes below don't shift a relative one.
        let abs = index < 0 ? lua_gettop(thread) + index + 1 : index
        let seqLen = Int(lua_rawlen(thread, abs))

        try charge(clua_table_slots(thread, abs))   // emptied places are walked over too
        // Count entries to tell a pure 1..n sequence (array) from a map.
        let count = clua_table_count(thread, abs)
        walk.values += count
        guard walk.values <= Int(CLUA_JSON_VALUES) else {
            clua_host_refuse(L, CLUA_REFUSED_VALUES)
            throw JSONWalk.Over()
        }

        var place = 0
        if count > 0 && count == seqLen {
            // By place and not by number: a number that is not there (#t may be past a gap) would be searched on a chain.
            var arr = [Any](repeating: NSNull(), count: seqLen)
            while true {
                place = clua_table_next(thread, abs, place)
                if place == 0 { return arr }
                let i = lua_isinteger(thread, -2) != 0 ? lua_tointegerx(thread, -2, nil) : 0
                if i >= 1, i <= seqLen { arr[Int(i) - 1] = try toJSONValue(at: -1, depth: depth + 1, &walk) }
                clua_pop(thread, 2)
            }
        }

        var dict: [String: Any] = [:]
        while true {
            place = clua_table_next(thread, abs, place)
            if place == 0 { return dict }
            // lua_tolstring turns a number into its text where it lies: in this copy of the key, not in the table.
            let key = try luaString(at: -2, &walk) ?? ""
            dict[key] = try toJSONValue(at: -1, depth: depth + 1, &walk)
            clua_pop(thread, 2)
        }
    }
}
