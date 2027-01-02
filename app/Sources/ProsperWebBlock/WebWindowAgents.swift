import Foundation
import ProsperControl

/// #3263: what an agent is told of the window of a page, and what it may do while one is open. The window has an id of its own: refs count per
/// page, and a click meant for the page must not press in the window. It has no tab and no place among the blocks: whose it is, who shares it and
/// who has it is what its opener says.
struct WebWindowName {
    let id: String
    /// The address it was opened with; it can be empty. Until its first page is there, its site is what an agent is told.
    let wanted: URL?
}

/// #3708: whether two hosts are of one owner, for presses in a window alone. WebSite takes the customers of one hosting service, and all below an
/// end such as go.jp, as one site: good for what is removed, too much for what may be pressed.
enum WebWindowSite {
    /// Each name below one of these can be another customer's. A short table: one that is missing counts as one owner.
    private static let hosting: Set<String> = Set(WebAgentHosts.signInBelow).union([
        "amazonaws.com", "amazoncognito.com", "appspot.com", "azurestaticapps.net", "azurewebsites.net", "blogspot.com", "cloudfront.net", "firebaseapp.com",
        "fly.dev", "github.io", "gitlab.io", "herokuapp.com", "myshopify.com", "netlify.app", "ngrok.app", "ngrok.io", "ngrok-free.app",
        "onrender.com", "pages.dev", "railway.app", "replit.app", "run.app", "surge.sh", "trycloudflare.com", "vercel.app", "web.app", "windows.net",
        "wordpress.com", "workers.dev",
    ])

    /// The same host always. Another of the same site not below a hosting service, nor below a country's end with a short second label (go.jp), which
    /// can be an end too: so app.ab.de and login.ab.de count as two.
    static func isOne(_ host: String, _ other: String) -> Bool {
        if host == other { return true }
        let site = WebSite.of(host), labels = site.split(separator: ".")
        guard site == WebSite.of(other), !hosting.contains(site) else { return false }
        return !(labels.count == 2 && labels.last?.count == 2 && (labels.first?.count ?? 0) <= 3)
    }
}

extension WebBlock {
    /// Scheme, host and port alone: a path or a query of a sign-in carries codes.
    var windowsSite: String { [address, WebAddress.origin(view.url), WebAddress.origin(name?.wanted)].first { !$0.isEmpty } ?? "" }

    /// #3691: of a window: the page on screen, the one being asked for and the opener's are of one site. In doubt not.
    private var isOnOpenersSite: Bool {
        guard let opener, !crashed, !opener.crashed, let home = opener.shown.flatMap(WebAgentHosts.host(of:)) else { return false }
        let here = [shown, view.url].compactMap(\.self)
        return !here.isEmpty && (here + [opener.view.url].compactMap(\.self)).allSatisfy { WebAgentHosts.host(of: $0).map { WebWindowSite.isOne($0, home) } == true }
    }

    /// #3691, THE ONE rule for presses, texts and choices in a window, asked when a command begins (`checkActs`) and right before each event
    /// (`refusesAgent`): once the person used this window, or signed in anywhere in this block, an agent acts only on the opener's own site. A
    /// page elsewhere could be agreed to in their name.
    var isPersonsWindow: Bool {
        guard let opener else { return false }
        return (view.input.personWasHere || personSignedIn || opener.personSignedIn) && !isOnOpenersSite
    }

    /// #3691: whether the console of a window takes lines: as that of a page (WebOwner.begins). No window is made in the block of a sign-in.
    var isAgentsNow: Bool { taking().map { !$0.isOn } == true && neverHost == nil }
}

extension WebBlockCommands {
    /// The open window of block `id`.
    func window(of id: String) -> (block: WebBlock, id: String)? {
        guard let window = blocks.blocks[id]?.window, let name = window.name else { return nil }
        return (window, name.id)
    }

