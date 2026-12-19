@testable import ProsperExtensions
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp
import ProsperEngineKernel
@testable import ProsperAgentPool
@testable import ProsperDCH

/// #2631: refs.list and files.open (docs/extension-api-v2.md section 4) over a fake refs source, fake rows, a scratch
/// grant store and temp dirs only: SecretPaths.home points at a temp home with a fake secret root (.ssh) and a fake
/// ~/.claude. No dch, no XPC, no real home.
final class ExtensionFilesTests: XCTestCase {
    private let ext = "com.example.files"

    // MARK: fakes

    private final class FakeRefs: ExtensionRefsSource, @unchecked Sendable {
        private let lock = NSLock()
        private var _json: Data?
        private var _reads = 0
        var json: Data? { get { lock.withLock { _json } } set { lock.withLock { _json = newValue } } }
        var reads: Int { lock.withLock { _reads } }
        func refs(session: String) async -> XrayRefs? { take().flatMap { XrayRefs.parse($0) } }
        private func take() -> Data? {
            lock.withLock {
                _reads += 1
                return _json
            }
        }
    }

    private final class FakeRows: ExtensionFeedSources, @unchecked Sendable {
        let rows: [JSONValue]
        init(_ rows: [JSONValue]) { self.rows = rows }
        func sessionRows() -> [JSONValue] { rows }
        func questions() -> [String: [Question]] { [:] }
        func poolStatus() -> CCPoolStatus? { nil }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _t: TimeInterval = 1_000
        var t: TimeInterval { get { lock.withLock { _t } } set { lock.withLock { _t = newValue } } }
    }

    private struct Rig {
        let files: ExtensionFiles
        let feeds: ExtensionFeeds
        let refs: FakeRefs
        let store: ExtensionGrantStore
        let clock: Clock
        let audit: ExtensionAuditLog
        let holder: GrantHolder
    }

    private var savedHome = ""
    private var home: URL!
    private var work: URL!

    override func setUp() {
        super.setUp()
        savedHome = SecretPaths.home
        home = tempDir("files-home")
        work = tempDir("files-work")
        SecretPaths.home = home.path
    }

    override func tearDown() {
        SecretPaths.home = savedHome
        super.tearDown()
    }

    private static let defaultRows: [JSONValue] = [
        .object(["name": .string("api"), "group": .string("work")]),
        .object(["name": .string("api-qa"), "group": .string("qa")]),
    ]

