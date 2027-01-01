import CLua
import Foundation
import XCTest
@testable import LuaRuntime

/// #3536: one library call hid work in two ways. An element read or written through a long chain of `__index` or
/// `__newindex` tables cost as much as a direct one, and one charge could be as large as the whole budget, so that a
/// stop was heard only once the work was done. Now a chain is charged as it is walked, and a watched call refuses one
/// charge above `CLUA_WATCH_ONE` before its work begins. Every script here ends by itself, also without the charge.
final class LuaChainWorkTests: XCTestCase {

    private static let stopped = "threw stopped"
    private static let spent = "threw runtime(\"execution budget exceeded\")"
    private static let tooLarge = "one call is too large"

    /// `chain(n, last)`: a new table with a chain of n tables behind it, for reads and for writes; the last is `last`.
    private static let chain = """
        function chain(n, last)
          local t = last
          for i = 1, n do t = setmetatable({}, {__index = t, __newindex = t}) end
          return t
        end

        """

    /// Calls `name`: its result, or "threw <error>".
    private func call(_ lua: LuaRuntime, _ name: String, limit: Duration? = nil) -> String {
        do { return try lua.callGlobal(name, limit: limit) ?? "nil" } catch { return "threw \(error)" }
    }

    // MARK: - A stop is heard in the middle of one call

    /// Each call reads or writes 600,000 elements through 1,900 tables. Its first read runs `first`, once: it gives the
    /// word to the thread that stops. After that not one more instruction runs until the call is done.
    private static let long: [(name: String, setup: String, body: String)] = [
        ("move, reading", "src = chain(1900, setmetatable({}, M))", "table.move(src, 1, N, 1, {})"),
        ("move, writing", "src = setmetatable({}, M) dst = chain(1900, {})", "table.move(src, 1, N, 1, dst)"),
        ("unpack", "src = chain(1900, setmetatable({}, M))", "table.unpack(src, 1, N)"),
        ("insert", "src = chain(1900, setmetatable({}, M)) getmetatable(src).__len = function() return N end",
         "table.insert(src, 1, 'x')"),
        ("concat", "last = setmetatable({}, M) for i = 2, N do last[i] = 'a' end src = chain(1900, last)",
         "table.concat(src, '', 1, N)"),
        ("sort", """
            last = setmetatable({}, M) for i = 2, N do last[i] = i * 7919 % N end src = chain(1900, last)
            getmetatable(src).__len = function() return N end getmetatable(src).__newindex = nil
            """, "table.sort(src)"),
    ]

    func testAStopIsHeardWhileOneCallWalksAChain() throws {
        for (name, setup, body) in Self.long {
            let stop = LuaStop(), began = DispatchSemaphore(value: 0), given = DispatchSemaphore(value: 0)
            let lua = try LuaRuntime(maxInstructions: .max, stop: stop)
            lua.register("began") { _ in began.signal(); return 0 }
            try lua.run(Self.chain + """
                N = 600000
                M = {}
                M.__index = function() M.__index = nil began() return 1 end
                \(setup)
                function f() \(body) return 'returned' end
                function fine() return 'fine' end
                """)
            Thread.detachNewThread { began.wait(); stop.stop(); given.signal() }
            XCTAssertEqual(call(lua, "f"), Self.stopped, name)
            XCTAssertEqual(given.wait(timeout: .now() + 60), .success, name)
            stop.clear()
            XCTAssertEqual(call(lua, "fine"), "fine", name)
        }
    }

    // MARK: - The budget counts the tables of a chain

    /// 1,900 tables are 13,300 units and an element 48: the default budget (500 million) ends after 37,458 elements.
    private func assertTheDefaultBudgetEnds(_ move: String, line: UInt = #line) throws {
        let lua = try LuaRuntime()
        try lua.run(Self.chain + """
            long = chain(1900, {})
            function under() local n = 30000 \(move) return 'ran' end
            function over() local n = 45000 pcall(function() \(move) end) return 'ran' end
            """)
        XCTAssertEqual(call(lua, "under"), "ran", line: line)
        XCTAssertEqual(call(lua, "over"), Self.spent, line: line)
        XCTAssertEqual(call(lua, "under"), "ran", "the next call has a budget of its own", line: line)
    }

    func testTheDefaultBudgetEndsReadsThroughAChain() throws {
        try assertTheDefaultBudgetEnds("table.move(long, 1, n, 1, {})")
    }

    func testTheDefaultBudgetEndsWritesThroughAChain() throws {
        try assertTheDefaultBudgetEnds("table.move({}, 1, n, 1, long)")
    }

    // MARK: - What a chain gives is the same

