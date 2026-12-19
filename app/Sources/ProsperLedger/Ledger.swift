import Foundation
import ProsperEngineKernel

// #2742 (docs/prosper-as-library.md section 2.2, section 3 step 14 phase 2b): the Ledger component's public API, what a
// host (Atrium's Questions surface, docs 2.6) reads the agent kit's ledger through: the questions and projects of a
// ledger file, read-only, and a change stream backed by the engine's live watcher (LiveExtensionLedgerWatcher, FSEvents
// through the kernel's ExtensionFSWatch). OQ-257: the host never writes a watcher of its own; LedgerWatcher stays
// `package`. The ledger path is the host's, passed per call (its config can change it without a new engine). The
// helpers under it (LedgerReader, LedgerWatchTarget, the watcher's run seam) stay `package`.

/// One question of the ledger, as a host reads it.
public struct LedgerQuestion: Sendable, Equatable {
    /// The question's id within its project (the kit's `qid`, for example "Q12").
    public let id: String
    public let project: String
    public let title: String
    /// When it was asked, as the kit stored it (ISO 8601 text).
    public let askedAt: String
    /// The kit's status, as stored: OPEN, ANSWERED, DROPPED or NOTE.
    public let status: String
    /// The session that asked it; nil when none was recorded.
    public let session: String?
    /// The body, at most the `bodyBytes` the read asked for, never cut inside a character.
    public let body: String
    /// The stored body was longer than `body`.
    public let bodyIsCut: Bool
}

/// One project of the ledger: its name and its folders (alias rows are left out).
public struct LedgerProject: Sendable, Equatable {
    public let name: String
    public let paths: [String]
}

/// The ledger, read-only. Every read opens the file at `path` read-only (never created, never written), reads it and
/// closes it on the caller's thread: it can wait up to half a second on a writer's lock, so call it off the main thread.
/// A host gets one from `Engine.ledger` once `.ledger` started, or builds its own with `init()`.
public struct Ledger: Sendable {
    /// Where the watches run: the live watcher; rows pass a fake.
    package let watcher: any LedgerWatcher
    /// The open change streams, finished together by `finish()` (Engine.stop()).
    package let streams: LedgerStreams

    /// A reader whose change streams run on the engine's live watcher. Engine.stop() ends only `engine.ledger`'s
    /// streams; this one's end when their consuming tasks are cancelled or the streams are dropped.
    public init() {
        self.init(watcher: LiveExtensionLedgerWatcher())
    }

    package init(watcher: any LedgerWatcher) {
        self.watcher = watcher
        self.streams = LedgerStreams()
    }

    /// The questions of the ledger at `path`: OPEN first, then the newest asked first, at most `limit` (a negative one
    /// reads none). `project` matches the project name exactly; `state` matches the status in any case ("open" reads
    /// OPEN). Each body is cut at `bodyBytes` bytes of UTF-8 (`bodyIsCut` says so). nil: the file did not open, is not
    /// SQLite, or has no questions table.
    public func questions(at path: String, project: String? = nil, state: String? = nil, limit: Int = 100,
                          bodyBytes: Int = 8 << 10) -> [LedgerQuestion]? {
        let cap = max(0, bodyBytes)
        guard let rows = LedgerReader.questions(path, project: project, state: state, limit: limit, bodyBytes: cap) else {
            return nil
        }
        return rows.map { q in
            LedgerQuestion(id: q.id, project: q.project, title: q.title, askedAt: q.askedAt, status: q.status,
                           session: q.session, body: LedgerReader.utf8Prefix(q.body, limit: cap),
                           bodyIsCut: q.body.count > cap)
        }
    }

    /// The projects of the ledger at `path`, by name, at most `limit` (a negative one reads none). nil: the file did not
    /// open, is not SQLite, or has no projects table.
    public func projects(at path: String, limit: Int = 100) -> [LedgerProject]? {
        LedgerReader.projects(path, limit: limit)?.map { LedgerProject(name: $0.name, paths: $0.paths) }
    }

    /// A signal each time the ledger at `path` (the file or its -wal) changes: re-read then. Changes that come while
    /// the consumer is busy fold into one. The watch starts with this call and stops when the stream ends: the consuming
    /// task is cancelled, the stream is dropped, or the engine stops (`Engine.stop()`).
    public func changes(at path: String) -> AsyncStream<Void> {
        changes(at: path, key: "host\u{1}" + UUID().uuidString)
    }

    /// `changes(at:)` under watch key `key` (rows name it to look the watch up).
    package func changes(at path: String, key: String) -> AsyncStream<Void> {
        let target = Self.target(path), watcher = watcher, streams = streams
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.onTermination = { _ in
                streams.remove(key)
                watcher.stop(key: key)
            }
            // The watch is asked for under the streams' lock, so a finishAll() that races this call asks for the stop
            // after it (the live watcher runs both in call order).
            let added = streams.add(key, continuation) {
                watcher.watch(key: key, target: target, onChange: { continuation.yield() })
            }
            if !added { continuation.finish() }
        }
    }

    /// Ends every change stream of this reader and refuses new ones (each ends at once).
    package func finish() {
        streams.finishAll()
    }

    /// What `changes(at:)` watches: `path` with `~` expanded and its symlinks resolved, spelled without /private or
    /// the data volume's prefix, as the FSEvents paths are compared (LedgerWatchTarget.touches).
    package static func target(_ path: String) -> LedgerWatchTarget {
        let real = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().path
        return LedgerWatchTarget(LedgerWatchTarget.folded(real))
    }
}

/// A reader's open change streams, by watch key.
package final class LedgerStreams: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [String: AsyncStream<Void>.Continuation] = [:]   // under `lock` only
    private var finished = false                                       // under `lock` only

    package init() {}

    /// Keeps `continuation` under `key` and runs `start` (both under the lock); false, with nothing run, once
    /// `finishAll()` ran.
    package func add(_ key: String, _ continuation: AsyncStream<Void>.Continuation, start: () -> Void) -> Bool {
        lock.withLock {
            guard !finished else { return false }
            running[key] = continuation
            start()
            return true
        }
    }

    package func remove(_ key: String) {
        lock.withLock { _ = running.removeValue(forKey: key) }
    }

    /// The keys of the open streams.
    package var keys: [String] { lock.withLock { Array(running.keys) } }

    /// Finishes every open stream (each one's onTermination stops its watch) and refuses new ones.
    package func finishAll() {
        let all = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            finished = true
            defer { running = [:] }
            return Array(running.values)
        }
        for c in all { c.finish() }
    }
}
