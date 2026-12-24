import Foundation
import ProsperCore
import ProsperDCH
import ProsperEngineKernel

/// #2884: what the launcher's Sessions mode shows for one text: an answer, a list to pick from, or what was understood.
/// Made from dch's last list and nothing else: making one asks, sends and stops nothing, as it is made after every pause
/// in typing. It holds the words of sessions, so it is never logged, and goes when the launcher closes.
struct SessionTalkPage: Equatable, Sendable {

    /// What Enter or a click on a row does. No row sends or stops anything: a card does (SessionTalkDesk).
    enum Act: Equatable, Sendable {
        case open(AgentSessionKey)                      // its row in Agent Sessions
        case order(SessionTalkPhrase.Order)             // this reading was meant
        case heard(AgentSessionKey, said: String)       // this session was meant by a name nobody has
    }

    struct Row: Equatable, Sendable {
        let act: Act
        let title: String
        var word: String?
        /// Outside text on one line: drawn, never parsed.
        var text = ""
        var age = ""
        var old = false

        /// The whole row as VoiceOver reads it.
        var spoken: String {
            [title, word ?? "", text, age, old ? SessionTalkAnswer.oldText : ""].filter { !$0.isEmpty }.joined(separator: ", ")
        }
    }

    struct Section: Equatable, Sendable {
        var title: String?
        let rows: [Row]
    }

    /// The field's text it was made from, without the spaces around it: Enter counts only while the field still says this.
    let text: String
    let summary: String
    var sections: [Section] = []
    /// Lines under the summary that are no rows.
    var notes: [String] = []
    var footer: String?
    /// A message or a stop as it was understood.
    var order: SessionTalkPhrase.Order?
    /// What of it can be sent (#2885); nil when there is nobody to get it. Only SessionTalkDesk sends it.
    var card: SessionTalkCard?
    /// The first row is selected. Never in a list to pick from: Enter must not choose who is meant.
    var selectsFirst = false
    /// The sentence was "open NAME" and this is the one.
    var opens: AgentSessionKey?

    /// What the person picked for this text: the sessions meant by an unknown name, and the reading.
    private var heard: [SessionTalkPhrase.Name] = []
    private var picked: SessionTalkPhrase.Order?

    var rows: [Row] { sections.flatMap(\.rows) }

    static let nobodyText = "No Claude or Codex session to talk to"
    static let noWordsText = "No words to send"
    static let notUnderstoodText = "I did not understand"
    static let examples = ["What waits on me", "What is running", "What failed"]

    // MARK: Making

    @MainActor
    static func make(_ text: String, runner: SessionTalkRunner, now: TimeInterval = Date().timeIntervalSince1970) -> SessionTalkPage {
        make(text, heard: [], picked: nil, runner, now)
    }

    /// The same text and picks over the sessions as they are now. A card for the same ones stays that card.
    @MainActor
    func again(runner: SessionTalkRunner, now: TimeInterval = Date().timeIntervalSince1970) -> SessionTalkPage {
        var next = Self.make(text, heard: heard, picked: picked, runner, now)
        next.card = next.card?.continuing(card)
        return next
    }

    /// The page after a pick; self for a row that is no pick.
    @MainActor
    func after(_ act: Act, runner: SessionTalkRunner, now: TimeInterval = Date().timeIntervalSince1970) -> SessionTalkPage {
        switch act {
        case .open: self
        case .order(let order): Self.make(text, heard: heard, picked: order, runner, now)
        case .heard(let key, let said):
            // The name as it was said becomes one more name of that session, and the sentence is read again.
            Self.make(text, heard: heard + [.init(key: key, name: said, title: said)], picked: nil, runner, now)
        }
    }

    @MainActor
    private static func make(_ text: String, heard: [SessionTalkPhrase.Name], picked: SessionTalkPhrase.Order?,
                             _ runner: SessionTalkRunner, _ now: TimeInterval) -> SessionTalkPage {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Agent Island off: the one line says it, whatever was asked.
        guard let sessions = runner.sessions else { return Self.page(runner.answer(.waiting, now: now), text) }
        let names = SessionTalkAnswer.names(sessions)
        let live = heard.filter { h in names.contains { $0.key == h.key } }
        var page: SessionTalkPage
        switch SessionTalkPhrase.read(text, names: names + live) {
        case .answer(let question): page = Self.page(runner.answer(question, now: now), text)
        case .order(let order): page = Self.page(once(order), text, sessions, runner, now)
        case .pick(let all):
            let orders = all.map(once)
            if let picked, orders.contains(picked) {
                page = Self.page(picked, text, sessions, runner, now)
            } else {
                page = SessionTalkPage(text: text, summary: "Which one do you mean?",
                                       sections: [Section(rows: orders.map { row($0, sessions, now) })])
            }
        case .noSession(let said, let near):
            page = SessionTalkPage(text: text, summary: "No session called \u{201C}\(shown(said))\u{201D}")
            let rows = near.compactMap { key in sessions.first { $0.key == key } }.map { row(.heard($0.key, said: said), $0, now) }
            if !rows.isEmpty { page.sections = [Section(title: "Did you mean", rows: rows)] }
        case .notUnderstood:
            page = SessionTalkPage(text: text, summary: notUnderstoodText, notes: examples.map { "\u{201C}\($0)\u{201D}" })
        }
        (page.heard, page.picked) = (live, picked)
        return page
    }

