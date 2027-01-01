import Foundation
import ProsperDCH
import ProsperEngineKernel
import ProsperWebBlock
import os

/// #3516: why a request of frame 0x39 was not done: the `code` of the error reply. No message holds a part of the request or of a page.
enum DchWebRefused: String, Error, CaseIterable {
    /// The browser pane is off.
    case off
    /// The owner check did not name this device.
    case notYou = "not_you"
    /// No such block in this session. Also for one the device may not know of: no other word, or it would be told.
    case noBlock = "no_block"
    case noPage = "no_page"
    /// The block is at another address than the device thinks.
    case moved
    /// Not a page this Mac serves over http.
    case notHere = "not_here"
    case full
    /// Nothing listens at the page's port.
    case noAnswer = "no_answer"
    case badRequest = "bad_request"
    case version
    case tooLarge = "too_large"
    case busy

    var message: String {
        switch self {
        case .off: "The browser pane is off on the Mac."
        case .notYou: "The Mac could not check this device."
        case .noBlock: "This page was closed on the Mac."
        case .noPage: "The page did not load on the Mac."
        case .moved: "The page on the Mac went to another address."
        case .notHere: "This page can only be seen on the Mac."
        case .full: "There are too many connections to this page."
        case .noAnswer: "Nothing answers at the page's port on the Mac."
        case .badRequest: "The Mac could not read the request for a page."
        case .version: "Update Prosper on the Mac to open its pages on this device."
        case .tooLarge: "The request for a page is too large."
        case .busy: "busy with an earlier request"
        }
    }

    var frame: Data { DchFrame.encode(DchFrame.error, json: ["message": message, "code": rawValue]) }
}

/// #3516: frame 0x39 (docs/protocol/remote-frames.md): a device of the person lists the browser blocks of a session, asks for the address
/// of one, and has connections carried to that one page's port (DchWebCarry). Only for a device the owner check named, which may also
/// start any command here (0x02). If `DchConnection.createAllowed` ever becomes a real switch, `open` and `carry` must ask that same function.
///
/// The device names a block and never an address: host and port are the Mac's own, and the device's port is only compared.
struct DchWeb: Sendable {
    /// Of a request, before anything of it is read.
    static let maxSize = 64 << 10
    static let version = 1
    static let ops = ["web_blocks", "web_carry"]
    static let lookOp = "web_look"
    static let dialTime: TimeInterval = 5

    /// One browser block, as AgentWebPages has it now.
    struct Block: Equatable, Sendable {
        enum State: String, Sendable { case loading, page, failed, crashed, unloaded }
        var id: String
        var title = ""
        /// Scheme, host and port.
        var address = ""
        var state = State.page
        var isStrict = false
        /// The person opened it. `isUnshared`: and no agent may know of it.
        var isPersons = false, isUnshared = false
        var isTaken = false
        /// nil: no page is on screen.
        var page: WebDevicePage?
    }

    /// Where a page's connections go.
    struct Target: Equatable, Sendable {
        let host: String, port: UInt16

        /// nil: not http, not one of this Mac's three names, with a user or a password, or no valid port.
        init?(_ url: URL?) {
            guard let url, url.scheme?.lowercased() == "http", WebAddress(url) == .local, let host = WebAddress.host(of: url),
                  let port = UInt16(exactly: url.port ?? 80), port > 0 else { return nil }
            (self.host, self.port) = (host, port)
        }

        /// Never a name: nothing is looked up.
        var addresses: [String] { host == "localhost" ? ["::1", "127.0.0.1"] : [host] }
    }

    enum Request: Equatable, Sendable {
        case list(session: String)
        case open(session: String, block: String)
        case carry(session: String, block: String, port: UInt16)
        /// `after`: the number of the picture the device has; 0: none.
        case look(session: String, block: String, after: UInt32)
        /// #3520: can carry a password; WebDeviceAct prints as sizes.
        case act(session: String, block: String, WebDeviceAct)
    }

