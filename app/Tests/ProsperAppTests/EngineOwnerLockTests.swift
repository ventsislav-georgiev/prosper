import Foundation
import XCTest
@testable import ProsperApp

/// #2641: the single-owner lock and its gates. Every lock file is under tempDir() (never the real home); the yield channel,
/// the retry timer, the one-shot delay, the exit watch and the liveness check are fakes, so no distributed notification
/// is posted, no process is signalled and nothing waits 30 s. The pids are made up and never signalled.
@MainActor
final class EngineOwnerLockTests: XCTestCase {
    private static let release = EngineOwnerLock.releaseBundleID
    private static let dev: String? = nil   // a bare `swift run` binary: no bundle id

    @MainActor private final class FakeChannel: EngineYieldChannel {
        var posts: [pid_t] = []
        var handler: (@MainActor @Sendable (pid_t) -> Void)?
        func postYield(from pid: pid_t) { posts.append(pid) }
        func observeYield(_ handler: @escaping @MainActor @Sendable (pid_t) -> Void) { self.handler = handler }
        func stopObserving() { handler = nil }
    }

    /// One lock's fake clock and process table.
    @MainActor private final class Rig {
        var intervals: [TimeInterval] = []
        var ticks: [@MainActor @Sendable () -> Void] = []
        var cancelled = 0
        var delays: [(TimeInterval, @MainActor @Sendable () -> Void)] = []
        var exits: [pid_t: @MainActor @Sendable () -> Void] = [:]
        var alive: Set<pid_t> = []
        var roles: [EngineRole] = []
        func tick() { for t in ticks { t() } }
        /// Fires the pending one-shot delays once (each may queue the next).
        func fireDelays() { let d = delays; delays = []; for (_, f) in d { f() } }
        func exit(_ pid: pid_t) { alive.remove(pid); exits.removeValue(forKey: pid)?() }
    }

    private func lockPath() -> String {
        tempDir().appendingPathComponent("state/prosper-engine/owner.lock").path
    }

    private func lock(_ path: String, _ bundle: String?, pid: pid_t, channel: FakeChannel? = nil,
                      gate: EngineOwnerGate = EngineOwnerGate(skipped: { _, _ in })) -> (EngineOwnerLock, Rig) {
        let l = EngineOwnerLock(path: path, bundleID: bundle, version: "1.0", pid: pid, channel: channel, gate: gate), r = Rig()
        l.every = { interval, fire in
            r.intervals.append(interval)
            r.ticks.append(fire)
            return { r.cancelled += 1; r.ticks = [] }
        }
        l.after = { delay, fire in r.delays.append((delay, fire)) }
        l.watchExit = { pid, fire in r.exits[pid] = fire; return { r.exits[pid] = nil } }
        l.isAlive = { r.alive.contains($0) }
        l.onRoleChange = { r.roles.append($0) }
        return (l, r)
    }

