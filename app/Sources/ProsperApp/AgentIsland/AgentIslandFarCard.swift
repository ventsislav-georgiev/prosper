import Foundation
import ProsperDCH
import ProsperEngineKernel

// #3285: the question of a session of another Mac, read and answered from its row's card. Only a person's click or key on
// the card types: Always allow stays with the Mac that runs the session (OQ-2837), and nothing here reads that setting.
// Every call is `dch --host H …`, so a session of this Mac with the same name is never read or typed into.

/// What the island shows of them, by the far key (AgentSidebar.key): never in the store's `cards` or `actions`.
struct AgentIslandFarAnswers: Equatable {
    struct Card: Equatable {
        let card: AgentCard
        /// The session and its Mac, "api on mini", as measured rows.
        let named: String, title: [String]
        /// #3360: `card` says why its question could not be read; its button reads it once more.
        let failed: Bool

        init(_ card: AgentCard, of r: AgentSidebar.Remote, failed: Bool = false) {
            (self.card, self.failed) = (card, failed)
            named = Self.name(r)
            title = AgentIslandGeometry.wrap(named, AgentIslandGeometry.questionFont, AgentIslandGeometry.cardInner, words: true)
        }

        /// The Mac is last and whole, whatever its session is called.
        static func name(_ r: AgentSidebar.Remote) -> String { "\(OutsideText.shown(r.title)) on \(AgentSidebar.hostLabel(r.host))" }

        var height: CGFloat { AgentIslandGeometry.cardHeight(card, titled: title.count) }
    }
    var cards: [AgentSessionKey: Card] = [:]
    /// How the last answer ended, when it did not simply go through.
    var words: [AgentSessionKey: String] = [:]
    /// Its Mac's Prosper or dch does not know `--read`.
    var old: Set<AgentSessionKey> = []
}

extension AgentIslandStore {
    func farCall(_ r: AgentSidebar.Remote?) -> Result<AgentWindowModel.FarCall, AgentWindowModel.FarRefusal> {
        AgentWindowModel.farCall(r, shim: shim != nil, dch: controlDch, minimum: AgentRemoteActions.minimum)
    }

    /// Why a waiting session of another Mac has no buttons here; nil: it may have them. A Mac that does not say who is in
    /// front is not one that says Claude is.
    func farRefusal(_ r: AgentSidebar.Remote) -> String? {
        switch r.claudeForeground {
        case true?: break
        case false?: return "Claude is not in front in that session"
        case nil: return "that Mac does not say that Claude is in front"
        }
        if case .failure(let why) = farCall(r) { return why.words }
        return farAnswers.old.contains(AgentSidebar.key(r)) ? AgentWindowModel.farOld : nil
    }

    func farCard(for row: AgentSidebar.Row) -> AgentIslandFarAnswers.Card? {
        guard let r = row.remote, isBlocked(row), farRefusal(r) == nil else { return nil }
        return farAnswers.cards[AgentSidebar.key(r)]
    }

    var farCardsHeight: CGFloat {
        farAnswers.cards.isEmpty ? 0 : drawnRows.compactMap(farCard(for:)).reduce(0) { $0 + $1.height }
    }

    /// The tooltip's and VoiceOver's lines: why it waits, and why it is not answered here.
    func farWhy(_ row: AgentSidebar.Row) -> [String] {
        guard let r = row.remote, isBlocked(row) else { return [] }
        return [r.stateReason, farRefusal(r).map { "Answer it in its window: \($0)" }].compactMap { $0 }
    }
}

extension AgentPrompt {
    /// What a click on `o` types; nil: nothing. The first checks of `answer`.
    func farKey(_ o: AgentPromptOption) -> String? {
        guard (1...9).contains(o.digit), preview.isEmpty, options.contains(o), isEnabled(o) else { return nil }
        return codex ? o.codexKey : String(o.digit)
    }

    /// `screen` still shows this dialog, its caret on no input row. `answer`'s own compare.
    func farSame(_ screen: String) -> Bool {
        let now = codex ? AgentPrompt.codex(screen)
            : AgentPrompt.parseScreen(screen, multi: false).flatMap { $0.caretOnInput ? nil : $0.prompt }
        return now?.sameDialog(self) == true
    }
}

/// The controller's side: what is read, what is on its way.
@MainActor
final class AgentIslandFarReads {
    /// What a new read, or a new card after an unclear answer, waits for.
    struct Mark: Equatable {
        let activity: TimeInterval?, state: AgentState?
        init(_ r: AgentSidebar.Remote) { (activity, state) = (r.activity, r.state) }
    }
    struct Out { let id: Int, ticket: XrayFarMacs.Ticket }
    /// `holds`: it is not known whether the answer arrived, so no card until the row moves.
    struct Said { let text: String, at: Mark, holds: Bool }

