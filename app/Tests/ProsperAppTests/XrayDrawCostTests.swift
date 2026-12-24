import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2869: what the X-ray drawer draws when an answer lands, a session is switched and a tab shows first, with a real
/// session's row counts (made-up data). The count rows run always: rows drawn against rows in all. The timing row is
/// heavy only and prints ("DRAW ..." lines), it asserts no time. Offscreen: windows never shown, no dch, no event.
@MainActor
final class XrayDrawCostTests: XCTestCase {
    typealias P = AgentPanePerfTests
    static let size = CGSize(width: 440, height: 860)

    // MARK: data

    static func title(_ i: Int, _ extra: String = "") -> String {
        let more = ["see https://example.com/acme/api/pull/\(i) and `Parser.swift:\(i)`", "with **bold** words and a longer tail that goes on past the row's end",
                    "after the login test of api-qa failed again", "\u{1F680} caf\u{E9} \u{65E5}\u{672C}\u{8A9E}"][i % 4]
        return "Item number \(i)\(extra): look at the parser and fix the failing row, \(more)"
    }
    static func str(_ s: String) -> String { String(decoding: (try? JSONEncoder().encode(s)) ?? Data("\"\"".utf8), as: UTF8.self) }

    /// `count` tasks (a third pending, the rest done), row `changed` with another title.
    static func tasks(_ count: Int = 600, changed: Int? = nil, extra: Int = 0, key: String = "task") -> (status: Int32, out: Data) {
        let ids = Array((count + 1)..<(count + 1 + extra)) + Array(1...count)
        return (0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.header] + ids.map { i in
            #"{"\#(key)":{"id":"\#(i)","title":\#(str(title(i, i == changed ? " (changed)" : ""))),"status":"\#(i % 3 == 0 || i > count ? "pending" : "done")","label":"\#(i % 5 == 0 ? "IN REVIEW" : "pending")","note":"a note","created":"2026-11-16T09:00:00Z","updated":"2026-11-1\#(i % 6)T11:00:00Z","blocked_by":[\#(i % 9 == 0 ? "\"1\"" : "")]}}"#
        } + [#"{"done":true,"count":\#(ids.count),"dropped":0}"#]))
    }
    static func memory(_ count: Int = 200, changed: Int? = nil) -> (status: Int32, out: Data) {
        let body = str((0..<40).map { "Line \($0) of the note, [a link](https://example.com/\($0)) and `code`." }.joined(separator: "\n"))
        return (0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.memory[0]] + (1...count).map { i in
            #"{"memory":{"id":"m\#(i)","title":\#(str(title(i, i == changed ? " (changed)" : ""))),"kind":"feedback","scope":"\#(i % 2 == 0 ? "user" : "project")","path":"/Users/example/projects/a-longer-folder-name/memory/m\#(i).md","session":null,"body":\#(body)}}"#
        } + [#"{"done":true,"count":\#(count),"dropped":0}"#]))
    }
    static func chapters(_ count: Int = 300, changed: Int? = nil, refs: Int = 400) -> (status: Int32, out: Data) {
        let c = (1...count).map { i in
            #"{"anchor":"f3a41c:\#(i * 100)","offset":\#(i * 100),"i":\#(i),"at":\#(1794304860 + i),"title":\#(str(title(i, i == changed ? " (changed)" : ""))),"kind":"prompt","partial":false,"error":false,"response":\#(str(title(i))),"tools":"Bash \#(i % 7)"}"#
        }
        let r = (0..<refs).map { i in
            ##"{"key":"#\##(i)","shape":"issue","text":"#\##(i)","count":\##(i % 9 + 1),"last_offset":\##(i * 10),"defined":\##(i % 3 == 0),"definitions":1,"title":\##(str(title(i)))}"##
        }
        return (0, Data((#"{"schema":1,"session":"api","session_id":"0b1f6a52-4c1e-4d7a-9a51-2f6d8c3e7a10","live":true,"corpus":"claude","reason":null,"available":true,"chapters":["#
            + c.joined(separator: ",") + #"],"chapters_evicted":false,"refs":["# + r.joined(separator: ",") + #"],"dropped_keys":0}"#).utf8))
    }
    /// The open's four answers, parsed (as the reads do off main).
    static func answers(changed: Int? = nil) -> [XrayParsed] {
        [XrayPanelModel.parse(.tasks, tasks(changed: changed)), XrayPanelModel.parse(.memory, memory(changed: changed)),
         XrayPanelModel.parse(.chapters, chapters(changed: changed), refs: true),
         XrayPanelModel.parse(.questions, tasks(120, changed: changed, key: "question"))]
    }

    // MARK: harness

    private var was: (refs: @MainActor () -> Bool, questions: @MainActor () -> Bool)?
    override func setUp() {
        was = (XrayPanels.refsTab, XrayPanels.questionsTab)
        (XrayPanels.refsTab, XrayPanels.questionsTab) = ({ true }, { true })
    }
    override func tearDown() {
        if let was { (XrayPanels.refsTab, XrayPanels.questionsTab) = (was.refs, was.questions) }
        XrayPaneProbe.bodies = nil
    }

    func panel(_ tab: XrayTab) -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: tab)
        p.now = { XrayPanelTasksTests.now }
        p.above = { true }
        p.below = { .questions }
        return p
    }

    /// The drawer's top view (or its bottom one) in a never-shown window at the drawer's size.
    func hosted(_ p: XrayPanelModel, bottom: Bool = false, _ body: (NSView) throws -> Void) rethrows {
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Themed(keepsViews: true) {
            Group {
                if bottom { XrayBottomView(panel: p, target: XrayChaptersTests.local, store: nil, total: Self.size.height, alone: true) }
                else { XrayPanelView(panel: p) }
            }
        })
        host.frame = CGRect(origin: .zero, size: Self.size)
        win.contentView = host
        defer { win.contentView = nil; win.close(); p.stop() }
        P().settle(host)
        try body(host)
        XCTAssertFalse(win.isVisible, "never shown")
    }

    struct Cost {
        var action = 0.0, layout = 0.0, display = 0.0, tail = 0.0
        var rows: [String: Int] = [:]
        var total: Double { action + layout + display + tail }
        var drawn: Int { rows.values.reduce(0, +) }
    }

    /// `op`, then the layout, the display and three more passes (work it queued), each timed; the row bodies it ran.
    func cost(_ v: NSView, _ op: () -> Void) -> Cost {
        XrayPaneProbe.bodies = [:]
        var c = Cost()
        c.action = P.ms(op)
        c.layout = P.ms { v.layoutSubtreeIfNeeded() }
        c.display = P.ms { v.displayIfNeeded(); CATransaction.flush() }
        c.tail = P.ms {
            for _ in 0..<3 {
                RunLoop.current.run(until: Date())
                v.layoutSubtreeIfNeeded()
                v.displayIfNeeded()
                CATransaction.flush()
            }
        }
        for (k, n) in XrayPaneProbe.bodies ?? [:] where k.hasPrefix("row ") { c.rows[String(k.dropFirst(4))] = n }
        XrayPaneProbe.bodies = nil
        return c
    }

    func say(_ name: String, _ c: Cost, of all: Int) {
        print(String(format: "DRAW %@: %.1f ms = action %.1f + layout %.1f + display %.1f + tail %.1f; row bodies %@ of %d", name,
                     c.total, c.action, c.layout, c.display, c.tail, "\(c.rows.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" })", all))
    }

    static let kinds: [(tab: XrayTab, kind: String, all: Int)] = [(.tasks, "task", 600), (.memory, "memory", 200), (.prompts, "prompt", 300), (.refs, "ref", 400)]

    func scroll(_ v: NSView) -> NSScrollView? { (v as? NSScrollView) ?? v.subviews.lazy.compactMap { self.scroll($0) }.first }

    // MARK: rows drawn (always)

    /// An answer draws the rows on screen, never the list: first, and again with one changed row; every list. Red with a
    /// list whose stack is not lazy or is asked for its whole height.
    func testAnAnswerDrawsTheRowsOnScreenOnly() {
        for (tab, kind, all) in Self.kinds {
            let p = panel(tab)
            hosted(p) { v in
                if tab == .tasks { XrayTaskFoldTests.unfold(p) }   // Pending and Done open: all 600 in the list
                let first = cost(v) { p.apply(Self.answers()) }
                XCTAssertTrue(p.has(tab), "\(tab): control, it has rows")
                XCTAssertGreaterThan(first.rows[kind] ?? 0, 0, "\(tab): control, rows were drawn")
                XCTAssertLessThan(first.rows[kind] ?? all, all / 2, "\(tab): the first answer")
                let second = cost(v) { p.apply(Self.answers(changed: 599)) }
                XCTAssertLessThan(second.rows[kind] ?? 0, all / 2, "\(tab): one changed row")
                XCTAssertEqual(second.rows.filter { $0.key != kind }.count, 0, "\(tab): no other list draws")
                say("rows \(tab.rawValue) first", first, of: all)
                say("rows \(tab.rawValue) one changed", second, of: all)
            }
        }
    }

    /// #2869: a tab switch draws the list it shows, not the one it hides; a list shown again starts at its top (it was
    /// scrolled when it was hidden). Red at base: the hidden list's rows drawn once more at every switch.
    func testATabSwitchDrawsNoRowOfTheListItHides() throws {
        for (tab, kind, _) in Self.kinds {
            let p = panel(tab), other: (tab: XrayTab, kind: String) = tab == .prompts ? (.memory, "memory") : (.prompts, "prompt")
            try hosted(p) { v in
                if tab == .tasks { XrayTaskFoldTests.unfold(p) }
                p.apply(Self.answers())
                P().settle(v)
                let s = try XCTUnwrap(scroll(v), "\(tab): its scroll view"), top = s.contentView.bounds.minY
                s.contentView.scroll(to: CGPoint(x: 0, y: top + 1500))
                s.reflectScrolledClipView(s.contentView)
                P().settle(v)
                XCTAssertGreaterThan(s.contentView.bounds.minY, top + 1000, "\(tab): control, scrolled")
                let away = cost(v) { p.select(other.tab) }
                XCTAssertGreaterThan(away.rows[other.kind] ?? 0, 0, "\(tab): control, the shown list draws")
                XCTAssertEqual(away.rows[kind] ?? 0, 0, "\(tab): the hidden list")
                P().settle(v)
                let back = cost(v) { p.select(tab) }
                XCTAssertGreaterThan(back.rows[kind] ?? 0, 0, "\(tab): shown again, drawn from the data of now")
                XCTAssertEqual(back.rows[other.kind] ?? 0, 0, "\(tab): the list hidden on the way back")
                XCTAssertEqual(s.contentView.bounds.minY, top, accuracy: 1, "\(tab): from its top")
                say("switch away from \(tab.rawValue)", away, of: 0)
                say("switch back to \(tab.rawValue)", back, of: 0)
            }
        }
    }

    /// #2869: a kept list with no rows is drawn again when it hides (its loader must stop); a hidden one never.
    func testAKeptListWithNoRowsIsDrawnAgainWhenItHides() {
        let one = NSObject(), two = NSObject()
        func list(_ on: Bool, _ rows: Bool, _ p: NSObject? = nil) -> XrayKeptList<EmptyView> {
            XrayKeptList(panel: ObjectIdentifier(p ?? one), on: on, rows: rows) { EmptyView() }
        }
        XCTAssertFalse(list(false, true) == list(false, true, two), "another panel's list")
        XCTAssertFalse(list(true, true) == list(false, true, two), "another panel's list, hiding")
        XCTAssertTrue(list(true, true) == list(false, true))
        XCTAssertTrue(list(false, false) == list(false, true))
        XCTAssertFalse(list(true, false) == list(false, false))
        XCTAssertFalse(list(true, false) == list(false, true))
        XCTAssertFalse(list(true, true) == list(false, false))
        for was in [true, false] { XCTAssertFalse(list(was, true) == list(true, true), "a shown list always") }
    }

    /// QA q2105 (#2882): the drawer moves from a panel showing Tasks to one on another tab that has visited Tasks, then
    /// back: the first panel's list starts at its top (#2092). Red at base: the hidden list kept the first panel's and
    /// stood where it was.
    func testAListBackFromAnotherPanelStartsAtItsTop() throws {
        final class Shown: ObservableObject {
            @Published var panel: XrayPanelModel
            init(_ p: XrayPanelModel) { panel = p }
        }
        struct Drawer: View {
            @ObservedObject var shown: Shown
            var body: some View { XrayPanelView(panel: shown.panel) }
        }
        let a = panel(.tasks), b = panel(.prompts), shown = Shown(a)
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        let v = NSHostingView(rootView: Themed(keepsViews: true) { Drawer(shown: shown) })
        v.frame = CGRect(origin: .zero, size: Self.size)
        win.contentView = v
        defer { win.contentView = nil; win.close(); a.stop(); b.stop() }
        XrayTaskFoldTests.unfold(a)
        XrayTaskFoldTests.unfold(b)
        a.apply(Self.answers())
        b.apply(Self.answers())
        b.select(.tasks)
        b.select(.prompts)   // Tasks visited, then left
        XCTAssertTrue(b.keptTabs.contains(.tasks), "control: b keeps a Tasks list")
        P().settle(v)
        let s = try XCTUnwrap(scroll(v), "a's Tasks scroll view"), top = s.contentView.bounds.minY
        s.contentView.scroll(to: CGPoint(x: 0, y: top + 1500))
        s.reflectScrolledClipView(s.contentView)
        P().settle(v)
        XCTAssertGreaterThan(s.contentView.bounds.minY, top + 1000, "control: scrolled")
        shown.panel = b
        P().settle(v)
        shown.panel = a
        P().settle(v)
        let now = try XCTUnwrap(scroll(v), "a's Tasks scroll view, back")
        XCTAssertEqual(now.contentView.bounds.minY, top, accuracy: 1, "back on the first panel: its list at its top")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    // MARK: timings (heavy, printed)

    func testTimings() throws {
        try requireHeavyTests()
        let first = Self.answers(), changed = Self.answers(changed: 599)
        let grown = [XrayPanelModel.parse(.tasks, Self.tasks(extra: 3))]
        for run in 1...3 {
            for (tab, _, all) in Self.kinds {   // (a) an answer applied while its tab shows
                for open in tab == .tasks ? [false, true] : [false] {
                    let p = panel(tab), name = "\(tab.rawValue)\(open ? " unfolded" : "") #\(run)"
                    hosted(p) { v in
                        if open { XrayTaskFoldTests.unfold(p) }
                        say("(a) first answer, \(name)", cost(v) { p.apply(first) }, of: all)
                        say("(a) same answer, \(name)", cost(v) { p.apply(first) }, of: all)
                        say("(a) one changed row, \(name)", cost(v) { p.apply(changed) }, of: all)
                        guard let s = scroll(v), let doc = s.documentView else { return print("DRAW no scroll view, \(name)") }
                        let to = max(0, doc.frame.height * 0.6)
                        say("(a) scroll to 60% of \(Int(doc.frame.height)) pt, \(name)", cost(v) {
                            s.contentView.scroll(to: CGPoint(x: 0, y: to))
                            s.reflectScrolledClipView(s.contentView)
                        }, of: all)
                        P().settle(v)
                        say("(a) one changed row, scrolled (top row \(p.topRow ?? "nil")), \(name)", cost(v) { p.apply(first) }, of: all)
                        if tab == .tasks { say("(a) 3 new rows above, scrolled, \(name)", cost(v) { p.apply(grown) }, of: all) }
                    }
                }
            }
            hosted(panel(.tasks), bottom: true) { _ in }   // warm the bottom view's types
            let q = panel(.tasks)
            hosted(q, bottom: true) { v in
                say("(a) first answer, questions #\(run)", cost(v) { q.apply(first) }, of: 120)
                say("(a) one changed row, questions #\(run)", cost(v) { q.apply(changed) }, of: 120)
            }
            for (tab, _, all) in Self.kinds {   // (c) the first show of a tab, then again
                let p = panel(tab == .tasks ? .prompts : .tasks)
                hosted(p) { v in
                    p.apply(first)
                    P().settle(v)
                    say("(c) first show, \(tab.rawValue) #\(run)", cost(v) { p.select(tab) }, of: all)
                    let other: XrayTab = tab == .tasks ? .prompts : .tasks
                    say("(c) back, \(other.rawValue) #\(run)", cost(v) { p.select(other) }, of: all)
                    say("(c) second show, \(tab.rawValue) #\(run)", cost(v) { p.select(tab) }, of: all)
                }
            }
            for tab in [XrayTab.search, .schedules] where tab.top {
                let p = panel(.tasks)
                hosted(p) { v in
                    p.apply(first)
                    P().settle(v)
                    say("(c) first show, \(tab.rawValue) (no rows) #\(run)", cost(v) { p.select(tab) }, of: 0)
                }
            }
        }
        // the text alone: 40 titles (a drawer's rows) measured by CoreText, and drawn as 40 one-line Texts
        let titles = (1...40).map { Self.title($0) }, font = NSFont.systemFont(ofSize: 12)
        print(String(format: "DRAW text measuring alone, 40 titles: %.2f ms", P.ms { for t in titles { _ = NSAttributedString(string: t, attributes: [.font: font]).size() } }))
        // what the main thread computes per list body, no view
        let p = panel(.tasks)
        p.apply(first)
        XrayTaskFoldTests.unfold(p)
        print(String(format: "DRAW lines alone: tasks %.2f, questions %.2f, memory %.2f, prompts %.2f, refs %.2f ms",
                     P.ms { _ = p.taskLines }, P.ms { _ = p.questionLines }, P.ms { _ = p.memoryLines }, P.ms { _ = p.prompts }, P.ms { _ = p.refLines }))
        p.stop()
    }

    /// (b) a switch between two such sessions with the drawer open, in the whole window (1 pane, 1600x900): each one's rows
    /// kept from its last show, so the first frame draws them.
    func testSwitchTimings() throws {
        try requireHeavyTests()
        let first = Self.answers()
        let perf = P()
        try perf.rig(panes: 1) { m, win, v in
            XrayPanels.keepRows = { true }
            for tab in [XrayTab.tasks, .memory, .prompts] {
                m.select(.live(perf.key("api")))
                if XrayPanels.shared.open[m.layout.focused] == nil { XCTAssertTrue(win.toggleXray()) }
                perf.settle(v)
                for n in ["api", "api-qa"] {   // each opened and filled once
                    m.select(.live(perf.key(n)))
                    perf.settle(v)
                    let p = try XCTUnwrap(XrayPanels.shared.open[m.layout.focused])
                    XCTAssertEqual(p.target.name, n, "the drawer follows")
                    p.select(tab)
                    perf.settle(v)
                    say("(b) first answer in the window, \(tab.rawValue), \(n)", cost(v) { p.apply(first) }, of: 1620)
                    perf.settle(v)
                }
                for i in 0..<6 {
                    let n = i % 2 == 0 ? "api" : "api-qa"
                    say("(b) switch to \(n), \(tab.rawValue) #\(i)", cost(v) { m.select(.live(perf.key(n))) }, of: 1620)
                    let p = XrayPanels.shared.open[m.layout.focused]
                    print("DRAW   drawn from kept rows: \(p?.has(tab) == true), tab \(p?.tab.rawValue ?? "none")")
                    perf.settle(v)
                    if let p { say("(b)   then its answers", cost(v) { p.apply(first) }, of: 1620) }
                    perf.settle(v)
                }
            }
        }
    }
}
