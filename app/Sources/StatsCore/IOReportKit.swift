// Power telemetry via the private IOReport framework — CPU / GPU / ANE Watts.
//
// IOReport exposes an "Energy Model" channel group whose per-channel values are
// energy (millijoules) accumulated over a sample interval; power = ΔmJ / Δt.
// Resolved by dlsym from /usr/lib/libIOReport.dylib so nothing private is
// linked at build time. Prosper is not sandboxed, so the dylib loads.
//
// SAFETY: every @convention(c) signature here is load-bearing — a wrong arity
// or type segfaults at CALL time, not link time. These match the canonical
// reverse-engineered IOReport ABI (same as exelban/stats Energy.swift). The
// `IOReportIterate` block is @convention(block). Validated by ioreport2_probe
// before being wired into the app. Any failure path returns nil, never crashes.

import Foundation
import CoreFoundation

/// #3146: joules since the last reading, as the chip's counters moved. nil: no such counter, or nothing to compare with.
struct ChipEnergy: Equatable {
    var cpu: Double?, gpu: Double?, ane: Double?, dram: Double?

    /// The AGGREGATE channels by exact name (summing substrings double-counts: "GPU Energy" duplicates "GPU", and per-core
    /// EACC_/PACC_ channels roll up into "CPU Energy"). nil: a channel that is not used.
    static func part(_ channel: String) -> WritableKeyPath<ChipEnergy, Double?>? {
        switch channel {
        case "CPU Energy": \.cpu
        case "GPU Energy": \.gpu
        case "ANE", "ANE Energy": \.ane
        case "DRAM", "DRAM Energy": \.dram
        default: nil
        }
    }
}

public final class IOReportKit {
    // Opaque handles are raw pointers.
    private typealias CopyChannelsT = @convention(c)
        (CFString?, CFString?, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias MergeT = @convention(c)
        (CFMutableDictionary?, CFMutableDictionary?) -> Void
    private typealias CreateSubT = @convention(c)
        (UnsafeMutableRawPointer?, CFMutableDictionary?,
         UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?, UInt64, CFTypeRef?) -> Unmanaged<AnyObject>?
    private typealias CreateSamplesT = @convention(c)
        (AnyObject?, CFMutableDictionary?, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias DeltaT = @convention(c)
        (CFDictionary?, CFDictionary?, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias IterateT = @convention(c)
        (CFDictionary?, @convention(block) (CFDictionary?) -> Int32) -> Void
    private typealias GetNameT = @convention(c) (CFDictionary?) -> Unmanaged<CFString>?
    private typealias GetIntT = @convention(c) (CFDictionary?, Int32) -> Int64
    private typealias GetUnitT = @convention(c) (CFDictionary?) -> Unmanaged<CFString>?

    private let copyChannels: CopyChannelsT
    private let createSub: CreateSubT
    private let createSamples: CreateSamplesT
    private let delta: DeltaT
    private let iterate: IterateT
    private let getName: GetNameT
    private let getInt: GetIntT
    private let getUnit: GetUnitT

    private let subscription: AnyObject
    private let channels: CFMutableDictionary
    private var prevSample: CFDictionary?

    public init?() {
        guard let h = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func sym(_ n: String) -> UnsafeMutableRawPointer? { dlsym(h, n) }
        guard let pCopy = sym("IOReportCopyChannelsInGroup"),
              let pSub  = sym("IOReportCreateSubscription"),
              let pSamp = sym("IOReportCreateSamples"),
              let pDelt = sym("IOReportCreateSamplesDelta"),
              let pIter = sym("IOReportIterate"),
              let pName = sym("IOReportChannelGetChannelName"),
              let pInt  = sym("IOReportSimpleGetIntegerValue"),
              let pUnit = sym("IOReportChannelGetUnitLabel")
        else { return nil }

        self.copyChannels  = unsafeBitCast(pCopy, to: CopyChannelsT.self)
        self.createSub     = unsafeBitCast(pSub, to: CreateSubT.self)
        self.createSamples = unsafeBitCast(pSamp, to: CreateSamplesT.self)
        self.delta         = unsafeBitCast(pDelt, to: DeltaT.self)
        self.iterate       = unsafeBitCast(pIter, to: IterateT.self)
        self.getName       = unsafeBitCast(pName, to: GetNameT.self)
        self.getInt        = unsafeBitCast(pInt, to: GetIntT.self)
        self.getUnit       = unsafeBitCast(pUnit, to: GetUnitT.self)

        guard let all = copyChannels("Energy Model" as CFString, nil, 0)?.takeRetainedValue() else { return nil }
        let chans = Self.onlyUsed(all)
        self.channels = chans
        var subbed: Unmanaged<CFMutableDictionary>?
        guard let sub = createSub(nil, chans, &subbed, 0, nil)?.takeRetainedValue() else { return nil }
        self.subscription = sub
        _ = subbed?.takeRetainedValue()   // balance the +1 from the out-param
    }

    /// #3146: the group without the channels nobody reads (an M4 Pro has 278, of which 4 are used): a reading costs less.
    /// A list of another shape than `LegendChannel = (id, format, name)`, and one with none of the used, stays as it is.
    static func onlyUsed(_ all: CFMutableDictionary) -> CFMutableDictionary {
        let key = "IOReportChannels", group = all as NSMutableDictionary
        guard let channels = group[key] as? [NSDictionary] else { return all }
        let used = channels.filter { channel in
            guard let legend = channel["LegendChannel"] as? [Any], legend.count > 2, let name = legend[2] as? String else { return false }
            return ChipEnergy.part(name) != nil
        }
        guard !used.isEmpty, let few = group.mutableCopy() as? NSMutableDictionary else { return all }
        few[key] = used as NSArray
        return few as CFMutableDictionary
    }

    /// The first call only begins to count: every part is nil. nil: no sample was taken, so the next one counts from the
    /// same moment.
    func energy() -> ChipEnergy? {
        guard let cur = createSamples(subscription, channels, nil)?.takeRetainedValue() else { return nil }
        defer { prevSample = cur }
        var energy = ChipEnergy()
        guard let prev = prevSample, let d = delta(prev, cur, nil)?.takeRetainedValue() else { return energy }

        // Scale per-channel by its unit label — the Energy Model mixes mJ / µJ / nJ.
        iterate(d) { [getName, getInt, getUnit] ch in
            guard let ch else { return 0 }
            // Get-rule (+0): use takeUnretainedValue, NOT takeRetainedValue —
            // the latter over-releases the CFString and segfaults under load.
            let name = (getName(ch)?.takeUnretainedValue() as String?) ?? ""
            guard let part = ChipEnergy.part(name) else { return 0 }
            let unit = (getUnit(ch)?.takeUnretainedValue() as String?) ?? "mJ"
            let scale: Double = unit == "nJ" ? 1e9 : (unit == "uJ" || unit == "µJ" ? 1e6 : 1e3)
            // An Ultra may have a name more than once.
            energy[keyPath: part] = (energy[keyPath: part] ?? 0) + Double(getInt(ch, 0)) / scale
            return 0
        }
        return energy
    }
}
