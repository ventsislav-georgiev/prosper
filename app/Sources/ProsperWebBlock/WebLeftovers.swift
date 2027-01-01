import Foundation
import WebKit

/// #3267: whose a host is. Cookies and what a page stored are shared within one site.
enum WebSite {
    private static let seconds: Set<Substring> = ["co", "com", "org", "net", "gov", "edu", "ac"]

    /// The last two labels; three below an end such as co.uk; an address in numbers and a name of one label are their own site. Of a cookie's
    /// domain too, with its dot.
    /// A shortcut: a small table instead of the public suffix list. Two customers of one host (github.io, or go.jp) count as one site, so more
    /// goes, and more is kept, than WebKit itself would say.
    static func of(_ host: String) -> String {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")), labels = name.split(separator: ".")
        guard labels.count > 2, !name.contains(":"), let end = labels.last, Int(end) == nil else { return name }
        let isLonger = end.count == 2 && seconds.contains(labels[labels.count - 2])
        return labels.suffix(isLonger ? 3 : 2).joined(separator: ".")
    }

    static func of(_ url: URL?) -> String? { url.flatMap(WebAgentHosts.host(of:)).map { of($0) } }
}

/// The cookies that were there. Their values are in memory only, and its description has none.
struct WebCookieNote: Sendable, PasskeyPrivate {
    private struct Cookie: Hashable, Sendable {
        let name, domain, path, value: String
        init(_ c: HTTPCookie) { (name, domain, path, value) = (c.name, c.domain.lowercased(), c.path, c.value) }
    }
    private let cookies: Set<Cookie>

    init(_ all: [HTTPCookie]) { cookies = Set(all.map { Cookie($0) }) }
    var sizes: KeyValuePairs<String, Int> { ["cookies": cookies.count] }

    /// As it was: a cookie with another value is not.
    func has(_ cookie: HTTPCookie) -> Bool { cookies.contains(Cookie(cookie)) }
}

/// #3267: what a sign-in at another site leaves in the store of a block, and its removal.
@MainActor enum WebLeftovers {
    /// The security review's answer: each name below one of these is the sign-in of one product, and many such products ask it again at every
    /// reload. So these sites stay as they are, until another product asks (#3629).
    nonisolated static let spared: Set<String> = ["auth0.com", "b2clogin.com", "ciamlogin.com"]

    /// #3675: the other sites of those that own a sign-in service. A way through one of them leaves the same login there, so it goes too.
    nonisolated static let families: Set<String> = [
        "youtube.com", "gmail.com", "googleusercontent.com", "googleapis.com", "android.com", "withgoogle.com",
        "microsoft.com", "microsoftonline.com", "live.com", "office.com", "office365.com", "sharepoint.com", "outlook.com", "azure.com", "azure.net",
        "azurewebsites.net", "windows.net", "windowsazure.com", "dynamics.com", "powerbi.com", "powerapps.com", "visualstudio.com", "cloud.microsoft",
        "bing.com", "msn.com", "skype.com", "xbox.com", "linkedin.com", "github.com", "gitlab.com",
        "apple.com", "icloud.com", "openai.com", "chatgpt.com", "claude.ai", "claude.com", "anthropic.com",
        "atlassian.com", "atlassian.net", "bitbucket.org", "trello.com", "amazon.com", "awsapps.com", "salesforce.com", "force.com",
        "okta.com", "oktapreview.com", "okta-emea.com", "okta-gov.com", "onelogin.com", "site.com", "visualforce.com",
        "microsoft365.com", "live.net", "microsoftonline.us", "azure.us", "sharepoint.us", "blogger.com", "blogspot.com", "ghe.com",
    ]
    /// Google and Amazon have a name in each country too.
    nonisolated static func isOfFamily(_ site: String) -> Bool { families.contains(site) || site.hasPrefix("google.") || site.hasPrefix("amazon.") }

    static func notes(_ store: WKWebsiteDataStore) async -> WebCookieNote { WebCookieNote(await store.httpCookieStore.allCookies()) }

    /// Removes each cookie that is new or changed since `noted`, and all other storage of its site and of `sites`, also what was there before.
    /// Nothing of a site in `keeping`. The sites of which something is still there; empty: it is done.
    static func clears(_ store: WKWebsiteDataStore, since noted: WebCookieNote, keeping: Set<String>, on sites: Set<String>,
                       sparing: Set<String> = spared) async -> Set<String> {
        let kept = keeping.union(sparing)
        func goes(_ c: HTTPCookie) -> Bool { !kept.contains(WebSite.of(c.domain)) && !noted.has(c) }
        let going = sites.union(await store.httpCookieStore.allCookies().filter(goes).map { WebSite.of($0.domain) }).subtracting(kept)
        return Set(await store.empties(cookies: goes) { going.contains(WebSite.of($0)) }.map { WebSite.of($0) })
    }

    /// #3629: removes each cookie `host` would get and what its pages stored, and reads back. True: nothing of it is there.
    /// WebKit names the storage by the site alone, so that of the hosts beside it goes too; their cookies, which are the sign-in, stay.
    static func forgets(_ store: WKWebsiteDataStore, _ host: String) async -> Bool {
        func gets(_ c: HTTPCookie) -> Bool {
            let domain = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
        let site = WebSite.of(host)
        return await store.empties(cookies: gets) { WebSite.of($0) == site }.isEmpty
    }
}

extension WKWebsiteDataStore {
    private static let stored = allWebsiteDataTypes().subtracting([WKWebsiteDataTypeCookies])

    /// Removes the cookies and the storage and reads both back: the domains of which something is still there. `names`: WebKit names what a
    /// page stored by the registrable domain alone.
    func empties(cookies isLeft: (HTTPCookie) -> Bool, names: (String) -> Bool) async -> [String] {
        // The pages WebKit keeps for Back too: one of a site can hold a living frame of a sign-in host, which no wall is asked about.
        await removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast)
        for cookie in await httpCookieStore.allCookies() where isLeft(cookie) { await httpCookieStore.deleteCookie(cookie) }
        let old = await dataRecords(ofTypes: Self.stored).filter { names($0.displayName) }
        if !old.isEmpty { await removeData(ofTypes: Self.stored, for: old) }
        let left = await httpCookieStore.allCookies().filter(isLeft).map(\.domain)
        return await left + dataRecords(ofTypes: Self.stored).map(\.displayName).filter(names)
    }
}
