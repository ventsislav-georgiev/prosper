import CLua
import Foundation
import XCTest
@testable import LuaRuntime

/// #3553: keys that all begin their search at one place of a table make one long chain. Each read or write of such a key
/// walks it, and nothing was charged; a table that grew to one chain did so in seconds, within one instruction. And an
/// error text looks for the name of a function in the tables of the libraries, however many entries a script put there.
/// Now long walks are charged, and growing takes none. Every script here ends by itself, also without the charge.
final class LuaKeyWorkTests: XCTestCase {

    private static let spent = "execution budget exceeded"

    /// `C` has 33,000 entries in 65,536 places, all on one chain: each key is a multiple of 65,535. `far` would be on it
    /// too, and is not there: a read of it walks the whole chain.
    private static let chain = """
        C = {} for i = 1, 33000 do C[i * 65535] = i end
        far = 65535 * 1048576

        """

    /// `#X` is 1, after a walk over 33,000 entries: whether `X[2]` is there. `table.unpack(X, i)` gives nothing for an
    /// `i` above 1, after the same walk. So each of these metamethods is a short call with much work.
    private static let slowLength = """
        X = {'5'} for i = 1, 33000 do X[2 + i * 65535] = i end
        local u = table.unpack
        setmetatable(X, {__index = u, __newindex = u, __concat = u, __tostring = u})

        """

    /// `same(first, make)`: 100 texts of `make(i)` that begin their search at the same place as `first` in a table of 128
    /// places, which `empty()` makes. A number q below 127 lies at place q, and `next` gives what comes first: so it tells
    /// whether a text lies behind it.
    private static let sameHash = """
        empty = load('return {' .. ('x = nil,'):rep(128) .. '}')
        local function behind(s, q) local t = empty() t[s] = 1 t[q] = 1 return next(t) == q end
        function same(first, make)
          local p = 0
          while p < 127 and behind(first, p) do p = p + 1 end
          local found, i = {}, 0
          while #found < 100 do
            i = i + 1
            local s = make(i)
            if (p == 0 or behind(s, p - 1)) and (p == 127 or not behind(s, p)) then found[#found + 1] = s end
          end
          return found
        end

        """

    /// `errors(n)` makes `n` error texts for a function that no library table holds any more, so that each search goes to
    /// the end: the tables come in no fixed order, and a name found early makes a short walk.
    private static let nameless = """
        local c = table.concat table.concat = nil
        function errors(n) for i = 1, n do pcall(c) end end

        """

    private func withState(_ body: (OpaquePointer) throws -> Void) throws {
        let L = try XCTUnwrap(clua_newstate(64 << 20))
        defer { clua_close(L) }
        luaL_requiref(L, "_G", luaopen_base, 1)
        luaL_requiref(L, "table", luaopen_table, 1)
        luaL_requiref(L, "string", luaopen_string, 1)
        lua_settop(L, 0)
        try body(L)
    }

    private func load(_ L: OpaquePointer, _ source: String, line: UInt = #line) {
        XCTAssertEqual(luaL_loadstring(L, source), LUA_OK, line: line)
        XCTAssertEqual(clua_pcall(L, 0, 0, 0), LUA_OK, line: line)
        lua_settop(L, 0)
    }

