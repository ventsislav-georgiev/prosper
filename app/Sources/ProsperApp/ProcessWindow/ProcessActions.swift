import AppKit
import ProsperEngineKernel
import StatsCore

/// #3024: a program chooses its own name, and it can hold line breaks. Shown texts are one line.
enum ProcessText {
    /// Line breaks, other control characters and marks that turn the reading direction become one space.
    static func shown(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isControl) else { return text }
        var out = String.UnicodeScalarView(), gap = false
        for scalar in text.unicodeScalars {
            if isControl(scalar) {
                gap = true
                continue
            }
            if gap, !out.isEmpty { out.append(" ") }
            gap = false
            out.append(scalar)
        }
        return String(out)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0..<0x20, 0x7F..<0xA0, 0x2028, 0x2029: true
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }
}

extension ProcessRow {
    var shownName: String { ProcessText.shown(name) }
}

/// Everything here that reaches a real process. The rules and the signal itself are KillProcessSupport's.
struct ProcessSignals {
    var refusal: (pid_t) -> String? = { KillProcessSupport.refusal(pid: $0) }
    var kill: (_ pid: pid_t, _ force: Bool, _ start: UInt64) -> String? = {
        KillProcessSupport.kill(pid: $0, force: $1, expectedStart: $2)
    }
    var start: (pid_t) -> UInt64? = { KillProcessSupport.startTime($0) }
}

/// One program a question is about.
struct EndTarget: Equatable, Identifiable {
    let id: ProcessIdentity
    let name: String

    var label: String { "\(name) (\(id.pid))" }
}

/// A line in the window: a program that was not ended, and why.
struct EndNote: Equatable, Identifiable {
    let id: ProcessIdentity
    let text: String
    /// Asked to quit and still there. The line goes when the program does.
    var isRunning = false
    var offersForce = false

    static func refused(_ target: EndTarget, _ why: String) -> EndNote {
        EndNote(id: target.id, text: "\(target.label) was left alone: \(why)")
    }
    static func running(_ target: EndTarget, force: Bool) -> EndNote {
        EndNote(id: target.id, text: "\(target.label) is still running 5 seconds after \(force ? "Force End" : "End")",
                isRunning: true, offersForce: !force)
    }
}

/// What the person is asked. A value: whatever changes in the table under it, these programs are ended or none.
struct EndQuestion: Equatable {
    static let mostNames = 8, mostRefused = 3
    let force: Bool
    let targets: [EndTarget]
    /// Selected too, but the guards say no: these stay, and why.
    let refused: [String]
    /// Programs below them that a closed branch or a search hides; they are not ended.
    var below = 0

    var verb: String { force ? "Force End" : "End" }
    var title: String {
        if targets.count == 1, let only = targets.first { return "\(verb) \(only.label)?" }
        return "\(verb) \(targets.count) programs?"
    }
    /// Empty for one program: the title has its name.
    var names: [String] { targets.count == 1 ? [] : Self.cut(targets.map(\.label), Self.mostNames) }
    var warning: String {
        let one = targets.count == 1
        return force ? "\(one ? "It ends" : "They end") at once. Unsaved work is lost."
            : "\(one ? "It is" : "They are") asked to quit. Unsaved work may be lost."
    }
    var hidden: String? {
        guard below > 0 else { return nil }
        let place = targets.count == 1 ? "below it" : "below them"
        return below == 1 ? "1 program \(place) is not ended." : "\(below) programs \(place) are not ended."
    }
    var leftOut: [String] { Self.cut(refused, Self.mostRefused) }
    var spoken: String { ([title] + names + [warning] + [hidden].compactMap { $0 } + leftOut).joined(separator: " ") }

    private static func cut(_ lines: [String], _ most: Int) -> [String] {
        lines.count <= most ? lines : lines.prefix(most) + ["and \(lines.count - most) more"]
    }
}

struct EndSelection: Equatable {
    var count = 0
    /// The guards let none of them through: the first one's reason.
    var refusal: String?

    var canEnd: Bool { count > 0 && refusal == nil }
}

/// #3024: End, Force End and the details card. One per model. It publishes when the selection, the question, the lines
/// or the card's text change, not at each refresh.
@MainActor
final class ProcessActions: ObservableObject {
    /// How long a program that was asked to end may take before the window says that it is still there.
    static let patience = Duration.seconds(5)

    @Published private(set) var question: EndQuestion?
    @Published private(set) var notes: [EndNote] = []
    @Published private(set) var selection = EndSelection()
    @Published private(set) var isCardOpen = false
    @Published private(set) var card: ProcessCardContent?
    private(set) var selected: [ProcessIdentity] = []

