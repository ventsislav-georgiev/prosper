@testable import ProsperExtensions
import Foundation
import ProsperExtensionKit
import SQLite3
import XCTest
@testable import ProsperApp
import ProsperEngineKernel
import ProsperLedger
@testable import ProsperAgentPool

/// #2663: ledger.questions and ledger.changed (docs/extension-api-v2.md section 4, phase 5b) over temp SQLite files
/// built here with the agent kit's questions table, a scratch grant store and scratch path settings, a fake watcher and
/// an injected clock. SecretPaths.home points at a temp home with a fake secret root (.ssh) and a fake ~/.claude. No
/// real home, no real ledger, no NSOpenPanel (the chooser is a seam), no FSEvents.
final class ExtensionLedgerTests: XCTestCase {
    private let ext = "com.example.board"

    /// The agent kit's questions table, verbatim.
    static let schema = """
        CREATE TABLE questions (project TEXT NOT NULL, qid TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL DEFAULT '', ruling TEXT NOT NULL DEFAULT '', status TEXT NOT NULL CHECK(status IN ('OPEN','ANSWERED','DROPPED','NOTE')), asked_at TEXT NOT NULL, answered_at TEXT, version INTEGER NOT NULL DEFAULT 1 CHECK(version > 0), updated_by TEXT NOT NULL, session TEXT, PRIMARY KEY (project, qid));
        """

