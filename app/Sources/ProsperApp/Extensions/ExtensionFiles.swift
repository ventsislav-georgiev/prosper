import ProsperExtensions
import Darwin
import ProsperDCH
import Foundation
import ProsperEngineKernel
import ProsperExtensionKit

// #2631: phase 5a of docs/extension-api-v2.md section 4, the files feeds over the mode (b) connection: refs.list (a
// session's X-ray refs) and files.open (a read-only FileHandle on one of those refs, kind file). Both need feed.files
// and a session inside the grant's scope. The refs are X-ray's own: the bytes of the same `dch --xray <n> --json` read
// the Refs tab parses (ControlXray.reader, the drawer's runner), parsed by XrayRefs.parse off main. Nothing pointing
// into ~/.claude is ever listed or opened (section 6).
//
// #2675: files.open answers a handle id with the handle; `files.close {handle}` frees that handle's slot in the
// 8-per-extension cap without ending the connection (the host cannot see the client close its descriptor).

// MARK: - the source

/// Where refs.list reads a session's refs. Rows use a fake; no row runs dch.
protocol ExtensionRefsSource: Sendable {
    /// The session's X-ray refs, or nil when they did not read (no dch, no X-ray for it, a failed read).
    func refs(session: String) async -> XrayRefs?
}

/// The live source: the X-ray chapters read of the session (what the Refs tab parses), with ControlXray.reader's gate,
/// target and runner (XrayPanels.run answers -1 under XCTest), then XrayRefs.parse off main. The session is found by
/// its exact dch name only: ControlSessions.session's title fallback is not used (QA q1687 n1).
struct LiveExtensionRefsSource: ExtensionRefsSource {
    func refs(session: String) async -> XrayRefs? {
        guard let out = await Self.read(session) else { return nil }
        return XrayRefs.parse(out)   // a nonisolated async function: runs off the main actor
    }

