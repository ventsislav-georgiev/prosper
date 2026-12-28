import Foundation
import StatsCore
import SwiftUI

/// #3100: what never changes while the Mac runs. 0 and "" are "not known".
struct SystemMachine: Equatable, Sendable {
    var chip = "", cores = 0, performance = 0, efficiency = 0, logical = 0
    var memory: Double = 0
}

extension SystemMachine {
    init(_ facts: SystemFacts) {
        self.init(chip: facts.chipName == "unknown" ? "" : facts.chipName, cores: facts.physicalCores, performance: facts.performanceCores,
                  efficiency: facts.efficiencyCores, logical: facts.logicalCores, memory: Double(facts.physicalMemory))
    }
}

/// #3100: what a page needs and the history does not carry.
enum SystemNeed: Sendable { case load, memory }

struct SystemDetail: Equatable, Sendable {
    /// Over 1, 5 and 15 minutes; empty: not known.
    var load: [Double] = []
    var uptime: Int?, processes: Int?
    var memory: MemorySample?

    /// Asked off the main thread, once for each new sample and only for the open page.
    static let live: @Sendable (SystemNeed) -> SystemDetail = { need in
        switch need {
        case .load:
            var reader = CPUReader(frequency: false)
            let cpu = try? reader.read()
            return SystemDetail(load: cpu?.loadAverage ?? [], uptime: cpu.flatMap { $0.uptimeSeconds > 0 ? $0.uptimeSeconds : nil },
                                processes: ProcessTable.count())
        case .memory:
            var reader = MemoryReader()
            return SystemDetail(memory: try? reader.read())
        }
    }
}

/// #3100: everything a section shows: the history, and what was read for the open page.
struct SystemReading: Equatable {
    var machine = SystemMachine()
    /// Oldest first.
    var samples: [MacSample] = []
    /// The number of the last one.
    var taken = 0
    var detail = SystemDetail()
    /// #3133: who led, one answer for each sample.
    var leaders: [ProcessLeaders?] = []

    var newest: MacSample? { samples.last }
    var cpu: Double? { newest.flatMap { now in now.cpuSystem.flatMap { system in now.cpuUser.map { system + $0 } } } }

    typealias Value = KeyPath<MacSample, Double?>
    typealias Leader = KeyPath<ProcessLeaders, ProcessLeader?>

    /// `last`: only so many, the newest.
    @MainActor mutating func take(_ now: (samples: [MacSample], taken: Int), _ history: ProcessLeaderHistory?, last: Int = .max) {
        samples = now.samples.count > last ? Array(now.samples.suffix(last)) : now.samples
        taken = now.taken
        leaders = history?.leaders(of: samples) ?? []
    }

    func graph(_ title: String, _ first: ProcessGraphData.Series, _ value: Value, _ second: ProcessGraphData.Series? = nil, _ other: Value? = nil,
               unit: ProcessGraphUnit, scale: ProcessGraphScale, leader: Leader? = nil) -> ProcessGraphData {
        let isLed = leader != nil && leaders.count == samples.count
        return ProcessGraphData(title: title, first: first, second: second, unit: unit, scale: scale, samples: samples.enumerated().map { place, sample in
            ProcessGraphSample(time: sample.time, first: sample[keyPath: value], second: other.flatMap { sample[keyPath: $0] },
                               leader: isLed ? leader.flatMap { leaders[place]?[keyPath: $0] } : nil)
        }, newest: taken)
    }

    /// The bytes behind a rate, over the whole history. nil: no rate is known.
    func moved(_ rate: Value) -> Double? {
        var sum: Double?
        for (before, now) in zip(samples, samples.dropFirst()) {
            let span = now.time.timeIntervalSince(before.time)
            guard let rate = now[keyPath: rate], rate.isFinite, rate >= 0, span > 0, span <= Self.longest else { continue }
            sum = (sum ?? 0) + rate * span
        }
        return sum
    }
    /// The history has a gap where more seconds passed.
    private static let longest: Double = 7
}

/// #3100: numbers as text. nil, and what is no number, is a dash.
enum SystemText {
    static func text(_ value: Double?, _ unit: ProcessGraphUnit) -> String {
        guard let value, value.isFinite, value >= 0 else { return ProcessCellContent.dash }
        return unit.text(value)
    }
    /// "16 GB", and "7.5 GB" where it is not whole.
    static func size(_ bytes: Double) -> String {
        let whole = bytes / 1_073_741_824
        return whole >= 1 && whole == whole.rounded() ? String(format: "%.0f GB", whole) : text(bytes, .bytes)
    }
    /// "9.8 GB / 16 GB"
    static func used(_ reading: SystemReading) -> String {
        let used = text(reading.newest?.memoryUsed, .bytes)
        return reading.machine.memory > 0 ? "\(used) / \(size(reading.machine.memory))" : used
    }
    static func share(_ reading: SystemReading) -> String {
        reading.machine.memory > 0 ? text(reading.newest?.memoryUsed.map { min(1, $0 / reading.machine.memory) }, .percent) : ProcessCellContent.dash
    }
    static func uptime(_ seconds: Int?) -> String {
        guard let seconds, seconds >= 0 else { return ProcessCellContent.dash }
        let clock = String(format: "%02d:%02d:%02d", seconds / 3_600 % 24, seconds / 60 % 60, seconds % 60)
        return seconds >= 86_400 ? "\(seconds / 86_400) d \(clock)" : clock
    }
}

