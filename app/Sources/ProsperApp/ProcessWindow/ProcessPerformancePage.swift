import StatsCore
import SwiftUI

/// #3128: what the pages with numbers show. Apart from the model, so that a reading draws only the page it is for.
@MainActor
final class ProcessDetailLive: ObservableObject {
    @Published var performance = ProcessPerformance()
    @Published var lines: [ProcessStatisticLine] = []
    /// #3129: its rows are in `ProcessDetailModel.threads`.
    @Published var threads = ProcessThreadsState.late
    /// #3130: its rows are in `ProcessDetailModel.files`.
    @Published var files = ProcessFilesState.late
    /// #3135: its rows are in `ProcessDetailModel.connections`.
    @Published var connections = ProcessConnectionsState.late
    /// #3131: its rows are in `ProcessDetailModel.libraries`.
    @Published var libraries = ProcessLibrariesState.late
    /// #3140: its rows are in `ProcessDetailModel.memory`.
    @Published var memory = ProcessMemoryState.late
    @Published var isReadingMemory = false
    /// #3132: its rows are in `ProcessDetailModel.environment`.
    @Published var environment = ProcessEnvironmentState.late
    @Published var isReadingEnvironment = false
    /// #3145: its rows are in `ProcessDetailModel.rights`.
    @Published var rights = ProcessRightsState.late
    @Published var isReadingRights = false
}

/// The five graphs of the Performance page.
struct ProcessPerformance: Equatable {
    var cpu = ProcessGraphData(title: "CPU per Core", first: .init(name: "System", color: .cpuSystem), second: .init(name: "User", color: .cpuUser),
                               unit: .percent, scale: .peak(floor: 1), most: ProcessFormat.cores)
    var memory = ProcessGraphData(title: "Memory", first: .init(name: "Memory", color: .memory), unit: .bytes, scale: .peak(floor: 1_048_576), most: Double(SystemFacts.current.physicalMemory))
    var disk = ProcessGraphData(title: "Disk", first: .init(name: "Read", color: .read), second: .init(name: "Write", color: .write),
                                unit: .bytesPerSecond, scale: .peak(floor: 1_000_000))

    /// #3116
    var gpu = ProcessGraphData(title: "GPU", first: .init(name: "GPU", color: .graphics), unit: .percent, scale: .fixed(1))

    /// #3507
    var network = ProcessGraphData(title: "Network", first: .init(name: "Receive", color: .read), second: .init(name: "Send", color: .write),
                                   unit: .bytesPerSecond, scale: .peak(floor: 1_000_000))

    var all: [ProcessGraphData] { [cpu, memory, disk, network, gpu] }

    init() {}
    /// `newest`: the number of the last sample.
    init(_ samples: [ProcessSample], newest: Int, row: ProcessRow, ownUser: uid_t = ProcessCellContent.ownUser, isPaused: Bool = false) {
        cpu.samples = samples.map { ProcessGraphSample(time: $0.time, first: $0.cpuSystem, second: $0.cpuUser) }
        memory.samples = samples.map { ProcessGraphSample(time: $0.time, first: $0.memory) }
        disk.samples = samples.map { ProcessGraphSample(time: $0.time, first: $0.diskRead, second: $0.diskWrite) }
        gpu.samples = samples.map { ProcessGraphSample(time: $0.time, first: $0.gpu) }
        network.samples = samples.map { ProcessGraphSample(time: $0.time, first: $0.received, second: $0.sent) }
        (cpu.newest, memory.newest, disk.newest, network.newest, gpu.newest) = (newest, newest, newest, newest, newest)
        if let share = row.gpu.value?.share { gpu.corner = ProcessGraphUnit.percent.text(share) } else { gpu.say(why: ProcessColumnSpec.lackingGPU(row)) }
        let peak = samples.reduce(Double(row.numbers?.peakMemory ?? 0)) { max($0, $1.memory ?? 0) }
        if peak > 0 { memory.scale = .fixed(peak) }

        let who = row.user.map(ProcessText.shown) ?? "user \(row.userID)"
        let why = row.userID == ownUser ? "Not told: macOS refuses" : "Not told: it belongs to \(who)"
        if let now = row.network.value?.rates {
            network.corner = "Receive \(ProcessGraphUnit.bytesPerSecond.text(now.received)),  send \(ProcessGraphUnit.bytesPerSecond.text(now.sent))"
        } else {
            network.say(why: isPaused && row.network == .notAsked ? ProcessColumnSpec.paused : ProcessColumnSpec.lackingNetwork(row) ?? why)
        }
        guard let numbers = row.numbers else {
            cpu.say(why: why)
            memory.say(why: why)
            disk.say(why: why)
            return
        }
        if let now = numbers.memory { memory.corner = StatsFormat.bytes(Double(now)) } else { memory.say(why: ProcessColumnSpec.refused) }
        guard let rates = row.rates else {
            cpu.say(why: ProcessColumnSpec.tooEarly)
            disk.say(why: ProcessColumnSpec.tooEarly)
            return
        }
        let percent = ProcessGraphUnit.percent, rate = ProcessGraphUnit.bytesPerSecond
        cpu.corner = percent.text(rates.cpu)
            + (rates.cpuSystem.map { "  (system \(percent.text($0)), user \(percent.text(max(rates.cpu - $0, 0))))" } ?? "")
        guard let read = rates.diskRead, let written = rates.diskWritten else {
            disk.say(why: ProcessColumnSpec.refused)
            return
        }
        disk.corner = "Read \(rate.text(read)),  write \(rate.text(written))"
    }
}

extension ProcessGraphData {
    /// The value at the upper edge of a graph this wide.
    func edge(width: CGFloat, isFixed: Bool = false) -> String {
        let most = min(max((width / ProcessGraphPlot.step).rounded(.up), 0), CGFloat(samples.count))
        let peak = samples.suffix(Int(most)).reduce(0) { max($0, ProcessGraphPlot.value($1, isStacked: second != nil)?.total ?? 0) }
        let top = ProcessGraphPlot.top(scale(isFixed: isFixed), peak: peak)
        if case .percent = unit { return StatsFormat.percent(top) }
        if case .milliseconds = unit { return String(format: "%.0f ms", top) }
        return unit.text(top)
    }
}

/// Five boxes of one height that fill the page.
struct ProcessPerformancePage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var live: ProcessDetailLive

    var body: some View {
        let outside = sz(10), inside = sz(10)
        GeometryReader { space in
            VStack(spacing: sz(3)) {
                ForEach(live.performance.all, id: \.title) { data in
                    ProcessFramedGroup(title: data.title, trailing: data.edge(width: space.size.width - 2 * (outside + inside), isFixed: ProcessGraphStyle.shown.isFixed)) {
                        ProcessGraph(data: data).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .padding(outside)
        }
    }
}
