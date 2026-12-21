import AppKit
import ProsperTerminal
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2272: every way of starting a session ends with the new session's terminal as the window's first responder once its
/// pane shows and its client is live: the form's Start (a shell command too), the form's New shell, ⇧⌘N, the title
/// row's [>_] and an empty pane's New shell pill, with the keys before the start in the old terminal or in the sidebar.
/// Offscreen only: an AgentsNSWindow never shown, ordered or made key. No dch runs: the spawn is `spawnSession`'s
/// recorder and the terminal is the fake one. No menu, panel, pasteboard or real-home defaults write.
extension AgentWindowD1Tests {

    /// A window on `a`, the keys in a's terminal (`sidebar`: in the sidebar).
    @MainActor
    func keysRig(_ spawns: SpawnCalls, sidebar: Bool) -> (m: AgentWindowModel, st: AgentIslandStore, win: AgentsNSWindow,
                                                          host: NSHostingView<AgentWindowRootView>) {
        let a = mapped("a"), st = store([a]), m = wiringModel(st, spawns)
        _ = fakeTerminal(m)
        let (win, host) = focusWindow(m)
        m.select(.live(a.key))
        settle(host)
        clickRow("a", m, win, host)
        XCTAssertTrue(win.firstResponder === m.terminal.view, "the keys in a's terminal")
        if sidebar { sidebarKeys(win) }
        return (m, st, win, host)
    }

    /// dch answers the last spawn and its row lists: the new session's terminal is shown, live, with the keys.
    @MainActor
    func landAndCheckKeys(_ r: (m: AgentWindowModel, st: AgentIslandStore, win: AgentsNSWindow, host: NSHostingView<AgentWindowRootView>),
                          _ spawns: SpawnCalls, _ tag: String) throws {
        let name = try XCTUnwrap(spawns.calls.last?.name ?? nil, "\(tag): a spawn")
        settle(r.host)
        try XCTUnwrap(spawns.done.last, tag)(AgentSessionKey(dir: "/tmp/dch-test", name: name), nil)
        settle(r.host)
        r.st.sessions = [mapped("a"), mapped(name)]
        let deadline = Date().addingTimeInterval(2)
        @MainActor func done() -> Bool {
            r.m.terminal.key?.name == name && r.m.terminal.phase == .live
                && r.m.terminal.view.map { $0.window === r.win && r.win.firstResponder === $0 } == true
        }
        while !done(), Date() < deadline { settle(r.host) }
        XCTAssertEqual(r.m.selection, live(name), "\(tag): its row selected")
        XCTAssertEqual(r.m.terminal.key?.name, name, "\(tag): its terminal")
        XCTAssertEqual(r.m.terminal.phase, .live, "\(tag): live")
        XCTAssertTrue(r.m.terminal.view?.window === r.win, "\(tag): its view in the window")
        XCTAssertTrue(r.win.firstResponder === r.m.terminal.view,
                      "\(tag): the new terminal is first responder (has \(String(describing: r.win.firstResponder)))")
        XCTAssertFalse(r.win.sidebarFocused, "\(tag): the sidebar stood down")
        XCTAssertFalse(r.win.isVisible, "never shown")
    }

    /// ⇧⌘N (the Session menu's New Shell is the same `.newShell` route): no form, the shell lands with the keys.
    @MainActor
    func testNewSessionKeysQuickShellShortcut() throws {
        for sidebar in [false, true] {
            try withNewSessionPrefs {
                let spawns = SpawnCalls(), r = keysRig(spawns, sidebar: sidebar)
                defer { r.m.close(); r.win.close() }
                XCTAssertTrue(r.win.performKeyEquivalent(with: shiftCmdN(r.win)))
                XCTAssertNil(r.m.newSession, "no form")
                try landAndCheckKeys(r, spawns, "shift-cmd-N, sidebar \(sidebar)")
            }
        }
    }

    /// The title row's [>_] (AgentNewSessionButtons): the same quick shell.
    @MainActor
    func testNewSessionKeysQuickShellTitleButton() throws {
        try withNewSessionPrefs {
            let spawns = SpawnCalls(), r = keysRig(spawns, sidebar: true)
            defer { r.m.close(); r.win.close() }
            XCTAssertTrue(r.m.startShell())
            try landAndCheckKeys(r, spawns, "[>_]")
        }
    }

