// Network throughput via `getifaddrs` AF_LINK byte counters.
//
// Rates the delta of each non-loopback link interface over elapsed monotonic time and sums them. First read seeds the
// baseline (0 rate). macOS gives other programs only the low 32 bits of these counters, rounded to 1 KB, also through
// the 64-bit call: they turn over every ~4 GB and say nothing about the time since boot. #3137: each adapter is
// compared with itself, so one that comes or goes no longer looks like gigabytes. #3139: what goes through a VPN is
// counted in the tunnel and again in Wi-Fi or Ethernet, so the sum leaves the tunnel out.

import Foundation
import Darwin
import SystemConfiguration
import CoreWLAN

/// #3137: one adapter as the kernel counts it.
struct NetworkCounter {
    /// A made-again adapter of the same name has another index.
    struct ID: Hashable { let name: String, index: UInt32 }
    let id: ID
    var received: UInt32, sent: UInt32

    /// Both fall when an adapter begins again. When one turns over the other goes on: also a fast download sends answers.
    /// Few bytes explain a turn-over of both.
    func beganAgain(after before: NetworkCounter) -> Bool {
        received <= before.received && sent <= before.sent && max(received &- before.received, sent &- before.sent) > 1 << 30
    }
}

/// #3137: the part of one adapter in a `NetworkSample`.
public struct NetworkAdapter: Sendable, Equatable {
    /// "en0"
    public let name: String
    /// Bytes per second. nil: there is no usable reading before this one.
    public var receive: Double?, send: Double?
    /// Bytes since the reader began.
    public var received: UInt64, sent: UInt64
    /// It has moved bytes since this Mac was started, perhaps before the reader began.
    public var hasMoved: Bool
    /// #3139: its bytes also pass through another adapter, so no sum may count them.
    public var isInside: Bool

    public init(name: String, receive: Double? = nil, send: Double? = nil, received: UInt64 = 0, sent: UInt64 = 0, hasMoved: Bool = true,
                isInside: Bool = false) {
        self.name = name; self.receive = receive; self.send = send
        self.received = received; self.sent = sent; self.hasMoved = hasMoved; self.isInside = isInside
    }

    /// Tunnels, then what joins or divides other adapters (the members of a bond are the en adapters), then virtual machines.
    // shortcut: a ppp over an old serial modem has no adapter under it and is not counted; better when somebody has one.
    private static let inside: Set<String> = ["utun", "ipsec", "ppp", "gif", "stf", "tun", "tap", "bridge", "bond", "vlan", "vmenet", "feth"]

    /// #3139: by the letters before the number, compared whole. A name nobody knows is counted.
    static func isInside(_ name: String) -> Bool {
        inside.contains(String(name.prefix { !("0"..."9").contains($0) }))
    }
}

public struct NetworkReader: StatsReader {
    private var last: [NetworkCounter.ID: NetworkCounter] = [:]
    /// By name: an adapter that comes back goes on.
    private var moved: [String: (received: UInt64, sent: UInt64)] = [:]
    private var prevTime: Double = 0
    private var seeded = false
    private var cumIn: UInt64 = 0
    private var cumOut: UInt64 = 0
    private let now: () -> Double, counters: () -> [NetworkCounter]?
    /// #3429: it changes with the pace of the readings.
    var longest: Double
    // Held once, not rebuilt each tick: the dynamic-store session and the CoreWLAN
    // client are designed to persist. Link identity (interface/IP/SSID) is resolved
    // on a coarse cadence — it changes on the order of seconds-to-never, not 1 Hz.
    private let scStore: SCDynamicStore?
    private let wifi: CWWiFiClient?
    private var link: (name: String?, ipv4: String?, ssid: String?) = (nil, nil, nil)
    private var linkTick = 0

    public init(now: @escaping () -> Double = NetworkReader.monotonicSeconds) {
        self.init(now: now, link: true)
    }

    /// `link`: false asks for no address and no Wi-Fi name. More than `longest` seconds between two readings are not counted.
    init(now: @escaping () -> Double = NetworkReader.monotonicSeconds, link: Bool, longest: Double = .infinity,
         counters: @escaping () -> [NetworkCounter]? = NetworkReader.live) {
        self.now = now
        self.counters = counters
        self.longest = longest
        self.scStore = link ? SCDynamicStoreCreate(nil, "prosper.net" as CFString, nil, nil) : nil
        self.wifi = link ? CWWiFiClient.shared() : nil
    }

