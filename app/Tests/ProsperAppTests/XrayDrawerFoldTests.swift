import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2332: either half of the X-ray drawer folds to its tab strip by the chevron at the strip's end; at most one is folded;
/// both folds are remembered per Mac (the XCTest scratch defaults); a top tab's click unfolds the top; a folded top reads
/// nothing (its polls stop) and reads once when unfolded. Model seams only (no event is built or posted); views are
/// measured in hosting views that are never put in a shown window. No dch runs (a fake runner).
@MainActor
final class XrayDrawerFoldTests: XCTestCase {
    static let keys = ["xrayBottomFraction", "xrayBottomTab", "xrayTopCollapsed"]

    func withClearedKeys(_ body: () throws -> Void) rethrows {
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        let saved = Self.keys.map { Preferences.defaults.object(forKey: $0) }
        let scale = ThemeRuntime.scale
        defer {
            for (k, v) in zip(Self.keys, saved) { Preferences.defaults.set(v, forKey: k) }
            ThemeRuntime.scale = scale
        }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
        ThemeRuntime.scale = 1.0
        try body()
    }

    /// Each chevron folds its half and unfolds it; folding one unfolds the other; the drawn heights follow; both stored.
    func testEachHalfFoldsAndAtMostOneIsFolded() {
        withClearedKeys {
            let b = XrayBottomPane()
            XCTAssertFalse(b.topCollapsed)
            XCTAssertEqual(b.drawn(b.fraction, in: 1000), 500, accuracy: 0.001, "control: 50/50")
            b.fold(top: true, true)
            XCTAssertTrue(b.topCollapsed)
            XCTAssertFalse(b.collapsed)
            XCTAssertEqual(b.drawn(b.fraction, in: 1000), 1000 - 36, accuracy: 0.001, "the top's strip alone above")
            XCTAssertEqual(Preferences.defaults.object(forKey: "xrayTopCollapsed") as? Bool, true, "stored at once")
            b.fold(top: false, true)
            XCTAssertTrue(b.collapsed, "the bottom folds")
            XCTAssertFalse(b.topCollapsed, "and the top unfolds: at most one")
            XCTAssertTrue(Preferences.defaults.object(forKey: "xrayTopCollapsed") == nil)
            XCTAssertEqual(Preferences.xrayBottomFraction ?? -1, 0, accuracy: 0.0001)
            XCTAssertEqual(b.drawn(b.fraction, in: 1000), 32, accuracy: 0.001, "the bottom's strip")
            b.fold(top: true, true)
            XCTAssertTrue(b.topCollapsed)
            XCTAssertFalse(b.collapsed, "folding the top unfolds the bottom")
            XCTAssertEqual(b.fraction, 0.5, accuracy: 0.0001)
            XCTAssertTrue(Preferences.defaults.object(forKey: "xrayBottomFraction") == nil)
            b.fold(top: true, false)
            XCTAssertFalse(b.topCollapsed)
            XCTAssertTrue(Preferences.defaults.object(forKey: "xrayTopCollapsed") == nil, "unfolded: the key goes")
            b.fold(top: false, true)
            b.fold(top: false, false)
            XCTAssertFalse(b.collapsed, "the bottom's chevron unfolds it")
            XCTAssertEqual(b.fraction, 0.5, accuracy: 0.0001)
            XCTAssertEqual(XrayFoldButton.label(top: true, folded: false), "Collapse Context")
            XCTAssertEqual(XrayFoldButton.label(top: true, folded: true), "Expand Context")
            XCTAssertEqual(XrayFoldButton.label(top: false, folded: false), "Collapse Activity")
            XCTAssertEqual(XrayFoldButton.label(top: false, folded: true), "Expand Activity")
        }
    }

