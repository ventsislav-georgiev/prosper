import Carbon
import XCTest

@testable import ProsperApp

final class MenuBarControllerTests: XCTestCase {
    private let pos = "NSStatusItem Preferred Position "
    private let vis = "NSStatusItem Visible "

    private func suite() -> UserDefaults {
        scratchDefaults("MenuBarControllerTests")
    }

    func testCarriesPositionAndVisibilityWhenNewKeyAbsent() {
        let d = suite()
        d.set(1234.0, forKey: pos + "Item-0")
        d.set(false, forKey: vis + "Item-0")
        MenuBarController.carryAutosave(from: "Item-0", to: "ProsperLauncher", in: d)
        XCTAssertEqual(d.double(forKey: pos + "ProsperLauncher"), 1234.0)
        XCTAssertEqual(d.object(forKey: vis + "ProsperLauncher") as? Bool, false)
    }

    func testKeepsExistingNewKeys() {
        let d = suite()
        d.set(1234.0, forKey: pos + "Item-0")
        d.set(false, forKey: vis + "Item-0")
        d.set(99.0, forKey: pos + "ProsperLauncher")
        d.set(true, forKey: vis + "ProsperLauncher")
        MenuBarController.carryAutosave(from: "Item-0", to: "ProsperLauncher", in: d)
        XCTAssertEqual(d.double(forKey: pos + "ProsperLauncher"), 99.0)
        XCTAssertEqual(d.object(forKey: vis + "ProsperLauncher") as? Bool, true)
    }

    func testNoOldValueWritesNothing() {
        let d = suite()
        MenuBarController.carryAutosave(from: "Item-0", to: "ProsperLauncher", in: d)
        XCTAssertNil(d.object(forKey: pos + "ProsperLauncher"))
        XCTAssertNil(d.object(forKey: vis + "ProsperLauncher"))
    }

    // MARK: - #2531: the Agent Sessions row shows its shortcut

    /// Builds the controller on a private bar (never the system one), opens its menu value (no real NSMenu is shown)
    /// and hands back the "Agent Sessions…" row. Puts back the raw saved combo and the registered set afterwards.
    @MainActor
    private func withAgentSessionsRow(saved: KeyCombo?, registered: Set<ShortcutAction>,
                                      _ body: (NSMenuItem) -> Void) {
        XCTAssertTrue(Preferences.defaults is XCTestDefaults, "never the app's or the operator's defaults")
        guard Preferences.defaults is XCTestDefaults else { return }
        let storeKey = "shortcut.agentSessions"
        let rawBefore = Preferences.defaults.object(forKey: storeKey)
        let registeredBefore = ShortcutStore.registeredBuiltIns
        defer {
            if let rawBefore { Preferences.defaults.set(rawBefore, forKey: storeKey) }
            else { Preferences.defaults.removeObject(forKey: storeKey) }
            ShortcutStore.registeredBuiltIns = registeredBefore
        }
        if let saved { ShortcutStore.setCombo(saved, for: .agentSessions) }
        ShortcutStore.registeredBuiltIns = registered
        let bar = NSStatusBar()
        let controller = MenuBarController(
            onOpenRunner: {}, onOpenClipboard: {}, onOpenSettings: {},
            onCheckForUpdates: {}, onRerunSetup: {}, onRestart: {}, onQuit: {}, statusBar: bar)
        defer { bar.removeStatusItem(controller.statusItem) }
        let menu = controller.buildMenu()
        let rows = menu.items.filter { $0.title == "Agent Sessions\u{2026}" }
        XCTAssertEqual(rows.count, 1, "the Agent Sessions row")
        guard let row = rows.first else { return }
        body(row)
    }

    @MainActor
    func testAgentSessionsRowShowsTheConfiguredShortcutWhenRegistered() {
        let combo = KeyCombo(keyCode: UInt32(kVK_ANSI_J), carbonModifiers: UInt32(cmdKey | shiftKey), display: "⇧⌘J")
        withAgentSessionsRow(saved: combo, registered: [.agentSessions]) { row in
            XCTAssertEqual(row.keyEquivalent, "j")
            XCTAssertEqual(row.keyEquivalentModifierMask, [.command, .shift])
        }
    }

    @MainActor
    func testAgentSessionsRowShowsTheDefaultShortcutWhenNothingIsSaved() {
        withAgentSessionsRow(saved: nil, registered: [.agentSessions]) { row in
            XCTAssertEqual(row.keyEquivalent, "s")
            XCTAssertEqual(row.keyEquivalentModifierMask, [.option, .shift])
        }
    }

    @MainActor
    func testAgentSessionsRowShowsNoShortcutWhenItStoodDown() {
        withAgentSessionsRow(saved: nil, registered: []) { row in
            XCTAssertEqual(row.keyEquivalent, "")
            XCTAssertTrue(row.keyEquivalentModifierMask.isEmpty)
        }
    }

    @MainActor
    func testAgentSessionsRowShowsNoShortcutWhenTheComboIsUnset() {
        withAgentSessionsRow(saved: unsetKeyCombo, registered: [.agentSessions]) { row in
            XCTAssertEqual(row.keyEquivalent, "")
            XCTAssertTrue(row.keyEquivalentModifierMask.isEmpty)
        }
    }
}
