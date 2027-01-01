import AppKit
import Combine
import StatsCore
import SwiftUI

// #3374: the tab Network: the connections of this person's programs. It is read while it can be seen, and only then.
// #3650: with the facts of all programs on, also the TCP connections of all others, from the root helper.

/// The raw value is what is stored.
enum NetworkColumn: String, CaseIterable, Sendable {
    case name, pid, `protocol`, local, localPort, remote, remotePort, remoteService, state, received, sent, receiveRate, sendRate, bytes, rate, host, localService, firstSeen, user

    static let all: [PlainListColumn] = allCases.map(\.column)
    static let usual = PlainListLayout.Sort(column: name.rawValue, ascending: true), then = PlainListLayout.Sort(column: pid.rawValue, ascending: true)

    /// The one of the Connections page that shows the same.
    private var shared: ProcessConnectionColumn? {
        switch self {
        case .protocol: .protocol
        case .local: .local
        case .localPort: .localPort
        case .remote: .remote
        case .remotePort: .remotePort
        case .remoteService: .remoteService
        case .localService: .localService
        case .state: .state
        case .firstSeen: .firstSeen
        case .name, .pid, .received, .sent, .receiveRate, .sendRate, .bytes, .rate, .host, .user: nil
        }
    }

    private var column: PlainListColumn {
        func number(_ title: String, _ hint: String, _ width: Double, isUsual: Bool = true) -> PlainListColumn {
            PlainListColumn(id: rawValue, title: title, hint: hint, width: width, isRight: true, isUsual: isUsual)
        }
        func text(_ title: String, _ hint: String, _ width: Double, isUsual: Bool = true) -> PlainListColumn {
            PlainListColumn(id: rawValue, title: title, hint: hint, width: width, isUsual: isUsual)
        }
        switch self {
        case .name: return PlainListColumn(id: rawValue, title: "Name", hint: "The program that has the connection.", width: 150, isWide: true)
        case .pid: return number("PID", "The number of the program's process.", 60)
        case .protocol: return text("Protocol", "TCP or UDP; with a 6 over IPv6.", 82)
        case .local: return PlainListColumn(id: rawValue, title: "Local address", hint: "The address of this Mac that it uses. 0.0.0.0 and :: are all of them.", width: 126, isCutInMiddle: true)
        case .localPort: return number("Local port", "The port on this Mac.", 92)
        case .remote: return PlainListColumn(id: rawValue, title: "Remote address", hint: "The address at the other end.", width: 128, isCutInMiddle: true)
        case .remotePort: return number("Remote port", "The port at the other end.", 106)
        case .remoteService: return text("Remote service", "What the remote port is usually for, from this Mac's own list.", 126)
        case .state: return text("State", "How far a TCP connection is.", 104)
        case .received: return number("Received", "Bytes that came in since the connection began.", 88)
        case .sent: return number("Sent", "Bytes that went out since the connection began.", 86)
        case .receiveRate: return number("Receive rate", "Bytes that come in each second.", 110)
        case .sendRate: return number("Send rate", "Bytes that go out each second.", 94)
        case .bytes: return number("Total bytes", "Received and sent together.", 100, isUsual: false)
        case .rate: return number("Total rate", "Received and sent together, each second.", 94, isUsual: false)
        case .host: return PlainListColumn(id: rawValue, title: "Remote host", hint: "The name of the remote address. The View menu says whether names are looked up.", width: 170, isUsual: false, isCutInMiddle: true)
        case .localService: return text("Local service", "What the local port is usually for, from this Mac's own list.", 118, isUsual: false)
        case .firstSeen: return text("First seen", "When this tab first saw it.", 142, isUsual: false)
        case .user: return text("User", "The user that the program runs as. Others than you are shown only with the facts of all programs on.", 110, isUsual: false)
        }
    }