    // The rows replace these.
    var isOn: @MainActor @Sendable () -> Bool = { AgentWebPages.shared.isOn() }
    /// The folder Remote Terminal serves.
    var folder: @MainActor @Sendable () -> String = { DchCommand.remoteSocketDir() }
    var blocks: @MainActor @Sendable (AgentSessionKey) -> [Block] = { AgentWebPages.shared.deviceBlocks(of: $0) }
    var carries: @MainActor @Sendable () -> DchWebCarries = { AgentWebPages.shared.carries }
    /// One literal address; answers once, nil when nothing listens there. What it gives back ends the dial before that.
    var connect: @Sendable (_ address: String, _ port: UInt16, DispatchQueue, @escaping @Sendable ((any DchWebPort)?) -> Void) -> @Sendable () -> Void = {
        DchWebSocket.connect($0, $1, on: $2, $3)
    }
    var time = DchWebTime()
    /// #3519: the switch for pictures. Its row in Settings comes with a later entry.
    var pictures: @Sendable () -> Bool = { false }
    /// The iPhone the person let in.
    var mayLook: @MainActor @Sendable (TailscaleNode) -> Bool = { PhoneSignInSwitch.shared.mayAnswer($0.nodeID) }
    var looks: @MainActor @Sendable () -> WebDeviceLooks = { AgentWebPages.shared.looks }
    /// Whether the page can be drawn now: not while the Agents window is closed.
    var canDraw: @MainActor @Sendable (_ block: String) -> Bool = { AgentWebPages.shared.pictureView(of: $0) != nil }
    var draws: @MainActor @Sendable (_ block: String, _ until: ContinuousClock.Instant) async -> Result<WebDeviceDrawn, WebReadFailure> = {
        await AgentWebPages.shared.picture(of: $0, until: $1)
    }
    /// #3520. `fits`: whether the device may still act.
    var acts: @MainActor @Sendable (WebDeviceAct, _ block: String, _ device: String, _ fits: @escaping @MainActor () -> Bool) async -> WebDeviceActed = {
        await AgentWebPages.shared.act($0, on: $1, device: $2, fits: $3)
    }
    /// The listener the request came on; `on` sets it.
    private(set) var listener = DchListenerKind.plain
    /// The one line of the log. Any program of this user can read it.
    var note: @Sendable (String) -> Void = { line in
        EngineHost.current.log.logger(category: "DchServer").notice("\(line, privacy: .public)")
    }

    static let live = DchWeb()

    /// An empty id is no device: whois gives one when it does not know it.
    static func knows(_ node: TailscaleNode?) -> Bool { node?.nodeID.isEmpty == false }

    /// `fields`: the object of the request; nil when it is none. A key it does not know is ignored.
    static func read(_ fields: [String: Any]?) throws(DchWebRefused) -> Request {
        guard let fields, let version = DchFrame.whole(fields["v"]), version >= 1 else { throw .badRequest }
        guard version <= Self.version else { throw .version }
        guard let session = fields["session"] as? String, !session.isEmpty else { throw .badRequest }
        let what = fields["do"] as? String
        if what == "list" { return .list(session: session) }
        guard let block = fields["block"] as? String else { throw .badRequest }
        switch what {
        case "open": return .open(session: session, block: block)
        case "carry":
            guard let port = DchFrame.whole(fields["port"]).flatMap(UInt16.init(exactly:)), port > 0 else { throw .badRequest }
            return .carry(session: session, block: block, port: port)
        case "look":
            guard let given = fields["after"] else { return .look(session: session, block: block, after: 0) }
            guard let after = DchFrame.whole(given).flatMap(UInt32.init(exactly:)) else { throw .badRequest }
            return .look(session: session, block: block, after: after)
        case "act": return .act(session: session, block: block, try act(fields))
        default: throw .badRequest
        }
    }

