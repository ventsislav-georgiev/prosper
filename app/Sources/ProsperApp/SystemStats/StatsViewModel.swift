// Shared observable state for every System Stats view (menu-bar widgets +
// popover). The controller pushes a fresh snapshot here once per poll tick on
// the main thread; the popover observes this one object and the controller hands
// the same snapshot to each menu bar item, so both show a single source of truth.

import SwiftUI
import StatsCore

@MainActor
final class StatsStore: ObservableObject {
    @Published var snapshot = StatsSnapshot()
    @Published var style: StatsWidgetStyle

    init(style: StatsWidgetStyle) { self.style = style }

    /// History for a metric — read straight off the delivered snapshot (no cross-
    /// queue hop; the poller already snapshotted its rings onto it).
    func history(_ key: String) -> [Double] { snapshot.histories[key] ?? [] }
}

// MARK: - Number formatting (allocation-light, no NumberFormatter on the hot path)

enum StatsFormat {
    /// Compact bytes/sec for the menu bar: "1.2M", "840K", "12B".
    static func rate(_ bytesPerSec: Double) -> String {
        let v = max(0, bytesPerSec)
        if v >= 1_000_000_000 { return String(format: "%.1fG", v / 1_000_000_000) }
        if v >= 1_000_000 { return String(format: "%.1fM", v / 1_000_000) }
        if v >= 1_000 { return String(format: "%.0fK", v / 1_000) }
        return String(format: "%.0fB", v)
    }

    /// Menu-bar rate with a spaced unit, exelban-style: "98 KB/s", "1.2 MB/s".
    static func rateMenu(_ bytesPerSec: Double) -> String {
        let v = max(0, bytesPerSec)
        if v >= 1_000_000_000 { return String(format: "%.1f GB/s", v / 1_000_000_000) }
        if v >= 1_000_000 { return String(format: "%.1f MB/s", v / 1_000_000) }
        if v >= 1_000 { return String(format: "%.0f KB/s", v / 1_000) }
        return String(format: "%.0f B/s", v)
    }

    /// A NaN, infinite or out-of-Int-range value shows as no value (the em dash), never a trap (R1050-1).
    static func percent(_ fraction: Double) -> String {
        guard let n = Int(exactly: (fraction * 100).rounded()) else { return "\u{2014}" }
        return "\(n)%"
    }
    static func temp(_ celsius: Double) -> String { String(format: "%.0f°", celsius) }
    /// #3151: a temperature everywhere but in the menu bar and in the ring of the popup: "37 °C". The sensors are not right to a tenth.
    static func tempWhole(_ celsius: Double) -> String { String(format: "%.0f °C", celsius) }
    static func volts(_ v: Double) -> String { String(format: "%.3fV", v) }
    static func amps(_ a: Double) -> String { String(format: "%.2fA", a) }
    static func watts(_ w: Double) -> String { String(format: "%.1fW", w) }

    static func bytes(_ count: Double) -> String {
        let v = max(0, count)
        if v >= 1_099_511_627_776 { return String(format: "%.1f TB", v / 1_099_511_627_776) }      // #3151
        if v >= 1_073_741_824 { return String(format: "%.1f GB", v / 1_073_741_824) }
        if v >= 1_048_576 { return String(format: "%.0f MB", v / 1_048_576) }
        return String(format: "%.0f KB", v / 1024)
    }
}

// MARK: - Module presentation

extension StatsModule {
    var shortLabel: String {
        switch self {
        case .cpu: "CPU"; case .memory: "RAM"; case .network: "NET"
        case .disk: "Disk"
        case .gpu: "GPU"; case .power: "Power"; case .sensors: "Sensor"; case .battery: "BAT"
        }
    }

    var sfSymbol: String {
        switch self {
        case .cpu: "cpu"; case .memory: "memorychip"; case .network: "network"
        case .disk: "internaldrive"
        case .gpu: "display"; case .power: "bolt.fill"; case .sensors: "thermometer.medium"; case .battery: "battery.100"
        }
    }

    var historyKey: String? {
        switch self {
        case .cpu: "cpu"; case .memory: "memory"; case .gpu: "gpu"; case .power: "power"
        case .disk: "disk.used"
        case .network, .sensors, .battery: nil
        }
    }

    /// The 0…1 value the threshold ramp keys off (1 = "hot"). nil if the module
    /// isn't ramp-driven (network uses channel colours).
    func rampValue(_ s: StatsSnapshot) -> Double? {
        switch self {
        case .cpu: return s.cpu?.total
        case .memory: return s.memory?.usedFraction
        case .disk: return s.disk?.usedFraction
        case .gpu: return s.gpu?.utilization
        // Normalize temp to 0…1 over a 30–100 °C comfort→hot band.
        case .sensors: return s.headlineTemperature(pinned: Preferences.sensorsHeadlineSensor).map { min(1, max(0, ($0 - 30) / 70)) }
        case .battery: return s.battery.map { 1 - $0.charge }   // ramp reddens as it drains
        // #3146: a whole Mac uses more than its chip: 120 W is a large laptop at full load, whose 65 W of a busy hour are then
        // half and whose idle 10 W still move.
        case .power: return s.power.flatMap { power in power.watts.map { min(1, $0 / (power.wholeMacWatts == nil ? 60 : 120)) } }
        case .network: return nil
        }
    }

    /// Widest string the primary text can ever be, used to reserve a FIXED widget
    /// width so the menu-bar item doesn't resize (and shove its neighbours) as the
    /// value changes. Monospaced digits make every same-length string equal-width,
    /// so the worst case is just "max digits + unit".
    func primaryWidthSample() -> String {
        switch self {
        case .cpu, .memory, .disk, .gpu, .battery: return "100%"
        case .sensors: return "100°"
        case .power: return "99.9W"
        case .network: return ""
        }
    }

    /// Primary menu-bar text (non-network). Empty string if no sample yet.
    func primaryText(_ s: StatsSnapshot, showUnit: Bool) -> String {
        switch self {
        case .cpu: return s.cpu.map { StatsFormat.percent($0.total) } ?? "—"
        case .memory: return s.memory.map { StatsFormat.percent($0.usedFraction) } ?? "—"
        case .disk: return s.disk.map { StatsFormat.percent($0.usedFraction) } ?? "—"
        case .gpu: return s.gpu.map { StatsFormat.percent($0.utilization) } ?? "—"
        case .sensors: return s.headlineTemperature(pinned: Preferences.sensorsHeadlineSensor).map { StatsFormat.temp($0) } ?? "—"
        case .battery: return s.battery.map { StatsFormat.percent($0.charge) } ?? "—"
        // #3146: from 100 W on without the tenth, so that the width holds.
        case .power: return s.power?.watts.map { $0 < 99.95 ? StatsFormat.watts($0) : String(format: "%.0fW", $0) } ?? "—"
        case .network: return ""   // rendered as two channels
        }
    }
}
