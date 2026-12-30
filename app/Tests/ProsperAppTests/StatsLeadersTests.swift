import AppKit
import SwiftUI
import XCTest

@testable import ProsperApp
@testable import StatsCore

/// #3240: who was first at each point of the histories in the Stats popup, the GPU list, and what the popup says of both.
final class StatsLeadersTests: XCTestCase {
    private static func leader(_ name: String, _ value: Double = 1) -> StatsLeader { StatsLeader(pid: 7, name: name, value: value) }

    /// One tick: a point in each history, and with a popup open its time.
    private func tick(_ book: inout StatsLeaderBook, _ keys: [String] = ["cpu"], reading: Double? = nil) {
        book.beginTick()
        for key in keys { book.pushed(key) }
        if let reading { book.note(reading: reading, time: Date(timeIntervalSince1970: reading)) }
    }

    // MARK: the book

    /// The list comes after the tick, even after the next one, and still belongs to the point it was read with.
    func testALeaderBelongsToThePointOfItsReading() {
        var book = StatsLeaderBook(length: 10)
        tick(&book, reading: 1)
        tick(&book, reading: 2)
        book.name("cpu", reading: 1, Self.leader("one"))
        book.name("cpu", reading: 2, Self.leader("two"))
        book.name("cpu", reading: 9, Self.leader("nobody"))
        let moments = book.moments("cpu", count: 2)
        XCTAssertEqual(moments.map { $0?.leader?.name }, ["one", "two"])
        XCTAssertEqual(moments.map { $0?.time.timeIntervalSince1970 }, [1, 2])
        XCTAssertTrue(book.moments("memory", count: 2).isEmpty)
    }

    /// While the popup is closed the history goes on: those points have no record and the older ones move to the left.
    func testAClosedPopupLeavesAHole() {
        var book = StatsLeaderBook(length: 10)
        tick(&book, reading: 1)
        book.name("cpu", reading: 1, Self.leader("one"))
        tick(&book); tick(&book)
        tick(&book, reading: 4)
        book.name("cpu", reading: 4, Self.leader("four"))
        XCTAssertEqual(book.moments("cpu", count: 4).map { $0?.leader?.name }, ["one", nil, nil, "four"])
        XCTAssertEqual(book.moments("cpu", count: 4).map { $0 == nil }, [false, true, true, false])
        XCTAssertEqual(book.moments("cpu", count: 2).map { $0?.leader?.name }, [nil, "four"])
    }

    /// No longer than the history shown, also while no popup is open.
    func testNothingIsKeptLongerThanTheHistory() {
        var book = StatsLeaderBook(length: 3)
        tick(&book, reading: 1)
        book.name("cpu", reading: 1, Self.leader("one"))
        tick(&book); tick(&book)
        XCTAssertEqual(book.moments("cpu", count: 3).first??.leader?.name, "one")
        tick(&book)
        XCTAssertTrue(book.moments("cpu", count: 4).isEmpty, "forgotten, not only out of sight")
    }

    /// A history without a new point in this tick gets no second record, and the network has none.
    func testOnlyWhatGotAPointIsNoted() {
        var book = StatsLeaderBook(length: 5)
        tick(&book, ["cpu", "power", "net.up"], reading: 1)
        tick(&book, ["cpu"], reading: 2)
        XCTAssertEqual(book.moments("cpu", count: 2).compactMap { $0 }.count, 2)
        XCTAssertEqual(book.moments("power", count: 1).compactMap { $0 }.count, 1)
        XCTAssertTrue(book.moments("net.up", count: 1).isEmpty)
    }

    func testNobodyWhoUsedNothingLeads() {
        let row = ProcInfo(pid: 7, name: "one", cpu: 0, memory: 5)
        XCTAssertTrue(StatsLeader.first(row, \.cpu) == nil)
        XCTAssertTrue(StatsLeader.first(nil, \.cpu) == nil)
        XCTAssertTrue(StatsLeader.first(row, { _ in .nan }) == nil)
        XCTAssertEqual(StatsLeader.first(row) { Double($0.memory) }, StatsLeader(pid: 7, name: "one", value: 5))
    }

