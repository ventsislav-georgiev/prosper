import ProsperExtensions
import Darwin
import ProsperEngineKernel
import Foundation
import MachO
import os
import ProsperExtensionKit
import Security

// #2632: the resident helper (docs/extension-api-v2.md section 9, "Decided 2026-12-15: a resident helper"). A mode (b)
// extension may name a helper executable inside its own signed app bundle. While its record is trusted, enabled and
// holds `system.helper`, Prosper runs it: it starts the helper, restarts it with backoff when it exits, and stops it
// (SIGTERM to the pid it started, SIGKILL 3 s later) on disable, untrust, uninstall, revoke and quit. The helper's
// stdout JSON lines go out as `helper.message` pushes to the extension's live connections; `helper.send` requests go
// to its stdin as JSON lines. One audit line per start and per stop. Processes and time are seams (rows use fakes).

// MARK: - the path (pure checks plus lstat; the signature through ModeBAddFlow's seam)

enum ExtensionHelperPath {
    enum Refusal: Error, Equatable, Sendable {
        case empty, absolute, parent, badPart, tooLong
        case noApp
        case symlink(String)
        case outside
        case notAFile
        case notExecutable
        /// #2666 round 2 (QA q1716 n2): the file is not Mach-O (a `#!` script): its running code would be the
        /// interpreter, which never meets the pin, so it is refused before it is ever launched.
        case script
        case unsigned
        case signatureMismatch
        /// QA q1711 r3: the helper is named only by the Lua half, whose `[extension.native]` names no app, or another one.
        case halfNamesNoApp
        case halfNamesOtherApp(String)
        /// #2666 (QA q1711 r2): the code running after the launch does not meet the pin, or could not be read.
        case runningMismatch

        var text: String {
            switch self {
            case .halfNamesNoApp:
                return "the helper is named only by the Lua half, and its [extension.native] does not name the app "
                    + "(set app to the app's bundle id)"
            case .halfNamesOtherApp(let app):
                return "the helper is named only by the Lua half, and its [extension.native] names another app "
                    + "(\(OutsideText.shown(app, max: 64)))"
            case .empty: return "the helper path is empty"
            case .absolute: return "the helper path must be relative to the app bundle"
            case .parent: return "the helper path may not contain .."
            case .badPart: return "the helper path has an empty or . part"
            case .tooLong: return "the helper path is too long"
            case .noApp: return "the app's location is not known: add the app again"
            case .symlink(let part): return "the helper path goes through a symlink (\(OutsideText.shown(part, max: 64)))"
            case .outside: return "the helper is outside the app bundle"
            case .notAFile: return "the helper is not a file in the app bundle"
            case .notExecutable: return "the helper is not executable"
            case .script: return "the helper is not a signed executable; a script cannot be checked"
            case .unsigned: return "the app's signature could not be read or is not valid"
            case .signatureMismatch: return "the app's signature no longer matches the one recorded when it was added"
            case .runningMismatch: return "the started helper's signature does not match the app"
            }
        }
    }

    /// The text checks: a non-empty relative path of plain parts, no `..`, no `.` or empty part, at most
    /// ModeBNativeManifest.helperMax bytes. nil: the text is fine.
    static func check(_ rel: String) -> Refusal? {
        if rel.isEmpty { return .empty }
        if rel.utf8.count > ModeBNativeManifest.helperMax { return .tooLong }
        if rel.hasPrefix("/") || rel.hasPrefix("~") { return .absolute }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        if parts.contains("..") { return .parent }
        if parts.contains(where: { $0.isEmpty || $0 == "." || $0.contains("\0") }) { return .badPart }
        return nil
    }

    /// Whether `path` is strictly below `root` (both resolved, absolute).
    static func isInside(_ path: String, root: String) -> Bool {
        guard !root.isEmpty, root.hasPrefix("/") else { return false }
        let base = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(base) && path.count > base.count
    }

    /// `rel` inside the app bundle at `appPath`: the text checks, then every part from the bundle down is looked at
    /// without following it (lstat): the bundle itself and every part must not be a symlink, every part but the last
    /// a folder, the last a regular file with an execute bit; then the resolved file must be inside the resolved bundle.
    static func resolve(_ rel: String, appPath: String?, fm: FileManager = .default) -> Result<URL, Refusal> {
        if let r = check(rel) { return .failure(r) }
        guard let appPath, appPath.hasPrefix("/") else { return .failure(.noApp) }
        let app = URL(fileURLWithPath: appPath, isDirectory: true).standardizedFileURL
        guard let top = try? fm.attributesOfItem(atPath: app.path) else { return .failure(.noApp) }
        if top[.type] as? FileAttributeType == .typeSymbolicLink { return .failure(.symlink(app.lastPathComponent)) }
        guard top[.type] as? FileAttributeType == .typeDirectory else { return .failure(.noApp) }
        let parts = rel.split(separator: "/").map(String.init)
        var cur = app
        for (i, part) in parts.enumerated() {
            cur = cur.appendingPathComponent(part)
            guard let a = try? fm.attributesOfItem(atPath: cur.path) else { return .failure(.notAFile) }
            let type = a[.type] as? FileAttributeType
            if type == .typeSymbolicLink { return .failure(.symlink(part)) }
            let last = i == parts.count - 1
            if !last, type != .typeDirectory { return .failure(.notAFile) }
            if last {
                guard type == .typeRegular else { return .failure(.notAFile) }
                let mode = (a[.posixPermissions] as? NSNumber)?.intValue ?? 0
                guard mode & 0o111 != 0 else { return .failure(.notExecutable) }
            }
        }
        guard isInside(cur.resolvingSymlinksInPath().path, root: app.resolvingSymlinksInPath().path) else {
            return .failure(.outside)
        }
        guard isMachO(cur) else { return .failure(.script) }
        return .success(cur)
    }

    /// #2666 round 2 (QA q1716 n2): the magics a helper file may start with (thin Mach-O, 32 or 64 bit, and fat, in
    /// either byte order).
    static let machOMagics: Set<UInt32> = [UInt32(MH_MAGIC_64), UInt32(MH_CIGAM_64), UInt32(MH_MAGIC), UInt32(MH_CIGAM),
                                           UInt32(FAT_MAGIC), UInt32(FAT_CIGAM), UInt32(FAT_MAGIC_64), UInt32(FAT_CIGAM_64)]

