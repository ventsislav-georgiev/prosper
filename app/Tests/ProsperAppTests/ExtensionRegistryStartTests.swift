import Foundation
import ProsperEngineKernel
import ProsperExtensions
import XCTest
@testable import ProsperApp

/// #2760 (plan #2734 section 1a): a host's `ExtensionRegistry.start()` wires the two process-wide delivery hooks
/// (a fired host.timer, a host.fs.watch change) to that registry, discovers, re-arms the stored timers and sends
/// system.launch; one started registry per process (`anotherRegistryRunning`); `stop()` clears both hooks and frees the
/// slot. Every folder is a tempDir(), every store a scratch suite, the scheduler one over an in-memory store (never
/// TimerScheduler.shared). The watch registry is the process's one (ExtensionFSWatch has no other), its hook restored.
@MainActor
final class ExtensionRegistryStartTests: XCTestCase {

    private final class MemoryStore: TimerStore {
        private let lock = NSLock()
        private var dict: [String: Data] = [:]
        func data(forKey key: String) -> Data? { lock.withLock { dict[key] } }
        func set(_ value: Any?, forKey key: String) { lock.withLock { dict[key] = value as? Data } }
    }

    private static let lua = """
        function on_launch() host.notify("launch", "") end
        function on_timer() host.notify("timer", "") end
        function on_watch() host.notify("watch", "") end
        """

    private var savedInvoke: ((String, String, String, FSWatchRun) -> Void)?
    private var started: [ExtensionRegistry] = []

    override func setUp() async throws {
        savedInvoke = ExtensionFSWatch.shared.invoke
    }

    override func tearDown() async throws {
        for registry in started { registry.stop() }   // a failed row never leaves the process slot taken
        started = []
        ExtensionFSWatch.shared.invoke = savedInvoke
    }

    /// A registry over a tempDir holding one bundled fixture that answers the launch, a timer and a watch with a
    /// notify (LaunchRecordingServices records the titles). Not discovered: `start()` does that.
    private func registry(_ services: LaunchRecordingServices, id: String = "com.example.clock") throws -> ExtensionRegistry {
        let root = tempDir("registry-start")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("system/\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        [extension]
        id = "\(id)"
        name = "clock"
        title = "Clock"
        description = "start fixture"
        version = "1.2.3"
        author = "tester"
        system = true

        [extension.host]
        min_version = "2.0.0"
        api_level = 1

        [extension.entry]
        main = "init.lua"

        [[contributes.events]]
        event = "system.launch"
        handler = "on_launch"
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try Self.lua.write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        return ExtensionRegistry(systemDir: root.appendingPathComponent("system", isDirectory: true),
                                 userDir: root.appendingPathComponent("user", isDirectory: true),
                                 hostVersion: "2.0.0", defaults: scratchDefaults("registry-start"), services: services)
    }

    private func start(_ registry: ExtensionRegistry, _ timers: TimerScheduler) throws {
        try registry.start(timers: timers, watch: .shared)
        started.append(registry)
    }

    /// Polls `titles` for `title` (a ceiling, not a wait: it returns on the first sight).
    private func waitFor(_ title: String, in services: LaunchRecordingServices, seconds: Double = 30,
                         poke: (() -> Void)? = nil) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if services.titles.contains(title) { return true }
            poke?()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return services.titles.contains(title)
    }

    /// start(): discovered, the launch sent, a fired timer reaches the extension's handler through the scheduler's
    /// hook, and a changed file under a watch reaches it through the watch hook.
    func testStartDeliversTheLaunchATimerAndAWatchChange() async throws {
        let services = LaunchRecordingServices(), timers = TimerScheduler(store: MemoryStore())
        let reg = try registry(services)
        try start(reg, timers)
        let record = try XCTUnwrap(reg.record(id: "com.example.clock"), "start() discovered the folder")
        XCTAssertTrue(record.isLive && record.isSystem, "a bundled fixture is live")
        XCTAssertEqual(record.title, "Clock")
        XCTAssertEqual(record.version, "1.2.3")
        let launched = await waitFor("launch", in: services)
        XCTAssertTrue(launched, "start() sent system.launch")

        timers.schedule(extID: "com.example.clock", id: "t1", every: false, seconds: 0, handler: "on_timer")
        let fired = await waitFor("timer", in: services)
        XCTAssertTrue(fired, "a fired timer reached the extension through start()'s hook")

        let watched = tempDir("registry-start-watch")
        addTeardownBlock { try? FileManager.default.removeItem(at: watched) }
        ExtensionFSWatch.shared.watch(extensionID: "com.example.clock", path: watched.path, handler: "on_watch")
        defer { ExtensionFSWatch.shared.unwatch(extensionID: "com.example.clock", path: watched.path) }
        var n = 0
        let changed = await waitFor("watch", in: services) {
            n += 1
            try? "\(n)".write(to: watched.appendingPathComponent("f\(n).txt"), atomically: true, encoding: .utf8)
        }
        XCTAssertTrue(changed, "a watched change reached the extension through start()'s hook")
    }

