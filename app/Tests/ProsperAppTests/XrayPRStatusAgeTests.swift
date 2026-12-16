import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2229: the kit (prosper-agentkit 0.4.4) stamps `prs.checked`, when it last read every listed PR's status from gh. Past
/// five minutes the PRs tab says "Status from <age> ago" in its footer (#2403: under the rows) and dims each row's CI and review badges; an
/// older kit (no stamp) changes nothing. The age moves on the drawer's own ticker (no timer of its own). Offscreen only:
/// the one hosted view sits in a never-shown window; the defaults are the XCTest scratch store. No dch or gh runs.
@MainActor
final class XrayPRStatusAgeTests: XCTestCase {
    static let now: TimeInterval = 1_800_000_000
    static let item = #"{"url":"https://github.com/acme/repo/pull/12","repo":"acme/repo","num":12,"title":"Fix it","ci":"pass","review":"approved"}"#

    /// The meta with `checked` as raw JSON text (nil: no key), parsed at `now`.
    func meta(_ checked: String?, now: TimeInterval = XrayPRStatusAgeTests.now) throws -> DchSessionMeta {
        let json = #"{"prs":{"open_total":1,"# + (checked.map { #""checked":\#($0),"# } ?? "") + #""open":["# + Self.item + "]}}"
        return try XCTUnwrap(DchSessionMeta(json: try JSONSerialization.jsonObject(with: Data(json.utf8)), now: now), json)
    }

    func session(checked: Int?) -> AgentSession {
        var s = XrayBottomPaneTests.session()
        s.meta = DchSessionMeta(openPRs: s.meta?.openPRs ?? [], merged: 3, checked: checked)
        return s
    }

    /// Red before #2229 (no `checked`). A whole number in 0...now + 1 h is kept; a bool, string, fraction, negative,
    /// far-future or huge value, or no key, is nil and leaves the rest of `prs` alone. Mutants 2229-checked-unread,
    /// 2229-checked-bool, 2229-checked-negative and 2229-checked-future fail here.
    func testCheckedIsParsedStrictly() throws {
        XCTAssertEqual(try meta("1799999400").checked, 1_799_999_400)
        XCTAssertEqual(try meta("0").checked, 0)
        XCTAssertEqual(try meta("1800003600").checked, 1_800_003_600, "an hour ahead: kept (clock skew)")
        for bad in ["true", "false", "\"1799999400\"", "1799999400.5", "-1", "1800003601", "1e30", "null", "{}"] {
            let m = try meta(bad)
            XCTAssertTrue(m.checked == nil, bad)
            XCTAssertEqual(m.openPRs.count, 1, bad)
            XCTAssertEqual(m.openTotal, 1, bad)
        }
        XCTAssertTrue(try meta(nil).checked == nil, "an older kit")
        XCTAssertEqual(DchSessionMeta.checked(NSNumber(value: 5), now: 0), 5)
        XCTAssertTrue(DchSessionMeta.checked(NSNumber(value: true), now: Self.now) == nil)
    }