    /// #3520: exactly one thing to do, and no key it does not know: what a person presses must never be half understood.
    private static func act(_ fields: [String: Any]) throws(DchWebRefused) -> WebDeviceAct {
        let kinds: Set = ["tap", "scroll", "text", "key", "give"], marked = fields["text"] != nil || fields["key"] != nil
        guard let number = DchFrame.whole(fields["n"]).flatMap(UInt32.init(exactly:)), number > 0, kinds.intersection(fields.keys).count == 1,
              Set(fields.keys).subtracting(kinds).subtracting(["v", "do", "session", "block", "n"]) == (marked ? ["mark"] : []) else { throw .badRequest }
        func numbers(_ key: String, _ names: [String]) -> [Double]? {
            guard let given = fields[key] as? [String: Any], given.count == names.count else { return nil }
            let all = names.compactMap { name -> Double? in
                guard let n = given[name] as? NSNumber, CFGetTypeID(n) == CFNumberGetTypeID(), n.doubleValue.isFinite else { return nil }
                return n.doubleValue
            }
            return all.count == names.count ? all : nil
        }
        func made(_ what: WebDeviceAct.What) -> WebDeviceAct { WebDeviceAct(number: number, what: what) }
        if let at = numbers("tap", ["x", "y"]), let x = at.first, let y = at.last, x >= 0, y >= 0 { return made(.tap(CGPoint(x: x, y: y))) }
        if let all = numbers("scroll", ["x", "y", "dx", "dy"]), all.count == 4, all[0] >= 0, all[1] >= 0,
           all[2...].allSatisfy({ abs($0) <= WebDeviceAct.scrollLimit }) {
            return made(.scroll(CGPoint(x: all[0], y: all[1]), right: all[2], down: all[3]))
        }
        if let give = fields["give"] as? NSNumber, CFGetTypeID(give) == CFBooleanGetTypeID(), give.boolValue { return made(.give) }
        guard let mark = DchFrame.whole(fields["mark"]), mark > 0 else { throw .badRequest }
        if let text = fields["text"] as? String, !text.isEmpty, text.utf8.count <= WebDeviceAct.textLimit { return made(.text(text, mark: mark)) }
        if let name = fields["key"] as? String, let key = WebKey.allCases.first(where: { "\($0)" == name }) { return made(.key(key, mark: mark)) }
        throw .badRequest
    }

    // MARK: the check

    /// The blocks of the session this device may know of.
    @MainActor private func known(_ session: String, to node: TailscaleNode) throws(DchWebRefused) -> [Block] {
        guard isOn() else { throw .off }
        // No agent may know of an unshared page, and one on another Mac of the person comes through here too, so only an iPhone or iPad sees it.
        // On 8772 the iPhone the person let in sees it whatever Tailscale says its system is (#3519).
        let all = blocks(AgentSessionKey(dir: folder(), name: session))
        return node.isPhone || letsLook(node) ? all : all.filter { !$0.isUnshared }
    }

    /// Everything that must hold for `open` and at each `carry`, in this order.
    @MainActor private func page(_ session: String, _ id: String, for node: TailscaleNode) throws(DchWebRefused) -> (page: WebDevicePage, to: Target) {
        guard let block = try known(session, to: node).first(where: { $0.id == id }) else { throw .noBlock }
        guard block.state == .page, let page = block.page, !page.isSignIn else { throw .noPage }
        guard let to = Target(page.url) else { throw .notHere }
        return (page, to)
    }

    @MainActor private func target(_ session: String, _ id: String, _ port: UInt16, for node: TailscaleNode) throws(DchWebRefused) -> Target {
        let to = try page(session, id, for: node).to
        guard to.port == port else { throw .moved }
        return to
    }

    // MARK: list and open

    /// The one reply to a `list` or an `open`.
    @MainActor func answer(_ request: Request, from node: TailscaleNode) throws(DchWebRefused) -> Data {
        switch request {
        case .list(let session):
            return Self.done(["blocks": try known(session, to: node).map { block -> [String: Any] in
                ["block": block.id, "title": block.title, "address": block.address, "way": Self.way(block), "state": block.state.rawValue,
                 "strict": block.isStrict, "mine": block.isPersons, "taken": block.isTaken]
            }])
        case .open(let session, let id):
            let (page, to) = try page(session, id, for: node)
            // The address itself once more, not only the page it stands for.
            guard Target(URL(string: page.address)) == to else { throw .notHere }
            let name = OutsideText.shown(node.name, max: 60)
            note("browser page opened from \(name.isEmpty ? "a device" : name), port \(to.port)")
            return Self.done(["address": page.address, "host": to.host, "port": Int(to.port)])
        case .carry, .look, .act: throw .badRequest   // DchConnection gives them to `carry`, `look` and `act`
        }
    }

    private static func done(_ fields: [String: Any]) -> Data { DchFrame.encode(DchFrame.ok, json: fields.merging(["v": version]) { $1 }) }

