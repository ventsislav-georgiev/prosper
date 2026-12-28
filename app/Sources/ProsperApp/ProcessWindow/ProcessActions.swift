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

/// What a signal does to a program.
enum ProcessAction: Equatable {
    case end, forceEnd, suspend, resume

    var verb: String {
        switch self {
        case .end: "End"
        case .forceEnd: "Force End"
        case .suspend: "Suspend"
        case .resume: "Resume"
        }
    }
    var done: String {
        switch self {
        case .end, .forceEnd: "ended"
        case .suspend: "suspended"
        case .resume: "resumed"
        }
    }
    /// How the program is afterwards; nil: gone.
    var suspends: Bool? {
        switch self {
        case .end, .forceEnd: nil
        case .suspend: true
        case .resume: false
        }
    }
    /// By the last reading, as the colour of the row. A zombie in a tree has ended already.
    func concerns(_ row: ProcessRow, inTree: Bool) -> Bool {
        switch self {
        case .end, .forceEnd: !inTree || row.state != .zombie
        case .suspend: row.state != .stopped && row.state != .zombie
        case .resume: row.state == .stopped
        }
    }
}

/// Everything here that reaches a real process. The rules and the signals themselves are KillProcessSupport's.
struct ProcessSignals {
    var refusal: (pid_t) -> String? = { KillProcessSupport.refusal(pid: $0) }
    var kill: (_ pid: pid_t, _ force: Bool, _ start: UInt64) -> String? = {
        KillProcessSupport.kill(pid: $0, force: $1, expectedStart: $2)
    }
    var start: (pid_t) -> UInt64? = { KillProcessSupport.startTime($0) }
    // #3093
    var suspendRefusal: (pid_t) -> String? = {
        KillProcessSupport.suspendRefusal(pid: $0, responsible: { LiveProcessFacts.responsiblePID(of: $0) })
    }
    var setSuspended: (_ suspended: Bool, _ pid: pid_t, _ start: UInt64) -> String? = {
        KillProcessSupport.setSuspended($0, pid: $1, expectedStart: $2, responsible: { LiveProcessFacts.responsiblePID(of: $0) })
    }
    var isSuspended: (pid_t) -> Bool? = { KillProcessSupport.isSuspended($0) }
    /// Every process now, read off the main thread; nil: it could not be read.
    var list: @Sendable () async -> [ProcessRow]? = {
        await Task.detached {
            var table = ProcessTable()
            return table.read()
        }.value
    }
}

/// One program a question is about.
struct EndTarget: Equatable, Identifiable {
    let id: ProcessIdentity
    let name: String

    var label: String { "\(name) (\(id.pid))" }
}

/// A line in the window: a program that was not ended, suspended or resumed, and why.
struct EndNote: Equatable, Identifiable {
    /// #3093: programs that a button in the line asks about.
    struct More: Equatable {
        let action: ProcessAction, ids: [ProcessIdentity]
        var title: String { "\(action.verb) \(ids.count == 1 ? "It" : "Them") Too\u{2026}" }
    }
    let id: ProcessIdentity
    let text: String
    /// Still there, or still as it was. The line goes when the program does.
    var isRunning = false
    var offersForce = false
    var more: More?

    static func refused(_ target: EndTarget, _ why: String) -> EndNote {
        EndNote(id: target.id, text: "\(target.label) was left alone: \(why)")
    }
    static func running(_ target: EndTarget, _ action: ProcessAction) -> EndNote {
        let state = action == .resume ? "suspended" : "running", time = action.suspends == nil ? "5 seconds" : "1 second"
        return EndNote(id: target.id, text: "\(target.label) is still \(state) \(time) after \(action.verb)",
                       isRunning: true, offersForce: action == .end)
    }
    /// Programs below the asked ones that nobody was asked about. Its id is the first one's: that one has no other line.
    static func started(_ new: [EndTarget], _ action: ProcessAction) -> EndNote? {
        guard let first = new.first else { return nil }
        let names = EndQuestion.cut(new.map(\.label), EndQuestion.mostRefused).joined(separator: ", ")
        return EndNote(id: first.id, text: (new.count == 1 ? "1 program that started meanwhile was left alone: "
                                                : "\(new.count) programs that started meanwhile were left alone: ") + names,
                       more: More(action: action, ids: new.map(\.id)))
    }
}