    /// A new drawer reads the stored fold back; a stored pair of folds reads as the bottom's alone; a non-Bool as unfolded.
    func testFoldsAreRestored() {
        withClearedKeys {
            XrayBottomPane().fold(top: true, true)
            XCTAssertTrue(XrayBottomPane().topCollapsed, "read back by a new drawer")
            Preferences.defaults.set(0.0, forKey: "xrayBottomFraction")
            let both = XrayBottomPane()
            XCTAssertTrue(both.collapsed)
            XCTAssertFalse(both.topCollapsed, "never both folded")
            Preferences.defaults.removeObject(forKey: "xrayBottomFraction")
            Preferences.defaults.set("yes", forKey: "xrayTopCollapsed")
            XCTAssertFalse(XrayBottomPane().topCollapsed, "not a Bool: unfolded")
        }
    }

    /// The double-click's reset unfolds the top; a divider drag from under a folded top unfolds it, and its fold to the
    /// strip keeps working.
    func testResetAndDragUnfoldTheTop() {
        withClearedKeys {
            let b = XrayBottomPane()
            b.fold(top: true, true)
            b.reset()
            XCTAssertFalse(b.topCollapsed, "reset unfolds")
            XCTAssertTrue(Preferences.defaults.object(forKey: "xrayTopCollapsed") == nil)
            b.fold(top: true, true)
            b.dragged(by: 100, in: 1000)   // from 964 drawn (the folded top's strip above), 100 down
            XCTAssertFalse(b.topCollapsed, "a drag unfolds the top")
            b.ended()
            XCTAssertEqual(b.drawn(b.fraction, in: 1000), 864, accuracy: 0.001, "from the drawn height, under the top's floor (880)")
            XCTAssertTrue(Preferences.defaults.object(forKey: "xrayTopCollapsed") == nil, "stored at the drag's end")
            b.fold(top: true, true)
            b.dragged(by: 940, in: 1000)   // down to the strip
            b.ended()
            XCTAssertTrue(b.collapsed, "the drag fold works from a folded top")
            XCTAssertFalse(b.topCollapsed)
        }
    }

    /// A top tab chosen while the top is folded unfolds it on that tab (the model's select, through its seam).
    func testTopTabClickUnfoldsTheTop() {
        withClearedKeys {
            let b = XrayBottomPane()
            let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
            p.unfoldTop = { b.showTop() }
            b.fold(top: true, true)
            p.select(.prompts)
            XCTAssertFalse(b.topCollapsed, "unfolded")
            XCTAssertEqual(p.tab, .prompts, "on that tab")
            b.fold(top: false, true)
            p.select(.tasks)
            XCTAssertTrue(b.collapsed, "an unfolded top's click leaves the bottom as it is")
        }
    }

    /// A folded top reads nothing (the Tasks poll stops), and the first tick after it unfolds reads once, at once.
    func testFoldedTopStopsItsPollsAndReadsOnceOnUnfold() async {
        let clock = XrayPollTests.Clock(), run = XrayPollTests.PollRun()
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.now = { clock.t }
        p.paneState = { (true, true) }
        p.mtime = { _ in XrayPollTests.base }
        var shown = true
        p.above = { shown }
        p.read(dch: "/fake/dch", run: run.run)
        await p.reading?.value
        XCTAssertEqual(run.tasksReads, 1, "the open's read")
        func tick(_ s: TimeInterval) async { clock.t = XrayPollTests.base + s; p.tick(); await p.reading?.value }
        shown = false
        for s in [5.0, 10, 15, 30, 60] { await tick(s) }
        XCTAssertEqual(run.tasksReads, 1, "folded: no poll")
        shown = true
        await tick(61)
        XCTAssertEqual(run.tasksReads, 2, "unfolded: it reads")
        shown = false
        await tick(62)
        shown = true
        await tick(63)
        XCTAssertEqual(run.tasksReads, 3, "at once on unfold, not 5 s after the last read")
        await tick(64)
        XCTAssertEqual(run.tasksReads, 3, "once: then the cadence")
    }