    /// #2300: `checked` (epoch seconds) reaches the phone on the prs object, only when known.
    func testRelayWireCarriesChecked() {
        func wire(_ extra: String) -> String {
            let json = #"[{"name":"a","meta_epoch":3,"meta":{"prs":{"# + extra + #""open":["# + Self.item + #"],"merged":1}}}]"#
            let rows = DchCommand.parseListJSON(Data(json.utf8))
            XCTAssertEqual(rows.count, 1)
            guard let r = rows.first, let d = try? JSONSerialization.data(withJSONObject: r.metaWire, options: [.sortedKeys]) else { return "" }
            return String(decoding: d, as: UTF8.self)
        }
        let plain = wire("")
        XCTAssertFalse(plain.isEmpty)
        XCTAssertFalse(plain.contains("checked"), plain)
        XCTAssertTrue(wire(#""checked":1700000000,"#).contains(#""prs":{"checked":1700000000,"merged":1"#))
    }

    /// Red before #2229. Older than 5 minutes: the list's line "Status from 10m ago" and each row stale, its AX value the
    /// age in words; 5 minutes or less, or no stamp: no stale row, no AX value (#2395: the line says the age anyway, blank
    /// with no stamp). Mutants 2229-fresh-stale,
    /// 2229-never-stale, 2229-no-header, 2229-row-not-stale and 2229-ax-no-age fail here.
    func testPastFiveMinutesTheListSaysTheAgeAndEachRowIsStale() {
        let stale = XrayBottomPRs(session(checked: Int(Self.now) - 600), now: Self.now)
        XCTAssertEqual(stale.status, "Status from 10m ago")
        XCTAssertEqual(stale.lines?.count, 2)
        XCTAssertEqual(stale.lines?.map(\.stale), ["10 minutes ago", "10 minutes ago"])
        XCTAssertEqual(stale.lines?.first?.axValue, "Status from 10 minutes ago")
        XCTAssertEqual(XrayBottomPRs(session(checked: Int(Self.now) - 7200), now: Self.now).status, "Status from 2h ago")

        // #2395 (operator 2026-12-04): the line is said at every age now; the rows stay as #2229 drew them
        for (checked, line, why) in [(Int(Self.now) - 240, "Status from 4m ago", "4 minutes"),
                                     (Int(Self.now) - 300, "Status from 5m ago", "exactly 5 minutes"), (nil, nil, "no stamp"),
                                     (Int(Self.now) + 60, "Status from just now", "a little ahead")] {
            let fresh = XrayBottomPRs(session(checked: checked), now: Self.now)
            XCTAssertEqual(fresh.status, line, why)
            XCTAssertEqual(fresh.lines?.map(\.stale), [nil, nil], why)
            XCTAssertEqual(fresh.lines?.first?.axValue, "", why)
        }
        XCTAssertTrue(XrayBottomPRs(nil, now: Self.now).status == nil, "no session")
        XCTAssertEqual(XrayBottomPRs.statusAge(Int(Self.now) - 301, now: Self.now)?.spoken, "5 minutes ago")
        // the age moves with the clock: the next minute's list differs, so its Equatable body draws again
        let later = XrayBottomPRs(session(checked: Int(Self.now) - 600), now: Self.now + 60)
        XCTAssertEqual(later.status, "Status from 11m ago")
        XCTAssertFalse(later == stale)
        XCTAssertTrue(XrayBottomPRs(session(checked: Int(Self.now) - 600), now: Self.now + 30) == stale, "inside the minute: equal")
    }

    /// Red before #2229. Dimmed, CI and review draw in the neutral ink (never green or red); every other badge keeps its
    /// tone; not dimmed, every badge as #2051 drew it. Mutant 2229-no-dim fails here; 2229-dim-all too.
    func testStaleRowsDimOnlyTheCIAndReviewBadges() {
        let all: [XrayPRBadge] = [.ci(.pass), .ci(.fail), .ci(.pending), .review(.approved), .review(.changesRequested),
                                  .review(.required), .threads(2), .conflict, .draft, .autoMerge]
        XCTAssertEqual(all.map { XrayPRBadges.tone($0, dim: false) }, all.map(\.tone))
        XCTAssertEqual(all.map { XrayPRBadges.tone($0, dim: true) },
                       [.neutral, .neutral, .neutral, .neutral, .neutral, .neutral, .neutral, .bad, .neutral, .neutral])
        XCTAssertEqual(all.filter(\.fromStatus).count, 6)
    }

    /// Red before #2229. The bottom pane's minute is published once per clock minute and only while the PRs tab shows
    /// (each publish is one evaluation of the drawer's PRs list); the panel's ticker feeds it while shown, at no cost in
    /// another tab. Mutants 2229-tick-every-second, 2229-tick-no-tab-gate and 2229-poller-no-prs-tick fail here.
    func testTheMinuteTickPublishesOncePerMinuteOnThePRsTab() {
        let pane = XrayBottomPane.shared
        let saved = pane.tab
        defer { pane.tab = saved }
        if pane.collapsed { pane.reset() }
        pane.tab = .agents
        let base = pane.minutePublishes
        pane.prsTick(pane.minute + 1)
        XCTAssertEqual(pane.minutePublishes, base, "another tab: nothing")
        pane.tab = .prs
        let m = pane.minute + 1
        pane.prsTick(m)
        pane.prsTick(m)
        XCTAssertEqual(pane.minutePublishes, base + 1, "one publish per minute")
        XCTAssertEqual(pane.minute, m)

        let clock = XrayPollTests.Clock()
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.now = { clock.t }
        p.paneState = { (true, true) }
        clock.t = Date(timeIntervalSince1970: TimeInterval(m + 10) * 60)
        p.tick()
        XCTAssertEqual(pane.minute, m + 10, "the drawer's ticker moves it")
        let n = pane.minutePublishes
        for s in 1...30 { clock.t = Date(timeIntervalSince1970: TimeInterval(m + 10) * 60 + TimeInterval(s)); p.tick() }
        XCTAssertEqual(pane.minutePublishes, n, "thirty ticks inside the minute: no publish")
        p.paneState = { (false, true) }
        clock.t = Date(timeIntervalSince1970: TimeInterval(m + 20) * 60)
        p.tick()
        XCTAssertEqual(pane.minutePublishes, n, "hidden: nothing")
    }

    /// Red before #2229. Drawn in a never-shown window (no opener: the plain line): the footer's age item and each
    /// row's AX value say the age.
    func testDrawnListSaysTheAge() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (win, host) = AXTreeSupport.hosted(XrayBottomPRs(session(checked: Int(Date().timeIntervalSince1970) - 600)),
                                               CGSize(width: 480, height: 200))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        let t = AXTreeSupport.poll(host) { $0.contains { $0.names.contains { $0.contains("Status from 10 minutes ago") } } }
        XCTAssertTrue(t.contains { $0.names.contains { $0.contains("Status from 10m ago") } }, "\(t.map(\.names))")
        XCTAssertTrue(t.contains { $0.value == "Status from 10 minutes ago" }, "\(t.map(\.names))")
    }
}
