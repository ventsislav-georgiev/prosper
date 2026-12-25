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
    enum Group: Equatable, Sendable { case unused, kept }

    /// The same from one look to the next. Not to be drawn.
    var id: String
    let path: String
    let kind: String
    let size: String
    let lastChange: String
    let group: Group
    /// Unused: each source with its answer. Kept: every reason.
    let facts: [String]
    /// What would be lost; nil for what is kept, where nobody has shown that all of it is in git.
    let lost: String?
    /// On disk as far as it was measured; for the order.
    let bytes: Int64
}

extension CleanupRow {
    init(_ v: CleanupVerdict, now: Date) {
        let build = v.item.kind != .workCopy
        id = (build ? "build:" : "copy:") + v.item.path
        path = CleanupWords.path(v.item.path)
        kind = CleanupWords.kind(v.item.kind)
        size = CleanupWords.size(v.judged.measure)
        lastChange = CleanupWords.lastChange(v.judged.measure?.lastChange, now)
        group = v.offered ? .unused : .kept
        facts = v.offered ? CleanupWords.facts(v, now: now)
            : CleanupWords.capped(v.why.map { CleanupWords.reason($0, item: v.item.path, now: now) })
        lost = v.offered ? CleanupWords.lost(v.lost) : nil
        bytes = v.judged.measure?.bytes ?? 0
    }

    /// Unused first, the largest first; then the kept ones by path. An id that is there twice gets a number.
    static func arranged(_ rows: [CleanupRow]) -> [CleanupRow] {
        let unused = rows.filter { $0.group == .unused }.sorted { ($1.bytes, $0.id) < ($0.bytes, $1.id) }
        let kept = rows.filter { $0.group == .kept }.sorted { ($0.path, $0.id) < ($1.path, $1.id) }
        var times: [String: Int] = [:]
        return (unused + kept).map { row in
            var row = row
            let n = times[row.id, default: 0] + 1
            times[row.id] = n
            if n > 1 { row.id += "\0\(n)" }   // no path holds a NUL
            return row
        }
    }
}

/// The answer of one look as the window shows it.
struct CleanupList: Equatable, Sendable {
    static let mostSkipped = 20

    /// In the order to be drawn.
    let rows: [CleanupRow]
    /// Folders that were not searched, a line each, by path; the first `mostSkipped`.
    let skipped: [String]
    let skippedCount: Int
    /// To be said once, above the rows.
    let notes: [String]

    init(rows: [CleanupRow], skipped: [String: CleanupKept] = [:], notes: [String] = []) {
        self.rows = CleanupRow.arranged(rows)
        self.skipped = skipped.sorted { $0.key < $1.key }.prefix(Self.mostSkipped).map { CleanupWords.skipped($0.key, $0.value) }
        skippedCount = skipped.count
        self.notes = notes
    }

    init(_ looked: CleanupLooked, historyWasRead: Bool, now: Date) {
        var dch: String?
        for case .needsDch(let version) in looked.verdicts.lazy.flatMap(\.use.unclear) { dch = version; break }
        self.init(rows: looked.verdicts.map { CleanupRow($0, now: now) }, skipped: looked.skipped,
                  notes: [dch.map(CleanupWords.needsDch), historyWasRead ? nil : CleanupWords.noHistory].compactMap { $0 })
    }
}

/// Letting go of the model ends the look. Nothing starts one but `look()`.
@MainActor
final class CleanupModel: ObservableObject {
    enum State: Equatable {
        case notLooked, looking(since: Date), looked(at: Date, CleanupList), stopped
    }

    @Published private(set) var state = State.notLooked

    private let sessions: @MainActor () -> [AgentSession]
    private let reader: @MainActor () -> @Sendable () -> [DchHistoryRecord]?
    private let find: @Sendable ([String]) async -> CleanupLooked
    private let now: @Sendable () -> Date
    /// Held here alone; what it runs holds the model weakly.
    private var running: CleanupLook<Void>?
    private var turn = 0

    /// `sessions`: the list as it is shown now. `reader`: asked when a look starts; what it gives reads History off the main
    /// thread, and says nil when it could not be read.
    init(sessions: @escaping @MainActor () -> [AgentSession], reader: @escaping @MainActor () -> @Sendable () -> [DchHistoryRecord]?,
         find: @escaping @Sendable ([String]) async -> CleanupLooked = { await CleanupModel.proof().look($0) },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.sessions = sessions
        self.reader = reader
        self.find = find
        self.now = now
    }

    /// With a History that needs nothing from the main actor.
    convenience init(sessions: @escaping @MainActor () -> [AgentSession], history: @escaping @Sendable () -> [DchHistoryRecord]?,
                     find: @escaping @Sendable ([String]) async -> CleanupLooked = { await CleanupModel.proof().look($0) },
                     now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(sessions: sessions, reader: { history }, find: find, now: now)
    }

    /// The real one. In a test process it has no git, no dch and no list of programs.
    nonisolated static func proof() -> CleanupProof {
        let git = NSClassFromString("XCTestCase") == nil ? CleanupGit.find().map { CleanupGit(tool: $0) } : nil
        return CleanupProof(finder: CleanupFinder(git: git))
    }

    /// The person asked. Nothing happens while a look is under way.
    func look() {
        if case .looking = state { return }
        turn += 1
        state = .looking(since: now())
        let turn = turn, sessions = sessions(), history = reader(), find = find, now = now
        running = CleanupLook { [weak self] in
            let records = await withCheckedContinuation { c in
                DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: history()) }
            }
            guard !Task.isCancelled else { return }
            let looked = await find(CleanupStarts.folders(sessions: sessions, history: records ?? []))
            let time = now()
            let list = CleanupList(looked, historyWasRead: records != nil, now: time)
            await self?.land(looked.stopped ? .stopped : .looked(at: time, list), turn)
        }
    }

    /// For the Stop button and for a window that closes. An answer that is there stays.
    func stop() {
        guard case .looking = state else { return }
        turn += 1
        running = nil   // ends the question, the walk and dch's process
        state = .stopped
    }

    private func land(_ answer: State, _ turn: Int) {
        guard turn == self.turn else { return }   // stopped, and perhaps started anew, while the answer was on its way
        running = nil
        state = answer
    }
}