    /// #3122: opens a program's own window, given its row and the last reading, or says why not.
    var properties: ((ProcessRow, [ProcessRow]) -> String?)?
    /// The table sets both: the keys go back to it, and it selects a row.
    var giveKeys: (() -> Void)?, pick: ((ProcessIdentity) -> Void)?
    var announce: (String) -> Void = { _ in }
    /// #3025: the wait after a sent End is over; the model reads once, also while paused, so that ended rows go.
    var onWaited: (() -> Void)?
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }

    private var reading: [ProcessRow] = [], rows: [FlatRow] = []
    private let signals: ProcessSignals
    private let pause: ProcessInspectorModel.Pause
    private var waits: [Int: Task<Void, Never>] = [:]
    /// The newest signal sent to a program; an older one's wait says nothing about it.
    private var newest: [ProcessIdentity: Int] = [:]
    private var round = 0, isStopped = false

    init(signals: ProcessSignals, pause: @escaping ProcessInspectorModel.Pause) {
        self.signals = signals
        self.pause = pause
    }

    deinit { for wait in waits.values { wait.cancel() } }

    /// The window closed or the extension was turned off: an open question ends nothing.
    func stop() {
        isStopped = true
        for wait in waits.values { wait.cancel() }
        waits = [:]
        (giveKeys, pick) = (nil, nil)
        question = nil
        notes = []
        card = nil
        selection = EndSelection()
        (reading, rows, selected) = ([], [], [])
    }

    // MARK: what the table shows

    func take(_ reading: [ProcessRow], _ rows: [FlatRow]) {
        (self.reading, self.rows) = (reading, rows)
        guard notes.contains(where: \.isRunning) else { return }
        let there = Set(reading.map(\.id))
        let left = notes.filter { !$0.isRunning || there.contains($0.id) }
        if left != notes { notes = left }
    }

    func select(_ ids: [ProcessIdentity]) {
        guard ids != selected, !isStopped else { return }
        selected = ids
        let now = EndSelection(count: ids.count, refusal: refusal(ids))
        if now != selection { selection = now }
        fillCard()
    }

    /// nil: at least one of them may be ended.
    func refusal(_ ids: [ProcessIdentity]) -> String? {
        var first: String?
        for id in ids {
            guard let why = signals.refusal(id.pid) else { return nil }
            first = first ?? why
        }
        return first
    }

    // MARK: ending

    /// `ids` are the rows' own: pid and start time as the person saw them, never read again for the question.
    func ask(force: Bool, _ ids: [ProcessIdentity]) {
        guard question == nil, !isStopped else { return }
        let wanted = Set(ids)
        let known = Dictionary(reading.lazy.filter { wanted.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var targets: [EndTarget] = [], refused: [EndNote] = [], stay: [String] = []
        for id in ids {
            guard let row = known[id] else { continue }         // ended, and its row is gone
            let target = EndTarget(id: id, name: row.shownName)
            if let why = signals.refusal(id.pid) {
                refused.append(.refused(target, why))
                stay.append("\(target.label) is left alone: \(why)")
            } else {
                targets.append(target)
            }
        }
        guard !targets.isEmpty else { return say(refused) }     // by a key; the entry and the buttons are dimmed
        // Not counted: a program with a row of its own, and one that was selected too.
        let closed = Set(rows.lazy.filter { $0.hasChildren && !$0.isOpen && !wanted.contains($0.id) }.map(\.id))
        let below = FlatTree.hidden(below: Set(targets.map(\.id)), in: reading, without: wanted.union(rows.lazy.map(\.id)),
                                    closed: closed)
        let new = EndQuestion(force: force, targets: targets, refused: stay, below: below)
        question = new
        announce(new.spoken)
    }

    func answer(_ yes: Bool) {
        guard let asked = question else { return }
        question = nil
        giveKeys?()
        guard yes, !isStopped else { return }
        let ids = Set(asked.targets.map(\.id))
        notes.removeAll { ids.contains($0.id) }
        round += 1
        let round = round, force = asked.force, pause = pause
        var sent: [EndTarget] = [], refused: [EndNote] = []
        for target in asked.targets {
            // 0: the start time cannot be said, and no process started then, so the guard refuses.
            if let why = signals.kill(target.id.pid, force, target.id.startedMicroseconds ?? 0) {
                refused.append(.refused(target, why))
            } else {
                sent.append(target)
                newest[target.id] = round
            }
        }
        say(refused)
        guard !sent.isEmpty else { return }
        waits[round] = Task { [weak self, sent] in
            do { try await pause(Self.patience) } catch { return }
            if Task.isCancelled { return }
            self?.look(at: sent, force: force, round)
        }
    }

    private func look(at sent: [EndTarget], force: Bool, _ round: Int) {
        waits[round] = nil
        let mine = sent.filter { newest[$0.id] == round }
        for target in mine { newest[target.id] = nil }
        say(mine.filter { signals.start($0.id.pid) == $0.id.startedMicroseconds }.map { .running($0, force: force) })
        if !mine.isEmpty { onWaited?() }        // a newer End's wait reads for the others
    }

    private func say(_ new: [EndNote]) {
        guard !new.isEmpty else { return }
        let ids = Set(new.map(\.id))
        notes = notes.filter { !ids.contains($0.id) } + new
        announce(new.count <= 3 ? new.map(\.text).joined(separator: ". ") : "\(new.count) programs were not ended")
    }

    func clearNotes() { notes = [] }

    /// A line about one program that is not about ending it.
    func tell(_ id: ProcessIdentity, _ text: String) { say([EndNote(id: id, text: text)]) }

    // MARK: its own window (#3122)

    /// One program at a time; with several selected nothing opens.
    func openProperties(_ ids: [ProcessIdentity]) {
        guard ids.count == 1, let id = ids.first, let row = reading.first(where: { $0.id == id }) else { return }
        open(row)
    }

    func open(_ row: ProcessRow) {
        guard !isStopped, let why = properties?(row, reading) else { return }
        tell(row.id, why)
    }

    // MARK: the card

    func toggleCard() {
        isCardOpen.toggle()
        fillCard()
    }

    /// From the last reading only. Closed, or with none or several rows selected, there is nothing to look up.
    func fillCard() {
        var new: ProcessCardContent?
        if isCardOpen, selected.count == 1, let id = selected.first, let row = reading.first(where: { $0.id == id }) {
            new = ProcessCardContent(row, in: reading, shown: rows)
        }
        if new != card { card = new }
    }

    func showInFinder() {
        guard let card, let path = card.file else { return }
        guard FileManager.default.fileExists(atPath: path) else {
            return say([EndNote(id: card.id, text: "The file of \(card.name) (\(card.id.pid)) is no longer there")])
        }
        reveal(URL(fileURLWithPath: path))
    }
}
