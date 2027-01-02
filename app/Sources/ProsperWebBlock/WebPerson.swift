import AppKit
import ProsperBlockCore
import ProsperEngineKernel
import WebKit

/// #2836: what the person typed into the address field. Pure. It only puts a scheme before a host name; whether the address
/// opens is WebAddress' word, asked here and again by the open.
package enum WebTyped: Equatable, Sendable {
    case address(String)
    /// A few words for the person.
    case refused(String)

    package init(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { self = .refused("type an address"); return }
        guard text.utf8.count <= WebBlockCommands.urlLimit else { self = .refused("the address is longer than 2 KB"); return }
        guard !text.contains(where: \.isWhitespace) else { self = .refused("this is not an address, and there is no web search"); return }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            self = Self.checked(text)
            return
        }
        let start = text.prefix { !"/?#".contains($0) }
        if start.contains("@") { self = .refused("an address with a user name or password is not opened"); return }
        let host: Substring, rest: Substring
        if start.hasPrefix("["), let end = start.firstIndex(of: "]") {
            (host, rest) = (start[...end], start[start.index(after: end)...])
        } else {
            host = start.prefix { $0 != ":" }
            rest = start.dropFirst(host.count)
        }
        // What follows the first colon is a port, or the text before it was a scheme.
        guard rest.isEmpty || rest.hasPrefix(":") && rest.count > 1 && rest.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) else {
            self = .refused("only http and https addresses open here")
            return
        }
        if ["localhost", "127.0.0.1", "[::1]"].contains(host.lowercased()) {
            self = Self.checked("http://" + text)
        } else if host.contains(".") || host.hasPrefix("[") {
            self = Self.checked("https://" + text)
        } else {
            self = .refused("type a whole address, such as example.com or localhost:3000")
        }
    }

    private static func checked(_ text: String) -> WebTyped {
        let url = URL(string: text)
        if case .refused(let reason) = WebAddress(url) { return .refused(reason) }
        return .address(url?.absoluteString ?? text)
    }
}

/// #3516: a page as a device of the person may open it. Both addresses can hold a secret: for that device only, in no log and in no answer
/// to an agent.
package struct WebDevicePage: Equatable, Sendable {
    /// The page on screen: every check is of this one.
    package let url: URL
    /// What opens it again on the device.
    package let address: String
    /// A sign-in runs in it that has not landed.
    package let isSignIn: Bool

    package init(url: URL, address: String, isSignIn: Bool = false) { (self.url, self.address, self.isSignIn) = (url, address, isSignIn) }
}

/// #2836: how something the person asked for ended.
public enum WebPersonAnswer: Equatable, Sendable {
    /// The page of this block is there; when the address was a file (#3665), the one from before, and `notice` says so.
    case loaded(String)
    /// The page of this block did not load and it has none now; its tab stays, and `reload` asks for the address again.
    case failed(String, reason: String)
    /// Nothing changed, for a reason in a few words.
    case refused(String)
    /// The host had no place for a new block (WebPlacement); nothing was opened.
    case notShown(reason: String)
    /// Nothing to tell: the page goes on by itself, or was closed or stopped, or something newer took its place.
    case over
}

/// #2836: what the person can do on a block now.
public struct WebMoves: Equatable, Sendable {
    public let canGoBack: Bool, canGoForward: Bool
    /// Also from the open until there is a view.
    public let isLoading: Bool
    /// #2858: the last step back or forward was not made, because it would have sent a form again. Until the next load.
    public var wouldResend = false
}

/// #2836: a block the person opened is, until it is shared, not there for an agent.
public enum WebSharing: Equatable, Sendable {
    /// An agent opened it; it cannot be taken back.
    case agents
    case shared, unshared
}

/// #2878: what the person has selected on a page.
public enum WebSelectionAnswer: Equatable, Sendable {
    case picked(WebPick)
    case none
    /// It is in a password or another field that is never read out.
    case secret
    /// In a few words for the person.
    case failed(String)
}