/// What the person is asked. A value: whatever changes in the table under it, it is about these programs or none.
struct EndQuestion: Equatable {
    static let mostNames = 8, mostRefused = 3
    let action: ProcessAction
    let targets: [EndTarget]
    /// Selected too, but the guards say no: these stay, and why.
    let refused: [String]
    /// Programs below them that a closed branch or a search hides; nothing is done to them.
    var below = 0
    /// #3093: about this program and all below it.
    var root: EndTarget?
    /// All that stood in that tree when the question was made, also what it is not about.
    var known: Set<ProcessIdentity> = []

    var force: Bool { action == .forceEnd }
    var verb: String { root == nil ? action.verb : "\(action.verb) Tree" }
    var title: String {
        if let root {
            return "\(action.verb) the tree of \(root.label), \(targets.count == 1 ? "1 program" : "\(targets.count) programs")?"
        }
        if targets.count == 1, let only = targets.first { return "\(verb) \(only.label)?" }
        return "\(verb) \(targets.count) programs?"
    }
    /// Empty for one program: the title has its name.
    var names: [String] { targets.count == 1 && root == nil ? [] : Self.cut(targets.map(\.label), Self.mostNames) }
    var warning: String {
        let one = targets.count == 1
        switch action {
        case .end: return "\(one ? "It is" : "They are") asked to quit. Unsaved work may be lost."
        case .forceEnd: return "\(one ? "It ends" : "They end") at once. Unsaved work is lost."
        case .suspend: return one ? "It stops until you resume it. Its windows do not answer."
            : "They stop until you resume them. Their windows do not answer."
        case .resume: return one ? "It goes on." : "They go on."
        }
    }
    var hidden: String? {
        guard below > 0 else { return nil }
        let place = targets.count == 1 ? "below it" : "below them", ends = action.suspends == nil
        return below == 1 ? "1 program \(place) is \(ends ? "not ended" : "left as it is")."
            : "\(below) programs \(place) are \(ends ? "not ended" : "left as they are")."
    }
    var leftOut: [String] { Self.cut(refused, Self.mostRefused) }
    var spoken: String { ([title] + names + [warning] + [hidden].compactMap { $0 } + leftOut).joined(separator: " ") }

    static func cut(_ lines: [String], _ most: Int) -> [String] {
        lines.count <= most ? lines : lines.prefix(most) + ["and \(lines.count - most) more"]
    }
}

struct EndSelection: Equatable {
    var count = 0
    /// The guards let none of them through: the first one's reason.
    var refusal: String?

    var canEnd: Bool { count > 0 && refusal == nil }
}

/// #3024: End, Force End and the details card; #3093: Suspend, Resume and the whole tree. One per model. It publishes when
/// the selection, the question, the lines or the card's text change, not at each refresh.
@MainActor
final class ProcessActions: ObservableObject {
    /// How long a program that was asked to end may take before the window says that it is still there.
    static let patience = Duration.seconds(5)
    /// And one that was suspended or resumed (#3093).
    static let moment = Duration.seconds(1)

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
    /// #3093: programs a line names that the last reading may not have yet.
    private var started: [ProcessIdentity: ProcessRow] = [:]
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
        started = [:]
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

    // MARK: ending, suspending, resuming

    private func refusal(_ action: ProcessAction, _ pid: pid_t) -> String? {
        action == .suspend ? signals.suspendRefusal(pid) : signals.refusal(pid)
    }

    /// In the order of `ids`; one that has ended, and its row is gone, is left out.
    private func known(_ ids: [ProcessIdentity]) -> [ProcessRow] {
        let wanted = Set(ids)
        var known = started.filter { wanted.contains($0.key) && signals.start($0.key.pid) == $0.key.startedMicroseconds }
        for row in reading where wanted.contains(row.id) { known[row.id] = row }
        return ids.compactMap { known[$0] }
    }

