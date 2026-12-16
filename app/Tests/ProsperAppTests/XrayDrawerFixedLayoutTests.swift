import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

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

    /// The strip (and the footer's corpus item at the foot of the drawer) has one height before the open's reads and after them, at each scale,
    /// at a drawer wide enough for the counts and at a narrow one. Red with the strip hidden until loaded
    /// (mutant 2396-strip-until-loaded) and with the corpus item drawn only once known.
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
                    // "i do not want big gaps either": the slot is " 99+" (a space and three glyphs), not " ≥9999"
                    let slot = fitting(Text(verbatim: " 99+").font(Neon.font(10.5, weight: .medium)).monospacedDigit()).width
                    XCTAssertEqual(blank - name, slot, accuracy: 1.5, "\(t): the slot is as wide as \" 99+\" and no wider")
                }
            }
            XCTAssertFalse(XrayPillText.slotted(.search))
            let search = fitting(XrayTabStrip(items: [.init(tab: .search, title: "Search", spoken: "")], tab: .tasks, counts: true, select: { _ in })).width
            let names = fitting(XrayTabStrip(items: [.init(tab: .search, title: "Search", spoken: "")], tab: .tasks, counts: false, select: { _ in })).width
            XCTAssertEqual(search, names, accuracy: 0.5, "Search: no slot")
            // #2396 amend (operator 2026-12-04, "keep them over 99"): the slot is "99+"; three digits or more show as it
            XCTAssertEqual(XrayPillText.template, "99+")
            XCTAssertEqual(XrayPillText.count("Tasks 3", name: "Tasks"), "3")
            XCTAssertEqual(XrayPillText.count("Tasks 83", name: "Tasks"), "83")
            XCTAssertEqual(XrayPillText.count("Tasks 99", name: "Tasks"), "99")
            XCTAssertEqual(XrayPillText.count("Tasks 100", name: "Tasks"), "99+")
            XCTAssertEqual(XrayPillText.count("Tasks 1237", name: "Tasks"), "99+")
            XCTAssertEqual(XrayPillText.count("Refs \u{2265}12", name: "Refs"), "\u{2265}12", "a short dch-capped count as is")
            XCTAssertEqual(XrayPillText.count("Refs \u{2265}1999", name: "Refs"), "99+", "a long dch-capped count capped too")
            XCTAssertEqual(XrayPillText.count("Memory 123456", name: "Memory"), "99+", "never past the slot")
            XCTAssertEqual(XrayPillText.count("Schedules 2 \u{21BB}", name: "Schedules"), "2 \u{21BB}", "#2014: the /loop marker kept")
            XCTAssertEqual(XrayPillText.count("Schedules 500 \u{21BB}", name: "Schedules"), "99+ \u{21BB}")
            XCTAssertTrue(XrayPillText.count("Tasks", name: "Tasks") == nil, "the name alone: blank")
            XCTAssertTrue(XrayPillText.count("Tasks ", name: "Tasks") == nil)
        }
    }

    /// The count sits in the middle of its "99+" slot (operator: "i do not want big gaps either"): the ink of "3" is
    /// centred where the ink of "99+" is, never at the slot's leading edge. Rendered offscreen (ImageRenderer), no name
    /// so the count's ink is the only ink. Red with the count leading-aligned (mutant 2396b-count-leading).
    func testTheCountIsCentredInItsSlot() {
        func inkCentre(_ count: String) -> CGFloat? {
            let r = ImageRenderer(content: XrayPillText(name: "", count: count, slot: true)
                .font(.system(size: 24, weight: .medium)).foregroundStyle(Color.black))
            r.scale = 1
            guard let cg = r.cgImage else { return nil }
            let w = cg.width, h = cg.height
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let drawn: Bool = px.withUnsafeMutableBytes { buf in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard drawn else { return nil }
            let cols = (0..<w).filter { x in (0..<h).contains { y in px[(y * w + x) * 4 + 3] > 40 } }
            guard let lo = cols.first, let hi = cols.last else { return nil }
            return CGFloat(lo + hi) / 2
        }
        let one = inkCentre("3"), two = inkCentre("42"), full = inkCentre("99+")
        XCTAssertTrue(one != nil && two != nil && full != nil, "rendered: \(String(describing: one)) \(String(describing: full))")
        if let one, let two, let full {
            XCTAssertEqual(one, full, accuracy: 2, "\"3\" centred in the slot")
            XCTAssertEqual(two, full, accuracy: 2, "\"42\" centred in the slot")
        }
    }

    /// #2397: each bottom pill (PRs, Questions, Schedules, Agents, Shells) is as wide with no count, 0, 7, 42, 99, 100 and
    /// 5000, so the capsule's width and every pill's x stay as counts arrive; 100 and 5000 show "99+",
    /// VoiceOver keeps the number (XrayBottomTitles.spoken). Red with a bottom pill drawn without its slot (mutant
    /// 2396b-bottom-no-slot) and with the slot back to "≥9999" through the fit check below (2396b-template-wide).
    func testEachBottomPillAndTheCapsuleKeepTheirWidth() {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1.0
        let v = XrayBottomView(panel: nil, total: 400)
        let counts: [Int?] = [nil, 0, 7, 42, 99, 100, 5000]
        func title(_ t: XrayBottomTab, _ n: Int?) -> String {
            let base = XrayBottomTitles.title(t, count: n)
            return t == .schedules && n != nil ? base + XrayPillText.loop : base
        }
        for t in XrayBottomTab.allCases {
            let widths = counts.map { n in fitting(v.button(t, title: XrayBottomTitles.title(t, count: n), spoken: "")).width }
            XCTAssertGreaterThan(widths.first ?? 0, 0, "\(t) measured")
            let name = fitting(Text(verbatim: t.rawValue).font(Neon.font(10.5, weight: .medium)).padding(.horizontal, sz(8))).width
            XCTAssertGreaterThan(widths.first ?? 0, name + 10, "\(t): the slot is reserved")
            XCTAssertEqual(Set(widths.map { ($0 * 2).rounded() }).count, 1, "\(t): one width for every count: \(widths)")
            if t == .schedules {   // #2014: the /loop marker coming or going moves nothing either
                let looped = counts.map { n in fitting(v.button(t, title: title(t, n), spoken: "")).width }
                XCTAssertEqual(Set((widths + looped).map { ($0 * 2).rounded() }).count, 1, "Schedules with the loop marker: \(looped)")
            }
        }
        let capsules = counts.map { n in fitting(v.capsule { t in v.button(t, title: title(t, n), spoken: "") }).width }
        let real = fitting(v.tabs).width   // the pane's own capsule (no panel, no store: names, blank slots)
        XCTAssertGreaterThan(real, 0)
        XCTAssertEqual(Set((capsules + [real]).map { ($0 * 2).rounded() }).count, 1, "the capsule keeps its width: \(capsules) \(real)")
        for t in [XrayBottomTab.prs, .agents, .shells] {
            XCTAssertEqual(XrayPillText.count(XrayBottomTitles.title(t, count: 100), name: t.rawValue), "99+")
            XCTAssertEqual(XrayPillText.count(XrayBottomTitles.title(t, count: 5000), name: t.rawValue), "99+")
            XCTAssertEqual(XrayPillText.count(XrayBottomTitles.title(t, count: 42), name: t.rawValue), "42")
        }
        XCTAssertEqual(XrayBottomTitles.spoken(.prs, count: 100), "Pull requests, 100 open", "VoiceOver keeps the number")
        XCTAssertEqual(XrayBottomTitles.spoken(.agents, count: 5000), "Agents, 5000 running")
        XCTAssertEqual(XrayPillText.count("Questions 5000", name: "Questions"), "99+")
    }

    /// #2397: the bottom strip (the capsule with every slot, the gaps either side of the Spacer, the fold chevron and the
    /// 10 pt padding each side) fits the default drawer width at 0.7, 0.85 and 1.0 (XrayDrawerWidthTests' measure for the
    /// top's header). Red with the slot back to "≥9999" (mutant 2396b-template-wide).
    func testTheBottomCapsuleFitsTheDefaultWidth() {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for scale: CGFloat in [0.7, 0.85, 1.0] {
            ThemeRuntime.scale = scale
            let v = XrayBottomView(panel: nil, total: 400)
            let capsule = fitting(v.tabs).width
            let fold = fitting(XrayFoldButton(top: false)).width
            let strip = capsule + 2 * sz(6) + fold + 2 * sz(10)
            let drawn = XrayDrawerWidth.width(stored: XrayDrawerWidth.standard, offered: 10_000)
            print("XRAYBOTTOMWIDTH scale \(scale) capsule \(capsule) fold \(fold) strip \(strip) drawn \(drawn)")
            XCTAssertGreaterThan(capsule, 0, "measured at \(scale)")
            XCTAssertLessThanOrEqual(strip, drawn, "the bottom strip fits at \(scale)")
        }
    }

    /// #2460: the bottom strip's ladder: the plain capsule (no count slot) is narrower than the counted one, its width is
    /// the same with no count and with 99+, and its pill keeps the count in the VoiceOver label (spoken). Red with the
    /// plain capsule still drawn with its slots (mutant 2460-plain-keeps-slot).
    func testTheBottomPlainCapsuleIsNarrowerAndKeepsTheCountSpoken() {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for scale: CGFloat in [0.7, 1.0] {
            ThemeRuntime.scale = scale
            let v = XrayBottomView(panel: nil, total: 400)
            func plain(_ n: Int?) -> CGFloat {
                fitting(v.capsule { t in v.button(t, title: XrayBottomTitles.title(t, count: n), spoken: "", counts: false) }).width
            }
            let counted = fitting(v.tabs).width, bare = fitting(v.tabStrip(counts: false)).width
            XCTAssertGreaterThan(bare, 0)
            XCTAssertLessThan(bare, counted - 10, "the plain capsule is narrower at \(scale)")
            XCTAssertEqual(Set([nil, 0, 99, 5000].map { (plain($0) * 2).rounded() }).count, 1, "one plain width for every count at \(scale)")
        }
        XCTAssertEqual(XrayBottomTitles.spoken(.prs, count: 3), "Pull requests, 3 open", "the count is in the label the plain pill speaks")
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
        for scale: CGFloat in [0.7, 0.85, 1.0] {
            ThemeRuntime.scale = scale
            let states: [(Bool, [String])] = [(false, []), (false, ["partial"]), (false, ["host unreachable", "partial", "3 not shown"]),
                                              (true, []), (true, ["partial"])]
            let heights = states.map { fitting(XrayFooterLine(updating: $0.0, lines: $0.1).frame(width: 300)).height }
            XCTAssertGreaterThan(heights.first ?? 0, 0, "measured at \(scale)")
            XCTAssertEqual(Set(heights.map { ($0 * 2).rounded() }).count, 1, "one height at \(scale): \(heights)")
            let line = fitting(XrayLoadingLine(text: XrayPanelModel.updatingText)).height + sz(1)  // #2461: one point taller
            XCTAssertEqual(heights.first ?? 0, line, accuracy: 0.5, "the footer is as high as the Updating… line itself at \(scale)")
        }
        // #2403: one item per note, in order, on the left
        XCTAssertEqual(XrayFooterLine(updating: false, lines: ["a", "b"]).items,
                       [XrayFooterItem(side: .left, symbol: XrayFooterItem.warn, text: "a"), XrayFooterItem(side: .left, symbol: XrayFooterItem.warn, text: "b")])
    }

    /// #2406: Search's cap notice and Refs' "not indexed" are neutral info items (XrayFooterItem.notice); the early stop
    /// stays a warning. Red with either cap notice back in the warning lines (mutants 2406-search-cap-warns, 2406-refs-cap-warns).
    func testSearchAndRefsCapNoticesAreNeutralAndTheEarlyStopStaysAWarning() {
        let hits = XraySearch(hits: [], more: true, partial: true, why: "time")
        let search = XrayFooterLine(updating: false, lines: hits.footer, info: XrayFooterItem.notices(hits.capNote))
        XCTAssertEqual(search.items.map(\.text), ["the 50 newest are shown", "the search stopped early: too long"])
        XCTAssertEqual(search.items.map(\.symbol), [XrayFooterItem.notice, XrayFooterItem.warn])
        let refs = XrayFooterLine(updating: false, lines: [], info: XrayFooterItem.notices(["5 more refs not indexed"]))
        XCTAssertEqual(refs.items.map(\.symbol), [XrayFooterItem.notice])
    }

    /// #2405 (QA r1): a neutral note (a filter count, "N not shown") has its own glyph, never the warning triangle;
    /// staleness, a failure, "host unreachable" and "partial" keep it. Red with every note given the triangle (mutant
    /// 2405-triangle-for-all) and with a warning given the neutral glyph.
    func testNeutralNotesHaveTheirOwnGlyphAndWarningsKeepTheTriangle() {
        let filters = XrayFooterItem.filters(["1 of 4"]), dropped = XrayFooterItem.notices(["2 not shown"])
        let line = XrayFooterLine(updating: false, lines: ["Updated 5m ago", "host unreachable"], info: filters + dropped)
        XCTAssertEqual(line.items.map(\.text), ["1 of 4", "2 not shown", "Updated 5m ago", "host unreachable"], "the neutral notes first")
        XCTAssertEqual(line.items.map(\.symbol), [XrayFooterItem.filter, XrayFooterItem.notice, XrayFooterItem.warn, XrayFooterItem.warn])
        XCTAssertTrue(XrayFooterItem.warn != XrayFooterItem.filter && XrayFooterItem.warn != XrayFooterItem.notice)
        XCTAssertTrue(line.items.allSatisfy { $0.side == .left })
    }

    /// QA v1216 F1: a settled footer's height holder is never a hidden XrayLoadingLine (a hidden view keeps its
    /// indeterminate ProgressView mounted). Offscreen a hidden spinner shows in neither the AX tree nor the NSView tree,
    /// so the body's runtime type is the pin: XrayLoadingLine only once, in the overlay that draws Updating….
    /// Red with the placeholder back to a hidden XrayLoadingLine (mutant 2396f-placeholder-spinner).
    func testTheHeightHolderIsNoLoadingLine() {
        for updating in [false, true] {
            let t = String(reflecting: type(of: XrayFooterLine(updating: updating, lines: ["partial"]).body))
            XCTAssertEqual(t.components(separatedBy: "XrayLoadingLine").count - 1, 1, "only the overlay's Updating… line: \(t)")
        }
    }

    /// QA v1216 F1: the spinner exists only while updating. A non-updating footer (blank or with text) mounts no
    /// ProgressView (no AX busy indicator, no NSProgressIndicator under the hosting view); an updating one mounts one.
    /// Red with the placeholder back to a hidden XrayLoadingLine (mutant 2396f-placeholder-spinner).
    func testOnlyAnUpdatingFooterMountsASpinner() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        func spinners(updating: Bool, lines: [String]) -> (ax: Int, ns: Int, said: Bool) {
            let (win, host) = AXTreeSupport.hosted(XrayFooterLine(updating: updating, lines: lines), CGSize(width: 300, height: 40))
            defer { win.contentView = nil; win.close() }
            let want = updating ? XrayPanelModel.updatingText : lines.first
            let tree = AXTreeSupport.poll(host) { nodes in want == nil || nodes.contains { $0.names.contains(want ?? "") } }
            func ns(_ v: NSView) -> Int { (v is NSProgressIndicator ? 1 : 0) + v.subviews.map(ns).reduce(0, +) }
            return (tree.filter { $0.role == "AXBusyIndicator" || $0.role == "AXProgressIndicator" }.count, ns(host),
                    want == nil || tree.contains { $0.names.contains(want ?? "") })
        }
        for lines in [[], ["partial"]] as [[String]] {
            let r = spinners(updating: false, lines: lines)
            XCTAssertTrue(r.said, "control: the footer drew \(lines)")
            XCTAssertEqual(r.ax, 0, "no busy indicator in a settled footer \(lines)")
            XCTAssertEqual(r.ns, 0, "no NSProgressIndicator in a settled footer \(lines)")
        }
        let u = spinners(updating: true, lines: [])
        XCTAssertTrue(u.said, "control: Updating… drawn")
        XCTAssertTrue(u.ax + u.ns > 0, "the spinner is there while updating: \(u)")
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
        XCTAssertTrue(AXTreeSupport.poll(host) { $0.contains { $0.names.contains(XrayPanelModel.updatingText) } }
            .contains { $0.names.contains(XrayPanelModel.updatingText) && $0.frame.height > 0 }, "Updating… actually shows in the footer")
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

    // MARK: #2403 (operator 2026-12-05): no reserved row under the strip or above a list; the statuses in one footer

    /// The top header is the tab strip alone: no row under it, with dch's label known or not, loaded or not, so the
    /// strip is followed by the content as in the bottom pane (whose strip has no row under it either). Red with the
    /// corpus row back under the strip (mutant 2403-corpus-row-back).
    func testNoRowUnderTheTopStrip() {
        withRefsAndScale {
            let before = unloaded(), after = loaded()
            defer { before.stop(); after.stop() }
            after.corpus = XrayChapters.Corpus(sessionID: nil, corpus: "codex", mentionsOnly: true)
            XCTAssertEqual(after.corpusLine, "Codex \u{00B7} mentions only", "control: a label is known")
            for scale: CGFloat in [0.7, 1.0] {
                ThemeRuntime.scale = scale
                for p in [before, after] {
                    let strip = fitting(XrayTabStrip(panel: p, counts: false)).height
                    let header = fitting(XrayPanelView(panel: p).header.frame(width: 900)).height
                    XCTAssertGreaterThan(strip, 0, "measured at \(scale)")
                    XCTAssertLessThanOrEqual(header, max(strip, fitting(XrayFoldButton(top: true)).height) + 2 * sz(6) + 1.5,
                                             "the strip and its padding only at \(scale): \(header) \(strip)")
                }
            }
        }
    }

    /// dch's corpus label is drawn in the tab's footer, under the list (AX y up: below the filter and the rows), never
    /// above it; #2403 r2: a note in the footer no longer hides it (both items, the note left); the footer's item model
    /// says so. Memory: a tab with no footer note in this fixture. Red with the label not given to the footer (mutant
    /// 2403-resting-dropped).
    func testTheCorpusLabelIsInTheFooter() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = loaded()
        defer { p.stop() }
        p.tab = .memory
        p.corpus = XrayChapters.Corpus(sessionID: nil, corpus: "codex", mentionsOnly: true)
        let label = "Codex \u{00B7} mentions only", item = XrayFooterItem.resting(label, XrayFooterItem.corpus)
        XCTAssertEqual(item, [XrayFooterItem(side: .right, symbol: XrayFooterItem.corpus, text: label)])
        XCTAssertEqual(XrayFooterLine(updating: false, lines: [], resting: item).items.map(\.text), [label])
        // #2403 r2: a note no longer hides the label: both shown, the note left, the label right
        XCTAssertEqual(XrayFooterLine(updating: false, lines: ["partial"], resting: item).items.map(\.text), ["partial", label])
        XCTAssertEqual(XrayFooterLine(updating: false, lines: ["partial"], resting: item).items.map(\.side), [.left, .right])
        XCTAssertTrue(XrayFooterLine(updating: false, lines: [], resting: XrayFooterItem.resting(nil, XrayFooterItem.corpus)).items.isEmpty,
                      "nothing to say: blank (operator: a kept gap)")
        let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p), CGSize(width: 480, height: 600))
        defer { win.contentView = nil; win.close() }
        let tree = AXTreeSupport.poll(host) { n in n.contains { $0.names.contains(label) && $0.frame.height > 0 }
            && n.contains { $0.label == "Filter memory" && $0.frame.height > 0 } }
        let said = tree.first { $0.names.contains(label) && $0.frame.height > 0 }
        let filter = tree.first { $0.label == "Filter memory" && $0.frame.height > 0 }
        XCTAssertTrue(said != nil && filter != nil, "measured: \(tree.map(\.names))")
        if let s = said, let f = filter { XCTAssertLessThan(s.frame.maxY, f.frame.minY, "the label is under the list, not above it") }
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2407 (QA r1242): the view wiring of footerBar's `info:` at every call site. Each tab, in the state that makes its
    /// neutral notice (Search's cap, Refs' "not indexed", Tasks' filter count and "N not shown", Memory's filter count),
    /// hosted never shown: the notice is drawn (a height) and lies in the footer, under the tab's filter field (AX y up).
    /// Red with `info:` dropped at the Search, Refs, Tasks (the filter count, the "not shown") or Memory call site
    /// (mutants 2407-search-info-dropped, 2407-refs-info-dropped, 2407-tasks-filter-dropped, 2407-tasks-dropped-dropped,
    /// 2407-memory-info-dropped).
    func testEachTabsNeutralNoticeIsDrawnInItsFooter() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn(), gate = XrayPanels.refsTab
        defer { restoreAX(); XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }   // the Refs tab is off under XCTest by default
        let refs = try XCTUnwrap(XrayRefs.parse(XrayRefsParseTests.object(refs: XrayRefsTabTests.three, dropped: 5)))
        let cases: [(tab: XrayTab, field: String, notices: [String], set: @MainActor (XrayPanelModel) -> Void)] = [
            (.search, "Search", ["the 50 newest are shown"],
             { $0.search = XraySearch(hits: [], more: true, partial: false, why: nil) }),
            (.refs, "Filter refs", ["5 more refs not indexed"], { $0.refs = refs }),
            (.tasks, "Filter tasks", ["2 not shown", "1 of 4"], { $0.filter = "login" }),
            (.memory, "Filter memory", ["1 of 1"], { $0.filter = "Prefers" }),
        ]
        for c in cases {
            let p = loaded()
            defer { p.stop() }
            p.tab = c.tab
            c.set(p)
            let field = c.tab == .search ? p.searchFieldLabel : c.field
            XCTAssertEqual(c.tab == .search ? p.searchInfo : c.tab == .refs ? p.refsInfo
                           : c.tab == .tasks ? p.droppedNote + p.taskFilterNote(p.taskLines)
                           : p.memoryFilterNote(p.memoryLines), c.notices, "control: the model says \(c.tab)")
            let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p), CGSize(width: 480, height: 600))
            defer { win.contentView = nil; win.close() }
            XCTAssertFalse(win.isVisible, "never shown")
            let tree = AXTreeSupport.poll(host) { n in
                n.contains { $0.label == field && $0.frame.height > 0 } && c.notices.allSatisfy { t in n.contains { $0.names.contains(t) && $0.frame.height > 0 } }
            }
            let filter = tree.first { $0.label == field && $0.frame.height > 0 }
            XCTAssertTrue(filter != nil, "\(c.tab): the field is drawn: \(tree.map(\.names))")
            for t in c.notices {
                let said = tree.first { $0.names.contains(t) && $0.frame.height > 0 }
                XCTAssertTrue(said != nil, "\(c.tab): \"\(t)\" is drawn: \(tree.map(\.names))")
                if let s = said, let f = filter { XCTAssertLessThan(s.frame.maxY, f.frame.minY, "\(c.tab): \"\(t)\" is in the footer, under the field") }
            }
        }
    }

    /// The footer is one height in both drawers, the top drawer's pre-#2403 one (the placeholder line's, about 14 pt at
    /// 1.0; operator 2026-12-05 "cant you keep the 14pt height?"): the top's (every state, a resting label, everything
    /// at once) and the bottom lists' (the plain one and the PRs one with nothing, its Refresh, the System Access note,
    /// a status, a failure), at each scale. Red with the footer framed a bottom row high (mutant 2403-footer-tall), with
    /// the Refresh slot back to 16 (2403-button-grows) and with the bottom footer drawn at its own height
    /// (2403-bottom-own-height).
    func testTheFooterIsOneHeightInBothDrawers() {
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale, model = XrayPRRefresh.shared, (avail, needs) = (model.available, model.needsAccess)
        defer { ThemeRuntime.scale = saved; (model.available, model.needsAccess) = (avail, needs) }
        let s = XrayBottomPaneTests.session()
        let label = XrayFooterItem.resting("Codex \u{00B7} mentions only", XrayFooterItem.corpus)
        for scale: CGFloat in [0.7, 1.0] {
            ThemeRuntime.scale = scale
            // #2461: the old height (the text's or the spinner box's) plus one scaled point
            let text = fitting(Text(verbatim: XrayPanelModel.updatingText).font(Neon.font(XrayText.small, weight: .medium)).lineLimit(1)).height
            let want = max(XrayFooterLine<EmptyView>.spinnerSide, text) + sz(1)
            XCTAssertEqual(fitting(XrayFooterLine<EmptyView>.placeholder).height, want, accuracy: 0.5, "the placeholder is the old height + 1 pt at \(scale)")
            let states: [(Bool, [String], [XrayFooterItem])] = [(false, [], []), (true, [], []), (false, [], label),
                                                                (false, ["host unreachable"], []), (true, ["partial", "3 not shown"], label)]
            var h: [CGFloat] = states.map { fitting(XrayFooterLine(updating: $0.0, lines: $0.1, resting: $0.2).frame(width: 300)).height }
            var drawn: [(Bool, Bool)] = []
            for (shown, blocked) in [(false, false), (true, false), (false, true)] {
                (model.available, model.needsAccess) = ({ shown }, { blocked })
                let prs = XrayBottomPRs(s, now: XrayPRStatusRowTests.now)
                drawn.append((model.shows(prs.refresh), model.blocked(prs.refresh)))
                for status in [prs.status, "Status from 4m ago"] {
                    h.append(fitting(XrayPRStatusRow(status: status, refresh: prs.refresh, note: "3 merged pull requests").frame(width: 300)).height)
                }
            }
            XCTAssertTrue(drawn.map(\.0) == [false, true, false] && drawn.map(\.1) == [false, false, true], "control: none, button, note: \(drawn)")
            // the bottom list's footer, under its hairline: the list's whole height less its rows' and the line's
            for footer in [nil, "1 finished"] as [String?] {
                let l = fitting(XrayBottomList(symbol: "cpu", lines: [], empty: "", unknown: "", footer: footer).frame(width: 300)).height
                let e = fitting(XrayBottomEmpty(text: "").frame(width: 300)).height
                h.append(l - e - 1)
            }
            XCTAssertGreaterThan(want, 0, "measured at \(scale)")
            XCTAssertTrue(h.allSatisfy { abs($0 - want) <= 0.5 }, "one footer height, the placeholder's \(want), at \(scale): \(h)")
        }
    }

    /// #2403 r2 (operator 2026-12-05: "merge statuses on single line", "inspire from how vscode do their status bar"):
    /// Updating…, a note and dch's label are all shown at once on the one footer line, as items: Updating… then the
    /// note on the left, the label on the right (AX x). The text model says the same. Red with Updating… drawn alone
    /// (mutant 2403-updating-hides) and with the label not given to the footer (2403-resting-dropped).
    func testUpdatingANoteAndTheLabelShowTogether() {
        let label = "Codex \u{00B7} mentions only"
        let all = XrayFooterLine(updating: true, lines: ["partial"], resting: XrayFooterItem.resting(label, XrayFooterItem.corpus)).items
        XCTAssertEqual(all.map(\.text), [XrayPanelModel.updatingText, "partial", label])
        XCTAssertEqual(all.map(\.side), [.left, .left, .right])
        XCTAssertEqual(all.first?.symbol, XrayFooterItem.spin)

        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = loaded()
        defer { p.stop() }
        p.corpus = XrayChapters.Corpus(sessionID: nil, corpus: "codex", mentionsOnly: true)
        p.mark(.tasks, false, final: false)   // dch's partial answer: Updating… (#2183)
        XCTAssertTrue(p.updating(.tasks), "control: updating")
        let note = "tasks_command was slow"   // the fixture's Tasks footer note
        let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p), CGSize(width: 600, height: 600))
        defer { win.contentView = nil; win.close() }
        func node(_ tree: [AXTreeNode], _ t: String) -> AXTreeNode? {
            tree.first { $0.names.contains { $0.contains(t) } && $0.frame.height > 0 }
        }
        let tree = AXTreeSupport.poll(host) { n in [XrayPanelModel.updatingText, note, label].allSatisfy { node(n, $0) != nil } }
        let u = node(tree, XrayPanelModel.updatingText), n = node(tree, note), l = node(tree, label)
        XCTAssertTrue(u != nil && n != nil && l != nil, "all three at once: \(tree.map(\.names))")
        if let u, let n, let l {
            XCTAssertLessThan(u.frame.minX, n.frame.minX, "Updating… first")
            XCTAssertLessThan(n.frame.maxX, l.frame.minX, "the note left of the label")
            XCTAssertEqual(u.frame.midY, l.frame.midY, accuracy: 2, "one line")
        }
        XCTAssertFalse(win.isVisible, "never shown")
    }

    // MARK: #2396 amend: the audit's changed lines (the first row's y equal across the states)

    /// The topmost node (AX frames: y up) whose names hold `text`, polled until `done` holds on the tree.
    func top(_ host: NSView, _ text: String, until done: @escaping ([AXTreeNode]) -> Bool = { _ in true }) -> CGFloat? {
        let tree = AXTreeSupport.poll(host) { nodes in nodes.contains { $0.names.contains { $0.contains(text) } && $0.frame.height > 0 } && done(nodes) }
        return tree.filter { $0.names.contains { $0.contains(text) } && $0.frame.height > 0 }.map(\.frame.maxY).max()
    }

    /// Search: a note that comes over the shown hits (a failed or too large answer keeps them, a bad query leaves them:
    /// takeSearch, runSearch) sits in the fixed footer, so the first hit stays; the footer says it. Red with the note
    /// back above the hits (mutant 2396b-search-note-above).
    func testASearchNoteMovesNoHit() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .search)
        p.now = { XrayPanelTasksTests.now }
        p.fromDch = { true }
        p.searchable = true
        p.apply(tasks: (0, XrayPanelTasksTests.tasksOut), memory: (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)),
                chapters: (0, XrayRefsParseTests.object(refs: XrayRefsTabTests.three)))
        defer { p.stop() }
        p.search = XraySearch.parse(XraySearchTabTests.hits(3).out)
        XCTAssertTrue(p.loaded && p.tab == .search && p.search != nil, "control: hits shown")
        let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p), CGSize(width: 480, height: 600))
        defer { win.contentView = nil; win.close() }
        let hit = "fix the login test 0", note = "The search failed"
        let before = top(host, hit)
        p.searchNote = note
        let with = top(host, hit) { nodes in nodes.contains { $0.names.contains(note) } }
        p.searchNote = nil
        let after = top(host, hit) { nodes in !nodes.contains { $0.names.contains(note) } }
        XCTAssertTrue(before != nil && with != nil && after != nil, "measured: \(String(describing: before)) \(String(describing: with))")
        if let b = before, let w = with, let a = after {
            XCTAssertEqual(b, w, accuracy: 0.5, "the first hit stays while the note shows")
            XCTAssertEqual(b, a, accuracy: 0.5)
        }
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// Agents: Main (#2053/#2222) comes and goes with dch's `viewing`; on a Claude session its row is kept blank while it
    /// is not offered, so the first subagent row stays. Red with no kept row (mutant 2396b-main-no-slot).
    func testMainComingMovesNoAgentRow() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let rows = [XrayBottomLine(id: "1", title: "worker-one", detail: "Fix the parser"), XrayBottomLine(id: "2", title: "worker-two")]
        let main = XrayBottomLine(id: "main", title: "Main", detail: "the session's own view")
        func firstRow(lead: XrayBottomLine?) -> CGFloat? {
            let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "cpu", lines: rows, empty: "", unknown: "", lead: lead, leadSlot: true),
                                                   CGSize(width: 480, height: 300))
            defer { win.contentView = nil; win.close() }
            XCTAssertFalse(win.isVisible, "never shown")
            return top(host, "worker-one")
        }
        let without = firstRow(lead: nil), with = firstRow(lead: main)
        XCTAssertTrue(without != nil && with != nil, "measured: \(String(describing: without)) \(String(describing: with))")
        if let a = without, let b = with { XCTAssertEqual(a, b, accuracy: 0.5, "the first subagent row stays as Main comes") }
        XCTAssertTrue(XrayBottomAgents(XrayAgentSwitchTests.session(), now: 10_000).mainSlot, "a Claude session keeps Main's row")
        XCTAssertFalse(XrayBottomAgents(XrayAgentSwitchTests.session(agent: "codex"), now: 10_000).mainSlot, "no switching: no row kept")
        XCTAssertFalse(XrayBottomAgents(nil, now: 10_000).mainSlot)
    }
}
