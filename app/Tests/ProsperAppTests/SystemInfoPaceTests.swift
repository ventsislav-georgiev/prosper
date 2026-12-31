import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3429: a made-up Mac with a clock that the row turns; a timer fires when its moment has come, on the history's own queue.
private final class PacedMac: @unchecked Sendable {
    private struct Broken: Error {}
    private struct Clock { let id: Int, every: Double; var next: Double; let queue: DispatchQueue, fire: @Sendable () -> Void }
    private let lock = NSLock()
    private var clocks: [Clock] = [], made = 0, _steady = 100.0, wall = Date(timeIntervalSince1970: 1_000_000)
    var steady: Double { lock.withLock { _steady } }
    /// How often each timer that is there fires.
    var paces: [Double] { lock.withLock { clocks.map(\.every) } }
    var started: Int { lock.withLock { made } }

    var paging = MemoryPaging(pageIns: 1_000, pageOuts: 2_000, swapIns: 3_000, swapOuts: 4_000), hasMemory = true
    var disks: [DiskTimes] = [], reads = 0, networkReads = 0, heatReads = 0, batteryReads = 0, longest: [Double] = []

    func history() -> MacHistory {
        MacHistory(paced: { queue, every, delay, fire in
            self.lock.withLock {
                self.made += 1
                let id = self.made
                self.clocks.append(Clock(id: id, every: every, next: self._steady + delay, queue: queue, fire: fire))
                return { self.lock.withLock { self.clocks.removeAll { $0.id == id } } }
            }
        }, clock: { self.lock.withLock { (self._steady, self.wall) } }, readers: {
            MacReaders(cpu: {
                self.reads += 1
                return CPUSample(total: 0.5, performance: 0, efficiency: 0, system: 0.2, user: 0.3, idle: 0.5, perCore: [])
            }, memory: {
                guard self.hasMemory else { throw Broken() }
                return MemorySample(total: 100, used: 40, app: 0, wired: 0, compressed: 0, free: 60, pressure: 0, swapUsed: 3, paging: self.paging)
            }, disk: {
                DiskSample(readBytesPerSec: 7, writeBytesPerSec: 8, totalRead: 0, totalWritten: 0, volumes: [], disks: self.disks)
            }, network: {
                self.networkReads += 1
                return NetworkSample(uploadBytesPerSec: 5, downloadBytesPerSec: 6, totalUploaded: 0, totalDownloaded: 0)
            }, battery: {
                self.batteryReads += 1
                return FakeMac.battery()
            }, heat: { _, _ in
                self.heatReads += 1
                return FakeMac.heat()
            }, expect: { self.longest.append($0) })
        })
    }

    /// Time goes on by so much, and every timer fires at its moment.
    func pass(_ seconds: Double) {
        let end = steady + seconds
        while let next = lock.withLock({ clocks.min { $0.next < $1.next } }), next.next <= end + 1e-9 {
            lock.withLock {
                let step = max(0, next.next - _steady)
                _steady += step
                wall += step
                for place in clocks.indices where clocks[place].id == next.id { clocks[place].next += next.every }
            }
            next.queue.sync(execute: next.fire)
        }
        sleep(end - steady)
    }
    /// Time in which no timer fires.
    func sleep(_ seconds: Double) {
        lock.withLock {
            _steady += max(0, seconds)
            wall += max(0, seconds)
        }
    }
}

/// #3429: one timer for all who look, at the pace of the fastest.
@MainActor
final class SystemInfoPaceTests: XCTestCase {
    @MainActor private final class Count { var told = 0 }

    // MARK: the one timer