    /// The drawn heights: a folded half is its strip, the other takes the rest (hosting views, never in a shown window).
    func testDrawnHeightsOfAFoldedHalfAreItsStrip() {
        _ = ThemeStore.shared   // #1510: warm before the scale is pinned
        withClearedKeys {
            let b = XrayBottomPane()
            func bottomHeight() -> CGFloat { NSHostingView(rootView: XrayBottomView(bottom: b, total: 600)).fittingSize.height }
            XCTAssertEqual(bottomHeight(), 300, accuracy: 0.5, "control: 50/50")
            b.fold(top: true, true)
            XCTAssertEqual(bottomHeight(), 600 - 36, accuracy: 0.5, "the top folded: the bottom takes the rest")
            b.fold(top: false, true)
            XCTAssertEqual(bottomHeight(), 32, accuracy: 0.5, "the bottom folded: its strip")
            let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
            let top = NSHostingView(rootView: XrayPanelView(panel: p, folded: true).frame(width: 480))
            XCTAssertEqual(top.fittingSize.height, 36, accuracy: 0.5, "the folded top: its strip")
        }
    }

    /// #2472: docked at the bottom the bands sit side by side; a folded band keeps a narrow column (its strip on one line)
    /// and the other takes the rest; half each unfolded; a hidden band gives all of it. Mutants 2472-fold-top-half and
    /// 2472-fold-bottom-half (a folded band back to half) fail their line; 2472-fold-narrow-uncapped (no min with half)
    /// fails "a narrow drawer".
    func testASideBySideFoldedBandGivesItsWidthToTheOther() {
        let w: CGFloat = 1000, narrow = XrayDrawer.foldedColumn
        XCTAssertLessThan(narrow, w / 2, "control: the narrow column is under half")
        func col(_ hidden: XrayBand?, top: Bool = false, bottom: Bool = false, _ width: CGFloat = w) -> CGFloat {
            XrayDrawer.bottomColumn(width, hidden: hidden, topFolded: top, bottomFolded: bottom)
        }
        XCTAssertEqual(col(nil), 500, "unfolded: half each")
        XCTAssertEqual(col(nil, top: true), w - narrow, "the top folded: the bottom takes all but its narrow column")
        XCTAssertEqual(col(nil, bottom: true), narrow, "the bottom folded: its narrow column")
        XCTAssertEqual(col(.top), w, "the top hidden: the bottom takes it all")
        XCTAssertEqual(col(.bottom), 0, "the bottom hidden: none")
        XCTAssertEqual(col(nil, bottom: true, 200), 100, "a narrow drawer: never over half")
        XCTAssertEqual(col(nil, top: true, 200), 100, "a narrow drawer: the folded top keeps half at most")
        XCTAssertEqual(col(nil, -5), 0, "no width: none")
    }

    /// #2337 (QA v1113 INFO-2): find (Command-F, or "/" outside the fields) focuses the top's filter, which a folded top does
    /// not draw: it unfolds the top first (XrayPanelModel.filterFocused, through the model's seam). Red when the focus
    /// leaves the top folded.
    func testFindUnfoldsAFoldedTop() {
        withClearedKeys {
            let b = XrayBottomPane()
            let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
            p.unfoldTop = { b.showTop() }
            b.fold(top: true, true)
            XCTAssertEqual(p.findPane, .top, "control: find targets the top")
            XCTAssertTrue(p.key("f", command: true))
            XCTAssertTrue(p.filterFocused)
            XCTAssertFalse(b.topCollapsed, "Command-F unfolds the top: its filter is drawn")
            XCTAssertEqual(p.tab, .tasks, "on the tab it showed")
            p.filterFocused = false
            b.fold(top: true, true)
            XCTAssertTrue(p.key("/", command: false))
            XCTAssertFalse(b.topCollapsed, "\"/\" unfolds the top")
            p.filterFocused = false
            b.fold(top: false, true)
            XCTAssertTrue(p.key("f", command: true))
            XCTAssertTrue(b.collapsed, "an unfolded top's find leaves a folded bottom as it is")
        }
    }

