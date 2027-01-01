import Combine
import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #2874: one card on its way: a row for each of its sessions, in dch's words. It lives as long as its calls do, whether
/// or not a view still shows it.
@MainActor
final class SessionTalkRun: ObservableObject, Identifiable {

    enum State: Equatable, Sendable {
        case running
        case ok, skipped, failed   // dch's result
        case unconfirmed           // dch said nothing of it: it may have gone out, so it is never tried again
        case notSent               // Prosper did not ask dch, or another Mac took no such call (#3286)
    }

    struct Row: Equatable, Sendable {
        let key: AgentSessionKey
        let title: String
        var state: State
        var text: String
        /// dch's own code and words; nil or "" when it gave none.
        var reason: String?
        var detail: String?
    }

    @Published fileprivate(set) var rows: [Row]
    var finished: Bool { !rows.contains { $0.state == .running } }

    static let unconfirmedText = "Not confirmed, look at it"
    static let goneText = "Ended, nothing sent"
    static let changedText = "Changed since you asked, nothing sent"

    init(rows: [Row]) { self.rows = rows }

    fileprivate func set(_ key: AgentSessionKey, _ change: (inout Row) -> Void) {
        guard let i = rows.firstIndex(where: { $0.key == key }) else { return }
        var row = rows[i]
        change(&row)
        if row != rows[i] { rows[i] = row }
    }

    /// One output line as it comes: a step, or a session's result. A session the call did not name has no row to change.
    fileprivate func line(_ line: String, dir: String, names: Set<String>, _ verb: AgentIsland.Verb) {
        guard let o = AgentIsland.jsonLine(line), names.contains(o.name) else { return }
        set(AgentSessionKey(dir: dir, name: o.name)) { row in
            if o.isFinal {
                Self.apply(o, verb, to: &row)
            } else if row.state == .running, let step = AgentIsland.phaseText(o) {
                row.text = step
            }
        }
    }

    /// The call ended: each of its names by its last result.
    func done(_ r: DchActionResult, dir: String, names: [String], _ verb: AgentIsland.Verb, mac: String? = nil) {
        for name in names {
            set(AgentSessionKey(dir: dir, name: name)) { row in
                if verb == .stop, AgentIsland.killedHere(r, name) {   // the person's End cut through this Stop; a Message it cut did not arrive
                    (row.state, row.text, row.reason, row.detail) = (.ok, AgentIsland.killedText, nil, nil)
                } else if let o = r.json.last(where: { $0.name == name && $0.isFinal }) {
                    Self.apply(o, verb, to: &row)
                } else if let mac {
                    (row.state, row.text) = Self.unheard(r, verb, mac: mac)
                    (row.reason, row.detail) = (nil, r.dchLine.map(Self.shown))
                } else {
                    (row.state, row.text, row.reason, row.detail) = (.unconfirmed, Self.unconfirmedText, nil, r.dchLine.map(Self.shown))
                }
            }
        }
    }

    private static func apply(_ o: DchJSONLine, _ verb: AgentIsland.Verb, to row: inout Row) {
        let state: State = o.result == "ok" ? .ok : o.result == "skipped" ? .skipped : o.failed ? .failed : .unconfirmed
        row.state = state
        row.text = state == .unconfirmed ? unconfirmedText : shown(AgentIsland.finalText(o, verb))
        (row.reason, row.detail) = (o.reason, o.detail.map(shown))
    }

    nonisolated private static func shown(_ s: String) -> String { OutsideText.shown(s, max: 300) }
}

/// #2874: does what a card says through dch: one `--say` or `--stop` per socket folder with exactly the card's names, on
/// the runner the island's own Message and Stop use. dch types, queues, skips and gives the reasons.
/// #3286: for a session of another Mac the same words after `--host H`: one `--stop` for each Mac, and one `--say` for each
/// session, as dch takes a single name there (rframe.c ctl_argv, "takes one session name").
/// Nothing here logs, and nothing goes to ctl's change log: the words go to dch on its stdin (#3669), an older dch gets them as an argument.
@MainActor
final class SessionTalkRunner {
    static let shared = SessionTalkRunner()

