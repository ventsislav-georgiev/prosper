import XCTest
@testable import StatsCore

/// #3123: made-up readers and clock; a tick is what `fire` says, on the history's own queue.
final class MacHistoryTests: XCTestCase {
    private struct Broken: Error {}

    private final class Rig: @unchecked Sendable {
        var starts = 0, stops = 0, reads = 0
        var fire: (@Sendable () -> Void)?, queue: DispatchQueue?
        var steady = 100.0, wall = Date(timeIntervalSince1970: 1_000)
        var cpu = CPUSample(total: 0.5, performance: 0, efficiency: 0, system: 0.2, user: 0.25, idle: 0.5, perCore: [])
        var disk = DiskSample(readBytesPerSec: 7, writeBytesPerSec: 8, totalRead: 0, totalWritten: 0, volumes: [])
        var fails = false
        var during: (() -> Void)?

        func history() -> MacHistory {
            MacHistory(ticks: { queue, fire in
                self.starts += 1
                self.queue = queue
                self.fire = fire
                return { self.stops += 1 }
            }, clock: { (self.steady, self.wall) }, readers: {
                MacReaders(cpu: {
                    self.reads += 1
                    self.during?()
                    if self.fails { throw Broken() }
                    return self.cpu
                }, memory: {
                    if self.fails { throw Broken() }
                    return MemorySample(total: 100, used: 40, app: 0, wired: 0, compressed: 0, free: 60, pressure: 0, swapUsed: 3)
                }, disk: { self.disk })
            })
        }
        func tick(after seconds: Double = 1, wall jump: Double? = nil) {
            steady += seconds
            wall += jump ?? seconds
            if let fire { queue?.sync(execute: fire) }
        }
    }

    private func full(_ sample: MacSample?) -> Bool { sample?.cpuSystem != nil && sample?.diskRead != nil && sample?.memoryUsed != nil }

    func testTheFirstRateIsAGapAndTheNextIsNot() {
        let rig = Rig(), history = rig.history(), token = history.hold()
        rig.tick()
        rig.tick()
        let got = history.samples()
        XCTAssertEqual(got.taken, 2)
        XCTAssertEqual(got.samples.first, MacSample(time: Date(timeIntervalSince1970: 1_001), steady: 101, memoryUsed: 40, swapUsed: 3))
        XCTAssertEqual(got.samples.last, MacSample(time: Date(timeIntervalSince1970: 1_002), steady: 102, cpuSystem: 0.2, cpuUser: 0.3,
                                                   memoryUsed: 40, swapUsed: 3, diskRead: 7, diskWrite: 8))
        token.release()
    }

    func testNothingIsReadWithoutAHolder() {
        let rig = Rig(), history = rig.history()
        XCTAssertEqual(rig.starts, 0)
        let token = history.hold()
        rig.tick()
        token.release()
        XCTAssertEqual(rig.stops, 1)
        let reads = rig.reads
        rig.tick()   // a tick that was already on its way
        XCTAssertEqual(rig.reads, reads)
        XCTAssertEqual(history.samples().samples.count, 1, "the samples stay")
    }

    func testReleasedDuringAReadingKeepsNothingOfIt() {
        let rig = Rig(), history = rig.history(), token = history.hold()
        rig.tick()
        rig.during = { token.release() }
        rig.tick()
        XCTAssertEqual(rig.reads, 2)
        XCTAssertEqual(rig.stops, 1)
        XCTAssertEqual(history.samples().taken, 1)
    }

    func testTwoHoldersAreOneTimerAndOneMayGo() {
        let rig = Rig(), history = rig.history(), one = history.hold(), two = history.hold()
        XCTAssertEqual(rig.starts, 1)
        one.release()
        one.release()   // twice is once
        XCTAssertEqual(rig.stops, 0)
        rig.tick()
        XCTAssertEqual(history.samples().taken, 1)
        two.release()
        XCTAssertEqual(rig.stops, 1)
    }

    func testAnOwnerDroppedWithoutAReleaseStopsIt() {
        let rig = Rig(), history = rig.history()
        var token: MacHistory.Token? = history.hold()
        XCTAssertTrue(token != nil)
        token = nil
        XCTAssertEqual(rig.stops, 1)
    }

