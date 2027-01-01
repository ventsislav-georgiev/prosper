import Foundation
import ProsperEngineKernel
import ProsperExtensionKit
import XCTest
@testable import LuaRuntime
@testable import ProsperApp
@testable import ProsperExtensions

/// #3576: every JSON text a script hands to the app is looked at before Foundation reads it: at most 1 MB, and no deeper
/// than the stack of the reading thread holds. No row can use up a stack when the look is missing: 330 levels need some
/// 370 KB, and the smallest thread here has 512.
final class ScriptJSONTests: XCTestCase {

    private static let tooDeep = "JSON nested too deep for this call"
    private static let tooLong = "JSON too long for this call: at most 1 MB"

    private final class Services: ExtensionHostServicesForwarding, @unchecked Sendable {
        let base: any ExtensionHostServices
        private let lock = NSLock()
        private var _calls: [String] = []
        init(_ base: any ExtensionHostServices) { self.base = base }
        var calls: [String] { lock.withLock { _calls } }
        private func add(_ name: String) { lock.withLock { _calls.append(name) } }

        func httpRequest(method: String, url: String, headers: [String: String], body: String?, timeout: TimeInterval) async -> HTTPResponse? {
            add("__h_http_request")
            return HTTPResponse(status: 200, body: headers.keys.sorted().joined(), headers: [:])
        }
        func snippetSave(json: String) { add("__h_snippets_save") }
        func snippetExpand(keyword: String, argsJSON: String?) -> String { add("__h_snippets_expand"); return "" }
        func snippetSetConfig(json: String) { add("__h_snippets_set_config") }
        func snippetSetCollections(json: String) { add("__h_snippets_set_collections") }
        func snippetSetIgnored(json: String) { add("__h_snippets_set_ignored") }
        func quicklinkSave(json: String) { add("__h_quicklink_save") }
        func filesSearch(_ optsJSON: String) async -> String { add("__h_files_search"); return "[]" }
        func openWindow(extensionID: String, nodeJSON: String) { add("__h_window_open") }
        func panelOpen(extensionID: String, viewID: String, nodeJSON: String, activate: Bool) -> String? { add("__h_panel_open"); return nil }
        func panelUpdate(extensionID: String, viewID: String, nodeJSON: String) -> String? { add("__h_panel_update"); return nil }
        func menubarSet(extensionID: String, id: String, json: String, owner: Int) { add("__h_menubar_set") }
        func dialogPrompt(json: String) async -> String? { add("__h_dialog_prompt"); return nil }
        func dialogConfirm(json: String) async -> Bool { add("__h_dialog_confirm"); return false }
        func managedConfigCall(_ op: String, owner: ManagedConfigOwner, json: String) async -> String { add("__h_config"); return "{}" }
        func keysSetRules(extensionID: String, json: String, owner: Int) { add("__h_keys_rules") }
        func fallbackSave(_ json: String) { add("__h_fallback_save") }
    }

    // MARK: - What a script sees

    func testALaneRefusesDeepHeadersAndATableThatHoldsItself() async throws {
        let entry = tempDir().appendingPathComponent("init.lua")
        try """
            local function ask(headers)
                local ok, got = pcall(host.http.get, 'http://127.0.0.1/', {headers = headers})
                return ok and got.body or tostring(got)
            end
            function nested(n)   -- n tables in each other, the headers themselves one of them
                local t = {a = 1}
                for _ = 2, tonumber(n) do t = {a = t} end
                return ask(t)
            end
            function endless() local t = {} t.a = t return ask(t) end
            function long() return ask({a = string.rep('x', 1 << 20)}) end
            """.write(to: entry, atomically: true, encoding: .utf8)
        let services = Services(MCHostServices(makeMCEnv().mc))
        let lanes = AsyncExtensionRuntimes(services: services)
        for (handler, n, expected) in [("nested", "1", "a"), ("nested", "16", "a"), ("nested", "17", Self.tooDeep), ("nested", "330", Self.tooDeep),
                                       ("long", "", Self.tooLong), ("nested", "2", "a")] {
            let spec = AsyncExtensionRuntimes.Spec(extensionID: "com.test.json", entryURL: entry, handler: handler, callTimeout: 30,
                                                   privileged: false, trusted: true)
            let got = await lanes.invoke(spec, args: [n])
            XCTAssertEqual(got, expected, "\(handler) \(n)")
        }
        XCTAssertEqual(services.calls.count, 3, "a refused call asks nobody")
        let spec = AsyncExtensionRuntimes.Spec(extensionID: "com.test.json", entryURL: entry, handler: "endless", callTimeout: 30,
                                               privileged: false, trusted: true)
        let got = await lanes.invoke(spec, args: [""])
        XCTAssertEqual(got, "a table nests more than 512 levels deep, or holds itself")
        XCTAssertEqual(services.calls.count, 3)
    }

