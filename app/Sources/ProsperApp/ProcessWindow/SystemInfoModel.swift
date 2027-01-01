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
enum SystemNeed: Sendable { case load, memory, links }

struct SystemDetail: Equatable, Sendable {
    /// Over 1, 5 and 15 minutes; empty: not known.
    var load: [Double] = []
    var uptime: Int?, processes: Int?
    var memory: MemorySample?
    /// #3137: by BSD name. nil: not read yet.
    var links: [String: NetworkLink]?
    /// #3138: nil: not read yet.
    var speed: CPUSpeed?
    /// #3429: of all programs.
    var threads: Int?

    /// Asked off the main thread, once for each new sample and only for the open page. #3138: each window has its own, for
    /// the speed is measured from one reading to the next.
    static func live(_ speed: CPUSpeedReader = CPUSpeedReader()) -> @Sendable (SystemNeed) -> SystemDetail { { read($0, speed) } }
    private static func read(_ need: SystemNeed, _ speed: CPUSpeedReader) -> SystemDetail {
        switch need {
        case .load:
            var reader = CPUReader(frequency: false)
            let cpu = try? reader.read()
            return SystemDetail(load: cpu?.loadAverage ?? [], uptime: cpu.flatMap { $0.uptimeSeconds > 0 ? $0.uptimeSeconds : nil },
                                processes: ProcessTable.count(), speed: speed.read(), threads: ThreadCount.read())     // #3429: about 0.02 ms
        case .memory:
            var reader = MemoryReader()
            return SystemDetail(memory: try? reader.read())
        case .links: return SystemDetail(links: NetworkLinks.shared.read())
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
    /// #3137: of the newest sample.
    var latest = MacNow()
    /// #3143: the highest of each sensor since the window has read it, by its name.
    var peaks: [String: Double] = [:]
    /// #3138: what the person chose; `showsCores` is what is shown.
    var isPerCore = false
    /// #3147: of the start disk; nil: not read yet.
    var health: SystemHealth?

    var newest: MacSample? { samples.last }
    /// #3137: a Mac that never gave a number for it has none.
    var hasGPU: Bool { latest.hasGPU ?? true }
    /// #3142
    var hasPower: Bool { latest.hasPower ?? true }
    var hasBattery: Bool { latest.hasBattery ?? true }
    var cpu: Double? { newest.flatMap { now in now.cpuSystem.flatMap { system in now.cpuUser.map { system + $0 } } } }

    typealias Value = KeyPath<MacSample, Double?>
    typealias Leader = KeyPath<ProcessLeaders, ProcessLeader?>

    /// `last`: only so many, the newest.
    @MainActor mutating func take(_ now: (samples: [MacSample], taken: Int, latest: MacNow), _ history: ProcessLeaderHistory?, last: Int = .max) {
        samples = now.samples.count > last ? Array(now.samples.suffix(last)) : now.samples
        (taken, latest) = (now.taken, now.latest)
        leaders = history?.leaders(of: samples) ?? []
        notePeaks()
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
    func moved(_ rate: Value) -> Double? { covered(rate)?.sum }
    /// #3142: and the seconds in which the rate was known.
    func covered(_ rate: Value) -> (sum: Double, seconds: Double)? {
        var sum = 0.0, seconds = 0.0
        for (before, now) in zip(samples, samples.dropFirst()) {
            let span = now.time.timeIntervalSince(before.time)
            guard let rate = now[keyPath: rate], rate.isFinite, rate >= 0, span > 0, span <= Self.longest else { continue }
            sum += rate * span
            seconds += span
        }
        return seconds > 0 ? (sum, seconds) : nil
    }
    /// The history has a gap where more seconds passed. #3429: it reads every 10 s at the slowest.
    private static let longest: Double = 27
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
    static func used(_ reading: SystemReading, _ value: SystemReading.Value = \.memoryUsed) -> String {
        let used = text(reading.newest?[keyPath: value], .bytes)
        return reading.machine.memory > 0 ? "\(used) / \(size(reading.machine.memory))" : used
    }
    /// #3137: "358.6 Mbps", "1 Gbps", as speeds of links are given.
    static func bits(_ perSecond: Double?) -> String {
        guard let perSecond, perSecond.isFinite, perSecond >= 0 else { return ProcessCellContent.dash }
        for (unit, one) in [("Gbps", 1e9), ("Mbps", 1e6), ("Kbps", 1e3)] where perSecond >= one {
            let text = String(format: "%.1f", perSecond / one)
            return "\(text.hasSuffix(".0") ? String(text.dropLast(2)) : text) \(unit)"
        }
        return String(format: "%.0f bps", perSecond)
    }
    static func bits(bytes: Double?) -> String { bits(bytes.map { $0 * 8 }) }
    /// #3569: "1.2 GB / 2 GB"; only what is used while macOS has made no room for swap, or does not say how much.
    static func swap(_ reading: SystemReading) -> String {
        let used = text(reading.newest?.swapUsed, .bytes)
        return reading.latest.swapTotal.map { $0 > 0 ? "\(used) / \(size($0))" : used } ?? used
    }
    static func share(_ reading: SystemReading) -> String {
        reading.machine.memory > 0 ? text(reading.newest?.memoryUsed.map { min(1, $0 / reading.machine.memory) }, .percent) : ProcessCellContent.dash
    }
    static func uptime(_ seconds: Int?) -> String {
        guard let seconds, seconds >= 0 else { return ProcessCellContent.dash }
        let clock = String(format: "%02d:%02d:%02d", seconds / 3_600 % 24, seconds / 60 % 60, seconds % 60)
        return seconds >= 86_400 ? "\(seconds / 86_400) d \(clock)" : clock
    }
    /// #3141: "Since 15:46:41", and "Since 27.12.26, 15:46:41" on another day than `now`, as the Mac's region writes both.
    static func since(_ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let format = DateFormatter()
        format.locale = locale
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.dateStyle = calendar.isDate(date, inSameDayAs: now) ? .none : .short
        format.timeStyle = .medium
        return "Since \(format.string(from: date))"
    }
}

/// #3100: one section of System Information: a name, which is kept, its series and its page. A new one is a new line in `all`;
/// the summary, the left column, the keys 1 to 9 and the page follow from it.
@MainActor
struct SystemSection {
    let name: String
    var needs: SystemNeed?
    /// #3143: what the history reads only while this page is open.
    var parts: Set<MacPart> = []
    /// #3147: its page shows the health of the disk.
    var hasHealth = false
    /// #3137: false: this Mac has no such part. The section is left out, but its page, if it is open, says so.
    var isThere: (SystemReading) -> Bool = { _ in true }
    /// The graph of the summary and of the left column.
    let series: (SystemReading) -> ProcessGraphData
    /// One or two lines beside it, of the newest sample.
    let values: (SystemReading) -> [String]
    let page: (SystemReading) -> AnyView

    static let all = [cpu, memory, disk, network, gpu, power, temperatures, battery]

    static let cpu = SystemSection(name: "CPU", needs: .load, series: {
        $0.graph("CPU", .system, \.cpuSystem, .user, \.cpuUser,
                 unit: .percent, scale: .fixed(1), leader: \.cpu)
    }, values: { [SystemText.text($0.cpu, .percent)] }, page: { AnyView(SystemCPUPage(reading: $0)) })

    static let memory = SystemSection(name: "Memory", needs: .memory, series: { reading in
        reading.graph("Memory", .init(name: "Used", color: .memory), \.memoryUsed, unit: .bytes,
                      scale: reading.machine.memory > 0 ? .fixed(reading.machine.memory) : .peak(floor: 1_073_741_824))
    }, values: { [SystemText.share($0), SystemText.used($0)] }, page: { AnyView(SystemMemoryPage(reading: $0)) })

    static let disk = SystemSection(name: "Disk", hasHealth: true, series: {
        $0.graph("Disk", .init(name: "Read", color: .read), \.diskRead, .init(name: "Write", color: .write), \.diskWrite,
                 unit: .bytesPerSecond, scale: .peak(floor: 1_000_000), leader: \.disk)
    }, values: {
        ["R: \(SystemText.text($0.newest?.diskRead, .bytesPerSecond))", "W: \(SystemText.text($0.newest?.diskWrite, .bytesPerSecond))"]
    }, page: { AnyView(SystemDiskPage(reading: $0)) })

    /// #3429: only a small graph of the toolbar, no section: the page Memory has it.
    static let swap = SystemSection(name: "Swap", series: {
        var data = $0.graph("Swap", .init(name: "Swap used", color: .swap), \.swapUsed, unit: .bytes, scale: .peak(floor: 1_073_741_824))
        data.most = $0.latest.swapTotal.flatMap { $0 > 0 ? $0 : nil }        // #3569
        return data
    }, values: { ["\(SystemText.text($0.newest?.swapUsed, .bytes)) used"] }, page: memory.page)

    /// #3137: bytes, as in the menu bar; the page gives the same rates in bits below its graphs.
    static let network = SystemSection(name: "Network", needs: .links, series: {
        $0.graph("Network", .init(name: "Receive", color: .read), \.netReceived, .init(name: "Send", color: .write), \.netSent,
                 unit: .bytesPerSecond, scale: .peak(floor: 4_000))
    }, values: {
        ["R: \(SystemText.text($0.newest?.netReceived, .bytesPerSecond))", "S: \(SystemText.text($0.newest?.netSent, .bytesPerSecond))"]
    }, page: { AnyView(SystemNetworkPage(reading: $0)) })

    static let gpu = SystemSection(name: "GPU", isThere: { $0.hasGPU }, series: {
        $0.graph("GPU", .init(name: "Use", color: .gpu), \.gpu, unit: .percent, scale: .fixed(1))
    }, values: { [SystemText.text($0.newest?.gpu, .percent), SystemText.used($0, \.gpuMemory)] }, page: { AnyView(SystemGPUPage(reading: $0)) })
}

/// #3137: a line of the network page's table.
struct SystemAdapter: Equatable, Identifiable {
    /// "en0"
    let id: String
    let name: String, state: String, speed: String, receive: String, send: String, received: String, sent: String
    /// #3139: its traffic is also that of another adapter.
    var isInside = false
    /// #3578: without the "(en0)" that tells two of one name apart.
    var ownName: String { name == "\(name.dropLast(id.count + 3)) (\(id))" ? String(name.dropLast(id.count + 3)) : name }

    static let inside = "Not in the sum: what it carries usually passes through another adapter too."
    var tip: String { (name == id ? id : "\(name) (\(id))") + (isInside ? "\n\(Self.inside)" : "") }
    /// What VoiceOver says after the name.
    @MainActor var spoken: String {
        SystemAdapterTable.columns.map { "\($0.id) \($0.value(self))" }.joined(separator: ", ") + (isInside ? ". \(Self.inside)" : "")
    }

    /// Each adapter that is connected or has moved bytes. Those with a name in System Settings first, then tunnels.
    static func all(_ reading: SystemReading) -> [SystemAdapter] {
        guard let links = reading.detail.links, let adapters = reading.latest.network?.adapters else { return [] }
        let shown = adapters.filter { $0.hasMoved || links[$0.name]?.isConnected == true }
        let names = Dictionary(shown.compactMap { links[$0.name]?.name }.map { ($0, 1) }, uniquingKeysWith: +)
        func place(_ name: String) -> Int {
            links[name]?.name != nil ? links[name]?.isConnected == true ? 0 : 1 : name.hasPrefix("utun") ? 2 : 3
        }
        return shown.sorted {
            let (one, two) = (place($0.name), place($1.name))
            return one != two ? one < two : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }.map { one in
            let link = links[one.name]
            // Two of one name are told apart by the name the system gives them.
            let name = link?.name.map { names[$0] == 1 ? $0 : "\($0) (\(one.name))" } ?? one.name
            return SystemAdapter(id: one.name, name: name, state: link?.isConnected.map { $0 ? "Up" : "Down" } ?? ProcessCellContent.dash,
                                 speed: SystemText.bits(link?.speed), receive: SystemText.bits(bytes: one.receive), send: SystemText.bits(bytes: one.send),
                                 received: SystemText.text(Double(one.received), .bytes), sent: SystemText.text(Double(one.sent), .bytes), isInside: one.isInside)
        }
    }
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
                Row(name: "Threads", value: detail.threads.map { $0.formatted() } ?? ProcessCellContent.dash, tip: "The threads of all processes of this Mac"),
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
                // #3569: the pages that go in and out stand in the table below.
                Row(name: "Swap size", value: reading.latest.swapTotal.map { $0 > 0 ? SystemText.size($0) : "None" } ?? ProcessCellContent.dash,
                    tip: "Room on the disk that macOS has made for swap. It grows when more is needed. None: nothing was moved to the disk yet"),
                // 0: the kernel did not say, and the reader's own guess is not shown as its answer.
                Row(name: "Pressure", value: parts.flatMap { $0.pressureLevel > 0 ? $0.pressureState : nil } ?? ProcessCellContent.dash,
                    tip: "How hard it is for macOS to find free memory"),
            ]),
        ]
    }

    @MainActor static func disk(_ reading: SystemReading) -> [SystemFigures] {
        let now = reading.newest, since = reading.samples.first.map { SystemText.since($0.time, now: now?.time ?? Date()) } ?? "Since the start"
        return [
            SystemFigures(title: "Now", rows: [
                Row(name: "Read", value: SystemText.text(now?.diskRead, .bytesPerSecond), tip: "Read from all disks, on average since the reading before"),
                Row(name: "Write", value: SystemText.text(now?.diskWrite, .bytesPerSecond), tip: "Written to all disks, on average since the reading before"),
            ]),
            SystemFigures(title: since, rows: [
                Row(name: "Bytes read", value: SystemText.text(reading.moved(\.diskRead), .bytes), tip: "Read since the graphs begin"),
                Row(name: "Bytes written", value: SystemText.text(reading.moved(\.diskWrite), .bytes), tip: "Written since the graphs begin"),
            ]),
        ]
    }

    /// #3137: macOS tells other programs no true count since the start of the Mac, so the bytes are those that were seen here.
    @MainActor static func network(_ reading: SystemReading) -> [SystemFigures] {
        let now = reading.newest, all = reading.latest.network
        let since = reading.latest.networkSince.map { SystemText.since($0, now: now?.time ?? Date()) } ?? "Since the start"
        func row(_ name: String, _ rate: Double?, _ tip: String) -> Row {
            Row(name: name, value: SystemText.bits(bytes: rate), tip: "\(tip), on average since the reading before: \(SystemText.text(rate, .bytesPerSecond))")
        }
        return [
            SystemFigures(title: "Now", rows: [
                row("Receive", now?.netReceived, "Received by all adapters"),
                row("Send", now?.netSent, "Sent by all adapters"),
            ]),
            SystemFigures(title: since, rows: [
                Row(name: "Bytes received", value: SystemText.text(all.map { Double($0.totalDownloaded) }, .bytes),
                    tip: "Received by all adapters while this window could be seen"),
                Row(name: "Bytes sent", value: SystemText.text(all.map { Double($0.totalUploaded) }, .bytes),
                    tip: "Sent by all adapters while this window could be seen"),
            ]),
        ]
    }

    /// #3137: what the reader does not have has no row; use and memory in use always have one.
    static func gpu(_ reading: SystemReading) -> [SystemFigures] {
        let now = reading.newest, gpu = reading.latest.gpu
        func part(_ name: String, _ value: Double?, _ tip: String) -> [Row] {
            value.flatMap { $0.isFinite ? [Row(name: name, value: SystemText.text($0, .percent), tip: tip)] : nil } ?? []
        }
        let allocated = gpu.map { Double($0.allocatedMemory) } ?? 0
        return [
            SystemFigures(title: "GPU", rows: [Row(name: "Use", value: SystemText.text(now?.gpu, .percent), tip: "How much of the time the GPU is busy")]
                + part("Renderer", gpu?.renderUtil, "The part that computes the colours of the pixels")
                + part("Tiler", gpu?.tilerUtil, "The part that sorts the shapes into tiles of the picture")),
            SystemFigures(title: "Memory", rows: [
                Row(name: "In use", value: SystemText.text(now?.gpuMemory, .bytes), tip: "Memory of this Mac that the GPU uses now"),
            ] + (allocated > 0 ? [Row(name: "Allocated", value: SystemText.text(allocated, .bytes), tip: "Memory of this Mac set aside for the GPU")] : [])),
        ]
    }
}