    /// Runs `source` as an armed call: its text (a result or an error), what was charged, and whether the call is over.
    private func armed(_ L: OpaquePointer, _ source: String, budget: Int32, stop: OpaquePointer? = nil) -> (text: String, work: Int, over: Bool) {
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

    /// With a large budget `script` comes to its end and is charged at least `work`; with a small one (five million
    /// units unless said otherwise) the budget ends it soon after that.
    private func assertTheBudgetEnds(_ L: OpaquePointer, _ script: String, work: Int, budget: Int32 = 100_000, line: UInt = #line) {
        let whole = armed(L, "pcall(function() \(script) end) return 'went on'", budget: 20_000_000)
        XCTAssertEqual(whole.text, "went on", line: line)
        XCTAssertFalse(whole.over, line: line)
        XCTAssertGreaterThan(whole.work, work, line: line)
        let small = armed(L, "pcall(function() \(script) end) return 'went on'", budget: budget)
        XCTAssertEqual(small.text, Self.spent, line: line)
        XCTAssertTrue(small.over, line: line)
        XCTAssertLessThan(small.work, Int(budget) * 50 + 200_000, line: line)
        XCTAssertEqual(armed(L, "return 'ran'", budget: 1000).text, "ran", "the next call has a budget of its own", line: line)
    }

    // MARK: - Long chains

    func testTheBudgetEndsReadsOfAKeyOnALongChain() throws {
        try withState { L in
            load(L, Self.chain)
            assertTheBudgetEnds(L, "for i = 1, 1000 do local x = C[far] end", work: 30_000_000)
            assertTheBudgetEnds(L, "for i = 1, 1000 do local x = rawget(C, far) end", work: 30_000_000)
            assertTheBudgetEnds(L, "for k in next, C do end", work: 100_000_000)
        }
    }

    func testTheBudgetEndsWritesOfNewKeysOnALongChain() throws {
        try withState { L in
            load(L, Self.chain)
            assertTheBudgetEnds(L, "for i = 1, 1000 do C[far + 65535 * i] = nil end", work: 30_000_000)
            assertTheBudgetEnds(L, "C = {} for i = 1, 36000 do C[i * 65535] = i end", work: 100_000_000)
        }
    }

    /// Decimals, whose place comes from another rule.
    func testTheBudgetEndsReadsOfADecimalOnALongChain() throws {
        try withState { L in
            // The place of x is (x scaled to 2^31 + its exponent) % 255: these are 255 apart, in 256 places.
            load(L, """
                D = {} local n = 0
                for i = 1, 200 do D[(0x40000001 + i * 255 * 2) / 0x80000000] = i end
                absent = (0x40000001 + 1000 * 255 * 2) / 0x80000000
                """)
            assertTheBudgetEnds(L, "for i = 1, 50000 do local x = D[absent] end", work: 6_000_000)
        }
    }

    /// Each of these keys belongs to a place that an entry of the chain took while it was free. That entry moves away,
    /// and the walk to the one before it is as long as the chain.
    func testTheWalkToThePreviousEntryIsCharged() throws {
        try withState { L in
            load(L, Self.chain)
            let got = armed(L, "for p = 65534, 63535, -1 do C[65535 * 2000000 + p] = p end return 'went on'", budget: 20_000_000)
            XCTAssertEqual(got.text, "went on")
            XCTAssertGreaterThan(got.work, 50_000_000)
        }
    }

    /// 32,768 entries lie in as many places without a chain. The next one doubles the table, and there all are on one
    /// chain: one instruction, which took a second.
    func testATableGrowsToOneChainWithoutAWalk() throws {
        try withState { L in
            load(L, "C = {} for i = 1, 32768 do C[i * 65535] = i end")
            let got = armed(L, "C[32769 * 65535] = 32769 return 'grown'", budget: 20_000_000)
            XCTAssertEqual(got.text, "grown")
            XCTAssertLessThan(got.work, 1_000_000)
            load(L, """
                local n = 0
                for k, v in pairs(C) do assert(k == v * 65535) n = n + 1 end
                assert(n == 32769)
                for i = 1, 32769, 97 do assert(C[i * 65535] == i) end
                """)
        }
    }

    /// Short and long texts with one hash. A long text is compared whole at each step, so its length counts.
    func testTextsOfOneHashAreCharged() throws {
        try withState { L in
            load(L, Self.sameHash + """
                function fill(first, make)
                  local t = empty()
                  for i, s in ipairs(same(first, make)) do t[s] = i end
                  return t
                end
                S = fill('first', function(i) return 'k' .. i end)
                long = ('x'):rep(320)
                G = fill(long, function(i) return ('y'):rep(310) .. ('%010d'):format(i) end)
                """)
            let short = armed(L, "for i = 1, 100 do assert(S.first == nil) end return 'absent'", budget: 1_000_000)
            XCTAssertEqual(short.text, "absent")
            XCTAssertGreaterThanOrEqual(short.work, 9_000)
            let long = armed(L, "for i = 1, 100 do assert(G[long] == nil) end return 'absent'", budget: 1_000_000)
            XCTAssertEqual(long.text, "absent")
            XCTAssertGreaterThanOrEqual(long.work, 150_000)
        }
    }

    // MARK: - Much work inside one instruction

    /// `table.unpack` and `table.move` ask the metamethod 5,000 times, `..` with 181 values 180 times and
    /// `string.format` 200 times: the end comes in the middle, not after the last one.
    func testTheEndComesInTheMiddleOfOneInstruction() throws {
        try withState { L in
            load(L, Self.slowLength + """
                join = load('local x = X return ' .. ('x .. '):rep(180) .. '5')
                A = {} for i = 1, 200 do A[i] = X end
                F = ('%s'):rep(200)
                """)
            XCTAssertEqual(armed(L, "return string.format('%s', X)", budget: 1_000_000).text, "5")
            assertTheBudgetEnds(L, "table.unpack(X, 3, 5000)", work: 100_000_000)
            assertTheBudgetEnds(L, "table.move({}, 3, 5000, 3, X)", work: 100_000_000)
            assertTheBudgetEnds(L, "join()", work: 2_500_000, budget: 10_000)
            assertTheBudgetEnds(L, "string.format(F, table.unpack(A))", work: 6_000_000, budget: 10_000)
        }
    }

    /// As above, with metamethods and a name that charge the walk alone and never raise: `rawget` gives the key back, from
    /// the far end of the chain, and `%s` looks for `__name` behind 100 texts of its hash.
    func testTheEndComesInTheMiddleAlsoWithoutAChargeThatRaises() throws {
        try withState { L in
            load(L, """
                C = {} for i = 1, 33000 do C[i * 65535] = i * 65535 end
                setmetatable(C, {__concat = rawget})
                join = load('local x = C return ' .. ('x .. '):rep(180) .. '131070')
                """)
            assertTheBudgetEnds(L, "join()", work: 5_000_000, budget: 10_000)
            load(L, Self.sameHash + """
                M = empty()
                local s = same('__name', function(i) return 'k' .. i end)
                M[s[1]] = 1 M.__name = 'name'
                for i = 2, 100 do M[s[i]] = i end
                A = {} for i = 1, 200 do A[i] = setmetatable({}, M) end
                F = ('%s'):rep(200)
                """)
            let script = "pcall(string.format, F, table.unpack(A)) return 'went on'"
            let whole = armed(L, script, budget: 1_000_000)
            XCTAssertEqual(whole.text, "went on")
            XCTAssertGreaterThan(whole.work, 15_000)
            let small = armed(L, script, budget: 100)
            XCTAssertEqual(small.text, Self.spent)
            XCTAssertLessThan(small.work, 6_000)
        }
    }

    /// The constants of a text are kept in a table while it is read.
    func testTheEndComesWhileATextIsLoaded() throws {
        try withState { L in
            load(L, """
                local s = {'local x '} for i = 2, 34000 do s[i] = 'x=' .. i * 65535 end
                S = table.concat(s, ' ')
                """)
            assertTheBudgetEnds(L, "load(S)", work: 30_000_000, budget: 200_000)
        }
    }

    // MARK: - A stop is heard

    /// The stop is set before the call; the first look at it is due after 10,000 instructions or a million units. Each
    /// of these has far fewer instructions, so the charge alone hears it.
    func testAStopIsHeardDuringLongWalks() throws {
        let stop = try XCTUnwrap(clua_stop_new())
        defer { clua_stop_free(stop) }
        try withState { L in
            load(L, Self.chain + Self.slowLength + Self.nameless + "for i = 1, 50000 do table[i + 0.5] = i end")
            for body in ["for i = 1, 200 do local x = C[far] end", "table.unpack(X, 3, 300)",
                         "errors(20)"] {
                let script = "pcall(function() \(body) end) return 'went on'"
                clua_stop_set(stop, 0)
                let before = armed(L, script, budget: 10_000_000, stop: stop)
                XCTAssertEqual(before.text, "went on", body)
                XCTAssertGreaterThan(before.work, 5_000_000, body)
                clua_stop_set(stop, 1)
                let after = armed(L, script, budget: 10_000_000, stop: stop)
                XCTAssertEqual(after.text, "stopped by the host", body)
                XCTAssertTrue(after.over, body)
                XCTAssertLessThan(after.work, 1_200_000, body)
            }
        }
    }

    // MARK: - The name in an error text

    func testTheBudgetEndsErrorTextsThatSearchALargeTable() throws {
        try withState { L in
            load(L, Self.nameless + "for i = 1, 100000 do table[i + 0.5] = i end")
            assertTheBudgetEnds(L, "errors(30)", work: 25_000_000)
        }
    }

    /// The same search over one long chain: each step of it walks to where it was. The end comes in the middle.
    func testTheBudgetEndsOneErrorTextThatSearchesALongChain() throws {
        try withState { L in
            load(L, Self.nameless + "for i = 1, 33000 do table[i * 65535] = i end")
            assertTheBudgetEnds(L, "errors(1)", work: 100_000_000)
        }
    }

    func testAnErrorTextKeepsItsName() throws {
        try withState { L in
            let concat = "bad argument #1 to 'table.concat' (table expected, got no value)"
            let rep = "bad argument #1 to 'string.rep' (string expected, got no value)"
            for (source, text) in [("table.concat", concat), ("string.rep", rep)] {
                let got = armed(L, "return select(2, pcall(\(source)))", budget: 100_000)
                XCTAssertEqual(got.text, text)
                XCTAssertEqual(got.work, 0, "an ordinary search is charged nothing")
            }
            load(L, "for i = 1, 50000 do table[i + 0.5] = i end")
            XCTAssertEqual(armed(L, "return select(2, pcall(table.concat))", budget: 100_000).text, concat)
        }
    }

    // MARK: - Ordinary tables

    /// Reads, writes, absent keys and growth of tables with whole numbers, texts, decimals and tables as keys.
    func testOrdinaryTablesAreChargedNothing() throws {
        try withState { L in
            load(L, """
                keys = {
                  function(i) return i * 10 end, function(i) return 'k' .. i end, function(i) return i + 0.5 end,
                  function(i) return -i end, function(i) return i << 32 end, function(i) return {} end,
                  function(i) return ('long'):rep(20) .. i end,
                }
                function use(kind, n)
                  local k, other, t = {}, {}, {}
                  for i = 1, n do k[i] = keys[kind](i) other[i] = keys[kind](n + i) end
                  return function()
                    for i = 1, n do t[k[i]] = i end
                    for i = 1, n do assert(t[k[i]] == i) assert(t[other[i]] == nil) end
                    return 'ran'
                  end
                end
                """)
            for kind in 1...7 {
                // 60 entries: no allocation here is large enough to be charged, so 0 is the chains' share alone.
                load(L, "f = use(\(kind), 60)")
                let small = armed(L, "return f()", budget: 10_000_000)
                XCTAssertEqual(small.text, "ran", "kind \(kind)")
                if kind != 7 { XCTAssertEqual(small.work, 0, "kind \(kind)") } // a long text is charged when first hashed
                // The second run allocates nothing: every key is there.
                load(L, "f = use(\(kind), 20000) f()")
                let large = armed(L, "return f()", budget: 10_000_000)
                XCTAssertEqual(large.text, "ran", "kind \(kind)")
                XCTAssertEqual(large.work, 0, "kind \(kind)")
            }
        }
    }

    /// Tables of many sizes, filled, partly emptied and filled again, so that they grow and shrink in both parts: after
    /// each round every key gives its value, by a read and by `pairs`, and the removed ones give nil.
    func testTablesKeepTheirEntriesWhenTheyGrowAndShrink() throws {
        try withState { L in
            load(L, """
                local kinds = {
                  function(i) return i end,
                  function(i) return i * 255 end,
                  function(i) return i % 2 == 0 and i * 4095 or i end,
                  function(i) return 'k' .. i end,
                  function(i) return i + 0.5 end,
                  function(i) return {} end,
                  function(i) return i % 3 == 0 and -i or i % 3 == 1 and i or ('long'):rep(20) .. i end,
                  function(i) return i == 1 and true or i == 2 and false or i * 65535 end,
                }
                local function check(t, k, there)
                  local n, seen = 0, 0
                  for i = 1, #k do
                    if there[i] then n = n + 1 assert(t[k[i]] == i, 'read') else assert(t[k[i]] == nil, 'gone') end
                  end
                  for key, i in pairs(t) do seen = seen + 1 assert(there[i] and rawequal(k[i], key), 'pairs') end
                  assert(n == seen, 'count')
                end
                function all(n)
                  for _, kind in ipairs(kinds) do
                    for step = 1, 4 do
                      local t, k, there = {}, {}, {}
                      for i = 1, n do k[i] = kind(i) end
                      local function put(i) t[k[i]] = i there[i] = true end
                      if step % 2 == 0 then for i = n, 1, -1 do put(i) end else for i = 1, n do put(i) end end
                      check(t, k, there)
                      for i = 1, n do if i % (step * 3) ~= 0 then t[k[i]] = nil there[i] = nil end end
                      check(t, k, there)
                      for i = 1, n do                        -- new keys: the table is laid out again
                        k[n + i] = 'new' .. i
                        put(n + i)
                      end
                      check(t, k, there)
                      for i = n, 1, -1 do put(i) end
                      collectgarbage()
                      check(t, k, there)
                    end
                  end
                  return 'same'
                end
                """)
            for n in [0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 33, 64, 65, 100, 128, 129, 255, 257, 1000, 4097] {
                XCTAssertEqual(armed(L, "return all(\(n))", budget: 2_000_000_000).text, "same", "\(n) entries")
            }
        }
    }

    // MARK: - Host functions

    /// A host function must never be unwound: its own reads are not charged and never raise.
    func testAHostFunctionReadsALongChainAsBefore() throws {
        try withState { L in
            load(L, Self.chain)
            lua_pushnil(L)
            lua_pushnil(L)
            clua_pushhostfunction(L) { L in
                guard let L else { return 0 }
                for _ in 1...100 {
                    lua_rawgeti(L, 1, 65535 * 1_048_576)
                    clua_pop(L, 1)
                }
                lua_pushinteger(L, 7)
                return 1
            }
            lua_setglobal(L, "host")
            // Charged, the 100 reads were 3.3 million units; the budget is 500,000.
            let got = armed(L, "return host(C)", budget: 10_000)
            XCTAssertEqual(got.text, "7")
            XCTAssertEqual(got.work, 0)
            XCTAssertFalse(got.over)
        }
    }
}
