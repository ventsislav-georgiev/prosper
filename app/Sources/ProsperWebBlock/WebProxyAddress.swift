import Darwin
import Foundation
import Network

/// #2819: one looked-up address, 4 or 16 bytes in network order. The proxy judges it and then dials exactly it.
package struct WebProxyAddress: Hashable, Sendable {
    package let bytes: [UInt8]

    package init?(bytes: [UInt8]) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        self.bytes = bytes
    }

    /// A numeric spelling only ("198.51.100.1", "2001:db8::1"); never a lookup.
    package init?(_ text: String) {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            bytes = withUnsafeBytes(of: v4) { Array($0) }
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            bytes = withUnsafeBytes(of: v6) { Array($0) }
        } else {
            return nil
        }
    }

    init?(_ address: UnsafePointer<sockaddr>) {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { a in
                withUnsafeBytes(of: a.pointee.sin_addr) { Array($0) }
            }
        case AF_INET6:
            bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { a in
                withUnsafeBytes(of: a.pointee.sin6_addr) { Array($0) }
            }
        default: return nil
        }
    }

    package var host: NWEndpoint.Host? {
        if bytes.count == 4 { return IPv4Address(Data(bytes)).map { .ipv4($0) } }
        return IPv6Address(Data(bytes)).map { .ipv6($0) }
    }

    /// The IPv4 address an IPv6 one stands for: mapped, compatible (`::` and `::1` too: 0.0.0.0 and 0.0.0.1), NAT64, 6to4.
    var inner: WebProxyAddress? {
        guard bytes.count == 16 else { return nil }
        if Self.v4Wrappers.contains(where: { $0.contains(bytes) }) { return WebProxyAddress(bytes: Array(bytes[12...])) }
        if Self.sixToFour.contains(bytes) { return WebProxyAddress(bytes: Array(bytes[2..<6])) }
        return nil
    }

    /// False for this Mac, private networks and every range no public site can have.
    package var isPublic: Bool {
        if let inner { return inner.isPublic }
        return !Self.refused.contains { $0.contains(bytes) }
    }

    /// Public, and neither this Mac nor on a network it is part of, also when wrapped in IPv6.
    package func isAllowed(own: [WebProxyNetwork]) -> Bool {
        let plain = inner ?? self
        return isPublic && !own.contains { ($0.address.inner ?? $0.address) == plain || $0.contains(plain) || $0.contains(self) }
    }

    /// The allowed ones, at most `most`, in the order given. When there are more, IPv4 and IPv6 each keep half of the places,
    /// or fewer if they have fewer; the other kind gets what is left. So one kind can never push the other out.
    static func choose(_ all: some Collection<WebProxyAddress>, own: [WebProxyNetwork], most: Int) -> [WebProxyAddress] {
        let allowed = all.filter { $0.isAllowed(own: own) }
        let v6 = allowed.filter { $0.bytes.count == 16 }.count
        var v4Places = max(most / 2, most - v6), v6Places = most - min(v4Places, allowed.count - v6)
        return allowed.filter {
            if $0.bytes.count == 4 { v4Places -= 1; return v4Places >= 0 }
            v6Places -= 1
            return v6Places >= 0
        }
    }

    struct Range: Sendable {
        let base: [UInt8], bits: Int
        init(_ text: String, _ bits: Int) { self.init(WebProxyAddress(text)?.bytes ?? [], bits) }
        init(_ base: [UInt8], _ bits: Int) { self.base = base; self.bits = bits }
        func contains(_ b: [UInt8]) -> Bool {
            guard b.count == base.count else { return false }
            return (0..<bits).allSatisfy { (b[$0 / 8] ^ base[$0 / 8]) & (0x80 >> UInt8($0 % 8)) == 0 }
        }
    }
    static let v4Wrappers = [Range("::ffff:0:0", 96), Range("::", 96), Range("64:ff9b::", 96)]
    static let sixToFour = Range("2002::", 16)
    static let refused = [
        Range("0.0.0.0", 8), Range("10.0.0.0", 8), Range("100.64.0.0", 10), Range("127.0.0.0", 8),
        Range("169.254.0.0", 16), Range("172.16.0.0", 12), Range("192.0.0.0", 24), Range("192.168.0.0", 16),
        Range("198.18.0.0", 15), Range("224.0.0.0", 4), Range("240.0.0.0", 4),
        Range("fc00::", 7), Range("fe80::", 10), Range("fec0::", 10), Range("ff00::", 8), Range("2001::", 32),
        Range("64:ff9b:1::", 48), Range("::ffff:0:0:0", 96),
    ]
}