    /// #3093: why the menu's entry is grey; nil: it can be done.
    func obstacle(_ action: ProcessAction, tree: Bool = false, _ ids: [ProcessIdentity]) -> String? {
        if tree, ids.count != 1 { return "select one program" }
        var rows = known(ids)
        guard let root = rows.first else { return "it has ended" }
        if tree {
            if let why = refusal(action, root.id.pid) { return why }
            rows = FlatTree.branch(of: [root.id], in: reading)
            if rows.count < 2 { return "no program is below it" }
        }
        let concerned = rows.filter { action.concerns($0, inTree: tree) }
        var first: String?
        for row in concerned {
            guard let why = refusal(action, row.id.pid) else { return nil }
            first = first ?? why
        }
        if let first { return first }
        if action != .resume, !rows.contains(where: { $0.state == .stopped }) { return "it has ended" }
        return "\(rows.count == 1 ? "it is" : "they are") \(action == .resume ? "not suspended" : "already suspended")"
    }

    func ask(force: Bool, _ ids: [ProcessIdentity]) { ask(force ? .forceEnd : .end, ids) }

    /// `ids` are the rows' own: pid and start time as the person saw them, never read again for the question.
    /// `tree`: one program and all below it in the last reading, also what is hidden. Resume does not ask.
    func ask(_ action: ProcessAction, tree: Bool = false, _ ids: [ProcessIdentity]) {
        guard question == nil, !isStopped, !tree || ids.count == 1 else { return }
        let wanted = Set(ids)
        var rows = known(ids), root: EndTarget?
        if tree {
            guard let row = rows.first else { return }
            let target = EndTarget(id: row.id, name: row.shownName)
            if let why = refusal(action, row.id.pid) { return say([.refused(target, why)], action) }
            root = target
            rows = FlatTree.branch(of: wanted, in: reading)
        }
        var targets: [EndTarget] = [], refused: [EndNote] = [], stay: [String] = []
        for row in rows where action.concerns(row, inTree: tree) {
            let target = EndTarget(id: row.id, name: row.shownName)
            if let why = refusal(action, row.id.pid) {
                if tree, KillProcessSupport.goneReasons.contains(why) { continue }      // since the reading
                refused.append(.refused(target, why))
                stay.append("\(target.label) is left alone: \(why)")
            } else {
                targets.append(target)
            }
        }
        guard !targets.isEmpty else { return say(refused, action) }     // by a key; the entry and the buttons are dimmed
        if action == .resume {
            if tree { targets.reverse() }       // a parent goes on after its children
            return begin(EndQuestion(action: action, targets: targets, refused: stay, root: root), refused)
        }
        // Not counted: a program with a row of its own, and one that was selected too.
        var below = 0
        if !tree {
            let closed = Set(self.rows.lazy.filter { $0.hasChildren && !$0.isOpen && !wanted.contains($0.id) }.map(\.id)), rows = self.rows
            below = FlatTree.hidden(below: Set(targets.map(\.id)), in: reading, without: wanted.union(rows.lazy.map(\.id)),
                                    closed: closed)
        }
        var new = EndQuestion(action: action, targets: targets, refused: stay, below: below)
        if let root { (new.root, new.known) = (root, Set(rows.map(\.id))) }
        question = new
        announce(new.spoken)
    }

    /// The button of a line. Without anything left to ask about, the line goes.
    func askMore(_ note: EndNote) {
        guard let more = note.more, question == nil else { return }
        let before = notes
        ask(more.action, more.ids)
        if question == nil, notes == before { notes.removeAll { $0.id == note.id } }
    }

    func answer(_ yes: Bool) {
        guard let asked = question else { return }
        question = nil
        giveKeys?()
        guard yes, !isStopped else { return }
        begin(asked)
    }

