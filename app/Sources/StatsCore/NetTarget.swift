// #3179: what a person typed, turned into one address, for ping, traceroute and whois.
//
// Reading the text never touches the network. A name is looked up only when `NetLookup.start` is called, off the main thread.
// Nothing here logs or stores what was typed; the parts of a web address after or before its host are dropped while reading.
// The parts the three tools share are here too: `NetAddress`, `NetClock`, `NetHandOver`, `NetText`.

import Darwin
import Foundation

// MARK: - One address

/// An IPv4 or IPv6 address: 4 or 16 bytes in network order, and for IPv6 the interface it belongs to (0 = none).
public struct NetAddress: Hashable, Sendable {
    public let bytes: [UInt8]
    public let scope: UInt32

    public init?(bytes: [UInt8], scope: UInt32 = 0) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        self.bytes = bytes
        self.scope = bytes.count == 16 ? scope : 0
    }

    /// A numeric spelling only ("198.51.100.1", "2001:db8::1", "fe80::1%en0"); never a lookup.
    public init?(_ text: String) {
        let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        let plain = String(parts[0])
        // Also keeps a NUL out, at which the C functions below would stop reading.
        guard !plain.isEmpty, plain.utf8.allSatisfy({ Self.isHex($0) || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: ".") })
        else { return nil }
        var v4 = in_addr(), v6 = in6_addr()
        if parts.count == 1, inet_pton(AF_INET, plain, &v4) == 1 {
            bytes = withUnsafeBytes(of: v4) { Array($0) }
            scope = 0
        } else if inet_pton(AF_INET6, plain, &v6) == 1 {
            bytes = withUnsafeBytes(of: v6) { Array($0) }
            if parts.count == 2 {
                guard let s = Self.scope(String(parts[1])) else { return nil }
                scope = s
            } else {
                scope = 0
            }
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
            scope = 0
        case AF_INET6:
            (bytes, scope) = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { a in
                (withUnsafeBytes(of: a.pointee.sin6_addr) { Array($0) }, a.pointee.sin6_scope_id)
            }
        default: return nil
        }
    }

    public var isV6: Bool { bytes.count == 16 }

    public var text: String {
        var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ok = bytes.withUnsafeBytes { inet_ntop(isV6 ? AF_INET6 : AF_INET, $0.baseAddress, &out, socklen_t(out.count)) != nil }
        guard ok else { return "" }
        let plain = Self.string(out)
        guard scope != 0 else { return plain }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        return plain + "%" + (if_indextoname(scope, &name) == nil ? String(scope) : Self.string(name))
    }

    /// The same machine: an interface counts only where both name one.
    func isSame(as other: NetAddress) -> Bool {
        bytes == other.bytes && (scope == other.scope || scope == 0 || other.scope == 0)
    }

    func withSockaddr<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        if isV6 {
            var a = sockaddr_in6()
            let size = MemoryLayout<sockaddr_in6>.size
            a.sin6_len = UInt8(size); a.sin6_family = sa_family_t(AF_INET6); a.sin6_scope_id = scope
            withUnsafeMutableBytes(of: &a.sin6_addr) { $0.copyBytes(from: bytes) }
            return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(size)) } }
        }
        var a = sockaddr_in()
        let size = MemoryLayout<sockaddr_in>.size
        a.sin_len = UInt8(size); a.sin_family = sa_family_t(AF_INET)
        withUnsafeMutableBytes(of: &a.sin_addr) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(size)) } }
    }

    // The cases of ProsperWebBlock/WebProxyAddress.swift (#2819), which StatsCore cannot import. Keep the two lists alike.

    /// The IPv4 address an IPv6 one stands for: mapped, compatible (`::` and `::1` too: 0.0.0.0 and 0.0.0.1), NAT64, 6to4.
    var inner: NetAddress? {
        guard isV6 else { return nil }
        if Self.v4Wrappers.contains(where: { $0.contains(bytes) }) { return NetAddress(bytes: Array(bytes[12...])) }
        if Self.sixToFour.contains(bytes) { return NetAddress(bytes: Array(bytes[2..<6])) }
        return nil
    }

    /// False for this Mac, private networks, link-local, multicast, unspecified and every range no public site can have.
    public var isPublic: Bool {
        if let inner { return inner.isPublic }
        return !Self.refused.contains { $0.contains(bytes) }
    }

    /// This Mac itself: 127.0.0.0/8, also inside an IPv6 address, and ::1.
    public var isLoopback: Bool {
        guard let four = isV6 ? inner : self else { return false }
        return four.bytes.first == 127 || isV6 && four.bytes == [0, 0, 0, 1]
    }

    private struct Range: Sendable {
        let base: [UInt8], bits: Int
        init(_ text: String, _ bits: Int) { base = NetAddress(text)?.bytes ?? []; self.bits = bits }
        func contains(_ b: [UInt8]) -> Bool {
            guard b.count == base.count else { return false }
            return (0..<bits).allSatisfy { (b[$0 / 8] ^ base[$0 / 8]) & (0x80 >> UInt8($0 % 8)) == 0 }
        }
    }
    private static let v4Wrappers = [Range("::ffff:0:0", 96), Range("::", 96), Range("64:ff9b::", 96)]
    private static let sixToFour = Range("2002::", 16)
    private static let refused = [
        Range("0.0.0.0", 8), Range("10.0.0.0", 8), Range("100.64.0.0", 10), Range("127.0.0.0", 8),
        Range("169.254.0.0", 16), Range("172.16.0.0", 12), Range("192.0.0.0", 24), Range("192.168.0.0", 16),
        Range("198.18.0.0", 15), Range("224.0.0.0", 4), Range("240.0.0.0", 4),
        Range("fc00::", 7), Range("fe80::", 10), Range("fec0::", 10), Range("ff00::", 8), Range("2001::", 32),
        Range("64:ff9b:1::", 48), Range("::ffff:0:0:0", 96),
    ]

    private static func isHex(_ b: UInt8) -> Bool { Character(UnicodeScalar(b)).isHexDigit }

    /// The name or the number of an interface this Mac has.
    private static func scope(_ zone: String) -> UInt32? {
        guard !zone.isEmpty, zone.utf8.count < Int(IF_NAMESIZE), zone.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }) else { return nil }
        let named = if_nametoindex(zone)
        if named != 0 { return named }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard let n = UInt32(zone), n != 0, if_indextoname(n, &name) != nil else { return nil }
        return n
    }

    private static func string(_ c: [CChar]) -> String {
        String(decoding: c.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

// MARK: - What was typed

public enum NetTargetError: Error, Equatable, Sendable {
    case empty, notAnAddressOrName, noSuchName, noNetwork, tookTooLong, lookupFailed

    public var sentence: String {
        switch self {
        case .empty: "Type an address or a name first."
        case .notAnAddressOrName: "This is not an address or a name."
        case .noSuchName: "There is no address for this name."
        case .noNetwork: "This Mac is not connected to a network."
        case .tookTooLong: "Looking up the name took too long."
        case .lookupFailed: "The name could not be looked up."
        }
    }
}

public enum NetTarget: Equatable, Sendable {
    case address(NetAddress)
    /// Lower case, ASCII (a name in another script in its "xn--" form), without a trailing dot.
    case name(String)

    /// An address (also in brackets, with a zone), a host name, or a web address of which only the host is taken.
    public static func parse(_ typed: String) -> Result<NetTarget, NetTargetError> {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        guard let target = read(text) else { return .failure(.notAnAddressOrName) }
        return .success(target)
    }

    private static func read(_ text: String) -> NetTarget? {
        guard !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        if let a = NetAddress(text) { return .address(a) }
        var rest = Substring(text), isURL = false
        if let mark = text.range(of: "://") {
            let scheme = text[..<mark.lowerBound].utf8
            guard let first = scheme.first, isLetter(first),
                  scheme.allSatisfy({ isLetter($0) || isDigit($0) || "+-.".utf8.contains($0) }) else { return nil }
            rest = text[mark.upperBound...]
            isURL = true
        }
        rest = rest.prefix { !"/?#\\".contains($0) }
        if let at = rest.lastIndex(of: "@") { rest = rest[rest.index(after: at)...] }

        if rest.first == "[" {
            guard let end = rest.firstIndex(of: "]"), isPortOrNothing(rest[rest.index(after: end)...]) else { return nil }
            let inside = String(rest[rest.index(after: rest.startIndex)..<end])
            if let a = NetAddress(inside) { return .address(a) }
            // A web address writes the % before a zone as %25.
            guard isURL, let a = NetAddress(inside.replacingOccurrences(of: "%25", with: "%")) else { return nil }
            return .address(a)
        }
        if let a = NetAddress(String(rest)) { return .address(a) }   // an IPv6 address without brackets, with a path behind it
        if let colon = rest.firstIndex(of: ":") {
            guard isPortOrNothing(rest[colon...]) else { return nil }
            rest = rest[..<colon]
        }
        if rest.last == "." { rest = rest.dropLast() }
        if let a = NetAddress(String(rest)) { return .address(a) }
        return hostName(String(rest)).map { .name($0) }
    }

    /// "" or ":" and up to five digits up to 65535. The number itself is dropped.
    private static func isPortOrNothing(_ s: Substring) -> Bool {
        guard let first = s.first else { return true }
        let digits = s.dropFirst().utf8
        guard first == ":", digits.count <= 5, digits.allSatisfy(isDigit) else { return false }
        return digits.isEmpty || UInt16(String(s.dropFirst())) != nil
    }

    /// The name as it is asked for, or nil. A last part of digits only, or a hexadecimal one, is refused: the system would read
    /// "10.1" or "0x7f.1" as an address the person did not type.
    static func hostName(_ typed: String) -> String? {
        var name = typed
        if !name.utf8.allSatisfy({ $0 < 0x80 }) {
            guard !name.contains(where: { $0.isWhitespace || "%:@/".contains($0) }),
                  let ascii = URLComponents(string: "http://" + name)?.encodedHost else { return nil }
            name = ascii
        }
        name = name.lowercased()
        guard (1...253).contains(name.utf8.count) else { return nil }
        let labels = name.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        let dash = UInt8(ascii: "-")
        for l in labels {
            guard (1...63).contains(l.count), l.first != dash, l.last != dash,
                  l.allSatisfy({ isLetter($0) || isDigit($0) || $0 == dash || $0 == UInt8(ascii: "_") }) else { return nil }
        }
        guard let last = labels.last, !last.allSatisfy(isDigit),
              !(last.starts(with: "0x".utf8) && last.dropFirst(2).allSatisfy { Character(UnicodeScalar($0)).isHexDigit })
        else { return nil }
        return name
    }

    public var text: String {
        switch self {
        case let .address(a): a.text
        case let .name(n): n
        }
    }

    /// #3184: why public whois servers are not asked about it, for the middle of a sentence. nil: they can be.
    public var whoisRefusal: String? {
        switch self {
        case let .address(a): return a.isPublic ? nil : "\(a.text) is not a public address"
        case let .name(n):
            var labels = n.lowercased().split(separator: ".", omittingEmptySubsequences: false)
            while labels.last?.isEmpty == true { labels.removeLast() }
            let isOwn = labels.count < 2 || Self.ownEndings.contains(String(labels.last ?? "")) || labels.suffix(2) == ["home", "arpa"]
                || Self.isPrivateReverse(labels)
            return isOwn ? "\(n) is not a name of the public internet" : nil
        }
    }
    /// A reverse name whose whole block is private. The front of an address stands for all that begin so: it is asked by its first and last.
    private static func isPrivateReverse(_ labels: [Substring]) -> Bool {
        let digits = labels.dropLast(2).reversed()
        func isPrivate(_ front: [UInt8], _ size: Int) -> Bool {
            !front.isEmpty && [0, 0xff].allSatisfy { NetAddress(bytes: front + [UInt8](repeating: $0, count: size - front.count))?.isPublic == false }
        }
        switch labels.suffix(2) {
        case ["in-addr", "arpa"]: return isPrivate(digits.prefix(4).prefix { UInt8($0) != nil }.compactMap { UInt8($0) }, 4)
        case ["ip6", "arpa"]:
            let halves = digits.prefix(32).prefix { $0.count == 1 && UInt8($0, radix: 16) != nil }.compactMap { UInt8($0, radix: 16) }
            return isPrivate(stride(from: 0, to: halves.count - 1, by: 2).map { halves[$0] << 4 | halves[$0 + 1] }, 16)
        default: return false
        }
    }
    private static let ownEndings: Set = ["local", "localhost", "localdomain", "internal", "private", "lan", "home", "corp", "intranet", "test", "example", "invalid", "onion"]

    private static func isLetter(_ b: UInt8) -> Bool { (0x41...0x5a).contains(b) || (0x61...0x7a).contains(b) }
    private static func isDigit(_ b: UInt8) -> Bool { (0x30...0x39).contains(b) }
}

// MARK: - The lookup

/// Every address of a target, and which one is used.
public struct NetFound: Equatable, Sendable {
    /// nil when an address was typed.
    public let name: String?
    public let addresses: [NetAddress]
    /// The first one: the system sorts them by what this Mac can reach best.
    public let used: NetAddress

    public init(name: String?, addresses: [NetAddress], used: NetAddress) { (self.name, self.addresses, self.used) = (name, addresses, used) }

    public var sentence: String {
        guard let name else { return "Using \(used.text)." }
        return addresses.count == 1 ? "\(name) is \(used.text)."
            : "\(name) has \(addresses.count) addresses. Using the first one, \(used.text)."
    }
}

public typealias NetResolved = Result<[NetAddress], NetTargetError>

/// One lookup at a time. `start` while one is under way gives that one up.
public final class NetLookup: @unchecked Sendable {
    typealias Resolver = @Sendable (String, @escaping @Sendable (NetResolved) -> Void) -> Void

    private let clock: NetClock, resolve: Resolver, out: NetHandOver<Result<NetFound, NetTargetError>>
    private let lock = NSLock()
    private var current: Int?
    private var cancels: [NetClock.Cancel] = []

    public convenience init() { self.init(clock: .live()) }

    init(clock: NetClock, resolve: @escaping Resolver = NetLookup.live, deliver: @escaping NetDeliver = netDeliverOnMain) {
        self.clock = clock; self.resolve = resolve; out = NetHandOver(deliver)
    }

    deinit { stop() }

    /// `done` is called once on the main thread, or never after `stop`.
    public func start(_ target: NetTarget, timeout: Double = 10, done: @escaping @Sendable (Result<NetFound, NetTargetError>) -> Void) {
        stop()
        let r = out.begin(done)
        let name: String
        switch target {
        case let .address(a): return out.post(.success(NetFound(name: nil, addresses: [a], used: a)), r)
        case let .name(n):
            // Anybody can build the case by hand.
            guard let good = NetTarget.hostName(n) else { return out.post(.failure(.notAnAddressOrName), r) }
            name = good
        }
        lock.withLock {
            current = r
            cancels = [clock.after(timeout) { [weak self] in self?.finish(.failure(.tookTooLong), r) },
                       clock.after(0) { [weak self, resolve] in
                           resolve(name) { [weak self] answer in
                               self?.finish(answer.flatMap { all in
                                   guard let first = all.first else { return .failure(.noSuchName) }
                                   return .success(NetFound(name: name, addresses: all, used: first))
                               }, r)
                           }
                       }]
        }
    }

    public func stop() {
        out.end()
        lock.withLock { current = nil; clear() }
    }

    private func finish(_ result: Result<NetFound, NetTargetError>, _ r: Int) {
        lock.withLock {
            guard current == r else { return }
            current = nil
            clear()
            out.post(result, r)
        }
    }

    private func clear() { cancels.forEach { $0() }; cancels = [] }

    /// Own threads, at most 8: a stuck lookup cannot be ended, but it blocks nobody and its answer goes nowhere.
    static let threads: OperationQueue = {
        let q = OperationQueue()
        q.name = "net-lookup"; q.maxConcurrentOperationCount = 8; q.qualityOfService = .userInitiated
        return q
    }()

    @Sendable static func live(_ name: String, _ done: @escaping @Sendable (NetResolved) -> Void) {
        threads.addOperation {
            var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
            hints.ai_socktype = SOCK_STREAM
            hints.ai_flags = AI_ADDRCONFIG
            let code = getaddrinfo(name, nil, &hints, &list)
            guard code == 0, let first = list else { return done(.failure(failure(code, hasNetwork: hasNetwork()))) }
            defer { freeaddrinfo(first) }
            var all: [NetAddress] = []
            for info in sequence(first: first, next: { $0.pointee.ai_next }) {
                if let a = info.pointee.ai_addr.flatMap({ NetAddress(UnsafePointer($0)) }), !all.contains(a) { all.append(a) }
            }
            done(.success(all))
        }
    }

    /// Without a network the system says "no such name" too, so the interfaces decide which of the two it was.
    static func failure(_ code: Int32, hasNetwork: Bool) -> NetTargetError {
        guard hasNetwork else { return .noNetwork }
        switch code {
        case EAI_NONAME, EAI_NODATA: return .noSuchName
        case EAI_AGAIN: return .tookTooLong
        default: return .lookupFailed
        }
    }

    /// An interface that is up, is not this Mac itself, and has an address that is not link-local.
    static func hasNetwork() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return true }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).contains { i in
            let flags = Int32(bitPattern: i.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let a = i.pointee.ifa_addr.flatMap({ NetAddress(UnsafePointer($0)) }) else { return false }
            return a.isV6 ? !(a.bytes[0] == 0xfe && a.bytes[1] & 0xc0 == 0x80) : !(a.bytes[0] == 169 && a.bytes[1] == 254)
        }
    }
}

