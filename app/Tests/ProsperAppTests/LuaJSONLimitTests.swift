@testable import ProsperExtensions
import CLua
import Foundation
import XCTest
@testable import LuaRuntime

private final class InertJSONServices: ExtensionHostServices, @unchecked Sendable {
    func clipboardRead() -> String? { nil }
    func clipboardWrite(_ text: String) {}
    func clipboardHistory(limit: Int) -> [String] { [] }
    func llmComplete(_ prompt: String) async -> String { "" }
    func llmTranslate(_ text: String, target: String, source: String?) async -> String { "" }
    func llmChat(_ prompt: String) async -> String { "" }
    func shellRun(_ command: String) async -> String { "" }
    func httpRequest(method: String, url: String, headers: [String: String],
                     body: String?, timeout: TimeInterval) async -> HTTPResponse? { nil }
    func currentEpochSeconds() -> Double { 0 }
    func focusedWindowFrame() -> WindowFrame? { nil }
    func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool { false }
    func prefGet(extensionID: String, key: String) -> String? { nil }
    func prefSet(extensionID: String, key: String, value: String) {}
    func notify(title: String, body: String) {}
    func listDirectories(_ path: String) -> [String] { [] }
}

/// #3552: a host function that turns a table into JSON ends, whatever the table holds: a limit on the values and the
/// text of one walk, charged to the running call, which also hears its stop. Every row waits for the word, none for a
/// time; none runs long when the limit is missing (the doubled tables are 20 levels deep until one was refused).
final class LuaJSONLimitTests: XCTestCase {

    private static let tooMany = "too many values for JSON: at most 1000000, and a table counts each time it is used"
    private static let threwTooMany = "threw runtime(\"\(tooMany)\")"
    private static let spent = "threw runtime(\"execution budget exceeded\")"
    private static let noMemory = "threw runtime(\"not enough memory\")"

    private final class Seen {
        /// What `encodeJSON` gave the host function, a long text by its length only, and the frame's height before and after.
        var got: [String] = [], frames: [[Int32]] = []
        var inner: [String] = []
    }

    /// `json(v)` is the host function; `before` runs in it, on the script's thread, ahead of the walk, `after` behind it.
    private func runtime(_ seen: Seen, memory: Int = LuaRuntime.defaultMemoryLimit, stop: LuaStop? = nil,
                         before: @escaping () -> Void = {}, after: @escaping (LuaRuntime) -> Void = { _ in },
                         _ script: String) throws -> LuaRuntime {
        let lua = try LuaRuntime(memoryLimit: memory, stop: stop)
        lua.register("json") { rt in
            before()
            let top = rt.argumentCount
            let text = rt.encodeJSON(at: 1)
            seen.got.append(text.utf8.count <= 100 ? text : "\(text.utf8.count) bytes")
            seen.frames.append([top, rt.argumentCount])
            after(rt)
            rt.push(text)
            return 1
        }
        lua.register("nothing") { _ in 0 }
        try lua.run("function fine() nothing() return json({ 1, 'two' }) end\n" + script)
        return lua
    }

    private func call(_ lua: LuaRuntime, _ name: String, budget: Int32? = nil) -> String {
        do { return try lua.callGlobal(name, budget: budget) ?? "nil" } catch { return "threw \(error)" }
    }

    /// A table that holds the same table twice, `levels` deep.
    private func doubled(_ levels: Int) -> String { "local t = {} for i = 1, \(levels) do t = {t, t} end " }

    // MARK: - The same table twice, many levels deep