    /// #2337 (QA v1113 n2), #2399 (QA v1216): at the drawer's minimum width the bottom chevron stays inside the strip and
    /// pressable at UI scales 0.7, 0.85, 1.0 and the largest: the fixed-slot capsule (#2397, wider than that width at
    /// every scale) yields by scrolling, never by pushing the chevron out; the first tab and any scroll area end before
    /// the chevron, so it neither covers nor takes a tab's clicks. An AX press (no event built or posted) folds the pane.
    /// Hosting views in windows that are never shown. Red with the capsule back to a plain fixed child of the strip
    /// (mutant 2399-capsule-pushes-chevron): the overflowing row is centred and the chevron is laid out past the edge.
    func testTheBottomChevronNeverCoversTheLastTab() {
        _ = ThemeStore.shared   // #1510: warm before the scale is pinned
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        withClearedKeys {
            let first = XrayBottomTab.allCases.first!, fold = XrayFoldButton.label(top: false, folded: false)
            for scale in [0.7, 0.85, 1.0, AppearanceSettingsPane.sizePresets.max() ?? 1] as [CGFloat] {
                ThemeRuntime.scale = scale
                let b = XrayBottomPane()
                b.fold(top: false, false)   // the previous scale's press stored the fold
                let width = XrayDrawerWidth.width(stored: XrayDrawerWidth.minimum, offered: 10_000)
                XCTAssertEqual(width, XrayDrawerWidth.minimum * scale, accuracy: 0.001, "control: the minimum drawer")
                let size = CGSize(width: width, height: 200)
                let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, total: 200).frame(width: width, height: 200), size)
                defer { win.contentView = nil; win.close() }
                let all = AXTreeSupport.poll(host) { $0.contains { $0.reads(first.spoken) } && $0.contains { $0.reads(fold) } }
                print("XRAYCHEVRON \(scale) \(width) \(all.filter { !$0.names.isEmpty || $0.role == "AXScrollArea" }.map { ($0.role, $0.name, $0.frame) })")
                guard let tab = all.first(where: { $0.reads(first.spoken) })?.frame, let chevron = all.first(where: { $0.reads(fold) })?.frame
                else { XCTFail("the first tab and the chevron are both drawn at \(scale)"); continue }
                XCTAssertGreaterThan(chevron.width, 0)
                XCTAssertGreaterThanOrEqual(chevron.minX, -0.5, "the chevron \(chevron) inside the strip at \(scale), \(width) pt")
                XCTAssertLessThanOrEqual(chevron.maxX, width + 0.5, "the chevron \(chevron) inside the strip at \(scale), \(width) pt")
                XCTAssertLessThanOrEqual(tab.maxX, chevron.minX + 0.5, "\(first.spoken) \(tab) clear of the chevron \(chevron) at \(scale)")
                for area in all where area.role == "AXScrollArea" {
                    XCTAssertLessThanOrEqual(area.frame.maxX, chevron.minX + 0.5, "the scrolled tabs \(area.frame) end before the chevron at \(scale)")
                }
                let buttons = Self.objects(host, label: fold).filter { $0.responds(to: NSSelectorFromString("accessibilityPerformPress")) }
                XCTAssertEqual(buttons.count, 1, "one pressable chevron at \(scale)")
                if let button = buttons.first { XCTAssertTrue(Self.press(button)) }
                XCTAssertTrue(b.collapsed, "the chevron folds the pane at \(scale)")
                XCTAssertFalse(win.isVisible, "never shown")
            }
        }
    }

    /// Every AX object under `host` whose label is `label` (as XrayBottomPaneTests.objects).
    static func objects(_ host: NSView, label: String) -> [NSObject] {
        var out: [NSObject] = []
        func walk(_ e: Any, depth: Int) {
            guard depth < 60, let o = e as? NSObject else { return }
            if o.responds(to: Selector(("accessibilityLabel"))) {
                let v = o.value(forKey: "accessibilityLabel")
                if ((v as? String) ?? (v as? NSAttributedString)?.string) == label { out.append(o) }
            }
            for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { walk(k, depth: depth + 1) }
        }
        walk(host, depth: 0)
        return out
    }

    /// AX press (no event is built or posted) on the hosted, never-shown view's own tree (as XrayBottomPaneTests.press).
    static func press(_ o: NSObject) -> Bool {
        let sel = NSSelectorFromString("accessibilityPerformPress")
        guard o.responds(to: sel) else { return false }
        if let p = o as? NSAccessibilityProtocol { return p.accessibilityPerformPress() }
        _ = o.perform(sel)
        return true
    }

    // MARK: #2392 the folded row: names alone, dimmed

    /// #2392: a folded top's row is its tabs' names in the strip's order, no count, no dot, each spoken by its name; the
    /// folded drawer builds no tab strip (no title or count worked out), the unfolded one builds it as before. Hosted in a
    /// window that is never shown. Red when the folded top draws the pill strip (mutant 2392-top-counts).
    func testFoldedTopDrawsTheNamesAndNoCount() {
        _ = ThemeStore.shared   // #1510: warm before the scale is pinned
        withClearedKeys {
            let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
            p.now = { XrayPanelTasksTests.now }
            p.apply(tasks: AgentPanePerfTests.tasks, memory: AgentPanePerfTests.memory)
            XCTAssertTrue(p.loaded && p.count(.tasks) > 0, "control: the strip would count")
            let row = XrayFoldedRow(top: p)
            XCTAssertEqual(row.names.map(\.title), p.tabs.map(\.rawValue), "the names, in the strip's order")
            XCTAssertEqual(row.names.map(\.spoken), p.tabs.map(\.rawValue), "VoiceOver: the name alone")
            XCTAssertFalse(row.names.contains { $0.dot }, "no dot on the top")
            XCTAssertFalse(row.names.contains { ($0.title + $0.spoken).contains(where: \.isNumber) }, "no count")
            XrayPaneProbe.bodies = [:]
            defer { XrayPaneProbe.bodies = nil; p.stop() }
            @MainActor func strips(folded: Bool) -> Int {
                XrayPaneProbe.bodies = [:]
                let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p, folded: folded), CGSize(width: 480, height: 600))
                defer { win.contentView = nil; win.close() }
                for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() }
                XCTAssertFalse(win.isVisible, "never shown")
                return XrayPaneProbe.bodies?["strip"] ?? 0
            }
            XCTAssertEqual(strips(folded: true), 0, "folded: no tab strip built")
            XCTAssertGreaterThan(strips(folded: false), 0, "unfolded: the strip as before")
        }
    }

    /// #2392: a name of the folded top unfolds it on that tab (#2332's select, through its seam), each name its own tab;
    /// a click on the rest of the row unfolds it on the tab it showed. Red when a name opens another tab (mutant
    /// 2392-wrong-tab) or the row's click does nothing (mutant 2392-row-noop).
    func testFoldedTopNameOpensItsTabAndTheRowItsLastTab() {
        withClearedKeys {
            let b = XrayBottomPane()
            let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
            p.unfoldTop = { b.showTop() }
            let tabs = p.tabs
            XCTAssertGreaterThan(tabs.count, 1)
            for (i, t) in tabs.enumerated() {
                b.fold(top: true, true)
                XrayFoldedRow(top: p).pick(i)
                XCTAssertFalse(b.topCollapsed, "\(t): unfolded")
                XCTAssertEqual(p.tab, t, "on that tab")
            }
            let last = tabs.dropFirst().first ?? .tasks   // neither the first nor the last name picked above
            p.select(last)
            b.fold(top: true, true)
            XrayFoldedRow(top: p).unfold()
            XCTAssertFalse(b.topCollapsed, "the row unfolds the top")
            XCTAssertEqual(p.tab, last, "on its last tab")
            XCTAssertFalse(b.collapsed, "the bottom stays unfolded")
        }
    }

    /// #2392: a folded bottom's row: its five names in order, no count; a name unfolds the pane on that tab; the rest of
    /// the row unfolds it on the tab it showed. Red as the top's row (mutants 2392-wrong-tab, 2392-row-noop).
    func testFoldedBottomNameOpensItsTabAndTheRowItsLastTab() {
        withClearedKeys {
            let b = XrayBottomPane()
            let row = XrayFoldedRow(bottom: b, questionsOpen: nil)
            XCTAssertEqual(row.names.map(\.title), ["PRs", "Questions", "Schedules", "Agents", "Shells"])
            XCTAssertEqual(row.names.map(\.spoken), XrayBottomTab.allCases.map(\.spoken))
            XCTAssertFalse(row.names.contains { $0.dot })
            for (i, t) in XrayBottomTab.allCases.enumerated() {
                b.fold(top: false, true)
                XrayFoldedRow(bottom: b, questionsOpen: nil).pick(i)
                XCTAssertFalse(b.collapsed, "\(t): unfolded")
                XCTAssertEqual(b.tab, t, "on that tab")
            }
            b.show(.schedules)
            b.fold(top: false, true)
            XrayFoldedRow(bottom: b, questionsOpen: nil).unfold()
            XCTAssertFalse(b.collapsed, "the row unfolds the bottom")
            XCTAssertEqual(b.tab, .schedules, "on its last tab")
        }
    }

    /// #2399 (QA v1216 n1): each name of the folded bottom, pressed in the hosted view (an AX press: no event built or
    /// posted, the window never shown), unfolds the pane on ITS tab, not another. This runs the view body's own closure
    /// (XrayFoldedRow's ForEach), which the row above skips by calling pick. Red when a name opens another tab (mutant
    /// 2392-wrong-tab).
    func testFoldedBottomNamePressOpensItsTab() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        withClearedKeys {
            let b = XrayBottomPane()
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, total: 600), CGSize(width: 480, height: 600))
            defer { win.contentView = nil; win.close() }
            let expand = XrayFoldButton.label(top: false, folded: true)
            for t in XrayBottomTab.allCases {
                b.fold(top: false, true)
                let tree = AXTreeSupport.poll(host) { n in n.contains { $0.reads(expand) } && n.contains { $0.reads(t.spoken) } }
                XCTAssertTrue(tree.contains { $0.reads(expand) }, "\(t): folded \(tree.map(\.names))")
                let names = Self.objects(host, label: t.spoken).filter { $0.responds(to: NSSelectorFromString("accessibilityPerformPress")) }
                XCTAssertEqual(names.count, 1, "\(t): one pressable name")
                guard let name = names.first else { continue }
                XCTAssertTrue(Self.press(name), "\(t): pressed")
                XCTAssertFalse(b.collapsed, "\(t): unfolded")
                XCTAssertEqual(b.tab, t, "\(t): on its own tab")
            }
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// #2399 (QA v1216): a failed Questions read after an answer moves nothing but the failure count, and questionsOpen
    /// (the folded bottom's dot) reads it: the panel's observers are told, so XrayFoldedBottom drops the dot at once
    /// instead of drawing the last answer's count until another publish. Red with questionsFails unpublished (mutant
    /// 2399-fails-unpublished).
    func testAFailedQuestionsReadRedrawsTheFoldedDot() {
        let gate = XrayPanels.questionsTab
        defer { XrayPanels.questionsTab = gate }
        XrayPanels.questionsTab = { true }
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        defer { p.stop() }
        p.now = { XrayPanelTasksTests.now }
        p.takeQuestions((0, XrayQuestionsTabTests.out))
        XCTAssertEqual(p.questionsOpen, 2, "control: the dot's count")
        var sent = 0
        let sink = p.objectWillChange.sink { _ in sent += 1 }
        defer { sink.cancel() }
        p.takeQuestions((1, Data()))
        XCTAssertTrue(p.questionsOpen == nil, "a failed read: the kept count is not current")
        XCTAssertGreaterThan(sent, 0, "the panel's observers are told")
        sent = 0
        p.takeQuestions((0, XrayQuestionsTabTests.out))
        XCTAssertEqual(p.questionsOpen, 2, "an answer: current again")
        XCTAssertGreaterThan(sent, 0, "and told")
    }

    /// #2392: the accent dot after Questions only while a question is known open: 2 open draws it and says "Questions, 2
    /// open"; 0 and unknown (nil) draw none and say the name alone. The panel's questionsOpen is nil before any answer,
    /// after a failed read and with the Questions read off; an answer with none open is 0. Red when the dot shows at 0
    /// (mutant 2392-dot-at-zero) or from an unknown count (mutant 2392-dot-unknown).
    func testQuestionsDotOnlyWhileAQuestionIsOpen() {
        withClearedKeys {
            let b = XrayBottomPane()
            func questions(_ open: Int?) -> XrayFoldedRow.Name? {
                XrayFoldedRow(bottom: b, questionsOpen: open).names.first { $0.title == "Questions" }
            }
            XCTAssertEqual(questions(2), XrayFoldedRow.Name(title: "Questions", spoken: "Questions, 2 open", dot: true))
            XCTAssertEqual(questions(0), XrayFoldedRow.Name(title: "Questions", spoken: "Questions", dot: false))
            XCTAssertEqual(questions(nil), XrayFoldedRow.Name(title: "Questions", spoken: "Questions", dot: false))
            XCTAssertEqual(XrayFoldedRow(bottom: b, questionsOpen: 3).names.filter(\.dot).count, 1, "Questions alone")
        }
        let gate = XrayPanels.questionsTab
        defer { XrayPanels.questionsTab = gate }
        XrayPanels.questionsTab = { true }
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        XCTAssertTrue(p.questionsOpen == nil, "no answer yet: unknown")
        p.takeQuestions((0, XrayQuestionsTabTests.out))
        XCTAssertEqual(p.questionsOpen, 2, "the answer's open questions")
        p.takeQuestions((1, Data()))
        XCTAssertTrue(p.questionsOpen == nil, "a failed read: the kept count is not current")
        p.takeQuestions((0, XrayPanelTasksTests.ndjson([XrayQuestionsTabTests.header, XrayQuestionsTabTests.done])))
        XCTAssertEqual(p.questionsOpen, 0, "an answer with none: 0, no dot")
        p.takeQuestions((0, XrayQuestionsTabTests.out))
        XrayPanels.questionsTab = { false }
        XCTAssertTrue(p.questionsOpen == nil, "no Questions read: unknown")
    }

    /// #2392: the folded bottom builds no count title (no PRs, Agents or Shells title body); unfolded, its strip counts
    /// as before. Hosted in a window that is never shown. Red when the folded bottom draws the capsule (mutant
    /// 2392-bottom-counts).
    func testFoldedBottomBuildsNoCountTitle() {
        _ = ThemeStore.shared
        withClearedKeys {
            let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
            store.sessions = [XrayBottomPaneTests.session()]
            let b = XrayBottomPane()
            b.fold(top: false, true)
            var log: [String] = []
            XrayBottomTitles.probe = { log.append($0) }
            defer { XrayBottomTitles.probe = nil }
            let t = XrayTarget(name: "api", dir: XrayBottomPaneTests.dir)
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, target: t, store: store, total: 600), CGSize(width: 480, height: 600))
            defer { win.contentView = nil; win.close() }
            @MainActor func settle() { for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() } }
            settle()
            XCTAssertGreaterThan(log.filter { $0 == "strip" }.count, 0, "control: the folded strip is drawn")
            XCTAssertEqual(log.filter { $0 != "strip" }, [], "folded: no count title built")
            b.fold(top: false, false)
            settle()
            XCTAssertGreaterThan(log.filter { $0 == "Shells" }.count, 0, "unfolded: the count titles as before")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }
}
