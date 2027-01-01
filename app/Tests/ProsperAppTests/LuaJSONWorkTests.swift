import CLua
import Darwin
import Foundation
import XCTest
@testable import LuaRuntime

/// #3572: JSON takes work in line with its size, whatever a table or a text holds, from the budget and the memory of the
/// running call. A table is walked by its places and not by its keys, which may all lie on one chain; a text is charged
/// before it is read, its objects never become dictionaries of Foundation, and texts of one hash are charged too.
/// Work is counted in instructions of this process or in charged units, never by a clock.
final class LuaJSONWorkTests: XCTestCase {

    private static let spent = "threw runtime(\"execution budget exceeded\")"
    private static let noMemory = "threw runtime(\"not enough memory\")"

    private final class Seen {
        /// Whether `parse` gave the script a value, and what the runtime's memory grew by at most meanwhile.
        var gave: [Bool] = [], grew: [Int] = []
        var instructions: [UInt64] = []
        var written: [String] = []
    }

    /// `json(v)` and `parse(s)` are the two host functions; `text()` gives `given`; `before` runs ahead of each.
    private func runtime(_ seen: Seen, given: String = "", memory: Int = LuaRuntime.defaultMemoryLimit,
                         stop: LuaStop? = nil, before: @escaping () -> Void = {}, _ script: String = "") throws -> LuaRuntime {
        let lua = try LuaRuntime(memoryLimit: memory, stop: stop)
        lua.register("json") { rt in
            before()
            let start = Self.instructions()
            let text = rt.encodeJSON(at: 1)
            seen.instructions.append(Self.instructions() - start)
            seen.written.append(text.utf8.count <= 100 ? text : "\(text.utf8.count) bytes")
            rt.push(text)
            return 1
        }
        lua.register("parse") { rt in
            before()
            let start = Self.instructions(), held = rt.memoryInUse
            rt.pushJSON(text: rt.stringArgument(1) ?? "")
            seen.instructions.append(Self.instructions() - start)
            seen.gave.append(rt.boolArgument(-1) ?? false)
            seen.grew.append(rt.memoryInUse - held)
            return 1
        }
        lua.register("text") { rt in rt.push(given); return 1 }
        try lua.run("""
            function fine() return json(parse('[1,"two"]')) end
            function kind() return type(parse(text())) end
            function again() return json(parse(text())) end

            """ + script)
        return lua
    }

    private func call(_ lua: LuaRuntime, _ name: String, budget: Int32? = nil) -> String {
        do { return try lua.callGlobal(name, budget: budget) ?? "nil" } catch { return "threw \(error)" }
    }

    private static func instructions() -> UInt64 {
        var usage = rusage_info_v4()
        let got = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return got == 0 ? usage.ri_instructions : 0
    }

    private func skipWithoutACounter() throws {
        if Self.instructions() == 0 { throw XCTSkip("this Mac does not count instructions") }
    }

    private func list(_ item: String, _ n: Int) -> String { "[" + Array(repeating: item, count: n).joined(separator: ",") + "]" }

    private func withState(_ body: (OpaquePointer) throws -> Void) throws {
        let L = try XCTUnwrap(clua_newstate(256 << 20))
        defer { clua_close(L) }
        luaL_requiref(L, "_G", luaopen_base, 1)
        luaL_requiref(L, "table", luaopen_table, 1)
        luaL_requiref(L, "string", luaopen_string, 1)
        lua_settop(L, 0)
        try body(L)
    }

    // MARK: - Encode: by places

    /// The second table is an array to the encoder (`#` is 32,768, and so many entries it has), nearly all of it gaps:
    /// each number that is not there would be searched on the chain.
    func testOneLongChainEncodesInLinearWork() throws {
        try skipWithoutACounter()
        let seen = Seen()
        let lua = try runtime(seen, """
            plain, chain, gaps = {}, {}, {}
            for i = 1, 33000 do plain[i * 65536 + i] = i end
            for i = 1, 33000 do chain[i * 65535] = i end
            for i = 1, 32752 do gaps[i * 65535] = i end
            for i = 0, 15 do gaps[1 << i] = i end
            function f() return #json(plain) .. ' ' .. #json(chain) .. ' ' .. #gaps .. ' ' .. json(gaps):sub(1, 20) end
            """)
        let got = call(lua, "f")
        XCTAssertTrue(got.hasSuffix(" 32768 [0,1,null,2,null,nul"), got)
        guard seen.instructions.count == 3 else { return XCTFail("\(seen.instructions)") }
        XCTAssertLessThan(seen.instructions[1], seen.instructions[0] * 3)
        XCTAssertLessThan(seen.instructions[2], seen.instructions[0] * 3)
    }