    /// Every command that names a block comes here first. nil: it goes on, in the block or in the window it names. The window of another session, of
    /// a page that is not shared and of one that is closed is none of the caller's, and `own` says so: nobody learns of these.
    func onWindow(_ command: String, _ gate: WebGate, _ registry: ControlRegistry, _ args: [String: ControlJSON]) throws -> ControlJSON? {
        guard let id = args.string("block"), command != "web.picked", let window = try windowOwner(id, for: try? session(registry)), let owner = window.opener else { return nil }
        if command == "web.close" {
            if owner.taking.isOn { throw Self.personHas }
            if let run = window.running, !run.isWait { throw ControlError.busy("another command runs on this block") }
            blocks.blocks[owner.id]?.closesWindow()
            return .object(["closed": .bool(true)])
        }
        if gate == .opens || command == "web.reload" {
            throw ControlError("a window goes where its page takes it: use the block that opened it", code: "invalid")
        }
        return nil
    }

    /// #3691: the window `id` as `session` may use it; nil: it has none of that id.
    func windowOwner(_ id: String, for session: String?) throws -> WebOwner? {
        guard let opener = windows[id], let owner = owners[opener], !owner.isHidden, owner.session == session else { return nil }
        guard window(of: opener)?.id == id, let window = windowOwners[id] else { throw Self.windowClosed(opener) }
        return window
    }

    /// A sign-in that is done looks like this.
    static func windowClosed(_ opener: String) -> ControlError { ControlError.gone("the window closed; go on with block \(opener)") }

    /// What a command says whose block went away under it.
    static func closed(_ owner: WebOwner) -> ControlError { owner.opener.map { windowClosed($0.id) } ?? ControlError.gone("the block was closed") }

    /// #3691: it may still be read.
    static func personPresses(_ site: String) -> ControlError {
        ControlError("the person presses in this window while it is on \(site.isEmpty ? "no site of its own" : site), which is not the site of its page; you can read it: say what to press and they do it", code: "invalid")
    }

    /// Before an agent presses, types or chooses in a page: not while its window lies over it. What reads the page goes on.
    func checkNoWindow(_ page: WebPage) throws {
        guard let window = window(of: page.owner.id) else { return }
        let how = window.block.refusesAgent ? "web.close it, or wait until the person is done in it" : "use it or web.close it"
        throw ControlError("a window of this page is open, block \(window.id): \(how)", code: "conflict")
    }

    /// A window the agent has not heard of yet: of its click, or of one that the page opened a little later.
    func opened(_ owner: WebOwner) -> ControlJSON? {
        guard let window = window(of: owner.id), window.id != owner.toldWindow else { return nil }
        owner.toldWindow = window.id
        return .object(["block": .string(window.id), "address": .string(window.block.windowsSite)])
    }

    /// Its row in web.list: its site, and nothing that its page wrote.
    func row(ofWindow window: (block: WebBlock, id: String), of owner: WebOwner) -> ControlJSON {
        var row: [String: ControlJSON] = ["block": .string(window.id), "window_of": .string(owner.id), "address": .string(window.block.windowsSite), "state": .string("open")]
        if owner.taking.isOn { row["taken"] = .bool(true) }
        if owner.isShut() { row["address"] = .string("") }   // as its opener's (#3355)
        return .object(row)
    }

    /// The page and its window: the person has both or none.
    func inputs(of id: String) -> [WebInput] { [blocks.input(for: id), blocks.blocks[id]?.window?.view.input].compactMap(\.self) }

    // MARK: what goes with the opener's (#3691)

    /// Those of block `id`, the closed ones too: a command can still run in one.
    func windowOwners(of id: String) -> [WebOwner] { windowOwners.values.filter { $0.opener?.id == id } }

    /// The person gave both back. Of the window an agent gets only the lines that come from now on.
    func windowsGivenBack(_ id: String) {
        windowOwners(of: id).forEach { $0.forgetsRefs() }
        blocks.blocks[id]?.window?.console()?.drops()
    }

    func windowsUnshared(_ id: String) {
        for window in windowOwners(of: id) {
            window.runs.cancel()
            window.endsSharing()
        }
        blocks.blocks[id]?.window?.console()?.drops()
    }
}
