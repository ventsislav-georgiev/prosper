import Foundation
import ProsperControl
import WebKit

/// #3267: a page sends the person to another site to sign in, and they come back. What that site left in the block goes then, or an agent could
/// open its other pages as the person. One for each view; none in the block of a sign-in from the phone (WebHostLists).
///
/// Of the main frame only: a sign-in in a frame stays. After a crash the next open has a new store, as after a close, so nothing is left to remove.
@MainActor final class WebVisits {
    /// From the page that leads there until another one than those of signing in comes.
    private final class Visit {
        /// The site it began at, and those of the sign-in pages since. nil: an agent opened the sign-in page itself (#3629).
        private(set) var home: String?
        var sites: Set<String>
        var noted: WebCookieNote?
        /// The person pressed, typed or pasted on a sign-in page, or gave a passkey there: in this visit or before it.
        var isUsed: Bool
        /// #3675: another site than these was asked for since, and that of the page on screen when it is one. It can be a company's own sign-in page,
        /// which is on no list, or the end of the way, or a page of the agent's: which one, nobody can tell.
        var isOut = false, third: String?
        /// All third sites that were on screen; and those asked for since the last sign-in page, while no page came. nil: another page leads there.
        var shown: Set<String> = [], hops: Set<String>?
        /// #3684: those of `shown` that are ways out while it is blind (`letsOut`): since the last step back or forward. Such a step can bring the
        /// agent's page again after the person was at another product, which that page could then ask the service for.
        var outs: Set<String> = []
        /// #3693: the host of the sign-in page the person stepped to, and the site they stepped from, for as long as no other host is asked for.
        private var stepped: (host: String, from: String)?
        /// By host, for which product its sign-in page was asked last before the person signed in, or else first.
        private var products: [String: [String]] = [:]
        /// The site it began with, and the hosts whose sign-in pages were asked for.
        let first: String
        private(set) var hosts: Set<String> = []
        /// The host of the sign-in page asked for last, since one was asked for from outside. It can be for any product, whatever its address says,
        /// and that one's page would then come with the login. So only the way out tells (`letsOut`).
        var blind: String?
        /// A page came since it began: until then another move begins it anew (`startsOver`), and the next sign-in page is its first.
        var hasPage = false
        private(set) var isToBegin = false
        /// The host of the page on screen when it began.
        private var start: String?
        /// #3685: how many removals of it run or wait while it goes on (`drops`).
        var removals = 0
        /// #3694, for a window: each site it asked for, of any kind. What its pages left there goes with it.
        var seen: Set<String> = []
        /// The site whose sign-in page an agent opened in the opener; and: nothing of signing in was asked for since the marks were taken from there.
        private var opened: String?
        private(set) var isCopied = false
        /// `site` nil: of a window, before its first address is judged. The first sign-in page begins it anew.
        init(from home: String?, to site: String?, isUsed: Bool, on page: URL?, first: String? = nil) {
            (self.home, sites, self.isUsed, self.first, start) = (home, site.map { [$0] } ?? [], isUsed, first ?? site ?? "", page.flatMap(WebAgentHosts.host(of:)))
            isToBegin = site == nil
        }

        /// #3694: a window goes on with what the visit of its opener knows, or a page could get round that by opening one. Its ways out, its page and
        /// its note are its own. It counts as having had a page, or its first address would begin it anew without the marks.
        convenience init(of others: Visit, from home: String, on page: URL?) {
            self.init(from: home, to: nil, isUsed: others.isUsed, on: page, first: others.first)
            (sites, hosts, products, isOut, blind) = (others.sites, others.hosts, others.products, others.isOut, others.blind)
            (hasPage, isToBegin, isCopied, opened) = (true, false, true, others.home == nil ? others.first : nil)
        }

