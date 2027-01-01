import Foundation
import ProsperControl
import WebKit

/// #3267: a page sends the person to another site to sign in, and they come back. What that site left in the block goes then, or an agent could
/// open its other pages as the person. One for each view, as the store is; none in the block of a sign-in from the phone (WebHostLists).
///
/// Of the main frame only: a sign-in in a frame stays. After a crash the next open has a new store, as after a close, so nothing is left to remove.
@MainActor final class WebVisits {
    /// From the page that leads there until another one than those of signing in comes.
    private final class Visit {
        /// The site it began at, and those of the sign-in pages since. nil: an agent opened the sign-in page itself (#3629).
        let home: String?
        var sites: Set<String>
        var noted: WebCookieNote?
        /// The person pressed, typed or pasted on a sign-in page, or gave a passkey there: in this visit or before it.
        var isUsed: Bool
        init(from home: String?, to site: String, isUsed: Bool) { (self.home, sites, self.isUsed) = (home, [site], isUsed) }
    }

    /// The view's. Not held: a store that outlives its closed view lets WebKit's network process send what still waited there.
    private weak var store: WKWebsiteDataStore?
    private var visit: Visit?
    private(set) var clearing: Task<Void, Never>?
    private var clearings = 0
    /// What could not be removed, twice: their pages are never for agents in this block.
    private(set) var unclean: Set<String> = []
    /// The person signed in in this block, with or without a visit: a company's own sign-in page in the middle ends one.
    private var hasSignedIn = false
    /// #3629: for which product the main frame last went to each host that many products share, the newest last; nil: it could not be told. What
    /// the host keeps is from there. One that fell out counts as another product, so it may be short.
    private var products: [(host: String, client: String?)] = []
    private var hasDropped = false
    nonisolated static let mostProducts = 16
    var rememberedProducts: Int { products.count }
    /// The tests hold these, or make them fail, here.
    var notes: @MainActor (WKWebsiteDataStore) async -> WebCookieNote = { await WebLeftovers.notes($0) }
    var clears: @MainActor (WKWebsiteDataStore, WebCookieNote, _ keeping: Set<String>, _ on: Set<String>) async -> Set<String> = {
        await WebLeftovers.clears($0, since: $1, keeping: $2, on: $3)
    }
    var forgets: @MainActor (WKWebsiteDataStore, _ host: String) async -> Bool = { await WebLeftovers.forgets($0, $1) }

    init(_ store: WKWebsiteDataStore) { self.store = store }

    var isOn: Bool { visit != nil }
    var isUsed: Bool { visit?.isUsed == true }

    /// The address the main frame asks for now, which may redirect; nil: none. WebKit's own is the new one already when the guard is asked about a
    /// redirect. A load of the app sets it before, so an address the person opened begins nothing.
    var trail: URL?
    /// #3629: the site an agent's load asks for, until its page comes.
    private var agents: String?

    /// Right before a load of the app. What an agent opens begins a visit when it is, or redirects to, a sign-in page of its own site.
    func opens(_ url: URL, isAgents: Bool) { agents = isAgents ? WebSite.of(url) : nil }

    /// Nothing is on its way any more.
    func moveEnds() { (trail, agents, made) = (nil, nil, nil) }

    /// #3629: the address of a step that was made again after the removal, until the guard is next asked about the main frame. That one passes:
    /// for an address that names no product each question would remove again, without end.
    var made: URL?

    /// Whatever it asks for, the mark is used up.
    func isMade(_ url: URL?) -> Bool {
        defer { made = nil }
        return made != nil && made == url
    }

    /// The guard was asked about a move of the main frame from `page`, or from the address that redirects.
    /// A visit whose sign-in page never came goes on, with its older note: then more goes, never less.
    func goes(from page: URL?, to url: URL?, inHistory: Bool) {
        let from = inHistory ? page : trail ?? page
        trail = url
        guard let site = WebSite.of(url), WebAgentHosts.kind(of: url) == .signIn else { return }
        if let visit {
            if site != visit.home { visit.sites.insert(site) }
        } else if site == agents {
            visit = Visit(from: nil, to: site, isUsed: hasSignedIn)
        } else if let home = WebSite.of(from), home != site {
            visit = Visit(from: home, to: site, isUsed: hasSignedIn)
        }
    }