    /// Whether the file at `url` (already resolved by `resolve`; opened as is, a symlink not followed) starts with one
    /// of `machOMagics`. A `#!` script, a short or empty file, or one that cannot be opened: false.
    static func isMachO(_ url: URL) -> Bool {
        // O_NONBLOCK (QA q1718 r1): a file swapped for a FIFO after the lstat must not block the helper queue
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var magic: UInt32 = 0
        let want = MemoryLayout<UInt32>.size
        guard read(fd, &magic, want) == want else { return false }
        return machOMagics.contains(magic)
    }

    /// The app bundle's signature against the identity recorded at add, through the same seam and the same identity
    /// rule Add an App… uses (ModeBAddFlow.readSignature, ModeBAddFlow.identity): strict validation with nested code
    /// (so the helper, nested code or a sealed resource of the bundle, is covered), the same identifier, and the same
    /// pin (team and route, or the cdhashes); a team counts only when verified against its own pin.
    static func verify(appPath: String, pinned: ModeBIdentity,
                       signature: (URL) -> ModeBAppSignature?) -> Refusal? {
        guard let sig = signature(URL(fileURLWithPath: appPath, isDirectory: true)) else { return .unsigned }
        guard sig.identifier == pinned.appBundleID else { return .signatureMismatch }
        let now = ModeBAddFlow.identity(bundleID: pinned.appBundleID, sig)
        guard now.peer == pinned.peer else { return .signatureMismatch }
        guard now.teamID == nil || sig.teamVerified else { return .signatureMismatch }
        return nil
    }

    /// #2666 (QA q1711 r2): the code that runs after the launch (`child`, read by pid) against the pin, so a helper
    /// swapped between the checks and the exec is caught. A team pin: the running code is signed by that team, verified
    /// (`teamVerified`: it met `anchor apple generic` and the team as leaf OU; its identifier is the helper's own, not
    /// the app's). A cdhash pin (an ad-hoc side-load, whose cdhash is the app's main executable's): the running code's
    /// identifier and cdhashes equal those of the helper file (`helper`, read before the bundle check). nil child or
    /// helper: refused.
    static func verifyRunning(_ child: ModeBAppSignature?, pinned: ModeBIdentity,
                              helper: ModeBAppSignature?) -> Refusal? {
        guard let child else { return .runningMismatch }
        if let team = pinned.teamID {
            return child.teamID == team && child.teamVerified ? nil : .runningMismatch
        }
        guard let helper, !child.cdhashes.isEmpty, child.cdhashes == helper.cdhashes,
              child.identifier == helper.identifier else { return .runningMismatch }
        return nil
    }

    /// QA q1711 r3: the helper a record names and, when it may not run, why. The app's own manifest wins; a helper named
    /// only by the Lua half's `[extension.native]` counts only when that table names this app (`app` equal to the bundle
    /// id recorded at add). nil: no helper is named.
    static func declared(appHelper: String?, half: NativeHalf?, appBundleID: String) -> (helper: String, refusal: Refusal?)? {
        if let appHelper { return (appHelper, nil) }
        guard let rel = half?.helper else { return nil }
        guard let named = half?.app else { return (rel, .halfNamesNoApp) }
        return named == appBundleID ? (rel, nil) : (rel, .halfNamesOtherApp(named))
    }

    /// QA q1711 r3: the helper path as declared (the app's, else the Lua half's), the one an update or a re-add compares:
    /// when it changes, system.helper is revoked so the person switches it on again for the new helper.
    static func declaredPath(appHelper: String?, half: NativeHalf?) -> String? { appHelper ?? half?.helper }

    /// The reason of the `revoke` audit line a changed helper path writes.
    static let changedReason = "the helper changed"
}

// MARK: - stdout framing

/// The helper's stdout cut into lines of at most `max` bytes (the newline not counted). A longer line is dropped whole
/// (its bytes up to its newline are skipped) and reported once as `.tooLong`.
struct ExtensionHelperLineFramer: Sendable {
    enum Item: Equatable, Sendable { case line(Data), tooLong }

    let max: Int
    private var buffer = Data()
    private var skipping = false

    init(max: Int) { self.max = max }

    mutating func feed(_ chunk: Data) -> [Item] {
        var out: [Item] = []
        var rest = chunk[...]
        while !rest.isEmpty {
            guard let nl = rest.firstIndex(of: 0x0A) else {
                if !skipping {
                    buffer.append(contentsOf: rest)
                    if buffer.count > max {
                        out.append(.tooLong)
                        buffer.removeAll()
                        skipping = true
                    }
                }
                break
            }
            if skipping {
                skipping = false
            } else {
                buffer.append(contentsOf: rest[rest.startIndex..<nl])
                if buffer.count > max { out.append(.tooLong) } else if !buffer.isEmpty { out.append(.line(buffer)) }
                buffer.removeAll()
            }
            rest = rest[rest.index(after: nl)...]
        }
        return out
    }
}

// MARK: - seams

/// How a helper ended.
enum ExtensionHelperExit: Equatable, Sendable {
    case code(Int32)
    case signal(Int32)
}

/// One running helper the supervisor started. `signal` reaches only this process's own pid, and only while it has not
/// been reaped (a pid that ended may be reused).
protocol ExtensionHelperProcess: AnyObject, Sendable {
    var pid: Int32 { get }
    var isRunning: Bool { get }
    /// Writes bytes to its stdin; false when it could not (ended, pipe closed).
    func write(_ data: Data) -> Bool
    func signal(_ sig: Int32)
    /// Waits for it to end, at most `timeout` seconds; true when it ended.
    func waitForExit(timeout: TimeInterval) -> Bool
}

/// What a launched helper reports: stdout and stderr bytes, and its end (once).
struct ExtensionHelperIO: Sendable {
    let stdout: @Sendable (Data) -> Void
    let stderr: @Sendable (Data) -> Void
    let exit: @Sendable (ExtensionHelperExit) -> Void
}

protocol ExtensionHelperLauncher: Sendable {
    /// `environment`: the helper's whole environment (QA q1711 r1: the supervisor's minimal one, nothing inherited).
    func launch(_ executable: URL, environment: [String: String], io: ExtensionHelperIO) throws -> ExtensionHelperProcess
}

/// Time: now, and a block after a delay (cancellable).
protocol ExtensionHelperScheduler: Sendable {
    func now() -> TimeInterval
    @discardableResult
    func after(_ seconds: TimeInterval, _ block: @escaping @Sendable () -> Void) -> ExtensionHelperCancel
}

final class ExtensionHelperCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

/// Where the helper's stdout values go: every live connection of the record.
protocol ExtensionHelperRelaySink: AnyObject, Sendable {
    /// Returns how many connections it went to.
    @discardableResult
    func deliver(record: String, data: JSONValue) -> Int
}

