import AppKit
import Carbon
import XCTest
@testable import ProsperApp
import ProsperShortcuts

/// #2522: the Agents window's drawer chords (Shift-Command-X, Z and `), rebindable in Settings, and Settings' Reset All
/// Shortcuts. Offscreen only: key events are built and handed to the pure route, never posted; every store write goes to
/// `Preferences.defaults` (the in-memory XCTest store) and is undone in a defer; no alert, menu or window is shown.
@MainActor
final class AgentsDrawerChordTests: XCTestCase {

    private func route(_ e: NSEvent, _ r: AgentsNSWindow.ResponderKind = .other, renaming: Bool = false,
                       form: Bool = false) -> AgentsNSWindow.KeyRoute {
        AgentsNSWindow.route(e, responder: r, sidebarFocused: false, terminalMode: true, renaming: renaming, form: form)
    }

    private func key(_ chars: String, _ mods: NSEvent.ModifierFlags, _ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(AgentsNSWindow.keyEvent(chars, mods, code))
    }

    private static let sc: NSEvent.ModifierFlags = [.command, .shift]

    /// Every drawer chord back to its default after a row (a rebind must never leak into another test).
    private func resetChords() { for c in AgentsDrawerChord.allCases { ShortcutStore.resetDrawerCombo(c) } }

    // MARK: the store

