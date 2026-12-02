import AppKit
import Foundation
import XCTest
@testable import ProsperApp

/// #1808: the agent-change helper (notice with Undo, bounded log), `ctl log`, and the Settings switch that refuses
/// changes while reads still work. A fake "color" command stands in for the later phases' real ones; the notice goes
/// to a recorder (ControlChanges.present), and the one panel row builds the panel without ever showing it.
@MainActor
final class ControlNoticeTests: XCTestCase {

    @MainActor private final class Box { var color = "red" }
    @MainActor private final class Count { var n = 0 }

    private struct Shown { let text: String; let undo: (@MainActor () -> Void)? }

    private var shown: [Shown] = []
    private let box = Box()

    override func setUp() async throws {
        Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        addTeardownBlock { Preferences.defaults.removeObject(forKey: Preferences.agentControlKey) }
    }

    /// The standard registry plus a fake mutating "color" command, with its own log and a recording notice.
    private func registry() -> ControlRegistry {
        var reg = ControlRegistry.standard()
        let changes = ControlChanges()
        changes.present = { [weak self] text, undo, _ in self?.shown.append(Shown(text: text, undo: undo)) }
        reg.changes = changes
        let box = box
        reg.register(.change(name: "color", summary: "set the color", args: ["to": ControlArg(type: "string", required: true)]) { _, args in
            guard case .string(let to)? = args["to"] else { throw ControlError("no color") }
            let old = box.color
            box.color = to
            return ControlChange(summary: "color to \(to)", result: .string(to)) { box.color = old }
        })
        return reg
    }

    private func call(_ reg: ControlRegistry, _ json: String) async -> ControlReply {
        await reg.reply(to: Data(json.utf8))
    }