/// #2666 (QA q1711 r4): what the process table says of a pid: its start time (microseconds since 1970) and the path of
/// its executable; #2666 round 2 (QA q1716 r3): and its parent's pid (1: reparented to launchd, an orphan).
struct ExtensionHelperProcInfo: Equatable, Sendable {
    let start: Int64
    let path: String
    let ppid: Int32
}

/// #2666: the process lookups and the one signal the orphan reap needs (rows use a fake table).
protocol ExtensionHelperProcessTable: Sendable {
    /// nil: the pid is gone or could not be read.
    func info(_ pid: Int32) -> ExtensionHelperProcInfo?
    func signal(_ pid: Int32, _ sig: Int32)
}

/// #2666 (QA q1711 r4): the helpers running now (pid, start time, executable path), as one small JSON file, so the
/// next launch after a crash can end the ones left behind. The location is injected (rows use a tempDir()).
struct ExtensionHelperPidFile: Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let id: String
        let pid: Int32
        let start: Int64
        let path: String
    }

    /// A file larger than this, or more entries than `maxEntries`, is not read past.
    static let maxBytes = 256 * 1024
    static let maxEntries = 256
    static let fileName = "extension-helpers.json"

    let url: URL

    /// Application Support/Prosper/extension-helpers.json (the audit log's folder).
    static var live: ExtensionHelperPidFile {
        ExtensionHelperPidFile(url: ExtensionAuditLog.defaultDirectory.appendingPathComponent(fileName))
    }

    /// The entries recorded; [] when there is no file or it is too big or not the expected JSON.
    func read(fm: FileManager = .default) -> [Entry] {
        guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.intValue <= Self.maxBytes,
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return Array(list.prefix(Self.maxEntries))
    }

    /// Replaces the file with `entries`; none: the file is removed.
    func write(_ entries: [Entry], fm: FileManager = .default) {
        guard !entries.isEmpty else {
            try? fm.removeItem(at: url)
            return
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(entries) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

extension ExtensionFeedHub: ExtensionHelperRelaySink {
    @discardableResult
    func deliver(record: String, data: JSONValue) -> Int {
        connections(record: record).filter { push(.helperMessage, data: data, to: $0) }.count
    }
}

// MARK: - the supervisor

final class ExtensionHelperSupervisor: @unchecked Sendable {
    /// The restart delays: 1, 2, 4, 8, 16, then 30 s for every later one.
    static let backoff: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    static let backoffCap: TimeInterval = 30
    /// A helper that stayed up this long starts its backoff over.
    static let resetAfter: TimeInterval = 60
    /// Exits in a row (no uptime of `resetAfter` between them, launch failures included) before Prosper gives up.
    static let giveUpAfter = 8
    /// SIGTERM, then SIGKILL after this many seconds.
    static let killGrace: TimeInterval = 3
    /// The longest stdout or stdin line, in bytes.
    static let lineMax = 1 << 20
    /// The most stderr bytes logged per chunk.
    static let stderrMax = 1024
    /// #2666: stdout lines held until the running code's check passes: at most this many, and `lineMax` bytes in all;
    /// the ones past either are dropped.
    static let heldMaxLines = 256
    /// #2666: the reason of the stop line an orphan reap writes.
    static let orphanReason = "left running by an earlier run of Prosper"
    static let grant = Grant.systemHelper.rawValue

    /// What to run for one record: the helper path as declared, the bundle it is resolved in, and the identity the
    /// bundle's signature must still match.
    struct Spec: Equatable, Sendable {
        let id: String
        let helper: String
        let appPath: String?
        let pinned: ModeBIdentity
        /// QA q1711 r3: why the declaration itself may not run (a Lua half's helper for no app or another app); the
        /// start refuses it before any path or signature check. nil: none.
        let refusal: ExtensionHelperPath.Refusal?

        init(id: String, helper: String, appPath: String?, pinned: ModeBIdentity,
             refusal: ExtensionHelperPath.Refusal? = nil) {
            self.id = id
            self.helper = helper
            self.appPath = appPath
            self.pinned = pinned
            self.refusal = refusal
        }
    }

    /// QA q1711 r1: the only variables a helper gets, each only when Prosper's own environment has it.
    // SSH_AUTH_SOCK and the XDG base folders hold no secret and let git over ssh, gh and glab find their agent and config.
    static let environmentKeys = ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "LANGUAGE", "SHELL", "SSH_AUTH_SOCK",
                                  "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME"]

    /// QA q1711 r1: the helper's environment built from `source` (Prosper's): `environmentKeys` only, nothing else.
    static func helperEnvironment(from source: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for key in environmentKeys { if let v = source[key] { out[key] = v } }
        return out
    }

    enum StopReason: Equatable, Sendable {
        case exit(Int32), signal(Int32), revoke, disable, untrust, uninstall, quit, restart, refused(String), crashLoop

        var text: String {
            switch self {
            case .exit(let c): return "exit \(c)"
            case .signal(let s): return "signal \(s)"
            case .revoke: return "revoke"
            case .disable: return "disable"
            case .untrust: return "untrust"
            case .uninstall: return "uninstall"
            case .quit: return "quit"
            case .restart: return "restart"
            case .refused(let why): return "refused: \(why)"
            case .crashLoop:
                return "kept exiting: \(ExtensionHelperSupervisor.giveUpAfter) times in a row without staying up "
                    + "\(Int(ExtensionHelperSupervisor.resetAfter)) s; turn the extension or System Access off and on to try again"
            }
        }
    }

    enum State: Equatable, Sendable {
        case running(pid: Int32, path: String)
        case backingOff(attempt: Int, at: TimeInterval)
        case stopped(StopReason)
    }

    private struct Slot {
        var spec: Spec
        var token: UInt64
        var process: ExtensionHelperProcess?
        var startedAt: TimeInterval = 0
        /// Exits since the last start that stayed up `resetAfter`; indexes `backoff`.
        var failures = 0
        var timer: ExtensionHelperCancel?
        var framer = ExtensionHelperLineFramer(max: ExtensionHelperSupervisor.lineMax)
        /// A dropped-line burst is open: its one audit line is written.
        var dropping = false
        /// The exit reported before `launch` returned.
        var earlyExit: ExtensionHelperExit?
        /// #2666: the running code met the pin; until then stdout lines are held, not relayed.
        var verified = false
        var held: [ExtensionHelperLineFramer.Item] = []
        var heldBytes = 0
        /// #2666: this helper's line in the pid file.
        var entry: ExtensionHelperPidFile.Entry?

        /// Holds `item` unless the held lines are at `heldMaxLines` or it would take them past `lineMax` bytes.
        mutating func hold(_ item: ExtensionHelperLineFramer.Item) {
            var n = 0
            if case .line(let d) = item { n = d.count }
            guard held.count < ExtensionHelperSupervisor.heldMaxLines,
                  heldBytes + n <= ExtensionHelperSupervisor.lineMax else { return }
            held.append(item)
            heldBytes += n
        }
    }

    private let launcher: ExtensionHelperLauncher
    private let scheduler: ExtensionHelperScheduler
    private let audit: ExtensionAuditLog?
    private let relay: ExtensionHelperRelaySink?
    private let signature: @Sendable (URL) -> ModeBAppSignature?
    /// #2666 (QA q1711 r2): the running code of a pid (rows pass a fake; never a real process's signature).
    private let childSignature: @Sendable (Int32) -> ModeBAppSignature?
    private let logStderr: @Sendable (String, String) -> Void
    private let fm: FileManager
    /// QA q1711 r1: Prosper's environment, the source of the helper's minimal one (rows pass a fake).
    private let sourceEnvironment: @Sendable () -> [String: String]
    /// #2666 (QA q1711 r4): the process table and the pid file; either nil: nothing recorded, nothing reaped.
    private let processes: ExtensionHelperProcessTable?
    private let pidFile: ExtensionHelperPidFile?

    private let lock = NSLock()
    private var slots: [String: Slot] = [:]       // guarded by `lock`; running or backing off
    private var states: [String: State] = [:]     // guarded by `lock`; the last state of every id seen
    private var nextToken: UInt64 = 0             // guarded by `lock`
    private var reapQueued = false                // guarded by `lock`
    /// #2666 round 2: pid-file entries of helpers another live Prosper owns (left alone by the reap), kept in the file.
    // shortcut (QA q1718 r2): read once, at this run's first reap; entries another live Prosper writes later are
    // dropped by this run's next flush, so its orphans after a crash may go unreaped. Upgrade to a merge with the
    // file at each flush if two Prosper copies running helpers at once becomes a real setup.
    private var foreign: [ExtensionHelperPidFile.Entry] = []   // guarded by `lock`

    init(launcher: ExtensionHelperLauncher, scheduler: ExtensionHelperScheduler, audit: ExtensionAuditLog?,
         relay: ExtensionHelperRelaySink?, signature: @escaping @Sendable (URL) -> ModeBAppSignature?,
         childSignature: @escaping @Sendable (Int32) -> ModeBAppSignature?,
         processes: ExtensionHelperProcessTable? = nil, pidFile: ExtensionHelperPidFile? = nil,
         logStderr: @escaping @Sendable (String, String) -> Void = ExtensionHelperSupervisor.osLog,
         fm: FileManager = .default,
         environment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }) {
        self.launcher = launcher
        self.scheduler = scheduler
        self.audit = audit
        self.relay = relay
        self.signature = signature
        self.childSignature = childSignature
        self.processes = processes
        self.pidFile = pidFile
        self.logStderr = logStderr
        self.fm = fm
        self.sourceEnvironment = environment
    }

    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "extensions-helper")
    static let osLog: @Sendable (String, String) -> Void = { id, text in
        ExtensionHelperSupervisor.log.notice("helper \(id, privacy: .public) stderr: \(text, privacy: .private)")
    }

    /// The restart delay after `failures` exits in a row: 1, 2, 4, 8, 16, then 30 s.
    static func delay(failures: Int) -> TimeInterval {
        guard failures >= 0 else { return backoff[0] }
        return failures < backoff.count ? backoff[failures] : backoffCap
    }

    // MARK: reads

    func state(_ id: String) -> State? { lock.withLock { states[id] } }

    /// The pid of `id`'s running helper.
    func pid(_ id: String) -> Int32? { lock.withLock { slots[id]?.process?.pid } }

    var now: TimeInterval { scheduler.now() }

    // MARK: reconcile

    /// The helpers that should run now. A spec not running is started; a changed spec is restarted; a running id with
    /// no spec is stopped with `reason(id)`. A spec refused or given up on is tried again only when it changes or after
    /// a reconcile without it (disable, revoke or untrust, then back).
    func reconcile(_ wanted: [Spec], reason: (String) -> StopReason) {
        queueReapOnce()
        let ids = Set(wanted.map(\.id))
        let running: [String] = lock.withLock {
            refusedTable = refusedTable.filter { ids.contains($0.key) }
            return slots.keys.sorted()
        }
        for id in running where !ids.contains(id) { stop(id, reason(id)) }
        for spec in wanted {
            let (current, refusedSame): (Spec?, Bool) = lock.withLock {
                (slots[spec.id]?.spec, refusedTable[spec.id] == spec)
            }
            if let current {
                if current == spec { continue }
                stop(spec.id, .restart)
            } else if refusedSame {
                continue
            }
            start(spec)
        }
    }

    /// The spec each id was refused for at its last start (path or signature) or given up on after `giveUpAfter` exits
    /// in a row; cleared when the id is not wanted or starts again. In memory only: a relaunch tries every spec again.
    private var refusedTable: [String: Spec] = [:]   // guarded by `lock`

    /// Starts `spec`: its slot now, its first attempt queued (QA q1711 n1: the path checks, the signature check, which
    /// hashes the whole bundle, and the launch never run on the caller's thread, main included; they run on the
    /// scheduler's serial queue). A stop or a restart before the attempt runs makes it a no-op (its token no longer
    /// matches the slot's). The backoff
    /// starts at 1 s.
    func start(_ spec: Spec) {
        queueReapOnce()
        let token: UInt64 = lock.withLock {
            nextToken &+= 1
            slots[spec.id] = Slot(spec: spec, token: nextToken)
            refusedTable[spec.id] = nil
            return nextToken
        }
        scheduler.after(0) { [weak self] in self?.attempt(spec.id, token: token) }
    }

    /// One launch, on the scheduler's queue: the declaration's own refusal, the path and signature checks, then the
    /// launcher. A refusal stops the slot (no retry); a launch that throws counts as an exit and backs off.
    private func attempt(_ id: String, token: UInt64) {
        guard let spec = lock.withLock({ slots[id]?.token == token ? slots[id]?.spec : nil }) else { return }
        if let r = spec.refusal { return refuse(id, token: token, r) }
        let path: URL
        switch ExtensionHelperPath.resolve(spec.helper, appPath: spec.appPath, fm: fm) {
        case .failure(let r): return refuse(id, token: token, r)
        case .success(let u): path = u
        }
        // #2666: a cdhash pin compares the running code with the helper file's own signature, read before the bundle check
        let helperSignature = spec.pinned.teamID == nil ? signature(path) : nil
        if let appPath = spec.appPath,
           let r = ExtensionHelperPath.verify(appPath: appPath, pinned: spec.pinned, signature: signature) {
            return refuse(id, token: token, r)
        }
        let io = ExtensionHelperIO(
            stdout: { [weak self] data in self?.stdout(id, token: token, data) },
            stderr: { [weak self] data in self?.stderr(id, data) },
            exit: { [weak self] how in self?.exited(id, token: token, how) })
        let process: ExtensionHelperProcess
        do {
            process = try launcher.launch(path, environment: Self.helperEnvironment(from: sourceEnvironment()), io: io)
        } catch {
            audit?.append(ext: id, grant: Self.grant, op: "helper.start", outcome: "failed",
                          detail: .reason("could not launch \(path.path)"))
            exited(id, token: token, .code(-1), launchFailed: true)
            return
        }
        // #2666 (QA q1711 r2): the code that runs now, by its pid, against the pin: a swap between the checks above and
        // the exec ends it here (SIGTERM, SIGKILL 3 s later), refused and remembered like any refusal. Its stdout is held
        // until this passes.
        let running = childSignature(process.pid)
        // #2666 round 1: nothing read because it already ended is an exit, not a refusal: it backs off and counts toward
        // giveUpAfter like any quick exit. Its held lines are dropped (its code was never checked), never relayed.
        let unverified = running == nil && !process.isRunning
        if !unverified,
           let r = ExtensionHelperPath.verifyRunning(running, pinned: spec.pinned, helper: helperSignature) {
            refuse(id, token: token, r)
            terminate(process)
            return
        }
        let info = unverified ? nil : processes?.info(process.pid)
        let (keep, early): (Bool, ExtensionHelperExit?) = lock.withLock {
            guard slots[id]?.token == token else { return (false, nil) }
            if unverified {
                slots[id]?.held = []
                slots[id]?.heldBytes = 0
            }
            slots[id]?.process = process
            slots[id]?.startedAt = scheduler.now()
            if let info {
                slots[id]?.entry = .init(id: id, pid: process.pid, start: info.start, path: info.path)
            }
            states[id] = .running(pid: process.pid, path: path.path)
            let early = slots[id]?.earlyExit
            slots[id]?.earlyExit = nil
            return (true, early)
        }
        guard keep else {
            // stopped while it launched: it is ours (its pid recorded here), so it is ended the same way
            terminate(process)
            return
        }
        scheduleFlush()
        if unverified {
            audit?.append(ext: id, grant: Self.grant, op: "helper.start", outcome: "unverified",
                          detail: .reason("it exited before its code could be checked"))
        } else {
            audit?.append(ext: id, grant: Self.grant, op: "helper.start", outcome: "ok",
                          detail: .reason("pid \(process.pid), \(path.path)"))
            releaseHeld(id, token: token)
        }
        if let early { exited(id, token: token, early) }
    }

    /// #2666: the lines held while the running code was checked go out, in order; a chunk that lands meanwhile is held
    /// behind them, and the slot is marked verified only once none is left, so later lines never overtake them.
    private func releaseHeld(_ id: String, token: UInt64) {
        while true {
            let batch: [ExtensionHelperLineFramer.Item]? = lock.withLock {
                guard slots[id]?.token == token else { return nil }
                guard let held = slots[id]?.held, !held.isEmpty else {
                    slots[id]?.verified = true
                    return nil
                }
                slots[id]?.held = []
                slots[id]?.heldBytes = 0
                return held
            }
            guard let batch else { return }
            relayItems(id, batch)
        }
    }

    // MARK: the pid file and the orphan reap (#2666, QA q1711 r4)

    /// The pid file now holds the helpers running now (queued: written on the scheduler's queue, never the caller's).
    private func scheduleFlush() {
        guard pidFile != nil else { return }
        scheduler.after(0) { [weak self] in self?.flush() }
    }

    private func flush() {
        guard let pidFile else { return }
        let entries: [ExtensionHelperPidFile.Entry] = lock.withLock {
            slots.values.compactMap(\.entry).sorted { $0.id < $1.id } + foreign
        }
        pidFile.write(entries, fm: fm)
    }

    /// The first reconcile or start queues the reap once, ahead of every attempt (the scheduler's queue is serial).
    private func queueReapOnce() {
        guard pidFile != nil, processes != nil else { return }
        let first: Bool = lock.withLock {
            defer { reapQueued = true }
            return !reapQueued
        }
        guard first else { return }
        scheduler.after(0) { [weak self] in self?.reapOrphans() }
    }

    /// What a pid-file entry is now (#2666 round 2, QA q1716 r3a).
    enum Recorded: Equatable, Sendable {
        /// gone, pid 0 or 1, or reused (another start time or executable path): never signalled, dropped from the file
        case gone
        /// still that process and reparented to launchd (parent pid 1): its Prosper ended, it is reaped
        case orphan
        /// still that process with a live parent: another running Prosper (another bundle id or a bare dev binary,
        /// which share this per-user file) owns it; left alone and kept in the file
        case owned
    }

    /// Whether `e.pid` is still the process recorded in `e` (the same start time and the same executable path) and, if
    /// it is, whether it is an orphan (parent pid 1).
    static func recorded(_ e: ExtensionHelperPidFile.Entry, _ table: ExtensionHelperProcessTable) -> Recorded {
        guard e.pid > 1, let now = table.info(e.pid), now.start == e.start, now.path == e.path else { return .gone }
        return now.ppid == 1 ? .orphan : .owned
    }

    /// The helpers a crashed run left behind: each orphan (`recorded`) gets SIGTERM, then SIGKILL after `killGrace` if it
    /// is still that orphan; one stop line each. The file is rewritten with the owned entries only. Returns those.
    @discardableResult
    static func reap(_ pidFile: ExtensionHelperPidFile, _ processes: ExtensionHelperProcessTable,
                     audit: ExtensionAuditLog?, scheduler: ExtensionHelperScheduler,
                     fm: FileManager = .default) -> [ExtensionHelperPidFile.Entry] {
        var ended: [ExtensionHelperPidFile.Entry] = []
        var kept: [ExtensionHelperPidFile.Entry] = []
        for e in pidFile.read(fm: fm) {
            switch recorded(e, processes) {
            case .gone: continue
            case .owned: kept.append(e)
            case .orphan:
                processes.signal(e.pid, SIGTERM)
                ended.append(e)
                audit?.append(ext: e.id, grant: grant, op: "helper.stop", outcome: "ok",
                              detail: .reason("\(orphanReason) (pid \(e.pid))"))
            }
        }
        pidFile.write(kept, fm: fm)
        for e in ended {
            scheduler.after(killGrace) {
                if recorded(e, processes) == .orphan { processes.signal(e.pid, SIGKILL) }
            }
        }
        return kept
    }

    /// The supervisor's reap (first reconcile or start, ahead of every attempt): `reap`, then the owned entries are
    /// carried in every later write of the file.
    func reapOrphans() {
        guard let pidFile, let processes else { return }
        let kept = Self.reap(pidFile, processes, audit: audit, scheduler: scheduler, fm: fm)
        lock.withLock { foreign = kept }
        flush()
    }

    /// #2666 round 2 (QA q1716 r3b): the reap at app start (ExtensionXPCService.start), with no supervisor built: queued
    /// on the helper queue, so a later reconcile's reap, on the same serial queue, reads the file this one rewrote. No
    /// file: nothing read, nothing signalled.
    static func reapAtLaunch(pidFile: ExtensionHelperPidFile = .live,
                             processes: ExtensionHelperProcessTable = LiveHelperProcessTable(),
                             audit: ExtensionAuditLog? = ExtensionAuditLog.shared,
                             scheduler: ExtensionHelperScheduler = LiveHelperScheduler()) {
        scheduler.after(0) { _ = reap(pidFile, processes, audit: audit, scheduler: scheduler) }
    }

    private func refuse(_ id: String, token: UInt64, _ r: ExtensionHelperPath.Refusal) {
        let current: Bool = lock.withLock {
            guard let slot = slots[id], slot.token == token else { return false }
            slot.timer?.cancel()
            refusedTable[id] = slot.spec
            slots[id] = nil
            states[id] = .stopped(.refused(r.text))
            return true
        }
        guard current else { return }
        audit?.append(ext: id, grant: Self.grant, op: "helper.start", outcome: "refused", detail: .reason(r.text))
    }

    /// The helper ended by itself: one stop line, then a restart after the backoff (reset by an uptime of 60 s). The
    /// `giveUpAfter`th exit in a row writes one "gave_up" stop line instead, removes the slot and schedules nothing.
    /// `launchFailed`: the launcher threw, so there is no process and no stop line (the start's "failed" line says it).
    private func exited(_ id: String, token: UInt64, _ how: ExtensionHelperExit, launchFailed: Bool = false) {
        let next: (delay: TimeInterval, token: UInt64, gaveUp: Bool)? = lock.withLock {
            guard var slot = slots[id], slot.token == token else { return nil }
            if slot.process == nil, !launchFailed {
                // reported before launch returned: `attempt` handles it once the process is recorded
                slot.earlyExit = how
                slots[id] = slot
                return nil
            }
            if slot.process != nil, scheduler.now() - slot.startedAt >= Self.resetAfter { slot.failures = 0 }
            let delay = Self.delay(failures: slot.failures)
            slot.failures += 1
            if slot.failures >= Self.giveUpAfter {
                // a crash loop: no retry; remembered like a refusal so reconcile does not start it again
                slot.timer?.cancel()
                refusedTable[id] = slot.spec
                slots[id] = nil
                states[id] = .stopped(.crashLoop)
                return (0, 0, true)
            }
            slot.process = nil
            slot.startedAt = 0
            slot.framer = ExtensionHelperLineFramer(max: Self.lineMax)
            slot.dropping = false
            slot.verified = false
            slot.held = []
            slot.heldBytes = 0
            slot.entry = nil
            nextToken &+= 1
            slot.token = nextToken
            states[id] = .backingOff(attempt: slot.failures, at: scheduler.now() + delay)
            slots[id] = slot
            return (delay, nextToken, false)
        }
        guard let next else { return }
        scheduleFlush()
        if next.gaveUp {
            audit?.append(ext: id, grant: Self.grant, op: "helper.stop", outcome: "gave_up",
                          detail: .reason(StopReason.crashLoop.text))
            return
        }
        if !launchFailed {
            let reason: StopReason
            switch how {
            case .code(let c): reason = .exit(c)
            case .signal(let s): reason = .signal(s)
            }
            audit?.append(ext: id, grant: Self.grant, op: "helper.stop", outcome: "ok", detail: .reason(reason.text))
        }
        let retryToken = next.token
        let timer = scheduler.after(next.delay) { [weak self] in self?.attempt(id, token: retryToken) }
        lock.withLock {
            if slots[id]?.token == retryToken { slots[id]?.timer = timer } else { timer.cancel() }
        }
    }

    /// Stops `id`'s helper: SIGTERM to the pid it started, SIGKILL after `killGrace` if it is still there. One stop
    /// line when a helper was running. A helper backing off just stops trying.
    func stop(_ id: String, _ reason: StopReason) {
        let process: ExtensionHelperProcess? = lock.withLock {
            guard let slot = slots.removeValue(forKey: id) else { return nil }
            slot.timer?.cancel()
            states[id] = .stopped(reason)
            return slot.process
        }
        guard let process else { return }
        scheduleFlush()
        audit?.append(ext: id, grant: Self.grant, op: "helper.stop", outcome: "ok", detail: .reason(reason.text))
        terminate(process)
    }

    /// SIGTERM now, SIGKILL after `killGrace` unless it ended.
    private func terminate(_ p: ExtensionHelperProcess) {
        p.signal(SIGTERM)
        scheduler.after(Self.killGrace) {
            if p.isRunning { p.signal(SIGKILL) }
        }
    }

    /// Prosper quits (applicationWillTerminate): every helper gets SIGTERM; each still there after `killGrace` (one
    /// deadline for all) gets SIGKILL. Blocks at most about `killGrace` seconds.
    func stopAll(_ reason: StopReason = .quit) {
        let (ended, kept): ([(String, ExtensionHelperProcess)], [ExtensionHelperPidFile.Entry]) = lock.withLock {
            let all = slots
            slots.removeAll()
            var out: [(String, ExtensionHelperProcess)] = []
            for (id, slot) in all {
                slot.timer?.cancel()
                states[id] = .stopped(reason)
                if let p = slot.process { out.append((id, p)) }
            }
            return (out.sorted { $0.0 < $1.0 }, foreign)
        }
        // #2666: Prosper is quitting, the queue may never run again: the pid file is cleared here (round 2: but for the
        // entries another live Prosper owns)
        pidFile?.write(kept, fm: fm)
        for (id, p) in ended {
            audit?.append(ext: id, grant: Self.grant, op: "helper.stop", outcome: "ok", detail: .reason(reason.text))
            p.signal(SIGTERM)
        }
        let deadline = scheduler.now() + Self.killGrace
        for (_, p) in ended where !p.waitForExit(timeout: max(0, deadline - scheduler.now())) {
            p.signal(SIGKILL)
        }
    }

    // MARK: relay

    /// stdout bytes: framed into lines; each JSON line goes to the record's connections. A line over `lineMax`, not
    /// JSON or (#3596) nested too deep is dropped; the first drop of a burst (drops with no good line between) writes one
    /// audit line.
    /// #2666: until the running code's check passes, the framed lines are held (Slot.hold), not relayed.
    private func stdout(_ id: String, token: UInt64, _ chunk: Data) {
        let items: [ExtensionHelperLineFramer.Item]? = lock.withLock {
            guard slots[id]?.token == token, let got = slots[id]?.framer.feed(chunk) else { return nil }
            if slots[id]?.verified == true { return got }
            for item in got { slots[id]?.hold(item) }
            return nil
        }
        relayItems(id, items ?? [])
    }

    private func relayItems(_ id: String, _ items: [ExtensionHelperLineFramer.Item]) {
        for item in items {
            let value: JSONValue?
            let why: String
            switch item {
            case .line(let d):
                do {
                    value = try ScriptJSON.read(JSONValue.self, d)
                    why = ""
                } catch {
                    value = nil
                    why = error == .tooDeep ? "nested too deep" : "not JSON"
                }
            case .tooLong:
                value = nil
                why = "over 1 MiB"
            }
            let audited: Bool = lock.withLock {
                guard slots[id] != nil else { return false }
                if value != nil { slots[id]?.dropping = false; return false }
                if slots[id]?.dropping == true { return false }
                slots[id]?.dropping = true
                return true
            }
            if let value {
                relay?.deliver(record: id, data: value)
            } else if audited {
                audit?.append(ext: id, grant: Self.grant, op: "helper.line", outcome: "dropped", detail: .reason(why))
            }
        }
    }

    /// stderr: the extension's log only (never a push, never the UI), cleaned and cut.
    private func stderr(_ id: String, _ chunk: Data) {
        let text = String(decoding: chunk.prefix(Self.stderrMax), as: UTF8.self)
        logStderr(id, OutsideText.shown(text, max: Self.stderrMax))
    }

    /// `helper.send`: `value` as one JSON line to `id`'s helper stdin.
    func send(_ id: String, _ value: JSONValue?) -> Reply.Outcome {
        guard let value else { return .failure(ReplyError(code: .failed, message: "helper.send needs message")) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var line = try? enc.encode(value) else {
            return .failure(ReplyError(code: .failed, message: "the message is not JSON"))
        }
        guard line.count <= Self.lineMax else {
            return .failure(ReplyError(code: .tooLarge, message: "the message is over 1 MiB"))
        }
        line.append(0x0A)
        guard let p = lock.withLock({ slots[id]?.process }) else {
            return .failure(ReplyError(code: .failed, message: "the helper is not running"))
        }
        guard p.write(line) else { return .failure(ReplyError(code: .failed, message: "the helper is not running")) }
        return .success(.object(["sent": .bool(true)]))
    }

    /// The dispatch's `helper.send` handler (the dispatch checked system.helper before it runs).
    func handler() -> ExtensionXPCDispatch.Handler {
        { [weak self] request, holder in
            guard let self else { return .failure(ReplyError(code: .failed, message: "the helper is not running")) }
            return self.send(holder.id, request.args["message"])
        }
    }
}

