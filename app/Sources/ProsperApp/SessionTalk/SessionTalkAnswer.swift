import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #2874: the answer to a question said to all sessions ("what waits on me"), from what dch's list says of each: its state,
/// state_reason, program_status and questions. Pure: nothing is asked, inferred from a screen, or logged here.
struct SessionTalkAnswer: Equatable, Sendable {

    enum Kind: Equatable, Sendable {
        case waiting, asked, errors, finished, running   // asked: an open question of a session that did not stop for it
    }

    struct Row: Equatable, Sendable {
        let key: AgentSessionKey
        let title: String, name: String
        /// What a blocked program needs, in a word; nil when dch did not say.
        let word: String?
        /// Outside text on one line: drawn, never parsed.
        let text: String
        /// "4m" since the program's report, or "last output 4m ago", which is another fact; "" when neither is known.
        let age: String
        let questions: Int
        /// dch did not answer the last list: the row is an earlier one.
        let old: Bool
    }

    struct Group: Equatable, Sendable {
        let kind: Kind
        let rows: [Row]
    }

    let summary: String
    var groups: [Group] = []
    var footer: String?

    static let maxText = 160
    static let oldText = "dch did not answer, may be old"
    static let noSessionsText = "No Claude or Codex sessions"
    /// Of another Mac only when its list has none (#3286).
    static let otherMacsText = "Other Macs are not included"

    /// Who can be spoken to: a local session that runs Claude or Codex, not a Text Viewer edit session, not a block a session
    /// opened. `agent` nil is a dch that does not say it: then a Claude conversation id tells.
    static func sessions(_ all: [AgentSession]) -> [AgentSession] {
        all.filter { s in
            s.key.remoteHost == nil && s.block == nil && !TerminalEditor.isEditSession(s.name)
                && (s.agent.map { $0 == "claude" || $0 == "codex" } ?? (s.claudeSessionID?.isEmpty == false))
        }
    }

    /// What SessionTalkPhrase.read matches a said name against.
    static func names(_ all: [AgentSession]) -> [SessionTalkPhrase.Name] {
        sessions(all).map { .init(key: $0.key, name: $0.name, title: $0.title) }
    }

    /// The rows keep the list's order.
    static func make(_ question: SessionTalkPhrase.Question, sessions all: [AgentSession], far: [SessionTalkFar] = [],
                     now: TimeInterval) -> SessionTalkAnswer {
        let mine = sessions(all) + far.compactMap(\.session)
        let footer = far.isEmpty ? question == .waiting ? otherMacsText : nil : quietText(far)
        let macs = Dictionary(far.map { ($0.key, $0.mac) }, uniquingKeysWith: { a, _ in a })
        guard !mine.isEmpty else { return SessionTalkAnswer(summary: noSessionsText, footer: footer) }
        var by: [Kind: [AgentSession]] = [:], idle = 0
        for s in mine {
            if let its = kindOf(s) { by[its, default: []].append(s) } else { idle += 1 }
        }
        func count(_ kind: Kind) -> Int { by[kind]?.count ?? 0 }
        func group(_ kind: Kind) -> Group? { by[kind].map { Group(kind: kind, rows: $0.map { row($0, kind, macs[$0.key], now: now) }) } }

        let waits = count(.waiting) == 0 ? "Nothing waits on you" : count(.waiting) == 1 ? "1 waits on you" : "\(count(.waiting)) wait on you"
        let errors = count(.errors) == 0 ? nil : count(.errors) == 1 ? "1 error" : "\(count(.errors)) errors"
        let finished = count(.finished) == 0 ? nil : "\(count(.finished)) finished"
        func line(_ parts: [String?]) -> String { parts.compactMap { $0 }.joined(separator: " · ") }

        switch question {
        case .waiting:
            // Each count is capped at decode (DchListRow.maxQuestions): the sum cannot overflow.
            let open = mine.reduce(0) { $0 + max(0, $1.questions ?? 0) }
            let asked = mine.filter { ($0.questions ?? 0) > 0 && [nil, .running].contains(kindOf($0)) }
            let askedRows = asked.isEmpty ? nil : Group(kind: .asked, rows: asked.map { row($0, .asked, macs[$0.key], now: now) })
            return SessionTalkAnswer(summary: line([waits, errors, finished, questionsText(open)]),
                                     groups: [group(.waiting), askedRows, group(.errors), group(.finished)].compactMap { $0 },
                                     footer: footer)
        case .errors:
            return SessionTalkAnswer(summary: errors ?? "No errors", groups: [group(.errors)].compactMap { $0 }, footer: footer)
        case .finished:
            return SessionTalkAnswer(summary: finished ?? "Nothing finished", groups: [group(.finished)].compactMap { $0 }, footer: footer)
        case .running:
            let working = count(.running) == 0 ? "Nothing is working" : "\(count(.running)) working"
            return SessionTalkAnswer(summary: line([working, count(.waiting) == 0 ? nil : waits, errors, finished,
                                                    idle == 0 ? nil : "\(idle) idle, no details"]),
                                     groups: [group(.running)].compactMap { $0 }, footer: footer)
        }
    }

