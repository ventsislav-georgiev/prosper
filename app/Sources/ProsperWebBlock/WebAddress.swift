import Foundation

/// #2793: the two kinds of block. A view keeps the kind it was made with for its whole life (WebBlock).
package enum WebBlockKind: String, Sendable, CaseIterable {
    /// Pages this Mac serves: localhost, 127.0.0.1 and ::1, any port.
    case local
    /// Pages of a host name with a dot. Never an IP address, public ones included.
    case internet
}

/// #2793 (OQ-2778): which addresses a web block may open. Pure: it looks at the text only and never resolves a name; what
/// a name resolves to is the proxy's check (#2819). The same check judges the typed address and, in the navigation
/// check, the URL WebKit itself settled on, so an unusual spelling cannot pass by being read differently.
package enum WebAddress: Equatable, Sendable {
    case local
    case internet
    case refused(String)

    package var kind: WebBlockKind? {
        switch self {
        case .local: .local
        case .internet: .internet
        case .refused: nil
        }
    }

    package init(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            self = .refused("only http and https addresses open here")
            return
        }
        guard url.user(percentEncoded: true) == nil, url.password(percentEncoded: true) == nil else {
            self = .refused("an address with a user name or password is not opened")
            return
        }
        if let port = url.port, !(1...65535).contains(port) {
            self = .refused("the port is not valid")
            return
        }
        guard let host = Self.host(of: url) else {
            self = .refused("the address has no host")
            return
        }
        if ["localhost", "127.0.0.1", "::1"].contains(host) {
            self = .local
        } else if Self.isInternetName(host) {
            self = .internet
        } else {
            self = .refused("only localhost, 127.0.0.1, ::1 and host names with a dot open here, no other IP address")
        }
    }

    /// The host in lower case, an IPv6 one without its brackets.
    package static func host(of url: URL) -> String? {
        guard var host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host
    }

    /// A name with a dot that no parser reads as an IP address. The URL standard reads a host as IPv4 when its last label
    /// is a number (decimal, or hex after 0x), so that is the test here: it covers every short, octal and hex form.
    private static func isInternetName(_ host: String) -> Bool {
        guard host.utf8.allSatisfy({ byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"): true
            default: false   // a colon or bracket (IPv6), a percent escape, anything not ASCII
            }
        }) else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, !labels.contains(""), let last = labels.last else { return false }
        if last == "localhost" || last == "local" { return false }
        if last.allSatisfy(\.isNumber) { return false }
        if last.hasPrefix("0x"), last.dropFirst(2).allSatisfy(\.isHexDigit) { return false }
        return true
    }

    /// What a frame may show besides pages of the block's kind: documents the page itself wrote. Their requests are
    /// still the page's, under the same rule list.
    package static func isPageMade(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "blob", "data": true
        case "about": ["about:blank", "about:srcdoc"].contains(url.absoluteString.prefix { $0 != "#" && $0 != "?" }.lowercased())
        default: false
        }
    }

    /// Scheme, host and port: all of an address that a state or a log line may hold.
    package static func origin(_ url: URL?) -> String {
        guard let url, let scheme = url.scheme?.lowercased(), let host = host(of: url) else { return "" }
        let name = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(name)" + (url.port.map { ":\($0)" } ?? "")
    }
}
