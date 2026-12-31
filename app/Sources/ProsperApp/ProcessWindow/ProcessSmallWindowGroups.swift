import Foundation
import StatsCore

// #3441: what the small window of the menu bar item shows. Everything here is pure.

/// The sections, in the order of the bar at the bottom. The raw value is what is stored.
enum ProcessSmallSection: String, CaseIterable, Sendable {
    case graphs, cpu, memory, disk, network, gpu, gpuMemory

    var title: String {
        switch self {
        case .graphs: "Graphs"
        case .cpu: "CPU"
        case .memory: "Memory"
        case .disk: "Disk"
        case .network: "Network"
        case .gpu: "GPU"
        case .gpuMemory: "GPU Memory"
        }
    }
    /// What the list of processes is read with; nil: the section needs no list.
    var reads: ProcessReads? {
        switch self {
        case .graphs, .gpuMemory: nil
        case .cpu: [.responsible, .coalitions, .cpuTotal]
        case .memory: [.responsible, .memoryTotal]
        case .disk: [.responsible, .coalitions, .diskTotal]
        case .network: [.responsible]
        case .gpu: [.responsible, .gpu]
        }
    }
    /// A number that needs two readings.
    var isRate: Bool { [.cpu, .disk, .network, .gpu].contains(self) }
}

/// What macOS says of one program, or of a group. `late`: it takes a second reading. Neither that nor `refused` is a 0.
enum ProcessSmallValue: Equatable, Sendable {
    case given(Double), late, refused
    var number: Double? { if case .given(let value) = self { value } else { nil } }
}

/// One row: an app with its helpers.
struct ProcessSmallGroup: Equatable, Identifiable, Sendable {
    /// The program that all others belong to. It is the row: number and start time.
    let row: ProcessRow
    /// It first, then the others in the order of the list.
    var members: [ProcessIdentity]
    var value: ProcessSmallValue
    /// How many of them macOS tells nothing of.
    var untold = 0
    /// It has ended while the list stood still.
    var isEnded = false

    var id: ProcessIdentity { row.id }
    var name: String { row.shownName }
    var below: String {
        if isEnded { return "Ended" }
        let count = members.count == 1 ? "1 process" : "\(members.count.formatted()) processes"
        return untold > 0 && value.number != nil ? "\(count), \(untold.formatted()) not told" : count
    }
}

enum ProcessSmallGroups {
    static let most = 15

    /// The app that this program is a helper of, by what the list says in "Responsible app"; nil: it stands for itself.
    /// - An app that has ended has no helpers: its number may be another program's by now, one that is younger than the helper.
    /// - macOS makes a terminal responsible for all that was typed in it. A shell is no part of the terminal, nor is a tool of an
    ///   editor: a helper has its file in the app, or is a service (XPC, extension) that macOS started for the app.
    static func app(of row: ProcessRow, _ listed: [Int32: ProcessRow]) -> ProcessRow? {
        guard let pid = row.facts.responsible.value?.pid, pid != row.id.pid, let app = listed[pid],
              (app.id.startSeconds, app.id.startMicroseconds) <= (row.id.startSeconds, row.id.startMicroseconds),
              let file = row.path, isPart(file, of: app.path) else { return nil }
        return app
    }

    static func isPart(_ file: String, of app: String?) -> Bool {
        if file.contains(".xpc/") || file.contains(".appex/") { return true }
        guard let app, let end = app.range(of: ".app/") else { return false }
        return file.hasPrefix(app[..<end.upperBound])
    }

    static func of(_ rows: [ProcessRow], _ value: (ProcessRow) -> ProcessSmallValue) -> [ProcessSmallGroup] {
        var once = Set<ProcessIdentity>()           // the list can name a process twice
        let rows = rows.filter { $0.state != .zombie && once.insert($0.id).inserted }
        let listed = Dictionary(rows.map { ($0.id.pid, $0) }, uniquingKeysWith: { first, _ in first })
        func head(_ row: ProcessRow) -> ProcessRow {
            var head = row, seen: Set = [row.id]
            while let app = app(of: head, listed) {
                guard seen.insert(app.id).inserted else { return row }      // each says the other: nobody is the app
                head = app
            }
            return head
        }
        var parts: [ProcessIdentity: (row: ProcessRow, all: [ProcessRow])] = [:], order: [ProcessIdentity] = []
        for row in rows {
            let head = head(row)
            if parts[head.id] == nil { order.append(head.id) }
            parts[head.id, default: (head, [])].all.append(row)
        }
        return order.compactMap { id in
            guard let (head, all) = parts[id] else { return nil }
            var sum: Double?, late = 0, refused = 0
            for row in all {
                switch value(row) {
                case .given(let number) where number.isFinite && number >= 0: sum = (sum ?? 0) + number
                case .late: late += 1
                case .given, .refused: refused += 1
                }
            }
            return ProcessSmallGroup(row: head, members: [id] + all.map(\.id).filter { $0 != id },
                                     value: Self.together(sum, late: late), untold: refused)
        }
    }