    /// Answers the guard's question about a page: after a clearing that runs, and once the cookies are noted. `refused`: see `admits`.
    func lets(_ url: URL? = nil, refused: @escaping @MainActor () -> Void = {}, _ answer: @escaping @MainActor () -> Void) {
        let asks = WebAgentHosts.asks(url)
        guard clearing != nil || visit != nil && visit?.noted == nil || asks.map(isOther) == true else {
            if let asks { remembers(asks.host, asks.client) }
            return answer()
        }
        Task {
            while let clearing { await clearing.value }
            if let store, let visit, visit.noted == nil {
                let noted = await notes(store)
                if visit.noted == nil { visit.noted = noted }
            }
            if let asks, await !admits(asks) { refused() } else { answer() }
        }
    }

    /// Something is removed before this page is asked for.
    func holds(_ url: URL) -> Bool { clearing != nil || WebAgentHosts.asks(url).map(isOther) == true }

    func personSignsIn() {
        hasSignedIn = true
        visit?.isUsed = true
    }

    /// A page is on screen. `isEarly`: that of an older move, while a load of the app has not started.
    func comes(_ url: URL?, isEarly: Bool = false) {
        trail = nil
        if !isEarly { agents = nil }
        // An agent opened the sign-in page: the person signed in to that site itself, and the agent goes on there.
        if let visit, visit.home == nil, WebAgentHosts.kind(of: url) != .signIn, let site = WebSite.of(url) { return ends(at: site) }
        guard let visit, let site = WebSite.of(url), !visit.sites.contains(site) else { return }
        ends(at: site)
    }

    /// From the address field: they want to be there.
    func personOpens(_ url: URL?) {
        if let site = WebSite.of(url), visit?.sites.contains(site) == true { visit = nil }
    }

    /// The visit is over. Its first site stays, and `site`, where the person is now: their login may be there.
    func ends(at site: String? = nil) {
        guard let visit else { return }
        self.visit = nil
        guard visit.isUsed, let noted = visit.noted, let store else { return }   // without the view its store is gone, and all in it
        let keeping = Set([visit.home, site].compactMap(\.self))
        runs { [self] in
            var left = await clears(store, noted, keeping, visit.sites)
            if !left.isEmpty { left = await clears(store, noted, keeping, visit.sites) }
            unclean.formUnion(left)
        }
    }

    /// One after another; `clearing` is nil once the last is done.
    private func runs(_ work: @escaping @MainActor () async -> Void) {
        let before = clearing
        clearings += 1
        let mine = clearings
        clearing = Task {
            await before?.value
            await work()
            if mine == clearings { clearing = nil }
        }
    }

    func isUnclean(_ url: URL?) -> Bool { WebSite.of(url).map(unclean.contains) == true }

    // MARK: one sign-in service, many products (#3629)

    /// What the host keeps can be of another product: a login, or a sign-in that was only begun there, which the person could then end for it.
    /// So also before they signed in; the first time at a host nothing is removed.
    private func isOther(_ asks: WebAgentHosts.Asks) -> Bool {
        guard let last = products.last(where: { $0.host == asks.host }) else { return hasSignedIn || hasDropped }
        return last.client == nil || last.client != asks.client
    }

    private func remembers(_ host: String, _ client: String?) {
        products.removeAll { $0.host == host }
        products.append((host, client))
        guard products.count > Self.mostProducts else { return }
        products.removeFirst()
        hasDropped = true
    }

    /// Before the page is asked for: for another product the host first forgets the person. False: it did not, so the page must not load.
    private func admits(_ asks: WebAgentHosts.Asks) async -> Bool {
        while let clearing { await clearing.value }
        if isOther(asks) {
            remembers(asks.host, nil)           // until all of it is gone
            guard let store else { return false }
            let isGone = WebForgotten()
            runs { [self] in isGone.value = await forgets(store, asks.host) }
            await clearing?.value
            guard isGone.value else { return false }
        }
        remembers(asks.host, asks.client)
        return true
    }
}

@MainActor private final class WebForgotten { var value = false }

extension WebBlock {
    /// Before an agent's load begins, or its page would come with the login of the visit. What still loads ends first: its answer could bring that again.
    func agentOpens() async {
        guard let visits, !crashed else { return }   // after a crash the open makes a new store
        if visits.isUsed { stop(followed: true) }
        visits.comes(shown)   // #3629: a sign-in page can turn into the site's own without a load
        visits.ends()
        await visits.clearing?.value
    }
}

extension WebBlockCommands {
    static var clears: ControlError { ControlError.busy("what a sign-in left in this block is being removed") }

    /// Some milliseconds, so no command waits for it.
    func checkCleared(_ id: String) throws {
        if blocks.blocks[id]?.visits?.clearing != nil { throw Self.clears }
    }
}
