import XCTest
@testable import ProsperApp

/// #2239: each session's X-ray drawer open/closed choice survives a Prosper restart (a fresh XrayPanels loads it from
/// Preferences.xrayRemembered); the Settings checkbox only decides a session with no stored choice. Offscreen: no window,
/// no event; the store is Preferences.defaults (a private suite under XCTest), put back after every row.
@MainActor
final class XrayRememberedTests: XCTestCase {
    private var savedChoices: Any?
    private var savedNew: Any?

    override func setUp() {
        super.setUp()
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        savedChoices = Preferences.defaults.object(forKey: "xrayRemembered")
        savedNew = Preferences.defaults.object(forKey: "xrayOpenWithNewSessions")
        Preferences.defaults.removeObject(forKey: "xrayRemembered")
    }

    override func tearDown() {
        for (k, v) in [("xrayRemembered", savedChoices), ("xrayOpenWithNewSessions", savedNew)] {
            if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
        }
        super.tearDown()
    }

    private func target(_ n: String, record: Bool = false) -> XrayTarget { XrayTarget(name: n, dir: "/Users/example/dch", record: record) }

    /// Checkbox on: the person closes api's drawer; after a restart api stays closed and an unseen session opens.
    /// Red when the store is not written or not loaded (restart reads the checkbox: api opens).
    func testClosedSurvivesRestartWithCheckboxOn() {
        Preferences.xrayOpenWithNewSessions = true
        let api = target("api"), web = target("web")
        let before = XrayPanels()
        before.remembered[api] = false
        let after = XrayPanels()   // a restart: loads from the store
        XCTAssertFalse(after.wants(api), "api, closed by the person, stays closed")
        XCTAssertTrue(after.wants(web), "an unseen session follows the checkbox (on)")
    }

    /// Checkbox off: the person opens api's drawer; after a restart api stays open and an unseen session stays closed.
    func testOpenSurvivesRestartWithCheckboxOff() {
        Preferences.xrayOpenWithNewSessions = false
        let api = target("api"), web = target("web")
        let before = XrayPanels()
        before.remembered[api] = true
        let after = XrayPanels()
        XCTAssertTrue(after.wants(api), "api, opened by the person, stays open")
        XCTAssertFalse(after.wants(web), "an unseen session follows the checkbox (off)")
    }

    /// The identity is name, dir and record: a record target and a live one with the same name keep their own choices.
    func testChoiceIsKeyedByNameDirAndRecord() {
        Preferences.xrayOpenWithNewSessions = true
        let live = target("api"), rec = target("api", record: true), other = XrayTarget(name: "api", dir: nil)
        let before = XrayPanels()
        before.remembered[rec] = false
        let after = XrayPanels()
        XCTAssertEqual(after.remembered[rec], false, "the record's choice came back")
        XCTAssertTrue(after.remembered[live] == nil && after.remembered[other] == nil, "the live and the remote target have none")
    }

    /// Past the cap the oldest choice is gone, in memory and in the store; the newest cap choices stay.
    func testStoreIsBoundedAndDropsTheOldest() {
        let panels = XrayPanels(), cap = XrayPanels.rememberedCap
        for i in 0...cap { panels.remembered[target("s\(i)")] = (i % 2 == 0) }   // cap + 1 choices
        XCTAssertEqual(panels.remembered.count, cap, "bounded")
        XCTAssertTrue(panels.remembered[target("s0")] == nil, "the oldest is dropped")
        XCTAssertEqual(panels.remembered[target("s\(cap)")], cap % 2 == 0, "the newest stays")
        let after = XrayPanels()
        XCTAssertEqual(after.remembered.count, cap, "the store is bounded too")
        XCTAssertTrue(after.remembered[target("s0")] == nil, "oldest gone after a restart")
        XCTAssertEqual(after.remembered[target("s1")], false, "the second oldest stays")
    }

    /// Changing a choice again makes it the newest: it outlives the cap while an untouched older one goes.
    func testAChangedChoiceIsTheNewest() {
        let panels = XrayPanels(), cap = XrayPanels.rememberedCap
        for i in 0..<cap { panels.remembered[target("s\(i)")] = true }
        panels.remembered[target("s0")] = false   // s0 is the newest now
        panels.remembered[target("extra")] = true
        XCTAssertEqual(panels.remembered[target("s0")], false, "the re-chosen one stays")
        XCTAssertTrue(panels.remembered[target("s1")] == nil, "the oldest untouched one went")
    }

    /// An undecodable store (another build, a hand edit) reads as no choices.
    func testUndecodableStoreReadsEmpty() {
        Preferences.defaults.set(Data("not json".utf8), forKey: "xrayRemembered")
        XCTAssertTrue(XrayPanels().remembered.isEmpty)
    }

    /// The operator's wording, pinned.
    func testSubtitleSaysTheChoiceIsRemembered() {
        XCTAssertEqual(AgentSessionsSection.openWithNewHint,
                       "New sessions start with the drawer open. Opening or closing it is remembered for each session regardless.")
    }
}