    private func rig(_ refs: [[String: Any]], rows: [JSONValue] = ExtensionFilesTests.defaultRows) -> Rig {
        let src = FakeRefs()
        src.json = Self.refsJSON(refs)
        let store = ExtensionGrantStore(defaults: scratchDefaults("files"), center: NotificationCenter())
        let clock = Clock()
        let audit = ExtensionAuditLog(directory: tempDir("files-audit"))
        let files = ExtensionFiles(source: src, audit: audit, now: { clock.t })
        let feeds = ExtensionFeeds(sources: FakeRows(rows), grants: store, files: files)
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedFiles])
        XCTAssertTrue(store.setGrant(h, .feedFiles, true))
        return Rig(files: files, feeds: feeds, refs: src, store: store, clock: clock, audit: audit, holder: h)
    }

    /// dch's `--json` refs object (schema 1), as the Refs tab's parser reads it.
    private static func refsJSON(_ refs: [[String: Any]]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["schema": 1, "refs": refs])) ?? Data()
    }

    private static func fileRef(_ path: String, count: Int = 1, defined: Bool = false) -> [String: Any] {
        ["key": "file:" + path, "shape": "file", "text": (path as NSString).lastPathComponent, "count": count,
         "defined": defined]
    }

    private static func ref(_ shape: String, _ text: String) -> [String: Any] {
        ["key": shape + ":" + text, "shape": shape, "text": text, "count": 1]
    }

    private func write(_ url: URL, _ text: String) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data(text.utf8)))
    }

    private func request(_ op: Op, _ args: [String: JSONValue]) -> Request {
        Request(id: "1", op: op, args: .object(args))
    }

    private func list(_ r: Rig, _ session: String = "api") async -> Reply.Outcome {
        await r.files.refsList(request(.refsList, ["session": .string(session)]), r.holder, feeds: r.feeds)
    }

    /// files.open with a channel of `connection` bound (as ConnectionService.open binds it); the handle it put.
    private func open(_ r: Rig, _ path: String, session: String = "api",
                      connection: UInt64 = 1, holder: GrantHolder? = nil) async -> (outcome: Reply.Outcome, handle: FileHandle?) {
        let channel = ExtensionFileChannel(connection: connection)
        let req = request(.filesOpen, ["session": .string(session), "path": .string(path)])
        let files = r.files, holder = holder ?? r.holder, feeds = r.feeds
        let out = await ExtensionFileChannel.current.withValue(channel) {
            await files.open(req, holder, feeds: feeds)
        }
        return (out, channel.handle)
    }

    private func code(_ o: Reply.Outcome) -> ErrorCode? {
        if case .failure(let e) = o { return e.code }
        return nil
    }

    private func message(_ o: Reply.Outcome) -> String? {
        if case .failure(let e) = o { return e.message }
        return nil
    }

    private func values(_ o: Reply.Outcome) -> [String] {
        guard case .success(let v) = o, case .array(let refs)? = v["refs"] else { return [] }
        return refs.compactMap { $0["value"]?.stringValue }
    }

    private func refused(_ r: Rig) -> [ExtensionAuditLog.Entry] {
        r.audit.read(ext: ext, limit: 1_000).filter { $0.outcome == "refused" }
    }

    // MARK: refs.list

    func testRefsListMapsTheRefsTabReadToSectionFourShape() async {
        let f = work.appendingPathComponent("Sources/main.swift").path
        let r = rig([Self.fileRef(f, count: 3, defined: true), Self.ref("pull", "#12"), Self.ref("issue", "#7"),
                     Self.ref("ticket", "ABC-1"), ["key": "commit:abc1234", "shape": "commit", "text": "abc1234",
                                                   "full": "abc1234def", "count": 2],
                     Self.ref("url", "https://example.com/x"), Self.ref("term", "MAX_ROWS")])
        let out = await list(r)
        guard case .success(let v) = out, case .array(let refs)? = v["refs"] else { return XCTFail("served") }
        XCTAssertEqual(v["session"]?.stringValue, "api")
        XCTAssertEqual(refs.count, 6, "a term is not one of section 4's kinds")
        let kinds = Set(refs.compactMap { $0["kind"]?.stringValue })
        XCTAssertEqual(kinds, ["file", "pull", "issue", "ticket", "commit", "url"])
        let file = refs.first { $0["kind"]?.stringValue == "file" }
        XCTAssertEqual(file?["value"]?.stringValue, f, "a file's value is its absolute path from dch's key")
        XCTAssertEqual(file?["count"]?.intValue, 3)
        XCTAssertEqual(file?["defined"]?.boolValue, true)
        let commit = refs.first { $0["kind"]?.stringValue == "commit" }
        XCTAssertEqual(commit?["value"]?.stringValue, "abc1234def", "a commit's full hex when dch sent it")
    }

    func testRefsListIsRateLimitedPerSessionForTwoSeconds() async {
        let r = rig([Self.ref("pull", "#1")])
        let first = await list(r)
        XCTAssertTrue(code(first) == nil, "the first call is served")
        let again = await list(r)
        XCTAssertEqual(code(again), .rateLimited, "a second call inside 2 s")
        let other = await list(r, "api-qa")
        XCTAssertTrue(code(other) == nil, "another session has its own slot")
        r.clock.t += 1.9
        let early = await list(r)
        XCTAssertEqual(code(early), .rateLimited)
        r.clock.t += 0.1
        let later = await list(r)
        XCTAssertTrue(code(later) == nil, "served again once 2 s passed")
        XCTAssertEqual(r.refs.reads, 3, "a rate-limited call never reads")
        XCTAssertTrue(refused(r).contains { $0.op == "refs.list" && $0.detail == "rate_limited" }, "the refusal is audited")
    }

    func testRefsListCapsAtFiveHundred() async {
        let r = rig((0..<600).map { Self.ref("issue", "#\($0)") })
        let out = await list(r)
        XCTAssertEqual(values(out).count, ExtensionFiles.maxRefs)
        XCTAssertEqual(ExtensionFiles.maxRefs, 500)
    }

    func testRefsListAndFilesOpenRefuseASessionOutsideTheScope() async {
        let f = work.appendingPathComponent("a.txt")
        write(f, "a")
        let r = rig([Self.fileRef(f.path)])
        XCTAssertTrue(r.store.setScope(r.holder, .feedFiles, .groups(["qa"])))
        let listed = await list(r)
        XCTAssertEqual(code(listed), .outOfScope)
        let opened = await open(r, f.path)
        XCTAssertEqual(code(opened.outcome), .outOfScope)
        XCTAssertTrue(opened.handle == nil)
        let inScope = await list(r, "api-qa")
        XCTAssertTrue(code(inScope) == nil, "a session of a scoped group is served")
        XCTAssertEqual(r.refs.reads, 1, "an out-of-scope call never reads")
        XCTAssertTrue(refused(r).contains { $0.op == "refs.list" && $0.detail == "out_of_scope" })
        XCTAssertTrue(refused(r).contains { $0.op == "files.open" && $0.detail == "out_of_scope" })
    }

    func testRefsListLeavesOutEveryRefIntoDotClaude() async {
        let claude = home.appendingPathComponent(".claude")
        let inside = claude.appendingPathComponent("projects/x.jsonl")
        write(inside, "{}")
        let link = work.appendingPathComponent("transcript.jsonl")
        XCTAssertNoThrow(try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: inside.path))
        let kept = work.appendingPathComponent("kept.txt")
        write(kept, "k")
        let r = rig([Self.fileRef(inside.path), Self.fileRef(link.path), Self.ref("url", "file://" + inside.path),
                     ["key": "file:~/.claude/settings.json", "shape": "file", "text": "~/.claude/settings.json",
                      "count": 1],
                     Self.fileRef(home.appendingPathComponent(".claude.json").path),
                     Self.fileRef(kept.path), Self.ref("pull", "#3")])
        let out = await list(r)
        XCTAssertEqual(values(out).count, 2)
        XCTAssertEqual(Set(values(out)), [kept.path, "#3"], "only the refs outside ~/.claude are listed")
        let opened = await open(r, link.path)
        XCTAssertEqual(code(opened.outcome), .notFound, "a symlink into ~/.claude is never opened")
        XCTAssertTrue(opened.handle == nil)
    }

    // MARK: files.open

    func testFilesOpenGivesAReadOnlyHandleOnTheResolvedFile() async throws {
        let target = work.appendingPathComponent("real/notes.txt")
        write(target, "hello")
        let link = work.appendingPathComponent("notes-link.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        let r = rig([Self.fileRef(target.path), Self.fileRef(link.path)])
        _ = await list(r)
        let direct = await open(r, target.path)
        XCTAssertTrue(code(direct.outcome) == nil)
        let bytes = try direct.handle?.readToEnd()
        XCTAssertEqual(bytes.map { String(decoding: $0, as: UTF8.self) }, "hello")
        let viaLink = await open(r, link.path)
        XCTAssertTrue(code(viaLink.outcome) == nil, "a symlink to a plain file opens its target")
        let linked = try viaLink.handle?.readToEnd()
        XCTAssertEqual(linked.map { String(decoding: $0, as: UTF8.self) }, "hello")
        if let h = viaLink.handle {
            XCTAssertThrowsError(try h.write(contentsOf: Data("x".utf8)), "the handle is read-only")
        } else {
            XCTFail("a handle")
        }
    }

    func testFilesOpenRefusesNotARefKindNotFileMissingSecretAndSymlinkToSecretWithOneMessage() async throws {
        let ok = work.appendingPathComponent("ok.txt")
        write(ok, "ok")
        let stray = work.appendingPathComponent("stray.txt")
        write(stray, "s")
        let asPull = work.appendingPathComponent("pull.txt")
        write(asPull, "p")
        let missing = work.appendingPathComponent("gone.txt")
        let folder = work.appendingPathComponent("folder.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let secret = home.appendingPathComponent(".ssh/id_test")
        write(secret, "KEY")
        let toSecret = work.appendingPathComponent("innocent.txt")
        try FileManager.default.createSymbolicLink(atPath: toSecret.path, withDestinationPath: secret.path)
        let r = rig([Self.fileRef(ok.path), ["key": "pull:" + asPull.path, "shape": "pull", "text": asPull.path, "count": 1],
                     Self.fileRef(missing.path), Self.fileRef(folder.path), Self.fileRef(secret.path), Self.fileRef(toSecret.path)])
        _ = await list(r)
        let cases: [(String, String)] = [(stray.path, "not a file ref"), (asPull.path, "not a file ref"),
                                         (missing.path, "missing"), (folder.path, "missing"),
                                         (secret.path, "secret"), (toSecret.path, "secret")]
        for (path, reason) in cases {
            let out = await open(r, path)
            XCTAssertEqual(code(out.outcome), .notFound, path)
            XCTAssertEqual(message(out.outcome), ExtensionFiles.notOpenable, "one message for every cause: \(path)")
            XCTAssertTrue(out.handle == nil, path)
            XCTAssertTrue(refused(r).contains { $0.op == "files.open" && $0.detail == reason }, reason)
        }
        let good = await open(r, ok.path)
        XCTAssertTrue(code(good.outcome) == nil, "the plain file ref opens")
        XCTAssertEqual(r.files.openCount(ext), 1, "no refused open took a slot")
    }

    func testFilesOpenUsesTheLastRefsListAndRecomputesWhenNoneIsKept() async {
        let a = work.appendingPathComponent("a.txt"), b = work.appendingPathComponent("b.txt")
        write(a, "a")
        write(b, "b")
        let r = rig([Self.fileRef(a.path)])
        let first = await open(r, a.path)
        XCTAssertTrue(code(first.outcome) == nil, "no refs.list yet: the refs are computed for the open")
        XCTAssertEqual(r.refs.reads, 1)
        r.refs.json = Self.refsJSON([Self.fileRef(b.path)])
        let stale = await open(r, b.path)
        XCTAssertEqual(code(stale.outcome), .notFound, "the kept list is the last one computed")
        r.clock.t += 5
        _ = await list(r)
        let fresh = await open(r, b.path)
        XCTAssertTrue(code(fresh.outcome) == nil, "the newest refs.list decides")
        let old = await open(r, a.path)
        XCTAssertEqual(code(old.outcome), .notFound)
    }

    func testFilesOpenHoldsAtMostEightHandlesPerExtensionUntilTheConnectionEnds() async {
        let f = work.appendingPathComponent("many.txt")
        write(f, "m")
        let r = rig([Self.fileRef(f.path)])
        _ = await list(r)
        var opened: [FileHandle] = []
        for i in 0..<ExtensionFiles.maxOpen {
            let out = await open(r, f.path, connection: i < 4 ? 1 : 2)
            if let h = out.handle { opened.append(h) }
        }
        XCTAssertEqual(opened.count, 8)
        let ninth = await open(r, f.path, connection: 3)
        XCTAssertEqual(code(ninth.outcome), .rateLimited, "the cap is per extension, across its connections")
        XCTAssertTrue(ninth.handle == nil)
        XCTAssertTrue(refused(r).contains { $0.op == "files.open" && $0.detail == "rate_limited" })
        r.files.connectionEnded(1)
        XCTAssertEqual(r.files.openCount(ext), 4, "a dropped connection's handles stop counting")
        let after = await open(r, f.path, connection: 3)
        XCTAssertTrue(code(after.outcome) == nil)
        XCTAssertEqual(ExtensionFiles.maxOpen, 8)
    }

    func testFilesOpenOverPlainSendIsUnsupported() async {
        let f = work.appendingPathComponent("plain.txt")
        write(f, "p")
        let r = rig([Self.fileRef(f.path)])
        let out = await r.files.open(request(.filesOpen, ["session": .string("api"), "path": .string(f.path)]),
                                     r.holder, feeds: r.feeds)
        XCTAssertEqual(code(out), .unsupported, "no channel: a JSON reply cannot carry the handle")
        XCTAssertEqual(r.files.openCount(ext), 0)
    }

    // MARK: files.close (#2675)

    private func handleID(_ o: Reply.Outcome) -> String? {
        guard case .success(let v) = o else { return nil }
        return v["handle"]?.stringValue
    }

    private func close(_ r: Rig, _ id: String?, connection: UInt64 = 1, holder: GrantHolder? = nil) -> Reply.Outcome {
        r.files.close(request(.filesClose, id.map { ["handle": .string($0)] } ?? [:]), holder ?? r.holder,
                      connection: connection)
    }

    private func closed(_ o: Reply.Outcome) -> Bool {
        guard case .success(let v) = o else { return false }
        return v == .object(["closed": .bool(true)])
    }

    /// Eight opens fill the cap; closing one frees its slot at once, on the same connection, so the ninth open is
    /// served. Every open answers its own handle id beside session and path.
    func testFilesCloseFreesItsSlotSoTheNinthOpenIsServed() async {
        let f = work.appendingPathComponent("previews.txt")
        write(f, "p")
        let r = rig([Self.fileRef(f.path)])
        _ = await list(r)
        var ids: [String] = []
        var kept: [FileHandle] = []
        for _ in 0..<ExtensionFiles.maxOpen {
            let out = await open(r, f.path)
            if let id = handleID(out.outcome) { ids.append(id) }
            if let h = out.handle { kept.append(h) }
        }
        XCTAssertEqual(ids.count, 8)
        XCTAssertEqual(kept.count, 8)
        XCTAssertEqual(Set(ids).count, 8, "each handle has its own id")
        let full = await open(r, f.path)
        XCTAssertEqual(code(full.outcome), .rateLimited)
        let first = ids.first ?? "f?"
        XCTAssertTrue(closed(close(r, first)))
        XCTAssertEqual(r.files.openCount(ext), 7, "the closed handle stops counting at once")
        let ninth = await open(r, f.path)
        XCTAssertTrue(code(ninth.outcome) == nil, "the freed slot serves the next open without a reconnect")
        XCTAssertTrue(ninth.handle != nil)
        if case .success(let v) = ninth.outcome {
            XCTAssertEqual(v["session"], .string("api"))
            XCTAssertEqual(v["path"], .string(f.path))
            XCTAssertTrue(handleID(ninth.outcome).map { !ids.contains($0) } == true, "an id is never reused")
        }
        XCTAssertEqual(r.files.openCount(ext), 8)
    }

    /// Only a handle of the asking connection and extension closes: another connection's, another extension's, an
    /// unknown id and a second close are not_found and change nothing (the other handle still reads); a missing or
    /// empty id is failed. Each refusal writes one refused line.
    func testFilesCloseTouchesOnlyAHandleOfTheAskingConnection() async throws {
        let f = work.appendingPathComponent("mine.txt")
        write(f, "mine")
        let r = rig([Self.fileRef(f.path)])
        _ = await list(r)
        let mine = await open(r, f.path, connection: 1)
        let theirs = await open(r, f.path, connection: 2)
        let mineID = try XCTUnwrap(handleID(mine.outcome))
        let theirsID = try XCTUnwrap(handleID(theirs.outcome))
        XCTAssertEqual(r.files.openCount(ext), 2)

        XCTAssertEqual(code(close(r, theirsID, connection: 1)), .notFound, "another connection's handle")
        let other = GrantHolder(id: "com.example.other", trusted: true, isSystem: false, requested: [.feedFiles])
        XCTAssertEqual(code(close(r, mineID, connection: 1, holder: other)), .notFound, "another extension's handle")
        XCTAssertEqual(code(close(r, "f999")), .notFound, "an unknown id")
        XCTAssertEqual(message(close(r, "f999")), ExtensionFiles.noHandleMessage)
        XCTAssertEqual(code(close(r, nil)), .failed)
        XCTAssertEqual(code(close(r, "")), .failed)
        XCTAssertEqual(message(close(r, "")), ExtensionFiles.closeArgsMessage)
        XCTAssertEqual(r.files.openCount(ext), 2, "no refusal frees a slot")

        XCTAssertTrue(closed(close(r, mineID, connection: 1)))
        XCTAssertEqual(code(close(r, mineID, connection: 1)), .notFound, "a second close")
        XCTAssertEqual(r.files.openCount(ext), 1)
        let bytes = try theirs.handle?.readToEnd()
        XCTAssertEqual(bytes.map { String(decoding: $0, as: UTF8.self) }, "mine",
                       "the other connection's handle still reads")
        XCTAssertTrue(closed(close(r, theirsID, connection: 2)), "its own connection closes it")
        XCTAssertEqual(r.files.openCount(ext), 0)
        // refused lines coalesce per (ext, grant, op, reason) for 60 s (#2660): one line per cause here
        let lines = refused(r).filter { $0.op == "files.close" }
        XCTAssertEqual(Set(lines.compactMap(\.detail)), ["not_found", "failed"])
        XCTAssertTrue(lines.allSatisfy { $0.grant == Grant.feedFiles.rawValue })
        XCTAssertEqual(r.audit.read(ext: ext, limit: 1_000).filter { $0.op == "files.close" && $0.outcome != "refused" }.count,
                       0, "a close that frees writes no line")
    }

    /// A connection's end still frees every handle it holds; a close named after it is not_found.
    func testAConnectionEndStillFreesEveryHandleAndALaterCloseIsNotFound() async throws {
        let f = work.appendingPathComponent("ended.txt")
        write(f, "e")
        let r = rig([Self.fileRef(f.path)])
        _ = await list(r)
        var ids: [String] = []
        for i in 0..<4 {
            let out = await open(r, f.path, connection: i < 3 ? 5 : 6)
            if let id = handleID(out.outcome) { ids.append(id) }
        }
        XCTAssertEqual(ids.count, 4)
        r.files.connectionEnded(5)
        XCTAssertEqual(r.files.openCount(ext), 1, "connection 5's three handles stop counting")
        XCTAssertEqual(code(close(r, ids.first, connection: 5)), .notFound)
        XCTAssertTrue(closed(close(r, ids.last, connection: 6)), "connection 6's handle is untouched")
        XCTAssertEqual(r.files.openCount(ext), 0)
    }

    func testBadArgumentsFail() async {
        let r = rig([])
        let noSession = await r.files.refsList(request(.refsList, [:]), r.holder, feeds: r.feeds)
        XCTAssertEqual(code(noSession), .failed)
        let noPath = await open(r, "")
        XCTAssertEqual(code(noPath.outcome), .failed)
    }

    // MARK: QA q1687 fixes

    /// n1: the read targets an exact live name only. A session titled "Foo" (named "api-2") and one named "Bar" are
    /// live; "foo" and "bar" have no row of that exact name, so both ops answer not_found and the source is never asked.
    func testANameWithNoLiveRowIsNotFoundAndNeverMatchesATitle() async {
        let f = work.appendingPathComponent("t.txt")
        write(f, "t")
        let rows: [JSONValue] = [.object(["name": .string("api-2"), "title": .string("Foo"), "group": .string("work")]),
                                 .object(["name": .string("Bar"), "group": .string("work")])]
        let r = rig([Self.fileRef(f.path)], rows: rows)
        for asked in ["foo", "bar"] {
            let listed = await list(r, asked)
            XCTAssertEqual(code(listed), .notFound, asked)
            XCTAssertEqual(message(listed), ExtensionFiles.noLiveSession, asked)
            let opened = await open(r, f.path, session: asked)
            XCTAssertEqual(code(opened.outcome), .notFound, asked)
            XCTAssertEqual(message(opened.outcome), ExtensionFiles.noLiveSession, asked)
            XCTAssertTrue(opened.handle == nil, asked)
        }
        XCTAssertEqual(r.refs.reads, 0, "no read for a name with no live row")
        XCTAssertTrue(refused(r).contains { $0.op == "refs.list" && $0.detail == "not_found" }, "audited")
        XCTAssertTrue(refused(r).contains { $0.op == "files.open" && $0.detail == "not_found" }, "audited")
        let exact = await list(r, "Bar")
        XCTAssertTrue(code(exact) == nil, "the exact name is served")
        XCTAssertEqual(r.refs.reads, 1)
    }

    /// n1: the live source's lookup is exact: no case folding, and two of one name are none.
    func testTheLiveLookupTakesOnlyOneExactName() {
        XCTAssertEqual(ExtensionFiles.onlyIndex(of: "api", in: ["web", "api"]), 1)
        XCTAssertTrue(ExtensionFiles.onlyIndex(of: "foo", in: ["Foo"]) == nil, "no case folding")
        XCTAssertTrue(ExtensionFiles.onlyIndex(of: "api", in: ["api", "api"]) == nil, "two of one name: none")
        XCTAssertTrue(ExtensionFiles.onlyIndex(of: "api", in: []) == nil)
    }

    /// n2: files.open's recompute shares refs.list's (ext, session) slot, so a session whose read fails is read at most
    /// once per 2 s however often files.open asks.
    func testFilesOpenRecomputeIsRateLimitedWithTheRefsSlot() async {
        let f = work.appendingPathComponent("r.txt")
        write(f, "r")
        let r = rig([])
        r.refs.json = nil   // the read fails: nothing is ever kept
        let first = await open(r, f.path)
        XCTAssertEqual(code(first.outcome), .notFound, "a failed read keeps no refs: not a file ref")
        let second = await open(r, f.path)
        XCTAssertEqual(code(second.outcome), .rateLimited, "the recompute's slot is taken")
        XCTAssertEqual(r.refs.reads, 1, "two quick opens read once")
        XCTAssertTrue(refused(r).contains { $0.op == "files.open" && $0.detail == "rate_limited" })
        let listed = await list(r)
        XCTAssertEqual(code(listed), .rateLimited, "refs.list shares the slot")
        r.clock.t += ExtensionFiles.refsInterval
        _ = await open(r, f.path)
        XCTAssertEqual(r.refs.reads, 2, "read again once the slot is free")
    }

    /// n3: the path the open fd names is checked again. An intermediate folder that is a symlink into a secret root
    /// (what a swap after the checks leaves) passes O_NOFOLLOW, and the re-check refuses it; a plain file still opens.
    func testTheHeldPathIsCheckedAgainAfterTheOpen() throws {
        let secret = home.appendingPathComponent(".ssh/id_test")
        write(secret, "KEY")
        let inClaude = home.appendingPathComponent(".claude/notes.txt")
        write(inClaude, "c")
        let plain = work.appendingPathComponent("plain/ok.txt")
        write(plain, "ok")
        let viaFolder = work.appendingPathComponent("swapped")
        try FileManager.default.createSymbolicLink(atPath: viaFolder.path,
                                                   withDestinationPath: home.appendingPathComponent(".ssh").path)
        XCTAssertTrue(ExtensionFiles.heldPathRefused(nil), "no F_GETPATH: refused")
        XCTAssertTrue(ExtensionFiles.heldPathRefused(secret.path), "a secret root")
        XCTAssertTrue(ExtensionFiles.heldPathRefused(inClaude.path), "~/.claude")
        XCTAssertFalse(ExtensionFiles.heldPathRefused(plain.path), "a plain file")
        guard case .secret = ExtensionFiles.openReadOnly(viaFolder.appendingPathComponent("id_test").path) else {
            return XCTFail("a folder symlinked into a secret root is refused after the open")
        }
        guard case .opened(let h) = ExtensionFiles.openReadOnly(plain.path) else { return XCTFail("a plain file opens") }
        let bytes = try h.readToEnd()
        XCTAssertEqual(bytes.map { String(decoding: $0, as: UTF8.self) }, "ok")
        guard case .missing = ExtensionFiles.openReadOnly(work.appendingPathComponent("gone.txt").path) else {
            return XCTFail("a missing file")
        }
    }

    /// r1: the kept file refs hold at most maxKept (ext, session) keys; a new key past it drops the oldest, whose next
    /// files.open recomputes. Keeping one key again does not count it twice.
    func testKeptFileRefsAreCappedDroppingTheOldest() async {
        let f = work.appendingPathComponent("k.txt")
        write(f, "k")
        let n = ExtensionFiles.maxKept + 1
        let rows: [JSONValue] = (0..<n).map { .object(["name": .string("s\($0)"), "group": .string("work")]) }
        let r = rig([Self.fileRef(f.path)], rows: rows)
        for _ in 0..<n {
            _ = await list(r, "s1")
            r.clock.t += ExtensionFiles.refsInterval
        }
        XCTAssertEqual(r.refs.reads, n)
        let again = await open(r, f.path, session: "s1")
        XCTAssertTrue(code(again.outcome) == nil, "s1 kept once, however often it was listed")
        XCTAssertEqual(r.refs.reads, n, "served from the kept refs")
        // Kept order now: s1 (first kept above), then s0, s2 ... s256: n keys, one past the cap, so s1 is dropped.
        for i in 0..<n { _ = await list(r, "s\(i)") }
        XCTAssertEqual(r.refs.reads, 2 * n)
        let newest = await open(r, f.path, session: "s\(n - 1)")
        XCTAssertTrue(code(newest.outcome) == nil)
        let second = await open(r, f.path, session: "s0")
        XCTAssertTrue(code(second.outcome) == nil)
        XCTAssertEqual(r.refs.reads, 2 * n, "the newer keys are kept")
        r.clock.t += ExtensionFiles.refsInterval
        let oldest = await open(r, f.path, session: "s1")
        XCTAssertTrue(code(oldest.outcome) == nil)
        XCTAssertEqual(r.refs.reads, 2 * n + 1, "the oldest key was dropped: its open recomputed")
    }

    // MARK: wiring

    func testTheDispatchServesBothBehindFeedFilesAndTheHubEndReleasesHandles() async {
        let f = work.appendingPathComponent("wired.txt")
        write(f, "w")
        let src = FakeRefs()
        src.json = Self.refsJSON([Self.fileRef(f.path)])
        let store = ExtensionGrantStore(defaults: scratchDefaults("files-wired"), center: NotificationCenter())
        let files = ExtensionFiles(source: src, audit: nil)
        let feeds = ExtensionFeeds(sources: FakeRows([.object(["name": .string("api")])]), grants: store, files: files)
        let hub = ExtensionFeedHub(feeds: feeds)
        let d = ExtensionXPCDispatch.feeds(grants: store, audit: nil, hub: hub)
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedFiles])
        let listReq = request(.refsList, ["session": .string("api")])
        let before = await d.outcome(listReq, holder: h)
        XCTAssertEqual(code(before), .notGranted)
        XCTAssertTrue(store.setGrant(h, .feedFiles, true))
        let served = await d.outcome(listReq, holder: h)
        XCTAssertEqual(values(served), [f.path])
        final class NullSink: ExtensionPushSink, @unchecked Sendable { func push(_ envelope: Data) {} }
        let id = hub.register(record: ext, sink: NullSink())
        let channel = ExtensionFileChannel(connection: id)
        let openReq = request(.filesOpen, ["session": .string("api"), "path": .string(f.path)])
        let out = await ExtensionFileChannel.current.withValue(channel) {
            await d.outcome(openReq, holder: h, connection: id)
        }
        XCTAssertTrue(code(out) == nil)
        XCTAssertTrue(channel.handle != nil, "the handle comes back on the channel")
        XCTAssertEqual(files.openCount(ext), 1)
        // #2675: files.close is a connection handler behind feed.files
        let second = ExtensionFileChannel(connection: id)
        let again = await ExtensionFileChannel.current.withValue(second) {
            await d.outcome(openReq, holder: h, connection: id)
        }
        XCTAssertEqual(files.openCount(ext), 2)
        guard case .success(let opened) = again, let handle = opened["handle"]?.stringValue else { return XCTFail("a handle id") }
        let closeReq = request(.filesClose, ["handle": .string(handle)])
        let noLink = await d.outcome(closeReq, holder: h)
        XCTAssertEqual(code(noLink), .unsupported, "no connection: no handle of its own to close")
        XCTAssertTrue(store.setGrant(h, .feedFiles, false))
        let ungranted = await d.outcome(closeReq, holder: h, connection: id)
        XCTAssertEqual(code(ungranted), .notGranted)
        XCTAssertEqual(files.openCount(ext), 2)
        XCTAssertTrue(store.setGrant(h, .feedFiles, true))
        let shut = await d.outcome(closeReq, holder: h, connection: id)
        XCTAssertTrue(code(shut) == nil)
        XCTAssertEqual(files.openCount(ext), 1, "the dispatch's files.close frees the slot")
        hub.unregister(id)
        XCTAssertEqual(files.openCount(ext), 0, "the connection's end releases its handles")
    }
}

