import Foundation
import StatsCore

/// #3128: the rows of the Statistics page, in their usual order. The raw value is a name, never shown.
enum ProcessStatistic: String, CaseIterable, Sendable {
    case cpu, cpuUser, cpuSystem, cpuAverage, cpuOfMac, switches, switchRate, systemTime, userTime, totalTime, fastTime, fastShare, instructionsPerCycle, priority, nice
    case gpu, gpuPeak, gpuTime
    case memory, memoryChange, peakMemory, virtualSize, faults, faultRate, pageIns, residentMemory
    case diskRead, diskReadRate, diskWritten, diskWriteRate, diskTotal, diskTotalRate, diskAverageRate
    case networkReceived, networkReceiveRate, networkSent, networkSendRate, networkTotal, networkRate       // #3507
    case openFiles, threads, ports, runningTime, wakeups
    case energy, power

    enum Group: String, CaseIterable, Sendable {
        case cpu, gpu, memory, disk, network, other, energy
        var title: String {
            switch self {
            case .cpu: "CPU"
            case .gpu: "GPU"
            case .memory: "Memory"
            case .disk: "Disk"
            case .network: "Network"
            case .other: "Other"
            case .energy: "Energy"
            }
        }
        var rows: [ProcessStatistic] { ProcessStatistic.allCases.filter { $0.group == self } }
    }

    var group: Group {
        switch self {
        case .cpu, .cpuUser, .cpuSystem, .cpuAverage, .cpuOfMac, .switches, .switchRate, .systemTime, .userTime, .totalTime, .fastTime,
             .fastShare, .instructionsPerCycle, .priority, .nice: .cpu
        case .gpu, .gpuPeak, .gpuTime: .gpu
        case .memory, .memoryChange, .peakMemory, .virtualSize, .faults, .faultRate, .pageIns, .residentMemory: .memory
        case .diskRead, .diskReadRate, .diskWritten, .diskWriteRate, .diskTotal, .diskTotalRate, .diskAverageRate: .disk
        case .networkReceived, .networkReceiveRate, .networkSent, .networkSendRate, .networkTotal, .networkRate: .network
        case .openFiles, .threads, .ports, .runningTime, .wakeups: .other
        case .energy, .power: .energy
        }
    }