        /// #3685: while it is blind the service itself goes on to another product. Nobody knows for whom, so the next visit is blind too, and as
        /// open as this one: to where the person began, and to the page on screen.
        func goesOnBlind(to site: String, at host: String, on page: URL?) -> Visit {
            let next = Visit(from: home, to: site, isUsed: true, on: page, first: first)
            (next.blind, next.hasPage, next.outs) = (host, hasPage, third.map { [$0] } ?? [])
            return next
        }

        func asks(_ url: URL, at host: String) {
            isCopied = false
            hosts.insert(host)
            if blind != nil { blind = host }
            guard let product = WebAgentHosts.product(of: url), !isUsed || products[host] == nil else { return }
            products[host] = product
        }

        /// What it holds of the way out is from a move that no page came of, or from before anybody signed in: the next one can be for another
        /// product. Its note, its sites and its mark stay, so more goes, never less.
        func startsOver(from home: String?, on page: URL?, isToBegin: Bool) {
            (self.home, self.isToBegin, hasPage, isOut, third) = (home, isToBegin, false, false, nil)
            (shown, outs, stepped, hops, products, start) = ([], [], nil, nil, [:], page.flatMap(WebAgentHosts.host(of:)))
        }

        /// #3694: the opener moved the window. Its page is there all the time, so it can have shown each of the ways out itself, or been there when
        /// one came. Before anybody signed in it begins anew; after that what it knows stays.
        func moved(from home: String, on page: URL?) {
            guard isUsed else { return startsOver(from: home, on: page, isToBegin: true) }
            (self.home, third, outs, stepped) = (home, nil, [], nil)
        }

        /// #3693: a step to another page of the history. From a company's page back to signing in, that page alone stays a way out. Any other step
        /// leaves none.
        func steps(to host: String, isSignIn: Bool) {
            stepped = nil
            outs = []
            guard isSignIn, sites.contains(WebSite.of(host)), let third else { return }
            stepped = (host, third)
            outs = [third]
        }

        /// #3693: anything else the main frame asks for, a redirect too. The very host and not its site: below some of the sign-in sites anybody can
        /// have a host, and its page could ask another one for the product the person stepped from. nil: an address without a host.
        func goesOn(to host: String?, inHistory: Bool) {
            if let stepped {
                if let host, host == stepped.host || WebSite.of(host) == stepped.from { return }
            } else if !inHistory { return }
            stepped = nil
            outs = []
        }

        /// Nobody signed in yet, and the person is at a third site, or back on the page it began from: that is one too where many share a service.
        func isLeft(_ page: URL?) -> Bool {
            !isUsed && hasPage && (third != nil || start != nil && start == page.flatMap(WebAgentHosts.host(of:)))
        }

        /// From another host: a page of the agent's at a service that many share is a sign-in page too, and no third site. Not the first time
        /// between two hosts of one service: nothing of this visit is at the second. #3702: one of `from` is enough.
        func isForeign(_ host: String, from: [URL?]) -> Bool {
            from.contains {
                guard let other = $0.flatMap(WebAgentHosts.host(of:)) else { return true }
                return other != host && (hosts.contains(host) || WebSite.of(other) != WebSite.of(host))
            }
        }

        /// An agent opened the sign-in page of this site itself. The person signed in to that one, so the way back to its own pages is open.
        private func isOpened(_ site: String) -> Bool { home == nil && site == first || site == opened }

        /// A page that came from outside could use the login here without the person: for another page of the site, or for another product.
        func isMisused(by url: URL, from: [URL?]) -> Bool {
            guard let host = WebAgentHosts.host(of: url), sites.contains(WebSite.of(host)) else { return false }
            guard WebAgentHosts.kind(of: url) == .signIn else { return isOut || !isOpened(WebSite.of(host)) && isForeign(host, from: from) }
            guard let product = WebAgentHosts.product(of: url), blind != nil || isOut || isForeign(host, from: from) else { return false }
            return product != products[host]
        }