    // MARK: the poller

    private final class Held: @unchecked Sendable {
        private let lock = NSLock()
        private var _snap = StatsSnapshot(), _reads = 0, _made = 0
        var snap: StatsSnapshot { get { lock.withLock { _snap } } set { lock.withLock { _snap = newValue } } }
        var reads: Int { lock.withLock { _reads } }
        var made: Int { lock.withLock { _made } }
        func read() { lock.withLock { _reads += 1 } }
        func make() { lock.withLock { _made += 1 } }
    }

    /// The registry is asked only while the popup of the GPU is open, and leaders are noted only while any is.
    func testOnlyTheOpenPopupReads() {
        let held = Held(), queue = DispatchQueue(label: "test.stats.leaders")
        var cfg = StatsPoller.Config()
        cfg.baseInterval = 3_600; cfg.activeInterval = 3_600     // each poll below is one that opening makes
        let p = StatsPoller(modules: [.memory, .gpu], config: cfg, deliverQueue: queue, gpuProc: {
            held.make()
            return GPUProcessReader(book: ProcessGPUBook(read: { held.read(); return GPUClients(accelerators: 1, clients: []) }, now: { 0 }),
                                    record: { _ in nil }, path: { _ in nil })
        })
        p.onSnapshot = { held.snap = $0 }
        defer { p.stop() }
        func settle() { for _ in 0..<3 { _ = p.history("memory"); queue.sync {} } }
        p.start()
        let begin = ContinuousClock.now + .seconds(20)
        while p.history("memory").isEmpty, ContinuousClock.now < begin { usleep(1_000) }
        settle()
        XCTAssertEqual(held.made, 0, "closed")
        XCTAssertTrue(held.snap.moments.isEmpty)
        p.setPopupActive(true, module: .memory)
        settle()
        XCTAssertEqual(held.made, 0, "another popup")
        let moments = held.snap.moments["memory"] ?? []
        XCTAssertEqual(moments.count, held.snap.histories["memory"]?.count)
        XCTAssertEqual(moments.last??.leader?.name, held.snap.topByMemory?.first?.name)
        XCTAssertFalse(moments.last??.leader?.name.isEmpty ?? true)
        p.setPopupActive(true, module: .gpu)
        let end = ContinuousClock.now + .seconds(20)
        while held.snap.topByGPU == nil, ContinuousClock.now < end { usleep(1_000); settle() }
        XCTAssertEqual(held.snap.topByGPU, .given([]))
        XCTAssertEqual(held.made, 1)
        XCTAssertEqual(held.reads, 1)
        p.setPopupActive(false, module: .gpu)
        settle()
        p.setPopupActive(true, module: .memory)
        settle()
        XCTAssertTrue(held.snap.topByGPU == nil, "the list of an earlier popup is not shown again")
        XCTAssertEqual(held.reads, 1)
    }

    /// The disk rates of the first reading after a closed popup are the mean of that pause, and name nobody.
    func testAPauseHasNoLeader() {
        XCTAssertFalse(StatsPoller.isOfNow(100, after: nil))
        XCTAssertTrue(StatsPoller.isOfNow(101, after: 100))
        XCTAssertFalse(StatsPoller.isOfNow(160, after: 100))
    }

