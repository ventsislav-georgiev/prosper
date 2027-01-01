// #3137: what the network page says of an adapter beside its bytes: name, link state, link speed.
//
// Only that: no address, no Wi-Fi name, no hardware address, nothing asked from another host. Read while the page is seen.
// #3578: and, for the window about one adapter, its kind, its largest packet and its counts of packets. Nothing else either.

import Darwin
import Foundation
import SystemConfiguration

public struct NetworkLink: Sendable, Equatable {
    /// As System Settings has it: "Wi-Fi". nil: it has none for this adapter, as for a tunnel.
    public var name: String?
    /// nil: not known.
    public var isConnected: Bool?
    /// Bits per second. nil: the adapter does not say, or it is not connected.
    public var speed: Double?

    public init(name: String? = nil, isConnected: Bool? = nil, speed: Double? = nil) {
        self.name = name; self.isConnected = isConnected; self.speed = speed
    }
}

/// #3578: what the kernel says of one adapter. Its bytes are not here: other programs get only their low 32 bits (NetworkReader).
public struct NetworkDetail: Sendable, Equatable {
    public var link: NetworkLink
    /// "Ethernet". nil: not known.
    public var kind: String?
    /// Bytes. nil: not told.
    public var largestPacket: UInt32?
    /// Since the adapter began: for most of them since the Mac started.
    public var packetsReceived: UInt64, packetsSent: UInt64
    /// 0 also where the driver of the adapter does not count them.
    public var multicastReceived: UInt64, multicastSent: UInt64
    public var lostIn: UInt64, errorsIn: UInt64, errorsOut: UInt64, collisions: UInt64

    public init(link: NetworkLink = NetworkLink(), kind: String? = nil, largestPacket: UInt32? = nil, packetsReceived: UInt64 = 0, packetsSent: UInt64 = 0,
                multicastReceived: UInt64 = 0, multicastSent: UInt64 = 0, lostIn: UInt64 = 0, errorsIn: UInt64 = 0, errorsOut: UInt64 = 0, collisions: UInt64 = 0) {
        self.link = link; self.kind = kind; self.largestPacket = largestPacket
        self.packetsReceived = packetsReceived; self.packetsSent = packetsSent
        self.multicastReceived = multicastReceived; self.multicastSent = multicastSent
        self.lostIn = lostIn; self.errorsIn = errorsIn; self.errorsOut = errorsOut; self.collisions = collisions
    }

    init(link: NetworkLink, kind: String?, _ data: if_data64) {
        self.init(link: link, kind: kind, largestPacket: data.ifi_mtu > 0 ? data.ifi_mtu : nil, packetsReceived: data.ifi_ipackets, packetsSent: data.ifi_opackets,
                  multicastReceived: data.ifi_imcasts, multicastSent: data.ifi_omcasts, lostIn: data.ifi_iqdrops, errorsIn: data.ifi_ierrors,
                  errorsOut: data.ifi_oerrors, collisions: data.ifi_collisions)
    }
}

/// #3578
public enum NetworkDetailAnswer: Sendable, Equatable {
    case there(NetworkDetail)
    /// macOS has given its list, and this adapter is not in it.
    case gone
    /// macOS gave no list.
    case unread
}

/// `@unchecked Sendable`: everything is touched only under the lock.
public final class NetworkLinks: @unchecked Sendable {
    public static let shared = NetworkLinks()
    private let lock = NSLock()
    private var store: SCDynamicStore?
    /// Asked again only when another adapter is there: this walks the device tree.
    private var names: [String: Name] = [:], named: Set<String> = []
    /// As macOS shows it, and its own word for the kind.
    private struct Name { var shown: String?, type: String? }

    public init() {}

    /// By BSD name, without loopback. Empty: macOS gave no list.
    public func read() -> [String: NetworkLink] {
        lock.withLock { Dictionary(linked().map { ($0.one.name, $0.link) }, uniquingKeysWith: { first, _ in first }) }
    }

    /// #3578: by BSD name; loopback is no adapter here.
    public func detail(of name: String) -> NetworkDetailAnswer {
        lock.withLock {
            let all = linked()
            guard !all.isEmpty else { return .unread }
            guard let (one, link) = all.first(where: { $0.one.name == name }) else { return .gone }
            return .there(NetworkDetail(link: link, kind: Self.kind(names[name]?.type, name: name, code: one.data.ifi_type), one.data))
        }
    }

