import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #2874: what an order becomes before anything is sent: who gets it, the exact words, and whether one Enter is enough.
/// Pure. It says what is known of a session and leaves nobody out for its state: dch decides who can take a message.
struct SessionTalkCard: Equatable, Identifiable, Sendable {

    enum Action: Equatable, Sendable {
        case message(String)   // the words as they go out
        case stop
    }

    enum Step: Equatable, Sendable { case send, ask }

    enum Note: Equatable, Sendable {
        case queued, waits, dashed, old

        func text(stop: Bool) -> String {
            switch self {
            case .queued: "will be queued"
            case .waits: "waits for your answer; dch will not type over it"
            case .dashed: "not \(stop ? "stopped" : "sent"): its name starts with \u{201C}-\u{201D}, which dch reads as an option"
            case .old: "not stopped: its dch is too old, restart this session first"
            }
        }
    }

    struct Target: Equatable, Sendable {
        let key: AgentSessionKey
        let title: String    // as dch has it, to be compared; `label` is drawn
        let folder: String
        let state: AgentState
        let note: Note?
        /// Which conversation it was: another one under the same name is another session. Not for drawing.
        let claudeSessionID: String?
        /// Its agent is Codex, by the rule of the window's own question.
        let codex: Bool
        var name: String { key.name }
        /// The title as it may be drawn: it is outside text.
        var label: String { OutsideText.shown(title, max: SessionTalkAnswer.maxText) }
        /// dch's name, drawn beside the title when it is another word: two sessions can have one title.
        var otherName: String? { name == title ? nil : OutsideText.shown(name, max: SessionTalkAnswer.maxText) }
    }

    enum Why: Equatable, Sendable { case gone, changed }
    struct Left: Equatable, Sendable { let target: Target, why: Why }

    /// One card is sent once (SessionTalkRunner). A card made again is another card.
    private(set) var id: UUID
    /// The field's text the card was made from.
    let source: String
    let action: Action
    let targets: [Target]
    /// Named, but no longer a session that can be spoken to.
    let missing: [AgentSessionKey]
    /// Meant by a stop, but their dch cannot stop them (AgentIslandStore.canStop), each with the note that says so.
    let unable: [Target]
    /// Why this one cannot go out to anybody; nil when it can.
    let refusal: String?
    /// One Enter sends a message to one session; several, "all" and every stop are asked again.
    let next: Step

    /// nil: nobody is left to get it, no visible word, or an order that sends nothing (open).
    /// `canStop`: the island's own rule; SessionTalkRunner.card gives the store's, which knows a dch shim too.
    init?(_ order: SessionTalkPhrase.Order, sessions all: [AgentSession], text: String, id: UUID = UUID(),
          canStop: (AgentSession) -> Bool = AgentIsland.canStop) {
        let said: SessionTalkPhrase.Targets
        switch order {
        case .open: return nil
        case .stop(let who): (said, action) = (who, .stop)
        case .message(let who, let words):
            // The window's own cleaning: an ESC in a paste could end it early and have the rest read as keys.
            guard let words = AgentWindowDriver.message(words) else { return nil }
            (said, action) = (who, .message(words))
        }
        let mine = SessionTalkAnswer.sessions(all)
        let found: [AgentSession]
        switch said {
        case .all: (found, missing) = (mine, [])
        case .sessions(let keys):
            found = keys.compactMap { key in mine.first { $0.key == key } }
            missing = keys.filter { key in !mine.contains { $0.key == key } }
        }
        guard !found.isEmpty else { return nil }
        let stop = action == .stop
        func target(_ s: AgentSession, able: Bool) -> Target {
            let note: Note? = !able ? .old : !AgentIsland.passable(s.name) ? .dashed : s.state == .blocked ? .waits
                : s.state == .working && !stop ? .queued : nil
            return Target(key: s.key, title: s.title, folder: OutsideText.shown(s.cwd, max: SessionTalkAnswer.maxText), state: s.state, note: note, claudeSessionID: s.claudeSessionID,
                          codex: AgentIsland.runsCodex(s, records: []))
        }
        targets = found.filter { !stop || canStop($0) }.map { target($0, able: true) }
        unable = found.filter { stop && !canStop($0) }.map { target($0, able: false) }
        let one = said != .all && found.count + missing.count == 1
        next = one && !stop ? .send : .ask
        if targets.allSatisfy({ $0.note == .dashed }) {
            refusal = targets.isEmpty || stop ? Self.unableText : Self.dashedText
        } else if case .message(let words) = action {
            // The island's own two limits on what it gives to dch. dch refuses "!" with --all; "all" as names would pass it.
            refusal = words.utf8.count > AgentIsland.messageCap ? AgentIsland.messageTooLongText
                : words.hasPrefix("!") && !one ? AgentIsland.messageShellGroupText : nil
        } else {
            refusal = nil
        }
        (self.id, source) = (id, text)
    }