    fileprivate func cell(_ flow: NetFlow, _ known: NetworkRows.Known) -> PlainListCell {
        if let shared, let one = ProcessConnection(ProcessOpenFile(0, .socket, socket: flow.socket)) {
            return one.cell(shared, known.seen[flow.id] ?? .init(at: known.now, isBefore: false), now: known.now, known.services)
        }
        func bytes(_ count: UInt64?) -> PlainListCell {
            guard let count else { return PlainListCell(unknown: flow.sent == nil ? "macOS did not tell the bytes of the connections." : "More than 4 GB: macOS does not tell how many for a program of another user.") }
            return PlainListCell(StatsFormat.bytes(Double(count)), Double(count), hint: "\(count.formatted()) bytes")
        }
        func rate(_ value: (FlowRates) -> Double) -> PlainListCell {
            guard let rates = known.rates[flow.id] else {
                return PlainListCell(unknown: flow.sent == nil ? "macOS did not tell the bytes of the connections." : "A rate needs two readings.")
            }
            let now = value(rates)
            return now > 0 ? PlainListCell(StatsFormat.rateMenu(now), now) : PlainListCell("", 0, hint: "Nothing since the last reading.")
        }
        switch self {
        case .name:
            var cell = PlainListCell(ProcessText.shown(flow.program.name), hint: flow.program.user.map { "Runs as \(ProcessText.shown($0))" + (flow.program.path.map { "\n" + ProcessText.shown($0) } ?? "") } ?? flow.program.path.map(ProcessText.shown))
            cell.isBold = false
            return cell
        case .user: return PlainListCell(ProcessText.shown(flow.program.user ?? known.user))
        case .pid: return PlainListCell(String(flow.program.id.pid), Double(flow.program.id.pid))
        case .received: return bytes(flow.received)
        case .sent: return bytes(flow.sent)
        case .bytes: return bytes(flow.received.flatMap { one in flow.sent.map { one.addingReportingOverflow($0).partialValue } })
        case .receiveRate: return rate(\.received)
        case .sendRate: return rate(\.sent)
        case .rate: return rate { $0.received + $0.sent }
        case .host: return host(flow, known.names)
        default: return PlainListCell(unknown: "macOS does not tell this.")
        }
    }

    private func host(_ flow: NetFlow, _ names: [NetAddress: FlowNames.Name]?) -> PlainListCell {
        guard let remote = flow.socket.remote, !remote.isAny else { return PlainListCell(none: "Nobody is at the other end.") }
        guard let names else { return PlainListCell(none: "The names are not looked up. \(NetworkOption.names.title) in the View menu does it.") }
        guard let address = NetworkRows.address(flow) else { return PlainListCell(none: "It is this Mac itself.") }
        return switch names[address] {
        case .found(let name)?: PlainListCell(ProcessText.shown(name), hint: "\(ProcessText.shown(name)), the name of \(address.text)")
        case .asking?, nil: PlainListCell("\u{2026}", unknown: "The name is being looked up.")
        case .nameless?: PlainListCell(unknown: "This address has no name.")
        }
    }
}

/// The choices of the tab, in the View menu. The raw value is what is stored.
enum NetworkOption: String, CaseIterable, Sendable {
    case hideWaiting, group, names

    var title: String {
        switch self {
        case .hideWaiting: "Hide Waiting Connections"
        case .group: "Group by Process"
        case .names: "Look Up Names of Remote Hosts"
        }
    }
    static let all: [PlainListOption] = allCases.map { PlainListOption(id: $0.rawValue, title: $0.title, hint: $0.hint) }
    private var hint: String {
        switch self {
        case .hideWaiting: "Leaves out TCP connections that one side or both have closed, and that only wait for the rest. Those that listen stay."
        case .group: "The connections of one program stay together, and the chosen order is the one inside each program."
        case .names: "Asks the name servers that this Mac uses for the name of each remote address. They learn which addresses your programs talk to."
        }
    }
}

/// One reading as rows; made off the main thread.
struct NetworkRows: Sendable {
    struct Known: Sendable {
        var seen: [String: ProcessSocketTimes.Seen] = [:], rates: [String: FlowRates] = [:]
        var now = Date(), user = NSUserName()
        /// nil: no column with the name of a port is shown; and the names of hosts are not looked up.
        var services: ProcessServices?, names: [NetAddress: FlowNames.Name]?
    }
    let rows: [PlainListRow], programs: [String: FlowProgram], sockets: [String: ProcessSocket], totals: NetworkTotals