    private func logChanges(_ reg: ControlRegistry) async -> [[String: ControlJSON]] {
        let r = await call(reg, #"{"cmd":"log"}"#)
        guard r.ok, case .object(let o)? = r.result, case .array(let a)? = o["changes"] else { XCTFail("log: \(r)"); return [] }
        return a.compactMap { if case .object(let e) = $0 { return e }; return nil }
    }

    func testChangeRunsShowsTheNoticeLogsAndUndoes() async {
        let reg = registry()
        let r = await call(reg, #"{"cmd":"color","args":{"to":"Royal Purple"}}"#)
        XCTAssertEqual(r, ControlReply(ok: true, result: .string("Royal Purple"), error: nil))
        XCTAssertEqual(box.color, "Royal Purple")
        XCTAssertEqual(shown.map(\.text), ["Agent changed: color to Royal Purple"])
        var log = await logChanges(reg)
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log.last?["command"], .string("color"))
        XCTAssertEqual(log.last?["summary"], .string("color to Royal Purple"))
        XCTAssertEqual(log.last?["undone"], .bool(false))

        XCTAssertEqual(log.last?["undoable"], .bool(true))
        XCTAssertTrue(shown.last?.undo != nil)

        shown.last?.undo?()
        XCTAssertEqual(box.color, "red")
        log = await logChanges(reg)
        XCTAssertEqual(log.last?["undone"], .bool(true))
        // A second click (or a stale notice) never runs the inverse again.
        box.color = "green"
        shown.last?.undo?()
        XCTAssertEqual(box.color, "green")
        XCTAssertEqual(reg.changes.undo(1), false)
    }

    func testAChangeWithNoInverseHasNoUndoAndTheLogSaysNotUndoable() async {
        var reg = registry()
        reg.register(.change(name: "fire", summary: "fire it") { _, _ in ControlChange(summary: "fired it", verb: "ran") })
        let r = await call(reg, #"{"cmd":"fire"}"#)
        XCTAssertTrue(r.ok, "\(r)")
        XCTAssertEqual(shown.map(\.text), ["Agent ran: fired it"])
        XCTAssertTrue(shown.last?.undo == nil, "no inverse: the notice model gets no undo, so the panel hides Undo")
        let log = await logChanges(reg)
        XCTAssertEqual(log.last?["undoable"], .bool(false))
        XCTAssertEqual(log.last?["undone"], .bool(false))
        XCTAssertEqual(reg.changes.undo(1), false, "the entry has no undo slot to call")
        XCTAssertEqual(reg.changes.entries.last?.undone, false)
    }

    func testAHostileSummaryIsCleanedAndCappedInTheNoticeAndTheLog() async {
        var reg = registry()
        let hostile = "ok\u{202E}evil\nline\u{0007}two" + String(repeating: "x", count: 10_000)
        reg.register(.change(name: "say", summary: "say it") { _, _ in ControlChange(summary: hostile) })
        _ = await call(reg, #"{"cmd":"say"}"#)
        let want = OutsideText.shown(hostile, max: ControlChanges.summaryMax)
        XCTAssertEqual(want.count, ControlChanges.summaryMax)
        XCTAssertTrue(want.hasPrefix("okevillinetwoxxx") && want.hasSuffix("\u{2026}"))
        XCTAssertEqual(shown.map(\.text), ["Agent changed: " + want])
        let log = await logChanges(reg)
        XCTAssertEqual(log.last?["summary"], .string(want))
    }

    func testAFailedChangeIsNotLoggedOrAnnounced() async {
        let reg = registry()
        let r = await call(reg, #"{"cmd":"color","args":{"to":1}}"#)
        XCTAssertEqual(r.ok, false)
        XCTAssertTrue(shown.isEmpty)
        XCTAssertTrue(reg.changes.entries.isEmpty)
    }

    func testSwitchDefaultsOn() {
        XCTAssertTrue(Preferences.defaults.object(forKey: Preferences.agentControlKey) == nil)
        XCTAssertTrue(Preferences.agentControlEnabled)
    }

    func testSwitchOffRefusesChangesButReadsStillWork() async {
        let reg = registry()
        Preferences.agentControlEnabled = false
        let r = await call(reg, #"{"cmd":"color","args":{"to":"blue"}}"#)
        XCTAssertEqual(r, ControlReply(ok: false, result: nil, error: "agent control is off in Settings"))
        XCTAssertEqual(r.line, Data(#"{"error":"agent control is off in Settings","ok":false}"#.utf8) + Data("\n".utf8))
        XCTAssertEqual(box.color, "red")
        XCTAssertTrue(shown.isEmpty)
        for read in ["ping", "describe", "version", "log"] {
            let rr = await call(reg, #"{"cmd":"\#(read)"}"#)
            XCTAssertEqual(rr.ok, true, read)
        }
        let log = await logChanges(reg)
        XCTAssertEqual(log.count, 0)

        Preferences.agentControlEnabled = true
        let again = await call(reg, #"{"cmd":"color","args":{"to":"blue"}}"#)
        XCTAssertEqual(again.ok, true)
        XCTAssertEqual(box.color, "blue")
    }

    func testLogIsBoundedAndDropsTheOldestUndos() {
        let changes = ControlChanges()
        changes.present = { _, _, _ in }
        var undone = 0
        let extra = 5
        for i in 0..<(ControlChanges.capacity + extra) {
            changes.record(command: "c", summary: "change \(i)") { undone += 1 }
        }
        XCTAssertEqual(changes.entries.count, ControlChanges.capacity)
        XCTAssertEqual(changes.entries.first?.summary, "change \(extra)")
        XCTAssertEqual(changes.entries.last?.summary, "change \(ControlChanges.capacity + extra - 1)")
        XCTAssertFalse(changes.undo(1), "a change that fell out of the log keeps no undo")
        XCTAssertTrue(changes.undo(ControlChanges.capacity + extra))
        XCTAssertEqual(undone, 1)
    }

    func testDescribeMarksChangeCommandsAsMutatingAndLogAsARead() {
        let d = registry().describe
        guard case .object(let o) = d, case .array(let cmds)? = o["commands"] else { return XCTFail("\(d)") }
        var mutates: [String: ControlJSON] = [:]
        for case .object(let c) in cmds { if case .string(let n)? = c["name"] { mutates[n] = c["mutates"] } }
        XCTAssertEqual(mutates["color"], .bool(true))
        XCTAssertEqual(mutates["log"], .bool(false))
    }

    func testNoticePanelNeverTakesFocusAndHidesAfterSixSeconds() {
        let panel = ControlNotice().makePanel()
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(ControlNotice.visibleSeconds, 6)
        XCTAssertEqual(ControlChanges.noticeText("theme to Royal Purple"), "Agent changed: theme to Royal Purple")
        XCTAssertEqual(ControlChanges.noticeText("x", verb: "ran"), "Agent ran: x")
    }

    // MARK: - #2047: who sent it, the whole message, time to read it

    /// A change whose request carries the client's DCH_SESSION names that live session (its shown title) in the notice
    /// and the log; a name no live session has, or none, reads as before. A read never looks the sender up.
    func testAChangeFromAKnownSessionNamesItsSenderInTheNoticeAndTheLog() async {
        let saved = (ControlSessions.model, ControlSessions.islandStore)
        defer { (ControlSessions.model, ControlSessions.islandStore) = saved }
        let fakes = AgentWindowD1Tests()
        let st = fakes.store([fakes.session("perf-1", .idle, alias: "Perf"), fakes.session("api", .idle)])
        let count = Count()
        ControlSessions.model = { nil }
        ControlSessions.islandStore = { count.n += 1; return st }
        let reg = registry()

        _ = await call(reg, #"{"cmd":"color","args":{"to":"blue"},"from":"perf-1"}"#)
        XCTAssertEqual(shown.map(\.text).last, "Perf changed: color to blue")
        XCTAssertEqual(count.n, 1, "one lookup for the change")
        var log = await logChanges(reg)
        XCTAssertEqual(log.last?["sender"], .string("Perf"))
        XCTAssertEqual(reg.changes.entries.last?.sender, "Perf")

        _ = await call(reg, #"{"cmd":"color","args":{"to":"green"},"from":"a-terminal"}"#)
        XCTAssertEqual(shown.map(\.text).last, "Agent changed: color to green", "unknown sender: today's text")
        _ = await call(reg, #"{"cmd":"color","args":{"to":"red"}}"#)
        XCTAssertEqual(shown.map(\.text).last, "Agent changed: color to red", "no sender: today's text")
        log = await logChanges(reg)
        XCTAssertTrue(log.last?["sender"] == nil)

        let before = count.n
        _ = await call(reg, #"{"cmd":"log","from":"perf-1"}"#)
        _ = await call(reg, #"{"cmd":"ping","from":"perf-1"}"#)
        XCTAssertEqual(count.n, before, "a read costs no lookup")
    }

    /// The message notice: "<sender> → <target> (<verb>)", then the message whole (300 characters come through), at most
    /// eight lines and a "…" line, every line cleaned of bidi and control characters, the whole at most bodyMax.
    func testMessageNoticeShowsTheWholeMessageUpToEightLinesCleaned() {
        let long = String(repeating: "abcdefghij", count: 30)
        XCTAssertEqual(ControlChanges.messageText(long, target: "API", verb: "messaged", sender: "Perf"),
                       "Perf → API (messaged)\n" + long)
        XCTAssertEqual(ControlChanges.messageText("go on", target: "API", verb: "messaged", sender: nil),
                       "Agent → API (messaged)\ngo on")

        let twelve = (1...12).map { "line \($0)" }.joined(separator: "\n")
        let t = ControlChanges.messageText(twelve, target: "API", verb: "messaged", sender: nil)
        let lines = t.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 1 + 8 + 1, "the title, eight lines, the ellipsis")
        XCTAssertEqual(lines.last, "…")
        XCTAssertTrue(t.contains("line 8") && !t.contains("line 9"))
        let eight = (1...8).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertFalse(ControlChanges.messageText(eight, target: "API", verb: "messaged", sender: nil).hasSuffix("…"))

        let dirty = ControlChanges.messageText("ok\u{202E}evil\u{07}\tnow\nnext\u{200B}", target: "API", verb: "messaged", sender: nil)
        XCTAssertEqual(dirty, "Agent → API (messaged)\nokevilnow\nnext")

        let huge = ControlChanges.messageText(String(repeating: "x", count: 5000), target: "API", verb: "messaged", sender: nil)
        let body = huge.components(separatedBy: "\n").dropFirst().joined(separator: "\n")
        XCTAssertEqual(body.count, ControlChanges.bodyMax)
        XCTAssertTrue(body.hasSuffix("…"))
    }

    /// Through record: a change with a target and a message shows the message notice; the log keeps the short summary.
    func testRecordShowsTheMessageNoticeAndKeepsTheLogSummaryShort() {
        let changes = ControlChanges()
        var texts: [String] = []
        changes.present = { text, _, _ in texts.append(text) }
        let message = String(repeating: "m", count: 300)
        let c = ControlChange(summary: "API: \(message)", verb: "messaged", target: "API", body: message)
        let e = changes.record(command: "sessions.say", change: c, sender: "Perf")
        XCTAssertEqual(texts, ["Perf → API (messaged)\n" + message])
        XCTAssertEqual(e.summary.count, ControlChanges.summaryMax)
        XCTAssertEqual(e.sender, "Perf")
    }

    /// #2057: offscreen (no window shown, cacheDisplay): a body line of letters carrying the capMarks ceiling of three
    /// combining marks each adds no ink inside the title field's rect, against the same notice with a plain body.
    func testCombiningMarksInTheMessageDoNotDrawOverTheTitleLine() {
        func render(_ body: String) -> (bytes: [UInt8], rowBytes: Int, titleTop: Int, titleRows: Int, total: Int)? {
            let n = ControlNotice()
            let p = n.makePanel()
            let size = n.layout("Perf \u{2192} API (messaged)\n" + body)
            p.setContentSize(size)
            guard let bg = p.contentView?.subviews.first else { return nil }
            bg.frame = NSRect(origin: .zero, size: size)
            bg.layoutSubtreeIfNeeded()
            guard let rep = bg.bitmapImageRepForCachingDisplay(in: bg.bounds), let data = rep.bitmapData else { return nil }
            bg.cacheDisplay(in: bg.bounds, to: rep)
            let k = CGFloat(rep.pixelsHigh) / bg.bounds.height
            let t = n.titleFrame
            let top = Int((bg.bounds.height - t.maxY) * k), rows = Int(t.height * k)
            let all = Array(UnsafeBufferPointer(start: data, count: rep.bytesPerRow * rep.pixelsHigh))
            return (all, rep.bytesPerRow, top, rows, rep.pixelsHigh)
        }
        let marks = "\u{0310}\u{0311}\u{0312}"
        let hostile = (0..<3).map { _ in "A\(marks)b\(marks) A\(marks)b\(marks)" }.joined(separator: "\n")
        let plain = (0..<3).map { _ in "Ab Ab" }.joined(separator: "\n")
        guard let h = render(hostile), let q = render(plain), h.titleRows > 0, h.titleTop == q.titleTop, h.titleRows == q.titleRows else {
            return XCTFail("the offscreen render failed or the title rects differ")
        }
        let band = h.titleTop * h.rowBytes..<(h.titleTop + h.titleRows) * h.rowBytes
        XCTAssertEqual(h.bytes[band], q.bytes[band], "marks in the body drew over the title line")
        XCTAssertTrue(h.bytes != q.bytes, "the render does not see the body at all")
    }

    /// #2064: a message notice with a 60-char sender truncates its title in the middle (the "(messaged)" end stays
    /// visible); a plain notice after it on the same panel is cut at the tail again.
    func testMessageTitleTruncatesInTheMiddleAndAPlainNoticeRestoresTail() {
        let n = ControlNotice()
        _ = n.makePanel()
        n.layout(String(repeating: "S", count: 60) + " \u{2192} API (messaged)\nhello")
        XCTAssertEqual(n.titleBreakMode, .byTruncatingMiddle)
        n.layout("Agent changed: x")
        XCTAssertEqual(n.titleBreakMode, .byTruncatingTail)
    }

    /// A longer notice stays up longer, never shorter than today's six seconds nor past twelve.
    func testDisplayTimeScalesWithLengthAndStopsAtTheCap() {
        XCTAssertEqual(ControlNotice.seconds(for: "Agent changed: x"), ControlNotice.visibleSeconds)
        XCTAssertEqual(ControlNotice.seconds(for: String(repeating: "a", count: 200)), 10)
        XCTAssertEqual(ControlNotice.seconds(for: String(repeating: "a", count: 1000)), ControlNotice.maxSeconds)
        XCTAssertEqual(ControlNotice.maxSeconds, 12)
    }

    // MARK: - the stack, X and the body click

    /// A stack whose panels are never ordered in: `on` holds the panels it would show.
    private func stack() -> (ControlNotices, () -> [NSPanel]) {
        let st = ControlNotices()
        var on: [NSPanel] = []
        st.order = { p, show in
            on.removeAll { $0 === p }
            if show { on.append(p) }
        }
        st.open = { _ in XCTFail("no body click in this row") }
        st.pointer = { NSPoint(x: -1e6, y: -1e6) }   // over no notice, wherever the real pointer is
        return (st, { on })
    }

    /// Four notices: three slots, newest on top, the lowest a "+2 more" row, each slot `gap` under the one above.
    func testFourNoticesStackAsThreeSlotsWithAPlusMoreRow() {
        let (st, on) = stack()
        for t in ["Agent changed: a", "Agent changed: b", "Agent changed: c", "Agent changed: d"] { st.show(t, undo: nil, session: nil) }
        XCTAssertEqual(st.visible.map(\.text), ["Agent changed: d", "Agent changed: c", "+2 more"])
        XCTAssertEqual(on().count, 3)
        let f = st.visible.map(\.panelFrame)
        guard f.count == 3 else { return XCTFail("not three slots") }
        XCTAssertEqual(f[1].maxY, f[0].minY - ControlNotices.gap)
        XCTAssertEqual(f[2].maxY, f[1].minY - ControlNotices.gap)
        XCTAssertEqual(st.notices.count, 4, "the ones under +2 more are kept")
    }

    /// Dismissing the middle notice keeps the other two, closes the gap, and each keeps its own Undo.
    func testDismissingOneKeepsTheOthersAndTheirOwnUndo() {
        let (st, on) = stack()
        var ran: [String] = []
        for t in ["a", "b", "c"] { st.show(t, undo: { ran.append(t) }, session: nil) }
        guard st.notices.count == 3 else { return XCTFail("not stacked") }
        st.notices[1].dismiss()
        XCTAssertEqual(st.visible.map(\.text), ["c", "a"])
        guard st.visible.count == 2 else { return XCTFail("the others are gone") }
        XCTAssertEqual(on().count, 2)
        XCTAssertEqual(st.visible[1].panelFrame.maxY, st.visible[0].panelFrame.minY - ControlNotices.gap, "no gap left")
        XCTAssertEqual(ran, [], "dismissing runs no Undo")
        st.visible.first?.undoClicked()
        XCTAssertEqual(ran, ["c"])
        st.visible.first?.undoClicked()
        XCTAssertEqual(ran, ["c", "a"])
        XCTAssertTrue(st.notices.isEmpty && on().isEmpty)
    }

    /// X dismisses its notice only and never runs its Undo.
    func testCloseDismissesOnlyThatNoticeWithoutUndo() {
        let (st, _) = stack()
        var ran = 0
        st.show("a", undo: { ran += 1 }, session: nil)
        st.show("b", undo: { ran += 10 }, session: nil)
        st.notices.first?.closeClicked()
        XCTAssertEqual(ran, 0)
        XCTAssertEqual(st.visible.map(\.text), ["b"])
    }

    /// The X is in the top-left corner, inside the corner's radius, and left of the title in both layouts.
    func testCloseButtonIsTopLeftAndClearOfTheTitle() {
        for text in ["Agent changed: x", "Perf \u{2192} API (messaged)\nhello"] {
            let n = ControlNotice()
            n.set(text, undo: {}, session: nil)
            let x = n.closeFrame
            XCTAssertEqual(x.size, NSSize(width: 12, height: 12))
            XCTAssertEqual(x.minX, n.size.height - x.maxY, "the same inset from the left and the top")
            XCTAssertTrue(x.minX >= 3 && x.maxX < n.titleFrame.minX, "inside the 10pt corner, left of the title")
        }
    }

    /// Through record: a body click opens the target, else the sender, then dismisses; with neither it only dismisses.
    func testBodyClickOpensTheTargetElseTheSender() {
        let (st, _) = stack()
        var opened: [String] = []
        st.open = { opened.append($0) }
        let changes = ControlChanges()
        changes.present = { st.show($0, undo: $1, session: $2) }
        changes.record(command: "sessions.say", change: ControlChange(summary: "API: hi", verb: "messaged", target: "API", body: "hi"), sender: "Perf")
        changes.record(command: "color", change: ControlChange(summary: "color to red"), sender: "Perf")
        changes.record(command: "color", change: ControlChange(summary: "color to blue"), sender: nil)
        XCTAssertEqual(st.notices.map(\.session), ["API", "Perf", nil])
        st.notices.first?.bodyClicked()
        st.notices.first?.bodyClicked()
        XCTAssertEqual(opened, ["API", "Perf"])
        st.notices.first?.bodyClicked()
        XCTAssertEqual(opened, ["API", "Perf"], "no session: no open")
        XCTAssertTrue(st.notices.isEmpty, "every click dismisses its notice")
    }

    /// Through record: Undo on the older of two notices runs that change's inverse, not the newer one's.
    func testUndoOnAnOlderNoticeRunsItsOwnUndo() {
        let (st, _) = stack()
        let changes = ControlChanges()
        changes.present = { st.show($0, undo: $1, session: $2) }
        var color = "red"
        changes.record(command: "color", change: ControlChange(summary: "color to green", undo: { color = "red" }), sender: nil)
        color = "green"
        changes.record(command: "color", change: ControlChange(summary: "color to blue", undo: { color = "green-again" }), sender: nil)
        color = "blue"
        st.notices.first?.undoClicked()
        XCTAssertEqual(color, "red")
        XCTAssertEqual(changes.entries.map(\.undone), [true, false])
        XCTAssertEqual(st.visible.map(\.text), ["Agent changed: color to blue"])
    }

    // MARK: - the bound, the hover hold, the timers, a click's lifetime, real clicks

    /// A burst past the log's capacity keeps `capacity` notices (the oldest go, as their undos did), and only the
    /// notices in view hold a panel.
    func testABurstKeepsCapacityNoticesAndOnlyTheOnesInViewHoldAPanel() {
        let (st, on) = stack()
        let k = 5
        for i in 0..<ControlChanges.capacity + k { st.show("n\(i)", undo: nil, session: nil) }
        XCTAssertEqual(st.notices.count, ControlChanges.capacity)
        XCTAssertEqual(st.notices.first?.text, "n\(k)", "the oldest are the ones dropped")
        XCTAssertEqual(st.visible.last?.text, "+\(ControlChanges.capacity - ControlNotices.cap + 1) more")
        XCTAssertEqual(st.notices.filter { $0.nsPanel != nil }.count, ControlNotices.cap - 1, "no panel under +N more")
        XCTAssertEqual(on().count, ControlNotices.cap)
    }

    /// A hold does not outlive the notice's slot. Hovered, pushed under "+N more" (an ordered-out panel gets no
    /// mouseExited) and back in view, its time runs.
    func testAHoldEndsWhenTheNoticeLeavesItsSlot() {
        let (st, _) = stack()
        st.show("a", undo: nil, session: nil)
        guard let a = st.notices.first else { return XCTFail("not shown") }
        a.mouseEntered(with: NSEvent())
        XCTAssertFalse(a.timing, "the pointer holds it")
        for t in ["b", "c", "d"] { st.show(t, undo: nil, session: nil) }
        XCTAssertFalse(st.visible.contains { $0 === a }, "a is under +2 more")
        while st.notices.count > 1 { st.notices.last?.dismiss() }
        XCTAssertTrue(st.visible.first === a)
        XCTAssertTrue(a.timing, "back in view with the pointer elsewhere: its time runs")
    }

    /// The pointer rests on the top notice, that one is closed and the next slides up under the still pointer.
    /// AppKit sends it no mouseEntered, so no mouseExited either: its time runs, time up under the pointer holds it
    /// for another time, and time up once the pointer is gone dismisses it with no event from AppKit at all.
    func testANoticeThatSlidesUnderAStillPointerGoesOnceThePointerIsGone() {
        let (st, _) = stack()
        for t in ["a", "b"] { st.show(t, undo: nil, session: nil) }
        guard let a = st.notices.first, let b = st.notices.last, a !== b else { return XCTFail("not stacked") }
        var at = NSPoint(x: b.panelFrame.midX, y: b.panelFrame.midY)
        st.pointer = { at }
        b.closeClicked()
        XCTAssertTrue(a.panelFrame.contains(at), "a slid up under the still pointer")
        XCTAssertTrue(a.timing, "its time runs: nothing will say the pointer left")
        a.fireTimer()
        XCTAssertTrue(st.notices.first === a && a.timing, "time up under the pointer: held for another time")
        at = NSPoint(x: -1e6, y: -1e6)
        a.fireTimer()
        XCTAssertTrue(st.notices.isEmpty, "time up with the pointer gone: dismissed")
    }

    /// The timers. In view: running. Under "+N more": not. The "+N more" row: never. The pointer over a notice
    /// stops its time, leaving starts it again; a dismissed notice starts none.
    func testTimeRunsOnlyForNoticesInView() {
        let (st, _) = stack()
        for t in ["a", "b", "c", "d"] { st.show(t, undo: nil, session: nil) }
        XCTAssertEqual(st.visible.map(\.timing), [true, true, false], "d and c run, +2 more never")
        XCTAssertEqual(st.notices.map(\.timing), [false, false, true, true], "a and b wait under +2 more")
        guard let d = st.notices.last else { return XCTFail("not shown") }
        d.mouseEntered(with: NSEvent())
        XCTAssertFalse(d.timing, "the pointer holds it")
        d.mouseExited(with: NSEvent())
        XCTAssertTrue(d.timing, "leaving starts its time again")
        d.dismiss()
        XCTAssertEqual(st.notices.map(\.timing), [true, true, true], "a and b came into view")
        d.mouseExited(with: NSEvent())
        XCTAssertFalse(d.timing, "a dismissed notice starts no time")
    }

    /// A click drops its notice from inside the panel's own sendEvent: the notice and the panel outlive the click
    /// by one runloop turn, then both go (no leak).
    func testAClickedNoticeAndItsPanelLiveUntilTheNextRunloopTurnThenGo() {
        let (st, _) = stack()
        st.open = { _ in }
        weak var n: ControlNotice?
        weak var p: NSPanel?
        // In a pool of its own: what AppKit autoreleases while the panel is built and placed goes before the checks.
        autoreleasepool {
            st.show("a", undo: {}, session: "API")
            n = st.notices.first
            p = n?.nsPanel
            XCTAssertTrue(n != nil && p != nil, "shown")
            n?.bodyClicked()
        }
        XCTAssertTrue(st.notices.isEmpty)
        XCTAssertTrue(n != nil, "the notice is alive as its click returns")
        XCTAssertTrue(p != nil, "the panel is alive as its click returns")
        autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(n == nil, "the notice goes after the turn")
        XCTAssertTrue(p == nil, "the panel goes after the turn")
    }

    /// A change's own `session` is what the click opens, over its target (another Mac's "<name> on <host>").
    func testANoticeOpensTheChangesOwnSessionOverItsTarget() {
        let (st, _) = stack()
        var opened: [String] = []
        st.open = { opened.append($0) }
        let changes = ControlChanges()
        changes.present = { st.show($0, undo: $1, session: $2) }
        changes.record(command: "sessions.new", change: ControlChange(summary: "web on mini", verb: "started a session",
                                                                      target: "web on mini", body: "hi", session: "mini:web"), sender: "Perf")
        XCTAssertEqual(st.notices.first?.text, "Perf \u{2192} web on mini (started a session)\nhi")
        st.notices.first?.bodyClicked()
        XCTAssertEqual(opened, ["mini:web"])
    }

    /// Where a click lands, by hit-testing a panel that is never shown (no window is ordered in, no event is posted):
    /// the title's centre hits the inert title label on the Body (a click there is the body click), Undo's centre Undo, the
    /// X's centre the X. Each is then routed as its handler: open and no undo, undo and no open, dismissed alone.
    func testHitsOnTheTitleUndoAndXReachTheirOwnHandler() {
        let (st, _) = stack()
        var opened: [String] = [], ran: [String] = []
        st.open = { opened.append($0) }
        for t in ["a", "b", "c"] { st.show(t, undo: { ran.append(t) }, session: "S" + t) }
        func hit(_ n: ControlNotice?, _ frame: (ControlNotice) -> NSRect) -> NSView? {
            guard let n, let c = n.nsPanel?.contentView else { XCTFail("no panel"); return nil }
            // The frames are in the Body's coordinates; hitTest wants the point in the receiver's superview's.
            let at = c.convert(NSPoint(x: frame(n).midX, y: frame(n).midY), to: c.superview)
            return c.hitTest(at)
        }
        let top = st.notices.last
        let title = hit(top, \.titleFrame), undo = hit(top, \.undoFrame), x = hit(top, \.closeFrame)
        // Body takes every click but Undo's and X's, so the labels never decide where a click goes.
        XCTAssertTrue(top?.bodyView != nil, "the notice has a Body")
        XCTAssertTrue(title === top?.bodyView, "the title's centre: the Body")
        XCTAssertEqual((undo as? NSButton)?.title, "Undo", "Undo's centre: Undo")
        XCTAssertTrue(x is NSButton && (x as? NSButton)?.title == "", "the X's centre: the X button")
        st.notices.last?.bodyClicked()
        XCTAssertEqual(opened, ["Sc"], "the title: its session opened")
        XCTAssertEqual(ran, [], "and no undo")
        XCTAssertEqual(st.notices.map(\.text), ["a", "b"])
        st.notices.last?.undoClicked()
        XCTAssertEqual(ran, ["b"], "Undo: its own undo")
        XCTAssertEqual(opened, ["Sc"], "and no open")
        st.notices.last?.closeClicked()
        XCTAssertTrue(st.notices.isEmpty, "the X: gone")
        XCTAssertEqual(ran, ["b"], "no undo")
        XCTAssertEqual(opened, ["Sc"], "no open")
        st.show("title\nmessage", undo: nil, session: nil)
        let two = st.notices.last
        XCTAssertTrue(hit(two, \.messageFrame) === two?.bodyView, "the message's centre: the Body")
    }
}