    func testADoubledTableEndsWithASentenceAndTheRuntimeGoesOn() throws {
        for levels in [20, 60, 250] {
            let seen = Seen()
            let lua = try runtime(seen, """
                function f() \(doubled(levels)) return json(t) end
                function caught() \(doubled(levels)) local ok, e = pcall(json, t) return tostring(ok) .. ' ' .. e end
                function inside() \(doubled(levels)) return coroutine.wrap(function() return json(t) end)() end
                """)
            let first = call(lua, "f")
            XCTAssertEqual(first, Self.threwTooMany, "\(levels)")
            guard first == Self.threwTooMany else { return }   // no limit: the deeper ones would never end
            XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#, "\(levels)")
            XCTAssertEqual(call(lua, "caught"), "false " + Self.tooMany, "\(levels)")
            XCTAssertTrue(call(lua, "inside").contains(Self.tooMany), "\(levels)")
            XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#, "\(levels)")
            XCTAssertEqual(seen.got, ["null", #"[1,"two"]"#, "null", "null", #"[1,"two"]"#], "\(levels)")
            XCTAssertEqual(seen.frames, Array(repeating: [1, 1], count: 5), "the stack is as it was, \(levels)")
            XCTAssertEqual(lua.mainStackHeight, 0, "\(levels)")
        }
    }

    func testThroughTheCallsOfAnExtension() throws {
        for levels in [20, 60] {
            for take in ["host.json.encode", "host.ui.render", "host.keys.set_rules"] {
                let lua = try LuaRuntime()
                try ExtensionHost(extensionID: "com.test.json", services: InertJSONServices()).install(into: lua)
                try lua.run("""
                    function f() \(doubled(levels)) return \(take)(t) end
                    function caught() \(doubled(levels)) local ok, e = pcall(\(take), t) return tostring(ok) .. ' ' .. tostring(e) end
                    function fine() return host.json.encode({ 1, 'two' }) end
                    """)
                let first = call(lua, "f")
                XCTAssertEqual(first, Self.threwTooMany, "\(take) \(levels)")
                guard first == Self.threwTooMany else { return }
                XCTAssertEqual(call(lua, "caught"), "false " + Self.tooMany, "\(take) \(levels)")
                XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#, "\(take) \(levels)")
            }
        }
    }

    /// The encoder written in Lua, which the settings page and others use, runs on the budget.
    func testTheEncoderInLuaEndsByItsBudget() throws {
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test.json", services: InertJSONServices()).install(into: lua)
        try lua.run("function f() \(doubled(60)) return host.ui.settings.render(t) end function fine() return host.ui.settings.render({ 1 }) end")
        XCTAssertEqual(call(lua, "f", budget: 100_000), Self.spent)
        XCTAssertEqual(call(lua, "fine"), "[1]")
    }

    /// A call the host function makes before it returns neither takes the refusal nor takes it away.
    func testACallMadeMeanwhileDoesNotTakeTheRefusal() throws {
        let seen = Seen()
        let lua = try runtime(seen, after: { rt in
            guard seen.inner.isEmpty else { return }
            seen.inner.append("")   // once: `fine` comes here too
            seen.inner.append((try? rt.callGlobal("fine")) ?? "threw")
        }, "function f() \(doubled(20)) return json(t) end")
        XCTAssertEqual(call(lua, "f"), Self.threwTooMany)
        XCTAssertEqual(seen.inner, ["", #"[1,"two"]"#])
        XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#)
    }

    // MARK: - The limits

    func testAWideTableUpToTheLimit() throws {
        let seen = Seen()
        let lua = try runtime(seen, """
            wide = {}
            for i = 1, 1000000 do wide[i] = 1 end
            function at() return tostring(#json(wide)) end
            function more() wide[1000001] = 1 end
            function less() wide[1000001] = nil end
            """)
        XCTAssertEqual(CLUA_JSON_VALUES, 1_000_000)
        XCTAssertEqual(call(lua, "at"), "2000001")
        XCTAssertEqual(call(lua, "more"), "nil")
        XCTAssertEqual(call(lua, "at"), Self.threwTooMany)
        XCTAssertEqual(call(lua, "less"), "nil")
        XCTAssertEqual(call(lua, "at"), "2000001")
        XCTAssertEqual(seen.got, ["2000001 bytes", "null", "2000001 bytes"])
    }

    /// The same text again and again: refused before it is written, as what it would be, more than the memory there is.
    func testTextPastTheMemoryLimitIsNotWritten() throws {
        let seen = Seen()
        let lua = try runtime(seen, memory: 32 << 20, """
            local s = ('a'):rep(1 << 20)
            function f(n) local t = {} for i = 1, tonumber(n) do t[i] = s end return tostring(#json(t)) end
            function few() return f(8) end
            function many() return f(33) end
            """)
        XCTAssertEqual(call(lua, "few"), "\(8 * (1 << 20) + 8 * 3 + 1)")
        XCTAssertEqual(call(lua, "many"), Self.noMemory)
        XCTAssertEqual(call(lua, "fine"), #"[1,"two"]"#)
        XCTAssertEqual(seen.got, ["\(8 * (1 << 20) + 8 * 3 + 1) bytes", "null", #"[1,"two"]"#])
    }

    /// The count of a text is what is written, so no text that fitted before is refused.
    func testTheBytesOfATextAreCountedAsWritten() throws {
        for text in (0..<128).map({ String(UnicodeScalar(UInt8($0))) }) + ["", "é", "日本", "a\"b\\c/d\n\u{1}"] {
            let written = try JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed]).count - 2
            let bytes = text.utf8.map { CChar(bitPattern: $0) }
            XCTAssertEqual(clua_json_bytes(bytes, bytes.count), written, text.debugDescription)
        }
    }

    // MARK: - The running call

    func testAWalkHearsTheStop() throws {
        let stop = LuaStop(), seen = Seen()
        let lua = try runtime(seen, stop: stop, before: { stop.stop() }, """
            local t = {}
            for i = 1, 50000 do t[i] = 1 end
            function f() return json(t) end
            """)
        XCTAssertEqual(call(lua, "f"), "threw stopped")
        XCTAssertEqual(seen.got, ["null"], "the walk ended, not only the call after it")
        XCTAssertEqual(seen.frames, [[1, 1]])
    }

    func testAWalkTakesFromTheBudget() throws {
        let seen = Seen()
        let lua = try runtime(seen, """
            local t = {}
            for i = 1, 10000 do t[i] = 1 end
            function f() return tostring(#json(t)) end
            function caught() pcall(json, t) return 'went on' end
            """)
        XCTAssertEqual(call(lua, "f", budget: 10_000), Self.spent)
        XCTAssertEqual(call(lua, "caught", budget: 10_000), Self.spent)
        XCTAssertEqual(call(lua, "f"), "20001", "the next call has a budget of its own")
        XCTAssertEqual(seen.got, ["null", "null", "20001 bytes"])
    }

    /// A table that was large and is empty is walked place by place each time it is met.
    func testEmptiedPlacesTakeFromTheBudget() throws {
        let seen = Seen()
        let lua = try runtime(seen, """
            local t = {}
            for i = 1, 600000 do t[i] = 1 end
            for i = 1, 600000 do t[i] = nil end
            function f() return json(t) end
            """)
        XCTAssertEqual(call(lua, "f", budget: 10_000), Self.spent)
        XCTAssertEqual(call(lua, "f"), "{}")
        XCTAssertEqual(seen.got, ["null", "{}"])
    }

    // MARK: - As before

    func testWhatWorkedGivesTheSameBytes() throws {
        let nested = String(repeating: #"{"t":"#, count: 256) + "null" + String(repeating: "}", count: 256)
        let rows: [(String, String)] = [
            ("local a = {1, 2} return json({a, a})", "[[1,2],[1,2]]"),
            ("local a = {x = 1} return json({k = {a, a, {a}}})", #"{"k":[{"x":1},{"x":1},[{"x":1}]]}"#),
            ("local t = {} t.t = t return json(t)", nested),
            ("return json({})", "{}"),
            ("return json({[3] = 'c'})", #"{"3":"c"}"#),
            ("return json({1.5, 2, true, false, 1/0, print})", "[1.5,2,true,false,null,null]"),
            ("return json('a/b\"\\\\\\n\\0é')", #""a\/b\"\\\n\u0000é""#),
            ("return json(9007199254740993)", "9007199254740993"),
            ("return json(nil)", "null"),
        ]
        for (body, expected) in rows {
            let lua = try runtime(Seen(), "function f() \(body) end")
            XCTAssertEqual(call(lua, "f"), expected, body)
        }
    }
}
