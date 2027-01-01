import AppKit
import ProsperEngineKernel
import StatsCore
import SwiftUI
import os

/// #3122: the pages of the window for one process, in the order of their tabs. A new one is a case here and its view in
/// `ProcessDetailPage`. The raw value is what is stored.
enum ProcessPage: String, CaseIterable, Sendable {
    case general, statistics, performance, threads, libraries, memory, environment, rights, files, connections, services

    /// A name that is none of these, or no text at all, is the first page.
    init(stored: Any?) { self = (stored as? String).flatMap(Self.init(rawValue:)) ?? .general }

    var title: String {
        switch self {
        case .general: "General"
        case .statistics: "Statistics"
        case .performance: "Performance"
        case .threads: "Threads"
        case .libraries: "Libraries"
        case .memory: "Memory"
        case .environment: "Environment"
        case .rights: "What It May Do"
        case .files: "Open Files"
        case .connections: "Connections"
        case .services: "Services"
        }
    }

    /// The page `steps` further; it goes round.
    func turned(_ steps: Int, in all: [ProcessPage] = allCases) -> ProcessPage {
        guard let at = all.firstIndex(of: self) else { return self }
        return all[((at + steps) % all.count + all.count) % all.count]
    }
}

/// Where the calls for these windows run. A stuck disk keeps at most `mostFiles` threads, whatever is opened and closed.
enum ProcessDetailWork {
    static let mostFiles = 8
    private static let kernelQueue = DispatchQueue(label: "eu.illegible.prosper.process-detail", qos: .userInitiated, attributes: .concurrent)
    private static let fileQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = mostFiles
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static func kernel<Value: Sendable>(_ call: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { waiting in kernelQueue.async { waiting.resume(returning: call()) } }
    }
    /// For what may wait for a disk.
    static func files<Value: Sendable>(_ call: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { waiting in fileQueue.addOperation { waiting.resume(returning: call()) } }
    }

    /// #3130: these wait for a disk too, and are asked again and again. A program has one of each kind at most, however often
    /// its window is closed and opened. #3160: all windows together have this many out, well under the 64 threads that macOS
    /// gives a process for such work. #3131: signatures are read behind everything else.
    static let mostOut = 24
    static let line = ProcessCallLine(most: mostOut, mostLast: 8)
    enum Call: Hashable { case files, regions, libraryFiles, memory, environment, rights, signatures }
    private struct Asked: Hashable { let program: ProcessIdentity, call: Call }
    private static let asked = OSAllocatedUnfairLock<Set<Asked>>(initialState: [])

    /// nil: an earlier call of this kind for this program has not come back, or before this one had its turn `visit` was over.
    static func openFiles<Value: Sendable>(of program: ProcessIdentity, for kind: Call = .files, _ visit: ProcessWanted, _ call: @escaping @Sendable () -> Value) async -> Value? {
        let id = Asked(program: program, call: kind)
        guard asked.withLock({ $0.insert(id).inserted }) else { return nil }
        let value = await line.run(isLast: kind == .signatures, isWanted: { visit.isOn }, call)
        asked.withLock { _ = $0.remove(id) }
        return value
    }
}

/// What the arguments' place shows. Their texts live here, while the window is open, and nowhere else.
enum ProcessArgumentsState: Equatable {
    case hidden, late, shown([String], isCut: Bool), not(String)
}

/// #3122: one program in a window of its own. Its row comes from the main window's readings while those run; else it reads
/// this one program. When the program ends, the last values stay. Covered or closed, it reads nothing.
@MainActor
final class ProcessDetailModel: ObservableObject {
    let id: ProcessIdentity
    let actions: ProcessActions
    /// #3128: for the pages with numbers.
    let live = ProcessDetailLive()
    /// #3128: how the list of the Statistics page looks; kept by whoever makes the model.
    private(set) var layout: ProcessStatisticsLayout
    /// #3129: the list of the Threads page.
    let threads: PlainList
    let threadStarts = ProcessThreadStarts()        // #3361
    private var threadRates = ProcessThreadRates()
    private(set) var isAskingThreads = false
    private var isThreadsOld = false                // #3361
    /// #3130: the list of the Open Files page.
    let files: PlainList
    private(set) var isAskingFiles = false
    /// #3302: and of every other page that asks the root helper: what it tells for a visit that is over is dropped.
    private var filesVisit = ProcessWanted()
    /// The page is left, covered or closed, or the program ended.
    private func restFiles() {
        filesVisit.stop()
        filesVisit = ProcessWanted()
        if ended == nil { statistics.take(told: nil) }      // on the way back it is asked for anew
    }
    /// #3135: the list of the Connections page.
    let connections: PlainList
    private var socketTimes = ProcessSocketTimes()
    private(set) var isAskingConnections = false
    /// #3160: the names of the ports are asked for only while a column shows them. `hasServices`: the last reading did.
    private var showsServices: Bool {
        connections.shownColumns.contains { $0.id == ProcessConnectionColumn.localService.rawValue || $0.id == ProcessConnectionColumn.remoteService.rawValue }
    }
    private var hasServices = false
    /// #3131: the list of the Libraries page, and what reads it.
    let libraries: PlainList
    let libraryReader: ProcessLibraryReader
    /// #3140: the list of the Memory page, and what reads it.
    let memory: PlainList
    let memoryReader: ProcessMemoryReader
    /// #3132: the list of the Environment page, and what reads it.
    let environment: PlainList
    let environmentReader: ProcessEnvironmentReader
    /// #3145: the list of the page What It May Do, and what reads it.
    let rights: PlainList
    let rightsReader: ProcessRightsReader
    /// #3155: the list of the Services page, and what reads it.
    let services: ServicePage
    private var isRevealing = false
    /// #3095: the comment. nil: there is nowhere to keep one.
    let note: ProcessNoteEditor?
    private let coloursOff: () -> Set<ProcessRowKind>
    private let history: ProcessHistory, keepLayout: (ProcessStatisticsLayout) -> Void
    private(set) var statistics = ProcessStatistics()
    /// Published on a change of a text only, not at each reading.
    @Published private(set) var general: ProcessGeneralContent
    @Published private(set) var arguments = ProcessArgumentsState.hidden
    @Published private(set) var icon: CGImage?
    @Published private(set) var page: ProcessPage
    /// When it was seen that the program is no longer there.
    @Published private(set) var ended: Date?
    var onTitle: ((String) -> Void)?