    /// #3286: the Macs whose sessions are not in the answer, as nothing is known of them now.
    static func quietText(_ far: [SessionTalkFar]) -> String? {
        let macs = Set(far.filter(\.quiet).map(\.mac)).sorted()
        return macs.isEmpty ? nil : "\(macs.joined(separator: ", ")) \(macs.count == 1 ? "does" : "do") not answer now and \(macs.count == 1 ? "is" : "are") not included"
    }

    /// "+2 open questions", nil for none.
    static func questionsText(_ n: Int) -> String? { n <= 0 ? nil : n == 1 ? "+1 open question" : "+\(n) open questions" }

    /// dch's state decides; the program's own report only tells an idle one's error and end apart, as it may outlive its
    /// program (a killed one keeps its last). nil: idle, no details.
    private static func kindOf(_ s: AgentSession) -> Kind? {
        switch s.state {
        case .blocked: .waiting
        case .working: .running
        case .done: .finished
        case .idle: s.programStatus?.state == .error ? .errors : s.programStatus?.state == .done ? .finished : nil
        }
    }

    private static func row(_ s: AgentSession, _ kind: Kind, _ mac: String?, now: TimeInterval) -> Row {
        let wants: DchListRow.ProgramStatus.State? = switch kind {
        case .waiting: .blocked
        case .errors: .error
        case .finished: .done
        case .running, .asked: nil
        }
        // A report of another state is an old one.
        let report = s.programStatus.flatMap { wants != nil && $0.state == wants ? $0 : nil }
        let word: String? = switch report?.kind {
        case .permission: "permission"
        case .question: "question"
        case .auth: "sign-in"
        case .unknown, nil: nil
        }
        // dch 1.319.0: one of these words for a turn that is over while something it started still runs.
        let still: String? = switch s.state == .idle ? s.stateReason : nil {
        case "shell": "A command still runs in the background"
        case "agent": "A subagent still runs in the background"
        case "monitor": "A monitor still runs in the background"
        default: nil
        }
        let said = still == nil ? s.stateReason ?? report?.msg : report?.msg ?? still
        let text = said ?? (kind == .waiting ? s.state.label : kind == .errors ? "Error" : "")
        let age: String
        if let since = report?.since {
            age = AgentIsland.age(now - TimeInterval(since))   // a time in the future reads "now"
        } else {
            age = s.activity > 0 ? AgentIsland.ago(AgentIsland.age(now - s.activity)).map { "last output \($0)" } ?? "" : ""
        }
        return Row(key: s.key, title: mac.map { SessionTalkFar.label(s.title, $0) } ?? OutsideText.shown(s.title, max: maxText), name: OutsideText.shown(s.name, max: maxText),
                   word: word, text: OutsideText.shown(text, max: maxText), age: age, questions: max(0, s.questions ?? 0), old: !s.fresh)
    }
}
