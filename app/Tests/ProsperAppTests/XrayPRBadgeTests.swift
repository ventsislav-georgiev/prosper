import ProsperClipboard
import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2051: the PRs tab's per-row status badges and Copy repo#N. The meta is untrusted (any program in the session can push
/// it): each status key is read on its own, a wrong type or unknown string drops that key only, threads is clamped; an
/// absent key shows nothing. Offscreen only: the copy goes to Pasteboard.swift's XCTest pasteboard, the one hosted view
/// sits in a never-shown window. No dch runs.
@MainActor
final class XrayPRBadgeTests: XCTestCase {
    static let base = #""url":"https://github.com/acme/repo/pull/12","repo":"acme/repo","num":12,"title":"Fix it""#

    func meta(_ item: String) throws -> DchSessionMeta {
        let json = #"{"prs":{"open":[{"# + Self.base + item + "}]}}"
        return try XCTUnwrap(DchSessionMeta(json: try JSONSerialization.jsonObject(with: Data(json.utf8))), json)
    }

    func pr(_ item: String) throws -> DchSessionMeta.PR {
        let m = try meta(item)
        XCTAssertEqual(m.openPRs.count, 1, item)
        return try XCTUnwrap(m.openPRs.first, item)
    }

    /// Red at TIP (PR has no status fields). Every key the kit's dch-bridge sends, each known value. Mutants 2051-ci-unread,
    /// 2051-review-unread, 2051-draft-unread, 2051-conflict-unread, 2051-automerge-unread fail here.
    func testParsesEveryStatusKey() throws {
        let p = try pr(#","ci":"fail","review":"changes_requested","threads":2,"draft":true,"mergeable":"conflict","autoMerge":true"#)
        XCTAssertEqual(p.ci, .fail)
        XCTAssertEqual(p.review, .changesRequested)
        XCTAssertEqual(p.threads, 2)
        XCTAssertTrue(p.draft)
        XCTAssertTrue(p.conflict)
        XCTAssertTrue(p.autoMerge)
        XCTAssertEqual(p.num, 12, "the old keys still read")
        for (v, want) in [("pass", DchSessionMeta.PR.CI.pass), ("fail", .fail), ("pending", .pending)] {
            XCTAssertEqual(try pr(#","ci":""# + v + #"""#).ci, want, v)
        }
        for (v, want) in [("approved", DchSessionMeta.PR.Review.approved), ("changes_requested", .changesRequested), ("required", .required)] {
            XCTAssertEqual(try pr(#","review":""# + v + #"""#).review, want, v)
        }
    }

    /// Red at TIP. Absent keys: unknown (nil, false), never passing or no threads. Mutant 2051-draft-any-number (draft read
    /// as any NSNumber's boolValue) fails on `"draft":1`; 2051-conflict-any-string fails on `"mergeable":"clean"`.
    func testAbsentWrongTypeAndUnknownStringDropOnlyThatKey() throws {
        let none = try pr("")
        XCTAssertTrue(none.ci == nil && none.review == nil && none.threads == nil, "absent: unknown")
        XCTAssertFalse(none.draft || none.conflict || none.autoMerge)
        let bad = try pr(#","ci":1,"review":"maybe","threads":"2","draft":1,"mergeable":"clean","autoMerge":"true""#)
        XCTAssertTrue(bad.ci == nil, "a number is not a CI state")
        XCTAssertTrue(bad.review == nil, "an unknown review string drops")
        XCTAssertTrue(bad.threads == nil, "a string is not a count")
        XCTAssertFalse(bad.draft, "1 is not true")
        XCTAssertFalse(bad.conflict, "only \"conflict\" is a conflict")
        XCTAssertFalse(bad.autoMerge, "a string is not true")
        XCTAssertEqual(bad.url, "https://github.com/acme/repo/pull/12", "the rest of the item stays")
        XCTAssertEqual(bad.title, "Fix it")
        let mixed = try pr(#","ci":"PASS","review":"approved","threads":true,"draft":false,"autoMerge":1"#)
        XCTAssertTrue(mixed.ci == nil, "case matters: an unknown string")
        XCTAssertEqual(mixed.review, .approved, "a bad sibling does not drop a good key")
        XCTAssertTrue(mixed.threads == nil, "a bool is not a count")
        XCTAssertFalse(mixed.draft || mixed.autoMerge)
        XCTAssertEqual(XrayPRBadge.of(bad), [], "nothing known: no badge")
    }

    /// Red at TIP. Mutant 2051-threads-unclamped (no upper bound) fails on the huge count.
    func testThreadsIsBounded() throws {
        XCTAssertEqual(try pr(#","threads":0"#).threads, 0)
        XCTAssertEqual(try pr(#","threads":9999"#).threads, 9999)
        XCTAssertEqual(try pr(#","threads":10000000000"#).threads, DchSessionMeta.PR.maxThreads)
        XCTAssertEqual(try pr(#","threads":-3"#).threads, 0, "negative: none")
        XCTAssertTrue(try pr(#","threads":2.5"#).threads == nil, "a fraction drops")
    }

    /// Red at TIP. Operator 2026-11-30: every known state shows, green, red or neutral. Mutants 2051-ci-pass-neutral,
    /// 2051-ci-fail-neutral, 2051-ci-pending-bad, 2051-approved-neutral, 2051-changes-neutral, 2051-required-good,
    /// 2051-conflict-neutral, 2051-threads-zero-shown fail here.
    func testBadgeWordsAndToneForEveryState() {
        typealias PR = DchSessionMeta.PR
        func badges(_ edit: (inout PR) -> Void) -> [XrayPRBadge] {
            var p = PR(url: "", repo: "acme/repo", num: 1, title: "")
            edit(&p)
            return XrayPRBadge.of(p)
        }
        let cases: [(String, (inout PR) -> Void, String, XrayPRBadge.Tone)] = [
            ("ci pass", { $0.ci = .pass }, "CI passing", .good),
            ("ci fail", { $0.ci = .fail }, "CI failing", .bad),
            ("ci pending", { $0.ci = .pending }, "CI pending", .neutral),
            ("approved", { $0.review = .approved }, "approved", .good),
            ("changes", { $0.review = .changesRequested }, "changes requested", .bad),
            ("required", { $0.review = .required }, "review required", .neutral),
            ("1 thread", { $0.threads = 1 }, "1 unresolved thread", .neutral),
            ("2 threads", { $0.threads = 2 }, "2 unresolved threads", .neutral),
            ("conflict", { $0.conflict = true }, "merge conflict", .bad),
            ("draft", { $0.draft = true }, "draft", .neutral),
            ("auto-merge", { $0.autoMerge = true }, "auto-merge on", .neutral),
        ]
        for (name, edit, words, tone) in cases {
            let b = badges(edit)
            XCTAssertEqual(b.count, 1, name)
            XCTAssertEqual(b.first?.words, words, name)
            XCTAssertEqual(b.first?.tone, tone, name)
            XCTAssertFalse(b.first?.help.isEmpty ?? true, "\(name): has help")
            XCTAssertFalse(b.first?.symbol.isEmpty ?? true, "\(name): has a symbol")
        }
        XCTAssertEqual(badges { _ in }, [], "unknown: nothing")
        XCTAssertEqual(badges { $0.threads = 0 }, [], "0 threads: nothing")
        let all = badges {
            $0.ci = .fail; $0.review = .approved; $0.threads = 3; $0.conflict = true; $0.draft = true; $0.autoMerge = true
        }
        XCTAssertEqual(all.map(\.words), ["CI failing", "approved", "3 unresolved threads", "merge conflict", "draft", "auto-merge on"],
                       "the fixed order")
    }

    /// Red at TIP. The row's AX label reads the badges in words after what a click does; no badge: TIP's label exactly.
    /// Mutant 2051-ax-no-badges fails here; 2051-row-no-badges (the row built without them) too.
    func testRowLabelReadsTheBadges() throws {
        var s = XrayBottomPaneTests.session()
        s.meta = try meta(#","ci":"fail","threads":2"#)
        let line = try XCTUnwrap(XrayBottomPRs(s).lines?.first)
        XCTAssertEqual(line.openLabel, "Open repo#12 in the browser, CI failing, 2 unresolved threads")
        s.meta = try meta(#","ci":"pass","review":"approved""#)
        XCTAssertEqual(XrayBottomPRs(s).lines?.first?.openLabel, "Open repo#12 in the browser, CI passing, approved")
        s.meta = try meta("")
        XCTAssertEqual(XrayBottomPRs(s).lines?.first?.openLabel, "Open repo#12 in the browser")
        XCTAssertEqual(XrayBottomPRs(s).lines?.first?.badges, [])
    }

    /// Red at TIP. A status change is a change of the row (the Equatable body re-runs); the same status is equal.
    func testStatusIsPartOfTheRowsEquality() throws {
        var a = XrayBottomPaneTests.session(), b = a
        a.meta = try meta(#","ci":"pending""#)
        b.meta = try meta(#","ci":"fail""#)
        XCTAssertFalse(XrayBottomPRs(a) == XrayBottomPRs(b))
        XCTAssertTrue(XrayBottomPRs(a) == XrayBottomPRs(a))
        XCTAssertNotEqual(try pr(#","ci":"pending""#), try pr(#","ci":"fail""#), "PR stays Equatable on its status")
    }

    /// Red at TIP. Copy repo#N: owner/repo only when `repo` holds it; from the URL when it is clickable; a repo that is not a
    /// GitHub name (a newline would run in a terminal) or a row with no num: no copy item. Mutants 2051-copy-no-num-guard
    /// and 2051-copy-any-repo fail here.
    func testCopyTextAndTheNoNumberRow() {
        typealias PR = DchSessionMeta.PR
        XCTAssertEqual(PR(url: "https://github.com/acme/prosper/pull/2051", repo: "acme/prosper", num: 2051, title: "").copyText, "acme/prosper#2051")
        XCTAssertEqual(PR(url: "https://github.com/acme/prosper/pull/2051", repo: "prosper", num: 2051, title: "").copyText, "prosper#2051")
        XCTAssertEqual(PR(url: "", repo: "prosper", num: 7, title: "").copyText, "prosper#7")
        XCTAssertEqual(PR(url: "", repo: "acme/prosper", num: 7, title: "").copyText, "acme/prosper#7")
        XCTAssertTrue(PR(url: "https://github.com/acme/prosper/pull/2051", repo: "prosper", num: nil, title: "").copyText == nil, "no num")
        XCTAssertTrue(PR(url: "", repo: "prosper", num: nil, title: "").copyText == nil, "no num")
        for bad in ["", "a\nb", "a b", "a/b/c", "../x", String(repeating: "a", count: 101), String(repeating: "o", count: 40) + "/r"] {
            XCTAssertTrue(PR(url: "", repo: bad, num: 1, title: "").copyText == nil, "\(bad.debugDescription): not a repo name")
        }
        var s = XrayBottomPaneTests.session()
        XCTAssertEqual(XrayBottomPRs(s).lines?.map(\.copy), ["acme/repo#12", "acme/repo#7"])
        s.meta = DchSessionMeta(openPRs: [PR(url: "", repo: "prosper", num: nil, title: "")])
        XCTAssertEqual(XrayBottomPRs(s).lines?.count, 0, "no num and no URL: no row at all (label is nil)")
        s.meta = DchSessionMeta(openPRs: [PR(url: "https://github.com/acme/prosper/pull/5", repo: "prosper", num: nil, title: "")])
        XCTAssertEqual(XrayBottomPRs(s).lines?.count, 1)
        XCTAssertTrue(XrayBottomPRs(s).lines?.first?.copy == nil, "a row with no num gets no copy item")
    }

    /// Red at TIP (no XrayBottomList.copy). The copy goes through Pasteboard.swift: under XCTest its private pasteboard,
    /// never the user's. Mutant 2051-copy-no-clear (setString without clearContents) fails here.
    func testCopyWritesTheTestPasteboard() {
        XCTAssertFalse(Pasteboard.general === NSPasteboard.general, "the private XCTest pasteboard")
        Pasteboard.general.clearContents()
        Pasteboard.general.setData(Data([1, 2]), forType: .png)
        XrayBottomList.copy("prosper#2051")
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "prosper#2051")
        XCTAssertTrue(Pasteboard.general.data(forType: .png) == nil, "the clip is replaced, not added to")
    }

    /// #2300: the #2051 status keys now reach the phone under dch's own names (true flags as JSON true, the conflict as
    /// "mergeable":"conflict"); without them the wire is the plain one.
    func testRelayWireCarriesTheStatusKeys() {
        func wire(_ item: String) -> String {
            let json = #"[{"name":"a","meta_epoch":3,"meta":{"prs":{"open":[{"# + Self.base + item + #"}],"merged":1}}}]"#
            let rows = DchCommand.parseListJSON(Data(json.utf8))
            XCTAssertEqual(rows.count, 1)
            guard let r = rows.first, let d = try? JSONSerialization.data(withJSONObject: r.metaWire, options: [.sortedKeys]) else { return "" }
            return String(decoding: d, as: UTF8.self)
        }
        let plain = wire("")
        XCTAssertFalse(plain.isEmpty)
        let full = wire(#","ci":"fail","review":"approved","threads":4,"draft":true,"mergeable":"conflict","autoMerge":true"#)
        XCTAssertTrue(full.contains(#"{"autoMerge":true,"ci":"fail","draft":true,"mergeable":"conflict","num":12,"repo":"acme\/repo","review":"approved","threads":4,"#), full)
        XCTAssertFalse(plain.contains("ci") || plain.contains("draft"), plain)
    }

    /// #2266. Red at base. The kit 0.4.5 counts parse; each on its own: a negative, fraction, string or bool drops that key
    /// only; absent: nil; capped like threads.
    func testParsesTheApprovalAndCommentCounts() throws {
        let p = try pr(#","threads":2,"approvals":2,"comments":5,"threads_total":4"#)
        XCTAssertEqual(p.approvals, 2)
        XCTAssertEqual(p.comments, 5)
        XCTAssertEqual(p.threadsTotal, 4)
        XCTAssertEqual(p.threads, 2)
        let none = try pr("")
        XCTAssertTrue(none.approvals == nil && none.comments == nil && none.threadsTotal == nil, "an older kit: unknown")
        for junk in ["-1", "1.5", #""3""#, "true", "null", "[1]"] {
            let j = try pr(#","approvals":\#(junk),"comments":\#(junk),"threads_total":\#(junk),"ci":"pass""#)
            XCTAssertTrue(j.approvals == nil && j.comments == nil && j.threadsTotal == nil, junk)
            XCTAssertEqual(j.ci, .pass, "\(junk): a bad count drops only itself")
        }
        let zero = try pr(#","approvals":0,"comments":0,"threads_total":0"#)
        XCTAssertTrue(zero.approvals == 0 && zero.comments == 0 && zero.threadsTotal == 0, "0 is known")
        XCTAssertEqual(try pr(#","comments":10000000000"#).comments, DchSessionMeta.PR.maxThreads)
    }

    /// #2289. Approvers decode: valid logins kept in order, junk entries dropped one by one, capped at 20, absent or
    /// malformed key = no names, and the rest of the PR still decodes.
    func testParsesTheApprovers() throws {
        XCTAssertEqual(try pr(#","approvals":2,"approvers":["alice","Bob-2"]"#).approvers, ["alice", "Bob-2"])
        let none = try pr(#","approvals":2"#)
        XCTAssertEqual(none.approvers, [])
        XCTAssertEqual(none.approvals, 2)
        for junk in ["null", "5", #""alice""#, "{}", "true"] {
            let j = try pr(#","approvals":2,"approvers":\#(junk),"ci":"pass""#)
            XCTAssertTrue(j.approvers.isEmpty && j.approvals == 2 && j.ci == .pass, junk)
        }
        let mixed = try pr(#","approvers":["ok",1,null,"","a b","a_b","a/b","x\ny","é","-lead","trail-","a--b","[bot]","-x[bot]",["n"],"\#(String(repeating: "a", count: 40))","\#(String(repeating: "a", count: 39))"]"#)
        XCTAssertEqual(mixed.approvers, ["ok", String(repeating: "a", count: 39)])
        // #2312: an App login keeps its [bot] suffix; the hyphen rules and the 39-char cap apply to the name before it.
        let apps = try pr(#","approvers":["renovate[bot]","a-b[bot]","acme-bot[bot]","[bot]","x[bot]y","a[bot][bot]","\#(String(repeating: "a", count: 40))[bot]"]"#)
        XCTAssertEqual(apps.approvers, ["renovate[bot]", "a-b[bot]", "acme-bot[bot]"])
        let many = (0..<25).map { "\"u\($0)\"" }.joined(separator: ",")
        let capped = try pr(#","approvers":[\#(many)]"#)
        XCTAssertEqual(capped.approvers.count, 20)
        XCTAssertEqual(capped.approvers.last, "u19")
    }

    /// #2289 (mutant list 2289). The login alphabet edges: each class's first and last character is kept, and the ASCII
    /// neighbours just outside each class (: @ [ ` {) are dropped.
    func testApproverLoginAlphabetEdges() throws {
        let good = ["0", "9", "A", "Z", "a", "z"], bad = [":", "@", "[", "`", "{", "/", "_", "-"]
        let q = { (xs: [String]) in xs.map { "\"\($0)\"" }.joined(separator: ",") }
        XCTAssertEqual(try pr(#","approvers":[\#(q(good))]"#).approvers, good)
        XCTAssertEqual(try pr(#","approvers":[\#(q(bad))]"#).approvers, [])
    }

    /// #2289. The approvals tooltip names the approvers when known; the count wording, the stale suffix and the AX label
    /// are unchanged; the badge carries the names from the PR.
    func testApprovalsHelpNamesTheApprovers() {
        typealias PR = DchSessionMeta.PR
        XCTAssertEqual(XrayPRBadge.approvals(2, by: ["alice", "bob"]).help, "2 approvals: alice, bob")
        XCTAssertEqual(XrayPRBadge.approvals(1, by: ["alice"]).help, "1 approval: alice")
        XCTAssertEqual(XrayPRBadge.approvals(2, by: []).help, "2 approvals")
        // #2312: fewer names than the count never reads as the whole list.
        XCTAssertEqual(XrayPRBadge.approvals(3, by: ["alice", "renovate[bot]"]).help, "3 approvals: alice, renovate[bot], +1 more")
        XCTAssertEqual(XrayPRBadge.approvals(2, by: ["alice", "bob"]).words, "2 approvals")
        XCTAssertEqual(XrayPRBadges.help(.approvals(2, by: ["alice", "bob"]), stale: "12 minutes ago"),
                       "2 approvals: alice, bob (status from 12 minutes ago)")
        var p = PR(url: "", repo: "acme/repo", num: 1, title: "")
        p.approvals = 2; p.approvers = ["alice", "bob"]
        XCTAssertEqual(XrayPRBadge.of(p), [.approvals(2, by: ["alice", "bob"])])
        XCTAssertEqual(XrayPRBadge.of(p).first?.slot, .approvals)
    }

    /// #2266. Red at base. Approvals and comments: neutral, only above 0, in the fixed order between review and the
    /// conflict; threads' help says "of N" when the total is known; a stale row's approvals and comments help says the age.
    /// An older kit's row (no new keys) keeps exactly its old badges. Mutants 2266-approvals-at-zero and
    /// 2266-stale-skips-counts fail here.
    func testApprovalAndCommentBadges() throws {
        typealias PR = DchSessionMeta.PR
        var p = PR(url: "", repo: "acme/repo", num: 1, title: "")
        p.ci = .fail; p.review = .approved; p.threads = 2; p.conflict = true; p.draft = true; p.autoMerge = true
        let old = XrayPRBadge.of(p)
        XCTAssertEqual(old, [.ci(.fail), .review(.approved), .threads(2), .conflict, .draft, .autoMerge], "an older kit: as before")
        XCTAssertEqual(old.map(\.words), ["CI failing", "approved", "2 unresolved threads", "merge conflict", "draft", "auto-merge on"])
        XCTAssertEqual(old[2].help, "2 unresolved review threads")
        p.approvals = 2; p.comments = 5; p.threadsTotal = 4
        let all = XrayPRBadge.of(p)
        XCTAssertEqual(all, [.ci(.fail), .review(.approved), .approvals(2), .threads(2, of: 4), .comments(5), .conflict, .draft, .autoMerge])
        XCTAssertEqual(all.map(\.words), ["CI failing", "approved", "2 approvals", "2 unresolved threads", "5 comments",
                                          "merge conflict", "draft", "auto-merge on"])
        XCTAssertEqual(all.map(\.count), [nil, nil, 2, 2, 5, nil, nil, nil])
        XCTAssertEqual(XrayPRBadge.approvals(2).tone, .neutral)
        XCTAssertEqual(XrayPRBadge.comments(5).tone, .neutral)
        p.approvals = 0; p.comments = 0
        XCTAssertEqual(XrayPRBadge.of(p), [.ci(.fail), .review(.approved), .threads(2, of: 4), .conflict, .draft, .autoMerge], "0: nothing")
        p.threadsTotal = 1
        XCTAssertEqual(XrayPRBadge.of(p)[2], .threads(2), "a total below the unresolved count is not shown")

        XCTAssertEqual(XrayPRBadge.approvals(2).help, "2 approvals")
        XCTAssertEqual(XrayPRBadge.approvals(1).help, "1 approval")
        XCTAssertEqual(XrayPRBadge.approvals(1).words, "1 approval")
        XCTAssertEqual(XrayPRBadge.comments(5).help, "5 conversation and inline comments")
        XCTAssertEqual(XrayPRBadge.comments(1).help, "1 conversation or inline comment")
        XCTAssertEqual(XrayPRBadge.comments(1).words, "1 comment")
        XCTAssertEqual(XrayPRBadge.threads(2, of: 4).help, "2 of 4 review threads unresolved")
        XCTAssertEqual(XrayPRBadge.threads(1, of: 1).help, "1 of 1 review thread unresolved")
        let age = "12 minutes ago"
        XCTAssertEqual(XrayPRBadges.help(.approvals(2), stale: age), "2 approvals (status from 12 minutes ago)")
        XCTAssertEqual(XrayPRBadges.help(.comments(5), stale: age), "5 conversation and inline comments (status from 12 minutes ago)")
        XCTAssertEqual(XrayPRBadges.help(.approvals(2), stale: nil), "2 approvals", "fresh")
        XCTAssertEqual(XrayPRBadges.tone(.approvals(2), dim: true), .neutral)
        for b in [XrayPRBadge.approvals(1), .comments(1)] {
            XCTAssertNotNil(NSImage(systemSymbolName: b.symbol, accessibilityDescription: nil), "\(b.symbol): an SF Symbol")
        }

        var s = XrayBottomPaneTests.session()
        s.meta = try meta(#","ci":"pass","review":"approved","approvals":2,"threads":2,"threads_total":4,"comments":5"#)
        XCTAssertEqual(XrayBottomPRs(s).lines?.first?.openLabel,
                       "Open repo#12 in the browser, CI passing, approved, 2 approvals, 2 unresolved threads, 5 comments")
    }

    /// #2266. Red at base. The relay passes the three counts to the phone only when known; an older kit's wire is as before.
    /// Mutant 2266-relay-drops-comments fails here.
    func testRelayCarriesTheCounts() throws {
        func open(_ item: String) -> [String: Any] {
            let json = #"[{"name":"a","meta_epoch":3,"meta":{"prs":{"open":[{"# + Self.base + item + #"}]}}}]"#
            let r = DchCommand.parseListJSON(Data(json.utf8)).first
            return (((r?.metaWire["meta"] as? [String: Any])?["prs"] as? [String: Any])?["open"] as? [[String: Any]])?.first ?? [:]
        }
        let full = open(#","approvals":2,"comments":5,"threads_total":4,"threads":2"#)
        XCTAssertEqual(full["approvals"] as? Int, 2)
        XCTAssertEqual(full["comments"] as? Int, 5)
        XCTAssertEqual(full["threads_total"] as? Int, 4)
        XCTAssertEqual(Set(full.keys), ["url", "repo", "title", "num", "approvals", "comments", "threads_total", "threads"])
        XCTAssertEqual(Set(open("").keys), ["url", "repo", "title", "num"], "absent: no key")
        XCTAssertEqual(Set(open(#","approvals":-1,"comments":"5","threads_total":1.5"#).keys), ["url", "repo", "title", "num"], "junk: no key")
        XCTAssertEqual(open(#","comments":0"#)["comments"] as? Int, 0, "0 is known and goes out")
    }

    /// Red at TIP. The badge inks are worked out once per surface (a memo), never per row or draw; neutral is the row's
    /// secondary ink. Mutant 2051-ink-memo-off (no memo) fails the count.
    func testBadgeInkIsMemoized() {
        _ = XrayInk.statusInk(.good)
        let n = XrayInk.statusResolves
        for _ in 0..<50 { _ = XrayInk.statusInk(.good); _ = XrayInk.statusInk(.bad) }
        XCTAssertEqual(XrayInk.statusResolves, n, "no re-check on an unchanged surface")
        XCTAssertEqual(XrayInk.statusInk(.neutral), XrayInk.textSecondary)
        XCTAssertNotEqual(XrayInk.statusInk(.good), XrayInk.statusInk(.bad))
    }

    /// Red at TIP. Drawn in a never-shown window (no opener: the plain line): the badges are read in words with the row.
    func testDrawnRowReadsTheBadges() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        var s = XrayBottomPaneTests.session()
        s.meta = try meta(#","ci":"fail","mergeable":"conflict""#)
        let (win, host) = AXTreeSupport.hosted(XrayBottomPRs(s), CGSize(width: 480, height: 200))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        let t = AXTreeSupport.poll(host) { $0.contains { $0.names.contains { $0.contains("CI failing") } } }
        XCTAssertTrue(t.contains { $0.names.contains { $0.contains("CI failing") } }, "\(t.map(\.names))")
        XCTAssertTrue(t.contains { $0.names.contains { $0.contains("merge conflict") } }, "\(t.map(\.names))")
    }

    /// #2265: a dimmed (#2229 stale) CI or review badge's help says its status is old; every other badge, or a fresh row,
    /// keeps its own help. Mutant 2265-no-stale-suffix fails here.
    func testStaleBadgeHelpSaysTheAge() {
        let age = "12 minutes ago"
        XCTAssertEqual(XrayPRBadges.help(.ci(.pass), stale: age), "CI checks passed (status from 12 minutes ago)")
        XCTAssertEqual(XrayPRBadges.help(.review(.changesRequested), stale: age), "Changes requested (status from 12 minutes ago)")
        XCTAssertEqual(XrayPRBadges.help(.threads(2), stale: age), "2 unresolved review threads", "not from the status read")
        XCTAssertEqual(XrayPRBadges.help(.conflict, stale: age), "Merge conflict with the base branch")
        XCTAssertEqual(XrayPRBadges.help(.ci(.pass), stale: nil), "CI checks passed", "fresh")
    }

    /// #2288 (operator: "a bit of alignment" on the PRs tab). Two rows with different badge sets put each kind in the
    /// same column, an absent kind an empty one; threads keeps its own column between approvals and comments, and
    /// conflict, draft and auto-merge share the last, so the columns read in `of`'s (the AX label's) order.
    func testBadgesFillFixedColumns() {
        typealias S = XrayPRBadge.Slot
        XCTAssertEqual(S.allCases, [.ci, .review, .approvals, .threads, .comments, .state])
        let a = XrayPRBadge.columns([.ci(.pass), .review(.approved), .approvals(1), .comments(15)])
        let b = XrayPRBadge.columns([.ci(.pending), .review(.required), .approvals(1), .comments(2), .autoMerge])
        XCTAssertEqual(a, [[.ci(.pass)], [.review(.approved)], [.approvals(1)], [], [.comments(15)], []])
        XCTAssertEqual(b, [[.ci(.pending)], [.review(.required)], [.approvals(1)], [], [.comments(2)], [.autoMerge]])
        XCTAssertEqual(XrayPRBadge.columns([.comments(98)]), [[], [], [], [], [.comments(98)], []], "alone: still its column")
        XCTAssertEqual(XrayPRBadge.columns([]), [[], [], [], [], [], []])
        let all: [XrayPRBadge] = [.ci(.fail), .review(.approved), .approvals(2), .threads(2, of: 4), .comments(5), .conflict, .draft, .autoMerge]
        XCTAssertEqual(XrayPRBadge.columns(all), [[.ci(.fail)], [.review(.approved)], [.approvals(2)], [.threads(2, of: 4)],
                                                  [.comments(5)], [.conflict, .draft, .autoMerge]])
        XCTAssertEqual(XrayPRBadge.columns(all).flatMap { $0 }, all, "the columns keep of's order")
        for s in S.allCases { XCTAssertTrue(s.samples.allSatisfy { $0.slot == s }, "\(s)") }
    }

    /// #2288: drawn, two rows' badges of a kind start at the same x whatever else the rows show (1- vs 2-digit counts,
    /// a missing review, an extra auto-merge). Hosted in a never-shown window; read through each badge's tooltip.
    func testDrawnColumnsLineUp() throws {
        _ = ThemeStore.shared
        func xs(_ badges: [XrayPRBadge]) throws -> [String: CGFloat] {
            let line = XrayBottomLine(id: "0 r#1", title: "r#1", badges: badges)
            let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "arrow.triangle.pull", lines: [line], empty: "", unknown: ""),
                                                   CGSize(width: 480, height: 120))
            defer { win.contentView = nil; win.close() }
            XCTAssertFalse(win.isVisible, "never shown")
            host.layoutSubtreeIfNeeded()
            return try firstX(host, y: sz(XrayText.pad) + sz(XrayText.rowHeight) / 2)
        }
        let a = try xs([.ci(.pass), .review(.approved), .approvals(1), .comments(15)])
        let b = try xs([.ci(.pending), .approvals(1), .comments(2), .autoMerge])
        XCTAssertEqual(a["1 approval"], b["1 approval"], "\(a) \(b)")
        XCTAssertNotNil(a["1 approval"])
        XCTAssertEqual(a["CI checks passed"], b["CI checks are running"], "\(a) \(b)")
        XCTAssertEqual(a["15 conversation and inline comments"], b["2 conversation and inline comments"], "\(a) \(b)")
    }

    /// #2309: an off row's mark help with the shared model (gh unknown or found), or gh missing on this Mac.
    static let markTips: Set<String> = [XrayAutoMergeMark.off.help, XrayAutoMergeItem.installText]

    /// #2309 (red before it: no mark). Drawn, a row with a pullURL ends in its auto-merge mark, a PR row with none in an
    /// empty column of the same width, so the CI column and the mark still line up across the three; the on row's
    /// auto-merge shows in the mark only, not in the state column too. Hosted in a never-shown window, with an opener.
    func testAutoMergeColumnLinesUp() throws {
        _ = ThemeStore.shared
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.openURL = { _ in }
        let lines = [XrayBottomLine(id: "0 r#1", title: "r#1", url: URL(string: "https://github.com/example/r/pull/1"), badges: [.ci(.pass)]),
                     XrayBottomLine(id: "1 r#2", title: "r#2", badges: [.ci(.fail), .review(.approved)]),
                     XrayBottomLine(id: "2 r#3", title: "r#3", url: URL(string: "https://github.com/example/r/pull/3"), badges: [.ci(.pending), .autoMerge])]
        let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "arrow.triangle.pull", lines: lines, empty: "", unknown: "")
            .environment(\.xrayBottomOpen, XrayBottomOpener(panel: p)), CGSize(width: 480, height: 160))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        host.layoutSubtreeIfNeeded()
        let row = sz(XrayText.rowHeight)
        let r = try (0..<3).map { try firstX(host, y: sz(XrayText.pad) + row * (CGFloat($0) + 0.5)) }
        XCTAssertNotNil(r[0]["CI checks passed"], "\(r)")
        XCTAssertEqual(r[0]["CI checks passed"], r[1]["CI checks failed"], "\(r)")
        XCTAssertEqual(r[0]["CI checks passed"], r[2]["CI checks are running"], "\(r)")
        let mark = { (d: [String: CGFloat]) in d.filter { $0.key.hasPrefix("Auto-merge") || $0.key.hasPrefix("Install") }.values.min() }
        XCTAssertNotNil(mark(r[0]), "\(r[0])")
        XCTAssertEqual(mark(r[0]), mark(r[2]), "\(r)")
        XCTAssertNil(mark(r[1]), "no pullURL: an empty column")
        XCTAssertNil(r[2][XrayPRBadge.autoMerge.help], "the mark only, not the state column too: \(r[2])")
        XCTAssertTrue(r[2].keys.contains { $0.hasPrefix("Auto-merge is on") }, "\(r[2])")
    }

    /// #2336 (operator: the left columns "follow where the title's truncation ends"). Drawn PR rows with short and long
    /// titles and full, CI-only, comments-only and no badges: every column (and the #2309 mark) starts at the same x in
    /// every row, at two drawer widths and two UI scales, and the badge block hugs the row's trailing edge. Read through
    /// each badge's tooltip; hosted in a never-shown window, with an opener (the XrayPRRow path).
    func testColumnsLineUpAtEveryWidthAndScale() throws {
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        let long = "fix(dev): pin the std modules the dev image needs, so a stale cache never breaks the nightly build again"
        let full: [XrayPRBadge] = [.ci(.pass), .review(.approved), .approvals(1), .threads(2, of: 4), .comments(15), .conflict]
        let rows: [(title: String, detail: String, badges: [XrayPRBadge])] = [
            ("r#1", "short", full),
            ("example-billing-gateway#1230", long, [.ci(.pending), .review(.required), .approvals(3), .threads(1), .comments(4), .draft]),
            ("web-shop#23231", long, [.ci(.pass)]),
            ("r#4", "short", [.comments(2)]),
            ("ui-kits#11740", long, [.ci(.pending), .review(.approved), .comments(1), .conflict]),
            ("web-shop#24148", long, []),
            ("r#7", "short", [.review(.required), .threads(3), .draft]),
        ]
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.openURL = { _ in }
        let lines = rows.enumerated().map { i, r in
            XrayBottomLine(id: "\(i) \(r.title)", title: r.title, detail: r.detail,
                           url: URL(string: "https://github.com/example/r/pull/\(i + 1)"), badges: r.badges)
        }
        for scale in [1.0, 1.3] as [CGFloat] {
            ThemeRuntime.scale = scale
            for width in [460, 720] as [CGFloat] {
                let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "arrow.triangle.pull", lines: lines, empty: "", unknown: "")
                    .environment(\.xrayBottomOpen, XrayBottomOpener(panel: p)), CGSize(width: width, height: sz(XrayText.rowHeight) * 8 + sz(40)))
                defer { win.contentView = nil; win.close() }
                XCTAssertFalse(win.isVisible, "never shown")
                host.layoutSubtreeIfNeeded()
                let at = "scale \(scale) width \(width)"
                var cols: [String: [CGFloat]] = [:]
                var marks: [CGFloat] = []
                for (i, r) in rows.enumerated() {
                    let s = try spans(host, y: sz(XrayText.pad) + sz(XrayText.rowHeight) * (CGFloat(i) + 0.5))
                    for b in r.badges {
                        let v = try XCTUnwrap(s[XrayPRBadges.help(b, stale: nil)], "\(at) row \(i) \(b): \(s)")
                        // the hover area is the drawn glyph, so a symbol-only kind (its symbols differ in width) is
                        // compared per symbol; each one is in a short- and a long-title row
                        cols[b.count == nil ? "\(b.slot) \(b.symbol)" : "\(b.slot)", default: []].append(v.lowerBound)
                    }
                    let mark = s.filter { $0.key.hasPrefix("Auto-merge") || $0.key.hasPrefix("Install") }.values.map(\.lowerBound).min()
                    marks.append(try XCTUnwrap(mark, "\(at) row \(i): \(s)"))
                }
                XCTAssertEqual(Set(cols.keys.map { $0.split(separator: " ")[0] }), ["ci", "review", "approvals", "threads", "comments", "state"], at)
                for (slot, xs) in cols {
                    XCTAssertGreaterThanOrEqual(xs.count, 2, "\(at): \(slot)")
                    XCTAssertLessThanOrEqual(xs.max()! - xs.min()!, 1, "\(at): \(slot) column x per row \(xs)")
                }
                XCTAssertLessThanOrEqual(marks.max()! - marks.min()!, 1, "\(at): mark x per row \(marks)")
                XCTAssertGreaterThan(marks[0], width - sz(40), "\(at): the block hugs the trailing edge \(marks)")
            }
        }
    }

    /// The drawn row at 1-point steps: each badge's tooltip (its help) as first and last x.
    private func extents(_ badges: [XrayPRBadge]) throws -> [String: ClosedRange<CGFloat>] {
        let line = XrayBottomLine(id: "0 r#1", title: "r#1", badges: badges)
        let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "arrow.triangle.pull", lines: [line], empty: "", unknown: ""),
                                               CGSize(width: 480, height: 120))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        host.layoutSubtreeIfNeeded()
        return try spans(host, y: sz(XrayText.pad) + sz(XrayText.rowHeight) / 2)
    }

    /// #2288: a symbol sits centred in the width of its column's widest one (the hidden samples in each badge): the three
    /// CI and the three state symbols have one hover centre, and the first sample of a column is its widest, which is what the
    /// empty-column template is sized to. Read off the hover areas of one-badge rows.
    func testSymbolsCentreInTheirColumn() throws {
        _ = ThemeStore.shared
        for slot in [XrayPRBadge.Slot.ci, .state] {
            let spans = try slot.samples.map { b -> ClosedRange<CGFloat> in
                let row = try extents((slot == .ci ? [] : [XrayPRBadge.ci(.pass)]) + [b])
                return try XCTUnwrap(row[XrayPRBadges.help(b, stale: nil)], "\(slot) \(b): \(row.keys)")
            }
            let mid = spans.map { ($0.lowerBound + $0.upperBound) / 2 }
            let width = spans.map { $0.upperBound - $0.lowerBound }
            XCTAssertGreaterThan(width[0], 4, "\(slot)")
            for (m, w) in zip(mid, width) {
                XCTAssertEqual(m, mid[0], accuracy: 1, "\(slot): centres \(mid)")
                XCTAssertLessThanOrEqual(w, width[0] + 1, "\(slot): the first sample is the widest: \(width)")
            }
        }
    }

    /// #2288: an empty column keeps the width a badge of its kind takes (a symbol and "000" for a counted kind, two symbols
    /// for the state column): the first column starts at the same x whether the others hold a badge or not.
    func testEmptyColumnsKeepTheirWidth() throws {
        _ = ThemeStore.shared
        func left(_ badges: [XrayPRBadge]) throws -> CGFloat { try XCTUnwrap(extents(badges).values.map(\.lowerBound).min(), "\(badges)") }
        let base = try left([.ci(.pass), .comments(5)])
        for (name, row) in [("approvals", [XrayPRBadge.ci(.pass), .approvals(1), .comments(5)]),
                            ("threads", [.ci(.pass), .threads(1, of: 2), .comments(5)]),
                            ("one state", [.ci(.pass), .comments(5), .autoMerge]),
                            ("two states", [.ci(.pass), .comments(5), .conflict, .draft])] {
            XCTAssertEqual(try left(row), base, accuracy: 1, name)
        }
    }

    /// #2288: the hidden templates draw nothing: a row with only a late badge has no ink where the earlier columns are.
    func testEmptyColumnsDrawNothing() throws {
        _ = ThemeStore.shared
        func leftInk(_ badges: [XrayPRBadge]) throws -> Int {
            let h = NSHostingView(rootView: XrayPRBadges(badges: badges).foregroundStyle(Color.black).fixedSize())
            h.frame = CGRect(origin: .zero, size: h.fittingSize)
            h.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(h.bitmapImageRepForCachingDisplay(in: h.bounds))
            h.cacheDisplay(in: h.bounds, to: rep)
            for x in 0..<rep.pixelsWide {
                for y in 0..<rep.pixelsHigh where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { return x }
            }
            return rep.pixelsWide
        }
        let alone = try leftInk([.comments(5)])
        let withCI = try leftInk([.ci(.pass), .comments(5)])
        XCTAssertLessThan(withCI, 4, "the CI badge sits at the left edge")
        XCTAssertGreaterThan(alone, withCI + 8, "nothing drawn in the empty CI, review, approvals and threads columns")
    }

    /// Each tooltip's first x along the row at `y` (2-point steps).
    func firstX(_ host: NSView, y: CGFloat) throws -> [String: CGFloat] { try spans(host, y: y).mapValues(\.lowerBound) }

    /// #2336: each tooltip's first and last x along the row at `y` (1-point steps).
    func spans(_ host: NSView, y: CGFloat) throws -> [String: ClosedRange<CGFloat>] {
        let sel = Selector(("dynamicToolTipStringAtPoint:trackingRect:"))
        let m = try XCTUnwrap(host.perform(Selector(("_dynamicToolTipManager")))?.takeUnretainedValue() as? NSObject, "tooltip manager")
        let f = unsafeBitCast(try XCTUnwrap(class_getMethodImplementation(object_getClass(m), sel)), to: TipAt.self)
        var out: [String: ClosedRange<CGFloat>] = [:]
        for x in stride(from: CGFloat(1), to: host.bounds.width, by: 1) {
            var r = CGRect.zero
            if let s = f(m, sel, CGPoint(x: x, y: y), &r) as String? { out[s] = (out[s]?.lowerBound ?? x)...x }
        }
        return out
    }

    /// SwiftUI's hover tooltip at `p` (the hosting view's points) through its tooltip manager, the one AppKit asks on a
    /// hover: `_dynamicToolTipManager`'s dynamicToolTipStringAtPoint:trackingRect: (SPI; no event, no window shown).
    /// shortcut: private SPI, a probe only; if a later SDK renames it the row fails at the unwrap, then find its successor.
    typealias TipAt = @convention(c) (AnyObject, Selector, CGPoint, UnsafeMutablePointer<CGRect>?) -> NSString?
    func tooltips(_ host: NSView, y: CGFloat) throws -> [String] {
        let sel = Selector(("dynamicToolTipStringAtPoint:trackingRect:"))
        let m = try XCTUnwrap(host.perform(Selector(("_dynamicToolTipManager")))?.takeUnretainedValue() as? NSObject, "tooltip manager")
        let f = unsafeBitCast(try XCTUnwrap(class_getMethodImplementation(object_getClass(m), sel)), to: TipAt.self)
        var out: [String] = []
        for x in stride(from: CGFloat(1), to: host.bounds.width, by: 2) {
            var r = CGRect.zero
            if let s = f(m, sel, CGPoint(x: x, y: y), &r) as String?, s != out.last { out.append(s) }
        }
        return out
    }

    /// #2265 (operator: hovering a badge showed the PR's title). Red at TIP: the row's Button .help won over each badge's
    /// (SwiftUI's outer help covers its whole label). Swept left to right across a hosted, never-shown row with an opener:
    /// the title and repo#N say the PR's title, then each badge its own help (a stale row's CI and review with the age);
    /// the row still reads as one button with the title as its AX help. Mutant 2265-help-on-button fails here.
    func testEachBadgeHoverShowsItsOwnHelp() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.openURL = { _ in }
        let line = XrayBottomLine(id: "0 repo#12", title: "repo#12", detail: "Fix the parser", url: URL(string: "https://github.com/example/repo/pull/12"),
                                  badges: [.ci(.pass), .review(.approved), .threads(2)], stale: "12 minutes ago")
        let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "arrow.triangle.pull", lines: [line], empty: "", unknown: "")
            .environment(\.xrayBottomOpen, XrayBottomOpener(panel: p)), CGSize(width: 480, height: 120))
        defer { win.contentView = nil; win.close() }
        let open12 = "Open repo#12 in the browser, CI passing, approved, 2 unresolved threads"
        let t = AXTreeSupport.poll(host) { $0.contains { $0.reads(open12) } }
        XCTAssertEqual(t.first { $0.reads(open12) }?.help, "Fix the parser", "AX: the title stays the button's help")
        let y = sz(XrayText.pad) + sz(XrayText.rowHeight) / 2   // the row's middle (the hosting view is flipped)
        XCTAssertTrue(host.isFlipped)
        let tips = try tooltips(host, y: y)
        XCTAssertEqual(Array(tips.dropLast()), ["Fix the parser", "CI checks passed (status from 12 minutes ago)",
                                                "Approved (status from 12 minutes ago)", "2 unresolved review threads"])
        XCTAssertTrue(Self.markTips.contains(tips.last ?? ""), "#2309: the auto-merge mark last: \(tips)")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2266. Red at base. The same sweep with the new badges on a stale row: approvals and comments each show their own
    /// help with the age; threads says "of N"; the AX label reads them in badge order.
    func testEachCountBadgeHoverShowsItsOwnHelp() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.openURL = { _ in }
        var pr = DchSessionMeta.PR(url: "https://github.com/example/repo/pull/12", repo: "example/repo", num: 12, title: "Fix the parser")
        pr.ci = .pass; pr.approvals = 2; pr.threads = 2; pr.threadsTotal = 4; pr.comments = 5
        let line = XrayBottomLine(id: "0 repo#12", title: "repo#12", detail: "Fix the parser", url: pr.pullURL,
                                  badges: XrayPRBadge.of(pr), stale: "12 minutes ago")
        let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "arrow.triangle.pull", lines: [line], empty: "", unknown: "")
            .environment(\.xrayBottomOpen, XrayBottomOpener(panel: p)), CGSize(width: 520, height: 120))
        defer { win.contentView = nil; win.close() }
        let open12 = "Open repo#12 in the browser, CI passing, 2 approvals, 2 unresolved threads, 5 comments"
        let t = AXTreeSupport.poll(host) { $0.contains { $0.reads(open12) } }
        XCTAssertTrue(t.contains { $0.reads(open12) }, "\(t.map(\.names))")
        let y = sz(XrayText.pad) + sz(XrayText.rowHeight) / 2
        let tips = try tooltips(host, y: y)
        XCTAssertEqual(Array(tips.dropLast()), ["Fix the parser", "CI checks passed (status from 12 minutes ago)",
                                                "2 approvals (status from 12 minutes ago)", "2 of 4 review threads unresolved",
                                                "5 conversation and inline comments (status from 12 minutes ago)"])
        XCTAssertTrue(Self.markTips.contains(tips.last ?? ""), "#2309: the auto-merge mark last: \(tips)")
        XCTAssertFalse(win.isVisible, "never shown")
    }
}
