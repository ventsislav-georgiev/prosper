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
    /// #3369: what stands behind the name of an app that takes no events, and the name as the lists have it.
    static let hungMark = " (Not Responding)"
    var listedName: String { isNotResponding ? shownName + Self.hungMark : shownName }
}

/// What is done to a program.
enum ProcessAction: Equatable {
    case end, forceEnd, suspend, resume
    /// #3136, in ProcessAppActions.swift: quit an app and open it again; a nice value, a smaller one than it has by the helper only (#3671);
    /// macOS's background state.
    case restart, lower(Int32), background(Bool)

    var verb: String {
        switch self {
        case .end: "End"
        case .forceEnd: "Force End"
        case .suspend: "Suspend"
        case .resume: "Resume"
        case .restart: "Restart"
        case .lower: "Lower Priority"
        case .background: "Background"
        }
    }
    var done: String {
        switch self {
        case .end, .forceEnd: "ended"
        case .suspend: "suspended"
        case .resume: "resumed"
        case .restart: "restarted"
        case .lower: "given a lower priority"
        case .background(let on): on ? "put in the background" : "taken out of the background"
        }
    }
    var ends: Bool { self == .end || self == .forceEnd }
    /// Whether the program stands still afterwards; nil: not what the action is about.
    var suspends: Bool? {
        switch self {
        case .end, .forceEnd, .restart, .lower, .background: nil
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
        case .restart, .lower, .background: row.state != .zombie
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
    // #3136
    /// Asks an app to quit as its own menu does. Called only where `apps` says that it is one.
    var quit: (_ pid: pid_t, _ start: UInt64) -> String? = {
        KillProcessSupport.quit(pid: $0, expectedStart: $1, ask: { NSRunningApplication(processIdentifier: $0)?.terminate() ?? false })
    }
    var nice: (pid_t) -> Int32? = { KillProcessSupport.niceValue($0) }
    var setNice: (_ nice: Int32, _ pid: pid_t, _ start: UInt64) -> String? = {
        KillProcessSupport.setNice($0, pid: $1, expectedStart: $2, responsible: { LiveProcessFacts.responsiblePID(of: $0) })
    }
    var isInBackground: (pid_t) -> Bool? = { KillProcessSupport.isInBackground($0) }
    var setBackground: (_ on: Bool, _ pid: pid_t, _ start: UInt64) -> String? = {
        KillProcessSupport.setBackground($0, pid: $1, expectedStart: $2, responsible: { LiveProcessFacts.responsiblePID(of: $0) })
    }
    /// Knows no app unless the windows ask for `.live`, so that no test reaches one by leaving it out.
    var apps = ProcessApps()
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
        /// #3670: they are the others of a run that one program stopped.
        var isWithout = false
        var title: String { isWithout ? "Go On without It\u{2026}" : "\(action.verb) \(ids.count == 1 ? "It" : "Them") Too\u{2026}" }
    }
    let id: ProcessIdentity
    let text: String
    /// Still there, or still as it was. The line goes when the program does.
    var isRunning = false
    var offersForce = false
    /// #3231: its row is hidden by the search or a rule of the View menu: "Show It".
    var isHidden = false
    var more: More?
    /// #3639: what failed; nil: the line is not about that, or a second try is no use.
    var again: ProcessAction?

    static func refused(_ target: EndTarget, _ why: String) -> EndNote {
        EndNote(id: target.id, text: "\(target.label) was left alone: \(why)")
    }
    /// `asApp` (#3136): it was asked to quit as by its own menu, so it may have put a question of its own.
    static func running(_ target: EndTarget, _ action: ProcessAction, asApp: Bool = false) -> EndNote {
        let state = action == .resume ? "suspended" : "running", time = action.ends ? "5 seconds" : "1 second"
        return EndNote(id: target.id, text: "\(target.label) is still \(state) \(time) after \(action.verb)"
                           + (asApp ? ". It may be asking you something." : ""),
                       isRunning: true, offersForce: action == .end)
    }
    /// #3156: a helper of an app that was asked to quit and is still there.
    static func stays(_ target: EndTarget, with app: EndTarget) -> EndNote {
        EndNote(id: target.id, text: "\(target.label) was left alone: \(app.label) is still running", isRunning: true, offersForce: true)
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
    /// #3136: how many of them were apps when the question was made; what each one gets is decided at the answer.
    var apps = 0
    /// #3670: programs of root and of other users, in ProcessOthersEnd.swift.
    var others = OthersAsked()
    /// #3671: the helper is on, so a lower priority need not stay.
    var canRaise = false

    var force: Bool { action == .forceEnd }
    var verb: String { root == nil ? ownVerb ?? action.verb : "\(action.verb) Tree" }
    var title: String {
        if let root {
            return "\(action.verb) the tree of \(root.label), \(targets.count == 1 ? "1 program" : "\(targets.count) programs")?"
        }
        if let ownTitle { return ownTitle }
        if count == 1, let only = targets.first?.label ?? others.labels.first { return "\(verb) \(only)?" }
        return "\(verb) \(count) programs?"
    }
    /// Empty for one program: the title has its name.
    var names: [String] { count == 1 && root == nil ? [] : Self.cut(targets.map(\.label), Self.mostNames) }
    var warning: String {
        let one = count == 1
        switch action {
        case .end where apps == count:
            return one ? "It is asked to quit, as with Quit in its menu. It may ask you about unsaved work."
                : "They are asked to quit, as with Quit in their menus. They may ask you about unsaved work."
        case .end where apps > 0:
            return "They are asked to quit. An app may ask you about unsaved work, as with Quit in its menu; in the others it may be lost."
        case .end: return "\(one ? "It is" : "They are") asked to quit. Unsaved work may be lost."
        case .forceEnd: return "\(one ? "It ends" : "They end") at once. Unsaved work is lost."
        case .suspend: return one ? "It stops until you resume it. Its windows do not answer."
            : "They stop until you resume them. Their windows do not answer."
        case .resume: return one ? "It goes on." : "They go on."
        case .restart: return "It is asked to quit and opened again. Unsaved work may be lost. Keep this window open until it is back."
        case .lower: return priorityWarning
        case .background(let on): return on ? "Slower, so that other programs go first." : "At full speed again."
        }
    }
    var hidden: String? {
        guard below > 0 else { return nil }
        let place = count == 1 ? "below it" : "below them", ends = action.ends
        return below == 1 ? "1 program \(place) is \(ends ? "not ended" : "left as it is")."
            : "\(below) programs \(place) are \(ends ? "not ended" : "left as they are")."
    }
    var leftOut: [String] { Self.cut(refused, Self.mostRefused) }
    var spoken: String { ([title] + names + [othersLine].compactMap { $0 } + othersNames + [warning, risk, hidden, others.tooMany].compactMap { $0 } + leftOut).joined(separator: " ") }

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
    /// #3670: what stands in its place while macOS asks for the password. `others` sets it. nil there: programs of others are left alone.
    @Published var othersCard: OthersCard?
    var others: ProcessOthersEnd? { didSet { others?.actions = self } }
    var isAsking: Bool { question != nil || deciding != nil || othersCard != nil }
    @Published var notes: [EndNote] = [] { didSet { recount() } }
    /// #3639, in ProcessTryAgain.swift: the lines that "Try Again" is about.
    @Published var failed: [EndNote] = []
    /// What it has still to do after the open question, each action once.
    var trying: [(action: ProcessAction, ids: [ProcessIdentity])] = []
    /// Counts the questions: the next one starts with a new card, its mark on Cancel.
    private(set) var posed = 0
    @Published private(set) var selection = EndSelection()
    @Published private(set) var isCardOpen = false
    @Published private(set) var card: ProcessCardContent?
    private(set) var selected: [ProcessIdentity] = []

    /// #3122: opens a program's own window, given its row and the last reading, or says why not.
    var properties: ((ProcessRow, [ProcessRow]) -> String?)?
    /// #3430: opens the small window of a program that has ended and is still shown for its second, or says why not.
    var ended: ((ProcessIdentity) -> String?)?
    /// #3103: opens the window Why Is It Stuck, or says why not.
    var stuck: ((ProcessRow) -> String?)?
    /// #3235: opens the window Search Stacks with these programs, or says why not.
    var stacks: (([ProcessRow]) -> String?)?
    /// #3210: the entry "Open in Process Lab"; nil: that extension is off.
    var lab: ((ProcessRow) -> NSMenuItem?)?
    /// #3155: the entry "Service" of its menu; nil: there is none for it.
    var service: ((ProcessRow) -> NSMenuItem?)?
    /// #3150: the entry "Window"; nil: there is none.
    var windows: ProcessWindowAccess?
    /// The table sets both: the keys go back to it, and it selects a row.
    var giveKeys: (() -> Void)?, pick: ((ProcessIdentity) -> Void)?
    /// #3441: several rows at once.
    var pickAll: (([ProcessIdentity]) -> Void)?
    /// #3231: to a row that may be hidden; and what hides it goes, then it is chosen. The model sets both.
    var goTo: ((ProcessIdentity) -> Void)?, showHidden: ((ProcessIdentity) -> Void)?
    var announce: (String) -> Void = { _ in }
    /// #3025: the wait after a sent End is over; the model reads once, also while paused, so that ended rows go.
    var onWaited: (() -> Void)?
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    /// #3237: the window of the Finder about a file; false: the Finder did not take it.
    var showInfo: (URL) -> Bool = { ProcessFinderInfo.show($0) }
    /// #3229: the only way from here to a browser, and the engine that is asked.
    var browse: (URL) -> Void = { address in
        guard NSClassFromString("XCTestCase") == nil else { return }
        NSWorkspace.shared.open(address)
    }
    var engine: () -> ProcessSearchEngine = { .usual }

    private var reading: [ProcessRow] = [], rows: [FlatRow] = []
    // Not private from here on: ProcessAppActions.swift (#3136) is the other half of this class.
    let signals: ProcessSignals
    let pause: ProcessInspectorModel.Pause
    var waits: [Int: Task<Void, Never>] = [:]
    /// The newest signal sent to a program; an older one's wait says nothing about it.
    var newest: [ProcessIdentity: Int] = [:]
    /// #3136: apps that were asked to quit and are opened again when they have ended.
    var restarting: Set<ProcessIdentity> = []
    /// #3156: ended by Force End, in this window or in another one: a Restart that waits for one of them is over.
    static var forced: Set<ProcessIdentity> = []
    /// #3156: this window has not every program in its last reading, so a question takes a reading of its own.
    var readsBelow = false
    /// #3543: "Ask before Ending a Program". Without a window that says otherwise, it is on.
    var asks: () -> Bool = { true }
    /// A reading is on its way that says whether this has to be asked about.
    private(set) var deciding: EndQuestion?
    /// #3093: programs a line names that the last reading may not have yet.
    private var started: [ProcessIdentity: ProcessRow] = [:]
    var round = 0
    private(set) var isStopped = false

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
        (giveKeys, pick, goTo, showHidden) = (nil, nil, nil, nil)
        pickAll = nil
        (question, deciding) = (nil, nil)
        others?.stop()
        trying = []
        notes = []
        card = nil
        selection = EndSelection()
        (reading, rows, selected) = ([], [], [])
        started = [:]
        restarting = []
    }

    // MARK: what the table shows

    func take(_ reading: [ProcessRow], _ rows: [FlatRow]) {
        (self.reading, self.rows) = (reading, rows)
        recount()
        if others?.hasTurned == true { reselect() }
        guard notes.contains(where: \.isRunning) else { return }
        let there = Set(reading.map(\.id))
        let left = notes.filter { !$0.isRunning || there.contains($0.id) }
        if left != notes { notes = left }
    }

    func select(_ ids: [ProcessIdentity]) {
        guard ids != selected, !isStopped else { return }
        selected = ids
        reselect()
        fillCard()
    }

    private func reselect() {
        others?.looked()
        let now = EndSelection(count: selected.count, refusal: refusal(selected))
        if now != selection { selection = now }
    }

    /// nil: at least one of them may be ended.
    func refusal(_ ids: [ProcessIdentity]) -> String? {
        var first: String?
        for id in ids {
            guard let why = signals.refusal(id.pid), others?.takes(why) != true else { return nil }
            first = first ?? others?.words(why) ?? why
        }
        return first
    }

    // MARK: ending, suspending, resuming

    func refusal(_ action: ProcessAction, _ row: ProcessRow) -> String? {
        let pid = row.id.pid
        switch action {
        case .suspend: return signals.suspendRefusal(pid)
        case .lower, .background(true): return signals.suspendRefusal(pid).map(KillProcessSupport.whyNotSlowed)
        case .restart: return restartRefusal(row)
        case .end, .forceEnd, .resume, .background(false): return signals.refusal(pid)
        }
    }

    func concerns(_ action: ProcessAction, _ row: ProcessRow, inTree tree: Bool) -> Bool {
        if case .lower(let nice) = action, nice == self.nice(row) || raises(action, row) && others?.raises(to: nice) != true { return false }
        return action.concerns(row, inTree: tree)
    }

    /// #3671: a higher priority than it has, which only an administrator may give.
    private func raises(_ action: ProcessAction, _ row: ProcessRow) -> Bool { if case .lower(let nice) = action { nice < self.nice(row) } else { false } }

    /// Refused only because of the user, and the helper can do it.
    func isForHelper(_ action: ProcessAction, _ row: ProcessRow) -> Bool { refusal(action, row).map { others?.takes($0, action) == true } ?? false }

    /// In the order of `ids`; one that has ended, and its row is gone, is left out.
    func known(_ ids: [ProcessIdentity]) -> [ProcessRow] {
        let wanted = Set(ids)
        var known = started.filter { wanted.contains($0.key) && signals.start($0.key.pid) == $0.key.startedMicroseconds }
        for row in reading where wanted.contains(row.id) { known[row.id] = row }
        return ids.compactMap { known[$0] }
    }

    /// #3093: why the menu's entry is grey; nil: it can be done.
    func obstacle(_ action: ProcessAction, tree: Bool = false, _ ids: [ProcessIdentity]) -> String? {
        if tree, ids.count != 1 { return "select one program" }
        if action == .restart, ids.count != 1 { return "select one app" }
        var rows = known(ids)
        guard let root = rows.first else { return "it has ended" }
        if tree {
            if let why = refusal(action, root) { return why }
            rows = FlatTree.branch(of: [root.id], in: reading)
            if rows.count < 2 { return "no program is below it" }
        }
        let concerned = rows.filter { concerns(action, $0, inTree: tree) }
        var first: String?
        for row in concerned {
            guard let why = refusal(action, row), tree || others?.takes(why, action) != true else { return nil }
            first = first ?? (tree ? why : others?.words(why, action) ?? why)
        }
        if let first { return first }
        if case .lower(let nice) = action, rows.contains(where: { $0.state != .zombie }) {
            return rows.allSatisfy { self.nice($0) == nice } ? "\(rows.count == 1 ? "it has" : "they have") this priority already"
                : others?.words(KillProcessSupport.cannotRaise, action) ?? KillProcessSupport.cannotRaise
        }
        if action != .resume, !rows.contains(where: { $0.state == .stopped }) { return "it has ended" }
        return "\(rows.count == 1 ? "it is" : "they are") \(action == .resume ? "not suspended" : "already suspended")"
    }

    func ask(force: Bool, _ ids: [ProcessIdentity]) { ask(force ? .forceEnd : .end, ids) }

    /// `ids` are the rows' own: pid and start time as the person saw them, never read again for the question.
    /// `tree`: one program and all below it in the last reading, also what is hidden. Resume does not ask.
    func ask(_ action: ProcessAction, tree: Bool = false, _ ids: [ProcessIdentity]) {
        guard !isAsking, !isStopped, !(tree || action == .restart) || ids.count == 1 else { return }
        let wanted = Set(ids)
        var rows = known(ids), root: EndTarget?
        if tree {
            guard let row = rows.first else { return }
            let target = EndTarget(id: row.id, name: row.shownName)
            if let why = refusal(action, row) { return say([.refused(target, why)], action) }
            root = target
            rows = FlatTree.branch(of: wanted, in: reading)
        }
        var targets: [EndTarget] = [], refused: [EndNote] = [], stay: [String] = [], foreign: [ProcessRow] = [], own: Set<ProcessIdentity> = []
        func leave(_ target: EndTarget, _ why: String) {
            refused.append(.refused(target, why))
            stay.append("\(target.label) is left alone: \(why)")
        }
        for row in rows where concerns(action, row, inTree: tree) {
            if case .background(let on) = action, signals.isInBackground(row.id.pid) == on { continue }
            let target = EndTarget(id: row.id, name: row.shownName)
            if let why = refusal(action, row) {
                if tree, KillProcessSupport.goneReasons.contains(why) { continue }      // since the reading
                if !tree, others?.takes(why, action) == true { foreign.append(row); continue }
                leave(target, !tree ? others?.words(why, action) ?? why : why)
            } else if raises(action, row) {
                foreign.append(row)
                own.insert(row.id)
            } else {
                targets.append(target)
            }
        }
        let raised = Set(foreign.filter { raises(action, $0) }.map(\.id))
        // #3670: their numbers are read now and never again, so the card, the run and the person speak about the same programs.
        let (asked, not) = foreign.isEmpty ? (OthersAsked(), []) : others?.asked(foreign, own: own, raised: raised) ?? (OthersAsked(), [])
        for (target, why) in not { leave(target, why) }
        if targets.isEmpty, asked.ones.isEmpty {                    // by a key; the entry and the buttons are dimmed
            // #3156: it has ended for a Restart, and the person does not want it back.
            if action == .forceEnd { Self.forced.formUnion(rows.filter { KillProcessSupport.goneReasons.contains(refusal(action, $0) ?? "") }.map(\.id)) }
            return say(refused, action)
        }
        if action == .resume {
            if tree { targets.reverse() }       // a parent goes on after its children
            return begin(EndQuestion(action: action, targets: targets, refused: stay, root: root), refused)
        }
        // Not counted: a program with a row of its own, and one that was selected too.
        var below = 0
        if !tree, action != .restart {
            let closed = Set(self.rows.lazy.filter { $0.hasChildren && !$0.isOpen && !wanted.contains($0.id) }.map(\.id)), rows = self.rows
            below = FlatTree.hidden(below: Set(targets.map(\.id) + asked.ids), in: reading, without: wanted.union(rows.lazy.map(\.id)),
                                    closed: closed)
        }
        var new = EndQuestion(action: action, targets: targets, refused: stay, below: below)
        new.others = asked
        // The helper raises no program of macOS.
        if case .lower = action { new.canRaise = others?.raises(to: 0) == true && !rows.contains { ids.contains($0.id) && ProcessRowTraits.isOfMacOS($0) } }
        if let root { (new.root, new.known) = (root, Set(rows.map(\.id))) }
        if action == .end { new.apps = targets.filter { isAskedAsApp($0, root) }.count }
        if asked.ones.isEmpty, whyAsked(action, tree: tree, ids, in: reading) == nil { return readsBelow ? decide(new, ids) : atOnce(new) }      // #3543
        pose(new, wanted)
    }

    private func pose(_ new: EndQuestion, _ wanted: Set<ProcessIdentity>) {
        posed += 1
        question = new
        announce(new.spoken)
        if readsBelow, new.root == nil, new.action != .restart { readBelow(new, wanted) }
    }

    /// #3543: whether the entry of the menu has the three dots of a question.
    func isAsked(_ action: ProcessAction, tree: Bool, _ ids: [ProcessIdentity]) -> Bool { readsBelow || whyAsked(action, tree: tree, ids, in: reading) != nil }

    /// #3543: what the question would have been about, done without it.
    private func atOnce(_ new: EndQuestion) {
        if new.action == .end || new.action == .suspend { announce(new.targets.map { "\(new.verb) \($0.label)" }.joined(separator: ". ")) }
        begin(new)
    }

    /// #3543: this window does not know what runs in the program, so the reading that it takes for a question comes first. Without
    /// one the person is asked.
    private func decide(_ new: EndQuestion, _ ids: [ProcessIdentity]) {
        deciding = new
        round += 1
        let round = round, list = signals.list
        waits[round] = Task { [weak self] in
            let all = await list()
            guard let self, !Task.isCancelled else { return }
            waits[round] = nil
            deciding = nil
            guard !isStopped, question == nil else { return }
            if let all, whyAsked(new.action, ids, in: all) == nil { atOnce(new) } else { pose(new, Set(ids)) }
            goOn()
        }
    }

    /// #3156: the question is on screen meanwhile. If this reading fails, or the question has gone, nothing is changed.
    private func readBelow(_ asked: EndQuestion, _ wanted: Set<ProcessIdentity>) {
        round += 1
        let round = round, list = signals.list
        waits[round] = Task { [weak self] in
            let all = await list()
            guard let self, !Task.isCancelled else { return }
            waits[round] = nil
            guard let all, question == asked else { return }
            let below = FlatTree.hidden(below: Set(asked.targets.map(\.id) + asked.others.ids), in: all, without: wanted)
            guard below != asked.below else { return }
            question?.below = below
            if let hidden = question?.hidden { announce(hidden) }
        }
    }

    /// The button of a line. Without anything left to ask about, the line goes.
    func askMore(_ note: EndNote) {
        guard let more = note.more, !isAsking else { return }
        let before = notes
        ask(more.action, more.ids)
        if question == nil, notes == before { notes.removeAll { $0.id == note.id } }
    }

    func answer(_ yes: Bool) {
        guard let asked = question else { return }
        question = nil
        giveKeys?()
        guard yes, !isStopped else { return trying = [] }       // #3639: Cancel is for all that was still to come
        begin(asked)
        if !asked.others.ones.isEmpty { others?.start(asked) }
        goOn()
    }

    private func begin(_ asked: EndQuestion, _ refused: [EndNote] = []) {
        if asked.action == .restart { return asked.targets.forEach { restart($0) } }
        let ids = Set(asked.targets.map(\.id) + asked.others.ids)
        // The line that asked goes too, also when its first program has ended meanwhile.
        notes.removeAll { ids.contains($0.id) || !ids.isDisjoint(with: $0.more?.ids ?? []) }
        if case .lower(let nice) = asked.action { return lower(asked, to: nice) }
        if case .background(let on) = asked.action { return setBackground(on, asked.targets.map(\.id)) }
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
            !asked.known.contains($0.id) && asked.action.concerns($0, inTree: true) && refusal(asked.action, $0) == nil
        }
        for row in new { started[row.id] = row }
        let line = EndNote.started(new.map { EndTarget(id: $0.id, name: $0.shownName) }, asked.action)
        send(asked, round, [line].compactMap { $0 })
    }

