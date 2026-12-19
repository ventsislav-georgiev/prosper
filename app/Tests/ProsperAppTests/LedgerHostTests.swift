import Foundation
import ProsperEngineKernel
import ProsperLedger
import SQLite3
import XCTest

/// #2742 (docs/prosper-as-library.md section 2.2, section 3 step 14 phase 2b): the Ledger component as a host uses it,
/// through the ProsperLedger product's public API only (Ledger, LedgerQuestion, LedgerProject). This file imports
/// ProsperLedger and the kernel, never ProsperApp. Every ledger is a scratch SQLite file in the row's own tempDir();
/// never the real one. The change-stream row runs the engine's live watcher over real FSEvents on that folder.
final class LedgerHostTests: XCTestCase {
    /// The agent kit's questions and projects tables (as LedgerTargetTests builds them).
    private static let schema = """
        CREATE TABLE questions (project TEXT NOT NULL, qid TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL DEFAULT '', ruling TEXT NOT NULL DEFAULT '', status TEXT NOT NULL CHECK(status IN ('OPEN','ANSWERED','DROPPED','NOTE')), asked_at TEXT NOT NULL, answered_at TEXT, version INTEGER NOT NULL DEFAULT 1 CHECK(version > 0), updated_by TEXT NOT NULL, session TEXT, PRIMARY KEY (project, qid));
        CREATE TABLE projects (name TEXT PRIMARY KEY, alias_of TEXT, paths TEXT NOT NULL DEFAULT '', trailer TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL);
        """

