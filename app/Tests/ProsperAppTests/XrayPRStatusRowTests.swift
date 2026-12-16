import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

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

    /// #2403 (operator 2026-12-05): no row above the PR list: the status age (and the merged count) is the footer, under
    /// the rows, and Refresh is at the footer's right end wherever it can run, with no status read known too (the
    /// operator's screenshot state); a remote or ended session has none. Red with the status row back above the list
    /// (mutant 2403-pr-row-above) and with Refresh hidden while no read is known (2403-refresh-hidden-unread).
    func testTheStatusAndRefreshAreTheFooter() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let title = try XCTUnwrap(XrayBottomPRs(session(checked: nil), now: Self.now).lines?.first?.title)
        for checked in [nil, Int(Self.now) - 240] as [Int?] {
            withButton(true) {
                let prs = XrayBottomPRs(session(checked: checked), now: Self.now)
                let (win, host) = AXTreeSupport.hosted(prs, CGSize(width: 480, height: 300))
                defer { win.contentView = nil; win.close() }
                XCTAssertFalse(win.isVisible, "never shown")
                let row = top(host, title), merged = top(host, "3 merged"), button = top(host, XrayPRRefresh.label)
                XCTAssertTrue(row != nil && merged != nil && button != nil,
                              "\(String(describing: checked)): drawn \(String(describing: row)) \(String(describing: merged)) \(String(describing: button))")
                if let r = row, let m = merged { XCTAssertLessThan(m, r, "the footer is under the first PR row") }
                // #2403 r2: separate items, merged then the age, Refresh at the far right (AX x)
                if checked != nil {
                    let m = x(host, "3 merged pull requests"), a = x(host, "Status from 4m ago"), b = x(host, XrayPRRefresh.label)
                    XCTAssertTrue(m != nil && a != nil && b != nil, "drawn: \(String(describing: m)) \(String(describing: a)) \(String(describing: b))")
                    if let m, let a, let b { XCTAssertTrue(m < a && a < b, "merged, then the age, then Refresh: \(m) \(a) \(b)") }
                }
            }
        }
        withButton(true) { XCTAssertFalse(XrayPRRefresh.shared.shows(XrayBottomPRs(nil, now: Self.now).refresh), "remote or ended: no button") }
    }

    /// #2403 (supervisor triage of "why is the refresh button still missing?"): a live kit without System Access: no
    /// button, the footer's right end says why (help: where to grant it), at the footer's one height; no kit command
    /// at all, or a remote or ended session: nothing there. Red with the note not drawn (mutant 2403-access-note-dropped).
    func testAKitWithoutSystemAccessSaysWhyAtTheRightEnd() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        let model = XrayPRRefresh.shared, (avail, needs) = (model.available, model.needsAccess)
        defer { restoreAX(); (model.available, model.needsAccess) = (avail, needs) }
        XCTAssertFalse(XrayPRRefresh.lacksAccess(nil), "no command registered: no note")
        let prs = XrayBottomPRs(session(checked: nil), now: Self.now)
        func drawn(available: Bool, needs: Bool, _ p: XrayBottomPRs) -> (note: Bool, button: Bool, height: CGFloat) {
            (model.available, model.needsAccess) = ({ available }, { needs })
            let h = NSHostingView(rootView: XrayPRStatusRow(status: p.status, refresh: p.refresh).frame(width: 300)).fittingSize.height
            let (win, host) = AXTreeSupport.hosted(p, CGSize(width: 480, height: 300))
            defer { win.contentView = nil; win.close() }
            XCTAssertFalse(win.isVisible, "never shown")
            let title = p.lines?.first?.title ?? XrayBottomPRs.unknown
            let tree = AXTreeSupport.poll(host) { n in n.contains { $0.names.contains { $0.contains(title.prefix(20)) } } }
            return (tree.contains { $0.names.contains(XrayPRRefresh.accessNote) }, tree.contains { $0.names.contains(XrayPRRefresh.label) }, h)
        }
        let blocked = drawn(available: false, needs: true, prs)
        XCTAssertTrue(blocked.note && !blocked.button, "the note in the button's place: \(blocked)")
        let works = drawn(available: true, needs: false, prs)
        XCTAssertTrue(!works.note && works.button, "control: the button where it works: \(works)")
        let none = drawn(available: false, needs: false, prs)
        XCTAssertTrue(!none.note && !none.button, "no kit command: the slot stays empty: \(none)")
        let remote = drawn(available: false, needs: true, XrayBottomPRs(nil, now: Self.now))
        XCTAssertFalse(remote.note, "remote or ended: no note")
        XCTAssertEqual(Set([blocked.height, works.height, none.height].map { ($0 * 2).rounded() }).count, 1, "one footer height")
    }

    /// #2405 (QA r2): the PRs list at the narrowest a pane gets (PaneLayout.minimumPane.width, 300 pt, the same as the
    /// narrowest drawer XrayDrawerWidth.minimum), with the access note and a failed Refresh: the note keeps its lock and
    /// the failure is drawn, both with a width, the whole footer inside the drawer, the footer height unchanged. Red with
    /// the note fixedSize again (mutant 2405-note-fixed-size): it keeps its ~150 pt and the failure item gets less than
    /// that; red with the lock not drawn (2405-lock-dropped-when-cut): the cut note is narrower than the glyph and its gap.
    func testTheAccessNoteAndAFailureBothFitTheNarrowestWidth() async throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        let model = XrayPRRefresh.shared, saved = (model.available, model.needsAccess, model.run, model.timeout)
        defer { restoreAX(); model.reset(); (model.available, model.needsAccess, model.run, model.timeout) = saved }
        let why = "failed: prs-tools is off " + String(repeating: "and a long reason ", count: 6)
        (model.available, model.run, model.timeout) = ({ true }, { _ in why }, .seconds(600))
        let prs = XrayBottomPRs(session(checked: Int(Self.now) - 240), now: Self.now)
        let t = try XCTUnwrap(prs.refresh)
        model.click(t)
        for _ in 0..<5 { await Task.yield() }
        (model.available, model.needsAccess) = ({ false }, { true })
        let failure = try XCTUnwrap(XrayPRRefresh.failure(why))
        let width = PaneLayout.minimumPane.width
        let (win, host) = AXTreeSupport.hosted(prs, CGSize(width: width, height: 300))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        let tree = AXTreeSupport.poll(host) { n in n.contains { $0.names.contains(XrayPRRefresh.accessNote) && $0.frame.height > 0 } }
        func nodes(_ text: String) -> [AXTreeNode] { tree.filter { $0.names.contains(text) && $0.frame.height > 0 } }
        let note = nodes(XrayPRRefresh.accessNote).first, fail = nodes(failure).first
        XCTAssertTrue(note != nil && fail != nil, "both drawn: \(String(describing: note)) \(String(describing: fail))")
        guard let note, let fail else { return }
        // #2405 r2: the AX frame of a fixedSize note is its natural width give or take a pixel's rounding, so a bare
        // `< natural` held with the note fixedSize (mutant 2405-note-fixed-size survived): compare with a real margin
        let natural = NSHostingView(rootView: XrayFooterLine<EmptyView>.plain(.access)).fittingSize.width
        let lock = NSHostingView(rootView: Image(systemName: XrayFooterItem.lock).font(Neon.font(XrayText.small - 1.5, weight: .medium))).fittingSize.width
        XCTAssertGreaterThan(fail.frame.width, 0, "the failure is drawn")
        // the lock never goes: the glyph and its gap at least (red with the note drawn as text only, 2405-lock-dropped-when-cut)
        XCTAssertGreaterThanOrEqual(note.frame.width, lock + sz(4) - 0.5, "the note keeps its lock: \(note.frame.width), lock \(lock)")
        // the left item keeps its space first: the note is cut toward its lock, not kept at its ~150 pt, and the
        // failure keeps its space (a fixedSize note leaves it little: 280 - 150 - the rest)
        XCTAssertLessThan(note.frame.width, natural / 2, "the note is cut to fit: \(note.frame.width) of \(natural)")
        // the failure gets more than half the note's natural width (a fixedSize note leaves it about 25 pt at 300)
        XCTAssertGreaterThan(fail.frame.width, natural / 2, "the failure keeps its space first: \(fail.frame.width), note natural \(natural)")
        let edge = win.frame.maxX
        XCTAssertLessThanOrEqual(note.frame.maxX, edge + 1, "the note is inside the drawer")
        XCTAssertLessThanOrEqual(fail.frame.maxX, note.frame.minX + 1, "the failure is left of the note, not under it")
        // one height
        let h = { (p: XrayPRStatusRow) in NSHostingView(rootView: p.frame(width: width)).fittingSize.height }
        let row = XrayPRStatusRow(status: prs.status, refresh: t, model: model)
        model.reset()
        let calm = XrayPRStatusRow(status: prs.status, refresh: t, model: model)
        XCTAssertEqual((h(row) * 2).rounded(), (h(calm) * 2).rounded(), "the footer height is unchanged")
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
        // #2403 r2: the failure is the left item; the status stays on the right with it
        XCTAssertEqual(row.items.map(\.text), [XrayPRRefresh.failure(why), prs.status].compactMap { $0 })
        XCTAssertEqual(row.items.first?.side, .left)
        XCTAssertTrue(row.items.first?.text.hasPrefix("Refresh failed: prs-tools is off") == true)
        let after = NSHostingView(rootView: row.frame(width: 300)).fittingSize.height
        XCTAssertGreaterThan(before, 0)
        XCTAssertEqual((after * 2).rounded(), (before * 2).rounded(), "same height: \(before) \(after)")
        let moved = try XCTUnwrap(XrayBottomPRs(session(checked: Int(Self.now)), now: Self.now).refresh)
        XCTAssertEqual(XrayPRStatusRow(status: "Status from just now", refresh: moved, model: model).items.map(\.text), ["Status from just now"])

        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (win, host) = AXTreeSupport.hosted(row, CGSize(width: 300, height: 40))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        XCTAssertTrue(top(host, "Refresh failed: prs-tools is off") != nil, "VoiceOver reads the failure")
    }

    /// The first node whose names hold `text` with a height, polled until it is there.
    func node(_ host: NSView, _ text: String) -> AXTreeNode? {
        let tree = AXTreeSupport.poll(host) { nodes in nodes.contains { $0.names.contains { $0.contains(text) } && $0.frame.height > 0 } }
        return tree.first { $0.names.contains { $0.contains(text) } && $0.frame.height > 0 }
    }

    /// #2407 (CI mutant 2403-button-grows survived): the Refresh button and the access note, as drawn in the PRs list's
    /// footer, are no taller than the footer bar (the placeholder line's height, XrayFooterLine) at 0.7 and 1.0; the
    /// action sits in the footer's overlay, so the footer's own height cannot show it growing. Red with the Refresh
    /// slot at 16 (mutant 2403-button-grows).
    func testTheRefreshButtonAndTheAccessNoteFitTheBar() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        let model = XrayPRRefresh.shared, saved = (model.available, model.needsAccess, ThemeRuntime.scale)
        defer { restoreAX(); (model.available, model.needsAccess, ThemeRuntime.scale) = saved }
        for scale: CGFloat in [0.7, 1.0] {
            ThemeRuntime.scale = scale
            let bar = NSHostingView(rootView: XrayFooterLine<EmptyView>.placeholder).fittingSize.height
            XCTAssertGreaterThan(bar, 0, "measured at \(scale)")
            for (available, needs, text) in [(true, false, XrayPRRefresh.label), (false, true, XrayPRRefresh.accessNote)] {
                (model.available, model.needsAccess) = ({ available }, { needs })
                let (win, host) = AXTreeSupport.hosted(XrayBottomPRs(session(checked: Int(Self.now) - 240), now: Self.now), CGSize(width: 480, height: 300))
                defer { win.contentView = nil; win.close() }
                XCTAssertFalse(win.isVisible, "never shown")
                // the action as the footer draws it (the AX frame of the borderless button is its label's, so a taller slot
                // frame around it does not show there): its own fitting height is the slot's
                let target = XrayBottomPRs(session(checked: nil), now: Self.now).refresh
                if let target {
                    let action: XrayPRFooterAction = available ? .refresh(model, target) : .needsAccess
                    let h = NSHostingView(rootView: action).fittingSize.height
                    XCTAssertLessThanOrEqual(h, bar + 0.5, "\(text) as drawn is \(h) pt, the bar \(bar), at \(scale)")
                } else { XCTFail("no refresh target") }
                let n = node(host, text)
                XCTAssertTrue(n != nil, "\(text) is drawn at \(scale)")
                if let n { XCTAssertLessThanOrEqual(n.frame.height, bar + 0.5, "\(text) fits the \(bar) pt bar at \(scale): \(n.frame.height)") }
            }
        }
    }

    /// #2407 (CI mutant 2395b-slot-collapses survived, #2395 "nothing moves"): the age keeps its x (both edges) whether
    /// Refresh is there or not, so the right items do not shift when the button comes or goes. Red with the empty slot
    /// collapsed to nothing (mutant 2395b-slot-collapses).
    func testTheAgeKeepsItsPlaceWhenRefreshComesOrGoes() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        let model = XrayPRRefresh.shared, saved = (model.available, model.needsAccess)
        defer { restoreAX(); (model.available, model.needsAccess) = saved }
        var edges: [(CGFloat, CGFloat)] = []
        for shown in [true, false] {
            (model.available, model.needsAccess) = ({ shown }, { false })
            let (win, host) = AXTreeSupport.hosted(XrayBottomPRs(session(checked: Int(Self.now) - 240), now: Self.now), CGSize(width: 480, height: 300))
            defer { win.contentView = nil; win.close() }
            XCTAssertFalse(win.isVisible, "never shown")
            XCTAssertEqual(node(host, XrayPRRefresh.label) != nil, shown, "control: the button \(shown)")
            if let age = node(host, "Status from 4m ago") { edges.append((age.frame.minX, age.frame.maxX)) }
        }
        XCTAssertEqual(edges.count, 2, "the age is drawn in both")
        if let a = edges.first, let b = edges.last {
            XCTAssertEqual(a.0, b.0, accuracy: 0.5, "the age's left edge: \(edges)")
            XCTAssertEqual(a.1, b.1, accuracy: 0.5, "the age's right edge: \(edges)")
        }
    }

    /// The leftmost x of a node whose names hold `text`, polled until it is there.
    func x(_ host: NSView, _ text: String) -> CGFloat? {
        let tree = AXTreeSupport.poll(host) { nodes in nodes.contains { $0.names.contains { $0.contains(text) } && $0.frame.height > 0 } }
        return tree.filter { $0.names.contains { $0.contains(text) } && $0.frame.height > 0 }.map(\.frame.minX).min()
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
        // #2403: the status is the list's footer, under the empty line (AX y up), never a row above it
        if let s = said, let e = empty { XCTAssertLessThan(s, e, "under the empty line") }
    }
}
