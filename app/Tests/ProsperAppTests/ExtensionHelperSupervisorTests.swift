@testable import ProsperExtensions
import Darwin
import Foundation
import MachO
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

// #2632: the resident helper (docs/extension-api-v2.md section 9). Offscreen only: helpers are fakes (a fake launcher
// and process, a fake clock), app bundles are folders in a tempDir() with a fake signature (no real signature is
// read), stores are on scratch defaults with their own notification center, the audit log is in a tempDir(). The one
// live row runs a shell script the row writes in its own tempDir() and stops it by the pid it recorded.

// MARK: - fakes

final class FakeHelperScheduler: ExtensionHelperScheduler, @unchecked Sendable {
    private struct Item {
        let at: TimeInterval
        let cancel: ExtensionHelperCancel
        let block: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var t: TimeInterval = 1_000
    private var items: [Item] = []

    func now() -> TimeInterval { lock.withLock { t } }

    @discardableResult
    func after(_ seconds: TimeInterval, _ block: @escaping @Sendable () -> Void) -> ExtensionHelperCancel {
        let c = ExtensionHelperCancel()
        lock.withLock { items.append(Item(at: t + seconds, cancel: c, block: block)) }
        return c
    }

    /// The delays (from now) of the blocks still waiting and not cancelled, soonest first.
    var pending: [TimeInterval] {
        lock.withLock { items.filter { !$0.cancel.isCancelled }.map { $0.at - t }.sorted() }
    }

    /// Moves the clock by `seconds`, running every block that falls due on the way, in time order.
    func advance(_ seconds: TimeInterval) {
        let target = lock.withLock { t + seconds }
        while true {
            let next: Item? = lock.withLock {
                guard let i = items.indices.filter({ items[$0].at <= target }).min(by: { items[$0].at < items[$1].at })
                else { return nil }
                let item = items.remove(at: i)
                t = max(t, item.at)
                return item
            }
            guard let next else { break }
            if !next.cancel.isCancelled { next.block() }
        }
        lock.withLock { t = target }
    }
}

final class FakeHelperProcess: ExtensionHelperProcess, @unchecked Sendable {
    let pid: Int32
    let io: ExtensionHelperIO
    private let lock = NSLock()
    private var running = true
    private var _signals: [Int32] = []
    private var _writes: [Data] = []
    /// SIGTERM ends it (and reports the exit, as a real one would after a stop).
    var endsOnTerm = false
    /// What waitForExit answers.
    var waitAnswer = true

    init(pid: Int32, io: ExtensionHelperIO) {
        self.pid = pid
        self.io = io
    }

    var isRunning: Bool { lock.withLock { running } }
    var signals: [Int32] { lock.withLock { _signals } }
    var writes: [Data] { lock.withLock { _writes } }

    func write(_ data: Data) -> Bool {
        lock.withLock {
            guard running else { return false }
            _writes.append(data)
            return true
        }
    }

    func signal(_ sig: Int32) {
        let end: Bool = lock.withLock {
            _signals.append(sig)
            let end = running && (sig == SIGKILL || (sig == SIGTERM && endsOnTerm))
            if end { running = false }
            return end
        }
        if end { io.exit(.signal(sig)) }
    }

    func waitForExit(timeout: TimeInterval) -> Bool {
        if waitAnswer { lock.withLock { running = false } }
        return waitAnswer
    }

    /// The helper exits by itself.
    func exit(_ code: Int32) {
        lock.withLock { running = false }
        io.exit(.code(code))
    }
}

final class FakeHelperLauncher: ExtensionHelperLauncher, @unchecked Sendable {
    struct Failed: Error {}
    private let lock = NSLock()
    private var _launched: [URL] = []
    private var _environments: [[String: String]] = []
    private var _processes: [FakeHelperProcess] = []
    private var nextPID: Int32 = 4_242
    var throwNext = false
    /// The next launch reports its exit before launch returns.
    var exitDuringLaunch = false
    var endsOnTerm = false

    var launched: [URL] { lock.withLock { _launched } }
    /// The environment each launch was given.
    var environments: [[String: String]] { lock.withLock { _environments } }
    var processes: [FakeHelperProcess] { lock.withLock { _processes } }

    func launch(_ executable: URL, environment: [String: String], io: ExtensionHelperIO) throws -> ExtensionHelperProcess {
        if throwNext { throwNext = false; throw Failed() }
        let p: FakeHelperProcess = lock.withLock {
            _launched.append(executable)
            _environments.append(environment)
            let p = FakeHelperProcess(pid: nextPID, io: io)
            p.endsOnTerm = endsOnTerm
            nextPID += 1
            _processes.append(p)
            return p
        }
        if exitDuringLaunch { exitDuringLaunch = false; p.exit(7) }
        return p
    }
}

final class FakeHelperRelay: ExtensionHelperRelaySink, @unchecked Sendable {
    private let lock = NSLock()
    private var _got: [(String, JSONValue)] = []
    var got: [(String, JSONValue)] { lock.withLock { _got } }

    func deliver(record: String, data: JSONValue) -> Int {
        lock.withLock { _got.append((record, data)) }
        return 1
    }
}

final class HelperGrantLists: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [[String]] = []
    var all: [[String]] { lock.withLock { list } }
    func add(_ g: [String]) { lock.withLock { list.append(g) } }
}

final class StderrLines: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [(String, String)] = []
    var lines: [(String, String)] { lock.withLock { _lines } }
    func add(_ id: String, _ text: String) { lock.withLock { _lines.append((id, text)) } }
}

/// A helper fixture: a fake app bundle with an executable helper, its pinned identity and a matching fake signature.
struct HelperRig {
    static let ext = "com.example.board"
    static let appID = "io.example.Board"
    static let team = "ABCDE12345"
    static let rel = "Contents/Helpers/BoardHelper"

    let app: URL
    let launcher = FakeHelperLauncher()
    let clock = FakeHelperScheduler()
    let relay = FakeHelperRelay()
    let stderr = StderrLines()
    let log: ExtensionAuditLog
    let supervisor: ExtensionHelperSupervisor

    static var pinned: ModeBIdentity { ModeBIdentity(appBundleID: appID, route: .sideLoad, teamID: team) }
    static var goodSignature: ModeBAppSignature {
        ModeBAppSignature(identifier: appID, teamID: team, cdhashes: [String(repeating: "ab", count: 20)], teamVerified: true)
    }

    /// Every call of the signature seam, with whether it ran on the main thread.
    let signatureCalls = HelperSeamCalls()

    /// A fake source environment (QA q1711 r1): the helper's is built from this, never from the real one.
    static let sourceEnvironment: [String: String] = [
        "HOME": "/Users/example", "USER": "example", "LOGNAME": "example", "PATH": "/usr/bin:/bin",
        "TMPDIR": "/private/tmp/example/", "LANG": "en_US.UTF-8", "SHELL": "/bin/zsh",
        "SECRET_TOKEN": "fake-token", "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib", "SSH_AUTH_SOCK": "/tmp/agent.sock",
    ]

    /// #2666: the running-code seam (a fake: no real process's signature is read).
    let child: FakeChildSignature
    /// #2666: the fake process table and, with `pidFile: true`, a pid file in a tempDir().
    let processes = FakeHelperProcessTable()
    let pidFile: ExtensionHelperPidFile?

    init(_ test: XCTestCase, signature: ModeBAppSignature? = HelperRig.goodSignature,
         child: ModeBAppSignature? = HelperRig.goodSignature, pidFile: Bool = false,
         signatureByURL: (@Sendable (URL) -> ModeBAppSignature?)? = nil) throws {
        app = test.tempDir("helper-app").appendingPathComponent("Board.app", isDirectory: true)
        try HelperRig.makeHelper(in: app, rel: HelperRig.rel)
        log = ExtensionAuditLog(directory: test.tempDir("helper-audit"))
        let c = FakeChildSignature(child)
        self.child = c
        let file = pidFile ? ExtensionHelperPidFile(url: test.tempDir("helper-pids").appendingPathComponent("helpers.json")) : nil
        self.pidFile = file
        let sig = signature, lines = stderr, calls = signatureCalls
        supervisor = ExtensionHelperSupervisor(launcher: launcher, scheduler: clock, audit: log, relay: relay,
                                               signature: { url in calls.add(); return signatureByURL?(url) ?? sig },
                                               childSignature: { c.read($0) },
                                               processes: pidFile ? processes as ExtensionHelperProcessTable : nil, pidFile: file,
                                               logStderr: { lines.add($0, $1) },
                                               environment: { HelperRig.sourceEnvironment })
    }

    static func makeHelper(in app: URL, rel: String, mode: Int = 0o755) throws {
        let file = app.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // #2666 round 2: a Mach-O magic header (a fake: never launched by these rows), so the magic check passes
        try machOHeader.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    /// The first bytes of a 64-bit Mach-O file, as written on disk (host order), plus a few zero bytes.
    static var machOHeader: Data { magic(UInt32(MH_MAGIC_64)) + Data(repeating: 0, count: 12) }

    static func magic(_ m: UInt32) -> Data { withUnsafeBytes(of: m) { Data($0) } }

    func spec(_ rel: String = HelperRig.rel, id: String = HelperRig.ext, appPath: String? = nil,
              pinned: ModeBIdentity = HelperRig.pinned) -> ExtensionHelperSupervisor.Spec {
        .init(id: id, helper: rel, appPath: appPath ?? app.path, pinned: pinned)
    }

    func lines(_ op: String) -> [ExtensionAuditLog.Entry] { log.read(limit: 1_000).filter { $0.op == op } }

    /// The supervisor's reconcile, then the fake clock runs what it queued now (QA q1711 n1: a start's attempt is queued,
    /// never run on the caller's thread).
    func reconcile(_ wanted: [ExtensionHelperSupervisor.Spec], reason: (String) -> ExtensionHelperSupervisor.StopReason) {
        supervisor.reconcile(wanted, reason: reason)
        clock.advance(0)
    }
}

/// #2666: the running-code seam's fake: what it answers, the pids it was asked about, and a hook run inside the check
/// (a row pushes stdout from there to see it held).
final class FakeChildSignature: @unchecked Sendable {
    private let lock = NSLock()
    private var _answer: ModeBAppSignature?
    private var _pids: [Int32] = []
    private var _onCheck: (@Sendable (Int32) -> Void)?

    init(_ answer: ModeBAppSignature?) { _answer = answer }

    var answer: ModeBAppSignature? {
        get { lock.withLock { _answer } }
        set { lock.withLock { _answer = newValue } }
    }
    var onCheck: (@Sendable (Int32) -> Void)? {
        get { lock.withLock { _onCheck } }
        set { lock.withLock { _onCheck = newValue } }
    }
    var pids: [Int32] { lock.withLock { _pids } }

    func read(_ pid: Int32) -> ModeBAppSignature? {
        let (answer, hook): (ModeBAppSignature?, (@Sendable (Int32) -> Void)?) = lock.withLock {
            _pids.append(pid)
            return (_answer, _onCheck)
        }
        hook?(pid)
        return answer
    }
}

/// #2666: a fake process table: pids with their start time and path; every signal is recorded, never sent.
final class FakeHelperProcessTable: ExtensionHelperProcessTable, @unchecked Sendable {
    private let lock = NSLock()
    private var table: [Int32: ExtensionHelperProcInfo] = [:]
    private var _signals: [String] = []

    /// `ppid`: 1 (reparented to launchd, an orphan) unless a row says otherwise.
    func set(_ pid: Int32, start: Int64, path: String, ppid: Int32 = 1) {
        lock.withLock { table[pid] = ExtensionHelperProcInfo(start: start, path: path, ppid: ppid) }
    }

    func remove(_ pid: Int32) { lock.withLock { table[pid] = nil } }

    /// "pid:signal" for every signal, in order.
    var signals: [String] { lock.withLock { _signals } }

    func info(_ pid: Int32) -> ExtensionHelperProcInfo? { lock.withLock { table[pid] } }

    func signal(_ pid: Int32, _ sig: Int32) { lock.withLock { _signals.append("\(pid):\(sig)") } }
}

/// A flag set from any thread (the signature seam's call), with the thread it was set on.
final class HelperSeamCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var _onMain: [Bool] = []
    var onMain: [Bool] { lock.withLock { _onMain } }
    func add() { lock.withLock { _onMain.append(Thread.isMainThread) } }
}

// MARK: - the supervisor

