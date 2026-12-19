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
        function clock_ping() return "pong" end
        """

    private var savedInvoke: ((String, String, String, FSWatchRun) -> Void)?
    private var started: [ExtensionRegistry] = []
    /// The folder of the last fixture registry() built (a second registry over the same folders reads its state).
    private var lastRoot: URL?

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
    private func registry(_ services: any ExtensionHostServices, id: String = "com.example.clock", host: String = "",
                          lua: String = ExtensionRegistryStartTests.lua) throws -> ExtensionRegistry {
        let root = tempDir("registry-start")
        lastRoot = root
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
        \(host)

        [extension.entry]
        main = "init.lua"

        [[contributes.events]]
        event = "system.launch"
        handler = "on_launch"

        [[contributes.commands]]
        id = "clock.ping"
        title = "Ping"
        description = "Answers pong"
        mode = "no-view"
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try lua.write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        return ExtensionRegistry(systemDir: root.appendingPathComponent("system", isDirectory: true),
                                 userDir: root.appendingPathComponent("user", isDirectory: true),
                                 hostVersion: "2.0.0", defaults: scratchDefaults("registry-start"), services: services)
    }

    private func start(_ registry: ExtensionRegistry, _ timers: TimerScheduler) throws {
        try registry.start(timers: timers, watch: .shared)
        started.append(registry)
    }

    /// Polls `titles` for `title` (a ceiling, not a wait: it returns on the first sight).
    private func waitFor(_ title: String, in services: LaunchRecordingServices, count: Int = 1, seconds: Double = 30,
                         poke: (() -> Void)? = nil) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if services.titles.filter({ $0 == title }).count >= count { return true }
            poke?()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return services.titles.filter { $0 == title }.count >= count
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

    // MARK: #2762: stop() tears down what the extensions started; a restart brings it back

    /// The menu-bar item store as Prosper's services keep it (LiveExtensionHostServices: menubarSet adds,
    /// resetResources removes the extension's items through ExtensionMenuBar.removeAll); a recorder, no status item.
    private final class MenuBarRecordingServices: ExtensionHostServicesForwarding, @unchecked Sendable {
        let base: any ExtensionHostServices
        private let lock = NSLock()
        private var _items: Set<String> = []
        init(_ base: LaunchRecordingServices) { self.base = base }
        var items: Set<String> { lock.withLock { _items } }
        func menubarSet(extensionID: String, id: String, json: String) {
            lock.withLock { _ = _items.insert("\(extensionID)/\(id)") }
        }
        func resetResources(extensionID: String) {
            lock.withLock { _items = _items.filter { !$0.hasPrefix(extensionID + "/") } }
            base.resetResources(extensionID: extensionID)
        }
    }

    /// stop(): the extension's menu-bar items go, its VM goes and is not built again while stopped, and no event is
    /// delivered (its handler would notify). The enabled and trusted state stays.
    func testStopRemovesMenuBarItemsAndBuildsNoVMOrDeliveryWhileStopped() async throws {
        let recorder = LaunchRecordingServices(), services = MenuBarRecordingServices(recorder)
        let timers = TimerScheduler(store: MemoryStore())
        let reg = try registry(services)
        try start(reg, timers)
        let launched = await waitFor("launch", in: recorder)
        XCTAssertTrue(launched)
        services.menubarSet(extensionID: "com.example.clock", id: "clock", json: "{}")   // as its host.menubar.set does
        XCTAssertEqual(services.items, ["com.example.clock/clock"])
        _ = reg.callExtensionString(extensionID: "com.example.clock", function: "on_watch", arg: "")
        XCTAssertTrue(reg.record(id: "com.example.clock")?.runtime != nil, "a main-lane call built the VM")

        reg.stop()
        XCTAssertTrue(reg.isStopped)
        XCTAssertTrue(services.items.isEmpty, "stop() removed the extension's menu-bar items")
        XCTAssertTrue(reg.record(id: "com.example.clock")?.runtime == nil, "stop() dropped the VM")
        XCTAssertTrue(reg.callExtensionString(extensionID: "com.example.clock", function: "on_watch", arg: "") == nil)
        XCTAssertTrue(reg.record(id: "com.example.clock")?.runtime == nil, "no VM is built while stopped")
        await reg.deliverEvent(extensionID: "com.example.clock", handler: "on_timer", payloadJSON: "{}")
        XCTAssertFalse(recorder.titles.contains("timer"), "no event is delivered while stopped")
        XCTAssertTrue(reg.record(id: "com.example.clock")?.isLive == true, "stop() keeps the enabled and trusted state")
    }

    /// The async lane: a host's invokeAsync and callExtensionStringAsync are refused while stopped (nil, as for a
    /// disabled extension) and build no lane VM; after start() the command runs again.
    func testStopRefusesAsyncLaneCallsAndStartRunsThemAgain() async throws {
        let id = "com.example.clock"
        let reg = try registry(LaunchRecordingServices()), timers = TimerScheduler(store: MemoryStore())
        try start(reg, timers)
        let first = await reg.invokeAsync(commandID: "clock.ping", query: "")
        XCTAssertEqual(first, "pong", "a started registry runs the command on the lane")
        XCTAssertTrue(reg.hasLaneVM(id), "the lane VM is built")

        reg.stop()
        XCTAssertFalse(reg.hasLaneVM(id), "stop() dropped the lane VM")
        let refused = await reg.invokeAsync(commandID: "clock.ping", query: "")
        XCTAssertTrue(refused == nil, "invokeAsync is refused while stopped")
        let refusedCall = await reg.callExtensionStringAsync(extensionID: id, function: "clock_ping", args: [""])
        XCTAssertTrue(refusedCall == nil, "callExtensionStringAsync is refused while stopped")
        XCTAssertFalse(reg.hasLaneVM(id), "no lane VM is built while stopped")

        try start(reg, timers)
        let again = await reg.invokeAsync(commandID: "clock.ping", query: "")
        XCTAssertEqual(again, "pong", "start() runs the command again")
    }

    /// The event-tap VM (EventTapHost's resident one): after stop() the re-probe that resetResources runs in Prosper
    /// (refreshIfDeclares) drops the gates and builds no VM, a keystroke dispatch builds none either, and a start()
    /// serves the tap again. EventTapHost.shared is pointed at a scratch registry and given back; no CGEventTap exists
    /// here (onActiveChanged, which reconciles the real tap, is nil for the row).
    func testStopEndsTheEventTapVMAndStartServesItAgain() async throws {
        let tap = EventTapHost.shared
        let savedRegistry = tap.registry, savedActive = tap.onActiveChanged
        tap.onActiveChanged = nil
        let emptyRoot = tempDir("registry-start-empty")
        addTeardownBlock { try? FileManager.default.removeItem(at: emptyRoot) }
        let empty = ExtensionRegistry(systemDir: emptyRoot.appendingPathComponent("system", isDirectory: true),
                                      userDir: emptyRoot.appendingPathComponent("user", isDirectory: true),
                                      hostVersion: "2.0.0", defaults: scratchDefaults("registry-start-empty"))
        defer {
            tap.registry = empty; tap.refresh()   // no declaring extension: the gates drop, whatever the row left
            tap.registry = savedRegistry; tap.onActiveChanged = savedActive
        }
        let id = "com.example.taps"
        let reg = try registry(LaunchRecordingServices(), id: id, host: "event_taps = true", lua: """
            function on_launch() end
            function hs_eventtap_probe() return "keyDown" end
            function hs_eventtap_dispatch() return "false" end
            """)
        let timers = TimerScheduler(store: MemoryStore())
        try start(reg, timers)
        tap.registry = reg
        tap.refresh()
        XCTAssertTrue(tap.wantsKeyDown, "the probe found a running keyDown tap")
        XCTAssertTrue(reg.record(id: id)?.runtime != nil, "the event-tap VM is resident")

        reg.stop()
        tap.refreshIfDeclares(extensionID: id)
        XCTAssertFalse(tap.isActive, "the stopped registry serves no tap")
        XCTAssertFalse(tap.handleKeyDown(keyCode: 0, cmd: false, alt: false, ctrl: false, shift: false, fn: false))
        XCTAssertTrue(reg.record(id: id)?.runtime == nil, "no event-tap VM is built while stopped")

        try start(reg, timers)
        tap.refresh()
        XCTAssertTrue(tap.wantsKeyDown, "start() serves the tap again")
        XCTAssertTrue(reg.record(id: id)?.runtime != nil)
    }

    /// Resident helpers: a stopped registry wants none, so the reconcile Prosper runs on the change stop() sends
    /// (ExtensionXPCService.refresh) stops the running one with reason quit; a start() wants it again. The supervisor
    /// is HelperRig's (a fake launcher: no process is started); the grant and identity stay through the stop.
    func testStopWantsNoHelperAndStartWantsItAgain() async throws {
        let rig = try HelperRig(self)
        let reg = try registry(LaunchRecordingServices())
        let timers = TimerScheduler(store: MemoryStore())
        try start(reg, timers)
        let d = scratchDefaults("registry-start-helper")
        reg.grantStore = ExtensionGrantStore(defaults: d, center: NotificationCenter())
        let ids = ModeBIdentityStore(store: d, center: NotificationCenter())
        var identity = HelperRig.pinned
        identity.native = ModeBNativeManifest(title: "Board", grantNames: ["system.helper"], apiLevel: 2, trusted: true,
                                              helper: HelperRig.rel, appPath: rig.app.path)
        ids.set(identity, for: HelperRig.ext)
        let holder = try XCTUnwrap(reg.nativeOnlyRecords(ids).first?.holder)
        XCTAssertTrue(reg.grantStore.setGrant(holder, .systemHelper, true))
        XCTAssertEqual(reg.helperSpecs(ids).count, 1, "a started registry wants the helper")
        rig.reconcile([rig.spec()]) { _ in .disable }
        XCTAssertTrue(rig.supervisor.state(HelperRig.ext) != nil && rig.supervisor.state(HelperRig.ext) != .stopped(.quit))

        reg.stop()
        XCTAssertTrue(reg.helperSpecs(ids).isEmpty, "a stopped registry wants no helper")
        rig.reconcile(reg.helperSpecs(ids)) { reg.helperStopReason($0, ids) }
        XCTAssertEqual(rig.supervisor.state(HelperRig.ext), .stopped(.quit), "the helper stopped with the registry")
        XCTAssertTrue(rig.supervisor.pid(HelperRig.ext) == nil)
        XCTAssertTrue(reg.grantStore.isGranted(holder, .systemHelper), "stop() keeps the grant")

        try start(reg, timers)
        XCTAssertEqual(reg.helperSpecs(ids).count, 1, "start() wants the helper again")
    }

    /// Persisted state survives stop(): enabled and trusted (a fresh registry over the same folders and store reads
    /// them), and a stored timer stays scheduled. A start() of the same registry wires delivery again: the launch is
    /// sent a second time and a fired timer reaches the extension.
    func testStopKeepsPersistedStateAndARestartRestoresDelivery() async throws {
        let services = LaunchRecordingServices(), timers = TimerScheduler(store: MemoryStore())
        let reg = try registry(services)
        try start(reg, timers)
        let launched = await waitFor("launch", in: services)
        XCTAssertTrue(launched)
        timers.schedule(extID: "com.example.clock", id: "later", every: false, seconds: 3_600, handler: "on_timer")
        defer { timers.cancelAll(extID: "com.example.clock") }
        XCTAssertTrue(timers.isScheduled(extID: "com.example.clock", id: "later"))

        reg.stop()
        XCTAssertTrue(timers.isScheduled(extID: "com.example.clock", id: "later"), "stop() keeps the stored timer")
        let root = try XCTUnwrap(lastRoot)
        let again = ExtensionRegistry(systemDir: root.appendingPathComponent("system", isDirectory: true),
                                      userDir: root.appendingPathComponent("user", isDirectory: true), hostVersion: "2.0.0",
                                      defaults: reg.defaults, services: LaunchRecordingServices())
        again.discover()
        XCTAssertTrue(again.record(id: "com.example.clock")?.isLive == true, "the stored enabled and trusted state stays")

        try start(reg, timers)
        XCTAssertFalse(reg.isStopped)
        let relaunched = await waitFor("launch", in: services, count: 2)
        XCTAssertTrue(relaunched, "the restart sent system.launch again")
        timers.schedule(extID: "com.example.clock", id: "now", every: false, seconds: 0, handler: "on_timer")
        let fired = await waitFor("timer", in: services)
        XCTAssertTrue(fired, "a fired timer reaches the restarted registry")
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
