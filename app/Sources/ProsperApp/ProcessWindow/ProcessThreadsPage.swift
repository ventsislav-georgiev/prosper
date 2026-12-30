import Combine
import Foundation
import StatsCore
import SwiftUI

/// #3129: the columns of the Threads page, in their usual order. The raw value is what is stored.
enum ProcessThreadColumn: String, CaseIterable, Sendable {
    case number, cpu, core, name, start, state, priority, basePriority, cpuTime, userTime, systemTime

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
        case .start: make("Start function", 110, "Where the program's own part of this thread begins, and in which file. Known once Stack\u{2026} has looked at the program.", isRight: false)
        case .state: make("State", 164, "What the thread does now.", isRight: false)
        case .priority: make("Priority", 76, "Its priority in macOS now. A higher number goes first.")
        case .basePriority: make("Base priority", 102, "The priority that macOS raises or lowers for a while.", isUsual: false)
        case .cpuTime: make("CPU time", 80, "CPU time since the thread started.", isUsual: false)
        case .userTime: make("User time", 84, "CPU time that the program itself used in this thread.", isUsual: false)
        case .systemTime: make("System time", 98, "CPU time that macOS used for this thread.", isUsual: false)
        }
    }

    func cell(_ thread: ProcessThread, share: Double?, start: ProcessThreadStart? = nil) -> PlainListCell {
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
        case .start: return start?.cell ?? PlainListCell(unknown: ProcessThreadStart.unknown)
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

/// #3361: what the rows are coloured by. The raw value is what is stored.
enum ProcessThreadOption: String, CaseIterable, Sendable {
    case highlightRunning, highlightWaiting

    static let all: [PlainListOption] = allCases.map { one in
        switch one {
        case .highlightRunning: PlainListOption(id: one.rawValue, title: "Highlight Running", hint: "Colours the threads that run on a core, or are ready to.", isUsual: true)
        case .highlightWaiting: PlainListOption(id: one.rawValue, title: "Highlight Waiting", hint: "Colours the threads that wait for work, an answer or a time.", isUsual: true)
        }
    }

    static func kind(_ state: ProcessThread.State, on: Set<String>, isColoured: Bool) -> ProcessRowKind? {
        switch state {
        case .stopped: isColoured ? .suspended : nil
        case .running: on.contains(highlightRunning.rawValue) ? .running : nil
        case .waiting, .undisturbed: on.contains(highlightWaiting.rawValue) ? .waiting : nil
        case .halted, .unknown: nil
        }
    }
}

/// #3361: where a thread began. macOS tells it for no thread (proc_threadinfo has no address), so it is read from the stacks
/// that the person asked for with "Stack…", and from nothing else.
struct ProcessThreadStart: Equatable, Sendable {
    /// nil: macOS has no name for it.
    let function: String?
    /// nil: code that belongs to no file.
    let library: String?

    static let unknown = "Known once Stack\u{2026} (Return) has looked at the program while this thread was there."
    /// How each thread begins, whatever it does.
    private static let common: Set<String> = ["start", "thread_start", "_pthread_start", "start_wqthread", "_pthread_wqthread"]

    /// By the number of the thread. Of two with one number the first counts, as on the page of the stacks.
    static func all(_ result: ProcessStuckResult) -> [UInt64: ProcessThreadStart] {
        let found = zip(result.report.threads, result.found.threads).compactMap { thread, found -> (UInt64, ProcessThreadStart)? in
            of(thread.calls, path: found.path, start: found.start).map { (thread.number, $0) }
        }
        return Dictionary(found, uniquingKeysWith: { first, _ in first })
    }

    /// The program's own first function; in a thread of macOS alone the first one that says something.
    static func of(_ calls: [SampleReport.Call], path: [Int], start: Int?) -> ProcessThreadStart? {
        let path = path.filter(calls.indices.contains), own = start.flatMap { calls.indices.contains($0) ? $0 : nil }
        guard let place = own ?? path.last(where: { !common.contains(calls[$0].function) }) ?? path.last else { return nil }
        let call = calls[place]
        return ProcessThreadStart(function: call.function == "???" ? nil : call.function, library: call.library)
    }

    var cell: PlainListCell {
        let name = function.map { ProcessText.shown($0) } ?? "No name", file = library.map { ProcessText.shown($0) } ?? "no file"
        return PlainListCell("\(name) (\(file))", hint: function == nil ? "macOS has no name for the function where this thread began."
            : "\(name) (\(file))\nWhere this thread began, from the last look with Stack\u{2026}.")
    }
}

/// #3361: the starts of one program's threads. It looks at nothing itself: it takes what the window of the stacks has found.
@MainActor
final class ProcessThreadStarts {
    private(set) var known: [UInt64: ProcessThreadStart] = [:]
    var onChange: (() -> Void)?
    private var source: () -> ProcessStuckModel? = { nil }
    private weak var model: ProcessStuckModel?
    private var taking: AnyCancellable?

    /// After `ProcessStuckWindows.serve`: each press that opens that window is followed.
    func join(_ detail: ProcessDetailModel, _ source: @escaping () -> ProcessStuckModel?) {
        self.source = source
        guard let (title, hint, open) = detail.threads.opening else { return }
        detail.threads.opening = (title, hint, { [weak self] in
            open($0)
            self?.look()
        })
    }

    func look() {
        guard let now = source(), now !== model else { return }
        model = now
        taking = now.$result.sink { [weak self] result in
            guard let self, let result else { return }
            known = ProcessThreadStart.all(result)
            onChange?()
        }
    }

    /// Another program runs under this number, or the window is gone.
    func forget() { known = [:] }
    func stop() {
        forget()
        taking = nil
        source = { nil }
        onChange = nil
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

    init(_ reading: ProcessThreadReading, _ rates: ProcessThreadRates, isColoured: Bool, on: Set<String> = [], starts: [UInt64: ProcessThreadStart] = [:]) {
        rows = reading.threads.map { thread -> PlainListRow in
            let share = rates.shares[thread.id]
            let cells = ProcessThreadColumn.allCases.map { $0.cell(thread, share: share, start: starts[thread.id]) }
            func spoken(_ column: ProcessThreadColumn) -> String {
                let cell = column.cell(thread, share: share)
                return cell.order == .unknown ? "not known" : cell.text
            }
            let name = ProcessText.shown(thread.name)
            var row = PlainListRow(id: String(thread.id), cells: cells,
                                spoken: "\(name.isEmpty ? "Thread \(thread.id)" : name), \(spoken(.state)), CPU \(spoken(.cpu))",
                                kind: ProcessThreadOption.kind(thread.state, on: on, isColoured: isColoured))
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