    var macs = XrayFarMacs.shared
    var readAt: [AgentSessionKey: Mark] = [:]
    var out: [AgentSessionKey: Out] = [:]
    var answering: Set<AgentSessionKey> = []
    var said: [AgentSessionKey: Said] = [:]
    var turn = 0

    /// The reads of the keys not in `keys` end, and nobody is told.
    func keep(_ keys: Set<AgentSessionKey>) {
        for (k, o) in out where !keys.contains(k) {
            o.ticket.cancel()
            out[k] = nil
        }
        readAt = readAt.filter { keys.contains($0.key) }
    }
}

enum AgentIslandFarAnswer: Equatable {
    case sent, dropped, changed
    /// Nothing was typed.
    case notSent(String)
    /// The key was on its way, as the row was then: nobody knows whether it arrived.
    case unknown(AgentIslandFarReads.Mark)
}

extension AgentIslandController {
    /// The most of a screen that is read.
    static let farReadMax = 1 << 20

    /// The session as its Mac lists it now, the island's switch still on; nil when that is not known.
    func farNow(_ key: AgentSessionKey) -> AgentSidebar.Remote? {
        guard store != nil, EngineSettings.current.agentIslandOtherMacs, remotes.speaks, remotes.listsNow(key) else { return nil }
        return remotes.remoteSessions.first { AgentSidebar.key($0) == key }
    }

    /// The same, if it may be answered from here now.
    func farReady(_ key: AgentSessionKey) -> AgentSidebar.Remote? {
        guard let r = farNow(key), !r.stale, r.state == .blocked, store?.farRefusal(r) == nil else { return nil }
        return r
    }

    private func farNotReady(_ key: AgentSessionKey) -> String {
        guard let store, let r = farNow(key) else { return "that Mac no longer lists it" }
        if r.stale { return "that Mac does not answer" }
        return r.state == .blocked ? store.farRefusal(r) ?? "it changed" : "it no longer waits"
    }

    // MARK: The card

    /// While the island is open and lit: the screen of each drawn session that waits and may be answered, once each time
    /// its activity moved. One read at a time for each Mac (XrayFarMacs), off the queue the local cards are read on.
    func refreshFarCards() {
        guard let store else { return farReads.keep([]) }
        guard store.expanded, !screen.hidden else {
            farReads.keep([])
            if !store.farAnswers.cards.isEmpty { store.farAnswers.cards = [:] }
            if !store.farAnswers.old.isEmpty { store.farAnswers.old = [] }
            return
        }
        var shown = store.farAnswers
        for (key, was) in farReads.said {
            shown.words[key] = was.text   // a new store has none
            let r = farNow(key)
            // A Mac that is quiet or away for a moment moved nothing.
            if let r, !r.stale, .init(r) != was.at { (farReads.said[key], shown.words[key]) = (nil, nil) }
            if r == nil, !was.holds { (farReads.said[key], shown.words[key]) = (nil, nil) }
        }
        let rows = store.drawnRows.filter(store.isBlocked).compactMap(\.remote).filter { store.farRefusal($0) == nil }
        let keys = Set(rows.map(AgentSidebar.key))
        farReads.keep(keys)
        shown.cards = shown.cards.filter { keys.contains($0.key) }
        for r in rows {
            let key = AgentSidebar.key(r), at = AgentIslandFarReads.Mark(r)
            if let c = shown.cards[key], c.named != AgentIslandFarAnswers.Card.name(r) { shown.cards[key] = .init(c.card, of: r, failed: c.failed) }
            guard !farReads.answering.contains(key), farReads.said[key]?.holds != true, farReads.out[key] == nil,
                  farReads.readAt[key] != at, case .success(let c) = store.farCall(r) else { continue }
            farReads.readAt[key] = at
            farReads.turn += 1
            let id = farReads.turn
            let ticket = farReads.macs.ask(c.host, dch: c.dch, ["--read", c.name], max: Self.farReadMax) { [weak self] status, out in
                let card = status == 0 ? AgentPrompt.card(screen: String(decoding: out, as: UTF8.self)) : nil
                if let card { _ = AgentIslandGeometry.cardHeight(card) }   // measured here, main only hashes
                return { [card] in self?.farRead(key, id, status, card) }
            }
            farReads.out[key] = .init(id: id, ticket: ticket)
        }
        guard shown != store.farAnswers else { return }
        let sized = shown.cards != store.farAnswers.cards
        store.farAnswers = shown
        if sized { layout() }
    }

    private func farRead(_ key: AgentSessionKey, _ id: Int, _ status: Int32, _ card: AgentCard?) {
        guard farReads.out[key]?.id == id else { return }
        farReads.out[key] = nil
        guard let store, store.expanded, !screen.hidden, !farReads.answering.contains(key), let r = farReady(key) else { return }
        if status == 6 { store.farAnswers.old.insert(key) }
        // #3360: a read that failed says why, with a way to try again; never again by itself. Too old: farRefusal says it.
        store.farAnswers.cards[key] = card.map { .init($0, of: r) }
            ?? (status == 6 ? nil : .init(.context(["Not read: " + Self.farUnread(status)]), of: r, failed: true))
        layout()
        refreshFarCards()   // it may have moved meanwhile
    }