    /// Nothing of the window can be seen. Seen again, it is read at once.
    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            followFlows()
            if isCovered { list?.rest() }
            if isCovered { restFiles() }
            if isCovered { libraryReader.rest() }
            if isCovered { memoryReader.rest() }
            if isCovered { environmentReader.rest() }
            if isCovered { rightsReader.rest() }
            if isCovered { services.rest() }
            // #3237: paused, only what the cover broke off is read after it.
            if isCovered { rest() } else if !isPaused || isPageLate { refreshNow() }
        }
    }

    /// #3181: the window sets it.
    var openNet: ProcessNetTool.Open = { _, _ in nil }
    /// #3237: this window alone stands still, whoever else reads the program.
    @Published private(set) var isPaused = false
    /// A look at the program is on its way; the wait between two is not.
    private var isLooking = false

    /// As in the main window: a reading that is on its way ends and shows its values.
    func togglePause() {
        guard isLive else { return }
        isPaused.toggle()
        followFlows()
        refreshNumbers()
        actions.announce(isPaused ? "Paused" : "Reading again")
        guard isPaused else { return run(isAsked: true) }
        if services.state != .late { services.rest() }
        if !isLooking { rest() }
    }

    /// The page on screen still waits for its first values.
    private var isPageLate: Bool {
        switch page {
        case .general: state.folder == .late || state.terminal == .late
        case .statistics, .performance: false
        case .services: services.state == .late
        case .threads: live.threads == .late
        case .libraries: live.libraries == .late
        case .memory: live.memory == .late
        case .environment: live.environment == .late
        case .rights: live.rights == .late
        case .files: live.files == .late
        case .connections: live.connections == .late
        }
    }

    private(set) var state: ProcessDetailState
    private let source: ProcessDetailSource, fetchIcon: ProcessIcons.Fetch
    /// #3302: asked after `source`, for the programs of others. The comment, the notes and the keeper have only `source`.
    private let helper: ProcessHelperPages
    private let interval: () -> Duration, isFed: () -> Bool, now: () -> Date
    private let keepPage: (ProcessPage) -> Void
    private let pause: ProcessInspectorModel.Pause
    /// #3507: the reader of the connections, which all windows share. nil: nothing is read.
    private let flows: ProcessFlowDesk?
    private var task: Task<Void, Never>?
    private var isStarted = false, isStopped = false, isAskingFolder = false, isAskingTerminal = false
    /// Goes up when the process runs another program (exec): an older answer is dropped.
    private var program = 0

    init(row: ProcessRow, reading: [ProcessRow] = [], source: ProcessDetailSource, helper: ProcessHelperPages = ProcessHelperPages(.none), flows: ProcessFlowDesk? = nil,
         icon: @escaping ProcessIcons.Fetch = ProcessIcons.usual, signals: ProcessSignals = ProcessSignals(apps: .live),
         interval: @escaping () -> Duration = { ProcessInterval.usual.time }, isFed: @escaping () -> Bool = { false },
         page: ProcessPage = .general, keepPage: @escaping (ProcessPage) -> Void = { _ in },
         history: ProcessHistory = ProcessHistory(), layout: ProcessStatisticsLayout = ProcessStatisticsLayout(),
         keepLayout: @escaping (ProcessStatisticsLayout) -> Void = { _ in },
         list: (_ page: String) -> PlainListLayout = { _ in PlainListLayout() }, keepList: @escaping (_ page: String, PlainListLayout) -> Void = { _, _ in },
         notes: ProcessNoteStore? = nil, quitting: NotificationCenter = .default,
         coloursOff: @escaping () -> Set<ProcessRowKind> = { [] }, now: @escaping () -> Date = Date.init,
         pause: @escaping ProcessInspectorModel.Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) },
         ending: @escaping ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) },
         highlighting: @escaping ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }) {
        id = row.id
        self.flows = flows
        let first = ProcessDetailState(row: row, parent: ProcessDetailSource.parent(of: row, in: reading))
        state = first
        general = ProcessGeneralContent(first, now: now())
        self.page = page
        (self.history, self.layout, self.keepLayout, self.coloursOff) = (history, layout, keepLayout, coloursOff)
        let name = ProcessPage.threads.rawValue, other = ProcessPage.files.rawValue, third = ProcessPage.connections.rawValue, fourth = ProcessPage.libraries.rawValue, fifth = ProcessPage.memory.rawValue
        threads = PlainList(name: name, columns: ProcessThreadColumn.all, usual: ProcessThreadColumn.usual, isMarking: true, options: ProcessThreadOption.all, layout: list(name),
                            keep: { keepList(name, $0) }, highlighting: highlighting)
        files = PlainList(name: "open files", columns: ProcessFileColumn.all, usual: ProcessFileColumn.usual, then: ProcessFileColumn.then, canHideUnnamed: true,
                          isMarking: true, layout: list(other), keep: { keepList(other, $0) }, highlighting: highlighting)
        connections = PlainList(name: third, columns: ProcessConnectionColumn.all, usual: ProcessConnectionColumn.usual, then: ProcessConnectionColumn.then,
                                isMarking: true, layout: list(third), keep: { keepList(third, $0) }, highlighting: highlighting)
        libraries = PlainList(name: fourth, columns: ProcessLibraryColumn.all, usual: ProcessLibraryColumn.usual, then: ProcessLibraryColumn.then, isMarking: true,
                              options: ProcessLibraryOption.all, layout: list(fourth), keep: { keepList(fourth, $0) }, highlighting: highlighting)
        let program = row.id
        libraryReader = ProcessLibraryReader(id: row.id, source: source, further: { await helper.libraries(program, $0, isShown: $1, isWanted: $2) },
                                             list: libraries, live: live, off: coloursOff,
                                             longest: { ProcessHistory.longest(interval: interval()) })
        memory = PlainList(name: fifth, columns: ProcessMemoryColumn.all, usual: ProcessMemoryColumn.usual, options: ProcessMemoryOption.all, layout: list(fifth),
                           keep: { keepList(fifth, $0) }, highlighting: highlighting)
        memoryReader = ProcessMemoryReader(id: row.id, read: source.memory, further: { await helper.memory(program, $0, isShown: $1, isWanted: $2) },
                                           list: memory, live: live)
        let sixth = ProcessPage.environment.rawValue, login = source.login()
        environment = PlainList(name: sixth, columns: ProcessEnvironmentColumn.all(hasGroups: login != nil), usual: ProcessEnvironmentColumn.usual,
                                options: ProcessEnvironmentOption.all(hasGroups: login != nil), layout: list(sixth), keep: { keepList(sixth, $0) }, highlighting: highlighting)
        environmentReader = ProcessEnvironmentReader(id: row.id, read: source.environment, login: login, list: environment, live: live)
        let seventh = ProcessPage.rights.rawValue
        rights = PlainList(name: seventh, columns: ProcessRightsColumn.all, usual: ProcessRightsColumn.usual, then: ProcessRightsColumn.then,
                           options: ProcessRightsOption.all, layout: list(seventh), keep: { keepList(seventh, $0) }, highlighting: highlighting)
        rightsReader = ProcessRightsReader(id: row.id, read: source.rights, list: rights, live: live)
        services = ServicePage(layout: list(ServicePage.name)) { keepList(ServicePage.name, $0) }
        for one in [threads, files, connections, libraries, memory, environment, rights, services.list] { one.program = row.shownName }      // #3167
        actions = ProcessActions(signals: signals, pause: ending)
        let read = source.arguments, id = row.id
        note = notes.map { ProcessNoteEditor(store: $0, path: row.path, quitting: quitting) { await ProcessDetailWork.files { read(id) } } }
        (self.source, fetchIcon, self.interval, self.isFed, self.now) = (source, icon, interval, isFed, now)
        (self.keepPage, self.pause, self.helper) = (keepPage, pause, helper)
        services.isPaused = { [weak self] in self?.isPaused ?? false }
        files.copying = [("Copy Path", "Copy Paths", { $0.path })]
        connections.copying = [("Copy Remote Address", "Copy Remote Addresses", ProcessConnectionColumn.remoteAddress)]
        connections.entries = { [weak self] rows in
            ProcessNetTool.entries(ProcessConnectionColumn.remoteAddress(rows)) { self?.connections.notSaved = self?.openNet($0, $1) }
        }
        connections.onColumns = { [weak self] in
            guard let self, showsServices, !hasServices, isLive, !isCovered, page == .connections else { return }
            askConnections()
        }
        files.opening = ("Show in Finder", "Selects the file or folder in the Finder (Return)", { [weak self] in self?.showInFinder($0) })
        libraries.copying = files.copying
        libraries.opening = ("Show in Finder", "Selects the file in the Finder (Return)", { [weak self] in self?.showInFinder($0) })
        libraries.entries = { [weak self] in self?.infoEntries($0) ?? [] }
        threads.onOption = { [weak self] in self?.renewThreads() }
        threadStarts.onChange = { [weak self] in self?.renewThreads() }
        libraryReader.isOnPage = { [weak self] in self.map { !$0.isStopped && !$0.isCovered && $0.page == .libraries } ?? false }
        libraryReader.isLive = { [weak self] in self?.isLive ?? false }
        memory.copying = [("Copy Address", "Copy Addresses", { $0.id })] + files.copying
        memory.opening = libraries.opening
        memoryReader.isOnPage = { [weak self] in self.map { !$0.isStopped && !$0.isCovered && $0.page == .memory } ?? false }
        memoryReader.isLive = { [weak self] in self?.isLive ?? false }
        environmentReader.isOnPage = { [weak self] in self.map { !$0.isStopped && !$0.isCovered && $0.page == .environment } ?? false }
        environmentReader.isLive = { [weak self] in self?.isLive ?? false }
        rightsReader.isOnPage = { [weak self] in self.map { !$0.isStopped && !$0.isCovered && $0.page == .rights } ?? false }
        rightsReader.isLive = { [weak self] in self?.isLive ?? false }
        actions.readsBelow = true           // #3156
        actions.asks = { Preferences.processInspectorFrame.asksToEnd }      // #3543
        // #3160: only the program itself: a signal changes neither its memory map nor what is read once like it.
        actions.onWaited = { [weak self] in self?.run(isAsked: true) }
        actions.announce = { text in
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
        }
        actions.take(reading.isEmpty ? [row] : reading, [])
        actions.select([id])
    }

    deinit {
        task?.cancel()
        flows?.hold(ObjectIdentifier(self), false)
    }

    var title: String {
        let name = "\(state.row.shownName) (\(id.pid))"
        return ended.map { "\(name), Ended \($0.formatted(date: .omitted, time: .standard))" } ?? name
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        askOnce()
        // The reading it was opened from. It is in the history already.
        count(state.row)
        refreshPage()
        run()
        if isFed() {                       // else `run` reads it now
            startGPU()
            startFlows()
        }
    }

    /// #3198: the page that names the Agent Session can be seen.
    var showsSession: Bool { isLive && !isCovered && !isPaused && page == .general }
    /// Has the sessions looked for, where the main window does not; set by the windows of single programs.
    var askSession: () -> Void = {}
    func take(_ session: ProcessRowSession?) {
        guard showsSession else { return }
        state.session = session
        draw()
    }

    /// #3369: has it looked up which apps take no events; set by the windows of single programs.
    var askHangs: () -> Void = {}
    /// #3668: the page that says it can be seen. Also for the one reading that is asked for while paused.
    var seesHangs: Bool { isLive && !isCovered && page == .general }
    func take(isNotResponding: Bool) {
        guard showsSession, state.isNotResponding != isNotResponding else { return }
        state.isNotResponding = isNotResponding
        draw()
    }

    /// #3151: the main window reads the GPU now, set by the windows of single programs.
    var startMainGPU: () -> Void = {}
    /// A share of the GPU needs two readings. The first is taken when the page comes, so the next reading has the share. It
    /// goes into no graph.
    private func startGPU() {
        guard showsGPU, state.row.gpu == .notAsked else { return }
        if isFed() { return startMainGPU() }
        let id = id, look = source.look, gpu = source.gpu
        Task { _ = await ProcessDetailWork.kernel { gpu(look(id), true) } }
    }

    /// #3507: these pages have the numbers of the network too.
    private func followFlows(isRead: Bool = false) { flows?.hold(ObjectIdentifier(self), isRead ? seesGPU : showsGPU) }
    /// As with the GPU: a rate needs two readings.
    private func startFlows() {
        followFlows()
        guard showsGPU, let flows, state.row.network == .notAsked else { return }
        Task { await ProcessDetailWork.kernel { flows.read() } }
    }

    func stop() {
        isStopped = true
        followFlows()
        rest()
        for list in [threads, files, connections, libraries, memory] { list.rest() }
        threadStarts.stop()
        restFiles()
        libraryReader.rest()
        memoryReader.rest()
        environmentReader.forget()
        rightsReader.forget()
        arguments = .hidden
        note?.stop()
        onTitle = nil
        actions.stop()
        services.stop()
    }

    // MARK: when it reads

    private var isLive: Bool { isStarted && !isStopped && ended == nil }
    /// #3116: a page with GPU numbers can be seen. Only then they are read, by the main window too.
    var showsGPU: Bool { seesGPU && !isPaused }
    /// #3237: also for the one reading that is asked for while paused.
    private var seesGPU: Bool { isLive && !isCovered && (page == .statistics || page == .performance) }

    private func rest() {
        task?.cancel()
        (task, isLooking) = (nil, false)
    }

    /// Reads this program now, also while the main window reads, and once while paused.
    func refreshNow() {
        libraryReader.isDue = true
        memoryReader.want()
        environmentReader.want()
        rightsReader.want()
        services.isDue = true
        run(isAsked: true)
    }

    private func run(isAsked: Bool = false) {
        rest()
        guard isLive, !isCovered else { return }
        guard isAsked || !isPaused else { return }
        let id = id, look = source.look, gpu = source.gpu, flows = flows, pause = pause
        task = Task { [weak self] in
            var isAsked = isAsked
            while let isFed = self?.isFed() {
                if isAsked || !isFed {
                    let showsGPU = self?.seesGPU ?? false
                    self?.isLooking = true
                    self?.followFlows(isRead: true)
                    let found = await ProcessDetailWork.kernel { () -> ProcessLook in
                        let found = gpu(look(id), showsGPU)
                        guard showsGPU, let flows, case .there(let row, let parent) = found else { return found }
                        return .there(flows.fill([row]).first ?? row, parent: parent)
                    }
                    if Task.isCancelled { return }          // closed or covered meanwhile: dropped
                    self?.isLooking = false
                    self?.followFlows()
                    self?.take(found)
                }
                isAsked = false
                self?.refreshPage()
                guard let time = self?.nextWait else { return }
                do { try await pause(time) } catch { return }
                if Task.isCancelled { return }
            }
        }
    }

    /// nil: it has ended, or is paused.
    private var nextWait: Duration? { isLive && !isPaused ? interval() : nil }

    /// A reading of the main window: all processes.
    func take(_ reading: [ProcessRow]) {
        guard isLive, !isCovered else { return }
        guard !isPaused else { return }
        guard let row = reading.first(where: { $0.id == id }), row.state != .zombie else { return end() }
        show(row, parent: ProcessDetailSource.parent(of: row, in: reading), reading)
        count(row)
        refreshNumbers()
    }

    private func take(_ found: ProcessLook) {
        guard isLive else { return }
        switch found {
        case .there(let row, let parent):
            show(row, parent: parent, [row] + [parent].compactMap { $0 })
            let hasRates = ratesAreOfNow(now())
            guard !isFed() else { return }      // asked for by hand: the main window counts, and has the better rates
            history.add(row, at: now(), longest: longest, hasRates: hasRates)
            count(row)                          // the page is drawn after it, by the loop
        case .ended: end()
        case .failed: break             // the next one may tell
        }
    }

    /// #3160: the rates go back to the last look of this window itself. While the main window read, that can be long ago, and
    /// the history has no gap to show it. As in ProcessTable: a look too soon after another shows its rates once more.
    private var looked: Date?, hasRatesOfNow = true
    private func ratesAreOfNow(_ time: Date) -> Bool {
        let since = looked.map { time.timeIntervalSince($0) }
        if let since, (0..<ProcessTable.shortestSpan).contains(since) { return hasRatesOfNow }
        (looked, hasRatesOfNow) = (time, since.map { (0...longest).contains($0) } ?? true)
        return hasRatesOfNow
    }

    // MARK: numbers (#3128)

    private var longest: Double { ProcessHistory.longest(interval: interval()) }

    /// A reading for the Statistics page, also while another page is on screen. What the main window does not read for all
    /// programs is asked for this one alone.
    private func count(_ row: ProcessRow) {
        statistics.take(row)
        // The list asks for the three apart: the open files and the ports only when their columns are shown.
        guard row.task != .notAsked, row.openFiles != .notAsked, row.ports != .notAsked else { return askCounts() }
        count(ProcessCounts(task: row.task, files: row.openFiles, ports: row.ports))
    }

    /// #3303: what macOS refuses comes from the list's own answer of the root helper, with that answer's time: the list can use
    /// one answer for two readings, and nothing has changed between those.
    private func count(_ found: ProcessCounts) {
        var counts = found, time = now()
        if let told = state.row.told, (counts.task.value ?? told.task) == told.task {
            (counts.task, time) = (.given(told.task), Date(timeIntervalSinceReferenceDate: told.time))
        }
        statistics.take(counts, at: time, longest: longest)
        askFileCount()
    }

    private(set) var isAskingFileCount = false
    /// #3303: the number of open files, with each reading while the Statistics page is on screen. #3322: without a helper only once
    /// more, to take away what it told before.
    private func askFileCount() {
        guard page == .statistics, isLive, !isCovered, !isAskingFileCount, statistics.lacksFiles, state.row.userID != ProcessCellContent.ownUser,
              helper.source.isOn() || statistics.toldFiles != nil else { return }
        isAskingFileCount = true
        let id = id, owner = state.row.user ?? "", visit = filesVisit, helper = helper, isShown = statistics.toldFiles != nil
        Task { [weak self] in
            let told = await helper.fileCount(id, .not(.belongsTo(owner)), isShown: isShown) { visit.isOn }
            guard let self else { return }
            isAskingFileCount = false
            guard isLive, !isCovered, page == .statistics else { return }
            guard let told else { return askFileCount() }       // left during the question, and back already
            switch told {
            case .given(let files): statistics.take(told: files)
            case .not(.ended), .late: return
            case .not: statistics.take(told: nil)
            }
            refreshNumbers()
        }
    }

    private func askCounts() {
        let id = id, read = source.counts
        Task { [weak self] in
            let counts = await ProcessDetailWork.kernel { read(id) }
            // Ended, closed or covered meanwhile: nothing more is counted.
            guard let self, isLive, !isCovered, let counts else { return }
            count(counts)
            refreshNumbers()
        }
    }

    /// Only for the page on screen.
    private func refreshNumbers() {
        switch page {
        case .general, .threads, .libraries, .memory, .environment, .rights, .files, .connections, .services: break
        case .statistics:
            let lines = statistics.lines(history.newest(id), isPaused: isPaused)
            if lines != live.lines { live.lines = lines }
        case .performance:
            let new = ProcessPerformance(history.newest(id), newest: history.taken(id), row: state.row, isPaused: isPaused)
            if new != live.performance { live.performance = new }
        }
    }

    func keep(_ new: ProcessStatisticsLayout) {
        layout = new
        keepLayout(new)
    }

    private func show(_ row: ProcessRow, parent: ProcessRow?, _ reading: [ProcessRow]) {
        let isOther = row.path != state.row.path || row.name != state.row.name
        (state.row, state.parent, state.isParentKnown) = (row, parent, true)
        actions.take(reading, [])
        if isOther {
            arguments = .hidden         // the ones shown were the other program's
            threadStarts.forget()
            note?.move(to: row.path)
            environmentReader.forget()
            environmentReader.ask()
            rightsReader.forget()
            rightsReader.ask()
            askOnce()
            onTitle?(title)
        }
        draw()
    }

    private func end() {
        ended = now()
        state.isEnded = true
        isPaused = false            // nothing is left to go on with
        followFlows()
        rest()
        actions.select([])
        services.rest()
        if arguments == .late { arguments = .not(ProcessGeneralContent.text(.ended)) }
        if live.threads == .late { live.threads = .not(ProcessGeneralContent.text(.ended)) }
        if live.files == .late { live.files = .not(ProcessGeneralContent.text(.ended)) }
        if live.connections == .late { live.connections = .not(ProcessGeneralContent.text(.ended)) }
        if live.libraries == .late { live.libraries = .not(ProcessGeneralContent.text(.ended)) }
        if live.memory == .late { live.memory = .not(ProcessGeneralContent.text(.ended)) }
        if live.environment == .late { live.environment = .not(ProcessGeneralContent.text(.ended)) }
        if live.rights == .late { live.rights = .not(ProcessGeneralContent.text(.ended)) }
        restFiles()
        libraryReader.rest()
        memoryReader.rest()
        environmentReader.rest()
        rightsReader.rest()
        draw()
        onTitle?(title)
        actions.announce("\(state.row.shownName) ended")
    }

    private func draw() {
        let new = ProcessGeneralContent(state, now: now())
        if new != general { general = new }
    }

    // MARK: the page on screen

    func turn(to new: ProcessPage) {
        guard new != page, !isStopped else { return }
        note?.save()
        list?.rest()
        restFiles()
        libraryReader.rest()
        memoryReader.rest()
        environmentReader.leave()
        rightsReader.rest()
        services.rest()
        let hadGPU = showsGPU
        page = new
        keepPage(new)
        if ended != nil {                           // the last values
            refreshNumbers()
            environmentReader.showLast()
        }
        if showsGPU, !hadGPU { startGPU() }
        if showsGPU, !hadGPU { startFlows() } else { followFlows() }
        refreshPage()
        askFileCount()
    }

    /// #3235: a thread that the next reading does not have is said to be gone.
    func go(toThread number: UInt64) {
        guard !isStopped else { return }
        turn(to: .threads)
        _ = threads.clearFilter()
        wantedThread = String(number)
        threads.select(String(number))
        askThreads()
    }
    private var wantedThread: String?
    private func findWantedThread() {
        guard let wanted = wantedThread else { return }
        wantedThread = nil
        if threads.rows.contains(where: { $0.id == wanted }) { threads.select(wanted) } else { actions.tell(id, "Thread \(wanted) is no longer there") }
    }

    /// What only the page on screen needs.
    private func refreshPage() {
        guard isLive, !isCovered else { return }
        switch page {
        case .general:
            draw()
            askFolder()
            askTerminal()
            if !isFed() { askSession() }
            askHangs()
        case .statistics, .performance: refreshNumbers()
        case .threads: askThreads()
        case .libraries: libraryReader.ask()
        case .memory: memoryReader.ask()
        case .environment: environmentReader.ask()
        case .rights: rightsReader.ask()
        case .files: askFiles()
        case .connections: askConnections()
        case .services: services.ask(state.row)
        }
    }

    /// #3361: an option was turned, or the starts are known. Not later than the next reading, which a pause would never bring.
    private func renewThreads() {
        guard isLive, !isCovered, page == .threads else { return }
        if isAskingThreads { isThreadsOld = true } else { askThreads() }
    }

    /// #3129: one at a time, and only while the page is on screen. The rows are made beside the main thread.
    private func askThreads() {
        threadStarts.look()
        guard !isAskingThreads else { return }
        isAskingThreads = true
        let id = id, read = source.threads, longest = longest, off = coloursOff(), before = threadRates, past = threads.past()
        let on = Set(ProcessThreadOption.allCases.map(\.rawValue).filter(threads.isOn)), starts = threadStarts.known
        let visit = filesVisit, helper = helper, isShown = live.threads.isGiven
        let make: @Sendable (ProcessDetailAnswer<ProcessThreadReading>) -> (ProcessDetailAnswer<ProcessThreadsState>, PlainListMade?, ProcessThreadRates) = { answer in
            var rates = before
            switch answer {
            case .given(let reading):
                rates.take(reading, longest: longest)
                let new = ProcessThreadRows(reading, rates, isColoured: !off.contains(.suspended), on: on, starts: starts)
                return (.given(new.state), past.made(new.rows, at: reading.time, longest: longest, off: off), rates)
            case .not(let why): return (.not(why), nil, rates)
            case .late: return (.late, nil, rates)
            }
        }
        Task { [weak self] in
            var (answer, made, rates) = await ProcessDetailWork.kernel { make(read(id)) }, isDropped = false
            if case .not(let why) = answer {
                let told = await helper.threads(id, .not(why), isShown: isShown) { visit.isOn }
                if let told, told != .not(why) { (answer, made, rates) = await ProcessDetailWork.kernel { make(told) } }
                isDropped = told == nil
            }
            guard let self else { return }
            isAskingThreads = false
            let isOld = isThreadsOld
            isThreadsOld = false
            // Ended meanwhile: the last list stays. Covered, or another page: nobody sees it.
            guard isLive, !isCovered, page == .threads else { return }
            if isDropped { return askThreads() }        // left during the question, and back already
            threadRates = rates
            switch answer {
            case .given(let new):
                if let made { threads.take(made) }
                findWantedThread()
                if new != live.threads { live.threads = new }
            case .not(.ended), .late: break         // the next look at the program says it
            case .not(let why):
                threads.empty()
                live.threads = .not(ProcessGeneralContent.text(why))
            }
            if isOld { askThreads() }
        }
    }

    /// #3130: as `askThreads`. A call that does not come back leaves this page as it is, and nothing else waits for it.
    private func askFiles() {
        guard !isAskingFiles else { return }
        isAskingFiles = true
        let id = id, read = source.files, longest = longest, off = coloursOff(), past = files.past(), visit = filesVisit, helper = helper
        let isShown = live.files.isGiven
        let make: @Sendable (ProcessDetailAnswer<ProcessFileReading>) -> (answer: ProcessDetailAnswer<ProcessFilesState>, made: PlainListMade?) = { answer in
            switch answer {
            case .given(let reading):
                let new = ProcessFileRows(reading)
                return (.given(new.state), past.made(new.rows, at: reading.time, longest: longest, off: off))
            case .not(let why): return (.not(why), nil)
            case .late: return (.late, nil)
            }
        }
        Task { [weak self] in
            var found = await ProcessDetailWork.openFiles(of: id, visit) { make(read(id)) }
            if case .not(let why) = found?.answer {
                let told = await helper.files(id, .not(why), isShown: isShown) { visit.isOn }
                if told != .not(why) { found = if let told { await ProcessDetailWork.kernel { make(told) } } else { nil } }
            }
            guard let self else { return }
            isAskingFiles = false
            guard isLive, !isCovered, page == .files else { return }
            // Left before its turn came, and back already: then at once.
            guard let found else { return visit.isOn ? () : askFiles() }
            switch found.answer {
            case .given(let new):
                if let made = found.made { files.take(made) }
                if new != live.files { live.files = new }
            case .not(.ended), .late: break         // the next look at the program says it
            case .not(let why):
                files.empty()
                live.files = .not(ProcessGeneralContent.text(why))
            }
        }
    }

    /// #3135: as `askThreads`, and beside `askFiles`: a disk that holds that one does not hold this one.
    private func askConnections() {
        guard !isAskingConnections else { return }
        (isAskingConnections, hasServices) = (true, showsServices)
        let id = id, read = source.sockets, services = hasServices ? source.services : nil, longest = longest, off = coloursOff(), before = socketTimes, past = connections.past(), now = now()
        let visit = filesVisit, helper = helper, isShown = live.connections.isGiven
        let make: @Sendable (ProcessDetailAnswer<ProcessFileReading>) -> (ProcessDetailAnswer<ProcessConnectionsState>, PlainListMade?, ProcessSocketTimes) = { answer in
            switch answer {
            case .given(let reading):
                var times = before
                let new = ProcessConnectionRows(reading, &times, now: now, services)
                return (.given(new.state), past.made(new.rows, at: reading.time, longest: longest, off: off), times)
            case .not(let why): return (.not(why), nil, before)
            case .late: return (.late, nil, before)
            }
        }
        Task { [weak self] in
            var (answer, made, times) = await ProcessDetailWork.kernel { make(read(id)) }, isDropped = false
            if case .not(let why) = answer {
                let told = await helper.sockets(id, .not(why), isShown: isShown) { visit.isOn }
                if let told, told != .not(why) { (answer, made, times) = await ProcessDetailWork.kernel { make(told) } }
                isDropped = told == nil
            }
            guard let self else { return }
            isAskingConnections = false
            guard isLive, !isCovered, page == .connections else { return }
            if isDropped { return askConnections() }        // left during the question, and back already
            socketTimes = times
            switch answer {
            case .given(let new):
                if let made { connections.take(made) }
                if new != live.connections { live.connections = new }
            case .not(.ended), .late: break         // the next look at the program says it
            case .not(let why):
                connections.empty()
                live.connections = .not(ProcessGeneralContent.text(why))
            }
            if showsServices, !hasServices { askConnections() }         // shown during the reading
        }
    }

    /// Of the page on screen.
    private var list: PlainList? {
        switch page {
        case .general, .statistics, .performance: nil
        case .threads: threads
        case .libraries: libraries
        case .memory: memory
        case .environment: environment
        case .rights: rights
        case .files: files
        case .connections: connections
        case .services: services.list
        }
    }

    /// Escape: true when it had something to empty, and the window stays.
    func escape() -> Bool { list?.clearFilter() == true || page == .services && services.actions.cancel() }
    /// A question has the keys.
    var isAsking: Bool { actions.othersCard != nil || actions.question != nil || services.actions.question != nil || lists.contains { $0.list.sets.panel != nil } }
    /// #3238: with the names under which their columns are kept.
    var lists: [(page: String, list: PlainList)] {
        [(ProcessPage.threads.rawValue, threads), (ProcessPage.files.rawValue, files), (ProcessPage.connections.rawValue, connections),
         (ProcessPage.libraries.rawValue, libraries), (ProcessPage.memory.rawValue, memory), (ProcessPage.environment.rawValue, environment),
         (ProcessPage.rights.rawValue, rights), (ServicePage.name, services.list)]
    }

    /// One at a time: a folder on a stuck disk is not asked for again and again.
    private func askFolder() {
        guard !isAskingFolder else { return }
        isAskingFolder = true
        let id = id, folder = source.folder, visit = filesVisit, helper = helper, isShown = state.folder.value != nil
        Task { [weak self] in
            let own = await ProcessDetailWork.files { folder(id) }, answer = await helper.folder(id, own, isShown: isShown) { visit.isOn }
            guard let self else { return }
            isAskingFolder = false
            guard let answer else { return isLive && !isCovered && page == .general ? askFolder() : () }
            // The last one stays when the program ended meanwhile.
            guard !isStopped, answer != .late, answer != .not(.ended) || state.folder == .late else { return }
            state.folder = answer
            draw()
        }
    }

    /// #3237: beside the folder, whose disk may not answer.
    private func askTerminal() {
        guard !isAskingTerminal else { return }
        isAskingTerminal = true
        let id = id, read = source.terminal
        Task { [weak self] in
            let answer = await ProcessDetailWork.kernel { read(id) }
            guard let self else { return }
            isAskingTerminal = false
            // The last one stays when the program ended meanwhile.
            guard !isStopped, answer != .not(.ended) || state.terminal == .late else { return }
            state.terminal = answer
            draw()
        }
    }

    /// What stays the same while the process runs one program.
    private func askOnce() {
        program += 1
        let id = id, source = source, path = state.row.path
        (state.facts, state.bundle, state.signature) = (.late, .late, .late)
        icon = nil
        fill({ .given(source.facts(id)) }, on: .kernel) { state, facts in state.facts = facts.value.flatMap { $0 }.map { .given($0) } ?? .not(.ended) }
        guard let path else {
            (state.bundle, state.signature) = (.not(.refused), .not(.refused))
            return
        }
        fill({ .given(source.bundle(path)) }) { $0.bundle = $1 }
        if ProcessBundle.isGuarded(path) {
            state.signature = .given(.notRead("macOS guards this file's folder"))
        } else {
            fill({ .given(source.signature(path)) }) { $0.signature = $1 }
        }
        guard let app = ProcessBundle.app(around: path) else { return }
        let fetch = fetchIcon, pixels = Int((sz(32) * 2).rounded(.up)), program = program
        Task { [weak self] in
            let picture = await ProcessDetailWork.files { fetch(app, pixels) }
            guard let self, !isStopped, program == self.program else { return }
            icon = picture
        }
    }

    private enum Lane { case kernel, files }

    private func fill<Value: Sendable & Equatable>(_ call: @escaping @Sendable () -> ProcessDetailAnswer<Value>, on lane: Lane = .files,
                                                   _ put: @escaping (inout ProcessDetailState, ProcessDetailAnswer<Value>) -> Void) {
        let program = program
        Task { [weak self] in
            let answer = await (lane == .kernel ? ProcessDetailWork.kernel(call) : ProcessDetailWork.files(call))
            guard let self, !isStopped, program == self.program else { return }
            put(&state, answer)
            draw()
        }
    }

    // MARK: the person's clicks

    /// #3237: why End is not possible; as in the menu Options.
    var endRefusal: String? { ended != nil ? "it has ended" : actions.refusal([id]) }
    /// The same question as in the list of all programs.
    func askToEnd() { if endRefusal == nil { actions.ask(force: false, [id]) } }

    func showArguments() {
        guard isLive, arguments != .late else { return }
        arguments = .late
        let id = id, read = source.arguments, program = program, visit = filesVisit, helper = helper
        Task { [weak self] in
            let own = await ProcessDetailWork.files { read(id) }, answer = await helper.arguments(id, own) { visit.isOn }
            guard let self, !isStopped, program == self.program, arguments == .late else { return }
            switch answer {
            case .given(let told):
                let found = told.withoutVariables(path: state.row.path)     // #3233: also what the helper told
                arguments = .shown(found.list.map(ProcessGeneralContent.line), isCut: found.isCut)
            case .not(let why): arguments = .not(ProcessGeneralContent.text(why))
            case .late, nil: arguments = .hidden        // nil: the page was left before the helper told them
            }
        }
    }

    func hideArguments() { arguments = .hidden }

    func showInFinder() {
        guard isLive, let path = state.row.path else { return }
        let target = EndTarget(id: id, name: state.row.shownName)
        Task { [weak self] in
            let isThere = await ProcessDetailWork.files { FileManager.default.fileExists(atPath: path) }
            guard let self, !isStopped else { return }
            if isThere { actions.reveal(URL(fileURLWithPath: path)) } else { actions.tell(id, "The file of \(target.label) is no longer there") }
        }
    }

    /// #3130: also after the program ended. One at a time: its disk may not answer.
    func showInFinder(_ row: PlainListRow) {
        guard !isStopped, !isRevealing, row.canOpen, let path = row.path else { return }
        isRevealing = true
        Task { [weak self] in
            // The link itself, as it is open; nil: nothing is there.
            let isFolder = await ProcessDetailWork.files { () -> Bool? in
                var info = stat()
                return lstat(path, &info) == 0 ? info.st_mode & S_IFMT == S_IFDIR : nil
            }
            guard let self else { return }
            isRevealing = false
            guard !isStopped else { return }
            if let isFolder {
                actions.reveal(URL(fileURLWithPath: path, isDirectory: isFolder))
            } else {
                actions.tell(id, "\(ProcessText.shown((path as NSString).lastPathComponent)) is no longer there")
            }
        }
    }

    /// #3237: in the menu of a library.
    private func infoEntries(_ rows: [PlainListRow]) -> [PlainList.Main.Entry?] {
        let row = rows.count == 1 ? rows.first.flatMap { $0.canOpen ? $0 : nil } : nil
        return [PlainList.Main.Entry(title: "Get Info", hint: "Opens the window of the Finder about the file", isEnabled: row != nil) { [weak self] in
            if let row { self?.getInfo(row) }
        }]
    }

    /// Also after the program ended, as `showInFinder`.
    func getInfo(_ row: PlainListRow) {
        guard !isStopped, !isRevealing, row.canOpen, let path = row.path else { return }
        isRevealing = true
        Task { [weak self] in
            let isThere = await ProcessDetailWork.files { () -> Bool in
                var info = stat()
                return lstat(path, &info) == 0
            }
            guard let self else { return }
            isRevealing = false
            guard !isStopped else { return }
            let name = ProcessText.shown((path as NSString).lastPathComponent)
            if !isThere {
                actions.tell(id, "\(name) is no longer there")
            } else if !actions.showInfo(URL(fileURLWithPath: path)) {
                actions.tell(id, "The Finder did not show the info of \(name)")
            }
        }
    }

    /// #3095: a comment that cannot be saved is shown once more before the window closes with it.
    func mayClose() -> Bool {
        guard let note, !note.mayClose() else { return true }
        turn(to: .general)
        return false
    }

    func openParent() {
        guard isLive, let parent = state.parent else { return }
        actions.open(parent)
    }

    /// The row menu, without what is about the table.
    func menu() -> NSMenu { ProcessTableController.rowMenu([id], actions, inOwnWindow: true, isEnded: ended != nil) }
}

