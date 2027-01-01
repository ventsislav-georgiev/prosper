import Darwin
import Foundation
import ProsperEngineKernel
import ProsperWebBlock

/// #3280 (OQ-2838): a web link in the text of a session of another Mac. One to localhost means that Mac, so it opens the
/// same port, path and query there; on this Mac another program may answer. Every other link opens as it is.
/// #3295: "there" is the IPv4 address dch connects to (AgentRemoteList.Host.addr), never dch's label for that Mac: another
/// machine may answer to the label and would get the link's path and query. The label is only for the lines.
enum RemoteWebLink: Equatable {
    case asItIs
    case localhost
    /// Nothing opens; the line says why.
    case refused(String)

    static func of(_ url: URL) -> RemoteWebLink {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .asItIs }
        // A browser may read a host into "http:localhost:3000" where Foundation reads none.
        guard let named = WebAddress.host(of: url) else { return .refused("This link names no host. Nothing was opened.") }
        guard isLoopback(named) else { return .asItIs }
        if let port = url.port, !(1...65535).contains(port) { return .refused("This link has no valid port. Nothing was opened.") }
        return .localhost
    }

    /// #3295: what the link's pane answers, asked at the click and once more after a lookup.
    @MainActor struct Place {
        /// A Mac's name as its rows show it.
        var mac: (String) -> String = { AgentSidebar.shortHost($0) }
        /// The host's newest entry; nil while dch says none.
        var entry: @MainActor (String) -> AgentRemoteList.Host? = { _ in nil }
        /// #3346: no entry only because the Agents window is out of sight, so showing it helps. Chooses the words, nothing else.
        var isHidden: @MainActor () -> Bool = { false }
        /// The pane and its window are still there.
        var isOpen: @MainActor () -> Bool = { true }

        /// Pane `pane` of whichever window has it (X-ray's panels).
        static func pane(_ pane: UUID) -> Place {
            Place(mac: { XrayPanels.model(pane)?.terminal.macName($0) ?? AgentSidebar.shortHost($0) },
                  entry: { XrayPanels.model(pane)?.remoteHostNow($0) },
                  isOpen: { XrayPanels.model(pane)?.runtimes[pane] != nil })
        }
    }

    /// Opens `url` by `openURL`, and `say`s which address was opened instead, or why none was. `host`: dch's label for the
    /// session's Mac, nil when it is not known.
    @MainActor
    static func open(_ url: URL, on host: String?, at place: Place, openURL: @escaping (URL) -> Void,
                     say: @escaping (String) -> Void) {
        switch of(url) {
        case .asItIs: return openURL(url)
        case .refused(let why): return say(why)
        case .localhost: break
        }
        guard let host else { return say("This link is for the other Mac, and its name is not known. Nothing was opened.") }
        let mac = OutsideText.shown(place.mac(host))
        func finish(_ found: [IPv4]) {
            switch checked(found, mac: mac) {
            case .failure(let no): say(no.line)
            case .success(let ip):
                guard let there = address(url, at: ip) else { return say(No.unusable(mac).line) }
                openURL(there)
                say("Opened " + OutsideText.shown(there.absoluteString, max: 4096) + " on " + mac)
            }
        }
        let addr: String
        switch dialed(place.entry(host), hidden: place.isHidden(), mac: mac) {
        case .failure(let no): return say(no.line)
        case .success(let a): addr = a
        }
        if let ip = IPv4(addr) { return finish([ip]) }
        // dch dials no IPv6 address either.
        if addr.contains(":") { return say(No.unusable(mac).line) }

        let click = Click()
        // The first of the two, the answer or the limit, ends the click; the other finds it ended.
        let end: @MainActor ([IPv4]?) -> Void = { found in
            guard !click.ended else { return }
            click.ended = true
            guard place.isOpen() else { return }
            guard let found else { return say(No.late(mac).line) }
            switch dialed(place.entry(host), hidden: place.isHidden(), mac: mac) {
            case .failure(let no): say(no.line)
            case .success(let now) where now != addr: say(No.changed(mac).line)
            case .success: finish(found)
            }
        }
        net.after(lookupLimit) { end(nil) }
        net.lookup(addr) { found in
            if Thread.isMainThread { MainActor.assumeIsolated { end(found) } }   // inline: rows
            else { DispatchQueue.main.async { MainActor.assumeIsolated { end(found) } } }
        }
    }

    @MainActor private final class Click { var ended = false }

    // MARK: Where

    /// getaddrinfo cannot be stopped: past this its answer is dropped.
    static let lookupLimit: TimeInterval = 3

    /// Why a localhost link opens nothing, with the Mac's name as shown.
    enum No: Error, Equatable {
        case unknown(String), stale(String), missing(String), late(String), changed(String), thisMac(String), unusable(String), unchecked(String), hidden

        var line: String {
            let why = switch self {
            case .unknown(let mac): "The address of \(mac) is not known: it is not connected right now, or dch here or on that Mac is too old."
            case .stale(let mac): "\(mac) is not connected right now."
            case .missing(let mac): "The address of \(mac) was not found."
            case .late(let mac): "Looking up the address of \(mac) took too long."
            case .changed(let mac): "The address of \(mac) changed just now."
            case .thisMac(let mac): "The address of \(mac) belongs to this Mac."
            case .unusable(let mac): "The address of \(mac) is not one that a link can open at."
            case .unchecked(let mac): "Prosper could not check the address of \(mac)."
            case .hidden: "A link to another Mac opens only while the Agents window can be seen. Open the Agents window and click again."
            }
            return why + " Nothing was opened."
        }
    }

    /// The address dch connects to, as written. Right after a host moved its entry is stale with the new address while its
    /// rows are still the old one's.
    private static func dialed(_ entry: AgentRemoteList.Host?, hidden: Bool, mac: String) -> Result<String, No> {
        guard let entry else { return .failure(hidden ? .hidden : .unknown(mac)) }
        if entry.stale { return .failure(.stale(mac)) }
        return entry.addr.map { .success($0) } ?? .failure(.unknown(mac))
    }

    /// The first of `found`, when not one of them is refused.
    @MainActor private static func checked(_ found: [IPv4], mac: String) -> Result<IPv4, No> {
        guard let first = found.first else { return .failure(.missing(mac)) }
        guard let own = net.own() else { return .failure(.unchecked(mac)) }
        if found.contains(where: { $0.isLoopback || own.contains($0) }) { return .failure(.thisMac(mac)) }
        if found.contains(where: \.isRefused) { return .failure(.unusable(mac)) }
        return .success(first)
    }

    /// `url` at `ip`: scheme, port, path, query and fragment stay, a name and password go.
    private static func address(_ url: URL, at ip: IPv4) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        parts.password = nil
        parts.user = nil
        parts.encodedHost = ip.text
        guard let made = parts.url, WebAddress.host(of: made) == ip.text else { return nil }
        return made
    }

    struct IPv4: Hashable, Sendable {
        /// In host order.
        let value: UInt32

        init(value: UInt32) { self.value = value }

        /// Four plain numbers only. inet_pton here also takes "010.0.0.1" as 10.0.0.1, which the resolver may read as
        /// octal: every spelling but the one `text` writes is a name.
        init?(_ text: String) {
            var a = in_addr()
            guard inet_pton(AF_INET, text, &a) == 1 else { return nil }
            value = UInt32(bigEndian: a.s_addr)
            guard self.text == text else { return nil }
        }

        init?(_ a: UnsafePointer<sockaddr>) {
            guard Int32(a.pointee.sa_family) == AF_INET else { return nil }
            value = UInt32(bigEndian: UnsafeRawPointer(a).loadUnaligned(as: sockaddr_in.self).sin_addr.s_addr)
        }

        var text: String { [24, 16, 8, 0].map { String((value >> UInt32($0)) & 0xff) }.joined(separator: ".") }

        /// 127.0.0.0/8 and 0.0.0.0: this Mac, whoever asks.
        var isLoopback: Bool { value >> 24 == 127 || value == 0 }
        /// No other Mac has one of these. A private network's address is allowed: a Mac at home, listed by the person.
        var isRefused: Bool { Self.refused.contains { $0.contains(value) } }

        private static let refused: [ClosedRange<UInt32>] = [
            0x0000_0000...0x00ff_ffff,   // 0.0.0.0/8
            0x7f00_0000...0x7fff_ffff,   // 127.0.0.0/8
            0xa9fe_0000...0xa9fe_ffff,   // 169.254.0.0/16
            0xe000_0000...0xefff_ffff,   // 224.0.0.0/4
            0xf000_0000...0xffff_ffff,   // 240.0.0.0/4
        ]
    }

    // MARK: Seams

    struct Net {
        /// IPv4 addresses of a name, in the resolver's order; [] for none. Answers once, on any thread, however late.
        var lookup: (String, @escaping @Sendable ([IPv4]) -> Void) -> Void
        var after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
        /// This Mac's own addresses now; nil when they cannot be read.
        var own: () -> Set<IPv4>?

        /// Under XCTest no name is looked up and no interface read: rows put their own here.
        static var system: Net {
            let rows = NSClassFromString("XCTestCase") != nil
            return Net(lookup: { name, done in rows ? done([]) : RemoteWebLink.lookUp(name, done: done) },
                       after: { wait, work in DispatchQueue.main.asyncAfter(deadline: .now() + wait) { MainActor.assumeIsolated { work() } } },
                       own: { rows ? nil : RemoteWebLink.ownAddresses() })
        }
    }
    @MainActor static var net = Net.system

    /// Own threads, a few: a stuck lookup never blocks the main thread or the cooperative pool.
    private static let lookups: OperationQueue = {
        let q = OperationQueue()
        q.name = "remote-link-lookup"; q.maxConcurrentOperationCount = 8; q.qualityOfService = .userInitiated
        return q
    }()

    typealias Resolve = @Sendable (String, inout addrinfo, inout UnsafeMutablePointer<addrinfo>?) -> Int32

    /// IPv4 only, as dch dials.
    static func lookUp(_ name: String, resolve: @escaping Resolve = { getaddrinfo($0, nil, &$1, &$2) },
                       free: @escaping @Sendable (UnsafeMutablePointer<addrinfo>) -> Void = { freeaddrinfo($0) },
                       done: @escaping @Sendable ([IPv4]) -> Void) {
        lookups.addOperation {
            var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM
            guard resolve(name, &hints, &list) == 0, let first = list else { return done([]) }
            defer { free(first) }
            done(sequence(first: first, next: { $0.pointee.ai_next }).compactMap { $0.pointee.ai_addr }.compactMap { IPv4($0) })
        }
    }

    /// Of every interface, also one that is down.
    static func ownAddresses(read: (inout UnsafeMutablePointer<ifaddrs>?) -> Int32 = { getifaddrs(&$0) },
                             free: (UnsafeMutablePointer<ifaddrs>) -> Void = { freeifaddrs($0) }) -> Set<IPv4>? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard read(&list) == 0, let first = list else { return nil }
        defer { free(first) }
        return Set(sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { $0.pointee.ifa_addr }.compactMap { IPv4($0) })
    }

    /// Whether `host` (WebAddress.host(of:)) is the Mac that opens it: every spelling a browser or the resolver takes.
    static func isLoopback(_ host: String) -> Bool {
        var h = (host.removingPercentEncoding ?? host).precomposedStringWithCompatibilityMapping.lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        if h == "localhost" || h.hasSuffix(".localhost") { return true }
        if h.contains(":") {
            var v6 = in6_addr()
            guard inet_pton(AF_INET6, String(h.prefix { $0 != "%" }), &v6) == 1 else { return false }
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            if b.dropLast().allSatisfy({ $0 == 0 }), let last = b.last { return last <= 1 }   // :: and ::1
            return b.prefix(10).allSatisfy { $0 == 0 } && b.dropFirst(10).prefix(2).allSatisfy { $0 == 0xff } && isHere(b.suffix(4))
        }
        // WebKit reads a bare "0x" as 0; inet_aton refuses it.
        h = h.split(separator: ".", omittingEmptySubsequences: false).map { $0 == "0x" ? "0x0" : $0 }.joined(separator: ".")
        var v4 = in_addr()
        guard inet_aton(h, &v4) != 0 else { return false }
        return isHere(withUnsafeBytes(of: &v4) { Array($0) }[...])
    }

    /// 127.0.0.0/8 and 0.0.0.0, in network order.
    private static func isHere(_ v4: ArraySlice<UInt8>) -> Bool { v4.first == 127 || v4.allSatisfy { $0 == 0 } }
}
