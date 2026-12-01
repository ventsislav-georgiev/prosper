import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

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
}