    init(_ reading: FlowReading, _ known: Known, _ others: SocketsTold = .off, way: String? = nil) {
        rows = reading.flows.map { flow in
            let cells = NetworkColumn.allCases.map { $0.cell(flow, known) }, name = ProcessText.shown(flow.program.name)
            let spoken = ProcessConnection(ProcessOpenFile(0, .socket, socket: flow.socket))?.spoken ?? ""
            var row = PlainListRow(id: flow.id, cells: cells, spoken: "\(name), \(flow.program.user.map { "of user \(ProcessText.shown($0)), " } ?? "")\(spoken)")
            row.program = flow.program.path
            row.canOpen = true
            if Self.isWaiting(flow) { row.option = NetworkOption.hideWaiting.rawValue }
            return row
        }
        programs = Dictionary(reading.flows.map { ($0.id, $0.program) }, uniquingKeysWith: { first, _ in first })
        sockets = Dictionary(reading.flows.map { ($0.id, $0.socket) }, uniquingKeysWith: { first, _ in first })
        totals = NetworkTotals(reading, others, way: way)
    }

    static func isWaiting(_ flow: NetFlow) -> Bool {
        switch flow.socket.tcp {
        case .timeWait, .closeWait, .finWait1, .finWait2, .closing, .lastACK: true
        default: false
        }
    }

    /// Whose name can be asked for. nil: nobody is there, or this Mac itself.
    static func address(_ flow: NetFlow) -> NetAddress? {
        guard let remote = flow.socket.remote, !remote.isAny else { return nil }
        return NetAddress(remote.host + (remote.zone.isEmpty ? "" : "%" + remote.zone)).flatMap { $0.isLoopback ? nil : $0 }
    }
}

/// What the status bar says of the connections.
struct NetworkTotals: Equatable, Sendable {
    static let left = "not those of the system and other users"
    var count = 0, programs = 0, isCounted = true
    /// #3650: how it stands with those of other users, and how to get them.
    private var others = Others.none, wrong = 0, way: String?
    private enum Others { case none, shown, tooMany, refused }

    init() {}
    init(_ reading: FlowReading, _ told: SocketsTold = .off, way: String? = nil) {
        (count, programs, isCounted, self.way) = (reading.flows.count, Set(reading.flows.map(\.program.id)).count, reading.isCounted, way)
        switch told {
        case .off, .late: break
        case .given(let given): (others, wrong) = (.shown, given.wrong)
        case .tooMany: others = .tooMany
        case .refused: others = .refused
        }
    }

    /// `length` 0 is the longest.
    func text(length: Int = 0) -> String {
        let all = "\(count.formatted()) \(count == 1 ? "connection" : "connections")" + (isCounted || length > 1 ? "" : ", bytes not known")
        return length > 0 ? all : "\(all), \(others == .shown ? "of other users TCP only" : Self.left)"
    }
    var hint: String {
        ["All connections in the list, also those that a search or the View menu hides, of \(programs.formatted()) \(programs == 1 ? "program" : "programs").",
         others == .shown ? "They are those of the programs that run as you, and the TCP connections of those of other users and of the system. UDP connections of others are not told."
             : "They are those of the programs that run as you, also of the parts of macOS that do. The connections of other users and of the system are not shown.",
         others == .tooMany ? "There are too many TCP connections to show those of others too." : others == .refused ? "The helper did not tell those of others." : nil,
         wrong > 0 ? "\(wrong.formatted()) more could not be read." : nil, way,
         isCounted ? nil : "The bytes are not known: this macOS did not tell them, so the list comes from the open files of the programs."].compactMap { $0 }.joined(separator: "\n")
    }
}

/// The connections, read while their tab can be seen. It belongs to the window's frame; without `goLive` it has no reader.
@MainActor
final class ProcessNetworkLive: ObservableObject, ProcessTabField {
    enum State: Equatable { case late, paused, given }
    static let name = "Network"
    /// Its line under the list, when something could not be done.
    static let noteID = "network"

