import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2520 (operator 2026-12-10, "while the xray counts are loading, instead of empty, you can show an unobtrusive loader in
/// place of the number"): a bottom tab whose count is not known yet draws a quiet loader in its count slot and says
/// "<Name>, loading"; a known 0 is "0"; an unavailable source keeps the name alone. The choice is a pure function per
/// tab (XrayBottomTitles.state). Offscreen only: values and one never-shown rendering; no dch, no window, no input.
@MainActor
final class XrayBottomLoaderTests: XCTestCase {
    // MARK: the pure choice

    func testUnknownCountIsLoadingWhileTheSourceHasNotAnswered() {
        XCTAssertEqual(XrayBottomTitles.state(count: nil, loading: true), .loading)
    }

    func testKnownCountIsKnownIncludingZero() {
        XCTAssertEqual(XrayBottomTitles.state(count: 0, loading: false), .known(0), "a known 0 still shows 0")
        XCTAssertEqual(XrayBottomTitles.state(count: 7, loading: false), .known(7))
        XCTAssertEqual(XrayBottomTitles.state(count: 3, loading: true), .known(3), "a number beats a refresh in flight")
    }

    func testUnavailableSourceKeepsTodaysLook() {
        XCTAssertEqual(XrayBottomTitles.state(count: nil, loading: false), .unavailable)
    }

    // MARK: PRs, Agents, Shells (the island store's first listing)

    func testSessionTabsAreLoadingUntilTheFirstListing() {
        for t in [XrayBottomTab.prs, .agents, .shells] {
            XCTAssertEqual(XrayBottomTitles.state(t, nil, listed: false), .loading, t.rawValue)
        }
    }

    func testSessionTabsAfterTheListing() {
        let s = XrayBottomPaneTests.session()
        XCTAssertEqual(XrayBottomTitles.state(.prs, s, listed: true), .known(2))
        XCTAssertEqual(XrayBottomTitles.state(.agents, s, listed: true), .known(3))
        XCTAssertEqual(XrayBottomTitles.state(.shells, s, listed: true), .known(2))
        for t in [XrayBottomTab.prs, .agents, .shells] {
            XCTAssertEqual(XrayBottomTitles.state(t, nil, listed: true), .unavailable, "no live session here: the name alone")
        }
        var empty = s
        empty.shells = []
        XCTAssertEqual(XrayBottomTitles.state(.shells, empty, listed: true), .known(0), "a known empty list is 0")
    }

    // MARK: Questions, Schedules (the panel's own reads)

    func testPanelTabsAreLoadingBeforeTheirReadAndKnownAfterIt() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        XCTAssertEqual(XrayBottomTitles.state(p, .questions), .loading, "the screenshot: Questions blank while its read is out")
        XCTAssertEqual(XrayBottomTitles.state(p, .schedules), .loading)
        let h = XrayQuestionsTabTests.header
        p.takeQuestions((0, XrayHonestLoadingTests.ndjson([h, XrayHonestLoadingTests.done(0)])))
        // #2525 (folded in from #2520's review): a final empty answer is a known 0, as PRs, Agents and Shells
        XCTAssertEqual(XrayBottomTitles.state(p, .questions), .known(0), "answered and empty: 0, no loader")
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 0")
        XCTAssertEqual(XrayBottomTitles.spoken(p, .questions), "Questions, 0 open")
        let q = #"{"question":{"id":"OQ-3","title":"Ship the flag on?","status":"pending","label":"OPEN"}}"#
        p.takeQuestions((0, XrayHonestLoadingTests.ndjson([h, q, XrayHonestLoadingTests.done(1)])))
        XCTAssertEqual(XrayBottomTitles.state(p, .questions), .known(1))
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 1")
    }

    func testPanelTabsLoadingSpeaksLoadingAndNoPanelIsUnavailable() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        XCTAssertEqual(XrayBottomTitles.spoken(p, .questions), "Questions, loading")
        XCTAssertEqual(XrayBottomTitles.spoken(p, .schedules), "Schedules, loading")
        XCTAssertEqual(XrayBottomTitles.state(nil, .questions), .unavailable)
        XCTAssertEqual(XrayBottomTitles.state(p, .agents), .unavailable, "a tab the panel does not draw")
    }

    // MARK: VoiceOver

    func testSpokenSaysLoadingOnlyWhileLoading() {
        XCTAssertEqual(XrayBottomTitles.spoken(.prs, count: nil, loading: true), "Pull requests, loading")
        XCTAssertEqual(XrayBottomTitles.spoken(.agents, count: nil, loading: true), "Agents, loading")
        XCTAssertEqual(XrayBottomTitles.spoken(.shells, count: nil), "Shells", "unavailable: the name alone")
        XCTAssertEqual(XrayBottomTitles.spoken(.prs, count: 0), "Pull requests, 0 open")
        XCTAssertEqual(XrayBottomTitles.spoken(.agents, count: 2, loading: true), "Agents, 2 running", "a number wins")
    }

    // MARK: the slot

    func testSlotHoldsTheCountThenTheLoaderThenNothing() {
        XCTAssertEqual(XrayPillText.filling(count: nil, loading: true), .loader)
        XCTAssertEqual(XrayPillText.filling(count: "0", loading: false), .count("0"), "a known 0 is drawn")
        XCTAssertEqual(XrayPillText.filling(count: "4", loading: true), .count("4"), "a number beats the loader")
        XCTAssertEqual(XrayPillText.filling(count: nil, loading: false), .blank, "unavailable: today's look")
    }

    /// The loader sits in the count's own slot: the pill is as wide while loading as with a one-digit count, and as
    /// without any count.
    func testLoadingPillKeepsTheSlotWidth() {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        ThemeRuntime.scale = 1.0
        func width(_ count: String?, loading: Bool) -> CGFloat {
            let v = XrayPillText(name: "Questions", count: count, slot: true, loading: loading).font(Neon.font(10.5, weight: .medium))
            let host = NSHostingView(rootView: v)
            return host.fittingSize.width
        }
        let loading = width(nil, loading: true)
        XCTAssertTrue(loading > 0)
        XCTAssertEqual(loading, width("5", loading: false), accuracy: 0.5)
        XCTAssertEqual(loading, width(nil, loading: false), accuracy: 0.5)
    }
}
