import Foundation
import ProsperControl
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2699 (engine step 11b): the one PR-link recognizer (ProsperDCH/SessionReads/PRLinks.swift) and its two call sites,
/// ctl sessions.get and the Agents window's open session (the X-ray PRs tab), each only when dch does not know the
/// session's PRs (no `prs` object). Transcripts are files under tempDir(), written as raw JSONL (Claude Code does not
/// escape "/"). No dch, nothing shown; every seam a row sets goes back.
@MainActor
final class PRLinksTests: XCTestCase {
    let base = AgentWindowD1Tests()
    let key = AgentSessionKey(dir: "/tmp/dch-test", name: "api")

    func pull(_ n: Int, _ repo: String = "example/api") -> String { "https://github.com/\(repo)/pull/\(n)" }
    func urls(_ s: [String]) -> [String] { s }
    func found(_ text: String) -> [String] { PRLinks.find(in: text).map(\.absoluteString) }

    /// A JSONL line Claude Code would write: an assistant text entry holding `text` (slashes unescaped).
    func line(_ text: String) -> String {
        #"{"type":"assistant","sessionId":"s-1","version":"2.1.300","message":{"role":"assistant","content":[{"type":"text","text":"\#(text)"}]}}"# + "\n"
    }

    func transcript(_ lines: [String], _ name: String = "t.jsonl") throws -> URL {
        let url = tempDir().appendingPathComponent(name)
        try Data(lines.joined().utf8).write(to: url)
        return url
    }

    // MARK: The rule

    /// The exact pullURL rule (https, github.com, owner/repo names within GitHub's lengths, "pull", 1-9 digits), moved
    /// from DchListRow unchanged: DchSessionMeta.PR.pullURL answers as PRLinks.pullURL for every case.
    func testThePullURLRuleIsTheSharedOne() throws {
        let cases = [pull(12), "http://github.com/example/api/pull/12", "https://github.com/example/api/issues/12",
                     "https://github.com/example/api/pull/12?x=1", "https://github.com/example/api/pull/12#c",
                     "https://user@github.com/example/api/pull/12", "https://github.com:8443/example/api/pull/12",
                     "https://github.com/../api/pull/1", "https://github.com/example/api/pull/1234567890",
                     "https://github.com/\(String(repeating: "a", count: 40))/api/pull/1", "https://evil.example/x",
                     "https://github.com/example/api/pull/"]
        XCTAssertEqual(cases.compactMap { PRLinks.pullURL($0)?.absoluteString }, [pull(12)])
        for c in cases {
            XCTAssertEqual(DchSessionMeta.PR(url: c, repo: "example/api", num: 12, title: "").pullURL, PRLinks.pullURL(c), c)
        }
        let row = try String(contentsOf: Self.src("Sources/ProsperDCH/DchListRow.swift"), encoding: .utf8)
        XCTAssertTrue(row.contains("package var pullURL: URL? { PRLinks.pullURL(url) }"), "DchListRow reads the shared rule")
        XCTAssertFalse(row.contains("URLComponents(string: url)"), "no second copy of the rule")
    }

    /// In text: a link counts when owner/repo/pull/<digits> passes the rule; what follows the digits may be a path, a
    /// fragment, a query or punctuation, never a name character.
    func testTextAcceptsPullLinksAndRejectsTheRest() {
        XCTAssertEqual(found("see \(pull(1)) and \(pull(2))/files, (\(pull(3))). \(pull(4))#issuecomment-9 \(pull(5))?w=1"),
                       [pull(5), pull(4), pull(3), pull(2), pull(1)])
        for bad in ["http://github.com/example/api/pull/1", "https://github.com/example/api/issues/1",
                    "https://gist.github.com/example/api/pull/1", "https://github.com/example/api/pull/12abc",
                    "https://github.com/example/api/pull/12-x", "https://github.com/example/api/pull/12_x",
                    "https://github.com/example/api/pull/1234567890", "https://github.com/example/pull/1",
                    "https://github.com/example/api/pull/", "https://github.com/example/api/pull/x1"] {
            XCTAssertEqual(found("text \(bad) text"), [], bad)
        }
        XCTAssertEqual(found("https://github.com/example/api/pull/12./x"), [], "a cut number with a path after it")
    }

    /// Newest (last in the text) first, a repeat once at its newest place, at most 50.
    func testNewestFirstDeDuplicatedAndCapped() {
        let text = (1...60).map { pull($0) }.joined(separator: " ") + " " + pull(5)
        let got = found(text)
        XCTAssertEqual(got.count, PRLinks.maxLinks)
        XCTAssertEqual(got.first, pull(5))
        XCTAssertEqual(got.dropFirst().first, pull(60))
        XCTAssertEqual(got.last, pull(12))
        XCTAssertEqual(Set(got).count, got.count, "no repeat")
        XCTAssertEqual(found("\(pull(7)) \(pull(7)) \(pull(7, "example/web"))"), [pull(7, "example/web"), pull(7)])
        let merged = PRLinks.merge([URL(string: pull(2))!], (1...60).map { URL(string: pull($0))! })
        XCTAssertEqual(merged.count, PRLinks.maxLinks)
        XCTAssertEqual(merged.first?.absoluteString, pull(2))
        XCTAssertEqual(merged.dropFirst().first?.absoluteString, pull(1), "the newer place wins, the older one goes")
    }