// MARK: - live seams (rows never run these, but the one integration row runs the launcher on a temp script)

final class LiveHelperProcess: ExtensionHelperProcess, @unchecked Sendable {
    private let process: Process
    private let stdin: FileHandle
    let pid: Int32

    init(process: Process, stdin: FileHandle) {
        self.process = process
        self.stdin = stdin
        self.pid = process.processIdentifier
    }

    var isRunning: Bool { process.isRunning }

    func write(_ data: Data) -> Bool {
        guard process.isRunning else { return false }
        do { try stdin.write(contentsOf: data); return true } catch { return false }
    }

    /// Only the pid this object started, and only while it is not reaped.
    func signal(_ sig: Int32) {
        guard pid > 0, process.isRunning else { return }
        Darwin.kill(pid, sig)
    }

    func waitForExit(timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() >= end { return false }
            usleep(20_000)
        }
        return true
    }
}

struct LiveHelperLauncher: ExtensionHelperLauncher {
    func launch(_ executable: URL, environment: [String: String], io: ExtensionHelperIO) throws -> ExtensionHelperProcess {
        let p = Process()
        p.executableURL = executable
        p.arguments = []
        p.environment = environment   // QA q1711 r1: only what the supervisor built, never Prosper's whole environment
        p.currentDirectoryURL = executable.deletingLastPathComponent()
        let input = Pipe(), output = Pipe(), errors = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = errors
        // a write to a helper that ended fails instead of raising SIGPIPE in Prosper
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        output.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { io.stdout(d) }
        }
        errors.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { io.stderr(d) }
        }
        p.terminationHandler = { t in
            io.exit(t.terminationReason == .uncaughtSignal ? .signal(t.terminationStatus) : .code(t.terminationStatus))
        }
        try p.run()
        return LiveHelperProcess(process: p, stdin: input.fileHandleForWriting)
    }
}

