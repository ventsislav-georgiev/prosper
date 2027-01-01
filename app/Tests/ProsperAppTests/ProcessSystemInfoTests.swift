import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3100: a made-up Mac for the history; a tick is what `tick` says.
final class FakeMac: @unchecked Sendable {
    var starts = 0, stops = 0
    var system = 0.1, user = 0.2, used: UInt64 = 9 << 30, swap: UInt64 = 0, read = 2_000_000.0, written = 500_000.0
    var fails = false
    private struct Broken: Error {}
    private var fire: (@Sendable () -> Void)?, queue: DispatchQueue?
    private var steady = 100.0, wall = Date(timeIntervalSince1970: 1_000_000)

    func history() -> MacHistory {
        MacHistory(ticks: { queue, fire in
            self.starts += 1
            (self.queue, self.fire) = (queue, fire)
            return { self.stops += 1; self.fire = nil }
        }, watch: { changed in
            self.watches += 1
            self.changed = changed
            return { self.unwatches += 1; self.changed = nil }
        }, clock: { (self.steady, self.wall) }, readers: {
            MacReaders(cpu: {
                if self.fails { throw Broken() }
                return CPUSample(total: self.system + self.user, performance: 0, efficiency: 0, system: self.system, user: self.user,
                                 idle: 1 - self.system - self.user, perCore: self.cores, isLoadKnown: self.isLoadKnown, kinds: self.kinds,
                                 perCoreSystem: self.coreSystem ?? self.cores.map { $0 / 4 })
            }, memory: {
                if self.fails { throw Broken() }
                return FakeMac.memory(used: self.used, swap: self.swap)
            }, disk: {
                if self.fails { throw Broken() }
                return DiskSample(readBytesPerSec: self.read, writeBytesPerSec: self.written, totalRead: 0, totalWritten: 0, volumes: [], disks: self.disks)
            }, network: {
                self.networkReads += 1
                if self.fails || self.networkFails { throw Broken() }
                return NetworkSample(uploadBytesPerSec: self.sent, downloadBytesPerSec: self.received, totalUploaded: 9 << 20, totalDownloaded: 5 << 30,
                                     adapters: self.adapters)
            }, gpu: {
                self.gpuReads += 1
                if self.fails || !self.hasGPU { throw Broken() }
                return self.gpu
            }, power: {
                self.powerReads += 1
                self.during?()
                if self.fails || !self.hasPower { throw Broken() }
                return self.power
            }, battery: {
                self.batteryReads += 1
                if self.fails || !self.hasBattery { throw Broken() }
                return self.battery
            }, heat: { all, isNew in
                self.heatReads.append((all, isNew))
                if self.fails || !self.hasHeat { throw Broken() }
                return self.heat
            })
        })
    }
    // #3429
    var disks: [DiskTimes] = []
    // #3138: as the reader gives them, the cores that save power first
    var cores: [Double] = (0..<12).map { Double($0) / 20 }, isLoadKnown = true
    /// #3141: nil: a quarter of each.
    var coreSystem: [Double]?
    var kinds: [CPUCoreKind?] = CPUReader.kinds(count: 12, performance: 8, efficiency: 4, eFirst: true)
    // #3137
    var received = 3_000_000.0, sent = 250_000.0, networkFails = false, hasGPU = true, networkReads = 0, gpuReads = 0
    var gpu = GPUSample(utilization: 0.4, name: "Example M9 Pro", usedMemory: 2 << 30, renderUtil: 0.35, tilerUtil: 0.1, coreCount: 20, allocatedMemory: 5 << 30)
    var adapters = [NetworkAdapter(name: "utun4", receive: 0, send: 0, received: 2 << 20, sent: 1 << 20),
                    NetworkAdapter(name: "en5", hasMoved: false),
                    NetworkAdapter(name: "en0", receive: 3_000_000, send: 250_000, received: 5 << 30, sent: 8 << 20)]
    // #3142
    var hasPower = false, power = FakeMac.power(8, 4.2, 0.5, 1.5), powerReads = 0, during: (() -> Void)?
    var hasBattery = false, battery = FakeMac.battery(), batteryReads = 0
    // #3143
    var hasHeat = false, heat = FakeMac.heat(), heatReads: [(all: Bool, isNew: Bool)] = []
    var watches = 0, unwatches = 0, changed: (@Sendable () -> Void)?
    /// The Mac is plugged in or unplugged; back when the history has seen it.
    func powerChanges() {
        changed?()
        queue?.sync {}
    }
    /// 28 sensors, as an M4 Pro names them. The first of each part is the hottest.
    static func heat(cpu: Double = 58, gpu: Double = 51, fans: [Double] = [1_371, 1_462]) -> MacHeat {
        func some(_ name: String, _ count: Int, _ top: Double) -> [TempSensor] { (0..<count).map { TempSensor(name: "\(name) \($0 + 1)", celsius: top - Double($0) * 0.7) } }
        let rest = [("Airflow left", 45.6), ("Airflow right", 45), ("NAND", 32.8), ("Battery 1", 30.4), ("Battery 2", 31.1), ("Airport", 47.4)]
        return MacHeat(sensors: some("CPU efficiency core", 4, cpu - 2) + some("CPU performance core", 8, cpu) + some("GPU", 8, gpu) + some("Memory", 2, 44)
                       + rest.map { TempSensor(name: $0.0, celsius: $0.1) },
                       fans: fans.enumerated().map { FanSpeed(id: $0.offset, rpm: $0.element, lowest: 1_350, highest: 5_777) })
    }
    /// As the reader answers: 0 of the processor and of the memory is a counter that stands still.
    static func power(_ cpu: Double, _ gpu: Double, _ neural: Double, _ memory: Double = 0, whole: Double? = nil, adapter: Double? = nil) -> PowerSample {
        PowerSample(cpuWatts: cpu > 0 ? cpu : nil, gpuWatts: gpu, aneWatts: cpu > 0 ? neural : nil, dramWatts: memory > 0 ? memory : nil,
                    wholeMacWatts: whole, adapterWatts: adapter)
    }
    static func battery(_ charge: Double = 0.84, watts: Double = -15, isPluggedIn: Bool = false, left: Int = 192, full: Int = -1, adapter: Double = 0) -> BatterySample {
        BatterySample(charge: charge, isCharging: watts > 0, isPluggedIn: isPluggedIn, timeToEmpty: left, timeToFull: full, cycleCount: 1_123, health: 0.91,
                      powerWatts: watts, temperature: 30.46, voltage: 12, amperage: watts / 12, currentCapacity: 5_000, maxCapacity: 6_068,
                      adapterWatts: adapter, designCapacity: 6_669)
    }
    static let links = ["en0": NetworkLink(name: "Wi-Fi", isConnected: true, speed: 866_700_000), "en5": NetworkLink(name: "Ethernet", isConnected: false),
                        "utun4": NetworkLink(isConnected: true)]
    func tick(after seconds: Double = 1) {
        steady += seconds
        wall += seconds
        if let fire { queue?.sync(execute: fire) }
    }