    /// Why a call that only reads gave nothing.
    static func farUnread(_ status: Int32) -> String {
        status == 6 ? AgentWindowModel.farOld : XrayFarWire.unreached(status) ? "that Mac does not answer" : "that Mac could not read it"
    }

    /// #3360: a person's click on the card of a read that failed: one more read.
    func readAgain(far r: AgentSidebar.Remote) {
        let key = AgentSidebar.key(r)
        guard let store, store.farAnswers.cards[key]?.failed == true, farReads.out[key] == nil else { return }
        store.farAnswers.cards[key] = nil
        farReads.readAt[key] = nil
        layout()
        refreshFarCards()
    }

    // MARK: The answer

    /// A person's click or key on the card: the only way to a `--send` on another Mac. The buttons go at once.
    func answer(far r: AgentSidebar.Remote, _ p: AgentPrompt, _ o: AgentPromptOption) {
        let key = AgentSidebar.key(r)
        guard let store, !farReads.answering.contains(key), store.farAnswers.cards[key]?.card == .prompt(p),
              let typed = p.farKey(o) else { return }
        guard let now = farReady(key), case .success(let call) = store.farCall(now) else {
            return farEnded(key, r.host, .notSent(farNotReady(key)))
        }
        farReads.answering.insert(key)
        let cut = farReads.out.removeValue(forKey: key)
        cut?.ticket.cancel()
        farReads.readAt[key] = .init(now)
        farReads.said[key] = nil
        store.farAnswers.words[key] = nil
        store.farAnswers.cards[key] = nil
        layout()
        Task { @MainActor in
            let end = await self.farType(key, call, p, typed)
            self.farReads.answering.remove(key)
            self.farEnded(key, call.host, end, cut: cut != nil)
        }
    }

    /// Status first, the screen last, then one key. Nothing here is tried twice.
    private func farType(_ key: AgentSessionKey, _ c: AgentWindowModel.FarCall, _ p: AgentPrompt, _ typed: String) async -> AgentIslandFarAnswer {
        let macs = farReads.macs, limit = DchCommand.remoteTimeout
        func failed(_ status: Int32) -> AgentIslandFarAnswer { .notSent(Self.farUnread(status)) }
        let status = await macs.act(dch: c.dch, ["--host", c.host, "--status", c.name], timeout: limit)
        guard status.status == 0 else { return failed(status.status) }
        guard String(decoding: status.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "blocked" else { return .changed }
        let screen = await macs.act(dch: c.dch, ["--host", c.host, "--read", c.name], timeout: limit, max: Self.farReadMax)
        guard screen.status == 0 else { return failed(screen.status) }
        guard await Task.detached(operation: { p.farSame(String(decoding: screen.out, as: UTF8.self)) }).value else { return .changed }
        // Nothing waits between this and the key.
        guard let r = farReady(key), let store, case .success(c) = store.farCall(r) else { return .notSent(farNotReady(key)) }
        let sent = await macs.act(dch: c.dch, ["--host", c.host, "--send", c.name, "--", typed], timeout: limit, errors: true)
        switch sent.status {
        case 0: return .sent
        case 1 where String(decoding: sent.out, as: UTF8.self).contains("input dropped"): return .dropped
        case 6: return .notSent(AgentWindowModel.farOld)   // dch: before anything is asked of that Mac's session
        default: return .unknown(.init(r))
        }
    }

    /// `cut`: the click ended a read that was on its way.
    private func farEnded(_ key: AgentSessionKey, _ host: String, _ end: AgentIslandFarAnswer, cut: Bool = false) {
        guard let store else { return }
        func say(_ text: String, at: AgentIslandFarReads.Mark?, holds: Bool = false) {
            guard let at else { return }
            farReads.said[key] = .init(text: text, at: at, holds: holds)
            store.farAnswers.words[key] = text
        }
        let now = farNow(key)
        store.farAnswers.cards[key] = nil
        switch end {
        case .sent: break   // the next list shows the new state
        case .changed:
            if store.expanded, let r = farReady(key) { store.farAnswers.cards[key] = .init(.changed, of: r) }
            if cut { farReads.readAt[key] = nil }   // #3360: the new question was being read: once more, else its card never comes
        case .dropped: say(AgentWindowText.notDelivered, at: now.map { .init($0) })
        case .notSent(let why):
            say("Not sent: \(why)", at: now.map { .init($0) })
            farReads.readAt[key] = nil   // its card comes back, for another click
        case .unknown(let at):
            say("\(AgentSidebar.hostLabel(host)) did not answer: it may have been answered. Look at it there.", at: at, holds: true)
        }
        layout()
        refreshFarCards()
    }
}