/// One of this Mac's interface addresses and the network around it. A device there may have a public address of its own.
package struct WebProxyNetwork: Hashable, Sendable {
    package let address: WebProxyAddress, bits: Int

    /// Without a usable mask (none, all zero, with holes, another length) and on a point-to-point link: the address alone. A VPN
    /// interface with an empty mask would else refuse the whole internet.
    package init(_ address: WebProxyAddress, mask: [UInt8]? = nil, pointToPoint: Bool = false) {
        let all = address.bytes.count * 8, mask = mask ?? []
        let ones = mask.prefix { $0 == 0xff }.count * 8 + (mask.first { $0 != 0xff }.map { (~$0).leadingZeroBitCount } ?? 0)
        let whole = mask.reduce(0) { $0 + $1.nonzeroBitCount } == ones
        self.address = address
        bits = pointToPoint || !whole || ones == 0 || mask.count * 8 != all ? all : ones
    }

    init?(_ i: ifaddrs) {
        guard let a = i.ifa_addr, let address = WebProxyAddress(UnsafePointer(a)) else { return nil }
        self.init(address, mask: i.ifa_netmask.map { Self.mask(UnsafeRawPointer($0), for: address) },
                  pointToPoint: i.ifa_flags & UInt32(IFF_POINTOPOINT) != 0)
    }

    /// The system cuts a mask's trailing zeros off (/24 has a length of 7, not 16): past its length is other memory, not mask.
    static func mask(_ sockaddr: UnsafeRawPointer, for address: WebProxyAddress) -> [UInt8] {
        let start = address.bytes.count == 4 ? 4 : 8, length = Int(sockaddr.load(as: UInt8.self))
        return address.bytes.indices.map { start + $0 < length ? sockaddr.load(fromByteOffset: start + $0, as: UInt8.self) : 0 }
    }

    func contains(_ a: WebProxyAddress) -> Bool { WebProxyAddress.Range(address.bytes, bits).contains(a.bytes) }
}

/// What the proxy needs from outside: tests hand in every one of them, so they decide what a name means.
package struct WebProxyParts: Sendable {
    /// A listener that is not started yet.
    package var listen: @Sendable () throws -> NWListener
    /// The addresses of a name, in order; empty when there are none. Called on the proxy's queue; answers on any thread.
    package var resolve: @Sendable (String, @escaping @Sendable ([WebProxyAddress]) -> Void) -> Void
    /// This Mac's own networks now; nil when they cannot be read (then nothing is dialled).
    package var own: @Sendable () -> [WebProxyNetwork]?
    /// A connection to exactly this address that is not started yet; the proxy starts and ends it.
    package var dial: @Sendable (WebProxyAddress, UInt16) -> NWConnection?

    package init(listen: @escaping @Sendable () throws -> NWListener,
                 resolve: @escaping @Sendable (String, @escaping @Sendable ([WebProxyAddress]) -> Void) -> Void,
                 own: @escaping @Sendable () -> [WebProxyNetwork]?,
                 dial: @escaping @Sendable (WebProxyAddress, UInt16) -> NWConnection?) {
        self.listen = listen; self.resolve = resolve; self.own = own; self.dial = dial
    }

    /// The real ones.
    package static let live = WebProxyParts(listen: loopbackListener, resolve: lookUp, own: ownNetworks, dial: directConnection)

    /// 127.0.0.1 only, on a port the system picks.
    @Sendable package static func loopbackListener() throws -> NWListener {
        let p = tcp()
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        return try NWListener(using: p)
    }

    /// The system may still fall back to its proxy ("prefer"), so the proxy also reads the establishment report.
    /// Never the same parameters as a listener of this process: the system then gives many dials one local port at times, and
    /// all but one fail with EADDRINUSE (#2873, measured on loopback). `preferNoProxies` is the difference.
    @Sendable package static func directConnection(_ a: WebProxyAddress, _ port: UInt16) -> NWConnection? {
        guard let host = a.host, let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let p = tcp()
        p.preferNoProxies = true
        return NWConnection(host: host, port: port, using: p)
    }

    /// Keepalive: an end that is gone without a word (sleep, another network) is noticed after about two minutes.
    /// An end that lives but does not read answers the probes: that is for `Limits.stuckWrite`.
    private static func tcp() -> NWParameters {
        let o = NWProtocolTCP.Options()
        o.noDelay = true
        o.enableKeepalive = true
        o.keepaliveIdle = 60; o.keepaliveInterval = 15; o.keepaliveCount = 4
        return NWParameters(tls: nil, tcp: o)
    }

    /// Own threads, at most 32: a stuck lookup never blocks the main thread or the cooperative pool.
    private static let lookups: OperationQueue = {
        let q = OperationQueue()
        q.name = "web-proxy-lookup"; q.maxConcurrentOperationCount = 32; q.qualityOfService = .userInitiated
        return q
    }()

    @Sendable package static func lookUp(_ name: String, _ done: @escaping @Sendable ([WebProxyAddress]) -> Void) {
        lookups.addOperation {
            var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
            hints.ai_socktype = SOCK_STREAM
            hints.ai_flags = AI_ADDRCONFIG
            guard getaddrinfo(name, nil, &hints, &list) == 0, let first = list else { return done([]) }
            defer { freeaddrinfo(first) }
            done(sequence(first: first, next: { $0.pointee.ai_next }).compactMap { $0.pointee.ai_addr }
                .compactMap { WebProxyAddress(UnsafePointer($0)) })
        }
    }

    /// Interfaces that are down count too. Not visible here: a router that answers on its public address from the inside looks
    /// like any public site.
    @Sendable package static func ownNetworks() -> [WebProxyNetwork]? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { WebProxyNetwork($0.pointee) }
    }
}