        /// Asked before the site of `url` is one of the visit's. Also when it names the product the person signed in for: another one can stand
        /// beside it, by a name only the service knows.
        func marks(_ host: String, from: [URL?]) {
            guard isUsed, sites.contains(WebSite.of(host)) else { return }
            if isOut || isForeign(host, from: from) { blind = host }
        }

        /// While it is blind, only to where the person began, or to a page they saw. Never to what an address names as the way back: who wrote it is
        /// not known. That ends the mark, but not at another sign-in page: it can be for any product of its service.
        ///
        /// #3684: to no page of the visit's own sites but those of signing in: its address or its form can carry the login itself, so to remove the
        /// cookies is not enough. And on to another sign-in host of the same provider, where the mark stays: that is no way out.
        /// `openers`: in a window, the site of its opener.
        func letsOut(to url: URL, at host: String, or openers: String?) -> Bool {
            guard blind != nil else { return true }
            let site = WebSite.of(host), isSignIn = WebAgentHosts.kind(of: url) == .signIn
            if sites.contains(site) { return isSignIn || isOpened(site) }
            if site == home || site == openers || outs.contains(site) {
                blind = isSignIn ? host : nil
                return true
            }
            guard isSignIn, WebAgentHosts.isOneProvider(site, sites) else { return false }
            blind = host
            return true
        }
    }

    /// What goes with the store, so a page and its window have one (#3261): a removal for the one holds up the other too.
    private final class Shared {
        /// The view's. Not held: a store that outlives its closed view lets WebKit's network process send what still waited there.
        weak var store: WKWebsiteDataStore?
        var clearing: Task<Void, Never>?, clearings = 0, unclean: Set<String> = [], hasSignedIn = false
        var products: [(host: String, client: String?)] = [], hasDropped = false
        /// #3705: the sites that keep a login no visit will remove. #3704: those a sign-in led to where the person had not begun (`isHeld`). Both for
        /// as long as the store.
        var standing: Set<String> = [], held: Set<String> = []
        init(_ store: WKWebsiteDataStore) { self.store = store }
    }
    private let shared: Shared
    private var store: WKWebsiteDataStore? { shared.store }
    private var visit: Visit?
    /// #3685: the address the person typed while the visit was blind, until its load begins (`opens`); and from then on that visit, until the page
    /// comes. The old page is on screen in that time and asks for nothing. What ends the load brings the visit back (`moveEnds`): a failure, a
    /// stop, a download, a step, a reload.
    private var typed: URL?, aside: Visit?
    /// #3261: the site of the opener, in a window: always a way out, and all that is kept there. "": its page has none, so every address is
    /// elsewhere (#3694).
    let home: String?
    /// #3694: the visits of the opener, and its page when the window was opened. On another host of it there is no window any more.
    private weak var opener: WebVisits?
    private let openersPage: URL?
    /// The visit of the page on screen. While the person's typed address is on its way in the opener, the page that opened the window is still there,
    /// and with it the visit that was put aside: a window goes on with that one.
    private var shownVisit: Visit? { aside ?? visit }
    private(set) var clearing: Task<Void, Never>? { get { shared.clearing } set { shared.clearing = newValue } }
    private var clearings: Int { get { shared.clearings } set { shared.clearings = newValue } }
    /// What could not be removed, twice: their pages are never for agents in this block.
    private(set) var unclean: Set<String> { get { shared.unclean } set { shared.unclean = newValue } }
    /// The person signed in in this block, with or without a visit.
    private var hasSignedIn: Bool { get { shared.hasSignedIn } set { shared.hasSignedIn = newValue } }
    /// #3629: for which product the main frame last went to each host that many products share, the newest last; nil: it could not be told. What
    /// the host keeps is from there. One that fell out counts as another product, so it may be short.
    private var products: [(host: String, client: String?)] { get { shared.products } set { shared.products = newValue } }
    private var hasDropped: Bool { get { shared.hasDropped } set { shared.hasDropped = newValue } }
    nonisolated static let mostProducts = 16