    func testAStopIsHeardInTheMiddleOfALongChain() throws {
        let stop = LuaStop(), seen = Seen()
        let lua = try runtime(seen, stop: stop, before: { stop.stop() }, """
            local t = {}
            for i = 1, 33000 do t[i * 65535] = i end
            function f() return json(t) end
            """)
        XCTAssertEqual(call(lua, "f"), "threw stopped")
        XCTAssertEqual(seen.written, ["null"], "the walk ended, not only the call after it")
    }

    /// The same entries in the same order as `lua_next` gives them, so what is written stays as it was.
    func testAWalkByPlacesGivesWhatNextGives() throws {
        let tables = [
            "{}", "{1, 2, 3}", "{a = 1, b = 2, c = {}}", "{1, 2, x = 3, [1.5] = 4, [true] = 5}", "{1, nil, 3, nil, 5}",
            "(function() local t = {} for i = 1, 1000 do t[i] = i end for i = 1, 1000, 3 do t[i] = nil end return t end)()",
            "(function() local t = {} for i = 1, 1000 do t['k' .. i] = i end for i = 1, 999 do t['k' .. i] = nil end return t end)()",
            "(function() local t = {} for i = 1, 500 do t[i] = i t[-i] = i t[i + 0.5] = i t['k' .. i] = i end return t end)()",
            "(function() local t = {} for i = 1, 300 do t[i * 65535] = i end return t end)()",
        ]
        try withState { L in
            for source in tables {
                XCTAssertEqual(luaL_loadstring(L, "return " + source), LUA_OK, source)
                XCTAssertEqual(clua_pcall(L, 0, 1, 0), LUA_OK, source)
                var place = 0, n = 0
                lua_pushnil(L)   // 1: the table, 2: the key of `next`
                while lua_next(L, 1) != 0 {
                    n += 1
                    place = clua_table_next(L, 1, place)
                    guard place != 0, lua_gettop(L) == 5 else { XCTFail("ends early: \(source)"); break }
                    XCTAssertEqual(lua_rawequal(L, 2, 4), 1, source)
                    XCTAssertEqual(lua_rawequal(L, 3, 5), 1, source)
                    lua_settop(L, 2)
                }
                XCTAssertEqual(clua_table_next(L, 1, place), 0, source)
                XCTAssertEqual(clua_table_count(L, 1), n, source)
                lua_settop(L, 0)
            }
            lua_pushinteger(L, 1)
            XCTAssertEqual(clua_table_next(L, 1, 0), 0, "no table")
            XCTAssertEqual(clua_table_count(L, 1), 0)
        }
    }