    private static func page(_ answer: SessionTalkAnswer, _ text: String) -> SessionTalkPage {
        SessionTalkPage(text: text, summary: answer.summary, sections: answer.groups.map { group in
            Section(title: title(group.kind), rows: group.rows.map { r in
                let asked = group.kind == .waiting || group.kind == .asked ? SessionTalkAnswer.questionsText(r.questions) : nil
                return Row(act: .open(r.key), title: r.title, word: r.word,
                           text: [r.text, asked ?? ""].filter { !$0.isEmpty }.joined(separator: " \u{B7} "), age: r.age, old: r.old)
            })
        }, footer: answer.footer, selectsFirst: true)
    }

    @MainActor
    private static func page(_ order: SessionTalkPhrase.Order, _ text: String, _ sessions: [AgentSession],
                             _ runner: SessionTalkRunner, _ now: TimeInterval) -> SessionTalkPage {
        if case .open(let key) = order, let s = sessions.first(where: { $0.key == key }) {
            return SessionTalkPage(text: text, summary: "Open in Agent Sessions",
                                   sections: [Section(rows: [row(.open(key), s, now)])], selectsFirst: true, opens: key)
        }
        let card = runner.card(order, text: text)
        let why = SessionTalkAnswer.sessions(sessions).isEmpty ? nobodyText : noWordsText
        return SessionTalkPage(text: text, summary: said(order, sessions), notes: card == nil ? [why] : [], order: order, card: card)
    }

    static func title(_ kind: SessionTalkAnswer.Kind) -> String {
        switch kind {
        case .waiting: "Waiting"
        case .asked: "Asked, still working"
        case .errors: "Errors"
        case .finished: "Finished"
        case .running: "Working"
        }
    }

    // MARK: Rows

    private static func shown(_ s: String) -> String { OutsideText.shown(s, max: SessionTalkAnswer.maxText) }

    /// One session to pick: its title, dch name, folder and the age of its last output.
    private static func row(_ act: Act, _ s: AgentSession, _ now: TimeInterval) -> Row {
        Row(act: act, title: shown(s.title), text: [shown(s.name), shown(s.cwd)].filter { !$0.isEmpty }.joined(separator: " \u{B7} "),
            age: s.activity > 0 ? AgentIsland.ago(AgentIsland.age(now - s.activity)) ?? "" : "", old: !s.fresh)
    }

    /// One reading to pick. The words are said too: two readings can differ in them alone.
    private static func row(_ order: SessionTalkPhrase.Order, _ sessions: [AgentSession], _ now: TimeInterval) -> Row {
        let keys = Self.keys(order)
        guard keys.count == 1, let s = sessions.first(where: { $0.key == keys.first }) else {
            return Row(act: .order(order), title: who(order, sessions), text: words(order) ?? "")
        }
        var row = Self.row(.order(order), s, now)
        if let words = Self.words(order) { row.text += " \u{B7} \u{201C}\(words)\u{201D}" }
        return row
    }

    private static func keys(_ order: SessionTalkPhrase.Order) -> [AgentSessionKey] {
        switch order {
        case .open(let key): [key]
        case .stop(.sessions(let keys)), .message(.sessions(let keys), _): keys
        case .stop(.all), .message(.all, _): []
        }
    }

    /// Each session once: a picked name can be one that was also said.
    private static func once(_ order: SessionTalkPhrase.Order) -> SessionTalkPhrase.Order {
        var seen = Set<AgentSessionKey>()
        let keys = Self.keys(order).filter { seen.insert($0).inserted }
        switch order {
        case .stop(.sessions): return .stop(.sessions(keys))
        case .message(.sessions, let words): return .message(.sessions(keys), words: words)
        default: return order
        }
    }

    private static func words(_ order: SessionTalkPhrase.Order) -> String? {
        if case .message(_, let words) = order { shown(words) } else { nil }
    }

    private static func who(_ order: SessionTalkPhrase.Order, _ sessions: [AgentSession]) -> String {
        let keys = Self.keys(order)
        guard !keys.isEmpty else { return "all sessions" }
        return shown(keys.map { key in shown(sessions.first { $0.key == key }?.title ?? key.name) }.joined(separator: ", "))
    }

    private static func said(_ order: SessionTalkPhrase.Order, _ sessions: [AgentSession]) -> String {
        let who = Self.who(order, sessions)
        return Self.words(order).map { "Tell \(who): \u{201C}\($0)\u{201D}" } ?? "Stop \(who)"
    }
}

extension RunnerMode {
    /// #2884: the launcher speaks to the agent sessions.
    var isSessions: Bool { if case .ext(CommandRouterCore.sessionsCommandID, _, _, _) = self { true } else { false } }
}