    /// #3156: an app is asked first; what belongs to it waits for its answer.
    private func send(_ asked: EndQuestion, _ round: Int, _ lines: [EndNote]) {
        let above = appsAbove(asked)
        let refused = lines + deliver(asked, asked.targets.filter { above[$0.id] == nil }, round)
        say(refused + asked.targets.flatMap { app in
            hold(asked.targets.filter { above[$0.id] == app.id }, for: app, asked, isAsked: newest[app.id] == round)
        }, asked.action)
    }

    /// The answer: a line for each that was refused.
    private func deliver(_ asked: EndQuestion, _ targets: [EndTarget], _ round: Int) -> [EndNote] {
        let action = asked.action
        var sent: [EndTarget] = [], refused: [EndNote] = [], apps: Set<ProcessIdentity> = []
        for target in targets {
            let asApp = action == .end && isAskedAsApp(target, asked.root)
            let why = asApp ? signals.quit(target.id.pid, target.id.startedMicroseconds ?? 0) : signal(action, target)
            if action == .forceEnd, why.map(KillProcessSupport.goneReasons.contains) ?? true { Self.forced.insert(target.id) }
            if let why {
                if asked.root != nil, KillProcessSupport.goneReasons.contains(why) { continue }     // with its parent, say
                refused.append(why == KillProcessSupport.quitNotTaken ? .notTaken(target) : .refused(target, why))
            } else {
                if asApp { apps.insert(target.id) }
                sent.append(target)
                newest[target.id] = round
            }
        }
        watch(sent, action, round, apps)
        return refused
    }

