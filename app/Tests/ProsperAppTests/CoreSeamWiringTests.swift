@testable import ProsperExtensions
import ProsperLauncher
import XCTest
@testable import ProsperApp
@_spi(ProsperApp) import ProsperCore

/// #2557: the app's side of ProsperCore's seams. The router's emoji step reads the user's
/// `Preferences` through `CommandRouter.launcherPreferences`, the answer steps read
/// `CommandRouter.registry` through `CommandRouter.extensionHost`, and the shared stores
/// keep `Preferences.defaults`. (The registry gates themselves: ExtensionOffMeansOffTests.)
@MainActor
final class CoreSeamWiringTests: XCTestCase {

    /// Set a `Preferences.defaults` key (the XCTest in-memory store) for the test only.
    private func setPref(_ value: Any, _ key: String) {
        let d = Preferences.defaults
        let old = d.object(forKey: key)
        d.set(value, forKey: key)
        addTeardownBlock {
            if let old { d.set(old, forKey: key) } else { d.removeObject(forKey: key) }
        }
    }

    /// No registry for the test: every answer ungated, native only.
    private func noRegistry() {
        let previous = CommandRouter.registry
        CommandRouter.registry = nil
        addTeardownBlock { @MainActor in CommandRouter.registry = previous }
    }

    private func emoji(_ o: RunnerOutcome) -> String? {
        if case .emoji(_, let e) = o { return e }
        return nil
    }

    func testEmojiSuggestionsPreferenceReachesTheRouter() async {
        noRegistry()
        setPref(false, "emojiSuggestionsEnabled")
        let off = await CommandRouter.run(":smile")
        XCTAssertTrue(emoji(off) == nil, "suggestions off in Preferences: no emoji row")
        setPref(true, "emojiSuggestionsEnabled")
        let on = await CommandRouter.run(":smile")
        XCTAssertEqual(emoji(on), "😄")
    }

    func testEmojiStylePreferencesReachTheRouter() async {
        noRegistry()
        setPref(true, "emojiSuggestionsEnabled")
        setPref(EmojiSkinTone.dark.rawValue, "emojiSkinTone")
        let toned = await CommandRouter.run(":thumbsup")
        XCTAssertEqual(emoji(toned), "👍\u{1F3FF}", "the stored skin tone styles the router's answer")
        setPref(EmojiGender.female.rawValue, "emojiGender")
        let gendered = await CommandRouter.run(":shrug")
        XCTAssertEqual(emoji(gendered), "🤷\u{200D}♀️", "the stored gender styles the router's answer")
    }

    func testAppEmojiLookupsReadPreferences() {
        setPref(EmojiSkinTone.medium.rawValue, "emojiSkinTone")
        XCTAssertEqual(Emoji.best(forPrefix: "clap")?.emoji, "👏\u{1F3FD}")
        XCTAssertEqual(Emoji.matches(forPrefix: "clap", limit: 1).first?.emoji, "👏\u{1F3FD}")
        XCTAssertEqual(Emoji.styled(name: "wave", emoji: "👋"), "👋\u{1F3FD}")
    }

    func testMacLauncherPreferencesReadsPreferencesOnEveryRead() {
        let prefs = MacLauncherPreferences()
        setPref(false, "emojiSuggestionsEnabled")
        XCTAssertFalse(prefs.emojiSuggestionsEnabled)
        setPref(true, "emojiSuggestionsEnabled")
        XCTAssertTrue(prefs.emojiSuggestionsEnabled)
        setPref(EmojiGender.neutral.rawValue, "emojiGender")
        XCTAssertEqual(prefs.emojiGender, .neutral)
        setPref(EmojiSkinTone.light.rawValue, "emojiSkinTone")
        XCTAssertEqual(prefs.emojiSkinTone, .light)
    }