    enum Answer {
        case started(SessionTalkRun)
        case already            // this card went out before
        case askFirst           // the second step was not taken
        case refused(String)    // nothing was asked of dch, and why
    }

    private let controller: @MainActor () -> AgentIslandController
    private var sent: Set<UUID> = []

    init(controller: @escaping @MainActor () -> AgentIslandController = { .shared }) { self.controller = controller }

    /// The sessions as dch's last list has them (the collapsed island's store may be older, #2866); nil while the island is off.
    var sessions: [AgentSession]? {
        let c = controller()
        return c.store.map { c.deferred ?? $0.sessions }
    }

    var hasIsland: Bool { controller().store != nil }

    /// #3286: those of other Macs, from the list the island follows and nothing else: nothing is asked here. None while the
    /// island or the person's switch for them is off.
    var far: [SessionTalkFar] {
        let c = controller()
        guard let store = c.store, EngineSettings.current.agentIslandOtherMacs else { return [] }
        return SessionTalkFar.all(c.remotes.remoteSessions, counted: c.remotes.speaks) { store.farCall($0) }
    }

    /// A question's answer from those sessions; the island off is an answer too.
    func answer(_ question: SessionTalkPhrase.Question, now: TimeInterval = Date().timeIntervalSince1970) -> SessionTalkAnswer {
        guard let sessions else { return SessionTalkAnswer(summary: ControlSessions.islandOff) }
        return SessionTalkAnswer.make(question, sessions: sessions, far: far, now: now)
    }

    /// The card of an order over the sessions now; who can be stopped is the island's own rule. nil: nobody, or the island is off.
    func card(_ order: SessionTalkPhrase.Order, text: String) -> SessionTalkCard? {
        guard let store = controller().store, let sessions else { return nil }
        return SessionTalkCard(order, sessions: sessions, far: far, text: text, pipes: store.pipesSay, canStop: { store.canStop($0) })
    }

    /// `confirmed`: the person took the second step.
    func send(_ card: SessionTalkCard, confirmed: Bool = false) -> Answer {
        guard !sent.contains(card.id) else { return .already }
        let c = controller()
        guard let store = c.store, let now = sessions else { return .refused(ControlSessions.islandOff) }
        if let why = card.refusal { return .refused(why) }
        guard card.next == .send || confirmed else { return .askFirst }
        let verb: AgentIsland.Verb = card.action == .stop ? .stop : .message
        let gate = verb == .stop ? store.stopGate : store.verbGate("say")
        // What this Mac's dch and masters can do says nothing of a card with sessions of other Macs only.
        let anyHere = card.targets.contains { $0.mac == nil }
        if anyHere, !gate.isOK {
            let what = store.shim == nil ? "" : verb == .stop ? "stop " : "say "
            return .refused("Controls \(what)\(gate.refusal ?? "")")
        }
        sent.insert(card.id)

        let there = far
        let checked = card.check(now: now, far: there)
        let calls = Dictionary(there.map { ($0.key, $0.call) }, uniquingKeysWith: { a, _ in a })
        let running = verb == .stop ? AgentIsland.stoppingText : AgentIsland.sendingText
        func whyNot(_ t: SessionTalkCard.Target) -> String? {
            if let left = checked.left.first(where: { $0.target.key == t.key }) {
                guard let mac = t.mac, left.why == .gone else { return left.why == .gone ? SessionTalkRun.goneText : SessionTalkRun.changedText }
                return "No longer listed on \(mac), nothing sent"
            }
            if t.mac != nil {
                guard case .failure(let why)? = calls[t.key] else { return nil }
                return SessionTalkCard.Note.far(why.words).text(stop: verb == .stop)
            }
            if !AgentIsland.passable(t.name) { return SessionTalkCard.Note.dashed.text(stop: verb == .stop) }
            // Asked again: a card can be made without the store's rule.
            if verb == .stop, let s = now.first(where: { $0.key == t.key }), !store.canStop(s) { return SessionTalkCard.Note.old.text(stop: true) }
            return nil
        }
        let run = SessionTalkRun(rows: card.targets.map { t in
            let not = whyNot(t)
            return .init(key: t.key, title: card.resultTitle(t), state: not == nil ? .running : .notSent, text: not ?? running)
        })
        let macs = Dictionary(card.targets.compactMap { t in t.mac.map { (t.key.dir, $0) } }, uniquingKeysWith: { a, _ in a })
        let byDir = Dictionary(grouping: checked.same.filter { whyNot($0) == nil }.map(\.key), by: \.dir)
        for (dir, keys) in byDir.sorted(by: { $0.key < $1.key }) {
            if let mac = macs[dir] {
                let asked = keys.compactMap { try? calls[$0]?.get() }   // each checked just above (whyNot)
                for job in verb == .message ? asked.map({ [$0] }) : [asked] {
                    guard let first = job.first else { continue }
                    start(run, dir: dir, names: job.map(\.name), verb, card, dch: first.dch, shim: nil, far: (first.host, mac), c)
                }
                continue
            }
            guard case .ok(let dch) = gate else { continue }   // refused above
            // A dch shim's say takes one name (DchShimBackend.actArgs), as in the island's Message all.
            for job in store.shim != nil && verb == .message ? keys.map({ [$0] }) : [keys] {
                start(run, dir: dir, names: job.map(\.name), verb, card, dch: dch, shim: store.shim, c)
            }
        }
        return .started(run)
    }

