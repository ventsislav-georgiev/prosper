import Foundation
import ProsperControl

/// #3263: what an agent is told of the window of a page, and what it may do while one is open. The window has an id of its own: refs count per
/// page, and a click meant for the page must not press in the window. It has no owner, no tab and no place among the blocks: whose it is, who
/// shares it and who has it is what its opener says.
struct WebWindowName {
    let id: String
    /// The address it was opened with; it can be empty. Until its first page is there, its site is what an agent is told.
    let wanted: URL?
}

extension WebBlock {
    /// Scheme, host and port alone: a path or a query of a sign-in carries codes.
    var windowsSite: String { [address, WebAddress.origin(view.url), WebAddress.origin(name?.wanted)].first { !$0.isEmpty } ?? "" }
}

extension WebBlockCommands {
    /// The open window of block `id`.
    func window(of id: String) -> (block: WebBlock, id: String)? {
        guard let window = blocks.blocks[id]?.window, let name = window.name else { return nil }
        return (window, name.id)
    }

    /// Every command that names a block comes here first. nil: it names none of the caller's windows, and goes on as ever. So it does for the
    /// window of another session, of a page that is not shared and of one that is closed: nobody learns of these.
    func onWindow(_ command: String, _ gate: WebGate, _ registry: ControlRegistry, _ args: [String: ControlJSON]) throws -> ControlJSON? {
        guard let id = args.string("block"), let opener = windows[id], let owner = owners[opener], !owner.isHidden,
              owner.session == (try? session(registry)), command != "web.picked" else { return nil }
        // A sign-in that is done looks like this.
        guard let window = window(of: opener), window.id == id else { throw ControlError.gone("the window closed; go on with block \(opener)") }
        if command == "web.close" {
            if owner.taking.isOn { throw Self.personHas }
            blocks.blocks[opener]?.closesWindow()
            return .object(["closed": .bool(true)])
        }
        if gate == .opens || command == "web.reload" {
            throw ControlError("a window goes where its page takes it: use the block that opened it", code: "invalid")
        }
        throw Self.notInWindow(id, of: opener)
    }

    /// THE ONE answer to all that reads a window or acts in it, until #3691 says what an agent may see and press after the person signed in there.
    static func notInWindow(_ id: String, of opener: String) -> ControlError {
        ControlError("\(id) is a window of block \(opener), and no agent reads or uses one yet: the person goes on in it, or web.close it", code: "unavailable")
    }

    /// Before an agent presses, types or chooses in a page: not while its window lies over it. What reads the page goes on.
    func checkNoWindow(_ page: WebPage) throws {
        guard let window = window(of: page.owner.id) else { return }
        throw ControlError("a window of this page is open, block \(window.id): web.close it, or wait until the person is done in it", code: "conflict")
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
}
