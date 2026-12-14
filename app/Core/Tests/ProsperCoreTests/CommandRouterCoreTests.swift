import XCTest
@testable import ProsperCore

/// A scripted extension host: which extensions are live, and what each command answers on
/// each lane. Records every invoke so a test can tell the host was asked.
@MainActor
private final class FakeHost: CommandExtensionHost {
    var live: Set<String>
    var syncAnswers: [String: String] = [:]
    var asyncAnswers: [String: String] = [:]
    private(set) var asked: [String] = []

    init(live: Set<String>) { self.live = live }

    func extensionIsLive(_ extensionID: String) -> Bool { live.contains(extensionID) }
    func invokeSync(commandID: String, query: String) -> String? {
        asked.append("sync \(commandID) \(query)")
        return syncAnswers[commandID]
    }
    func invokeAsync(commandID: String, query: String) async -> String? {
        asked.append("async \(commandID) \(query)")
        return asyncAnswers[commandID]
    }
    func resolvePlaceholder(name: String, raw: String) -> String? { nil }   // #2559: the router never asks
}

/// Where a provider reads its host from, like the app's `CommandRouter.registry`.
@MainActor
private final class HostSlot {
    var host: FakeHost?
}

private struct FakePrefs: LauncherPreferences {
    var emojiSuggestionsEnabled = true
    var emojiGender = EmojiGender.neutral
    var emojiSkinTone = EmojiSkinTone.none
}

/// #2557: the launcher's answer steps in ProsperCore read the extension host and the
/// preferences only through their seams; the native engines answer when the host declines.
@MainActor
final class CommandRouterCoreTests: XCTestCase {

    private let allLive: Set<String> = [CommandRouterCore.calcID, CommandRouterCore.unitsID,
                                         CommandRouterCore.currencyID]

    /// A rate store nothing writes: every currency test here is answered by the host or gated
    /// off before the native service would read (or fetch) a rate.
    private func neverReadCurrency() -> CurrencyService {
        CurrencyService(defaults: UserDefaults(suiteName: "prosper-core-tests-\(UUID().uuidString)")!)
    }

    // MARK: calc

    func testCalcAnswerComesFromTheHostFirst() async {
        let host = FakeHost(live: allLive)
        host.syncAnswers["calc.eval"] = "host-answer"
        let answer = await CommandRouterCore.calcResult("2+3", host: { host })
        XCTAssertEqual(answer, "host-answer", "the extension answers before the native engine")
        XCTAssertEqual(host.asked, ["sync calc.eval 2+3"])
    }

    func testCalcFallsBackToNativeWhenTheHostDeclines() async {
        let host = FakeHost(live: allLive)
        let answer = await CommandRouterCore.calcResult("2+3", host: { host })
        XCTAssertEqual(answer, "5")
        XCTAssertEqual(host.asked, ["sync calc.eval 2+3"], "the host was asked first")
    }

    func testCalcAnswersNothingWhileItsExtensionIsOff() async {
        let host = FakeHost(live: [CommandRouterCore.unitsID, CommandRouterCore.currencyID])
        host.syncAnswers["calc.eval"] = "host-answer"
        let answer = await CommandRouterCore.calcResult("2+3", host: { host })
        XCTAssertTrue(answer == nil, "off means off: no native fallback either")
        XCTAssertEqual(host.asked, [], "an off extension is not invoked")
    }

    func testNoHostIsUngatedAndNative() async {
        let answer = await CommandRouterCore.calcResult("2+3", host: { nil })
        XCTAssertEqual(answer, "5")
    }

    func testTheHostIsReadAtEachCall() async {
        let slot = HostSlot()
        let provider: CommandRouterCore.HostProvider = { slot.host }
        let first = await CommandRouterCore.calcResult("2+3", host: provider)
        XCTAssertEqual(first, "5")
        let host = FakeHost(live: allLive)
        host.syncAnswers["calc.eval"] = "later-host"
        slot.host = host
        let second = await CommandRouterCore.calcResult("2+3", host: provider)
        XCTAssertEqual(second, "later-host", "a host set after launch is the one the same provider returns")
    }

    // MARK: units

    func testUnitAnswerComesFromTheHostFirst() async {
        let host = FakeHost(live: allLive)
        host.syncAnswers["unit.convert"] = "km\tm\t1000 metres (host)"
        let u = await CommandRouterCore.unitResult("1 km to m", host: { host })
        XCTAssertEqual(u?.title, "km → m")
        XCTAssertEqual(u?.value, "1000 metres (host)")
        XCTAssertEqual(u?.detail, "km → m")
    }