struct LiveHelperScheduler: ExtensionHelperScheduler {
    private static let queue = DispatchQueue(label: "eu.illegible.prosper.extension-helper", qos: .utility)

    func now() -> TimeInterval { Date().timeIntervalSince1970 }

    @discardableResult
    func after(_ seconds: TimeInterval, _ block: @escaping @Sendable () -> Void) -> ExtensionHelperCancel {
        let c = ExtensionHelperCancel()
        Self.queue.asyncAfter(deadline: .now() + max(0, seconds)) {
            if !c.isCancelled { block() }
        }
        return c
    }
}

/// #2666 (QA q1711 r4): the real process table (proc_pidinfo PROC_PIDTBSDINFO for the start time, proc_pidpath for the
/// executable). Rows never run it; the reap signals only a pid whose start time and path match what was recorded.
struct LiveHelperProcessTable: ExtensionHelperProcessTable {
    func info(_ pid: Int32) -> ExtensionHelperProcInfo? {
        guard pid > 1 else { return nil }
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        // the kernel's values, checked before the conversion and the arithmetic (no trap on a bad read)
        guard bsd.pbi_start_tvsec < 1 << 40, bsd.pbi_start_tvusec < 1_000_000 else { return nil }
        let start = Int64(bsd.pbi_start_tvsec) * 1_000_000 + Int64(bsd.pbi_start_tvusec)
        guard let ppid = Int32(exactly: bsd.pbi_ppid) else { return nil }
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0, Int(n) <= buf.count else { return nil }
        let path = String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return ExtensionHelperProcInfo(start: start, path: path, ppid: ppid)
    }

