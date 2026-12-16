import Carbon
@testable import ProsperEngineKernel
import XCTest

@testable import ProsperApp
import ProsperShortcuts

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
        withRow(title: "Agent Sessions\u{2026}", action: .agentSessions, saved: saved, registered: registered, body)
    }

    /// #2532: the same for any of the five rows: raw saved combo and registered set put back afterwards.
    @MainActor
    private func withRow(title: String, action: ShortcutAction, saved: KeyCombo?, registered: Set<ShortcutAction>,
                         _ body: (NSMenuItem) -> Void) {
        XCTAssertTrue(Preferences.defaults is XCTestDefaults, "never the app's or the operator's defaults")
        guard Preferences.defaults is XCTestDefaults else { return }
        let storeKey = "shortcut.\(action.rawValue)"
        let rawBefore = Preferences.defaults.object(forKey: storeKey)
        let registeredBefore = ShortcutStore.registeredBuiltIns
        defer {
            if let rawBefore { Preferences.defaults.set(rawBefore, forKey: storeKey) }
            else { Preferences.defaults.removeObject(forKey: storeKey) }
            ShortcutStore.registeredBuiltIns = registeredBefore
        }
        if let saved { ShortcutStore.setCombo(saved, for: action) }
        ShortcutStore.registeredBuiltIns = registered
        let bar = NSStatusBar()
        let controller = MenuBarController(
            onOpenRunner: {}, onOpenClipboard: {}, onOpenSettings: {},
            onCheckForUpdates: {}, onRerunSetup: {}, onRestart: {}, onQuit: {}, statusBar: bar)
        defer { bar.removeStatusItem(controller.statusItem) }
        let menu = controller.buildMenu()
        let rows = menu.items.filter { $0.title == title }
        XCTAssertEqual(rows.count, 1, "the \(title) row")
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

    // MARK: - #2532: a glyph only for a hotkey that registered, all five rows

    private struct Row { let title: String; let action: ShortcutAction }
    private let fiveRows = [
        Row(title: "Command Runner\u{2026}", action: .runner),
        Row(title: "Clipboard History\u{2026}", action: .clipboard),
        Row(title: "Coding Agent\u{2026}", action: .agent),
        Row(title: "Agent Sessions\u{2026}", action: .agentSessions),
        Row(title: "Settings\u{2026}", action: .settings),
    ]
    private let ctrlOptJ = KeyCombo(keyCode: UInt32(kVK_ANSI_J), carbonModifiers: UInt32(controlKey | optionKey),
                                    display: "\u{2303}\u{2325}J")

    @MainActor
    func testEveryRowShowsItsShortcutWhenItsHotkeyRegistered() {
        for r in fiveRows {
            withRow(title: r.title, action: r.action, saved: ctrlOptJ, registered: [r.action]) { row in
                XCTAssertEqual(row.keyEquivalent, "j", r.title)
                XCTAssertEqual(row.keyEquivalentModifierMask, [.control, .option], r.title)
            }
        }
    }

    @MainActor
    func testEveryRowShowsNoShortcutWhenItsHotkeyDidNotRegister() {
        for r in fiveRows {
            let others = Set(ShortcutAction.allCases).subtracting([r.action])
            withRow(title: r.title, action: r.action, saved: ctrlOptJ, registered: others) { row in
                XCTAssertEqual(row.keyEquivalent, "", r.title)
                XCTAssertTrue(row.keyEquivalentModifierMask.isEmpty, r.title)
            }
        }
    }

    func testRegisteredActionsKeepsOnlyWhatTheSystemAccepted() {
        let got = ShortcutStore.registeredActions([
            (action: .runner, isRegistered: true),
            (action: .clipboard, isRegistered: false),
            (action: .agent, isRegistered: true),
            (action: .agentSessions, isRegistered: false),
            (action: .settings, isRegistered: true),
        ])
        XCTAssertTrue(got == [.runner, .agent, .settings], "a refused combo is not in the set")
        XCTAssertTrue(ShortcutStore.registeredActions([]).isEmpty)
        XCTAssertTrue(ShortcutStore.registeredActions([(action: .runner, isRegistered: false)]).isEmpty)
    }
}
