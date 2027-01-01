import CLua
import Foundation
import ProsperExtensionKit
import ProsperExtensions
import XCTest
@testable import LuaRuntime

/// #3544: a script that nests deep is told "C stack overflow" while a quarter of the stack of its thread is still free,
/// whichever thread that is. A queue's thread has 512 KB; 198 calls inside each other, what the language allows, need up to
/// 430 KB in a release build and 1,100 KB in a debug one, and a host function that calls back starts the count again.
/// No row can use up the stack when the check is missing: each script asks `deep()` at each level and ends itself with
/// "NOT STOPPED" once it stands in the last quarter.
final class LuaStackTests: XCTestCase {

    private static let stopped = "C stack overflow"

    /// What the running thread's stack has left, as `deep()` saw it.
    private final class Left: @unchecked Sendable {
        private let lock = NSLock()
        private var _least = Int.max
        private var _size = 0
        var least: Int { lock.withLock { _least } }
        var size: Int { lock.withLock { _size } }

        /// True in the last quarter.
        func deep() -> Bool {
            var here: UInt8 = 0
            let size = pthread_get_stacksize_np(pthread_self())
            let low = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self())) - UInt(size)
            let left = withUnsafeMutablePointer(to: &here) { Int(UInt(bitPattern: $0) - low) }
            lock.withLock { (_least, _size) = (min(_least, left), size) }
            return left < size / 4
        }
    }

    /// Each shape nests until the language says no. `nest(name)` gives the error, `depth()` how far the last one came.
    private static let shapes = """
        local d = 0
        local function level() d = d + 1 if deep() then error('NOT STOPPED', 0) end end
        local shapes = {}
        function shapes.gsub() level() return (string.gsub('x', 'x', shapes.gsub)) end
        function shapes.sort() level() table.sort({3, 2, 1}, function() shapes.sort() return false end) end
        function shapes.concat()
            level()
            return table.concat(setmetatable({}, {__index = shapes.concat}), ',', 1, 1)
        end
        function shapes.format() level() return string.format('%s', setmetatable({}, {__tostring = shapes.format})) end
        function shapes.index() level() return setmetatable({}, {__index = function() return shapes.index() end}).x end
        function shapes.close() level() local x <close> = setmetatable({}, {__close = shapes.close}) end
        function shapes.coroutine() level() return coroutine.wrap(shapes.coroutine)() end
        function shapes.coroutine_gsub() level() return (string.gsub('x', 'x', coroutine.wrap(shapes.coroutine_gsub))) end
        function shapes.load() level() local _, e = load(shapes.load) if e then error(e, 0) end end
        function shapes.parser() error(select(2, load('return ' .. string.rep('(', 500) .. '1' .. string.rep(')', 500))), 0) end
        function shapes.parser_low()
            level()
            local _, e = load('return ' .. string.rep('{', 150) .. string.rep('}', 150))
            if e then error(e, 0) end
            return (string.gsub('x', 'x', shapes.parser_low))
        end
        function shapes.pattern()
            level()
            local ok, e = pcall(string.match, string.rep('a', 300), string.rep('a?', 300) .. 'b')
            if ok or not e:find('too complex', 1, true) then error('pattern ' .. tostring(e), 0) end
            return (string.gsub('x', 'x', shapes.pattern))
        end
        function shapes.handler()
            local ok, e = xpcall(shapes.gsub, function(e) return (string.gsub('q', 'q', function() return 'handled ' .. e end)) end)
            error(e, 0)
        end
        function shapes.endless_handler() error(select(2, xpcall(shapes.gsub, shapes.gsub)), 0) end
        function nest(name) d = 0 local ok, e = pcall(shapes[name]) return ok and 'ended by itself' or tostring(e) end
        function depth() return tostring(d) end
        function plain(text) return text end
        """
    private static let names = ["gsub", "sort", "concat", "format", "index", "close", "coroutine", "coroutine_gsub", "load", "parser",
                                "parser_low", "pattern", "handler", "endless_handler"]

    private static func expected(_ name: String, _ got: String?) -> Bool {
        name == "endless_handler" ? got == "error in error handling" : got?.contains(stopped) == true
            && (name != "handler" || got?.hasPrefix("handled ") == true)
    }

    // MARK: - An extension's lane

    private final class Services: ExtensionHostServicesForwarding, @unchecked Sendable {
        let base: any ExtensionHostServices
        let left: Left
        init(base: any ExtensionHostServices, left: Left) { (self.base, self.left) = (base, left) }
        func permissionGranted(_ name: String) -> Bool { left.deep() }
    }

    /// A lane of its own, as an extension has it, with `script` as the entry.
    private func lane(_ script: String) throws -> (left: Left, call: (String, String) async -> String?) {
        let entry = tempDir().appendingPathComponent("init.lua")
        try script.write(to: entry, atomically: true, encoding: .utf8)
        let left = Left()
        let lanes = AsyncExtensionRuntimes(services: Services(base: MCHostServices(makeMCEnv().mc), left: left))
        return (left, { handler, arg in
            let spec = AsyncExtensionRuntimes.Spec(extensionID: "com.test.stack", entryURL: entry, handler: handler, callTimeout: 30,
                                                   privileged: false, trusted: true)
            return await lanes.invoke(spec, args: [arg])
        })
    }

    func testALaneOutlivesEachWayToNest() async throws {
        let (left, call) = try lane("local has = host.perms.has\nfunction deep() return has('stack') end\n" + Self.shapes)
        for name in Self.names {
            let got = await call("nest", name)
            XCTAssertTrue(Self.expected(name, got), "\(name): \(got ?? "nil")")
            let depth = await call("depth", "")
            print("STACK lane \(name) depth \(depth ?? "nil") least \(left.least / 1024) KB of \(left.size / 1024)")
            let next = await call("plain", "next")
            XCTAssertEqual(next, "next", "the lane runs the next script after \(name)")
        }
        XCTAssertGreaterThanOrEqual(left.least, left.size / 4, "a quarter stays free")
        XCTAssertLessThanOrEqual(left.size, 1 << 20, "a lane runs on a queue's thread")
    }

    /// 330 objects inside each other take Foundation 370 KB, and 150 above 40 calls as much in a debug build: more than a
    /// lane may use, less than it has.
    func testALaneRefusesJSONThatIsTooDeepForIt() async throws {
        let (_, call) = try lane("""
            local function text(n) return string.rep('{"a":', n) .. '1' .. string.rep('}', n) end
            function read(n)
                local ok, t = pcall(host.json.decode, text(tonumber(n)))
                if not ok then return tostring(t) end
                local d = 0
                while type(t) == 'table' do t = t.a d = d + 1 end
                return d .. ' ' .. tostring(t)
            end
            function write(n)
                local t = 1
                for _ = 1, tonumber(n) do t = {a = t} end
                local ok, s = pcall(host.json.encode, t)
                return ok and tostring(s == text(tonumber(n))) or tostring(s)
            end
            function write_low(n)   -- with 40 calls below it, each a few KB
                local d, got = 0, nil
                local function f() d = d + 1 if d > 40 then got = write(n) return end return (string.gsub('x', 'x', f)) end
                f()
                return got
            end
            """)
        for (handler, n, expected) in [("read", "100", "100 1"), ("read", "330", Self.stopped), ("read", "600", "0 nil"),
                                       ("read", "3", "3 1"), ("write", "100", "true"), ("write_low", "150", Self.stopped),
                                       ("write_low", "3", "true"), ("write", "3", "true")] {
            let got = await call(handler, n)
            XCTAssertEqual(got, expected, "\(handler) \(n)")
        }
    }

    // MARK: - The timers' queue, and a host function that calls back

    /// As an extension's own functions, and `again(name)`: calls that global back and gives its error.
    private static func runtime(_ left: Left) throws -> LuaRuntime {
        let lua = try LuaRuntime(allowLoad: true)
        lua.register("deep") { rt in rt.push(left.deep()); return 1 }
        lua.register("again") { rt in
            do { try rt.callGlobal(rt.stringArgument(1) ?? ""); rt.pushNil() } catch LuaRuntime.LuaError.runtime(let text) { rt.push(text) } catch { rt.push("\(error)") }
            return 1
        }
        try lua.run(shapes + """

            function shapes.host() level() local e = again('host') if e then error(e, 0) end end
            host = shapes.host
            function shapes.host_coroutine()
                level()
                local n = 0
                local function inner()
                    n = n + 1
                    if n < 20 then return (string.gsub('x', 'x', inner)) end
                    local e = again('host_coroutine')
                    if e then error(e, 0) end
                end
                coroutine.wrap(inner)()
            end
            host_coroutine = shapes.host_coroutine
            """)
        return lua
    }

    private final class Store: TimerStore {
        func data(forKey: String) -> Data? { nil }
        func set(_ value: Any?, forKey: String) {}
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [String] = []
        var all: [String] { lock.withLock { _all } }
        func add(_ line: String) { lock.withLock { _all.append(line) } }
    }

    /// The timers' queue hands a fired timer on to the extension's lane and runs no script itself; its thread is one like a
    /// lane's. No host function of the app calls back into its own script, so this one is the row's.
    func testTheTimersQueueOutlivesEachWayToNestAndAHostFunctionThatCallsBack() {
        let (left, faults) = (Left(), Lines())
        let done = expectation(description: "fired")
        let timers = TimerScheduler(store: Store())
        timers.deliver = { _, _, _ in
            defer { done.fulfill() }
            do {
                let lua = try Self.runtime(left)
                for name in Self.names + ["host", "host_coroutine"] {
                    let got = try lua.callGlobal("nest", [name])
                    if !Self.expected(name, got) { faults.add("\(name): \(got ?? "nil")") }
                    let depth = try lua.callGlobal("depth") ?? "nil"
                    print("STACK timers \(name) depth \(depth) least \(left.least / 1024) KB of \(left.size / 1024)")
                    if try lua.callGlobal("plain", ["next"]) != "next" { faults.add("after \(name)") }
                    _ = try lua.callGlobal("nest", [name])
                    if try lua.callGlobal("depth") != depth { faults.add("\(name) comes less far the second time") }
                }
            } catch { faults.add("\(error)") }
        }
        timers.schedule(extID: "com.test.stack", id: "once", every: false, seconds: 0, handler: "h")
        wait(for: [done], timeout: 120)
        XCTAssertEqual(faults.all, [])
        XCTAssertGreaterThanOrEqual(left.least, left.size / 4, "a quarter stays free")
        XCTAssertLessThanOrEqual(left.size, 1 << 20, "the timers run on a queue's thread")
    }

    // MARK: - Other threads

    private final class Box: @unchecked Sendable {
        let lua: LuaRuntime
        init(_ lua: LuaRuntime) { self.lua = lua }
    }

    /// The main thread has room for all the language allows, and one state used there and then on a queue heeds each stack.
    @MainActor
    func testTheMainThreadKeepsTheWholeDepthAndAStateMayChangeThreads() throws {
        let left = Left()
        let box = Box(try Self.runtime(left))
        for round in 1...2 {
            XCTAssertEqual(try box.lua.callGlobal("nest", ["gsub"])?.contains(Self.stopped), true)
            XCTAssertEqual(try box.lua.callGlobal("depth"), "198", "main, round \(round)")
            let (done, lines) = (expectation(description: "queue"), Lines())
            DispatchQueue(label: "com.test.stack").async {
                lines.add((try? box.lua.callGlobal("nest", ["gsub"])) ?? "nil")
                lines.add((try? box.lua.callGlobal("depth")) ?? "nil")
                done.fulfill()
            }
            wait(for: [done], timeout: 120)
            XCTAssertEqual(lines.all.first?.contains(Self.stopped), true, "\(lines.all)")
            let depth = lines.all.last.flatMap { Int($0) } ?? 0
            XCTAssertTrue(depth > 30 && depth < 198, "queue, round \(round): \(depth)")
        }
    }

    // MARK: - JSON

    /// The stack `body` uses, on a thread of its own with 8 MB, filled before and looked through after.
    private func used(_ body: @escaping @Sendable () -> Void) -> Int {
        let (done, lines) = (expectation(description: "thread"), Lines())
        let thread = Thread {
            var here: UInt8 = 0
            let low = pthread_get_stackaddr_np(pthread_self()) - pthread_get_stacksize_np(pthread_self()) + 65_536
            let length = withUnsafeMutablePointer(to: &here) { UnsafeMutableRawPointer($0) - low } - 65_536
            memset(low, 0x5A, length)
            body()
            var i = 0
            while i < length, low.load(fromByteOffset: i, as: UInt8.self) == 0x5A { i += 1 }
            lines.add("\(length - i)")
            done.fulfill()
        }
        thread.stackSize = 8 << 20
        thread.start()
        wait(for: [done], timeout: 120)
        return lines.all.last.flatMap { Int($0) } ?? .max
    }

    /// CLUA_STACK_JSON_LEVEL holds for the Foundation this runs with.
    func testALevelOfJSONTakesNoMoreStackThanCounted() {
        let read: @Sendable (Int) -> Void = { n in
            let text = String(repeating: #"{"a":"#, count: n) + "1" + String(repeating: "}", count: n)
            _ = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        }
        let write: @Sendable (Int) -> Void = { n in
            var value: Any = 1
            for _ in 0..<n { value = ["a": value] as [String: Any] }
            _ = try? JSONSerialization.data(withJSONObject: value)
        }
        let list: @Sendable (Int) -> Void = { n in
            var value: Any = 1
            for _ in 0..<n { value = [value] as [Any] }
            _ = try? JSONSerialization.data(withJSONObject: value)
        }
        // #3576: the other reader, and the text of a value that is no text (the headers, 16 levels)
        let decode: @Sendable (Int) -> Void = { n in
            let text = #"{"type":"loading","x":"# + String(repeating: #"{"a":"#, count: n) + "1" + String(repeating: "}", count: n + 1)
            _ = try? ExtensionViewNode.decode(json: text)
        }
        let describe: @Sendable (Int) -> Void = { n in
            let text = String(repeating: #"{"a":"#, count: n) + "1" + String(repeating: "}", count: n)
            guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return }
            _ = String(describing: value)
        }
        let words = (used { describe(40) } - used { describe(8) }) / 32
        print("STACK json describe \(words) bytes a level, 16 levels \(used { describe(16) } / 1024) KB, 1 level \(used { describe(1) } / 1024) KB")
        XCTAssertLessThan(words * ScriptJSON.flat, 128 << 10, "a quarter of a lane")
        for (name, body) in [("read", read), ("decode", decode), ("write", write), ("write a list", list)] {
            let level = (used { body(250) } - used { body(50) }) / 200
            print("STACK json \(name) \(level) bytes a level")
            XCTAssertTrue(level > 0 && level <= Int(CLUA_STACK_JSON_LEVEL), "\(name): \(level)")
        }
        let whole = used {
            guard let lua = try? LuaRuntime() else { return }
            lua.register("json") { rt in rt.push(rt.encodeJSON(at: 1)); return 1 }
            try? lua.run("local t = {} t.t = t json(t)")
        }
        let back = used {
            guard let lua = try? LuaRuntime() else { return }
            lua.register("value") { rt in rt.pushJSON(text: rt.stringArgument(1) ?? ""); return 1 }
            try? lua.run("value(string.rep('{\"a\":', 250) .. '1' .. string.rep('}', 250))")
        }
        print("STACK json encode 256 \(whole / 1024) KB, decode 250 \(back / 1024) KB")
        XCTAssertLessThanOrEqual(whole, 256 * Int(CLUA_STACK_JSON_LEVEL), "encodeJSON")
        XCTAssertLessThanOrEqual(back, 250 * Int(CLUA_STACK_JSON_LEVEL), "pushJSON")
    }

    /// #3596: what a JSONValue takes of the stack for each level, and that the deepest one read from outside leaves a
    /// quarter of a 512 KB thread free. Measured on 8 MB, never at the edge.
    func testAJSONValueFromOutsideFitsEveryThread() {
        let list: @Sendable (Int) -> Data = { Data((String(repeating: "[", count: $0) + "1" + String(repeating: "]", count: $0)).utf8) }
        let map: @Sendable (Int) -> Data = { Data((String(repeating: #"{"a":"#, count: $0) + "1" + String(repeating: "}", count: $0)).utf8) }
        let lists: @Sendable (Int) -> JSONValue = { n in (0..<n).reduce(.int(1)) { v, _ in .array([v]) } }
        let maps: @Sendable (Int) -> JSONValue = { n in (0..<n).reduce(.int(1)) { v, _ in .object(["a": v]) } }
        let uses: [(String, @Sendable (Int) -> Void)] = [
            ("decode a list", { _ = try? JSONDecoder().decode(JSONValue.self, from: list($0)) }),
            ("decode a map", { _ = try? JSONDecoder().decode(JSONValue.self, from: map($0)) }),
            ("encode a list", { _ = try? JSONEncoder().encode(lists($0)) }),
            ("encode a map", { _ = try? JSONEncoder().encode(maps($0)) }),
            ("free a list", { _ = lists($0) }),
            ("free a map", { _ = maps($0) }),
            ("compare lists", { _ = lists($0) == lists($0) }),
            ("compare maps", { _ = maps($0) == maps($0) }),
            ("decode a request", { n in
                _ = try? Envelope.decode(Data(#"{"v":2,"id":"1","op":"helper.send","args":"#.utf8) + map(n - 1) + Data("}".utf8))
            }),
        ]
        for (name, use) in uses {
            // `used` leaves out its first 64 KB: what takes little is measured where it is past them
            let small = name.hasPrefix("free") || name.hasPrefix("compare")
            let (few, many) = small ? (1_000, 2_000) : (50, 200)
            let level = (used { use(many) } - used { use(few) }) / (many - few)
            let whole = used { use(ScriptJSON.envelope) } + 65_536
            print("STACK value \(name) \(level) bytes a level, \(ScriptJSON.envelope) levels \(whole / 1024) KB")
            XCTAssertLessThan(whole, 384 << 10, name)
        }
    }

    func testTheDepthOfAJSONText() {
        for (text, depth) in [("", 0), ("1", 0), ("[]", 1), (#"{"a":[{}]}"#, 3), (#"["[[[", "\"[[", "\\"]"#, 1), ("[[],[[]]]", 3), ("]][", 1),
                              (#"["\"#, 1), ("[[[[", 4)] {
            XCTAssertEqual(clua_json_depth(text, text.utf8.count), depth, text)
        }
    }
}