    func testTheLimitOfAChainIsTheSame() throws {
        let lua = try LuaRuntime()
        try lua.run(Self.chain + """
            local function try(n, key)
              local last = {x = 'found'}
              local t = chain(n, last)
              local read, got = pcall(function() return t[key] end)
              local wrote, why = pcall(function() t[key] = 'new' end)
              return tostring(got) .. '|' .. (wrote and tostring(rawget(last, key)) or why)
            end
            function there1999() return try(1999, 'x') end
            function there2000() return try(2000, 'x') end
            function there2001() return try(2001, 'x') end
            function absent1999() return try(1999, 'y') end
            function absent2000() return try(2000, 'y') end
            function loops() local t = {} setmetatable(t, {__index = t}) return select(2, pcall(function() return t.x end)) end
            """, name: "=c")
        XCTAssertEqual(call(lua, "there1999"), "found|new")
        XCTAssertEqual(call(lua, "there2000"), "found|new")
        XCTAssertEqual(call(lua, "absent1999"), "nil|new")
        for name in ["there2001", "absent2000"] {
            let got = call(lua, name)
            XCTAssertTrue(got.contains("'__index' chain too long; possible loop|"), got)
            XCTAssertTrue(got.hasSuffix("'__newindex' chain too long; possible loop"), got)
        }
        XCTAssertTrue(call(lua, "loops").hasSuffix("'__index' chain too long; possible loop"))
    }

    /// Chains of 1 to 13 tables, so that each place where the charged part takes over is met: a value, no value, a
    /// function at the end, a value that is no table, and writes; on the main thread and in a coroutine.
    func testClassChainsGiveTheSameResults() throws {
        let lua = try LuaRuntime()
        try lua.run(Self.chain + """
            local function one(n)
              local key = ('k'):rep(100)
              local last = {x = 1, [7] = 'seven', [key] = 'long', name = function(self) return self.own end}
              local t = chain(n, last)
              rawset(t, 'own', 'self')
              assert(t.x == 1 and t[7] == 'seven' and t[('k'):rep(100)] == 'long' and t:name() == 'self', 'read')
              assert(t.none == nil and t[8] == nil and t[('n'):rep(100)] == nil, 'absent')
              t.x = 2 t.y = 3 t[8] = 'eight' t[key] = {}
              collectgarbage()
              assert(last.x == 2 and last.y == 3 and last[8] == 'eight' and type(last[key]) == 'table', 'write')
              assert(rawget(t, 'x') == nil and rawget(t, 'y') == nil, 'the first table keeps its own')
              local seen
              local ends = setmetatable({}, {__index = function(at, k) return {at, k} end,
                                             __newindex = function(at, k, v) seen = {at, k, v} end})
              t = chain(n, ends)
              assert(t.z[1] == ends and t.z[2] == 'z', 'a function reads')
              t.z = 5
              assert(seen[1] == ends and seen[2] == 'z' and seen[3] == 5 and rawget(ends, 'z') == nil, 'a function writes')
              t = chain(n, 5)
              local read, why = pcall(function() return t.q end)
              local wrote, why2 = pcall(function() t.q = 1 end)
              assert(not read and why:find('attempt to index a number value', 1, true), why)
              assert(not wrote and why2:find('attempt to index a number value', 1, true), why2)
            end
            local function all() for n = 1, 13 do one(n) end return 'same' end
            function main() return all() end
            function inco() return coroutine.wrap(all)() end
            """)
        XCTAssertEqual(call(lua, "main"), "same")
        XCTAssertEqual(call(lua, "inco"), "same")
    }

    /// A state of its own with the base, string and table libraries; the call in `body` is armed with `budget`.
    private func withState(_ body: (OpaquePointer) throws -> Void) throws {
        let L = try XCTUnwrap(clua_newstate(64 << 20))
        defer { clua_close(L) }
        luaL_requiref(L, "_G", luaopen_base, 1)
        luaL_requiref(L, "string", luaopen_string, 1)
        luaL_requiref(L, "table", luaopen_table, 1)
        lua_settop(L, 0)
        try body(L)
    }

    /// Runs `source` as an armed call: its text (a result or an error), what was charged, and whether the call is over.
    private func armed(_ L: OpaquePointer, _ source: String, budget: Int32, stop: OpaquePointer? = nil) -> (String, Int, Bool) {
        XCTAssertEqual(luaL_loadstring(L, source), LUA_OK)
        let arm = clua_budget_arm(L, budget)
        clua_watch(L, stop, 0)
        clua_mem_enforce(L, 1)
        clua_pcall(L, 0, 1, 0)
        clua_mem_enforce(L, 0)
        let work = clua_mem_of(L).pointee.work
        let over = clua_budget_disarm(L, arm) != 0
        let text = clua_tostring(L, -1).map { String(cString: $0) } ?? "nil"
        clua_pop(L, 1)
        return (text, Int(clamping: work), over)
    }