// MARK: - refs.changed (#2671)

/// A connection's pushes, decoded.
private final class RefsSink: ExtensionPushSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _pushes: [Push] = []
    var pushes: [Push] { lock.withLock { _pushes.filter { $0.event == .refsChanged } } }
    func push(_ envelope: Data) {
        guard case .push(let p)? = try? Envelope.decode(envelope) else { return }
        lock.withLock { _pushes.append(p) }
    }
}

/// #2671 (Atrium port GAP-7): refs.changed {session, refs} hangs off the X-ray refs reads that already happen (the
/// Refs tab's, refs.list's): once per change of a session's list, never for the same list again, only to subscribers
/// whose feed.files covers the session. The hub's hop and pushes run in place.
extension ExtensionFilesTests {
    private static let other = "com.example.other"

    private func hub(_ r: Rig, holders: [String: GrantHolder]) -> ExtensionFeedHub {
        let hub = ExtensionFeedHub(feeds: r.feeds, hop: { $0() }, pushRun: { queue, block in queue.sync(execute: block) })
        hub.setHolderLookup { holders[$0] }
        return hub
    }

    private func subscribed(_ hub: ExtensionFeedHub, _ record: String, _ events: [Event] = [.refsChanged]) -> (UInt64, RefsSink) {
        let sink = RefsSink()
        let id = hub.register(record: record, sink: sink)
        _ = hub.subscribe(Request(id: "s", op: .subscribe, args: .object(["events": .array(events.map { .string($0.rawValue) })])),
                          connection: id)
        return (id, sink)
    }