/// #3100: what the window shows. It holds the history while the window can be seen, and has no timer of its own.
@MainActor
final class SystemInfoModel: ObservableObject {
    /// The name of the open section; nil: the summary.
    @Published private(set) var page: String?
    @Published private(set) var reading: SystemReading
    /// #3147: in the order the person gave them.
    @Published private(set) var sections: [SystemSection]
    let drag = SystemDrag()
    /// Tells VoiceOver where a section has come to stand.
    var announce: (String) -> Void = { text in
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
    }
    /// The page that was open before: the keys go back to its graph.
    private(set) var previous: String?
    // #3133: the main window's, set before the start.
    var leaders: ProcessLeaderHistory?, openLeader: ProcessLeaderOpen?
    /// #3578: opens the window of an adapter.
    var openAdapter: SystemAdapterOpen?
    /// #3677: set before the start too.
    var caches = SystemCaches()

    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            if isCovered { rest() } else { wake() }
        }
    }

    private let history: MacHistory, read: @Sendable (SystemNeed) -> SystemDetail, keep: (String) -> Void, keepPerCore: (Bool) -> Void
    private var token: MacHistory.Token?
    /// #3143: of the open page alone.
    private var pageToken: MacHistory.Token?
    private var isStarted = false, isStopped = false, isReading = false
    /// Goes up with each page and each rest: an answer from before is dropped.
    private var turn = 0
    /// The sample the page was read for.
    private var askedFor: Int?
    /// #3147: the least seconds between two readings of the health; when it was last asked for.
    static let healthEvery: Double = 60
    let readHealth: @Sendable () -> DiskSMART?
    private let clock: () -> Double, usual: [SystemSection], keepOrder: ([String]) -> Void
    /// #3429: of its own, so that a new sample does not draw the bar again.
    let refreshing: SystemRefresh
    var refresh: ProcessRefreshState { refreshing.state }
    private let keepInterval: (ProcessInterval) -> Void, paced: (Double) -> Void
    /// #3429: only during a refresh while it is paused, and the readings it has seen.
    private var once: MacHistory.Token?, onceSeen = 0
    private var isSeen: Bool { isStarted && !isStopped && !isCovered }
    private var healthAt: Double?, isHealthReading = false

    init(history: MacHistory, machine: SystemMachine, read: @escaping @Sendable (SystemNeed) -> SystemDetail = SystemDetail.live(),
         page: String = "", keep: @escaping (String) -> Void = { _ in }, isPerCore: Bool = false, keepPerCore: @escaping (Bool) -> Void = { _ in },
         sections: [SystemSection]? = nil, order: [String] = [], keepOrder: @escaping ([String]) -> Void = { _ in },
         health: @escaping @Sendable () -> DiskSMART? = { nil }, clock: @escaping () -> Double = NetworkReader.monotonicSeconds,
         interval: ProcessInterval = SystemRefresh.usual, keepInterval: @escaping (ProcessInterval) -> Void = { _ in }, paced: @escaping (Double) -> Void = { _ in }) {
        refreshing = SystemRefresh(interval)
        (self.keepInterval, self.paced) = (keepInterval, paced)
        paced(interval.seconds)
        (self.history, self.read, self.keep, self.keepPerCore) = (history, read, keep, keepPerCore)
        let sections = sections ?? SystemSection.all
        (readHealth, self.clock, usual, self.keepOrder) = (health, clock, sections, keepOrder)
        self.sections = Self.sorted(sections, SystemOrder.names(order, usual: sections.map(\.name)))
        self.page = sections.contains { $0.name == page } ? page : nil
        reading = SystemReading(machine: machine, isPerCore: isPerCore)
    }

    var section: SystemSection? { sections.first { $0.name == page } }
    /// #3137: what this Mac has, and the open page in any case.
    var shown: [SystemSection] { sections.filter { $0.name == page || $0.isThere(reading) } }

    // MARK: the order

    private static func sorted(_ sections: [SystemSection], _ names: [String]) -> [SystemSection] {
        names.compactMap { name in sections.first { $0.name == name } }
    }
    var isUsualOrder: Bool { sections.map(\.name) == usual.map(\.name) }

    /// #3147: `place`: among those that are shown. false: nothing changed.
    @discardableResult
    func move(_ name: String, to place: Int) -> Bool {
        guard !isStopped, let names = SystemOrder.moved(name, to: place, shown: shown.map(\.name), all: sections.map(\.name)) else { return false }
        cancelDrag()
        sections = Self.sorted(usual, names)
        keepOrder(isUsualOrder ? [] : names)
        announce("\(name), \(place + 1) of \(shown.count)")
        return true
    }

    func takeUsualOrder() {
        guard !isStopped, !isUsualOrder else { return }
        cancelDrag()
        sections = usual
        keepOrder([])
        announce("Usual order")
    }

    /// When the page is opened, then each minute while it can be seen. One that never answers is not asked twice.
    private func askHealth() {
        guard isSeen, section?.hasHealth == true, !isHealthReading else { return }
        let now = clock()
        guard healthAt.map({ now - $0 >= Self.healthEvery }) ?? true else { return }
        (healthAt, isHealthReading) = (now, true)
        let read = readHealth
        Task { [weak self] in
            let found = await ProcessDetailWork.kernel { SystemHealth(smart: read()) }
            guard let self else { return }
            isHealthReading = false
            // One failure does not take away what was told.
            guard !isStopped, found.smart != nil || reading.health?.smart == nil, found != reading.health else { return }
            reading.health = found
        }
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        caches.begin(self)
        wake()
    }

    func stop() {
        isStopped = true
        rest()
        caches.stop()
    }

    /// For a view to keep: it does not keep the model.
    func opens(_ name: String?) -> () -> Void { { [weak self] in self?.turn(to: name) } }

    /// A name that is no section, or nil, is the summary.
    func turn(to name: String?) {
        let new = sections.first { $0.name == name }?.name
        guard new != page, !isStopped else { return }
        if let page { previous = page }
        cancelDrag()
        caches.leave()
        page = new
        keep(new ?? "")
        holdPage()
        forget()
        ask()
        askHealth()
        // #3429: paused, a page that has more than the graphs gets one reading.
        if refresh.isPaused, section?.parts.isEmpty == false {
            endOnce()       // it was for the page before
            refreshNow()
        }
    }

    // MARK: #3429, the pace

    /// The toolbar and its graphs go on: they hold the history for themselves. What it read for them meanwhile is in the graphs
    /// afterwards; if nobody looked there is a gap.
    func togglePause() {
        guard isStarted, !isStopped else { return }
        refreshing.state.isPaused.toggle()
        announce(refresh.spoken)
        if refresh.isPaused { letGo() } else {
            endOnce()
            wake()
        }
    }

    /// Counts at once, and is kept.
    func choose(_ interval: ProcessInterval) {
        guard interval != refresh.interval, !isStopped else { return }
        refreshing.state.interval = interval
        keepInterval(interval)
        paced(interval.seconds)
        announce("Every \(interval.title)" + (refresh.isPaused ? ", paused" : ""))
        // The new one is there before the old one goes: no gap.
        if token != nil { token = hold(interval.seconds) { [weak self] in self?.take() } }
    }

    /// One reading, also while paused: then two of them half a second apart, for a rate needs one to compare with.
    func refreshNow() {
        guard isSeen else { return }
        if let token { return token.refresh() }
        guard once == nil else { return }
        (onceSeen, askedFor) = (0, nil)
        once = hold(ProcessInterval.half.seconds, section?.parts ?? []) { [weak self] in self?.takeOnce() }
        once?.refresh()
    }
    /// #3677: one reading, now, for who sees the page Memory. Gives the last one before it; nil: nobody sees that page.
    func readMemory() -> Int? {
        guard isSeen, page == SystemSection.memory.name else { return nil }
        let before = reading.taken
        refreshNow()
        return before
    }
    private func takeOnce() {
        guard once != nil else { return }
        onceSeen += 1
        // The first one counts for what is measured from one reading of the page to the next.
        guard onceSeen > 1 else { return ask() }
        take()
        endOnce()
    }
    private func endOnce() {
        once?.release()
        once = nil
    }

    // #3137: every page has all the graphs, so all of it is read while this window can be seen; the main window asks for less.
    // #3138: so are the cores, on every page: the reader has their numbers anyway, and the graphs are full when they are turned on.
    // #3143: of the temperatures only the hottest, for the graphs.
    private func hold(_ every: Double, _ more: Set<MacPart> = [], _ told: @escaping @MainActor @Sendable () -> Void) -> MacHistory.Token {
        history.hold(more.union([.network, .gpu, .cores, .power, .battery, .temperatures]), every: every, told: told)
    }

    /// #3138: one graph for the processor, or one per core. false: this Mac has a single one.
    @discardableResult
    func turnCores() -> Bool {
        guard reading.canBePerCore, !isStopped else { return false }
        reading.isPerCore.toggle()
        keepPerCore(reading.isPerCore)
        return true
    }

    private func wake() {
        guard isSeen, !refresh.isPaused, token == nil else { return }
        token = hold(refresh.interval.seconds) { [weak self] in self?.take() }
        holdPage()
        take()
    }

    /// #3143: while the window can be seen.
    private func holdPage() {
        let parts = token == nil ? [] : section?.parts ?? []
        pageToken = parts.isEmpty ? nil : history.hold(parts, every: .infinity)
    }

    private func rest() {
        letGo()
        endOnce()
        cancelDrag()
        caches.rest()
        // #3429: paused, what is shown stays as it was.
        if !refresh.isPaused || isStopped { forget() }
    }
    private func letGo() {
        token?.release()
        token = nil
        holdPage()
    }

    private func forget() {
        turn += 1
        askedFor = nil
        if reading.detail != SystemDetail() { reading.detail = SystemDetail() }
    }

    private func take() {
        guard token != nil || once != nil else { return }
        let now = history.samples()
        // #3143: the battery also comes between two samples, when the Mac is plugged in or unplugged.
        if now.taken != reading.taken || now.latest.battery != reading.latest.battery {
            var new = reading
            new.take(now, leaders)
            reading = new
        }
        ask()
        askHealth()
    }

    private func ask() {
        guard isSeen, let needs = section?.needs, !isReading, askedFor != reading.taken else { return }
        askedFor = reading.taken
        isReading = true
        let mine = turn, read = read, asked = reading.taken
        Task { [weak self] in
            let found = await ProcessDetailWork.kernel { read(needs) }
            guard let self else { return }
            isReading = false
            guard mine == turn else { return ask() }        // another page meanwhile, or hidden or closed: then `ask` does nothing
            reading.detail = found
            caches.take(found.memory, of: asked)
        }
    }
}
