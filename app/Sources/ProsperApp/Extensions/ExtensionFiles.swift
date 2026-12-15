import Darwin
import Foundation
import ProsperExtensionKit

// #2631: phase 5a of docs/extension-api-v2.md section 4, the files feeds over the mode (b) connection: refs.list (a
// session's X-ray refs) and files.open (a read-only FileHandle on one of those refs, kind file). Both need feed.files
// and a session inside the grant's scope. The refs are X-ray's own: the bytes of the same `dch --xray <n> --json` read
// the Refs tab parses (ControlXray.reader, the drawer's runner), parsed by XrayRefs.parse off main. Nothing pointing
// into ~/.claude is ever listed or opened (section 6).

// MARK: - the source

/// Where refs.list reads a session's refs. Rows use a fake; no row runs dch.
protocol ExtensionRefsSource: Sendable {
    /// The session's X-ray refs, or nil when they did not read (no dch, no X-ray for it, a failed read).
    func refs(session: String) async -> XrayRefs?
}

/// The live source: the X-ray chapters read of the session (what the Refs tab parses), through ControlXray.reader's
/// target, gate and runner (XrayPanels.run answers -1 under XCTest), then XrayRefs.parse off main.
struct LiveExtensionRefsSource: ExtensionRefsSource {
    func refs(session: String) async -> XrayRefs? {
        guard let out = await Self.read(session) else { return nil }
        return XrayRefs.parse(out)   // a nonisolated async function: runs off the main actor
    }

    /// The read's bytes on exit 0, else nil. On main only for the target and the runner; the run itself hops off it.
    @MainActor static func read(_ session: String) async -> Data? {
        guard let r = try? ControlXray.reader(["session": .string(session)]) else { return nil }
        let result = await r.run(r.dch, r.target.chaptersArgs, r.target.env)
        return result.status == 0 ? result.out : nil
    }
}

// MARK: - the handle channel

/// The connection one files.open runs on, and where its FileHandle goes. Bound around the dispatch by the record
/// connection's `open(_:reply:)` (ExtensionXPCService.swift, ConnectionService); a files.open that arrives over plain
/// `send` has none bound and is refused, since a JSON reply cannot carry a handle.
final class ExtensionFileChannel: @unchecked Sendable {
    static let current = TaskLocal<ExtensionFileChannel?>(wrappedValue: nil)

    /// The feed hub's id of the connection (ExtensionFeedHub.register); its handles count until it is unregistered.
    let connection: UInt64
    private let lock = NSLock()
    private var _handle: FileHandle?   // guarded by `lock`

    init(connection: UInt64) { self.connection = connection }

    var handle: FileHandle? { lock.withLock { _handle } }
    func put(_ h: FileHandle) { lock.withLock { _handle = h } }
}

// MARK: - the feeds

/// refs.list and files.open: the scope, the per-session rate, the 500-ref cap, the ~/.claude strip, the file checks
/// and the 8-handle cap. Every refusal writes one audit line ("refused", the cause as its reason).
final class ExtensionFiles: @unchecked Sendable {
    static let maxRefs = 500
    static let refsInterval: TimeInterval = 2
    static let maxOpen = 8
    /// The one message for a path that is not a file ref of the session, is missing, or is secret: the reply never
    /// says which (an extension must not learn whether a path exists).
    static let notOpenable = "the path is not an openable file of this session's refs"
    static let refsArgsMessage = "refs.list needs {session} as a string"
    static let openArgsMessage = "files.open needs {session, path} as strings"
    static let noChannelMessage = "files.open answers a file handle: send it through open(_:reply:)"
    static let unreadMessage = "X-ray could not read this session's refs"

    /// The app's: the live refs read, audited (no audit file under XCTest).
    static let shared = ExtensionFiles(source: LiveExtensionRefsSource(),
                                       audit: NSClassFromString("XCTestCase") == nil ? ExtensionAuditLog.shared : nil)

    let source: ExtensionRefsSource
    let audit: ExtensionAuditLog?
    private let now: @Sendable () -> TimeInterval

    private struct Key: Hashable {
        let ext: String
        let session: String
    }

    private let lock = NSLock()
    private var lastCall: [Key: TimeInterval] = [:]      // guarded by `lock`: the last served refs.list per ext and session
    private var fileRefs: [Key: Set<String>] = [:]       // guarded by `lock`: the file values the last refs.list computed
    private var handles: [String: [UInt64: Int]] = [:]   // guarded by `lock`: handles given, by ext then connection

    init(source: ExtensionRefsSource, audit: ExtensionAuditLog?,
         now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.source = source
        self.audit = audit
        self.now = now
    }

    // MARK: refs.list