    func testUnitFallsBackToNativeOnAMalformedHostAnswer() async {
        let host = FakeHost(live: allLive)
        host.syncAnswers["unit.convert"] = "not a triple"
        let u = await CommandRouterCore.unitResult("1 km to m", host: { host })
        XCTAssertEqual(u?.value, "1000 m")
        XCTAssertEqual(host.asked, ["sync unit.convert 1 km to m"])
    }

    func testUnitAnswersNothingWhileItsExtensionIsOff() async {
        let host = FakeHost(live: [CommandRouterCore.calcID])
        let u = await CommandRouterCore.unitResult("1 km to m", host: { host })
        XCTAssertTrue(u == nil)
        XCTAssertEqual(host.asked, [])
    }

    // MARK: currency

    func testCurrencyAnswerComesFromTheHostAsyncLane() async {
        let host = FakeHost(live: allLive)
        host.asyncAnswers["currency.convert"] = "1.84 EUR\t2 USD → EUR (host)"
        let c = await CommandRouterCore.currencyResult("2 usd to eur", host: { host },
                                                       currency: neverReadCurrency())
        XCTAssertEqual(c?.value, "1.84 EUR")
        XCTAssertEqual(c?.detail, "2 USD → EUR (host)")
        XCTAssertEqual(host.asked, ["async currency.convert 2 usd to eur"])
    }

    func testCurrencyAnswersNothingWhileItsExtensionIsOff() async {
        let host = FakeHost(live: [CommandRouterCore.calcID, CommandRouterCore.unitsID])
        host.asyncAnswers["currency.convert"] = "1.84 EUR\tdetail"
        let c = await CommandRouterCore.currencyResult("2 usd to eur", host: { host },
                                                       currency: neverReadCurrency())
        XCTAssertTrue(c == nil)
        XCTAssertEqual(host.asked, [])
    }

    // MARK: time

    func testTimeAnswerIsNative() {
        XCTAssertTrue(CommandRouterCore.timeResult("2+3") == nil)
        let t = CommandRouterCore.timeResult("12 pm UTC in UTC")
        XCTAssertEqual(t?.value, "12:00")
    }

    // MARK: extensionLive

    func testExtensionLiveReadsTheHost() {
        XCTAssertTrue(CommandRouterCore.extensionLive("any", host: nil), "no host = ungated")
        let host = FakeHost(live: ["on"])
        XCTAssertTrue(CommandRouterCore.extensionLive("on", host: host))
        XCTAssertFalse(CommandRouterCore.extensionLive("off", host: host))
    }

    // MARK: emoji

    func testEmojiFollowsTheInjectedSwitch() {
        XCTAssertEqual(CommandRouterCore.emojiResult(":smile", prefs: FakePrefs())?.emoji, "😄")
        XCTAssertTrue(CommandRouterCore.emojiResult(":smile",
                                                    prefs: FakePrefs(emojiSuggestionsEnabled: false)) == nil,
                      "suggestions off: no emoji row")
        XCTAssertTrue(CommandRouterCore.emojiResult("smile", prefs: FakePrefs()) == nil, "needs the colon")
        XCTAssertTrue(CommandRouterCore.emojiResult(":", prefs: FakePrefs()) == nil, "needs a name")
    }

    func testEmojiUsesTheInjectedSkinToneAndGender() {
        let dark = CommandRouterCore.emojiResult(":thumbsup", prefs: FakePrefs(emojiSkinTone: .dark))
        XCTAssertEqual(dark?.emoji, "👍\u{1F3FF}")
        let female = CommandRouterCore.emojiResult(":shrug", prefs: FakePrefs(emojiGender: .female))
        XCTAssertEqual(female?.emoji, "🤷\u{200D}♀️")
        let neutral = CommandRouterCore.emojiResult(":shrug", prefs: FakePrefs(emojiGender: .neutral))
        XCTAssertEqual(neutral?.emoji, "🤷")
    }

    // MARK: modes and scoring moved with the router

    func testBuiltinTriggerLocksTheCodingAgent() {
        let m = ModeTrigger.match("G fix the build")
        XCTAssertEqual(m?.mode, .ext(id: CommandRouterCore.agentCommandID, title: "Coding Agent",
                                     icon: "sparkles", arg: nil))
        XCTAssertEqual(m?.stripped, "fix the build")
        XCTAssertTrue(ModeTrigger.match("ql x") == nil, "manifest triggers are the app's resolve")
    }

    func testIsSubsequence() {
        XCTAssertTrue(SearchScore.isSubsequence("amsetup", of: "audio midi setup"))
        XCTAssertFalse(SearchScore.isSubsequence("ssetup", of: "audio midi setup"))
    }
}