final class ExtensionHelperSupervisorTests: XCTestCase {
    func testStartsTheHelperAndAuditsItsPidAndPath() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.launcher.launched.count, 1)
        XCTAssertEqual(r.launcher.launched.last?.lastPathComponent, "BoardHelper")
        XCTAssertEqual(r.supervisor.pid(HelperRig.ext), 4_242)
        guard case .running(let pid, let path)? = r.supervisor.state(HelperRig.ext) else { return XCTFail("not running") }
        XCTAssertEqual(pid, 4_242)
        XCTAssertTrue(path.hasSuffix(HelperRig.rel))
        let start = r.lines("helper.start")
        XCTAssertEqual(start.count, 1)
        XCTAssertEqual(start.last?.outcome, "ok")
        XCTAssertEqual(start.last?.grant, "system.helper")
        XCTAssertTrue(start.last?.detail?.hasPrefix("pid 4242, ") == true, start.last?.detail ?? "")
        // the same spec again: nothing new
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.launcher.launched.count, 1)
    }

    func testDelaysAre1248Then16Then30Capped() {
        XCTAssertEqual((0..<8).map { ExtensionHelperSupervisor.delay(failures: $0) }, [1, 2, 4, 8, 16, 30, 30, 30])
        XCTAssertEqual(ExtensionHelperSupervisor.delay(failures: 1_000), 30)
    }

    /// Each exit restarts after 1, 2, 4, 8, 16, 30, 30 s; one stop line per exit with its code.
    func testRestartsOnExitWithBackoffCappedAt30() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        var seen: [TimeInterval] = []
        for n in 0..<7 {
            XCTAssertEqual(r.launcher.processes.count, n + 1)
            r.launcher.processes.last?.exit(3)
            guard let d = r.clock.pending.first else { return XCTFail("no restart scheduled after exit \(n)") }
            seen.append(d)
            if case .backingOff(let attempt, _)? = r.supervisor.state(HelperRig.ext) {
                XCTAssertEqual(attempt, n + 1)
            } else { XCTFail("not backing off") }
            r.clock.advance(d - 0.5)
            XCTAssertEqual(r.launcher.processes.count, n + 1, "not before its delay")
            r.clock.advance(0.5)
        }
        XCTAssertEqual(seen, [1, 2, 4, 8, 16, 30, 30])
        let stops = r.lines("helper.stop")
        XCTAssertEqual(stops.count, 7)
        XCTAssertEqual(stops.last?.detail, "exit 3")
        XCTAssertEqual(r.lines("helper.start").count, 8)
    }

    /// A helper that stayed up 60 s starts over at 1 s; one up 59.5 s does not (the clock steps are exact binary values).
    func testBackoffResetsAfterSixtySecondsUp() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        for _ in 0..<3 {   // delays 1, 2, 4
            r.launcher.processes.last?.exit(1)
            r.clock.advance(r.clock.pending.first ?? 0)
        }
        r.clock.advance(59.5)
        r.launcher.processes.last?.exit(1)
        XCTAssertEqual(r.clock.pending.first, 8, "59.5 s up: the backoff goes on")
        r.clock.advance(8)
        r.clock.advance(60)
        r.launcher.processes.last?.exit(1)
        XCTAssertEqual(r.clock.pending.first, 1, "60 s up: the backoff starts over")
    }

    func testASignalExitIsAuditedAsASignal() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        r.launcher.processes.last?.io.exit(.signal(SIGSEGV))
        XCTAssertEqual(r.lines("helper.stop").last?.detail, "signal \(SIGSEGV)")
    }

    /// A stop: SIGTERM to the pid it started, SIGKILL 3 s later when it is still there; one stop line with the reason.
    func testStopSendsTermThenKillAfterThreeSeconds() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        let p = try XCTUnwrap(r.launcher.processes.last)
        r.reconcile([]) { _ in .revoke }
        XCTAssertEqual(p.signals, [SIGTERM])
        r.clock.advance(2.9)
        XCTAssertEqual(p.signals, [SIGTERM], "no SIGKILL before 3 s")
        r.clock.advance(0.1)
        XCTAssertEqual(p.signals, [SIGTERM, SIGKILL])
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.revoke))
        XCTAssertEqual(r.lines("helper.stop").last?.detail, "revoke")
        XCTAssertTrue(r.supervisor.pid(HelperRig.ext) == nil)
        // its exit after the stop restarts nothing
        r.clock.advance(120)
        XCTAssertEqual(r.launcher.launched.count, 1)
    }

    func testAHelperThatEndsOnTermGetsNoKill() throws {
        let r = try HelperRig(self)
        r.launcher.endsOnTerm = true
        r.reconcile([r.spec()]) { _ in .disable }
        let p = try XCTUnwrap(r.launcher.processes.last)
        r.supervisor.stop(HelperRig.ext, .disable)
        r.clock.advance(5)
        XCTAssertEqual(p.signals, [SIGTERM])
        XCTAssertEqual(r.launcher.launched.count, 1, "its exit after a stop is not a restart")
        XCTAssertEqual(r.lines("helper.stop").map(\.detail), ["disable"])
    }

    /// Every stop reason the reconcile is given is the one audited.
    func testStopReasonsAreAudited() throws {
        for reason: ExtensionHelperSupervisor.StopReason in [.disable, .untrust, .uninstall, .revoke] {
            let r = try HelperRig(self)
            r.reconcile([r.spec()]) { _ in .disable }
            r.reconcile([]) { _ in reason }
            XCTAssertEqual(r.lines("helper.stop").last?.detail, reason.text)
            XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(reason))
        }
    }

    func testAStopWhileBackingOffCancelsTheRetry() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        r.launcher.processes.last?.exit(1)
        r.reconcile([]) { _ in .disable }
        r.clock.advance(120)
        XCTAssertEqual(r.launcher.launched.count, 1)
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.disable))
    }

    func testAChangedSpecRestartsTheHelper() throws {
        let r = try HelperRig(self)
        try HelperRig.makeHelper(in: r.app, rel: "Contents/MacOS/Other")
        r.reconcile([r.spec()]) { _ in .disable }
        let first = try XCTUnwrap(r.launcher.processes.last)
        r.reconcile([r.spec("Contents/MacOS/Other")]) { _ in .disable }
        XCTAssertEqual(first.signals, [SIGTERM])
        XCTAssertEqual(r.lines("helper.stop").last?.detail, "restart")
        XCTAssertEqual(r.launcher.launched.last?.lastPathComponent, "Other")
    }

    /// Quit: SIGTERM to every helper, SIGKILL only to the one still there after the wait.
    func testQuitTermsEveryHelperAndKillsOnlyStragglers() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec(id: "com.example.a"), r.spec(id: "com.example.b")]) { _ in .disable }
        let ps = r.launcher.processes
        XCTAssertEqual(ps.count, 2)
        ps.first?.waitAnswer = true
        ps.last?.waitAnswer = false
        r.supervisor.stopAll()
        XCTAssertEqual(ps.first?.signals, [SIGTERM])
        XCTAssertEqual(ps.last?.signals, [SIGTERM, SIGKILL])
        XCTAssertEqual(r.lines("helper.stop").map(\.detail), ["quit", "quit"])
        XCTAssertEqual(r.supervisor.state("com.example.a"), .stopped(.quit))
    }

    func testAStopOfAnIdItNeverStartedSignalsNothing() throws {
        let r = try HelperRig(self)
        r.supervisor.stop("com.example.other", .revoke)
        r.supervisor.stopAll()
        XCTAssertTrue(r.launcher.processes.isEmpty)
        XCTAssertTrue(r.lines("helper.stop").isEmpty)
    }

    func testARefusedPathNeverLaunchesAndIsTriedAgainOnlyWhenChanged() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec("../Evil")]) { _ in .disable }
        XCTAssertTrue(r.launcher.launched.isEmpty)
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.refused(ExtensionHelperPath.Refusal.parent.text)))
        XCTAssertEqual(r.lines("helper.start").last?.outcome, "refused")
        r.reconcile([r.spec("../Evil")]) { _ in .disable }
        XCTAssertTrue(r.launcher.launched.isEmpty)
        XCTAssertTrue(r.clock.pending.isEmpty, "a refusal is not retried by the backoff")
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.launcher.launched.count, 1)
    }

    /// #2666 round 2 (QA q1716 n2): a `#!` script with the exec bit is refused before any launch (its running code would
    /// be the interpreter, which never meets the pin), with its own text; no signature or running-code read either.
    func testAScriptHelperIsRefusedBeforeAnyLaunch() throws {
        let r = try HelperRig(self)
        let file = r.app.appendingPathComponent(HelperRig.rel)
        try "#!/bin/sh\necho '{}'\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        r.reconcile([r.spec()]) { _ in .disable }
        let text = "the helper is not a signed executable; a script cannot be checked"
        XCTAssertEqual(ExtensionHelperPath.Refusal.script.text, text)
        XCTAssertTrue(r.launcher.launched.isEmpty, "never launched")
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.refused(text)))
        XCTAssertEqual(r.lines("helper.start").map(\.outcome), ["refused"])
        XCTAssertEqual(r.lines("helper.start").last?.detail, text)
        XCTAssertTrue(r.signatureCalls.onMain.isEmpty, "refused before the bundle's signature is read")
        XCTAssertTrue(r.child.pids.isEmpty)
        XCTAssertTrue(r.clock.pending.isEmpty, "not retried")
    }

    func testAnAppWhoseSignatureNoLongerMatchesIsRefused() throws {
        let other = ModeBAppSignature(identifier: HelperRig.appID, teamID: "ZZZZZ99999", cdhashes: [], teamVerified: true)
        for sig in [nil, other] {
            let r = try HelperRig(self, signature: sig)
            r.reconcile([r.spec()]) { _ in .disable }
            XCTAssertTrue(r.launcher.launched.isEmpty)
            XCTAssertEqual(r.lines("helper.start").last?.outcome, "refused")
        }
    }

    func testAnExitReportedBeforeLaunchReturnedBacksOff() throws {
        let r = try HelperRig(self)
        r.launcher.exitDuringLaunch = true
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.clock.pending.first, 1)
        XCTAssertEqual(r.lines("helper.start").count, 1)
        XCTAssertEqual(r.lines("helper.stop").last?.detail, "exit 7")
        r.clock.advance(1)
        XCTAssertEqual(r.launcher.launched.count, 2)
    }

    func testALaunchThatThrowsBacksOff() throws {
        let r = try HelperRig(self)
        r.launcher.throwNext = true
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.lines("helper.start").last?.outcome, "failed")
        XCTAssertTrue(r.lines("helper.stop").isEmpty)
        XCTAssertEqual(r.clock.pending.first, 1)
        r.clock.advance(1)
        XCTAssertEqual(r.launcher.launched.count, 1)
        XCTAssertEqual(r.supervisor.pid(HelperRig.ext), 4_242)
    }

    // MARK: the crash loop (review round 1)

    /// `n` quick exits in a row, each restart run at its delay (the last exit's retry, if any, is left pending).
    private func quickExits(_ r: HelperRig, _ n: Int) {
        for i in 0..<n {
            r.launcher.processes.last?.exit(3)
            if i < n - 1 { r.clock.advance(r.clock.pending.first ?? 0) }
        }
    }

    /// The 8th exit in a row schedules nothing, stops with crashLoop and writes one gave_up line (no plain exit line).
    func testEightQuickExitsGiveUpWithOneAuditLine() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        quickExits(r, 7)
        XCTAssertEqual(r.clock.pending.count, 1, "the 7th exit still retries")
        r.clock.advance(r.clock.pending.first ?? 0)
        XCTAssertEqual(r.launcher.processes.count, 8)
        r.launcher.processes.last?.exit(3)
        XCTAssertTrue(r.clock.pending.isEmpty, "\(r.clock.pending)")
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.crashLoop))
        XCTAssertTrue(r.supervisor.pid(HelperRig.ext) == nil)
        let stops = r.lines("helper.stop")
        XCTAssertEqual(stops.count, 8, "7 exit lines and one gave_up")
        XCTAssertEqual(stops.filter { $0.outcome == "gave_up" }.count, 1)
        XCTAssertEqual(stops.last?.outcome, "gave_up")
        XCTAssertEqual(stops.last?.detail, ExtensionHelperSupervisor.StopReason.crashLoop.text)
        XCTAssertTrue(ExtensionHelperSupervisor.StopReason.crashLoop.text.hasPrefix("kept exiting: 8 times in a row"))
        r.clock.advance(3_600)
        XCTAssertEqual(r.launcher.processes.count, 8, "no start after giving up")
        XCTAssertEqual(r.lines("helper.start").count, 8)
    }

    func testAGivenUpSpecIsNotRestartedByReconcileUntilItLeavesAndComesBack() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        quickExits(r, 8)
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.crashLoop))
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.launcher.processes.count, 8, "the same spec: not restarted")
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.crashLoop))
        r.reconcile([]) { _ in .disable }
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.launcher.processes.count, 9, "off and on: started again")
        XCTAssertEqual(r.supervisor.pid(HelperRig.ext), r.launcher.processes.last?.pid)
        // and its count starts over: 7 more quick exits still retry
        quickExits(r, 7)
        XCTAssertEqual(r.clock.pending.count, 1)
    }

    func testAGivenUpSpecIsRetriedWhenItChanges() throws {
        let r = try HelperRig(self)
        try HelperRig.makeHelper(in: r.app, rel: "Contents/Helpers/Other")
        r.reconcile([r.spec()]) { _ in .disable }
        quickExits(r, 8)
        r.reconcile([r.spec("Contents/Helpers/Other")]) { _ in .disable }
        XCTAssertEqual(r.launcher.processes.count, 9)
        XCTAssertEqual(r.launcher.launched.last?.lastPathComponent, "Other")
    }

    /// An uptime of 60 s between exits resets the count: 7 quick, one 60 s run, 7 more quick: still retrying.
    func testSixtySecondsUpResetsTheGiveUpCount() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        quickExits(r, 7)
        r.clock.advance(r.clock.pending.first ?? 0)
        r.clock.advance(60)
        quickExits(r, 7)
        XCTAssertEqual(r.clock.pending.count, 1, "still retrying")
        r.clock.advance(r.clock.pending.first ?? 0)
        guard case .running? = r.supervisor.state(HelperRig.ext) else {
            return XCTFail("not running: \(String(describing: r.supervisor.state(HelperRig.ext)))")
        }
        XCTAssertTrue(r.lines("helper.stop").allSatisfy { $0.outcome == "ok" })
    }

    func testEightLaunchThrowsGiveUpToo() throws {
        let r = try HelperRig(self)
        r.launcher.throwNext = true
        r.reconcile([r.spec()]) { _ in .disable }
        for _ in 0..<7 {
            XCTAssertEqual(r.clock.pending.count, 1)
            r.launcher.throwNext = true
            r.clock.advance(r.clock.pending.first ?? 0)
        }
        XCTAssertTrue(r.clock.pending.isEmpty, "\(r.clock.pending)")
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.crashLoop))
        XCTAssertEqual(r.lines("helper.start").filter { $0.outcome == "failed" }.count, 8)
        XCTAssertEqual(r.lines("helper.stop").map(\.outcome), ["gave_up"])
        XCTAssertTrue(r.launcher.launched.isEmpty)
    }

    // MARK: QA q1711 n1: the attempt runs on the scheduler's queue, never on the caller's thread

    /// A start called on the main thread returns before the signature seam (the bundle hash) or the launch runs: they
    /// wait on the scheduler (here the fake, not yet drained).
    func testAStartFromMainReturnsBeforeTheSignatureSeamRuns() throws {
        XCTAssertTrue(Thread.isMainThread)
        let r = try HelperRig(self)
        r.supervisor.start(r.spec())
        XCTAssertTrue(r.signatureCalls.onMain.isEmpty, "the signature seam ran inside start")
        XCTAssertTrue(r.launcher.launched.isEmpty)
        XCTAssertEqual(r.clock.pending, [0], "the attempt is queued")
        r.clock.advance(0)
        XCTAssertEqual(r.signatureCalls.onMain.count, 1)
        XCTAssertEqual(r.launcher.launched.count, 1)
        // reconcile too: it only queues
        let r2 = try HelperRig(self)
        r2.supervisor.reconcile([r2.spec()]) { _ in .disable }
        XCTAssertTrue(r2.signatureCalls.onMain.isEmpty)
        XCTAssertTrue(r2.launcher.launched.isEmpty)
        XCTAssertTrue(r2.supervisor.pid(HelperRig.ext) == nil)
    }

    /// A stop (or a changed spec) that lands between the queueing and the attempt: the stale attempt does nothing.
    func testAStopBeforeTheQueuedAttemptRunsLaunchesNothing() throws {
        let r = try HelperRig(self)
        r.supervisor.reconcile([r.spec()]) { _ in .disable }
        r.supervisor.reconcile([]) { _ in .disable }
        r.clock.advance(0)
        XCTAssertTrue(r.signatureCalls.onMain.isEmpty)
        XCTAssertTrue(r.launcher.launched.isEmpty)
        XCTAssertTrue(r.lines("helper.start").isEmpty)
        XCTAssertTrue(r.lines("helper.stop").isEmpty, "nothing ran, so nothing stopped")
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.disable))
        // a changed spec before the first attempt ran: only the new one launches
        try HelperRig.makeHelper(in: r.app, rel: "Contents/Helpers/Other")
        r.supervisor.reconcile([r.spec()]) { _ in .disable }
        r.supervisor.reconcile([r.spec("Contents/Helpers/Other")]) { _ in .disable }
        r.clock.advance(0)
        XCTAssertEqual(r.launcher.launched.map(\.lastPathComponent), ["Other"])
        XCTAssertEqual(r.signatureCalls.onMain.count, 1)
    }

    // MARK: QA q1711 r1: a minimal environment

    /// The launcher gets only HOME, USER, LOGNAME, PATH, TMPDIR, LANG, LANGUAGE and SHELL, those the source has.
    func testTheHelperGetsOnlyTheMinimalEnvironment() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        let env = try XCTUnwrap(r.launcher.environments.last)
        XCTAssertEqual(env, ["HOME": "/Users/example", "USER": "example", "LOGNAME": "example", "PATH": "/usr/bin:/bin",
                             "TMPDIR": "/private/tmp/example/", "LANG": "en_US.UTF-8", "SHELL": "/bin/zsh",
                             "SSH_AUTH_SOCK": "/tmp/agent.sock"])
        XCTAssertTrue(env["SECRET_TOKEN"] == nil && env["DYLD_INSERT_LIBRARIES"] == nil && env["GH_TOKEN"] == nil)
        XCTAssertEqual(ExtensionHelperSupervisor.helperEnvironment(from: [:]), [:])
        XCTAssertEqual(ExtensionHelperSupervisor.helperEnvironment(from: ["LANGUAGE": "en", "X": "y"]), ["LANGUAGE": "en"])
        XCTAssertEqual(ExtensionHelperSupervisor.helperEnvironment(from: ["SSH_AUTH_SOCK": "/tmp/agent", "GH_TOKEN": "t"]),
                       ["SSH_AUTH_SOCK": "/tmp/agent"])
        XCTAssertEqual(ExtensionHelperSupervisor.environmentKeys,
                       ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "LANGUAGE", "SHELL", "SSH_AUTH_SOCK",
                        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME"])
    }

    // MARK: QA q1711 r3: a Lua half's helper counts only for its named app

    /// The app's helper wins; a Lua half's counts only when its [extension.native] names this app.
    func testALuaHalfsHelperCountsOnlyWhenItNamesTheApp() {
        typealias P = ExtensionHelperPath
        let id = HelperRig.appID
        XCTAssertTrue(P.declared(appHelper: nil, half: nil, appBundleID: id) == nil)
        XCTAssertTrue(P.declared(appHelper: nil, half: NativeHalf(app: id), appBundleID: id) == nil, "no helper named")
        let own = P.declared(appHelper: "Contents/A", half: NativeHalf(helper: "Contents/B"), appBundleID: id)
        XCTAssertEqual(own?.helper, "Contents/A")
        XCTAssertTrue(own?.refusal == nil, "the app's own helper needs no app named")
        let named = P.declared(appHelper: nil, half: NativeHalf(app: id, helper: "Contents/B"), appBundleID: id)
        XCTAssertEqual(named?.helper, "Contents/B")
        XCTAssertTrue(named?.refusal == nil)
        let none = P.declared(appHelper: nil, half: NativeHalf(helper: "Contents/B"), appBundleID: id)
        XCTAssertEqual(none?.helper, "Contents/B")
        XCTAssertEqual(none?.refusal, .halfNamesNoApp)
        let other = P.declared(appHelper: nil, half: NativeHalf(app: "io.example.Other", helper: "Contents/B"), appBundleID: id)
        XCTAssertEqual(other?.refusal, .halfNamesOtherApp("io.example.Other"))
        XCTAssertTrue(P.Refusal.halfNamesNoApp.text.contains("does not name the app"))
        XCTAssertTrue(P.Refusal.halfNamesOtherApp("io.example.Other").text.contains("names another app (io.example.Other)"))
        XCTAssertEqual(P.declaredPath(appHelper: nil, half: NativeHalf(helper: "Contents/B")), "Contents/B")
        XCTAssertEqual(P.declaredPath(appHelper: "Contents/A", half: NativeHalf(helper: "Contents/B")), "Contents/A")
    }

    /// A spec carrying a refusal never reaches the path check, the signature seam or the launcher: one refused line.
    func testASpecWithARefusalIsRefusedBeforeAnyCheck() throws {
        for refusal: ExtensionHelperPath.Refusal in [.halfNamesNoApp, .halfNamesOtherApp("io.example.Other")] {
            let r = try HelperRig(self)
            let spec = ExtensionHelperSupervisor.Spec(id: HelperRig.ext, helper: HelperRig.rel, appPath: r.app.path,
                                                      pinned: HelperRig.pinned, refusal: refusal)
            r.reconcile([spec]) { _ in .disable }
            XCTAssertTrue(r.launcher.launched.isEmpty)
            XCTAssertTrue(r.signatureCalls.onMain.isEmpty)
            XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.refused(refusal.text)))
            XCTAssertEqual(r.lines("helper.start").map(\.outcome), ["refused"])
            XCTAssertEqual(r.lines("helper.start").last?.detail, refusal.text)
            // the same spec again: not retried; the half naming the app (no refusal): started
            r.reconcile([spec]) { _ in .disable }
            XCTAssertTrue(r.launcher.launched.isEmpty)
            r.reconcile([r.spec()]) { _ in .disable }
            XCTAssertEqual(r.launcher.launched.count, 1)
        }
    }

    // MARK: #2666 (QA q1711 r2): the running code against the pin

    /// A running helper whose code is not the pin's (unreadable, another team, a team not verified) gets SIGTERM, then
    /// SIGKILL 3 s later; one refused start line, no ok line, its held lines never go out, and it is not retried.
    func testARunningMismatchKillsTheChildAndRefuses() throws {
        let wrongTeam = ModeBAppSignature(identifier: HelperRig.appID, teamID: "ZZZZZ99999", cdhashes: [], teamVerified: true)
        let unverified = ModeBAppSignature(identifier: HelperRig.appID, teamID: HelperRig.team, cdhashes: [],
                                           teamVerified: false)
        for answer in [nil, wrongTeam, unverified] {
            let r = try HelperRig(self, child: answer)
            let launcher = r.launcher
            r.child.onCheck = { _ in launcher.processes.last?.io.stdout(Data("{\"early\":1}\n".utf8)) }
            r.reconcile([r.spec()]) { _ in .disable }
            XCTAssertEqual(r.launcher.launched.count, 1)
            XCTAssertEqual(r.child.pids, [4_242], "the started pid was checked")
            let p = try XCTUnwrap(r.launcher.processes.last)
            XCTAssertEqual(p.signals, [SIGTERM])
            r.clock.advance(3)
            XCTAssertEqual(p.signals, [SIGTERM, SIGKILL])
            let text = ExtensionHelperPath.Refusal.runningMismatch.text
            XCTAssertEqual(text, "the started helper's signature does not match the app")
            XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.refused(text)))
            XCTAssertEqual(r.lines("helper.start").map(\.outcome), ["refused"])
            XCTAssertEqual(r.lines("helper.start").last?.detail, text)
            XCTAssertTrue(r.relay.got.isEmpty, "a held line never goes out")
            XCTAssertTrue(r.supervisor.pid(HelperRig.ext) == nil)
            // remembered like a refusal: the same spec is not tried again
            r.reconcile([r.spec()]) { _ in .disable }
            r.clock.advance(60)
            XCTAssertEqual(r.launcher.launched.count, 1)
        }
    }

    /// Round 1 (a): a helper that exits before its code can be read is an exit, not a refusal: one unverified start line,
    /// then the plain stop line, backing off; the lines it wrote are dropped, never relayed.
    func testAChildThatExitsBeforeTheCheckBacksOffAndItsLinesAreDropped() throws {
        let r = try HelperRig(self, child: nil)
        let launcher = r.launcher
        r.child.onCheck = { _ in
            launcher.processes.last?.io.stdout(Data("{\"early\":1}\n".utf8))
            launcher.processes.last?.exit(3)
        }
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.launcher.launched.count, 1)
        XCTAssertEqual(r.lines("helper.start").map(\.outcome), ["unverified"])
        XCTAssertEqual(r.lines("helper.start").last?.detail, "it exited before its code could be checked")
        XCTAssertEqual(r.lines("helper.stop").map(\.outcome), ["ok"])
        XCTAssertEqual(r.lines("helper.stop").last?.detail, "exit 3")
        guard case .backingOff(let attempt, _)? = r.supervisor.state(HelperRig.ext) else {
            return XCTFail("not backing off: \(String(describing: r.supervisor.state(HelperRig.ext)))")
        }
        XCTAssertEqual(attempt, 1)
        XCTAssertTrue(r.relay.got.isEmpty, "a line from unchecked code never goes out")
        XCTAssertEqual(r.launcher.processes.last?.signals, [], "nothing to end")
        XCTAssertEqual(r.clock.pending.first, 1)
        r.clock.advance(1)
        XCTAssertEqual(r.launcher.launched.count, 2, "retried")
    }

    /// Round 1 (b): eight such exits in a row give up as a crash loop.
    func testEightExitsBeforeTheCheckGiveUp() throws {
        let r = try HelperRig(self, child: nil)
        let launcher = r.launcher
        r.child.onCheck = { _ in launcher.processes.last?.exit(3) }
        r.reconcile([r.spec()]) { _ in .disable }
        for _ in 0..<7 { r.clock.advance(r.clock.pending.first ?? 0) }
        XCTAssertEqual(r.launcher.launched.count, 8)
        XCTAssertEqual(r.supervisor.state(HelperRig.ext), .stopped(.crashLoop))
        XCTAssertTrue(r.clock.pending.isEmpty, "\(r.clock.pending)")
        XCTAssertEqual(r.lines("helper.start").filter { $0.outcome == "unverified" }.count, 8)
        XCTAssertEqual(r.lines("helper.stop").last?.outcome, "gave_up")
        XCTAssertTrue(r.lines("helper.start").allSatisfy { $0.outcome != "refused" })
    }

    /// Round 1 (c): nothing read while the child still runs stays a refusal, and the child is ended.
    func testANilReadWhileStillRunningIsStillRefused() throws {
        let r = try HelperRig(self, child: nil)
        r.reconcile([r.spec()]) { _ in .disable }
        let p = try XCTUnwrap(r.launcher.processes.last)
        XCTAssertEqual(p.signals, [SIGTERM])
        r.clock.advance(3)
        XCTAssertEqual(p.signals, [SIGTERM, SIGKILL])
        XCTAssertEqual(r.lines("helper.start").map(\.outcome), ["refused"])
        XCTAssertEqual(r.supervisor.state(HelperRig.ext),
                       .stopped(.refused(ExtensionHelperPath.Refusal.runningMismatch.text)))
    }

    /// A running helper that meets the pin runs and relays; the check ran on the started pid.
    func testARunningMatchRelays() throws {
        let r = try HelperRig(self)
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.child.pids, [4_242])
        guard case .running(let pid, _)? = r.supervisor.state(HelperRig.ext) else { return XCTFail("not running") }
        XCTAssertEqual(pid, 4_242)
        XCTAssertEqual(r.lines("helper.start").map(\.outcome), ["ok"])
        r.launcher.processes.last?.io.stdout(Data("{\"a\":1}\n".utf8))
        XCTAssertEqual(r.relay.got.map(\.1), [.object(["a": .int(1)])])
        XCTAssertEqual(r.launcher.processes.last?.signals, [])
    }

    /// Lines the helper writes before the check passes are held (not relayed during the check), then go out first, in
    /// order, ahead of later ones.
    func testLinesBeforeTheCheckAreHeld() throws {
        let r = try HelperRig(self)
        let launcher = r.launcher, relay = r.relay
        let during = HelperGrantLists()
        r.child.onCheck = { _ in
            launcher.processes.last?.io.stdout(Data("{\"n\":1}\n{\"n\":".utf8))
            launcher.processes.last?.io.stdout(Data("2}\n".utf8))
            during.add(["\(relay.got.count)"])
        }
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(during.all, [["0"]], "nothing went out while the check ran")
        r.launcher.processes.last?.io.stdout(Data("{\"n\":3}\n".utf8))
        XCTAssertEqual(r.relay.got.map(\.1), [.object(["n": .int(1)]), .object(["n": .int(2)]), .object(["n": .int(3)])])
        // the restart after an exit is checked again: its early lines are held too
        r.launcher.processes.last?.exit(1)
        r.clock.advance(1)
        XCTAssertEqual(r.child.pids, [4_242, 4_243])
        XCTAssertEqual(during.all, [["0"], ["3"]], "nothing went out while the restart's check ran")
        XCTAssertEqual(r.relay.got.count, 5)
    }

    /// The running-code rules on their own: a team pin wants that team, verified; a cdhash pin wants the helper file's
    /// identifier and non-empty cdhashes; nothing read is a mismatch.
    func testVerifyRunningRules() {
        typealias P = ExtensionHelperPath
        let team = HelperRig.pinned
        let good = HelperRig.goodSignature
        XCTAssertTrue(P.verifyRunning(good, pinned: team, helper: nil) == nil)
        XCTAssertEqual(P.verifyRunning(nil, pinned: team, helper: good), .runningMismatch)
        let hash = String(repeating: "cd", count: 20)
        let adhoc = ModeBIdentity(appBundleID: HelperRig.appID, route: .sideLoad, cdhashes: [String(repeating: "ab", count: 20)])
        let helper = ModeBAppSignature(identifier: "io.example.Board.helper", teamID: nil, cdhashes: [hash])
        XCTAssertTrue(P.verifyRunning(helper, pinned: adhoc, helper: helper) == nil)
        XCTAssertEqual(P.verifyRunning(helper, pinned: adhoc, helper: nil), .runningMismatch)
        let bare = ModeBAppSignature(identifier: "io.example.Board.helper", teamID: nil, cdhashes: [])
        XCTAssertEqual(P.verifyRunning(bare, pinned: adhoc, helper: bare), .runningMismatch, "no cdhash: nothing to compare")
    }

    /// Held lines are capped: at most heldMaxLines lines; the ones past it are dropped.
    func testHeldLinesAreCapped() throws {
        let r = try HelperRig(self)
        let launcher = r.launcher
        let n = ExtensionHelperSupervisor.heldMaxLines + 5
        r.child.onCheck = { _ in
            let text = (0..<n).map { "{\"n\":\($0)}\n" }.joined()
            launcher.processes.last?.io.stdout(Data(text.utf8))
        }
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.relay.got.count, ExtensionHelperSupervisor.heldMaxLines)
        XCTAssertEqual(r.relay.got.last?.1, .object(["n": .int(ExtensionHelperSupervisor.heldMaxLines - 1)]))
    }

    /// A cdhash pin (an ad-hoc side-load): the running code must carry the helper file's own identifier and cdhash.
    func testACDHashPinComparesTheRunningCodeWithTheHelperFile() throws {
        let appHash = String(repeating: "ab", count: 20), helperHash = String(repeating: "cd", count: 20)
        let pinned = ModeBIdentity(appBundleID: HelperRig.appID, route: .sideLoad, cdhashes: [appHash])
        let appSig = ModeBAppSignature(identifier: HelperRig.appID, teamID: nil, cdhashes: [appHash])
        let helperSig = ModeBAppSignature(identifier: "io.example.Board.helper", teamID: nil, cdhashes: [helperHash])
        let bySig: @Sendable (URL) -> ModeBAppSignature? = { $0.lastPathComponent == "BoardHelper" ? helperSig : appSig }
        let other = ModeBAppSignature(identifier: "io.example.Board.helper", teamID: nil,
                                      cdhashes: [String(repeating: "ef", count: 20)])
        let otherID = ModeBAppSignature(identifier: "io.example.Other", teamID: nil, cdhashes: [helperHash])
        for (child, runs) in [(helperSig, true), (other, false), (appSig, false), (otherID, false)] {
            let r = try HelperRig(self, child: child, signatureByURL: bySig)
            r.reconcile([r.spec(pinned: pinned)]) { _ in .disable }
            XCTAssertEqual(r.lines("helper.start").map(\.outcome), [runs ? "ok" : "refused"], "\(child)")
            XCTAssertEqual(r.launcher.processes.last?.signals, runs ? [] : [SIGTERM])
        }
    }

    // MARK: #2666 (QA q1711 r4): orphans after a crash

    private static let orphanPath = "/Users/example/Board.app/Contents/Helpers/BoardHelper"

    /// A recorded pid still alive with the same start time and path is a helper a crash left: SIGTERM at the first
    /// reconcile, before any start, SIGKILL 3 s later while it is still that process; one stop line; the file cleared.
    func testAnOrphanWithTheSameStartTimeAndPathIsReaped() throws {
        let r = try HelperRig(self, pidFile: true)
        let file = try XCTUnwrap(r.pidFile)
        file.write([.init(id: HelperRig.ext, pid: 900, start: 111, path: Self.orphanPath)])
        r.processes.set(900, start: 111, path: Self.orphanPath)
        r.processes.set(4_242, start: 222, path: Self.orphanPath)
        r.child.onCheck = { [processes = r.processes] _ in
            XCTAssertEqual(processes.signals, ["900:\(SIGTERM)"], "reaped before the new helper started")
        }
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.processes.signals, ["900:\(SIGTERM)"])
        XCTAssertEqual(r.child.pids, [4_242])
        let stop = r.lines("helper.stop")
        XCTAssertEqual(stop.count, 1)
        XCTAssertEqual(stop.last?.detail, "\(ExtensionHelperSupervisor.orphanReason) (pid 900)")
        // the file now holds only the new helper, not the orphan
        XCTAssertEqual(file.read(), [.init(id: HelperRig.ext, pid: 4_242, start: 222, path: Self.orphanPath)])
        r.clock.advance(2.9)
        XCTAssertEqual(r.processes.signals, ["900:\(SIGTERM)"])
        r.clock.advance(0.1)
        XCTAssertEqual(r.processes.signals, ["900:\(SIGTERM)", "900:\(SIGKILL)"])
        // once per run: an entry recorded later is not reaped by the next reconcile
        file.write([.init(id: "com.example.other", pid: 901, start: 5, path: Self.orphanPath)])
        r.processes.set(901, start: 5, path: Self.orphanPath)
        r.reconcile([]) { _ in .disable }
        XCTAssertEqual(r.processes.signals.filter { $0.hasPrefix("901:") }, [])
    }

    /// The reap runs at the first reconcile even with no helper wanted, and clears the file.
    func testAnOrphanIsReapedWithNoHelperWanted() throws {
        let r = try HelperRig(self, pidFile: true)
        let file = try XCTUnwrap(r.pidFile)
        file.write([.init(id: HelperRig.ext, pid: 900, start: 111, path: Self.orphanPath)])
        r.processes.set(900, start: 111, path: Self.orphanPath)
        r.reconcile([]) { _ in .disable }
        XCTAssertEqual(r.processes.signals, ["900:\(SIGTERM)"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }

    /// A pid with another start time or another path was reused: never signalled. Neither is a gone pid, nor pid 0 or
    /// 1. One that changes between SIGTERM and the SIGKILL deadline gets no SIGKILL. The file is cleared either way.
    func testAReusedPidIsLeftAlone() throws {
        let r = try HelperRig(self, pidFile: true)
        let file = try XCTUnwrap(r.pidFile)
        file.write([.init(id: "a", pid: 901, start: 111, path: Self.orphanPath),
                    .init(id: "b", pid: 902, start: 111, path: Self.orphanPath),
                    .init(id: "c", pid: 903, start: 111, path: Self.orphanPath),
                    .init(id: "d", pid: 1, start: 111, path: Self.orphanPath),
                    .init(id: "e", pid: 0, start: 111, path: Self.orphanPath),
                    .init(id: "f", pid: 904, start: 111, path: Self.orphanPath)])
        r.processes.set(901, start: 112, path: Self.orphanPath)                   // another start time
        r.processes.set(902, start: 111, path: "/Users/example/Other.app/x")      // another path
        r.processes.set(1, start: 111, path: Self.orphanPath)
        r.processes.set(0, start: 111, path: Self.orphanPath)
        r.processes.set(904, start: 111, path: Self.orphanPath)                   // the one orphan
        r.reconcile([]) { _ in .disable }
        XCTAssertEqual(r.processes.signals, ["904:\(SIGTERM)"])
        XCTAssertEqual(r.lines("helper.stop").count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        r.processes.set(904, start: 999, path: Self.orphanPath)                   // it ended and the pid was reused
        r.clock.advance(3)
        XCTAssertEqual(r.processes.signals, ["904:\(SIGTERM)"], "no SIGKILL to a reused pid")
    }

    /// #2666 round 2 (QA q1716 r3a): a recorded process with the same start time and path whose parent is not launchd
    /// (pid 1) belongs to another live Prosper (another bundle id or a bare dev binary share this per-user file): it is
    /// never signalled and its entry stays in the file, across this run's own writes and its quit. An orphan beside it
    /// (parent 1) is reaped.
    func testAHelperWhoseParentIsAliveIsLeftAloneAndKept() throws {
        let r = try HelperRig(self, pidFile: true)
        let file = try XCTUnwrap(r.pidFile)
        let owned = ExtensionHelperPidFile.Entry(id: "com.example.other", pid: 900, start: 111, path: Self.orphanPath)
        file.write([owned, .init(id: HelperRig.ext, pid: 901, start: 111, path: Self.orphanPath)])
        r.processes.set(900, start: 111, path: Self.orphanPath, ppid: 4_321)
        r.processes.set(901, start: 111, path: Self.orphanPath, ppid: 1)
        r.processes.set(4_242, start: 222, path: Self.orphanPath)
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(r.processes.signals, ["901:\(SIGTERM)"], "only the orphan")
        XCTAssertEqual(r.lines("helper.stop").map(\.detail), ["\(ExtensionHelperSupervisor.orphanReason) (pid 901)"])
        // this run's own write (its started helper) keeps the owned entry
        XCTAssertEqual(file.read(), [.init(id: HelperRig.ext, pid: 4_242, start: 222, path: Self.orphanPath), owned])
        r.clock.advance(3)
        XCTAssertEqual(r.processes.signals, ["901:\(SIGTERM)", "901:\(SIGKILL)"], "no SIGKILL to the owned one")
        r.reconcile([]) { _ in .disable }
        XCTAssertEqual(file.read(), [owned], "a stop keeps it")
        r.supervisor.stopAll(.quit)
        XCTAssertEqual(file.read(), [owned], "quit keeps it")
        XCTAssertEqual(ExtensionHelperSupervisor.recorded(owned, r.processes), .owned)
        r.processes.set(900, start: 111, path: Self.orphanPath, ppid: 1)
        XCTAssertEqual(ExtensionHelperSupervisor.recorded(owned, r.processes), .orphan, "its Prosper ended")
        r.processes.remove(900)
        XCTAssertEqual(ExtensionHelperSupervisor.recorded(owned, r.processes), .gone)
    }

    /// #2666 round 2 (QA q1716 r3b): the reap at app start needs no supervisor: queued (never on the caller's thread),
    /// it ends the orphan, keeps the owned entry, and a supervisor built later over the same file signals nothing again.
    func testTheLaunchReapRunsWithoutASupervisor() throws {
        let file = ExtensionHelperPidFile(url: tempDir("helper-pids").appendingPathComponent("helpers.json"))
        let owned = ExtensionHelperPidFile.Entry(id: "com.example.other", pid: 900, start: 111, path: Self.orphanPath)
        file.write([owned, .init(id: HelperRig.ext, pid: 901, start: 111, path: Self.orphanPath)])
        let table = FakeHelperProcessTable()
        table.set(900, start: 111, path: Self.orphanPath, ppid: 4_321)
        table.set(901, start: 111, path: Self.orphanPath)
        let clock = FakeHelperScheduler()
        let log = ExtensionAuditLog(directory: tempDir("helper-audit"))
        ExtensionHelperSupervisor.reapAtLaunch(pidFile: file, processes: table, audit: log, scheduler: clock)
        XCTAssertEqual(table.signals, [], "queued, not run on the caller's thread")
        clock.advance(0)
        XCTAssertEqual(table.signals, ["901:\(SIGTERM)"])
        XCTAssertEqual(file.read(), [owned])
        XCTAssertEqual(log.read(limit: 100).filter { $0.op == "helper.stop" }.count, 1)
        clock.advance(3)
        XCTAssertEqual(table.signals, ["901:\(SIGTERM)", "901:\(SIGKILL)"])
        // the supervisor's own first reap, later on the same queue: nothing signalled twice, the owned entry kept
        let sup = ExtensionHelperSupervisor(launcher: FakeHelperLauncher(), scheduler: clock, audit: log, relay: nil,
                                            signature: { _ in HelperRig.goodSignature },
                                            childSignature: { _ in HelperRig.goodSignature },
                                            processes: table, pidFile: file, logStderr: { _, _ in },
                                            environment: { [:] })
        sup.reconcile([]) { _ in .disable }
        clock.advance(3)
        XCTAssertEqual(table.signals, ["901:\(SIGTERM)", "901:\(SIGKILL)"])
        XCTAssertEqual(log.read(limit: 100).filter { $0.op == "helper.stop" }.count, 1)
        XCTAssertEqual(file.read(), [owned])
    }

    /// The pid file holds each running helper (pid, start time, path): written on start, rewritten on a restart,
    /// cleared on stop and at quit.
    func testThePidFileIsWrittenOnStartAndClearedOnStop() throws {
        let r = try HelperRig(self, pidFile: true)
        let file = try XCTUnwrap(r.pidFile)
        r.processes.set(4_242, start: 222, path: Self.orphanPath)
        r.processes.set(4_243, start: 333, path: Self.orphanPath)
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(file.read(), [.init(id: HelperRig.ext, pid: 4_242, start: 222, path: Self.orphanPath)])
        // an exit clears it; the restart writes the new pid
        r.launcher.processes.last?.exit(1)
        r.clock.advance(0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        r.clock.advance(1)
        XCTAssertEqual(file.read().map(\.pid), [4_243])
        // a stop clears it
        r.reconcile([]) { _ in .disable }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        // quit clears it at once (no queue turn)
        r.processes.set(4_244, start: 444, path: Self.orphanPath)
        r.reconcile([r.spec()]) { _ in .disable }
        XCTAssertEqual(file.read().map(\.pid), [4_244])
        r.supervisor.stopAll(.quit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }

    /// The pid file: missing or not JSON reads as none; over maxBytes is not read.
    func testThePidFileReadsNothingFromABadFile() throws {
        let file = ExtensionHelperPidFile(url: tempDir("helper-pids").appendingPathComponent("helpers.json"))
        XCTAssertEqual(file.read(), [])
        try Data("not json".utf8).write(to: file.url)
        XCTAssertEqual(file.read(), [])
        let one = ExtensionHelperPidFile.Entry(id: "a", pid: 900, start: 1, path: "/Users/example/x")
        file.write([one])
        XCTAssertEqual(file.read(), [one])
        // valid JSON padded past maxBytes: not read
        var padded = try JSONEncoder().encode([one])
        padded.append(Data(repeating: 0x20, count: ExtensionHelperPidFile.maxBytes))
        try padded.write(to: file.url)
        XCTAssertEqual(file.read(), [])
        // more than maxEntries: only the first maxEntries
        file.write((0..<(ExtensionHelperPidFile.maxEntries + 4)).map {
            .init(id: "a", pid: Int32(1_000 + $0), start: 1, path: "/Users/example/x")
        })
        XCTAssertEqual(file.read().count, ExtensionHelperPidFile.maxEntries)
        XCTAssertEqual(file.read().last?.pid, Int32(1_000 + ExtensionHelperPidFile.maxEntries - 1))
    }
}

// MARK: - the path

final class ExtensionHelperPathTests: XCTestCase {
    func testTextChecks() {
        typealias P = ExtensionHelperPath
        XCTAssertTrue(P.check("Contents/Helpers/BoardHelper") == nil)
        XCTAssertEqual(P.check(""), .empty)
        XCTAssertEqual(P.check("/usr/bin/true"), .absolute)
        XCTAssertEqual(P.check("~/bin/x"), .absolute)
        XCTAssertEqual(P.check("Contents/../../x"), .parent)
        XCTAssertEqual(P.check(".."), .parent)
        XCTAssertEqual(P.check("Contents//x"), .badPart)
        XCTAssertEqual(P.check("./Contents/x"), .badPart)
        XCTAssertEqual(P.check("Contents/x/"), .badPart)
        XCTAssertEqual(P.check(String(repeating: "a", count: ModeBNativeManifest.helperMax + 1)), .tooLong)
        XCTAssertTrue(P.check(String(repeating: "a", count: ModeBNativeManifest.helperMax)) == nil)
    }

    func testInside() {
        XCTAssertTrue(ExtensionHelperPath.isInside("/Apps/Board.app/Contents/x", root: "/Apps/Board.app"))
        XCTAssertFalse(ExtensionHelperPath.isInside("/Apps/Board.app", root: "/Apps/Board.app"))
        XCTAssertFalse(ExtensionHelperPath.isInside("/Apps/Board.app/", root: "/Apps/Board.app"))
        XCTAssertFalse(ExtensionHelperPath.isInside("/Apps/Board.appx/y", root: "/Apps/Board.app"))
        XCTAssertFalse(ExtensionHelperPath.isInside("/etc/passwd", root: "/Apps/Board.app"))
        XCTAssertFalse(ExtensionHelperPath.isInside("/x", root: ""))
    }

    func testResolvesAnExecutableInsideTheBundle() throws {
        let app = tempDir().appendingPathComponent("Board.app", isDirectory: true)
        try HelperRig.makeHelper(in: app, rel: HelperRig.rel)
        guard case .success(let url) = ExtensionHelperPath.resolve(HelperRig.rel, appPath: app.path) else {
            return XCTFail("refused")
        }
        XCTAssertEqual(url.lastPathComponent, "BoardHelper")
    }

    /// #2666 round 2 (QA q1716 n2): only a file that starts with a Mach-O or fat magic (either byte order) resolves; a
    /// `#!` script, an empty or a short file, and other bytes are refused as .script.
    func testOnlyAMachOOrFatMagicResolves() throws {
        let app = tempDir().appendingPathComponent("Board.app", isDirectory: true)
        try HelperRig.makeHelper(in: app, rel: HelperRig.rel)
        let file = app.appendingPathComponent(HelperRig.rel)
        func resolve(_ bytes: Data) throws -> ExtensionHelperPath.Refusal? {
            try bytes.write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            if case .failure(let r) = ExtensionHelperPath.resolve(HelperRig.rel, appPath: app.path) { return r }
            return nil
        }
        let magics = [MH_MAGIC_64, MH_CIGAM_64, MH_MAGIC, MH_CIGAM, FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64]
        XCTAssertEqual(ExtensionHelperPath.machOMagics, Set(magics.map { UInt32($0) }))
        for m in magics {
            XCTAssertTrue(try resolve(HelperRig.magic(UInt32(m)) + Data(repeating: 0, count: 8)) == nil, "magic \(m)")
        }
        XCTAssertTrue(try resolve(HelperRig.magic(UInt32(MH_MAGIC_64))) == nil, "exactly the 4 bytes")
        XCTAssertEqual(try resolve(Data("#!/bin/sh\nexit 0\n".utf8)), .script)
        XCTAssertEqual(try resolve(Data()), .script, "empty")
        XCTAssertEqual(try resolve(HelperRig.magic(UInt32(MH_MAGIC_64)).prefix(3)), .script, "short")
        XCTAssertEqual(try resolve(Data([0x7F, 0x45, 0x4C, 0x46, 0, 0, 0, 0])), .script, "an ELF file")
        XCTAssertEqual(try resolve(Data(repeating: 0, count: 8)), .script)
    }

    func testRefusesASymlinkAnywhereOnThePath() throws {
        let root = tempDir()
        let app = root.appendingPathComponent("Board.app", isDirectory: true)
        try HelperRig.makeHelper(in: app, rel: HelperRig.rel)
        let fm = FileManager.default
        // the last part a symlink (to a file inside the bundle)
        try fm.createSymbolicLink(atPath: app.appendingPathComponent("Contents/Helpers/Link").path,
                                  withDestinationPath: app.appendingPathComponent(HelperRig.rel).path)
        if case .failure(let r) = ExtensionHelperPath.resolve("Contents/Helpers/Link", appPath: app.path) {
            XCTAssertEqual(r, .symlink("Link"))
        } else { XCTFail("a symlinked helper was followed") }
        // a middle part a symlink
        try fm.createSymbolicLink(atPath: app.appendingPathComponent("Contents/Hop").path,
                                  withDestinationPath: app.appendingPathComponent("Contents/Helpers").path)
        if case .failure(let r) = ExtensionHelperPath.resolve("Contents/Hop/BoardHelper", appPath: app.path) {
            XCTAssertEqual(r, .symlink("Hop"))
        } else { XCTFail("a symlinked folder was followed") }
        // the bundle itself a symlink
        let alias = root.appendingPathComponent("Alias.app")
        try fm.createSymbolicLink(atPath: alias.path, withDestinationPath: app.path)
        if case .failure(let r) = ExtensionHelperPath.resolve(HelperRig.rel, appPath: alias.path) {
            XCTAssertEqual(r, .symlink("Alias.app"))
        } else { XCTFail("a symlinked bundle was followed") }
    }

    func testRefusesAFolderAMissingFileANonExecutableAndNoApp() throws {
        let app = tempDir().appendingPathComponent("Board.app", isDirectory: true)
        try HelperRig.makeHelper(in: app, rel: HelperRig.rel)
        try HelperRig.makeHelper(in: app, rel: "Contents/Resources/data.json", mode: 0o644)
        func refusal(_ rel: String, _ appPath: String?) -> ExtensionHelperPath.Refusal? {
            if case .failure(let r) = ExtensionHelperPath.resolve(rel, appPath: appPath) { return r }
            return nil
        }
        XCTAssertEqual(refusal("Contents/Helpers", app.path), .notAFile)
        XCTAssertEqual(refusal("Contents/Helpers/Missing", app.path), .notAFile)
        XCTAssertEqual(refusal("Contents/Resources/data.json/x", app.path), .notAFile)
        XCTAssertEqual(refusal("Contents/Resources/data.json", app.path), .notExecutable)
        XCTAssertEqual(refusal(HelperRig.rel, nil), .noApp)
        XCTAssertEqual(refusal(HelperRig.rel, "relative/Board.app"), .noApp)
        XCTAssertEqual(refusal(HelperRig.rel, app.appendingPathComponent("Gone.app").path), .noApp)
        XCTAssertEqual(refusal("/bin/sh", app.path), .absolute)
        XCTAssertEqual(refusal("Contents/../../x", app.path), .parent)
    }

    /// The signature through ModeBAddFlow's seam (a fake here): the same identifier and pin, a verified team.
    func testSignatureMustMatchThePinnedIdentity() {
        let pinned = HelperRig.pinned
        func verify(_ s: ModeBAppSignature?) -> ExtensionHelperPath.Refusal? {
            ExtensionHelperPath.verify(appPath: "/Users/example/Applications/Board.app", pinned: pinned) { _ in s }
        }
        XCTAssertTrue(verify(HelperRig.goodSignature) == nil)
        XCTAssertEqual(verify(nil), .unsigned)
        XCTAssertEqual(verify(ModeBAppSignature(identifier: "io.example.Other", teamID: HelperRig.team, cdhashes: [],
                                                teamVerified: true)), .signatureMismatch)
        XCTAssertEqual(verify(ModeBAppSignature(identifier: HelperRig.appID, teamID: "ZZZZZ99999", cdhashes: [],
                                                teamVerified: true)), .signatureMismatch)
        XCTAssertEqual(verify(ModeBAppSignature(identifier: HelperRig.appID, teamID: HelperRig.team, cdhashes: [],
                                                teamVerified: false)), .signatureMismatch, "an unverified team")
        // an ad-hoc pin: the cdhash recorded at add
        let hash = String(repeating: "cd", count: 20)
        let adHoc = ModeBIdentity(appBundleID: HelperRig.appID, route: .sideLoad, cdhashes: [hash])
        XCTAssertTrue(ExtensionHelperPath.verify(appPath: "/x/Board.app", pinned: adHoc) { _ in
            ModeBAppSignature(identifier: HelperRig.appID, teamID: nil, cdhashes: [hash])
        } == nil)
        XCTAssertEqual(ExtensionHelperPath.verify(appPath: "/x/Board.app", pinned: adHoc) { _ in
            ModeBAppSignature(identifier: HelperRig.appID, teamID: nil, cdhashes: [String(repeating: "ef", count: 20)])
        }, .signatureMismatch, "a rebuilt app")
    }

    /// The app's own manifest carries the helper and Add an App… records where the app was.
    @MainActor
    func testAddAnAppKeepsTheHelperAndTheAppPath() throws {
        let app = tempDir().appendingPathComponent("Board.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let dict: [String: Any] = [
            "CFBundleIdentifier": HelperRig.appID, "CFBundleName": "Board",
            "ProsperExtension": ["id": HelperRig.ext, "api_level": 2, "grants": ["system.helper"],
                                 "helper": HelperRig.rel],
        ]
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let got = ModeBAddFlow.candidate(app, signature: { _ in HelperRig.goodSignature }, lookup: { _ in nil },
                                         hostVersion: "9.9.9")
        guard case .success(let rec) = got else { return XCTFail("refused: \(got)") }
        XCTAssertEqual(rec.identity.native?.helper, HelperRig.rel)
        XCTAssertEqual(rec.identity.native?.appPath, app.standardizedFileURL.path)
        XCTAssertEqual(rec.holder.requested, [.systemHelper])
        // an overlong helper path is dropped at read
        let long = ModeBNativeManifest(title: "B", grantNames: [], helper: String(repeating: "a", count: 2_000))
        XCTAssertTrue(long.helper == nil)
    }

    func testLuaHalfReadsItsHelper() throws {
        let half = try JSONDecoder().decode(NativeHalf.self, from: Data(#"{"app":"io.example.Board","helper":"Contents/Helpers/H"}"#.utf8))
        XCTAssertEqual(half.helper, "Contents/Helpers/H")
        let bad = try JSONDecoder().decode(NativeHalf.self, from: Data(#"{"helper":7}"#.utf8))
        XCTAssertTrue(bad.helper == nil, "not a string: absent")
    }
}

// MARK: - the relay

final class ExtensionHelperRelayTests: XCTestCase {
    private func running(_ r: HelperRig) throws -> FakeHelperProcess {
        r.reconcile([r.spec()]) { _ in .disable }
        return try XCTUnwrap(r.launcher.processes.last)
    }

    func testStdoutJSONLinesGoToTheRecordAsValues() throws {
        let r = try HelperRig(self)
        let p = try running(r)
        p.io.stdout(Data("{\"a\":1}\n[2,".utf8))
        p.io.stdout(Data("3]\n\"x\"\n".utf8))
        XCTAssertEqual(r.relay.got.map(\.0), [HelperRig.ext, HelperRig.ext, HelperRig.ext])
        XCTAssertEqual(r.relay.got.map(\.1), [.object(["a": .int(1)]), .array([.int(2), .int(3)]), .string("x")])
        XCTAssertTrue(r.lines("helper.line").isEmpty)
    }

    /// Lines that are not JSON or over 1 MiB are dropped: one audit line per burst.
    func testDroppedLinesWriteOneAuditLinePerBurst() throws {
        let r = try HelperRig(self)
        let p = try running(r)
        p.io.stdout(Data("not json\nalso not\n{bad\n".utf8))
        XCTAssertTrue(r.relay.got.isEmpty)
        XCTAssertEqual(r.lines("helper.line").count, 1)
        XCTAssertEqual(r.lines("helper.line").last?.detail, "not JSON")
        XCTAssertEqual(r.lines("helper.line").last?.outcome, "dropped")
        p.io.stdout(Data("{\"ok\":true}\nnope\n".utf8))
        XCTAssertEqual(r.relay.got.count, 1)
        XCTAssertEqual(r.lines("helper.line").count, 2, "a good line ends the burst")
    }

    // MARK: #3596, how deep a line nests

    private static func lists(_ n: Int) -> String { String(repeating: "[", count: n) + String(repeating: "]", count: n) }
    private static func maps(_ n: Int) -> String { String(repeating: #"{"a":"#, count: n) + "1" + String(repeating: "}", count: n) }

    func testALineNestsSixtyFourLevelsAndNoMore() throws {
        for (name, text) in [("lists", Self.lists), ("maps", Self.maps)] {
            let r = try HelperRig(self)
            let p = try running(r)
            p.io.stdout(Data("\(text(64))\n".utf8))
            XCTAssertEqual(r.relay.got.count, 1, name)
            XCTAssertEqual(r.lines("helper.line").count, 0, name)
            p.io.stdout(Data("\(text(65))\n".utf8))
            XCTAssertEqual(r.relay.got.count, 1, name)
            XCTAssertEqual(r.lines("helper.line").map(\.detail), ["nested too deep"], name)
            XCTAssertEqual(r.lines("helper.line").map(\.outcome), ["dropped"], name)
        }
        // brackets inside a text are no levels
        let r = try HelperRig(self)
        try running(r).io.stdout(Data("\"\(String(repeating: "[", count: 600))\"\n".utf8))
        XCTAssertEqual(r.relay.got.count, 1)
    }

    /// On a thread as a file handle's callback has it. 65 levels go first: a reader without the look takes those, and the
    /// 512, which may not fit, are then never sent.
    func testADeepLineOnASmallThreadIsDroppedAndTheNextOneArrives() throws {
        let r = try HelperRig(self)
        let p = try running(r)
        let relay = r.relay, done = expectation(description: "thread")
        let thread = Thread {
            defer { done.fulfill() }
            p.io.stdout(Data("\(Self.maps(65))\n".utf8))
            guard relay.got.isEmpty else { return }
            p.io.stdout(Data("\(Self.maps(512))\n\(Self.lists(512))\n{\"n\":1}\n".utf8))
        }
        thread.stackSize = 512 << 10
        thread.start()
        wait(for: [done], timeout: 120)
        XCTAssertEqual(r.relay.got.map(\.1), [.object(["n": .int(1)])])
        XCTAssertEqual(r.lines("helper.line").map(\.detail), ["nested too deep"])
    }

    func testABurstOfDeepLinesWritesOneAuditLine() throws {
        let r = try HelperRig(self)
        let p = try running(r)
        let deep = "\(Self.lists(65))\n"
        for _ in 0..<5 { p.io.stdout(Data((deep + deep).utf8)) }
        XCTAssertEqual(r.lines("helper.line").count, 1)
        p.io.stdout(Data("1\n\(deep)".utf8))
        XCTAssertEqual(r.relay.got.map(\.1), [.int(1)])
        XCTAssertEqual(r.lines("helper.line").map(\.detail), ["nested too deep", "nested too deep"], "a good line ends the burst")
        // a NUL is no JSON, however deep the rest
        p.io.stdout(Data("2\n\"a\0\"\n".utf8))
        XCTAssertEqual(r.lines("helper.line").filter { $0.detail == "not JSON" }.count, 1)
        XCTAssertEqual(r.relay.got.count, 2)
    }

    /// Lines held until the running code is checked go through the same look.
    func testADeepLineThatWasHeldIsDroppedToo() throws {
        let r = try HelperRig(self)
        let launcher = r.launcher, deep = Self.maps(65), good = Self.maps(64)
        r.child.onCheck = { _ in launcher.processes.last?.io.stdout(Data("\(deep)\n\(deep)\n\(good)\n".utf8)) }
        _ = try running(r)
        XCTAssertEqual(r.relay.got.count, 1)
        XCTAssertEqual(r.lines("helper.line").map(\.detail), ["nested too deep"])
    }

    /// The other way: a message as deep as a helper's line may be goes to it, a deeper request is no envelope.
    func testAMessageToAHelperNestsNoDeeperThanItsLines() async throws {
        let r = try HelperRig(self)
        let store = ExtensionGrantStore(defaults: scratchDefaults("helper-deep"), center: NotificationCenter())
        let dispatch = ExtensionXPCDispatch(grants: store, audit: nil, handlers: [.helperSend: r.supervisor.handler()])
        let holder = GrantHolder(id: HelperRig.ext, trusted: true, isSystem: false, requested: [.systemHelper])
        XCTAssertTrue(store.setGrant(holder, .systemHelper, true))
        let p = try running(r)
        func send(_ message: String) async throws -> Reply.Outcome? {
            let bytes = Data(#"{"v":2,"id":"7","op":"helper.send","args":{"message":\#(message)}}"#.utf8)
            guard case .reply(let reply) = try Envelope.decode(await dispatch.handle(bytes, holder: holder)) else { return nil }
            return reply.outcome
        }
        guard case .success? = try await send(Self.maps(64)) else { return XCTFail("64 levels were refused") }
        XCTAssertEqual(p.writes.last.map { String(decoding: $0, as: UTF8.self) }, Self.maps(64) + "\n")
        guard case .failure(let e)? = try await send(Self.maps(65)) else { return XCTFail("65 levels were taken") }
        XCTAssertEqual(e.code, .failed)
        XCTAssertEqual(e.message, "not a request envelope")
        XCTAssertEqual(p.writes.count, 1)
    }

    func testALineOverOneMiBIsDroppedAndOneOfExactlyOneMiBGoesOut() throws {
        let r = try HelperRig(self)
        let p = try running(r)
        let max = ExtensionHelperSupervisor.lineMax
        XCTAssertEqual(max, 1_048_576)
        // exactly 1 MiB: a JSON string of max - 2 letters plus its quotes
        p.io.stdout(Data(("\"" + String(repeating: "a", count: max - 2) + "\"\n").utf8))
        XCTAssertEqual(r.relay.got.count, 1)
        // one byte over, in two chunks, then a good line
        p.io.stdout(Data(("\"" + String(repeating: "b", count: max - 1)).utf8))
        p.io.stdout(Data("\"\n{\"n\":2}\n".utf8))
        XCTAssertEqual(r.relay.got.count, 2)
        XCTAssertEqual(r.relay.got.last?.1, .object(["n": .int(2)]))
        XCTAssertEqual(r.lines("helper.line").map(\.detail), ["over 1 MiB"])
    }

    func testFramerCutsAndSkipsAnOverlongLineWhole() {
        var f = ExtensionHelperLineFramer(max: 4)
        XCTAssertEqual(f.feed(Data("ab\ncd".utf8)), [.line(Data("ab".utf8))])
        XCTAssertEqual(f.feed(Data("e\n".utf8)), [.line(Data("cde".utf8))])
        XCTAssertEqual(f.feed(Data("abcd\n".utf8)), [.line(Data("abcd".utf8))])
        XCTAssertEqual(f.feed(Data("abcde".utf8)), [.tooLong])
        XCTAssertEqual(f.feed(Data("fgh\nok\n".utf8)), [.line(Data("ok".utf8))], "the rest of the long line is skipped")
        XCTAssertEqual(f.feed(Data("abcdef\n".utf8)), [.tooLong])
        XCTAssertEqual(f.feed(Data("\n\n".utf8)), [], "empty lines are nothing")
    }

    func testStderrGoesToTheLogOnly() throws {
        let r = try HelperRig(self)
        let p = try running(r)
        p.io.stderr(Data("warning: rate limited\n".utf8))
        XCTAssertEqual(r.stderr.lines.map(\.0), [HelperRig.ext])
        XCTAssertTrue(r.stderr.lines.last?.1.contains("warning: rate limited") == true)
        XCTAssertTrue(r.relay.got.isEmpty, "stderr is never pushed")
        XCTAssertTrue(r.lines("helper.line").isEmpty)
    }

    func testSendWritesOneJSONLineToStdin() throws {
        let r = try HelperRig(self)
        let p = try running(r)
        let out = r.supervisor.send(HelperRig.ext, .object(["q": .string("a\nb")]))
        guard case .success = out else { return XCTFail("\(out)") }
        XCTAssertEqual(p.writes.last.map { String(decoding: $0, as: UTF8.self) }, "{\"q\":\"a\\nb\"}\n")
        guard case .failure(let e) = r.supervisor.send(HelperRig.ext, nil) else { return XCTFail() }
        XCTAssertEqual(e.code, .failed)
        let big = JSONValue.string(String(repeating: "z", count: ExtensionHelperSupervisor.lineMax))
        guard case .failure(let tooBig) = r.supervisor.send(HelperRig.ext, big) else { return XCTFail() }
        XCTAssertEqual(tooBig.code, .tooLarge)
        XCTAssertEqual(p.writes.count, 1)
        guard case .failure(let none) = r.supervisor.send("com.example.other", .null) else { return XCTFail() }
        XCTAssertEqual(none.message, "the helper is not running")
    }

    /// helper.send without system.helper: the dispatch answers not_granted; nothing is spawned or written.
    func testHelperSendWithoutTheGrantIsRefusedAndSpawnsNothing() async throws {
        let r = try HelperRig(self)
        let store = ExtensionGrantStore(defaults: scratchDefaults("helper-dispatch"), center: NotificationCenter())
        let dispatch = ExtensionXPCDispatch(grants: store, audit: nil, handlers: [.helperSend: r.supervisor.handler()])
        let holder = GrantHolder(id: HelperRig.ext, trusted: true, isSystem: false, requested: [.systemHelper])
        let request = Request(id: "1", op: .helperSend, args: .object(["message": .object(["op": .string("prs")])]))
        guard case .failure(let e) = await dispatch.outcome(request, holder: holder) else { return XCTFail("served") }
        XCTAssertEqual(e.code, .notGranted)
        XCTAssertTrue(r.launcher.launched.isEmpty)
        // granted and running: the line goes to stdin
        XCTAssertTrue(store.setGrant(holder, .systemHelper, true))
        let p = try running(r)
        guard case .success = await dispatch.outcome(request, holder: holder) else { return XCTFail("refused") }
        XCTAssertEqual(p.writes.count, 1)
        XCTAssertEqual(ExtensionXPCDispatch.grant(for: .helperMessage), .systemHelper)
    }

    /// The hub's relay: every live connection of the record gets a helper.message push; another record's gets none.
    func testHubDeliversToEveryConnectionOfTheRecord() {
        let store = ExtensionGrantStore(defaults: scratchDefaults("helper-hub"), center: NotificationCenter())
        let inPlace: ExtensionFeedHub.PushRun = { _, block in block() }
        let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: ExtensionTerminalStreamsTests.NoSources(), grants: store),
                                   pushRun: inPlace)
        let a = ExtensionTerminalStreamsTests.Sink(), b = ExtensionTerminalStreamsTests.Sink()
        let other = ExtensionTerminalStreamsTests.Sink()
        _ = hub.register(record: HelperRig.ext, sink: a)
        let bID = hub.register(record: HelperRig.ext, sink: b)
        _ = hub.register(record: "com.example.other", sink: other)
        XCTAssertEqual(hub.deliver(record: HelperRig.ext, data: .object(["k": .int(1)])), 2)
        XCTAssertEqual(a.got.last?.event, .helperMessage)
        XCTAssertEqual(b.got.last?.data, .object(["k": .int(1)]))
        XCTAssertTrue(other.got.isEmpty)
        hub.unregister(bID)
        XCTAssertEqual(hub.connections(record: HelperRig.ext).count, 1)
    }
}

// MARK: - what the registry wants (grant, trust, enable) and why it stops

@MainActor
final class ExtensionHelperRegistryTests: XCTestCase {
    private func registry() throws -> (ExtensionRegistry, ModeBIdentityStore) {
        let root = tempDir()
        for sub in ["system", "user"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let d = scratchDefaults("helper-registry")
        d.set([String](), forKey: "trustedExtensionIDs")
        let reg = ExtensionRegistry(systemDir: root.appendingPathComponent("system"), userDir: root.appendingPathComponent("user"),
                                    hostVersion: "2.0.0", defaults: d)
        reg.discover()
        reg.grantStore = ExtensionGrantStore(defaults: d, center: NotificationCenter())
        let ids = ModeBIdentityStore(store: d, center: NotificationCenter())
        return (reg, ids)
    }

    private func add(_ ids: ModeBIdentityStore, trusted: Bool = true, helper: String? = HelperRig.rel) {
        var identity = HelperRig.pinned
        identity.native = ModeBNativeManifest(title: "Board", grantNames: ["system.helper", "feed.sessions"], apiLevel: 2,
                                              trusted: trusted, helper: helper, appPath: "/Users/example/Applications/Board.app")
        ids.set(identity, for: HelperRig.ext)
    }

    /// Only a trusted record that holds system.helper and names a helper is wanted; the grant implies no other.
    func testWantedOnlyWhileTrustedAndGranted() throws {
        let (reg, ids) = try registry()
        add(ids)
        XCTAssertTrue(reg.helperSpecs(ids).isEmpty, "not granted yet")
        XCTAssertEqual(reg.helperStopReason(HelperRig.ext, ids), .revoke)
        let holder = try XCTUnwrap(reg.nativeOnlyRecords(ids).first?.holder)
        XCTAssertTrue(reg.grantStore.setGrant(holder, .systemHelper, true))
        XCTAssertFalse(reg.grantStore.isGranted(holder, .feedSessions), "system.helper implies no other grant")
        let specs = reg.helperSpecs(ids)
        XCTAssertEqual(specs.count, 1)
        XCTAssertEqual(specs.first?.helper, HelperRig.rel)
        XCTAssertEqual(specs.first?.appPath, "/Users/example/Applications/Board.app")
        XCTAssertEqual(specs.first?.pinned, HelperRig.pinned)
        XCTAssertEqual(reg.helperStopReason(HelperRig.ext, ids), .disable)
        // untrusted: not wanted, and the reason says so
        add(ids, trusted: false)
        XCTAssertTrue(reg.helperSpecs(ids).isEmpty)
        XCTAssertEqual(reg.helperStopReason(HelperRig.ext, ids), .untrust)
        // removed: uninstall
        ids.set(nil, for: HelperRig.ext)
        XCTAssertEqual(reg.helperStopReason(HelperRig.ext, ids), .uninstall)
    }

    func testNoHelperNamedMeansNothingToRun() throws {
        let (reg, ids) = try registry()
        add(ids, helper: nil)
        let holder = try XCTUnwrap(reg.nativeOnlyRecords(ids).first?.holder)
        XCTAssertTrue(reg.grantStore.setGrant(holder, .systemHelper, true))
        XCTAssertTrue(reg.helperSpecs(ids).isEmpty)
    }

    /// A grant turned on posts didGrant (the supervisor's wiring hears it); an Undo restore of a held one too.
    func testGrantingSystemHelperPostsDidGrant() {
        let center = NotificationCenter()
        let store = ExtensionGrantStore(defaults: scratchDefaults("helper-didgrant"), center: center)
        let got = HelperGrantLists()
        _ = center.addObserver(forName: ExtensionGrantStore.didGrant, object: store, queue: nil) { n in
            got.add(n.userInfo?["grants"] as? [String] ?? [])
        }
        let holder = GrantHolder(id: HelperRig.ext, trusted: true, isSystem: false, requested: [.systemHelper])
        store.setGrant(holder, .systemHelper, true)
        store.setGrant(holder, .systemHelper, true)
        XCTAssertEqual(got.all, [["system.helper"]], "only off to on")
        let before = store.entry(HelperRig.ext, .systemHelper), gen = store.generation(HelperRig.ext)
        store.revoke(HelperRig.ext, .systemHelper)
        XCTAssertTrue(store.restore(HelperRig.ext, .systemHelper, before, ifGeneration: gen))
        XCTAssertEqual(got.all.count, 2)
        XCTAssertFalse(store.restore(HelperRig.ext, .systemHelper, before, ifGeneration: gen + 1))
        XCTAssertEqual(got.all.count, 2)
    }

    /// The quit path stops the helpers (a scan: applicationWillTerminate cannot run in a row), and the app wiring
    /// reconciles them on refresh and on a system.helper grant change.
    func testWiringStopsHelpersOnQuitAndReconcilesOnChange() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp")
        let app = try String(contentsOf: src.appendingPathComponent("AppDelegate.swift"), encoding: .utf8)
        let start = try XCTUnwrap(app.range(of: "func applicationWillTerminate("))
        let end = try XCTUnwrap(app.range(of: "\n    }\n", range: start.upperBound..<app.endIndex))
        let quit = app[start.upperBound..<end.lowerBound]
        let call = try XCTUnwrap(quit.range(of: "ExtensionHelperSupervisor.shared.stopAll(.quit)"))
        let exit = try XCTUnwrap(quit.range(of: "atexit { _exit"))
        XCTAssertLessThan(call.lowerBound, exit.lowerBound)
        let xpc = try String(contentsOf: src.appendingPathComponent("Extensions/ExtensionXPCService.swift"), encoding: .utf8)
        XCTAssertTrue(xpc.contains("ExtensionHelperSupervisor.shared.reconcile(registry.helperSpecs(.shared))"))
        XCTAssertTrue(xpc.contains("[ExtensionGrantStore.didGrant, ExtensionGrantStore.didRevoke]"))
        XCTAssertTrue(xpc.contains("dispatch.handlers[.helperSend]"))
        // #2666 round 2 (QA q1716 r3b): start() reaps at every launch, ahead of its first refresh
        let begin = try XCTUnwrap(xpc.range(of: "static func start(registry: ExtensionRegistry"))
        let reap = try XCTUnwrap(xpc.range(of: "ExtensionHelperSupervisor.reapAtLaunch()", range: begin.upperBound..<xpc.endIndex))
        let refresh = try XCTUnwrap(xpc.range(of: "refresh(registry)\n", range: begin.upperBound..<xpc.endIndex))
        // the helpers start at launch: the supervisor is marked started before that first refresh, not after it
        let started = try XCTUnwrap(xpc.range(of: "ExtensionHelperSupervisor.sharedStarted = true",
                                              range: begin.upperBound..<xpc.endIndex))
        XCTAssertLessThan(started.lowerBound, refresh.lowerBound)
        XCTAssertLessThan(reap.lowerBound, refresh.lowerBound)
    }
}

// MARK: - 6a: the footer and the grants section

@MainActor
final class ExtensionHelperGrantsModelTests: XCTestCase {
    private func model(requested: [Grant] = [.systemHelper, .feedSessions], trusted: Bool = true, isSystem: Bool = false)
        -> (ExtensionGrantsModel, ExtensionGrantStore, ExtensionAuditLog) {
        let store = ExtensionGrantStore(defaults: scratchDefaults("helper-footer"), center: NotificationCenter())
        let log = ExtensionAuditLog(directory: tempDir())
        let holder = GrantHolder(id: HelperRig.ext, trusted: trusted, isSystem: isSystem, requested: requested)
        let m = ExtensionGrantsModel(holder: holder, store: store, log: log, center: NotificationCenter(),
                                     ledgerPaths: ExtensionLedgerPaths(defaults: scratchDefaults("helper-footer-ledger")))
        return (m, store, log)
    }

    func testTheFooterShowsOnlyWhileSystemHelperIsHeld() {
        let (m, _, _) = model()
        XCTAssertFalse(m.holdsHelper)
        m.setOn(.systemHelper, true)
        XCTAssertTrue(m.holdsHelper)
        XCTAssertTrue(m.rows.first { $0.grant == .systemHelper }?.switchable == true, "a switch in the Grants section")
        XCTAssertFalse(m.rows.first { $0.grant == .feedSessions }?.granted ?? true, "it implies no other grant")
        m.setOn(.systemHelper, false)
        XCTAssertFalse(m.holdsHelper, "the Grants section's switch revokes it")
        let (builtIn, _, _) = model(isSystem: true)
        XCTAssertFalse(builtIn.holdsHelper, "a built-in has no helper")
        let (untrusted, _, _) = model(trusted: false)
        untrusted.setOn(.systemHelper, true)
        XCTAssertFalse(untrusted.holdsHelper)
    }

    func testFooterRevokeTakesOnlySystemHelperAndLogsIt() {
        let (m, store, log) = model()
        m.setOn(.feedSessions, true)
        m.setOn(.systemHelper, true)
        m.revokeHelper()
        XCTAssertFalse(m.holdsHelper)
        XCTAssertFalse(store.isGranted(m.holder, .systemHelper))
        XCTAssertTrue(store.isGranted(m.holder, .feedSessions), "no other grant changes")
        let last = log.read(ext: HelperRig.ext, limit: 10).last
        XCTAssertEqual(last?.op, "revoke")
        XCTAssertEqual(last?.grant, "system.helper")
        XCTAssertEqual(last?.detail, ExtensionGrantsModel.helperRevokeReason)
        XCTAssertEqual(m.status, "system.helper revoked")
        // a second revoke: refused, nothing logged
        m.revokeHelper()
        XCTAssertEqual(log.read(ext: HelperRig.ext, limit: 10).filter { $0.op == "revoke" }.count, 1)
        XCTAssertEqual(m.status, "system.helper is off: switch it on first")
    }

    /// QA q1711 n2: the System Access line in the Grants section and on the enable sheet says the helper acts with
    /// Prosper's own macOS permissions.
    func testTheSystemAccessLineSaysItActsWithProspersPermissions() {
        let want = "can run its helper, which acts with Prosper's own macOS permissions (Accessibility, Screen Recording, "
            + "automation and more)"
        let (m, store, _) = model()
        XCTAssertEqual(m.rows.first { $0.grant == .systemHelper }?.line, want)
        let record = ModeBRecord(id: HelperRig.ext, title: "Board", identity: HelperRig.pinned, holder: m.holder)
        let sheet = ModeBEnableSheetModel(record: record, grants: store)
        XCTAssertEqual(sheet.writes.first { $0.grant == .systemHelper }?.text, want)
    }

    func testHelperAuditLinesShowTheirReason() {
        let e = ExtensionAuditLog.Entry(ts: "x", ext: HelperRig.ext, grant: "system.helper", op: "helper.stop",
                                        outcome: "ok", detail: "exit 3")
        XCTAssertTrue(ExtensionGrantsModel.line(e, timeZone: TimeZone(identifier: "UTC")!).hasSuffix("exit 3"))
    }
}

// MARK: - ctl

@MainActor
final class ControlExtensionsHelperTests: XCTestCase {
    func testHelperStateJSON() {
        XCTAssertEqual(ControlExtensions.helperJSON(.running(pid: 4242, path: "/Users/example/Board.app/Contents/Helpers/H"), now: 0),
                       .object(["state": .string("running"), "pid": .number(4242),
                                "path": .string("/Users/example/Board.app/Contents/Helpers/H")]))
        XCTAssertEqual(ControlExtensions.helperJSON(.backingOff(attempt: 3, at: 1_004), now: 1_000),
                       .object(["state": .string("backingOff"), "attempt": .number(3), "nextAttemptIn": .number(4)]))
        XCTAssertEqual(ControlExtensions.helperJSON(.backingOff(attempt: 1, at: 999), now: 1_000),
                       .object(["state": .string("backingOff"), "attempt": .number(1), "nextAttemptIn": .number(0)]))
        XCTAssertEqual(ControlExtensions.helperJSON(.stopped(.exit(2)), now: 0),
                       .object(["state": .string("stopped"), "reason": .string("exit 2")]))
        XCTAssertEqual(ControlExtensions.helperJSON(.stopped(.revoke), now: 0),
                       .object(["state": .string("stopped"), "reason": .string("revoke")]))
        XCTAssertEqual(ControlExtensions.helperJSON(.stopped(.crashLoop), now: 0),
                       .object(["state": .string("stopped"),
                                "reason": .string(ExtensionHelperSupervisor.StopReason.crashLoop.text)]))
    }

    /// extensions.grants carries the helper key (additive): the supervisor's state, null when it has none.
    func testGrantsReplyCarriesTheHelperState() throws {
        let d = scratchDefaults("helper-ctl")
        let root = tempDir()
        for sub in ["system", "user"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let reg = ExtensionRegistry(systemDir: root.appendingPathComponent("system"), userDir: root.appendingPathComponent("user"),
                                    hostVersion: "2.0.0", defaults: d)
        reg.discover()
        var identity = HelperRig.pinned
        identity.native = ModeBNativeManifest(title: "Board", grantNames: ["system.helper"], trusted: true, helper: HelperRig.rel)
        reg.modeBIdentities.set(identity, for: HelperRig.ext)
        let store = ExtensionGrantStore(defaults: d, center: NotificationCenter())
        ControlExtensions.registry = { reg }
        ControlExtensions.grantStore = { store }
        var state: ExtensionHelperSupervisor.State? = .running(pid: 77, path: "/Users/example/H")
        ControlExtensions.helperState = { _ in state.map { ($0, 0) } }
        addTeardownBlock { @MainActor in
            ControlExtensions.registry = { (NSApp?.delegate as? AppDelegate)?.extensionRegistry }
            ControlExtensions.grantStore = { .shared }
            ControlExtensions.helperState = { id in
                guard ExtensionHelperSupervisor.sharedStarted, let s = ExtensionHelperSupervisor.shared.state(id) else { return nil }
                return (s, ExtensionHelperSupervisor.shared.now)
            }
        }
        guard case .object(let o) = try ControlExtensions.grants(["id": .string(HelperRig.ext)]) else { return XCTFail() }
        guard case .object(let h)? = o["helper"] else { return XCTFail("no helper key") }
        XCTAssertEqual(h["pid"], .number(77))
        state = nil
        guard case .object(let o2) = try ControlExtensions.grants(["id": .string(HelperRig.ext)]) else { return XCTFail() }
        XCTAssertEqual(o2["helper"], .null)
    }
}

// MARK: - the live rows: real helpers in each row's own tempDir() (a copy of /bin/cat, or a shell script given to the
// live launcher directly), stopped by their recorded pids

final class ExtensionHelperLiveTests: XCTestCase {
    /// A copy of /bin/cat (a Mach-O; it echoes each stdin line back, and ends on SIGTERM or EOF) as `rel` in a fresh
    /// app folder in this row's tempDir().
    private func catHelper(_ rel: String) throws -> URL {
        let app = tempDir().appendingPathComponent("Echo.app", isDirectory: true)
        let file = app.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/cat"), to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        // a copy of a platform binary outside the system volume is SIGKILLed at exec; signed ad hoc, it runs
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", file.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0, "ad-hoc signing the copy")
        return app
    }

    /// QA q1711 r1 through the live launcher itself (a script: the launcher has no Mach-O check, resolve() does): the
    /// helper's environment is exactly what it is given (a variable only the fake source has is never passed on).
    func testTheLiveLauncherPassesOnlyTheBuiltEnvironment() throws {
        let file = tempDir().appendingPathComponent("env-helper")
        try #"""
        #!/bin/sh
        printf '{"hello":1,"secret":"%s","home":"%s"}\n' "${SECRET_TOKEN:-none}" "$HOME"
        while IFS= read -r line; do printf '%s\n' "$line"; done

        """#.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let out = StderrLines()
        let source = ["HOME": "/Users/example", "PATH": "/usr/bin:/bin", "SECRET_TOKEN": "fake-token"]
        let io = ExtensionHelperIO(stdout: { out.add("out", String(decoding: $0, as: UTF8.self)) }, stderr: { _ in },
                                   exit: { _ in })
        let p = try LiveHelperLauncher().launch(file, environment: ExtensionHelperSupervisor.helperEnvironment(from: source),
                                                io: io)
        defer { if kill(p.pid, 0) == 0 { kill(p.pid, SIGKILL) } }   // only the pid this row started
        func text() -> String { out.lines.map(\.1).joined() }
        XCTAssertTrue(wait { text().contains("\n") })
        XCTAssertTrue(text().hasPrefix(#"{"hello":1,"secret":"none","home":"/Users/example"}"#), text())
        XCTAssertTrue(p.write(Data("{\"ping\":2}\n".utf8)))
        XCTAssertTrue(wait { text().contains("{\"ping\":2}") })
        p.signal(SIGTERM)
        XCTAssertTrue(p.waitForExit(timeout: 5), "SIGTERM ended the pid it started")
    }

    func testARealHelperRelaysAndStopsByItsPid() throws {
        let rel = "Contents/Helpers/echo-helper"
        let app = try catHelper(rel)
        let relay = FakeHelperRelay()
        let calls = HelperSeamCalls()
        // QA q1711 r1: a fake source environment, never the real one
        let source = ["HOME": "/Users/example", "PATH": "/usr/bin:/bin", "SECRET_TOKEN": "fake-token"]
        // #2666: the running-code seam is a fake (no real signature is read); the pid file is in a tempDir()
        let pidFile = ExtensionHelperPidFile(url: tempDir("helper-pids").appendingPathComponent("helpers.json"))
        let sup = ExtensionHelperSupervisor(launcher: LiveHelperLauncher(), scheduler: LiveHelperScheduler(), audit: nil,
                                            relay: relay, signature: { _ in calls.add(); return HelperRig.goodSignature },
                                            childSignature: { _ in HelperRig.goodSignature },
                                            processes: LiveHelperProcessTable(), pidFile: pidFile,
                                            logStderr: { _, _ in }, environment: { source })
        addTeardownBlock { sup.stopAll(.quit) }   // whatever it started, by its own pid
        let spec = ExtensionHelperSupervisor.Spec(id: HelperRig.ext, helper: rel, appPath: app.path, pinned: HelperRig.pinned)
        sup.reconcile([spec]) { _ in .disable }
        // QA q1711 n1: the attempt runs on the scheduler's queue, off the main thread
        XCTAssertTrue(wait { sup.pid(HelperRig.ext) != nil })
        let pid = try XCTUnwrap(sup.pid(HelperRig.ext))
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }   // only the pid this row started
        XCTAssertEqual(calls.onMain, [false], "the signature seam ran off the main thread")
        guard case .success = sup.send(HelperRig.ext, .object(["ping": .int(2)])) else { return XCTFail("send") }
        XCTAssertTrue(wait { relay.got.count >= 1 })
        XCTAssertEqual(relay.got.last?.1, .object(["ping": .int(2)]))
        // #2666: the pid file holds this pid, with the start time, path and parent the real table reads for it
        XCTAssertTrue(wait { pidFile.read().first?.pid == pid })
        let info = try XCTUnwrap(LiveHelperProcessTable().info(pid))
        XCTAssertEqual(pidFile.read().map(\.id), [HelperRig.ext])
        XCTAssertEqual(pidFile.read().first?.start, info.start)
        XCTAssertEqual(pidFile.read().first?.path, info.path)
        XCTAssertEqual(info.ppid, getpid(), "a helper's parent is the Prosper that started it")
        sup.stop(HelperRig.ext, .disable)
        XCTAssertTrue(wait { kill(pid, 0) != 0 }, "SIGTERM ended the pid it started")
        XCTAssertTrue(wait { !FileManager.default.fileExists(atPath: pidFile.url.path) }, "a stop clears the pid file")
    }

    /// #2666 round 2 (QA q1716 r3a): a helper whose Prosper is still alive (here: this test process, as for a dev run of
    /// another bundle sharing the file) is not an orphan: a second supervisor over the same file leaves it running and
    /// keeps its entry.
    func testTheNextRunLeavesAHelperWhoseProsperIsAliveAlone() throws {
        let rel = "Contents/Helpers/sleeper"
        let app = try catHelper(rel)
        let pidFile = ExtensionHelperPidFile(url: tempDir("helper-pids").appendingPathComponent("helpers.json"))
        func make() -> ExtensionHelperSupervisor {
            ExtensionHelperSupervisor(launcher: LiveHelperLauncher(), scheduler: LiveHelperScheduler(), audit: nil,
                                      relay: nil, signature: { _ in HelperRig.goodSignature },
                                      childSignature: { _ in HelperRig.goodSignature },
                                      processes: LiveHelperProcessTable(), pidFile: pidFile,
                                      logStderr: { _, _ in }, environment: { ["PATH": "/usr/bin:/bin"] })
        }
        let first = make()
        addTeardownBlock { first.stopAll(.quit) }   // whatever it started, by its own pid
        first.reconcile([.init(id: HelperRig.ext, helper: rel, appPath: app.path, pinned: HelperRig.pinned)]) { _ in .disable }
        XCTAssertTrue(wait { first.pid(HelperRig.ext) != nil })
        let pid = try XCTUnwrap(first.pid(HelperRig.ext))
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }   // only the pid this row started
        XCTAssertTrue(wait { pidFile.read().first?.pid == pid })
        XCTAssertEqual(pidFile.read().first?.path, LiveHelperProcessTable().info(pid)?.path)
        // a second supervisor over the same file while `first` (its parent: this process) is alive
        let next = make()
        next.reconcile([]) { _ in .disable }
        // its reap ran once a block queued after it on the same serial queue has run
        let done = HelperSeamCalls()
        LiveHelperScheduler().after(0) { done.add() }
        XCTAssertTrue(wait { !done.onMain.isEmpty })
        XCTAssertEqual(kill(pid, 0), 0, "left running")
        XCTAssertEqual(pidFile.read().map(\.pid), [pid], "and kept in the file")
    }

    /// #2666 (QA q1711 r4) + round 2 (QA q1716 r3b): a real orphan (a /bin/sleep this row starts through a shell that
    /// exits at once, so launchd adopts it) recorded in the pid file is ended by the launch reap, with no supervisor.
    /// The only pid signalled is the one this row started.
    func testTheLaunchReapEndsARealOrphan() throws {
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", "/bin/sleep 30 </dev/null >/dev/null 2>&1 & echo $!"]
        sh.environment = ["PATH": "/usr/bin:/bin"]
        let out = Pipe()
        sh.standardOutput = out
        try sh.run()
        sh.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let pid = try XCTUnwrap(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), text)
        XCTAssertGreaterThan(pid, 1)
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }   // only the pid this row started
        XCTAssertTrue(wait { LiveHelperProcessTable().info(pid)?.ppid == 1 }, "adopted by launchd")
        let info = try XCTUnwrap(LiveHelperProcessTable().info(pid))
        let pidFile = ExtensionHelperPidFile(url: tempDir("helper-pids").appendingPathComponent("helpers.json"))
        pidFile.write([.init(id: HelperRig.ext, pid: pid, start: info.start, path: info.path)])
        ExtensionHelperSupervisor.reapAtLaunch(pidFile: pidFile, audit: nil)
        XCTAssertTrue(wait { kill(pid, 0) != 0 }, "the launch reap ended the orphan")
        XCTAssertTrue(wait { !FileManager.default.fileExists(atPath: pidFile.url.path) }, "and cleared the file")
    }

    private func wait(_ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            if ok() { return true }
            usleep(10_000)
        }
        return ok()
    }
}