/// #2883: what lies at a point of a page, for the outline. Every rectangle is of the page's view, and can be larger than it.
public enum WebPointAnswer: Equatable, Sendable {
    /// `label` is short, cleaned and written by the page.
    case element(CGRect, role: String, label: String)
    /// A frame of another site, an object or an embed.
    case otherSite(CGRect)
    /// A frame that is turned or mirrored.
    case turned(CGRect)
    case none
    /// In a few words for the person.
    case failed(String)
}

/// #2881: where a key takes the person on a page. The parts are those `point` gives, in the order they are read: controls, links,
/// headings, named images, and blocks with a text of their own. Nothing in a control or a link is one. A part that cannot be scrolled
/// into view is passed over: a link far left of the page, one in a menu that is slid out. Text that is `inert`, that takes no mouse
/// (`pointer-events: none`) or that lies under something else is a part, though pointing there gives another: it can be read.
public enum WebStep: String, Sendable {
    case next, previous
    /// The block around that has another rectangle, as far as the page's body.
    case out
    /// #2891: the present part as it is now: nothing scrolls and nobody goes anywhere. `none`: there is none, or it is gone.
    case here
}

/// #2883: how a pick ended.
public enum WebPickAnswer: Equatable, Sendable {
    /// Its text is empty for a password or another field that is never read out.
    case picked(WebPick)
    /// Not read, and nothing was picked: see WebPointAnswer.
    case otherSite, turned, none
    /// In a few words for the person.
    case failed(String)
}

/// #2836: the person's own way to blocks. All of it is for the host's window only: no command leads here.
///
/// The person's moves go through what an agent's web.open does: WebAddress, the rule list, the proxy and the guard, which
/// WebKit asks for back, forward and reload too. A command that runs on the page meanwhile ends as after the person's own
/// click there. A strict that waits for the next open counts for `go` and for a `reload` that has to open the page again;
/// back, forward and the plain reload stay in the view, whose strict never changes.
extension WebBlockCommands {
    /// Opens what the person typed in a new block beside `session`, which no agent sees until `setShared`. When no place is
    /// free, a block of an ended session gives its own, as for an agent. `strict` nil: as the session's new blocks are, see `setStrict`.
    public func openForPerson(beside session: String, address: String, strict: Bool? = nil) async -> WebPersonAnswer {
        let url: String
        switch WebTyped(address) {
        case .refused(let why): return .refused(why)
        case .address(let a): url = a
        }
        let (owner, no) = seatForPerson(beside: session)
        guard let owner else { return no }
        return await load(url, in: owner, strict: strict ?? strictSessions.contains(session))
    }

    /// Places the new block. Apart from the load, or an open that runs would keep the host alive.
    private func seatForPerson(beside session: String) -> (WebOwner?, WebPersonAnswer) {
        guard let host else { return (nil, .refused("the app shows no web pages now")) }
        guard host.isLive(session: session) else { return (nil, .refused("the session does not run any more")) }
        var leaving: WebOwner?
        if isFull {
            leaving = firstOfEnded()
            if leaving == nil { return (nil, .refused(Self.noPlace)) }
        }
        let owner = WebOwner(id: freshID(), session: session, isPersons: true)
        if case .notShown(let reason) = host.place(owner.id, beside: session) { return (nil, .notShown(reason: reason)) }
        if let leaving { end(leaving.id) }
        seat(owner)
        return (owner, .over)
    }

    /// On: from now on an ordinary block of its session. Off: what an agent runs on it stops, then it is not there for an agent
    /// again, and no ref or pick from before is good any more. Only for a block the person opened.
    public func setShared(_ on: Bool, for id: String) {
        guard let owner = owners[id], owner.isPersons, owner.isShared != on else { return }
        let run = owner.running
        if !on {
            owner.runs.cancel()
            owner.endsSharing()
            pictures.drop(id)
            blocks.blocks[id]?.found.drops()   // #3622
            windowsUnshared(id)   // #3691
        }
        owner.isShared = on
        owner.console.sharingChanged(to: on)
        blocks.blocks[id]?.window?.console()?.turns()   // #3691
        if !on, run?.isOpen == true { blocks.stop(id) }
    }