    /// A host function must never be unwound: its own reads and writes through a chain are not charged and never raise
    /// for the budget. Each is bounded by the limit of the chain.
    func testAHostFunctionReadsAndWritesThroughAChainAsBefore() throws {
        try withState { L in
            lua_pushnil(L)
            lua_pushnil(L)
            clua_pushhostfunction(L) { L in
                guard let L else { return 0 }
                for i in 1...1_000 as ClosedRange<lua_Integer> {
                    lua_geti(L, 1, 1)
                    lua_seti(L, 1, i + 1)
                }
                lua_geti(L, 1, 1_001)
                return 1
            }
            lua_setglobal(L, "host")
            XCTAssertEqual(luaL_loadstring(L, Self.chain + "long = chain(1900, {'first'})"), LUA_OK)
            XCTAssertEqual(clua_pcall(L, 0, 0, 0), LUA_OK)
            // Charged, the 2,000 walks were 26 million units; the budget is 5 million.
            let (text, work, over) = armed(L, "return host(long)", budget: 100_000)
            XCTAssertEqual(text, "first")
            XCTAssertLessThan(work, 100_000)
            XCTAssertFalse(over)
            XCTAssertTrue(armed(L, "table.move(long, 1, 1000, 1, {})", budget: 100_000).2, "the script's own reads are")
        }
    }

    // MARK: - One call that is too large

    private static let large: [(name: String, body: String)] = [
        ("rep of nothing", "string.rep('', 1000000000000)"),
        ("rep within the budget", "string.rep('', 100000000)"),
        ("move of absent elements", "table.move({}, 1, 1000000000000, 2, {})"),
        ("move that would be seen", "table.move(setmetatable({}, {__index = function() n = n + 1 end}), 1, 3000000, 2, {})"),
    ]

    private func largeScript(_ body: String) -> String {
        """
        n = 0
        function plain() \(body) return 'ran' end
        function caught()
          local ok, why = pcall(function() \(body) end)
          local k = 0 for i = 1, 50000 do k = k + 1 end
          return tostring(ok) .. ' ' .. tostring(why) .. ' ' .. k .. ' ' .. n
        end
        """
    }

    func testAWatchedCallRefusesOneThatIsTooLarge() throws {
        for (name, body) in Self.large {
            for (stop, limit) in [(LuaStop(), nil), (nil, .seconds(3_600))] as [(LuaStop?, Duration?)] {
                let lua = try LuaRuntime(stop: stop)
                try lua.run(largeScript(body), name: "=c")
                let got = call(lua, "caught", limit: limit)
                XCTAssertTrue(got.hasPrefix("false ") && got.hasSuffix(Self.tooLarge + " 50000 0"), "\(name): \(got)")
                let plain = call(lua, "plain", limit: limit)
                XCTAssertTrue(plain.hasPrefix("threw runtime(") && plain.contains(Self.tooLarge), "\(name): \(plain)")
            }
        }
    }

    /// 64 million copies are 128 million units, the most one charge may be.
    func testTheLargestCallIsExact() throws {
        let lua = try LuaRuntime(stop: LuaStop())
        try lua.run("function most() string.rep('', 64000000) return 'ran' end function more() string.rep('', 64000001) end")
        XCTAssertEqual(call(lua, "most"), "ran")
        XCTAssertTrue(call(lua, "more").contains(Self.tooLarge))
    }

    func testAnUnwatchedCallKeepsItsBudgetOnly() throws {
        let lua = try LuaRuntime()
        for body in ["string.rep('', 1000000000000)", "table.move({}, 1, 1000000000000, 2, {})"] {
            try lua.run(largeScript(body))
            XCTAssertEqual(call(lua, "caught"), Self.spent, body)
        }
        try lua.run(largeScript("string.rep('', 100000000)"))
        XCTAssertEqual(call(lua, "caught"), "true nil 50000 0", "200 million units of 500 million")
    }

    /// A stop that is given already ends the call, also when the next thing it asks for is too large.
    func testAStopGoesBeforeTheRefusal() throws {
        let stop = try XCTUnwrap(clua_stop_new())
        defer { clua_stop_free(stop) }
        try withState { L in
            let script = "pcall(string.rep, '', 1000000000000) return 'went on'"
            let before = armed(L, script, budget: 1_000_000, stop: stop)
            XCTAssertEqual(before.0, "went on")
            XCTAssertFalse(before.2)
            clua_stop_set(stop, 1)
            let after = armed(L, script, budget: 1_000_000, stop: stop)
            XCTAssertEqual(after.0, "stopped by the host")
            XCTAssertTrue(after.2)
        }
    }

    func testAnHonestMillionStillWorksWhenWatched() throws {
        let lua = try LuaRuntime(stop: LuaStop())
        try lua.run("""
            t = {} for i = 1, 1000000 do t[i] = 'a' end
            function f() local u = table.move(t, 1, 1000000, 1, {}) return #u .. ' ' .. #table.concat(u) end
            """)
        XCTAssertEqual(call(lua, "f", limit: .seconds(3_600)), "1000000 1000000")
    }
}