    /// Under the lock.
    private func linked() -> [(one: Interface, link: NetworkLink)] {
        let all = Self.interfaces(), present = Set(all.map(\.name))
        if present != named { (names, named) = (Self.displayNames(), present) }
        if store == nil { store = SCDynamicStoreCreate(nil, "prosper.net.links" as CFString, nil, nil) }
        let states = store.flatMap {
            SCDynamicStoreCopyMultiple($0, nil, ["State:/Network/Interface/[^/]+/Link"] as CFArray) as? [String: [String: Any]]
        } ?? [:]
        return all.map { one in
            (one, Self.link(name: names[one.name]?.shown, flags: one.flags, bits: one.data.ifi_baudrate,
                            isActive: states["State:/Network/Interface/\(one.name)/Link"]?["Active"] as? Bool))
        }
    }

    /// `type`: the word of macOS, which it has for the adapters of System Settings only; the others go by the letters of their
    /// name and, last, by the number the kernel has for the kind.
    static func kind(_ type: String?, name: String, code: UInt8) -> String? {
        switch type {
        case "IEEE80211": return "Wi-Fi"
        case "Ethernet": return "Ethernet"
        case "Bluetooth": return "Bluetooth"
        case "WWAN": return "Mobile network"
        default: break
        }
        switch String(name.prefix { !("0"..."9").contains($0) }) {
        case "utun", "ipsec", "ppp", "gif", "stf", "tun", "tap": return "Tunnel, as of a VPN"
        case "bridge": return "Bridge between adapters"
        case "bond": return "Several adapters as one"
        case "vlan": return "Virtual network (VLAN)"
        case "vmenet", "feth": return "Virtual, for virtual machines"
        case "awdl", "llw": return "Wi-Fi between Apple devices"
        case "ap": return "Wi-Fi, as an access point"
        default: return Int32(code) == IFT_ETHER ? "Ethernet" : nil
        }
    }

    /// `isActive`: what macOS says of the cable or the radio; a tunnel has no such word, there the flags count. The flags
    /// alone are not enough: a socket without a cable is up and running too.
    static func link(name: String?, flags: Int32, bits: UInt64, isActive: Bool?) -> NetworkLink {
        let isUp = flags & IFF_UP != 0 && (isActive ?? (flags & IFF_RUNNING != 0))
        return NetworkLink(name: name, isConnected: isUp, speed: isUp && bits > 0 ? Double(bits) : nil)
    }

    private static func displayNames() -> [String: Name] {
        var names: [String: Name] = [:]
        for one in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard let bsd = SCNetworkInterfaceGetBSDName(one) else { continue }
            names[bsd as String] = Name(shown: SCNetworkInterfaceGetLocalizedDisplayName(one) as String?, type: SCNetworkInterfaceGetInterfaceType(one) as String?)
        }
        return names
    }

    /// Not getifaddrs: its speed has 32 bits, too few for more than 4 Gbps.
    private static func interfaces() -> [Interface] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        size += 8_192       // an adapter may come between the two calls
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 6, &bytes, &size, nil, 0) == 0 else { return [] }
        return interfaces(in: bytes, size) { index in
            var text = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
            return if_indextoname(index, &text) == nil ? nil : String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    struct Interface { let name: String, flags: Int32, data: if_data64 }

    /// Only the fixed head of each message is read: what stands behind it, the addresses, is passed over.
    static func interfaces(in bytes: [UInt8], _ size: Int, name: (UInt32) -> String?) -> [Interface] {
        bytes.withUnsafeBytes { raw in
            var found: [Interface] = [], at = 0
            let end = min(size, raw.count)
            while at + 4 <= end {
                let length = Int(raw.loadUnaligned(fromByteOffset: at, as: UInt16.self))
                guard length >= 4, at + length <= end else { break }
                if raw[at + 3] == UInt8(RTM_IFINFO2), length >= MemoryLayout<if_msghdr2>.size {
                    let head = raw.loadUnaligned(fromByteOffset: at, as: if_msghdr2.self)
                    if let name = name(UInt32(head.ifm_index)), !name.hasPrefix("lo") { found.append(Interface(name: name, flags: head.ifm_flags, data: head.ifm_data)) }
                }
                at += length
            }
            return found
        }
    }
}