    /// In the list, and what more there is to say, for its tooltip.
    var words: (title: String, hint: String) {
        switch self {
        case .cpu: ("CPU per Core", "CPU used now. 100% is one core.")
        case .cpuUser: ("CPU (user)", "The part used by the program itself. 100% is one core.")
        case .cpuSystem: ("CPU (system)", "The part used by macOS for the program. 100% is one core.")
        case .cpuAverage: ("CPU (average)", "CPU time since the start, divided by the running time. 100% is one core.")
        case .cpuOfMac: ("CPU", "CPU used now. 100% is all cores of this Mac, as in the list.")
        case .switches: ("Context switches", "How often a core changed to or from this program since its start.")
        case .switchRate: ("Switches per second", "Context switches per second.")
        case .systemTime: ("System time", "CPU time macOS used for the program since its start.")
        case .userTime: ("User time", "CPU time the program itself used since its start.")
        case .totalTime: ("Total time", "CPU time since the start.")
        case .fastTime: ("Fast core time", "CPU time on the fast cores since the start.")
        case .fastShare: ("Fast core share", "The part of its CPU time since the start that it spent on the fast cores.")
        case .instructionsPerCycle: ("Instructions per cycle", "Of the cores, since the last reading. A low number: it mostly waits for memory.")
        case .priority: ("Priority", "Its base priority in macOS. A higher number goes first.")
        case .nice: ("Nice", "From \u{2212}20 to 20. A higher number gives way to others.")
        case .gpu: ("GPU", ProcessColumnSpec.aboutGPU)
        case .gpuPeak: ("Highest GPU", "The largest share since this window opened. It is read while this page or Performance is shown.")
        case .gpuTime: ("GPU time", ProcessColumnSpec.aboutGPUTime)
        case .memory: ("Memory", "Its memory footprint, as in Activity Monitor.")
        case .memoryChange: ("Memory change", "Since the last reading.")
        case .peakMemory: ("Peak memory", "The largest footprint since the start.")
        case .virtualSize: ("Virtual size", "Addresses it has reserved. Most of them take no memory.")
        case .faults: ("Page faults", "Since the start.")
        case .faultRate: ("Faults per second", "Page faults per second.")
        case .pageIns: ("Page-ins", "Pages that macOS had to read from a disk for it since the start.")
        case .residentMemory: ("Resident memory", "What of it is in memory now, with parts that it shares.")
        case .diskRead: ("Bytes read", "From disk since the start.")
        case .diskReadRate: ("Read rate", "Read from disk now.")
        case .diskWritten: ("Bytes written", "To disk since the start.")
        case .diskWriteRate: ("Write rate", "Written to disk now.")
        case .diskTotal: ("Total bytes", "Read and written since the start.")
        case .diskTotalRate: ("Total rate", "Read and written now.")
        case .diskAverageRate: ("Average rate", "Total bytes divided by the running time.")
        case .networkReceived: ("Bytes received", ProcessColumnSpec.aboutCounted)
        case .networkReceiveRate: ("Receive rate", ProcessColumnSpec.aboutReceive)
        case .networkSent: ("Bytes sent", ProcessColumnSpec.aboutCounted)
        case .networkSendRate: ("Send rate", ProcessColumnSpec.aboutSend)
        case .networkTotal: ("Network total", "Received and sent. " + ProcessColumnSpec.aboutCounted)
        case .networkRate: ("Network rate", ProcessColumnSpec.aboutNetwork)
        case .openFiles: ("Open files", "Files, connections and pipes it has open now.")
        case .threads: ("Threads", "Threads it has now.")
        case .ports: ("Mach ports", ProcessColumnSpec.aboutPorts)
        case .runningTime: ("Running time", "Since its start, by the clock of this Mac.")
        case .wakeups: ("Wakeups per second", "How often it woke a core.")
        case .energy: ("Energy", "Used since the start.")
        case .power: ("Power", "Used now.")
        }
    }

    func text(_ value: Double) -> String? {
        typealias F = ProcessFormat
        switch self {
        case .cpu, .cpuUser, .cpuSystem, .cpuAverage: return F.percent(value)
        case .switches, .switchRate, .priority, .nice, .faults, .faultRate, .pageIns, .openFiles, .threads, .ports, .wakeups:
            return Int(exactly: value.rounded()).map { $0.formatted() }
        case .fastShare: return F.percent(value)
        case .instructionsPerCycle: return String(format: "%.2f", value)
        case .cpuOfMac, .gpu, .gpuPeak: return F.share(value)
        case .systemTime, .userTime, .totalTime, .fastTime, .gpuTime: return F.cpuTime(value)
        case .memory, .peakMemory, .virtualSize, .residentMemory, .diskRead, .diskWritten, .diskTotal, .networkReceived, .networkSent, .networkTotal: return StatsFormat.bytes(value)
        case .memoryChange: return F.change(value)
        case .diskReadRate, .diskWriteRate, .diskTotalRate, .diskAverageRate, .networkReceiveRate, .networkSendRate, .networkRate: return StatsFormat.rateMenu(value)
        case .runningTime: return F.span(value)
        case .energy: return F.energy(value)
        case .power: return F.watts(value)
        }
    }

    /// The history has its samples; the others are kept by the window itself.
    func inHistory(_ sample: ProcessSample) -> Double? {
        switch self {
        case .cpu: sample.cpu
        case .cpuUser: sample.cpuUser
        case .cpuSystem: sample.cpuSystem
        case .cpuOfMac: sample.cpu.map { $0 / ProcessFormat.cores }
        case .gpu: sample.gpu
        case .memory: sample.memory
        case .diskReadRate: sample.diskRead
        case .diskWriteRate: sample.diskWrite
        case .diskTotalRate: sample.disk
        case .networkReceiveRate: sample.received
        case .networkSendRate: sample.sent
        case .networkRate: sample.network
        default: nil
        }
    }
    static let ofHistory: Set<ProcessStatistic> = [.cpu, .cpuUser, .cpuSystem, .cpuOfMac, .gpu, .memory, .diskReadRate, .diskWriteRate, .diskTotalRate,
                                                .networkReceiveRate, .networkSendRate, .networkRate]
    /// By a call of its own for this program (`ProcessCounts`).
    static let ofCounts: Set<ProcessStatistic> = [.switches, .switchRate, .priority, .virtualSize, .faults, .faultRate, .pageIns, .openFiles, .threads, .ports]
}

