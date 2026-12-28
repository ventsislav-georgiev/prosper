// #3137: what the network page says of an adapter beside its bytes: name, link state, link speed.
//
// Only that: no address, no Wi-Fi name, no hardware address, nothing asked from another host. Read while the page is seen.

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

/// `@unchecked Sendable`: everything is touched only under the lock.
public final class NetworkLinks: @unchecked Sendable {
    public static let shared = NetworkLinks()
    private let lock = NSLock()
    private var store: SCDynamicStore?
    /// Asked again only when another adapter is there: this walks the device tree.
    private var names: [String: String] = [:], named: Set<String> = []

    public init() {}

    /// By BSD name, without loopback. Empty: macOS gave no list.
    public func read() -> [String: NetworkLink] {
        lock.withLock {
            let all = Self.interfaces()
            let present = Set(all.map(\.name))
            if present != named { (names, named) = (Self.displayNames(), present) }
            if store == nil { store = SCDynamicStoreCreate(nil, "prosper.net.links" as CFString, nil, nil) }
            let states = store.flatMap {
                SCDynamicStoreCopyMultiple($0, nil, ["State:/Network/Interface/[^/]+/Link"] as CFArray) as? [String: [String: Any]]
            } ?? [:]
            return Dictionary(all.map { one in
                (one.name, Self.link(name: names[one.name], flags: one.flags, bits: one.bits,
                                     isActive: states["State:/Network/Interface/\(one.name)/Link"]?["Active"] as? Bool))
            }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// `isActive`: what macOS says of the cable or the radio; a tunnel has no such word, there the flags count. The flags
    /// alone are not enough: a socket without a cable is up and running too.
    static func link(name: String?, flags: Int32, bits: UInt64, isActive: Bool?) -> NetworkLink {
        let isUp = flags & IFF_UP != 0 && (isActive ?? (flags & IFF_RUNNING != 0))
        return NetworkLink(name: name, isConnected: isUp, speed: isUp && bits > 0 ? Double(bits) : nil)
    }

    private static func displayNames() -> [String: String] {
        var names: [String: String] = [:]
        for one in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            if let bsd = SCNetworkInterfaceGetBSDName(one), let name = SCNetworkInterfaceGetLocalizedDisplayName(one) { names[bsd as String] = name as String }
        }
        return names
    }

    /// Not getifaddrs: its speed has 32 bits, too few for more than 4 Gbps.
    private static func interfaces() -> [(name: String, flags: Int32, bits: UInt64)] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        size += 8_192       // an adapter may come between the two calls
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 6, &bytes, &size, nil, 0) == 0 else { return [] }
        return bytes.withUnsafeBytes { raw in
            var found: [(name: String, flags: Int32, bits: UInt64)] = [], at = 0
            let end = min(size, raw.count)
            while at + 4 <= end {
                let length = Int(raw.loadUnaligned(fromByteOffset: at, as: UInt16.self))
                guard length >= 4, at + length <= end else { break }
                if raw[at + 3] == UInt8(RTM_IFINFO2), length >= MemoryLayout<if_msghdr2>.size {
                    let head = raw.loadUnaligned(fromByteOffset: at, as: if_msghdr2.self)
                    var text = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(head.ifm_index), &text) != nil {
                        let name = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        if !name.hasPrefix("lo") { found.append((name, head.ifm_flags, head.ifm_data.ifi_baudrate)) }
                    }
                }
                at += length
            }
            return found
        }
    }
}