    /// Only the last 256 KiB: a link whose first byte is the window's first byte counts, one byte further back none.
    func testOnlyTheLast256KiBAreRead() throws {
        let a = pull(1)
        let inside = a + String(repeating: " ", count: PRLinks.windowBytes - a.utf8.count)
        XCTAssertEqual(found(inside), [a])
        XCTAssertEqual(found(inside + " "), [], "cut by the window's start")
        let url = try transcript([line(a), line(String(repeating: "x", count: 300 << 10)), line(pull(2))])
        let before = PRLinks.transcriptReads.withLock { $0 }
        XCTAssertEqual(PRLinks.inTranscript(path: url.path).map(\.absoluteString), [pull(2)])
        XCTAssertEqual(PRLinks.transcriptReads.withLock { $0 }, before + 1)
        XCTAssertEqual(PRLinks.inTranscript(path: url.deletingLastPathComponent().appendingPathComponent("none.jsonl").path), [])
        let small = try transcript([line(a), line(pull(2))], "small.jsonl")
        XCTAssertEqual(PRLinks.inTranscript(path: small.path).map(\.absoluteString), [pull(2), a], "a short file whole")
        let fifo = small.deletingLastPathComponent().appendingPathComponent("fifo.jsonl").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        XCTAssertEqual(PRLinks.inTranscript(path: fifo), [], "a FIFO is not read and the open does not wait on a writer")
        XCTAssertEqual(PRLinks.inTranscript(path: small.deletingLastPathComponent().path), [], "nor a folder")
    }

    // MARK: ctl sessions.get

    /// dch does not know (no meta, or meta with no `prs` object): the transcript's links, prs_source "transcript". dch's
    /// list, an empty one included, is kept and no transcript is read; no transcript mapped, no read either.
    func testSessionsGetFallsBackOnlyWhenDchDoesNotKnow() throws {
        let saved = (ControlSessions.islandStore, ControlSessions.model, ControlSessionsRead.transcriptPRs)
        defer { (ControlSessions.islandStore, ControlSessions.model, ControlSessionsRead.transcriptPRs) = saved }
        ControlSessions.model = { nil }
        let url = try transcript([line("opened \(pull(7))"), line("and \(pull(8, "example/web"))")])
        var reads: [String] = []
        ControlSessionsRead.transcriptPRs = { reads.append($0); return PRLinks.inTranscript(path: $0) }
        func get(_ s: AgentSession) throws -> [String: ControlJSON] {
            let st = base.store([s])
            ControlSessions.islandStore = { st }
            guard case .object(let o) = try ControlSessionsRead.get(["name": .string(s.name)]) else { return [:] }
            return o
        }
        func prs(_ o: [String: ControlJSON]) -> [[String: ControlJSON]] {
            guard case .array(let a)? = o["prs"] else { return [] }
            return a.compactMap { if case .object(let x) = $0 { x } else { nil } }
        }

        let unknown = try get(base.session("api", .idle, path: url.path))
        XCTAssertEqual(prs(unknown).map { $0["url"] }, [.string(pull(8, "example/web")), .string(pull(7))])
        XCTAssertEqual(prs(unknown).first?["label"], .string("web#8"))
        XCTAssertEqual(unknown["prs_source"], .string("transcript"))
        XCTAssertEqual(reads, [url.path])

        let noPRsKey = try get(base.session("api", .idle, meta: DchSessionMeta(json: ["merged": 2]), path: url.path))
        XCTAssertEqual(prs(noPRsKey).count, 2, "meta with no prs object: dch does not know")
        XCTAssertEqual(reads.count, 2)

        let none = try get(base.session("api", .idle, meta: DchSessionMeta(json: ["prs": ["open": [Any]()]]), path: url.path))
        XCTAssertEqual(none["prs"], .array([]), "hasPRs with an empty list is dch saying none")
        XCTAssertTrue(none["prs_source"] == nil)
        let dch = try get(base.session("api", .idle, meta: DchSessionMeta(json: ["prs": ["open": [
            ["url": pull(3), "repo": "example/api", "num": 3, "title": "Fix it"]]]]), path: url.path))
        XCTAssertEqual(prs(dch).map { $0["url"] }, [.string(pull(3))])
        XCTAssertEqual(reads.count, 2, "a known list reads no transcript")

        let unmapped = try get(base.session("api", .idle))
        XCTAssertEqual(unmapped["prs"], .array([]))
        XCTAssertEqual(reads.count, 2, "no transcript mapped: nothing read")

        let empty = try transcript([line("no links here")], "empty.jsonl")
        XCTAssertTrue(try get(base.session("api", .idle, path: empty.path))["prs_source"] == nil, "no link found: no source")
    }