    private func record(_ path: String) -> EngineOwnerRecord? {
        FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode(EngineOwnerRecord.self, from: $0) }
    }

    // MARK: - The lock

    /// Two open file descriptions in one process: the second flock fails, so the second lock follows the first.
    func testASecondLockInTheSameProcessFails() throws {
        let path = lockPath()
        let (a, _) = lock(path, Self.release, pid: 4242), (b, rb) = lock(path, Self.dev, pid: 4243)
        a.start()
        XCTAssertEqual(a.role, .owner)
        XCTAssertEqual(record(path), EngineOwnerRecord(pid: 4242, bundleId: Self.release, version: "1.0"))
        let dir = (path as NSString).deletingLastPathComponent
        let mode = try FileManager.default.attributesOfItem(atPath: dir)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700, "the folder is the user's only")
        b.start()
        XCTAssertEqual(b.role, .follower(ownerPID: 4242))
        XCTAssertFalse(b.acquire(), "still held")
        XCTAssertEqual(rb.intervals, [EngineOwnerLock.retryInterval], "the 30 s retry is armed")
        XCTAssertEqual(rb.exits.keys.sorted(), [4242], "the owner's exit is watched")
        XCTAssertEqual(record(path)?.pid, 4242, "a follower never writes the record")
        withExtendedLifetime(a) {}
    }

    /// close() and deinit both drop the flock.
    func testTheLockIsReleasedOnCloseAndOnDeinit() {
        let path = lockPath()
        let (a, ra) = lock(path, Self.release, pid: 4242)
        a.start()
        a.close()
        XCTAssertEqual(a.role, .follower(ownerPID: nil), "closed: nothing owner-only runs")
        XCTAssertEqual(ra.roles, [.owner, .follower(ownerPID: nil)])
        a.start()
        a.retry()
        XCTAssertEqual(a.role, .follower(ownerPID: nil), "a closed lock neither starts again nor retries")
        do {
            let (b, _) = lock(path, Self.dev, pid: 4243)
            b.start()
            XCTAssertEqual(b.role, .owner, "after close")
        }
        let (c, _) = lock(path, Self.dev, pid: 4244)
        c.start()
        XCTAssertEqual(c.role, .owner, "after the last holder's deinit")
        XCTAssertEqual(record(path)?.pid, 4244)
    }

    /// The follower takes the lock when the owner's pid exits, and (the other way) on the 30 s retry.
    func testAFollowerIsPromotedAfterTheOwnerReleases() {
        for viaExit in [true, false] {
            let path = lockPath()
            let (a, _) = lock(path, Self.release, pid: 4242), (b, rb) = lock(path, Self.dev, pid: 4243)
            a.start()
            b.start()
            rb.alive = [4242]
            rb.tick()
            XCTAssertEqual(b.role, .follower(ownerPID: 4242), "viaExit \(viaExit): a retry while it is held changes nothing")
            XCTAssertEqual(rb.intervals.count, 1, "viaExit \(viaExit): the retry is armed once")
            a.close()
            if viaExit { rb.exit(4242) } else { rb.tick() }
            XCTAssertEqual(b.role, .owner, "viaExit \(viaExit)")
            XCTAssertEqual(rb.roles, [.follower(ownerPID: 4242), .owner], "viaExit \(viaExit): promotion is announced")
            XCTAssertEqual(record(path), EngineOwnerRecord(pid: 4243, bundleId: nil, version: "1.0"), "viaExit \(viaExit)")
            XCTAssertTrue(rb.ticks.isEmpty && rb.exits.isEmpty, "viaExit \(viaExit): retry and watch stop")
        }
    }

    /// A lock file that cannot be opened (its folder is a file): nothing to coordinate with, so the owner, as before #2641.
    func testAnUnopenableLockRunsAsOwner() {
        let base = tempDir()
        FileManager.default.createFile(atPath: base.appendingPathComponent("state").path, contents: Data())
        let (a, _) = lock(base.appendingPathComponent("state/prosper-engine/owner.lock").path, Self.dev, pid: 4242)
        a.start()
        XCTAssertEqual(a.role, .owner)
    }

    // MARK: - Release build wins

    /// A dev holder honours the release build's request: it unlocks, follows, and does not take the lock back while the
    /// release build lives (not on the retry either); the release build gets it on its quick retry. The dev build is
    /// promoted again only after the release build exits.
    func testAYieldIsHonouredByANonReleaseHolder() {
        let path = lockPath(), devCh = FakeChannel(), relCh = FakeChannel()
        let (dev, rd) = lock(path, Self.dev, pid: 4242, channel: devCh), (rel, rr) = lock(path, Self.release, pid: 4243, channel: relCh)
        dev.start()
        XCTAssertEqual(dev.role, .owner)
        rel.start()
        XCTAssertEqual(rel.role, .follower(ownerPID: 4242))
        XCTAssertEqual(relCh.posts, [4243], "the release build asks, with its pid")
        XCTAssertEqual(rr.delays.count, 1, "a quick retry is queued")
        XCTAssertEqual(rr.delays.first?.0, EngineOwnerLock.yieldRetryDelay)
        rr.fireDelays()
        XCTAssertEqual(rel.role, .follower(ownerPID: 4242), "still held before the dev build hears it")
        devCh.handler?(4243)   // the notification reaches the dev build
        XCTAssertEqual(dev.role, .follower(ownerPID: 4243))
        XCTAssertEqual(dev.yieldedTo, 4243)
        rd.alive = [4243]
        rd.tick()
        XCTAssertEqual(dev.role, .follower(ownerPID: 4243), "never taken back while the release build lives")
        rr.fireDelays()
        XCTAssertEqual(rel.role, .owner, "the quick retry takes it")
        XCTAssertEqual(record(path)?.bundleId, Self.release)
        rel.close()
        rd.exits.removeValue(forKey: 4243)?()   // the exit event; kill(0) may still find the zombie (alive)
        XCTAssertEqual(dev.role, .owner, "the release build quit: the dev build owns again")
        XCTAssertEqual(rd.roles, [.owner, .follower(ownerPID: 4243), .owner])
    }

    /// A release holder ignores the request, as does a follower and a request carrying its own pid; a dev build never asks.
    func testAYieldIsIgnoredByAReleaseHolder() {
        let path = lockPath(), relCh = FakeChannel(), devCh = FakeChannel(), otherCh = FakeChannel()
        let (rel, _) = lock(path, Self.release, pid: 4242, channel: relCh)
        rel.start()
        relCh.handler?(4243)
        XCTAssertEqual(rel.role, .owner, "a release holder ignores it")
        let (dev, _) = lock(path, Self.dev, pid: 4243, channel: devCh)
        dev.start()
        XCTAssertEqual(dev.role, .follower(ownerPID: 4242), "the lock is still held")
        XCTAssertEqual(devCh.posts, [], "a dev build never asks")
        devCh.handler?(4244)
        XCTAssertEqual(dev.role, .follower(ownerPID: 4242), "a follower has nothing to yield")
        // A dev owner ignores a request carrying its own pid.
        let path2 = lockPath()
        let (own, _) = lock(path2, Self.dev, pid: 4250, channel: otherCh)
        own.start()
        otherCh.handler?(4250)
        XCTAssertEqual(own.role, .owner)
        withExtendedLifetime(rel) {}
    }

    /// A release build finding a release holder (not reachable in the app: the single-instance guard) asks nobody.
    func testAReleaseFollowerNeverAsksAReleaseHolder() {
        let path = lockPath(), ch = FakeChannel()
        let (a, _) = lock(path, Self.release, pid: 4242), (b, rb) = lock(path, Self.release, pid: 4243, channel: ch)
        a.start()
        b.start()
        XCTAssertEqual(b.role, .follower(ownerPID: 4242))
        XCTAssertEqual(ch.posts, [])
        XCTAssertTrue(rb.delays.isEmpty)
        withExtendedLifetime(a) {}
    }

    /// A dev holder that never yields (an older build): the release build's quick retries stop after five; the 30 s
    /// retry asks again. A lock closed with a quick retry pending never takes the lock back.
    func testQuickRetriesAreBoundedAndStopOnClose() {
        let path = lockPath(), ch = FakeChannel(), devCh = FakeChannel()
        let (dev, _) = lock(path, Self.dev, pid: 4242, channel: devCh), (rel, rr) = lock(path, Self.release, pid: 4243, channel: ch)
        dev.start()
        rel.start()
        for _ in 0..<EngineOwnerLock.yieldRetries { rr.fireDelays() }
        XCTAssertTrue(rr.delays.isEmpty, "five quick retries, then none")
        XCTAssertEqual(rel.role, .follower(ownerPID: 4242))
        rr.tick()
        XCTAssertEqual(ch.posts, [4243, 4243], "the 30 s retry asks again")
        devCh.handler?(4243)   // the dev build yields now
        rel.close()
        rr.fireDelays()
        XCTAssertEqual(rel.role, .follower(ownerPID: nil), "closed: the pending quick retry does nothing")
        withExtendedLifetime(dev) {}
    }

    /// The holder's record is outside data: empty, not JSON, pid 0 or 1, over 4096 bytes, or this process's own pid all
    /// leave the owner unknown (nothing is watched); a good record names it.
    func testAnUnreadableRecordLeavesTheOwnerUnknown() throws {
        let good = #"{"pid":4242,"version":"x"}"#
        let rows: [(String, pid_t, pid_t?)] = [
            ("", 4243, nil), ("not json", 4243, nil), (#"{"pid":1,"version":"x"}"#, 4243, nil),
            (good + String(repeating: " ", count: 5000), 4243, nil), (good, 4242, nil), (good, 4243, 4242),
        ]
        for (text, me, want) in rows {
            let path = lockPath()
            let (a, _) = lock(path, Self.dev, pid: 4000)
            a.start()
            let h = try XCTUnwrap(FileHandle(forWritingAtPath: path))   // the same file (a new one would not be locked)
            try h.truncate(atOffset: 0)
            try h.write(contentsOf: Data(text.utf8))
            try h.close()
            let (b, rb) = lock(path, Self.dev, pid: me)
            b.start()
            XCTAssertEqual(b.role, .follower(ownerPID: want), "\(text.prefix(30)) as \(me)")
            XCTAssertEqual(rb.exits.keys.sorted(), want.map { [$0] } ?? [], "\(text.prefix(30)) as \(me)")
            withExtendedLifetime(a) {}
        }
    }

    /// Outside pid text: digits only, above 1, in range.
    func testYieldPidParsing() {
        XCTAssertEqual(EngineOwnerLock.pid("4243"), 4243)
        for bad in ["", "0", "1", "-5", "12a", " 42", "+5", "99999999999", "٤٢"] {
            XCTAssertTrue(EngineOwnerLock.pid(bad) == nil, bad)
        }
    }

    // MARK: - The gate

    func testTheGateAllowsTheOwnerAndBeforeStartAndLogsEachSkipOnce() {
        final class Logs: @unchecked Sendable { let lock = NSLock(); var lines: [String] = [] }
        let logs = Logs()
        let g = EngineOwnerGate(skipped: { w, pid in logs.lock.withLock { logs.lines.append("\(w.rawValue) \(pid ?? 0)") } })
        XCTAssertTrue(EngineOwnerWork.allCases.allSatisfy { g.allows($0) }, "before the lock started")
        g.set(.owner)
        XCTAssertTrue(EngineOwnerWork.allCases.allSatisfy { g.allows($0) }, "owner")
        g.set(.follower(ownerPID: 4242))
        for _ in 0..<3 { XCTAssertFalse(EngineOwnerWork.allCases.contains { g.allows($0) }, "follower") }
        XCTAssertEqual(logs.lock.withLock { logs.lines.count }, 3, "once per kind")
        g.set(.owner)
        g.set(.follower(ownerPID: nil))
        XCTAssertFalse(g.allows(.masterMove))
        XCTAssertEqual(logs.lock.withLock { logs.lines.last }, "dch master move 0", "logged again after a promotion")
        XCTAssertEqual(logs.lock.withLock { logs.lines.count }, 4)
    }

    /// The lock drives the gate it was given.
    func testTheLockSetsItsGate() {
        let path = lockPath(), g = EngineOwnerGate(skipped: { _, _ in })
        let (a, _) = lock(path, Self.release, pid: 4242), (b, _) = lock(path, Self.dev, pid: 4243, gate: g)
        a.start()
        b.start()
        XCTAssertEqual(g.role, .follower(ownerPID: 4242))
        a.close()
        b.retry()
        XCTAssertEqual(g.role, .owner)
    }

    // MARK: - Gated work in the island

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var owner = false
        var follows: [[String]] = []
        var probes = 0
        func isOwner() -> Bool { lock.withLock { owner } }
    }

    private static let staleRow = AgentSession(key: AgentSessionKey(dir: "/Users/example/.local/state/dch", name: "api"), alias: "",
                                               activity: 0, state: .idle, agents: 0, version: "1.84.0")

    private func followController(_ box: Box, followed: XCTestExpectation) -> AgentIslandController {
        let c = AgentIslandController()
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        c.store?.sessions = [Self.staleRow]
        c.autoAllowOn = { false }
        c.dchConfigPath = { nil }
        c.controlDch = { nil }
        c.backendIsDefault = { true }
        c.engineOwner = { _ in box.isOwner() }
        let bundled = DchCommand.Binary(path: "/Users/example/Applications/Prosper.app/Contents/Resources/dch", version: [1, 90, 0])
        c.bundledDch = { box.lock.withLock { box.probes += 1 }; return bundled }
        c.runFollow = { _, args, _ in
            box.lock.withLock { box.follows.append(args) }
            followed.fulfill()
            return Data()
        }
        return c
    }

    /// The #2378 master move: a follower never probes or restarts; the owner restarts the stale master.
    func testTheMasterMoveRunsOnlyForTheOwner() {
        for owner in [false, true] {
            let box = Box(), followed = expectation(description: "follow \(owner)")
            followed.isInverted = !owner
            box.owner = owner
            let c = followController(box, followed: followed)
            c.followBundledDch([Self.staleRow])
            wait(for: [followed], timeout: owner ? 5 : 1)
            XCTAssertEqual(box.lock.withLock { box.follows }, owner ? [["--restart", "api", "--json"]] : [], "owner \(owner)")
            XCTAssertEqual(box.lock.withLock { box.probes }, owner ? 1 : 0, "owner \(owner)")
        }
    }

    /// Promotion runs the master move check once on the newest list.
    func testPromotionRunsTheMasterMoveCheck() {
        let box = Box(), followed = expectation(description: "follow")
        let c = followController(box, followed: followed)
        c.engineOwnerPromoted()   // still a follower: nothing
        box.lock.withLock { box.owner = true }
        c.engineOwnerPromoted()
        wait(for: [followed], timeout: 5)
        XCTAssertEqual(box.lock.withLock { box.follows }, [["--restart", "api", "--json"]])
    }

    /// DchConfigWriter: a follower writes nothing; the owner writes the file; promotion writes it.
    func testTheDchConfigIsWrittenOnlyByTheOwner() {
        let box = Box(), dir = tempDir(), config = dir.appendingPathComponent("config").path
        let c = AgentIslandController()
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        c.autoAllowOn = { false }   // false is written without asking dch
        c.controlDch = { nil }
        c.dchConfigPath = { config }
        c.engineOwner = { _ in box.isOwner() }
        c.syncDchConfig()
        c.queue.sync {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: config), "a follower writes nothing")
        box.lock.withLock { box.owner = true }
        c.engineOwnerPromoted()
        c.queue.sync {}
        let text = FileManager.default.contents(atPath: config).map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertTrue(text.contains("auto_allow"), "promotion writes it: \(text)")
        try? FileManager.default.removeItem(atPath: config)
        c.syncDchConfig()
        c.queue.sync {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: config), "the owner writes it")
    }

    // MARK: - Always allow

    nonisolated private static let screen = [String(repeating: "─", count: 90), " Bash command", "", "   rm -rf .build", "   Clean the build tree", "",
                                 " Do you want to proceed?", " ❯ 1. Yes", "   2. No, and tell Claude what to do differently (esc)"]
        .joined(separator: "\n")
    private static let sid = "0b7c2f3e-aaaa-bbbb-cccc-0123456789ab"
    private let key = AgentSessionKey(dir: "/Users/example/.local/state/dch", name: "api")

    /// The keystroke recorder: screens read, keys "sent" (recorded only).
    private final class FakeIO: @unchecked Sendable {
        let lock = NSLock()
        var reads = 0, sends: [String] = []
        var gate: DispatchSemaphore?
        var io: AgentPromptIO {
            AgentPromptIO(read: { _ in
                _ = self.lock.withLock { () -> DispatchSemaphore? in defer { self.gate = nil }; return self.gate }?
                    .wait(timeout: .now() + 10)
                return self.lock.withLock { self.reads += 1; return EngineOwnerLockTests.screen }
            }, status: { _ in "blocked" }, send: { _, d in self.lock.withLock { self.sends.append(d) } })
        }
        var sent: [String] { lock.withLock { sends } }
    }

    private func promptController(_ f: FakeIO, _ box: Box) -> AgentIslandController {
        let c = AgentIslandController()
        c.io = f.io
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        c.store?.expanded = true
        c.autoAllowOn = { true }
        c.controlDch = { nil }   // no dch of its own answers: Prosper decides
        c.dchConfigPath = { nil }
        c.now = { Date(timeIntervalSince1970: 1_000_000) }
        c.after = { _, _ in }
        c.engineOwner = { _ in box.isOwner() }
        return c
    }

    private var blockedRow: AgentSession {
        AgentSession(key: key, alias: "", activity: 1, state: .blocked, agents: 0, version: "1.60.0", claudeSessionID: Self.sid,
                     transcriptPath: "/Users/example/.claude/projects/p/\(Self.sid).jsonl")
    }

    private func tick(_ c: AgentIslandController) {
        c.store?.sessions = [blockedRow]
        c.checkAutoAllow()
        c.refreshCards()
    }

    private func drain(_ c: AgentIslandController) {
        for _ in 0..<2 {
            c.queue.sync {}
            let hopped = expectation(description: "main hops")
            DispatchQueue.main.async { hopped.fulfill() }
            wait(for: [hopped], timeout: 5)
        }
    }

    /// A follower never holds or answers a prompt (Needs input and its card, as with the setting off); the owner answers;
    /// a follower promoted answers the prompt that is waiting.
    func testPromptsAreAnsweredOnlyByTheOwner() {
        for owner in [false, true] {
            let f = FakeIO(), box = Box()
            box.owner = owner
            let c = promptController(f, box)
            tick(c)
            XCTAssertEqual(c.heldByAutoAllow(key), owner, "owner \(owner): held only while the owner checks")
            drain(c)
            XCTAssertEqual(f.sent, owner ? ["1"] : [], "owner \(owner)")
            guard !owner else { continue }
            box.lock.withLock { box.owner = true }
            c.engineOwnerPromoted()
            drain(c)
            XCTAssertEqual(f.sent, ["1"], "promoted: the waiting prompt is answered")
        }
    }

    /// A row the owner answered and still holds (the verify) is let go once this process follows: the verify finds the
    /// role changed, sends nothing more, and the row shows its Needs input (no hold, no "Allowed automatically").
    func testAHeldRowIsLetGoAfterAYield() {
        let f = FakeIO(), box = Box()
        box.owner = true
        var timers: [@MainActor @Sendable () -> Void] = []
        let c = promptController(f, box)
        c.after = { _, fire in timers.append(fire) }
        tick(c)
        drain(c)
        XCTAssertEqual(f.sent, ["1"])
        XCTAssertTrue(c.heldByAutoAllow(key), "answered: held for the verify")
        XCTAssertEqual(timers.count, 1, "the verify is armed")
        box.lock.withLock { box.owner = false }
        let t = timers
        timers = []
        for fire in t { fire() }
        drain(c)
        XCTAssertFalse(c.heldByAutoAllow(key), "let go")
        XCTAssertTrue(c.store?.actions[key] == nil, "no \"Allowed automatically\"")
        XCTAssertEqual(f.sent, ["1"], "nothing more")
    }

    /// A yield while the check is on the queue: the send asks the role last, so nothing is typed.
    func testAYieldDuringACheckStopsTheSend() {
        let f = FakeIO(), box = Box(), gate = DispatchSemaphore(value: 0)
        box.owner = true
        f.lock.withLock { f.gate = gate }
        let c = promptController(f, box)
        tick(c)
        XCTAssertTrue(c.heldByAutoAllow(key), "checking")
        box.lock.withLock { box.owner = false }
        gate.signal()
        drain(c)
        XCTAssertEqual(f.sent, [], "refused at the send")
    }
}