    @Published private(set) var state = State.late
    @Published private(set) var totals = NetworkTotals()
    private(set) var list = ProcessNetworkLive.list()
    var reader: FlowReader?
    /// Names of hosts and of ports. Without `goLive` there are none.
    var names: FlowNames?, services: ProcessServices?
    /// #3650: those of other users. nil: there is no helper to ask.
    var others: SocketListBook?
    var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) }
    /// #3678: nil: nothing can be closed here. `helperState`: of the window's switch, unless a row gives its own.
    var closing: ConnectionClosing?
    var helperState: (() -> ProcessHelperSwitch.State)?
    private var closes: Task<Void, Never>?, sockets: [String: ProcessSocket] = [:], hasToldOtherSide = false

    private weak var model: ProcessInspectorModel?
    private var watch: AnyCancellable?, watchFacts: AnyCancellable?, refresh = ProcessRefreshState()
    private var reading: Task<Void, Never>?, waiting: Task<Void, Never>?
    /// The last answer of the reader, for the rows that are made again when names come.
    private var answered: FlowReading?
    private var otherTimes = ProcessSocketTimes(), hadOthers = false
    private var times = ProcessSocketTimes(), same = FlowSame(), book = FlowRateBook(), rates: [String: FlowRates] = [:], programs: [String: FlowProgram] = [:]
    private var wasOn = false, wasSeen = false, isStarted = false, wasNaming = false
    /// Asked for while a reading runs: one more follows it. Or names came: the rows are made once more.
    private var isAsked = false, isNewOwed = false

    private static func list(_ layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in },
                             highlighting: @escaping ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }) -> PlainList {
        let list = PlainList(name: "network", columns: NetworkColumn.all, usual: NetworkColumn.usual, then: NetworkColumn.then, isMarking: true, options: NetworkOption.all,
                             layout: layout, keep: keep, highlighting: highlighting)
        list.hiddenWords = "waiting"
        list.together = (NetworkOption.group.rawValue, [NetworkColumn.pid.rawValue, NetworkColumn.name.rawValue])
        return list
    }

    /// Before its views are made. `highlighting`: how long a new or closed one has its colour.
    func use(_ layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }, highlighting: @escaping ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }) {
        list = Self.list(layout, keep: keep, highlighting: highlighting)
        dress()
    }

    /// This Mac, and the kept columns and choices.
    func goLive() {
        use(Preferences.processInspectorList("network"), keep: { Preferences.keepProcessInspectorList("network", $0) })
        list.sets.use(.live("network"))         // #3238
        (reader, names, services, closing) = (FlowReader(), FlowNames(), .live, .live)
    }

    /// Before the window has its views: the list looks at `main` when its view is made.
    func join(_ model: ProcessInspectorModel) {
        self.model = model
        dress()
    }

    private func dress() {
        wasNaming = isNaming
        list.onOption = { [weak self] in self?.chosen() }
        list.onColumns = { [weak self] in self?.remake() }
        list.focusField = { [weak model] in model?.find() }
        list.copying = [("Copy Remote Address", "Copy Remote Addresses", Self.remote)]
        list.opening = ("Go to Process", "Selects the program in the tab Processes (Return)", { [weak self] in self?.goToProcess($0) })
        list.openingHint = { [weak self] rows in rows.count == 1 ? rows.first.flatMap { self?.ended($0) } : "Go to Process: select one connection" }
        var main = PlainList.Main(iconColumn: NetworkColumn.name.rawValue, icons: ProcessIcons())
        main.onRefresh = { [weak self, weak model] in if model?.isAsking == false { self?.ask() } }
        main.onPause = { [weak model] in if model?.isAsking == false { model?.togglePause() } }
        main.onTab = { [weak model] in model?.tab(from: .table, back: $0) ?? false }
        main.onTable = { [weak model] focus in model?.focusTable = focus }
        main.entries = { [weak self] rows in
            [nil] + ProcessNetTool.entries(Self.address(rows)) { tool, whom in
                guard let model = self?.model, !model.isAsking else { return }
                self?.tell(model.frame.openNet(tool, whom))
            } + [nil, self?.closeEntry(rows)]
        }
        list.main = main
        model?.choice.host(list.sets)       // #3238
    }

    func start() {
        isStarted = true
        watch = model?.$refresh.sink { [weak self] in
            self?.refresh = $0          // the model has it only after this
            self?.look()
        }
        // #3650: turned off, and its rows go at once. The state has changed only after this.
        watchFacts = model?.frame.helper.$state.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.remake() }
        }
    }

    func stop() {
        for running in [reading, waiting, closes] { running?.cancel() }
        (closes, closing, sockets) = (nil, nil, [:])
        names?.forget()
        reader?.leave()
        others?.forget()
        (others, watchFacts, otherTimes, hadOthers) = (nil, nil, ProcessSocketTimes(), false)
        model?.flows?.setTab(false)
        (reading, waiting, watch, model, reader, names, services) = (nil, nil, nil, nil, nil, nil, nil)
        (list.main, list.focusField, list.focusTable, list.onOption, list.onColumns, list.opening, list.openingHint) = (nil, nil, nil, nil, nil, nil, nil)
        list.copying = []
        list.sets.stop()
        list.empty()
        (answered, times, same, book, rates, programs) = (nil, ProcessSocketTimes(), FlowSame(), FlowRateBook(), [:], [:])
        (wasOn, wasSeen, isStarted, isAsked, isNewOwed) = (false, false, false, false, false)
    }

    // MARK: when it reads

    /// The tab is chosen and its window can be seen.
    var isSeen: Bool { isStarted && model.map { $0.frame.isOnNetwork && !$0.isCovered } == true }
    var isReading: Bool { reading != nil }
    private var isNaming: Bool { list.isOn(NetworkOption.names.rawValue) }

    /// The tab, the cover, the pause or the interval changed.
    func look() {
        let isOn = isSeen && !refresh.isPaused, isBack = isSeen && !wasSeen
        // #3507: the list and the windows of single programs take this tab's readings while it has any.
        if isOn { model?.flows?.setTab(true) }
        model?.flowsChanged()
        if !isOn { model?.flows?.setTab(false) }
        defer { (wasOn, wasSeen) = (isOn, isSeen) }
        if !isSeen { names?.rest() }
        guard isOn else {
            reader?.leave()
            waiting?.cancel()
            others?.rest()
            waiting = nil
            if wasOn {
                list.rest()
                book = FlowRateBook()           // the next rate would be that of the whole time between
            }
            if isSeen, state == .late, reading == nil { state = .paused }
            // Names that had not come when it was left are asked for once more, and facts may have been turned off meanwhile.
            if isBack, isNaming || hadOthers { remake() }
            return
        }
        if !wasOn { ask() } else if waiting != nil { wait() }
    }

    /// One reading, also while paused, and never two at once.
    func ask() {
        guard isSeen, let reader else { return }
        guard reading == nil else { return isAsked = true }
        waiting?.cancel()
        waiting = nil
        if state == .paused { state = .late }
        let flows = model?.flows
        reading = Task { [weak self] in
            let answer = await ProcessDetailWork.kernel { flows?.read(by: reader) ?? reader.read() }
            guard let self, !Task.isCancelled else { return reader.leave() }
            if !isSeen || refresh.isPaused { reader.leave() }       // left before the reading began, or asked for while paused
            if isSeen {
                let answer = same.take(answer)
                times.take(answer.flows.map(\.id), at: Date())
                rates = book.take(answer)
                answered = answer
                // Beside this reading: what is there is shown, and what comes makes the rows once more.
                others?.next(isPressed: refresh.isPaused) { [weak self] in DispatchQueue.main.async { [weak self] in self?.remake() } }
                await make(answer)
            }
            if !Task.isCancelled { end() }
        }
    }

    /// The rows of this reading with all that is known now, beside the main thread.
    private func make(_ answer: FlowReading) async {
        isNewOwed = false
        let told = others?.now ?? .off, way = model.flatMap { Self.way($0.frame.helper.state) }, answer = answer.with(told.given)
        if hadOthers != (told.given != nil) {
            hadOthers.toggle()
            otherTimes = ProcessSocketTimes()
            list.rest()             // all of them came or went: that is no news of any one
        }
        if let given = told.given { otherTimes.take(given.flows.map(\.id), at: Date()) }
        let shown = Set(list.shownColumns.map(\.id)), off = model?.coloursOff ?? [], past = list.past()
        var known = NetworkRows.Known(seen: (times.all ?? [:]).merging(otherTimes.all ?? [:]) { own, _ in own }, rates: rates.merging(told.given?.rates ?? [:]) { own, _ in own })
        if shown.contains(NetworkColumn.remoteService.rawValue) || shown.contains(NetworkColumn.localService.rawValue) { known.services = services }
        if isNaming, shown.contains(NetworkColumn.host.rawValue), let names {
            known.names = names.want(Set(answer.flows.compactMap(NetworkRows.address))) { [weak self] in
                DispatchQueue.main.async { [weak self] in self?.remake() }
            }
        }
        let made = known
        let (rows, new) = await ProcessDetailWork.kernel { () -> (NetworkRows, PlainListMade) in
            let rows = NetworkRows(answer, made, told, way: way)
            return (rows, past.made(rows.rows, at: 0, longest: .infinity, off: off))
        }
        guard isSeen, !Task.isCancelled else { return }
        list.take(new)
        // A row that has just gone can still be asked for its program.
        let going = Set(list.visible.lazy.filter { $0.mark == .ended }.map(\.id))
        programs = rows.programs.merging(programs.filter { going.contains($0.key) }) { now, _ in now }
        sockets = rows.sockets
        if totals != rows.totals { totals = rows.totals }
        if state != .given { state = .given }
    }

    /// Names came, or other columns are shown: the same reading once more, also while paused. In the line of the readings, so that older rows never come last.
    private func remake() {
        guard isSeen, let answered else { return }
        guard reading == nil else { return isNewOwed = true }
        reading = Task { [weak self] in
            await self?.make(answered)
            if !Task.isCancelled { self?.end() }
        }
    }

    private func end() {
        reading = nil
        let again = isAsked
        isAsked = false
        if again { ask() }
        if reading == nil, isSeen, !refresh.isPaused, waiting == nil { wait() }
        if reading == nil, isNewOwed { remake() }
    }

    private func wait() {
        waiting?.cancel()
        let time = refresh.interval.time, pause = pause
        waiting = Task { [weak self] in
            do { try await pause(time) } catch { return }
            guard !Task.isCancelled, let self else { return }
            waiting = nil
            ask()
        }
    }

    // MARK: what the person does

    /// A choice of the View menu. The names have their column with them.
    private func chosen() {
        let isNaming = isNaming
        if isNaming != wasNaming {
            wasNaming = isNaming
            if !isNaming { names?.forget() }
            if isNaming != list.shownColumns.contains(where: { $0.id == NetworkColumn.host.rawValue }) { return list.toggle(NetworkColumn.host.rawValue) }    // makes the rows again
            remake()
        }
    }

    nonisolated static func remote(_ row: PlainListRow) -> String? {
        NetworkColumn.allCases.firstIndex(of: .remote).flatMap(row.cell).flatMap { $0.text.isEmpty ? nil : $0.text }
    }
    /// Whom Ping, Traceroute and Whois ask, or why there is nobody.
    static func address(_ rows: [PlainListRow]) -> Result<NetAddress, ProcessNetTool.Refusal> {
        guard let row = rows.first, rows.count == 1 else { return .failure(.init("select one connection")) }
        guard let text = remote(row) else { return .failure(.init("nobody is at the other end")) }
        return NetAddress(text).map { .success($0) } ?? .failure(.init("this Mac no longer has the interface of this address"))
    }

    /// #3650: how to get those of other users. nil: they are here, will be, or this build has no helper.
    static func way(_ state: ProcessHelperSwitch.State) -> String? {
        switch state {
        case .absent, .checking, .on(nil): nil
        case .off(nil): "\(ProcessHelperSwitch.title) in the menu Tools adds their TCP connections."
        default: state.sentence.map { "\($0) See \(ProcessHelperSwitch.title) in the menu Tools." }
        }
    }

    /// nil: its program runs.
    private func ended(_ row: PlainListRow) -> String? {
        guard let program = programs[row.id], (program.user == nil ? reader?.program(program.id.pid) : others?.program(program.id.pid))?.id != program.id else { return nil }
        return "\(ProcessText.shown(program.name)) (\(program.id.pid)) does not exist any more: the program has ended"
    }
    private func goToProcess(_ row: PlainListRow) {
        guard let model, !model.isAsking, let program = programs[row.id] else { return }
        tell(ended(row) ?? model.goToProgram(program.id.pid).map { "Go to Process: \($0)" })
    }
    // MARK: closing one connection (#3678)

    /// The entry of a row's menu; without `rows` that of the menu Tools, for the chosen ones.
    func closeEntry(_ rows: [PlainListRow]? = nil) -> PlainList.Main.Entry {
        let title = ConnectionClosing.title + "\u{2026}"
        switch target(rows ?? list.visible.filter { list.selection.contains($0.id) }) {
        case .failure(let why): return .init(title: title, hint: "\(ConnectionClosing.title) is not possible: \(why.why)", isEnabled: false) {}
        case .success(let target): return .init(title: title, hint: "Ends this one connection, with an administrator's password", isEnabled: true) { [weak self] in self?.close(target) }
        }
    }
    private func target(_ rows: [PlainListRow]) -> Result<ConnectionClosing.Target, ProcessNetTool.Refusal> {
        guard let row = rows.first, rows.count == 1 else { return .failure(.init("select one connection")) }
        guard let program = programs[row.id], let socket = sockets[row.id] else { return .failure(.init("it is closed already")) }
        if let why = ConnectionClosing.refusal(socket) { return .failure(.init(why)) }
        guard let closing, let state = helperState?() ?? model?.frame.helper.state else { return .failure(.init("this build of Prosper has no helper for it")) }
        if let why = closing.refusal(program) ?? Self.closeNeeds(state, model?.frame.helper.client.whyNoActs) { return .failure(.init(why)) }
        return closes == nil ? .success(.init(row: row.id, program: program, socket: socket)) : .failure(.init("another one is being closed"))
    }
    /// nil: the helper is there, and can do it. `old`: why this macOS lets it do nothing.
    static func closeNeeds(_ state: ProcessHelperSwitch.State, _ old: String?) -> String? {
        switch state {
        case .absent: "this build of Prosper has no helper for it"
        case _ where old != nil: old
        case .on(nil): nil
        default: "it needs \(ProcessHelperSwitch.title) in the menu Tools"
        }
    }

    private func close(_ target: ConnectionClosing.Target) {
        guard let model, !model.isAsking, closes == nil, let closing else { return }
        tell(nil)
        closes = Task { [weak self] in
            let (program, id) = await ProcessDetailWork.kernel { (closing.program(target.program), closing.connection(target)) }
            guard !Task.isCancelled, let client = self?.model?.frame.helper.client else { return }
            guard let program, let id, self?.runs(target.program) == true else {
                self?.closed("It could not be told for certain which connection this is, or it has just ended. Nothing was done.")
                return
            }
            let outcome = await closing.run(client, id, program)
            guard !Task.isCancelled, let self else { return }
            closed(ConnectionClosing.words(outcome, isFirst: !hasToldOtherSide))
            if case .results(let all) = outcome, all.first?.what == .done { hasToldOtherSide = true }
        }
    }
    /// The numbers of the program were read before this, so they are those of this start of it.
    private func runs(_ program: FlowProgram) -> Bool {
        (program.user == nil ? reader?.program(program.id.pid) : others?.program(program.id.pid))?.id == program.id
    }
    private func closed(_ words: String?) {
        closes = nil
        tell(words)
        ask()
    }

    private func tell(_ why: String?) {
        model?.frame.services.actions.forget(Self.noteID)
        if let why { model?.frame.services.actions.tell(Self.noteID, why) }
    }

    // MARK: words

    /// In place of the rows.
    var instead: String? {
        switch state {
        case .late: "Reading the network connections\u{2026}"
        case .paused: "Paused. Refresh (\u{2318}R) reads the connections once."
        case .given: totals.count == 0 ? "There are no network connections to display." : nil
        }
    }
    func field(length: Int) -> ProcessStatusBar.Field {
        guard state == .given else { return .init(id: "network", text: "Connections: \(ProcessCellContent.dash)", tip: instead ?? "") }
        return .init(id: "network", text: totals.text(length: length), tip: totals.hint)
    }
}

struct ProcessNetworkTab: View {
    @ObservedObject var live: ProcessNetworkLive
    let model: ProcessInspectorModel

    var body: some View {
        PlainListView(list: live.list, instead: live.instead, status: "", isBare: true)
            .onDisappear { [weak model] in model?.keysToTheOpenTab() }
    }
}
