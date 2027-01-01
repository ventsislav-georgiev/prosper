import ProsperEngineKernel
import StatsCore

/// #3639: "Try Again" in the bar under the table: each action once more, only for the programs where it failed.
extension ProcessAction {
    /// What VoiceOver says of the button: "end 3 programs".
    func phrase(_ programs: String) -> String {
        switch self {
        case .end: "end \(programs)"
        case .forceEnd: "force end \(programs)"
        case .suspend: "suspend \(programs)"
        case .resume: "resume \(programs)"
        case .restart: "restart \(programs)"
        case .lower: "lower the priority of \(programs)"
        case .background(let on): on ? "put \(programs) in the background" : "take \(programs) out of the background"
        }
    }
    /// Undone as easily as done, so it never asks.
    fileprivate var isQuiet: Bool {
        switch self {
        case .resume, .background: true
        case .end, .forceEnd, .suspend, .restart, .lower: false
        }
    }
}

extension ProcessActions {
    static func againTitle(_ count: Int) -> String { count == 1 ? "Try Again" : "Try Again (\(count))" }
    static func againSpoken(_ failed: [EndNote]) -> String {
        var counts: [(action: ProcessAction, count: Int)] = []
        for action in failed.compactMap(\.again) {
            if let n = counts.firstIndex(where: { $0.action == action }) { counts[n].count += 1 } else { counts.append((action, 1)) }
        }
        return "Try to \(counts.map { $0.action.phrase($0.count == 1 ? "1 program" : "\($0.count) programs") }.joined(separator: " and ")) again"
    }

    /// A second try can help: the very same program is there, not as the action wants it, and nothing forbids the action.
    private func canHelp(_ action: ProcessAction, _ row: ProcessRow) -> Bool {
        guard isThere(EndTarget(id: row.id, name: row.shownName)), concerns(action, row, inTree: true), refusal(action, row) == nil else { return false }
        if case .background(let on) = action { return signals.isInBackground(row.id.pid) == !on }
        return true
    }

    /// At each reading and each change of the lines. Without a line of a failed action nothing is looked at.
    func recount() {
        let marked = notes.filter { $0.again != nil }
        let rows = Dictionary((marked.isEmpty ? [] : known(marked.map(\.id))).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = marked.filter { note in
            guard let action = note.again, let row = rows[note.id] else { return false }
            return canHelp(action, row)
        }
        if now != failed { failed = now }
    }

    /// The button. One question for each action, never End and Force End in one; what asks nothing goes first.
    func tryAgain() {
        guard question == nil, deciding == nil, !isStopped else { return }
        recount()
        var all: [(action: ProcessAction, ids: [ProcessIdentity])] = []
        for note in failed {
            guard let action = note.again else { continue }
            // Restart is for one app at a time.
            if action != .restart, let n = all.firstIndex(where: { $0.action == action }) { all[n].ids.append(note.id) } else { all.append((action, [note.id])) }
        }
        trying = all.filter(\.action.isQuiet) + all.filter { !$0.action.isQuiet }
        goOn()
    }

    /// Until one of them asks. Looked at anew: a question before it may have been open for long.
    func goOn() {
        while question == nil, deciding == nil, !isStopped, !trying.isEmpty {
            let next = trying.removeFirst(), ids = known(next.ids).filter { canHelp(next.action, $0) }.map(\.id)
            if ids.isEmpty { continue }
            if case .background = next.action { toggleBackground(ids) } else { ask(next.action, ids) }
        }
    }
}