    // MARK: The Agents window's open session

    /// The model takes the links from the lines its poll read (no read of its own), the last 256 KiB of them, newest
    /// first; TranscriptPRLinks.shared holds them for the session while the model runs and drops them on stop.
    func testTheOpenSessionsLinksComeFromTheLinesItRead() throws {
        let url = try transcript([line("old \(pull(1))"), line(String(repeating: "x", count: 300 << 10)),
                                  line("then \(pull(2))"), line("and \(pull(3))")])
        let reads = PRLinks.transcriptReads.withLock { $0 }
        let m = JumpFixture.model(url)
        defer { m.stop() }
        XCTAssertEqual(m.prLinks.map(\.absoluteString), [pull(3), pull(2)], "pull/1 is more than 256 KiB back")
        XCTAssertEqual(TranscriptPRLinks.shared.links(key)?.map(\.absoluteString), [pull(3), pull(2)])
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        try h.write(contentsOf: Data(line("now \(pull(4)) again \(pull(2))").utf8))
        try h.close()
        m.poll()
        XCTAssertEqual(m.prLinks.map(\.absoluteString), [pull(2), pull(4), pull(3)])
        XCTAssertEqual(TranscriptPRLinks.shared.links(key)?.first?.absoluteString, pull(2))
        XCTAssertEqual(PRLinks.transcriptReads.withLock { $0 }, reads, "the window reads no transcript of its own")
        m.stop()
        XCTAssertTrue(TranscriptPRLinks.shared.links(key) == nil, "a stopped model holds none")
        XCTAssertEqual(m.prLinks, [])
    }

    /// The X-ray PRs tab: the transcript's links only when dch does not know (no meta, or no prs object); a known list,
    /// empty included, is dch's; no links leaves the list unknown as before.
    func testThePRsTabFallsBackOnlyWhenDchDoesNotKnow() {
        let links = [URL(string: pull(7))!]
        let unknown = base.session("api", .idle)
        let row = XrayBottomPRs(unknown, transcript: links).lines?.first
        XCTAssertEqual(row?.title, "api#7")
        XCTAssertEqual(row?.detail, XrayBottomPRs.fromTranscript)
        XCTAssertEqual(row?.url?.absoluteString, pull(7))
        XCTAssertEqual(row?.copy, "example/api#7")
        XCTAssertEqual(XrayBottomTitles.count(.prs, unknown, transcript: links), 1)
        let noKey = base.session("api", .idle, meta: DchSessionMeta(json: ["merged": 1]))
        XCTAssertEqual(XrayBottomPRs(noKey, transcript: links).lines?.count, 1)

        let none = base.session("api", .idle, meta: DchSessionMeta(json: ["prs": ["open": [Any]()]]))
        XCTAssertEqual(XrayBottomPRs(none, transcript: links).lines?.count, 0, "dch said none")
        XCTAssertEqual(XrayBottomTitles.count(.prs, none, transcript: links), 0)
        let dch = base.session("api", .idle, meta: DchSessionMeta(json: ["prs": ["open": [
            ["url": pull(3), "repo": "example/api", "num": 3, "title": "Fix it"]]]]))
        XCTAssertEqual(XrayBottomPRs(dch, transcript: links).lines?.map(\.title), ["api#3"])

        XCTAssertTrue(XrayBottomPRs(unknown, transcript: []).lines == nil, "no links: unknown, as before")
        XCTAssertTrue(XrayBottomPRs(unknown).lines == nil)
        XCTAssertTrue(XrayBottomTitles.count(.prs, unknown, transcript: []) == nil)
        XCTAssertTrue(XrayBottomPRs(nil, transcript: links).lines == nil, "no live session here")
    }

    // MARK: Nowhere else

    /// The island, the Agents list, extension prs.list and the phone never reach the transcript scan: only sessions.get
    /// reads a transcript for links, only the transcript model scans lines, only the X-ray PRs tab reads its links.
    func testOnlyTheTwoCallSitesReachTheScan() throws {
        let app = Self.src("Sources/ProsperApp")
        let all = (FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        var users: [String: Set<String>] = [:]
        for f in all {
            let text = try String(contentsOf: f, encoding: .utf8)
            for word in ["PRLinks.inTranscript", "PRLinks.find", "PRLinks.merge", "TranscriptPRLinks", "transcriptPRs"]
            where text.contains(word) { users[word, default: []].insert(f.lastPathComponent) }
        }
        XCTAssertEqual(users["PRLinks.inTranscript"], ["ControlSessionsRead.swift"])
        XCTAssertEqual(users["transcriptPRs"], ["ControlSessionsRead.swift"])
        XCTAssertEqual(users["PRLinks.find"], ["AgentTranscriptModel.swift"])
        XCTAssertEqual(users["PRLinks.merge"], ["AgentTranscriptModel.swift"])
        XCTAssertEqual(users["TranscriptPRLinks"], ["AgentTranscriptModel.swift", "XrayPanel.swift"])
    }

    static func src(_ path: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(path)
    }
}
