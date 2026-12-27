import Combine
import Foundation
import ProsperDCH

// #2909 (#2901, piece C3): the cleanup window's model, without a window. IT ONLY READS. It says where to look, runs one look
// when the person asks, and turns the answer into rows of plain values. The words are in CleanupWords.

enum CleanupStarts {
    /// The folders of this Mac's sessions and History records, and those of the agents in the records, each once.
    static func folders(sessions: [AgentSession], history: [DchHistoryRecord]) -> [String] {
        var seen: Set<String> = []
        let all = sessions.filter { $0.key.remoteHost == nil }.map(\.cwd)
            + history.filter { $0.key.remoteHost == nil }.flatMap { [$0.cwd, $0.agent?.cwd ?? ""] }
        return all.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

/// One thing the look found. Every text is ready to draw: what came from outside went through OutsideText.
struct CleanupRow: Equatable, Identifiable, Sendable {
    /// `mainFolder`: kept too, but nothing could ever change that, so it stands apart (#3079).
    enum Group: Equatable, Sendable { case unused, kept, mainFolder }

    /// The same from one look to the next. Not to be drawn.
    var id: String
    let path: String
    let kind: String
    /// Empty when it was not measured, and so is `lastChange`: no answer is not told. One that was tried and failed has words.
    let size: String
    let lastChange: String
    let group: Group
    /// Unused: each source with its answer. Kept: every reason.
    let facts: [String]
    /// What would be lost; nil for what is kept, where nobody has shown that all of it is in git.
    let lost: String?
    /// On disk as far as it was measured, nil when it was not; for the order.
    let bytes: Int64?
}

extension CleanupRow {
    init(_ v: CleanupVerdict, now: Date) {
        let build = v.item.kind != .workCopy
        id = (build ? "build:" : "copy:") + v.item.path
        path = CleanupWords.path(v.item.path)
        kind = CleanupWords.kind(v.item.kind)
        size = v.judged.measure.map { CleanupWords.size($0) } ?? ""
        lastChange = v.judged.measure.map { CleanupWords.lastChange($0.lastChange, now) } ?? ""
        group = Self.group(offered: v.offered, v.why)
        facts = v.offered ? CleanupWords.facts(v, now: now)
            : CleanupWords.capped(v.why.map { CleanupWords.reason($0, item: v.item.path, now: now) })
        lost = v.offered ? CleanupWords.lost(v.lost) : nil
        bytes = v.judged.measure?.bytes
    }

    /// A main folder is one whatever else is said of it.
    static func group(offered: Bool, _ why: [CleanupVerdict.Reason]) -> Group {
        offered ? .unused : why.contains(.found(.mainCopy)) ? .mainFolder : .kept
    }

    /// Unused first, then the kept ones, the largest first in both: that could give back the most. What was not measured comes
    /// after what was, by path. Then the main folders by path. An id that is there twice gets a number.
    static func arranged(_ rows: [CleanupRow]) -> [CleanupRow] { arranged(rows.map { (row: $0, with: ()) }).map { $0.row } }

    /// Each row keeps what came with it.
    static func arranged<With>(_ rows: [(row: CleanupRow, with: With)]) -> [(row: CleanupRow, with: With)] {
        let unused = rows.filter { $0.row.group == .unused }.sorted { ($1.row.space, $0.row.id) < ($0.row.space, $1.row.id) }
        let kept = rows.filter { $0.row.group == .kept }.sorted {
            ($1.row.space, $0.row.path, $0.row.id) < ($0.row.space, $1.row.path, $1.row.id)
        }
        let main = rows.filter { $0.row.group == .mainFolder }.sorted { ($0.row.path, $0.row.id) < ($1.row.path, $1.row.id) }
        var times: [String: Int] = [:]
        return (unused + kept + main).map { one in
            var row = one.row
            let n = times[row.id, default: 0] + 1
            times[row.id] = n
            if n > 1 { row.id += "\0\(n)" }   // no path holds a NUL
            return (row, one.with)
        }
    }

    /// For the order: not measured is less than nothing.
    private var space: Int64 { bytes ?? -1 }

    /// The same row as one that is kept.
    func kept(_ why: [String]) -> CleanupRow {
        CleanupRow(id: id, path: path, kind: kind, size: size, lastChange: lastChange, group: .kept, facts: why, lost: nil, bytes: bytes)
    }
}

/// The answer of one look as the window shows it.
struct CleanupList: Equatable, Sendable {
    static let mostSkipped = 20

    /// In the order to be drawn.
    private(set) var rows: [CleanupRow]
    /// Folders that were not searched, a line each, by path; the first `mostSkipped`.
    let skipped: [String]
    let skippedCount: Int
    /// To be said once, above the rows.
    private(set) var notes: [String]

    init(rows: [CleanupRow], skipped: [String: CleanupKept] = [:], notes: [String] = []) {
        self.rows = CleanupRow.arranged(rows)
        self.skipped = skipped.sorted { $0.key < $1.key }.prefix(Self.mostSkipped).map { CleanupWords.skipped($0.key, $0.value) }
        skippedCount = skipped.count
        self.notes = notes
    }

    /// `rows`: those of `looked`.
    init(_ looked: CleanupLooked, rows: [CleanupRow], historyWasRead: Bool) {
        var dch: String?
        for case .needsDch(let version) in looked.verdicts.lazy.flatMap(\.use.unclear) { dch = version; break }
        self.init(rows: rows, skipped: looked.skipped,
                  notes: [dch.map(CleanupWords.needsDch), historyWasRead ? nil : CleanupWords.noHistory].compactMap { $0 })
    }

    /// After a removal. The ids stay as they are: each is there once already.
    func with(_ rows: [CleanupRow], notes: [String]) -> CleanupList {
        var list = self
        list.rows = CleanupRow.arranged(rows)
        list.notes = notes
        return list
    }
}

/// Letting go of the model ends the look, and a removal as far as the engine obeys. Nothing starts a look but `look()`, and
/// nothing a removal but `yes`.
@MainActor
final class CleanupModel: ObservableObject {
    enum State: Equatable {
        case notLooked, looking(since: Date), looked(at: Date, CleanupList), stopped
    }

    /// Takes one item away. It calls `begins` when a cancel is no longer obeyed; see CleanupRemover.
    typealias Remove = @Sendable (_ shown: CleanupVerdict, _ starts: [String], _ begins: @escaping @Sendable () -> Void) async -> CleanupOutcome

    /// The look itself; it tells what it is doing as often as it likes.
    typealias Find = @Sendable (_ starts: [String], _ tell: @escaping CleanupProgress.Tell) async -> CleanupLooked

    @Published private(set) var state = State.notLooked
    /// #3081: what the look is doing; nil when none is under way.
    @Published private(set) var progress: CleanupProgress?
    /// One at a time.
    @Published private(set) var removal = CleanupRemoval.nothing
    /// By the id of the row, until the next look.
    @Published private(set) var said: [String: CleanupSaid] = [:]
    /// The list of what was removed; nil until it was read once.
    @Published private(set) var past: CleanupPast?

    private let sessions: @MainActor () -> [AgentSession]
    private let reader: @MainActor () -> @Sendable () -> [DchHistoryRecord]?
    private let find: Find
    private let now: @Sendable () -> Date
    private let remove: Remove
    private let record: @Sendable () -> CleanupRecord.Read
    /// Held here alone; what it runs holds the model weakly.
    private var running: CleanupLook<Void>?
    /// Brings `progress` here from that look; held as `running` is.
    private var showing: CleanupLook<Void>?
    /// The page changes no more often than this.
    nonisolated static let between = Duration.milliseconds(250)
    private var turn = 0

    /// What each row of the present answer was made from.
    private var verdicts: [String: CleanupVerdict] = [:]
    /// The notes of the look itself; the lines about what went stand before them.
    private var notes: [String] = []
    /// What went since the look, the newest first.
    private var went: [(line: String, measure: CleanupFinder.Measure?)] = []
    /// The verdict the open question was made from.
    private var asked: CleanupVerdict?
    private var questions = 0
    /// Held here alone, as `running` is.
    private var removing: CleanupLook<Void>?
    private var removals = 0
    /// The page closed while it ran. Published: `canLook` depends on it.
    @Published private var letGo = false
    private var reading: CleanupLook<Void>?
    private var reads = 0

    /// `sessions`: the list as it is shown now. `reader`: asked when a look starts; what it gives reads History off the main
    /// thread, and says nil when it could not be read.
    init(sessions: @escaping @MainActor () -> [AgentSession], reader: @escaping @MainActor () -> @Sendable () -> [DchHistoryRecord]?,
         find: @escaping Find = { await CleanupModel.proof().look($0, tell: $1) },
         now: @escaping @Sendable () -> Date = { Date() },
         remove: @escaping Remove = CleanupModel.engine,
         record: @escaping @Sendable () -> CleanupRecord.Read = { CleanupRecord.standard.read() }) {
        self.sessions = sessions
        self.reader = reader
        self.find = find
        self.now = now
        self.remove = remove
        self.record = record
    }

    /// With a History that needs nothing from the main actor.
    convenience init(sessions: @escaping @MainActor () -> [AgentSession], history: @escaping @Sendable () -> [DchHistoryRecord]?,
                     find: @escaping Find = { await CleanupModel.proof().look($0, tell: $1) },
                     now: @escaping @Sendable () -> Date = { Date() },
                     remove: @escaping Remove = CleanupModel.engine,
                     record: @escaping @Sendable () -> CleanupRecord.Read = { CleanupRecord.standard.read() }) {
        self.init(sessions: sessions, reader: { history }, find: find, now: now, remove: remove, record: record)
    }

    /// The real one. In a test process it has no git, no dch and no list of programs.
    nonisolated static func proof() -> CleanupProof {
        let git = NSClassFromString("XCTestCase") == nil ? CleanupGit.find().map { CleanupGit(tool: $0) } : nil
        return CleanupProof(finder: CleanupFinder(git: git))
    }

    /// The one place that calls the engine; `yes` alone runs it.
    nonisolated static let engine: Remove = {
        await CleanupRemover().remove(shown: $0, starts: $1, begins: $2)
    }

    /// Blocking work on a thread of its own.
    nonisolated private static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: work()) } }
    }

    /// Whether `look()` would do anything: not beside a look, and not beside a removal of a page that is still open.
    var canLook: Bool {
        if case .looking = state { return false }
        if case .running = removal { return letGo }
        return true
    }

    /// The person asked. Nothing happens while a look or a removal is under way. An open question goes. A removal that a
    /// closed page let go of does not hold up a new look; its end then changes nothing here.
    func look() {
        guard canLook else { return }
        endRemoval()
        removing = nil
        removals += 1
        said = [:]
        verdicts = [:]
        went = []
        turn += 1
        progress = .history
        state = .looking(since: now())
        // Only the newest step waits; those that come faster than the page changes are passed over.
        let (steps, newest) = AsyncStream.makeStream(of: CleanupProgress.self, bufferingPolicy: .bufferingNewest(1)), number = turn
        showing = CleanupLook { [weak self] in
            for await step in steps {
                guard await self?.show(step, number) == true else { return }
                try? await Task.sleep(for: Self.between)
            }
        }
        let turn = turn, sessions = sessions(), history = reader(), find = find, now = now
        running = CleanupLook { [weak self] in
            let records = await Self.offMain(history)
            guard !Task.isCancelled else { return }
            let looked = await find(CleanupStarts.folders(sessions: sessions, history: records ?? [])) { newest.yield($0) }
            let time = now()
            let rows = CleanupRow.arranged(looked.verdicts.map { (row: CleanupRow($0, now: time), with: $0) })
            let list = CleanupList(looked, rows: rows.map { $0.row }, historyWasRead: records != nil)
            let verdicts = Dictionary(rows.map { ($0.row.id, $0.with) }, uniquingKeysWith: { a, _ in a })
            await self?.land(looked.stopped ? .stopped : .looked(at: time, list), looked.stopped ? [:] : verdicts, turn)
        }
    }

    /// For the Stop button and for a window that closes. An answer that is there stays. A question goes. A removal is
    /// cancelled: the engine obeys until its first line in the log, and what became of it is still said on its row.
    func stop() {
        if case .asking = removal { endRemoval() }
        if case .running = removal {
            letGo = true
            removing?.cancel()
        }
        guard case .looking = state else { return }
        turn += 1
        running = nil   // ends the question, the walk and dch's process
        endProgress()
        state = .stopped
    }

    /// false: that look was stopped, has ended, or another one runs. Nothing more of it is shown.
    private func show(_ step: CleanupProgress, _ turn: Int) -> Bool {
        guard turn == self.turn, case .looking = state else { return false }
        progress = step
        return true
    }

    private func endProgress() {
        showing = nil
        progress = nil
    }

    private func land(_ answer: State, _ verdicts: [String: CleanupVerdict], _ turn: Int) {
        guard turn == self.turn else { return }   // stopped, and perhaps started anew, while the answer was on its way
        running = nil
        endProgress()
        self.verdicts = verdicts
        if case .looked(_, let list) = answer { notes = list.notes }
        state = answer
    }

    // MARK: A removal

    /// Whether the row may be asked about, apart from what is under way.
    func offers(_ row: String) -> Bool {
        guard case .looked(_, let list) = state, verdicts[row] != nil else { return false }
        return list.rows.contains { $0.id == row && $0.group == .unused } && said[row]?.again != false
    }

    /// Opens the question; one that is open for another row goes.
    func ask(_ row: String) {
        if case .running = removal { return }
        guard offers(row), let v = verdicts[row] else { return }
        ask(row, v)
    }

    private func ask(_ row: String, _ v: CleanupVerdict, changed: [CleanupVerdict.Change] = []) {
        questions += 1
        asked = v
        removal = .asking(CleanupQuestion(id: questions, row: row, path: CleanupWords.path(v.item.path),
                                          lines: CleanupRemoveWords.lines(v, changed: changed, now: now()), yes: CleanupRemoveWords.yes(v)))
    }

    /// No to whatever is asked.
    func no() {
        if case .asking = removal { endRemoval() }
    }

    /// Yes to the question on screen and to no other.
    func yes(_ question: CleanupQuestion) {
        guard case .asking(let open) = removal, open == question, let shown = asked else { return }
        asked = nil
        letGo = false
        removals += 1
        removal = .running(row: open.row, since: now(), stop: .can)
        let number = removals, row = open.row, sessions = sessions(), history = reader(), remove = remove
        removing = CleanupLook { [weak self] in
            let records = await Self.offMain(history)
            let outcome: CleanupOutcome
            if Task.isCancelled {
                outcome = .refused(.stopped)
            } else if let records {
                outcome = await remove(shown, CleanupStarts.folders(sessions: sessions, history: records)) { [weak self] in
                    Task { @MainActor [weak self] in self?.begun(number) }
                }
            } else {
                outcome = .refused(.cannotTell(CleanupRemoveWords.historyUnread))
            }
            await self?.land(outcome, of: row, shown, number)
        }
    }

    /// #2978: for the Stop button of the row that is being removed. The page stays open, so nothing else ends, and what the
    /// engine answers is taken as always. It is asked for once; when it is known to be too late, or asked already, nothing
    /// happens.
    func stopRemoval(of row: String) {
        guard case .running(row, let since, .can) = removal else { return }
        removal = .running(row: row, since: since, stop: .asked)
        removing?.cancel()
    }

    /// The engine is about to begin its log: from here no stop is obeyed, not even one that was asked for.
    /// It can come after the end of that removal, or during a newer one.
    private func begun(_ number: Int) {
        guard number == removals, case .running(let row, let since, _) = removal else { return }
        removal = .running(row: row, since: since, stop: .tooLate)
    }

    private func endRemoval() {
        asked = nil
        letGo = false
        removal = .nothing
    }

    private func land(_ outcome: CleanupOutcome, of row: String, _ shown: CleanupVerdict, _ number: Int) {
        readPast()   // the log can have a new line, whoever still waits for this answer
        guard number == removals, case .looked(let at, let list) = state else { return }   // another look came between
        let closed = letGo
        removing = nil
        endRemoval()
        func say(_ text: String, again: Bool) { said[row] = CleanupSaid(text: text, again: again) }
        func change(_ change: (CleanupRow) -> CleanupRow?) {
            var above = CleanupWords.capped(went.map { $0.line })
            if went.count > 1 { above.insert(CleanupRemoveWords.total(went.map { $0.measure }), at: 0) }
            state = .looked(at: at, list.with(list.rows.compactMap { $0.id == row ? change($0) : $0 }, notes: above + notes))
        }
        switch outcome {
        case .refused(.notOffered):
            say(CleanupRemoveWords.refused(.notOffered), again: false)
            change { $0.kept([CleanupRemoveWords.refused(.notOffered)]) }
        case .refused(let why):
            say(CleanupRemoveWords.refused(why), again: true)
        case .kept([.stopped]):   // a cancel, as the engine says it while it looks
            say(CleanupRemoveWords.refused(.stopped), again: true)
        case .kept([.open(.keepsStarting)]):   // QA: 2 of 12 looks end so, and the next one need not
            say(CleanupRemoveWords.keptStarting, again: true)
        case .kept(let why):
            let time = now()
            say(CleanupRemoveWords.kept, again: false)
            change { $0.kept(CleanupWords.capped(why.map { CleanupWords.reason($0, item: shown.item.path, now: time) })) }
        case .changed(let what, let new):
            verdicts[row] = new
            var fresh = CleanupRow(new, now: now())
            fresh.id = row
            say(CleanupRemoveWords.changed(what), again: true)
            change { _ in fresh }
            if !closed { ask(row, new, changed: what) }   // nobody sees a question on a closed page
        case .ended(let end, let noEnd):
            let text = CleanupRemoveWords.ended(end, shown, noEnd: noEnd)
            switch end {
            case .removed, .trashed:
                went.insert((text, shown.judged.measure), at: 0)
                verdicts[row] = nil
                said[row] = nil
                change { _ in nil }
            case .left, .half, .cannotTell:
                say(text, again: false)
            }
        }
    }

    // MARK: What was removed

    /// Reads the log anew. An older read that comes later is dropped.
    func readPast() {
        reads += 1
        let number = reads, record = record
        reading = CleanupLook { [weak self] in
            let past = await Self.offMain { CleanupPast(record()) }
            await self?.land(past, number)
        }
    }

    private func land(_ past: CleanupPast, _ number: Int) {
        guard number == reads else { return }
        reading = nil
        self.past = past
    }
}
