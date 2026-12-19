import Foundation
import XCTest
@testable import ProsperExtensions
import ProsperEngineKernel
@testable import ProsperApp

/// #2748 (plan #2745 phase 3): host.fs, host.timer, the take owners and the engine's teardown come from
/// EngineExtensionHostServices. Timers run on a private scheduler over an in-memory store, a day out, and are
/// cancelled before the row returns (none fires). Watches are on a tempDir(); a run is fed through the watch's
/// deliver seam and its flush through the schedule seam, into a recorder (no wall-clock wait, no Lua handler).
@MainActor
final class EngineExtensionHostServicesFSTimerTests: XCTestCase {

    private final class MemoryStore: TimerStore {
        private let lock = NSLock()
        private var dict: [String: Data] = [:]
        func data(forKey key: String) -> Data? { lock.withLock { dict[key] } }
        func set(_ value: Any?, forKey key: String) { lock.withLock { dict[key] = value as? Data } }
    }

    private func services(timers: TimerScheduler = TimerScheduler(store: MemoryStore())) -> EngineExtensionHostServices {
        EngineExtensionHostServices(defaults: scratchDefaults("enginefs"), timers: timers)
    }

    /// The services post their main-actor work as Tasks; two empty main-actor Tasks after them run once it ran.
    private func drainMain() async {
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
    }

    /// Feeds the watch's flushes to `works` and its runs to `runs`; the row calls `restore` (a defer) to put both
    /// seams back.
    private func recordWatchRuns() -> (runs: Recorder, works: WorkQueue, restore: () -> Void) {
        let watcher = ExtensionFSWatch.shared, savedInvoke = watcher.invoke, savedSchedule = watcher.schedule
        let runs = Recorder(), works = WorkQueue()
        watcher.invoke = { ext, handler, payload, _ in runs.add("\(ext) \(handler) \(payload)") }
        watcher.schedule = { _, work in works.add(work) }
        return (runs, works, { watcher.invoke = savedInvoke; watcher.schedule = savedSchedule })
    }

    // MARK: fs reads