// MARK: - The windows

/// #3122: the open windows, one for each program. They exist only while the Process Inspector's extension is on.
@MainActor
final class ProcessDetailWindows {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processDetailWindow")
    static let most = 20
    static let full = "\(most) windows are open for single programs. Close one first."
    /// The seven columns of the Statistics page, beside a permanent scroll bar.
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 695 * scale, height: 420 * scale) }
    /// #3145: of a window without a stored frame: wide enough for the eleven tabs, also at the smallest text.
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 846 * scale, height: 560 * scale) }

    private struct Entry {
        let window: ProcessDetailNSWindow, model: ProcessDetailModel
        var observers: [NSObjectProtocol] = []
    }

    var extLive = false {
        didSet {
            stuck.extLive = extLive
            services.extLive = extLive
            memory.isLive = extLive
            bytes.extLive = extLive
            texts.extLive = extLive
            if !extLive { closeAll() }
            if !extLive { sessions.forget() }
        }
    }
    /// #3103: the windows Why Is It Stuck. They stay when the window of their program closes.
    let stuck = ProcessStuckWindows()
    /// #3155: the windows of single services, and the last reading of all.
    let services = ServiceWindows()
    /// #3198: the Agent Sessions, for the list of the main window too.
    let sessions = ProcessSessionBook()
    var showsSession: Bool { entries.values.contains { $0.model.showsSession } }
    func takeSessions() {
        guard let last = sessions.last else { return }
        for (id, entry) in entries { entry.model.take(last.session(of: id)) }
    }
    /// #3369: for the main window too.
    let windowBook: ProcessWindowBook
    private func askHangs() { windowBook.ask(self) { [weak self] in self?.entries.values.contains { $0.model.seesHangs } == true ? false : nil } }
    private func takeHangs() { for (id, entry) in entries { entry.model.take(isNotResponding: windowBook.hung.contains(id)) } }
    private var entries: [ProcessIdentity: Entry] = [:]
    private weak var newest: NSWindow?

    var count: Int { entries.count }
    var showsGPU: Bool { entries.values.contains { $0.model.showsGPU } }
    func window(_ id: ProcessIdentity) -> NSWindow? { entries[id]?.window }
    func model(_ id: ProcessIdentity) -> ProcessDetailModel? { entries[id]?.model }

    /// #3128: the past of all processes. The main window fills it; the windows here keep theirs in it when that one is closed.
    let history = ProcessHistory()
    /// The main window reads all processes now.
    var isFed: () -> Bool = { false }
    /// The main window is open, so the histories of all processes are kept.
    var hasMain: () -> Bool = { false }
    /// #3151: the main window reads the GPU now, not at its next turn.
    var startMainGPU: () -> Void = {}
    /// #3302, #3202: THE one place where the app gets a root helper, for these windows and for the list of the main one.
    let helper: ProcessHelperPages
    /// #3202: whether it is asked at all. Off, and in a build without the helper, nothing reaches it.
    let allFacts: ProcessHelperSwitch
    /// #3507: for the list of the main window too, so that there is one reader. It reads nothing before one of them shows it.
    let flows = ProcessFlowDesk()
    /// #3561: whose memory may be read now, for all memory windows. Without the app's own tools it opens nothing.
    let memory = ProcessMemoryDesk()
    /// #3562: the windows with the bytes of a region.
    private(set) lazy var bytes = ProcessBytesWindows(memory)
    /// #3565: the windows with the texts in the memory. They share the access with those.
    private(set) lazy var texts = ProcessTextsWindows(bytes)
    init(allFacts: ProcessHelperSwitch = ProcessHelperSwitch(), windowBook: ProcessWindowBook = ProcessWindowBook()) {
        (self.allFacts, self.windowBook) = (allFacts, windowBook)
        helper = ProcessHelperPages(.of(allFacts.client))
    }
    /// #3670: only the main window and the windows of single programs can end programs of root and of other users.
    func lendOthers(_ actions: ProcessActions) {
        actions.others = ProcessOthersEnd(allFacts.client) { [weak allFacts] in
            allFacts.map { $0.state == .absent } ?? true ? nil : "\u{201C}\(ProcessHelperSwitch.title)\u{201D} in the menu Tools is off"
        }
    }
    /// #3181: from the row menu of the Connections page.
    var openNet: ProcessNetTool.Open = { _, _ in nil }
    // Seams: a row orders no window front, touches no saved frame and reads no real process.
    lazy var makeModel: (ProcessRow, [ProcessRow]) -> ProcessDetailModel = { [unowned self] row, reading in
        let model = ProcessDetailModel(row: row, reading: reading,
                           source: .live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }, helper: helper, flows: flows,
                           interval: { Preferences.processInspectorInterval.time }, isFed: { [weak self] in self?.isFed() ?? false },
                           page: Preferences.processInspectorPage, keepPage: { Preferences.processInspectorPage = $0 },
                           history: history, layout: Preferences.processInspectorStatistics,
                           keepLayout: { Preferences.processInspectorStatistics = $0 },
                           list: Preferences.processInspectorList, keepList: Preferences.keepProcessInspectorList,
                           notes: .live, coloursOff: { Preferences.processInspectorColoursOff })
        for (page, list) in model.lists { list.sets.use(.live(page)) }      // #3238
        return model
    }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    /// The size and place of the one closed or changed last; beside another open one a little lower. No autosave name: only
    /// one window at a time can have it.
    var rememberFrame: (_ window: NSWindow, _ beside: NSWindow?) -> Void = { window, beside in
        if !window.setFrameUsingName(ProcessDetailWindows.frameName) { window.centerOnScreen() }
        guard let beside else { return }
        window.cascadeTopLeft(from: window.cascadeTopLeft(from: NSPoint(x: beside.frame.minX, y: beside.frame.maxY)))
    }
    var keepFrame: (NSWindow) -> Void = { $0.saveFrame(usingName: ProcessDetailWindows.frameName) }
    private static let frameName = "ProsperProcessDetailWindow"

    /// Opens the window of this program or brings the open one to the front. The answer: why not, or nil.
    @discardableResult
    func open(_ row: ProcessRow, _ reading: [ProcessRow] = []) -> String? {
        guard extLive else { return "The Process Inspector is off." }
        if let entry = entries[row.id] {
            present(entry.window)
            return nil
        }
        guard entries.count < Self.most else { return Self.full }
        let id = row.id, model = makeModel(row, reading), window = Self.build(model)
        history.hold(id)
        model.actions.properties = { [weak self] in self?.open($0, $1) }
        lendOthers(model.actions)
        stuck.serve(model)
        model.threadStarts.join(model) { [weak self] in self?.stuck.model(id) }
        model.services.join(services.book) { [weak self] in self?.services.open($0) }
        model.startMainGPU = { [weak self] in self?.startMainGPU() }
        model.askSession = { [weak self] in self?.sessions.askAlone() }
        model.askHangs = { [weak self] in self?.askHangs() }
        model.openNet = { [weak self] in self?.openNet($0, $1) }
        model.join(bytes, texts)
        model.onTitle = { [weak window] in window?.title = $0 }
        rememberFrame(window, newest)
        window.clampToContentMinSize()
        window.keep(onTop: isOnTop())
        newest = window
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor (NSWindow) -> Void) -> NSObjectProtocol {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { run(window) } }
            }
        }
        entries[id] = Entry(window: window, model: model, observers: [
            watch(NSWindow.didChangeOcclusionStateNotification) { [weak self] in self?.entries[id]?.model.isCovered = self?.isCovered($0) ?? true },
            watch(NSWindow.didEndLiveResizeNotification) { [weak self] in self?.keepFrame($0) },
            watch(NSWindow.willCloseNotification) { [weak self] in self?.closed(id, $0) },
        ])
        windowBook.follow(self, wantsTitles: false) { [weak self] in self?.takeHangs() }
        present(window)
        // macOS selects the first value of a window it shows for the first time, and a selected value takes no new text.
        window.makeFirstResponder(nil)
        model.start()
        if let last = sessions.last { model.take(last.session(of: id)) }
        model.take(isNotResponding: windowBook.hung.contains(id))
        return nil
    }

    /// #3235: from a found function: the page Threads with this thread selected.
    func open(_ row: ProcessRow, thread: UInt64) -> String? {
        if let why = open(row) { return why }
        model(row.id)?.go(toThread: thread)
        return nil
    }

    private func closed(_ id: ProcessIdentity, _ window: NSWindow) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        for observer in entry.observers { NotificationCenter.default.removeObserver(observer) }
        keepFrame(window)
        entry.model.stop()
        bytes.close(of: id)
        texts.close(of: id)
        history.release(id, isLast: !hasMain())
        sessions.settle()
        if entries.isEmpty { windowBook.leave(self) }
        DockPolicy.windowDidHide(window)
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    /// #3166: Keep on Top was turned on or off in the main window.
    func follow(onTop: Bool) {
        for entry in entries.values { entry.window.keep(onTop: onTop) }
        stuck.follow(onTop: onTop)
        bytes.follow(onTop: onTop)
        texts.follow(onTop: onTop)
        services.follow(onTop: onTop)
    }

    private func closeAll() { for entry in Array(entries.values) { entry.window.close() } }

    /// #3128: the past first, so that the windows show this reading too. Covered, the main window reads seldom and for
    /// nobody; the single windows read for themselves then.
    func take(_ reading: [ProcessRow], isCovered: Bool, interval: Duration) {
        if isCovered { history.drop(allBut: reading) } else { history.take(reading, at: now(), longest: ProcessHistory.longest(interval: interval)) }
        take(reading)
    }
    var now: () -> Date = Date.init

    /// A reading of the main window.
    func take(_ reading: [ProcessRow]) { for entry in entries.values { entry.model.take(reading) } }

    private static func build(_ model: ProcessDetailModel) -> ProcessDetailNSWindow {
        // keepsViews: a new theme or size leaves a selected text alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessDetailView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessDetailNSWindow(contentViewController: hosting)
        window.onTurn = { [weak model] in if let model, !model.isAsking { model.turn(to: model.page.turned($0)) } }
        window.onRefresh = { [weak model] in model?.refreshNow() }
        window.onPause = { [weak model] in if let model, !model.isAsking { model.togglePause() } }
        window.onEscape = { [weak model] in model?.escape() ?? false }
        window.isAsking = { [weak model] in model?.isAsking ?? false }
        window.mayClose = { [weak model] in model?.mayClose() ?? true }
        window.title = model.title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(usualSize(scale: s))
        window.contentMinSize = contentMinSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        return window
    }
}