    // MARK: fakes

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _t: TimeInterval = 1_000
        private var queued: [@Sendable () -> Void] = []
        private var _waits: [TimeInterval] = []
        var t: TimeInterval { get { lock.withLock { _t } } set { lock.withLock { _t = newValue } } }
        var waits: [TimeInterval] { lock.withLock { _waits } }
        func schedule(_ s: TimeInterval, _ b: @escaping @Sendable () -> Void) {
            lock.withLock { _waits.append(s); queued.append(b) }
        }
        func runQueued() {
            let q = lock.withLock { () -> [@Sendable () -> Void] in let q = queued; queued = []; return q }
            for b in q { b() }
        }
    }

    private final class FakeWatcher: ExtensionLedgerWatcher, @unchecked Sendable {
        private let lock = NSLock()
        private var _watches: [(key: String, target: ExtensionLedgerWatchTarget)] = []
        private var _stops: [String] = []
        private var _onChange: [String: @Sendable () -> Void] = [:]
        var watches: [(key: String, target: ExtensionLedgerWatchTarget)] { lock.withLock { _watches } }
        var stops: [String] { lock.withLock { _stops } }
        func watch(key: String, target: ExtensionLedgerWatchTarget, onChange: @escaping @Sendable () -> Void) {
            lock.withLock { _watches.append((key, target)); _onChange[key] = onChange }
        }
        func stop(key: String) { lock.withLock { _stops.append(key); _onChange[key] = nil } }
        /// One change of `key`'s files, as FSEvents would report it; false when `key` is not watched.
        @discardableResult
        func fire(_ key: String) -> Bool {
            guard let f = lock.withLock({ _onChange[key] }) else { return false }
            f()
            return true
        }
    }

    private final class NoSources: ExtensionFeedSources, @unchecked Sendable {
        func sessionRows() -> [JSONValue] { [] }
        func questions() -> [String: [Question]] { [:] }
        func poolStatus() -> CCPoolStatus? { nil }
    }

    private final class Sink: ExtensionPushSink, @unchecked Sendable {
        private let lock = NSLock()
        private var _pushes: [Push] = []
        var pushes: [Push] { lock.withLock { _pushes } }
        func push(_ envelope: Data) {
            guard case .push(let p)? = try? Envelope.decode(envelope) else { return }
            lock.withLock { _pushes.append(p) }
        }
        func of(_ e: Event) -> [Push] { pushes.filter { $0.event == e } }
    }

    private struct Rig {
        let ledger: ExtensionLedger
        let paths: ExtensionLedgerPaths
        let watcher: FakeWatcher
        let store: ExtensionGrantStore
        let clock: Clock
        let audit: ExtensionAuditLog
        let holder: GrantHolder
        let feeds: ExtensionFeeds
    }

    private var savedHome = ""
    private var home: URL!
    private var work: URL!

    override func setUp() {
        super.setUp()
        savedHome = SecretPaths.home
        home = tempDir("ledger-home")
        work = tempDir("ledger-work")
        SecretPaths.home = home.path
        try? FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
    }

    override func tearDown() {
        SecretPaths.home = savedHome
        super.tearDown()
    }

    private func rig(grant: Bool = true, paths given: ExtensionLedgerPaths? = nil) -> Rig {
        let store = ExtensionGrantStore(defaults: scratchDefaults("ledger-grants"), center: NotificationCenter())
        let paths = given ?? ExtensionLedgerPaths(defaults: scratchDefaults("ledger-paths"))
        let watcher = FakeWatcher()
        let clock = Clock()
        let audit = ExtensionAuditLog(directory: tempDir("ledger-audit"))
        let ledger = ExtensionLedger(paths: paths, watcher: watcher, audit: audit, now: { clock.t })
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedLedger])
        if grant { XCTAssertTrue(store.setGrant(h, .feedLedger, true)) }
        let feeds = ExtensionFeeds(sources: NoSources(), grants: store, ledger: ledger)
        return Rig(ledger: ledger, paths: paths, watcher: watcher, store: store, clock: clock, audit: audit, holder: h,
                   feeds: feeds)
    }

    // MARK: the ledger file

    private static func exec(_ db: OpaquePointer?, _ sql: String) -> Int32 { sqlite3_exec(db, sql, nil, nil, nil) }

    /// One question row as the kit writes it.
    private struct Q {
        var project = "prosper", qid: String, title: String, status = "OPEN", askedAt: String, session: String? = nil, body = ""
    }

    private static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }

    /// A WAL ledger at `name` in the work dir with `qs` in it; `schema: false` leaves the questions table out.
    private func makeLedger(_ qs: [Q], name: String = "ledger.sqlite3", schema: Bool = true) -> String {
        let path = work.appendingPathComponent(name).path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(Self.exec(db, "PRAGMA journal_mode=WAL;"), SQLITE_OK)
        if schema { XCTAssertEqual(Self.exec(db, Self.schema), SQLITE_OK) } else {
            XCTAssertEqual(Self.exec(db, "CREATE TABLE other (x TEXT);"), SQLITE_OK)
        }
        insert(qs, into: db)
        return path
    }

    private func insert(_ qs: [Q], into db: OpaquePointer?) {
        XCTAssertEqual(Self.exec(db, "BEGIN;"), SQLITE_OK)
        for q in qs {
            let session = q.session.map(Self.quoted) ?? "NULL"
            let sql = "INSERT INTO questions (project, qid, title, status, asked_at, updated_by, body, session) VALUES ("
                + [q.project, q.qid, q.title, q.status, q.askedAt, "worker", q.body].map(Self.quoted).joined(separator: ", ")
                + ", \(session));"
            XCTAssertEqual(Self.exec(db, sql), SQLITE_OK, sql)
        }
        XCTAssertEqual(Self.exec(db, "COMMIT;"), SQLITE_OK)
    }

    // MARK: helpers

    private func request(_ args: [String: JSONValue] = [:]) -> Request {
        Request(id: "1", op: .ledgerQuestions, args: .object(args))
    }

    private func questions(_ o: Reply.Outcome) -> [JSONValue]? {
        guard case .success(let v) = o, case .array(let a)? = v["questions"] else { return nil }
        return a
    }

    private func failure(_ o: Reply.Outcome) -> ReplyError? {
        if case .failure(let e) = o { return e }
        return nil
    }

    private func ids(_ o: Reply.Outcome) -> [String] { (questions(o) ?? []).compactMap { $0["id"]?.stringValue } }

    // MARK: mapping and order

    func testMappingAndOrderOpenFirstThenNewestAsked() async {
        let r = rig()
        let path = makeLedger([
            Q(qid: "Q1", title: "old open", askedAt: "2026-12-01T10:00:00Z", session: "api"),
            Q(qid: "Q2", title: "answered newest", status: "ANSWERED", askedAt: "2026-12-14T10:00:00Z"),
            Q(qid: "Q3", title: "new open", askedAt: "2026-12-10T10:00:00Z"),
            Q(project: "atrium", qid: "Q4", title: "a note", status: "NOTE", askedAt: "2026-12-12T10:00:00Z"),
            Q(qid: "Q5", title: "dropped", status: "DROPPED", askedAt: "2026-12-13T10:00:00Z", session: "api-qa"),
        ])
        XCTAssertTrue(r.paths.set(ext, path))
        let out = await r.ledger.questions(request(), r.holder)
        XCTAssertEqual(ids(out), ["Q3", "Q1", "Q2", "Q5", "Q4"], "OPEN first, then asked_at newest first")
        let q1 = questions(out)?.first { $0["id"]?.stringValue == "Q1" }
        XCTAssertEqual(q1, .object(["id": .string("Q1"), "project": .string("prosper"), "text": .string("old open"),
                                    "asked_at": .string("2026-12-01T10:00:00Z"), "state": .string("open"), "body": .string(""),
                                    "session": .string("api")]))
        let q4 = questions(out)?.first { $0["id"]?.stringValue == "Q4" }
        XCTAssertEqual(q4?["state"]?.stringValue, "note")
        XCTAssertEqual(q4?["project"]?.stringValue, "atrium")
        XCTAssertTrue(q4?["session"] == nil, "a null session is left out")
        let states = (questions(out) ?? []).compactMap { $0["state"]?.stringValue }
        XCTAssertEqual(Set(states), ["open", "answered", "dropped", "note"], "status lowercased")
    }

    func testAtMost500RowsAndTheOpenOnesKept() async {
        let r = rig()
        var qs: [Q] = []
        for i in 0..<600 {
            qs.append(Q(qid: String(format: "Q%03d", i), title: "t\(i)", status: i < 10 ? "OPEN" : "ANSWERED",
                        askedAt: String(format: "2026-12-01T00:%02d:%02dZ", i / 60, i % 60)))
        }
        XCTAssertTrue(r.paths.set(ext, makeLedger(qs)))
        let got = ids(await r.ledger.questions(request(), r.holder))
        XCTAssertEqual(got.count, 500)
        XCTAssertEqual(Array(got.prefix(10)), (0..<10).reversed().map { String(format: "Q%03d", $0) })
        XCTAssertEqual(ExtensionLedger.read(r.paths.path(ext) ?? "", project: nil, state: nil, limit: 10_000)?.count, 500,
                       "the cap holds whatever limit a caller passes")
    }

    // MARK: filters

    func testProjectAndStateFilters() async {
        let r = rig()
        XCTAssertTrue(r.paths.set(ext, makeLedger([
            Q(qid: "Q1", title: "a", askedAt: "2026-12-01T00:00:00Z"),
            Q(qid: "Q2", title: "b", status: "ANSWERED", askedAt: "2026-12-02T00:00:00Z"),
            Q(project: "atrium", qid: "Q3", title: "c", askedAt: "2026-12-03T00:00:00Z"),
        ])))
        let byProject = await r.ledger.questions(request(["project": .string("atrium")]), r.holder)
        XCTAssertEqual(ids(byProject), ["Q3"])
        r.clock.t += 2
        let byState = await r.ledger.questions(request(["state": .string("answered")]), r.holder)
        XCTAssertEqual(ids(byState), ["Q2"])
        r.clock.t += 2
        let both = await r.ledger.questions(request(["state": .string("OPEN"), "project": .string("prosper")]), r.holder)
        XCTAssertEqual(ids(both), ["Q1"], "the state is case-folded; both filters apply")
        r.clock.t += 2
        let none = await r.ledger.questions(request(["project": .null]), r.holder)
        XCTAssertEqual(ids(none).count, 3, "null is no filter")
        for bad: [String: JSONValue] in [["state": .string("parked")], ["project": .int(3)], ["state": .bool(true)]] {
            r.clock.t += 2
            let e = failure(await r.ledger.questions(request(bad), r.holder))
            XCTAssertEqual(e?.code, .failed, "\(bad)")
            XCTAssertEqual(e?.message, ExtensionLedger.argsMessage, "\(bad)")
        }
    }

    // MARK: the path

    func testNoPathSetAnswersFailedWithTheSettingsMessage() async {
        let r = rig()
        let e = failure(await r.ledger.questions(request(), r.holder))
        XCTAssertEqual(e?.code, .failed)
        XCTAssertEqual(e?.message, "no ledger file is set for this extension in Settings")
        XCTAssertEqual(r.audit.read(ext: ext, limit: 5).last?.outcome, "refused")
    }

    func testSecretPathsAreRefusedWhenSetAndWhenRead() async throws {
        let r = rig()
        let ssh = home.appendingPathComponent(".ssh/ledger.sqlite3").path
        let claude = home.appendingPathComponent(".claude/ledger.sqlite3").path
        XCTAssertTrue(FileManager.default.createFile(atPath: ssh, contents: Data()))
        XCTAssertTrue(FileManager.default.createFile(atPath: claude, contents: Data()))
        XCTAssertFalse(r.paths.set(ext, ssh), "a secret root")
        XCTAssertFalse(r.paths.set(ext, claude), "inside ~/.claude")
        XCTAssertFalse(r.paths.set(ext, "relative/ledger.sqlite3"))
        XCTAssertTrue(r.paths.path(ext) == nil, "nothing stored")
        // a symlink outside to a secret file is judged on what it resolves to
        let link = work.appendingPathComponent("link.sqlite3").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: ssh)
        XCTAssertFalse(r.paths.set(ext, link))
        // a stored path that is secret now (written by another build, or a folder swapped since) is refused at read
        let d = scratchDefaults("ledger-paths-secret")
        d.set(try JSONEncoder().encode([ext: ssh]), forKey: ExtensionLedgerPaths.storeKey)
        let r2 = rig(paths: ExtensionLedgerPaths(defaults: d))
        let e = failure(await r2.ledger.questions(request(), r2.holder))
        XCTAssertEqual(e?.code, .failed)
        XCTAssertEqual(e?.message, ExtensionLedger.refusedPathMessage)
    }

    func testAPathIsStoredResolvedAndPersisted() throws {
        let d = scratchDefaults("ledger-paths-persist")
        let paths = ExtensionLedgerPaths(defaults: d)
        let real = makeLedger([])
        let link = work.appendingPathComponent("alias.sqlite3").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        XCTAssertTrue(paths.set(ext, link))
        XCTAssertEqual(paths.path(ext), SecretPaths.resolve(real))
        XCTAssertEqual(ExtensionLedgerPaths(defaults: d).path(ext), SecretPaths.resolve(real), "read back by a new store")
        XCTAssertTrue(paths.set(ext, nil))
        XCTAssertTrue(ExtensionLedgerPaths(defaults: d).path(ext) == nil)
    }

    // MARK: read-only

    func testTheHandleIsReadOnlyAndAMissingFileIsNotCreated() {
        let path = makeLedger([Q(qid: "Q1", title: "a", askedAt: "2026-12-01T00:00:00Z")])
        let db = ExtensionLedger.openReadOnly(path)
        XCTAssertTrue(db != nil)
        defer { sqlite3_close_v2(db) }
        let rc = Self.exec(db, "INSERT INTO questions (project, qid, title, status, asked_at, updated_by) VALUES ('p', 'Q9', 't', 'OPEN', 'x', 'w');")
        XCTAssertEqual(rc, SQLITE_READONLY, "a write through the feed's handle fails")
        let missing = work.appendingPathComponent("none.sqlite3").path
        XCTAssertTrue(ExtensionLedger.openReadOnly(missing) == nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing), "read-only never creates the file")
    }

    func testMissingTableBadFileAndMissingFileAnswerFailedWithOneMessage() async {
        let r = rig()
        let noTable = makeLedger([], name: "other.sqlite3", schema: false)
        let notSQLite = work.appendingPathComponent("junk.sqlite3").path
        XCTAssertTrue(FileManager.default.createFile(atPath: notSQLite, contents: Data(repeating: 0x41, count: 4096)))
        let gone = work.appendingPathComponent("gone.sqlite3").path
        for p in [noTable, notSQLite, gone] {
            XCTAssertTrue(r.paths.set(ext, p), p)
            r.clock.t += 2
            let e = failure(await r.ledger.questions(request(), r.holder))
            XCTAssertEqual(e?.code, .failed, p)
            XCTAssertEqual(e?.message, ExtensionLedger.unreadMessage, p)
        }
    }

    // MARK: rate

    func testOneReadPerExtensionPerSecond() async {
        let r = rig()
        XCTAssertTrue(r.paths.set(ext, makeLedger([Q(qid: "Q1", title: "a", askedAt: "2026-12-01T00:00:00Z")])))
        let first = await r.ledger.questions(request(), r.holder)
        XCTAssertEqual(ids(first), ["Q1"])
        r.clock.t += 0.5
        let soon = await r.ledger.questions(request(), r.holder)
        XCTAssertEqual(failure(soon)?.code, .rateLimited)
        XCTAssertEqual(failure(soon)?.message, ExtensionLedger.rateMessage)
        let other = GrantHolder(id: "com.example.other", trusted: true, isSystem: false, requested: [.feedLedger])
        XCTAssertTrue(r.paths.set(other.id, r.paths.path(ext)))
        let others = await r.ledger.questions(request(), other)
        XCTAssertEqual(ids(others), ["Q1"], "another extension has its own slot")
        r.clock.t += 0.5
        let later = await r.ledger.questions(request(), r.holder)
        XCTAssertEqual(ids(later), ["Q1"], "a second later it reads again")
    }

    // MARK: grants

    func testWithoutFeedLedgerThePullAndTheSubscribeAreNotGranted() async {
        let r = rig(grant: false)
        XCTAssertTrue(r.paths.set(ext, makeLedger([])))
        let hub = ExtensionFeedHub(feeds: r.feeds)
        let d = ExtensionXPCDispatch.feeds(grants: r.store, audit: nil, hub: hub)
        let conn = hub.register(record: ext, sink: Sink(), holder: { [h = r.holder] in h })
        let pull = await d.outcome(request(), holder: r.holder)
        XCTAssertEqual(failure(pull)?.code, .notGranted)
        let sub = await d.outcome(Request(id: "2", op: .subscribe, args: .object(["events": .array([.string("ledger.changed")])])),
                                  holder: r.holder, connection: conn)
        XCTAssertEqual(failure(sub)?.code, .notGranted)
        XCTAssertTrue(r.watcher.watches.isEmpty, "nothing watched without the grant")
        XCTAssertTrue(r.store.setGrant(r.holder, .feedLedger, true))
        let served = await d.outcome(request(), holder: r.holder)
        XCTAssertTrue(questions(served) != nil, "served once feed.ledger is held")
    }

    // MARK: ledger.changed

    func testAWALWriteSendsOneDebouncedLedgerChangedToThatRecordOnly() async throws {
        let r = rig()
        let path = makeLedger([Q(qid: "Q1", title: "a", askedAt: "2026-12-01T00:00:00Z")])
        XCTAssertTrue(r.paths.set(ext, path))
        let clock = r.clock
        let hub = ExtensionFeedHub(feeds: r.feeds, now: { clock.t }, schedule: { clock.schedule($0, $1) },
                                   pushRun: { _, b in b() })
        let d = ExtensionXPCDispatch.feeds(grants: r.store, audit: nil, hub: hub)
        let sink = Sink(), otherSink = Sink()
        let mine = r.holder
        let conn = hub.register(record: ext, sink: sink, holder: { mine })
        let otherHolder = GrantHolder(id: "com.example.other", trusted: true, isSystem: false, requested: [.feedLedger])
        XCTAssertTrue(r.store.setGrant(otherHolder, .feedLedger, true))
        XCTAssertTrue(r.paths.set(otherHolder.id, makeLedger([], name: "other.sqlite3")))
        let otherConn = hub.register(record: otherHolder.id, sink: otherSink, holder: { otherHolder })
        let subscribe = Request(id: "2", op: .subscribe, args: .object(["events": .array([.string("ledger.changed")])]))
        let subscribed = await d.outcome(subscribe, holder: r.holder, connection: conn)
        XCTAssertTrue(failure(subscribed) == nil, "subscribed with feed.ledger")
        XCTAssertEqual(hub.events(conn), [.ledgerChanged])
        _ = await d.outcome(subscribe, holder: otherHolder, connection: otherConn)
        let real = try XCTUnwrap(r.paths.path(ext))
        XCTAssertEqual(r.watcher.watches.first { $0.key == ext }?.target, ExtensionLedgerWatchTarget(real), "the db and its -wal")
        XCTAssertTrue(r.ledger.isWatched(ext))

        // a real write into the WAL, then the burst of change events it makes
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        insert([Q(qid: "Q2", title: "b", askedAt: "2026-12-02T00:00:00Z")], into: db)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "-wal"), "the write went to the WAL")
        sqlite3_close(db)
        XCTAssertTrue(r.watcher.fire(ext))
        XCTAssertTrue(r.watcher.fire(ext))
        XCTAssertTrue(r.watcher.fire(ext))
        XCTAssertTrue(sink.of(.ledgerChanged).isEmpty, "nothing before the debounce ends")
        XCTAssertEqual(r.clock.waits, [0.25, 0.25, 0.25])
        r.clock.runQueued()
        XCTAssertEqual(sink.of(.ledgerChanged).count, 1, "one ledger.changed for the burst")
        XCTAssertEqual(sink.of(.ledgerChanged).last?.data, .object([:]))
        XCTAssertTrue(otherSink.of(.ledgerChanged).isEmpty, "another record's file did not change")
        r.clock.t += 2
        let again = await r.ledger.questions(request(), r.holder)
        XCTAssertEqual(ids(again), ["Q2", "Q1"], "the pull reads the new row")

        // revoked: the next change sends nothing
        XCTAssertTrue(r.store.revoke(ext, .feedLedger))
        XCTAssertTrue(r.watcher.fire(ext))
        r.clock.runQueued()
        XCTAssertEqual(sink.of(.ledgerChanged).count, 1)

        // the record's last subscriber leaves: its file is watched no more
        hub.unregister(conn)
        XCTAssertFalse(r.ledger.isWatched(ext))
        XCTAssertEqual(r.watcher.stops, [ext])
        XCTAssertTrue(r.ledger.isWatched(otherHolder.id), "the other record keeps its watch")
    }

    func testAPathChangedInSettingsIsWatchedAndAClearedOneIsNot() throws {
        let r = rig()
        let first = makeLedger([], name: "a.sqlite3"), second = makeLedger([], name: "b.sqlite3")
        XCTAssertTrue(r.paths.set(ext, first))
        r.ledger.watch(record: ext, onChange: {})
        XCTAssertTrue(r.paths.set(ext, second))
        let real = try XCTUnwrap(SecretPaths.resolve(second))
        XCTAssertEqual(r.watcher.watches.last?.target, ExtensionLedgerWatchTarget(real))
        XCTAssertEqual(r.watcher.watches.count, 2)
        XCTAssertTrue(r.paths.set(ext, nil))
        XCTAssertEqual(r.watcher.stops, [ext], "no file: no watch")
        XCTAssertTrue(r.paths.set("com.example.unwatched", first))
        XCTAssertEqual(r.watcher.watches.count, 2, "a record nobody subscribed for is not watched")
    }

    // MARK: QA q1692 r1: the watch decision and the watcher call under one lock

    /// The record's last subscriber leaves, then a new connection of it subscribes: the watch is live again.
    func testTheLastUnregisterThenASubscribeLeavesTheWatchLive() async {
        let r = rig()
        XCTAssertTrue(r.paths.set(ext, makeLedger([])))
        let clock = r.clock
        let hub = ExtensionFeedHub(feeds: r.feeds, now: { clock.t }, schedule: { clock.schedule($0, $1) },
                                   pushRun: { _, b in b() })
        let d = ExtensionXPCDispatch.feeds(grants: r.store, audit: nil, hub: hub)
        let subscribe = Request(id: "2", op: .subscribe, args: .object(["events": .array([.string("ledger.changed")])]))
        let first = hub.register(record: ext, sink: Sink(), holder: { [h = r.holder] in h })
        _ = await d.outcome(subscribe, holder: r.holder, connection: first)
        XCTAssertTrue(r.ledger.isWatched(ext))
        hub.unregister(first)
        XCTAssertFalse(r.ledger.isWatched(ext), "the last subscriber left")
        XCTAssertEqual(r.watcher.stops, [ext])
        let second = hub.register(record: ext, sink: Sink(), holder: { [h = r.holder] in h })
        _ = await d.outcome(subscribe, holder: r.holder, connection: second)
        XCTAssertTrue(r.ledger.isWatched(ext), "the new subscriber's watch is live")
        XCTAssertEqual(r.watcher.watches.filter { $0.key == ext }.count, 2, "watched again")
        XCTAssertEqual(r.watcher.stops, [ext], "and not stopped after")
        XCTAssertTrue(r.watcher.fire(ext), "the fake holds the live watch")
    }

    /// One of two connections of a record leaves: the hub's recheck (under the ledger's lock) finds the other, so the
    /// watch stays. Red when the hub's `wanted` answers false.
    func testAConnectionLeavingWhileAnotherOfTheRecordSubscribesKeepsTheWatch() async {
        let r = rig()
        XCTAssertTrue(r.paths.set(ext, makeLedger([])))
        let hub = ExtensionFeedHub(feeds: r.feeds, pushRun: { _, b in b() })
        let d = ExtensionXPCDispatch.feeds(grants: r.store, audit: nil, hub: hub)
        let subscribe = Request(id: "2", op: .subscribe, args: .object(["events": .array([.string("ledger.changed")])]))
        let a = hub.register(record: ext, sink: Sink(), holder: { [h = r.holder] in h })
        let b = hub.register(record: ext, sink: Sink(), holder: { [h = r.holder] in h })
        _ = await d.outcome(subscribe, holder: r.holder, connection: a)
        _ = await d.outcome(subscribe, holder: r.holder, connection: b)
        XCTAssertEqual(r.watcher.watches.count, 1, "one watch per record")
        XCTAssertTrue(hub.hasLedgerSubscriber(ext))
        hub.unregister(a)
        XCTAssertTrue(r.ledger.isWatched(ext), "b still subscribes")
        XCTAssertTrue(r.watcher.stops.isEmpty)
        hub.unregister(b)
        XCTAssertFalse(r.ledger.isWatched(ext))
        XCTAssertFalse(hub.hasLedgerSubscriber(ext))
        XCTAssertEqual(r.watcher.stops, [ext])
    }

    /// The interleaving QA found, played on the ledger: the hub decided "last subscriber gone", a subscribe of the record
    /// landed (its watch found the record watched and left it), then the unwatch runs. Its recheck under the lock sees
    /// the subscriber and keeps the watch. And a watch whose subscriber is already gone again starts nothing.
    func testTheUnwatchAndTheWatchRecheckTheSubscribersUnderTheLock() {
        let r = rig()
        XCTAssertTrue(r.paths.set(ext, makeLedger([])))
        r.ledger.watch(record: ext, onChange: {})
        r.ledger.watch(record: ext, onChange: {}, wanted: { true })   // the late subscribe: already watched
        XCTAssertEqual(r.watcher.watches.count, 1)
        r.ledger.unwatch(record: ext, wanted: { true })               // a subscriber is there now
        XCTAssertTrue(r.ledger.isWatched(ext), "kept: a subscriber came back before the stop")
        XCTAssertTrue(r.watcher.stops.isEmpty)
        r.ledger.unwatch(record: ext, wanted: { false })
        XCTAssertFalse(r.ledger.isWatched(ext))
        XCTAssertEqual(r.watcher.stops, [ext])
        r.ledger.watch(record: ext, onChange: {}, wanted: { false })  // the subscriber left before the watch ran
        XCTAssertFalse(r.ledger.isWatched(ext), "no watch left behind for a subscriber that is gone")
        XCTAssertEqual(r.watcher.watches.count, 1)
    }

    // MARK: QA q1692 r2 and r4: the live watcher

    /// r4: a ledger at /x/y/ledger.sqlite3 is watched as its folder /x/y, kept to the database and its -wal.
    func testTheWatchTargetIsTheFolderKeptToTheDatabaseAndItsWAL() {
        let t = ExtensionLedger.watchTarget("/x/y/ledger.sqlite3")
        XCTAssertEqual(t.folder, "/x/y")
        XCTAssertEqual(t.names, ["ledger.sqlite3", "ledger.sqlite3-wal"])
        XCTAssertTrue(t.touches(["/x/y/ledger.sqlite3-wal"], more: 0), "the -wal, made after the watch started")
        XCTAssertTrue(t.touches(["/x/y/notes.txt", "/x/y/ledger.sqlite3"], more: 0), "the database")
        XCTAssertTrue(t.touches(["/private/x/y/ledger.sqlite3-wal"], more: 0), "FSEvents' /private spelling")
        XCTAssertTrue(t.touches(["/X/Y/ledger.sqlite3"], more: 0), "the volume's case")
        XCTAssertFalse(t.touches(["/x/y/notes.txt"], more: 0), "another file of the folder")
        XCTAssertFalse(t.touches(["/x/y/ledger.sqlite3-shm", "/x/y/ledger.sqlite3-journal"], more: 0))
        XCTAssertFalse(t.touches(["/x/y/sub/ledger.sqlite3"], more: 0), "a subfolder's file of the same name")
        XCTAssertFalse(t.touches([], more: 0))
        XCTAssertTrue(t.touches(["/x/y/notes.txt"], more: 3), "paths past the cap may hold the ledger's")
    }

    /// Collects the live watcher's operations (its `run` seam) so a row runs them on main itself.
    private final class Ops: @unchecked Sendable {
        private let lock = NSLock()
        private var _ops: [@MainActor @Sendable () -> Void] = []
        private var _fired = 0
        var count: Int { lock.withLock { _ops.count } }
        var fired: Int { lock.withLock { _fired } }
        func add(_ op: @escaping @MainActor @Sendable () -> Void) { lock.withLock { _ops.append(op) } }
        func fire() { lock.withLock { _fired += 1 } }
        func take() -> [@MainActor @Sendable () -> Void] { lock.withLock { let o = _ops; _ops = []; return o } }
    }

    /// r2: watch and stop go through one run path in call order (a Clear quickly followed by a set ends watched). r4:
    /// the live watch is on the folder and only the ledger's names reach onChange. ExtensionFSWatch.shared on a temp
    /// folder, its events given through its `deliver` seam and its flush run in place (its `schedule` seam).
    @MainActor
    func testTheLiveWatcherRunsWatchAndStopInCallOrderOnTheFolder() throws {
        let fs = ExtensionFSWatch.shared
        let savedSchedule = fs.schedule
        let key = "com.example.live-ledger", id = LiveExtensionLedgerWatcher.watchID(key)
        defer {
            fs.removeAll(extensionID: id)
            fs.schedule = savedSchedule
        }
        fs.schedule = { _, work in MainActor.assumeIsolated { work() } }
        let folder = try XCTUnwrap(SecretPaths.resolve(tempDir("ledger-live").path))
        let target = ExtensionLedgerWatchTarget(folder + "/ledger.sqlite3")
        let ops = Ops()
        let w = LiveExtensionLedgerWatcher(run: { ops.add($0) })
        w.watch(key: key, target: target, onChange: { ops.fire() })
        w.stop(key: key)                                    // Clear
        w.watch(key: key, target: target, onChange: { ops.fire() })   // then set
        XCTAssertEqual(ops.count, 3, "every operation on the one path, none started on its own")
        XCTAssertFalse(fs.deliver([folder + "/ledger.sqlite3"], extensionID: id, path: folder), "nothing ran yet")
        for op in ops.take() { op() }
        XCTAssertTrue(fs.deliver([folder + "/notes.txt"], extensionID: id, path: folder), "the folder is watched")
        XCTAssertEqual(ops.fired, 0, "another file of the folder")
        XCTAssertTrue(fs.deliver([folder + "/ledger.sqlite3-wal"], extensionID: id, path: folder))
        XCTAssertEqual(ops.fired, 1, "the -wal, which did not exist when the watch started")
        w.stop(key: key)
        for op in ops.take() { op() }
        XCTAssertFalse(fs.deliver([folder + "/ledger.sqlite3"], extensionID: id, path: folder), "stopped")
    }

    // MARK: Settings

    @MainActor
    func testSettingsRowSetsRefusesAndClearsTheLedgerFile() throws {
        let paths = ExtensionLedgerPaths(defaults: scratchDefaults("ledger-settings"))
        let store = ExtensionGrantStore(defaults: scratchDefaults("ledger-settings-grants"), center: NotificationCenter())
        let log = ExtensionAuditLog(directory: tempDir("ledger-settings-audit"))
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedLedger])
        XCTAssertTrue(store.setGrant(h, .feedLedger, true))   // #2664: the row needs the grant on
        let model = ExtensionGrantsModel(holder: h, store: store, log: log, center: NotificationCenter(), ledgerPaths: paths)
        XCTAssertTrue(model.showsLedgerFile)
        XCTAssertTrue(model.ledgerPath == nil)
        let file = URL(fileURLWithPath: makeLedger([]))
        var asked = 0
        model.chooseLedgerFile = { done in asked += 1; done(file) }
        model.pickLedgerFile()
        XCTAssertEqual(asked, 1, "the chooser seam, never a panel")
        XCTAssertEqual(model.ledgerPath, SecretPaths.resolve(file.path))
        XCTAssertEqual(paths.path(ext), SecretPaths.resolve(file.path))
        XCTAssertEqual(log.read(ext: ext, limit: 5).last?.op, "ledger")
        let secret = home.appendingPathComponent(".ssh/ledger.sqlite3")
        model.setLedgerFile(secret)
        XCTAssertEqual(model.status, ExtensionGrantsModel.ledgerRefused)
        XCTAssertEqual(paths.path(ext), SecretPaths.resolve(file.path), "a refused pick keeps the file set")
        model.setLedgerFile(nil)
        XCTAssertEqual(paths.path(ext), SecretPaths.resolve(file.path), "a cancel changes nothing")
        model.clearLedgerFile()
        XCTAssertTrue(paths.path(ext) == nil)
        XCTAssertTrue(model.ledgerPath == nil)
        let without = ExtensionGrantsModel(holder: GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedSessions]),
                                           store: store, log: nil, center: NotificationCenter(), ledgerPaths: paths)
        XCTAssertFalse(without.showsLedgerFile, "only an extension that asks for feed.ledger gets the row")
        without.setLedgerFile(file)
        XCTAssertTrue(paths.path(ext) == nil, "and cannot set one")
    }
}