    /// nil: no such block.
    public func sharing(of id: String) -> WebSharing? {
        owners[id].map { $0.isPersons ? ($0.isShared ? .shared : .unshared) : .agents }
    }

    /// #2796: the host may close block `id` to save memory: an agent opened it, it has a page, nothing runs on it, and the person
    /// never took it: they may have signed in there. A press that became a selection counts as taken here.
    public func isSpare(_ id: String) -> Bool {
        guard let owner = owners[id], !owner.isPersons, owner.taking.count == 0, owner.running == nil, owner.moving == nil, !signIns.holds(id), window(of: id) == nil else { return false }
        return blocks.state(of: id)?.isCrashed == false
    }

    /// #2796: the person's press on a page the host closed to save memory: block `id` of `session` is there again, as an agent's
    /// and signed out. `session` need not run. `strict` as it was; the session's own choice since then counts too.
    public func openAgain(_ id: String, beside session: String, address: String, strict: Bool) async -> WebPersonAnswer {
        guard host != nil, owners[id] == nil else { return .over }
        if isFull {
            guard let leaving = firstOfEnded() else { return .refused(Self.noPlace) }
            end(leaving.id)
        }
        let owner = WebOwner(id: id, session: session)
        seat(owner)
        return await load(address, in: owner, strict: strict || strictSessions.contains(session))
    }

    private static let noPlace = "\(most) web pages are open, the most at once: close one first"

    /// #2878: what the person has selected in block `id`, frozen. For the person alone until `offer`. It neither waits for a
    /// command that runs on the page nor ends it.
    public func selection(of id: String) async -> WebSelectionAnswer {
        switch await asked(id, { await $0.selection() }) {
        case .success(.none): return .none
        case .success(.secret): return .secret
        case .success(.text(let text, let isCut, let link, let address, let title, let number)):
            let pick = WebPick(kind: .selection, block: id, address: address, title: title, text: text, isCut: isCut, link: link, number: number)
            return pick.text.isEmpty ? .none : .picked(pick)
        case .failure(let no): return .failed(no.words)
        }
    }

    /// #2883: what a pick at `point` of the page's view would take; nothing is stored. Answers within a second.
    public func point(at point: CGPoint, of id: String) async -> WebPointAnswer {
        Self.seen(await asked(id) { await $0.point(point) })
    }

    /// #2881: goes from the present part of the page to the next, the previous or the one around, scrolls it into view and answers
    /// as `point` of it; that one is the present part from then on. It begins after (before, around) the part at `point` when
    /// one is given and lies on a part, else at the present part while any of it is in view, else at the first (last) part in
    /// view (`out` nowhere). `none`: no start, or nothing that can be shown is left that way; the present part and the scroll stay.
    /// Another page has no present part. `failed` also when
    /// the way to the next part is longer than the reader looks. Answers within a second, and after a second without an answer the page is not moved any more.
    public func step(_ step: WebStep, from point: CGPoint? = nil, of id: String) async -> WebPointAnswer {
        Self.seen(await asked(id) { await $0.step(step, from: point) })
    }

    private static func seen(_ answer: Result<WebSpot, NoAnswer>) -> WebPointAnswer {
        switch answer {
        case .success(.element(let rect, let role, let label, _)): return .element(rect, role: role, label: OutsideText.shown(label, max: 100))
        case .success(.otherSite(let rect)): return .otherSite(rect)
        case .success(.turned(let rect)): return .turned(rect)
        case .success(.none): return .none
        case .failure(let no): return .failed(no.words)
        }
    }

    /// #2883: takes the element at `point` of the page's view, frozen. For the person alone until `offer`, as a selection.
    public func pick(at point: CGPoint, of id: String) async -> WebPickAnswer {
        Self.taken(await asked(id) { await $0.pick(point) }, of: id)
    }