    func signal(_ pid: Int32, _ sig: Int32) {
        guard pid > 1 else { return }
        _ = Darwin.kill(pid, sig)
    }
}

/// #2666 (QA q1711 r2): the running code of a pid through SecCode: SecCodeCopyGuestWithAttributes by pid, then
/// SecCodeCheckValidity (the running code is validly signed and its file on disk is still the code that runs), then
/// its identifier, team and cdhash; a team counts as verified only when the running code meets `anchor apple generic`
/// with that team as leaf OU. nil: gone, unsigned or invalid. Rows never run it.
enum ExtensionHelperRunningCode {
    static func read(pid: Int32) -> ModeBAppSignature? {
        guard pid > 1 else { return nil }
        var code: SecCode?
        let attrs = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
        var info: CFDictionary?
        let staticView = unsafeBitCast(code, to: SecStaticCode.self)
        guard SecCodeCopySigningInformation(staticView, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let d = info as? [String: Any], let identifier = d[kSecCodeInfoIdentifier as String] as? String else { return nil }
        let team = d[kSecCodeInfoTeamIdentifier as String] as? String
        let hashes = ((d[kSecCodeInfoUnique as String] as? Data).map { [$0] } ?? [])
            .map { $0.prefix(20).map { String(format: "%02x", $0) }.joined() }
        var verified = false
        if let team, ExtensionPeerRequirement.validTeam(team) {
            var requirement: SecRequirement?
            let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
            if SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement {
                verified = SecCodeCheckValidity(code, [], requirement) == errSecSuccess
            }
        }
        return ModeBAppSignature(identifier: identifier, teamID: team, cdhashes: hashes, teamVerified: verified)
    }
}

extension ExtensionHelperSupervisor {
    /// The app's supervisor: the live launcher and clock, the app's audit log, the XPC host's hub, the real signature
    /// reads (the bundle's and, #2666, the running helper's), the real process table and the pid file in Application
    /// Support. Built only from the app's wiring (ExtensionXPCService.start, never under XCTest) and
    /// applicationWillTerminate.
    static let shared = ExtensionHelperSupervisor(
        launcher: LiveHelperLauncher(), scheduler: LiveHelperScheduler(), audit: ExtensionAuditLog.shared,
        relay: ExtensionXPCHost.shared.hub, signature: { ModeBAddFlow.readSignature($0) },
        childSignature: { ExtensionHelperRunningCode.read(pid: $0) },
        processes: LiveHelperProcessTable(), pidFile: .live)

