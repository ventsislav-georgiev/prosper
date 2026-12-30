import ProsperClipboard
import ProsperControl
import Foundation
@testable import ProsperEngineKernel
import XCTest
@testable import ProsperApp

/// #1810: settings.schema / get / set over the real stores. Every value lives in `Preferences.defaults`, which under
/// XCTest is the in-memory XCTestDefaults store (never the real defaults domain); each row puts back what it touched.
@MainActor
final class ControlSettingsTests: XCTestCase {

    private func registry() -> ControlRegistry {
        var r = ControlRegistry()
        ControlRegistry.registerSettings(&r)
        return r
    }

    private func call(_ cmd: String, _ args: [String: ControlJSON]? = nil) async -> ControlReply {
        let data = try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args))
        return await registry().reply(to: data)
    }

    /// Restores `keys` in the test store at teardown, exactly as they were (absent stays absent).
    private func keep(_ keys: [String]) {
        let saved = keys.map { Preferences.defaults.object(forKey: $0) }
        addTeardownBlock {
            for (k, v) in zip(keys, saved) {
                if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
            }
        }
    }

    func testEveryPaneControlIsASchemaEntryOrAnExplainedExclusion() {
        let titles = Set(ControlSettings.all().map(\.title))
        let controls = Set(nativeSettingsIndex.flatMap(\.keywords))
        XCTAssertFalse(controls.isEmpty)
        let missing = controls.filter { !titles.contains($0) && ControlSettings.notSettings[$0] == nil }.sorted()
        XCTAssertEqual(missing, [], "Settings controls with no settings.schema entry and no reason in ControlSettings.notSettings")
        XCTAssertEqual(titles.intersection(ControlSettings.notSettings.keys).sorted(), [], "both a setting and excluded")
    }

    func testSchemaRowsCarryEveryFieldAndAValueInsideTheirOwnBounds() async {
        let reply = await call("settings.schema")
        XCTAssertTrue(reply.ok, reply.error ?? "")
        guard case .object(let o)? = reply.result, case .array(let rows)? = o["settings"] else { return XCTFail("no settings array") }
        XCTAssertEqual(rows.count, ControlSettings.all().count)
        var keys = Set<String>()
        for case .object(let r) in rows {
            guard case .string(let key)? = r["key"], case .string(let type)? = r["type"] else { XCTFail("row without key/type: \(r)"); continue }
            XCTAssertTrue(keys.insert(key).inserted, "duplicate key \(key)")
            for f in ["title", "section", "value", "default", "writable"] { XCTAssertTrue(r[f] != nil, "\(key) has no \(f)") }
            switch type {
            case "boolean": XCTAssertEqual(r["value"]?.typeName, "boolean", key)
            case "number", "integer":
                guard case .number(let v)? = r["value"], case .number(let lo)? = r["min"], case .number(let hi)? = r["max"],
                      case .number(let d)? = r["default"] else { XCTFail("\(key) lacks a numeric value/min/max/default"); continue }
                XCTAssertTrue(lo <= v && v <= hi && lo <= d && d <= hi, "\(key) value \(v) default \(d) outside \(lo)...\(hi)")
            case "string":
                guard case .array(let allowed)? = r["allowed"] else { XCTFail("\(key) has no allowed list"); continue }
                XCTAssertTrue(r["value"].map { allowed.contains($0) } == true, "\(key) value not in its allowed list")
            case "text":
                XCTAssertEqual(r["value"]?.typeName, "string", key)
                XCTAssertEqual(r["summary"]?.typeName, "string", key)
            default: XCTFail("\(key) has unknown type \(type)")
            }
        }
        XCTAssertEqual(keys.count, rows.count)
    }

    /// The declared default is what the store reads with the key absent, and a stored non-default value under the
    /// schema key is what get() returns: so the default and the key name cannot drift from the store.
    func testDefaultAndKeyNameMatchTheStore() {
        let d = Preferences.defaults
        for s in ControlSettings.all() where s.key != "theme" {
            keep([s.key])
            d.removeObject(forKey: s.key)
            XCTAssertEqual(s.get(), s.defaultValue, "\(s.key): declared default differs from the store's")
            let probe: Any
            switch (s.kind, s.defaultValue) {
            case (.bool, .bool(let b)): probe = !b
            case (.number(let r, _), .number(let n)): probe = n == r.upperBound ? r.lowerBound : r.upperBound
            case (.choice(let allowed), .string(let v)):
                guard let other = allowed.first(where: { $0 != v }) else { continue }
                probe = other
            case (.text, .string): probe = "opus"
            default: XCTFail("\(s.key): default does not match its kind"); continue
            }
            d.set(probe, forKey: s.key)
            XCTAssertNotEqual(s.get(), s.defaultValue, "\(s.key): get() does not read the key it is declared under")
        }
    }

    func testSecretsAreNeverInTheSchemaAndNeverReadable() async {
        let secret = try! NSRegularExpression(pattern: "token|secret|password|keychain|api.?key|encryption|license|ccpool|credential",
                                              options: .caseInsensitive)
        for s in ControlSettings.all() {
            for text in [s.key, s.title] {
                XCTAssertTrue(secret.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil, "secret-looking setting \(text)")
            }
        }
        XCTAssertTrue(ControlSettings.notSettings["Encryption key"] != nil)
        for key in ["syncEncryptionKey", "encryptionKey", "apiToken", "AppleLanguages"] {
            let r = await call("settings.get", ["key": .string(key)])
            XCTAssertFalse(r.ok, "\(key) was readable")
            XCTAssertTrue(r.result == nil)
        }
    }

    func testGetReadsTheStoreAndRefusesUnknownOrMissingKeys() async {
        keep(["suppressOnTypo"])
        Preferences.suppressOnTypo = true
        let r = await call("settings.get", ["key": .string("suppressOnTypo")])
        XCTAssertEqual(r.result, .object(["key": .string("suppressOnTypo"), "value": .bool(true)]))
        let unknown = await call("settings.get", ["key": .string("nope")])
        XCTAssertEqual(unknown.error, "unknown setting 'nope' (settings.schema lists them)")
        let missing = await call("settings.get")
        XCTAssertFalse(missing.ok)
    }

    func testSetChecksEveryValueBeforeWritingAny() {
        keep(["suppressOnTypo", "completionLength"])
        Preferences.suppressOnTypo = false
        let bad: [(String, [String: ControlJSON], String)] = [
            ("enum", ["suppressOnTypo": .bool(true), "completionLength": .string("huge")], "completionLength must be one of short, medium, long"),
            ("type", ["suppressOnTypo": .string("yes")], "suppressOnTypo must be boolean, got string"),
            ("range", ["agentTopP": .number(0.05), "suppressOnTypo": .bool(true)], "agentTopP must be between 0.1 and 1.0"),
            ("read-only", ["launchAtLogin": .bool(false), "suppressOnTypo": .bool(true)], "launchAtLogin is changed in Settings only"),
            ("unknown", ["suppressOnTypo": .bool(true), "zzz": .bool(true)], "unknown setting 'zzz' (settings.schema lists them)"),
            ("empty", [:], "values is empty"),
        ]
        for (name, values, message) in bad {
            XCTAssertThrowsError(try ControlSettings.apply(values), name) { XCTAssertEqual(($0 as? ControlError)?.message, message, name) }
            XCTAssertFalse(Preferences.suppressOnTypo, "\(name): a value was written before the batch was checked")
        }
    }

    func testSetWritesThroughTheStoreAndUndoPutsEveryValueBack() throws {
        keep(["suppressOnTypo", "completionLength", "emojiSuggestionsEnabled"])
        Preferences.suppressOnTypo = false
        Preferences.completionLength = .medium
        Preferences.emojiSuggestionsEnabled = false
        let change = try ControlSettings.apply(["suppressOnTypo": .bool(true), "completionLength": .string("long"),
                                                "emojiSuggestionsEnabled": .bool(true)])
        XCTAssertTrue(Preferences.suppressOnTypo)
        XCTAssertEqual(Preferences.completionLength, .long)
        XCTAssertTrue(Preferences.emojiSuggestionsEnabled)
        XCTAssertEqual(change.summary, "Length to long, Emoji suggestions (:name inline + in the command runner) to on, Don't complete when a typo is suspected to on")
        XCTAssertEqual(change.result, .object(["suppressOnTypo": .bool(true), "completionLength": .string("long"),
                                               "emojiSuggestionsEnabled": .bool(true)]))
        XCTAssertNotNil(change.undo, "settings.set always has an inverse")
        change.undo?()   // #1825 made undo optional
        XCTAssertFalse(Preferences.suppressOnTypo)
        XCTAssertEqual(Preferences.completionLength, .medium)
        XCTAssertFalse(Preferences.emojiSuggestionsEnabled)
    }

    func testWholeNumberIsRequiredForAnIntegerSetting() {
        let s = ControlSetting.number("k", "K", "S", 5, 1...10, integer: true, get: { 5 }, set: { _ in })
        XCTAssertThrowsError(try s.checked(.number(2.5))) { XCTAssertEqual(($0 as? ControlError)?.message, "k must be a whole number") }
    }

    /// #1831: the writable set is pinned to a literal list; a setting that becomes (or stops being) writable fails here.
    func testWritableKeySetIsThePinnedLiteralList() {
        let pinned = [
            "agentBlocks", "agentEnabled", "agentIslandDefaultEffort", "agentIslandDefaultModel", "agentIslandOtherMacs", "agentTemperature", "agentTopP", "autocompleteEnabled", "completionLength",
            "completionsEnabledByDefault", "dismissOverlaysOnClick", "doubleTapQuitEnabled", "dragSnapCornerSize",
            "dragSnapEdgeMargin", "dragSnapModifier", "emojiGender", "emojiSkinTone", "emojiSuggestionsEnabled",
            "finderCutPasteEnabled", "finderF2RenameEnabled", "finderPasteImageEnabled", "hyperKeyEnabled",
            "improveAppearanceFromScreenshot", "layoutGap", "menuBarIconSize", "midlineCompletionsEnabled", "mixerHideInactiveApps",
            "perfDiagnosticsEnabled", "personalizeWordChoice", "processInspectorSearchEngine", "prosper.uiFrost", "prosper.uiOpacity", "prosper.uiScale", "quickSelectModifier",
            "runnerPlacement", "showAccessoryButton", "showSuggestedFixes", "snapMode", "suppressOnTypo", "theme",
            "trailingSpaceAfterWordAccept", "useClipboardContext",
        ]
        XCTAssertEqual(pinned, pinned.sorted())
        XCTAssertEqual(ControlSettings.all().filter { $0.set != nil }.map(\.key).sorted(), pinned)
    }

    /// #1831 n124/n125: history size and the privacy switches are refused and nothing is written, not even a sibling.
    func testHistorySizeAndPhoneCommandsAreRefusedAndWriteNothing() {
        keep(["clipboardHistoryMaxItems", "runCommandsFromPhone", "suppressOnTypo"])
        Preferences.clipboardHistoryMaxItems = 500
        Preferences.runCommandsFromPhone = false
        Preferences.suppressOnTypo = false
        for (key, v) in [("clipboardHistoryMaxItems", ControlJSON.number(20)), ("runCommandsFromPhone", .bool(true))] {
            XCTAssertThrowsError(try ControlSettings.apply(["suppressOnTypo": .bool(true), key: v]), key) {
                XCTAssertEqual(($0 as? ControlError)?.message, "\(key) is changed in Settings only", key)
            }
        }
        XCTAssertEqual(Preferences.clipboardHistoryMaxItems, 500)
        XCTAssertFalse(Preferences.runCommandsFromPhone)
        XCTAssertFalse(Preferences.suppressOnTypo)
    }

    // MARK: #2804 Agent Island's Default model and Default effort

    private static let modelKey = "agentIslandDefaultModel"
    private static let effortKey = "agentIslandDefaultEffort"

    private func stored(_ key: String) -> String? { Preferences.defaults.object(forKey: key) as? String }

    /// Both keys start absent; `redraws` counts the controller's row-details hook (the shared one `set` commits to).
    private func islandDefaults() -> () -> Int {
        @MainActor final class Redraws { var n = 0 }
        let redraws = Redraws()
        keep([Self.modelKey, Self.effortKey, "suppressOnTypo"])
        Preferences.defaults.removeObject(forKey: Self.modelKey)
        Preferences.defaults.removeObject(forKey: Self.effortKey)
        let c = AgentIslandController.shared
        let saved = c.onRowDetails
        c.onRowDetails = { redraws.n += 1 }
        addTeardownBlock { @MainActor in c.onRowDetails = saved }
        return { redraws.n }
    }

    func testDefaultModelAndEffortSchemaRows() throws {
        _ = islandDefaults()
        guard case .object(let m) = try ControlSettings.setting(Self.modelKey).row,
              case .object(let e) = try ControlSettings.setting(Self.effortKey).row else { return XCTFail("rows are objects") }
        for (r, title) in [(m, "Default model"), (e, "Default effort")] {
            XCTAssertEqual(r["title"], .string(title))
            XCTAssertEqual(r["section"], .string("Agent Island"))
            XCTAssertEqual(r["default"], .string(""))
            XCTAssertEqual(r["value"], .string(""))
            XCTAssertEqual(r["writable"], .bool(true))
        }
        XCTAssertEqual(m["type"], .string("text"))
        XCTAssertEqual(m["summary"], .string("A model name or alias: up to 128 of A-Z a-z 0-9 . _ : - [ ], not starting with -. Empty: Claude Code's own default."))
        XCTAssertEqual(e["type"], .string("string"))
        XCTAssertEqual(e["allowed"], .array(([""] + AgentIsland.effortLevels).map { .string($0) }))
    }

    /// A value written from outside that fails the rule is read back as it is, and reading rewrites nothing.
    func testDefaultModelAndEffortAreReadAsStoredEvenWhenTheRuleRefusesThem() async {
        _ = islandDefaults()
        Preferences.defaults.set(" op us ", forKey: Self.modelKey)
        Preferences.defaults.set("ultra", forKey: Self.effortKey)
        for (key, v) in [(Self.modelKey, " op us "), (Self.effortKey, "ultra")] {
            let r = await call("settings.get", ["key": .string(key)])
            XCTAssertEqual(r.result, .object(["key": .string(key), "value": .string(v)]))
            XCTAssertEqual(stored(key), v, "not rewritten")
        }
        let schema = await call("settings.schema")
        XCTAssertTrue(schema.ok, schema.error ?? "")
    }

    func testSetDefaultModelTrimsRedrawsAndEmptyClears() async throws {
        let redraws = islandDefaults()
        let r = await call("settings.set", ["values": .object([Self.modelKey: .string("  opus\n")])])
        XCTAssertTrue(r.ok, r.error ?? "")
        XCTAssertEqual(stored(Self.modelKey), "opus")
        XCTAssertEqual(redraws(), 1, "committed through the pane's commit, once")
        let cleared = try ControlSettings.apply([Self.modelKey: .string("  ")])
        XCTAssertTrue(Preferences.defaults.object(forKey: Self.modelKey) == nil, "the key is gone")
        XCTAssertEqual(cleared.result, .object([Self.modelKey: .string("")]))
        XCTAssertEqual(cleared.summary, "Default model to empty")
        XCTAssertEqual(redraws(), 2)
    }

    func testARefusedDefaultModelWritesNothingASecondValueIncluded() {
        let redraws = islandDefaults()
        Preferences.suppressOnTypo = false
        Preferences.defaults.set("opus", forKey: Self.modelKey)
        let bad: [(String, ControlJSON, String)] = [
            ("characters", .string("op us"), "agentIslandDefaultModel: Only A-Z a-z 0-9 ._:-[]"),
            ("dash", .string(" -x "), "agentIslandDefaultModel: Cannot start with -"),
            ("long", .string(String(repeating: "b", count: 129)), "agentIslandDefaultModel: Too long: 128 max"),
            ("type", .number(1), "agentIslandDefaultModel must be text, got number"),
        ]
        for (name, v, message) in bad {
            XCTAssertThrowsError(try ControlSettings.apply([Self.effortKey: .string("high"), Self.modelKey: v,
                                                            "suppressOnTypo": .bool(true)]), name) {
                XCTAssertEqual(($0 as? ControlError)?.message, message, name)
            }
            XCTAssertEqual(stored(Self.modelKey), "opus", name)
            XCTAssertTrue(Preferences.defaults.object(forKey: Self.effortKey) == nil, name)
            XCTAssertFalse(Preferences.suppressOnTypo, name)
        }
        XCTAssertEqual(redraws(), 0)
    }

    func testEveryEffortLevelAndEmptyAreSetAndAnUnknownOneIsRefused() throws {
        let redraws = islandDefaults()
        var n = 0
        for level in AgentIsland.effortLevels {
            _ = try ControlSettings.apply([Self.effortKey: .string(level)])
            n += 1
            XCTAssertEqual(stored(Self.effortKey), level)
            XCTAssertEqual(redraws(), n, level)
        }
        XCTAssertEqual(n, 5)
        _ = try ControlSettings.apply([Self.effortKey: .string("")])
        XCTAssertTrue(Preferences.defaults.object(forKey: Self.effortKey) == nil, "the key is gone")
        XCTAssertThrowsError(try ControlSettings.apply([Self.effortKey: .string("ultra")])) {
            XCTAssertEqual(($0 as? ControlError)?.message, "agentIslandDefaultEffort must be one of \"\", low, medium, high, xhigh, max")
        }
        XCTAssertTrue(Preferences.defaults.object(forKey: Self.effortKey) == nil)
        XCTAssertEqual(redraws(), n + 1)
    }

    /// Undo restores what was there exactly: absent stays absent, and a value the rule refuses comes back untouched.
    func testUndoRestoresTheDefaultModelAndEffortExactly() throws {
        let redraws = islandDefaults()
        let olds: [(String?, String?)] = [(nil, nil), ("sonnet", "low"), ("op us", "ultra"), (" haiku ", " high")]
        for (model, effort) in olds {
            Preferences.defaults.set(model, forKey: Self.modelKey)
            Preferences.defaults.set(effort, forKey: Self.effortKey)
            let change = try ControlSettings.apply([Self.modelKey: .string("opus"), Self.effortKey: .string("max")])
            XCTAssertEqual(stored(Self.modelKey), "opus")
            XCTAssertEqual(stored(Self.effortKey), "max")
            let before = redraws()
            change.undo?()
            XCTAssertEqual(stored(Self.modelKey), model)
            XCTAssertEqual(stored(Self.effortKey), effort)
            XCTAssertTrue(redraws() >= before + 2, "both rows' defaults redrawn: \(model ?? "absent")")
        }
    }

    func testSetGoesThroughTheRegistryAsAMutatingCommandAndReadsDoNot() async {
        keep(["suppressOnTypo"])
        Preferences.suppressOnTypo = false
        let r = await call("settings.set", ["values": .object(["suppressOnTypo": .bool(true)])])
        XCTAssertTrue(r.ok, r.error ?? "")
        XCTAssertTrue(Preferences.suppressOnTypo)
        let reg = registry()
        XCTAssertEqual(reg.commands["settings.set"]?.mutates, true)
        XCTAssertEqual(reg.commands["settings.get"]?.mutates, false)
        XCTAssertEqual(reg.commands["settings.schema"]?.mutates, false)
        let notObject = await call("settings.set", ["values": .string("suppressOnTypo=true")])
        XCTAssertEqual(notObject.error, "argument 'values' must be object, got string")
    }
}
