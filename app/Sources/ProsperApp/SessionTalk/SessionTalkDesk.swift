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

    /// Seams: the clock, and how VoiceOver is told.
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var announce: @MainActor (String) -> Void = { RecorderView.announce($0) }

    private var shown: (id: UUID, at: TimeInterval)?
    private var on = false
    private var watches: [ObjectIdentifier: AnyCancellable] = [:]

    // MARK: The launcher tells

    /// The card on screen now. A card that only says more of the same order keeps its id, and with it its step and time.
    func saw(_ card: SessionTalkCard?) {
        guard shown?.id != card?.id else { return }
        shown = card.map { ($0.id, uptime()) }
        back()
        refused = nil
    }

    /// Another text in the field (or the mode was opened): a finished run goes, one on its way stays.
    func textChanged() {
        on = true
        back()
        refused = nil
        forgetFinished()
    }

    /// The mode was left or the launcher closed. The calls go on by themselves.
    func left() {
        on = false
        saw(nil)
        forgetFinished()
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
        var told = Set<AgentSessionKey>()
        // The new rows come as the value: `run.rows` is still the old one here.
        watches[id] = run.$rows.sink { [weak self] rows in
            guard let self else { return }
            let new = rows.filter { $0.state != .running && told.insert($0.key).inserted }
            if on, !new.isEmpty { announce(new.map { "\($0.title): \($0.text)" }.joined(separator: ". ")) }
            if !on, !rows.contains(where: { $0.state == .running }) { forget(id) }   // nobody looks: nothing of it stays
        }
    }

    private func forget(_ id: ObjectIdentifier) {
        watches[id] = nil
        runs.removeAll { ObjectIdentifier($0) == id }
    }

    private func forgetFinished() { for run in runs where run.finished { forget(ObjectIdentifier(run)) } }
}
