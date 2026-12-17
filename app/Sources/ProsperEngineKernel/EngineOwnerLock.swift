import Darwin
import Foundation
import os

// #2641 (docs/prosper-as-library.md §2.5, §3 step 3): one process per user is the session owner. It holds an exclusive
// flock on ~/.local/state/prosper-engine/owner.lock and writes {pid, bundleId, version} into it. Only the owner moves dch
// masters (#2378), writes the dch config (DchConfigWriter) and answers permission prompts (Always allow, #751); every other
// Prosper runs as a follower and skips that work. The released Prosper (eu.illegible.prosper) is always the owner: a
// release build that finds another bundle id holding the lock asks it to yield.

/// The process's part in the single-owner rule. `ownerPID` is the holder's pid from the lock file (nil: unreadable).
/// #2704: public (docs 2.2 named it OwnerRole).
public enum EngineRole: Equatable, Sendable {
    case owner
    case follower(ownerPID: pid_t?)
}

/// The owner-only kinds of work (§2.5's table). A follower skips each and logs it once per kind.
package enum EngineOwnerWork: String, CaseIterable, Sendable {
    case masterMove = "dch master move"
    case dchConfig = "dch config write"
    case promptAnswer = "permission prompt answer"
}

/// The role every gated call site reads (from main or from the island's queue). nil before the lock started (XCTest, or
/// a launch that has not reached it): everything runs, as before #2641.
package final class EngineOwnerGate: Sendable {
    package static let shared = EngineOwnerGate()

    private let state = OSAllocatedUnfairLock<(role: EngineRole?, logged: Set<String>)>(initialState: (nil, []))
    /// The one line a follower logs per kind (a seam for the rows).
    package let skipped: @Sendable (EngineOwnerWork, pid_t?) -> Void

    package init(skipped: @escaping @Sendable (EngineOwnerWork, pid_t?) -> Void = { work, pid in
        EngineOwnerLock.log.notice("engine follower: skipping \(work.rawValue, privacy: .public) (owner pid \(pid.map { String($0) } ?? "unknown", privacy: .public))")
    }) {
        self.skipped = skipped
    }

    package var role: EngineRole? { state.withLock { $0.role } }

    /// Promotion to owner clears the logged kinds, so a later demotion logs each once again.
    package func set(_ role: EngineRole?) {
        state.withLock {
            $0.role = role
            if role == .owner { $0.logged = [] }
        }
    }

    /// true for the owner and before the lock started; false for a follower, which logs the first skip of each kind.
    package func allows(_ work: EngineOwnerWork) -> Bool {
        let (role, first): (EngineRole?, Bool) = state.withLock {
            guard case .follower = $0.role else { return ($0.role, false) }
            return ($0.role, $0.logged.insert(work.rawValue).inserted)
        }
        guard case .follower(let pid) = role else { return true }
        if first { skipped(work, pid) }
        return false
    }
}

/// What the lock file holds.
package struct EngineOwnerRecord: Codable, Equatable, Sendable {
    package let pid: Int32
    package let bundleId: String?
    package let version: String
}

/// The yield request between two Prosper builds. The default is DistributedNotificationCenter; rows use a fake, so no test
/// posts to the real system.
@MainActor
package protocol EngineYieldChannel: AnyObject {
    func postYield(from pid: pid_t)
    func observeYield(_ handler: @escaping @MainActor @Sendable (pid_t) -> Void)
    func stopObserving()
}

/// The app's channel: "eu.illegible.prosper.engine.yield" with the asker's pid as the object string (no userInfo).
@MainActor
package final class DistributedEngineYieldChannel: EngineYieldChannel {
    package static let name = Notification.Name("eu.illegible.prosper.engine.yield")
    private var token: NSObjectProtocol?

    package init() {}

    package func postYield(from pid: pid_t) {
        DistributedNotificationCenter.default().postNotificationName(Self.name, object: String(pid), userInfo: nil,
                                                                     deliverImmediately: true)
    }

    package func observeYield(_ handler: @escaping @MainActor @Sendable (pid_t) -> Void) {
        stopObserving()
        token = DistributedNotificationCenter.default().addObserver(forName: Self.name, object: nil, queue: .main) { note in
            // Outside data: a pid string from any process. Parsed with a check, never below 2.
            guard let s = note.object as? String, let p = EngineOwnerLock.pid(s) else { return }
            MainActor.assumeIsolated { handler(p) }
        }
    }

    package func stopObserving() {
        if let token { DistributedNotificationCenter.default().removeObserver(token) }
        token = nil
    }
}