    /// The form as the person uses it: Name has the keys from the open, the Shell agent picked; then the form's New shell
    /// (no name), or a typed name and Return in Name (Start), or Start with a Claude. Checked when the pane shows (before
    /// dch answers) and again once the row lands.
    @MainActor
    func testNewSessionKeysFormShellAgentNewShellAndReturn() throws {
        for way in ["new shell", "return", "claude"] {
            for sidebar in [false, true] {
                try withNewSessionPrefs {
                    let spawns = SpawnCalls(), r = keysRig(spawns, sidebar: sidebar)
                    defer { r.m.close(); r.win.close() }
                    XCTAssertTrue(r.win.performKeyEquivalent(with: cmdN(r.win)))
                    settle(r.host)
                    let fields = formFields(r.host)
                    XCTAssertEqual(fields.count, 3, "the form is up")
                    guard fields.count == 3 else { return }
                    XCTAssertTrue(hasKeys(fields[1], r.win), "Name has the keys on open")
                    if way != "claude" { r.m.pickNewSessionAgent(.shell) }
                    settle(r.host)
                    let tag = "form \(way), sidebar \(sidebar)"
                    if way == "new shell" {
                        XCTAssertTrue(r.m.startShell())
                    } else {
                        let editor = try XCTUnwrap(fields[1].currentEditor() as? NSTextView)
                        editor.insertText("web", replacementRange: editor.selectedRange())
                        settle(r.host)
                        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                        XCTAssertEqual(spawns.calls.count, 1, "\(tag): Return started")
                    }
                    let deadline = Date().addingTimeInterval(2)
                    @MainActor func shown() -> Bool {
                        r.m.terminal.view.map { $0.window === r.win && r.win.firstResponder === $0 } == true
                    }
                    while !shown(), Date() < deadline { settle(r.host) }
                    XCTAssertTrue(formFields(r.host).isEmpty, "\(tag): the form left the pane")
                    XCTAssertTrue(shown(), "\(tag): the keys in the new terminal as its pane shows (has \(String(describing: r.win.firstResponder)))")
                    try landAndCheckKeys(r, spawns, tag)
                }
            }
        }
    }