/// Command-W and Escape close it, also from a selected text; Control-Tab turns the page. A question takes Escape itself.
class ProcessDetailNSWindow: MinimumKeepingWindow {
    var onTurn: ((_ steps: Int) -> Void)?
    /// #3578: what listens to this window, taken away when it closes.
    var watchers: [NSObjectProtocol] = []
    override func close() {
        super.close()
        for one in watchers { NotificationCenter.default.removeObserver(one) }
        watchers = []
    }
    /// #3131: Command-R reads now, as in the main window.
    var onRefresh: (() -> Void)?
    /// #3237: Command-P, as in the main window. nil: a window that does not pause.
    var onPause: (() -> Void)?
    var isAsking: () -> Bool = { false }
    /// #3129: true when it was for something in the window.
    var onEscape: () -> Bool = { false }
    /// #3095: asked by the close button, Command-W and Escape.
    var mayClose: () -> Bool = { true }
    @objc func windowShouldClose(_ sender: NSWindow) -> Bool { mayClose() }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, !event.isARepeat, !isAsking(),
           event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) {
            // An input method that is still composing takes it itself.
            if (firstResponder as? NSTextView)?.hasMarkedText() == true { return super.sendEvent(event) }
            if !onEscape() { performClose(nil) }
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if held == .command, isCommandW(event) {          // #3151, #3163: the letter, not the key: that one is a comma on Dvorak
            // #3169: an input method that is still composing takes it itself, as Escape. It composes for the window with the keys only.
            if let text = firstResponder as? NSTextView, text.hasMarkedText() {
                if isKeyWindow { text.inputContext?.handleEvent(event) }
                return true
            }
            performClose(nil)
            return true
        }
        if ProcessNSTableView.isCommand("r", event), let onRefresh {
            if !event.isARepeat { onRefresh() }
            return true
        }
        if ProcessNSTableView.isCommand("p", event), let onPause {
            if !event.isARepeat { onPause() }
            return true
        }
        if event.keyCode == 48, held == .control || held == [.control, .shift], let onTurn {
            onTurn(held.contains(.shift) ? -1 : 1)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - The view

struct ProcessDetailView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessDetailModel

    var body: some View {
        VStack(spacing: 0) {
            ProcessTabStrip(model: model)
            ProcessEndedLine(model: model)
            ProcessDetailPage(model: model).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            ProcessEndResults(actions: model.actions)
            ServiceResults(actions: model.services.actions, job: { [weak model] in model?.services.jobs[$0] })
            ProcessDetailBar(model: model)
        }
        .overlay { ProcessQuestionLayer(actions: model.actions) }
        .overlay { ServiceQuestionLayer(actions: model.services.actions) }
        .overlay { ProcessSetLayers(lists: model.lists.map(\.list)) }
        .background(SettingsBackground())
    }
}

/// Only the chosen page is built.
struct ProcessDetailPage: View {
    @ObservedObject var model: ProcessDetailModel

    var body: some View {
        switch model.page {
        case .general: ProcessGeneralPage(model: model)
        case .statistics: ProcessStatisticsPage(live: model.live, layout: model.layout, keep: model.keep)
        case .performance: ProcessPerformancePage(live: model.live)
        case .threads: ProcessThreadsPage(live: model.live, list: model.threads)
        case .libraries: ProcessLibrariesPage(live: model.live, list: model.libraries)
        case .memory: ProcessMemoryPage(live: model.live, list: model.memory, isOver: model.ended != nil) { [weak model] in model?.memoryReader.refresh() }
        case .environment: ProcessEnvironmentPage(live: model.live, list: model.environment, isOver: model.ended != nil) { [weak model] in model?.environmentReader.refresh() }
        case .rights: ProcessRightsPage(live: model.live, list: model.rights, isOver: model.ended != nil) { [weak model] in model?.rightsReader.refresh() }
        case .files: ProcessFilesPage(live: model.live, list: model.files)
        case .connections: ProcessConnectionsPage(live: model.live, list: model.connections)
        case .services: ProcessServicesPage(page: model.services)
        }
    }
}

struct ProcessTabStrip: View {
    @ObservedObject var model: ProcessDetailModel

    var body: some View {
        ProcessTabs(titles: ProcessPage.allCases.map(\.title), chosen: ProcessPage.allCases.firstIndex(of: model.page) ?? 0) { model.turn(to: ProcessPage.allCases[$0]) }
    }
}

/// #3132: the tabs have less space inside when the window is narrow. Where they do not fit even so, no word is cut: they
/// scroll, the open one is always in view, and an arrow at each side turns to the tab beside it.
struct ProcessTabs: View {
    /// At each side of a word, the usual one first.
    static let spaces: [CGFloat] = [12, 10, 8, 6]
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let titles: [String], chosen: Int
    let turn: (Int) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Self.spaces, id: \.self) { space in
                HStack(spacing: 0) {
                    tabs(space)
                    Spacer(minLength: 0)
                }
            }
            scroller
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pages")
    }

    func tabs(_ space: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(titles.indices, id: \.self) { place in
                let isOn = place == chosen
                Button { turn(place) } label: {
                    // As wide as when it is open, so that no tab moves and the space stays the same.
                    ZStack {
                        Text(titles[place]).font(Neon.font(12, weight: .semibold)).hidden()
                        Text(titles[place]).font(Neon.font(12, weight: isOn ? .semibold : .regular))
                            .foregroundStyle(isOn ? Neon.textPrimary : Neon.textSecondary)
                    }
                    .lineLimit(1).fixedSize()
                    .padding(.horizontal, sz(space)).frame(height: sz(24))
                    .background(isOn ? Neon.card : .clear)
                    .overlay(alignment: .top) {
                        Rectangle().fill(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue).frame(height: isOn ? sz(2) : 0)
                    }
                    .overlay(alignment: .trailing) { Rectangle().fill(Neon.stroke).frame(width: 1) }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(titles[place]) (next tab: \u{2303}\u{21E5})")
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .id(place)
            }
        }
    }

    private var scroller: some View {
        HStack(spacing: 0) {
            arrow("chevron.left", "Previous tab (\u{2303}\u{21E7}\u{21E5})", -1)
            ScrollViewReader { reader in
                ScrollView(.horizontal) { tabs(Self.spaces[1]) }
                    .scrollIndicators(.never)
                    .onAppear { reader.scrollTo(chosen) }
                    .onChange(of: chosen) { _, now in reader.scrollTo(now) }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _ in reader.scrollTo(chosen) }
            }
            .frame(height: sz(24))
            arrow("chevron.right", "Next tab (\u{2303}\u{21E5})", 1)
        }
    }

    private func arrow(_ symbol: String, _ hint: String, _ step: Int) -> some View {
        Button { if titles.indices.contains(chosen + step) { turn(chosen + step) } } label: {
            Image(systemName: symbol).font(Neon.font(10, weight: .semibold)).foregroundStyle(Neon.textSecondary)
                .frame(width: sz(18), height: sz(24))
                .overlay(alignment: step < 0 ? .trailing : .leading) { Rectangle().fill(Neon.stroke).frame(width: 1) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!titles.indices.contains(chosen + step))
        .help(hint)
        .accessibilityLabel(step < 0 ? "Previous tab" : "Next tab")
    }
}

