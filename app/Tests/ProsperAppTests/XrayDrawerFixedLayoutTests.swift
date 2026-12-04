import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2396 (operator 2026-12-04: "the size and positions to always be fixed, never moving around asynchronously"): the
/// X-ray drawer's frame is laid out at its final size from the first frame and data only fills in place. The tab strip
/// is there before the open's reads answered, at the same height after; each pill reserves a fixed count slot, so its
/// width (and the strip variant ViewThatFits picks) never follows a count; "Updating…" sits in a fixed-height footer, so
/// it moves no row. Offscreen only: hosting views never shown (AXTreeSupport.hosted), the model's own seams, fakes, no
/// dch, no event, no defaults written.
@MainActor
final class XrayDrawerFixedLayoutTests: XCTestCase {
    func fitting<V: View>(_ v: V) -> CGSize { NSHostingView(rootView: v).fittingSize }

    /// A loaded panel with every top tab (as XrayDrawerWidthTests.sevenTabs): Tasks, Memory, Prompts, Refs, Search.
    func loaded() -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        p.fromDch = { true }
        p.searchable = true
        p.apply(tasks: (0, XrayPanelTasksTests.tasksOut), memory: (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)),
                chapters: (0, XrayRefsParseTests.object(refs: XrayRefsTabTests.three)))
        return p
    }

    func unloaded() -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        p.searchable = true
        return p
    }

    func withRefsAndScale(_ body: @MainActor () -> Void) {
        let gate = XrayPanels.refsTab, scale = ThemeRuntime.scale
        defer { XrayPanels.refsTab = gate; ThemeRuntime.scale = scale }
        XrayPanels.refsTab = { true }
        body()
    }

    /// The strip (and the corpus line under it) has one height before the open's reads and after them, at each scale,
    /// at a drawer wide enough for the counts and at a narrow one. Red with the strip hidden until loaded
    /// (mutant 2396-strip-until-loaded) and with the corpus line drawn only once known.
    func testTheStripHeightIsTheSameBeforeAndAfterLoad() {
        withRefsAndScale {
            let before = unloaded(), after = loaded()
            defer { before.stop(); after.stop() }
            XCTAssertFalse(before.loaded)
            XCTAssertTrue(after.loaded, "control: the reads answered")
            XCTAssertEqual(before.tabs, after.tabs, "control: the same tabs")
            XCTAssertTrue(XrayTabStrip.items(before).allSatisfy { $0.count == nil }, "#2124: no count worked out while Reading…")
            for scale: CGFloat in [0.7, 1.0] {
                ThemeRuntime.scale = scale
                for width: CGFloat in [300, 480, 900] {
                    let a = fitting(XrayPanelView(panel: before).header.frame(width: width)).height
                    let b = fitting(XrayPanelView(panel: after).header.frame(width: width)).height
                    XCTAssertGreaterThan(a, 0, "measured at \(scale), \(width)")
                    XCTAssertEqual(a, b, accuracy: 0.5, "the same height loaded or not at \(scale), \(width)")
                }
            }
        }
    }

    /// A pill is as wide with no count, 3, 83, 1237 and past four digits, selected or not, in each tab; Search keeps no
    /// slot. Red with the slot sized to the count (mutant 2396-slot-sized) or kept only for a known count (2396-variant-counts).
    func testEachPillIsAsWideWhateverItsCount() {
        withRefsAndScale {
            ThemeRuntime.scale = 1.0
            @MainActor func width(_ t: XrayTab, _ title: String, selected: Bool) -> CGFloat {
                fitting(XrayTabStrip(items: [.init(tab: t, title: title, spoken: t.rawValue)], tab: selected ? t : .search,
                                     counts: true, select: { _ in })).width
            }
            for t in [XrayTab.tasks, .memory, .prompts, .refs] {
                for selected in [false, true] {
                    let blank = width(t, t.rawValue, selected: selected)
                    for c in ["3", "83", "1237", "\u{2265}1999", "123456"] {
                        XCTAssertEqual(width(t, "\(t.rawValue) \(c)", selected: selected), blank, accuracy: 0.5, "\(t) \(c), selected \(selected)")
                    }
                    let name = fitting(XrayTabStrip(items: [.init(tab: t, title: t.rawValue, spoken: "")], tab: .search, counts: false,
                                                    select: { _ in })).width
                    XCTAssertGreaterThan(blank, name + 10, "\(t): the slot is reserved")
                }
            }
            XCTAssertFalse(XrayPillText.slotted(.search))
            let search = fitting(XrayTabStrip(items: [.init(tab: .search, title: "Search", spoken: "")], tab: .tasks, counts: true, select: { _ in })).width
            let names = fitting(XrayTabStrip(items: [.init(tab: .search, title: "Search", spoken: "")], tab: .tasks, counts: false, select: { _ in })).width
            XCTAssertEqual(search, names, accuracy: 0.5, "Search: no slot")
            XCTAssertEqual(XrayPillText.count("Tasks 83", name: "Tasks"), "83")
            XCTAssertEqual(XrayPillText.count("Refs \u{2265}12", name: "Refs"), "\u{2265}12")
            XCTAssertEqual(XrayPillText.count("Memory 123456", name: "Memory"), XrayPillText.template, "never past the slot")
            XCTAssertTrue(XrayPillText.count("Tasks", name: "Tasks") == nil, "the name alone: blank")
            XCTAssertTrue(XrayPillText.count("Tasks ", name: "Tasks") == nil)
        }
    }

    /// ViewThatFits picks the first of counts, names, scroll whose ideal width fits; each variant's ideal width is the
    /// same before the reads (blank slots) and after (counts), and with four-digit counts, so the pick depends on the
    /// drawer's width alone. Red with the slot kept only for a known count (mutant 2396-variant-counts).
    func testTheStripVariantDependsOnlyOnTheWidth() {
        withRefsAndScale {
            let before = unloaded(), after = loaded()
            defer { before.stop(); after.stop() }
            for scale: CGFloat in [0.7, 1.0] {
                ThemeRuntime.scale = scale
                let big = XrayTabStrip.items(after).map {
                    XrayTabStrip.Item(tab: $0.tab, title: $0.tab == .search ? "Search" : "\($0.tab.rawValue) 1237", spoken: $0.spoken)
                }
                for counts in [true, false] {
                    let a = fitting(XrayTabStrip(panel: before, counts: counts)).width
                    let b = fitting(XrayTabStrip(panel: after, counts: counts)).width
                    let c = fitting(XrayTabStrip(items: big, tab: .tasks, counts: counts, select: { _ in })).width
                    XCTAssertGreaterThan(a, 0)
                    XCTAssertEqual(a, b, accuracy: 0.5, "counts \(counts) at \(scale): the same before and after the reads")
                    XCTAssertEqual(a, c, accuracy: 0.5, "counts \(counts) at \(scale): the same with four-digit counts")
                }
            }
        }
    }

    /// The footer line is one height in every state: blank, one line, many lines, Updating…, Updating… over lines.
    /// Red with the footer collapsed while empty (mutant 2396-footer-collapses).
    func testTheFooterHeightIsTheSameInEveryState() {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for scale: CGFloat in [0.7, 1.0] {
            ThemeRuntime.scale = scale
            let states: [(Bool, [String])] = [(false, []), (false, ["partial"]), (false, ["host unreachable", "partial", "3 not shown"]),
                                              (true, []), (true, ["partial"])]
            let heights = states.map { fitting(XrayFooterLine(updating: $0.0, lines: $0.1).frame(width: 300)).height }
            XCTAssertGreaterThan(heights.first ?? 0, 0, "measured at \(scale)")
            XCTAssertEqual(Set(heights.map { ($0 * 2).rounded() }).count, 1, "one height at \(scale): \(heights)")
        }
        XCTAssertEqual(XrayFooterLine(updating: false, lines: ["a", "b"]).text, "a \u{00B7} b")
    }

    /// Switching "Updating…" on and off over the shown Tasks list moves neither the filter nor the first row under it;
    /// the footer says "Updating…" while it is on (#2183 unchanged: updating(.tasks)). Red with "Updating…" back above
    /// the list (mutant 2396-updating-above).
    func testUpdatingMovesNoRow() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = loaded()
        defer { p.stop() }
        XCTAssertTrue(p.has(.tasks) && !p.updating(.tasks), "control: Tasks drawn, settled")
        let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p), CGSize(width: 480, height: 600))
        defer { win.contentView = nil; win.close() }
        func filterAndFirstRow(updating: Bool) -> (CGFloat, String, CGFloat)? {
            let tree = AXTreeSupport.poll(host) { nodes in
                nodes.contains { $0.label == "Filter tasks" && $0.frame.height > 0 }
                    && nodes.contains { $0.names.contains(XrayPanelModel.updatingText) } == updating
            }
            guard let f = tree.first(where: { $0.label == "Filter tasks" && $0.frame.height > 0 }) else { return nil }
            // AX frames are screen coordinates (y up): the first row is the topmost node fully under the filter
            let under = tree.filter { !$0.label.isEmpty && $0.frame.height > 0 && $0.frame.maxY <= f.frame.minY + 0.5 && !$0.ignored
                && !$0.names.contains(XrayPanelModel.updatingText) }
            guard let r = under.max(by: { $0.frame.maxY < $1.frame.maxY }) else { return nil }
            return (f.frame.minY, r.label, r.frame.maxY)
        }
        let settled = filterAndFirstRow(updating: false)
        p.mark(.tasks, false, final: false)   // dch's partial answer: Updating… over the shown list (#2183)
        XCTAssertTrue(p.updating(.tasks), "control: updating")
        let updating = filterAndFirstRow(updating: true)
        p.mark(.tasks, false)
        XCTAssertFalse(p.updating(.tasks))
        let again = filterAndFirstRow(updating: false)
        XCTAssertTrue(settled != nil && updating != nil && again != nil, "measured: \(String(describing: settled))")
        if let s = settled, let u = updating, let a = again {
            XCTAssertEqual(s.0, u.0, accuracy: 0.5, "the filter stays while Updating…")
            XCTAssertEqual(s.1, u.1, "the same first row")
            XCTAssertEqual(s.2, u.2, accuracy: 0.5, "the first row stays while Updating…")
            XCTAssertEqual(s.0, a.0, accuracy: 0.5)
            XCTAssertEqual(s.2, a.2, accuracy: 0.5)
        }
        XCTAssertFalse(win.isVisible, "never shown")
    }
}