/// #3100: one section of System Information: a name, which is kept, its series and its page. A new one is a new line in `all`;
/// the summary, the left column, the keys 1 to 9 and the page follow from it.
@MainActor
struct SystemSection {
    let name: String
    var needs: SystemNeed?
    /// The graph of the summary and of the left column.
    let series: (SystemReading) -> ProcessGraphData
    /// One or two lines beside it, of the newest sample.
    let values: (SystemReading) -> [String]
    let page: (SystemReading) -> AnyView

    static let all = [cpu, memory, disk]

    static let cpu = SystemSection(name: "CPU", needs: .load, series: {
        $0.graph("CPU", .init(name: "System", color: .cpuSystem), \.cpuSystem, .init(name: "User", color: .cpuUser), \.cpuUser,
                 unit: .percent, scale: .fixed(1), leader: \.cpu)
    }, values: { [SystemText.text($0.cpu, .percent)] }, page: { AnyView(SystemCPUPage(reading: $0)) })

    static let memory = SystemSection(name: "Memory", needs: .memory, series: { reading in
        reading.graph("Memory", .init(name: "Used", color: .memory), \.memoryUsed, unit: .bytes,
                      scale: reading.machine.memory > 0 ? .fixed(reading.machine.memory) : .peak(floor: 1_073_741_824))
    }, values: { [SystemText.share($0), SystemText.used($0)] }, page: { AnyView(SystemMemoryPage(reading: $0)) })

    static let disk = SystemSection(name: "Disk", series: {
        $0.graph("Disk", .init(name: "Read", color: .read), \.diskRead, .init(name: "Write", color: .write), \.diskWrite,
                 unit: .bytesPerSecond, scale: .peak(floor: 1_000_000), leader: \.disk)
    }, values: {
        ["R: \(SystemText.text($0.newest?.diskRead, .bytesPerSecond))", "W: \(SystemText.text($0.newest?.diskWrite, .bytesPerSecond))"]
    }, page: { AnyView(SystemDiskPage(reading: $0)) })
}

/// #3100: a box of numbers under the graphs of a page.
struct SystemFigures: Equatable, Identifiable {
    struct Row: Equatable, Identifiable {
        let name: String, value: String, tip: String
        var id: String { name }
    }
    let title: String, rows: [Row]
    var id: String { title }

    static func cpu(_ reading: SystemReading) -> [SystemFigures] {
        let now = reading.newest, detail = reading.detail, machine = reading.machine
        let load = detail.load.isEmpty ? ProcessCellContent.dash : detail.load.map { String(format: "%.2f", $0) }.joined(separator: " ")
        // A Mac with one kind of core, and one that does not say, has no row for the other kind.
        let kinds: [Row] = [
            (machine.performance, "Performance", "Performance cores: the fast ones"),
            (machine.efficiency, "Efficiency", "Efficiency cores: the ones that save power"),
            (machine.performance + machine.efficiency == 0 ? machine.cores : 0, "Cores", "The cores of the processor"),
            (machine.logical, "Logical", "Logical processors: how many threads can run at the same moment"),
        ].filter { $0.0 > 0 }.map { Row(name: $0.1, value: "\($0.0)", tip: $0.2) }
        return [
            SystemFigures(title: "System", rows: [
                Row(name: "Processes", value: detail.processes.map { $0.formatted() } ?? ProcessCellContent.dash, tip: "All processes of this Mac"),
                Row(name: "Uptime", value: SystemText.uptime(detail.uptime), tip: "Time since this Mac was started"),
            ]),
            SystemFigures(title: "CPU", rows: [
                Row(name: "System", value: SystemText.text(now?.cpuSystem, .percent), tip: "Used by macOS itself"),
                Row(name: "User", value: SystemText.text(now?.cpuUser, .percent), tip: "Used by programs"),
                Row(name: "Idle", value: SystemText.text(reading.cpu.map { max(0, 1 - $0) }, .percent), tip: "Not in use"),
                Row(name: "Load", value: load, tip: "Load average: how many threads ran or waited to run, on average over 1, 5 and 15 minutes"),
            ]),
            SystemFigures(title: "Topology", rows: kinds),
        ]
    }