    private static func read(_ refs: [[String: Any]]) -> XrayRefs? { XrayRefs.parse(refsJSON(refs)) }

    private func pushedValues(_ p: Push?) -> [String] {
        guard case .array(let refs)? = p?.data["refs"] else { return [] }
        return refs.compactMap { $0["value"]?.stringValue }
    }

    /// The first read after a subscribe pushes; the same list again (even from a read that differs only in what
    /// refs.list leaves out) pushes nothing; a changed list pushes once more, with refs.list's shape.
    func testRefsChangedPushesOncePerChangeOfASessionsList() throws {
        let r = rig([])
        let hub = hub(r, holders: [ext: r.holder])
        let (_, sink) = subscribed(hub, ext)
        let a = try XCTUnwrap(Self.read([Self.ref("pull", "#12"), Self.ref("url", "https://example.com/a")]))
        hub.refsDidChange("api", a)
        XCTAssertEqual(sink.pushes.count, 1)
        XCTAssertEqual(sink.pushes.last?.data["session"]?.stringValue, "api")
        XCTAssertEqual(Set(pushedValues(sink.pushes.last)), ["#12", "https://example.com/a"])
        hub.refsDidChange("api", a)
        XCTAssertEqual(sink.pushes.count, 1, "the same list again: no push")
        let termAdded = try XCTUnwrap(Self.read([Self.ref("pull", "#12"), Self.ref("url", "https://example.com/a"), Self.ref("term", "FOO_BAR")]))
        hub.refsDidChange("api", termAdded)
        XCTAssertEqual(sink.pushes.count, 1, "a term (not one of refs.list's kinds) changes nothing refs.list lists")
        let b = try XCTUnwrap(Self.read([Self.ref("pull", "#12")]))
        hub.refsDidChange("api", b)
        XCTAssertEqual(sink.pushes.count, 2)
        XCTAssertEqual(pushedValues(sink.pushes.last), ["#12"])
        hub.refsDidChange("api", b)
        XCTAssertEqual(sink.pushes.count, 2)
        let typed = try JSONDecoder().decode(RefsList.self, from: JSONEncoder().encode(try XCTUnwrap(sink.pushes.last?.data)))
        XCTAssertEqual(typed.refs.first, SessionRef(kind: "pull", value: "#12", defined: false, count: 1))
    }