    /// The longest silence, as the island gives its own Stop and Message.
    static func bound(_ verb: AgentIsland.Verb) -> TimeInterval {
        verb == .stop ? DchActionRunner.restartBound : DchActionRunner.messageBound
    }

    /// `far`: the host as dch knows it, and its Mac as drawn; `dir` is then "@" + host, the key of the window's own calls on it.
    private func start(_ run: SessionTalkRun, dir: String, names: [String], _ verb: AgentIsland.Verb, _ card: SessionTalkCard,
                       dch: String, shim: DchShimBackend?, far: (host: String, mac: String)? = nil, _ c: AgentIslandController) {
        var args: [String]?
        switch card.action {
        case .stop: args = AgentIsland.stopArgs(names)
        case .message(let words): args = AgentIsland.messageArgs(names, words)
        }
        if let shim { args = args.flatMap { shim.actArgs($0) } }
        if let far { args = args.map { ["--host", far.host] + $0 } }
        // One session's call holds that session alone; several hold their folder, as Message all and Stop all do.
        let key = AgentSessionKey(dir: dir, name: names.count == 1 ? names[0] : ""), asked = Set(names), env = c.controlEnv
        let shimmed = shim != nil, stop = verb == .stop, mac = far?.mac
        let socketDir = far == nil ? dir : DchCommand.defaultSocketDir, bound = Self.bound(verb) + (far == nil ? 0 : AgentRemoteActions.linkSlack)
        let started = args.map { args in
            c.runner.start(key, rows: names, path: dch, args: args,
                           bound: bound, yields: stop,
                           env: { env(socketDir) },
                           onLine: { line in DispatchQueue.main.async { MainActor.assumeIsolated { run.line(line, dir: dir, names: asked, verb) } } },
                           done: { [weak c] r in
                               DispatchQueue.main.async {
                                   MainActor.assumeIsolated {
                                       run.done(shimmed ? DchShimBackend.normalized(r, kill: nil) : r, dir: dir, names: names, verb, mac: mac)
                                       if mac != nil {
                                           if stop { c?.remotes.askAgain(history: true) }
                                           return
                                       }
                                       if stop { c?.refreshHistory() }   // nothing while the island is off
                                   }
                               }
                           })
        } ?? false
        guard !started else { return }
        for name in names {
            run.set(AgentSessionKey(dir: dir, name: name)) {
                ($0.state, $0.text) = (.notSent, stop ? AgentIsland.stopBusyText : AgentIsland.messageBusyText)
            }
        }
    }
}