// MARK: - Shared by the tools

/// Time from outside: tests hand in one that stands still.
struct NetClock: Sendable {
    typealias Cancel = @Sendable () -> Void
    /// Seconds, only ever growing.
    let now: @Sendable () -> Double
    /// Runs the block once, off the main thread; 0 = as soon as possible. The returned block takes it back.
    let after: @Sendable (Double, @escaping @Sendable () -> Void) -> Cancel

    static func live() -> NetClock {
        let queue = DispatchQueue(label: "net-tool", qos: .userInitiated)
        return NetClock(now: { NetworkReader.monotonicSeconds() }, after: { seconds, block in
            guard seconds > 0 else {
                nonisolated(unsafe) let item = DispatchWorkItem(block: block)
                queue.async(execute: item)
                return { item.cancel() }
            }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + seconds, leeway: .milliseconds(5))
            // The handler keeps the timer until it fired or was taken back: cancelling lets go of the handler.
            t.setEventHandler { t.cancel(); block() }
            t.resume()
            return { t.cancel() }
        })
    }
}

typealias NetDeliver = @Sendable (@escaping @Sendable () -> Void) -> Void
@Sendable func netDeliverOnMain(_ block: @escaping @Sendable () -> Void) { DispatchQueue.main.async(execute: block) }

