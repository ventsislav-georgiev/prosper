import Combine
import Foundation
import ProsperDCH

/// #2885: what the person does with a card in the launcher, and the runs that came of it. Only `take` sends, through
/// SessionTalkRunner, and only for a key or a click. The launcher's model owns one for the life of the app, so a run still
/// on its way is there when the mode is opened again.
@MainActor
final class SessionTalkDesk: ObservableObject {

    enum Press: Equatable {
        case enter, commandEnter
        case go(UUID)        // the card's own button; the id is that of the card the button was drawn for
        case confirm(UUID)   // the second step's Send or Stop
        case cancel
    }

    /// The card whose second step is on screen.
    @Published private(set) var asking: UUID?
    /// Why the runner did not take the card, in its words.
    @Published private(set) var refused: String?
    @Published private(set) var runs: [SessionTalkRun] = []

    /// A key or click sooner than this after the card or its question came was meant for what stood there before.
    static let settle: TimeInterval = 0.3

    /// #2886: how many runs wait to be seen; one more and the oldest goes.
    static let maxUnseen = 3

    /// Seams: the clock, and how VoiceOver is told.
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var announce: @MainActor (String) -> Void = { RecorderView.announce($0) }

    private var shown: (id: UUID, at: TimeInterval)?
    private var on = false
    /// The field as it was last told; "" while the mode is off.
    private var text = ""
    private var watches: [ObjectIdentifier: AnyCancellable] = [:]
    /// The sessions of a run whose result was announced.
    private var told: [ObjectIdentifier: Set<AgentSessionKey>] = [:]
    /// #2886: the runs that ended while nobody looked, with something in them that did not go well, in the order they
    /// ended. In memory only; empty while the mode is on.
    private var unseen: [ObjectIdentifier] = []

    // MARK: The launcher tells

    /// The card on screen now. A card that only says more of the same order keeps its id, and with it its step and time.
    func saw(_ card: SessionTalkCard?) {
        guard shown?.id != card?.id else { return }
        shown = card.map { ($0.id, uptime()) }
        back()
        refused = nil
    }

    /// The field says `now`. The first call after `left` is the opening: what nobody saw yet is on screen now, and is said.
    /// With another text after that a finished run goes, one on its way stays. The same text can come twice (the launcher
    /// tells it when it empties the field, and the field tells it again): that is no other text.
    func textChanged(_ now: String) {
        back()
        refused = nil
        if !on {
            on = true
            unseen = []
            say(runs.map { news(of: $0, $0.rows) })
        } else if now != text {
            forgetFinished()
        }
        text = now
    }

    /// The mode was left or the launcher closed; it is told so too when the mode was not on. The calls go on by themselves.
    func left() {
        if on { forgetFinished() }   // they were seen; while the mode is off, a finished one that is still here was not
        on = false
        text = ""
        saw(nil)
    }

    /// One step back; false when there was no second step.
    @discardableResult
    func back() -> Bool {
        guard asking != nil else { return false }
        asking = nil
        restart()
        return true
    }

    // MARK: Keys and clicks

    /// True when the card went out. The caller has checked that `card` is the one drawn and the field still says it.
    func take(_ press: Press, _ card: SessionTalkCard, runner: SessionTalkRunner) -> Bool {
        guard card.refusal == nil, let shown, shown.id == card.id, uptime() - shown.at >= Self.settle else { return false }
        let asked = asking == card.id
        switch press {
        // The click on Cancel is held to the pause above as well: it can be the second of a double-click on "Stop…".
        case .cancel,
             .enter where asked:   // Cancel is the selected one
            back()
            return false
        case .enter, .go(card.id):
            guard !asked else { return false }
            if card.next == .send { return send(card, confirmed: false, runner) }
            asking = card.id
            refused = nil
            restart()
            announce(card.question)
            return false
        case .commandEnter, .confirm(card.id):
            return asked && send(card, confirmed: true, runner)
        default:
            return false   // a button of a card that is no longer the one on screen
        }
    }

    private func restart() { if let id = shown?.id { shown = (id, uptime()) } }

    private func send(_ card: SessionTalkCard, confirmed: Bool, _ runner: SessionTalkRunner) -> Bool {
        switch runner.send(card, confirmed: confirmed) {
        case .started(let run):
            saw(nil)
            follow(run)
            return true
        case .refused(let why):
            back()
            refused = why
        case .already, .askFirst:
            back()
        }
        return false
    }

    // MARK: Runs

    private func follow(_ run: SessionTalkRun) {
        runs.append(run)
        let id = ObjectIdentifier(run)
        // The new rows come as the value: `run.rows` is still the old one here.
        watches[id] = run.$rows.sink { [weak self, weak run] rows in
            guard let self, let run else { return }
            if on { return say([news(of: run, rows)]) }
            guard !rows.contains(where: { $0.state == .running }) else { return }
            // Nobody looks, and it is over: only what did not go well waits for the person.
            if rows.contains(where: { $0.state != .ok }) { keep(id) } else { forget(id) }
        }
    }

    /// The results in `rows` that were not said yet; the caller says them.
    private func news(of run: SessionTalkRun, _ rows: [SessionTalkRun.Row]) -> String {
        rows.filter { $0.state != .running && told[ObjectIdentifier(run), default: []].insert($0.key).inserted }
            .map { "\($0.title): \($0.text)" }.joined(separator: ". ")
    }

    private func say(_ news: [String]) {
        let all = news.filter { !$0.isEmpty }.joined(separator: ". ")
        if !all.isEmpty { announce(all) }
    }

    private func keep(_ id: ObjectIdentifier) {
        guard !unseen.contains(id) else { return }
        unseen.append(id)
        if unseen.count > Self.maxUnseen, let oldest = unseen.first { forget(oldest) }
    }

    private func forget(_ id: ObjectIdentifier) {
        watches[id] = nil
        told[id] = nil
        unseen.removeAll { $0 == id }
        runs.removeAll { ObjectIdentifier($0) == id }
    }

    private func forgetFinished() { for run in runs where run.finished { forget(ObjectIdentifier(run)) } }
}