    private func begin(_ asked: EndQuestion, _ refused: [EndNote] = []) {
        let ids = Set(asked.targets.map(\.id))
        // The line that asked goes too, also when its first program has ended meanwhile.
        notes.removeAll { ids.contains($0.id) || !ids.isDisjoint(with: $0.more?.ids ?? []) }
        round += 1
        guard asked.root != nil, asked.action != .resume else { return send(asked, round, refused) }
        // Before the first signal: a child whose parent has ended is launchd's, and no longer found below it.
        let round = round, list = signals.list
        waits[round] = Task { [weak self] in
            let now = await list()
            if Task.isCancelled { return }              // closed meanwhile: nothing is sent
            self?.sendTree(asked, now, round)
        }
    }

    /// What was born below the asked ones since the question is named, and nothing is done to it.
    private func sendTree(_ asked: EndQuestion, _ now: [ProcessRow]?, _ round: Int) {
        waits[round] = nil
        let new = FlatTree.branch(of: asked.known, in: now ?? reading).filter {
            !asked.known.contains($0.id) && asked.action.concerns($0, inTree: true) && refusal(asked.action, $0.id.pid) == nil
        }
        for row in new { started[row.id] = row }
        let line = EndNote.started(new.map { EndTarget(id: $0.id, name: $0.shownName) }, asked.action)
        send(asked, round, [line].compactMap { $0 })
    }

    private func send(_ asked: EndQuestion, _ round: Int, _ lines: [EndNote]) {
        let action = asked.action, pause = pause
        var sent: [EndTarget] = [], refused = lines
        for target in asked.targets {
            if let why = signal(action, target) {
                if asked.root != nil, KillProcessSupport.goneReasons.contains(why) { continue }     // with its parent, say
                refused.append(.refused(target, why))
            } else {
                sent.append(target)
                newest[target.id] = round
            }
        }
        say(refused, action)
        guard !sent.isEmpty else { return }
        let time = action.suspends == nil ? Self.patience : Self.moment
        waits[round] = Task { [weak self, sent] in
            do { try await pause(time) } catch { return }
            if Task.isCancelled { return }
            self?.look(at: sent, action, round)
        }
    }

    /// nil: sent, or somebody else has already suspended or resumed it.
    private func signal(_ action: ProcessAction, _ target: EndTarget) -> String? {
        // 0: the start time cannot be said, and no process started then, so the guard refuses.
        guard let suspends = action.suspends else {
            return signals.kill(target.id.pid, action == .forceEnd, target.id.startedMicroseconds ?? 0)
        }
        if isThere(target), signals.isSuspended(target.id.pid) == suspends { return nil }
        return signals.setSuspended(suspends, target.id.pid, target.id.startedMicroseconds ?? 0)
    }

    private func isThere(_ target: EndTarget) -> Bool { signals.start(target.id.pid) == target.id.startedMicroseconds }

    private func look(at sent: [EndTarget], _ action: ProcessAction, _ round: Int) {
        waits[round] = nil
        let mine = sent.filter { newest[$0.id] == round }
        for target in mine { newest[target.id] = nil }
        let there = mine.filter(isThere)
        if let suspends = action.suspends {
            let done = there.filter { signals.isSuspended($0.id.pid) == suspends }.count
            say(there.filter { signals.isSuspended($0.id.pid) == !suspends }.map { .running($0, action) }, action,
                first: done == 0 ? nil : "\(suspends ? "Suspended" : "Resumed") \(done == 1 ? "1 program" : "\(done) programs")")
        } else {
            say(there.map { .running($0, action) }, action)
        }
        if !mine.isEmpty { onWaited?() }        // a newer action's wait reads for the others
    }

    /// `first`: what VoiceOver hears before the lines, or alone.
    private func say(_ new: [EndNote], _ action: ProcessAction = .end, first: String? = nil) {
        let plain = new.filter { $0.more == nil }.map(\.text)
        let words = [first].compactMap { $0 } + (plain.count <= 3 ? plain : ["\(plain.count) programs were not \(action.done)"])
            + new.filter { $0.more != nil }.map(\.text)
        if !new.isEmpty {
            let ids = Set(new.map(\.id))
            notes = notes.filter { !ids.contains($0.id) } + new
        }
        if !words.isEmpty { announce(words.joined(separator: ". ")) }
    }

    func clearNotes() { (notes, started) = ([], [:]) }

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