    /// QA q1724 n1: refs.changed pushes only what refs.list would answer: another Mac's "host:name" read and a name two
    /// local socket dirs share push nothing, even to an `all` scope; the one live name still pushes.
    func testRefsChangedPushesNothingForARemoteOrDuplicatedName() throws {
        let rows: [JSONValue] = [
            .object(["name": .string("api"), "group": .string("work")]),
            .object(["name": .string("api-qa"), "group": .string("qa")]),
            .object(["name": .string("api-qa"), "group": .string("qa")]),
        ]
        let r = rig([], rows: rows)
        let hub = hub(r, holders: [ext: r.holder])
        let (_, sink) = subscribed(hub, ext)
        let a = try XCTUnwrap(Self.read([Self.ref("pull", "#7")]))
        hub.refsDidChange("other-mac:api", a)
        hub.refsDidChange("api-qa", a)
        XCTAssertEqual(sink.pushes.count, 0, "a remote or duplicated name pushes nothing")
        hub.refsDidChange("api", a)
        XCTAssertEqual(sink.pushes.count, 1)
        XCTAssertEqual(sink.pushes.last?.data["session"]?.stringValue, "api")
    }

    /// Only a subscriber whose feed.files is held now and whose scope covers the session gets the push; a subscriber
    /// to another event gets none.
    func testRefsChangedGoesOnlyToFeedFilesHoldersWhoseScopeCoversTheSession() throws {
        let r = rig([])
        XCTAssertTrue(r.store.setScope(r.holder, .feedFiles, .names(["api"])))
        let o = GrantHolder(id: Self.other, trusted: true, isSystem: false, requested: [.feedFiles])
        XCTAssertTrue(r.store.setGrant(o, .feedFiles, true))
        XCTAssertTrue(r.store.setScope(o, .feedFiles, .groups(["qa"])))
        let none = GrantHolder(id: "com.example.none", trusted: true, isSystem: false, requested: [.feedFiles])
        let hub = hub(r, holders: [ext: r.holder, Self.other: o, none.id: none])
        let (_, mine) = subscribed(hub, ext)
        let (_, theirs) = subscribed(hub, Self.other)
        let (_, ungranted) = subscribed(hub, none.id)
        let (_, elsewhere) = subscribed(hub, ext, [.sessionsChanged])
        let a = try XCTUnwrap(Self.read([Self.ref("pull", "#1")]))
        hub.refsDidChange("api", a)
        hub.refsDidChange("api-qa", a)
        XCTAssertEqual(mine.pushes.compactMap { $0.data["session"]?.stringValue }, ["api"])
        XCTAssertEqual(theirs.pushes.compactMap { $0.data["session"]?.stringValue }, ["api-qa"], "api-qa is in the qa group")
        XCTAssertTrue(ungranted.pushes.isEmpty, "feed.files not held: nothing")
        XCTAssertTrue(elsewhere.pushes.isEmpty, "not subscribed to refs.changed: nothing")
    }

