import Foundation

/// #3621: the pages on which an agent does nothing, and those on which the person signs in. Pure: it looks at the address only.
///
/// Another question than WebSignInNever, whose wider list says which sites a sign-in from the phone may not be for.
enum WebAgentHosts {
    enum Kind: Equatable, Sendable {
        /// Nothing on it is for an agent: an account, its administrators, or every password at once.
        case never
        /// Once the person signed in, only they press here.
        case signIn
    }

    static let never: Set<String> = [
        // The account: passkeys, recovery, a copy of everything.
        "myaccount.google.com", "admin.google.com", "passwords.google.com", "takeout.google.com",
        "myaccount.microsoft.com", "mysignins.microsoft.com", "account.microsoft.com", "account.live.com",
        "entra.microsoft.com", "aad.portal.azure.com", "admin.microsoft.com", "admin.cloud.microsoft",
        "account.apple.com",
        // Who may sign in to everything of a company.
        "manage.auth0.com", "console.jumpcloud.com", "console.pingone.com", "console.pingone.eu", "one.dash.cloudflare.com",
        // Password managers.
        "vault.bitwarden.com", "vault.bitwarden.eu", "my.1password.com", "my.1password.eu", "my.1password.ca", "start.1password.com",
        "app.dashlane.com", "lastpass.com", "www.lastpass.com", "keepersecurity.com", "www.keepersecurity.com",
        "keepersecurity.eu", "app.nordpass.com", "pass.proton.me", "account.proton.me",
    ]
    /// With the dash: "acme-admin.okta.com", never "admin.okta.com".
    static let neverEndings = ["-admin.okta.com", "-admin.oktapreview.com", "-admin.okta-emea.com"]
    /// Each team and family has its vault and its administration at a name of its own, so every name below but the site's own pages.
    static let neverBelow = ["1password.com", "1password.eu", "1password.ca"]
    static let openBelow: Set<String> = ["www", "support", "developer", "blog", "releases"]

    static let signIn: Set<String> = [
        "accounts.google.com", "accounts.youtube.com", "login.microsoftonline.com", "login.microsoft.com", "login.live.com",
        "appleid.apple.com", "idmsa.apple.com", "auth.openai.com", "auth0.openai.com", "id.atlassian.com", "auth.atlassian.com",
        "signin.aws.amazon.com", "login.salesforce.com",
    ]
    /// Every name below one of these, not the name itself.
    static let signInBelow = ["okta.com", "oktapreview.com", "okta-emea.com", "onelogin.com", "auth0.com", "b2clogin.com", "ciamlogin.com",
                              "awsapps.com", "signin.aws.amazon.com"]
    /// The path itself and all below it. The rest of these sites is in neither list.
    static let signInPaths: [(host: String, path: String)] = [
        ("github.com", "/login"), ("github.com", "/sessions"), ("gitlab.com", "/oauth"), ("gitlab.com", "/users"),
        ("claude.ai", "/oauth"), ("claude.ai", "/login"), ("platform.claude.com", "/oauth"), ("console.anthropic.com", "/oauth"),
    ]

    /// `isMarked`: the person signed in in this block. Then a page of any host that gives rights to another program is one of signing in too.
    static func kind(of url: URL?, isMarked: Bool = false) -> Kind? {
        guard let url, let host = host(of: url) else { return nil }
        if never.contains(host) || neverEndings.contains(where: host.hasSuffix) { return .never }
        if neverBelow.contains(where: { host.hasSuffix("." + $0) && !openBelow.contains(String(host.dropLast($0.count + 1))) }) { return .never }
        if signIn.contains(host) || signInBelow.contains(where: { host.hasSuffix("." + $0) }) { return .signIn }
        if signInPaths.contains(where: { $0.host == host }) {
            let path = path(of: url)
            if signInPaths.contains(where: { $0.host == host && (path == $0.path || path.hasPrefix($0.path + "/")) }) { return .signIn }
        }
        if isCompanysWayBack(host, url) { return .signIn }
        return isMarked && givesRights(url) ? .signIn : nil
    }

    /// #3675: www.google.com/a/<domain>/acs, where a company's own sign-in page sends the person back to Google. Nobody has checked that Google
    /// uses it. #3684: github.com/orgs/<name>/saml/consume, and the same below /enterprises.
    private static func isCompanysWayBack(_ host: String, _ url: URL) -> Bool {
        let parts = path(of: url).split(separator: "/")
        switch host {
        case "www.google.com": return parts.count == 3 && parts.first == "a" && parts.last == "acs"
        case "github.com": return parts.count == 4 && ["orgs", "enterprises"].contains(parts.first) && parts.suffix(2) == ["saml", "consume"]
        default: return false
        }
    }

    /// #3684: the sites of one provider, each with a sign-in host in the list above, between which it sends a sign-in on. accounts.google.<country>
    /// is not among them: that waits for a try by hand.
    static let providers: [Set<String>] = [["google.com", "youtube.com"], ["microsoftonline.com", "microsoft.com", "live.com"]]

    static func isOneProvider(_ site: String, _ others: Set<String>) -> Bool { providers.contains { $0.contains(site) && !$0.isDisjoint(with: others) } }

    static func host(of url: URL) -> String? {
        url.host(percentEncoded: false).flatMap(plain)
    }

    /// As hosts are compared: in small letters, without the dots at the end.
    static func plain(_ host: String) -> String? {
        var host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return host.isEmpty ? nil : host
    }

