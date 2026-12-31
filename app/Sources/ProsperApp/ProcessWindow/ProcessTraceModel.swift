import Foundation
import StatsCore

/// #3180, #3181, #3184: the tools that ask about one address, in the order of the menus.
enum ProcessNetTool: CaseIterable {
    /// The answer: why no window was opened, or nil.
    typealias Open = @MainActor (ProcessNetTool, NetFound) -> String?
    /// In the middle of a sentence.
    struct Refusal: Error, Equatable {
        let why: String
        init(_ why: String) { self.why = why }
    }

    case ping, trace, whois

    var title: String {
        switch self {
        case .ping: "Ping"
        case .trace: "Traceroute"
        case .whois: "Whois"
        }
    }
    func hint(_ whom: String) -> String {
        switch self {
        case .ping: "Open a window that pings \(whom) every second"
        case .trace: "Open a window that shows the routers on the way to \(whom)"
        case .whois: "Open a window that asks public whois servers, unencrypted, about \(whom)"
        }
    }

    /// #3181: in the menu of a row. The address is the one the row had when the menu opened: the row can change under it.
    @MainActor
    static func entries(_ whom: Result<NetAddress, Refusal>, note: String = "", _ open: @escaping @MainActor (ProcessNetTool, NetFound) -> Void) -> [PlainList.Main.Entry?] {
        let whom = whom.flatMap { $0.isLoopback ? .failure(Refusal("\($0.text) is this Mac itself")) : .success($0) }
        return allCases.map { tool in
            let whom = tool != .whois ? whom : whom.flatMap { one in NetTarget.address(one).whoisRefusal.map { .failure(Refusal($0)) } ?? .success(one) }
            return switch whom {
            case .failure(let refusal): PlainList.Main.Entry(title: tool.title, hint: "\(tool.title) is not possible: \(refusal.why)", isEnabled: false) {}
            case .success(let one): PlainList.Main.Entry(title: tool.title, hint: tool.hint(one.text) + note, isEnabled: true) { open(tool, NetFound(name: nil, addresses: [one], used: one)) }
            }
        }
    }
}

/// #3181: a `NetTrace`, or nothing.
struct ProcessTracer {
    var start: (NetAddress, @escaping @MainActor (NetTraceUpdate) -> Void) -> Void = { _, _ in }
    var setContinuous: (Bool) -> Void = { _ in }, setNames: (Bool) -> Void = { _ in }
    var stop: () -> Void = {}

    init() {}
    init(_ trace: NetTrace) {
        start = { address, onUpdate in trace.start(address) { update in MainActor.assumeIsolated { onUpdate(update) } } }
        (setContinuous, setNames, stop) = ({ trace.setContinuous($0) }, { trace.setNames($0) }, { trace.stop() })
    }
}

/// #3181: the columns of the Traceroute window.
enum ProcessTraceColumn: String, CaseIterable {
    case hop, time1, time2, time3, time4, address, name

    /// A whole IPv6 address has its place; the names take the rest.
    static func all(isV6: Bool) -> [PlainListColumn] {
        allCases.map { column in
            func time(_ number: Int) -> PlainListColumn {
                PlainListColumn(id: column.rawValue, title: "Time \(number)", hint: "How long the answer to ping \(number) of this hop took. * is no answer within a second.", width: 80, isRight: true)
            }
            switch column {
            case .hop: return PlainListColumn(id: column.rawValue, title: "Hop", hint: "The place on the route: 1 is the router nearest to this Mac.", width: 54, isRight: true)
            case .time1: return time(1)
            case .time2: return time(2)
            case .time3: return time(3)
            case .time4: return time(4)
            case .address: return PlainListColumn(id: column.rawValue, title: "IP Address", hint: "Who answered. Several, when the pings took different routes.", width: isV6 ? 276 : 118, isWide: !isV6)
            case .name: return PlainListColumn(id: column.rawValue, title: "Hostname", hint: "The names of these addresses, when they are asked for.", width: 130, isWide: true)
            }
        }
    }
}