    /// A 0 beside one that is late is not known to be a 0.
    private static func together(_ sum: Double?, late: Int) -> ProcessSmallValue {
        if late > 0, sum ?? 0 <= 0 { return .late }
        return sum.map { .given($0) } ?? .refused
    }

    /// The rows in their order. One that uses nothing, or of which nothing is told, has none.
    static func top(_ all: [ProcessSmallGroup]) -> [ProcessSmallGroup] {
        let used = all.filter { $0.value.number ?? 0 > 0 }.sorted {
            let (a, b) = ($0.value.number ?? 0, $1.value.number ?? 0)
            return a != b ? a > b : $0.id.pid < $1.id.pid
        }
        return Array(used.prefix(most))
    }

    /// While the list stands still: the same rows in the same places, with the numbers of now.
    static func still(_ shown: [ProcessSmallGroup], _ all: [ProcessSmallGroup]) -> [ProcessSmallGroup] {
        let now = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return shown.map { old in
            if let new = now[old.id] { return new }
            var gone = old
            (gone.isEnded, gone.value) = (true, .refused)
            return gone
        }
    }
}

/// The connections of one reading, by program.
struct ProcessSmallNet: Sendable, Equatable {
    var programs: [ProcessIdentity: ProcessSmallValue] = [:]
    /// false: this macOS told no bytes.
    var isCounted = true
    /// Of the whole Mac, bytes per second.
    var received: Double?, sent: Double?

    init(programs: [ProcessIdentity: ProcessSmallValue] = [:], isCounted: Bool = true, received: Double? = nil, sent: Double? = nil) {
        (self.programs, self.isCounted, self.received, self.sent) = (programs, isCounted, received, sent)
    }

    init(_ reading: FlowReading, _ rates: [String: FlowRates]) {
        isCounted = reading.isCounted
        for flow in reading.flows {
            let id = flow.program.id, before = programs[id]
            if let rate = rates[flow.id] {
                programs[id] = .given((before?.number ?? 0) + rate.received + rate.sent)
            } else if before?.number == nil {
                programs[id] = flow.received == nil || flow.sent == nil ? before ?? .refused : .late
            }
        }
    }
}

/// What came of one reading. What the section does not show is nil.
struct ProcessSmallReading: Sendable {
    var rows: [ProcessRow]?
    var totals = ProcessTotals()
    var net: ProcessSmallNet?
    var gpuMemory: Double?
}

/// One reading, made ready beside the main thread.
struct ProcessSmallMade: Sendable {
    let section: ProcessSmallSection
    var all: [ProcessSmallGroup] = []
    /// No program that uses something has its number yet: a second reading is needed.
    var isLate = false
    /// false: macOS tells the number of no program.
    var isKnown = false
    /// What the Mac does not tell, in one sentence.
    var notice: String?
    var total = ""

    init(_ section: ProcessSmallSection, _ reading: ProcessSmallReading, memory: Double, cores: Double = ProcessFormat.cores) {
        self.section = section
        let rows = reading.rows ?? []
        all = section.reads == nil ? [] : ProcessSmallGroups.of(rows) { Self.value($0, section, reading.net) }
        isKnown = all.contains { $0.value.number != nil }
        isLate = all.contains { $0.value == .late } && !all.contains { $0.value.number ?? 0 > 0 }
        let untold = all.reduce(0) { $0 + $1.untold }
        notice = Self.notice(section, untold: untold, isKnown: isKnown || isLate, net: reading.net)
        total = Self.total(section, reading, memory: memory)
        guard section == .cpu, cores > 0 else { return }
        for place in all.indices { if let used = all[place].value.number { all[place].value = .given(used / cores) } }       // of the whole Mac, as the total
    }

    /// Off the main thread: a list has a thousand programs and more.
    nonisolated static func make(_ section: ProcessSmallSection, _ reading: ProcessSmallReading, memory: Double) async -> ProcessSmallMade {
        await Task.detached(priority: .userInitiated) { ProcessSmallMade(section, reading, memory: memory) }.value
    }

    static func value(_ row: ProcessRow, _ section: ProcessSmallSection, _ net: ProcessSmallNet?) -> ProcessSmallValue {
        // As in the list: where macOS refuses the numbers of a program, those of its group while it is alone there.
        let isRefused = row.numbers == nil, alone = isRefused ? row.group.flatMap { $0.isOne ? $0 : nil } : nil
        func rate(_ own: Double?, _ group: (ProcessGroup.Rates) -> Double?) -> ProcessSmallValue {
            if let own { return .given(own) }
            if let alone, alone.usage.value != nil {
                return alone.hasOwnRates ? group(alone.rates).map { .given($0) } ?? .late : .late
            }
            return isRefused || row.rates != nil ? .refused : .late
        }
        switch section {
        case .graphs, .gpuMemory: return .refused
        case .cpu: return rate(row.rates?.cpu) { $0.cpu }
        case .memory: return (row.numbers?.memory).map { .given(Double($0)) } ?? .refused
        case .disk:
            func both(_ read: Double?, _ written: Double?) -> Double? { read.flatMap { one in written.map { one + $0 } } }
            return rate(both(row.rates?.diskRead, row.rates?.diskWritten)) { both($0.diskRead, $0.diskWritten) }
        case .network: return net?.programs[row.id] ?? (net?.isCounted == true ? .given(0) : .refused)       // it has no connection, or is not ours: the sentence says so
        case .gpu:
            switch row.gpu {
            case .given(let use): return use.share.map { .given($0) } ?? .late
            case .notAsked, .late: return .late
            case .missing, .refused: return .refused
            }
        }
    }

