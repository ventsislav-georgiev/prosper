import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2395 (operator 2026-12-04: "it moves the state up and down, it will be better if it says always even when fresh that
/// line that status is from now or something, it will also serve as the row with the refresh button at the end on
/// right"): the PRs tab's status row is drawn in every state at one height, says the age at any age ("just now" under a
/// minute, blank with none known), and keeps the Refresh button's slot whether or not it shows; so no PR row moves.
/// The badges' dim stays #2229's (past five minutes only). Offscreen only: hosting views never shown
/// (AXTreeSupport.hosted), the Refresh model's `available` seam (restored), fakes; no dch, gh, event or defaults write.
@MainActor
final class XrayPRStatusRowTests: XCTestCase {
    static let now: TimeInterval = 1_800_000_000

    /// The states: no stamp, fresh (10 s), 4 minutes, stale (10 minutes).
    static let states: [Int?] = [nil, Int(now) - 10, Int(now) - 240, Int(now) - 600]

    func session(checked: Int?, open: Bool = true) -> AgentSession {
        var s = XrayBottomPaneTests.session()
        s.meta = DchSessionMeta(openPRs: open ? s.meta?.openPRs ?? [] : [], merged: 3, checked: checked)
        return s
    }

    func withButton(_ shown: Bool, _ body: @MainActor () -> Void) {
        let model = XrayPRRefresh.shared, saved = model.available
        defer { model.available = saved }
        model.available = { shown }
        body()
    }

    /// The text per state, and the dim only when stale. Red with the line hidden while fresh (mutant
    /// 2395b-hidden-fresh), with "just now" off by its threshold (2395b-just-now-threshold) and with the dim on a fresh
    /// read (2395b-dim-fresh).
    func testTheTextPerStateAndTheDimOnlyWhenStale() {
        let want: [String?] = [nil, "Status from just now", "Status from 4m ago", "Status from 10m ago"]
        let stale: [String?] = [nil, nil, nil, "10 minutes ago"]
        for (i, c) in Self.states.enumerated() {
            let prs = XrayBottomPRs(session(checked: c), now: Self.now)
            XCTAssertEqual(prs.status, want[i], "\(String(describing: c))")
            XCTAssertEqual(prs.lines?.count, 2)
            XCTAssertEqual(prs.lines?.map(\.stale), [stale[i], stale[i]], "\(String(describing: c))")
        }
        XCTAssertEqual(XrayBottomPRs.statusLine(Int(Self.now) - 59, now: Self.now), "Status from just now")
        XCTAssertEqual(XrayBottomPRs.statusLine(Int(Self.now) - 60, now: Self.now), "Status from 1m ago", "a minute: no longer just now")
        XCTAssertEqual(XrayBottomPRs.statusLine(Int(Self.now) + 3600, now: Self.now), "Status from just now", "ahead (clock skew)")
        XCTAssertEqual(XrayBottomPRs(session(checked: Int(Self.now) - 10, open: false), now: Self.now).status, "Status from just now",
                       "no open rows: still said")
        XCTAssertTrue(XrayBottomPRs(nil, now: Self.now).status == nil, "remote or ended: blank")
        var older = XrayBottomPaneTests.session()
        older.meta = DchSessionMeta(openPRs: [], merged: 3, checked: Int(Self.now) - 10, hasPRs: false)
        XCTAssertTrue(XrayBottomPRs(older, now: Self.now).status == nil, "no prs object: blank")
        // a fresh read's minutes move the text, so the Equatable list draws again
        XCTAssertFalse(XrayBottomPRs(session(checked: Int(Self.now) - 240), now: Self.now)
                       == XrayBottomPRs(session(checked: Int(Self.now) - 240), now: Self.now + 60))
    }

    /// The row is one height in every state, with the button shown or not, at each scale; the slot keeps its width, so
    /// the text never reflows. Red with the slot collapsed without the button (mutant 2395b-slot-collapses).
    func testTheRowIsOneSizeInEveryState() {
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for scale: CGFloat in [0.7, 1.0] {
            ThemeRuntime.scale = scale
            var heights: [CGFloat] = [], widths: [CGFloat] = []
            for shown in [false, true] {
                withButton(shown) {
                    for c in Self.states {
                        let prs = XrayBottomPRs(session(checked: c), now: Self.now)
                        XCTAssertTrue(prs.refresh != nil)
                        XCTAssertEqual(XrayPRRefresh.shared.shows(prs.refresh), shown, "control")
                        let row = XrayPRStatusRow(status: prs.status, refresh: prs.refresh)
                        heights.append(NSHostingView(rootView: row.frame(width: 300)).fittingSize.height)
                        // the unconstrained width: the text's ideal width plus the slot, the same text with or without the button
                        if c == Self.states.last { widths.append(NSHostingView(rootView: row).fittingSize.width) }
                    }
                }
            }
            heights.append(NSHostingView(rootView: XrayPRStatusRow(status: nil, refresh: nil).frame(width: 300)).fittingSize.height)
            XCTAssertGreaterThan(heights.first ?? 0, 0, "measured at \(scale)")
            XCTAssertEqual(Set(heights.map { ($0 * 2).rounded() }).count, 1, "one height at \(scale): \(heights)")
            XCTAssertEqual(widths.count, 2)
            XCTAssertEqual(Set(widths.map { ($0 * 2).rounded() }).count, 1, "the slot is kept at \(scale): \(widths)")
        }
    }

    /// QA v1216 F2: a failed Refresh's text takes the status text's place in the same row, at the same height (a long
    /// reason truncated to one line), its full text read by VoiceOver; the next checked move brings the status back.
    /// Red with the failure not shown (mutant 2395f-failure-not-shown) and with a taller row (2395f-failure-wraps).
    func testAFailureSaysWhyInTheSameRow() async throws {
        _ = ThemeStore.shared
        let model = XrayPRRefresh()
        model.available = { true }
        model.timeout = .seconds(600)
        let why = "failed: prs-tools is off " + String(repeating: "and a long reason ", count: 20)
        model.run = { _ in why }
        defer { model.reset() }
        let prs = XrayBottomPRs(session(checked: Int(Self.now) - 10), now: Self.now)
        let t = try XCTUnwrap(prs.refresh)
        let plain = XrayPRStatusRow(status: prs.status, refresh: t, model: model)
        let before = NSHostingView(rootView: plain.frame(width: 300)).fittingSize.height
        model.click(t)
        for _ in 0..<5 { await Task.yield() }
        let row = XrayPRStatusRow(status: prs.status, refresh: t, model: model)
        XCTAssertEqual(row.text, XrayPRRefresh.failure(why))
        XCTAssertTrue(row.text?.hasPrefix("Refresh failed: prs-tools is off") == true)
        let after = NSHostingView(rootView: row.frame(width: 300)).fittingSize.height
        XCTAssertGreaterThan(before, 0)
        XCTAssertEqual((after * 2).rounded(), (before * 2).rounded(), "same height: \(before) \(after)")
        let moved = try XCTUnwrap(XrayBottomPRs(session(checked: Int(Self.now)), now: Self.now).refresh)
        XCTAssertEqual(XrayPRStatusRow(status: "Status from just now", refresh: moved, model: model).text, "Status from just now")

        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (win, host) = AXTreeSupport.hosted(row, CGSize(width: 300, height: 40))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        XCTAssertTrue(top(host, "Refresh failed: prs-tools is off") != nil, "VoiceOver reads the failure")
    }

    /// The topmost node (AX frames: y up) whose names hold `text`, polled until it is there.
    func top(_ host: NSView, _ text: String) -> CGFloat? {
        let tree = AXTreeSupport.poll(host) { nodes in nodes.contains { $0.names.contains { $0.contains(text) } && $0.frame.height > 0 } }
        return tree.filter { $0.names.contains { $0.contains(text) } && $0.frame.height > 0 }.map(\.frame.maxY).max()
    }

    /// Drawn: the first PR row's y is the same with no stamp, fresh, 4 minutes and stale, with the button shown or not;
    /// with no open rows the row still says the age above the empty line. Red with the line hidden while fresh
    /// (2395b-hidden-fresh) and with the line drawn only over rows (2395b-hidden-no-rows).
    func testTheFirstRowStaysInEveryState() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let title = try XCTUnwrap(XrayBottomPRs(session(checked: nil), now: Self.now).lines?.first?.title)
        func firstRow(_ checked: Int?) -> CGFloat? {
            let (win, host) = AXTreeSupport.hosted(XrayBottomPRs(session(checked: checked), now: Self.now), CGSize(width: 480, height: 300))
            defer { win.contentView = nil; win.close() }
            XCTAssertFalse(win.isVisible, "never shown")
            return top(host, title)
        }
        var ys: [CGFloat?] = []
        for shown in [false, true] { withButton(shown) { for c in Self.states { ys.append(firstRow(c)) } } }
        let got = ys.compactMap { $0 }
        XCTAssertEqual(got.count, ys.count, "measured: \(ys)")
        XCTAssertEqual(Set(got.map { ($0 * 2).rounded() }).count, 1, "the first row stays: \(ys)")

        let (win, host) = AXTreeSupport.hosted(XrayBottomPRs(session(checked: Int(Self.now) - 10, open: false), now: Self.now),
                                               CGSize(width: 480, height: 300))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        let said = top(host, "Status from just now"), empty = top(host, XrayBottomPRs.noneOpen)
        XCTAssertTrue(said != nil && empty != nil, "no rows: the line is still drawn: \(String(describing: said))")
        if let s = said, let e = empty { XCTAssertGreaterThan(s, e, "above the empty line") }
    }
}