    /// The list itself: the row below takes its limits from it, so a wrong number would stay green there.
    func testTheListOfHostFunctionsAndTheirLimits() {
        let want: [String: [Int]] = [
            "__h_http_request": [3, 16], "__h_snippets_save": [1, 16], "__h_snippets_expand": [2, 16],
            "__h_snippets_set_config": [1, 16], "__h_quicklink_save": [1, 16],
            "__h_snippets_set_collections": [1, 16], "__h_snippets_set_ignored": [1, 16], "__h_files_search": [1, 128],
            "__h_window_open": [1, 512], "__h_panel_open": [2, 512], "__h_panel_update": [2, 512],
            "__h_menubar_set": [2, 512], "__h_dialog_prompt": [1, 512], "__h_dialog_confirm": [1, 512],
            "__h_config": [2, 128], "__h_keys_rules": [1, 512], "__h_fallback_save": [1, 16],
        ]
        XCTAssertEqual(ScriptJSON.arguments.mapValues { [Int($0.index), $0.deepest] }, want)
        XCTAssertEqual(ScriptJSON.maxBytes, 1_048_576)
    }

    /// Each host function of the list, once at its limits and once past each. The main thread holds the 512 levels.
    @MainActor
    func testEachHostFunctionRefusesATextOverItsLimits() throws {
        let services = Services(MCHostServices(makeMCEnv().mc))
        var functions: [String: (LuaRuntime) -> Int32] = [:]
        try ExtensionHost(extensionID: "com.test.json", services: services)
            .install(into: LuaRuntime(allowLoad: true)) { functions[$0] = $1 }
        let lua = try LuaRuntime()
        for (name, function) in functions { lua.register(name, function) }
        try lua.run("""
            local function call(name, at, text)
                local a = {'plan', 'plan', 'plan'}
                a[tonumber(at)] = text
                local ok, e = pcall(_G[name], a[1], a[2], a[3])
                return ok and 'called' or tostring(e)
            end
            function deep(name, at, n) return call(name, at, string.rep('[', tonumber(n)) .. string.rep(']', tonumber(n))) end
            function long(name, at, n) return call(name, at, '"' .. string.rep('a', tonumber(n) - 2) .. '"') end
            """)
        for (name, place) in ScriptJSON.arguments.sorted(by: { $0.key < $1.key }) {
            let before = services.calls.count, at = String(place.index)
            XCTAssertEqual(try lua.callGlobal("deep", [name, at, String(place.deepest)]), "called", name)
            XCTAssertEqual(try lua.callGlobal("long", [name, at, String(ScriptJSON.maxBytes)]), "called", name)
            XCTAssertEqual(services.calls.dropFirst(before), [name, name])
            XCTAssertEqual(try lua.callGlobal("deep", [name, at, String(place.deepest + 1)]), Self.tooDeep, name)
            XCTAssertEqual(try lua.callGlobal("long", [name, at, String(ScriptJSON.maxBytes + 1)]), Self.tooLong, name)
            XCTAssertEqual(services.calls.count, before + 2, "\(name) was asked")
        }
        XCTAssertEqual(Set(services.calls), Set(ScriptJSON.arguments.keys))
    }

