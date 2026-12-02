import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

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
            XCTAssertEqual(XrayFoldButton.label(top: true, folded: false), "Collapse X-ray tabs")
            XCTAssertEqual(XrayFoldButton.label(top: true, folded: true), "Expand X-ray tabs")
            XCTAssertEqual(XrayFoldButton.label(top: false, folded: false), "Collapse bottom tabs")
            XCTAssertEqual(XrayFoldButton.label(top: false, folded: true), "Expand bottom tabs")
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

    /// #2337 (QA v1113 n2): the bottom chevron has its own slot after the tabs: at the drawer's minimum width and the
    /// largest UI scale its frame does not overlap the last tab's (Shells), so it neither covers nor takes that tab's
    /// clicks. Measured in a hosting view in a window that is never shown. Red when the chevron overlays the capsule.
    func testTheBottomChevronNeverCoversTheLastTab() {
        _ = ThemeStore.shared   // #1510: warm before the scale is pinned
        withClearedKeys {
            let scale = AppearanceSettingsPane.sizePresets.max() ?? 1
            ThemeRuntime.scale = scale
            let b = XrayBottomPane()
            let width = XrayDrawerWidth.width(stored: XrayDrawerWidth.minimum, offered: 10_000)
            XCTAssertEqual(width, XrayDrawerWidth.minimum * scale, accuracy: 0.001, "control: the minimum drawer")
            let size = CGSize(width: width, height: 200)
            let last = XrayBottomTab.allCases.last!, fold = XrayFoldButton.label(top: false, folded: false)
            // the shared AX helper: a window never shown, this process's AX flags on and put back
            let all = AXTreeSupport.tree(XrayBottomView(bottom: b, total: 200).frame(width: size.width, height: size.height), size) {
                $0.contains { $0.reads(last.spoken) } && $0.contains { $0.reads(fold) }
            }
            print("XRAYCHEVRON \(all.filter { !$0.names.isEmpty }.map { ($0.name, $0.frame) })")
            guard let tab = all.first(where: { $0.reads(last.spoken) })?.frame, let chevron = all.first(where: { $0.reads(fold) })?.frame
            else { return XCTFail("the last tab and the chevron are both drawn") }
            XCTAssertGreaterThan(tab.width, 0)
            XCTAssertGreaterThan(chevron.width, 0)
            XCTAssertFalse(tab.intersects(chevron), "the chevron \(chevron) clear of \(last.spoken) \(tab) at \(scale), \(width) pt")
            XCTAssertGreaterThanOrEqual(chevron.minX, tab.maxX, "after it")
        }
    }
}