    /// "picture" is a page the device cannot open by itself.
    static func way(_ block: Block) -> String {
        guard block.state == .page, let page = block.page, !page.isSignIn else { return "none" }
        return Target(page.url) == nil ? "picture" : "page"
    }

    // MARK: look

    func on(_ listener: DchListenerKind) -> DchWeb {
        var web = self
        web.listener = listener
        return web
    }

    /// The one word that is read before the check.
    static func isLook(_ fields: [String: Any]?) -> Bool { fields?["do"] as? String == "look" }
    static func isAct(_ fields: [String: Any]?) -> Bool { fields?["do"] as? String == "act" }

    @MainActor func letsLook(_ node: TailscaleNode?) -> Bool { (try? gate(node)) != nil }

    /// Who may look, in this order. On the TLS listener only.
    @MainActor private func gate(_ node: TailscaleNode?) throws(DchWebRefused) {
        guard isOn() else { throw .off }
        guard let node, Self.knows(node), listener == .tls else { throw .notYou }
        guard pictures() else { throw .off }
        guard mayLook(node) else { throw .notYou }
    }

    /// Everything that must hold as long as a request waits, and once more right before its picture goes.
    @MainActor private func sees(_ session: String, _ id: String, _ node: TailscaleNode) throws(DchWebRefused) {
        try gate(node)
        guard let block = try known(session, to: node).first(where: { $0.id == id }) else { throw .noBlock }
        guard block.state == .page, let page = block.page, !page.isSignIn, canDraw(id) else { throw .noPage }
    }

    /// The one reply to a `look`: 0x3b, or 0x14 `same`. No line of the log: it would say when the person looks at what.
    @MainActor func look(_ payload: Data, from node: TailscaleNode) async throws(DchWebRefused) -> Data {
        try gate(node)
        guard case .look(let session, let id, let after) = try Self.read(DchFrame.request(payload)) else { throw .badRequest }
        try sees(session, id, node)
        let answer = await looks().look(id, device: node.nodeID, after: after, draw: { await draws(id, $0) }, fits: { (try? sees(session, id, node)) != nil })
        try sees(session, id, node)
        switch answer {
        case .picture(let picture): return DchFrame.encode(DchFrame.webPicture, [UInt8](picture.payload))
        case .same, .ended: return Self.done(["same": true])   // ended, and it holds again: the device asks once more
        case .noAnswer: throw .noAnswer
        }
    }

    // MARK: act (#3520)

    /// The one reply to an `act`: always 0x14, with how it ended. Who may look may act, and by the same check. No line of the log.
    @MainActor func act(_ payload: Data, from node: TailscaleNode) async throws(DchWebRefused) -> Data {
        try gate(node)
        guard case .act(let session, let id, let act) = try Self.read(DchFrame.request(payload)) else { throw .badRequest }
        try sees(session, id, node)
        func said(_ word: String) -> Data { Self.done(["act": word]) }
        switch await acts(act, id, node.nodeID, { (try? sees(session, id, node)) != nil }) {
        case .done(let field, let isTaken):
            var fields: [String: Any] = ["act": "done", "taken": isTaken]
            // Of a page it may not see any more it is told nothing.
            if let field = (try? sees(session, id, node)) == nil ? field.map({ _ in WebDeviceField.none }) : field {
                fields["field"] = field.kind.rawValue
                if field.kind != .none { fields["mark"] = field.mark }
            }
            return Self.done(fields)
        case .stale, .older(taken: false): return said("stale")
        case .older(taken: true): return Self.done(["act": "stale", "taken": true])   // #3672
        case .inUse: return said("in_use_there")
        case .later: return said("later")
        case .busy: return said("busy")
        case .outside: throw .badRequest
        case .noAnswer: throw .noAnswer
        case .ended, .noPage:
            try sees(session, id, node)
            throw .noPage
        }
    }

    // MARK: carry