// MARK: - body and ledger.projects (#2671)

/// #2671 (Atrium port GAP-8): each ledger.questions row carries its body, at most 8 KB cut at a UTF-8 boundary, and
/// ledger.projects reads the same file's projects as {rows:[{name, paths}]}, behind feed.ledger. Temp ledgers only.
extension ExtensionLedgerTests {
    /// The kit's projects table, verbatim.
    private static let projectsSchema = """
        CREATE TABLE projects (name TEXT PRIMARY KEY, alias_of TEXT, paths TEXT NOT NULL DEFAULT '', trailer TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL);
        """

    /// A ledger with the questions table and a projects table holding `projects` (name, paths).
    private func makeProjectsLedger(_ projects: [(String, String)], name: String = "projects.sqlite3") -> String {
        let path = makeLedger([], name: name)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(Self.exec(db, Self.projectsSchema), SQLITE_OK)
        for (n, p) in projects {
            let sql = "INSERT INTO projects (name, paths, created_at) VALUES (\(Self.quoted(n)), \(Self.quoted(p)), '2026-12-01');"
            XCTAssertEqual(Self.exec(db, sql), SQLITE_OK, sql)
        }
        return path
    }

    private func projectRows(_ o: Reply.Outcome) -> [JSONValue]? {
        guard case .success(let v) = o, case .array(let a)? = v["rows"] else { return nil }
        return a
    }