struct ProcessEndedLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessDetailModel

    var body: some View {
        if let ended = model.ended {
            Text("Ended, seen at \(ProcessGeneralContent.time(ended)). These are its last values.")
                .font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .padding(.horizontal, sz(10)).padding(.vertical, sz(5))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Neon.cardHi)
                .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
    }
}

/// Options at the left, Close at the right.
struct ProcessDetailBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessDetailModel
    /// Opens the menu over the button; a row looks at `model.menu()` instead.
    private static func popUp(_ menu: NSMenu, _ view: NSView) {
        menu.popUp(positioning: menu.items.last, at: NSPoint(x: 0, y: view.bounds.maxY), in: view)
    }
    @State private var place = ProcessMenuPlace()

    var body: some View {
        HStack(spacing: sz(8)) {
            ProcessButton(title: "Options") { if let view = place.view { Self.popUp(model.menu(), view) } }
                .background(ProcessMenuAnchor(place: place))
                .help("What can be done with this program, as in the list's right-click menu")
            ProcessDetailPause(model: model)
            Spacer(minLength: 0)
            ProcessButton(title: "Close") { place.view?.window?.performClose(nil) }.help("Close this window (Escape)")
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}

/// #3237: the button that stops and starts the readings of this window, and the word that says so.
struct ProcessDetailPause: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessDetailModel

    var body: some View {
        // As wide as the longer of its two words.
        ZStack {
            ProcessButton(title: "Resume") {}.hidden()
            ProcessButton(title: model.isPaused ? "Resume" : "Pause", isOn: model.ended == nil) { model.togglePause() }
        }
        .help(model.isPaused ? "Reads this program again (\u{2318}P)" : "Stops reading for this window alone (\u{2318}P)")
        if model.isPaused {
            Text("Paused").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                .help("The values of this window stand still. \u{2318}R reads them once.")
        }
    }
}

final class ProcessMenuPlace { weak var view: NSView? }

struct ProcessMenuAnchor: NSViewRepresentable {
    let place: ProcessMenuPlace
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        place.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { place.view = view }
}
