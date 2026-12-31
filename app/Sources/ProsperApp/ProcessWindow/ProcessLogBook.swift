import AppKit
import StatsCore

/// #3430: the log of started and ended processes. It is on while the Process Inspector or the log's own window is open, or for
/// as long as the person wants it. Off it holds no kqueue, no timer and no entry. What it knows goes to its windows and to a
/// file that the person saves, and nowhere else.
@MainActor
final class ProcessLogBook {
    /// All that it asks of macOS.
    struct Tools {
        var watch: ProcessStartCalls
        var facts: @Sendable (Int32) -> ProcessLogFacts?
        var now: @Sendable () -> Date = { Date() }
        /// Whose programs the kernel tells of.
        var user: UInt32 = geteuid()
        var userName: String? = NSUserName()

        static let live = Tools(watch: .live, facts: ProcessLogFacts.live)
    }
    /// The list is read every 10 seconds at most while it is not covered. After more than this, when a program ended is not known.
    nonisolated static let longest: TimeInterval = 15
    /// An end is told by two sources; it is remembered for so long that both had their turn.
    private static let remembered: TimeInterval = 60, mostRemembered = 8_192

    /// nil, as in a row's own window: it does nothing.
    var make: (() -> Tools)?
    init(_ make: (() -> Tools)? = nil) { self.make = make }
    func goLive() { make = { .live } }
    deinit { watch?.stop() }

    // MARK: on and off

    var extLive = false { didSet { turn() } }
    var isMainOpen = false { didSet { turn() } }
    var isWindowOpen = false { didSet { turn() } }
    /// "Keep the log while the window is closed".
    var isKept = false { didSet { turn() } }
    /// #3442: somebody wants notices of programs. The log is on for it, without its own switch and without a second watch.
    var isNoticed = false { didSet { turn() } }
    /// #3442: the new entries, before `onChange`.
    var onNews: (([ProcessLogEntry]) -> Void)?
    var isOn: Bool { run != nil }
    private(set) var began: Date?
    /// Why the kernel does not tell of starts and ends now: then the readings of the list tell of the person's programs too.
    private(set) var trouble: String?

    private struct Run { let id: UUID, tools: Tools, queue: DispatchQueue, work: ProcessLogWork }
    private var run: Run?
    private var watch: ProcessStartWatch?
    /// For rows.
    var queue: DispatchQueue? { run?.queue }

    private func turn() {
        let wanted = extLive && (isMainOpen || isWindowOpen || isKept || isNoticed)
        if wanted, run == nil { begin() } else if !wanted, run != nil { end() }
    }

    private func begin() {
        guard let tools = make?() else { return }
        let id = UUID(), began = tools.now(), queue = DispatchQueue(label: "prosper.process-log", qos: .utility)
        let work = ProcessLogWork(user: tools.userName, began: began, facts: tools.facts, now: tools.now) { batch in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.take(batch, id) } }
        }
        let new = ProcessStartWatch(tools.watch, on: queue, ears: work.ears) { work.found($0) }
        (run, self.began) = (Run(id: id, tools: tools, queue: queue, work: work), began)
        trouble = new.start()
        watch = trouble == nil ? new : nil
        onChange?()
    }

    private func end() {
        watch?.stop()
        (watch, run, began, trouble) = (nil, nil, nil, nil)
        (ring, states, others, lastReading) = (ProcessLogRing(), [:], [:], nil)
        onChange?()
    }

    // MARK: what comes in

    private(set) var ring = ProcessLogRing()
    /// Once for each round of the watch or reading of the list that brought something, however much that was.
    var onChange: (() -> Void)?
    /// Every process that a source told of. nil: it runs; else when it ended. So the second source of the same news is not heard.
    private var states: [ProcessIdentity: Date?] = [:]
    /// The last reading: the programs that the watch does not tell of.
    private var others: [ProcessIdentity: ProcessRow] = [:]
    private var lastReading: Date?

    func clear() {
        ring.clear()
        onChange?()
    }

    private func take(_ batch: ProcessLogWork.Batch, _ id: UUID) {
        guard let run, run.id == id else { return }         // it was turned off meanwhile
        for one in batch.there { note(one, ended: nil) }
        add(batch.entries.filter(isNews), at: run.tools.now())
    }

    /// The main list was read. It is not read for this, and what it has of the person's programs the watch told before.
    func take(_ rows: [ProcessRow]) {
        guard let run, let began else { return }
        let time = run.tools.now(), since = lastReading, isAlone = watch == nil
        lastReading = time
        var there: [ProcessIdentity: ProcessRow] = [:], running = Set<ProcessIdentity>()
        for row in rows where row.state != .zombie {
            running.insert(row.id)
            if isAlone || row.userID != run.tools.user { there[row.id] = row }
        }
        var new: [ProcessLogEntry] = []
        for (id, row) in there {
            if let old = others[id] {
                guard let path = row.path, let before = old.path, path != before else { continue }
                var entry = Self.entry(.replaced, row, at: time, in: rows)
                entry.before = old.name
                new.append(entry)
            } else if id.started >= began {
                new.append(Self.entry(.started, row, at: id.started, in: rows))
            } else if states[id] == nil {
                note(id, ended: nil)
            }
        }
        // One that is this user's now has not ended.
        for (id, row) in others where !running.contains(id) {
            var entry = Self.entry(.ended, row, at: time, in: rows)
            entry.since = since
            new.append(entry)
        }
        others = there
        add(new.filter(isNews).sorted { ($0.time, $0.pid) < ($1.time, $1.pid) }, at: time)
    }

    private func isNews(_ entry: ProcessLogEntry) -> Bool {
        guard let id = entry.id else { return true }
        switch entry.kind {
        case .started:
            guard states[id] == nil else { return false }
            note(id, ended: nil)
        case .replaced: break
        case .ended:
            if let state = states[id], state != nil { return false }
            note(id, ended: entry.time)
        }
        return true
    }
    private func note(_ id: ProcessIdentity, ended: Date?) { states.updateValue(ended, forKey: id) }

    private func add(_ new: [ProcessLogEntry], at time: Date) {
        if states.count > Self.mostRemembered || !new.isEmpty {
            states = states.filter { state in state.value.map { time.timeIntervalSince($0) < Self.remembered } ?? true }
        }
        guard !new.isEmpty else { return }
        ring.add(new)
        onNews?(new)
        onChange?()
    }

    private static func entry(_ kind: ProcessLogEntry.Kind, _ row: ProcessRow, at time: Date, in rows: [ProcessRow]) -> ProcessLogEntry {
        var entry = ProcessLogEntry(kind, at: time, pid: row.id.pid)
        (entry.id, entry.name, entry.path, entry.user) = (row.id, row.name, row.path, row.user ?? "\(row.userID)")
        if row.parentPID > 0, row.parentPID != row.id.pid {
            entry.parent = .init(pid: row.parentPID, name: ProcessDetailSource.parent(of: row, in: rows)?.name)
        }
        return entry
    }

    /// The end of this program, if the log saw it.
    func end(of id: ProcessIdentity) -> ProcessLogEntry? { ring.entries.last { $0.id == id && $0.kind == .ended } }
}