    /// refs.list's own read feeds refs.changed (ExtensionFiles.compute offers each read); with no refs.changed
    /// subscriber nothing is kept, so after the last one leaves the next subscriber's first read pushes again.
    func testRefsListsReadFeedsRefsChangedAndTheLastUnsubscribeForgetsTheLists() async throws {
        let src = FakeRefs()
        src.json = Self.refsJSON([Self.ref("issue", "API-7")])
        let store = ExtensionGrantStore(defaults: scratchDefaults("files-refs"), center: NotificationCenter())
        final class HubBox: @unchecked Sendable { var hub: ExtensionFeedHub? }
        let box = HubBox()
        let files = ExtensionFiles(source: src, audit: nil, recordRead: { box.hub?.refsDidChange($0, $1) })
        let feeds = ExtensionFeeds(sources: FakeRows(Self.defaultRows), grants: store, files: files)
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedFiles])
        XCTAssertTrue(store.setGrant(h, .feedFiles, true))
        let hub = ExtensionFeedHub(feeds: feeds, hop: { $0() }, pushRun: { queue, block in queue.sync(execute: block) })
        hub.setHolderLookup { $0 == h.id ? h : nil }
        box.hub = hub
        let (id, sink) = subscribed(hub, ext)
        let out = await files.refsList(request(.refsList, ["session": .string("api")]), h, feeds: feeds)
        XCTAssertEqual(values(out), ["API-7"])
        XCTAssertEqual(sink.pushes.count, 1, "refs.list's read is a read")
        XCTAssertEqual(pushedValues(sink.pushes.last), ["API-7"])
        hub.unregister(id)
        let (_, again) = subscribed(hub, ext)
        let a = try XCTUnwrap(Self.read([Self.ref("issue", "API-7")]))
        hub.refsDidChange("api", a)
        XCTAssertEqual(again.pushes.count, 1, "a new subscriber's first read pushes, even of the list sent before")
    }

    /// The store hands each read to its listener and keeps nothing; with no listener a read is dropped.
    func testTheRefsStoreHandsEachReadToItsListener() throws {
        let store = ExtensionFeedXrayRefs()
        final class Seen: @unchecked Sendable { let lock = NSLock(); var names: [String] = [] }
        let seen = Seen()
        let a = try XCTUnwrap(Self.read([Self.ref("pull", "#1")]))
        store.record("api", a)
        store.setListener { name, _ in seen.lock.withLock { seen.names.append(name) } }
        store.record("api", a)
        store.record("api-qa", a)
        XCTAssertEqual(seen.lock.withLock { seen.names }, ["api", "api-qa"])
    }
}