/// The open lock file. Closing it (close() or deinit) drops the flock.
private final class EngineLockFile: @unchecked Sendable {
    var fd: Int32 = -1
    deinit { if fd >= 0 { Darwin.close(fd) } }
}

@MainActor
package final class EngineOwnerLock {
    /// #2651: the host's logger (ProsperEngineLog maps "engine-owner" to the bundle subsystem, eu.illegible.prosper).
    package nonisolated static let log = EngineHost.current.log.logger(category: "engine-owner")
    /// The released Prosper (scripts/Info.plist CFBundleIdentifier). Any other id, or none (a bare `swift run` binary), is
    /// a dev build.
    package nonisolated static let releaseBundleID = "eu.illegible.prosper"
    package static let retryInterval: TimeInterval = 30
    /// #2651 (the #1640 timer slack policy): the repeating retry may fire up to 10 % late, so macOS can coalesce it.
    package static let retryTolerance: TimeInterval = retryInterval / 10
    /// After a yield request: quick retries, so the release build does not wait a whole retry interval for the lock.
    package static let yieldRetryDelay: TimeInterval = 1
    package static let yieldRetries = 5
    /// #2651: a dev build that yielded checks once, this long after, that the release build took the lock (the asker's
    /// quick retries span `yieldRetries` delays; one more is the margin). Still free: it takes the lock back.
    package static let yieldRetakeDelay: TimeInterval = yieldRetryDelay * TimeInterval(yieldRetries + 1)
    /// The lock file is a few dozen bytes; more is not ours.
    package static let maxRecordBytes = 4096

    /// The app's lock (nil until AppDelegate starts it).
    package static var shared: EngineOwnerLock?

    package nonisolated static func defaultPath(home: String = NSHomeDirectory()) -> String {
        home + "/.local/state/prosper-engine/owner.lock"
    }

    /// A pid from outside text: digits only, 2...Int32.max (0 and 1 are never a Prosper; kill(0) is the group).
    package nonisolated static func pid(_ text: String) -> pid_t? {
        guard text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),   // Int32("+5") would parse
              let v = Int32(text), v > 1 else { return nil }
        return v
    }

    package let path: String
    package let bundleID: String?
    package let version: String
    package let pid: pid_t
    private let channel: EngineYieldChannel?
    private let gate: EngineOwnerGate
    private let file = EngineLockFile()

    /// nil before start().
    package private(set) var role: EngineRole?
    /// Every role change after it is set (AppDelegate: promotion resumes the owner-only work).
    package var onRoleChange: @MainActor (EngineRole) -> Void = { _ in }

    // Seams: the repeating retry (interval, tolerance), a one-shot delay, the owner's exit, whether a pid lives, and a
    // pid's bundle id.
    package var every: @MainActor (TimeInterval, TimeInterval, @escaping @MainActor @Sendable () -> Void) -> () -> Void = { interval, tolerance, fire in
        let t = EngineOwnerLock.makeRetryTimer(interval, tolerance: tolerance, fire)
        RunLoop.main.add(t, forMode: .common)
        return { t.invalidate() }
    }
    package var after: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void = { delay, fire in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { fire() } }
    }
    package var watchExit: @MainActor (pid_t, @escaping @MainActor @Sendable () -> Void) -> () -> Void = { pid, fire in
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { MainActor.assumeIsolated { fire() } }
        src.resume()
        return { src.cancel() }
    }
    package var isAlive: @MainActor (pid_t) -> Bool = { pid in pid > 1 && (kill(pid, 0) == 0 || errno == EPERM) }
    /// #2651: the yield asker's bundle id (nil: no app, or gone). Only the released Prosper is yielded to.
    /// #2643: the engine has no AppKit, so the host sets the lookup (ProsperApp: NSRunningApplication, in
    /// AppDelegate.startEngineOwnerLock). Unset, every asker reads as unknown and no yield request is honored.
    package var bundleIDOf: @MainActor (pid_t) -> String? = { _ in nil }

    /// The retry Timer, built but not scheduled (a row reads its tolerance).
    package nonisolated static func makeRetryTimer(_ interval: TimeInterval, tolerance: TimeInterval,
                                           _ fire: @escaping @MainActor @Sendable () -> Void) -> Timer {
        let t = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { fire() } }
        t.tolerance = tolerance
        return t
    }

    private var cancelRetry: (() -> Void)?
    private var cancelWatch: (() -> Void)?
    package private(set) var watchedPID: pid_t?
    /// The release build this one yielded to: the lock is not taken back while it lives.
    package private(set) var yieldedTo: pid_t?

    package var isRelease: Bool { bundleID == Self.releaseBundleID }

    package init(path: String = EngineOwnerLock.defaultPath(), bundleID: String?, version: String, pid: pid_t = getpid(),
         channel: EngineYieldChannel?, gate: EngineOwnerGate = .shared) {
        self.path = path
        self.bundleID = bundleID
        self.version = version
        self.pid = pid
        self.channel = channel
        self.gate = gate
    }

    /// Takes the lock or becomes a follower; once (a closed lock does not start again). Listens for yield requests.
    package func start() {
        guard role == nil else { return }
        channel?.observeYield { [weak self] from in self?.yieldRequested(by: from) }
        if !acquire() { follow(holder: readHolder()) }
    }

    /// Drops the lock (terminate, or a row). The process is a follower of nobody from then on: nothing owner-only runs.
    package func close() {
        cancelRetry?(); cancelRetry = nil
        cancelWatch?(); cancelWatch = nil
        watchedPID = nil
        channel?.stopObserving()
        if file.fd >= 0 {
            _ = flock(file.fd, LOCK_UN)
            Darwin.close(file.fd)
            file.fd = -1
        }
        setRole(.follower(ownerPID: nil))
    }

    /// One try at the lock: true when this process is the owner after it.
    @discardableResult
    package func acquire() -> Bool {
        if file.fd < 0 { file.fd = Self.open(path) }
        guard file.fd >= 0 else {
            // No lock file (folder or file not creatable): nothing to coordinate with, so today's behaviour, owner.
            Self.log.error("engine owner lock: cannot open \(self.path, privacy: .public) (errno \(errno)); running as owner unlocked")
            setRole(.owner)
            return true
        }
        guard flock(file.fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        writeRecord()
        stopFollowing()
        setRole(.owner)
        return true
    }

    /// The 30 s retry, the owner's exit and the quick retries after a yield request all come here. Only a follower has a
    /// retry armed (the owner and a closed lock have none), so only a follower tries.
    package func retry() {
        guard cancelRetry != nil else { return }
        if let y = yieldedTo, isAlive(y) { return }   // never take it back from the release build while it runs
        yieldedTo = nil
        if acquire() { return }
        follow(holder: readHolder())
    }

    // MARK: - Private

    /// A follower: the holder's pid on record and watched, the retry armed once, and (release only) a yield request when
    /// a dev build holds it (or one it cannot read). A release holder is never asked.
    private func follow(holder: EngineOwnerRecord?) {
        let me = pid, owner = holder.map(\.pid).flatMap { $0 != me ? $0 : nil }
        setRole(.follower(ownerPID: owner))
        cancelWatch?(); cancelWatch = nil
        watchedPID = owner
        if let owner {
            cancelWatch = watchExit(owner) { [weak self] in self?.ownerExited(owner) }
        }
        if cancelRetry == nil {
            cancelRetry = every(Self.retryInterval, Self.retryTolerance) { [weak self] in self?.retry() }
        }
        guard isRelease, holder?.bundleId != Self.releaseBundleID, let channel else { return }
        channel.postYield(from: pid)
        Self.log.notice("engine owner lock: asked pid \(owner.map { String($0) } ?? "unknown", privacy: .public) (\(holder?.bundleId ?? "no bundle id", privacy: .public)) to yield")
        quickRetry(Self.yieldRetries)
    }

    /// `left` more tries, `yieldRetryDelay` apart, while a follower (a closed lock or the owner has no retry armed).
    private func quickRetry(_ left: Int) {
        guard left > 0 else { return }
        after(Self.yieldRetryDelay) { [weak self] in
            guard let self, self.cancelRetry != nil else { return }
            if !self.acquire() { self.quickRetry(left - 1) }
        }
    }

    /// The watched pid exited. A release build this one yielded to counts as gone at once (kill(0) still finds a zombie).
    private func ownerExited(_ owner: pid_t) {
        if yieldedTo == owner { yieldedTo = nil }
        retry()
    }

    /// A release build asked. A dev owner unlocks and follows it; a release owner (or a follower) ignores it.
    /// #2651: the request is unauthenticated (any same-user process can post it, with any live pid), so the asker must be
    /// the released Prosper by its bundle id, and the dev build takes the lock back if it is still free after the window.
    private func yieldRequested(by from: pid_t) {
        guard from != pid, role == .owner, !isRelease else { return }
        guard bundleIDOf(from) == Self.releaseBundleID else {
            return Self.log.notice("engine owner lock: ignored a yield request from pid \(from) (not \(Self.releaseBundleID, privacy: .public))")
        }
        _ = flock(file.fd, LOCK_UN)   // -1 (unlocked owner): EBADF, nothing held
        yieldedTo = from
        Self.log.notice("engine owner lock: yielding to the release build, pid \(from)")
        follow(holder: EngineOwnerRecord(pid: from, bundleId: Self.releaseBundleID, version: ""))
        after(Self.yieldRetakeDelay) { [weak self] in self?.retakeIfUnclaimed(from) }
    }

    /// #2651: the window after a yield is over. Still yielded to the same pid and still a follower (not closed, not
    /// promoted meanwhile): the lock is tried once, so a release build that never took it leaves no process without an
    /// owner. Held (the release build has it): nothing changes.
    private func retakeIfUnclaimed(_ asker: pid_t) {
        guard yieldedTo == asker, cancelRetry != nil else { return }
        if acquire() {
            Self.log.notice("engine owner lock: pid \(asker) did not take the lock after the yield; owner again")
        }
    }

    private func stopFollowing() {
        cancelRetry?(); cancelRetry = nil
        cancelWatch?(); cancelWatch = nil
        watchedPID = nil
        yieldedTo = nil
    }

    private func setRole(_ r: EngineRole) {
        guard r != role else { return }
        role = r
        gate.set(r)
        Self.log.notice("engine role: \(String(describing: r), privacy: .public)")
        onRoleChange(r)
    }

    private func writeRecord() {
        let rec = EngineOwnerRecord(pid: pid, bundleId: bundleID, version: version)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(rec) else { return }
        let fd = file.fd
        guard ftruncate(fd, 0) == 0 else {
            return Self.log.error("engine owner lock: truncate failed (errno \(errno))")
        }
        let n = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        if n != data.count { Self.log.error("engine owner lock: record write short (\(n) of \(data.count))") }
    }

    /// The holder's record, read through this process's own descriptor; nil when empty, too long or not ours.
    private func readHolder() -> EngineOwnerRecord? {
        var buf = [UInt8](repeating: 0, count: Self.maxRecordBytes + 1)
        let n = buf.withUnsafeMutableBytes { pread(file.fd, $0.baseAddress, $0.count, 0) }
        guard n > 0, n <= Self.maxRecordBytes else { return nil }
        guard let rec = try? JSONDecoder().decode(EngineOwnerRecord.self, from: Data(buf[0..<n])), rec.pid > 1 else { return nil }
        return rec
    }

    /// Opens (creating) the lock file; its folder is made 0700. -1 on failure.
    package nonisolated static func open(_ path: String) -> Int32 {
        let dir = (path as NSString).deletingLastPathComponent
        // An existing folder is left as is.
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    }
}
