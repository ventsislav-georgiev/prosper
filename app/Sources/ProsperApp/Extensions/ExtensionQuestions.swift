import Foundation
import ProsperDCH
import ProsperExtensionKit
import ProsperExtensions

// #2669 (Atrium port GAP-3): questions.list, questions.changed and questions.answer cover every live session the
// sessions feed lists, not only the sessions whose X-ray Questions tab was read. The trigger is the island's `--ls-json`
// row key `questions` (dch 1.217, DchListRow.questions: the session's open questions_command rows, counted by dch's own
// background run), which the feeds already hold (ExtensionFeedIslandRows): a session whose count moves gets one
// `dch --xray <name> --questions --json` read, X-ray's own read (XrayPanels.run: a bounded child off main; dch answers
// from its kept questions_command result, no transcript is read here), recorded into the stores X-ray's panel fills
// (ExtensionFeedXrayQuestions, XrayAnswerRoutes). No timer of its own: it runs only when the island's rows change, a
// connection comes, or an answer asks for a session with no Open qid on record.

/// Reads a live session's questions when its row count moves. Thread-safe; nothing here runs on main but `record`.
final class ExtensionQuestionsWatch: @unchecked Sendable {
    /// One session's `--questions` read: the whole list on an answer (rows or none), nil on a failure or refusal.
    typealias Read = @Sendable (XrayTarget) async -> XrayTasks?
    /// Stores one read where questions.list and questions.answer look (the live one: on main, as X-ray's didSet).
    typealias Record = @Sendable (XrayTarget, XrayTasks) async -> Void

    static let shared = ExtensionQuestionsWatch()

    private let read: Read
    private let record: Record
    private let lock = NSLock()
    private var wanted: @Sendable () -> Bool = { false }   // guarded by `lock`
    /// The row count each session's last read was started for, by session name (only sessions some row names).
    private var counts: [String: Int] = [:]                 // guarded by `lock`
    /// Every readable live session's socket dir, from the last rows.
    private var dirs: [String: String] = [:]                // guarded by `lock`
    private var reading: Set<String> = []                   // guarded by `lock`
    /// Sessions whose count moved again while their read ran: read once more when it ends.
    private var again: Set<String> = []                     // guarded by `lock`

    init(read: @escaping Read = ExtensionQuestionsWatch.liveRead, record: @escaping Record = ExtensionQuestionsWatch.liveRecord) {
        self.read = read
        self.record = record
    }

    /// Whether reads may run now (the live one: the mode (b) hub has a connection). Read outside `lock`'s hold.
    func setWanted(_ w: @escaping @Sendable () -> Bool) { lock.withLock { wanted = w } }

    /// A row's `questions` as DchListRow.questionsCount reads it: a JSON whole number >= 0, capped; else nil.
    static func count(_ v: JSONValue?) -> Int? {
        guard case .int(let n)? = v, n >= 0 else { return nil }
        return min(n, DchListRow.maxQuestions)
    }

    /// A name X-ray can read (XrayTarget.of's rule): not empty, not read as a flag.
    static func readable(_ name: String) -> Bool { !name.isEmpty && !name.hasPrefix("-") }

    /// The island's rows changed (each dir's `--ls-json` array, sorted by dir), or a connection came. A session whose
    /// count differs from the one its last read was started for (or is first seen above 0) gets a read; one already
    /// reading is read once more after. A session no row names is forgotten, so its return reads again. Returns the
    /// sessions whose read started now, in name order.
    @discardableResult
    func rowsChanged(_ byDir: [(dir: String, json: Data)]) -> [String] {
        let w = lock.withLock { wanted }
        guard w() else { return [] }
        var seen: [String: (dir: String, count: Int?)] = [:]
        for (dir, json) in byDir {
            guard let rows = try? ScriptJSON.read([JSONValue].self, json) else { continue }
            for r in rows {
                guard let name = r["name"]?.stringValue, Self.readable(name), seen[name] == nil else { continue }
                seen[name] = (dir, Self.count(r["questions"]))
            }
        }
        let due: [XrayTarget] = lock.withLock {
            counts = counts.filter { seen[$0.key]?.count != nil }
            dirs = seen.mapValues { $0.dir }
            var out: [XrayTarget] = []
            for (name, s) in seen.sorted(by: { $0.key < $1.key }) {
                guard let n = s.count else { continue }
                let last = counts[name]
                guard last != n, last != nil || n > 0 else { continue }
                counts[name] = n
                if reading.contains(name) { again.insert(name); continue }
                reading.insert(name)
                out.append(XrayTarget(name: name, dir: s.dir))
            }
            return out
        }
        for t in due { start(t) }
        return due.map(\.name)
    }

    private func start(_ t: XrayTarget) {
        let read = self.read, record = self.record
        Task.detached(priority: .utility) { [weak self] in
            if let q = await read(t) { await record(t, q) }
            self?.finished(t.name)
        }
    }

    /// A read ended: a session whose count moved meanwhile (and that a row still names) is read once more.
    private func finished(_ name: String) {
        let next: XrayTarget? = lock.withLock {
            if again.remove(name) != nil, let dir = dirs[name] { return XrayTarget(name: name, dir: dir) }
            reading.remove(name)
            return nil
        }
        if let next { start(next) }
    }

    /// One read of the live session `session` now, awaited (questions.answer's isOpen when the store has no Open qid
    /// for it). false: no row names it (or reads are not wanted), or the read failed.
    // shortcut (QA q1720 r1): the later read wins by finish time, so a watch read that started before this refresh can
    // record its older list after it (a just-answered qid shows Open until the count moves again). Upgrade to a
    // per-session start sequence that drops an older read if that window is ever seen.
    func refresh(_ session: String) async -> Bool {
        let (w, dir) = lock.withLock { (wanted, dirs[session]) }
        guard let dir, w() else { return false }
        let t = XrayTarget(name: session, dir: dir)
        guard let q = await read(t) else { return false }
        await record(t, q)
        return true
    }

    /// The sessions with a read running now (rows).
    var inFlight: Set<String> { lock.withLock { reading } }

    // MARK: live

    /// X-ray's `--questions` read: the gate (questionsTab, off under XCTest unless a row sets it) and the dch path read on
    /// main, the run and the parse off main. An answer XrayPanelModel.parse calls one (rows or none) is the whole list.
    static let liveRead: Read = { t in
        let gate: (dch: String, run: XrayPanels.Run)? = await MainActor.run {
            guard XrayPanels.questionsTab(), let dch = XrayPanels.dch() else { return nil }
            return (dch, XrayPanels.run)
        }
        guard let gate else { return nil }
        let r = await gate.run(gate.dch, t.args("questions", dch: nil), t.env)
        guard r.status == 0, XrayPanelModel.parse(.questions, r).outcome == .answer else { return nil }
        return XrayTasks.parse(r.out)
    }

    /// Where X-ray's panel records its own read (XrayPanelModel.questions' didSet): the feed and the answer route.
    static let liveRecord: Record = { t, q in
        await MainActor.run {
            ExtensionFeedXrayQuestions.shared.record(t.name, q.feedQuestions)
            XrayAnswerRoutes.shared.record(t, q)
        }
    }
}