    /// #3704: where the person began: the site of the address they typed, and those their visit began at after a press there. `pressed`: the site of
    /// their last press on a page that is not for signing in, until one of another site comes. An open or a press of an agent empties all three.
    private var began: Set<String> = [], pressed: String?
    /// #3705: the sign-in site whose address the person typed. While no visit is on, what it leads to is theirs: a company's page with its apps.
    private var service: String?
    /// The address the person typed, until its load begins; that load is on its way; no load of this block began yet, so the next is its first.
    private var byHand: URL?, isTyping = false, isNew = true
    /// Each site asked for now that is not for signing in is held, unless the person began there. From a sign-in page of a site that keeps a login, from
    /// the way out of a blind visit, or from a held page that moves on by itself; until a page comes that is not for signing in. In it: the sites that
    /// keep a login and were asked for since, whose own pages are not held.
    private var through: Set<String>?
    var rememberedProducts: Int { products.count }
    /// The tests hold these, or make them fail, here.
    var notes: @MainActor (WKWebsiteDataStore) async -> WebCookieNote = { await WebLeftovers.notes($0) }
    var clears: @MainActor (WKWebsiteDataStore, WebCookieNote, _ keeping: Set<String>, _ on: Set<String>) async -> Set<String> = {
        await WebLeftovers.clears($0, since: $1, keeping: $2, on: $3)
    }
    var forgets: @MainActor (WKWebsiteDataStore, _ host: String) async -> Bool = { await WebLeftovers.forgets($0, $1) }

    init(_ store: WKWebsiteDataStore) { (shared, home, openersPage) = (Shared(store), nil, nil) }
    /// #3261. What removes is the opener's too.
    init(windowOf opener: WebVisits, from page: URL?) {
        (shared, home, self.opener, openersPage) = (opener.shared, WebSite.of(page) ?? "", opener, page)
        (notes, clears, forgets) = (opener.notes, opener.clears, opener.forgets)
        began = opener.began.union([opener.pressed].compactMap(\.self))   // #3704: a press there opened it
    }

    var isOn: Bool { visit != nil }
    var isUsed: Bool { shownVisit?.isUsed == true }
    /// #3675: a third site's page is on screen, and the login of the visit is still there.
    var isOutside: Bool { visit?.third != nil && isUsed }

    /// The address the main frame asks for now, which may redirect; nil: none. WebKit's own is the new one already when the guard is asked about a
    /// redirect. A load of the app sets it before, so an address the person opened begins nothing.
    private(set) var trail: URL?
    /// #3675: what was asked for last has started. The guard is asked about a redirect and about another move of the page in the same way, and only
    /// after its start can a move redirect.
    private var runs = false

    /// #3693: a step in the history was asked for, and its page has not come. WebKit calls a redirect of a step a step too, and that one is none.
    private var isStepping = false

    func starts() { runs = trail != nil }

    /// A load of the app: of what the guard was just asked about, or a move of its own, whose address WebKit may still spell in another way.
    func loads(_ url: URL?, from page: URL?) {
        if trail != url {
            startsOver(from: page)
            runs = true
        }
        trail = url
    }

    /// Another move begins at `page`. `byOpener`: see `goes`.
    private func startsOver(from page: URL?, byOpener: Bool = false) {
        guard let visit else { return }
        if let home, byOpener { visit.moved(from: home, on: page) }
        if !visit.hasPage { visit.startsOver(from: WebSite.of(page) ?? home, on: page, isToBegin: true) }
    }

    /// #3629: the site an agent's load asks for, until its page comes.
    private var agents: String?

    /// Right before a load of the app. What an agent opens begins a visit when it is, or redirects to, a sign-in page of its own site.
    func opens(_ url: URL, isAgents: Bool) {
        agents = isAgents ? WebSite.of(url) : nil
        if isAgents { agentActs() }
        if !isAgents, isNew || byHand == url {
            (began, pressed, service, isTyping) = (Set([WebSite.of(url)].compactMap(\.self)), nil, WebSite.of(url), true)
        }
        if isAgents || isTyping { through = nil }
        (isNew, byHand) = (false, nil)
        if typed == url { (aside, visit) = (visit, nil) }
        typed = nil
        visit?.hops = nil
    }

