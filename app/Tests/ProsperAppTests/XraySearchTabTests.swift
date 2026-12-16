import XCTest
@testable import ProsperEngineKernel
@testable import ProsperApp
@testable import ProsperDCH

/// #1355 (#1346 P7): X-ray's Search tab runs `dch --xray <n> --search <text> --json` on Return through the
/// XrayPanels.run seam, for a local name or a remote "host:name"; never on a timer. A fake runner answers by form; the
/// clock is injected and the ticks are called by hand. No dch, no process, no window shown, no key posted.
@MainActor
final class XraySearchTabTests: XCTestCase {

    typealias Answer = (status: Int32, out: Data)
    nonisolated static let base = XrayPanelTasksTests.now
    nonisolated static let ok: Answer = (0, XrayPanelTasksTests.tasksOut)
    nonisolated static let mem: Answer = (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory))

    /// dch's one object with `n` hits, newest first (README "Search" JSON shape).
    nonisolated static func hits(_ n: Int, more: Bool = false, partial: Bool = false, why: String? = nil,
                                 snippet: String = "fix the login test") -> Answer {
        let rows: [[String: Any]] = (0..<n).map { i in
            ["chapter": "f3a41c:\(i)", "offset": i, "at": 1_794_304_860 - i, "who": i % 2 == 0 ? "user" : "assistant",
             "tool": NSNull(), "snippet": "\(snippet) \(i)"]
        }
        let o: [String: Any] = ["schema": 1, "session": "api", "session_id": "0b1f6a52-4c1e-4d7a-9a51-2f6d8c3e7a10",
                                "corpus": "claude", "text": "login", "hits": rows, "more": more, "partial": partial,
                                "why": why ?? NSNull(), "bytes": 1024]
        return (0, (try? JSONSerialization.data(withJSONObject: o)) ?? Data())
    }

    /// The fake dch: records each argv; Tasks and Memory answer at once, a search by its text (default: 3 hits). The
    /// text "slow" waits until its read is cancelled (at most 10 s), counts that, then answers 7 hits.
    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[String]] = []
        private var _stdins: [String?] = []   // #1410: XrayPanels.stdin per call, nil when none was bound
        private var _answers: [String: Answer] = [:]
        private var _cancelled = 0
        var calls: [[String]] { lock.withLock { _calls } }
        var searches: [[String]] { calls.filter { $0.contains("--search") } }
        var searchStdins: [String?] { lock.withLock { zip(_calls, _stdins).filter { $0.0.contains("--search") }.map { $0.1 } } }
        var cancelled: Int { lock.withLock { _cancelled } }
        func answer(_ text: String, _ a: Answer) { lock.withLock { _answers[text] = a } }
        var run: XrayPanels.Run {
            { [self] _, args, _ in
                let input = XrayPanels.stdin.get().map { String(decoding: $0, as: UTF8.self) }
                lock.withLock { _calls.append(args); _stdins.append(input) }
                if args.contains("--tasks") { return XraySearchTabTests.ok }
                if args.contains("--memory") { return XraySearchTabTests.mem }
                var text = args.firstIndex(of: "--search").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } ?? ""
                if text == "-", let input, input.hasSuffix("\n") { text = String(input.dropLast()) }   // #1410: dch drops one newline
                if text == "slow" {
                    let end = Date().addingTimeInterval(10)
                    while !Task.isCancelled, Date() < end { try? await Task.sleep(nanoseconds: 1_000_000) }
                    if Task.isCancelled { lock.withLock { _cancelled += 1 } }
                    return XraySearchTabTests.hits(7)
                }
                return lock.withLock { _answers[text] } ?? XraySearchTabTests.hits(3)
            }
        }
    }

    final class Clock { var t = XraySearchTabTests.base }

    static let local = XrayTarget(name: "api", dir: "/tmp/dch-test")
    static let remote = XrayTarget(name: "example-host:api", dir: nil)

    /// An opened panel on the Search tab, shown and live, its clock at `base`.
    func opened(_ target: XrayTarget, _ clock: Clock, _ run: Run) async -> XrayPanelModel {
        let p = XrayPanelModel(target: target, tab: .search)
        p.now = { clock.t }
        p.paneState = { (true, true) }
        p.mtime = { _ in Self.base }
        p.searchable = true
        p.read(dch: "/fake/dch", run: run.run)
        await p.reading?.value
        return p
    }

    func search(_ p: XrayPanelModel, _ text: String) async {
        p.query = text
        p.runSearch()
        await p.reading?.value
    }

    /// Red at TIP: no Search tab, no searchArgs, no runSearch (XrayPanel.swift:15 has four tabs). #1410: a local query
    /// goes on stdin with one newline and never in argv (red with the text in argv); a remote one keeps it in argv.
    func testArgvForALocalSessionAndARemoteOne() async {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 84, 0])   // #1443: stdin needs 1.84.0
        defer { XrayPanels.probed = nil }
        let cases: [(XrayTarget, [String], String?)] = [
            (Self.local, ["--xray", "api", "--search", "-", "--json"], "login test\n"),
            (Self.remote, ["--xray", "example-host:api", "--search", "login test", "--json"], nil)]
        for (target, argv, input) in cases {
            let run = Run(), p = await opened(target, Clock(), run)
            XCTAssertEqual(p.tabs.filter(p.has), [.tasks, .memory, .search], "\(target.name)")
            XCTAssertEqual(p.title(.search), "Search", "no count before a search")
            await search(p, "login test")
            XCTAssertEqual(run.searches, [argv], "\(target.name): one read")
            XCTAssertEqual(run.searchStdins, [input], "\(target.name): stdin")
            XCTAssertEqual(p.search?.hits.count, 3)
            XCTAssertEqual(p.title(.search), "Search 3")
        }
    }

    /// DchCtl.searchOK: under 2 bytes, over 200, or a control character runs nothing and says why; 2 and 200 bytes run.
    func testABadQueryRunsNothingAndSaysWhy() async {
        let run = Run(), p = await opened(Self.local, Clock(), run)
        for bad in ["", "a", String(repeating: "a", count: 201), "ab\u{0007}", "a\u{202E}b"] {
            await search(p, bad)
            XCTAssertEqual(run.searches.count, 0, "\(bad.utf8.count) bytes ran")
            XCTAssertEqual(p.searchNote, XraySearch.badQuery)
        }
        await search(p, "ab")
        await search(p, String(repeating: "a", count: 200))
        XCTAssertEqual(run.searches.count, 2)
        XCTAssertTrue(p.searchNote == nil, "a good query clears the reason")
    }

    /// 60 hits from a host (more than dch's 50) with more and partial: 50 rows, "Search 50+", the footer lines; every
    /// string capped. Red at TIP: no XraySearch.
    func testFiftyHitsAndMoreSayItInTheFooter() async throws {
        let run = Run(), p = await opened(Self.local, Clock(), run)
        run.answer("login", Self.hits(60, more: true, partial: true, why: "time", snippet: String(repeating: "x", count: 1000)))
        await search(p, "login")
        let s = try XCTUnwrap(p.search)
        XCTAssertEqual(s.hits.count, 50, "dch's cap")
        XCTAssertEqual(s.hits.first?.snippet.unicodeScalars.count, XraySearch.snippetCap)
        XCTAssertEqual(p.title(.search), "Search 50+")
        XCTAssertEqual(p.searchFooter, ["the search stopped early: too long"])
        XCTAssertEqual(p.searchInfo, ["the 50 newest are shown"])
        let row = try XCTUnwrap(s.hits.first.map { XraySearchRow($0, now: Self.base) })
        XCTAssertEqual(row.who, "You")
        XCTAssertLessThanOrEqual(row.snippet.count, 240, "drawn through OutsideText")

        run.answer("more", Self.hits(51))
        await search(p, "more")
        XCTAssertEqual(p.search?.hits.count, 50)
        XCTAssertEqual(p.searchFooter, [])
        XCTAssertEqual(p.searchInfo, ["the 50 newest are shown"], "a 51st hit is more even without the key")
        run.answer("few", Self.hits(2))
        await search(p, "few")
        XCTAssertEqual(p.searchFooter, [])
        XCTAssertEqual(p.searchInfo, [])
        XCTAssertEqual(p.search?.hits.last.map { XraySearchRow($0, now: Self.base).who }, "Reply")
    }

    /// Exit 1 (the host's dch does not know --search) and 6 (refused): no Search tab, the strip moves to Tasks, and the
    /// footer there says why (R1355-i1; red at TIP: the tab vanished with no word, no searchGone).
    func testExitOneAndSixGiveNoSearchTab() async {
        for status: Int32 in [1, 6] {
            let run = Run(), p = await opened(Self.remote, Clock(), run)
            run.answer("login", (status, Data("dch: example-host: the host's dch does not know --search\n".utf8)))
            await search(p, "login")
            XCTAssertEqual(p.tabs.filter(p.has), [.tasks, .memory], "exit \(status)")
            XCTAssertEqual(p.tab, .search, "#2182: the shown tab stays")
            XCTAssertTrue(p.tabs.contains(.search), "#2182: the Search tab stays in the strip")
            XCTAssertTrue(p.search == nil)
            XCTAssertEqual(p.searchFooter, [])
            let word = status == 1 ? "This host\u{2019}s dch cannot search" : "Search was refused"
            XCTAssertEqual(p.searchGone, word, "exit \(status)")
            XCTAssertEqual(p.footer.last, word)
            XCTAssertEqual(p.goneFooter.last, word)
        }
    }

    /// #1991 (dch 1.174.0): exit 1 on a panel whose last read was a Codex rollout dch could not read ("compressed",
    /// "corrupt") says that rollout's reason, as dch's stderr does; any other corpus keeps cannotSearch. Red with the
    /// reason dropped.
    func testExitOneOnAnUnreadableCodexRolloutSaysWhy() async {
        for (reason, word) in [("compressed", "No X-ray history for this session: the Codex rollout is compressed"),
                               ("corrupt", "No X-ray history for this session: the Codex rollout is corrupt"),
                               ("ended", XraySearch.cannotSearch)] {
            let run = Run(), p = await opened(Self.remote, Clock(), run)
            p.corpus = XrayChapters.corpus(["schema": 1, "corpus": "none", "reason": reason])
            run.answer("login", (1, Data()))
            await search(p, "login")
            XCTAssertEqual(p.searchGone, word, reason)
        }
    }

    /// R1355-i1: a panel whose only tab was Search: exit 1 leaves no tab and the empty state says why.
    func testExitOneOnAnOnlySearchTabSaysWhyOnTheEmptyState() async {
        let run = Run(), p = await opened(Self.remote, Clock(), run)
        p.tasks = nil
        p.takeMemory(XrayMemory?.none)   // #2259 (R3): a failed read over shown rows keeps them; this row needs Memory with none
        p.takeMemory((2, Data()))
        XCTAssertEqual(p.tabs.filter(p.has), [.search])
        run.answer("login", (1, Data()))
        await search(p, "login")
        XCTAssertEqual(p.tabs.filter(p.has), [])
        XCTAssertEqual(p.searchGone, XraySearch.cannotSearch)
        XCTAssertEqual(p.emptyLines(.search), ["Search unavailable", XraySearch.cannotSearch], "#2182: the Search tab says why")
        XCTAssertEqual(p.emptyLines(.tasks), ["No tasks for this session"])
        XCTAssertEqual(p.emptyLines(.memory), ["Memory unavailable"])
    }

    /// R1355-s1: a tool name with a bidi override, a newline and 150 more scalars, and a snippet with a bidi override, ESC
    /// and a newline: the row holds no bidi or control scalar, who is at most 40 characters, the snippet at most 240, and
    /// spoken is built from the same cleaned strings. Red under the mutants tool-name-raw and snippet-raw.
    func testAHitsToolAndSnippetAreCleanedForTheRow() {
        let tool = "Bash\u{202E}x\n" + String(repeating: "t", count: 150)
        let snippet = "fix \u{202E}the\u{1B}[31m login\ntest " + String(repeating: "s", count: 400)
        let h = XraySearch.Hit(who: "tool", tool: tool, at: nil, snippet: snippet)
        let row = XraySearchRow(h, now: Self.base)
        for s in [row.who, row.snippet, row.spoken] {
            XCTAssertTrue(s.unicodeScalars.allSatisfy { $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) && $0.value != 0x202E },
                          "no bidi or control scalar: \(s.debugDescription)")
        }
        XCTAssertLessThanOrEqual(row.who.count, 40)
        XCTAssertLessThanOrEqual(row.snippet.count, 240)
        XCTAssertTrue(row.who.hasPrefix("Bashx"), row.who)
        XCTAssertTrue(row.snippet.hasPrefix("fix the[31m logintest"), row.snippet)
        XCTAssertEqual(row.spoken, [row.who, row.snippet].joined(separator: ", "))
    }

    /// Exit 4, 7 or a remote -1 keeps the last hits and says "host unreachable"; the next answer clears the line. A
    /// local -1 is a failed search, not an unreachable host. #2259: the same query again (another query clears the hits).
    func testAnUnreachableHostKeepsTheHits() async {
        let run = Run(), p = await opened(Self.remote, Clock(), run)
        await search(p, "login")
        for status: Int32 in [4, 7, -1] {
            run.answer("login", (status, Data()))
            await search(p, "login")
            XCTAssertEqual(p.search?.hits.count, 3, "exit \(status) keeps the hits")
            XCTAssertEqual(p.searchFooter, ["host unreachable"])
            XCTAssertTrue(p.has(.search))
        }
        run.answer("login", Self.hits(3))
        await search(p, "login")
        XCTAssertEqual(p.searchFooter, [])

        let lrun = Run(), lp = await opened(Self.local, Clock(), lrun)
        lrun.answer("login", (-1, Data()))
        await search(lp, "login")
        XCTAssertTrue(lp.search == nil)
        XCTAssertEqual(lp.searchNote, "The search failed")
        XCTAssertEqual(lp.searchFooter, [])
    }

    /// #1407: an over-cap search (local or remote) says so, keeps the tab and the hits empty, never "host unreachable".
    /// Not exit 6's drop: that says the host never answers this form; another text may fit. Red at TIP: no
    /// XrayPanels.overCap (the cap was -1: a remote one kept the hits and said "host unreachable", XraySearch.swift:104).
    func testAnOverCapSearchSaysSoAndKeepsTheTab() async {
        for target in [Self.local, Self.remote] {
            let run = Run(), p = await opened(target, Clock(), run)
            run.answer("login", (XrayPanels.overCap, Data()))
            await search(p, "login")
            XCTAssertEqual(p.searchNote, "The search answer was too large", "\(target.name)")
            XCTAssertTrue(p.search == nil, "the hits are empty")
            XCTAssertTrue(p.has(.search))
            XCTAssertFalse(p.unreachable)
            XCTAssertEqual(p.searchFooter, [])
            await search(p, "again")
            XCTAssertEqual(p.search?.hits.count, 3, "another text answers")
            XCTAssertTrue(p.searchNote == nil)
        }
    }

    /// A new query cancels the read in flight (the product runner SIGTERMs its dch); only the new answer lands.
    func testANewQueryCancelsTheOneInFlight() async {
        let run = Run(), p = await opened(Self.local, Clock(), run)
        p.query = "slow"
        p.runSearch()
        let first = p.reading
        p.query = "login"
        p.runSearch()
        await first?.value
        XCTAssertEqual(run.cancelled, 1, "the first read was cancelled")
        await p.reading?.value
        XCTAssertEqual(p.search?.hits.count, 3, "the new query's hits, not the cancelled one's 7")
        XCTAssertEqual(run.searches.count, 2)
    }

    /// The poller never runs a search: ticks on the Search tab past every cadence read nothing.
    func testNoSearchReadOnATimer() async {
        for target in [Self.local, Self.remote] {
            let clock = Clock(), run = Run(), p = await opened(target, clock, run)
            await search(p, "login")
            let n = run.calls.count
            for s: TimeInterval in [5, 15, 30, 60, 300] {
                clock.t = Self.base + s
                p.tick()
                await p.reading?.value
            }
            XCTAssertEqual(run.searches.count, 1, "\(target.name)")
            XCTAssertEqual(run.calls.count, n)
        }
    }

    /// dch 1.94 (#456): a leading "\u{2026} " is drawn, not spoken; one inside the text stays in both.
    func testLeadingEllipsisIsDrawnButNotSpoken() {
        func row(_ snippet: String) -> XraySearchRow {
            XraySearchRow(XraySearch.Hit(who: "user", tool: nil, at: nil, snippet: snippet), now: Self.base)
        }
        let cut = row("\u{2026} fix the login test")
        XCTAssertTrue(cut.snippet.hasPrefix("\u{2026} fix"), "drawn keeps the cue")
        XCTAssertEqual(cut.spoken, "You, fix the login test")
        let inner = row("\u{2026} fix \u{2026} the test")
        XCTAssertEqual(inner.spoken, "You, fix \u{2026} the test", "only the leading pair goes")
        XCTAssertEqual(row("fix \u{2026} the test").spoken, "You, fix \u{2026} the test")
        XCTAssertEqual(row("\u{2026}fix").spoken, "You, \u{2026}fix", "no space: not dch's cue")
    }
}