    func testAReaderThatFailsIsAGapOfItsOwnValues() {
        let rig = Rig(), history = rig.history(), token = history.hold()
        rig.tick()
        rig.fails = true
        rig.tick()
        let last = history.samples().samples.last
        XCTAssertEqual(last, MacSample(time: rig.wall, steady: rig.steady, diskRead: 7, diskWrite: 8))
        rig.fails = false
        rig.tick()
        XCTAssertTrue(full(history.samples().samples.last))
        token.release()
    }

    func testStartedAgainThereIsAGap() {
        let rig = Rig(), history = rig.history(), one = history.hold()
        rig.tick()
        rig.tick()
        one.release()
        let two = history.hold()
        rig.tick()
        rig.tick()
        let samples = history.samples().samples
        XCTAssertEqual(rig.starts, 2)
        XCTAssertEqual(samples.map(full), [false, true, false, false, true])
        XCTAssertEqual(samples.dropFirst(2).first?.memoryUsed == nil, true, "memory has a gap too")
        two.release()
    }

    func testAClockThatJumpedOrStoodStillIsAGap() {
        for (seconds, wall) in [(60.0, 60.0), (1, 3_600), (1, -3_600), (0, 0), (-5, -5)] as [(Double, Double)] {
            let rig = Rig(), history = rig.history(), token = history.hold()
            rig.tick()
            rig.tick()
            rig.tick(after: seconds, wall: wall)
            let samples = history.samples().samples
            XCTAssertEqual(samples.map(full), [false, true, false, false], "\(seconds) \(wall)")
            XCTAssertEqual(samples.dropFirst(2).first?.memoryUsed == nil, true)
            token.release()
        }
    }

    func testACounterThatWentBackIsAGap() {
        let rig = Rig(), history = rig.history(), token = history.hold()
        rig.tick()
        rig.cpu = CPUSample(total: 0, performance: 0, efficiency: 0, system: 0, user: 0, idle: 1, perCore: [], isLoadKnown: false)
        rig.disk = DiskSample(readBytesPerSec: 7, writeBytesPerSec: 0, totalRead: 0, totalWritten: 0, volumes: [], isWriteKnown: false)
        rig.tick()
        XCTAssertEqual(history.samples().samples.last, MacSample(time: rig.wall, steady: rig.steady, memoryUsed: 40, swapUsed: 3, diskRead: 7))
        token.release()
    }

    func testItKeepsTheLast512() {
        let rig = Rig(), history = rig.history(), token = history.hold()
        for _ in 0..<520 { rig.tick() }
        let got = history.samples()
        XCTAssertEqual(got.taken, 520)
        XCTAssertEqual(got.samples.count, 512)
        XCTAssertEqual(got.samples.last?.time, rig.wall)
        token.release()
    }

    @MainActor func testAHolderIsToldUntilItReleases() async {
        let rig = Rig(), history = rig.history(), told = expectation(description: "told")
        let one = history.hold { told.fulfill() }
        let two = history.hold { XCTFail("released before the main thread came to it") }
        rig.tick()
        two.release()
        await fulfillment(of: [told], timeout: 10)
        one.release()
    }

    /// Held under the lock, this would wait for itself.
    func testABlockThatOwnsAnotherTokenGoesWithItsOwn() {
        final class Owner: @unchecked Sendable { var token: MacHistory.Token? }
        let rig = Rig(), history = rig.history()
        var owner: Owner? = Owner()
        owner?.token = history.hold()
        let one = history.hold { [owner] in _ = owner }
        owner = nil
        XCTAssertEqual(rig.stops, 0)
        one.release()
        XCTAssertEqual(rig.stops, 1)
    }

    /// The real timer and the real readers, once: they fit together and the second reading has rates.
    func testTheRealOneTakesSamples() throws {
        let history = MacHistory(), told = expectation(description: "two samples")
        told.expectedFulfillmentCount = 2
        told.assertForOverFulfill = false
        let token = history.hold { told.fulfill() }
        wait(for: [told], timeout: 20)
        token.release()
        let samples = history.samples().samples
        XCTAssertGreaterThanOrEqual(samples.count, 2)
        XCTAssertGreaterThan(samples.first?.memoryUsed ?? 0, 0)
        XCTAssertTrue(samples.first?.cpuUser == nil)
    }
}