    /// Whether the app built `shared` (applicationWillTerminate stops helpers only then: it never builds it).
    @MainActor static var sharedStarted = false
}

// MARK: - what the registry wants

extension ExtensionRegistry {
    /// #2632: the helpers that should run: every enabled, trusted mode (b) record (not built in) that holds
    /// system.helper and names a helper (its app's manifest first, else its Lua half's `[extension.native] helper`).
    /// QA q1711 r3: a Lua half's helper carries a refusal unless that table names this app (ExtensionHelperPath.declared).
    func helperSpecs(_ identities: ModeBIdentityStore) -> [ExtensionHelperSupervisor.Spec] {
        guard !isStopped else { return [] }   // #2762: a stopped registry wants no helper; start() wants them again
        return modeBRecords(identities).compactMap { r in
            guard !r.holder.isSystem, r.holder.trusted, grantStore.isGranted(r.holder, .systemHelper) else { return nil }
            guard let d = ExtensionHelperPath.declared(appHelper: r.identity.native?.helper,
                                                       half: record(id: r.id)?.manifest.`extension`.native,
                                                       appBundleID: r.identity.appBundleID) else { return nil }
            return .init(id: r.id, helper: d.helper, appPath: r.identity.native?.appPath, pinned: r.identity.peer,
                         refusal: d.refusal)
        }
    }