    /// #2881: takes the present part of `step`, as `pick` takes the one at a point, also when something lies over it. `none`: there
    /// is none, or it is gone from the page.
    public func pickPresent(of id: String) async -> WebPickAnswer {
        Self.taken(await asked(id) { await $0.pickPresent() }, of: id)
    }

    private static func taken(_ answer: Result<WebSpot, NoAnswer>, of id: String) -> WebPickAnswer {
        switch answer {
        case .success(.element(_, let role, let label, let taken)):
            guard let taken else { return .failed("the page could not be read") }
            return .picked(WebPick(kind: .element, block: id, address: taken.address, title: taken.title, role: role, label: label, text: taken.text,
                                   isLeftOut: taken.isLeftOut, isCut: taken.isCut, link: taken.link, number: taken.number))
        case .success(.otherSite): return .otherSite
        case .success(.turned): return .turned
        case .success(.none): return .none
        case .failure(let no): return .failed(no.words)
        }
    }

    private struct NoAnswer: Error { let words: String }

    /// One question of the person to the page of block `id`, or why there is no answer.
    private func asked<T: Sendable>(_ id: String, _ question: @MainActor (WebReader) async -> Result<T, WebReadFailure>) async -> Result<T, NoAnswer> {
        guard let owner = owners[id] else { return .failure(NoAnswer(words: "the page is closed")) }
        guard let block = blocks.blocks[id] else { return .failure(NoAnswer(words: "there is no page here")) }
        guard !block.crashed else { return .failure(NoAnswer(words: "the page crashed")) }
        let answer = await question(owner.reader(of: block.view))
        guard owners[id] === owner else { return .failure(NoAnswer(words: "the page is closed")) }
        return answer.mapError {
            switch $0 {
            case .unresponsive: NoAnswer(words: "the page does not answer")
            case .stale: NoAnswer(words: blocks.blocks[id]?.crashed == true ? "the page crashed" : "another page came")
            case .failed: NoAnswer(words: "the page could not be read")
            }
        }
    }

    /// #2878: from now on the agents of the block's session can read `pick` with web.picked, while the block is shared; so offer
    /// first, then share. The last 8 of a block are kept, until sharing stops or the block closes; another page or a crash ends
    /// none. False: the block is closed.
    @discardableResult public func offer(_ pick: WebPick) -> Bool {
        guard let owner = owners[pick.block] else { return false }
        owner.offers(pick)
        return true
    }

    /// The person typed another address into the field of block `id`. The page keeps its history and sign-ins unless the address
    /// is of the other kind (this Mac or the internet) or the block's strict changed.
    public func go(_ id: String, to address: String) async -> WebPersonAnswer {
        switch WebTyped(address) {
        case .refused(let why): return .refused(why)
        case .address(let url):
            guard let owner = owners[id] else { return .refused("the page is closed") }
            blocks.blocks[id]?.found.goesOn()   // #3622
            if let block = blocks.blocks[id], block.visits?.isBlind == true { block.stop(followed: true) }   // #3675: its answer could bring the login again
            blocks.blocks[id]?.visits?.personOpens(URL(string: url))   // #3267
            return await open(url, in: owner)
        }
    }

    /// False: there is no page to go back to. A step onto the answer of a form that WebKit does not have any more is not made:
    /// `WebMoves.wouldResend` says so a moment later. On a page that hangs a step waits for the page; `reload` and `go` do not.
    @discardableResult public func back(_ id: String) -> Bool { step(id, \.canGoBack) { $0.goBack() } }
    @discardableResult public func forward(_ id: String) -> Bool { step(id, \.canGoForward) { $0.goForward() } }

