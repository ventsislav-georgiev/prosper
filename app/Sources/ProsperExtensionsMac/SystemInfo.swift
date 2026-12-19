// #2750 (plan #2745 phase 5): moved from ProsperApp/Extensions/ExtensionSystemServices.swift; NetworkRoute rides along.
import AppKit
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Network
import Synchronization

// MARK: - System reads (battery / network / screen / lid)

package enum SystemInfo {

    /// "AC Power" | "Battery Power" | "" (desktop / unknown).
package static func powerSource() -> String {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return "" }
        let raw = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() as String?
        switch raw {
        case kIOPMACPowerKey: return "AC Power"
        case kIOPMBatteryPowerKey: return "Battery Power"
        default: return raw ?? ""
        }
    }

    /// Battery charge 0–100, or nil when there is no battery.
package static func batteryPercentage() -> Int? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for src in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any],
                  let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            return Int((Double(cur) / Double(max) * 100).rounded())
        }
        return nil
    }

    /// One-shot read of (source, percentage) from a SINGLE IOPS blob copy. The
    /// battery hot path (fireBattery) uses this instead of powerSource() +
    /// batteryPercentage(), which would copy the IOPS info blob twice per
    /// notification. pct is -1 when there is no battery (desktop / AC-only).
package static func powerSnapshot() -> (source: String, pct: Int) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return ("", -1) }
        let raw = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() as String?
        let source: String
        switch raw {
        case kIOPMACPowerKey: source = "AC Power"
        case kIOPMBatteryPowerKey: source = "Battery Power"
        default: source = raw ?? ""
        }
        var pct = -1
        if let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for src in sources {
                guard let desc = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any],
                      let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                      let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0
                else { continue }
                pct = Int((Double(cur) / Double(max) * 100).rounded())
                break
            }
        }
        return (source, pct)
    }

    /// All screens as top-left global frames; `main` flags the primary.
package static func screensJSON() -> String {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let arr = NSScreen.screens.map { s -> [String: Any] in
            let f = s.frame
            return [
                "x": Double(f.origin.x),
                "y": Double(primaryHeight - f.origin.y - f.height),
                "w": Double(f.width), "h": Double(f.height),
                "main": s == NSScreen.main,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }

    /// Default route up? The last path the app-wide `NetworkRoute.shared` monitor saw.
    /// Fail-open: before its first update it reports reachable, so a missing answer
    /// never fires "no network" behavior. Thread-safe, synchronous, one atomic load.
    /// Note this is the ROUTE, not the interface list: Tailscale's utun keeps its
    /// 100.x address when the physical network drops, so interface presence cannot
    /// detect a network loss.
package static func networkReachable() -> Bool { NetworkRoute.shared.reachable }

    /// Clamshell (lid) closed? Reads IOKit `AppleClamshellState`. nil when the key
    /// is unavailable (desktops). Cheap enough to poll, but the watcher below makes
    /// polling unnecessary.
package static func lidClosed() -> Bool? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let prop = IORegistryEntryCreateCFProperty(
            entry, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        else { return nil }
        return (prop.takeRetainedValue() as? Bool)
    }
}

/// Default-route state from an NWPathMonitor (replaces SCNetworkReachability on
/// 0.0.0.0, deprecated in macOS 14.4): `.satisfied` is the old `.reachable` without
/// `.connectionRequired`. The monitor runs on its own utility queue; readers on any
/// thread get the last path with one atomic load, never a wait.
package final class NetworkRoute: @unchecked Sendable {  // state is one Atomic; the rest is immutable
    /// The one app-wide monitor behind `SystemInfo.networkReachable()`, started on
    /// first use.
    package static let shared = NetworkRoute()

    /// 0 = no path seen yet, 1 = down, 2 = up.
    private let state = Atomic<UInt8>(0)
    private let onChange: (@Sendable (Bool) -> Void)?
    private let monitor: NWPathMonitor?

    /// `onChange` runs on the monitor's queue, only when reachability flips; the
    /// first path only seeds the state (SCNetworkReachability never called back on
    /// schedule either). `monitoring: false` is the test seam: feed `update` by hand.
    package init(monitoring: Bool = true, onChange: (@Sendable (Bool) -> Void)? = nil) {
        self.onChange = onChange
        monitor = monitoring ? NWPathMonitor() : nil
        monitor?.pathUpdateHandler = { [weak self] path in self?.update(path.status) }
        monitor?.start(queue: DispatchQueue(label: "prosper.network-route", qos: .utility))
    }

    /// Fail-open: true until the first path arrives.
    package var reachable: Bool { state.load(ordering: .acquiring) != 1 }

    package func update(_ status: NWPath.Status) {
        let now: UInt8 = status == .satisfied ? 2 : 1
        let was = state.exchange(now, ordering: .acquiringAndReleasing)
        if was != 0, was != now { onChange?(now == 2) }
    }
}
