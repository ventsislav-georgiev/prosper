import AppKit
import Carbon
import ProsperCore
import ProsperLauncher
import ProsperShortcuts
import XCTest
@testable import ProsperApp
@testable import ProsperEngineKernel
@testable import ProsperExtensions

/// #3021: the Process Inspector's shell: its extension and gate, its shortcut, its runner entry and its window. No window is
/// shown (`present` and `rememberFrame` are recorders), no hot key is registered (the rows read what would be), and the
/// stores are the scratch ones. Of the life cycle rows, "failed rollback" and "foreign signer" do not apply: opening writes
/// nothing and loads no code.
@MainActor
final class ProcessInspectorWindowTests: XCTestCase {
    private static let id = "com.prosper.processinspector"

    private var app: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    private var shipped: URL { app.appendingPathComponent("Sources/ProsperApp/Resources/extensions/processinspector", isDirectory: true) }

    /// A registry over the shipped extension alone; `enabled` nil: a fresh install.
    private func registry(enabled: [String]?, disabled: [String]? = nil) throws -> ExtensionRegistry {
        let root = tempDir("processinspector-ext"), system = root.appendingPathComponent("system", isDirectory: true)
        try FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: shipped, to: system.appendingPathComponent("processinspector", isDirectory: true))
        let d = scratchDefaults("processinspector")
        if let enabled { d.set(enabled, forKey: "enabledExtensionIDs") }
        if let disabled { d.set(disabled, forKey: "disabledExtensionIDs") }
        return GateFixture(systemDir: system, userDir: root.appendingPathComponent("user"), defaults: d).registry()
    }

    @MainActor private final class Rig {
        let w = ProcessInspectorWindow()
        let feed = ProcessFeed([fakeProcess(1)])
        var presented: [NSWindow] = [], frames = 0, covered = false
        init(on: Bool = true) {
            w.present = { [unowned self] in presented.append($0) }
            w.rememberFrame = { [unowned self] _ in frames += 1 }
            w.makeModel = { [unowned self] in feed.model() }
            w.isCovered = { [unowned self] _ in covered }
            w.extLive = on
        }
    }

    private func rig(on: Bool = true) -> Rig {
        let r = Rig(on: on)
        addTeardownBlock { @MainActor in r.w.window?.close() }
        return r
    }

    // MARK: the extension

    func testTheExtensionIsOffOnAFreshInstallAndInAnOlderVersionsList() throws {
        let m = try ExtensionLoader.load(directory: shipped, isSystem: true, hostVersion: "0.0.0").manifest
        XCTAssertEqual(m.extension.id, Self.id)
        XCTAssertEqual(m.extension.title, "Process Inspector")
        XCTAssertEqual(m.extension.isSystem, true)
        XCTAssertEqual(m.extension.defaultDisabled, true)
        XCTAssertEqual(m.contributes?.allSettingsSections.map(\.id), ["processinspector"])
        XCTAssertTrue(NSImage(systemSymbolName: "waveform.path.ecg.rectangle", accessibilityDescription: nil) != nil, "the symbol exists")

        func isLive(_ enabled: [String]?, _ disabled: [String]? = nil) throws -> Bool {
            try XCTUnwrap(registry(enabled: enabled, disabled: disabled).record(id: Self.id)).isLive
        }
        XCTAssertFalse(try isLive(nil), "a fresh install")
        XCTAssertFalse(try isLive(["com.prosper.agentisland"], ["com.prosper.calc"]), "a list from before it")
        XCTAssertTrue(try isLive([Self.id], []), "turned on")
    }

    func testTheAppPushesTheGateAtLaunchAndAtEachChange() throws {
        let text = try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/AppDelegate.swift"), encoding: .utf8)
        XCTAssertTrue(text.contains(#"record(id: "com.prosper.processinspector")?.isLive ?? false"#), "live = enabled and trusted")
        let parts = text.components(separatedBy: "extensions.onEnabledChanged = {")
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.first?.components(separatedBy: "ProcessInspectorWindow.shared.extLive = processInspectorExtLive").count, 2, "at launch")
        XCTAssertEqual(parts.last?.components(separatedBy: "ProcessInspectorWindow.shared.extLive = self.processInspectorExtLive").count, 2, "at a change")
        XCTAssertEqual(text.components(separatedBy: "addWindow(.processInspector)").count, 2, "its key is offered for registration")
        let settings = try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/SettingsWindow.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("            footer = AnyView(Group { ProcessInspectorPane(); ProcessMenuBarSettings(); ProcessNoticePane("), "its Settings page has the shortcut row, the menu bar and the notices")
        XCTAssertEqual(parts.first?.components(separatedBy: "ProcessMenuBar.shared.extLive = processInspectorExtLive").count, 2, "#3440: at launch")
        XCTAssertEqual(parts.first?.components(separatedBy: "ProcessMenuBar.openSmall = { ProcessInspectorWindow.shared.small.clicked($0, $1) }").count, 2, "#3441: a click opens the small window")
        XCTAssertEqual(parts.last?.components(separatedBy: "ProcessMenuBar.shared.extLive = self.processInspectorExtLive").count, 2, "#3440: at a change")
    }

    // MARK: the shortcut

    func testTheShortcutHasItsDefaultKeyAndItsOwnId() {
        let a = ShortcutAction.processInspector
        XCTAssertEqual(a.title, "Open Process Inspector")
        XCTAssertEqual(a.defaultCombo.chord, KeyCombo(keyCode: UInt32(kVK_Delete), carbonModifiers: UInt32(optionKey | shiftKey), display: "").chord, "#3466")
        XCTAssertEqual(a.defaultCombo.display, "⇧⌥⌫")
        XCTAssertEqual(a.defaultCombo.label, "⌥⇧⌫", "the sign of the app's other Backspace chords")
        XCTAssertEqual(KeyCombo.parse("alt+shift+backspace")?.chord, a.defaultCombo.chord)
        XCTAssertEqual(a.owningExtensionID, Self.id)
        XCTAssertEqual(a.hotKeyId, 24)
        let ids = ShortcutAction.allCases.map(\.hotKeyId)
        XCTAssertEqual(Set(ids).count, ids.count, "each fixed action has its own id")
        XCTAssertTrue(ids.allSatisfy { $0 >= 1 && $0 < GlobalHotKey.customIdBase }, "below the custom shortcuts' range")
    }

    /// #3466: nobody chose the default, so it gives way to a binding of the person, and comes back when that is gone. No hotkey is made.
    func testTheDefaultKeyOnlyWhileTheExtensionIsOnAndNeverOverAKeyOfThePerson() throws {
        XCTAssertTrue(Preferences.defaults is XCTestDefaults, "never the app's or the operator's defaults")
        guard Preferences.defaults is XCTestDefaults else { return }
        let hooks = SettingsHooks.shared, kept = hooks.onShortcutsChanged, a = ShortcutAction.processInspector, key = a.defaultCombo
        var reran = 0
        hooks.onShortcutsChanged = { reran += 1 }
        defer {
            hooks.onShortcutsChanged = kept
            ShortcutStore.reset(a)
            Preferences.defaults.removeObject(forKey: ShortcutStore.appsKey)
        }
        ShortcutStore.reset(a)
        Preferences.defaults.removeObject(forKey: ShortcutStore.appsKey)
        let on = try registry(enabled: [Self.id]), off = try registry(enabled: nil)
        func registered(_ r: ExtensionRegistry?) -> [KeyCombo] {
            let held = ShortcutStore.heldChords(isAvailable: { $0.isAvailable(registry: r) }, appResolves: { _ in true }, extensionCombos: [], ruleTriggers: [])
            return ShortcutStore.builtInRegistrations([(action: a, payload: 1)], isAvailable: { $0.isAvailable(registry: r) }, held: held).map(\.combo)
        }
        XCTAssertEqual(registered(on), [key])
        XCTAssertEqual(registered(off), [], "the extension is off")
        XCTAssertEqual(registered(nil), [])
        ShortcutStore.setAppShortcuts([AppShortcut(target: "com.example.fake", combo: key, name: "Fake App")])
        XCTAssertEqual(registered(on), [], "the person's own binding has the key")
        ActionShortcutSection.save(key, for: a)
        XCTAssertEqual(registered(on), [key], "chosen by the person, it is a choice")
        ActionShortcutSection.reset(a)
        XCTAssertTrue(ShortcutStore.savedCombo(for: a) == nil, "a reset forgets the choice")
        XCTAssertEqual(registered(on), [])
        ShortcutStore.setAppShortcuts([])
        XCTAssertEqual(registered(on), [key], "the binding is gone")
        ActionShortcutSection.save(unsetKeyCombo, for: a)
        XCTAssertEqual(registered(on), [], "cleared stays cleared")
        XCTAssertEqual(reran, 3, "each applies at once")
        XCTAssertEqual(ShortcutCatalog.build(prosperActions: [a], combos: [:]).first?.defaultCombo, key, "the list of shortcuts has its reset")
        XCTAssertTrue(ShortcutCatalog.keyRuleNote(a, saved: false, combo: key, keyRuleChords: [key.chord]) != nil, "and says why it is off")
    }

    /// Recorded in Settings, the key is registered while the extension is on, and only then.
    func testARecordedKeyIsRegisteredOnlyWhileTheExtensionIsOn() throws {
        XCTAssertTrue(Preferences.defaults is XCTestDefaults, "never the app's or the operator's defaults")
        guard Preferences.defaults is XCTestDefaults else { return }
        let hooks = SettingsHooks.shared, kept = hooks.onShortcutsChanged
        var reran = 0
        hooks.onShortcutsChanged = { reran += 1 }
        defer { hooks.onShortcutsChanged = kept; ShortcutStore.reset(.processInspector) }
        let on = try registry(enabled: [Self.id]), off = try registry(enabled: nil)
        func registered(_ r: ExtensionRegistry?) -> [KeyCombo] {
            ShortcutStore.builtInRegistrations([(action: ShortcutAction.processInspector, payload: 1)],
                                               isAvailable: { $0.isAvailable(registry: r) }, held: []).map(\.combo)
        }
        ShortcutStore.reset(.processInspector)
        XCTAssertEqual(registered(on), [ShortcutAction.processInspector.defaultCombo], "nothing recorded: the default")
        let mine = KeyCombo(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(controlKey | optionKey), display: "⌃⌥P")
        ActionShortcutSection.save(mine, for: .processInspector)
        XCTAssertEqual(reran, 1, "a recorded key applies at once")
        XCTAssertEqual(registered(on), [mine])
        XCTAssertEqual(registered(off), [], "off: the recorded key is not taken")
        XCTAssertEqual(registered(nil), [])
        XCTAssertFalse(ShortcutAction.processInspector.isAvailable(registry: off), "nor listed in Settings")
    }

    // MARK: the command runner

    private func entries(_ query: String) async -> [SearchHit] {
        guard case .search(let hits) = await CommandRouter.run(query) else { return [] }
        return hits.filter { $0.metaCommand == .openProcessInspector }
    }

    func testTheRunnerEntryIsFoundByItsSearchWordsOnlyWhileTheExtensionIsOn() async throws {
        let previous = CommandRouter.registry
        addTeardownBlock { @MainActor in CommandRouter.registry = previous }
        let words = ["process inspector", "process hacker", "system informer", "task manager", "activity monitor"]
        CommandRouter.registry = try registry(enabled: [Self.id])
        for q in words {
            let hits = await entries(q)
            XCTAssertEqual(hits.map(\.title), ["Process Inspector"], q)
            XCTAssertEqual(hits.map(\.subtitle), ["Prosper"], "\(q): the search words are never shown")
        }
        CommandRouter.registry = try registry(enabled: nil)
        for q in words {
            let hits = await entries(q)
            XCTAssertEqual(hits.count, 0, "off: \(q)")
        }
        XCTAssertEqual(MetaCommand.openProcessInspector.label, "Open Process Inspector")
    }

    /// #3100: the same for System Information.
    func testSystemInformationIsInTheRunnerOnlyWhileTheExtensionIsOn() async throws {
        let previous = CommandRouter.registry
        addTeardownBlock { @MainActor in CommandRouter.registry = previous }
        func titles() async -> [String] {
            guard case .search(let hits) = await CommandRouter.run("system information") else { return [] }
            return hits.filter { $0.metaCommand == .openSystemInformation }.map(\.title)
        }
        CommandRouter.registry = try registry(enabled: [Self.id])
        let on = await titles()
        XCTAssertEqual(on, ["System Information"])
        CommandRouter.registry = try registry(enabled: nil)
        let off = await titles()
        XCTAssertEqual(off, [])
        XCTAssertEqual(MetaCommand.openSystemInformation.label, "Open System Information")
    }

    /// #3375: likewise the search for who has a file open.
    func testWhoHasThisOpenIsInTheRunnerOnlyWhileTheExtensionIsOn() async throws {
        let previous = CommandRouter.registry
        addTeardownBlock { @MainActor in CommandRouter.registry = previous }
        func titles(_ words: String) async -> [String] {
            guard case .search(let hits) = await CommandRouter.run(words) else { return [] }
            return hits.filter { $0.metaCommand == .openFindFiles }.map(\.title)
        }
        for words in ["who has this open", "find open files"] {
            CommandRouter.registry = try registry(enabled: [Self.id])
            let on = await titles(words)
            XCTAssertEqual(on, ["Who Has This Open"], words)
            CommandRouter.registry = try registry(enabled: nil)
            let off = await titles(words)
            XCTAssertEqual(off, [], words)
        }
        XCTAssertEqual(MetaCommand.openFindFiles.label, "Find Open Files")
    }

    /// #3386: "use" is in it only as another word for it, so every app that fits stands above it; its title counts as before.
    func testTheOtherWordsOfWhoHasThisOpenStandBelowApps() async throws {
        func app(_ name: String) -> AppEntry { AppEntry(name: name, url: URL(fileURLWithPath: "/Users/example/Applications/\(name).app"), bundleId: nil) }
        let previous = CommandRouter.registry
        addTeardownBlock { @MainActor in
            CommandRouter.registry = previous
            AppIndex.shared.install(apps: nil)
        }
        CommandRouter.registry = try registry(enabled: [Self.id])
        AppIndex.shared.install(apps: [app("Mouse Pointer"), app("A Program With a Long Name for Profiles")])
        for (words, first) in [("use", "Mouse Pointer"), ("file", "A Program With a Long Name for Profiles")] {
            guard case .search(let hits) = await CommandRouter.run(words) else { XCTFail(words); continue }
            let titles = hits.map(\.title)
            let app = try XCTUnwrap(titles.firstIndex(of: first), words), own = try XCTUnwrap(titles.firstIndex(of: "Who Has This Open"), "\(words): \(titles)")
            XCTAssertLessThan(app, own, words)
        }
        func score(_ words: String) -> Int { CommandRouter.findFilesScore(q: words, tokens: words.split(separator: " ").map(String.init)) ?? 0 }
        for words in ["in use", "in", "use", "file", "files", "find", "find open files", "handles", "hndl"] {
            XCTAssertTrue((1..<101).contains(score(words)), "\(words): \(score(words)), an app has at least 101")
        }
        for words in ["who", "who has this open", "open"] { XCTAssertGreaterThan(score(words), 600, words) }
    }

    // MARK: the window

    func testOffOpensNothing() {
        XCTAssertFalse(ProcessInspectorWindow().extLive, "off until told")
        let r = rig(on: false)
        XCTAssertFalse(r.w.show())
        r.w.toggleFromShortcut()   // a press that was already on its way
        XCTAssertTrue(r.w.window == nil)
        XCTAssertEqual(r.presented.count, 0)
        XCTAssertEqual(r.frames, 0)
    }

    func testOneWindowAndASecondOpeningBringsItToTheFront() throws {
        let r = rig()
        XCTAssertTrue(r.w.show())
        let win = try XCTUnwrap(r.w.window)
        XCTAssertEqual(win.title, "Process Inspector")
        XCTAssertTrue(win.styleMask.contains([.titled, .closable, .miniaturizable, .resizable]))
        XCTAssertTrue(r.w.show())
        XCTAssertTrue(r.w.window === win, "the same window")
        XCTAssertEqual(r.presented.count, 2)
        XCTAssertTrue(r.presented.allSatisfy { $0 === win })
        XCTAssertEqual(r.frames, 1, "its saved frame is read once, at opening")
    }

    func testTheShortcutClosesAFocusedWindowAndOtherwiseBringsItToTheFront() {
        let kept = WindowToggle.state
        addTeardownBlock { @MainActor in WindowToggle.state = kept }
        let r = rig()
        WindowToggle.state = { _ in (true, false) }
        r.w.toggleFromShortcut()
        r.w.toggleFromShortcut()
        XCTAssertEqual(r.presented.count, 2, "opened, then brought to the front")
        WindowToggle.state = { _ in (true, true) }
        r.w.toggleFromShortcut()
        XCTAssertTrue(r.w.window == nil, "focused: closed")
    }

    func testTurningTheExtensionOffClosesTheWindowAndLeavesNothing() async throws {
        let r = rig()
        XCTAssertTrue(r.w.show())
        weak var view = r.w.window?.contentViewController
        XCTAssertTrue(view != nil)
        r.w.extLive = false
        XCTAssertTrue(r.w.window == nil)
        r.presented = []
        for _ in 0..<200 where view != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(view == nil, "the closed window's view is gone")
        XCTAssertFalse(r.w.show(), "and it stays closed")
        r.w.extLive = true
        XCTAssertTrue(r.w.window == nil, "turning it on again opens nothing by itself")
        XCTAssertTrue(r.w.show())
        XCTAssertEqual(r.frames, 2, "a new window")
    }

    // MARK: the reader (#3022)

    func testClosedWhileTheFirstReadingRuns() async {
        let r = rig()
        r.feed.held = true
        XCTAssertTrue(r.w.show())
        weak var model = r.w.model
        await eventually("reading") { r.feed.running == 1 }
        r.w.window?.close()
        XCTAssertTrue(r.w.model == nil)
        r.feed.held = false
        await eventually("no model is left") { r.feed.running == 0 && model == nil }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(r.feed.reads, 1)
        XCTAssertEqual(r.feed.waits.count, 0, "no timer after the close")
    }

    func testClosedAndOpenedAgainAtOnce() async {
        let r = rig()
        r.feed.held = true
        r.w.show()
        weak var first = r.w.model
        await eventually("reading") { r.feed.running == 1 }
        r.w.window?.close()
        r.w.show()
        XCTAssertTrue(r.w.model != nil && r.w.model !== first, "a new window has its own reader")
        r.feed.held = false
        await eventually("the new window reads") { r.w.model?.rows.count == 1 && r.feed.waits.count == 1 }
        await eventually("the old one is gone") { first == nil }
        XCTAssertEqual(r.feed.reads, 2)
        XCTAssertEqual(r.feed.waits.count, 1, "one timer")
    }

    func testTurnedOffDuringAReading() async {
        let r = rig()
        r.w.show()
        weak var model = r.w.model
        await eventually("first") { r.feed.waits.count == 1 }
        r.feed.held = true
        r.feed.go()
        await eventually("reading") { r.feed.running == 1 }
        r.w.extLive = false
        XCTAssertTrue(r.w.model == nil)
        XCTAssertTrue(model == nil || model?.rows.isEmpty == true, "no rows left")
        r.feed.held = false
        await eventually("no model is left") { r.feed.running == 0 && model == nil }
        XCTAssertEqual(r.feed.waits.count, 1, "no timer after it")
    }

    func testACoveredWindowReadsLessOften() async throws {
        let r = rig()
        r.w.show()
        await eventually("first") { r.feed.waits.count == 1 }
        let win = try XCTUnwrap(r.w.window)
        r.covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
        XCTAssertEqual(r.w.model?.isCovered, true)
        r.feed.go()
        await eventually("second") { r.feed.waits.count == 2 }
        XCTAssertEqual(r.feed.waits, [.seconds(2), .seconds(5)])
        r.covered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
        await eventually("at once") { r.feed.waits.count == 3 }
        XCTAssertEqual(r.feed.waits.last, .seconds(2))
    }

    func testCommandWCloses() throws {
        let r = rig()
        XCTAssertTrue(r.w.show())
        let win = try XCTUnwrap(r.w.window)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                 windowNumber: win.windowNumber, context: nil, characters: "w",
                                                 charactersIgnoringModifiers: "w", isARepeat: false, keyCode: UInt16(kVK_ANSI_W)))
        XCTAssertTrue(win.performKeyEquivalent(with: key))
        XCTAssertTrue(r.w.window == nil)
    }

    /// The Dock icon: counted while open, no longer once closed. DockPolicy's own effects are fakes.
    func testTheDockIconFollowsTheWindow() throws {
        let dock = DockPolicyTests.Rig()
        defer { dock.done() }
        let w = ProcessInspectorWindow()
        w.rememberFrame = { _ in }
        w.makeModel = { ProcessFeed().model() }
        w.extLive = true
        w.show()
        let win = try XCTUnwrap(w.window)
        XCTAssertTrue(DockPolicy.isShown(win))
        XCTAssertEqual(dock.orders.count, 1)
        w.extLive = false
        XCTAssertFalse(DockPolicy.isShown(win))
    }

    func testTheOpenWindowFollowsTheInterfaceSize() throws {
        let r = rig()
        XCTAssertTrue(r.w.show())
        let win = try XCTUnwrap(r.w.window)
        AppDelegate.applyThemedWindowSizing([win], scale: 1.5)
        XCTAssertEqual(win.contentMinSize, ProcessInspectorWindow.contentMinSize(scale: 1.5))
    }
}
