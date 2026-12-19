@testable import ProsperExtensions
import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2206 (operator 2026-11-30, binding, the #2143 agreement: the hand trace loader is used wherever Prosper shows a pane-
/// or area-level loading state): the shared ProsperLoadingPane and the extension view's loading node. Hosted in
/// never-shown windows; ProsperTraceLoaderView is counted in the hosting view's subview tree. Fakes only, no event.
@MainActor
final class ProsperLoadingPaneTests: XCTestCase {
    private func hosted<V: View>(_ v: V, _ size: CGSize) -> (NSWindow, NSView) {
        let (win, host) = AXTreeSupport.hosted(v, size)
        return (win, host)
    }

    /// The shared pane: one loader of the asked size, centred in the area, one AX element read as text and detail.
    /// Mutants 2206-pane-no-a11y, 2206-pane-topleading and 2206-pane-size fail here.
    func testPaneDrawsOneCentredLoaderOfItsSizeReadAsItsText() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (win, host) = hosted(ProsperLoadingPane(text: "Loading api", detail: "step one", size: 24), CGSize(width: 400, height: 300))
        defer { win.contentView = nil; win.close() }
        let l = XrayDrawerLoaderTests.loaders(host, want: 1)
        XCTAssertEqual(l.count, 1, "one loader")
        XrayDrawerLoaderTests.assertCentred(l.first, in: host.bounds, of: host, "pane")
        XCTAssertEqual(l.first?.bounds.width ?? 0, sz(24), accuracy: 0.5, "the asked size")
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.named("Loading api, step one") } }
        XCTAssertTrue(tree.contains { $0.named("Loading api, step one") }, "\(tree.map(\.names))")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2214: the X-ray sites keep the drawer's own caption (XrayText.small medium) and ink; the default pane keeps Neon's.
    /// Mutants 2214-xray-flag-off and 2214-xray-flag-flipped fail here.
    func testXrayStyleKeepsTheDrawersCaptionAndInk() {
        let x = ProsperLoadingPane(text: XrayPanelModel.reading, xray: true)
        let d = ProsperLoadingPane(text: XrayPanelModel.reading)
        XCTAssertTrue(x.captionFont == Neon.font(XrayText.small, weight: .medium), "xray: the drawer caption")
        XCTAssertTrue(x.ink == XrayInk.textSecondary, "xray: the drawer ink")
        XCTAssertTrue(d.captionFont == Neon.font(.caption, weight: .medium), "default: the Neon caption")
        XCTAssertTrue(d.ink == Neon.textSecondary, "default: the Neon ink")
        XCTAssertTrue(x.captionFont != d.captionFont, "the two looks differ")
    }

    /// An extension window's indeterminate loading node: one centred loader, read as its title and subtitle (was the
    /// large system spinner: red at TIP). A determinate node keeps the system bar (no loader); a detail node has none.
    /// Mutant 2206-render-spinner fails here.
    func testExtensionLoadingNodeDrawsTheLoaderOnlyWhileIndeterminate() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let size = CGSize(width: 480, height: 360)
        let spin = ExtensionRenderedView(node: .spinner("Fetching rates", subtitle: "from the example feed"), onAction: { _, _, _ in })
        let (win, host) = hosted(spin, size)
        defer { win.contentView = nil; win.close() }
        let l = XrayDrawerLoaderTests.loaders(host, want: 1)
        XCTAssertEqual(l.count, 1, "indeterminate: one loader")
        XrayDrawerLoaderTests.assertCentred(l.first, in: host.bounds, of: host, "loading node")
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.named("Fetching rates, from the example feed") } }
        XCTAssertTrue(tree.contains { $0.named("Fetching rates, from the example feed") }, "\(tree.map(\.names))")
        XCTAssertFalse(win.isVisible, "never shown")

        let bar = ExtensionRenderedView(node: .loading(LoadingNode(title: "Downloading", subtitle: nil, progress: 0.4)), onAction: { _, _, _ in })
        let (win2, host2) = hosted(bar, size)
        defer { win2.contentView = nil; win2.close() }
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host2, want: 0).count, 0, "determinate: the system bar, no loader")

        let detail = ExtensionRenderedView(node: .detail(DetailNode(title: "Rates", markdown: "1 EUR", actions: nil)), onAction: { _, _, _ in })
        let (win3, host3) = hosted(detail, size)
        defer { win3.contentView = nil; win3.close() }
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host3, want: 0).count, 0, "content came: no loader")
    }

    /// #2216: the launcher's result area keeps the height it had before #2206. Both shapes are hosted offscreen (never
    /// shown) as at the site: the old `ProgressView()` with its frame and padding, and RunnerResultLoader, the view the
    /// site draws. The captioned pane is taller (what QA saw), and the caption stays the AX label. Mutants
    /// 2216-runner-size, 2216-runner-padding and 2216-runner-caption fail here.
    func testRunnerResultAreaKeepsTheOldSpinnerHeight() {
        _ = ThemeStore.shared
        func h<V: View>(_ v: V) -> CGFloat { NSHostingView(rootView: v.frame(width: 600)).fittingSize.height }
        let old = h(ProgressView().frame(maxWidth: .infinity, alignment: .center).padding(.vertical, sz(20)))
        let new = h(RunnerResultLoader())
        let captioned = h(ProsperLoadingPane(size: ProsperLoadingPane.spinnerSide).fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, sz(20)))
        print("#2216 result area heights: old \(old) new \(new) captioned \(captioned)")
        XCTAssertGreaterThan(old, sz(40), "the old shape laid out with its padding")
        XCTAssertLessThanOrEqual(abs(new - old), 0.5, "result area: new \(new) vs old \(old)")
        XCTAssertGreaterThan(captioned, new + 5, "the caption is what made it taller: \(captioned) vs \(new)")

        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (win, host) = hosted(RunnerResultLoader(), CGSize(width: 600, height: 120))
        defer { win.contentView = nil; win.close() }
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host, want: 1).count, 1, "one loader")
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.named(ProsperLoadingPane.loading) } }
        XCTAssertTrue(tree.contains { $0.named(ProsperLoadingPane.loading) }, "still read as Loading: \(tree.map(\.names))")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2216: the pane's caption wraps, centred, with `lineLimit: nil`; the default stays one line. Hosted at a narrow
    /// width: a long title makes the wrapping pane taller. Mutant 2216-pane-limit-ignored fails here.
    func testLongExtensionTitleWrapsAndTheDefaultCaptionStaysOneLine() {
        _ = ThemeStore.shared
        let long = String(repeating: "A very long extension title ", count: 6)
        func h(_ p: ProsperLoadingPane) -> CGFloat {
            NSHostingView(rootView: p.frame(width: 240).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        let one = h(ProsperLoadingPane(text: long, size: 40))
        let wrap = h(ProsperLoadingPane(text: long, size: 40, lineLimit: nil))
        XCTAssertGreaterThan(wrap, one + 20, "wrapping shows more lines: \(wrap) vs \(one)")
        let short = h(ProsperLoadingPane(text: "Loading", size: 40))
        XCTAssertLessThanOrEqual(abs(one - short), 0.5, "the default stays one line: \(one) vs \(short)")
    }

    /// #2216: an extension window's loading node shows its whole title (it wrapped as a headline before #2206): the
    /// renderer hosted at a narrow width grows with a long title. Mutant 2216-title-one-line fails here.
    func testExtensionLoadingNodeWrapsALongTitle() {
        _ = ThemeStore.shared
        let long = String(repeating: "A very long extension title ", count: 6)
        func h(_ title: String) -> CGFloat {
            let v = ExtensionRenderedView(node: .spinner(title, subtitle: "from the example feed"), onAction: { _, _, _ in })
            return NSHostingView(rootView: v.frame(width: 240).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        let shortH = h("Fetching rates")
        let longH = h(long)
        XCTAssertGreaterThan(shortH, 0, "laid out")
        XCTAssertGreaterThan(longH, shortH + 20, "the long title wraps: \(longH) vs \(shortH)")
    }

    /// The marketplace list draws the loader only while its first page loads (no rows, no error); a next page keeps
    /// the small spinner under the rows, an error shows instead. The root view fetches on appear (network), so the
    /// branch is read through its predicate. Mutant 2206-market-predicate fails here.
    func testMarketplaceListLoaderOnlyWhileTheFirstPageLoads() {
        XCTAssertTrue(MarketplaceRootView.listLoading(empty: true, loading: true, error: nil))
        XCTAssertFalse(MarketplaceRootView.listLoading(empty: false, loading: true, error: nil), "a next page: rows stay")
        XCTAssertFalse(MarketplaceRootView.listLoading(empty: true, loading: false, error: nil), "loaded, empty: the empty text")
        XCTAssertFalse(MarketplaceRootView.listLoading(empty: true, loading: true, error: "offline"), "the error shows")
    }
}