private extension NetTraceHop {
    /// Nobody was heard here, and that can still change in this round.
    var isWaiting: Bool { addresses.isEmpty && times.contains(.waiting) }
}

/// #3181: the way to one address, for as long as its window is open.
@MainActor
final class ProcessTraceModel: ObservableObject, ProcessAddressModel {
    static func key(_ found: NetFound) -> NetAddress { found.used }
    let found: NetFound, list: PlainList
    @Published private(set) var state = NetTraceState.tracing
    /// Neither is kept: both are off in a new window.
    @Published private(set) var isContinuous = false
    @Published private(set) var showsNames = false
    /// The pings that went on were ended by the person.
    @Published private(set) var isHalted = false
    private(set) var hops: [NetTraceHop] = []
    var openNet: ProcessNetTool.Open = { _, _ in nil }
    private let tracer: ProcessTracer
    private var isStarted = false, isStopped = false

    init(_ found: NetFound, tracer: ProcessTracer, sets: ProcessSetBook? = nil) {
        (self.found, self.tracer) = (found, tracer)
        list = PlainList(name: "hops", columns: ProcessTraceColumn.all(isV6: found.used.isV6), usual: .init(column: ProcessTraceColumn.hop.rawValue, ascending: true))
        list.entries = { [weak self] in self?.entries($0) ?? [] }
        if let sets { list.sets.use(sets) }         // #3238
    }

    var title: String { "Traceroute \(found.name ?? found.used.text)" }

    // MARK: start and stop

    func start() {
        guard !isStarted, !isStopped else { return }
        isStarted = true
        begin()
    }

    /// Not while the way is looked for, so the second of two fast presses does nothing.
    var canRefresh: Bool { isStarted && !isStopped && state != .tracing }
    func refresh() { if canRefresh { begin() } }

    private func begin() {
        (state, isHalted, hops) = (.tracing, false, [])
        list.empty()
        tracer.start(found.used) { [weak self] in self?.take($0) }
    }

    /// The window is closed.
    func stop() {
        isStopped = true
        tracer.stop()
    }

    func setContinuous(_ isOn: Bool) {
        guard !isStopped, isOn != isContinuous else { return }
        isContinuous = isOn
        tracer.setContinuous(isOn)
    }

    /// Off, the names that came are not shown any more, and no other is asked for.
    func setNames(_ isOn: Bool) {
        guard !isStopped, isOn != showsNames else { return }
        showsNames = isOn
        tracer.setNames(isOn)
        show()
    }

    private func take(_ update: NetTraceUpdate) {
        guard !isStopped else { return }
        let halted = switch update.state {
        case .complete, .stoppedAtLimit: isHalted || state == .continuous
        default: false
        }
        if halted != isHalted { isHalted = halted }
        if update.state != state { state = update.state }
        hops = update.hops
        show()
    }

    // MARK: what is shown

    private func show() { list.show(hops.map { Self.row($0, showsNames: showsNames) }) }

    var status: String {
        let end = hops.first { $0.isTarget }.map { "The target answered at hop \($0.number)." } ?? "The target did not answer within \(NetTrace.hopLimit) hops."
        switch state {
        case .tracing: return "Tracing the route\u{2026}"
        case .complete: return (isHalted ? "Stopped. " : "Complete. ") + end
        case .stoppedAtLimit: return (isHalted ? "Stopped. " : "Not reached. ") + end
        case .continuous: return "Pinging every hop again and again. " + end
        case .failed(let why): return "It has ended. \(why.sentence)"
        }
    }
    /// In place of the rows.
    var instead: String? { if case .failed = state, hops.isEmpty { "There is no route to show." } else { nil } }