    func testTheFastestOfThemGivesThePaceOfTheOneTimer() {
        let mac = PacedMac(), history = mac.history()
        XCTAssertEqual(mac.paces, [])
        let toolbar = history.hold()
        XCTAssertEqual(mac.paces, [1])
        let slow = history.hold(every: 5)
        XCTAssertEqual(mac.paces, [1])
        XCTAssertEqual(mac.started, 1, "a slower one changes nothing")
        let parts = history.hold([.gpu], every: .infinity)
        XCTAssertEqual(mac.started, 1)
        mac.pass(2)
        let fast = history.hold(every: 0.5)
        XCTAssertEqual(mac.paces, [0.5])
        mac.pass(1)
        XCTAssertEqual(history.samples().samples.map(\.steady), [100, 101, 102, 102.5, 103])
        XCTAssertTrue(history.samples().samples.dropFirst().allSatisfy { $0.diskRead != nil }, "no gap by a change of pace")
        fast.release()
        XCTAssertEqual(mac.paces, [1])
        toolbar.release()
        XCTAssertEqual(mac.paces, [5])
        mac.pass(5)
        XCTAssertEqual(history.samples().samples.last?.steady, 108, "five seconds after the last one")
        XCTAssertTrue(history.samples().samples.last?.diskRead != nil)
        slow.release()
        XCTAssertEqual(mac.paces, [1], "one that only adds parts has no pace of its own")
        parts.release()
        XCTAssertEqual(mac.paces, [])
        let reads = mac.reads
        mac.pass(60)
        XCTAssertEqual(mac.reads, reads)
        let odd = history.hold(every: 0)
        XCTAssertEqual(mac.paces, [2 * MacHistory.least], "never faster than that")
        odd.release()
    }

    func testEachIsToldAsOftenAsItAsked() async {
        let mac = PacedMac(), history = mac.history(), often = Count(), seldom = Count()
        let one = history.hold { often.told += 1 }, two = history.hold(every: 5) { seldom.told += 1 }
        mac.pass(10)
        await eventually("each second") { often.told == 11 }
        await eventually("at 0, 5 and 10") { seldom.told == 3 }
        XCTAssertEqual(seldom.told, 3)
        XCTAssertEqual(history.samples().taken, 11, "what was read between is there too")
        one.release()
        two.release()
    }

    func testARefreshReadsAtOnceAndThePaceGoesOnFromThere() async {
        let mac = PacedMac(), history = mac.history(), all = Count(), token = history.hold(every: 10) { all.told += 1 }
        mac.pass(3)
        token.refresh()
        mac.pass(0)
        XCTAssertEqual(history.samples().samples.map(\.steady), [100, 103])
        XCTAssertTrue(history.samples().samples.last?.diskRead != nil)
        await eventually("told") { all.told == 2 }
        token.refresh()         // twice: too soon for a rate, so a moment later
        token.refresh()
        mac.pass(1)
        XCTAssertEqual(history.samples().taken, 3)
        XCTAssertEqual(history.samples().samples.last?.steady ?? 0, 103.25, accuracy: 0.001)
        mac.pass(10)
        XCTAssertEqual(history.samples().taken, 4)
        XCTAssertEqual(mac.paces, [10])
        token.release()
        token.refresh()
        XCTAssertEqual(mac.paces, [], "after the release it starts nothing")
    }

    // MARK: gaps

    func testThePagesPerSecondAreOverTheTrueTimeAndAGapHasNone() {
        let mac = PacedMac(), history = mac.history()
        var token = history.hold(every: 10)
        var paging: MacPaging? { history.samples().latest.paging }
        mac.pass(0)
        XCTAssertEqual(paging, MacPaging(total: mac.paging), "the first one has nothing to compare with")
        mac.paging = MemoryPaging(pageIns: 1_100, pageOuts: 2_020, swapIns: 3_030, swapOuts: 4_040)
        mac.pass(10)
        XCTAssertEqual(paging, MacPaging(total: mac.paging, rate: .init(pageIns: 10, pageOuts: 2, swapIns: 3, swapOuts: 4)))
        mac.paging.pageIns += 500
        mac.sleep(30)
        mac.pass(0)
        XCTAssertEqual(paging, MacPaging(total: mac.paging), "asleep: no rate, the sum is there")
        XCTAssertTrue(history.samples().samples.last?.diskRead == nil)
        mac.paging.swapOuts -= 1
        mac.pass(10)
        XCTAssertEqual(paging, MacPaging(total: mac.paging), "a counter that went back")
        mac.hasMemory = false
        mac.pass(10)
        XCTAssertTrue(paging == nil)
        mac.hasMemory = true
        mac.pass(10)
        XCTAssertEqual(paging, MacPaging(total: mac.paging))
        token.release()
        token = history.hold()
        mac.pass(0)
        mac.sleep(6)
        mac.pass(0)
        XCTAssertTrue(history.samples().samples.last?.diskRead == nil, "six seconds are a gap at one a second")
        XCTAssertEqual([mac.longest.first, mac.longest.last], [25, 5])
        token.release()
    }

