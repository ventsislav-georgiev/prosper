import Foundation
import StatsCore

// #3198: which Agent Session each program of the Process Inspector belongs to, and the memory of a session. Shown and nothing
// else: nothing is allowed, ended or identified by it. Who belongs where is found by `ProcessSessions.find` alone.

/// The last answer, for the rows of any reading: a program is known by its pid and its start time.
struct ProcessSessionLook: Equatable, Sendable {
    var found = ProcessSessions.Found()
    /// One more with each answer.
    var edition = 0
    /// Of the reading that was looked through, for the windows of single programs. By the place of the master.
    var sums: [Int: ProcessRowSession] = [:]

    init(_ found: ProcessSessions.Found = .init(), edition: Int = 0, rows: [ProcessRow] = []) {
        (self.found, self.edition) = (found, edition)
        sums = added(rows)
    }

    private func added(_ rows: [ProcessRow]) -> [Int: ProcessRowSession] {
        var sums: [Int: ProcessRowSession] = [:]
        for (place, master) in found.masters.enumerated() where master.name != nil {
            sums[place] = master.name.map { ProcessRowSession(name: $0, master: master.id) }
        }
        // One that has ended and waits for its parent has no memory, and is no program any more.
        for row in rows where row.state != .zombie {
            guard let place = found.masterOf[row.id] else { continue }
            sums[place]?.add(row.numbers?.memory)
        }
        return sums
    }

    /// The sums are of all these rows. nil: nobody asks for the sessions, and no row has one.
    static func fill(_ look: Self?, _ rows: inout [ProcessRow]) {
        guard let look else {
            for place in rows.indices where rows[place].session != nil { rows[place].session = nil }
            return
        }
        let sums = look.added(rows)
        for place in rows.indices {
            let id = rows[place].id
            if let master = look.found.masterOf[id] {
                rows[place].session = sums[master]
            } else {
                rows[place].session = look.found.startedBySays[id].map { ProcessRowSession(name: $0, master: nil) }
            }
        }
    }

    /// The one it belongs to, never the one it only names.
    func session(of id: ProcessIdentity) -> ProcessRowSession? { found.masterOf[id].flatMap { sums[$0] } }
}

extension ProcessRowSession {
    fileprivate mutating func add(_ bytes: UInt64?) {
        programs += 1
        if let bytes { memory = (memory ?? 0) + Double(bytes) } else { untold += 1 }
    }

    var shownName: String { ProcessText.shown(name) }
    /// In the cell.
    var text: String { master == nil ? "says \(shownName)" : shownName }
    /// "at least": of some of them macOS does not tell the memory. nil: of all.
    var memoryText: String? { memory.map { (untold > 0 ? "at least " : "") + StatsFormat.bytes($0) } }
    var tip: String { tip(in: .plain) }
    func tip(in numbers: ProcessDigits) -> String {
        guard master != nil else { return "Its parent has ended. It says it was started by \(shownName)." }
        let count = "\(shownName): \(programs.formatted()) program\(programs == 1 ? "" : "s")"
        return "\(count), " + (memoryText.map(numbers.dress).map { programs == 1 ? $0 : "\($0) together" } ?? "memory not known")
    }
}

/// Finds the sessions beside the readings: on a queue of its own, one run at a time, and only for a reading that was taken with
/// `.sessions` or for the window of a program with its page General. The last answer stays until the next one is there.
@MainActor
final class ProcessSessionBook {
    /// What a run needs of the Mac; a row gives its own.
    struct Tools: Sendable {
        var sessions: ProcessSessions
        /// Off main.
        var folders: @Sendable () -> [String]
        /// All processes, for a window that reads only its own program.
        var rows: @Sendable () -> [ProcessRow]?
        var known: @MainActor @Sendable () -> Set<String>
        var now: @Sendable () -> TimeInterval = { NetworkReader.monotonicSeconds() }

        static func live() -> Tools {
            Tools(sessions: ProcessSessions(), folders: { AgentIsland.liveSocketDirs() }, rows: {
                var table = ProcessTable()
                return table.read()
            }, known: { ControlProcesses.knownNames() })
        }
    }
    /// How often the windows of single programs together have all processes read.
    /// One reading of 887 programs is about 17 ms (measured).
    static let ownEvery: TimeInterval = 5

    /// nil: nothing is ever asked.
    var tools: Tools?
    /// Somebody shows the sessions now.
    var isWanted: () -> Bool = { false }
    var onAnswer: () -> Void = {}
    /// nil: no answer yet, or nobody wants one.
    private(set) var last: ProcessSessionLook?
    private(set) var isRunning = false
    /// A reading that came during a run: the newest one is next.
    private var next: [ProcessRow]?
    private var kept: ProcessSessions.Kept?
    private var edition = 0, began: TimeInterval?
    private let queue = DispatchQueue(label: "prosper.process-sessions", qos: .userInitiated)

    /// With the rows of a reading.
    func ask(_ rows: [ProcessRow]) {
        guard tools != nil, isWanted() else { return }
        if isRunning { next = rows } else { run(rows) }
    }

    /// Without rows: they are read first. A run that is on its way is enough.
    func askAlone() {
        guard let tools, isWanted(), !isRunning else { return }
        if let began, tools.now() - began < Self.ownEvery { return }
        run(nil)
    }

    /// After a column was hidden or a window closed. What was read once stays known, so that nothing is asked twice for it.
    func settle() {
        guard !isWanted() else { return }
        (last, next, began) = (nil, nil, nil)
    }

    /// The Process Inspector was turned off.
    func forget() {
        (last, next, began, kept) = (nil, nil, nil, nil)
    }

    private func run(_ given: [ProcessRow]?) {
        guard let tools else { return }
        isRunning = true
        began = tools.now()
        edition += 1
        let known = tools.known(), kept = kept ?? ProcessSessions.Kept(now: tools.now), edition = edition, queue = queue
        self.kept = kept
        Task { [weak self] in
            let look: ProcessSessionLook? = await withCheckedContinuation { done in
                queue.async {
                    var sessions = tools.sessions
                    sessions.kept = kept
                    done.resume(returning: (given ?? tools.rows()).map { rows in
                        ProcessSessionLook(sessions.find(rows, folders: tools.folders(), known: known), edition: edition, rows: rows)
                    })
                }
            }
            self?.end(look)
        }
    }

    private func end(_ look: ProcessSessionLook?) {
        isRunning = false
        guard isWanted() else { return settle() }           // the column went or the window closed meanwhile
        if let look {
            last = look
            onAnswer()
        }
        if let rows = next {
            next = nil
            run(rows)
        }
    }
}