    /// QA q1711 r3: an update of the Lua half changed the declared helper path (`before`, read before the update): a
    /// held system.helper is revoked with one `revoke` line ("the helper changed"), so the person switches it on again.
    /// Returns whether it was revoked.
    @discardableResult
    func revokeHelperIfChanged(_ id: String, before: String?) -> Bool {
        let after = ExtensionHelperPath.declaredPath(appHelper: modeBIdentities.identity(id)?.native?.helper,
                                                     half: record(id: id)?.manifest.`extension`.native)
        guard after != before, grantStore.entry(id, .systemHelper)?.granted == true,
              grantStore.revoke(id, .systemHelper) else { return false }
        grantAudit?.append(ext: id, grant: Grant.systemHelper.rawValue, op: "revoke", outcome: "ok",
                           detail: .reason(ExtensionHelperPath.changedReason))
        return true
    }

    /// #2632: why `id` no longer has a helper to run: uninstalled (no record and no added app), untrusted, disabled,
    /// or its system.helper grant revoked (else: disable, e.g. the helper is no longer named).
    func helperStopReason(_ id: String, _ identities: ModeBIdentityStore) -> ExtensionHelperSupervisor.StopReason {
        if isStopped { return .quit }   // #2762: stopped with the registry, as at quit (the audit line says so)
        let identity = identities.identity(id)
        let holder: GrantHolder
        if let r = record(id: id) {
            if !r.trusted { return .untrust }
            if !r.enabled { return .disable }
            guard identity != nil else { return .uninstall }
            holder = grantHolder(for: r, identities)
        } else if let native = identity?.native {
            if !native.trusted { return .untrust }
            holder = GrantHolder(id: id, trusted: true, isSystem: false, requested: native.requested)
        } else {
            return .uninstall
        }
        return grantStore.isGranted(holder, .systemHelper) ? .disable : .revoke
    }
}