    func testTheDisksLoseTheirRatesInAGapAndTheNetworkAfterATimeWithoutIt() {
        let mac = PacedMac(), history = mac.history(), token = history.hold()
        mac.disks = [DiskTimes(id: 1, name: "Example HD", active: 0.5, readResponse: 1, writeResponse: 2)]
        mac.pass(0)
        XCTAssertEqual(history.samples().latest.disks, [DiskTimes(id: 1, name: "Example HD")])
        mac.pass(1)
        XCTAssertEqual(history.samples().latest.disks, mac.disks)
        XCTAssertEqual(mac.networkReads, 0)
        let window = history.hold([.network])
        mac.pass(1)
        XCTAssertEqual(mac.networkReads, 1)
        XCTAssertTrue(history.samples().samples.last?.netReceived == nil, "it would be over all the time that nobody asked")
        mac.pass(1)
        XCTAssertEqual(history.samples().samples.last?.netReceived, 6)
        window.release()
        token.release()
    }

    func testTheBatteryAndTheTemperaturesAreReadBySecondsNotByTicks() {
        for (every, battery, heat) in [(0.5, 3, 5), (1.0, 3, 5), (10.0, 3, 3)] {
            let mac = PacedMac(), history = mac.history(), token = history.hold([.battery, .temperatures], every: every)
            mac.pass(20)
            XCTAssertEqual([mac.batteryReads, mac.heatReads], [battery, heat], "every \(every)")
            token.release()
        }
        XCTAssertEqual([MacHistory.ticks(5, 0), MacHistory.ticks(5, 10), MacHistory.ticks(10, 2)], [13, 1, 5])
    }

    func testALeaderIsFoundInTheMiddleOfALongStep() {
        let leaders = ProcessLeaderHistory(), day = Date(timeIntervalSince1970: 0)
        for (steady, name) in [(0, nil), (6, "early"), (12, "late")] as [(Double, String?)] {
            leaders.take(ProcessLeaders(time: day, steady: steady, cpu: name.map { ProcessLeader(id: fakeProcess(7).id, name: $0, value: 1) }))
        }
        let found = leaders.leaders(of: [0, 10].map { MacSample(time: day, steady: $0) })
        XCTAssertEqual(found.last??.cpu?.name, "early", "at 5, not at 9.5")
    }

    func testTheSpeedOfTheCoresIsKnownAtASlowPace() {
        var now = 100.0, made = 0
        let speed = CPUSpeedReader(now: { now }, make: {
            made += 1
            return .init(top: (2.5, 4.5), read: { (2, 4) })
        })
        _ = speed.read()
        now += 10
        XCTAssertTrue(speed.read().performance.now == nil, "ten seconds are a gap at one a second")
        speed.expect(every: 10)
        now += 10
        XCTAssertEqual(speed.read().performance.now, 4)
        XCTAssertEqual(made, 2)
    }

    // MARK: the kernel's numbers