    /// Nothing is on its way any more.
    func moveEnds() {
        (trail, runs, agents, made, isStepping) = (nil, false, nil, nil, false)
        typingEnds()
        if let aside { (visit, self.aside) = (aside, nil) }
    }

    /// #3685: an address the person typed is on its way from a blind visit.
    var isAside: Bool { aside != nil }

    /// #3693: a load failed. One asked for last that has not started cannot be it: an older one failed, and the step on its way stays a step.
    func moveFails() { if runs { moveEnds() } }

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
    /// `leaves`: called before anything is removed, and not for a move that is refused here (#3689).
    /// False: it must not be asked for. Its address or its form can carry the login to a product the person did not choose, so the login goes too.
    ///
    /// `isThere`: WebKit's own address is `url` already, as for a redirect. Anything else is a move of the page's own, also while another one is on
    /// its way, and so is each POST: its body can ask for another product than that redirect does.
    ///
    /// `isAllowed`: #3704, the person let agents use the page on screen.
    ///
    /// `byOpener`: #3694, the page that opened this window moves it. So does one of a window without a page: that counts as from the opener's.
    @discardableResult func goes(from page: URL?, to url: URL?, inHistory: Bool, isPost: Bool = false, isThere: Bool = false,
                                  byOpener: Bool = false, isAllowed: Bool = false, leaves: () -> Void = {}) -> Bool {
        let page = byOpener ? openersPage : page ?? openersPage
        let follows = !isPost && (trail == url || isThere && runs), isFirst = trail == nil
        if isAside, !follows { return false }   // before anything here changes: it is that of the typed load
        let from = inHistory || !follows ? page : trail ?? page
        // #3702: something was asked for, and its start was not told. This can be its redirect or a move of the page, so both may ask.
        let askers = follows || runs || isFirst ? [from] : [from, trail]
        if !follows {
            startsOver(from: page, byOpener: byOpener)
            typingEnds()
            // A step goes to a page that was there before.
            if !inHistory, !isAllowed, isHeld(page), WebSite.of(page).map(isBegun) == false { through = through ?? [] }
            runs = false
        }
        trail = url
        guard let url, let host = WebAgentHosts.host(of: url) else {
            leaves()
            visit?.goesOn(to: nil, inHistory: inHistory)
            return true
        }
        let site = WebSite.of(host), kind = WebAgentHosts.kind(of: url)
        // #3694: in a window any site but the opener's begins a visit, listed or not. Asked at each begin: after a way back the next address meets the
        // opener's marks again.
        if let home, visit == nil {
            if let others = opener?.shownVisit {
                visit = Visit(of: others, from: home, on: page)
            } else if site != home {
                visit = Visit(from: home, to: nil, isUsed: hasSignedIn, on: page)
            } else {
                leaves()
                leads(to: site, isSignIn: kind == .signIn)
                return true
            }
        }
        if visit == nil { leads(to: site, isSignIn: kind == .signIn) }
        // #3704: out to where a blind sign-in began, unless its page was there since.
        let isOut = kind != .signIn && visit.map { $0.blind != nil && [$0.home, home].contains(site) && !$0.outs.contains(site) } == true && !isBegun(site)
        var begins = false
        if kind == .signIn, let visit, visit.isToBegin && visit.blind == nil || visit.isLeft(page) {
            visit.startsOver(from: [from, page].compactMap(WebSite.of).first { $0 != site } ?? WebSite.of(page) ?? home, on: page, isToBegin: false)
            beginsAnew(from: [from, page])
            begins = true
        }
        // Before `isMisused`, which removes the login and lets this be asked for.
        if visit?.letsOut(to: url, at: host, or: home) == false {
            if visit?.removals == 0 { drops() }   // #3685: a page can ask without end
            moveEnds()
            return false
        }
        leaves()
        if isOut { through = through ?? [] }
        if visit != nil { leads(to: site, isSignIn: kind == .signIn) }   // the visit is still the one from before
        // #3675: the login goes before this is asked for (`lets`). For another product a visit of its own begins.
        if !begins, let visit, visit.isUsed, visit.isMisused(by: url, from: askers) {
            ends()
            removesOpeners()
            if kind == .signIn {
                if visit.third != nil { beginsAnew(from: [from, page]) }
                self.visit = visit.blind != nil && !visit.isForeign(host, from: askers) ? visit.goesOnBlind(to: site, at: host, on: page)
                    : Visit(from: visit.third ?? visit.home, to: site, isUsed: true, on: page, first: visit.first)   // or the service's own pages would be an end
            } else if let home, site != home {
                self.visit = Visit(from: home, to: nil, isUsed: true, on: page)   // #3694: in a window what this page leaves goes too
            }
        }
        visit?.seen.insert(site)
        // After the question above: this step can be to one of the ways out. Before its site is one of the visit's.
        if inHistory, !isStepping { visit?.steps(to: host, isSignIn: kind == .signIn) } else { visit?.goesOn(to: host, inHistory: inHistory) }
        if inHistory { isStepping = true }
        guard kind == .signIn else {
            guard let visit else { return true }
            if !visit.sites.contains(site), site != home { visit.isOut = true }
            if isFirst { visit.hops = WebAgentHosts.kind(of: page) == .signIn ? [] : nil }
            if kind == .never { visit.hops = nil } else { visit.hops?.insert(site) }
            return true
        }
        let isCopied = visit?.isCopied == true
        defer {
            visit?.hops = []
            visit?.asks(url, at: host)
            // #3694: a window that opens later, or this one after a way back, must know where somebody can have signed in.
            for others in [opener?.visit, opener?.aside].compactMap(\.self) {
                others.asks(url, at: host)
                if site != others.home { others.sites.insert(site) }
            }
        }
        if let visit {
            if !begins { visit.marks(host, from: askers) }
            if site != visit.home, site != home { visit.sites.insert(site) }
        } else if site == agents {
            visit = Visit(from: nil, to: site, isUsed: hasSignedIn, on: page)
        } else if let home = WebSite.of(from), home != site {
            visit = Visit(from: home, to: site, isUsed: hasSignedIn, on: page)
            beginsAnew(from: [from, page])
            begins = true
        }
        // What could not be removed there is a login from before.
        // #3694: what a window took from its opener begins there too.
        if begins || isCopied, unclean.contains(site), WebAgentHosts.product(of: url) == nil { visit?.blind = host }
        return true
    }

