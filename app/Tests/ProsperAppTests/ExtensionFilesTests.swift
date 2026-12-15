import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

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
                      connection: UInt64 = 1) async -> (outcome: Reply.Outcome, handle: FileHandle?) {
        let channel = ExtensionFileChannel(connection: connection)
        let req = request(.filesOpen, ["session": .string(session), "path": .string(path)])
        let files = r.files, holder = r.holder, feeds = r.feeds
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
        hub.unregister(id)
        XCTAssertEqual(files.openCount(ext), 0, "the connection's end releases its handles")
    }
}