    func testCtlIsNotToldWhoWasFirst() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp")
        var seen = 0
        for case let file as URL in FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil) ?? .init() where file.pathExtension == "swift" {
            seen += 1
            // The popup shows them, the controller drops them when it closes.
            guard !["StatsPopupView.swift", "StatsController.swift"].contains(file.lastPathComponent) else { continue }
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("snapshot.moments"), file.lastPathComponent)
        }
        XCTAssertGreaterThan(seen, 100)
    }

    // MARK: the GPU list

    private func reader(_ mac: FakeGPU, start: @escaping @Sendable (Int32) -> Int = { _ in 10 }) -> GPUProcessReader {
        GPUProcessReader(book: mac.book(), record: { pid in
            pid == 9 ? nil : ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: start(pid), startMicroseconds: 0), parentPID: 1, userID: 501,
                                           state: .running, nice: 0, shortName: "p\(pid)")
        }, path: { _ in nil })
    }

    func testTheGPUListIsSortedByShare() {
        let mac = FakeGPU(), gpu = reader(mac)
        mac.set([(10, 1, 1), (11, 2, 1), (12, 3, 1), (13, 4, 1), (14, 9, 1)])
        XCTAssertTrue(gpu.rows(limit: 5) == nil, "nothing to compare with")
        mac.set([(10, 1, 1.1), (11, 2, 1.5), (12, 3, 1), (13, 4, 1.1), (14, 9, 1.9)], after: 1)
        let rows = gpu.rows(limit: 5)?.value ?? []
        XCTAssertEqual(rows.map(\.name), ["p2", "p1", "p4"], "an idle one and one that has ended are not listed")
        XCTAssertEqual(rows.first?.gpu ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertEqual(rows.first?.identity?.startSeconds, 10)
        mac.set([(10, 1, 1.2), (11, 2, 1.6)], after: 1)
        XCTAssertEqual(gpu.rows(limit: 1)?.value?.map(\.name), ["p1"])
    }

    func testAMacThatTellsNothingOfTheGPU() {
        let mac = FakeGPU(), gpu = reader(mac)
        mac.set(nil)
        XCTAssertTrue(gpu.rows(limit: 5) == nil, "the registry did not hold still: asked again at the next tick")
        mac.set(GPUClients(accelerators: 0, clients: []))
        XCTAssertEqual(gpu.rows(limit: 5), .missing)
        mac.set([])
        XCTAssertEqual(gpu.rows(limit: 5), .given([]))
    }

    /// The pid of a connection is another program's by now: neither is named.
    func testAPidThatWentToAnotherProgram() {
        let mac = FakeGPU(), held = Held()
        let gpu = reader(mac) { _ in 10 + held.made }
        mac.set([(10, 1, 1), (11, 2, 1)])
        _ = gpu.rows(limit: 5)
        held.make()
        mac.set([(10, 1, 1.5), (11, 2, 1)], after: 1)
        XCTAssertTrue(gpu.rows(limit: 5)?.value?.isEmpty ?? true)
    }

    // MARK: the words

    func testTheUnitOfEnergyIsSaid() {
        var watts = ProcInfo(pid: 1, name: "a", cpu: 0, memory: 0, power: 40), score = watts
        watts.watts = 0.25
        score.watts = nil
        XCTAssertEqual(StatsRowWords.value(watts, .battery), "250 mW")
        XCTAssertEqual(StatsRowWords.value(score, .battery), "40.0")
        XCTAssertEqual(StatsRowWords.column(.battery, inWatts: true).name, "Power")
        XCTAssertEqual(StatsRowWords.column(.battery, inWatts: false).name, "Energy")
    }

    func testTheFastCoresAreSaidForTheCPUOnly() {
        var row = ProcInfo(pid: 1, name: "a", cpu: 0, memory: 0)
        XCTAssertEqual(StatsRowWords.tip(row, .cpu), "a (pid 1)", "one kind of core, or not told")
        row.fastShare = 0.5
        XCTAssertEqual(StatsRowWords.tip(row, .cpu), "a (pid 1)\nFast cores: 50.0% of its CPU time since the start")
        XCTAssertEqual(StatsRowWords.tip(row, .memory), "a (pid 1)")
    }

    func testThePointUnderThePointer() {
        XCTAssertEqual(StatsWhoCaused.place(0, width: 100, count: 11), 0)
        XCTAssertEqual(StatsWhoCaused.place(54, width: 100, count: 11), 5)
        XCTAssertEqual(StatsWhoCaused.place(100, width: 100, count: 11), 10)
        XCTAssertEqual(StatsWhoCaused.place(-5, width: 100, count: 11), 0)
        XCTAssertEqual(StatsWhoCaused.place(500, width: 100, count: 11), 10)
        XCTAssertTrue(StatsWhoCaused.place(5, width: 100, count: 1) == nil)
        XCTAssertTrue(StatsWhoCaused.place(5, width: 0, count: 11) == nil)
        XCTAssertTrue(StatsWhoCaused.place(.nan, width: 100, count: 11) == nil)
    }

    func testWhatAPointSays() {
        let time = Date(timeIntervalSince1970: 1_700_000_000), clock = time.formatted(date: .omitted, time: .standard)
        func words(_ key: String, _ value: Double, isScore: Bool = false) -> StatsWhoCaused.Words {
            StatsWhoCaused.words(key, StatsMoment(time: time, leader: StatsLeader(pid: 7, name: "one", value: value, isScore: isScore)))
        }
        XCTAssertEqual(words("cpu", 1.5), .init(head: clock, name: "one", value: "150%",
                                                tip: "\(clock): one (pid 7) used most CPU, where 100% is one core: 150%"))
        XCTAssertEqual(words("memory", 1_073_741_824).value, "1.0 GB")
        XCTAssertEqual(words("disk.write", 2_000_000).value, "2.0 MB/s")
        XCTAssertEqual(words("gpu", 0.25).value, "25.00%")
        XCTAssertEqual(words("power", 2).value, "2.0 W")
        XCTAssertEqual(words("power", 2, isScore: true).value, "score 2.0")
        XCTAssertEqual(StatsWhoCaused.words("cpu", nil).head, "No record of this moment")
        XCTAssertEqual(StatsWhoCaused.words("cpu", StatsMoment(time: time)).name, "No program noted")
    }
}

