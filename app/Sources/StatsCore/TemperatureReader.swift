// #3143: the temperatures and the fans for the history. Looking only: of the SMC nothing but reading calls is used here.
//
// Names, aggregates and the sane range are those of System Stats: `PowerSensorReader`, `IOHIDSensors`, `tempAggregates`.

import Foundation
import SMCKit

extension TempSensor {
    /// A sensor that says anything else is not told.
    public static func isSane(_ celsius: Double) -> Bool { celsius > 0 && celsius < 150 }

    /// What this Mac tells: the named sensors of the SMC, and where they have no processor (a chip without a table) also
    /// those of the HID system, which take about 75 ms.
    static func all(smc: [TempSensor], hid: () -> [TempSensor]) -> [TempSensor] {
        smc.contains { $0.name.hasPrefix("CPU ") } ? smc : smc + hid()
    }
}

public struct FanSpeed: Sendable, Equatable, Identifiable {
    /// The number the Mac gives it, from 0.
    public let id: Int
    /// 0: it stands still. nil: not told.
    public let rpm: Double?
    /// nil: this Mac does not tell its limits.
    public let lowest: Double?, highest: Double?

    /// The range is that of `FanInfo.current`.
    public init(id: Int, rpm: Double?, lowest: Double? = nil, highest: Double? = nil) {
        func sane(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 >= 0 && $0 < 20_000 ? $0 : nil } }
        self.id = id
        self.rpm = sane(rpm)
        let limits: (Double, Double)? = sane(lowest).flatMap { low in sane(highest).flatMap { $0 > low ? (low, $0) : nil } }
        (self.lowest, self.highest) = (limits?.0, limits?.1)
    }
}

/// One reading.
public struct MacHeat: Sendable, Equatable {
    public var sensors: [TempSensor], fans: [FanSpeed]
    public init(sensors: [TempSensor] = [], fans: [FanSpeed] = []) {
        self.sensors = sensors.filter { TempSensor.isSane($0.celsius) }
        self.fans = fans
    }
    var isTold: Bool { !sensors.isEmpty || fans.contains { $0.rpm != nil } }
}

/// On an M4 Pro the processor's and the GPU's sensors take 3.5 ms, all named ones 5 ms, two fans 1.3 ms.
final class TemperatureReader {
    private let smc = PowerSensorReader(), fans = (try? SMC()).map { SMCFanController($0) }
    private lazy var hid = IOHIDSensors()
    private var limits: [Int: FanBounds] = [:]

    /// `all` false: only what the two graphs need. `isNew`: the last reading is too old to stand for a core that sleeps now.
    func read(all: Bool, isNew: Bool) -> MacHeat {
        if isNew { smc?.forget() }
        let named = smc?.temperatures { all || $0.hasPrefix("CPU ") || $0.hasPrefix("GPU ") } ?? []
        return MacHeat(sensors: TempSensor.all(smc: named) { hid?.read() ?? [] }, fans: readFans())
    }

    private func readFans() -> [FanSpeed] {
        guard let fans else { return [] }
        return (0..<fans.fanCount()).map { place in
            let limit = limits[place] ?? fans.bounds(place)
            limits[place] = limit
            return FanSpeed(id: place, rpm: fans.currentRPM(place), lowest: limit?.min, highest: limit?.max)
        }
    }
}
