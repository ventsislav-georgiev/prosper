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
        case far(String)   // #3286: why a session of another Mac cannot be asked

        func text(stop: Bool) -> String {
            switch self {
            case .queued: "will be queued"
            case .waits: "waits for your answer; dch will not type over it"
            case .dashed: "not \(stop ? "stopped" : "sent"): its name starts with \u{201C}-\u{201D}, which dch reads as an option"
            case .old: "not stopped: its dch is too old, restart this session first"
            case .far(let why): "not \(stop ? "stopped" : "sent"): \(why)"
            }
        }
    }

    struct Target: Equatable, Sendable {
        let key: AgentSessionKey
        let title: String    // as dch has it, to be compared; `label` is drawn
        let folder: String
        /// nil: its Mac did not say it.
        let state: AgentState?
        let note: Note?
        /// Which conversation it was: another one under the same name is another session. Not for drawing.
        let claudeSessionID: String?
        /// Its agent is Codex, by the rule of the window's own question.
        let codex: Bool
        /// #3286: its Mac as it is drawn; nil for this one.
        var mac: String? = nil
        var name: String { key.name }
        /// The title as it may be drawn, it is outside text, with its Mac when that is another one.
        var label: String { mac.map { SessionTalkFar.label(title, $0) } ?? OutsideText.shown(title, max: SessionTalkAnswer.maxText) }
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
    /// #3286: "all", while there are sessions of other Macs too: those are not meant, and the card says so.
    let onlyHere: Bool
    /// One Enter sends a message to one session; several, "all" and every stop are asked again.
    let next: Step

    /// nil: nobody is left to get it, no visible word, or an order that sends nothing (open).
    /// #3669: `pipes`: the dch here takes the words on its stdin.
    /// `canStop`: the island's own rule; SessionTalkRunner.card gives the store's, which knows a dch shim too.
    init?(_ order: SessionTalkPhrase.Order, sessions all: [AgentSession], far: [SessionTalkFar] = [], text: String, id: UUID = UUID(),
          pipes: Bool = false, canStop: (AgentSession) -> Bool = AgentIsland.canStop) {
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
        enum One { case here(AgentSession), there(SessionTalkFar) }
        let found: [One]
        switch said {
        case .all: (found, missing, onlyHere) = (mine.map(One.here), [], !far.isEmpty)
        case .sessions(let keys):
            func one(_ key: AgentSessionKey) -> One? {
                key.remoteHost == nil ? mine.first { $0.key == key }.map(One.here) : far.first { $0.key == key }.map(One.there)
            }
            found = keys.compactMap(one)
            missing = keys.filter { one($0) == nil }
            onlyHere = false
        }
        guard !found.isEmpty else { return nil }
        let stop = action == .stop
        func target(_ s: AgentSession, able: Bool) -> Target {
            let note: Note? = !able ? .old : !AgentIsland.passable(s.name) ? .dashed : s.state == .blocked ? .waits
                : s.state == .working && !stop ? .queued : nil
            return Target(key: s.key, title: s.title, folder: OutsideText.shown(s.cwd, max: SessionTalkAnswer.maxText), state: s.state, note: note, claudeSessionID: s.claudeSessionID,
                          codex: AgentIsland.runsCodex(s, records: []))
        }
        func target(_ f: SessionTalkFar) -> Target {
            let r = f.row
            let note: Note? = f.why.map(Note.far) ?? (r.state == .blocked ? .waits : r.state == .working && !stop ? .queued : nil)
            return Target(key: f.key, title: r.title, folder: OutsideText.shown(r.cwd ?? "", max: SessionTalkAnswer.maxText), state: r.state,
                          note: note, claudeSessionID: f.mark, codex: r.agent == .codex, mac: f.mac)
        }
        var able: [Target] = [], not: [Target] = []
        for one in found {
            switch one {
            case .here(let s): if !stop || canStop(s) { able.append(target(s, able: true)) } else { not.append(target(s, able: false)) }
            case .there(let f): if f.why == nil { able.append(target(f)) } else { not.append(target(f)) }
            }
        }
        (targets, unable) = (able, not)
        let one = said != .all && found.count + missing.count == 1
        next = one && !stop ? .send : .ask
        if targets.allSatisfy({ $0.note == .dashed }) {
            refusal = able.isEmpty && not.contains { $0.mac != nil } ? Self.farText : stop ? Self.unableText : Self.dashedText
        } else if case .message(let words) = action {
            // The island's own two limits on what it gives to dch. dch refuses "!" with --all; "all" as names would pass it.
            refusal = words.utf8.count > AgentIsland.messageCap ? AgentIsland.messageTooLongText
                : AgentWindowDriver.isShell(words) && !one ? AgentIsland.messageShellGroupText
                : !pipes && able.contains { $0.mac != nil } && Self.wired(words) > Self.farCap ? Self.farLongText : nil
        } else {
            refusal = nil
        }
        (self.id, source) = (id, text)
    }

    static let unableText = "Nothing to stop here"
    static let dashedText = "Nobody here can get it"
    static let farText = "Nothing can go out now"
    /// #3286: dch sends another Mac a request of at most 64 KiB (its RF_CTRL_MAX), the words as JSON and the names in it.
    /// #3669: not for a dch here that sends the words on their own (DchSay); an older Mac there then says it is too old.
    static let farCap = 60 * 1024
    static let farLongText = "Message not sent: too long for a session of another Mac"

    /// The bytes of `words` in JSON, at most.
    static func wired(_ words: String) -> Int {
        words.utf8.reduce(0) { $0 + ($1 < 0x20 || $1 == 0x7f ? 6 : $1 == 0x22 || $1 == 0x5c ? 2 : 1) }
    }

    /// Those that go to dch when it is sent.
    var reached: [Target] { targets.filter { $0.note != .dashed } }

    /// "Send to dobby", "Stop 5 sessions".
    var headline: String {
        let who = reached.isEmpty && targets.isEmpty && unable.contains { $0.mac != nil } ? unable : reached
        return (action == .stop ? "Stop " : "Send to ") + (who.count == 1 ? who.map(\.label).joined() : Self.count(who.count)) + here
    }

    private var here: String { onlyHere ? " on this Mac" : "" }

    /// The second step's question, always with the number.
    var question: String {
        let n = reached.count, who = Self.count(n) + here + (n == 1 ? ", " + reached.map(\.label).joined() : "")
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
    /// #3286: of a session of another Mac its list says even less (SessionTalkFar.mark).
    func check(now all: [AgentSession], far: [SessionTalkFar] = []) -> (same: [Target], left: [Left]) {
        var same: [Target] = [], left: [Left] = []
        for t in targets {
            if t.mac != nil {
                guard let f = far.first(where: { $0.key == t.key }) else { left.append(Left(target: t, why: .gone)); continue }
                if f.row.title == t.title, f.mark == t.claudeSessionID { same.append(t) } else { left.append(Left(target: t, why: .changed)) }
            } else if let s = all.first(where: { $0.key == t.key }) {
                if s.title == t.title, s.claudeSessionID == t.claudeSessionID { same.append(t) } else { left.append(Left(target: t, why: .changed)) }
            } else {
                left.append(Left(target: t, why: .gone))
            }
        }
        return (same, left)
    }
}