    func testExtensionHostIsTheRouterRegistry() throws {
        noRegistry()
        XCTAssertTrue(CommandRouter.extensionHost() == nil, "no registry: no host")
        let reg = try gateFixture([(CommandRouter.calcID, [])]).registry()
        CommandRouter.registry = reg
        XCTAssertTrue(CommandRouter.extensionHost() === reg, "the provider returns the registry set now")
        XCTAssertTrue(reg.extensionIsLive(CommandRouter.calcID))
        try reg.setEnabled(false, id: CommandRouter.calcID)
        XCTAssertFalse(reg.extensionIsLive(CommandRouter.calcID), "a disabled extension is not live")
        XCTAssertFalse(reg.extensionIsLive("com.test.not-installed"), "an unknown id is not live")
    }

    /// One live system extension per (id, command id, Lua handler) whose handler answers with a
    /// marker the native engines never produce, so a test sees which side answered.
    private func answeringRegistry(_ exts: [(id: String, command: String, lua: String)]) throws -> ExtensionRegistry {
        let root = tempDir("core-seam")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let systemDir = root.appendingPathComponent("system", isDirectory: true)
        for ext in exts {
            let dir = systemDir.appendingPathComponent(ext.id, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try """
            [extension]
            id = "\(ext.id)"
            name = "seam"
            title = "Seam"
            description = "core seam fixture"
            version = "1.0.0"
            author = "tester"
            system = true

            [extension.host]
            min_version = "2.0.0"
            api_level = 1

            [extension.entry]
            main = "init.lua"

            [[contributes.commands]]
            id = "\(ext.command)"
            title = "\(ext.command)"
            mode = "no-view"

            """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
            try ext.lua.write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        }
        let reg = GateFixture(systemDir: systemDir, userDir: root.appendingPathComponent("user", isDirectory: true),
                              defaults: scratchDefaults("core-seam")).registry()
        let previous = CommandRouter.registry
        CommandRouter.registry = reg
        addTeardownBlock { @MainActor in CommandRouter.registry = previous }
        return reg
    }

    func testCalcAnswerComesThroughTheRegistryHost() async throws {
        _ = try answeringRegistry([(CommandRouter.calcID, "calc.eval",
                                    "function calc_eval(q) return \"seam-calc\" end")])
        let o = await CommandRouter.run("2+3")
        guard case .calc(_, let value) = o else { return XCTFail("a calc row: \(o.copyText)") }
        XCTAssertEqual(value, "seam-calc", "the registry's calc.eval answered, not the native engine")
    }

    func testUnitAnswerComesThroughTheRegistryHost() async throws {
        _ = try answeringRegistry([(CommandRouter.unitsID, "unit.convert",
                                    "function unit_convert(q) return \"km\\tm\\tseam-units\" end")])
        let o = await CommandRouter.run("1 km to m")
        guard case .unit(let title, let value, _) = o else { return XCTFail("a unit row: \(o.copyText)") }
        XCTAssertEqual(title, "km → m")
        XCTAssertEqual(value, "seam-units", "the registry's unit.convert answered, not the native engine")
    }

    func testCurrencyAnswerComesThroughTheRegistryHostAsyncLane() async throws {
        // Today's rates in the in-memory store, so a native fallback would never fetch.
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        setPref(["EUR": 0.5], "fxRates")
        setPref(f.string(from: Date()), "fxRatesDay")
        _ = try answeringRegistry([(CommandRouter.currencyID, "currency.convert",
                                    "function currency_convert(q) return \"seam-fx\\tseam-detail\" end")])
        let o = await CommandRouter.run("2 usd to eur")
        guard case .currency(let value, let detail) = o else { return XCTFail("a currency row: \(o.copyText)") }
        XCTAssertEqual(value, "seam-fx", "the registry's currency.convert answered, not CurrencyService")
        XCTAssertEqual(detail, "seam-detail")
    }

    func testSharedStoresUsePreferencesDefaults() {
        let key = "files.frecency.v1"
        let saved = Preferences.defaults.object(forKey: key)
        addTeardownBlock {
            if let saved { Preferences.defaults.set(saved, forKey: key) } else { Preferences.defaults.removeObject(forKey: key) }
        }
        Preferences.defaults.removeObject(forKey: key)
        FrecencyStore.shared.record(path: "/Users/example/seam.txt", now: 1_000)
        FrecencyStore.shared.waitForPrune()
        XCTAssertTrue(Preferences.defaults.data(forKey: key) != nil, "FrecencyStore.shared writes Preferences.defaults")
    }
}