    /// Answers the guard's question about a page: after a clearing that runs, and once the cookies are noted. `refused`: see `admits`.
    func lets(_ url: URL? = nil, refused: @escaping @MainActor () -> Void = {}, _ answer: @escaping @MainActor () -> Void) {
        let asks = WebAgentHosts.asks(url)
        guard clearing != nil || visit != nil && visit?.noted == nil || asks.map(isOther) == true || isBarred(url) else {
            if let asks { remembers(asks.host, asks.client) }
            return answer()
        }
        Task {
            while let clearing { await clearing.value }
            if let store, let visit, visit.noted == nil {
                let noted = await notes(store)
                if visit.noted == nil { visit.noted = noted }
            }
            if isBarred(url) { return refused() }
            if let asks, await !admits(asks) { refused() } else { answer() }
        }
    }

    /// Something is removed before this page is asked for.
    func holds(_ url: URL) -> Bool { clearing != nil || WebAgentHosts.asks(url).map(isOther) == true || isBarred(url) }

    /// #3675: a login that could not be removed would let an agent into another product, whose own pages are for agents.
    func isBarred(_ url: URL?) -> Bool { isUnclean(url) && url.flatMap(WebAgentHosts.product(of:)) != nil }

    /// On a third site's page too: a company's own asks for the password there.
    func personUses() { if shownVisit?.third != nil { personSignsIn() } }