    func testFSReadsAnswerFromTheBase() throws {
        let dir = tempDir("enginefs"), file = dir.appendingPathComponent("note.txt")
        try "hello".write(to: file, atomically: true, encoding: .utf8)
        let s = services()
        XCTAssertTrue(s.fsExists(file.path))
        XCTAssertEqual(s.fsRead(file.path), "hello")
        let attrs = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(s.fsAttributesJSON(file.path).utf8)) as? [String: Any])
        XCTAssertEqual(attrs["exists"] as? Bool, true)
        XCTAssertEqual(attrs["size"] as? Int, 5)
        let missing = dir.appendingPathComponent("missing.txt").path
        XCTAssertFalse(s.fsExists(missing))
        XCTAssertTrue(s.fsRead(missing) == nil)
        XCTAssertEqual(s.fsAttributesJSON(missing), #"{"exists":false}"#)
    }

    // MARK: fs watch, its owner and the teardown

    /// A take of a watch reaches the recorder through the base; the teardown drops the watch and its owner.
    func testAWatchRunsIntoTheRecorderAndTheTeardownReleasesIt() async {
        let (runs, works, restore) = recordWatchRuns()
        let watcher = ExtensionFSWatch.shared, dir = tempDir("enginefs").path
        let id = "com.test.enginefs.\(UUID().uuidString)", before = watcher.watchCount
        let s = services()
        defer { restore(); watcher.removeAll(extensionID: id); ExtensionTakeOwners.shared.removeAll(id) }
        s.fsWatch(extensionID: id, path: dir, handler: "onChange", hideSecrets: false, owner: 3)
        await drainMain()
        XCTAssertEqual(watcher.watchCount, before + 1, "the base started the watch")
        XCTAssertTrue(watcher.deliver([dir + "/a.txt"], extensionID: id, path: dir))
        works.runAll()
        XCTAssertEqual(runs.items.count, 1)
        XCTAssertEqual(runs.items.last, "\(id) onChange " + ExtensionFSWatch.payloadJSON([dir + "/a.txt"]))

        s.resetResources(extensionID: id)
        await drainMain()
        XCTAssertEqual(watcher.watchCount, before, "the teardown left the watch")
        XCTAssertFalse(ExtensionTakeOwners.shared.release(id, "fs", dir, owner: 3), "the teardown left the owner")
    }

    /// #1550: a retired call's undo leaves the live generation's watch of the same path; its own undo drops it.
    func testARetiredFSUndoLeavesTheLiveWatch() async {
        let watcher = ExtensionFSWatch.shared, dir = tempDir("enginefs").path
        let id = "com.test.enginefs.\(UUID().uuidString)", before = watcher.watchCount
        let s = services()
        defer { watcher.removeAll(extensionID: id); ExtensionTakeOwners.shared.removeAll(id) }
        s.fsWatch(extensionID: id, path: dir, handler: "onChange", hideSecrets: false, owner: 3)   // retired take
        s.fsWatch(extensionID: id, path: dir, handler: "onChange", hideSecrets: false, owner: -1)  // live take
        s.fsUnwatch(extensionID: id, path: dir, owner: 3)
        await drainMain()
        XCTAssertEqual(watcher.watchCount, before + 1, "the retired undo dropped the live watch")
        s.fsUnwatch(extensionID: id, path: dir, owner: -1)
        await drainMain()
        XCTAssertEqual(watcher.watchCount, before, "the live call's own undo left its watch")
    }

    /// The plain unwatch keeps its #983 lane mark: no run starts once it returned, before main tore the watch down.
    func testThePlainUnwatchRefusesARunBeforeMainTearsItDown() async {
        let (runs, works, restore) = recordWatchRuns()
        let watcher = ExtensionFSWatch.shared, dir = tempDir("enginefs").path
        let id = "com.test.enginefs.\(UUID().uuidString)", before = watcher.watchCount
        let s = services()
        defer { restore(); watcher.removeAll(extensionID: id) }
        s.fsWatch(extensionID: id, path: dir, handler: "onChange", hideSecrets: false)
        await drainMain()
        XCTAssertTrue(watcher.deliver([dir + "/b.txt"], extensionID: id, path: dir))
        s.fsUnwatch(extensionID: id, path: dir)              // marked here, torn down on main later
        works.runAll()
        XCTAssertEqual(runs.items.count, 0, "a run started after host.fs.unwatch returned")
        await drainMain()
        XCTAssertEqual(watcher.watchCount, before)
    }

    /// Prosper's services call the base's teardown: a watch taken through Live is gone after Live's resetResources.
    /// The id holds no lid flag, so the lid release sends nothing.
    func testLiveTeardownRunsTheBasesRelease() async {
        let watcher = ExtensionFSWatch.shared, dir = tempDir("enginefs").path
        let id = "com.test.enginefs.live.\(UUID().uuidString)", before = watcher.watchCount
        let live = LiveExtensionHostServices(defaults: scratchDefaults("enginefs"))
        defer { watcher.removeAll(extensionID: id); ExtensionTakeOwners.shared.removeAll(id) }
        live.fsWatch(extensionID: id, path: dir, handler: "onChange", hideSecrets: false, owner: 3)
        await drainMain()
        XCTAssertEqual(watcher.watchCount, before + 1)
        live.resetResources(extensionID: id)
        await drainMain()
        XCTAssertEqual(watcher.watchCount, before, "Live's teardown left the base's watch")
        XCTAssertFalse(ExtensionTakeOwners.shared.release(id, "fs", dir, owner: 3), "Live's teardown left the owner")
    }

    // MARK: timers

    func testTimersRunOnTheInjectedScheduler() {
        let store = MemoryStore(), timers = TimerScheduler(store: store), id = "com.test.enginetimer.\(UUID().uuidString)"
        defer { timers.cancelAll(extID: id) }
        let s = services(timers: timers)
        s.timerSchedule(extensionID: id, id: "tick", every: false, seconds: 86_400, handler: "h")
        XCTAssertTrue(s.timerIsScheduled(extensionID: id, id: "tick"))
        XCTAssertFalse(TimerScheduler.shared.isScheduled(extID: id, id: "tick"), "the shared scheduler took it")
        XCTAssertTrue(store.data(forKey: "ext.timers.v1") != nil, "the injected store holds the schedule")
        s.timerCancel(extensionID: id, id: "tick")
        XCTAssertFalse(s.timerIsScheduled(extensionID: id, id: "tick"))
    }

    /// #1550: the owner forms reach the scheduler with their owner: a retired undo leaves the live timer of the same
    /// id, the live call's own undo cancels it.
    func testARetiredTimerUndoLeavesTheLiveTimer() {
        let timers = TimerScheduler(store: MemoryStore()), id = "com.test.enginetimer.\(UUID().uuidString)"
        defer { timers.cancelAll(extID: id) }
        let s = services(timers: timers)
        s.timerSchedule(extensionID: id, id: "tick", every: false, seconds: 86_400, handler: "h", owner: 3)
        s.timerSchedule(extensionID: id, id: "tick", every: false, seconds: 86_400, handler: "h", owner: -1)
        s.timerCancel(extensionID: id, id: "tick", owner: 3)
        XCTAssertTrue(s.timerIsScheduled(extensionID: id, id: "tick"), "the retired undo cancelled the live timer")
        s.timerCancel(extensionID: id, id: "tick", owner: -1)
        XCTAssertFalse(s.timerIsScheduled(extensionID: id, id: "tick"), "the live call's own undo left its timer")
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String] = []
    var items: [String] { lock.withLock { _items } }
    func add(_ s: String) { lock.withLock { _items.append(s) } }
}

/// The watch's scheduled flushes, run by the row itself on the main actor.
private final class WorkQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var works: [@MainActor @Sendable () -> Void] = []
    func add(_ work: @escaping @MainActor @Sendable () -> Void) { lock.withLock { works.append(work) } }
    @MainActor func runAll() {
        let now = lock.withLock { () -> [@MainActor @Sendable () -> Void] in let w = works; works = []; return w }
        now.forEach { $0() }
    }
}