    /// Two panes, the keys in a's terminal in the left one: the right (empty) pane's New shell pill focuses that pane
    /// and starts the shell there; the shell lands in it with the keys.
    @MainActor
    func testNewSessionKeysEmptyPanePillInASplit() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let spawns = SpawnCalls(), r = keysRig(spawns, sidebar: false)
            defer { r.m.close(); r.win.close() }
            _ = splitTerminals(r.m)   // the new pane's terminal on a fake client too
            r.m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
            let two = paneLayout([paneTarget("a"), nil])
            let right = try XCTUnwrap(two.order.last)
            r.m.adopt(two)
            r.m.focusPane(try XCTUnwrap(two.order.first))
            settle(r.host)
            try XCTUnwrap(try emptyPanePills(r.m, right).first { $0.title == "New shell" }).action()
            XCTAssertEqual(r.m.layout.focused, right, "the pressed pane took the focus")
            try landAndCheckKeys(r, spawns, "empty pane pill")
            XCTAssertEqual(r.m.layout.focused, right, "it landed in the pressed pane")
        } }
    }

    /// The landing's re-parent (#2058 r2) when the row's slot reaches the window a main turn after the hold moved the
    /// terminal into it: the keys come back to the terminal. Something that took the keys meanwhile keeps them.
    /// Old line that makes it red: hold without `v.window ... firstResponder === v` (#2272 a), or viewDidMoveToWindow
    /// without `|| keysCarried` (#2272 b): the one-turn keysLeft is gone by then and the window keeps the keys.
    @MainActor
    func testNewSessionKeysFollowTheTerminalIntoASlotThatLandsATurnLater() {
        for other in [false, true] {
            let rig = AgentTerminalTests.Rig()
            let c = rig.c
            let size = NSRect(x: 0, y: 0, width: 800, height: 500)
            let win = CaretWindow(contentRect: size, styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            let root = NSView(frame: size), started = AgentTerminalHostSlot(frame: size), landed = AgentTerminalHostSlot(frame: size)
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
            root.addSubview(started)
            root.addSubview(field)
            win.contentView = root
            defer { c.attach(nil); win.contentView = nil; win.close() }
            let v = AgentTerminalRepresentable.mount(c, in: started)
            XCTAssertTrue(win.makeFirstResponder(v))
            _ = AgentTerminalRepresentable.mount(c, in: landed)   // the row's slot, built before it is inserted
            XCTAssertNil(v.window, "the terminal left the window with its old slot's place")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))   // a main turn: the one-pass keysLeft is gone
            if other { XCTAssertTrue(win.makeFirstResponder(field)) }
            started.removeFromSuperview()
            root.addSubview(landed)
            XCTAssertTrue(v.window === win)
            if other {
                XCTAssertTrue(field.currentEditor().map { win.firstResponder === $0 } ?? false, "the field keeps the keys it took")
            } else {
                XCTAssertTrue(win.firstResponder === v, "the keys back in the terminal (has \(String(describing: win.firstResponder)))")
            }
            XCTAssertFalse(v.keysCarried, "nothing left carried")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// #2058: the slot itself leaves the window and comes back in the same pass (no hold, so nothing is carried): the
    /// terminal that left with the keys takes them back (the one-pass keysLeft). A main turn later it takes none.
    @MainActor
    func testNewSessionKeysComeBackWhenTheSlotLeavesAndReturnsInOnePass() {
        for late in [false, true] {
            let rig = AgentTerminalTests.Rig()
            let c = rig.c
            let size = NSRect(x: 0, y: 0, width: 800, height: 500)
            let win = CaretWindow(contentRect: size, styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            let root = NSView(frame: size), slot = AgentTerminalHostSlot(frame: size)
            root.addSubview(slot)
            win.contentView = root
            defer { c.attach(nil); win.contentView = nil; win.close() }
            let v = AgentTerminalRepresentable.mount(c, in: slot)
            XCTAssertTrue(win.makeFirstResponder(v))
            slot.removeFromSuperview()
            XCTAssertTrue(v.window == nil, "late \(late): the terminal left the window with its slot")
            XCTAssertFalse(win.firstResponder === v, "late \(late): the keys left with it")
            if late { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }   // a main turn: keysLeft is gone
            root.addSubview(slot)
            XCTAssertTrue(v.window === win, "late \(late): back in the window")
            if late {
                XCTAssertFalse(win.firstResponder === v, "a turn later: the terminal takes no keys")
            } else {
                XCTAssertTrue(win.firstResponder === v, "same pass: the keys back (has \(String(describing: win.firstResponder)))")
            }
            XCTAssertFalse(v.keysCarried, "late \(late): nothing carried")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// #2272 r2 (QA v1053): SwiftUI parks its focus on the window's root hosting view (the X-ray drawer's .focusable(), or
    /// none) when the start's form field leaves a key window, so the hosting view, not the window, is first responder when
    /// the carried terminal lands: the keys still come back to it. A field the person focused after the start keeps them.
    /// Old line that makes it red: viewDidMoveToWindow's gate `w.firstResponder === w` alone.
    @MainActor
    func testNewSessionKeysTakeBackFromTheRootHostingView() {
        for other in ["host", "field"] {
            let rig = AgentTerminalTests.Rig()
            let c = rig.c
            let size = NSRect(x: 0, y: 0, width: 800, height: 500)
            let win = CaretWindow(contentRect: size, styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            let root = NSHostingView(rootView: Color.clear.focusable())
            root.frame = size
            let started = AgentTerminalHostSlot(frame: size), landed = AgentTerminalHostSlot(frame: size)
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
            root.addSubview(started)
            root.addSubview(field)
            win.contentView = root
            defer { c.attach(nil); win.contentView = nil; win.close() }
            let v = AgentTerminalRepresentable.mount(c, in: started)
            XCTAssertTrue(win.makeFirstResponder(v))
            _ = AgentTerminalRepresentable.mount(c, in: landed)   // the row's slot, built before it is inserted
            XCTAssertTrue(v.keysCarried, "\(other): the keys carried")
            if other == "host" {
                XCTAssertTrue(win.makeFirstResponder(root), "SwiftUI's hand-off: the hosting view takes the keys")
            } else {
                XCTAssertTrue(win.makeFirstResponder(field))
            }
            started.removeFromSuperview()
            root.addSubview(landed)
            XCTAssertTrue(v.window === win)
            if other == "host" {
                XCTAssertTrue(win.firstResponder === v, "the keys back in the terminal (has \(String(describing: win.firstResponder)))")
            } else {
                XCTAssertTrue(field.currentEditor().map { win.firstResponder === $0 } ?? false, "the field keeps the keys it took")
            }
            XCTAssertFalse(v.keysCarried, "\(other): nothing left carried")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// #2272 r2 (QA v1053): the real window: right after the form's Start, SwiftUI's hand-off of the leaving Name field's
    /// focus to the root hosting view (what the drawer's focus claim makes it), then the session lands: the new terminal
    /// has the keys.
    @MainActor
    func testNewSessionKeysAfterFocusParkedOnTheHostingView() throws {
        try withNewSessionPrefs {
            let spawns = SpawnCalls(), r = keysRig(spawns, sidebar: false)
            defer { r.m.close(); r.win.close() }
            XCTAssertTrue(r.win.performKeyEquivalent(with: cmdN(r.win)))
            settle(r.host)
            let fields = formFields(r.host)
            XCTAssertEqual(fields.count, 3, "the form is up")
            guard fields.count == 3 else { return }
            r.m.pickNewSessionAgent(.shell)
            settle(r.host)
            let editor = try XCTUnwrap(fields[1].currentEditor() as? NSTextView)
            editor.insertText("web", replacementRange: editor.selectedRange())
            settle(r.host)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(spawns.calls.count, 1, "Return started")
            XCTAssertTrue(r.win.makeFirstResponder(r.host), "SwiftUI's hand-off: the hosting view takes the keys")
            try landAndCheckKeys(r, spawns, "focus parked on the hosting view")
        }
    }

    /// #2272 r2 (QA v1053 INFO 1): a carry whose slot is dropped before it lands ends there: the terminal's next landing,
    /// through a hold that moved no keys, takes none.
    /// Old line that makes it red: hold without `v.keysCarried = false` (the flag stayed until some landing).
    @MainActor
    func testNewSessionKeysCarryEndsWithADroppedSlot() {
        let rig = AgentTerminalTests.Rig()
        let c = rig.c
        let size = NSRect(x: 0, y: 0, width: 800, height: 500)
        let win = CaretWindow(contentRect: size, styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let root = NSView(frame: size), started = AgentTerminalHostSlot(frame: size)
        root.addSubview(started)
        win.contentView = root
        defer { c.attach(nil); win.contentView = nil; win.close() }
        let v = AgentTerminalRepresentable.mount(c, in: started)
        XCTAssertTrue(win.makeFirstResponder(v))
        _ = AgentTerminalRepresentable.mount(c, in: AgentTerminalHostSlot(frame: size))   // carried; this slot never lands
        XCTAssertTrue(v.keysCarried)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))   // a main turn: the one-pass keysLeft is gone
        XCTAssertTrue(win.makeFirstResponder(nil), "the window keeps the keys meanwhile")
        let later = AgentTerminalHostSlot(frame: size)
        _ = AgentTerminalRepresentable.mount(c, in: later)   // a later mount, moving no keys
        XCTAssertFalse(v.keysCarried, "the dropped slot's carry ended")
        root.addSubview(later)
        XCTAssertTrue(v.window === win)
        XCTAssertTrue(win.firstResponder === win, "no keys taken (has \(String(describing: win.firstResponder)))")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2272 r2 (operator, beta.14: the X-ray drawer closes as the new pane takes the focus; with it closed the keys
    /// land): the drawer's focus (the root hosting view first responder) goes to the window when the model's focus or
    /// session change leaves no drawer on the focused pane (followXray, told before the view update), so the start's
    /// terminal takes the keys. A field editor keeps them. Old line that makes it red: followXray without dropDrawerKeys.
    @MainActor
    func testNewSessionKeysDrawerFocusLeavesWithTheDrawer() throws {
        let drawerOpen = XrayPanels.shared.drawerOpen
        XrayPanels.shared.drawerOpen = false   // no panel opens on the shown session: the drawer is gone
        defer { XrayPanels.shared.drawerOpen = drawerOpen }
        for field in [false, true] {
            try withNewSessionPrefs {
                let spawns = SpawnCalls(), r = keysRig(spawns, sidebar: false)
                defer { r.m.close(); r.win.close() }
                let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
                if field {
                    r.host.addSubview(tf)
                    XCTAssertTrue(r.win.makeFirstResponder(tf))
                } else {
                    XCTAssertTrue(r.win.makeFirstResponder(r.host), "the drawer's focus: the hosting view has the keys")
                }
                r.win.followXray(r.m.xrayShown, r.m.xrayShown)   // the change that closed the drawer, as the model tells it
                if field {
                    XCTAssertTrue(tf.currentEditor().map { r.win.firstResponder === $0 } ?? false, "the field keeps the keys")
                    return
                }
                XCTAssertTrue(r.win.firstResponder === r.win, "the window, not the gone drawer (has \(String(describing: r.win.firstResponder)))")
                XCTAssertTrue(r.win.performKeyEquivalent(with: shiftCmdN(r.win)))
                try landAndCheckKeys(r, spawns, "drawer focus, shift-cmd-N")
            }
        }
    }

    /// #2276 (QA v1055 INFO 2): the drawer held the keys (the root hosting view first responder, as its .focusable() makes
    /// it in a key window) and closes with no pane or session change, by Shift-Command-X (toggleXray) or by its x (the
    /// panel's close): the focused pane's terminal takes them, no click. A field editor or the sidebar holding them keeps
    /// them. Old line that makes it red: XrayPanels.close without the window's drawerClosed (the keys stay on the
    /// hosting view), or drawerClosed without dropDrawerKeys or focusSelection, or without its sidebar guard.
    @MainActor
    func testDrawerCloseGivesTheKeysToTheFocusedTerminal() throws {
        for way in ["shift-cmd-X", "x", "field", "sidebar"] {
            try xrayButtonSeams([1, 78, 0]) { _ in
                try withNewSessionPrefs {
                    let spawns = SpawnCalls(), r = keysRig(spawns, sidebar: false)
                    defer { r.m.close(); r.win.close() }
                    XrayPanels.model = { [weak m = r.m] _ in m }
                    XrayPanels.window = { [weak win = r.win] _ in win }
                    let pane = r.m.layout.focused
                    XCTAssertTrue(r.win.toggleXray(on: .tasks), "\(way): the drawer opens")
                    settle(r.host)
                    let panel = try XCTUnwrap(XrayPanels.shared.open[pane], "\(way): the drawer is open")
                    let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
                    if way == "field" {
                        r.host.addSubview(tf)
                        XCTAssertTrue(r.win.makeFirstResponder(tf))
                    } else {
                        XCTAssertTrue(r.win.makeFirstResponder(r.host), "\(way): the drawer's focus: the hosting view has the keys")
                        if way == "sidebar" { r.win.sidebarFocused = true }
                    }
                    if way == "x" { panel.close() } else { XCTAssertTrue(r.win.toggleXray(), "\(way): Shift-Command-X closes") }
                    XCTAssertTrue(XrayPanels.shared.open[pane] == nil, "\(way): the drawer closed")
                    switch way {
                    case "field":
                        XCTAssertTrue(tf.currentEditor().map { r.win.firstResponder === $0 } ?? false, "the field keeps the keys")
                    case "sidebar":
                        XCTAssertTrue(r.win.firstResponder === r.host, "the sidebar's keys stay put")
                        XCTAssertTrue(r.win.sidebarFocused, "the sidebar keeps the focus")
                    default:
                        XCTAssertFalse(r.win.firstResponder === r.win.contentView, "\(way): no keys left on the hosting view")
                        XCTAssertTrue(r.win.firstResponder === r.m.terminal.view,
                                      "\(way): the focused pane's terminal has the keys (has \(String(describing: r.win.firstResponder)))")
                    }
                    XCTAssertFalse(r.win.isVisible, "never shown")
                }
            }
        }
    }
}