    func personSignsIn() {
        hasSignedIn = true
        visit?.isUsed = true
        aside?.isUsed = true
    }

    /// A page is on screen. `isEarly`: that of an older move, while a load of the app has not started.
    func comes(_ url: URL?, isEarly: Bool = false) {
        defer { if !isEarly { settles(at: url) } }
        // #3704: the visit that was set aside is given up. The old page can have got a login after the removal, and none comes for that.
        if !isEarly, let aside { shared.standing.formUnion(aside.sites) }
        if !isEarly {
            // Not with the page of an older move, which can still come while the step is on its way.
            if let trail, WebAgentHosts.host(of: trail) == url.flatMap(WebAgentHosts.host(of:)) { isStepping = false }
            (trail, runs, agents, aside) = (nil, false, nil, nil)
            visit?.hasPage = true
        }
        // An agent opened the sign-in page: the person signed in to that site itself, and the agent goes on there.
        if let visit, visit.home == nil, WebAgentHosts.kind(of: url) != .signIn, let site = WebSite.of(url) { return ends(at: site) }
        if WebSite.of(url) != nil { visit?.third = nil }
        guard let visit, let site = WebSite.of(url), !visit.sites.contains(site) else { return }
        // #3694: in a window only the opener's site is the end. What led to signing in is a way out, and what it left goes with the window.
        if site == home ?? visit.home { return ends(at: site) }
        visit.third = site   // #3675: `ends` there only with an agent's next act, or a move that could use the login
        visit.shown.insert(site)
        visit.outs.insert(site)
        visit.hops = nil
    }

    /// The next page could come with the login of the visit, and for a product nobody knows.
    var isBlind: Bool { shownVisit?.blind != nil }

    /// From the address field: they want to be there. Only the field calls this, so no page and no agent is taken for the person. While the visit is
    /// blind they get there too, without the login: also without one that came while an older removal ran.
    func personOpens(_ url: URL?) {
        byHand = url
        typed = nil   // of an open that ended before its load began
        if isBlind {
            if isAside { moveEnds() }
            typed = url
            return drops()
        }
        if let site = WebSite.of(url), let old = visit, old.sites.contains(site) {
            if old.isUsed { shared.standing.formUnion(old.sites) }   // #3705
            visit = nil
        }
    }

    /// The visit is over. Its first site stays, and `site`, where the person is now: their login may be there. Without one that is the third site on
    /// screen. Where the sign-in led here by itself, so do the sites it only went through: the product's own, which noted the login there.
    /// `after`: not before that (#3261).
    /// #3694: in a window only the opener's site stays, and all it asked for goes.
    func ends(at site: String? = nil, after: (@MainActor () async -> Void)? = nil) {
        guard let visit else { return }
        self.visit = nil
        removes(visit, at: site, after: after)
    }

    private func removes(_ visit: Visit, at site: String? = nil, after: (@MainActor () async -> Void)? = nil) {
        guard visit.isUsed, let noted = visit.noted, store != nil else { return }   // without the view its store is gone, and all in it
        let hops = site == nil ? [] : (visit.hops ?? []).subtracting(visit.sites).subtracting(visit.shown).filter { !WebLeftovers.isOfFamily($0) }
        let site = site ?? visit.third
        let keeping = home.map { Set([$0]) } ?? Set([visit.home, site].compactMap(\.self)).union(hops)
        shared.standing.formUnion(keeping)   // #3705: a product can be a sign-in site too
        runs { [self] in
            await after?()
            guard let store else { return }
            let sites = home == nil ? visit.sites : visit.seen
            var left = await clears(store, noted, keeping, sites)
            if !left.isEmpty { left = await clears(store, noted, keeping, sites) }
            unclean.formUnion(left)
        }
    }

