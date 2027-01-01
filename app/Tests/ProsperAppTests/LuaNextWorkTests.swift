import CLua
import Foundation
import XCTest
@testable import LuaRuntime

/// #3542: `next`, also through `pairs`, walks over the places of removed entries to find the one that follows. A large
/// table whose entries are all gone was walked whole for every call and nothing was charged. Now each walk over more
/// than `CLUA_WORK_GONE_FREE` such places is charged. Every script here ends by itself, also without the charge.
final class LuaNextWorkTests: XCTestCase {

    private static let spent = "threw runtime(\"execution budget exceeded\")"

    /// `T` held 524,288 entries, in the array part (`i`) or the hash part (`i + 0.5`), and each place was taken. None is
    /// left, or only the last one that `next` comes to.
    private static func emptied(_ key: String, keepLast: Bool = false) -> String {
        """
        T = {} for i = 1, 524288 do T[\(key)] = i end
        local last
        for k in next, T do last = k end
        for k in next, T do if k ~= last or not \(keepLast) then T[k] = nil end end

        """
    }

    /// Calls `name`: its result, or "threw <error>".
    private func call(_ lua: LuaRuntime, _ name: String) -> String {
        do { return try lua.callGlobal(name) ?? "nil" } catch { return "threw \(error)" }
    }

    /// A state of its own with the base and table libraries (its `collectgarbage` collects).
    private func withState(_ body: (OpaquePointer) throws -> Void) throws {
        let L = try XCTUnwrap(clua_newstate(64 << 20))
        defer { clua_close(L) }
        luaL_requiref(L, "_G", luaopen_base, 1)
        luaL_requiref(L, "table", luaopen_table, 1)
        lua_settop(L, 0)
        try body(L)
    }

