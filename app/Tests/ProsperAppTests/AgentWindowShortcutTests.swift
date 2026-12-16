import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1289 (#829 Phase 4b): the sidebar row's PR chips open through the model's openURL seam (G5), and Cmd-Backspace on the
/// selected row asks Stop (live) or Remove from History in the strip, never acting (G2/G8). Offscreen only: the window
/// is never shown, ordered or made key; keys are built with NSEvent.keyEvent and handed to the route function or to
/// performKeyEquivalent, never posted. No URL opens (openURL is a recorder), no real dch (the runner records), no menu.
extension AgentWindowSidebarMenuTests {

    @MainActor
    func shortcutWindow(_ m: AgentWindowModel?) -> AgentsNSWindow {
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                                 backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        win.model = m
        return win
    }

    @MainActor
    func cmdBackspace(_ win: NSWindow, _ flags: NSEvent.ModifierFlags = [.command]) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: win.windowNumber,
                         context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", isARepeat: false,
                         keyCode: 51)!
    }

    // MARK: G5

    @MainActor
    func testShortcutPRChipOpensItsLiteralURLThroughTheModelSeam() {
        let pr = { (n: Int) in DchSessionMeta.PR(url: "https://github.com/acme/api/pull/\(n)", repo: "acme/api", num: n, title: "t\(n)") }
        let labelOnly = DchSessionMeta.PR(url: "https://example.com/acme/api/pull/9", repo: "acme/api", num: 9, title: "x")
        var s = session("api")
        s.meta = DchSessionMeta(openPRs: [pr(12), labelOnly, pr(14)], merged: 0)
        let row = AgentSidebar.row(s, details: .all, now: Self.now)
        XCTAssertEqual(row.prs, ["api#12", "api#9", "+1"])
        XCTAssertEqual(row.prLinks.map(\.label), ["api#12", "api#9"], "the shown chips' values; +1 has none")
        XCTAssertEqual(row.prLinks.map { $0.url?.absoluteString }, ["https://github.com/acme/api/pull/12", nil])

        let st = store([s], dch: bin([1, 30, 0])), rec = Launches(), m = model(st, controller(st, rec))
        defer { m.close() }
        var opened: [String] = []
        m.openURL = { opened.append($0.absoluteString) }
        guard let first = row.prLinks.first, let last = row.prLinks.last else { return XCTFail("two chips") }
        m.openPR(first)
        XCTAssertEqual(opened, ["https://github.com/acme/api/pull/12"], "the chip's own URL, once")
        m.openPR(last)
        XCTAssertEqual(opened, ["https://github.com/acme/api/pull/12"], "a label chip (no allowlisted URL) opens nothing")
        XCTAssertEqual(AgentWindowControls.openPRLabel(first), "Open pull request acme/api#12")
        XCTAssertTrue(rec.args.isEmpty, "no dch")
    }

    /// #1304: two chips with one label from different owners each carry and open their own URL.
    @MainActor
    func testShortcutSameLabelChipsFromDifferentOwnersOpenTheirOwnURL() {
        let pr = { (repo: String) in DchSessionMeta.PR(url: "https://github.com/\(repo)/pull/12", repo: repo, num: 12, title: "t") }
        var s = session("api")
        s.meta = DchSessionMeta(openPRs: [pr("acme/api"), pr("fork/api")], merged: 0)
        let row = AgentSidebar.row(s, details: .all, now: Self.now)
        XCTAssertEqual(row.prs, ["api#12", "api#12"])
        let shown = AgentSidebarRowView.chipLinks(row.prs, row.prLinks)
        XCTAssertEqual(shown.map { $0.link?.url?.absoluteString },
                       ["https://github.com/acme/api/pull/12", "https://github.com/fork/api/pull/12"])

        let st = store([s], dch: bin([1, 30, 0])), rec = Launches(), m = model(st, controller(st, rec))
        defer { m.close() }
        var opened: [String] = []
        m.openURL = { opened.append($0.absoluteString) }
        for entry in shown { if let link = entry.link { m.openPR(link) } }
        XCTAssertEqual(opened, ["https://github.com/acme/api/pull/12", "https://github.com/fork/api/pull/12"])
        XCTAssertTrue(rec.args.isEmpty, "no dch")
    }

    /// #1304: one chip is unchanged; "+N" and a URL-less chip carry no link.
    @MainActor
    func testShortcutChipLinksKeepOneChipAndLeaveOverflowAsText() {
        let one = AgentIsland.PRChip(label: "api#1", title: "t", url: URL(string: "https://github.com/acme/api/pull/1"))
        let bare = AgentIsland.PRChip(label: "api#2", title: "t", url: nil)
        let single = AgentSidebarRowView.chipLinks(["api#1"], [one])
        XCTAssertEqual(single.map(\.text), ["api#1"])
        XCTAssertTrue(single.first?.link == one)
        let many = AgentSidebarRowView.chipLinks(["api#1", "api#2", "+1"], [one, bare])
        XCTAssertEqual(many.map { $0.link?.label }, ["api#1", nil, nil])
    }

    // MARK: Cmd-Backspace

    /// The route: the window's only with the sidebar focused and no text field, composer or terminal holding the keys;
    /// a rename field keeps it; under the New session form it is swallowed; other modifiers and plain Backspace pass.
    @MainActor
    func testShortcutCmdBackspaceRoutesOnlyFromTheFocusedSidebar() {
        let win = shortcutWindow(nil)
        defer { win.close() }
        let e = cmdBackspace(win)
        XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: true, terminalMode: false), .stopOrRemove)
        XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: true, terminalMode: true), .stopOrRemove)
        for r: AgentsNSWindow.ResponderKind in [.text, .terminal] {
            XCTAssertEqual(AgentsNSWindow.route(e, responder: r, sidebarFocused: true, terminalMode: false), .pass, "\(r)")
        }
        XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: false, terminalMode: false), .pass, "pane focused")
        XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: true, terminalMode: false, renaming: true), .pass)
        XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: true, terminalMode: false, form: true), .swallow)
        for flags: NSEvent.ModifierFlags in [[], [.command, .shift], [.command, .option], [.command, .control]] {
            XCTAssertEqual(AgentsNSWindow.route(cmdBackspace(win, flags), responder: .other, sidebarFocused: true,
                                                terminalMode: false), .pass, "\(flags)")
        }
    }

    /// A live row: the key asks Stop in the strip (its literal text); nothing stops, before or after Cancel.
    @MainActor
    func testShortcutCmdBackspaceAsksStopOnALiveRowAndNeverStops() {
        let st = store([session("api")], dch: bin([1, 30, 0])), rec = Launches(), m = model(st, controller(st, rec))
        defer { m.close() }
        var stops = 0
        m.stopSession = { _ in stops += 1; return true }
        let win = shortcutWindow(m)
        defer { win.close() }
        m.setVisible(true)   // the rows are built while the window shows
        settle { !m.sections.isEmpty }   // the rows come with the store's publish
        m.select(.live(AgentSessionKey(dir: Self.dir, name: "api")))
        XCTAssertTrue(m.selectedRow?.session != nil, "premise: the live row is selected")
        m.keyFocus = .sidebar
        XCTAssertEqual(win.responderKind, .other, "premise: nothing that types has the keys")
        XCTAssertTrue(win.performKeyEquivalent(with: cmdBackspace(win)))
        XCTAssertEqual(m.confirming?.verb, .stop)
        XCTAssertEqual(m.confirmingSession.map { AgentWindowControls.question(.stop, $0) },
                       "Stop api? Claude Code is paused and the session ends. Resume it later from History.")
        XCTAssertEqual(stops, 0, "asked, not stopped")
        m.confirm(false)
        XCTAssertEqual(stops, 0, "Cancel runs nothing")
        XCTAssertTrue(rec.args.isEmpty, "no dch")
    }

    /// A History row: the key asks Remove in the strip (its literal text); nothing is removed.
    @MainActor
    func testShortcutCmdBackspaceAsksRemoveOnAHistoryRowAndNeverRemoves() {
        let r = crashed("old")
        let st = store([], history: [r], dch: bin([1, 30, 0])), rec = Launches(), m = model(st, controller(st, rec))
        defer { m.close() }
        var removes = 0
        m.removeRecord = { _ in removes += 1 }
        let win = shortcutWindow(m)
        defer { win.close() }
        m.setVisible(true)   // the rows are built while the window shows
        settle { !m.sections.isEmpty }
        m.select(.history(r.id))
        XCTAssertTrue(m.selectedRow?.record != nil, "premise: the History row is selected")
        m.keyFocus = .sidebar
        XCTAssertTrue(win.performKeyEquivalent(with: cmdBackspace(win)))
        XCTAssertEqual(m.confirming?.verb, .remove)
        XCTAssertEqual(m.confirmingRecord.map { AgentWindowControls.removeQuestion($0, in: st.history) },
                       "Remove old from History? Resume won't be able to bring it back. Its Claude Code conversation stays on disk.")
        XCTAssertEqual(removes, 0, "asked, not removed")
        XCTAssertTrue(rec.args.isEmpty, "no dch")
    }

    /// A text field with the keys: the key is the field's; nothing is asked or run.
    @MainActor
    func testShortcutCmdBackspaceIsIgnoredWhileATextFieldHasTheKeys() {
        let st = store([session("api")], dch: bin([1, 30, 0])), rec = Launches(), m = model(st, controller(st, rec))
        defer { m.close() }
        var stops = 0
        m.stopSession = { _ in stops += 1; return true }
        let win = shortcutWindow(m)
        defer { win.close() }
        let field = NSTextField(frame: CGRect(x: 10, y: 10, width: 200, height: 22))
        win.contentView?.addSubview(field)
        m.setVisible(true)   // the rows are built while the window shows
        settle { !m.sections.isEmpty }   // the rows come with the store's publish
        m.select(.live(AgentSessionKey(dir: Self.dir, name: "api")))
        XCTAssertTrue(m.selectedRow?.session != nil, "premise: the live row is selected")
        XCTAssertTrue(win.makeFirstResponder(field))
        m.keyFocus = .sidebar   // the sidebar's flag set too: only the text responder keeps the key
        XCTAssertEqual(win.responderKind, .text, "premise: the field editor has the keys")
        _ = win.performKeyEquivalent(with: cmdBackspace(win))
        XCTAssertTrue(m.confirming == nil, "nothing asked")
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(rec.args.isEmpty, "no dch")
    }

    // MARK: #2264 Backspace / Forward Delete, Return / Shift-Return on the History card

    @MainActor
    func deleteKey(_ win: NSWindow, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [],
                   repeating: Bool = false) -> NSEvent {
        let c = [117: "\u{F728}", 36: "\r", 76: "\u{3}"][code] ?? "\u{7F}"
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                windowNumber: win.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c,
                                isARepeat: repeating, keyCode: code)!
    }

    /// The route: the pane focused and nothing that types; Command, Option or Control held, a text field, the terminal,
    /// the sidebar's focus, the rename field and the New session form: not this key's.
    @MainActor
    func testShortcutDeleteKeysRouteOnlyFromTheFocusedPaneWithNoField() {
        let win = shortcutWindow(nil)
        defer { win.close() }
        for code: UInt16 in [51, 117] {
            let e = deleteKey(win, code)
            XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: false, terminalMode: false), .card(.remove))
            XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: false, terminalMode: true), .card(.remove))
            for r: AgentsNSWindow.ResponderKind in [.text, .terminal] {
                XCTAssertEqual(AgentsNSWindow.route(e, responder: r, sidebarFocused: false, terminalMode: true), .pass, "\(r)")
            }
            XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: true, terminalMode: false), .pass)
            XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: false, terminalMode: false,
                                                renaming: true), .pass)
            XCTAssertEqual(AgentsNSWindow.route(e, responder: .other, sidebarFocused: false, terminalMode: false,
                                                form: true), .pass)
            for flags: NSEvent.ModifierFlags in [[.command], [.option], [.control]] {
                XCTAssertNotEqual(AgentsNSWindow.route(deleteKey(win, code, flags), responder: .other, sidebarFocused: false,
                                                       terminalMode: false), .card(.remove), "\(code) \(flags)")
            }
        }
        // Return and keypad Enter: Resume; with Shift: Resume (no message). The sidebar focused: its own Return (.sidebar).
        for code: UInt16 in [36, 76] {
            func route(_ flags: NSEvent.ModifierFlags, _ r: AgentsNSWindow.ResponderKind = .other, sidebar: Bool = false,
                       form: Bool = false) -> AgentsNSWindow.KeyRoute {
                AgentsNSWindow.route(deleteKey(win, code, flags), responder: r, sidebarFocused: sidebar, terminalMode: false,
                                     form: form)
            }
            XCTAssertEqual(route([]), .card(.resume), "\(code)")
            XCTAssertEqual(route([.shift]), .card(.resumeNoMessage), "\(code)")
            XCTAssertEqual(route([], sidebar: true), .sidebar, "\(code): the sidebar's Return")
            XCTAssertEqual(route([], form: true), .pass)
            for r: AgentsNSWindow.ResponderKind in [.text, .terminal] {
                XCTAssertEqual(route([], r), .pass, "\(code) \(r)")
                XCTAssertEqual(route([.shift], r), .pass, "\(code) \(r)")
            }
            for flags: NSEvent.ModifierFlags in [[.command], [.option], [.control], [.command, .shift]] {
                XCTAssertEqual(route(flags), .pass, "\(code) \(flags)")
            }
        }
    }

    @MainActor
    private func historyPane(pinned: Bool = false, _ removes: @escaping () -> Void)
        -> (AgentWindowModel, AgentsNSWindow, DchHistoryRecord, Launches) {
        var r = crashed("old")
        r.pinned = pinned
        let st = store([session("api")], history: [r], dch: bin([1, 30, 0])), rec = Launches(), m = model(st, controller(st, rec))
        m.removeRecord = { _ in removes() }
        let win = shortcutWindow(m)
        m.setVisible(true)   // the rows are built while the window shows
        settle { !m.sections.isEmpty }
        m.select(.history(r.id))
        m.keyFocus = .pane
        return (m, win, r, rec)
    }

    /// Backspace (through sendEvent, the window's own path) and Forward Delete remove the shown record at once: no question.
    @MainActor
    func testShortcutDeleteKeysRemoveTheShownRecordAtOnce() {
        for code: UInt16 in [51, 117] {
            var removes = 0
            let (m, win, _, rec) = historyPane { removes += 1 }
            defer { win.close(); m.close() }
            XCTAssertTrue(m.selectedRow?.record != nil && m.selectedRow?.session == nil, "premise: the History card")
            XCTAssertEqual(win.responderKind, .other, "premise: nothing that types has the keys")
            if code == 51 { win.sendEvent(deleteKey(win, code)) } else { XCTAssertTrue(win.performKeyEquivalent(with: deleteKey(win, code))) }
            XCTAssertEqual(removes, 1, "\(code): removed, unasked")
            XCTAssertTrue(m.confirming == nil, "\(code): no question")
            XCTAssertTrue(rec.args.isEmpty, "no dch (the remove is the seam)")
        }
    }

    /// Command-Backspace (the sidebar's) still asks and removes nothing; a text field keeps both keys; a live pane: nothing.
    @MainActor
    func testShortcutDeleteKeysLeaveTheAskedPathFieldsAndLivePanes() {
        var removes = 0
        let (m, win, _, _) = historyPane { removes += 1 }
        defer { win.close(); m.close() }
        m.keyFocus = .sidebar
        XCTAssertTrue(win.performKeyEquivalent(with: cmdBackspace(win)))
        XCTAssertEqual(m.confirming?.verb, .remove, "Command-Backspace asks")
        XCTAssertEqual(removes, 0)
        m.confirm(false)
        m.keyFocus = .pane
        let field = NSTextField(frame: CGRect(x: 10, y: 10, width: 200, height: 22))
        win.contentView?.addSubview(field)
        XCTAssertTrue(win.makeFirstResponder(field))
        XCTAssertEqual(win.responderKind, .text, "premise: the field editor has the keys")
        for code: UInt16 in [51, 117] { _ = win.performKeyEquivalent(with: deleteKey(win, code)) }
        XCTAssertEqual(removes, 0, "the field's keys")
        XCTAssertTrue(win.makeFirstResponder(nil))
        m.select(.live(AgentSessionKey(dir: Self.dir, name: "api")))
        m.keyFocus = .pane
        XCTAssertTrue(m.selectedRow?.session != nil, "premise: a live pane")
        for code: UInt16 in [51, 117] { XCTAssertFalse(win.performKeyEquivalent(with: deleteKey(win, code)), "\(code) goes on") }
        XCTAssertEqual(removes, 0)
        XCTAssertTrue(m.confirming == nil, "nothing asked")
    }

    /// Return resumes, Shift-Return resumes with no message (the pills' verbs, nothing asked); a text field keeps Return.
    @MainActor
    func testShortcutReturnResumesAndShiftReturnResumesWithNoMessage() {
        var calls: [String] = []
        let (m, win, r, rec) = historyPane {}
        defer { win.close(); m.close() }
        m.resume = { calls.append("resume \($0.name)") }
        m.resumeNoMessage = { calls.append("no message \($0.name)") }
        win.sendEvent(deleteKey(win, 36))
        XCTAssertEqual(calls, ["resume old"])
        m.select(.history(r.id))
        m.keyFocus = .pane
        XCTAssertTrue(win.performKeyEquivalent(with: deleteKey(win, 76, [.shift])))
        XCTAssertEqual(calls, ["resume old", "no message old"])
        XCTAssertTrue(m.confirming == nil, "nothing asked")
        m.select(.history(r.id))
        m.keyFocus = .pane
        let field = NSTextField(frame: CGRect(x: 10, y: 10, width: 200, height: 22))
        win.contentView?.addSubview(field)
        XCTAssertTrue(win.makeFirstResponder(field))
        for flags: NSEvent.ModifierFlags in [[], [.shift]] { _ = win.performKeyEquivalent(with: deleteKey(win, 36, flags)) }
        XCTAssertEqual(calls.count, 2, "the field's Return")
        XCTAssertTrue(rec.args.isEmpty, "no dch (the verbs are seams)")
    }

    /// n1: the card key that acted is held (#1937's hold): its repeats are taken through sendEvent and performKeyEquivalent
    /// whatever has the keys then (a recorder, a text field): no second remove or resume, no question, nothing typed. Its
    /// keyUp (or a resign key) ends the hold; a repeat is never a card action itself (route .pass), so with no hold it goes on.
    @MainActor
    func testShortcutHeldCardKeyRepeatsAreTakenUntilItsKeyUp() {
        var removes = 0
        var calls: [String] = []
        let (m, win, r, rec) = historyPane { removes += 1 }
        defer { win.close(); m.close() }
        m.resume = { calls.append("resume \($0.name)") }
        m.resumeNoMessage = { calls.append("no message \($0.name)") }
        for code: UInt16 in [51, 117, 36, 76] {
            for flags: NSEvent.ModifierFlags in [[], [.shift]] {
                XCTAssertEqual(AgentsNSWindow.route(deleteKey(win, code, flags, repeating: true), responder: .other,
                                                    sidebarFocused: false, terminalMode: false), .pass, "\(code) \(flags)")
            }
        }
        let keys = AgentWindowD1Tests.KeyRecorderView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        win.contentView?.addSubview(keys)
        XCTAssertTrue(win.makeFirstResponder(keys))
        XCTAssertEqual(win.responderKind, .other, "premise: nothing that types has the keys")
        win.sendEvent(deleteKey(win, 51))
        XCTAssertEqual(removes, 1, "the first press removes once")
        XCTAssertEqual(win.heldConfirmKey, 51, "held")
        for _ in 0..<3 { win.sendEvent(deleteKey(win, 51, repeating: true)) }
        XCTAssertTrue(win.performKeyEquivalent(with: deleteKey(win, 51, repeating: true)), "taken before the route")
        XCTAssertEqual(removes, 1, "the repeats remove nothing")
        XCTAssertTrue(m.confirming == nil, "no question")
        XCTAssertEqual(keys.downs, 0, "the repeats reached no responder")
        // focus moved on to something that types (the terminal's case): still taken, nothing typed
        let field = NSTextField(frame: CGRect(x: 10, y: 10, width: 200, height: 22))
        field.stringValue = "abc"
        win.contentView?.addSubview(field)
        XCTAssertTrue(win.makeFirstResponder(field))
        XCTAssertEqual(win.responderKind, .text, "premise: the field editor has the keys")
        for _ in 0..<3 { win.sendEvent(deleteKey(win, 51, repeating: true)) }
        XCTAssertTrue(win.performKeyEquivalent(with: deleteKey(win, 51, repeating: true)))
        XCTAssertEqual(field.stringValue, "abc", "the held key's repeats typed nothing")
        XCTAssertEqual(removes, 1)
        win.sendEvent(NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: win.windowNumber, context: nil, characters: "\u{7F}",
                                       charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51)!)
        XCTAssertTrue(win.heldConfirmKey == nil, "its keyUp ended the hold")
        win.sendEvent(deleteKey(win, 51, repeating: true))
        XCTAssertNotEqual(field.stringValue, "abc", "premise: with no hold the field takes a Backspace (the check above is live)")
        XCTAssertTrue(win.makeFirstResponder(keys))
        m.select(.history(r.id))
        m.keyFocus = .pane
        win.sendEvent(deleteKey(win, 51, repeating: true))
        XCTAssertEqual(keys.downs, 1, "no hold: a repeat is not a card action, it goes on to the responder")
        XCTAssertEqual(removes, 1)
        // Return: resumes once, its repeats taken until a resign key
        win.sendEvent(deleteKey(win, 36))
        XCTAssertEqual(calls, ["resume old"], "the first press resumes once")
        XCTAssertEqual(win.heldConfirmKey, 36)
        m.select(.history(r.id))
        m.keyFocus = .pane
        for _ in 0..<3 { win.sendEvent(deleteKey(win, 36, repeating: true)) }
        XCTAssertTrue(win.performKeyEquivalent(with: deleteKey(win, 36, repeating: true)))
        XCTAssertEqual(calls, ["resume old"], "a held Return resumes once")
        XCTAssertEqual(keys.downs, 1, "the repeats reached no responder")
        win.resignKey()
        XCTAssertTrue(win.heldConfirmKey == nil, "resign key ended the hold")
        win.sendEvent(deleteKey(win, 36, repeating: true))
        XCTAssertEqual(keys.downs, 2, "after the hold a repeat goes on")
        XCTAssertEqual(calls, ["resume old"])
        XCTAssertTrue(rec.args.isEmpty, "no dch")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// A pill that is off runs nothing from its key: Remove on a pinned record (the pill says "unpin it first").
    @MainActor
    func testShortcutDeleteKeysDoNothingWhereTheRemovePillIsOff() {
        var removes = 0
        let (m, win, r, rec) = historyPane(pinned: true) { removes += 1 }
        defer { win.close(); m.close() }
        XCTAssertEqual(m.selectedRow?.record?.pinned, true, "premise: a pinned record's card")
        for code: UInt16 in [51, 117] { XCTAssertTrue(win.performKeyEquivalent(with: deleteKey(win, code)), "\(code) taken") }
        XCTAssertEqual(removes, 0)
        XCTAssertTrue(m.confirming == nil, "nothing asked")
        XCTAssertNil(m.refusalText(.history(r.id)), "no line")
        XCTAssertTrue(rec.args.isEmpty, "no dch")
    }
}

extension AgentWindowD1Tests {

    /// #1289: Cmd-N reaches New session (the window's form since #847) and its Choose folder goes through the island's
    /// chooseFolder seam once (no NSOpenPanel); the picked folder fills the form. The #847 harness: prefs saved and
    /// restored, a typed command (no inference), the spawn a recorder.
    @MainActor
    func testShortcutCmdNOpensNewSessionAndItsFolderChoiceUsesTheSeamOnce() throws {
        try withNewSessionPrefs {
            let spawns = SpawnCalls(), m = wiringModel(store([mapped("a")]), spawns)
            defer { m.close() }
            var asked = 0
            m.island().chooseFolder = { done in asked += 1; done("/Users/example/web") }
            let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled],
                                     backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.model = m
            defer { win.close() }
            XCTAssertTrue(win.performKeyEquivalent(with: cmdN(win)))
            XCTAssertTrue(m.newSession != nil, "the New session form is open")
            XCTAssertEqual(asked, 0, "no chooser before Choose")
            m.chooseNewSessionFolder()
            XCTAssertEqual(asked, 1, "the folder seam, once")
            XCTAssertEqual(m.newSession?.folder, "~/web")
        }
    }
}
