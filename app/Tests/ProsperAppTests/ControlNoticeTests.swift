import AppKit
import ProsperControl
@testable import ProsperEngineKernel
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
        changes.present = { [weak self] text, undo, _ in self?.shown.append(Shown(text: text.text, undo: undo)) }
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
        XCTAssertEqual(shown.map(\.text), ["Changed: color to Royal Purple\nby an agent"])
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

    /// #2876: an undo that changed nothing is not undone in `ctl log`, and can run again until it did its work.
    func testARefusedUndoIsNotUndoneAndCanRunAgain() async {
        var reg = registry()
        let refuses = Count(), runs = Count()
        refuses.n = 1
        reg.register(.change(name: "fire", summary: "fire it") { _, _ in
            ControlChange(summary: "fired it") {
                runs.n += 1
                if refuses.n > 0 { ControlChange.undoRefused() }
            }
        })
        _ = await call(reg, #"{"cmd":"fire"}"#)
        XCTAssertFalse(reg.changes.undo(1))
        var log = await logChanges(reg)
        XCTAssertEqual(log.last?["undone"], .bool(false))
        XCTAssertEqual(log.last?["undoable"], .bool(true))
        refuses.n = 0
        XCTAssertTrue(reg.changes.undo(1))
        log = await logChanges(reg)
        XCTAssertEqual(log.last?["undone"], .bool(true))
        XCTAssertFalse(reg.changes.undo(1), "done once")
        XCTAssertEqual(runs.n, 2)
    }

    /// #2876: a refusal that comes later is its own change's, also after another undo ran and after its line left the log.
    func testALateRefusalIsOfItsOwnChange() {
        let changes = ControlChanges()
        changes.present = { _, _, _ in }
        var late: [@MainActor () -> Void] = []
        for i in 1...2 { changes.record(command: "c", summary: "change \(i)") { late.append(ControlChange.undoRefused) } }
        XCTAssertTrue(changes.undo(1))
        XCTAssertTrue(changes.undo(2))
        late.first?()
        XCTAssertEqual(changes.entries.map(\.undone), [false, true])
        XCTAssertTrue(changes.undo(1), "again")
        for i in 0..<ControlChanges.capacity { changes.record(command: "c", summary: "later \(i)") }
        late.last?()
        XCTAssertFalse(changes.undo(1), "out of the log: no undo is kept")
        ControlChange.undoRefused()   // outside a run: of no change
        XCTAssertFalse(changes.entries.contains(where: \.undone))
    }

    func testAChangeWithNoInverseHasNoUndoAndTheLogSaysNotUndoable() async {
        var reg = registry()
        reg.register(.change(name: "fire", summary: "fire it") { _, _ in ControlChange(summary: "fired it", verb: "ran") })
        let r = await call(reg, #"{"cmd":"fire"}"#)
        XCTAssertTrue(r.ok, "\(r)")
        XCTAssertEqual(shown.map(\.text), ["Ran: fired it\nby an agent"])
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
        XCTAssertEqual(shown.map(\.text), ["Changed: " + want + "\nby an agent"])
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
    }

    // MARK: - #2523: the content builder, per kind

    private func content(_ command: String, object: String? = nil, summary: String = "s", verb: String = "changed",
                         sender: String? = nil, target: String? = nil, body: String? = nil, note: String? = nil) -> ControlNoticeContent {
        ControlChanges.content(command: command, object: object, summary: summary, verb: verb, sender: sender, target: target,
                               body: body, note: note)
    }

    /// The title names the object and its outcome first; the quiet line says who, then the rollback or no-Undo note.
    func testContentPerKindTitlesTheObjectAndItsOutcome() {
        let kit = content("kits.apply", object: "Prosper Agent Kit 0.4.30", verb: "applied", sender: "prosper", note: "Roll back in Settings")
        XCTAssertEqual(kit, ControlNoticeContent(symbol: "shippingbox", title: "Prosper Agent Kit 0.4.30 applied",
                                                 detail: "by session prosper · Roll back in Settings", body: nil))
        let set = content("settings.set", object: "Theme", summary: "Theme to Royal Purple", verb: "set to Royal Purple", sender: "api")
        XCTAssertEqual(set, ControlNoticeContent(symbol: "gearshape", title: "Theme set to Royal Purple", detail: "by session api"))
        // sessions.say: the two-party form, the same title and quiet line, the message below.
        let say = content("sessions.say", object: "Message to api-qa", verb: "sent", sender: "api", target: "api-qa", body: "go on")
        XCTAssertEqual(say, ControlNoticeContent(symbol: "terminal", title: "Message to api-qa sent", detail: "by session api", body: "go on"))
        XCTAssertEqual(say.text, "Message to api-qa sent\nby session api\ngo on")
        // No sender: "by an agent". No object: "<Verb>: <summary>". An empty verb: the object alone (notify).
        XCTAssertEqual(content("color", summary: "color to red").title, "Changed: color to red")
        XCTAssertEqual(content("color", summary: "color to red").detail, "by an agent")
        XCTAssertEqual(content("color", object: "", summary: "color to red").title, "Changed: color to red", "an empty object: the summary")
        XCTAssertEqual(content("notify", object: "Build done", verb: "").title, "Build done")
        XCTAssertEqual(content("color", note: "").detail, "by an agent", "an empty note adds nothing")
        // A body shows below (a message, or a kit's config lines); an empty one does not.
        XCTAssertEqual(content("kits.apply", body: "hi").body, "hi")
        XCTAssertTrue(content("sessions.new", target: "api", body: "").body == nil)
    }

    /// Each kind's leading symbol, by the command's first word; anything else the slider.
    func testEachKindHasItsSymbol() {
        let want = ["kits.apply": "shippingbox", "sessions.say": "terminal", "settings.set": "gearshape", "themes.set": "gearshape",
                    "clipboard.put": "doc.on.clipboard", "layouts.new": "rectangle.split.2x1", "layout.set": "rectangle.split.2x1",
                    "snippets.set": "text.quote", "actions.run": "bolt", "notify": "slider.horizontal.3", "": "slider.horizontal.3"]
        for (command, symbol) in want { XCTAssertEqual(ControlChanges.symbol(for: command), symbol, command) }
        for symbol in Set(want.values) { XCTAssertTrue(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, symbol) }
    }

    /// A failure after the reply: the kind symbol, the title, the reason on the quiet line, no Undo, its session.
    func testAFailureNoticeHasTheKindSymbolAndTheReasonBelow() {
        let changes = ControlChanges()
        var got: [(ControlNoticeContent, Bool, ControlNoticeSession?)] = []
        changes.present = { got.append(($0, $1 != nil, $2)) }
        changes.presentFailure(command: "sessions.say", title: "Message to api failed", why: "busy\u{202E}", session: "api")
        XCTAssertEqual(got.first?.0, ControlNoticeContent(symbol: "terminal", title: "Message to api failed", detail: "busy"))
        XCTAssertEqual(got.first?.1, false)
        XCTAssertEqual(got.first?.2, ControlNoticeSession(name: "api", mac: .this))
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
        XCTAssertEqual(shown.map(\.text).last, "Changed: color to blue\nby session Perf")
        XCTAssertEqual(count.n, 1, "one lookup for the change")
        var log = await logChanges(reg)
        XCTAssertEqual(log.last?["sender"], .string("Perf"))
        XCTAssertEqual(reg.changes.entries.last?.sender, "Perf")

        _ = await call(reg, #"{"cmd":"color","args":{"to":"green"},"from":"a-terminal"}"#)
        XCTAssertEqual(shown.map(\.text).last, "Changed: color to green\nby an agent", "unknown sender: by an agent")
        _ = await call(reg, #"{"cmd":"color","args":{"to":"red"}}"#)
        XCTAssertEqual(shown.map(\.text).last, "Changed: color to red\nby an agent", "no sender: by an agent")
        log = await logChanges(reg)
        XCTAssertTrue(log.last?["sender"] == nil)

        let before = count.n
        _ = await call(reg, #"{"cmd":"log","from":"perf-1"}"#)
        _ = await call(reg, #"{"cmd":"ping","from":"perf-1"}"#)
        XCTAssertEqual(count.n, before, "a read costs no lookup")
    }

    /// The message below a message notice's title: whole (300 characters come through), at most eight lines and a "…"
    /// line, every line cleaned of bidi and control characters, the whole at most bodyMax.
    func testMessageNoticeShowsTheWholeMessageUpToEightLinesCleaned() {
        let long = String(repeating: "abcdefghij", count: 30)
        XCTAssertEqual(content("sessions.say", object: "Message to API", verb: "sent", sender: "Perf", target: "API", body: long).text,
                       "Message to API sent\nby session Perf\n" + long)
        XCTAssertEqual(ControlChanges.messageBody("go on"), "go on")

        let twelve = (1...12).map { "line \($0)" }.joined(separator: "\n")
        let t = ControlChanges.messageBody(twelve)
        let lines = t.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 8 + 1, "eight lines, the ellipsis")
        XCTAssertEqual(lines.last, "…")
        XCTAssertTrue(t.contains("line 8") && !t.contains("line 9"))
        let eight = (1...8).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertFalse(ControlChanges.messageBody(eight).hasSuffix("…"))

        XCTAssertEqual(ControlChanges.messageBody("ok\u{202E}evil\u{07}\tnow\nnext\u{200B}"), "okevilnow\nnext")

        let huge = ControlChanges.messageBody(String(repeating: "x", count: 5000))
        XCTAssertEqual(huge.count, ControlChanges.bodyMax)
        XCTAssertTrue(huge.hasSuffix("…"))
    }

    /// Through record: a change with a target and a message shows the message notice; the log keeps the short summary.
    func testRecordShowsTheMessageNoticeAndKeepsTheLogSummaryShort() {
        let changes = ControlChanges()
        var texts: [String] = []
        changes.present = { text, _, _ in texts.append(text.text) }
        let message = String(repeating: "m", count: 300)
        let c = ControlChange(summary: "API: \(message)", verb: "sent", object: "Message\u{202E} to API", note: "x\u{202E}y", target: "API", body: message)
        changes.record(command: "sessions.say", change: c, sender: "Perf")
        XCTAssertEqual(texts, ["Message to API sent\nby session Perf · xy\n" + message], "the object and the note come cleaned")
        XCTAssertEqual(changes.entries.count, 1)
        guard let e = changes.entries.last else { return XCTFail("no entry") }
        XCTAssertEqual(e.summary.count, ControlChanges.summaryMax)
        XCTAssertEqual(e.sender, "Perf")
    }

    /// #2057: offscreen (no window shown, cacheDisplay): a body line of letters carrying the capMarks ceiling of three
    /// combining marks each adds no ink inside the title field's rect, against the same notice with a plain body.
    func testCombiningMarksInTheMessageDoNotDrawOverTheTitleLine() {
        func render(_ body: String) -> (bytes: [UInt8], rowBytes: Int, titleTop: Int, titleRows: Int, total: Int)? {
            let n = ControlNotice()
            let p = n.makePanel()
            let size = n.layout(ControlNoticeContent(symbol: "terminal", title: "Message to API sent", detail: "by session Perf", body: body))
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

    /// #2523 (#2064's ask, the title's end stays visible): a long object name wraps to two lines, whole, at the usual
    /// width; one that needs more than two there gets the wide notice; a short one is one line. No window is shown.
    func testALongObjectNameWrapsToTwoLinesUncut() {
        let n = ControlNotice()
        _ = n.makePanel()
        let short = n.layout(ControlNoticeContent(symbol: "shippingbox", title: "Kit applied", detail: "by session api"))
        let lineH = n.titleFrame.height
        XCTAssertEqual(short.width, ControlNotice.width)
        XCTAssertEqual(n.titleBreakMode, .byWordWrapping)
        XCTAssertEqual(n.titleMaxLines, ControlNotice.titleLines)
        let name = "Prosper Agent Kit For Long Running Sessions 0.4.30 applied"
        n.set(ControlNoticeContent(symbol: "shippingbox", title: name, detail: "by session api"), undo: nil, session: nil)
        let two = n.size
        XCTAssertEqual(two.width, ControlNotice.width, "two lines fit the usual width")
        XCTAssertEqual(n.titleFrame.height, 2 * lineH, "wrapped to two lines")
        XCTAssertTrue(n.text.hasPrefix(name + "\n"), "the whole name, uncut")
        XCTAssertTrue(n.titleFrame.maxY > n.detailFrame.maxY && n.detailFrame.maxY <= n.titleFrame.minY, "the quiet line under the title")
        let longer = String(repeating: "Prosper Agent Kit ", count: 5) + "0.4.30 applied"
        XCTAssertGreaterThan(ControlNotice.lineCount(longer, font: .systemFont(ofSize: 13, weight: .semibold), width: n.titleFrame.width), 2)
        let wide = n.layout(ControlNoticeContent(symbol: "shippingbox", title: longer, detail: "by session api"))
        XCTAssertEqual(wide.width, ControlNotice.wideWidth, "past two lines: the wide notice")
        XCTAssertEqual(n.titleFrame.height, 2 * lineH, "still two lines at most")
        XCTAssertEqual(ControlNotice.lineCount("", font: .systemFont(ofSize: 13), width: 100), 1)
        XCTAssertEqual(ControlNotice.lineCount("abc", font: .systemFont(ofSize: 13), width: 2), 1)
    }

    /// A longer notice stays up longer, never shorter than today's six seconds nor past twelve.
    func testDisplayTimeScalesWithLengthAndStopsAtTheCap() {
        XCTAssertEqual(ControlNotice.seconds(for: "Agent changed: x"), ControlNotice.visibleSeconds)
        XCTAssertEqual(ControlNotice.seconds(for: String(repeating: "a", count: 200)), 10)
        XCTAssertEqual(ControlNotice.seconds(for: String(repeating: "a", count: 1000)), ControlNotice.maxSeconds)
        XCTAssertEqual(ControlNotice.maxSeconds, 12)
    }

    // MARK: - #3353: the switch "Show a card for each change"

    private func cards(_ on: Bool?) {
        Preferences.defaults.set(on, forKey: Preferences.agentChangeCardsKey)
        addTeardownBlock { Preferences.defaults.removeObject(forKey: Preferences.agentChangeCardsKey) }
    }

    /// On (also unset): a card as before. Off: none of any change, but the log and each Undo as before, and the cards nothing
    /// else tells: a failure and a message. On again: nothing of the time before.
    func testTheSwitchTurnsOffTheCardsOfChangesOnly() async {
        let reg = registry(), changes = reg.changes, commands = ["settings.set", "sessions.say", "kits.apply"]
        for on in [nil, true] as [Bool?] {
            cards(on)
            shown = []
            for c in commands { changes.record(command: c, summary: "x", object: c) }
            XCTAssertEqual(shown.map(\.text), commands.map { "\($0) changed\nby an agent" }, "\(String(describing: on))")
        }
        cards(false)
        shown = []
        let before = changes.entries.count
        for c in commands + ["web.open"] { changes.record(command: c, summary: "x", object: c) }
        let r = await call(reg, #"{"cmd":"color","args":{"to":"blue"}}"#)
        XCTAssertTrue(r.ok, "\(r)")
        XCTAssertEqual(shown.map(\.text), [])
        XCTAssertEqual(changes.entries.dropFirst(before).map(\.command), commands + ["web.open", "color"])
        let log = await logChanges(reg)
        XCTAssertEqual(log.last?["undoable"], .bool(true))
        XCTAssertTrue(changes.entries.last.map { changes.undo($0.id) } == true)
        XCTAssertEqual(box.color, "red", "undone without a card")

        changes.presentFailure(command: "sessions.say", title: "Message to api failed", why: "busy", session: "api")
        changes.record(command: "notify", summary: "Build done", verb: "", object: "Build done")
        XCTAssertEqual(shown.map(\.text), ["Message to api failed\nbusy", "Build done\nby an agent"])

        cards(true)
        XCTAssertEqual(shown.count, 2, "nothing old comes up")
        changes.record(command: "settings.set", summary: "x", object: "Theme")
        XCTAssertEqual(shown.count, 3)
        XCTAssertEqual(shown.last?.text, "Theme changed\nby an agent")
    }

    /// sec-1: a session that browses pushes no other change out of the log, nor its undo; and the other way round.
    func testPagesDoNotPushOtherChangesOutOfTheLog() {
        let changes = ControlChanges(), max = ControlChanges.capacity
        changes.present = { _, _, _ in }
        var undone = 0
        let first = changes.record(command: "settings.set", summary: "x", undo: { undone += 1 })
        for i in 0..<(max + 5) { changes.record(command: i % 2 == 0 ? "web.open" : "web.reload", summary: "page \(i)", undo: {}) }
        XCTAssertEqual(changes.entries.count, max + 1)
        XCTAssertEqual(changes.entries.first, first)
        XCTAssertEqual(changes.entries.dropFirst().first?.summary, "page 5", "the oldest pages go")
        XCTAssertTrue(changes.undo(first.id))
        XCTAssertEqual(undone, 1)
        for i in 0..<max { changes.record(command: "settings.set", summary: "later \(i)") }
        XCTAssertEqual(changes.entries.count, 2 * max)
        XCTAssertEqual(changes.entries.filter { ControlChanges.isPage($0.command) }.count, max)
        XCTAssertFalse(changes.undo(first.id), "gone from the log, and its undo with it")
    }

    /// The cards on screen and those under "+N more" go, without their Undo; a failure and a message stay.
    func testTurningTheSwitchOffTakesTheCardsOfChangesAway() {
        let (st, on) = stack(), changes = ControlChanges()
        cards(true)
        changes.present = { st.show($0, undo: $1, session: $2) }
        var ran = 0
        changes.presentFailure(command: "sessions.say", title: "failed", why: "busy", session: nil)
        for t in ["a", "b"] { changes.record(command: "settings.set", summary: t, undo: { ran += 1 }, object: t) }
        changes.record(command: "notify", summary: "Build done", verb: "", object: "Build done")
        changes.record(command: "settings.set", summary: "c", undo: { ran += 1 }, object: "c")
        let gone = st.notices.filter(\.content.isChange)
        XCTAssertEqual(gone.count, 3)
        XCTAssertEqual(st.visible.last?.text, "+3 more")
        st.switched(on: true)
        XCTAssertEqual(st.notices.count, 5, "on takes nothing away")
        st.switched(on: false)
        XCTAssertEqual(st.visible.map(\.content.title), ["Build done", "failed"])
        XCTAssertEqual(on().count, 2, "no panel of a change and no +N more")
        XCTAssertTrue(st.visible.allSatisfy(\.timing))
        XCTAssertFalse(gone.contains(where: \.timing))
        XCTAssertEqual(ran, 0)
        st.switched(on: false)
        st.switched(on: true)
        XCTAssertEqual(st.notices.count, 2, "nothing old comes up")
        XCTAssertTrue(changes.entries.last.map { changes.undo($0.id) } == true, "Undo without the card")
        XCTAssertEqual(ran, 1)
    }

    /// Only the person changes it: no ctl command, no other Mac; and its Settings row takes the cards away.
    func testOnlyThePersonChangesTheSwitch() async throws {
        let key = Preferences.agentChangeCardsKey
        cards(true)
        let r = await call(registry(), #"{"cmd":"settings.set","args":{"values":{"\#(key)":false}}}"#)
        XCTAssertEqual(r.error, "unknown setting '\(key)' (settings.schema lists them)")
        XCTAssertEqual(Preferences.defaults.object(forKey: key) as? Bool, true)
        XCTAssertTrue(shown.isEmpty)
        XCTAssertFalse(ControlSettings.all().contains { $0.key == key })
        XCTAssertTrue(ControlSettings.notSettings["Show a card for each change"] != nil)
        XCTAssertFalse(SyncedKeys.keys.contains(key))
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/SettingsWindow.swift"), encoding: .utf8)
        XCTAssertTrue(src.contains("set: { changeCards = $0; ControlNotices.shared.switched(on: $0) }"))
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
        st.area = { NSRect(x: 0, y: 0, width: 1440, height: 875) }   // #2902: never the real screen
        return (st, { on })
    }

    /// #2902: three long messages on a 1280 x 720 screen (615 points between menu bar and Dock): the third hung past the
    /// bottom. The oldest waits under "+1 more", its time standing still, and comes back, with its whole time and its own
    /// Undo, once a newer one goes.
    func testANoticePastTheBottomWaitsUnderPlusMoreAndComesBack() {
        let (st, on) = stack(), area = NSRect(x: 0, y: 80, width: 1280, height: 615)
        st.area = { area }
        var ran: [String] = []
        let body = (1...9).map { "line \($0)" }.joined(separator: "\n")
        for t in ["a", "b", "c"] {
            st.show(ControlNoticeContent(symbol: "terminal", title: t, detail: "by an agent", body: body), undo: { ran.append(t) }, session: nil)
        }
        let heights = st.notices.map(\.size.height)
        XCTAssertGreaterThan(16 + heights.reduce(0, +) + 2 * ControlNotices.gap, area.height, "three do not fit: \(heights)")
        XCTAssertEqual(st.visible.map(\.content.title), ["c", "b", "+1 more"])
        XCTAssertEqual(on().count, 3)
        XCTAssertTrue(st.visible.allSatisfy { area.contains($0.panelFrame) }, "\(st.visible.map(\.panelFrame))")
        XCTAssertEqual(st.notices.map(\.timing), [false, true, true])
        st.visible.first?.dismiss()
        XCTAssertEqual(st.visible.map(\.content.title), ["b", "a"])
        XCTAssertEqual(on().count, 2, "no +N more left")
        XCTAssertTrue(st.visible.allSatisfy { area.contains($0.panelFrame) && $0.timing })
        st.visible.last?.undoClicked()
        XCTAssertEqual(ran, ["a"])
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

    /// #2523: the X sits at the top right of the content, `side` in, centred on the title's first line, right of the
    /// title and of Undo; the kind symbol left of the title on the same line; Undo right of the text. Both layouts,
    /// with and without Undo. Built, never shown.
    func testCloseButtonIsTopRightOnTheTitleRow() {
        let plain = ControlNoticeContent(symbol: "shippingbox", title: "Prosper Agent Kit 0.4.30 applied", detail: "by session api")
        let message = ControlNoticeContent(symbol: "terminal", title: "Message to api-qa sent", detail: "by session api", body: "hello\nthere")
        for (c, undo) in [(plain, true), (message, true), (plain, false)] {
            let n = ControlNotice()
            var u: (@MainActor () -> Void)?
            if undo { u = { @MainActor in } }
            n.set(c, undo: u, session: nil)
            let x = n.closeFrame, t = n.titleFrame, s = n.symbolFrame
            let lineH = ceil(NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: 13, weight: .semibold)))
            XCTAssertEqual(x.size, NSSize(width: ControlNotice.closeSide, height: ControlNotice.closeSide))
            XCTAssertEqual(x.maxX, n.size.width - ControlNotice.side, "the right padding")
            XCTAssertEqual(x.midY, t.maxY - lineH / 2, accuracy: 0.01, "centred on the title's first line")
            XCTAssertEqual(t.maxY, n.size.height - ControlNotice.pad, accuracy: 0.01, "the title at the top padding")
            XCTAssertTrue(x.minX >= t.maxX, "right of the title")
            XCTAssertEqual(s.midY, x.midY, accuracy: 0.01, "the symbol on the same line")
            XCTAssertTrue(s.minX == ControlNotice.side && s.maxX < t.minX, "the symbol left of the title")
            if undo { XCTAssertTrue(n.undoFrame.minX >= t.maxX && n.undoFrame.maxX < x.minX, "Undo right of the text, left of the X") }
        }
        let with = ControlNotice(), without = ControlNotice()
        with.set(plain, undo: {}, session: nil)
        without.set(plain, undo: nil, session: nil)
        XCTAssertEqual(without.titleFrame.width, with.titleFrame.width + ControlNotice.undoWidth + 8, "no Undo: the text takes its room")
    }

    /// #2523: the X is in the secondary colour, brighter while the pointer is over it, back when it leaves.
    func testCloseIsFaintUntilHovered() {
        let n = ControlNotice()
        n.set(ControlNoticeContent(symbol: nil, title: "a", detail: "b"), undo: nil, session: nil)
        let rest = n.closeTint
        XCTAssertTrue(rest != nil)
        n.closeView?.mouseEntered(with: NSEvent())
        XCTAssertTrue(n.closeTint != rest, "hovered: brighter")
        n.closeView?.mouseExited(with: NSEvent())
        XCTAssertTrue(n.closeTint == rest, "left: faint again")
        XCTAssertFalse(n.detailHidden)
        n.set(ControlNoticeContent(symbol: nil, title: "+2 more"), undo: nil, session: nil, closable: false)
        XCTAssertTrue(n.detailHidden, "no quiet line: no detail field")
        XCTAssertEqual(n.symbolFrame.width, ControlNotice.symbolSide)
    }

    /// Through record: a body click opens the target, else the sender, then dismisses; with neither it only dismisses.
    func testBodyClickOpensTheTargetElseTheSender() {
        let (st, _) = stack()
        var opened: [String] = []
        st.open = { opened.append($0.name) }
        let changes = ControlChanges()
        changes.present = { st.show($0, undo: $1, session: $2) }
        changes.record(command: "sessions.say", change: ControlChange(summary: "API: hi", verb: "messaged", target: "API", body: "hi"), sender: "Perf")
        changes.record(command: "color", change: ControlChange(summary: "color to red"), sender: "Perf")
        changes.record(command: "color", change: ControlChange(summary: "color to blue"), sender: nil)
        XCTAssertEqual(st.notices.map(\.session), [ControlNoticeSession(name: "API", mac: .this), ControlNoticeSession(name: "Perf", mac: .this), nil])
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
        XCTAssertEqual(st.visible.map(\.text), ["Changed: color to blue\nby an agent"])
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
    /// by one runloop turn, then both go (no leak). #2676: the turn is awaited, not one 50 ms nested runloop run: on a
    /// loaded runner (nightly 12-16, 1808 baseline: the row took 5.6 s) that run can return before the main queue lets both go.
    func testAClickedNoticeAndItsPanelLiveUntilTheNextRunloopTurnThenGo() async {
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
        // The main actor is free while this sleeps: the queued keep-alive runs and AppKit lets the panel go. A notice that
        // never goes still fails, after the deadline.
        let deadline = Date().addingTimeInterval(10)
        while n != nil || p != nil, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(n == nil, "the notice goes after the turn")
        XCTAssertTrue(p == nil, "the panel goes after the turn")
    }

    /// A change's own `session` is what the click opens, over its target (another Mac's "<name> on <host>").
    func testANoticeOpensTheChangesOwnSessionOverItsTarget() {
        let (st, _) = stack()
        var opened: [String] = []
        st.open = { opened.append($0.name) }
        let changes = ControlChanges()
        changes.present = { st.show($0, undo: $1, session: $2) }
        changes.record(command: "sessions.new", change: ControlChange(summary: "web on mini", verb: "started", object: "web on mini",
                                                                      target: "web on mini", body: "hi", session: "web", host: "mini"), sender: "Perf")
        XCTAssertEqual(st.notices.first?.text, "web on mini started\nby session Perf\nhi")
        XCTAssertEqual(st.notices.first?.session, ControlNoticeSession(name: "web", mac: .other("mini")))
        st.notices.first?.bodyClicked()
        XCTAssertEqual(opened, ["web"])
    }

    /// Where a click lands, by hit-testing a panel that is never shown (no window is ordered in, no event is posted):
    /// the title's centre hits the inert title label on the Body (a click there is the body click), Undo's centre Undo, the
    /// X's centre the X. Each is then routed as its handler: open and no undo, undo and no open, dismissed alone.
    func testHitsOnTheTitleUndoAndXReachTheirOwnHandler() {
        let (st, _) = stack()
        var opened: [String] = [], ran: [String] = []
        st.open = { opened.append($0.name) }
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
        st.show(ControlNoticeContent(symbol: nil, title: "title", body: "message"), undo: nil, session: nil)
        let two = st.notices.last
        XCTAssertTrue(hit(two, \.messageFrame) === two?.bodyView, "the message's centre: the Body")
    }
}

/// #2876: a change in a log of its own, for a row that asks whether its undo refused.
@MainActor struct LoggedUndo {
    let log = ControlChanges()
    private let id: Int

    init(_ change: ControlChange) {
        log.present = { _, _, _ in }
        log.record(command: "row", change: change, sender: nil)
        id = log.entries.last?.id ?? -1
    }

    /// False: refused. The log says the same.
    func run(line: UInt = #line) -> Bool {
        let done = log.undo(id)
        XCTAssertEqual(log.entries.last?.undone, done, "the log", line: line)
        return done
    }
}

/// The stack rows' title-only notices ("a", "b", ...).
@MainActor private extension ControlNotices {
    func show(_ title: String, undo: (@MainActor () -> Void)?, session: String?) {
        show(ControlNoticeContent(symbol: nil, title: title), undo: undo, session: session.map { ControlNoticeSession(name: $0) })
    }
}