/// One row as it is shown.
struct ProcessStatisticLine: Equatable, Sendable {
    enum Side: Equatable, Sendable { case above, below }
    let id: ProcessStatistic
    var value: Double?, min: Double?, max: Double?, average: Double?, median: Double?
    /// Why there is no value.
    var why: String?
    /// #3507: what is to be said about the value.
    var note: String?

    var difference: Double? { min.flatMap { low in max.map { $0 - low } } }

    /// More than 5% away from its average; at 5% it is not.
    var side: Side? {
        // #3151: a change is around 0, where any one is far from the average.
        guard id != .memoryChange, let value, let average else { return nil }
        // The last digits of a Double are not a difference.
        let off = value - average, most = abs(average) * 0.05 * (1 + 1e-9)
        return off > most ? .above : off < -most ? .below : nil
    }

    static func average(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }
    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted(), middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}

/// What the page counts from the moment its window opens. A value, kept by the window's model.
struct ProcessStatistics {
    /// The newest 512 values.
    private struct Recent {
        var all: [Double] = []
        private var next = 0
        mutating func add(_ value: Double) {
            guard all.count >= ProcessHistory.length else { return all.append(value) }
            all[next] = value
            next = (next + 1) % ProcessHistory.length
        }
    }
    /// A counter that gives a rate.
    private struct Counter {
        private var count: UInt64?, time = Date.distantPast
        private(set) var rate: Double?
        mutating func take(_ new: UInt64?, at now: Date, longest: Double) {
            let seconds = now.timeIntervalSince(time)
            if new != nil, count != nil, (0..<ProcessTable.shortestSpan).contains(seconds) { return }   // too soon: as in the table
            if let new, let count, new >= count, seconds > 0, seconds <= longest { rate = Double(new - count) / seconds } else { rate = nil }
            (count, time) = (new, now)
        }
    }

    private var values: [ProcessStatistic: Double] = [:]
    private var range: [ProcessStatistic: ClosedRange<Double>] = [:]
    private var recent: [ProcessStatistic: Recent] = [:]
    private var switches = Counter(), faults = Counter()
    private var row: ProcessRow?, counts = ProcessCounts()
    /// #3303: the open files, from the root helper. nil: it has not told them.
    private(set) var toldFiles: ProcessFileCount?

    var isEmpty: Bool { row == nil }
    var lacksFiles: Bool { counts.files == .refused }

    mutating func take(_ row: ProcessRow) {
        self.row = row
        for id in ProcessStatistic.allCases where !ProcessStatistic.ofCounts.contains(id) { put(id, Self.value(id, row)) }
        put(.gpuPeak, range[.gpu]?.upperBound)
    }

    mutating func take(_ counts: ProcessCounts, at now: Date, longest: Double) {
        self.counts = counts
        let task = counts.task.value
        switches.take(task?.switches, at: now, longest: longest)
        faults.take(task?.faults, at: now, longest: longest)
        put(.switches, task?.switches.map { Double($0) })
        put(.switchRate, switches.rate)
        put(.priority, task?.priority.map { Double($0) })
        put(.virtualSize, task.map { Double($0.virtualSize) })
        put(.faults, task?.faults.map { Double($0) })
        put(.faultRate, faults.rate)
        put(.pageIns, task?.pageIns.map { Double($0) })
        put(.threads, task.map { Double($0.threads) })
        put(.ports, counts.ports.value.map { Double($0) })
        // The told one is counted when it comes, not once more with each reading.
        if counts.files.value != nil { toldFiles = nil }
        if toldFiles == nil { put(.openFiles, counts.files.value.map { Double($0) }) }
    }

    /// #3303: nil: not told, or no longer true. Of a list that was cut only a least number is known, and that is no value.
    mutating func take(told files: ProcessFileCount?) {
        guard lacksFiles else { return toldFiles = nil }
        toldFiles = files
        put(.openFiles, files.flatMap { $0.isCut ? nil : Double($0.count) })
    }