    /// As the site may read it: decoded, in small letters, without empty parts and with "." and ".." resolved.
    static func path(of url: URL) -> String {
        var parts: [Substring] = []
        let whole = decoded(url.path(percentEncoded: true)).lowercased()
        for part in whole.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// An OAuth or SAML request, or the code of a device.
    static func givesRights(_ url: URL) -> Bool {
        let text = [url.query(percentEncoded: true), url.fragment(percentEncoded: true)].compactMap(\.self).joined(separator: "&")
        // A fragment can hold a path with a query of its own.
        let names = Set(text.split { "&?;#/".contains($0) }.map { part in decoded(String(part.prefix { $0 != "=" })).lowercased() })
        return names.contains("client_id") && !names.isDisjoint(with: ["redirect_uri", "response_type", "request_uri"])
            || names.contains("samlrequest") || names.contains("user_code")
    }

    /// #3675: for which product an address begins a sign-in; nil: it begins none that it names, as the way back from a company's page. All that is
    /// named, in its order: nobody knows which of two the site takes.
    static func product(of url: URL) -> [String]? {
        givesRights(url) ? values(of: ["client_id", "samlrequest", "user_code"], in: url).map { $0.name + $0.value } : nil
    }

    /// Each value with its "=".
    private static func values(of names: Set<String>, in url: URL) -> [(name: String, value: String)] {
        var named: [(name: String, value: String)] = []
        for text in [url.query(percentEncoded: true), url.fragment(percentEncoded: true)].compactMap(\.self) {
            for part in text.split(whereSeparator: { "&?;#".contains($0) }) {
                // A name can stand behind a path, and a value can have a "/" too.
                let bits = part.split(separator: "/", omittingEmptySubsequences: false)
                for i in bits.indices {
                    let name = decoded(String(bits[i].prefix { $0 != "=" })).lowercased()
                    guard names.contains(name) else { continue }
                    let value = bits[i...].joined(separator: "/").drop { $0 != "=" }
                    named.append((name, value.removingPercentEncoding ?? String(value)))
                }
            }
        }
        return named
    }

    /// #3629: a host that lets one customer's person into each of its products (WebLeftovers.spared), and the product an address of it asks for.
    struct Asks: Equatable, Sendable {
        let host: String
        /// nil: it asks, and for which one cannot be told.
        let client: String?
    }

    /// nil: another host, or an address in the middle of a sign-in, which names no product.
    static func asks(_ url: URL?) -> Asks? {
        guard let url, kind(of: url) == .signIn, let host = host(of: url), WebLeftovers.spared.contains(WebSite.of(host)) else { return nil }
        var clients: Set<String> = [], isSAML = false
        for part in (url.query(percentEncoded: true) ?? "").split(whereSeparator: { "&;".contains($0) }) {
            let name = part.prefix { $0 != "=" }, value = part.dropFirst(name.count + 1)
            switch decoded(String(name)).lowercased() {
            case "client_id": clients.insert(value.removingPercentEncoding ?? String(value))
            case "samlrequest": isSAML = true
            default: break
            }
        }
        let path = path(of: url) + "/"
        // The way back from a company's own SAML page has such a path too: what the service noted of the sign-in must still be there.
        if path.contains("/wsfed") || path.contains("/samlp/") && !path.hasSuffix("/samlp/sso/assertionconsumer/") { isSAML = true }
        if clients.isEmpty, !isSAML { return nil }
        return Asks(host: host, client: isSAML || clients.count > 1 ? nil : clients.first.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Until it no longer changes, at most 3 times. Byte by byte: one bad escape must not leave the rest undecoded.
    private static func decoded(_ text: String) -> String {
        var text = text
        for _ in 0..<3 {
            let bytes = Array(text.utf8)
            var out: [UInt8] = [], i = 0
            while i < bytes.count {
                if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                    out.append(high << 4 | low)
                    i += 3
                } else {
                    out.append(bytes[i])
                    i += 1
                }
            }
            if out == bytes { break }
            text = String(decoding: out, as: UTF8.self)
        }
        return text
    }

    private static func hex(_ byte: UInt8) -> UInt8? { Character(UnicodeScalar(byte)).hexDigitValue.map { UInt8($0) } }

    /// For the scripts that go into frames: a page can open its frames to a name beside it (document.domain), so "can be read" is not enough.
    /// `isNever(document)`; the address is taken from the prototype, as an element's name can stand in for a property.
    static let script = """
    const NEVER = new Set([\(never.sorted().map { "'\($0)'" }.joined(separator: ","))]), NEVER_ENDINGS = [\(neverEndings.map { "'\($0)'" }.joined(separator: ","))];
    const NEVER_BELOW = [\(neverBelow.map { "'\($0)'" }.joined(separator: ","))], OPEN_BELOW = new Set([\(openBelow.sorted().map { "'\($0)'" }.joined(separator: ","))]);
    const isNever = d => {
      const url = Object.getOwnPropertyDescriptor(Document.prototype, 'URL').get.call(d);
      if (!/^https?:/.test(url)) return false;
      const name = new URL(url).hostname.replace(/\\.+$/, '');
      return NEVER.has(name) || NEVER_ENDINGS.some(e => name.endsWith(e))
        || NEVER_BELOW.some(b => name.endsWith('.' + b) && !OPEN_BELOW.has(name.slice(0, -b.length - 1)));
    };
    """
}