    func testThePagesAreThoseOfTheKernel() throws {
        func kernel() throws -> vm_statistics64 {
            var stats = vm_statistics64(), count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
            let done = withUnsafeMutablePointer(to: &stats) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
            }
            return try XCTUnwrap(done == KERN_SUCCESS ? stats : nil)
        }
        var reader = MemoryReader()
        let before = try kernel(), got = try XCTUnwrap(try reader.read().paging), after = try kernel()
        for (name, low, value, high) in [("page-ins", before.pageins, got.pageIns, after.pageins), ("page-outs", before.pageouts, got.pageOuts, after.pageouts),
                                         ("swap-ins", before.swapins, got.swapIns, after.swapins), ("swap-outs", before.swapouts, got.swapOuts, after.swapouts)] {
            XCTAssertTrue(low <= value && value <= high, name)
        }
    }

    // MARK: the times of a disk

    private final class Disks: DiskSource {
        var volumes = [DiskVolume(name: "Example HD", mountPath: "/", bsdName: "disk0s1", fileSystem: "apfs", total: 2, free: 1, isInternal: true, isRemovable: false)]
        var each: [DiskCounts] = []
        func refresh() {}
        func counters() -> (read: UInt64, write: UInt64) { (0, 0) }
    }

    func testTheTimesOfADiskAreNeverMoreThanAllOfItAndNoOperationIsNoResponse() throws {
        let source = Disks()
        var now = 100.0, reader = DiskReader(now: { now }, source: source)
        func read(_ times: DiskCounts.Times?, after seconds: Double = 2) throws -> DiskTimes? {
            now += seconds
            source.each = [DiskCounts(id: 1, name: "Example HD", times: times)]
            return try reader.read().disks.first
        }
        XCTAssertEqual(try read(.init(reads: 10, writes: 10, readTime: 1_000, writeTime: 1_000)), DiskTimes(id: 1, name: "Example HD"), "the first one")
        var found = try read(.init(reads: 110, writes: 10, readTime: 500_001_000, writeTime: 1_000))
        XCTAssertEqual(found?.active ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertEqual(found?.readResponse ?? 0, 5, accuracy: 0.0001)
        XCTAssertTrue(found?.writeResponse == nil, "nothing was written")
        // Eight at once, each a second long, in two seconds.
        found = try read(.init(reads: 110, writes: 18, readTime: 500_001_000, writeTime: 8_000_001_000))
        XCTAssertEqual(found?.active, 1)
        XCTAssertEqual(found?.writeResponse ?? 0, 1_000, accuracy: 0.0001)
        XCTAssertTrue(found?.readResponse == nil)
        found = try read(.init(reads: 110, writes: 18, readTime: 500_001_000, writeTime: 8_000_001_000))
        XCTAssertEqual(found?.active, 0, "at rest it is 0, no dash")
        XCTAssertTrue(try read(.init(reads: 1, writes: 1, readTime: 1, writeTime: 1))?.active == nil, "another start")
        XCTAssertTrue(try read(.init(reads: 9, writes: 9, readTime: 9, writeTime: 9), after: 16)?.active == nil, "a gap")
        XCTAssertEqual(try read(nil)?.isTold, false)
        XCTAssertEqual(try read(.init(reads: 9, writes: 9))?.isTold, false, "operations without a time")
        XCTAssertEqual(try read(.init())?.isTold, true, "one that was never used")
    }

    func testTheTimesInTheRegistry() {
        // As a Mac has them; "Latency Time" is 0 on it.
        var stats: [String: Any] = ["Operations (Write)": 36_640_573, "Latency Time (Write)": 0, "Bytes (Read)": 1_157_598_191_616, "Total Time (Read)": 7_999_199_451_510,
                                    "Latency Time (Read)": 0, "Total Time (Write)": 1_496_027_488_442, "Operations (Read)": 35_543_706]
        XCTAssertEqual(DiskCounts.times(stats), .init(reads: 35_543_706, writes: 36_640_573, readTime: 7_999_199_451_510, writeTime: 1_496_027_488_442))
        stats["Total Time (Read)"] = nil
        XCTAssertTrue(DiskCounts.times(stats) == nil)
    }

    // MARK: the window

    @MainActor private final class Rig {
        let mac = PacedMac(), detail = FakeDetail(), history: MacHistory, toolbar: MacHistory.Token
        var kept: [ProcessInterval] = [], paced: [Double] = [], said: [String] = []
        let shown = Count()
        lazy var model: SystemInfoModel = {
            let detail = detail
            let model = SystemInfoModel(history: history, machine: FakeMac.machine, read: { detail.read($0) }, page: "CPU",
                                        keepInterval: { [unowned self] in kept.append($0) }, paced: { [unowned self] in paced.append($0) })
            model.announce = { [unowned self] in said.append($0) }
            return model
        }()
        /// `toolbar`: how often it looks.
        init(toolbar every: Double = 1) {
            history = mac.history()
            let shown = shown
            toolbar = history.hold(every: every) { shown.told += 1 }
        }
        func pass(_ seconds: Double) async {
            mac.pass(seconds)
            for _ in 0..<4 { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }
    private func rig(toolbar: Double = 1) -> Rig {
        let r = Rig(toolbar: toolbar)
        addTeardownBlock { @MainActor in r.model.stop(); r.toolbar.release() }
        return r
    }

    func testAPauseLeavesTheToolbarItsPaceAndShowsItsSamplesAfterwards() async {
        let r = rig()
        r.model.start()
        await r.pass(2)
        await eventually("shown") { r.model.reading.taken == 3 }
        await eventually("read") { r.model.reading.detail != SystemDetail() }
        let detail = r.model.reading.detail
        r.model.togglePause()
        XCTAssertEqual(r.model.refresh.text, "Paused")
        XCTAssertEqual(r.mac.paces, [1], "the toolbar's")
        let network = r.mac.networkReads
        await r.pass(3)
        await eventually("the toolbar goes on") { r.shown.told == 6 }
        XCTAssertEqual(r.history.samples().taken, 6)
        XCTAssertEqual(r.model.reading.taken, 3)
        XCTAssertEqual(r.model.reading.detail, detail, "what is shown stays")
        XCTAssertEqual(r.mac.networkReads, network, "nothing is read for the window alone")
        r.model.togglePause()
        XCTAssertEqual(r.model.reading.taken, 6)
        await r.pass(1)
        await eventually("on again") { r.model.reading.taken == 7 }
        XCTAssertEqual(r.said.count, 2)
        XCTAssertEqual(r.said.first, "Paused")
    }

    func testPausedWithNobodyElseNothingIsReadAndTheWaitIsAGap() async {
        let r = rig()
        r.toolbar.release()
        r.model.start()
        await r.pass(2)
        r.model.togglePause()
        XCTAssertEqual(r.mac.paces, [])
        await r.pass(3)
        XCTAssertEqual(r.history.samples().taken, 3)
        r.model.togglePause()
        await r.pass(1)
        await eventually("on again: a gap and two samples") { r.model.reading.taken == 6 }
        let two = r.model.reading.samples.suffix(2)
        XCTAssertTrue(two.first?.diskRead == nil, "a gap, though it was short")
        XCTAssertTrue(two.last?.diskRead != nil)
        r.model.stop()
        r.model.togglePause()
        r.model.refreshNow()
        XCTAssertEqual(r.mac.paces, [], "closed: too late for both")
    }

    func testTheIntervalCountsAtOnceAndIsKept() async {
        let r = rig(toolbar: 10)
        r.model.start()
        XCTAssertEqual(r.mac.paces, [1], "each second is the usual")
        await r.pass(1)
        r.model.choose(.five)
        XCTAssertEqual(r.mac.paces, [5])
        r.model.choose(.five)
        XCTAssertEqual(r.kept, [.five], "the same again is nothing new")
        XCTAssertEqual(r.paced, [1, 5])
        await r.pass(5)
        await eventually("shown") { r.model.reading.samples.last?.steady == 106 }
        XCTAssertTrue(r.model.reading.samples.last?.diskRead != nil)
        r.model.togglePause()
        r.model.choose(.half)
        XCTAssertEqual(r.mac.paces, [10], "paused it only is remembered")
        r.model.togglePause()
        XCTAssertEqual(r.mac.paces, [0.5])
        XCTAssertEqual(r.said, ["Every 5 seconds", "Paused", "Every 0.5 seconds, paused", r.model.refresh.spoken])

        let key = "processInspectorSystemInterval", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for (stored, wanted) in [(nil, .one), ("x", .one), (3, .one), (10_000, .ten)] as [(Any?, ProcessInterval)] {
            Preferences.defaults.set(stored, forKey: key)
            XCTAssertEqual(Preferences.processInspectorSystemInterval, wanted)
        }
        let model = SystemInfoWindow().makeModel()          // the app's own; never started
        XCTAssertEqual(model.refresh.interval, .ten)
        model.choose(.two)
        XCTAssertEqual(Preferences.defaults.integer(forKey: key), 2_000)
        XCTAssertEqual(ProcessInterval.allCases.map(\.seconds), [0.5, 1, 2, 5, 10])
    }

    func testRefreshNowReadsAtOnceAlsoWhilePausedAndNotWhileNobodyLooks() async {
        let r = rig(toolbar: 10)
        r.model.refreshNow()
        XCTAssertEqual(r.mac.paces, [10], "not started")
        r.model.start()
        r.model.choose(.ten)
        await r.pass(3)
        r.model.refreshNow()
        await r.pass(0)
        await eventually("at once") { r.model.reading.samples.last?.steady == 103 }
        r.model.togglePause()
        await r.pass(3)
        r.model.refreshNow()
        r.model.refreshNow()
        XCTAssertEqual(r.mac.paces, [0.5])
        await r.pass(0)
        await r.pass(0.5)
        await eventually("two readings, the second has rates") { r.model.reading.samples.last?.steady == 106.5 }
        XCTAssertTrue(r.model.reading.samples.last?.netReceived != nil)
        XCTAssertEqual(r.mac.paces, [10], "then it is over")
        XCTAssertTrue(r.model.refresh.isPaused)
        // Hidden: nothing, and one that is on its way ends.
        r.model.refreshNow()
        r.model.isCovered = true
        XCTAssertEqual(r.mac.paces, [10])
        r.model.refreshNow()
        XCTAssertEqual(r.mac.paces, [10], "nobody looks")
        XCTAssertEqual(r.model.reading.samples.last?.steady, 106.5, "and what was shown is there afterwards")
        r.model.isCovered = false
        XCTAssertEqual(r.mac.paces, [10], "still paused")
        // On again in the middle of one: the usual reading takes over.
        r.model.refreshNow()
        r.model.togglePause()
        XCTAssertEqual(r.mac.paces, [10])
    }

    func testAPageTurnedToWhilePausedIsReadOnce() async {
        let r = rig(toolbar: 10)
        r.model.start()
        await r.pass(1)
        await eventually("read") { r.model.reading.detail != SystemDetail() }
        await r.pass(0)
        r.model.togglePause()
        let asked = r.detail.asked.count
        r.model.turn(to: "Memory")
        await eventually("its numbers") { r.model.reading.detail.memory != nil }
        XCTAssertEqual(r.detail.asked.count, asked + 1)
        XCTAssertEqual(r.mac.paces, [10])
        let heat = r.mac.heatReads
        r.model.turn(to: "Temperatures")
        XCTAssertEqual(r.mac.paces, [0.5])
        r.model.turn(to: "CPU")
        r.model.turn(to: "Temperatures")
        await r.pass(0.25)
        await r.pass(0.5)
        await eventually("over") { r.mac.paces == [10] }
        XCTAssertGreaterThan(r.mac.heatReads, heat)
        XCTAssertFalse(r.model.reading.latest.heat?.sensors.isEmpty ?? true)
    }

    // MARK: the bar and the keys

    private func key(_ code: UInt16, _ text: String, held: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code))
    }

    func testTheKeysAreThoseOfTheMainWindowAndTheBarStandsInTheTitle() throws {
        let r = rig(toolbar: 10), system = SystemInfoWindow(), model = r.model
        system.present = { _ in }
        system.rememberFrame = { _ in }
        system.isCovered = { _ in false }
        system.isOnTop = { false }
        system.makeModel = { model }
        system.extLive = true
        defer { system.extLive = false }
        XCTAssertTrue(system.open())
        let window = try XCTUnwrap(system.window)
        XCTAssertEqual(window.titlebarAccessoryViewControllers.count, 1)
        XCTAssertTrue(window.performKeyEquivalent(with: try key(35, "p")))
        XCTAssertTrue(model.refresh.isPaused)
        XCTAssertTrue(window.performKeyEquivalent(with: try key(35, "p", held: true)), "taken, and nothing happens")
        XCTAssertTrue(model.refresh.isPaused)
        XCTAssertTrue(window.performKeyEquivalent(with: try key(15, "r", held: true)))
        XCTAssertEqual(r.mac.paces, [10])
        XCTAssertTrue(window.performKeyEquivalent(with: try key(15, "r")))
        XCTAssertEqual(r.mac.paces, [0.5])
        window.close()
        XCTAssertEqual(r.mac.paces, [10])
    }

    func testTheBarHasRoomForItsWords() throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let model = rig().model, bar = SystemRefreshBar.accessory(model), room = bar.view.frame.width
        XCTAssertEqual(bar.layoutAttribute, .trailing)
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            for state in ProcessInterval.allCases.map({ ProcessRefreshState(interval: $0) }) + [ProcessRefreshState(interval: .one, isPaused: true)] {
                let refresh = SystemRefresh(state.interval)
                refresh.state = state
                let least = NSHostingView(rootView: SystemRefreshBar(refreshing: refresh, model: model)).fittingSize
                XCTAssertLessThanOrEqual(least.width + 1, room, "\(state.text) at \(size)")
            }
        }
    }

    func testTheMenuOfTheIntervalsIsBuiltAnewOnlyWhenItSaysSomethingElse() async throws {
        let model = rig().model, id = SystemRefreshBar.menuID
        let host = NSHostingView(rootView: SystemRefreshBar(refreshing: model.refreshing, model: model))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
        func settle() async { for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) } }
        await settle()
        let built = StableMenuProbe.bodies[id] ?? 0
        XCTAssertGreaterThan(built, 0)
        for _ in 0..<3 {
            model.refreshing.state = model.refreshing.state
            await settle()
        }
        XCTAssertEqual(StableMenuProbe.bodies[id], built, "the same again: an open menu stays")
        model.choose(.ten)
        for _ in 0..<200 where StableMenuProbe.bodies[id] == built { await settle() }
        XCTAssertGreaterThan(StableMenuProbe.bodies[id] ?? 0, built)
    }

    // MARK: the tables

    func testTheWordsOfTheTwoTables() {
        let dash = ProcessCellContent.dash
        XCTAssertEqual([0, 0.04, 0.44, 3, 12.4, 1_234, 1_234_567_890].map { SystemGrid.count($0) },
                       ["0", "0.1", "0.4", "3", "12", 1_234.formatted(), "\(1_235.formatted()) M"])
        XCTAssertEqual([nil, .nan, -1, .infinity, 1e19].map { SystemGrid.count($0) }, Array(repeating: dash, count: 5))
        let grid = SystemGrid.paging(MacPaging(total: .init(pageIns: 10, pageOuts: 20, swapIns: 30, swapOuts: 40), rate: .init(pageIns: 1, pageOuts: 2, swapIns: 3, swapOuts: 4)))
        XCTAssertEqual(grid.lines.map(\.cells), [["1", "2", "3", "4"], ["10", "20", "30", "40"]])
        XCTAssertEqual(grid.lines.last.map(grid.spoken), "Page-ins 10, Page-outs 20, Swap-ins 30, Swap-outs 40")
        XCTAssertEqual(SystemGrid.paging(nil).lines.flatMap(\.cells), Array(repeating: dash, count: 8))
        XCTAssertEqual(SystemGrid.paging(MacPaging(total: .init(pageIns: 1, pageOuts: 0, swapIns: 0, swapOuts: 0))).lines.first?.cells, Array(repeating: dash, count: 4))
        let disks = SystemGrid.disks([DiskTimes(id: 1, name: "Example HD", active: 0.25, readResponse: 0.225, writeResponse: 12.4),
                                      DiskTimes(id: 2, name: "Backup", isTold: false)])
        XCTAssertEqual(disks.lines.first?.cells, ["25.0%", "0.23 ms", "12 ms"].map { $0 == "0.23 ms" ? SystemGrid.milliseconds(0.225) : $0 })
        XCTAssertEqual(disks.lines.last?.note, SystemGrid.untold)
        XCTAssertEqual(disks.lines.last.map(disks.spoken), SystemGrid.untold)
        XCTAssertEqual(SystemGrid.milliseconds(nil), dash)
    }

    func testEveryNumberAndHeadHasItsRoom() {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            func width(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width + 1 }
            let least = SystemInfoWindow.contentMinSize(scale: CGFloat(size)).width - SystemRowView.width - 2 * sz(3) - 2 - 2 * sz(7)
            for (grid, longest, names) in [(SystemGrid.paging(nil), [999_999_999.formatted(), "\(99_999.formatted()) M"], ["Since the start"]),
                                           (SystemGrid.disks([]), ["100.0%", "99999 ms"], ["Example HD"])] {
                for head in grid.heads {
                    for text in longest { XCTAssertLessThanOrEqual(width(text, SystemAdapterTable.font), sz(head.width), "\(text) at \(size)") }
                    XCTAssertLessThanOrEqual(width(head.name, .systemFont(ofSize: sz(11), weight: .semibold)), sz(head.width), "\(head.name) at \(size)")
                }
                let left = least - 2 * sz(6) - grid.heads.reduce(0) { $0 + sz($1.width) + sz(4) }
                for name in names { XCTAssertLessThanOrEqual(width(name, SystemAdapterTable.font), left, "\(name) at \(size)") }
            }
        }
    }

    // MARK: the span of a graph

    func testAGraphSaysItsTrueSpanOfTime() {
        func graph(_ every: Double, _ count: Int, _ isLarge: Bool = true) -> ProcessGraphData {
            var data = ProcessGraphData(title: "CPU", first: .init(name: "System", color: .cpuSystem), samples: (0..<count).map {
                ProcessGraphSample(time: Date(timeIntervalSince1970: Double($0) * every), first: 0.5)
            }, newest: count)
            data.showsSpan = isLarge
            return data
        }
        XCTAssertEqual(graph(1, 251).span(0..<251), ProcessFormat.span(250))
        XCTAssertEqual(graph(10, 26).span(0..<26), ProcessFormat.span(250), "as long, with a tenth of the samples")
        XCTAssertEqual(graph(1, 251).span(200..<251), ProcessFormat.span(50))
        for part in [0..<0, 0..<1, 5..<900] { XCTAssertTrue(graph(1, 10).span(part) == nil) }
        let view = ProcessGraphView(graph(10, 26), style: .large)
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        XCTAssertTrue((view.accessibilityValue() as? String)?.hasSuffix(", \(ProcessFormat.span(250) ?? "?") shown") == true)
        let plain = ProcessGraphView(graph(10, 26, false), style: .large)
        plain.frame = view.frame
        XCTAssertFalse((plain.accessibilityValue() as? String)?.contains("shown") ?? true)
    }
}