    static func memory(used: UInt64 = 9 << 30, swap: UInt64 = 0, level: Int = 1) -> MemorySample {
        MemorySample(total: 16 << 30, used: used, app: used / 9 * 5, wired: used / 9 * 2, compressed: used / 9 * 2, free: 16 << 30 - used, pressure: 0.5,
                     swapUsed: swap, cached: 3 << 30, swapTotal: 2 << 30, pressureLevel: level)
    }
    static let machine = SystemMachine(chip: "Example M9 Pro", cores: 12, performance: 8, efficiency: 4, logical: 12, memory: Double(16 << 30))
}

/// What a page asks for, and how often.
final class FakeDetail: @unchecked Sendable {
    private let lock = NSLock()
    static let speed = CPUSpeed(performance: .init(now: 3.92, top: 4.51), efficiency: .init(now: 2.1, top: 2.75))
    private var _asked: [SystemNeed] = [], _held = false
    var asked: [SystemNeed] { lock.withLock { _asked } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    func read(_ need: SystemNeed) -> SystemDetail {
        lock.withLock { _asked.append(need) }
        while held { usleep(1_000) }
        switch need {
        case .load: return SystemDetail(load: [2.31, 1.98, 1.75], uptime: 273_906, processes: 612, speed: FakeDetail.speed)
        case .memory: return SystemDetail(memory: FakeMac.memory())
        case .links: return SystemDetail(links: FakeMac.links)
        }
    }
}

/// #3100: the window System Information. None is shown, no saved frame is touched, nothing of this Mac is read.
@MainActor
final class ProcessSystemInfoTests: XCTestCase {
    @MainActor private final class Rig {
        let mac = FakeMac(), detail = FakeDetail(), history: MacHistory, main = ProcessInspectorWindow(), feed = ProcessFeed([fakeProcess(1)])
        var system: SystemInfoWindow { main.system }
        var presented: [NSWindow] = [], frames = 0, covered = false, kept: [String] = [], page = "", onTop = false
        var model: SystemInfoModel? { system.model }
        var window: SystemInfoNSWindow? { system.window }

