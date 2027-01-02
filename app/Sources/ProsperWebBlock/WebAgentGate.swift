import Foundation
import ProsperControl
import WebKit

/// #3621: what a web command does with pages. A command that is not in `WebBlockCommands.gates` is refused.
enum WebGate: Sendable {
    /// It loads an address, whatever page is there now.
    case opens
    /// It reads the page, waits for it or shows something on it.
    case reads
    /// It presses, types or chooses. An answer with `done` tells of what was sent and nothing of the page that came after it (`told`).
    case acts
    /// Nothing of the page: it closes the block, lists the blocks, or gives what the person handed over.
    case free

    var needsPage: Bool { self == .reads || self == .acts }
}

extension WebBlockCommands {
    nonisolated static let gates: [String: WebGate] = [
        "web.open": .opens, "web.reload": .reads, "web.snapshot": .reads, "web.screenshot": .reads, "web.wait": .reads, "web.console": .reads,
        "web.point": .reads, "web.click": .acts, "web.type": .acts, "web.choose": .acts, "web.steps": .acts,
        "web.close": .free, "web.list": .free, "web.picked": .free, "web.sign_in": .free,
    ]

    static func never(_ host: String) -> ControlError { ControlError("\(host) is never for agents: ask the person to do it", code: "invalid") }
    static var personSigns: ControlError { ControlError("the person signs in here: say what to press and they do it", code: "invalid") }

    /// Before anything loads.
    static func checkAddress(_ url: URL?) throws {
        if let url, WebAgentHosts.kind(of: url) == .never { throw never(WebAgentHosts.host(of: url) ?? "") }
    }

    /// Is the page of the block for an agent at all?
    func checkHost(_ id: String) throws {
        if let why = shuts(id) { throw why }
    }

    /// #3704, THE ONE place that asks the person about a site a sign-in led to: why an agent gets nothing of the page of block `id`, or may not open
    /// `url` there. It does not wait for the answer. Not while the person has the page: they are at it themselves.
    func shuts(_ id: String, opening url: URL? = nil) -> ControlError? {
        guard let block = blocks.block(id) else { return nil }
        let held, never: String?
        if let url {
            held = block.isHeld(url) ? WebAgentHosts.host(of: url) : nil
            never = block.visits?.isUnclean(url) == true ? WebAgentHosts.host(of: url) : nil
        } else {
            (held, never) = (block.heldHost, block.neverHost)
        }
        if let never, never != held { return Self.never(never) }
        guard let held else { return nil }
        if (owners[id] ?? windowOwners[id])?.taking.isOn == true { return Self.personHas }
        let found = block.foundHere
        if found.isRefused(held) { return Self.refusesHeld(held) }
        found.changed = { [weak self] in self?.questioned() }
        found.asks(held, isHeld: true)
        return Self.unansweredHeld(held)
    }

    /// May an agent press, type or choose on it? WebInput asks the same right before each event.
    func checkActs(_ page: WebPage) throws {
        try checkHost(page.owner.id)
        guard let block = blocks.block(page.owner.id) else { return }
        if block.isPersonsSignIn { throw Self.personSigns }
        if block.isPersonsWindow { throw Self.personPresses(block.windowsSite) }   // #3691
    }
}

extension WebBlock {
    /// The page on screen and the one being asked for, which can be there before WebKit says so. In doubt both count.
    private var addresses: [URL] { crashed ? [] : [shown, view.url].compactMap(\.self) }

    /// #3704: a sign-in led to this site, and the person did not allow the host.
    func isHeld(_ url: URL?) -> Bool {
        guard let url, visits?.isHeld(url) == true, visits?.isUnclean(url) != true, WebAgentHosts.kind(of: url) != .never else { return false }
        return !foundHere.isAllowed(WebAgentHosts.host(of: url))
    }

    var heldHost: String? { addresses.first(where: isHeld).flatMap(WebAgentHosts.host(of:)) }

    /// The host when the page is never for agents, or not until the person allows it (#3704). The console has it from the document itself.
    var neverHost: String? {
        if crashed { return nil }
        return addresses.first { WebAgentHosts.kind(of: $0) == .never || visits?.isUnclean($0) == true || isHeld($0) }.flatMap(WebAgentHosts.host(of:)) ?? console()?.neverHost
    }

    /// A page of signing in, in a block in which the person signed in.
    var isPersonsSignIn: Bool { (personSignedIn || opener?.personSignedIn == true) && addresses.contains { WebAgentHosts.kind(of: $0, isMarked: true) == .signIn } }

    var refusesAgent: Bool { neverHost != nil || isPersonsSignIn || isPersonsWindow || addresses.contains(where: foundHere.isClosed) }   // #3622, #3691

    /// The person pressed, typed or pasted on the page, or gave their passkey to it. Never the agent, and never the page's word alone.
    func personUsed() {
        let here = [shown, shown == nil || WebAddress.origin(view.url) == address ? view.url : nil].compactMap(\.self)
        visits?.personActs(on: here)   // #3704: before the visit is one the person used
        if opener != nil && isElsewhere || here.contains(where: { WebAgentHosts.kind(of: $0) == .signIn }) { personSignsIn() } else { visits?.personUses() }   // #3675
    }

    /// THE ONE place that sets the mark, whatever the reason. It goes with the block's store, which is the view's and so the block's.
    func personSignsIn() {
        personSignedIn = true
        visits?.personSignsIn()   // #3267
        opener?.personSignsIn()   // #3261: one store
    }
}

extension ControlJSON {
    /// The answer of a command that sent something.
    var saysDone: Bool { if case .object(let o) = self { o["done"] != nil } else { false } }
}