    /// #3694: after a stop or a misuse in a window. The login can be older than the window, and the window's note leaves that: so what the opener's
    /// visit noted goes too. That visit itself goes on with its marks, or the next login at its page would be of none.
    private func removesOpeners() {
        if let opener, let others = opener.shownVisit { opener.removes(others) }
    }

    /// Removes as `ends`, and the services it spares forget the person too. #3685: the visit goes on as it was, so what was refused is refused again,
    /// and a login that comes after this is still of a visit.
    private func drops() {
        guard let visit else { return }
        let hosts = visit.hosts.filter { WebLeftovers.spared.contains(WebSite.of($0)) }
        visit.removals += 1
        removes(visit)
        removesOpeners()
        for host in hosts.sorted() {
            remembers(host, nil)
            runs { [self] in
                if let store, await !forgets(store, host) { unclean.insert(WebSite.of(host)) }
            }
        }
        runs { visit.removals -= 1 }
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

    // MARK: where a sign-in led (#3704, #3705)

    /// Not for agents until the person allows its host. The site, as another host of it can have the same cookies.
    func isHeld(_ url: URL?) -> Bool { WebSite.of(url).map(shared.held.contains) == true }

    private func isBegun(_ site: String) -> Bool { began.contains(site) || pressed == site }

    /// The person pressed, typed or pasted on the page of `here`.
    func personActs(on here: [URL]) {
        let signIns = here.filter { WebAgentHosts.kind(of: $0) == .signIn }
        if shownVisit == nil { shared.standing.formUnion(signIns.compactMap(WebSite.of)) }
        if signIns.isEmpty, let site = here.first.flatMap(WebSite.of) { pressed = site }
    }

    func agentActs() { (began, pressed, service) = ([], nil, nil) }

    /// The typed address did not come, so nobody began there.
    private func typingEnds() {
        if isTyping { (began, service, isTyping) = ([], nil, false) }
    }

    /// A visit begins: of where the person began, what led to it stays.
    private func beginsAnew(from pages: [URL?]) {
        began = began.union([pressed].compactMap(\.self)).intersection(pages.compactMap(WebSite.of))
    }

    /// `site` is asked for now, with what the block has of the person. From here on it is held, whatever becomes of its page.
    private func leads(to site: String, isSignIn: Bool) {
        if isSignIn {
            if shared.standing.contains(site) { through = (through ?? []).union([site]) }
            return
        }
        guard let through, !through.contains(site), !isBegun(site), visit != nil || service.map(through.contains) != true else { return }
        shared.held.insert(site)
    }

    /// A page is there, and no older one.
    private func settles(at url: URL?) {
        isTyping = false
        guard let site = WebSite.of(url), WebAgentHosts.kind(of: url) != .signIn else { return }
        through = nil
        if service != site { service = nil }
        if pressed != site { pressed = nil }
        if visit == nil { began.formIntersection([site]) }
    }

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
        if blocks.block(id)?.visits?.clearing != nil { throw Self.clears }
    }

    /// #3675: right before an agent presses, types or chooses on a third site's page: the login of the visit goes first. Reading leaves it, or an
    /// agent that looks again and again would break the sign-in. What was asked before the wait is asked anew.
    func clearsFirst(_ page: WebPage) async throws {
        guard let block = blocks.block(page.owner.id), let visits = block.visits, visits.isOutside || visits.clearing != nil else { return }
        let documents = page.input.documents
        if visits.isOutside {
            if block.view.isLoading { block.stop() }   // its answer could bring the login again
            visits.ends()
        }
        await visits.clearing?.value
        try check(page)
        guard page.input.documents == documents else { throw ControlError.gone("another page came, so nothing was sent") }
        try checkFree(page)
        try checkActs(page)
    }
}