    private mutating func put(_ id: ProcessStatistic, _ value: Double?) {
        guard let value, value.isFinite else { return values[id] = nil }
        values[id] = value
        let old = range[id] ?? value...value
        range[id] = min(old.lowerBound, value)...max(old.upperBound, value)
        if !ProcessStatistic.ofHistory.contains(id) { recent[id, default: Recent()].add(value) }
    }

    private static func value(_ id: ProcessStatistic, _ row: ProcessRow) -> Double? {
        let numbers = row.numbers, rates = row.rates
        func each(_ all: Double) -> Double? { row.age.flatMap { row.id.startSeconds > 0 && $0 > 0 ? all / $0 : nil } }
        let diskTotal = (numbers?.diskRead).flatMap { read in (numbers?.diskWritten).map { Double(read) + Double($0) } }
        switch id {
        case .cpu: return rates?.cpu
        case .cpuUser: return rates.flatMap { all in all.cpuSystem.map { max(all.cpu - $0, 0) } }
        case .cpuSystem: return rates?.cpuSystem
        case .cpuAverage: return numbers.flatMap { each($0.cpuSeconds) }
        case .cpuOfMac: return rates.map { $0.cpu / ProcessFormat.cores }
        case .systemTime: return numbers?.systemSeconds
        case .userTime: return numbers.map { max($0.cpuSeconds - $0.systemSeconds, 0) }
        case .totalTime: return numbers?.cpuSeconds
        case .fastTime: return numbers?.fastSeconds
        case .fastShare: return numbers.flatMap { all in all.cpuSeconds > 0 ? all.fastSeconds.map { min($0 / all.cpuSeconds, 1) } : nil }
        case .instructionsPerCycle: return rates?.instructionsPerCycle
        case .nice: return Double(row.nice)
        case .gpu: return row.gpu.value?.share
        case .gpuTime: return row.gpu.value?.seconds
        case .memory: return (numbers?.memory).map { Double($0) }
        case .memoryChange: return rates?.memoryChange
        case .peakMemory: return (numbers?.peakMemory).map { Double($0) }
        case .residentMemory: return numbers.map { Double($0.residentMemory) }
        case .diskRead: return (numbers?.diskRead).map { Double($0) }
        case .diskReadRate: return rates?.diskRead
        case .diskWritten: return (numbers?.diskWritten).map { Double($0) }
        case .diskWriteRate: return rates?.diskWritten
        case .diskTotal: return diskTotal
        case .diskTotalRate: return row.diskRate
        case .diskAverageRate: return diskTotal.flatMap(each)
        case .networkReceived: return (row.network.value?.received).map { Double($0) }
        case .networkReceiveRate: return row.network.value?.rates?.received
        case .networkSent: return (row.network.value?.sent).map { Double($0) }
        case .networkSendRate: return row.network.value?.rates?.sent
        case .networkTotal: return row.network.value?.total
        case .networkRate: return (row.network.value?.rates).map { $0.received + $0.sent }
        case .runningTime: return row.id.startSeconds > 0 ? row.age : nil
        case .wakeups: return rates?.wakeups
        case .energy: return numbers?.energy
        case .power: return rates?.power
        case .switches, .switchRate, .priority, .virtualSize, .faults, .faultRate, .pageIns, .openFiles, .threads, .ports, .gpuPeak: return nil
        }
    }

    /// All rows in their usual order. `isPaused`: #3507: nothing reads now.
    func lines(_ samples: [ProcessSample], ownUser: uid_t = ProcessCellContent.ownUser, isPaused: Bool = false) -> [ProcessStatisticLine] {
        let since = (row?.network.value?.since).map(ProcessColumnSpec.countedSince)
        return ProcessStatistic.allCases.map { id in
            let past = ProcessStatistic.ofHistory.contains(id) ? samples.compactMap { id.inHistory($0) } : recent[id]?.all ?? []
            return ProcessStatisticLine(id: id, value: values[id], min: range[id]?.lowerBound, max: range[id]?.upperBound,
                                        average: ProcessStatisticLine.average(past), median: ProcessStatisticLine.median(past),
                                        why: values[id] == nil ? why(id, ownUser, isPaused) : nil,
                                        note: [.networkReceived, .networkSent, .networkTotal].contains(id) ? since : nil)
        }
    }

