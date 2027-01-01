import Foundation
import WebKit

/// #2921: the hosts of one sign-in as its walls hold them: the guard, the rule list and the port at the proxy each ask here. One
/// for each sign-in, for as long as its block or a new view of it may come; WebBlocks keeps it. It only ever gets narrower.
///
/// The names are on disk in one place, the compiled rule lists (WebRules), and never in a log or an error text. #3591: the names that are *not*
/// on these lists and were asked for are in memory in one place more, WebSignInMissing. The entry of the sign-in holds it, and here is only the
/// weak way to it (`start.missing`): it stays after these lists are gone, at most an hour after the end, and only Settings shows it.
@MainActor package final class WebHostLists: PasskeyPrivate {
    /// Of the folder of its compiled lists; it tells nothing.
    nonisolated let id = UUID().uuidString.lowercased()
    let start: WebSignInStart
    var target: WebSignInTarget { start.target }
    private(set) var hasLanded = false
    /// The sign-in ended: its rule lists are gone, and none is made any more.
    private(set) var isOver = false
    /// From WebRules: `until` the landing, and `after` it.
    var rules: (until: WKContentRuleList, after: WKContentRuleList)?

    init(_ start: WebSignInStart) { self.start = start }

    package nonisolated var sizes: KeyValuePairs<String, Int> { ["sign-ins": 1] }

    /// For every text about an address outside the lists: it must not name it.
    static let outside = "an address outside this sign-in"

    /// G1 of #2921: the parts that stay open for scripts and images after the landing although the person is signed in there. From then on nothing
    /// asked of them carries a cookie: an answer that was on its way at the landing can still bring a new one.
    var cookieless: Set<String> { target.parts.filter { target.signIn.contains($0) || WebSignInNever.reason($0) != nil }.subtracting(target.sites) }

    /// The one a new view gets now.
    var rule: WKContentRuleList? { hasLanded ? rules?.after : rules?.until }
    var names: Set<String> { names(landed: hasLanded) }
    func names(landed: Bool) -> Set<String> {
        let page = target.sites.union(target.parts)
        return landed ? page : page.union(target.signIn)
    }

    /// Whether `url` may be the page on screen, or a frame in it. The page: a site, or a sign-in host until the landing; never a
    /// host that is only one of the parts. A part that is a sign-in host too, or one of WebSignInNever, gets no frame after the
    /// landing: the person is signed in there, and the agent has its hands back.
    func allows(_ url: URL?, inMainFrame: Bool) -> Bool {
        guard let url else { return false }
        if !inMainFrame, WebAddress.isPageMade(url) { return true }
        guard WebSignInTarget.isHTTPS(url), let host = WebAddress.host(of: url) else { return false }
        if target.sites.contains(host) || !hasLanded && target.signIn.contains(host) { return true }
        guard !inMainFrame, target.parts.contains(host) else { return false }
        return !hasLanded || !target.signIn.contains(host) && WebSignInNever.reason(host) == nil
    }

    /// A host the person may have been signed in at, whose page gets shut at the landing: a frame of it that is alive then would stay.
    func shutsLater(_ url: URL?) -> Bool {
        guard !hasLanded, let host = url.flatMap(WebAddress.host(of:)), !target.sites.contains(host) else { return false }
        return target.signIn.contains(host) || cookieless.contains(host)
    }

    /// #3591: a page asked for `name` and did not get it.
    func misses(_ name: String, _ use: WebSignInMissing.Use, in frame: String? = nil) {
        start.missing?.notes(name, use, in: frame, hasLanded: hasLanded)
    }
    /// The same of a move the guard refused. Nothing where another name on the lists would not help: http, another port, another scheme.
    func misses(_ url: URL?, inMainFrame: Bool) {
        guard let url, url.scheme?.lowercased() == "https", (url.port ?? 443) == 443, let host = WebAddress.host(of: url) else { return }
        misses(host, inMainFrame ? .page : .frame)
    }

    func lands() { hasLanded = true }
    func ends() { (isOver, rules) = (true, nil) }

    // MARK: what the sign-in hosts left

    /// Of a sign-in host, or of a part of `cookieless`, and of no site: a cookie for a whole domain that a site gets too is the site's sign-in.
    private func isLeft(_ domain: String) -> Bool {
        let name = domain.lowercased().drop { $0 == "." }
        func applies(_ host: String) -> Bool { host == name || domain.hasPrefix(".") && host.hasSuffix("." + name) }
        return target.signIn.union(cookieless).contains(where: applies) && !target.sites.contains(where: applies)
    }

    /// WebKit names what a page stored by the registrable domain alone, so of a sign-in host that shares it with a site the storage stays:
    /// no page and no frame of that host comes to read it.
    private static let stored = WKWebsiteDataStore.allWebsiteDataTypes().subtracting([WKWebsiteDataTypeCookies])

    /// Removes the cookies and the storage of the sign-in hosts, and reads both back. Only once nothing of these hosts can come in any more.
    func empties(_ store: WKWebsiteDataStore) async -> Bool {
        let cookies = store.httpCookieStore
        // The pages WebKit keeps for Back too: one of a site can hold a living frame of a sign-in host, which no wall is asked about.
        await store.removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast)
        for cookie in await cookies.allCookies() where isLeft(cookie.domain) { await cookies.deleteCookie(cookie) }
        func records() async -> [WKWebsiteDataRecord] {
            await store.dataRecords(ofTypes: Self.stored).filter { isLeft("." + $0.displayName) }
        }
        let old = await records()
        if !old.isEmpty { await store.removeData(ofTypes: Self.stored, for: old) }
        let left = await cookies.allCookies().contains { isLeft($0.domain) }, more = await records()
        return !left && more.isEmpty
    }
}