/// Hands results to the owner, and none of a run that is over: the run is checked at the moment of the call, on the owner's
/// thread, so after a `stop` there nothing comes any more.
final class NetHandOver<Event: Sendable>: @unchecked Sendable {
    typealias Handler = @Sendable (Event) -> Void
    private let deliver: NetDeliver
    private let lock = NSLock()
    private var run = 0
    private var handler: Handler?

    init(_ deliver: @escaping NetDeliver) { self.deliver = deliver }

    func begin(_ new: @escaping Handler) -> Int { replace(new) }
    func end() { _ = replace(nil) }

    func post(_ event: Event, _ r: Int) {
        deliver { [self] in
            let h = lock.withLock { run == r ? handler : nil }
            h?(event)
        }
    }

    private func replace(_ new: Handler?) -> Int {
        // The old handler is let go outside the lock: it can hold the last reference to something that calls `stop`.
        let (r, old) = lock.withLock { () -> (Int, Handler?) in
            let old = handler
            run += 1
            handler = new
            return (run, old)
        }
        withExtendedLifetime(old) {}
        return r
    }
}

/// Text from the network, made harmless: plain characters, line breaks and tabs only.
enum NetText {
    /// UTF-8, and Latin-1 when it is not. `isCut`: the end may lie inside a character, which then is dropped.
    static func decode(_ data: [UInt8], isCut: Bool = false) -> String {
        for drop in 0...(isCut ? min(3, data.count) : 0) {
            if let s = String(validating: data.dropLast(drop), as: UTF8.self) { return clean(s) }
        }
        var s = String.UnicodeScalarView()
        s.append(contentsOf: data.map { UnicodeScalar($0) })
        return clean(String(s))
    }