    /// The look after a moment, at programs that got it in this round.
    private func watch(_ sent: [EndTarget], _ action: ProcessAction, _ round: Int, _ apps: Set<ProcessIdentity>) {
        guard !sent.isEmpty else { return }
        let pause = pause, time = action.ends ? Self.patience : Self.moment
        waits[round] = Task { [weak self, sent, apps] in
            do { try await pause(time) } catch { return }
            if Task.isCancelled { return }
            self?.look(at: sent, action, round, apps)
        }
    }

    /// #3670: the helper did it to these.
    func wasSent(_ action: ProcessAction, to targets: [EndTarget]) {
        round += 1
        for target in targets { newest[target.id] = round }
        watch(targets, action, round, [])
    }

    /// #3156: which of the asked apps another one belongs to: it stands below it, or its file is in the app's bundle.
    /// Of several, one inside the other, the outermost.
    private func appsAbove(_ asked: EndQuestion) -> [ProcessIdentity: ProcessIdentity] {
        guard asked.action == .end, asked.targets.count > 1 else { return [:] }
        let files = Dictionary(known(asked.targets.map(\.id)).map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
        let apps = asked.targets.filter { isAskedAsApp($0, asked.root) }.map { app in
            (id: app.id, below: Set(FlatTree.branch(of: [app.id], in: reading).map(\.id)), folder: signals.apps.bundle(app.id.pid).map { $0.path + "/" })
        }
        func above(_ id: ProcessIdentity) -> ProcessIdentity? {
            let others = apps.filter { $0.id != id }
            if let app = others.first(where: { $0.below.contains(id) }) { return app.id }
            guard let file = files[id] ?? nil else { return nil }
            let own = apps.first { $0.id == id }?.folder            // another copy of the same app does not stand above it
            return others.first { $0.folder.map { $0 != own && file.hasPrefix($0) } ?? false }?.id
        }
        var result: [ProcessIdentity: ProcessIdentity] = [:]
        for target in asked.targets {
            var top = target.id, seen: Set = [target.id]
            while let next = above(top) {
                top = next
                if !seen.insert(next).inserted { break }        // each belongs to the other, as two copies of one app do
            }
            if top != target.id { result[target.id] = top }
        }
        return result
    }

    /// #3156: the helpers of an app get nothing while it is there. The answer: a line for each that is left alone now.
    private func hold(_ helpers: [EndTarget], for app: EndTarget, _ asked: EndQuestion, isAsked: Bool) -> [EndNote] {
        guard !helpers.isEmpty else { return [] }
        if !isAsked, isThere(app) { return helpers.filter(isThere).map { .stays($0, with: app) } }
        round += 1
        let round = round, pause = pause
        for helper in helpers { newest[helper.id] = round }     // a later action on one of them takes it out of this
        waits[round] = Task { [weak self] in
            for _ in 0..<Self.restartLooks {
                guard let self, !Task.isCancelled else { return }
                if !isThere(app) { break }
                do { try await pause(Self.restartStep) } catch { return }
            }
            if Task.isCancelled { return }              // the window closed: nothing is sent
            self?.release(helpers, of: app, asked, round)
        }
        return []
    }

    /// The app has gone, or it is still there after a minute. A helper that went with it is left out, also when its number
    /// is another program's now.
    private func release(_ helpers: [EndTarget], of app: EndTarget, _ asked: EndQuestion, _ round: Int) {
        waits[round] = nil
        let mine = helpers.filter { newest[$0.id] == round }
        for helper in mine { newest[helper.id] = nil }
        let left = mine.filter(isThere)
        if isThere(app) { return say(left.map { .stays($0, with: app) }, asked.action) }
        guard !left.isEmpty else { onWaited?(); return }
        self.round += 1
        send(EndQuestion(action: asked.action, targets: left, refused: []), self.round, [])
    }

    /// #3136: never with its tree. An app may ask about unsaved work and stay, and its helpers would have got the signal by then.
    private func isAskedAsApp(_ target: EndTarget, _ root: EndTarget?) -> Bool {
        root == nil && signals.apps.isApp(target.id.pid)
    }

    /// nil: sent, or somebody else has already suspended or resumed it.
    private func signal(_ action: ProcessAction, _ target: EndTarget) -> String? {
        // 0: the start time cannot be said, and no process started then, so the guard refuses.
        guard let suspends = action.suspends else {
            guard action.ends else { return "not a signal" }        // never a kill for an action that is none
            return signals.kill(target.id.pid, action == .forceEnd, target.id.startedMicroseconds ?? 0)
        }
        if isThere(target), signals.isSuspended(target.id.pid) == suspends { return nil }
        return signals.setSuspended(suspends, target.id.pid, target.id.startedMicroseconds ?? 0)
    }

    func isThere(_ target: EndTarget) -> Bool { (signals.start(target.id.pid) ?? others?.start(target.id.pid)) == target.id.startedMicroseconds }

    private func look(at sent: [EndTarget], _ action: ProcessAction, _ round: Int, _ apps: Set<ProcessIdentity>) {
        waits[round] = nil
        let mine = sent.filter { newest[$0.id] == round }
        for target in mine { newest[target.id] = nil }
        let there = mine.filter(isThere)
        if let suspends = action.suspends {
            let done = there.filter { signals.isSuspended($0.id.pid) == suspends }.count
            say(there.filter { signals.isSuspended($0.id.pid) == !suspends }.map { .running($0, action) }, action,
                first: done == 0 ? nil : "\(suspends ? "Suspended" : "Resumed") \(done == 1 ? "1 program" : "\(done) programs")")
        } else {
            // A suspended app cannot ask anything.
            say(there.map { .running($0, action, asApp: apps.contains($0.id) && signals.isSuspended($0.id.pid) != true) }, action)
        }
        if !mine.isEmpty { onWaited?() }        // a newer action's wait reads for the others
    }

    /// `first`: what VoiceOver hears before the lines, or alone. `action`: what failed; `isFinal`: for good (#3639).
    func say(_ lines: [EndNote], _ action: ProcessAction? = nil, first: String? = nil, isFinal: Bool = false) {
        let new = lines.map { line in
            var line = line
            if line.more == nil, !isFinal { line.again = action }
            return line
        }
        let plain = new.filter { $0.more == nil }.map(\.text)
        let words = [first].compactMap { $0 } + (plain.count <= 3 ? plain : ["\(plain.count) programs were not \((action ?? .end).done)"])
            + new.filter { $0.more != nil }.map(\.text)
        if !new.isEmpty {
            let ids = Set(new.map(\.id))
            notes = notes.filter { !ids.contains($0.id) } + new
        }
        if !words.isEmpty { announce(words.joined(separator: ". ")) }
    }

    func clearNotes() { (notes, started, trying) = ([], [:], []) }

    /// #3095: "Highlight" and "Collapse by Default" of the row menu. nil: there is nowhere to keep them.
    var noteItems: (([ProcessIdentity]) -> [NSMenuItem])?

    /// A line about one program that is not about ending it.
    func tell(_ id: ProcessIdentity, _ text: String) { say([EndNote(id: id, text: text)]) }

    /// #3231: lines about hidden rows go when the row is no longer hidden.
    func dropHidden(unless isHidden: (ProcessIdentity) -> Bool) {
        let left = notes.filter { !$0.isHidden || isHidden($0.id) }
        if left != notes { notes = left }
    }

    /// #3167: that line is over.
    func untell(_ id: ProcessIdentity) { if notes.contains(where: { $0.id == id }) { notes.removeAll { $0.id == id } } }

    // MARK: its own window (#3122)

    /// One program at a time; with several selected nothing opens.
    func openProperties(_ ids: [ProcessIdentity]) {
        guard ids.count == 1, let id = ids.first else { return }
        if let row = reading.first(where: { $0.id == id }) { return open(row) }
        if !isStopped, let why = ended?(id) { tell(id, why) }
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
            new = ProcessCardContent(row, in: reading)
        }
        if new != card { card = new }
    }

