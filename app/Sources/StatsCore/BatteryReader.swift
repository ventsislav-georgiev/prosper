// Battery via public IOPowerSources + the AppleSmartBattery IORegistry.
//
// IOPowerSources gives charge %, charging state, time-to-empty/full. The
// AppleSmartBattery registry adds cycle count, health, instantaneous
// power (V×A), and battery temperature. Desktops/displays without a battery
// → read() throws .unavailable (caller hides the module).

import Foundation
import IOKit
import IOKit.ps
import SMCKit

public struct BatterySample: Sendable, Equatable {
    public let charge: Double          // 0...1
    public let isCharging: Bool
    public let isPluggedIn: Bool
    public let timeToEmpty: Int        // minutes, -1 = calculating
    public let timeToFull: Int         // minutes, -1 = calculating
    public let cycleCount: Int
    public let health: Double           // 0...1 (maxCapacity / designCapacity)
    public let powerWatts: Double       // + charging, − discharging
    public let temperature: Double      // °C (NaN if unknown)
    public let voltage: Double          // V (NaN if unknown)
    public let amperage: Double         // A, signed; <0 discharging (NaN if unknown)
    public let currentCapacity: Int     // mAh now (0 if unknown)
    public let maxCapacity: Int         // mAh full (0 if unknown)
    public let adapterWatts: Double     // power-adapter rating, 0 if none/unknown
    public let designCapacity: Int      // #3142: mAh full when new (0 if unknown)
    public init(charge: Double, isCharging: Bool, isPluggedIn: Bool,
                timeToEmpty: Int, timeToFull: Int, cycleCount: Int, health: Double,
                powerWatts: Double, temperature: Double,
                voltage: Double = .nan, amperage: Double = .nan,
                currentCapacity: Int = 0, maxCapacity: Int = 0, adapterWatts: Double = 0, designCapacity: Int = 0) {
        self.charge = charge; self.isCharging = isCharging; self.isPluggedIn = isPluggedIn
        self.timeToEmpty = timeToEmpty; self.timeToFull = timeToFull
        self.cycleCount = cycleCount; self.health = health
        self.powerWatts = powerWatts; self.temperature = temperature
        self.voltage = voltage; self.amperage = amperage
        self.currentCapacity = currentCapacity; self.maxCapacity = maxCapacity
        self.adapterWatts = adapterWatts; self.designCapacity = designCapacity
    }
}

public struct BatteryReader: StatsReader {
    public init() {}

    /// #3143: opened at the first battery that does not tell its temperature itself, and kept.
    private lazy var smc = try? SMC()

    public mutating func read() throws -> BatterySample {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
              let src = list.first,
              let desc = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any]
        else { throw StatsError.unavailable("no power source (desktop?)") }

        let cur = (desc[kIOPSCurrentCapacityKey] as? Int) ?? 0
        let mx  = (desc[kIOPSMaxCapacityKey] as? Int) ?? 100
        let charge = mx > 0 ? Double(cur) / Double(mx) : 0
        let state = (desc[kIOPSPowerSourceStateKey] as? String) ?? ""
        let pluggedIn = state == kIOPSACPowerValue
        let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false

        let reg = Self.smartBattery { key in smc?.read(key)?.double }
        return BatterySample(
            charge: min(1, max(0, charge)),
            isCharging: charging,
            isPluggedIn: pluggedIn,
            timeToEmpty: (desc[kIOPSTimeToEmptyKey] as? Int) ?? -1,
            timeToFull: (desc[kIOPSTimeToFullChargeKey] as? Int) ?? -1,
            cycleCount: reg.cycleCount,
            health: reg.health,
            powerWatts: reg.watts,
            temperature: reg.temperature,
            voltage: reg.voltage,
            amperage: reg.amperage,
            currentCapacity: reg.currentCapacity,
            maxCapacity: reg.maxCapacity,
            adapterWatts: reg.adapterWatts,
            designCapacity: reg.designCapacity)
    }

    private struct SmartBattery {
        var cycleCount = 0; var health = Double.nan; var watts = 0.0; var temperature = Double.nan
        var voltage = Double.nan; var amperage = Double.nan
        var currentCapacity = 0; var maxCapacity = 0; var adapterWatts = 0.0; var designCapacity = 0
    }

    /// #3142: in mAh, 0: not told. macOS 27 has them in "BatteryData", older ones beside it. The nominal one is what macOS's own
    /// "Maximum Capacity" is made of. `MaxCapacity` is mAh on an Intel Mac and a plain 100 (percent) on Apple silicon.
    static func capacities(_ d: [String: Any]) -> (design: Int, full: Int, now: Int) {
        let inner = d["BatteryData"] as? [String: Any] ?? [:]
        func value(_ keys: String...) -> Int {
            for key in keys { if let one = (d[key] ?? inner[key]) as? Int, one > 0 { return one } }
            return 0
        }
        let old = value("MaxCapacity") > 100
        return (value("DesignCapacity"), value("NominalChargeCapacity", "AppleRawMaxCapacity", old ? "MaxCapacity" : ""),
                value("AppleRawCurrentCapacity", old ? "CurrentCapacity" : ""))
    }

    /// #3143: in °C, NaN: not told. The first that is sane: AppleSmartBattery, its "BatteryData", and the SMC, which is the only
    /// one on macOS 27.
    static func temperature(_ d: [String: Any], smc: (String) -> Double?) -> Double {
        let inner = d["BatteryData"] as? [String: Any]
        for place in [d, inner] {
            if let hundredths = place?["Temperature"] as? Int, TempSensor.isSane(Double(hundredths) / 100) { return Double(hundredths) / 100 }
        }
        for key in PowerSensorReader.batteryKeys {
            if let celsius = smc(key), PowerSensorReader.isSane(celsius) { return celsius }
        }
        return .nan
    }

    private static func smartBattery(smc: (String) -> Double?) -> SmartBattery {
        var out = SmartBattery()
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != 0 else { return out }
        defer { IOObjectRelease(svc) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any] else { return out }

        out.cycleCount = (d["CycleCount"] as? Int) ?? 0
        let held = capacities(d)
        (out.designCapacity, out.maxCapacity, out.currentCapacity) = (held.design, held.full, held.now)
        if held.design > 0, held.full > 0 { out.health = min(1, Double(held.full) / Double(held.design)) }
        // Voltage (mV) × Amperage (mA, signed) → W. Amperage<0 = discharging.
        if let mV = d["Voltage"] as? Int {
            out.voltage = Double(mV) / 1000.0
            if let raw = d["Amperage"] as? Int {
                // Some models report the signed 16-bit current as a big unsigned int
                // (discharge ~ 64000 instead of −1500). Sign-extend; real currents
                // (±~3000 mA) fit Int16, so valid values pass through unchanged.
                let mA = Int(Int16(truncatingIfNeeded: raw))
                out.amperage = Double(mA) / 1000.0
                out.watts = out.voltage * out.amperage
            }
        }
        out.temperature = temperature(d, smc: smc)
        // Adapter wattage lives in the AdapterDetails sub-dict when plugged in.
        if let adapter = d["AdapterDetails"] as? [String: Any],
           let w = adapter["Watts"] as? Int { out.adapterWatts = Double(w) }
        return out
    }
}
