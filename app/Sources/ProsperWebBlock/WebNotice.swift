import AppKit
import ProsperBlockCore
import ProsperEngineKernel

/// #3224: something a page asked for and did not get, for the person: in the pane's words, never in the page's.
public enum WebNotice: Int, Equatable, Sendable {
    /// An alert, which was closed.
    case message
    /// A confirm or a prompt, which was answered with no.
    case question
    /// A file, which was not downloaded.
    case download
    /// #3675: a sign-in, which was ended on its way to a site it did not begin for.
    case signIn
}

/// The newest of these for a while. A page that asks in a loop keeps one there: the same only lasts longer, and one of less
/// weight does not take the place of another. Nothing runs for it: whoever draws asks.
@MainActor struct WebNoticed {
    static let time: Duration = .seconds(8)
    /// The rows move it.
    static var now: @MainActor () -> ContinuousClock.Instant = { .now }
    private var last: (what: WebNotice, until: ContinuousClock.Instant)?

    var shown: WebNotice? { last.flatMap { Self.now() < $0.until ? $0.what : nil } }

    mutating func came(_ new: WebNotice) {
        let what = shown.map { $0.rawValue > new.rawValue ? $0 : new } ?? new
        if let last, what != new { self.last = (what, last.until) } else { last = (what, Self.now() + Self.time) }
    }

    mutating func goes() { last = nil }
}

/// #3224: what an agent did last on a page while its command still runs. Kept nowhere: it goes with the command.
public struct WebAct: Equatable, Sendable {
    public enum Verb: Sendable { case clicked, typed, pressed, set }
    public let verb: Verb
    /// What the page calls the element it was done to, as the agent was told it: one line, cleaned and cut. Empty: it has none, or it is
    /// a field whose value is never read out. Never what was typed, chosen or pressed.
    public let name: String

    static let nameMost = 40

    init(_ verb: Verb, on label: String?) { (self.verb, name) = (verb, Self.shown(label ?? "")) }

    /// A name with an address in it is none: its query can hold a secret.
    static func shown(_ label: String) -> String {
        let line = OutsideText.shown(label.prefix(400).split(whereSeparator: \.isWhitespace).joined(separator: " "), max: 400).trimmingCharacters(in: .whitespaces)
        let hasAddress = line.split(separator: " ").contains { word in
            word.contains("://") || word.firstIndex(of: "?").map { word[word.index(after: $0)...].contains { $0.isLetter || $0.isNumber } } == true
        }
        return hasAddress ? "" : OutsideText.shown(line, max: nameMost)
    }
}

/// Where it was done: another document, a new process or the person's turn ends it.
@MainActor struct WebActed {
    let act: WebAct
    weak var input: WebInput?
    /// WebInput.documents and BlockTaking.given from before it.
    let documents: Int, given: Int
}

extension WebBlockCommands {
    /// #3224: what the page of block `id` asked for a moment ago and did not get; the host asks when it draws, as with `taking`. Also of
    /// a page no agent sees, and of one that is gone because it was a file.
    public func notice(of id: String) -> WebNotice? { owners[id]?.noticed.shown }

    /// #3224: the last thing the command that runs on block `id` did to its page. nil: it did nothing yet, no command runs, the person took
    /// the page meanwhile, or another page came.
    public func acting(of id: String) -> WebAct? {
        guard let owner = owners[id], !owner.isHidden, !owner.taking.isOn, let acted = owner.running?.acted,
              owner.taking.given == acted.given, let block = blocks.blocks[id], !block.crashed,
              let input = acted.input, block.view.input === input, input.documents == acted.documents else { return nil }
        return acted.act
    }
}