    /// Loads the page on screen again and answers `over` once that starts, or `refused` when it would send a form again (#2858). `failed` when it
    /// never starts (#3371).
    /// Without a page, after a crash or a failed load, or when it hangs, it opens the address again and answers as `go`.
    public func reload(_ id: String) async -> WebPersonAnswer {
        guard let owner = owners[id] else { return .refused("the page is closed") }
        let (url, isShown) = reloads(owner)
        guard isShown else { return await open(url, in: owner) }
        takeOver(owner)
        return await load(url, in: owner, strict: owner.strict, again: true)
    }

    /// The whole address a reload loads. `isShown`: it is that of the page on screen; else there is none, and it is opened again.
    func reloads(_ owner: WebOwner) -> (url: String, isShown: Bool) {
        let block = blocks.blocks[owner.id]
        if let block, !block.crashed, let url = block.shown { return (url.absoluteString, true) }
        return (block?.last?.absoluteString ?? owner.asked, false)
    }

    /// Ends the load that runs. A page that was there stays; without one the block has none, as after a failed load.
    public func stop(_ id: String) {
        guard let owner = owners[id], moves(of: id)?.isLoading == true else { return }
        personActs(on: owner)
        blocks.stop(id)
    }

    /// For the buttons; the engine tells of no change. nil: no such block.
    public func moves(of id: String) -> WebMoves? {
        guard let owner = owners[id] else { return nil }
        let block = blocks.blocks[id], view = block?.crashed == true ? nil : block?.view
        return WebMoves(canGoBack: view?.canGoBack == true, canGoForward: view?.canGoForward == true,
                        isLoading: owner.moving != nil || owner.running?.isOpen == true || view?.isLoading == true,
                        wouldResend: block?.stepWouldResend == true)
    }

    /// The whole address of the page on screen, with path and query, for the person's address field only: they can hold a
    /// secret, so no answer to an agent and no log may have it (WebBlockState.address). Without a page the one that was asked
    /// for. nil: no such block.
    public func fullAddress(of id: String) -> String? {
        guard let owner = owners[id] else { return nil }
        let block = blocks.blocks[id]
        guard let url = block?.shown ?? block?.last ?? URL(string: owner.asked) else { return "" }
        return Self.forField(url)
    }

    /// #3516: the page on screen of block `id`, for a device of the person; nil: there is none, or it crashed.
    package func devicePage(of id: String) -> WebDevicePage? {
        guard let owner = owners[id], let block = blocks.blocks[id], !block.crashed, let shown = block.shown else { return nil }
        return WebDevicePage(url: shown, address: Self.toOpenAgain(asked: owner.asked, shown: shown), isSignIn: signIns.holds(id))
    }

    /// The address that opens the page on screen once more. A page can take its key out of the fragment as soon as it has read it, so the
    /// address it was opened with is given when that is the same page and the one on screen has no fragment. A page that moved on: where it is.
    static func toOpenAgain(asked: String, shown: URL) -> String {
        func place(_ url: URL) -> [String] {
            let scheme = url.scheme?.lowercased() ?? "", path = url.path(percentEncoded: true)
            return [scheme, WebAddress.host(of: url) ?? "", String(url.port ?? (scheme == "https" ? 443 : 80)),
                    path.isEmpty ? "/" : path, url.query(percentEncoded: true).map { "?" + $0 } ?? ""]
        }
        guard shown.fragment == nil, let first = URL(string: asked), place(first) == place(shown) else { return shown.absoluteString }
        return asked
    }

    static func forField(_ url: URL) -> String {
        var text = url.absoluteString
        if url.user(percentEncoded: true) != nil || url.password(percentEncoded: true) != nil {
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
            parts?.user = nil
            parts?.password = nil
            text = parts?.string ?? WebAddress.origin(url)
        }
        return OutsideText.shown(text, max: 16 * 1024)
    }

    /// #2950: the person took the page of block `id` over by a press, a key, a paste or a drop on it: until `giveBack` every command
    /// of an agent on the block answers `busy`, and nothing else ends that but the end of the block or of its sharing. The number
    /// goes up with each of these. nil: nobody took it, there is no such block or no agent may use it, or the press that took it is
    /// still held and may become a selection, which takes nothing over.
    public func taking(of id: String) -> Int? {
        guard let taking = owners[id]?.taking, taking.isOn, !inputs(of: id).contains(where: \.mayStillSelect) else { return nil }
        return taking.count
    }