    public static func monotonicSeconds() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000
    }

    public mutating func read() throws -> NetworkSample {
        guard let counters = counters() else { throw StatsError.unavailable("getifaddrs") }
        let t = now(), dt = t - prevTime
        let follows = seeded && dt > 0 && dt <= longest
        var dIn: UInt64 = 0, dOut: UInt64 = 0, isKnown = follows, adapters: [NetworkAdapter] = []
        for one in counters {
            var adapter = NetworkAdapter(name: one.id.name, hasMoved: one.received != 0 || one.sent != 0,
                                         isInside: NetworkAdapter.isInside(one.id.name))
            // One that just came has no reading before: it counts from here on.
            if follows, let before = last[one.id] {
                let isNew = one.beganAgain(after: before)
                let received = isNew ? nil : Self.moved(before.received, one.received, in: dt), sent = isNew ? nil : Self.moved(before.sent, one.sent, in: dt)
                adapter.receive = received.map { Double($0) / dt }
                adapter.send = sent.map { Double($0) / dt }
                if !adapter.isInside {
                    if received == nil || sent == nil { isKnown = false }
                    dIn += received ?? 0
                    dOut += sent ?? 0
                }
                moved[one.id.name, default: (0, 0)].received += received ?? 0
                moved[one.id.name, default: (0, 0)].sent += sent ?? 0
            }
            (adapter.received, adapter.sent) = moved[one.id.name] ?? (0, 0)
            adapters.append(adapter)
        }
        last = Dictionary(counters.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        prevTime = t
        cumIn += dIn; cumOut += dOut

        // ~10 s; identity rarely changes. Not on the first read.
        if seeded, scStore != nil {
            if linkTick % 10 == 0 { link = primaryLink() }
            linkTick += 1
        }
        seeded = true
        return NetworkSample(
            uploadBytesPerSec: follows ? Double(dOut) / dt : 0,
            downloadBytesPerSec: follows ? Double(dIn) / dt : 0,
            totalUploaded: cumOut,
            totalDownloaded: cumIn,
            interfaceName: link.name, ipv4: link.ipv4, ssid: link.ssid, adapters: adapters, isKnown: isKnown)
    }

    /// The bytes between two readings of a counter. nil: more than 25 GB/s, which is above any Mac's link.
    static func moved(_ before: UInt32, _ now: UInt32, in seconds: Double) -> UInt64? {
        let bytes = UInt64(now &- before)
        return Double(bytes) <= 25_000_000_000 * seconds ? bytes : nil
    }

    /// The default-route interface plus its IPv4 and (if Wi-Fi) SSID. All nil-able:
    /// SSID needs Location authorization on recent macOS and is simply omitted when
    /// unavailable. Uses the held store/client — see the cadence note in read().
    func primaryLink() -> (name: String?, ipv4: String?, ssid: String?) {
        guard let store = scStore,
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let name = global["PrimaryInterface"] as? String
        else { return (nil, nil, nil) }
        let ssid = wifi?.interface(withName: name)?.ssid()
        return (name, Self.ipv4(for: name), ssid)
    }

    /// First AF_INET address bound to `iface`. Internal for SystemStringDecodeTests (#1003).
    static func ipv4(for iface: String) -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            guard let addr = cur.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: cur.pointee.ifa_name) == iface else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        return nil
    }

    /// Each non-loopback link-layer interface. nil: macOS gave no list.
    static func live() -> [NetworkCounter]? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var found: [NetworkCounter] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            guard let addr = cur.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_LINK) else { continue }
            let name = String(cString: cur.pointee.ifa_name)
            if name.hasPrefix("lo") { continue }   // loopback
            guard let data = cur.pointee.ifa_data else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            let index = addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { UInt32($0.pointee.sdl_index) }
            found.append(NetworkCounter(id: .init(name: name, index: index), received: d.ifi_ibytes, sent: d.ifi_obytes))
        }
        return found
    }
}