    static let noTime = "It has used no CPU time yet.", noCycles = "This Mac does not count them."
    static let noCore = "It ran on no core since the last reading."

    private func why(_ id: ProcessStatistic, _ ownUser: uid_t, _ isPaused: Bool) -> String {
        typealias Spec = ProcessColumnSpec
        guard let row else { return Spec.tooEarly }
        let refused = row.userID == ownUser ? Spec.refused : Spec.refusedOther
        func asked<Value>(_ answer: ProcessAnswer<Value>, _ given: String) -> String {
            switch answer {
            case .notAsked, .late: Spec.tooEarly
            case .missing, .refused: refused
            case .given: given
            }
        }
        switch id {
        case .openFiles where toldFiles?.isCut == true && counts.files == .refused:
            return "It has more than \(toldFiles?.count.formatted() ?? "") files open. Prosper does not count further."
        case .openFiles: return asked(counts.files, refused)
        case .ports: return asked(counts.ports, refused)
        case .switches, .faults, .pageIns: return asked(counts.task, Spec.full)
        case .switchRate: return asked(counts.task, counts.task.value?.switches == nil ? Spec.full : Spec.tooEarly)
        case .faultRate: return asked(counts.task, counts.task.value?.faults == nil ? Spec.full : Spec.tooEarly)
        case .priority, .virtualSize, .threads: return asked(counts.task, Spec.refused)
        case .runningTime: return Spec.noStart
        case .gpu, .gpuPeak, .gpuTime: return Spec.lackingGPU(row)
        case .networkReceived, .networkReceiveRate, .networkSent, .networkSendRate, .networkTotal, .networkRate:
            return isPaused && row.network == .notAsked ? Spec.paused : Spec.lackingNetwork(row) ?? refused
        default: break
        }
        guard let numbers = row.numbers else { return refused }
        let isUntold = switch id {          // #3201: by the root helper
        case .peakMemory, .wakeups, .fastTime, .fastShare, .instructionsPerCycle: numbers.isPartial
        case .memory, .memoryChange, .diskRead, .diskReadRate, .diskWritten, .diskWriteRate, .diskTotal, .diskTotalRate, .diskAverageRate:
            numbers.memory == nil
        default: false
        }
        if isUntold { return Spec.refused }
        switch id {
        case .cpuAverage, .diskAverageRate: return Spec.noStart
        case .fastTime: return Spec.oneKind
        case .fastShare: return numbers.fastSeconds == nil ? Spec.oneKind : Self.noTime
        case .instructionsPerCycle: return !numbers.countsCycles ? Self.noCycles : row.rates == nil ? Spec.tooEarly : Self.noCore
        case .energy: return Spec.refused
        case .power: return numbers.energy == nil ? Spec.refused : Spec.tooEarly
        default: return Spec.tooEarly
        }
    }
}

// MARK: - The list's columns, and what is kept of it

enum ProcessStatisticColumn: String, CaseIterable, Sendable {
    case property, value, min, max, difference, average, median

    var title: String {
        switch self {
        case .property: "Property"
        case .value: "Value"
        case .min: "Min"
        case .max: "Max"
        case .difference: "Difference"
        case .average: "Average"
        case .median: "Median"
        }
    }
    var hint: String {
        switch self {
        case .property: "What is counted"
        case .value: "The last reading. \u{25B2}: more than 5% above its average, \u{25BC}: more than 5% below."
        case .min: "The smallest since this window opened"
        case .max: "The largest since this window opened"
        case .difference: "Between the smallest and the largest"
        case .average: "Of the last \(ProcessHistory.length) readings at most"
        case .median: "Half of the last readings are above it, half below"
        }
    }

    func number(_ line: ProcessStatisticLine) -> Double? {
        switch self {
        case .property: nil
        case .value: line.value
        case .min: line.min
        case .max: line.max
        case .difference: line.difference
        case .average: line.average
        case .median: line.median
        }
    }