    /// Checks, takes a place, dials, checks again, and only then lets bytes pass.
    @MainActor func carry(_ session: String, _ id: String, _ port: UInt16, from node: TailscaleNode, by carry: DchWebCarry) async {
        do {
            let to = try target(session, id, port, for: node), carries = carries()
            guard let place = carries.enter(block: id, device: node.nodeID, carry) else { throw DchWebRefused.full }
            carry.whenOver { DispatchQueue.main.async { MainActor.assumeIsolated { carries.leave(place) } } }
            guard let dialled = await dial(to, for: carry) else { throw DchWebRefused.noAnswer }
            // The page can have gone while the port was dialled.
            do {
                guard try target(session, id, port, for: node) == to else { throw DchWebRefused.moved }
            } catch {
                dialled.cut()
                throw error
            }
            carries.opens(place) { (try? target(session, id, port, for: node)) == to }
            carry.begins(at: dialled)
        } catch {
            carry.refuse(error as? DchWebRefused ?? .noAnswer)
        }
    }

    /// The dials of one `carry` that are still under way.
    private struct Dials {
        var left: Set<String>, cuts: [String: @Sendable () -> Void] = [:], isOver = false
        /// What is to be cut now; nil: it was over before.
        mutating func ends() -> [@Sendable () -> Void]? {
            guard !isOver else { return nil }
            defer { (isOver, cuts) = (true, [:]) }
            return Array(cuts.values)
        }
    }

    /// The first of the page's addresses that answers; nil when none does in time, or the device has left. Every other dial is cut at once,
    /// or macOS would try on long after the 5 s, with a file open that no limit counts.
    private func dial(_ to: Target, for carry: DchWebCarry) async -> (any DchWebPort)? {
        let state = OSAllocatedUnfairLock(initialState: Dials(left: Set(to.addresses)))
        return await withCheckedContinuation { (k: CheckedContinuation<(any DchWebPort)?, Never>) in
            let givesUp: @Sendable () -> Void = {
                guard let cuts = state.withLock({ $0.ends() }) else { return }
                cuts.forEach { $0() }
                k.resume(returning: nil)
            }
            time.after(Self.dialTime, givesUp)
            for address in to.addresses {
                let cut = connect(address, to.port, carry.queue) { port in
                    let others = state.withLock { s -> [@Sendable () -> Void]? in
                        s.left.remove(address)
                        s.cuts[address] = nil
                        return port != nil || s.left.isEmpty ? s.ends() : nil
                    }
                    guard let others else { port?.cut(); return }   // late, or another one may still answer
                    others.forEach { $0() }
                    k.resume(returning: port)
                }
                // It can have answered already, and another one before it.
                let isLate = state.withLock { s -> Bool in
                    guard s.left.contains(address) else { return false }
                    if !s.isOver { s.cuts[address] = cut }
                    return s.isOver
                }
                if isLate { cut() }
            }
            carry.whenOver(givesUp)
        }
    }
}

/// #3516: the connections that are carried now, and their limits. Each has a check of its own, asked again whenever something changed.
@MainActor final class DchWebCarries {
    nonisolated static let mostOfBlock = 16, mostOfDevice = 32, most = 64

    private struct Entry {
        let block: String, device: String, carry: DchWebCarry
        /// Whether the page is still the one it was let in to; nil until it is open: `DchWeb.carry` asks by itself before that.
        var fits: (@MainActor () -> Bool)?
    }
    private var entries: [Int: Entry] = [:]
    private var count = 0
    private var observer: (any NSObjectProtocol)?
    /// The settings, while something is carried: the browser pane off, or another folder served. The rows give their own.
    var center = NotificationCenter.default

    var number: Int { entries.count }

    /// nil: no place.
    func enter(block: String, device: String, _ carry: DchWebCarry) -> Int? {
        guard entries.count < Self.most, entries.values.count(where: { $0.device == device }) < Self.mostOfDevice,
              entries.values.count(where: { $0.block == block }) < Self.mostOfBlock else { return nil }
        count += 1
        entries[count] = Entry(block: block, device: device, carry: carry)
        if observer == nil {
            observer = center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.look() }
            }
        }
        return count
    }

    func opens(_ place: Int, while fits: @escaping @MainActor () -> Bool) { entries[place]?.fits = fits }

    func leave(_ place: Int) {
        entries[place] = nil
        guard entries.isEmpty, let observer else { return }
        center.removeObserver(observer)
        self.observer = nil
    }

    /// Cuts every connection whose page is gone or elsewhere.
    func look() {
        for entry in entries.values where entry.fits?() == false { entry.carry.cut() }
    }
}