    /// Defaults are Shift-Command-X, Z and ` (key codes 7, 6, 50); a saved combo wins, a clear included; reset restores
    /// the default. Mutant 2522-default-grave (the both chord's default on another key) fails "the both chord's key".
    func testDrawerChordDefaultsSaveAndReset() {
        resetChords()
        defer { resetChords() }
        let mods = UInt32(cmdKey | shiftKey)
        XCTAssertEqual(ShortcutStore.drawerCombo(for: .context).chord, KeyCombo(keyCode: 7, carbonModifiers: mods, display: ""))
        XCTAssertEqual(ShortcutStore.drawerCombo(for: .activity).chord, KeyCombo(keyCode: 6, carbonModifiers: mods, display: ""))
        XCTAssertEqual(ShortcutStore.drawerCombo(for: .both).chord, KeyCombo(keyCode: 50, carbonModifiers: mods, display: ""),
                       "the both chord's key")
        XCTAssertTrue(AgentsDrawerChord.allCases.allSatisfy { ShortcutStore.savedDrawerCombo(for: $0) == nil }, "nothing saved")
        XCTAssertTrue(ShortcutStore.drawerKey(.both).hasPrefix("shortcut."), "synced with the other shortcuts")
        let k = KeyCombo(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), display: "\u{2303}\u{2318}K")
        ShortcutStore.setDrawerCombo(k, for: .both)
        XCTAssertEqual(ShortcutStore.drawerCombo(for: .both), k, "the saved combo wins")
        ShortcutStore.setDrawerCombo(unsetKeyCombo, for: .both)
        XCTAssertEqual(ShortcutStore.drawerCombo(for: .both), unsetKeyCombo, "a clear is kept")
        ShortcutStore.resetDrawerCombo(.both)
        XCTAssertEqual(ShortcutStore.drawerCombo(for: .both), AgentsDrawerChord.both.defaultCombo, "reset: the default")
    }

    // MARK: the matcher

    /// The defaults: X by key code (any layout), Z by its letter (a text field keeps Redo), ` by key code on US (Shift
    /// types "~") and on German (Shift types ">" there), from every responder. Command-` (no Shift) stays macOS's.
    /// Mutant 2522-grave-by-letter (the both chord matched by its letter) fails "US"; mutant 2522-no-both-route (the
    /// both chord routed as Context) fails "US".
    func testDefaultChordsRouteByTheirRules() throws {
        resetChords()
        for r in [AgentsNSWindow.ResponderKind.text, .terminal, .other] {
            XCTAssertEqual(route(try key("x", Self.sc, 7), r), .xray(.top), "X, \(r)")
            XCTAssertEqual(route(try key("\u{0447}", Self.sc, 7), r), .xray(.top), "X on Cyrillic, \(r)")
            XCTAssertEqual(route(try key("~", Self.sc, 50), r), .xrayBoth, "US, \(r)")
            XCTAssertEqual(route(try key(">", Self.sc, 50), r), .xrayBoth, "German, \(r)")
        }
        XCTAssertEqual(route(try key("z", Self.sc, 6)), .xray(.bottom))
        XCTAssertEqual(route(try key("z", Self.sc, 6), .text), .pass, "a text field keeps Redo")
        XCTAssertEqual(route(try key("z", Self.sc, 16)), .xray(.bottom), "Z by its letter (QWERTZ: key 16)")
        XCTAssertEqual(route(try key("y", Self.sc, 6)), .pass, "not by Z's key code")
        XCTAssertEqual(route(try key("`", .command, 50)), .pass, "Command-` stays macOS's window cycle")
        XCTAssertEqual(route(try key("~", Self.sc, 50), form: true), .swallow, "under the New session form")
        XCTAssertEqual(route(try key("~", Self.sc, 50), renaming: true), .pass, "the rename field keeps it")
        XCTAssertTrue(AgentsNSWindow.menuHintKey(try key("~", Self.sc, 50)), "a drawer key skips the view tree")
        XCTAssertTrue(AgentsNSWindow.keyTable.contains { $0.key == "`" && $0.mods == Self.sc && $0.keyCode == 50 && $0.route == .xrayBoth },
                      "in the Go menu's table")
    }

    /// A rebound chord routes by the stored combo and its old key no longer does; the table follows. Activity on another
    /// letter matches that letter (Y on QWERTZ is key 6); a cleared chord matches nothing and has no table row.
    /// Mutant 2522-table-static (the table keeps the default rows) fails "the table follows"; mutant 2522-mods-subset (the
    /// stored modifiers only contained in the event's) fails "exact modifiers"; mutant 2522-no-cmd-guard (drawerRoute's Command guard dropped) fails "no Command".
    func testReboundChordsRouteByTheStoredCombo() throws {
        resetChords()
        defer { resetChords() }
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .context)
        XCTAssertEqual(route(try key("k", [.command, .control], 40)), .xray(.top), "the rebound key")
        XCTAssertEqual(route(try key("k", [.command, .control, .shift], 40)), .pass, "exact modifiers")
        // a combo with no Command (only from a sync or a direct write: Settings refuses it) never routes
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 40, carbonModifiers: UInt32(optionKey), display: ""), for: .context)
        XCTAssertEqual(route(try key("k", .option, 40)), .pass, "no Command: not a drawer key")
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .context)
        XCTAssertEqual(route(try key("x", Self.sc, 7)), .pass, "the old key is free")
        XCTAssertTrue(AgentsNSWindow.keyTable.contains { $0.key == "k" && $0.keyCode == 40 && $0.route == .xray(.top) },
                      "the table follows")
        XCTAssertFalse(AgentsNSWindow.keyTable.contains { $0.keyCode == 7 && $0.mods == Self.sc }, "the old row is gone")
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 16, carbonModifiers: UInt32(cmdKey | shiftKey), display: ""), for: .activity)
        XCTAssertEqual(route(try key("y", Self.sc, 6)), .xray(.bottom), "Activity on Y: its letter")
        XCTAssertEqual(route(try key("z", Self.sc, 6)), .pass, "Z is free (Redo again)")
        ShortcutStore.setDrawerCombo(unsetKeyCombo, for: .both)
        XCTAssertEqual(route(try key("~", Self.sc, 50)), .pass, "cleared: no key")
        XCTAssertFalse(AgentsNSWindow.keyTable.contains { $0.route == .xrayBoth }, "cleared: no row")
        let both = AgentGoMenu.entries(splits: false).compactMap { $0 }.first { $0.title == "Show Context and Activity" }
        XCTAssertEqual(both?.key, "", "cleared: the item shows no key")
    }

    /// The both key's step from the drawer and the hidden band: closed opens both, one hidden shows both, both shown
    /// closes. Mutant 2522-both-hides-one (both shown hides one band) fails "both shown: closes".
    func testBothKeyStepTruthTable() {
        for h in [nil, XrayBand.top, .bottom] {
            XCTAssertEqual(XrayBothKeyStep.of(drawerOpen: false, hidden: h), .openBoth, "closed: \(String(describing: h))")
        }
        XCTAssertEqual(XrayBothKeyStep.of(drawerOpen: true, hidden: nil), .close, "both shown: closes")
        XCTAssertEqual(XrayBothKeyStep.of(drawerOpen: true, hidden: .top), .showBoth, "Context hidden")
        XCTAssertEqual(XrayBothKeyStep.of(drawerOpen: true, hidden: .bottom), .showBoth, "Activity hidden")
    }

    /// #2862: Open Browser Pane, Command-L by its letter: a chord of the window, its table and the Go menu only while the browser
    /// pane is on; off, the key goes where it went (a terminal swallows it, anything else gets it). Rebound and refused as the others.
    func testTheBrowserPaneChordIsThereWhileThePaneIsOn() throws {
        let was = (AgentWebPages.shared, AgentPaneLayout.splitsEnabled)
        resetChords()
        defer { resetChords(); (AgentWebPages.shared, AgentPaneLayout.splitsEnabled) = was }
        var on = true
        AgentPaneLayout.splitsEnabled = true
        AgentWebPages.shared = AgentWebPages()
        AgentWebPages.shared.isOn = { on }
        func inMenu() -> AgentGoMenu.Entry? { AgentGoMenu.entries(splits: true).compactMap { $0 }.first { $0.title == "Open Browser Pane" } }
        let l = try key("l", .command, 37)
        for r in [AgentsNSWindow.ResponderKind.text, .terminal, .page, .other] { XCTAssertEqual(route(l, r), .web, "\(r)") }
        XCTAssertEqual(route(try key("l", .command, 35)), .web, "by its letter (Dvorak)")
        XCTAssertEqual(route(try key("l", [.command, .control], 37)), .pass, "exact modifiers")
        XCTAssertEqual(route(l, renaming: true), .pass, "the rename field's")
        XCTAssertEqual(route(l, form: true), .swallow, "under the New session form")
        XCTAssertEqual(inMenu(), AgentGoMenu.Entry("Open Browser Pane", "l", .command, .key(.web)))
        XCTAssertTrue(AgentsNSWindow.keyTable.contains { $0.route == .web && $0.keyCode == 37 })
        on = false
        XCTAssertEqual(route(l, .terminal), .swallow, "off: as before in a terminal")
        XCTAssertEqual(route(l, .page), .pass, "off: the page's")
        XCTAssertTrue(inMenu() == nil)
        XCTAssertFalse(AgentsNSWindow.keyTable.contains { $0.route == .web })
        let w = AgentsNSWindow.windowChords, combo = AgentsDrawerChord.web.defaultCombo
        // #2861
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo, for: .both, windowChords: w, menuChords: []) == nil, "off: it holds no key")
        ShortcutStore.setDrawerCombo(combo, for: .both)
        on = true
        XCTAssertEqual(route(l), .xrayBoth, "on again: the chord the person gave the key to")
        XCTAssertFalse(AgentsNSWindow.keyTable.contains { $0.route == .web })
        ShortcutStore.resetDrawerCombo(.both)
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo, for: .web, windowChords: w, menuChords: []) == nil, "no key of the window or of the defaults has it")
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo, for: .both, windowChords: w, menuChords: [])?.contains("Open Browser Pane") ?? false)
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .web)
        XCTAssertEqual(route(try key("k", [.command, .control], 40)), .web, "rebound")
        XCTAssertEqual(route(l, .terminal), .swallow, "and Command-L is as before")
    }

    /// #2888: Ask About This Page, Shift-Command-L: nothing else has that key, it is there only while the browser pane is on,
    /// and a chord the person gave the key to before wins.
    func testTheAskChordIsFreeAndAPersonsOwnKeyThereWins() throws {
        let was = (AgentWebPages.shared, AgentPaneLayout.splitsEnabled)
        resetChords()
        defer { resetChords(); (AgentWebPages.shared, AgentPaneLayout.splitsEnabled) = was }
        var on = true
        AgentPaneLayout.splitsEnabled = true
        AgentWebPages.shared = AgentWebPages()
        AgentWebPages.shared.isOn = { on }
        func inMenu() -> AgentGoMenu.Entry? { AgentGoMenu.entries(splits: true).compactMap { $0 }.first { $0.title == "Ask About This Page" } }
        let l = try key("l", Self.sc, 37), combo = AgentsDrawerChord.ask.defaultCombo, w = AgentsNSWindow.windowChords
        XCTAssertEqual(AgentsDrawerChord.allCases.suffix(2), [.ask, .webToggle], "every drawer chord is asked first")
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo, for: .ask, windowChords: w, menuChords: []) == nil, "no key of the window or of the defaults has it")
        for r in [AgentsNSWindow.ResponderKind.text, .terminal, .page, .other] { XCTAssertEqual(route(l, r), .ask, "\(r)") }
        XCTAssertEqual(route(try key("l", Self.sc, 35)), .ask, "by its letter (Dvorak)")
        XCTAssertEqual(route(l, renaming: true), .pass, "the rename field's")
        XCTAssertEqual(route(l, form: true), .swallow, "under the New session form")
        XCTAssertEqual(inMenu(), AgentGoMenu.Entry("Ask About This Page", "l", Self.sc, .key(.ask)))
        on = false
        for r in [AgentsNSWindow.ResponderKind.text, .terminal, .page, .other] { XCTAssertEqual(route(l, r), .pass, "off: \(r)") }
        XCTAssertTrue(inMenu() == nil)
        ShortcutStore.setDrawerCombo(combo, for: .both)
        on = true
        XCTAssertEqual(route(l), .xrayBoth, "the chord the person gave the key to")
        XCTAssertEqual(inMenu()?.key, "")
        ShortcutStore.resetDrawerCombo(.both)
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .ask)
        XCTAssertEqual(route(try key("k", [.command, .control], 40)), .ask, "rebound")
        XCTAssertEqual(route(l), .pass)
    }

    // MARK: refusal

    /// A combo another Prosper shortcut holds is refused, naming it: another drawer chord, a window key, a built-in, a
    /// runner shortcut the person made. No Command: refused. A clear and a free combo: allowed. Mutant 2522-no-window-keys
    /// (the window keys not checked) fails "Find"; mutant 2522-no-cmd (Command not required) fails "needs Command".
    func testDrawerRefusalNamesTheHolder() {
        resetChords()
        // the stored value as it was, absent included (ShortcutDefaultsTests checks no shortcut.* key is left behind)
        let saved = Preferences.defaults.object(forKey: "shortcut.custom")
        defer { resetChords(); Preferences.defaults.set(saved, forKey: "shortcut.custom") }
        let w = AgentsNSWindow.windowChords
        func combo(_ code: Int, _ mods: Int) -> KeyCombo { KeyCombo(keyCode: UInt32(code), carbonModifiers: UInt32(mods), display: "") }
        let z = combo(kVK_ANSI_Z, cmdKey | shiftKey)
        XCTAssertTrue(ShortcutStore.drawerRefusal(z, for: .context, windowChords: w, menuChords: [])?.contains("Toggle Activity") ?? false,
                      "another drawer chord")
        XCTAssertTrue(ShortcutStore.drawerRefusal(z, for: .activity, windowChords: w, menuChords: []) == nil, "its own combo")
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo(kVK_ANSI_F, cmdKey), for: .both, windowChords: w, menuChords: [])?.contains("Find") ?? false,
                      "Find")
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo(kVK_ANSI_D, cmdKey), for: .both, windowChords: w, menuChords: [])?.contains("Split Right") ?? false,
                      "a pane key")
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo(kVK_Space, cmdKey), for: .both, windowChords: w, menuChords: [])?
            .contains(ShortcutAction.runner.title) ?? false, "a built-in")
        let k = combo(kVK_ANSI_K, cmdKey | shiftKey)
        ShortcutStore.setCustomShortcuts(ShortcutStore.customShortcuts() + [CustomShortcut(combo: k, prefix: "o ", label: "Open App")])
        XCTAssertTrue(ShortcutStore.drawerRefusal(k, for: .both, windowChords: w, menuChords: [])?.contains("Open App") ?? false, "a runner shortcut")
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo(kVK_ANSI_X, optionKey), for: .both, windowChords: w, menuChords: [])?
            .contains("needs Command") ?? false, "needs Command")
        XCTAssertTrue(ShortcutStore.drawerRefusal(unsetKeyCombo, for: .both, windowChords: w, menuChords: []) == nil, "a clear")
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo(kVK_ANSI_K, cmdKey | controlKey), for: .both, windowChords: w, menuChords: []) == nil,
                      "a free combo")
    }

    /// QA q1433 F1: the window reads its keys before the main menu, so a combo a main-menu item holds is refused, named
    /// "<Menu> > <Item>". A hand-built menu (never NSApp's, never shown). Mutant 2522-no-menu-check fails "Edit > Copy";
    /// 2522-menu-no-submenus fails "submenus walked"; 2522-menu-upper-no-shift fails "uppercase implies Shift";
    /// 2522-menu-case-sensitive fails "uppercase maps"; 2522-menu-go-not-skipped fails "the Go menu's drawer item".
    func testDrawerRefusalNamesAMainMenuHolder() {
        resetChords()
        defer { resetChords() }
        func item(_ t: String, _ k: String, _ m: NSEvent.ModifierFlags = .command, _ a: Selector? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = m
            return i
        }
        let main = NSMenu(title: "Main")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        edit.items = [item("Copy", "c"), item("Paste and Match Style", "V", [.command, .option]), item("Untitled", "")]
        let findItem = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        let find = NSMenu(title: "Find")
        find.items = [item("Find Next", "g")]
        findItem.submenu = find
        edit.addItem(findItem)
        editItem.submenu = edit
        let goItem = NSMenuItem(title: "Go", action: nil, keyEquivalent: "")
        let go = NSMenu(title: "Go")
        go.items = [item("Toggle Context", "x", [.command, .shift], #selector(AgentGoMenu.pick(_:))),
                    item("Back", "[", .command, #selector(AgentGoMenu.pick(_:)))]
        goItem.submenu = go
        main.items = [editItem, goItem]
        let menu = ShortcutStore.menuChords(from: main)
        func combo(_ code: Int, _ mods: Int) -> KeyCombo { KeyCombo(keyCode: UInt32(code), carbonModifiers: UInt32(mods), display: "") }
        func refusal(_ c: KeyCombo, _ d: AgentsDrawerChord = .context) -> String? {
            ShortcutStore.drawerRefusal(c, for: d, windowChords: [], menuChords: menu)
        }
        XCTAssertTrue(refusal(combo(kVK_ANSI_C, cmdKey))?.contains("Edit > Copy") ?? false, "Edit > Copy")
        XCTAssertTrue(refusal(combo(kVK_ANSI_G, cmdKey))?.contains("Edit > Find > Find Next") ?? false, "submenus walked")
        XCTAssertTrue(refusal(combo(kVK_ANSI_V, cmdKey | optionKey)) == nil, "uppercase implies Shift")
        XCTAssertTrue(refusal(combo(kVK_ANSI_V, cmdKey | optionKey | shiftKey))?.contains("Paste and Match Style") ?? false,
                      "uppercase maps")
        XCTAssertTrue(refusal(combo(kVK_ANSI_X, cmdKey | shiftKey)) == nil, "the Go menu's drawer item")
        XCTAssertTrue(refusal(combo(kVK_ANSI_LeftBracket, cmdKey))?.contains("Go > Back") ?? false, "another Go item still holds")
        XCTAssertEqual(menu.count, 4, "no entry for an item without a key or for a submenu holder")
        XCTAssertTrue(KeyCombo.menuChord(keyEquivalent: "C", mask: .command)
                      == combo(kVK_ANSI_C, cmdKey | shiftKey), "a Shift-letter equivalent")
        XCTAssertTrue(KeyCombo.menuChord(keyEquivalent: "\u{F704}", mask: .command) == combo(kVK_F1, cmdKey), "a function key")
        XCTAssertTrue(KeyCombo.menuChord(keyEquivalent: "{", mask: .command) == nil, "an unknown character")
    }

    /// Edit > Redo's ⇧⌘Z is shared with the Activity chord by design (#2488: a text field gets Redo), so it never refuses;
    /// another menu key still does. Mutant 2522-menu-no-redo-exempt fails "Redo shared".
    func testMenuRedoDoesNotRefuseTheActivityChord() {
        resetChords()
        defer { resetChords() }
        let main = NSMenu(title: "Main")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        let redo = NSMenuItem(title: "Redo", action: nil, keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.items = [redo, NSMenuItem(title: "Copy", action: nil, keyEquivalent: "c")]
        editItem.submenu = edit
        main.items = [editItem]
        let menu = ShortcutStore.menuChords(from: main)
        let z = KeyCombo(keyCode: UInt32(kVK_ANSI_Z), carbonModifiers: UInt32(cmdKey | shiftKey), display: "")
        let c = KeyCombo(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(cmdKey), display: "")
        XCTAssertTrue(ShortcutStore.drawerRefusal(z, for: .activity, windowChords: [], menuChords: menu) == nil, "Redo shared")
        XCTAssertTrue(ShortcutStore.drawerRefusal(c, for: .activity, windowChords: [], menuChords: menu)?
            .contains("Edit > Copy") ?? false, "Copy still refused")
    }

    /// Settings' write-back: a refused combo is not saved and the model names why; a free one is saved and clears it.
    /// Mutant 2522-save-refused (the refusal still saves) fails "not saved".
    func testSettingsRefusesATakenComboAndSavesAFreeOne() {
        _ = NSApplication.shared   // setDrawerChord reads NSApp.mainMenu, and this class can run alone
        resetChords()
        defer { resetChords() }
        let m = SettingsModel()
        let taken = KeyCombo(keyCode: UInt32(kVK_ANSI_X), carbonModifiers: UInt32(cmdKey | shiftKey), display: "")
        XCTAssertFalse(m.setDrawerChord(taken, for: .both))
        XCTAssertTrue(ShortcutStore.savedDrawerCombo(for: .both) == nil, "not saved")
        XCTAssertTrue(m.shortcutRefusal?.contains("Toggle Context") ?? false, "named")
        let free = KeyCombo(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey | controlKey), display: "")
        XCTAssertTrue(m.setDrawerChord(free, for: .both))
        XCTAssertEqual(ShortcutStore.drawerCombo(for: .both), free)
        XCTAssertEqual(m.drawerCombos[.both], free)
        XCTAssertTrue(m.shortcutRefusal == nil, "cleared")
        m.resetDrawerChord(.both)
        XCTAssertEqual(m.drawerCombos[.both], AgentsDrawerChord.both.defaultCombo)
        XCTAssertTrue(ShortcutStore.savedDrawerCombo(for: .both) == nil)
    }

    /// The catalog lists the three chords, Open Browser Pane and Ask About This Page as Agents Window rows with their defaults (reset offered, not user-made) when
    /// given; none when not (the window unavailable).
    func testCatalogRowsForTheDrawerChords() {
        let none = ShortcutCatalog.build(prosperActions: [], combos: [:])
        XCTAssertFalse(none.contains { $0.kind == .agentsWindow })
        let rows = ShortcutCatalog.build(prosperActions: [], combos: [:], drawerCombos: [:]).filter { $0.kind == .agentsWindow }
        XCTAssertEqual(rows.map(\.title), ["Toggle Context", "Toggle Activity", "Toggle Context and Activity", "Open Browser Pane", "Ask About This Page", "Hide or Show Browser Pane"])
        XCTAssertTrue(rows.allSatisfy { $0.defaultCombo == $0.combo && !$0.isUserCreated && $0.category == "Agents Window" })
    }

    // MARK: reset all

    /// Reset All: every built-in shortcut and drawer chord back to its default (cleared ones too); runner and app
    /// shortcuts the person made are kept. Mutant 2522-reset-all-skips-drawer (drawer chords left) fails "drawer chords
    /// reset"; mutant 2522-reset-all-custom (custom shortcuts dropped too) fails "custom kept"; mutant 2522-reset-all-overrides (the overrides kept) fails "keybinding overrides dropped".
    func testResetAllRestoresBuiltInsAndKeepsCustomShortcuts() {
        // the stored values as they were, absent included (ShortcutDefaultsTests checks no shortcut.* key is left behind)
        let rawKeys = ["shortcut.custom", "shortcut.apps", ShortcutStore.extensionKeybindingsKey]
        let raw = rawKeys.map { Preferences.defaults.object(forKey: $0) }
        let savedActions = ShortcutAction.allCases.map { ($0, ShortcutStore.savedCombo(for: $0)) }
        defer {
            for (k, v) in zip(rawKeys, raw) { Preferences.defaults.set(v, forKey: k) }
            for (a, c) in savedActions { if let c { ShortcutStore.setCombo(c, for: a) } else { ShortcutStore.reset(a) } }
            resetChords()
        }
        let k = KeyCombo(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey | optionKey), display: "")
        ShortcutStore.setCombo(k, for: .clipboard)
        ShortcutStore.setCombo(unsetKeyCombo, for: .runner)
        ShortcutStore.setDrawerCombo(unsetKeyCombo, for: .context)
        ShortcutStore.setDrawerCombo(k, for: .both)
        let custom = [CustomShortcut(combo: KeyCombo(keyCode: 3, carbonModifiers: UInt32(cmdKey | optionKey), display: ""),
                                     prefix: "> ", label: "Run Shell Command")]
        let apps = [AppShortcut(target: "com.example.app", combo: KeyCombo(keyCode: 2, carbonModifiers: UInt32(cmdKey | optionKey),
                                                                           display: ""), name: "Example")]
        ShortcutStore.setCustomShortcuts(custom)
        ShortcutStore.setAppShortcuts(apps)
        ShortcutStore.setExtensionKeybinding(unsetKeyCombo, for: "com.example.ext.cmd")   // an override (here: turned off)
        let m = SettingsModel()
        var changed = 0
        m.onShortcutsChanged = { changed += 1 }
        m.resetAllShortcuts()
        XCTAssertTrue(ShortcutAction.allCases.allSatisfy { ShortcutStore.savedCombo(for: $0) == nil }, "built-ins reset")
        XCTAssertEqual(ShortcutStore.combo(for: .runner), ShortcutAction.runner.defaultCombo, "a cleared one too")
        XCTAssertTrue(AgentsDrawerChord.allCases.allSatisfy { ShortcutStore.savedDrawerCombo(for: $0) == nil }, "drawer chords reset")
        XCTAssertEqual(m.drawerCombos[.both], AgentsDrawerChord.both.defaultCombo, "the model shows the defaults")
        XCTAssertEqual(m.shortcutCombos[.clipboard], ShortcutAction.clipboard.defaultCombo)
        XCTAssertEqual(ShortcutStore.customShortcuts(), custom, "custom kept")
        XCTAssertEqual(ShortcutStore.appShortcuts(), apps, "app shortcuts kept")
        XCTAssertTrue(ShortcutStore.extensionKeybindings().isEmpty, "keybinding overrides dropped")
        XCTAssertTrue(m.extensionKeybindings.isEmpty, "the model shows the manifest defaults")
        XCTAssertEqual(changed, 1, "re-registered once")
        XCTAssertTrue(ResetAllShortcutsButton.alertMessage.contains("created yourself"), "the alert says what is kept")
        XCTAssertTrue(ResetAllShortcutsButton.alertMessage.contains("extension's own keybindings"), "and that those reset")
    }
}
