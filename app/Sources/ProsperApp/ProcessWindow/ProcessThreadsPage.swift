import Foundation
import StatsCore
import SwiftUI

/// #3129: the columns of the Threads page, in their usual order. The raw value is what is stored.
enum ProcessThreadColumn: String, CaseIterable, Sendable {
    case number, cpu, core, name, state, priority, basePriority, cpuTime, userTime, systemTime

    static let all: [PlainListColumn] = allCases.map(\.column)
    static let usual = PlainListLayout.Sort(column: cpu.rawValue, ascending: false)

    private var column: PlainListColumn {
        func make(_ title: String, _ width: Double, _ hint: String, isRight: Bool = true, isUsual: Bool = true, isWide: Bool = false) -> PlainListColumn {
            PlainListColumn(id: rawValue, title: title, hint: hint, width: width, isRight: isRight, isUsual: isUsual, isWide: isWide)
        }
        return switch self {
        case .number: make("TID", 88, "The number of the thread, as in Console and in the reports of sample.")
        case .cpu: make("CPU", 62, "CPU used now. 100% is all cores of this Mac.")
        case .core: make("CPU (one core)", 110, "CPU used now. 100% is one core, the most that a thread can use.")
        case .name: make("Name", 130, "The name the program gave this thread.", isRight: false, isWide: true)
        case .state: make("State", 164, "What the thread does now.", isRight: false)
        case .priority: make("Priority", 76, "Its priority in macOS now. A higher number goes first.")
        case .basePriority: make("Base priority", 102, "The priority that macOS raises or lowers for a while.", isUsual: false)
        case .cpuTime: make("CPU time", 80, "CPU time since the thread started.", isUsual: false)
        case .userTime: make("User time", 84, "CPU time that the program itself used in this thread.", isUsual: false)
        case .systemTime: make("System time", 98, "CPU time that macOS used for this thread.", isUsual: false)
        }
    }

    func cell(_ thread: ProcessThread, share: Double?) -> PlainListCell {
        func percent(_ share: Double?) -> PlainListCell {
            guard let share, let text = ProcessFormat.percent(share) else { return PlainListCell(unknown: ProcessColumnSpec.tooEarly) }
            return PlainListCell(text, share, isDim: share < 0.0005)        // so that the busy ones stand out
        }
        func time(_ seconds: Double) -> PlainListCell {
            ProcessFormat.cpuTime(seconds).map { PlainListCell($0, seconds) } ?? PlainListCell(unknown: ProcessColumnSpec.refused)
        }
        switch self {
        case .number: return PlainListCell(String(thread.id), Double(thread.id))
        case .cpu: return percent(share.map { $0 / ProcessFormat.cores })
        case .core: return percent(share)
        case .name:
            let name = ProcessText.shown(thread.name)
            return name.isEmpty ? PlainListCell(unknown: "The program gave this thread no name.") : PlainListCell(name)
        case .state: return Self.state(thread.state)
        case .priority: return PlainListCell(String(thread.priority), Double(thread.priority))
        case .basePriority: return PlainListCell(String(thread.basePriority), Double(thread.basePriority))
        case .cpuTime: return time(thread.cpuSeconds)
        case .userTime: return time(thread.userSeconds)
        case .systemTime: return time(thread.systemSeconds)
        }
    }

    static func state(_ state: ProcessThread.State) -> PlainListCell {
        switch state {
        case .running: PlainListCell("Running", hint: "It runs on a core, or it is ready to.")
        case .waiting: PlainListCell("Waiting", hint: "It waits for something: work, an answer, or a time.")
        case .undisturbed: PlainListCell("Waiting, not to be disturbed", hint: "It waits inside macOS, mostly for a disk, and nothing can end this wait early.")
        case .stopped: PlainListCell("Stopped", hint: "It is suspended and does not run until it is resumed.")
        case .halted: PlainListCell("Halted", hint: "It has stopped for good and is about to go.")
        case .unknown(let value): PlainListCell(unknown: "macOS gave a state that Prosper does not know (\(value)).")
        }
    }
}

/// What the page shows beside the rows.
enum ProcessThreadsState: Equatable, Sendable {
    case late, given(status: String, isEmpty: Bool), not(String)

    init(_ reading: ProcessThreadReading) {
        let count = reading.threads.count, running = reading.threads.count { $0.state == .running }
        let all = count < reading.total || reading.isCut ? "Showing \(count.formatted()) of \(reading.isCut ? "more than " : "")\(reading.total.formatted()) threads"
            : count == 1 ? "1 thread" : "\(count.formatted()) threads"
        self = .given(status: "\(all), \(running.formatted()) running", isEmpty: count == 0)
    }

    var status: String { if case .given(let status, false) = self { status } else { "" } }
    /// #3303: a reading is on the page.
    var isGiven: Bool { if case .given = self { true } else { false } }
    /// In place of the rows.
    var instead: String? {
        switch self {
        case .late: "Reading the threads\u{2026}"
        case .given(_, let isEmpty): isEmpty ? "There are no threads to display." : nil
        case .not(let why): why
        }
    }
}

/// One reading as rows; made off the main thread.
struct ProcessThreadRows: Equatable, Sendable {
    let rows: [PlainListRow], state: ProcessThreadsState

    init(_ reading: ProcessThreadReading, _ rates: ProcessThreadRates, isColoured: Bool) {
        rows = reading.threads.map { thread -> PlainListRow in
            let share = rates.shares[thread.id]
            let cells = ProcessThreadColumn.allCases.map { $0.cell(thread, share: share) }
            func spoken(_ column: ProcessThreadColumn) -> String {
                let cell = column.cell(thread, share: share)
                return cell.order == .unknown ? "not known" : cell.text
            }
            let name = ProcessText.shown(thread.name)
            var row = PlainListRow(id: String(thread.id), cells: cells,
                                spoken: "\(name.isEmpty ? "Thread \(thread.id)" : name), \(spoken(.state)), CPU \(spoken(.cpu))",
                                kind: isColoured && thread.state == .stopped ? .suspended : nil)
            row.canOpen = true          // #3103: its stack
            return row
        }
        state = ProcessThreadsState(reading)
    }
}

struct ProcessThreadsPage: View {
    @ObservedObject var live: ProcessDetailLive
    let list: PlainList

    var body: some View { PlainListView(list: list, instead: live.threads.instead, status: live.threads.status) }
}