    /// The person gives the page back; the agent's refs from before are no good any more. `number`: only when they did nothing on
    /// it since `taking` gave that number. False: nothing changed.
    @discardableResult public func giveBack(_ id: String, as number: Int? = nil) -> Bool {
        guard let owner = owners[id], owner.taking.giveBack(as: number) else { return false }
        owner.forgetsRefs()
        windowsGivenBack(id)   // #3691
        inputs(of: id).forEach { $0.handedBack() }
        return true
    }

    // MARK: steps

    /// A page the person took over stays: an agent's open that would take it away ends.
    func tookOver(_ owner: WebOwner) {
        pictures.drop(owner.id)
        blocks.blocks[owner.id]?.found.drops()   // #3622
        if owner.running?.isOpen == true, blocks.blocks[owner.id]?.isLeaving == true { blocks.stop(owner.id) }
    }

    /// For a command that runs on the page, and for the seconds after, this is a click of the person. An older move of the person
    /// has nothing more to tell.
    private func personActs(on owner: WebOwner) {
        blocks.input(for: owner.id)?.personDid()
        owner.moving = nil
    }

    /// The load that runs gives way too, and its view stays.
    private func takeOver(_ owner: WebOwner) {
        personActs(on: owner)
        blocks.makeWay(owner.id)
    }

    private func step(_ id: String, _ can: KeyPath<WebMoves, Bool>, _ move: (WebBlockView) -> WKNavigation?) -> Bool {
        guard let owner = owners[id], moves(of: id)?[keyPath: can] == true, let block = blocks.blocks[id] else { return false }
        takeOver(owner)
        block.takes(step: move(block.view))
        return true
    }

    /// #3708: Back in the window of page `id`: as `step`, on the window's own input and block. A page that loads in it gives way to the step. With
    /// nothing to go back to nothing happens, and what loads goes on.
    @discardableResult package func windowBack(_ id: String) -> Bool {
        guard let window = blocks.blocks[id]?.window, !window.crashed, window.view.canGoBack else { return false }
        window.view.input.personDid()
        if window.isStopping { window.stop(followed: true) }   // as `makeWay`; the app opens nothing in a window
        window.takes(step: window.view.goBack())
        return true
    }

    /// In a block that is there. An agent's web.open that runs on it is over, as by a newer web.open.
    private func open(_ url: String, in owner: WebOwner) async -> WebPersonAnswer {
        if owner.running?.isOpen == true { owner.runs.cancel() }
        takeOver(owner)
        return await load(url, in: owner, strict: owner.strict)
    }

    private func load(_ url: String, in owner: WebOwner, strict: Bool, again: Bool = false) async -> WebPersonAnswer {
        (owner.strict, owner.asked, owner.address) = (strict, url, WebAddress.origin(URL(string: url)))
        // Made again by the person: no Undo of an agent's open closes it.
        if !blocks.ids.contains(owner.id) { (owner.life, owner.isUnrecorded) = (owner.life + 1, false) }
        let mine = WebRun()
        owner.moving = mine
        defer { if owner.moving === mine { owner.moving = nil } }
        let state = await blocks.open(owner.id, url, strict: strict, again: again)
        isLost(owner, state)
        guard owner.moving === mine, let state else { return .over }
        switch state {
        case .refused(let reason) where again: return .refused(reason)
        case .loaded: return .loaded(owner.id)
        case .failed where blocks.blocks[owner.id]?.staysOver(state) == true: return .loaded(owner.id)
        case .failed(let reason), .refused(let reason): return .failed(owner.id, reason: WebFailure.forPerson(reason))
        case .unavailable: return .failed(owner.id, reason: "the page's protections could not be built, so nothing was loaded")
        }
    }
}
