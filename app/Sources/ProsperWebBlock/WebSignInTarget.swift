import Foundation

/// #3253: a target as the phone sent it with "Open", every part checked. The initializer is the only way to one, so a
/// block of a sign-in knows no host that did not pass here. Pure.
package struct WebSignInTarget: Sendable, PasskeyPrivate {
    /// As it came; nothing of it is good yet.
    package struct Raw: Sendable, PasskeyPrivate {
        package var name: String, start: String, sites: [String], signin: [String], parts: [String], strict: Bool

        package init(name: String, start: String, sites: [String], signin: [String], parts: [String], strict: Bool) {
            (self.name, self.start, self.sites, self.signin, self.parts, self.strict) = (name, start, sites, signin, parts, strict)
        }
        package var sizes: KeyValuePairs<String, Int> { ["sites": sites.count, "signin": signin.count, "parts": parts.count] }
    }

    /// Fixed words: none of them holds a part of the target.
    package enum Refusal: String, Error, Sendable, CaseIterable {
        /// Badly written, or not the one the agent asked for.
        case name
        /// Over 2 KB, not https, another port, a user or password in it, or no address.
        case start
        /// The start address is on no site of the target.
        case startHost
        case noSites, tooManyHosts
        /// Not a DNS name in lower case as PasskeyAsk wants it: an IP address, a port, a "*", a dot at the end.
        case host
        /// A site of WebSignInNever.
        case never
    }

    static let maxStart = 2048, maxHosts = 40

    package let name: String, start: URL
    package let sites: Set<String>, signIn: Set<String>, parts: Set<String>
    package let strict: Bool
    /// A site is a cloud console: the phone's card warns.
    package let isConsole: Bool

    /// Where a passkey question may come from.
    var asking: Set<String> { sites.union(signIn) }
    package var sizes: KeyValuePairs<String, Int> { ["sites": sites.count, "signin": signIn.count, "parts": parts.count] }

    package init(_ raw: Raw, for asked: String) throws(Refusal) {
        guard Self.isName(raw.name), raw.name == asked else { throw .name }
        guard !raw.sites.isEmpty else { throw .noSites }
        guard raw.sites.count <= Self.maxHosts, raw.signin.count <= Self.maxHosts, raw.parts.count <= Self.maxHosts,
              raw.sites.count + raw.signin.count + raw.parts.count <= Self.maxHosts else { throw .tooManyHosts }
        for host in raw.sites + raw.signin + raw.parts where PasskeyAsk.name(host) != host { throw .host }
        guard raw.sites.allSatisfy({ WebSignInNever.reason($0) == nil }) else { throw .never }
        guard raw.start.utf8.count <= Self.maxStart, raw.start.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
              let start = URL(string: raw.start, encodingInvalidCharacters: false), Self.isHTTPS(start) else { throw .start }
        guard let host = WebAddress.host(of: start), raw.sites.contains(host) else { throw .startHost }
        (name, self.start, strict) = (raw.name, start, raw.strict)
        (sites, signIn, parts) = (Set(raw.sites), Set(raw.signin), Set(raw.parts))
        isConsole = raw.sites.contains(where: WebSignInNever.isConsole)
    }

    /// 1 to 64 of A-Z a-z 0-9 _ . -
    static func isName(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    /// https on its usual port, to a host name, with no user or password.
    static func isHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && (url.port ?? 443) == 443 && WebAddress(url) == .internet
    }
}
