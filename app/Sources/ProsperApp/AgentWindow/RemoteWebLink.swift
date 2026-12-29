import Darwin
import Foundation
import ProsperEngineKernel
import ProsperWebBlock

/// #3280 (OQ-2838): a web link in the text of a session of another Mac. One to localhost means that Mac, so it opens the
/// same port, path and query there; on this Mac another program may answer. Every other link opens as it is.
enum RemoteWebLink: Equatable {
    case asItIs
    case there(URL)
    /// Nothing opens; the line says why.
    case refused(String)

    /// `host`: the session's host as dch gave it, never a text on screen; nil when it is not known.
    static func of(_ url: URL, on host: String?) -> RemoteWebLink {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return .asItIs }
        // A browser may read a host into "http:localhost:3000" where Foundation reads none.
        guard let named = WebAddress.host(of: url) else { return .refused("This link names no host. Nothing was opened.") }
        guard isLoopback(named) else { return .asItIs }
        if let port = url.port, !(1...65535).contains(port) { return .refused("This link has no valid port. Nothing was opened.") }
        guard let host else { return .refused("This link is for the other Mac, and its name is not known. Nothing was opened.") }
        guard let there = address(url, at: host) else {
            return .refused("This link is for \(OutsideText.shown(host)), and no web address can be made with that name. Nothing was opened.")
        }
        return .there(there)
    }

    /// Opens `url` by `openURL`, and `say`s which address was opened instead, or why none was.
    @MainActor
    static func open(_ url: URL, on host: String?, openURL: (URL) -> Void, say: (String) -> Void) {
        switch of(url, on: host) {
        case .asItIs: openURL(url)
        case .there(let there):
            openURL(there)
            say("Opened " + OutsideText.shown(there.absoluteString, max: 4096))
        case .refused(let why): say(why)
        }
    }

    /// `url` with `host` for its own: scheme, port, path, query and fragment stay, a name and password go.
    private static func address(_ url: URL, at host: String) -> URL? {
        guard let name = inAddress(host), var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        parts.password = nil
        parts.user = nil
        parts.encodedHost = name
        guard let made = parts.url, WebAddress.host(of: made) == host.lowercased() else { return nil }
        return made
    }

    /// `host` as it stands in a URL, an IPv6 address in brackets; nil for one that cannot (a user, a port, a space or
    /// any other character) and for one that would name this Mac.
    private static func inAddress(_ host: String) -> String? {
        guard !isLoopback(host) else { return nil }
        if host.contains(":") {
            var v6 = in6_addr()
            return !host.contains("%") && inet_pton(AF_INET6, host, &v6) == 1 ? "[\(host)]" : nil
        }
        let plain = host.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"): true
            default: false
            }
        }
        return plain && !host.isEmpty ? host : nil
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