/// The popup itself, drawn off screen.
@MainActor
final class StatsLeadersLookTests: XCTestCase {
    private func store(_ rows: Int) -> StatsStore {
        _ = ThemeStore.shared
        let store = StatsStore(style: .default)
        store.snapshot.gpu = GPUSample(utilization: 0.4, name: "GPU", usedMemory: 0)
        store.snapshot.histories = ["gpu": (0..<120).map { Double($0) / 120 }]
        store.snapshot.topByGPU = .given((0..<rows).map { place in
            var row = ProcInfo(pid: Int32.max - Int32(place), name: "A program with a name far too long for the popup \(place)", cpu: 0, memory: 0)
            row.gpu = 1
            return row
        })
        return store
    }

    func testTheGPUPopupListsItsProgramsAtTheSameWidth() {
        for reduce in [true, false] {
            func size(_ rows: Int) -> NSSize {
                NSHostingView(rootView: StatsPopupView(module: .gpu, store: store(rows)).environment(\._accessibilityReduceMotion, reduce)).fittingSize
            }
            XCTAssertEqual(size(5).width, sz(320), accuracy: 0.5)
            XCTAssertGreaterThan(size(5).height, size(1).height + sz(40))
        }
    }

    /// Pointing changes no size, however long the name is, and what it says is drawn inside the chart.
    func testPointingTakesNoRoom() throws {
        let long = StatsMoment(time: Date(timeIntervalSince1970: 1_700_000_000),
                               leader: StatsLeader(pid: 7, name: String(repeating: "A long name ", count: 20), value: 12_345_678_901))
        func picture(_ x: CGFloat?) throws -> (NSSize, Data) {
            let chart = Color.black.frame(width: 288, height: 90)
                .modifier(StatsWhoCaused(key: "disk.write", count: 2, moments: [long, nil], x: x))
                .environment(\.colorScheme, .dark).environment(\._accessibilityReduceMotion, true)
            let host = NSHostingView(rootView: chart), size = host.fittingSize
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return (size, try XCTUnwrap(bitmap.tiffRepresentation))
        }
        let (size, plain) = try picture(nil)
        XCTAssertEqual(size, NSSize(width: 288, height: 90))
        for x: CGFloat in [0, 100, 288] {
            let (pointed, drawn) = try picture(x)
            XCTAssertEqual(pointed, size)
            XCTAssertNotEqual(drawn, plain, "at \(x)")
        }
    }
}