    /// `refs.list {session}` -> `{session, refs:[{kind, value, defined, count}]}`, in this order: the argument
    /// (failed), the scope (out_of_scope), the rate (rate_limited: one served call per session per 2 s per extension),
    /// then the read. A read that fails answers failed and is not a refusal (no audit line); it keeps no cache.
    func refsList(_ request: Request, _ holder: GrantHolder, feeds: ExtensionFeeds) async -> Reply.Outcome {
        let op = request.op.rawValue
        guard let session = request.args["session"]?.stringValue, !session.isEmpty else {
            return refuse(holder, op, session: nil, .failed, Self.refsArgsMessage)
        }
        guard Self.covers(feeds, holder, session) else {
            return refuse(holder, op, session: session, .outOfScope, "the session is outside the grant's scope")
        }
        let key = Key(ext: holder.id, session: session)
        guard takeSlot(key) else {
            return refuse(holder, op, session: session, .rateLimited, "at most one refs.list per session every 2 s")
        }
        guard let read = await compute(session) else {
            return .failure(ReplyError(code: .failed, message: Self.unreadMessage))
        }
        keep(key, read.files)
        return .success(.object(["session": .string(session), "refs": .array(read.refs)]))
    }

    /// The session's refs as section 4 lists them, in the Refs tab's order (XrayRefs.ordered), at most maxRefs, with
    /// every ref pointing into ~/.claude left out, and the file values among them. nil: the read failed.
    func compute(_ session: String) async -> (refs: [JSONValue], files: Set<String>)? {
        guard let read = await source.refs(session: session) else { return nil }
        var refs: [JSONValue] = [], files: Set<String> = []
        let roots = ClaudeRoots()
        for e in read.ordered {
            guard refs.count < Self.maxRefs else { break }
            guard let kind = e.shape, kind != .term else { continue }   // section 4's six kinds only
            let value = Self.value(e)
            guard !value.isEmpty, !Self.pointsIntoClaude(value, roots) else { continue }
            refs.append(.object(["kind": .string(kind.rawValue), "value": .string(value),
                                 "defined": .bool(e.defined), "count": .int(e.count)]))
            if kind == .file { files.insert(value) }
        }
        return (refs, files)
    }

    /// A ref's value: a file's absolute path (dch keys a file `file:/...` against the cwd, XrayRefRow), a commit's
    /// hex as written in full when dch sent it, else the ref's text.
    static func value(_ e: XrayRefs.Entry) -> String {
        switch e.shape {
        case .file?: return e.key.hasPrefix("file:/") ? String(e.key.dropFirst(5)) : e.text
        case .commit?: return e.full ?? e.text
        default: return e.text
        }
    }

    /// Whether `value` points into ~/.claude (SecretPaths.home's, the rows' seam): as written (a path, a `~/` path, a
    /// file URL, or `.claude.json` beside it: any mention of the folder's path), case-folded, or once resolved (a
    /// symlink into it).
    static func pointsIntoClaude(_ value: String, _ roots: ClaudeRoots = ClaudeRoots()) -> Bool {
        let expanded = value == "~" || value.hasPrefix("~/") ? roots.home + String(value.dropFirst()) : value
        if expanded.lowercased().contains(roots.lexical) { return true }
        guard expanded.hasPrefix("/"), let real = SecretPaths.resolve(expanded), let realRoot = roots.real else { return false }
        return SecretPaths.isAtOrBelow(real.lowercased(), realRoot)
    }

    /// ~/.claude as written and resolved, case-folded, read once per batch of refs.
    struct ClaudeRoots {
        let home: String
        let lexical: String
        let real: String?

        init(home: String = SecretPaths.home) {
            let root = (home as NSString).appendingPathComponent(".claude")
            self.home = home
            lexical = root.lowercased()
            real = SecretPaths.resolve(root)?.lowercased()
        }
    }

    // MARK: files.open

