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
        default: throw .badRequest
        }
    }

    // MARK: the check

    /// The blocks of the session this device may know of.
    @MainActor private func known(_ session: String, to node: TailscaleNode) throws(DchWebRefused) -> [Block] {
        guard isOn() else { throw .off }
        // No agent may know of an unshared page, and one on another Mac of the person comes through here too, so only an iPhone or iPad sees it.
        // On 8772 the record of the iPhone the person let in is to be asked here instead (#3486).
        return blocks(AgentSessionKey(dir: folder(), name: session)).filter { node.isPhone || !$0.isUnshared }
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
        case .carry: throw .badRequest   // DchConnection gives it to `carry`
        }
    }

    private static func done(_ fields: [String: Any]) -> Data { DchFrame.encode(DchFrame.ok, json: fields.merging(["v": version]) { $1 }) }

    /// "picture" is a page the device cannot open by itself.
    static func way(_ block: Block) -> String {
        guard block.state == .page, let page = block.page, !page.isSignIn else { return "none" }
        return Target(page.url) == nil ? "picture" : "page"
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