    private func projectsRequest() -> Request { Request(id: "p", op: .ledgerProjects) }

    /// A body under the cap is whole; a longer one is cut to at most 8192 bytes, back to the start of the character the
    /// cut would split (never part of one); an empty body is "".
    func testABodyIsCutTo8KAtAUTF8Boundary() async {
        let r = rig()
        let long = "x" + String(repeating: "é", count: 5_000)   // 1 + 10,000 bytes: byte 8192 is inside an é
        let exact = String(repeating: "a", count: ExtensionLedger.maxBodyBytes)
        let path = makeLedger([
            Q(qid: "Q1", title: "short", askedAt: "2026-12-03T00:00:00Z", body: "why it matters"),
            Q(qid: "Q2", title: "long", askedAt: "2026-12-02T00:00:00Z", body: long),
            Q(qid: "Q3", title: "exact", askedAt: "2026-12-01T00:00:00Z", body: exact),
        ])
        XCTAssertTrue(r.paths.set(ext, path))
        let out = await r.ledger.questions(request(), r.holder)
        let body: (String) -> String? = { id in self.questions(out)?.first(where: { $0["id"]?.stringValue == id })?["body"]?.stringValue }
        XCTAssertEqual(body("Q1"), "why it matters")
        XCTAssertEqual(body("Q2")?.utf8.count, ExtensionLedger.maxBodyBytes - 1, "the split é is left out whole")
        XCTAssertEqual(body("Q2"), "x" + String(repeating: "é", count: 4_095))
        XCTAssertEqual(body("Q3"), exact, "exactly 8192 bytes is whole")
        XCTAssertEqual(ExtensionLedger.utf8Prefix(Array("ab😀".utf8), limit: 5), "ab")
        XCTAssertEqual(ExtensionLedger.utf8Prefix(Array("ab😀".utf8), limit: 6), "ab😀")
        XCTAssertEqual(ExtensionLedger.utf8Prefix(Array("ab😀c".utf8), limit: 6), "ab😀")
        XCTAssertEqual(ExtensionLedger.utf8Prefix([], limit: 5), "")
    }