    static func memory(_ reading: SystemReading) -> [SystemFigures] {
        let now = reading.newest, parts = reading.detail.memory
        func bytes(_ value: UInt64?) -> String { SystemText.text(value.map { Double($0) }, .bytes) }     // not Double.init: that one is the bit pattern's
        return [
            SystemFigures(title: "Physical memory", rows: [
                Row(name: "Used", value: SystemText.text(now?.memoryUsed, .bytes), tip: "Memory in use: apps, wired and compressed"),
                Row(name: "Free", value: bytes(parts?.free), tip: "Memory that is not in use, or that can be given away at once"),
                Row(name: "Cached files", value: bytes(parts?.cached), tip: "Files kept in free memory, given away when a program needs it"),
            ]),
            SystemFigures(title: "In use", rows: [
                Row(name: "App", value: bytes(parts?.app), tip: "Memory of programs"),
                Row(name: "Wired", value: bytes(parts?.wired), tip: "Memory that has to stay in place"),
                Row(name: "Compressed", value: bytes(parts?.compressed), tip: "Memory pressed together to make room"),
            ]),
            SystemFigures(title: "Paging", rows: [
                Row(name: "Swap used", value: SystemText.text(now?.swapUsed, .bytes), tip: "Memory moved to the disk"),
                // 0: the kernel did not say, and the reader's own guess is not shown as its answer.
                Row(name: "Pressure", value: parts.flatMap { $0.pressureLevel > 0 ? $0.pressureState : nil } ?? ProcessCellContent.dash,
                    tip: "How hard it is for macOS to find free memory"),
            ]),
        ]
    }

    @MainActor static func disk(_ reading: SystemReading) -> [SystemFigures] {
        let now = reading.newest, since = reading.samples.first.map { "Since \(ProcessGraphData.clock.string(from: $0.time))" } ?? "Since the start"
        return [
            SystemFigures(title: "Now", rows: [
                Row(name: "Read", value: SystemText.text(now?.diskRead, .bytesPerSecond), tip: "Read from all disks in the last second"),
                Row(name: "Write", value: SystemText.text(now?.diskWrite, .bytesPerSecond), tip: "Written to all disks in the last second"),
            ]),
            SystemFigures(title: since, rows: [
                Row(name: "Bytes read", value: SystemText.text(reading.moved(\.diskRead), .bytes), tip: "Read since the graphs begin"),
                Row(name: "Bytes written", value: SystemText.text(reading.moved(\.diskWrite), .bytes), tip: "Written since the graphs begin"),
            ]),
        ]
    }
}

/// #3100: what the window shows. It holds the history while the window can be seen, and has no timer of its own.
@MainActor
final class SystemInfoModel: ObservableObject {
    /// The name of the open section; nil: the summary.
    @Published private(set) var page: String?
    @Published private(set) var reading: SystemReading
    let sections: [SystemSection]
    /// The page that was open before: the keys go back to its graph.
    private(set) var previous: String?
    // #3133: the main window's, set before the start.
    var leaders: ProcessLeaderHistory?, openLeader: ProcessLeaderOpen?

    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            if isCovered { rest() } else { wake() }
        }
    }

    private let history: MacHistory, read: @Sendable (SystemNeed) -> SystemDetail, keep: (String) -> Void
    private var token: MacHistory.Token?
    private var isStarted = false, isStopped = false, isReading = false
    /// Goes up with each page and each rest: an answer from before is dropped.
    private var turn = 0
    /// The sample the page was read for.
    private var askedFor: Int?

    init(history: MacHistory, machine: SystemMachine, read: @escaping @Sendable (SystemNeed) -> SystemDetail = SystemDetail.live,
         page: String = "", keep: @escaping (String) -> Void = { _ in }, sections: [SystemSection]? = nil) {
        (self.history, self.read, self.keep) = (history, read, keep)
        let sections = sections ?? SystemSection.all
        self.sections = sections
        self.page = sections.contains { $0.name == page } ? page : nil
        reading = SystemReading(machine: machine)
    }

    var section: SystemSection? { sections.first { $0.name == page } }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        wake()
    }

    func stop() {
        isStopped = true
        rest()
    }

    /// For a view to keep: it does not keep the model.
    func opens(_ name: String?) -> () -> Void { { [weak self] in self?.turn(to: name) } }

    /// A name that is no section, or nil, is the summary.
    func turn(to name: String?) {
        let new = sections.first { $0.name == name }?.name
        guard new != page, !isStopped else { return }
        if let page { previous = page }
        page = new
        keep(new ?? "")
        forget()
        ask()
    }

    private func wake() {
        guard isStarted, !isStopped, !isCovered, token == nil else { return }
        token = history.hold { [weak self] in self?.take() }
        take()
    }

    private func rest() {
        token?.release()
        token = nil
        forget()
    }

    private func forget() {
        turn += 1
        askedFor = nil
        if reading.detail != SystemDetail() { reading.detail = SystemDetail() }
    }

    private func take() {
        guard token != nil else { return }
        let now = history.samples()
        if now.taken != reading.taken {
            var new = reading
            new.take(now, leaders)
            reading = new
        }
        ask()
    }

    private func ask() {
        guard token != nil, let needs = section?.needs, !isReading, askedFor != reading.taken else { return }
        askedFor = reading.taken
        isReading = true
        let mine = turn, read = read
        Task { [weak self] in
            let found = await ProcessDetailWork.kernel { read(needs) }
            guard let self else { return }
            isReading = false
            guard mine == turn else { return ask() }        // another page meanwhile, or hidden or closed: then `ask` does nothing
            reading.detail = found
        }
    }
}