    func testTablesGiveTheSameJSON() throws {
        let rows: [(String, String)] = [
            ("{1, 2, nil, 4}", #"{"1":1,"2":2,"4":4}"#),
            ("(function() local t = {} t.x = 5 t[1] = 1 t[2] = 2 t[4] = 4 return t end)()", "[1,2,null,4]"),
            ("{[1] = 'a', [1.5] = 'b'}", #"{"1":"a","1.5":"b"}"#),
            ("{[2^53] = 1}", #"{"9007199254740992":1}"#),
            ("{1, 2, x = {y = {3, {}}}}", #"{"1":1,"2":2,"x":{"y":[3,{}]}}"#),
            ("(function() local t = {} for i = 1, 9 do t[i] = i end for i = 4, 9 do t[i] = nil end return t end)()", "[1,2,3]"),
            ("(function() local t = {} for i = 9, 1, -1 do t[i] = i end return t end)()", "[1,2,3,4,5,6,7,8,9]"),
            ("{[true] = 1}", #"{"":1}"#),
        ]
        for (source, expected) in rows {
            let lua = try runtime(Seen(), "function f() return json(\(source)) end")
            let got = call(lua, "f")
            if got.hasPrefix("[") { XCTAssertEqual(got, expected, source) }
            XCTAssertEqual(try object(got), try object(expected), source)   // the entries of an object have no order
        }
    }

    /// A number key becomes its text on the way; the table keeps the number.
    func testKeysStayWhatTheyAre() throws {
        let lua = try runtime(Seen(), """
            local t = {[10] = 'a', [1.5] = 'b'}
            function f() json(t) for k in pairs(t) do if type(k) ~= 'number' then return type(k) end end return t[10] .. t[1.5] end
            """)
        XCTAssertEqual(call(lua, "f"), "ab")
    }

    private func object(_ text: String) throws -> NSObject? {
        try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) as? NSObject
    }

    // MARK: - Decode: the same values

    func testATextGivesTheSameValue() throws {
        let rows: [(String, String)] = [
            (#"{"a":1,"b":[1,2,{"c":{}}],"d":{"e":[[]]}}"#, #"{"a":1,"b":[1,2,{"c":{}}],"d":{"e":[{}]}}"#),
            (#"{"a":1,"a":2}"#, #"{"a":1}"#), (#"{"a":null,"a":2}"#, "{}"), (#"{"a":1,"\u0061":null}"#, #"{"a":1}"#),
            ("[1,null,2,null]", "[1,2]"), (#"{"a":null,"b":1}"#, #"{"b":1}"#), ("[[1,null],null,{\"a\":[null,3]}]", #"[[1],{"a":[3]}]"#),
            (#"{"a,:{}[]\"":"}{][:,"}"#, #"{"a,:{}[]\"":"}{][:,"}"#), (#" { "a" : [ 1 , 2 ] , } "#, #"{"a":[1,2]}"#),
            (#"{"":{"":1}}"#, #"{"":{"":1}}"#), ("[1.5,-2,1e3,true,false,9007199254740993]", "[1.5,-2,1000,true,false,9007199254740993]"),
            (#""\u00e9\ud83d\ude00\n""#, #""é😀\n""#), ("7", "7"), ("true", "true"), ("null", "null"), ("[]", "{}"),
        ]
        for (text, expected) in rows {
            let lua = try runtime(Seen(), given: text)
            XCTAssertEqual(try object(call(lua, "again")), try object(expected), text)
        }
    }

    func testAMalformedTextIsNil() throws {
        for text in ["", " ", "{", "[", "}", "]", "[1", #"{"a":1"#, #"{"a"}"#, #"{"a",1}"#, #"["a":1]"#, "{1:2}", "{[]:1}", #"{"a":1]"#,
                     "[1}", #"{"a":}"#, #"{"a":1:2}"#, #"{"a":1 "b":2}"#, #"{"a" "b":1}"#, "{,}", #"{"a":1,,"b":2}"#, #"{"a",}"#, #""a"#,
                     #""a\"#, #""\u""#, "[1] 2", "1 2", "1,2", #""a":1"#, "nil", "[1,2]]", #"{"a":{"b"}}"#] {
            let seen = Seen(), lua = try runtime(seen, given: text)
            XCTAssertNil(try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) as? NSObject, text)
            XCTAssertEqual(call(lua, "kind"), "nil", text)
            XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#, text)
        }
        let lua = try runtime(Seen(), "function none() return type(parse()) end function wrong() return type(parse({})) end")
        XCTAssertEqual(call(lua, "none"), "nil")
        XCTAssertEqual(call(lua, "wrong"), "nil")
    }

    func testADeepTextIsNilAndNeverACrash() throws {
        for (open, close) in [("[", "]"), (#"{"a":"#, "}")] {
            for (levels, kind) in [(255, "table"), (257, "table"), (512, "table"), (513, "nil"), (10_000, "nil"), (1_000_000, "nil")] {
                let inner = open == "[" ? "" : "1"
                let text = String(repeating: open, count: levels) + inner + String(repeating: close, count: levels)
                let lua = try runtime(Seen(), given: text)
                XCTAssertEqual(call(lua, "kind"), kind, "\(levels) \(open)")
                XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#, "\(levels) \(open)")
            }
        }
        let lua = try runtime(Seen(), given: String(repeating: "[", count: 10_000))
        XCTAssertEqual(call(lua, "kind"), "nil")
    }

    /// Below 256 levels nothing is built, and what comes before and after it keeps its shape.
    func testWhatIsLeftOutTakesNoShapeFromTheRest() throws {
        let deep = String(repeating: "[", count: 300) + #"{"x":[{}]}"# + String(repeating: "]", count: 300)
        let lua = try runtime(Seen(), given: #"[{"a":[1]},\#(deep),{"b":{"c":2}}]"#,
                              "function f() local t = parse(text()) return json({t[1], t[3]}) end")
        XCTAssertEqual(call(lua, "f"), #"[{"a":[1]},{"b":{"c":2}}]"#)
    }

    // MARK: - Decode: the running call

    /// Keys of 200 letters that differ in the middle only have one hash in Foundation: as a dictionary of it, 8,000 of
    /// them cost 120 times what others do.
    func testKeysOfOneHashAreReadInLinearWork() throws {
        try skipWithoutACounter()
        func object(_ key: (String) -> String) -> String {
            "{" + (0..<8000).map { i in "\"" + key(String(100_000_000 + i)) + "\":1" }.joined(separator: ",") + "}"
        }
        let x = { String(repeating: "x", count: $0) }
        var took: [UInt64] = []
        for text in [object { $0 + x(200) }, object { x(40) + $0 + x(160) }] {
            let seen = Seen(), lua = try runtime(seen, given: text)
            XCTAssertEqual(call(lua, "kind"), "table")
            took.append(seen.instructions.last ?? 0)
        }
        guard took.count == 2 else { return XCTFail("\(took)") }
        XCTAssertLessThan(took[1], took[0] * 3)
    }

    /// A megabyte each, of the kinds that take the longest: with a small budget none is read, with a middle one those of
    /// many values end while they are built, and the default one is enough for all.
    func testATextTakesFromTheBudget() throws {
        let million = 1_000_000
        let texts: [(String, String, Bool)] = [
            ("one text", "\"" + String(repeating: "a", count: million) + "\"", false),
            ("escapes", "\"" + String(repeating: "\\u00e9", count: million / 6) + "\"", false),
            ("numbers", list("1", million / 2), true), ("decimals", list("1.5", million / 4), true),
            ("empty arrays", list("[]", million / 3), true), ("small arrays", list("[1]", million / 4), true),
            ("objects", list(#"{"a":1}"#, million / 8), true),
            ("nested", list(String(repeating: "[", count: 200) + String(repeating: "]", count: 200), million / 401), true),
        ]
        for (name, text, many) in texts {
            let seen = Seen(), lua = try runtime(seen, given: text)
            XCTAssertEqual(call(lua, "kind", budget: 50_000), Self.spent, name)
            XCTAssertEqual(call(lua, "kind", budget: 120_000), many ? Self.spent : "string", name)
            XCTAssertEqual(call(lua, "kind"), many ? "table" : "string", name)
            XCTAssertEqual(seen.gave, [false, !many, true], name)
            guard seen.grew.count == 3 else { return XCTFail(name) }
            XCTAssertEqual(seen.grew[0], 0, "\(name): nothing was built")
            XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#, name)
        }
    }

    /// 2 MB of empty arrays are 44 MB in Lua. They are refused before one is built.
    func testAValueThatCannotFitIsRefusedBeforeTheWork() throws {
        let seen = Seen(), lua = try runtime(seen, given: list("[]", 700_000), memory: 32 << 20)
        XCTAssertEqual(call(lua, "kind"), Self.noMemory)
        XCTAssertEqual(seen.gave, [false])
        XCTAssertEqual(seen.grew, [0])
        XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#)
    }

    /// What is refused is never more than the value takes, so nothing that fitted before is refused.
    func testTheRoomIsNeverMoreThanTheValueTakes() throws {
        let long = String(repeating: "é\\u00e9\\n", count: 20)
        for text in [list("[]", 10_000), list("1", 10_000), list("null", 10_000), list(#"{"a":1,"b":null,"c":[1,2]}"#, 3000),
                     list("\"\(long)\"", 3000), list(#"{"\#(long)":"\#(long)"}"#, 3000), list("\"" + String(repeating: "\\u0041", count: 41) + "\"", 3000),
                     "{" + (0..<10_000).map { "\"k\($0)\":{}" }.joined(separator: ",") + "}"] {
            var bytes = text.utf8.map { CChar(bitPattern: $0) }, kinds = [UInt8](repeating: 0, count: text.utf8.count / 2 + 1)
            var count = 0, room = 0
            XCTAssertEqual(clua_json_flatten(&bytes, bytes.count, &kinds, &count, &room), 1)
            let seen = Seen(), lua = try runtime(seen, given: text)
            XCTAssertEqual(call(lua, "kind"), "table")
            XCTAssertGreaterThan(room, 0)
            XCTAssertLessThanOrEqual(room, (seen.grew.last ?? 0) + 32_000, String(text.prefix(40)))   // a collection may run meanwhile
        }
    }

    func testAStopIsHeardBetweenTwoValues() throws {
        let stop = LuaStop(), seen = Seen()
        let lua = try runtime(seen, given: list("[]", 50_000), stop: stop, before: { stop.stop() })
        XCTAssertEqual(call(lua, "kind"), "threw stopped")
        XCTAssertEqual(seen.gave, [false], "the work ended, not only the call after it")
        XCTAssertGreaterThan(seen.grew.last ?? 0, 0, "it began")
        XCTAssertLessThan(seen.grew.last ?? .max, 50_000 * 56, "not all of them were built")
    }

    // MARK: - Texts of one hash

    /// `n` texts that lie in one place of the table of short texts while it has at most 4,096 places.
    private func sameHash(_ L: OpaquePointer, _ n: Int) -> [String] {
        var found: [String] = [], i = 0
        while found.count < n, i < 20_000_000 {
            i += 1
            let text = String(i, radix: 36)
            if clua_text_hash(L, text, text.utf8.count) & 4095 == 77 { found.append(text) }
        }
        return found
    }

    /// Runs `source` as an armed call: its text (a result or an error) and what was charged.
    private func armed(_ L: OpaquePointer, _ source: String, budget: Int32) -> (text: String, work: Int) {
        XCTAssertEqual(luaL_loadstring(L, source), LUA_OK)
        let arm = clua_budget_arm(L, budget)
        clua_mem_enforce(L, 1)
        clua_pcall(L, 0, 1, 0)
        clua_mem_enforce(L, 0)
        let work = clua_mem_of(L).pointee.work
        clua_budget_disarm(L, arm)
        let text = clua_tostring(L, -1).map { String(cString: $0) } ?? "nil"
        clua_pop(L, 1)
        return (text, Int(clamping: work))
    }

    func testShortTextsOfOneHashAreCharged() throws {
        try withState { L in
            let all = sameHash(L, 800), texts = all.prefix(400)
            XCTAssertEqual(all.count, 800)
            lua_createtable(L, 400, 0)
            for (i, text) in texts.enumerated() {
                lua_pushstring(L, text)
                lua_rawseti(L, -2, lua_Integer(i + 1))
            }
            lua_setglobal(L, "T")
            // The other half is not there yet, only its parts.
            for (name, part) in [("A", { String($0.prefix(1)) }), ("B", { String($0.dropFirst()) })] as [(String, (String) -> String)] {
                lua_createtable(L, 400, 0)
                for (i, text) in all.dropFirst(400).enumerated() {
                    lua_pushstring(L, part(text))
                    lua_rawseti(L, -2, lua_Integer(i + 1))
                }
                lua_setglobal(L, name)
            }
            let make = "for r = 1, 20 do for i = 1, 400 do local s = T[i]:sub(1, 1) .. T[i]:sub(2) end end return 'made'"
            let whole = armed(L, make, budget: 10_000_000)
            XCTAssertEqual(whole.text, "made")
            XCTAssertGreaterThan(whole.work, 1_000_000)   // 8,000 texts that are there, some 200 steps each
            let new = armed(L, "N = {} for i = 1, 400 do N[i] = A[i] .. B[i] end return 'made'", budget: 10_000_000)
            XCTAssertEqual(new.text, "made")
            XCTAssertGreaterThan(new.work, 150_000)   // 400 new ones, 400 steps and more each; kept, or the next call pays for their end
            let plain = armed(L, "for i = 1, 8000 do local s = 'k' .. i end return 'made'", budget: 10_000_000)
            XCTAssertEqual(plain.text, "made")
            XCTAssertLessThan(plain.work, 20_000, "ordinary texts are free")

            // The older half goes: the collector walks past newer ones on its way.
            let gone = armed(L, "for i = 1, 200 do T[i] = nil end for i = 1, 60000 do local t = {} end return #T", budget: 10_000_000)
            XCTAssertNotNil(Int(gone.text))
            XCTAssertGreaterThan(gone.work, 5_000)
        }
    }

    /// #3576: what comes after a text was read is not charged.
    func testALaterHostFunctionIsNotChargedForItsWalks() throws {
        let lua = try runtime(Seen(), given: "[1]", """
            C = {}
            for i = 1, 33000 do C[i * 65535] = i end
            function f() parse(text()) walk(C) return "done" end
            """)
        let L = try XCTUnwrap(Mirror(reflecting: lua).descendant("L") as? OpaquePointer)
        var charged = -1
        lua.register("walk") { _ in
            let held = clua_mem_of(L).pointee.work
            lua_rawgeti(L, 1, 65535 * 1_048_576)
            charged = Int(clua_mem_of(L).pointee.work - held)
            lua_settop(L, 1)
            return 0
        }
        XCTAssertEqual(call(lua, "f"), "done")
        XCTAssertEqual(charged, 0)
    }


    /// #3576: what Foundation makes for a read ends with it, not with the call the reads are in.
    func testALoopOfReadsPilesNothingUp() throws {
        func inUse() -> Int {
            var all = malloc_statistics_t()
            malloc_zone_statistics(nil, &all)
            return all.size_in_use
        }
        let text = list("1.5", 250_000)
        var grown: [String: Int] = [:]
        let lua = try LuaRuntime()
        for (name, read) in [("ours", { (rt: LuaRuntime) in rt.pushJSON(text: text) }),
                             ("plain", { rt in _ = try? JSONSerialization.jsonObject(with: Data(text.utf8)); rt.pushNil() })] {
            var held: [Int] = []
            lua.register("read") { rt in
                read(rt)
                held.append(inUse() - rt.memoryInUse)
                return 1
            }
            try lua.run("for i = 1, 20 do read() end")
            if held.count == 20, let first = held.first, let last = held.last { grown[name] = last - first }
        }
        print("PILE \(grown)")
        XCTAssertLessThan(grown["ours"] ?? .max, 30 << 20, "without the pool as much as the plain reads: \(grown)")
    }

    /// Walks in a host function are charged only between on and off.
    func testAHostFunctionAsksForItsWalksToBeCharged() throws {
        try withState { L in
            XCTAssertEqual(luaL_loadstring(L, "C = {} for i = 1, 33000 do C[i * 65535] = i end"), LUA_OK)
            XCTAssertEqual(clua_pcall(L, 0, 0, 0), LUA_OK)
            lua_pushnil(L)
            lua_pushnil(L)
            clua_pushhostfunction(L) { L in
                guard let L else { return 0 }
                let held = clua_mem_of(L).pointee.work
                lua_rawgeti(L, 1, 65535 * 1_048_576)
                let off = clua_mem_of(L).pointee.work - held
                clua_host_chains(L, 1)
                lua_rawgeti(L, 1, 65535 * 1_048_576)
                clua_host_chains(L, 0)
                let on = clua_mem_of(L).pointee.work - held
                lua_rawgeti(L, 1, 65535 * 1_048_576)
                let after = clua_mem_of(L).pointee.work - held
                lua_pushboolean(L, off == 0 && on >= 30_000 && after == on ? 1 : 0)
                return 1
            }
            lua_setglobal(L, "host")
            XCTAssertEqual(armed(L, "return tostring(host(C))", budget: 1_000_000).text, "true")
        }
    }
}