    /// ledger.projects: every project by name, paths split from the kit's one-per-line text, trimmed, empty lines out.
    func testLedgerProjectsAnswersEachProjectsNameAndPaths() async throws {
        let r = rig()
        let path = makeProjectsLedger([
            ("docs", ""),
            ("api", "/Users/example/api\n  /Users/example/api-qa  \n\n/Users/example/shared\n"),
        ])
        XCTAssertTrue(r.paths.set(ext, path))
        let out = await r.ledger.projects(projectsRequest(), r.holder)
        XCTAssertEqual(projectRows(out), [
            .object(["name": .string("api"), "paths": .array([.string("/Users/example/api"), .string("/Users/example/api-qa"),
                                                               .string("/Users/example/shared")])]),
            .object(["name": .string("docs"), "paths": .array([])]),
        ])
        guard case .success(let v) = out else { return XCTFail("not served") }
        let typed = try JSONDecoder().decode(LedgerProjects.self, from: JSONEncoder().encode(v))
        XCTAssertEqual(typed.rows.map(\.name), ["api", "docs"])
    }

    /// QA q1724 r1: an alias row (alias_of set) is not a project: ledger.projects leaves it out.
    func testLedgerProjectsLeavesOutAliasRows() async throws {
        let r = rig()
        let path = makeProjectsLedger([("api", "/Users/example/api")])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(Self.exec(db, "INSERT INTO projects (name, alias_of, created_at) VALUES ('api-old', 'api', '2026-12-01');"), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertTrue(r.paths.set(ext, path))
        let out = await r.ledger.projects(projectsRequest(), r.holder)
        XCTAssertEqual(projectRows(out), [.object(["name": .string("api"), "paths": .array([.string("/Users/example/api")])])])
    }

    /// Without feed.ledger ledger.projects is not_granted; no path set is failed with the Settings message; a ledger with
    /// no projects table is failed with the one unread message; its rate slot is its own (a ledger.questions in the same
    /// second does not take it), one a second.
    func testLedgerProjectsIsBehindFeedLedgerWithItsOwnRate() async {
        let r = rig(grant: false)
        let hub = ExtensionFeedHub(feeds: r.feeds)
        let d = ExtensionXPCDispatch.feeds(grants: r.store, audit: nil, hub: hub)
        let refused = await d.outcome(projectsRequest(), holder: r.holder)
        XCTAssertEqual(failure(refused)?.code, .notGranted)
        XCTAssertTrue(r.store.setGrant(r.holder, .feedLedger, true))
        let noPath = await d.outcome(projectsRequest(), holder: r.holder)
        XCTAssertEqual(failure(noPath)?.message, ExtensionLedger.noPathMessage)
        XCTAssertTrue(r.paths.set(ext, makeLedger([], name: "noprojects.sqlite3")))
        let noTable = await d.outcome(projectsRequest(), holder: r.holder)
        XCTAssertEqual(failure(noTable)?.message, ExtensionLedger.unreadMessage)
        r.clock.t += 1
        XCTAssertTrue(r.paths.set(ext, makeProjectsLedger([("api", "/Users/example/api")])))
        let q = await d.outcome(request(), holder: r.holder)
        XCTAssertTrue(questions(q) != nil, "ledger.questions served")
        let p = await d.outcome(projectsRequest(), holder: r.holder)
        XCTAssertEqual(projectRows(p)?.count, 1, "ledger.projects served in the same second: its own slot")
        let again = await d.outcome(projectsRequest(), holder: r.holder)
        XCTAssertEqual(failure(again)?.code, .rateLimited)
    }
}
