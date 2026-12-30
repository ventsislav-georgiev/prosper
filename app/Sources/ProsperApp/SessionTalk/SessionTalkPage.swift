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
    /// #3286: this text was put to the person as a choice with another Mac in it. From then on nobody is taken unpicked, also
    /// when only one is left: the one they meant may be the one that went.
    private var asked = false

    var rows: [Row] { sections.flatMap(\.rows) }

    static let nobodyText = "No Claude or Codex session to talk to"
    static let noWordsText = "No words to send"
    static let notUnderstoodText = "I did not understand"
    static let examples = ["What waits on me", "What is running", "What failed"]

    // MARK: Making

    @MainActor
    static func make(_ text: String, runner: SessionTalkRunner, now: TimeInterval = Date().timeIntervalSince1970) -> SessionTalkPage {
        make(text, heard: [], picked: nil, asked: false, runner, now)
    }

    /// The same text and picks over the sessions as they are now. A card for the same ones stays that card.
    @MainActor
    func again(runner: SessionTalkRunner, now: TimeInterval = Date().timeIntervalSince1970) -> SessionTalkPage {
        var next = Self.make(text, heard: heard, picked: picked, asked: asked, runner, now)
        next.card = next.card?.continuing(card)
        return next
    }

    /// The page after a pick; self for a row that is no pick.
    @MainActor
    func after(_ act: Act, runner: SessionTalkRunner, now: TimeInterval = Date().timeIntervalSince1970) -> SessionTalkPage {
        switch act {
        case .open: self
        case .order(let order): Self.make(text, heard: heard, picked: order, asked: asked, runner, now)
        case .heard(let key, let said):
            // The name as it was said becomes one more name of that session, and the sentence is read again.
            Self.make(text, heard: heard + [.init(key: key, name: said, title: said)], picked: nil, asked: asked, runner, now)
        }
    }

    @MainActor
    private static func make(_ text: String, heard: [SessionTalkPhrase.Name], picked: SessionTalkPhrase.Order?, asked: Bool,
                             _ runner: SessionTalkRunner, _ now: TimeInterval) -> SessionTalkPage {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Agent Island off: the one line says it, whatever was asked.
        guard let here = runner.sessions else {
            var page = Self.page(runner.answer(.waiting, now: now), text)
            page.footer = SessionTalkRunner.otherMacsOffText
            return page
        }
        let sessions = Listed(here: here, far: runner.far)
        let names = SessionTalkAnswer.names(here) + sessions.far.map(\.name)
        let live = heard.filter { h in names.contains { $0.key == h.key } }
        var page: SessionTalkPage, asked = asked
        func choice(_ orders: [SessionTalkPhrase.Order]) -> SessionTalkPage {
            SessionTalkPage(text: text, summary: "Which one do you mean?",
                            sections: [Section(rows: orders.map { row($0, sessions, now, among: orders) })])
        }
        switch SessionTalkPhrase.read(text, names: names + live) {
        case .answer(let question): page = Self.page(runner.answer(question, now: now), text)
        case .order(let order):
            let one = once(order)
            page = asked && picked != one ? choice([one]) : Self.page(one, text, sessions, runner, now)
        case .pick(let all):
            let orders = all.map(once)
            if let picked, orders.contains(picked) {
                page = Self.page(picked, text, sessions, runner, now)
            } else {
                page = choice(orders)
                asked = asked || orders.contains(where: isFar)
            }
        case .noSession(let said, let near):
            page = SessionTalkPage(text: text, summary: "No session called \u{201C}\(shown(said))\u{201D}")
            let rows = near.compactMap { row(.heard($0, said: said), $0, sessions, now) }
            if !rows.isEmpty { page.sections = [Section(title: "Did you mean", rows: rows)] }
            if runner.farOff { page.footer = SessionTalkRunner.otherMacsOffText }
        case .notUnderstood:
            page = SessionTalkPage(text: text, summary: notUnderstoodText, notes: examples.map { "\u{201C}\($0)\u{201D}" })
        }
        (page.heard, page.picked, page.asked) = (live, picked, asked)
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
    private static func page(_ order: SessionTalkPhrase.Order, _ text: String, _ sessions: Listed,
                             _ runner: SessionTalkRunner, _ now: TimeInterval) -> SessionTalkPage {
        if case .open(let key) = order, let row = Self.row(.open(key), key, sessions, now) {
            return SessionTalkPage(text: text, summary: "Open in Agent Sessions",
                                   sections: [Section(rows: [row])], selectsFirst: true, opens: key)
        }
        let card = runner.card(order, text: text)
        let nobody = SessionTalkAnswer.sessions(sessions.here).isEmpty && (sessions.far.isEmpty || keys(order).isEmpty)
        let why = !nobody ? noWordsText : sessions.far.isEmpty ? nobodyText : nobodyText + " on this Mac"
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

    /// #3286: who is listed now, on this Mac and on others; they stay apart up to the words on screen.
    private struct Listed {
        let here: [AgentSession]
        let far: [SessionTalkFar]

        func title(_ key: AgentSessionKey) -> String {
            far.first { $0.key == key }?.label ?? SessionTalkPage.shown(here.first { $0.key == key }?.title ?? key.name)
        }
    }

    private static func row(_ act: Act, _ key: AgentSessionKey, _ all: Listed, _ now: TimeInterval) -> Row? {
        if let s = all.here.first(where: { $0.key == key }) { return row(act, s, now) }
        guard let f = all.far.first(where: { $0.key == key }) else { return nil }
        let at = f.quiet ? 0 : f.row.activity ?? 0
        return Row(act: act, title: f.label,
                   text: [f.quiet ? quietText : "", shown(f.row.name), shown(f.row.cwd ?? "")].filter { !$0.isEmpty }.joined(separator: " \u{B7} "),
                   age: at > 0 ? AgentIsland.ago(AgentIsland.age(now - at)) ?? "" : "")
    }

    static let quietText = "its Mac does not answer now, an earlier list"

    /// One session to pick: its title, dch name, folder and the age of its last output.
    private static func row(_ act: Act, _ s: AgentSession, _ now: TimeInterval) -> Row {
        Row(act: act, title: shown(s.title), text: [shown(s.name), shown(s.cwd)].filter { !$0.isEmpty }.joined(separator: " \u{B7} "),
            age: s.activity > 0 ? AgentIsland.ago(AgentIsland.age(now - s.activity)) ?? "" : "", old: !s.fresh)
    }

    /// One reading to pick. The words are said too: two readings can differ in them alone.
    /// #3286: with a session of another Mac among them, one of this Mac says so.
    private static func row(_ order: SessionTalkPhrase.Order, _ sessions: Listed, _ now: TimeInterval, among all: [SessionTalkPhrase.Order]) -> Row {
        let keys = Self.keys(order)
        let mixed = all.contains(where: isFar) && !isFar(order)
        guard keys.count == 1, let key = keys.first, var row = Self.row(.order(order), key, sessions, now) else {
            return Row(act: .order(order), title: who(order, sessions) + (mixed && !keys.isEmpty ? " on this Mac" : ""), text: words(order) ?? "")
        }
        if mixed { row.text = "On this Mac \u{B7} " + row.text }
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

    private static func isFar(_ order: SessionTalkPhrase.Order) -> Bool { keys(order).contains { $0.remoteHost != nil } }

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

    private static func who(_ order: SessionTalkPhrase.Order, _ sessions: Listed) -> String {
        let keys = Self.keys(order)
        guard !keys.isEmpty else { return sessions.far.isEmpty ? "all sessions" : "all sessions on this Mac" }
        return shown(keys.map(sessions.title).joined(separator: ", "))
    }

    private static func said(_ order: SessionTalkPhrase.Order, _ sessions: Listed) -> String {
        let who = Self.who(order, sessions)
        return Self.words(order).map { "Tell \(who): \u{201C}\($0)\u{201D}" } ?? "Stop \(who)"
    }
}

extension RunnerMode {
    /// #2884: the launcher speaks to the agent sessions.
    var isSessions: Bool { if case .ext(CommandRouterCore.sessionsCommandID, _, _, _) = self { true } else { false } }
}