    /// nil: a dash.
    func text(_ line: ProcessStatisticLine) -> String? {
        if self == .property { return line.id.words.title }
        // A difference has no sign.
        return number(line).flatMap(self == .difference && line.id == .memoryChange ? { StatsFormat.bytes($0) } : line.id.text)
    }
}

/// Folded groups, sort and column widths, as they are kept. What cannot be read of it is the usual one.
struct ProcessStatisticsLayout: Equatable {
    struct Sort: Equatable {
        let column: ProcessStatisticColumn, ascending: Bool
        /// Text begins with A, a number with the largest; the third click is the usual order.
        static func after(_ old: Sort?, click column: ProcessStatisticColumn) -> Sort? {
            let first = column == .property
            guard let old, old.column == column else { return Sort(column: column, ascending: first) }
            return old.ascending == first ? Sort(column: column, ascending: !first) : nil
        }
    }
    static let usualShares = [0.24, 0.136] + Array(repeating: 0.1248, count: 5)

    var folded: Set<ProcessStatistic.Group> = []
    var sort: Sort?
    /// Of the width there is, in the order of the columns; together 1, or more when the person made them wider than the window.
    var shares = usualShares
    /// #3489: whether the columns were wider than the room when the person dragged them. Beside a permanent scroll bar the shares
    /// do not tell it: they are then parts of the room and the bar. nil: kept by a version before this, or never dragged.
    var wasWide: Bool?

    init() {}
    init(stored: Any?) {
        guard let all = stored as? [String: Any] else { return }
        folded = Set((all["folded"] as? [Any] ?? []).compactMap { ($0 as? String).flatMap(ProcessStatistic.Group.init(rawValue:)) })
        sort = (all["sort"] as? String).flatMap(ProcessStatisticColumn.init(rawValue:)).map { Sort(column: $0, ascending: all["ascending"] as? Bool ?? false) }
        if let found = all["shares"] as? [Double], found.count == Self.usualShares.count, found.allSatisfy({ $0 > 0 && $0 <= 4 }) {
            (shares, wasWide) = (found, all["wide"] as? Bool)
        }
    }
    var kept: [String: Any] {
        var all: [String: Any] = ["folded": folded.map(\.rawValue).sorted(), "shares": shares]
        if let sort { (all["sort"], all["ascending"]) = (sort.column.rawValue, sort.ascending) }
        if let wasWide { all["wide"] = wasWide }
        return all
    }

    var isWide: Bool { wasWide ?? Self.isWide(shares) }
    private static func isWide(_ shares: [Double]) -> Bool { shares.reduce(0, +) > 1.001 }

    /// Whole points for each column: its share, never under its least; then the others give way.
    static func widths(_ shares: [Double], in width: CGFloat, least: [CGFloat], isWide: Bool? = nil) -> [CGFloat] {
        guard shares.count == least.count, width.isFinite else { return least }
        let wanted = zip(shares, least).map { Swift.max((CGFloat($0) * width + 0.001).rounded(.down), $1) }
        let isWide = isWide ?? Self.isWide(shares), over = wanted.reduce(0, +) - width
        let room = zip(wanted, least).map { $0 - $1 }, all = room.reduce(0, +)
        var widths = wanted
        if !isWide, over > 0, all > 0 {
            let part = Swift.min(over / all, 1)
            widths = zip(wanted, room).map { ($0 - $1 * part).rounded(.down) }
        }
        // The points lost to rounding go to the first one.
        let left = width - widths.reduce(0, +)
        if !isWide, left > 0, !widths.isEmpty { widths[0] += left }
        return widths
    }

    /// The rows of one group. Without a value they are last both ways; equal ones keep the usual order.
    func ordered(_ lines: [ProcessStatisticLine]) -> [ProcessStatisticLine] {
        guard let sort else { return lines }
        return lines.enumerated().sorted { a, b in
            if sort.column == .property {
                let (x, y) = (a.element.id.words.title, b.element.id.words.title)
                return sort.ascending ? x < y : x > y
            }
            switch (sort.column.number(a.element), sort.column.number(b.element)) {
            case let (x?, y?) where x != y: return sort.ascending ? x < y : x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }
}
