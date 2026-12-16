import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2545: on the focused empty pane's card, Return (keypad Enter) is New shell and Shift-Return New session, through the
/// window's one card route (paneRoute's `.card`, perform's `.card` case: AgentWindowModel.runEmptyPaneKey); the sidebar's
/// Return, the confirm card, a text field or terminal and any Command, Option or Control chord keep theirs. The focused
/// card's pills show their keys. Offscreen only: every key is a built NSEvent.keyEvent handed to a never-shown window's
/// performKeyEquivalent or to the pure route (nothing posted, no window ordered in or made key, its raise a no-op), the
/// spawn and the stop are recorders, no dch runs; the pills are read from built view values.
extension AgentWindowD1Tests {
    /// Return (36, "\r") or keypad Enter (76, ETX), as the keyboard sends them; `flags` as given.
    @MainActor
    func emptyKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        let chars = code == 76 ? "\u{3}" : "\r"
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false,
                                keyCode: code)!
    }

    /// A #847 model (spawn recorder, gate open) on `layout`, the panes holding the keys, and a never-shown window on it.
    @MainActor
    func emptyKeysModel(_ layout: PaneLayout, _ spawns: SpawnCalls, _ st: AgentIslandStore,
                        empty: Bool = true) -> (AgentWindowModel, AgentsNSWindow) {
        let m = newSessionModel(st, spawns, layouts: layoutSuite())
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        m.adopt(layout)
        if empty { m.select(nil) }
        m.keyFocus = .pane
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 680), styleMask: [.titled, .closable],
                                 backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.raise = { _ in }
        win.model = m
        return (m, win)
    }

    /// Return and keypad Enter on the focused empty pane (b of two) start ⇧⌘N's login shell at once, no form, and it lands
    /// in b; a second Return while b's loader shows (its pills hidden) is taken and starts nothing. Red at base: perform's
    /// `.card` ran runShownRecordPill only (false: the key went on, no spawn).
    @MainActor
    func testEmptyPaneKeyReturnAndKeypadEnterStartAShellInTheFocusedEmptyPane() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            Preferences.agentWindowNewSessionFolder = "/Users/example/last"
            for (code, flags) in [(UInt16(36), NSEvent.ModifierFlags()), (UInt16(76), NSEvent.ModifierFlags.numericPad)] {
                let two = paneLayout([nil, nil])
                let a = try XCTUnwrap(two.order.first), b = try XCTUnwrap(two.order.last)
                let st = store([]), s = SpawnCalls()
                let (m, win) = emptyKeysModel(two, s, st)
                defer { win.close(); m.close() }
                m.focusPane(b)
                XCTAssertTrue(win.responderKind == .other && !win.sidebarFocused, "premise: the pane holds the keys")
                XCTAssertTrue(win.performKeyEquivalent(with: emptyKey(code, flags)), "\(code): taken")
                XCTAssertEqual(s.calls.count, 1, "\(code): one shell")
                XCTAssertEqual(s.calls.last?.argv, ["/bin/fish", "-l"])
                XCTAssertEqual(s.calls.last?.folder, "/Users/example/last")
                XCTAssertEqual(s.calls.last?.name, "last")
                XCTAssertTrue(m.newSession == nil, "\(code): no form")
                XCTAssertTrue(m.shellLoading?.pane == b, "\(code): the focused pane's loader")
                XCTAssertTrue(win.performKeyEquivalent(with: emptyKey(code, flags)), "\(code): taken under the loader")
                XCTAssertEqual(s.calls.count, 1, "\(code): no second shell while the first loads")
                s.done.first?(AgentSessionKey(dir: "/tmp/dch-test", name: "last"), nil)
                st.sessions = [mapped("last")]
                XCTAssertEqual(m.layout.panes.first { $0.id == b }?.target, paneTarget("last"), "\(code): landed in b")
                XCTAssertTrue(m.layout.panes.first { $0.id == a }?.target == nil, "\(code): a stays empty")
            }
        } }
    }

    /// Shift-Return (keypad Shift-Enter too) opens the New session form in the focused empty pane, starting nothing. Under
    /// the form the card keys are the form's: a Return there starts nothing (the route passes it; the model refuses it
    /// too when asked directly).
    @MainActor
    func testEmptyPaneKeyShiftReturnOpensTheNewSessionForm() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            for (code, flags) in [(UInt16(36), NSEvent.ModifierFlags.shift), (UInt16(76), NSEvent.ModifierFlags([.shift, .numericPad]))] {
                let two = paneLayout([nil, nil])
                let b = try XCTUnwrap(two.order.last)
                let s = SpawnCalls()
                let (m, win) = emptyKeysModel(two, s, store([]))
                defer { win.close(); m.close() }
                m.focusPane(b)
                let opens = m.newSessionFocus
                XCTAssertTrue(win.performKeyEquivalent(with: emptyKey(code, flags)), "\(code): taken")
                XCTAssertTrue(m.newSession != nil, "\(code): the form")
                XCTAssertEqual(m.newSessionFocus, opens + 1)
                XCTAssertEqual(m.layout.focused, b, "\(code): in the focused pane")
                XCTAssertEqual(s.calls.count, 0, "\(code): nothing started")
                XCTAssertFalse(win.performKeyEquivalent(with: emptyKey(36)), "\(code): under the form Return is not the card's")
                XCTAssertFalse(m.runEmptyPaneKey(.resume), "\(code): the form is not the empty card")
                XCTAssertEqual(s.calls.count, 0, "\(code): no shell under the form")
            }
        } }
    }

    /// The create gate closed (the pills off): Return, keypad Enter and Shift-Return are taken and start nothing, open no
    /// form and say nothing (as a click on an off pill; its help says why).
    @MainActor
    func testEmptyPaneKeyGateRefusedStartsNothing() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let st = store([]), s = SpawnCalls()
            let (m, win) = emptyKeysModel(paneLayout([nil]), s, st)
            defer { win.close(); m.close() }
            st.controlDch = nil
            XCTAssertFalse(st.verbGate("create").isOK, "premise: the gate is closed")
            let line = m.dirLine?.text, opens = m.newSessionFocus
            for e in [emptyKey(36), emptyKey(76, .numericPad), emptyKey(36, .shift)] {
                XCTAssertTrue(win.performKeyEquivalent(with: e), "\(e.keyCode): taken")
            }
            XCTAssertEqual(s.calls.count, 0, "no shell")
            XCTAssertTrue(m.newSession == nil, "no form")
            XCTAssertEqual(m.newSessionFocus, opens, "no form asked")
            XCTAssertTrue(m.shellLoading == nil)
            XCTAssertEqual(m.dirLine?.text, line, "nothing said on the dir line")
        } }
    }

    /// The sidebar holding the keys: Return stays the sidebar's (#845) and Shift-Return passes on; neither starts a shell or
    /// opens the form on the focused empty pane. With a live session selected, the sidebar's Return still moves into it.
    @MainActor
    func testEmptyPaneKeySidebarKeepsItsReturn() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let s = SpawnCalls()
            let (m, win) = emptyKeysModel(paneLayout([nil, nil]), s, store([]))
            defer { win.close(); m.close() }
            m.keyFocus = .sidebar
            XCTAssertTrue(win.sidebarFocused, "premise: the sidebar holds the keys")
            XCTAssertEqual(AgentsNSWindow.route(emptyKey(36), responder: .other, sidebarFocused: true, terminalMode: false), .sidebar)
            XCTAssertEqual(AgentsNSWindow.route(emptyKey(76, .numericPad), responder: .other, sidebarFocused: true,
                                                terminalMode: false), .sidebar)
            XCTAssertEqual(AgentsNSWindow.route(emptyKey(36, .shift), responder: .other, sidebarFocused: true,
                                                terminalMode: false), .pass)
            for e in [emptyKey(36), emptyKey(76, .numericPad), emptyKey(36, .shift)] {
                XCTAssertFalse(win.performKeyEquivalent(with: e), "\(e.keyCode) \(e.modifierFlags.rawValue): not the card's")
            }
            XCTAssertEqual(s.calls.count, 0, "no shell")
            XCTAssertTrue(m.newSession == nil, "no form")

            let (live, win2) = emptyKeysModel(paneLayout([paneTarget("api")]), SpawnCalls(), store([mapped("api")]), empty: false)
            defer { win2.close(); live.close() }
            live.keyFocus = .sidebar
            XCTAssertTrue(live.selectedRow?.session != nil, "premise: api selected")
            XCTAssertTrue(AgentsNSWindow.handle(emptyKey(36), live), "the sidebar's Return moves into the selected session")
        } }
    }

    /// The confirm card answers Return first (#1930). It cannot stand over an empty focused pane: a focus move to one
    /// changes the selection, which drops the question (settle); then Return is the empty card's.
    @MainActor
    func testEmptyPaneKeyConfirmCardWinsAndAFocusMoveDropsIt() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let st = store([mapped("api")]), s = SpawnCalls()
            let two = paneLayout([paneTarget("api"), nil])
            let a = try XCTUnwrap(two.order.first), b = try XCTUnwrap(two.order.last)
            let (m, win) = emptyKeysModel(two, s, st, empty: false)
            defer { win.close(); m.close() }
            var stops = 0
            m.stopSession = { _ in stops += 1; return true }
            m.focusPane(a)
            let api = try XCTUnwrap(st.sessions.first)
            m.ask(.stop, api)
            XCTAssertTrue(m.confirming != nil, "premise: Stop asked")
            XCTAssertTrue(win.performKeyEquivalent(with: emptyKey(36)), "the card's Return")
            XCTAssertTrue(m.confirming == nil, "answered")
            XCTAssertEqual(stops, 1, "confirmed")
            XCTAssertEqual(s.calls.count, 0, "no shell")
            m.ask(.stop, api)
            m.focusPane(b)
            XCTAssertTrue(m.confirming == nil, "the focus move dropped the question")
            XCTAssertTrue(win.performKeyEquivalent(with: emptyKey(36)), "the empty card's Return")
            XCTAssertEqual(s.calls.count, 1, "a shell in b")
            XCTAssertEqual(stops, 1, "nothing else stopped")
        } }
    }

    /// A focused pane that is not the empty card keeps Return and Shift-Return away from it: a live session's pane (the key
    /// goes on) and a 4.2 placeholder (a gone session's name, Pick Another). Nothing starts.
    @MainActor
    func testEmptyPaneKeyIgnoredOnASessionOrPlaceholderPane() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let s = SpawnCalls()
            let two = paneLayout([paneTarget("api"), nil])
            let (m, win) = emptyKeysModel(two, s, store([mapped("api")]), empty: false)
            defer { win.close(); m.close() }
            m.focusPane(try XCTUnwrap(two.order.first))
            XCTAssertTrue(m.selectedRow?.session != nil, "premise: api's pane focused")
            for e in [emptyKey(36), emptyKey(36, .shift)] { XCTAssertFalse(win.performKeyEquivalent(with: e), "a session's pane") }
            XCTAssertFalse(m.runEmptyPaneKey(.resume))
            XCTAssertEqual(s.calls.count, 0)
            XCTAssertTrue(m.newSession == nil)

            let s2 = SpawnCalls()
            let (gone, win2) = emptyKeysModel(paneLayout([paneTarget("gone")]), s2, store([]), empty: false)
            defer { win2.close(); gone.close() }
            XCTAssertTrue(AgentPanePlaceholder.title(gone.content) != nil && gone.selectedRow == nil, "premise: the placeholder")
            for e in [emptyKey(36), emptyKey(36, .shift)] { XCTAssertFalse(win2.performKeyEquivalent(with: e), "the placeholder") }
            XCTAssertEqual(s2.calls.count, 0)
            XCTAssertTrue(gone.newSession == nil)
        } }
    }

    /// Command-, Option- and Control-Return pass on (not the card's: the route's chord rule), starting nothing; Backspace
    /// on the empty card is not its key either.
    @MainActor
    func testEmptyPaneKeyChordsPassOn() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let s = SpawnCalls()
            let (m, win) = emptyKeysModel(paneLayout([nil, nil]), s, store([]))
            defer { win.close(); m.close() }
            for f: NSEvent.ModifierFlags in [.command, .option, .control] {
                let e = emptyKey(36, f)
                XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: false, terminalMode: false), .pass)
                XCTAssertFalse(win.performKeyEquivalent(with: e), "\(f.rawValue): passes on")
            }
            XCTAssertFalse(m.runEmptyPaneKey(.remove), "Backspace: not the empty card's")
            XCTAssertEqual(s.calls.count, 0)
            XCTAssertTrue(m.newSession == nil)
        } }
    }

    /// The keys reach the empty pane once it is focused: after a click on it (the sidebar held the keys), and after a
    /// pane focus key moves there from a session's terminal (that terminal gives the keys up: the window holds them).
    @MainActor
    func testEmptyPaneKeyReachesTheEmptyPaneAfterAClickOrAFocusMove() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let s = SpawnCalls()
            let two = paneLayout([nil, nil])
            let a = try XCTUnwrap(two.order.first), b = try XCTUnwrap(two.order.last)
            let (m, win) = emptyKeysModel(two, s, store([]))
            defer { win.close(); m.close() }
            m.keyFocus = .sidebar
            let size = CGSize(width: 3000, height: 1000)
            let area = try XCTUnwrap(m.paneAreaFrame(in: size))
            _ = AgentsNSWindow.mouseDown(m, at: CGPoint(x: area.maxX - 10, y: area.midY), in: size)
            XCTAssertEqual(m.layout.focused, b, "the click focused b")
            XCTAssertFalse(win.sidebarFocused, "the panes hold the keys")
            XCTAssertTrue(win.performKeyEquivalent(with: emptyKey(36)))
            XCTAssertEqual(s.calls.count, 1, "the click's pane: a shell")
            XCTAssertTrue(m.layout.panes.first { $0.id == a }?.target == nil)

            let st2 = store([mapped("api")]), s2 = SpawnCalls()
            let m2 = newSessionModel(st2, s2, layouts: layoutSuite())
            _ = splitTerminals(m2)
            let layout = paneLayout([paneTarget("api"), nil])
            let api = try XCTUnwrap(layout.order.first), empty = try XCTUnwrap(layout.order.last)
            m2.adopt(layout)
            m2.focusPane(api)
            let (win2, host) = focusWindow(m2)
            defer { win2.close(); m2.close() }
            win2.raise = { _ in }
            let term = try XCTUnwrap(m2.terminal.view)
            XCTAssertTrue(AgentsNSWindow.focus(term), "premise: api's terminal has the keys")
            XCTAssertEqual(AgentsNSWindow.route(emptyKey(36), responder: win2.responderKind, sidebarFocused: win2.sidebarFocused,
                                                terminalMode: true), .pass, "the terminal keeps its Return")
            XCTAssertTrue(press(win2, "⌥⌘→"), "the focus moves right")
            XCTAssertEqual(m2.layout.focused, empty)
            settle(host)
            XCTAssertTrue(win2.responderKind == .other && !win2.sidebarFocused, "the terminal gave the keys up")
            XCTAssertTrue(win2.performKeyEquivalent(with: emptyKey(36)))
            XCTAssertEqual(s2.calls.count, 1, "the focus key's pane: a shell")
            XCTAssertFalse(win2.isVisible, "never shown")
        } }
    }

    /// The focused card's pills show ⌘W, ↩ and ⇧↩ after their unchanged titles; an unfocused card shows none. A pill's key
    /// widens it on the same line, at every UI scale.
    @MainActor
    func testEmptyPaneKeyPillsShowTheirKeysOnTheFocusedCard() throws {
        try withPaneMenu(true) { try withNewSessionPrefs {
            let two = paneLayout([nil, nil])
            let a = try XCTUnwrap(two.order.first), b = try XCTUnwrap(two.order.last)
            let (m, win) = emptyKeysModel(two, SpawnCalls(), store([]))
            defer { win.close(); m.close() }
            XCTAssertEqual(m.layout.focused, a)
            let focused = try emptyPanePills(m, a), other = try emptyPanePills(m, b)
            XCTAssertEqual(focused.map(\.title), ["Close Pane", "New shell", "New session"])
            XCTAssertEqual(focused.map(\.key), ["⌘W", "↩", "⇧↩"], "the focused card's keys")
            XCTAssertEqual(other.map(\.title), ["Close Pane", "New shell", "New session"])
            XCTAssertEqual(other.map(\.key), [nil, nil, nil], "an unfocused card: no keys")

            func size(_ key: String?) -> CGSize {
                NSHostingView(rootView: AgentPillButton(title: "New shell", icon: "apple.terminal", tint: Neon.terminal,
                                                        key: key, action: {})).fittingSize
            }
            let plain = size(nil), keyed = size("⇧↩")
            XCTAssertGreaterThan(keyed.width, plain.width + 10, "the key is drawn: \(keyed) vs \(plain)")
            XCTAssertEqual(keyed.height, plain.height, accuracy: 0.5, "on the title's line")
            ThemeRuntime.scale = 1.5
            let big = size("⇧↩"), bigPlain = size(nil)
            XCTAssertGreaterThan(big.width - bigPlain.width, (keyed.width - plain.width) * 1.2, "the key scales with the UI")
            XCTAssertEqual(big.height, bigPlain.height, accuracy: 0.5)
        } }
    }
}
