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
        case queued, waits, dashed

        var text: String {
            switch self {
            case .queued: "will be queued"
            case .waits: "waits for your answer; dch will not type over it"
            case .dashed: "not sent: its name starts with \u{201C}-\u{201D}, which dch reads as an option"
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
        var name: String { key.name }
        /// The title as it may be drawn: it is outside text.
        var label: String { OutsideText.shown(title, max: SessionTalkAnswer.maxText) }
    }

    enum Why: Equatable, Sendable { case gone, changed }
    struct Left: Equatable, Sendable { let target: Target, why: Why }

    /// One card is sent once (SessionTalkRunner). A card made again is another card.
    let id: UUID
    /// The field's text the card was made from.
    let source: String
    let action: Action
    let targets: [Target]
    /// Named, but no longer a session that can be spoken to.
    let missing: [AgentSessionKey]
    /// Why this one cannot go out to anybody; nil when it can.
    let refusal: String?
    /// One Enter sends a message to one session; several, "all" and every stop are asked again.
    let next: Step

    /// nil: nobody is left to get it, no visible word, or an order that sends nothing (open).
    init?(_ order: SessionTalkPhrase.Order, sessions all: [AgentSession], text: String, id: UUID = UUID()) {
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
        targets = found.map { s in
            let note: Note? = !AgentIsland.passable(s.name) ? .dashed : s.state == .blocked ? .waits
                : s.state == .working && !stop ? .queued : nil
            return Target(key: s.key, title: s.title, folder: OutsideText.shown(s.cwd, max: SessionTalkAnswer.maxText), state: s.state, note: note, claudeSessionID: s.claudeSessionID)
        }
        let one = said != .all && found.count + missing.count == 1
        next = one && !stop ? .send : .ask
        if case .message(let words) = action {
            // The island's own two limits on what it gives to dch. dch refuses "!" with --all; "all" as names would pass it.
            refusal = words.utf8.count > AgentIsland.messageCap ? AgentIsland.messageTooLongText
                : words.hasPrefix("!") && !one ? AgentIsland.messageShellGroupText : nil
        } else {
            refusal = nil
        }
        (self.id, source) = (id, text)
    }

    /// The card's sessions against the list now: those still the same, and those left out with why. Nobody is added.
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