    // MARK: - The readers

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [String] = []
        var all: [String] { lock.withLock { _all } }
        func add(_ line: String) { lock.withLock { _all.append(line) } }
    }

    /// Each reader with a field it does not know, on a thread as a queue has it.
    func testEachReaderLeavesATextItsThreadDoesNotHold() {
        let readers: [(String, @Sendable (String) -> Bool)] = [
            ("view", { (try? ExtensionViewNode.decode(json: #"{"type":"loading","x":\#($0)}"#)) != nil }),
            ("settings", { (try? SettingsUI.decode(json: #"{"sections":[],"x":\#($0)}"#)) != nil }),
            ("panel", { ExtensionPanelTree.decode(json: #"{"type":"list","items":[],"x":\#($0)}"#) != nil }),
            ("keys", { !KeyRuleEngine.decode(json: #"[{"from":"f2","to":"f3","x":\#($0)}]"#).isEmpty }),
            ("card", { XrayExtensionRefs.outcome(#"{"title":"t","x":\#($0)}"#) != .failed(XrayExtensionRefs.unreadable) }),
            ("object", { ScriptJSON.object($0) != nil }),
        ]
        let (done, faults) = (expectation(description: "thread"), Lines())
        let thread = Thread {
            defer { done.fulfill() }
            for (name, read) in readers {
                for (n, expected) in [(1, true), (250, true), (330, false)] {
                    let text = String(repeating: "[", count: n) + String(repeating: "]", count: n)
                    if read(text) != expected { faults.add("\(name) \(n)") }
                }
                if name != "card", read("\"" + String(repeating: "a", count: ScriptJSON.maxBytes) + "\"") { faults.add("\(name) 1 MB") }
            }
        }
        thread.stackSize = 512 << 10
        thread.start()
        wait(for: [done], timeout: 120)
        XCTAssertEqual(faults.all, [])
    }

    func testAMapOfHeadersIsFlat() {
        func map(_ n: Int) -> String { #"{"k":"# + String(repeating: "[", count: n - 1) + String(repeating: "]", count: n - 1) + "}" }
        XCTAssertEqual(ExtensionHost.decodeStringMap(#"{"a":"b","n":1}"#), ["a": "b", "n": "1"])
        XCTAssertEqual(ExtensionHost.decodeStringMap(map(16)).keys.sorted(), ["k"])
        XCTAssertEqual(ExtensionHost.decodeStringMap(map(17)), [:])
    }

    func testHostConfigReadsNoTextOverTheLimit() async {
        let config = makeMCEnv().mc, owner = ManagedConfigOwner(id: "com.test.json", version: "0")
        func remove(_ n: Int) async -> String {
            await ManagedConfigLua.call("remove", json: #"{"ids":[],"x":"\#(String(repeating: "a", count: n))"}"#, owner: owner, config: config)
        }
        let (short, long) = (await remove(10), await remove(ScriptJSON.maxBytes))
        XCTAssertFalse(short.contains("needs ids"), short)
        XCTAssertTrue(long.contains("needs ids"), long)
    }

    /// Foundation takes a text with a NUL for UTF-16, and the count of levels is made for UTF-8.
    func testATextWithANULIsNotRead() throws {
        for text in ["{}  ", "[[]]", #"{"a":1}"#, "[[[[1]]]]"].map({ $0.map { "\($0)\0" }.joined() }) {
            XCTAssertTrue((try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil, "Foundation reads it")
            XCTAssertTrue(ScriptJSON.object(text) == nil)
            XCTAssertEqual(ScriptJSON.refusal(of: text), .malformed)
            let lua = try LuaRuntime()
            lua.register("value") { rt in rt.pushJSON(text: text); return 1 }
            try lua.run("function kind() return type(value()) end")
            XCTAssertEqual(try lua.callGlobal("kind"), "nil")
        }
    }

    // MARK: - Guard

    /// The files that read a script's JSON ask Foundation nowhere but in ScriptJSON. What is left there reads the app's own
    /// stores.
    func testNoReaderOfAScriptsJSONGoesAround() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        let own = ["ExtensionAuditLog.swift": 1, "ExtensionGrants.swift": 1, "TimerScheduler.swift": 1, "ScriptJSON.swift": 3,
                   "FallbackSearchStore.swift": 1]   // its own file
        var files = try ["ProsperExtensions", "ProsperExtensionsMac"].flatMap { folder in
            try FileManager.default.contentsOfDirectory(at: sources.appendingPathComponent(folder), includingPropertiesForKeys: nil)
        }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 20)
        files += ["Extensions/LiveExtensionHostServices", "Extensions/ExtensionKeyRules", "Extensions/ExtensionMenuBar", "Extensions/ExtensionShortcuts",
                  "AgentWindow/XrayExtensionRefs", "Commands/CommandRouter", "ManagedConfigHost/ManagedConfigLua", "FallbackSearchStore"]
            .map { sources.appendingPathComponent("ProsperApp/\($0).swift") }
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let reads = ["JSONSerialization.jsonObject", "JSONDecoder("].map { text.components(separatedBy: $0).count - 1 }.reduce(0, +)
            XCTAssertEqual(reads, own[file.lastPathComponent] ?? 0, file.lastPathComponent)
        }
        // FileSearchEngine is below ProsperExtensions: its one caller looks for it.
        let mac = try String(contentsOf: sources.appendingPathComponent("ProsperExtensionsMac/MacExtensionHostServices.swift"), encoding: .utf8)
        XCTAssertTrue(mac.contains(".decode(json: ScriptJSON.refusal(of: optsJSON) == nil ? optsJSON"))
    }

    /// #3596: bytes from outside become a JSONValue in ScriptJSON.read only. The one Envelope.decode left reads the push the
    /// app itself made (ExtensionLuaFeeds).
    func testNoJSONValueFromOutsideGoesAround() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        var found: [String] = [], seen = 0
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("import ProsperExtensionKit") else { continue }
            seen += 1
            if Self.decodesAValue(text) || text.contains("Envelope.decode(") {
                found.append(file.lastPathComponent)
            }
        }
        XCTAssertGreaterThan(seen, 15)
        XCTAssertEqual(found, ["ExtensionLuaFeeds.swift"])
        // #3605: a map of values too
        for type in ["JSONValue", "[JSONValue]", "[String: JSONValue]", "[[String: JSONValue]]", "[String: [JSONValue]]", "Envelope"] {
            XCTAssertTrue(Self.decodesAValue("try JSONDecoder().decode(\(type).self, from: d)"), type)
        }
        XCTAssertFalse(Self.decodesAValue("try JSONDecoder().decode([String: GrantEntry].self, from: d)"))
        XCTAssertFalse(Self.decodesAValue("try ScriptJSON.read([String: JSONValue].self, d)"))
    }

    private static func decodesAValue(_ text: String) -> Bool {
        text.contains(/\.decode\(\s*\[*(String:\s*)?\[*(JSONValue|Envelope|Request|Reply|Push|SessionRow)\]*\.self/)
    }

    func testBytesFromOutsideAreLookedAtBeforeTheyAreRead() {
        func why(_ text: String, deepest: Int = ScriptJSON.outside) -> String {
            do { _ = try ScriptJSON.read(JSONValue.self, Data(text.utf8), deepest: deepest); return "read" } catch { return "\(error)" }
        }
        func nest(_ n: Int) -> String { String(repeating: "[", count: n) + String(repeating: "]", count: n) }
        for (text, want) in [("1", "read"), (nest(64), "read"), (nest(65), "tooDeep"), ("", "malformed"), ("[", "malformed"),
                             ("\0", "malformed"), (nest(65) + "\0", "malformed")] {
            XCTAssertEqual(why(text), want, text)
        }
        XCTAssertEqual(why(nest(66), deepest: ScriptJSON.envelope), "read")
        XCTAssertEqual(why(nest(67), deepest: ScriptJSON.envelope), "tooDeep")
        // Foundation reads these as UTF-16, where the count says too little
        let wide = Data("[[1]]".utf16.flatMap { [UInt8($0 & 0xFF), 0] })
        XCTAssertTrue((try? JSONDecoder().decode(JSONValue.self, from: wide)) != nil, "Foundation reads it")
        XCTAssertTrue((try? ScriptJSON.read(JSONValue.self, wide)) == nil)
    }
}
