import ProsperControl

/// #3460: the answers a web block and an app block give in the same words.

/// Why a block an agent once had is no longer there.
package enum BlockGone: String, Sendable, CaseIterable {
    case restarted, closed, appEnded = "app_ended"

    package var words: String {
        switch self {
        case .restarted: "Prosper was restarted since, and no block outlives that: ask for a new one"
        case .closed: "the block was closed: ask for a new one"
        case .appEnded: "the app ended, and its block with it: ask for a new one"
        }
    }
}

/// Who holds a block. In `state` and in what `busy` says.
package struct BlockHolder: Equatable, Sendable {
    package enum Kind: String, Sendable { case agent, person }
    package enum Place: String, Sendable { case mac, phone }
    package let kind: Kind
    /// Of an agent: its session.
    package let session: String?
    /// Of the person: where they are.
    package let place: Place?

    package static func agent(session: String) -> BlockHolder { BlockHolder(kind: .agent, session: session, place: nil) }
    package static func person(_ place: Place) -> BlockHolder { BlockHolder(kind: .person, session: nil, place: place) }

    /// The value of the one reserved name in a state.
    package static let key = "holder"
    package var json: ControlJSON {
        var out: [String: ControlJSON] = ["kind": .string(kind.rawValue)]
        if let session { out["session"] = .string(session) }
        if let place { out["where"] = .string(place.rawValue) }
        return .object(out)
    }

    package var words: String {
        switch (kind, place) {
        case (.agent, _): "an agent has the block" + (session.map { ", in the session \(BlockWords.quoted($0))" } ?? "")
        case (.person, .phone): "the person has the block, on their phone, and will give it back"
        case (.person, _): "the person has the block, on this Mac, and will give it back"
        }
    }
}

extension ControlError {
    package static func gone(_ why: BlockGone) -> ControlError { .gone(why.words) }
    /// Nothing was sent. Only an agent's turn ends by itself.
    package static func busy(_ holder: BlockHolder) -> ControlError {
        holder.kind == .agent ? .busy(holder.words)
            : ControlError("\(holder.words); nothing was sent, and trying again does not help before they do", code: "busy")
    }
    /// Something went out and nobody knows how it ended. We never send it a second time.
    package static func unknown(_ what: String) -> ControlError {
        ControlError("\(what); it is not sent again, so look at the block before you do anything there", code: "unknown")
    }
}

extension BlockWords {
    /// A name from outside in a sentence of ours: one line, at most 80 characters, and no mark that could end it early.
    static func quoted(_ name: String) -> String {
        let plain = cleaned(name).split { $0 == " " || $0 == "\n" }.joined(separator: " ")
        let safe = String(String.UnicodeScalarView(plain.unicodeScalars.map { $0.properties.isQuotationMark && $0 != "’" ? "'" : $0 }))
        return "“\(safe.isEmpty ? "(no name)" : safe.count > 80 ? safe.prefix(80) + "…" : safe)”"
    }
}

/// Gives out the ids of one kind of block, and says why one is over. An id names the run of Prosper that gave it, so none comes
/// again after a restart, and an old one is known as such without a file.
@MainActor package final class BlockIDs {
    /// So many blocks that are over are remembered with their reason; the others are only not there.
    static let mostOver = 1_000
    private let kind: String, run: String
    private var last: UInt64 = 0
    private var sessions: [String: String] = [:], over: [String: BlockGone] = [:], order: [String] = []

    /// `kind`: a letter, "a" for apps. `time`: seconds since 1970, now. It alone would do; `chance` is for a clock that was put back.
    package init(kind: String, time: Double, chance: UInt64 = .random(in: 0..<36 * 36 * 36 * 36)) {
        let time = time * 1000
        self.kind = kind
        run = String(time > 0 && time < 1e15 ? UInt64(time) : 0, radix: 36) + "x" + String(chance, radix: 36)
    }

    /// A new one for a session.
    package func next(for session: String) -> String {
        last += 1
        let id = "\(kind)-\(run)-\(String(last, radix: 36))"
        sessions[id] = session
        return id
    }

    package func end(_ id: String, _ why: BlockGone) {
        guard sessions[id] != nil, over[id] == nil else { return }
        over[id] = why
        order.append(id)
        if order.count > Self.mostOver, let oldest = order.first {
            order.removeFirst()
            (sessions[oldest], over[oldest]) = (nil, nil)
        }
    }

    /// nil: say what is said of a block that never was. So nobody learns of a block of another session.
    package func why(_ id: String, for session: String) -> BlockGone? {
        if let owner = sessions[id] { return owner == session ? over[id] : nil }
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == kind, parts[1] != run, parts[1].contains("x"), !parts[2].isEmpty,
              id.utf8.count <= 40, id.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }) else { return nil }
        return .restarted
    }
}