        init() {
            history = mac.history()
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            main.makeModel = { [unowned self] in feed.model() }
            system.present = { [unowned self] in presented.append($0) }
            system.rememberFrame = { [unowned self] _ in frames += 1 }
            system.isCovered = { [unowned self] _ in covered }
            system.isOnTop = { [unowned self] in onTop }
            system.makeModel = { [unowned self] in
                let detail = detail
                return SystemInfoModel(history: history, machine: FakeMac.machine, read: { detail.read($0) }, page: page,
                                       keep: { [weak self] in self?.kept.append($0) })
            }
            main.extLive = true
        }
        func settle() async {
            for _ in 0..<6 {
                window?.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        func tick(_ times: Int = 1) async {
            for _ in 0..<times { mac.tick() }
            let taken = history.samples().taken
            await eventually("told") { model == nil || model?.isCovered == true || model?.reading.taken == taken }
            await settle()
        }
        func tell(_ name: Notification.Name) {
            guard let window else { return }
            NotificationCenter.default.post(name: name, object: window)
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window?.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { $0 is V || !$0.subviews.isEmpty ? views(type, in: $0) : [] }
        }
        var focus: String? { (window?.firstResponder as? any SystemStop)?.name }
    }

    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.detail.held = false; r.main.extLive = false }
        return r
    }
    private func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], held: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code))
    }

    // MARK: opening

    func testOpenedTwiceIsOneWindowAndAPageTurnsIt() throws {
        let r = rig()
        XCTAssertTrue(r.system.open())
        let window = try XCTUnwrap(r.window)
        XCTAssertEqual(window.title, "System Information")
        XCTAssertEqual(window.contentMinSize, SystemInfoWindow.contentMinSize(scale: ThemeRuntime.scale))
        XCTAssertTrue(r.model?.page == nil, "the summary first")
        XCTAssertTrue(r.system.open("Memory"))
        XCTAssertTrue(r.window === window)
        XCTAssertEqual(r.model?.page, "Memory")
        XCTAssertTrue(r.system.open())
        XCTAssertEqual(r.model?.page, "Memory", "without a page it stays where it is")
        XCTAssertEqual(r.presented.count, 3)
        XCTAssertEqual(r.frames, 1)
        XCTAssertEqual(r.kept, ["Memory"])
        XCTAssertTrue(r.system.open("from-the-future"))
        XCTAssertTrue(r.model?.page == nil)
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, SystemInfoWindow.contentMinSize(scale: 1.5))
    }

    func testOffItOpensNothingAndTurnedOffItCloses() {
        let r = rig()
        r.system.open("CPU")
        r.main.extLive = false
        XCTAssertTrue(r.window == nil && r.model == nil)
        XCTAssertEqual([r.mac.starts, r.mac.stops], [1, 1])
        XCTAssertFalse(r.system.open())
        XCTAssertTrue(r.window == nil)
        r.main.extLive = true
        XCTAssertTrue(r.system.open())
        XCTAssertEqual([r.mac.starts, r.mac.stops], [2, 1], "and holds the history again")
    }

    func testThePageIsKeptByName() {
        let key = "processInspectorSystemPage", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for (stored, page) in [(nil, nil), (5, nil), ("from-the-future", nil), ("Disk", "Disk")] as [(Any?, String?)] {
            Preferences.defaults.set(stored, forKey: key)
            XCTAssertEqual(SystemInfoWindow().makeModel().page, page)       // never started: it reads nothing
        }
        let model = SystemInfoWindow().makeModel()
        model.turn(to: "CPU")
        XCTAssertEqual(Preferences.processInspectorSystemPage, "CPU")
        model.turn(to: nil)
        XCTAssertEqual(Preferences.processInspectorSystemPage, "")
        XCTAssertTrue(ProcessInspectorWindow.shared.history === MacHistory.shared)
    }

    func testEachWayFromTheMainWindow() async throws {
        let r = rig()
        r.main.show()
        let main = try XCTUnwrap(r.main.window), model = try XCTUnwrap(r.main.model)
        await eventually("first") { r.feed.waits.count == 1 }
        for _ in 0..<6 { main.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(main.performKeyEquivalent(with: try key(34, "i", .command)))
        _ = main.performKeyEquivalent(with: try key(34, "c", .command))   // the list's Copy when it has the keys (#3229); no row is chosen
        XCTAssertEqual(r.presented.count, 1, "Command-C on Dvorak")
        XCTAssertTrue(main.performKeyEquivalent(with: try key(34, "i", .command, held: true)))
        XCTAssertEqual(r.presented.count, 1, "a held key opens it once")
        let button = r.views(ProcessStripView.self, in: main.contentView).flatMap(\.buttons).first { $0.title == "System Information" }
        try XCTUnwrap(button).performClick(nil)
        XCTAssertEqual(r.presented.count, 2)
        for (id, page) in [("cpu", "CPU"), ("used", "Memory"), ("cpu", "CPU"), ("free", "Memory")] {
            SystemField(field: .init(id: id, text: "", tip: ""), model: model) { Text("") }.press()
            XCTAssertEqual(r.model?.page, page, id)
        }
        XCTAssertEqual(r.presented.count, 6)
        XCTAssertTrue(SystemField(field: .init(id: "count", text: "", tip: ""), model: model) { Text("") }.page == nil)
        model.choice.openChooser()
        ProcessCommand.systemInfo("CPU").run(in: model)
        XCTAssertEqual(r.presented.count, 6, "nothing under a panel")
        model.choice.close()
        r.main.window?.close()
        XCTAssertTrue(r.window != nil, "it stays without the main window")
    }

    func testItFollowsKeepOnTop() throws {
        let r = rig()
        r.onTop = true
        r.system.open()
        XCTAssertEqual(r.window?.level, .floating)
        r.main.show()
        XCTAssertEqual(r.window?.level, .normal, "the main window's own word")
        r.main.model?.frame.change { $0.isOnTop = true }
        XCTAssertEqual(r.window?.level, .floating)
    }

    // MARK: keys

    /// #3137: a table longer than its room.
    func testPageKeysMoveTheTableOfAdapters() async throws {
        let r = rig()
        r.mac.adapters = (0..<12).map { NetworkAdapter(name: "en\($0)", receive: 0, send: 0, received: 1, sent: 1) }
        r.page = "Network"
        r.system.open()
        await r.tick(2)
        await eventually("the links") { r.model?.reading.detail.links != nil }
        await r.settle()
        let window = try XCTUnwrap(r.window), scroll = try XCTUnwrap(r.views(NSScrollView.self).first), clip = scroll.contentView
        let page = clip.bounds.height, end = (scroll.documentView?.frame.height ?? 0) - page
        XCTAssertGreaterThan(end, page, "two pages and more")
        for (code, wanted) in [(121, page), (116, 0), (116, 0), (119, end), (121, end), (115, 0)] as [(UInt16, CGFloat)] {
            window.sendEvent(try key(code, ""))
            XCTAssertEqual(clip.bounds.minY, wanted, accuracy: 0.5, "key \(code)")
        }
        r.model?.turn(to: "CPU")
        await r.settle()
        XCTAssertTrue(r.views(NSScrollView.self).isEmpty)
        window.sendEvent(try key(121, ""))      // nothing to move
        XCTAssertEqual(r.model?.page, "CPU")
    }

    /// #3137
    func testClosedWhileTheLinksAreRead() async throws {
        let r = rig()
        r.page = "Network"
        r.detail.held = true
        r.system.open()
        await r.tick()
        await eventually("asked") { r.detail.asked == [.links] }
        let model = try XCTUnwrap(r.model)
        r.window?.close()
        r.detail.held = false
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(model.reading.detail.links)
        XCTAssertNil(r.model)
        XCTAssertEqual(r.detail.asked, [.links])
    }

    func testKeysOpenGoBackAndMove() async throws {
        let r = rig()
        r.system.open()
        await r.tick(2)
        let window = try XCTUnwrap(r.window)
        func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) async throws {
            let event = try key(code, text, flags)
            if code == 36 || code == 49 { window.firstResponder?.keyDown(with: event) } else { window.sendEvent(event) }
            await r.settle()
        }
        XCTAssertEqual(r.views(SystemGraphView.self).map(\.name), ["CPU", "Memory", "Disk", "Network", "GPU"])
        try await press(125, "")
        XCTAssertEqual(r.focus, "CPU", "first the first")
        try await press(125, "")
        XCTAssertEqual(r.focus, "Memory")
        try await press(36, "\r")
        XCTAssertEqual(r.model?.page, "Memory")
        XCTAssertEqual(r.focus, "Memory", "the keys go on in its row")
        XCTAssertEqual(r.views(SystemRowView.self).map(\.name), ["CPU", "Memory", "Disk", "Network", "GPU", "Back"])
        for _ in 0..<5 { try await press(125, "") }
        XCTAssertEqual(r.focus, "Back", "it stops at the end")
        try await press(48, "\t")
        XCTAssertEqual((window.firstResponder as? ProcessGraphView)?.data.title, "Memory", "then the page's graphs")
        try await press(48, "\t")
        XCTAssertEqual((window.firstResponder as? ProcessGraphView)?.data.title, "Swap used")
        try await press(48, "\t")
        XCTAssertEqual(r.focus, "CPU", "and round")
        try await press(48, "\u{19}", .shift)
        XCTAssertEqual((window.firstResponder as? ProcessGraphView)?.data.title, "Swap used")
        try await press(51, "\u{7F}")
        XCTAssertTrue(r.model?.page == nil)
        XCTAssertEqual(r.focus, "Memory", "back at the graph it came from")
        try await press(20, "3")
        XCTAssertEqual(r.model?.page, "Disk")
        try await press(26, "7")
        XCTAssertEqual(r.model?.page, "Disk", "no seventh section")
        try await press(18, "&")
        XCTAssertEqual(r.model?.page, "CPU", "a keyboard whose digits need Shift")
        XCTAssertTrue(window.performKeyEquivalent(with: try key(33, "[", .command)))
        XCTAssertTrue(r.model?.page == nil)
        XCTAssertFalse(window.performKeyEquivalent(with: try key(33, "[", .command)), "nothing to go back to")
        await r.settle()
        try await press(49, " ")
        XCTAssertEqual(r.model?.page, "CPU", "Space on the graph it went back to")
        for _ in 0..<5 { try await press(125, "") }
        try await press(49, " ")
        XCTAssertTrue(r.model?.page == nil, "Space on Back")
    }

    func testAClickOpensAndEscapeAndCommandWClose() async throws {
        let r = rig()
        for (event, isEquivalent) in [(try key(53, "\u{1B}"), false), (try key(13, "w", .command), true)] {
            r.system.open()
            r.model?.turn(to: nil)
            await r.settle()
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            // #3147: when it is let go: before that it may still become a drag.
            func press(_ view: NSView?) {
                let before = r.model?.page
                view?.mouseDown(with: click)
                XCTAssertEqual(r.model?.page, before)
                view?.mouseUp(with: click)
            }
            press(r.views(SystemGraphView.self).first { $0.name == "Disk" })
            XCTAssertEqual(r.model?.page, "Disk")
            await r.settle()
            let row = try XCTUnwrap(r.views(SystemRowView.self).first), graph = try XCTUnwrap(row.graph)
            let middle = row.superview?.convert(NSPoint(x: graph.bounds.midX, y: graph.bounds.midY), from: graph) ?? .zero
            XCTAssertTrue(row.hitTest(middle) === row, "the small graph takes no click for itself")
            press(row)
            XCTAssertEqual(r.model?.page, "CPU")
            press(r.views(SystemRowView.self).last)
            XCTAssertTrue(r.model?.page == nil)
            if isEquivalent { XCTAssertEqual(r.window?.performKeyEquivalent(with: event), true) } else { r.window?.sendEvent(event) }
            XCTAssertTrue(r.window == nil)
        }
        XCTAssertEqual([r.mac.starts, r.mac.stops], [2, 2])
    }

    // MARK: the history

    func testItHoldsTheHistoryOnlyWhileItCanBeSeen() async throws {
        let r = rig()
        r.system.open("CPU")
        await r.tick(2)
        XCTAssertEqual([r.mac.starts, r.mac.stops], [1, 0])
        r.system.open()
        XCTAssertEqual(r.mac.starts, 1, "asked for again it holds it once")
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification] {
            let stops = r.mac.stops, asked = r.detail.asked.count
            r.covered = true
            r.tell(name)
            r.tell(name)
            XCTAssertEqual(r.mac.stops, stops + 1)
            XCTAssertTrue(r.model?.reading.detail == SystemDetail(), "what was read is no longer of now")
            let taken = r.model?.reading.taken
            await r.tick(3)
            XCTAssertEqual(r.model?.reading.taken, taken)
            XCTAssertEqual(r.detail.asked.count, asked)
            r.covered = false
            r.tell(name == NSWindow.didMiniaturizeNotification ? NSWindow.didDeminiaturizeNotification : name)
            XCTAssertEqual(r.mac.starts, stops + 2)
            await r.tick(2)
            XCTAssertTrue(r.model?.reading.newest?.cpuUser != nil, "and goes on")
        }
        weak var model = r.model
        r.window?.close()
        XCTAssertEqual(r.mac.starts, r.mac.stops)
        await eventually("nothing is left") { model == nil }
    }

    func testTheMainWindowAndThisOneHoldForThemselves() async throws {
        let r = rig()
        r.main.history = r.history
        r.main.show()
        XCTAssertEqual([r.mac.starts, r.mac.stops], [1, 0])
        for _ in 0..<5 { r.mac.tick() }
        r.system.open()
        XCTAssertEqual(r.model?.reading.samples.count, 5, "full at once")
        XCTAssertEqual(r.mac.starts, 1)
        r.main.isCovered = { _ in true }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.main.window)
        XCTAssertEqual(r.mac.stops, 0)
        r.window?.close()
        XCTAssertEqual(r.mac.stops, 1)
        r.main.isCovered = { _ in false }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.main.window)
        XCTAssertEqual([r.mac.starts, r.mac.stops], [2, 1])
        r.main.window?.close()
        XCTAssertEqual([r.mac.starts, r.mac.stops], [2, 2])
    }

    func testOnlyTheOpenPageIsReadAndOncePerSample() async throws {
        let r = rig()
        r.system.open()
        await r.tick(3)
        r.model?.turn(to: "Disk")
        await r.tick()
        XCTAssertEqual(r.detail.asked.count, 0)
        r.model?.turn(to: "CPU")
        await eventually("read at once") { r.model?.reading.detail.processes == 612 }
        await r.tick()
        await eventually("and with the sample") { r.detail.asked.count == 2 }
        r.detail.held = true
        await r.tick()
        await eventually("reading") { r.detail.asked.count == 3 }
        await r.tick(2)
        r.model?.turn(to: "Memory")
        XCTAssertEqual(r.detail.asked.count, 3, "one at a time")
        r.detail.held = false
        await eventually("the page's own") { r.model?.reading.detail.memory != nil }
        XCTAssertTrue(r.model?.reading.detail.processes == nil, "the other page's answer is dropped")
        XCTAssertEqual(r.detail.asked, [.load, .load, .load, .memory])
    }

    func testClosedDuringAReading() async throws {
        let r = rig()
        r.detail.held = true
        r.system.open("Memory")
        await eventually("reading") { r.detail.asked.count == 1 }
        weak var weakModel = r.model
        var model = r.model
        r.window?.close()
        r.detail.held = false
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(model?.reading.detail == SystemDetail())
        XCTAssertEqual(r.detail.asked.count, 1)
        model = nil
        await eventually("nothing is left") { weakModel == nil }
    }

    // MARK: numbers

    private func value(_ groups: [SystemFigures], _ name: String) -> String? { groups.flatMap(\.rows).first { $0.name == name }?.value }

    func testTheValuesAreThoseOfTheNewestSample() async throws {
        let r = rig(), dash = ProcessCellContent.dash
        r.system.open()
        await r.settle()
        var reading: SystemReading { r.model?.reading ?? SystemReading() }
        func texts() -> [[String]] { r.views(SystemGraphView.self).prefix(3).map(\.lines) }
        XCTAssertEqual(texts(), [[dash], [dash, "\(dash) / 16 GB"], ["R: \(dash)", "W: \(dash)"]], "no sample yet")
        await r.tick(2)
        XCTAssertEqual(texts(), [["30.0%"], ["56.2%", "9.0 GB / 16 GB"], ["R: 2.0 MB/s", "W: 500 KB/s"]])
        (r.mac.system, r.mac.user, r.mac.used, r.mac.read) = (0.25, 0.5, 12 << 30, 7_000_000)
        await r.tick()
        XCTAssertEqual(texts(), [["75.0%"], ["75.0%", "12.0 GB / 16 GB"], ["R: 7.0 MB/s", "W: 500 KB/s"]])
        for (section, graph) in zip(SystemSection.all, r.views(SystemGraphView.self)) {
            XCTAssertEqual(graph.data.samples.last, section.series(reading).samples.last)
            XCTAssertEqual(graph.data.newest, reading.taken)
        }
        XCTAssertEqual(SystemSection.cpu.series(reading).samples.last?.second, 0.5)
        XCTAssertEqual(SystemSection.memory.series(reading).samples.last?.first, Double(12 << 30))
        let cpu = SystemFigures.cpu(reading)
        XCTAssertEqual([value(cpu, "System"), value(cpu, "User"), value(cpu, "Idle")], ["25.0%", "50.0%", "25.0%"])
        XCTAssertEqual(value(SystemFigures.disk(reading), "Read"), "7.0 MB/s")
        r.mac.fails = true
        await r.tick()
        XCTAssertEqual(texts(), [[dash], [dash, "\(dash) / 16 GB"], ["R: \(dash)", "W: \(dash)"]], "a gap is no 0")
        XCTAssertEqual(value(SystemFigures.cpu(reading), "Idle"), dash)
        XCTAssertEqual(value(SystemFigures.memory(reading), "Swap used"), dash)
    }

    func testWhatIsNotKnownIsADashOrLeftOut() {
        let dash = ProcessCellContent.dash
        var reading = SystemReading(machine: FakeMac.machine)
        func rows(_ title: String) -> [String] { SystemFigures.cpu(reading).first { $0.title == title }?.rows.map(\.name) ?? [] }
        XCTAssertEqual(SystemFigures.cpu(reading).prefix(2).flatMap(\.rows).map(\.value), Array(repeating: dash, count: 7))
        XCTAssertEqual(rows("Topology"), ["Performance", "Efficiency", "Logical"])
        reading.machine.efficiency = 0
        XCTAssertEqual(rows("Topology"), ["Performance", "Logical"], "one kind of core")
        reading.machine.performance = 0
        XCTAssertEqual(rows("Topology"), ["Cores", "Logical"], "a Mac that names no kinds")
        reading.detail = SystemDetail(load: [2.314, 1.98, 1.75], uptime: 273_906, processes: 1_612)
        let cpu = SystemFigures.cpu(reading)
        XCTAssertEqual([value(cpu, "Load"), value(cpu, "Uptime"), value(cpu, "Processes")], ["2.31 1.98 1.75", "3 d 04:05:06", 1_612.formatted()])
        XCTAssertEqual(SystemText.uptime(59), "00:00:59")

        XCTAssertEqual(SystemFigures.memory(reading).flatMap(\.rows).map(\.value), Array(repeating: dash, count: 9))
        reading.samples = [MacSample(time: Date(timeIntervalSince1970: 0), memoryUsed: 9 * 1_073_741_824, swapUsed: 0)]
        reading.detail.memory = FakeMac.memory(level: 2)
        reading.latest.swapTotal = 2 * 1_073_741_824
        XCTAssertEqual(SystemFigures.memory(reading).flatMap(\.rows).map(\.value),
                       ["9.0 GB", "7.0 GB", "3.0 GB", "5.0 GB", "2.0 GB", "2.0 GB", "0 KB", "2 GB", "Warning"], "a swap of 0 is a 0")
        reading.detail.memory = FakeMac.memory(level: 0)
        XCTAssertEqual(value(SystemFigures.memory(reading), "Pressure"), dash, "the kernel did not say")
        reading.machine.memory = 0
        XCTAssertEqual(SystemSection.memory.values(reading), [dash, "9.0 GB"])
        XCTAssertEqual([SystemText.size(16 * 1_073_741_824), SystemText.size(7.5 * 1_073_741_824)], ["16 GB", "7.5 GB"])
    }

    func testTheBytesSinceTheGraphsBegin() {
        func sample(_ time: Double, _ rate: Double?) -> MacSample { MacSample(time: Date(timeIntervalSince1970: time), diskRead: rate) }
        var reading = SystemReading()
        XCTAssertTrue(reading.moved(\.diskRead) == nil)
        reading.samples = [sample(0, nil), sample(1, nil)]
        XCTAssertTrue(reading.moved(\.diskRead) == nil, "no rate is known")
        reading.samples = [sample(0, 900), sample(1, 100), sample(3, 50), sample(900, 5), sample(900, 7), sample(901, 10), sample(902, .nan)]
        XCTAssertEqual(reading.moved(\.diskRead), 210, "the first one's second is before the graph")
    }

    func testTheBarKeepsThinPartsInSight() {
        let widths = SystemMemoryBar.widths([97, 1, 0, 2], room: 200)
        XCTAssertEqual(widths.reduce(0, +), 200, accuracy: 0.001)
        XCTAssertEqual(Array(widths.dropFirst()), [6, 0, 6])
        XCTAssertEqual(SystemMemoryBar.widths([1, 1], room: 100), [50, 50])
        for (parts, room) in [([], 100), ([0, 0], 100), ([.nan, -1], 100), ([1, 1], 10), ([1], 0)] as [([Double], CGFloat)] {
            XCTAssertEqual(SystemMemoryBar.widths(parts, room: room), parts.map { _ in 0 })
        }
    }

    // MARK: look

    func testTheFadeCoversTheLeftEndAndThePeakStandsOffIt() throws {
        func graph(_ fade: CGFloat) -> ProcessGraphData {
            ProcessGraphData(title: "CPU", first: .init(name: "System", color: .cpuSystem), samples: (0..<100).map {
                ProcessGraphSample(time: Date(timeIntervalSince1970: Double($0)), first: $0 == 5 ? 1 : 0.9)
            }, newest: 100, fade: fade)
        }
        func differs(_ fade: CGFloat, _ x: Int) throws -> CGFloat {
            let view = ProcessGraphView(graph(fade), style: .large)
            view.frame = NSRect(x: 0, y: 0, width: 200, height: 60)
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 60, bitsPerSample: 8, samplesPerPixel: 4,
                                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            view.cacheDisplay(in: view.bounds, to: picture)
            let ink = try XCTUnwrap(picture.colorAt(x: x, y: 40)?.usingColorSpace(.sRGB)), plain = try XCTUnwrap(view.look.background.usingColorSpace(.sRGB))
            return abs(ink.redComponent - plain.redComponent) + abs(ink.greenComponent - plain.greenComponent) + abs(ink.blueComponent - plain.blueComponent)
        }
        XCTAssertGreaterThan(try differs(0, 4), 0.1)
        XCTAssertLessThan(try differs(100, 4), 0.05)
        XCTAssertEqual(try differs(100, 150), try differs(0, 150), accuracy: 0.02)
        let plot = ProcessGraphPlot(samples: graph(0).samples, isStacked: false, scale: .fixed(1), newest: 100, size: CGSize(width: 200, height: 60))
        XCTAssertEqual(plot.highest?.index, 5)
        XCTAssertEqual(plot.highest(from: 100)?.index, 99)
        XCTAssertTrue(plot.highest(from: 500) == nil)
    }

    func testNoLineStandsLeftOfAGraph() throws {
        let samples = (0..<200).map { ProcessGraphSample(time: Date(timeIntervalSince1970: Double($0)), first: 0.5) }
        let graph = ProcessGraphView(ProcessGraphData(title: "CPU", first: .init(name: "System", color: .cpuSystem), samples: samples, newest: 200), style: .large)
        let around = NSView(frame: NSRect(x: 0, y: 0, width: 140, height: 60))
        graph.frame = NSRect(x: 20, y: 0, width: 100, height: 60)
        around.addSubview(graph)
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 140, pixelsHigh: 60, bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        around.cacheDisplay(in: around.bounds, to: picture)
        func ink(_ x: Int) -> CGFloat { (0..<60).map { picture.colorAt(x: x, y: $0)?.alphaComponent ?? 1 }.max() ?? 1 }
        XCTAssertGreaterThan(ink(60), 0.5)
        XCTAssertEqual([ink(17), ink(18), ink(19)], [0, 0, 0])
    }

    /// At the smallest window, for each interface size: every text has its room, and the graphs keep theirs.
    func testNothingIsCutAtTheSmallestWindow() async throws {
        _ = ThemeStore.shared       // its first use sets the size, also when this row runs alone
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        func width(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        for (size, still) in [(Preferences.uiScaleRange.lowerBound, false), (1, true), (Preferences.uiScaleRange.upperBound, false)] {
            ThemeRuntime.scale = CGFloat(size)
            for text in ["102.4 GB / 128 GB", "R: 999.9 MB/s", "100.0%"] {
                XCTAssertLessThanOrEqual(width(text, SystemLabel.value), SystemRowView.textWidth, "\(text) at \(size)")
                XCTAssertLessThanOrEqual(width(text, SystemLabel.value), SystemGraphView.room)
            }
            for name in SystemSection.all.map(\.name) { XCTAssertLessThanOrEqual(width(name, SystemLabel.title), SystemRowView.textWidth) }
            let mac = FakeMac()
            (mac.hasPower, mac.hasBattery, mac.hasHeat) = (true, true, true)
            let history = mac.history(), least = SystemInfoWindow.contentMinSize(scale: CGFloat(size))
            let model = SystemInfoModel(history: history, machine: FakeMac.machine, read: { FakeDetail().read($0) })
            let host = NSHostingView(rootView: SystemInfoView(model: model).environment(\._accessibilityReduceMotion, still))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: least), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { model.stop(); window.contentView = nil }
            model.start()
            mac.disks = [DiskTimes(id: 1, name: "Example HD", active: 1, readResponse: 0.25, writeResponse: 12)]
            mac.adapters += (5...12).map { NetworkAdapter(name: "utun\($0)", receive: 1, send: 1) }
            for _ in 0..<4 { mac.tick() }
            let room = least.width - SystemRowView.width - 2 * sz(3) - 2 - 2 * sz(7)
            for section in [nil] + SystemSection.all.map({ Optional($0.name) }) {
                model.turn(to: section)
                if section == "CPU" || section == "Memory" || section == "Network" { await eventually("read") { model.reading.detail != SystemDetail() } }
                for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
                func all(_ view: NSView) -> [NSView] { view is ProcessGraphView || view is SystemRowView ? [view] : view.subviews.flatMap(all) }
                let views = all(host)
                XCTAssertEqual(views.count, section == nil ? 8 : section == "CPU" || section == "Power" ? 10 : 11, "\(section ?? "summary")")
                for view in views {
                    let frame = view.convert(view.bounds, to: host)
                    XCTAssertTrue(host.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(section ?? "summary") at \(size): \(frame)")
                    if view is ProcessGraphView, section != nil { XCTAssertGreaterThanOrEqual(frame.height, sz(60), "\(section ?? "summary") at \(size)") }
                    if let row = view as? SystemRowView, row.graph != nil { XCTAssertGreaterThanOrEqual(frame.height, SystemLabel.height(2), "\(size)") }
                }
                if section == nil {
                    let heights = views.map(\.frame.height)
                    XCTAssertLessThanOrEqual((heights.max() ?? 0) - (heights.min() ?? 0), 1, "equal heights")
                    XCTAssertGreaterThanOrEqual(views.first?.frame.height ?? 0, SystemLabel.height(2))
                }
            }
            var reading = model.reading
            reading.detail = SystemDetail(load: [12.31, 11.98, 10.75], uptime: 40 * 86_400, processes: 1_612, memory: FakeMac.memory(level: 2))
            for (name, groups) in [("CPU", SystemFigures.cpu(reading)), ("Memory", SystemFigures.memory(reading)), ("Disk", SystemFigures.disk(reading)),
                                   ("Network", SystemFigures.network(reading)), ("GPU", SystemFigures.gpu(reading)),
                                   ("Power", SystemFigures.power(reading)), ("Battery", SystemFigures.battery(reading))] {
                let boxes = NSHostingView(rootView: SystemFigureBoxes(groups: groups))
                XCTAssertLessThanOrEqual(boxes.fittingSize.width, room, "\(name) at \(size)")
            }
        }
    }

    func testANewSizeAndThemeChangeTheViewsInPlace() async throws {
        let store = ThemeStore.shared, scale = store.scale
        defer { store.setScale(scale) }
        let r = rig()
        r.system.open()
        await r.tick(2)
        let graphs = r.views(SystemGraphView.self)
        store.setScale(scale == 1.2 ? 1.1 : 1.2)
        await r.settle()
        XCTAssertEqual(graphs.count, 5)
        XCTAssertTrue(zip(r.views(SystemGraphView.self), graphs).allSatisfy { $0 === $1 })
        XCTAssertTrue(graphs.allSatisfy { $0.look.generation == store.generation && $0.data.fade == SystemGraphView.fade })
    }

    func testEveryStopHasANameAValueAndATooltip() async throws {
        let r = rig()
        r.system.open()
        await r.tick(2)
        for graph in r.views(SystemGraphView.self) {
            XCTAssertEqual(graph.accessibilityLabel(), graph.name)
            XCTAssertEqual(graph.accessibilityRole(), .button)
            XCTAssertFalse((graph.accessibilityValue() as? String ?? "").isEmpty)
            XCTAssertFalse((graph.toolTip ?? "").isEmpty)
        }
        XCTAssertEqual(r.views(SystemGraphView.self).first { $0.name == "Disk" }?.accessibilityPerformPress(), true)
        await r.settle()
        XCTAssertEqual(r.model?.page, "Disk")
        let rows = r.views(SystemRowView.self)
        XCTAssertEqual(rows.map { $0.accessibilityLabel() }, ["CPU", "Memory", "Disk", "Network", "GPU", "Back"])
        XCTAssertEqual(rows.map { $0.accessibilityValue() as? String }, ["30.0%", "56.2%, 9.0 GB / 16 GB", "R: 2.0 MB/s, W: 500 KB/s", "R: 3.0 MB/s, S: 250 KB/s", "40.0%, 2.0 GB / 16 GB", ""])
        XCTAssertTrue(rows.allSatisfy { !($0.toolTip ?? "").isEmpty })
        XCTAssertEqual(rows.filter(\.isChosen).map(\.name), ["Disk"])
        XCTAssertTrue(NSImage(systemSymbolName: "chart.xyaxis.line", accessibilityDescription: nil) != nil)
    }
}