    /// The read's bytes on exit 0, else nil. On main only for the target and the runner; the run itself hops off it.
    @MainActor static func read(_ session: String) async -> Data? {
        guard let dch = XrayPanels.dch(), let all = (try? ControlSessions.store())?.sessions,
              let i = ExtensionFiles.onlyIndex(of: session, in: all.map(\.name)),
              let target = XrayRefLink.target(all[i].key) else { return nil }
        let run = XrayPanels.shared.requests.run(for: target, cold: XrayPanels.run)
        let result = await run(dch, target.chaptersArgs(dch: XrayPanels.hostVersion), target.env)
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
    /// #2675: files.close's argument error and its one not_found message (unknown, another connection's, closed).
    static let closeArgsMessage = "files.close needs {handle}: the handle id files.open answered"
    static let noHandleMessage = "no such open file handle"
    static let unreadMessage = "X-ray could not read this session's refs"
    /// 3b's sessions.stop answer (ExtensionActions.stop): no live row has the exact name asked for.
    static let noLiveSession = "no live session has that name"
    /// The most (ext, session) keys whose file refs are kept; past it the oldest kept key is dropped (QA q1687 r1).
    static let maxKept = 256

    /// The app's: the live refs read, audited (no audit file under XCTest).
    static let shared = ExtensionFiles(source: LiveExtensionRefsSource(),
                                       audit: NSClassFromString("XCTestCase") == nil ? ExtensionAuditLog.shared : nil)

    let source: ExtensionRefsSource
    let audit: ExtensionAuditLog?
    private let now: @Sendable () -> TimeInterval
    /// #2671: where each refs read goes for refs.changed (the app's: ExtensionFeedXrayRefs.shared; rows pass a recorder).
    let recordRead: @Sendable (String, XrayRefs) -> Void

    private struct Key: Hashable {
        let ext: String
        let session: String
    }

    private let lock = NSLock()
    private var lastCall: [Key: TimeInterval] = [:]      // guarded by `lock`: the last served refs.list per ext and session
    private var fileRefs: [Key: Set<String>] = [:]       // guarded by `lock`: the file values the last refs.list computed
    private var keptOrder: [Key] = []                    // guarded by `lock`: fileRefs' keys, oldest first
    /// #2675: one handle given: the extension and the connection it was opened on (its slot counts until closed).
    private struct Held {
        let ext: String
        let connection: UInt64
    }
    private var handles: [String: Held] = [:]            // guarded by `lock`: handles given, by handle id
    private var lastHandle: UInt64 = 0                   // guarded by `lock`: the last handle id's number

    init(source: ExtensionRefsSource, audit: ExtensionAuditLog?,
         now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
         recordRead: @escaping @Sendable (String, XrayRefs) -> Void = { ExtensionFeedXrayRefs.shared.record($0, $1) }) {
        self.source = source
        self.audit = audit
        self.now = now
        self.recordRead = recordRead
    }

    // MARK: refs.list

    /// `refs.list {session}` -> `{session, refs:[{kind, value, defined, count}]}`, in this order: the argument
    /// (failed), the scope (out_of_scope), a live row of exactly that name (not_found), the rate (rate_limited: one
    /// served call per session per 2 s per extension), then the read. A read that fails answers failed and is not a
    /// refusal (no audit line); it keeps no cache.
    func refsList(_ request: Request, _ holder: GrantHolder, feeds: ExtensionFeeds) async -> Reply.Outcome {
        let op = request.op.rawValue
        guard let session = request.args["session"]?.stringValue, !session.isEmpty else {
            return refuse(holder, op, session: nil, .failed, Self.refsArgsMessage)
        }
        let rows = feeds.sources.sessionRows()
        guard Self.covers(feeds, holder, session, rows) else {
            return refuse(holder, op, session: session, .outOfScope, "the session is outside the grant's scope")
        }
        guard Self.isLive(session, rows) else {
            return refuse(holder, op, session: session, .notFound, Self.noLiveSession)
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
    /// #2671: the read is offered for refs.changed too (`recordRead`).
    func compute(_ session: String) async -> (refs: [JSONValue], files: Set<String>)? {
        guard let read = await source.refs(session: session) else { return nil }
        recordRead(session, read)
        return Self.rows(read)
    }

    /// #2671: one refs read as refs.list's rows (compute's mapping; refs.changed sends the same list).
    static func rows(_ read: XrayRefs) -> (refs: [JSONValue], files: Set<String>) {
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

    /// `files.open {session, path}` -> `{session, path, handle}` plus the read-only handle on the channel (#2675:
    /// `handle` is the id files.close takes), in this order: the
    /// channel (unsupported over plain send), the arguments (failed), the scope (out_of_scope), then the path: one of
    /// the session's file refs as the last refs.list computed them, resolved (symlinks), not secret (SecretPaths.denies
    /// and ~/.claude, on the resolved path) and an existing regular file, each refused with the one notOpenable message
    /// (not_found); then the cap (rate_limited past maxOpen live handles of the extension). When none is kept the refs
    /// are recomputed, behind the same live-row check (not_found) and the same (ext, session) slot (rate_limited) as
    /// refs.list. The handle is opened on the resolved path, O_NOFOLLOW, and the path the open fd names is checked
    /// again (heldPathRefused).
    func open(_ request: Request, _ holder: GrantHolder, feeds: ExtensionFeeds) async -> Reply.Outcome {
        let op = request.op.rawValue
        guard let channel = ExtensionFileChannel.current.get() else {
            return refuse(holder, op, session: request.args["session"]?.stringValue, .unsupported, Self.noChannelMessage)
        }
        guard let session = request.args["session"]?.stringValue, !session.isEmpty,
              let path = request.args["path"]?.stringValue, !path.isEmpty else {
            return refuse(holder, op, session: request.args["session"]?.stringValue, .failed, Self.openArgsMessage)
        }
        let rows = feeds.sources.sessionRows()
        guard Self.covers(feeds, holder, session, rows) else {
            return refuse(holder, op, session: session, .outOfScope, "the session is outside the grant's scope")
        }
        func notOpenable(_ why: String) -> Reply.Outcome {
            refuse(holder, op, session: session, .notFound, Self.notOpenable, reason: why)
        }
        let key = Key(ext: holder.id, session: session)
        var known = kept(key)
        if known == nil {
            guard Self.isLive(session, rows) else {
                return refuse(holder, op, session: session, .notFound, Self.noLiveSession)
            }
            guard takeSlot(key) else {
                return refuse(holder, op, session: session, .rateLimited, "at most one refs read per session every 2 s")
            }
            if let read = await compute(session) {
                known = read.files
                keep(key, read.files)
            }
        }
        guard known?.contains(path) == true else { return notOpenable("not a file ref") }
        guard let real = SecretPaths.resolve(path), real.hasPrefix("/") else { return notOpenable("missing") }
        guard !SecretPaths.denies(real), !Self.pointsIntoClaude(real) else { return notOpenable("secret") }
        guard let id = reserve(holder.id, channel.connection) else {
            return refuse(holder, op, session: session, .rateLimited, "at most \(Self.maxOpen) files open at once")
        }
        switch Self.openReadOnly(real) {
        case .opened(let handle):
            channel.put(handle)
            return .success(.object(["session": .string(session), "path": .string(path), "handle": .string(id)]))
        case .missing:
            release(id)
            return notOpenable("missing")
        case .secret:
            release(id)
            return notOpenable("secret")
        }
    }

    // MARK: files.close

    /// #2675: `files.close {handle}` -> `{closed: true}`: the extension closed the handle files.open answered as
    /// `handle`, so its slot in the maxOpen cap is free at once. The host keeps no copy of a handle it gave (the channel
    /// drops it once open's reply is sent), so there is no descriptor of the host's to close. Only a handle given on
    /// this same connection: another connection's (another extension's, or this one's other connection), an unknown
    /// id and one already closed (or freed by its connection's end) are not_found, and nothing of theirs changes; a
    /// missing or empty `handle` is failed. Each refusal writes one audit line as files.open's do; a close that frees
    /// writes none (a served files.open writes none either). feed.files was checked by the dispatch.
    func close(_ request: Request, _ holder: GrantHolder, connection: UInt64) -> Reply.Outcome {
        let op = request.op.rawValue
        guard let id = request.args["handle"]?.stringValue, !id.isEmpty else {
            return refuse(holder, op, session: nil, .failed, Self.closeArgsMessage)
        }
        let freed: Bool = lock.withLock {
            guard let h = handles[id], h.connection == connection, h.ext == holder.id else { return false }
            handles[id] = nil
            return true
        }
        guard freed else { return refuse(holder, op, session: nil, .notFound, Self.noHandleMessage) }
        return .success(.object(["closed": .bool(true)]))
    }

    /// What openReadOnly got: a handle, nothing to open (missing, not a regular file), or a held path that is secret.
    enum Opened {
        case opened(FileHandle)
        case missing
        case secret
    }

    /// A read-only handle on the regular file at `path` (already resolved): O_NOFOLLOW, so a last component swapped
    /// for a symlink since the checks is not followed; O_NONBLOCK, so a FIFO put there never blocks the open. O_NOFOLLOW
    /// covers the last component only, so the path the open fd names (F_GETPATH) is checked once more: a folder above
    /// it swapped for a symlink into a secret root or ~/.claude since the checks is refused (QA q1687 n3).
    static func openReadOnly(_ path: String) -> Opened {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .missing }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            return .missing
        }
        guard !heldPathRefused(heldPath(fd)) else {
            Darwin.close(fd)
            return .secret
        }
        return .opened(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
    }

    /// The path an open descriptor names now (F_GETPATH, MAXPATHLEN buffer); nil when the call fails.
    static func heldPath(_ fd: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) == 0 else { return nil }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// The re-check of the path the fd holds: refused when F_GETPATH failed (nil), when SecretPaths.denies it, or when
    /// it points into ~/.claude.
    static func heldPathRefused(_ held: String?) -> Bool {
        guard let held else { return true }
        return SecretPaths.denies(held) || pointsIntoClaude(held)
    }

    // MARK: handles

    /// How many handles `ext` holds now (every connection of it).
    func openCount(_ ext: String) -> Int { lock.withLock { handles.values.filter { $0.ext == ext }.count } }

    /// The connection ended (ExtensionFeedHub.unregister): every handle it was given stops counting. The host cannot
    /// see a client close a descriptor, so a handle counts as open until files.close names it (#2675) or its
    /// connection drops.
    func connectionEnded(_ connection: UInt64) {
        lock.withLock { handles = handles.filter { $0.value.connection != connection } }
    }

    /// One handle slot of `ext` on `connection`, as its new id ("f" and a number); nil when the extension holds
    /// maxOpen already.
    private func reserve(_ ext: String, _ connection: UInt64) -> String? {
        lock.withLock {
            guard handles.values.filter({ $0.ext == ext }).count < Self.maxOpen else { return nil }
            lastHandle &+= 1   // a UInt64 per open: never wraps in practice, and &+ cannot trap
            let id = "f\(lastHandle)"
            handles[id] = Held(ext: ext, connection: connection)
            return id
        }
    }

    /// Gives back a slot reserve took for an open that did not happen.
    private func release(_ id: String) {
        lock.withLock { handles[id] = nil }
    }

    // MARK: private

    /// The file values the last refs.list (or open) computed for `key`; nil: none kept.
    private func kept(_ key: Key) -> Set<String>? { lock.withLock { fileRefs[key] } }

    /// Keeps `files` for `key`; a new key past maxKept drops the oldest kept key (its next files.open recomputes).
    private func keep(_ key: Key, _ files: Set<String>) {
        lock.withLock {
            if fileRefs.updateValue(files, forKey: key) == nil { keptOrder.append(key) }
            while keptOrder.count > Self.maxKept { fileRefs[keptOrder.removeFirst()] = nil }
        }
    }

    /// The rate gate: one refs read (a refs.list, or a files.open recompute) per ext and session per refsInterval.
    /// Entries past the interval are dropped.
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
    private static func covers(_ feeds: ExtensionFeeds, _ holder: GrantHolder, _ session: String,
                               _ rows: [JSONValue]) -> Bool {
        feeds.scope(holder, .feedFiles).covers(feeds.session(named: session, rows: rows))
    }

    /// A live row's name is exactly `session` (no title, no case folding): the only sessions a refs read may target.
    static func isLive(_ session: String, _ rows: [JSONValue]) -> Bool {
        rows.contains { $0["name"]?.stringValue == session }
    }

    /// The index of the one name equal to `name` (exact: no title, no case folding); nil when none or two. The live
    /// source's session lookup.
    static func onlyIndex(of name: String, in names: [String]) -> Int? {
        let hits = names.indices.filter { names[$0] == name }
        return hits.count == 1 ? hits.first : nil
    }

    private func refuse(_ holder: GrantHolder, _ op: String, session: String?, _ code: ErrorCode, _ message: String,
                        reason: String? = nil) -> Reply.Outcome {
        audit?.append(ext: holder.id, grant: Grant.feedFiles.rawValue, op: op, session: session, outcome: "refused",
                      detail: .reason(reason ?? code.rawValue))
        return .failure(ReplyError(code: code, message: message))
    }
}