    /// `files.open {session, path}` -> `{session, path}` plus the read-only handle on the channel, in this order: the
    /// channel (unsupported over plain send), the arguments (failed), the scope (out_of_scope), then the path: one of
    /// the session's file refs as the last refs.list computed them (recomputed when none is kept), resolved (symlinks),
    /// not secret (SecretPaths.denies and ~/.claude, on the resolved path) and an existing regular file, each refused
    /// with the one notOpenable message (not_found); then the cap (rate_limited past maxOpen live handles of the
    /// extension). The handle is opened on the resolved path, O_NOFOLLOW.
    func open(_ request: Request, _ holder: GrantHolder, feeds: ExtensionFeeds) async -> Reply.Outcome {
        let op = request.op.rawValue
        guard let channel = ExtensionFileChannel.current.get() else {
            return refuse(holder, op, session: request.args["session"]?.stringValue, .unsupported, Self.noChannelMessage)
        }
        guard let session = request.args["session"]?.stringValue, !session.isEmpty,
              let path = request.args["path"]?.stringValue, !path.isEmpty else {
            return refuse(holder, op, session: request.args["session"]?.stringValue, .failed, Self.openArgsMessage)
        }
        guard Self.covers(feeds, holder, session) else {
            return refuse(holder, op, session: session, .outOfScope, "the session is outside the grant's scope")
        }
        func notOpenable(_ why: String) -> Reply.Outcome {
            refuse(holder, op, session: session, .notFound, Self.notOpenable, reason: why)
        }
        let key = Key(ext: holder.id, session: session)
        var known = kept(key)
        if known == nil, let read = await compute(session) {
            known = read.files
            keep(key, read.files)
        }
        guard known?.contains(path) == true else { return notOpenable("not a file ref") }
        guard let real = SecretPaths.resolve(path), real.hasPrefix("/") else { return notOpenable("missing") }
        guard !SecretPaths.denies(real), !Self.pointsIntoClaude(real) else { return notOpenable("secret") }
        guard reserve(holder.id, channel.connection) else {
            return refuse(holder, op, session: session, .rateLimited, "at most \(Self.maxOpen) files open at once")
        }
        guard let handle = Self.openReadOnly(real) else {
            release(holder.id, channel.connection)
            return notOpenable("missing")
        }
        channel.put(handle)
        return .success(.object(["session": .string(session), "path": .string(path)]))
    }

    /// A read-only handle on the regular file at `path` (already resolved): O_NOFOLLOW, so a last component swapped
    /// for a symlink since the checks is not followed; O_NONBLOCK, so a FIFO put there never blocks the open. nil: it
    /// does not open or is not a regular file.
    static func openReadOnly(_ path: String) -> FileHandle? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // MARK: handles

    /// How many handles `ext` holds now (every connection of it).
    func openCount(_ ext: String) -> Int { lock.withLock { (handles[ext] ?? [:]).values.reduce(0, +) } }

    /// The connection ended (ExtensionFeedHub.unregister): its handles stop counting. The host cannot see a client
    /// close a handle (section 4 has no close op), so a handle counts as open until its connection drops.
    func connectionEnded(_ connection: UInt64) {
        lock.withLock {
            for ext in handles.keys {
                handles[ext]?[connection] = nil
                if handles[ext]?.isEmpty == true { handles[ext] = nil }
            }
        }
    }

    /// One handle slot of `ext` on `connection`; false when the extension holds maxOpen already.
    private func reserve(_ ext: String, _ connection: UInt64) -> Bool {
        lock.withLock {
            let held = (handles[ext] ?? [:]).values.reduce(0, +)   // at most maxOpen: no overflow
            guard held < Self.maxOpen else { return false }
            handles[ext, default: [:]][connection, default: 0] += 1
            return true
        }
    }

    private func release(_ ext: String, _ connection: UInt64) {
        lock.withLock {
            guard let n = handles[ext]?[connection], n > 0 else { return }
            handles[ext]?[connection] = n > 1 ? n - 1 : nil
        }
    }

    // MARK: private

    /// The file values the last refs.list (or open) computed for `key`; nil: none kept.
    private func kept(_ key: Key) -> Set<String>? { lock.withLock { fileRefs[key] } }

    private func keep(_ key: Key, _ files: Set<String>) { lock.withLock { fileRefs[key] = files } }

    /// The rate gate: one served refs.list per ext and session per refsInterval. Entries past the interval are dropped.
    private func takeSlot(_ key: Key) -> Bool {
        let t = now()
        return lock.withLock {
            lastCall = lastCall.filter { t - $0.value < Self.refsInterval }
            guard lastCall[key] == nil else { return false }
            lastCall[key] = t
            return true
        }
    }

    /// The session is inside `holder`'s feed.files scope (its group read from the island's rows).
    private static func covers(_ feeds: ExtensionFeeds, _ holder: GrantHolder, _ session: String) -> Bool {
        feeds.scope(holder, .feedFiles).covers(feeds.session(named: session, rows: feeds.sources.sessionRows()))
    }

    private func refuse(_ holder: GrantHolder, _ op: String, session: String?, _ code: ErrorCode, _ message: String,
                        reason: String? = nil) -> Reply.Outcome {
        audit?.append(ext: holder.id, grant: Grant.feedFiles.rawValue, op: op, session: session, outcome: "refused",
                      detail: .reason(reason ?? code.rawValue))
        return .failure(ReplyError(code: code, message: message))
    }
}