    static let unableText = "Nothing to stop here"
    static let dashedText = "Nobody here can get it"

    /// Those that go to dch when it is sent.
    var reached: [Target] { targets.filter { $0.note != .dashed } }

    /// "Send to dobby", "Stop 5 sessions".
    var headline: String { (action == .stop ? "Stop " : "Send to ") + (reached.count == 1 ? reached.map(\.label).joined() : Self.count(reached.count)) }

    /// The second step's question, always with the number.
    var question: String {
        let n = reached.count, who = Self.count(n) + (n == 1 ? ", " + reached.map(\.label).joined() : "")
        guard action == .stop else { return "Send to \(who)?" }
        return "Stop \(who)? \(n == 1 ? "It ends" : "They end"); History can resume \(n == 1 ? "it" : "them")."
            + (reached.contains(where: \.codex) ? AgentWindowControls.codexDaemonSentence : "")
    }

    /// The title in the results: with dch's name when another one has the same title, and the folder when that is the same too.
    func resultTitle(_ t: Target) -> String {
        let alike = targets.filter { $0.label == t.label }
        guard alike.count > 1 else { return t.label }
        let folder = alike.contains { $0.key != t.key && $0.otherName == t.otherName } ? t.folder : nil
        return [t.label, t.otherName, folder].compactMap { $0 }.joined(separator: " \u{B7} ")
    }

    private static func count(_ n: Int) -> String { "\(n) session\(n == 1 ? "" : "s")" }

    /// The same words for the same conversations as `old`: it is then that card with newer states, not another one.
    /// Anybody more, fewer or changed makes it another card, which the person has to see first.
    func continuing(_ old: SessionTalkCard?) -> SessionTalkCard {
        // Without their order: the list is sorted by state and last output, so it moves while nobody comes or goes.
        func who(_ all: [Target]) -> some Equatable { Set(all.map { [$0.key.dir, $0.key.name, $0.title, $0.claudeSessionID] as [String?] }) }
        guard let old, old.source == source, old.action == action, old.next == next, old.refusal == refusal, old.missing == missing,
              who(old.targets) == who(targets), who(old.unable) == who(unable) else { return self }
        var same = self
        same.id = old.id
        return same
    }

    /// The card's sessions against the list now: those still the same, and those left out with why. Nobody is added.
    /// Another conversation is known by Claude's session id. dch gives none for Codex, nor when its agent started, so a new
    /// Codex session under the same name and title is NOT noticed here: it gets the words.
    func check(now all: [AgentSession]) -> (same: [Target], left: [Left]) {
        var same: [Target] = [], left: [Left] = []
        for t in targets {
            if let s = all.first(where: { $0.key == t.key }) {
                if s.title == t.title, s.claudeSessionID == t.claudeSessionID { same.append(t) } else { left.append(Left(target: t, why: .changed)) }
            } else {
                left.append(Left(target: t, why: .gone))
            }
        }
        return (same, left)
    }
}