    private func load(_ L: OpaquePointer, _ source: String) {
        XCTAssertEqual(luaL_loadstring(L, source), LUA_OK)
        XCTAssertEqual(clua_pcall(L, 0, 0, 0), LUA_OK)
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

    // MARK: - The budget counts the places walked over

    /// One walk is 262,143 or 262,144 units: the default budget (500 million) ends in walk 1,908.
    private func assertTheDefaultBudgetEnds(_ key: String, keepLast: Bool, _ walk: String, line: UInt = #line) throws {
        let lua = try LuaRuntime()
        try lua.run(Self.emptied(key, keepLast: keepLast) + """
            local function walks(n) for i = 1, n do \(walk) end end
            function under() walks(1900) return 'ran' end
            function over() pcall(coroutine.wrap(walks), 1915) return 'ran' end
            function again() walks(10) return 'ran' end
            """)
        XCTAssertEqual(call(lua, "under"), "ran", line: line)
        XCTAssertEqual(call(lua, "over"), Self.spent, line: line)
        XCTAssertEqual(call(lua, "again"), "ran", "the next call has a budget of its own", line: line)
    }

    func testTheDefaultBudgetEndsALoopOverAnEmptiedTable() throws {
        try assertTheDefaultBudgetEnds("i", keepLast: false, "next(T)")
    }

    func testTheDefaultBudgetEndsALoopOverRemovedArrayEntries() throws {
        try assertTheDefaultBudgetEnds("i", keepLast: true, "for _ in pairs(T) do end")
    }

    func testTheDefaultBudgetEndsALoopOverRemovedHashEntries() throws {
        try assertTheDefaultBudgetEnds("i + 0.5", keepLast: true, "next(T)")
    }

    /// Full tables and tables with every other entry gone, 1,024 places each.
    func testAnOrdinaryLoopIsChargedNothing() throws {
        try withState { L in
            load(L, """
                function loop(key, every)
                  local t, n = {}, 0
                  for i = 1, 1024 do t[key(i)] = i end
                  for k in pairs(t) do n = n + 1 if n % every ~= 0 then t[k] = nil end end
                  n = 0
                  return function() for _ in pairs(t) do n = n + 1 end return n end
                end
                function index(i) return i end
                function name(i) return "k" .. i end
                """)
            for key in ["index", "name"] {
                for every in [1, 2] {
                    load(L, "f = loop(\(key), \(every))")
                    let got = armed(L, "return f()", budget: 1_000_000)
                    XCTAssertEqual(got.0, "\(1024 / every)", key)
                    XCTAssertEqual(got.1, 0, "\(key), one of \(every) is there")
                }
            }
        }
    }

    // MARK: - A stop is heard

    /// The stop is set before the call; the first look at it is due after 10,000 instructions or a million units. The
    /// loop has far fewer instructions, and `table.unpack` is a single one that walks a hundred times: both are heard
    /// by the charge alone, and the second in the middle of that one instruction.
    func testAStopIsHeardWhileNextWalks() throws {
        let stop = try XCTUnwrap(clua_stop_new())
        defer { clua_stop_free(stop) }
        try withState { L in
            load(L, Self.emptied("i") + "setmetatable(T, {__index = next})")
            for body in ["for i = 1, 100 do next(T) end", "table.unpack(T, 1, 100)"] {
                let script = "pcall(function() \(body) end) return 'went on'"
                clua_stop_set(stop, 0)
                let before = armed(L, script, budget: 10_000_000, stop: stop)
                XCTAssertEqual(before.0, "went on", body)
                XCTAssertFalse(before.2, body)
                XCTAssertGreaterThan(before.1, 26_000_000, body)
                clua_stop_set(stop, 1)
                let after = armed(L, script, budget: 10_000_000, stop: stop)
                XCTAssertEqual(after.0, "stopped by the host", body)
                XCTAssertTrue(after.2, body)
                XCTAssertLessThan(after.1, 1_100_000, body)
            }
        }
    }

    // MARK: - What next gives is the same

    /// Tables of 0 to 40 entries, and of sizes around each place where a charge falls due, in the array part, the hash
    /// part and both. What is left after some are removed comes in the order the full table had, by `next` and by
    /// `pairs`, also when the loop removes the entry it is at, or that and the one that follows.
    func testRemovedEntriesChangeNeitherOrderNorResults() throws {
        try withState { L in
            load(L, """
                local kinds = {
                  function(i) return i end,
                  function(i) return 'k' .. i end,
                  function(i) return {} end,
                  function(i) return i % 2 == 0 and i // 2 or i + 0.5 end,
                }
                local function patterns(n)
                  local p = {
                    function() return false end, function() return true end,
                    function(i) return i % 2 == 0 end, function(i) return i % 2 == 1 end,
                    function(i) return i <= n // 2 end, function(i) return i > n // 2 end,
                    function(i) return i % 3 ~= 0 end,
                  }
                  for at = 1, n, n <= 40 and 1 or n // 2 do
                    p[#p + 1] = function(i) return i ~= at end
                    p[#p + 1] = function(i) return i == at end
                  end
                  return p
                end
                local function order(t)
                  local out, k, v = {}, next(t)
                  while k ~= nil do
                    assert(rawequal(t[k], v), 'value')
                    out[#out + 1] = k
                    k, v = next(t, k)
                  end
                  assert(table.pack(next(t, out[#out])).n == 1, 'the end is one nil')
                  return out
                end
                local function same(a, b, what)
                  assert(#a == #b, what)
                  for i = 1, #a do assert(rawequal(a[i], b[i]), what) end
                end
                local function one(n, kind, gone)
                  local function filled()
                    local t = {}
                    for i = 1, n do t[kind(i)] = i end
                    local full, left = order(t), {}
                    assert(#full == n, 'full')
                    for i, k in ipairs(full) do
                      if gone(i) then t[k] = nil else left[#left + 1] = k end
                    end
                    return t, left
                  end
                  local t, left = filled()
                  same(order(t), left, 'next')
                  local seen = {}
                  for k, v in pairs(t) do assert(rawequal(t[k], v), 'value') seen[#seen + 1] = k end
                  same(seen, left, 'pairs')
                  seen = {}
                  for k in pairs(t) do
                    seen[#seen + 1] = k
                    t[k] = nil
                    if #seen % 8 == 1 then collectgarbage() end
                  end
                  same(seen, left, 'removed in the loop')
                  assert(next(t) == nil, 'empty')
                  t, left = filled()
                  local second = {}
                  for i = 1, #left, 2 do second[#second + 1] = left[i] end
                  seen = {}
                  for k in pairs(t) do
                    seen[#seen + 1] = k
                    t[k] = nil
                    local after = left[2 * #seen]
                    if after ~= nil then t[after] = nil end
                  end
                  same(seen, second, 'the next one removed in the loop')
                end
                function all(from, to)
                  for n = from, to do
                    for _, kind in ipairs(kinds) do
                      for _, gone in ipairs(patterns(n)) do one(n, kind, gone) end
                    end
                  end
                  return 'same'
                end
                """)
            for (from, to) in [(0, 40), (62, 67), (126, 131), (190, 195), (255, 258)] {
                let got = armed(L, "return all(\(from), \(to))", budget: 2_000_000_000)
                XCTAssertEqual(got.0, "same", "\(from) to \(to)")
            }
        }
    }

    func testAnUnknownKeyIsTheSameError() throws {
        try withState { L in
            load(L, """
                function try(n, key)
                  local t = {}
                  for i = 1, n do t[i] = i t['k' .. i] = i end
                  local _, full = pcall(next, t, key)
                  for k in pairs(t) do t[k] = nil end
                  local _, empty = pcall(next, t, key)
                  return full .. '|' .. empty
                end
                """)
            for n in [0, 1, 40, 300] {
                for key in ["'none'", "1000000", "0.5", "{}", "true"] {
                    let got = armed(L, "return try(\(n), \(key))", budget: 1_000_000)
                    XCTAssertEqual(got.0, "invalid key to 'next'|invalid key to 'next'", "\(n) \(key)")
                    XCTAssertFalse(got.2)
                }
            }
        }
    }

    // MARK: - Host functions

    /// A host function must never be unwound: its own walks are not charged and never raise.
    func testAHostFunctionWalksAScriptsTableAsBefore() throws {
        try withState { L in
            load(L, Self.emptied("i + 0.5"))
            lua_pushnil(L)
            lua_pushnil(L)
            clua_pushhostfunction(L) { L in
                guard let L else { return 0 }
                var found: lua_Integer = 0
                for _ in 1...100 {
                    lua_pushnil(L)
                    while lua_next(L, 1) != 0 {
                        found += 1
                        clua_pop(L, 1)
                    }
                }
                lua_pushinteger(L, found)
                return 1
            }
            lua_setglobal(L, "host")
            // Charged, the 100 walks were 26 million units; the budget is 5 million.
            let (text, work, over) = armed(L, "return host(T)", budget: 100_000)
            XCTAssertEqual(text, "0")
            XCTAssertLessThan(work, 100_000)
            XCTAssertFalse(over)
            XCTAssertTrue(armed(L, "for i = 1, 100 do next(T) end", budget: 100_000).2, "the script's own walks are")
        }
    }

    func testATableWithRemovedEntriesIsTheSameJSON() throws {
        let lua = try LuaRuntime()
        lua.register("json") { rt in rt.push(rt.encodeJSON(at: 1)); return 1 }
        try lua.run("""
            local function left(from, to)
              local t = {}
              for i = 1, 300 do t[i] = i end
              for i = 1, 300 do if i < from or i > to then t[i] = nil end end
              return json(t)
            end
            function none() return left(1, 0) end
            function last() return left(300, 300) end
            function first() return left(1, 3) end
            """)
        XCTAssertEqual(call(lua, "none"), "{}")
        XCTAssertEqual(call(lua, "last"), "{\"300\":300}")
        XCTAssertEqual(call(lua, "first"), "[1,2,3]")
    }
}