    static func notice(_ section: ProcessSmallSection, untold: Int, isKnown: Bool, net: ProcessSmallNet?) -> String? {
        func of(_ what: String) -> String? {
            guard untold > 0 else { return nil }
            return isKnown ? "macOS does not tell the \(what) of \(untold == 1 ? "1 other program" : "\(untold.formatted()) other programs")."
                : "macOS does not tell the \(what) of the programs."
        }
        switch section {
        case .graphs: return nil
        case .cpu: return of("CPU use")
        case .memory: return of("memory")
        case .disk: return of("disk use")
        case .gpu: return of("GPU use")
        case .network:
            return net?.isCounted == false ? "macOS did not tell the bytes of the connections."
                : "Without the programs of the system and of other users."
        case .gpuMemory: return "macOS does not tell how much of it each program uses."
        }
    }

    static func total(_ section: ProcessSmallSection, _ reading: ProcessSmallReading, memory: Double) -> String {
        func rate(_ value: Double?) -> String { value.flatMap { $0.isFinite && $0 >= 0 ? StatsFormat.rateMenu($0) : nil } ?? ProcessCellContent.dash }
        switch section {
        case .graphs: return ""
        case .cpu: return reading.totals.cpuText
        case .memory: return reading.totals.usedText
        case .disk: return "R: \(rate(reading.totals.diskRead))  W: \(rate(reading.totals.diskWritten))"
        case .network: return "R: \(rate(reading.net?.received))  S: \(rate(reading.net?.sent))"
        case .gpu: return reading.totals.gpu.flatMap(share) ?? ProcessCellContent.dash
        case .gpuMemory:
            let used = SystemText.text(reading.gpuMemory, .bytes)
            return memory > 0 ? "\(used) / \(SystemText.size(memory))" : used
        }
    }

    static func share(_ value: Double) -> String? {
        guard value.isFinite, value >= 0 else { return nil }
        return value > 0 && value < 0.000_05 ? "< 0.01%" : String(format: "%.2f%%", min(value, 1) * 100)
    }

    /// The number of a row. A dash where there is none.
    static func text(_ group: ProcessSmallGroup, _ section: ProcessSmallSection) -> String {
        guard let value = group.value.number, value.isFinite else { return ProcessCellContent.dash }
        switch section {
        case .cpu, .gpu: return share(value) ?? ProcessCellContent.dash
        case .disk, .network: return StatsFormat.rateMenu(value)
        case .memory, .graphs, .gpuMemory: return StatsFormat.bytes(value)
        }
    }
}

/// What the window keeps. Sizes are of the usual text size.
struct ProcessSmallLayout: Equatable {
    static let usualSize = CGSize(width: 440, height: 440), leastSize = CGSize(width: 426, height: 260), mostLength: CGFloat = 4_000
    var section = ProcessSmallSection.graphs
    var isPinned = false, isAutomatic = true
    var size = ProcessSmallLayout.usualSize
    /// Where the pinned window was left: its lower left corner. nil: never pinned.
    var place: CGPoint?

    init() {}
    /// What is not known, or is no number that a window can have, is the usual one.
    init(stored: Any?) {
        guard let all = stored as? [String: Any] else { return }
        func number(_ key: String, _ range: ClosedRange<CGFloat>) -> CGFloat? {
            (all[key] as? Double).map { CGFloat($0) }.flatMap { $0.isFinite && range.contains($0) ? $0 : nil }
        }
        section = (all["section"] as? String).flatMap(ProcessSmallSection.init(rawValue:)) ?? .graphs
        isPinned = all["pinned"] as? Bool ?? false
        isAutomatic = all["automatic"] as? Bool ?? true
        if let width = number("width", Self.leastSize.width...Self.mostLength), let height = number("height", Self.leastSize.height...Self.mostLength) {
            size = CGSize(width: width, height: height)
        }
        if let x = number("x", -100_000...100_000), let y = number("y", -100_000...100_000) { place = CGPoint(x: x, y: y) }
    }
    var kept: [String: Any] {
        var all: [String: Any] = ["section": section.rawValue, "pinned": isPinned, "automatic": isAutomatic,
                                  "width": Double(size.width), "height": Double(size.height)]
        if let place { (all["x"], all["y"]) = (Double(place.x), Double(place.y)) }
        return all
    }
}