    /// One started registry per process: a second start() throws anotherRegistryRunning, the first keeps the timer
    /// delivery, the second's stop() leaves the first's hooks, and a repeated start() of the first does nothing.
    func testASecondRegistryCannotStartAndTheFirstKeepsDelivery() async throws {
        let first = LaunchRecordingServices(), second = LaunchRecordingServices()
        let timers = TimerScheduler(store: MemoryStore())
        let a = try registry(first), b = try registry(second)
        try start(a, timers)
        XCTAssertNoThrow(try a.start(timers: timers, watch: .shared), "start() again on the started registry does nothing")
        XCTAssertThrowsError(try b.start(timers: timers, watch: .shared)) { error in
            XCTAssertEqual(error as? ExtensionError, .anotherRegistryRunning)
            XCTAssertEqual((error as? ExtensionError)?.errorDescription,
                           "another extension registry is running in this process; stop it first")
        }
        b.stop()
        XCTAssertTrue(b.records.isEmpty, "the refused registry did not discover")
        XCTAssertTrue(ExtensionFSWatch.shared.invoke != nil, "the refused registry's stop() left the first's watch hook")
        XCTAssertTrue(timers.deliver != nil, "the refused registry's stop() left the first's timer hook")

        timers.schedule(extID: "com.example.clock", id: "t2", every: false, seconds: 0, handler: "on_timer")
        let fired = await waitFor("timer", in: first)
        XCTAssertTrue(fired, "the first registry keeps the timer delivery")
        XCTAssertFalse(second.titles.contains("timer"), "the refused registry got nothing")
    }

    /// stop() clears both hooks and frees the slot: another registry starts while the first is still alive. The
    /// first's state is kept (nothing persisted).
    func testStopClearsBothHooksAndFreesTheSlot() async throws {
        let timers = TimerScheduler(store: MemoryStore()), later = TimerScheduler(store: MemoryStore())
        let a = try registry(LaunchRecordingServices()), b = try registry(LaunchRecordingServices())
        try start(a, timers)
        XCTAssertTrue(timers.deliver != nil && ExtensionFSWatch.shared.invoke != nil, "start() set both hooks")
        a.stop()
        XCTAssertTrue(timers.deliver == nil, "stop() cleared the timer hook")
        XCTAssertTrue(ExtensionFSWatch.shared.invoke == nil, "stop() cleared the watch hook")
        XCTAssertTrue(a.record(id: "com.example.clock")?.isLive == true, "stop() keeps the enabled and trusted state")
        XCTAssertNoThrow(try start(b, later), "the slot is free after stop()")
        XCTAssertTrue(later.deliver != nil, "the second registry wired its scheduler")
    }

    // MARK: Source rows

    private static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources", isDirectory: true)

    /// OQ-260: the public init names no default folder, so a host never runs the user's Prosper extensions by
    /// leaving `userDir` out; Prosper passes its own folder.
    func testThePublicInitHasNoFolderDefaultAndProsperPassesItsOwn() throws {
        let core = try String(contentsOf: Self.sources.appendingPathComponent("ProsperExtensions/ExtensionRegistry.swift"),
                              encoding: .utf8)
        let start = try XCTUnwrap(core.range(of: "    public init(\n"), "the guard read the public init")
        let signature = String(core[start.lowerBound...].prefix(400))
        XCTAssertTrue(signature.contains("\n        userDir: URL,\n"), "the init takes userDir with no default")
        XCTAssertFalse(signature.contains("userDir: URL ="), "no default folder")
        let app = try String(contentsOf: Self.sources.appendingPathComponent("ProsperApp/AppDelegate.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("userDir: ExtensionRegistry.defaultUserDir,"), "Prosper names its folder")
    }

    /// Prosper keeps its own launch order and wires delivery through the registry (one copy of the two closures).
    func testAppDelegateWiresDeliveryThroughTheRegistry() throws {
        let app = try String(contentsOf: Self.sources.appendingPathComponent("ProsperApp/AppDelegate.swift"), encoding: .utf8)
        XCTAssertEqual(app.components(separatedBy: "extensions.wireDelivery()").count - 1, 1, "AppDelegate calls wireDelivery once")
        XCTAssertFalse(app.contains("TimerScheduler.shared.deliver ="), "the timer hook lives in the registry")
        XCTAssertFalse(app.contains("ExtensionFSWatch.shared.invoke ="), "the watch hook lives in the registry")
        XCTAssertFalse(app.contains("extensions.start()"), "Prosper does not call start() (its launch order stays)")
    }
}
