import XCTest

@testable import ProsperApp
@testable import StatsCore

/// #189: a value that fits its reserved room never moves the item's width (each length write lays out the whole menu bar).
@MainActor
final class StatsWidthGateTests: XCTestCase {
    private func battery(_ charge: Double) -> StatsSnapshot {
        var s = StatsSnapshot()
        s.battery = BatterySample(charge: charge, isCharging: false, isPluggedIn: false,
                                  timeToEmpty: 10, timeToFull: -1, cycleCount: 1,
                                  health: 0.9, powerWatts: -5, temperature: 30)
        return s
    }

    /// The lengths an item asks for, one sample after the other; nil: it stays.
    private func lengths(_ m: StatsModule, _ samples: [StatsSnapshot]) -> [CGFloat?] {
        let view = StatsItemView(m)
        var length: CGFloat = -1   // NSStatusItem.variableLength
        return samples.map { s in
            let new = view.take(s, style: .default, length: length)
            length = new ?? length
            return new
        }
    }

    func testValueTickDoesNotResizeFixedWidthWidget() {
        let all = lengths(.battery, [battery(0.07), battery(1), battery(0.5)])
        XCTAssertGreaterThan(all.first.flatMap { $0 } ?? 0, 10, "first sight measures")
        XCTAssertEqual(all.dropFirst().compactMap { $0 }, [])
    }

    /// #3146: a whole Mac may use more than 100 W; from there on the tenth goes, not the room of the neighbours.
    func testPowerHoldsItsWidth() {
        let samples = [nil, 9.9, 99.94, 99.96, 123.4].map { watts in
            var s = StatsSnapshot()
            s.power = watts.map { PowerSample(wholeMacWatts: $0) }
            return s
        }
        XCTAssertEqual(lengths(.power, samples).compactMap { $0 }.count, 1)
    }

    func testNetworkGrowsAndShrinksWithItsRates() {
        func net(_ down: Double) -> StatsSnapshot {
            var s = StatsSnapshot()
            s.network = NetworkSample(uploadBytesPerSec: 10, downloadBytesPerSec: down, totalUploaded: 0, totalDownloaded: 0)
            return s
        }
        let all = lengths(.network, [net(10), net(9_000), net(888_800_000), net(888_800_000), net(10)])
        XCTAssertEqual(all.map { $0 != nil }, [true, false, true, false, true])
        XCTAssertGreaterThan(all.dropFirst(2).first.flatMap { $0 } ?? 0, all.first.flatMap { $0 } ?? 0)
    }

    /// #237: a duplicated persisted order must create one item per module (first occurrence wins); a second item would leak.
    /// #240: after a teardown the item is made anew, and a new one is measured (`take` above, first sample).
    func testDuplicatedOrderAdmitsOnce() {
        XCTAssertEqual(StatsController.missing([.cpu, .memory, .cpu], live: []), [.cpu, .memory])
        XCTAssertEqual(StatsController.missing([.memory, .gpu, .gpu], live: [.memory]), [.gpu])
        XCTAssertEqual(StatsController.missing([.cpu, .memory], live: [.cpu, .memory]), [], "live items are not re-created")
    }
}