    /// #3184: a longer line is broken here: the Mac lays out a line as a whole, and takes seconds for one of 1 MB.
    static let longestLine = 10_000
    /// Of marks over one letter, more than any writing has: the Mac takes seconds for thousands of them.
    static let mostMarks = 16

    static func clean(_ text: String) -> String {
        var out = String.UnicodeScalarView(), wasCR = false, line = 0, marks = 0
        func add(_ u: UnicodeScalar) {
            if line == longestLine { (_, line) = (out.append("\n"), 0) }
            out.append(u)
            line += 1
        }
        for u in text.unicodeScalars {
            defer { wasCR = u == "\r" }
            switch u {
            case "\r": (_, line) = (out.append("\n"), 0)
            case "\n": if !wasCR { (_, line) = (out.append(u), 0) }
            case "\t": add(u)
            // Marks that turn the direction of the text around or break lines unseen.
            case "\u{061C}", "\u{200E}", "\u{200F}", "\u{2028}"..."\u{202E}", "\u{2066}"..."\u{2069}", "\u{FEFF}": break
            default:
                switch u.properties.generalCategory {
                case .control: break
                case .nonspacingMark, .enclosingMark, .spacingMark: marks += 1; if marks <= Self.mostMarks { add(u) }
                case .format: add(u)   // a joiner begins no new letter
                default: marks = 0; add(u)
                }
            }
        }
        return String(out)
    }

    /// A host name from the network: one line, at most as long as a name can be.
    static func cleanName(_ text: String) -> String? {
        let s = String(clean(text).filter { !$0.isWhitespace }.prefix(253))
        return s.isEmpty ? nil : s
    }
}