    func showInFinder() {
        guard let card, let path = card.file else { return }
        showInFinder(path, of: card.id, card.name)
    }
    private func showInFinder(_ path: String, of id: ProcessIdentity, _ name: String) {
        guard FileManager.default.fileExists(atPath: path) else {
            return say([EndNote(id: id, text: "The file of \(name) (\(id.pid)) is no longer there")])
        }
        reveal(URL(fileURLWithPath: path))
    }

    // MARK: from the row menu (#3229)

    /// Why the entry is grey; nil: it can be done.
    func finderObstacle(_ ids: [ProcessIdentity]) -> String? {
        if ids.count != 1 { return "select one program" }
        guard let row = known(ids).first, row.state != .zombie else { return "it has ended" }
        return (row.path ?? "").isEmpty ? "macOS does not give its path" : nil
    }
    /// The row as it was when the menu opened: its file is there also when it has ended meanwhile.
    func showInFinder(_ row: ProcessRow) {
        guard !isStopped, let path = row.path, !path.isEmpty else { return }
        showInFinder(path, of: row.id, row.shownName)
    }
    /// By key. false: there is nothing to show.
    func showInFinder(_ ids: [ProcessIdentity]) -> Bool {
        guard finderObstacle(ids) == nil, let row = known(ids).first else { return false }
        showInFinder(row)
        return true
    }

    func searchObstacle(_ ids: [ProcessIdentity]) -> String? {
        if ids.count != 1 { return "select one program" }
        guard let row = known(ids).first else { return "it has ended" }
        return ProcessSearchEngine.usual.address(of: row.name) == nil ? "it has no name" : nil
    }
    func searchOnline(_ row: ProcessRow, with engine: ProcessSearchEngine) {
        guard !isStopped, let address = engine.address(of: row.name) else { return }
        browse(address)
    }
}
