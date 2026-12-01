import XCTest
@testable import ProsperApp

/// #2263: the X-ray drawer's open/closed state is one value for the Agent Sessions window (XrayPanels.drawerOpen), kept
/// across a Prosper restart (a fresh XrayPanels loads it from Preferences.xrayDrawerOpen); the first read seeds it from the
/// dropped "open with new sessions" setting and removes that key and #2239's per-session store. The switch rows are
/// XrayDockTests. Offscreen: no window, no event; the store is Preferences.defaults (a private suite under XCTest), put
/// back after every row.
@MainActor
final class XrayRememberedTests: XCTestCase {
    private static let keys = ["xrayDrawerOpen", "xrayOpenWithNewSessions", "xrayRemembered"]
    private var saved: [Any?] = []

    override func setUp() {
        super.setUp()
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        saved = Self.keys.map { Preferences.defaults.object(forKey: $0) }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
    }

    override func tearDown() {
        for (k, v) in zip(Self.keys, saved) {
            if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
        }
        super.tearDown()
    }

    /// Closed, then open: a restart (a new XrayPanels over the same defaults) reads what the person left.
    func testTheStateSurvivesARestart() {
        for open in [false, true, false] {
            let before = XrayPanels()
            before.drawerOpen = open
            XCTAssertEqual(XrayPanels().drawerOpen, open, "after a restart: \(open)")
        }
    }

    /// The first read after #2263 seeds the state from the old setting (unset: on, #2144), stores it, and removes the old
    /// setting and the per-session store; a later old key is never read again. Mutant 2263-no-seed (the seed reads the
    /// default only) fails the "off" line.
    func testTheFirstReadSeedsFromTheOldSettingAndRemovesTheOldKeys() {
        let d = Preferences.defaults
        for old in [false, true, nil] as [Bool?] {
            for k in Self.keys { d.removeObject(forKey: k) }
            if let old { d.set(old, forKey: "xrayOpenWithNewSessions") }
            d.set(Data("[]".utf8), forKey: "xrayRemembered")
            let want = old ?? true
            XCTAssertEqual(XrayPanels().drawerOpen, want, "seeded from \(String(describing: old)): \(old == false ? "off" : "on")")
            XCTAssertEqual(d.object(forKey: "xrayDrawerOpen") as? Bool, want, "stored")
            XCTAssertTrue(d.object(forKey: "xrayOpenWithNewSessions") == nil, "the old setting is gone")
            XCTAssertTrue(d.object(forKey: "xrayRemembered") == nil, "the per-session store is gone")
            d.set(!want, forKey: "xrayOpenWithNewSessions")
            XCTAssertEqual(Preferences.xrayDrawerOpen, want, "once: the stored state wins over a stray old key")
        }
    }
}