    /// "<1 ms" only where two places after the point are still below one.
    nonisolated static func text(_ ms: Double) -> String {
        let shown = (ms * 100).rounded() / 100
        return shown < 1 ? "<1 ms" : ProcessGraphUnit.milliseconds.text(shown)
    }

    nonisolated static func cell(_ time: NetTraceTime) -> PlainListCell {
        switch time {
        case .waiting: return PlainListCell(none: "There is no time yet.")
        case .answered(let ms): return PlainListCell(text(ms), ms, hint: ProcessGraphUnit.milliseconds.text(ms))
        case .none: return PlainListCell("*", unknown: "No answer within a second.")
        case .unreachable(let why):
            var cell = PlainListCell(why.sentence, unknown: why.sentence)
            cell.isDim = false
            return cell
        }
    }

    nonisolated static func row(_ hop: NetTraceHop, showsNames: Bool) -> PlainListRow {
        let nobody = hop.isWaiting ? "Nobody has answered here yet." : "Nobody answered here."
        let addresses = hop.addresses.map(\.text), names = showsNames ? hop.addresses.compactMap { hop.names[$0] } : []
        let cells = ProcessTraceColumn.allCases.map { column -> PlainListCell in
            func time(_ place: Int) -> PlainListCell { cell(hop.times.indices.contains(place) ? hop.times[place] : .waiting) }
            switch column {
            case .hop: return PlainListCell(String(hop.number), Double(hop.number))
            case .time1: return time(0)
            case .time2: return time(1)
            case .time3: return time(2)
            case .time4: return time(3)
            case .address:
                guard let first = addresses.first else { return PlainListCell(none: nobody) }
                return PlainListCell(addresses.joined(separator: ", "), sortedBy: ProcessConnection.key(first),
                                     hint: addresses.joined(separator: "\n") + (hop.isTarget ? "\nThis is the target." : ""))
            case .name:
                guard showsNames else { return PlainListCell(none: "The names are not asked for.") }
                guard !names.isEmpty else { return PlainListCell(none: addresses.isEmpty ? nobody : "There is no name for it.") }
                return PlainListCell(names.joined(separator: ", "), hint: hop.addresses.map { "\($0.text): \(hop.names[$0] ?? "no name")" }.joined(separator: "\n"))
            }
        }
        return PlainListRow(id: String(hop.number), cells: cells, spoken: spoken(hop, addresses, names))
    }

    /// "Hop 2, 198.51.100.2, router2.example.net, 11.20 ms, no answer, less than 1 ms, 12.00 ms"
    nonisolated private static func spoken(_ hop: NetTraceHop, _ addresses: [String], _ names: [String]) -> String {
        let times = hop.times.map { time in
            switch time {
            case .waiting: "no time yet"
            case .answered(let ms): text(ms).replacingOccurrences(of: "<", with: "less than ")
            case .none: "no answer"
            case .unreachable(let why): why.sentence.hasSuffix(".") ? String(why.sentence.dropLast()) : why.sentence
            }
        }
        let isOne = Set(times).count == 1
        return (["Hop \(hop.number)"] + (hop.isTarget ? ["the target"] : []) + addresses + names + (isOne ? Array(times.prefix(1)) : times)).joined(separator: ", ")
    }

    private func entries(_ rows: [PlainListRow]) -> [PlainList.Main.Entry?] {
        let hop = rows.count == 1 ? hops.first { String($0.number) == rows.first?.id } : nil
        let whom: Result<NetAddress, ProcessNetTool.Refusal> = rows.count != 1 ? .failure(.init("select one hop")) : hop?.addresses.first.map { .success($0) } ?? .failure(.init(hop?.isWaiting == true ? "nobody has answered at this hop yet" : "nobody answered at this hop"))
        return ProcessNetTool.entries(whom, note: (hop?.addresses.count ?? 0) > 1 ? ", the first router of this hop" : "") { [weak self] in
            self?.list.notSaved = self?.openNet($0, $1)
        }
    }
}
