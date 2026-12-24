import AppKit
import ProsperControl

/// #2840: what an agent points at on the page of a block, for the host to draw over the page.
public struct WebPointing: Equatable, Sendable {
    /// The agent's words, plain text of one line, 200 characters at most.
    public let note: String
    /// Another one for every web.point.
    public let number: Int
}

/// The page it was made on: another document, a new view or a crash ends it without anybody telling.
@MainActor struct WebPointed {
    let told: WebPointing
    /// Has the element under `told.number`.
    let reader: WebReader
    /// Another one after a new view and after the end of the page's process.
    weak var input: WebInput?
    let documents: Int
}

/// #2840: web.point. It takes no event to the page and no focus; only the scroll of `locate` can move something there.
extension WebBlockCommands {
    nonisolated static let noteLimit = 200

    func showPoint(_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let note = try Self.note(args.string("note") ?? "")
        return try await onPage(registry, args) { page in
            try self.checkFree(page)
            let input = page.input, documents = input.documents, number = page.reader.holds()
            do {
                _ = try await self.locate(args.string("ref") ?? "", page, hold: number)
                try self.checkFree(page)
                guard page.input === input, input.documents == documents else { throw Self.gone("another page came, so nothing is shown") }
            } catch {
                page.reader.releases(number)
                throw error
            }
            page.owner.pointed = WebPointed(told: WebPointing(note: note, number: number), reader: page.reader, input: input, documents: documents)
            return .object(["done": .bool(true), "shown": .bool(page.isOnScreen)])
        }
    }

    /// In one line; too long is refused, so that the agent knows what the person reads.
    private static func note(_ raw: String) throws -> String {
        let note = WebPick.cleaned(raw).split { $0 == " " || $0 == "\n" }.joined(separator: " ")
        if note.isEmpty { throw ControlError("the note is empty: say in a few words what the person should see or do there", code: "invalid") }
        if note.count > noteLimit { throw ControlError("the note is longer than \(noteLimit) characters", code: "too_large") }
        return note
    }

    // MARK: for the host

    /// What the agent points at on the page of block `id` now; the host asks when it draws, as with `taking`. It ends with the
    /// document, the page's process, the block and its sharing, but not when the person takes the page or clicks. Asks no page.
    public func pointing(of id: String) -> WebPointing? { pointed(id)?.told }

    /// Where that element is now, in the view's coordinates and cut to the view; nil when nothing of it can be seen, when the
    /// page does not answer within a second, or when there is none. Nothing scrolls. An element that is gone from the page ends the pointing.
    public func pointingPlace(of id: String) async -> CGRect? {
        guard let asked = pointed(id) else { return nil }
        let place = await asked.reader.place(of: asked.told.number)
        guard pointed(id)?.told == asked.told, let view = blocks.view(for: id) else { return nil }
        switch place {
        case .found(let rect, _, _):
            let seen = rect.intersection(view.bounds)
            return seen.isEmpty ? nil : seen
        case .replaced, .failure(.stale):
            endPointing(id)
            return nil
        case .covered, .hidden, .turned, .moving, .failure(.unresponsive), .failure(.failed): return nil
        }
    }

    /// The person dismisses it; with `number` only that one, so a late click does not end a newer one.
    public func endPointing(_ id: String, _ number: Int? = nil) {
        guard let owner = owners[id], let told = owner.pointed?.told, number == nil || number == told.number else { return }
        owner.pointed = nil
    }

    private func pointed(_ id: String) -> WebPointed? {
        guard let owner = owners[id], let pointed = owner.pointed else { return nil }
        if let block = blocks.blocks[id], !block.crashed, let input = pointed.input, block.view.input === input, input.documents == pointed.documents { return pointed }
        owner.pointed = nil
        return nil
    }
}