    /// A scratch ledger `ledger.sqlite3` in `dir` (a fresh tempDir() when nil), built with `sql` after the schema.
    private func makeLedger(_ sql: String, in dir: URL? = nil) -> String {
        let path = (dir ?? tempDir()).appendingPathComponent("ledger.sqlite3").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, Self.schema + sql, nil, nil, nil), SQLITE_OK)
        return path
    }

    private func ask(_ project: String, _ qid: String, _ status: String, _ askedAt: String, session: String? = nil,
                     body: String = "") -> String {
        let s = session.map { "'\($0)'" } ?? "NULL"
        return "INSERT INTO questions (project, qid, title, body, status, asked_at, updated_by, session) VALUES "
            + "('\(project)', '\(qid)', 'title \(qid)', '\(body)', '\(status)', '\(askedAt)', 'w', \(s));"
    }

    // MARK: Reads

    /// A host reads questions (OPEN first, then newest; by project and state; a limit) and projects through the public
    /// reader, with each body cut at its byte cap on a character boundary; a file that is not a ledger reads nil.
    func testAHostReadsQuestionsAndProjectsThroughThePublicReader() throws {
        let path = makeLedger(ask("api", "Q1", "ANSWERED", "2026-12-03") + ask("api", "Q2", "OPEN", "2026-12-01", session: "api-qa")
            + ask("web", "Q3", "OPEN", "2026-12-02", body: "ab\u{e9}cd")
            + "INSERT INTO projects (name, alias_of, paths, created_at) VALUES ('api', NULL, '/Users/example/api', 'x');"
            + "INSERT INTO projects (name, alias_of, paths, created_at) VALUES ('old-api', 'api', '/Users/example/old', 'x');")
        let ledger = Ledger()
        let all = try XCTUnwrap(ledger.questions(at: path))
        XCTAssertEqual(all.map(\.id), ["Q3", "Q2", "Q1"])
        XCTAssertEqual(all.map(\.session), [nil, "api-qa", nil])
        XCTAssertEqual(all.last?.status, "ANSWERED")
        XCTAssertEqual(all.first?.project, "web")
        XCTAssertEqual(all.first?.title, "title Q3")
        XCTAssertEqual(all.first?.askedAt, "2026-12-02")
        XCTAssertEqual(all.first?.body, "ab\u{e9}cd")
        XCTAssertEqual(all.first?.bodyIsCut, false)

        XCTAssertEqual(ledger.questions(at: path, project: "api")?.map(\.id), ["Q2", "Q1"])
        XCTAssertEqual(ledger.questions(at: path, state: "open")?.map(\.id), ["Q3", "Q2"])
        XCTAssertEqual(ledger.questions(at: path, project: "api", state: "answered")?.map(\.id), ["Q1"])
        XCTAssertEqual(ledger.questions(at: path, limit: 1)?.map(\.id), ["Q3"])
        XCTAssertEqual(ledger.questions(at: path, limit: -1)?.count, 0, "a negative limit reads none")

        let cut = try XCTUnwrap(ledger.questions(at: path, project: "web", bodyBytes: 3)?.first)
        XCTAssertEqual(cut.body, "ab", "cut at 3 bytes, never inside the two-byte character")
        XCTAssertTrue(cut.bodyIsCut)
        let exact = try XCTUnwrap(ledger.questions(at: path, project: "web", bodyBytes: 6)?.first)
        XCTAssertEqual(exact.body, "ab\u{e9}cd")
        XCTAssertFalse(exact.bodyIsCut, "a body of exactly the cap is whole")
        XCTAssertEqual(ledger.questions(at: path, project: "web", bodyBytes: -5)?.first?.bodyIsCut, true,
                       "a negative cap reads an empty body")
        XCTAssertEqual(ledger.questions(at: path, project: "api", bodyBytes: -5)?.first?.bodyIsCut, false,
                       "an empty body is whole under a negative cap (the cap counts as 0)")

        XCTAssertEqual(ledger.projects(at: path)?.map(\.name), ["api"], "alias rows left out")
        XCTAssertEqual(ledger.projects(at: path)?.first?.paths, ["/Users/example/api"])
        XCTAssertEqual(ledger.projects(at: path, limit: -1)?.count, 0)

        let text = tempDir().appendingPathComponent("notes.txt")
        try Data("not a database".utf8).write(to: text)
        XCTAssertTrue(ledger.questions(at: text.path) == nil, "not a ledger: nil")
        XCTAssertTrue(ledger.projects(at: text.path) == nil, "not a ledger: nil")
    }

    /// The watch is on the ledger's folder spelled as FSEvents' paths are compared: `~` expanded, /private folded.
    func testTheWatchTargetIsTheExpandedFoldedPath() {
        XCTAssertEqual(Ledger.target("/private/var/folders/x/ledger.sqlite3").folder, "/var/folders/x")
        XCTAssertEqual(Ledger.target("/private/var/folders/x/ledger.sqlite3").names, ["ledger.sqlite3", "ledger.sqlite3-wal"])
        XCTAssertEqual(Ledger.target("/System/Volumes/Data/Users/example/ledger.sqlite3").folder, "/Users/example",
                       "the data volume's prefix folded (a firmlink, not a symlink)")
        XCTAssertEqual(Ledger.target("~/ledger.sqlite3").folder,
                       LedgerWatchTarget.folded(URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path))
    }

    // MARK: The change stream, over a recorded watcher

    /// A watcher that records each call and keeps each watch's onChange.
    private final class Recorder: LedgerWatcher, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var changes: [String: @Sendable () -> Void] = [:]
        var calls: [String] { lock.withLock { log } }
        func watch(key: String, target: LedgerWatchTarget, onChange: @escaping @Sendable () -> Void) {
            lock.withLock {
                log.append("watch \(key) \(target.folder)")
                changes[key] = onChange
            }
        }
        func stop(key: String) { lock.withLock { log.append("stop \(key)") } }
        func fire(_ key: String) { lock.withLock { changes[key] }?() }
    }

    /// The stream watches at once under its key, yields on a change, and stops its watch when the consumer is
    /// cancelled; finish() ends the open streams (each stops its watch), and a stream asked for after it ends at once
    /// with no watch.
    func testTheStreamWatchesYieldsAndStopsAndFinishEndsEveryStream() async throws {
        let rec = Recorder(), ledger = Ledger(watcher: rec)
        let stream = ledger.changes(at: "/Users/example/kit/ledger.sqlite3", key: "api")
        XCTAssertEqual(rec.calls, ["watch api /Users/example/kit"])
        XCTAssertEqual(ledger.streams.keys, ["api"])
        let got = expectation(description: "a change was yielded")
        let ended = expectation(description: "the consumer ended")
        let consumer = Task {
            for await _ in stream { got.fulfill() }
            ended.fulfill()
        }
        rec.fire("api")
        await fulfillment(of: [got], timeout: 30)
        consumer.cancel()
        await fulfillment(of: [ended], timeout: 30)
        XCTAssertEqual(rec.calls, ["watch api /Users/example/kit", "stop api"], "cancelling the consumer stops the watch")
        XCTAssertEqual(ledger.streams.keys, [], "the ended stream left the open set")

        let second = ledger.changes(at: "/Users/example/kit/ledger.sqlite3", key: "api-qa")
        let secondEnded = expectation(description: "finish() ended the open stream")
        let waiting = Task {
            for await _ in second {}
            secondEnded.fulfill()
        }
        defer { waiting.cancel() }
        ledger.finish()
        await fulfillment(of: [secondEnded], timeout: 30)
        XCTAssertEqual(rec.calls.last, "stop api-qa", "finish() stops the watch")

        let late = ledger.changes(at: "/Users/example/kit/ledger.sqlite3", key: "late")
        XCTAssertFalse(rec.calls.contains("watch late /Users/example/kit"), "a stream asked for after finish() never watches")
        let lateEnded = expectation(description: "a stream asked for after finish() ends at once")
        let lateTask = Task {
            for await _ in late {}
            lateEnded.fulfill()
        }
        defer { lateTask.cancel() }
        await fulfillment(of: [lateEnded], timeout: 30)
    }

    // MARK: The change stream, over the live watcher and real FSEvents

    /// Lets the main queue run what was queued on it before this call (the live watcher's operations are async on it).
    @MainActor
    private func drainMainQueue() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
    }

    /// The public stream on the engine's live watcher, over a real FSEvents stream on a scratch ledger's folder: a write
    /// to the ledger's -wal (absent when the stream started) yields, and cancelling the consuming task stops the watch.
    /// The write is repeated each second until the change arrives (an FSEvents stream can start after the first write);
    /// the wait is an expectation with a long timeout, never a fixed sleep.
    @MainActor
    func testTheChangeStreamYieldsOnAWalWriteAndStopsItsWatchWhenTheTaskIsCancelled() async throws {
        let path = makeLedger(ask("api", "Q1", "OPEN", "2026-12-01"), in: tempDir("ledger-stream"))
        let key = "com.example.ledger-stream", id = LiveExtensionLedgerWatcher.watchID(key)
        let folder = Ledger.target(path).folder
        let fs = ExtensionFSWatch.shared, savedSchedule = fs.schedule
        fs.schedule = nil   // the live flush (DispatchQueue.main.asyncAfter), as in the app
        defer {
            fs.removeAll(extensionID: id)
            fs.schedule = savedSchedule
        }
        let stream = Ledger().changes(at: path, key: key)
        let got = expectation(description: "a change of the ledger's -wal was yielded")
        got.assertForOverFulfill = false
        let ended = expectation(description: "the consuming task ended")
        let consumer = Task {
            for await _ in stream { got.fulfill() }
            ended.fulfill()
        }
        await drainMainQueue()
        XCTAssertTrue(fs.deliver([], extensionID: id, path: folder), "the folder is watched once the main queue ran")
        let wal = URL(fileURLWithPath: path + "-wal")
        try Data("w".utf8).write(to: wal)
        // The 1 s re-poke, off main (it never waits on the main run loop), cancelled with the row.
        let poke = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                try? Data("w".utf8).write(to: wal)
            }
        }
        defer { poke.cancel() }
        await fulfillment(of: [got], timeout: 60)
        consumer.cancel()
        await fulfillment(of: [ended], timeout: 30)
        await drainMainQueue()
        XCTAssertFalse(fs.deliver([], extensionID: id, path: folder), "cancelling the consumer took the watch away")
    }
}
