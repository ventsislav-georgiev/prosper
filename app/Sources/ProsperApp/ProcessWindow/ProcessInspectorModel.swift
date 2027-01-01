import AppKit
import Combine
import ProsperEngineKernel
import StatsCore

/// Reads the processes, searches them and puts the rows in order, all off the main thread.
actor ProcessReader {
    typealias Source = @Sendable (ProcessReads) async -> [ProcessRow]?
    struct Reading: Sendable {
        let reads: ProcessReads
        let rows: [ProcessRow]
        let found: RowsFound
        let flat: [FlatRow]
        let tree: FlatTree
        var totals = ProcessTotals()
        // #3091
        var traits: [ProcessIdentity: ProcessRowTraits] = [:]
        var marks = ProcessRowMarks()
        var leaders: ProcessLeaders     // #3133
        /// #3095: the entries of its programs, and which edition of them this is.
        var noted: [ProcessIdentity: ProcessNote] = [:], edition = 0
        /// #3198: the answer about the sessions that its rows have.
        var sessions: Int?
        /// #3232: when the services that its rows have were read.
        var services: ContinuousClock.Instant?
        /// #3369: the reading of the windows that its rows have.
        var windows: Int?
        /// #3402: the edition of the names of teams that its rows have.
        var makers: Int?
        /// #3233: the answer about arguments and folders that its rows have.
        var arguments: Int?
    }

    private var table: ProcessTable
    private var finder = RowFinder()
    private let source: Source?             // nil: this Mac
    /// #3088: nil: the rows come with their facts, or without.
    private let book: ProcessFactBook?
    /// #3089: nil: the rows come with their groups, or without.
    private let groups: ProcessGroupBook?
    /// #3117: nil: the numbers of the whole Mac are not read.
    private let totals: ProcessTotalsBook?
    /// #3116: nil: the rows come with their GPU, or without.
    private let gpu: ProcessGPUBook?
    /// #3507: nil: the rows come without their network. It is the windows', and stays when this one closes.
    private let flows: ProcessFlowDesk?
    /// #3201
    let helper: ProcessHelperBook
    /// #3402: nil: no name of a team is read.
    private let makers: ProcessMakerStore?

    init(source: Source? = nil, table: ProcessTable = ProcessTable(), helper: ProcessHelperSource = .none,
         facts: (any ProcessFactReader)? = nil, coalitions: (any CoalitionReader)? = nil,
         totals: ProcessTotalsBook? = nil, gpu: ProcessGPUBook? = nil, flows: ProcessFlowDesk? = nil, makers: ProcessMakerStore? = nil) {
        (self.makers, self.flows) = (makers, flows)
        self.source = source
        self.table = table
        self.helper = ProcessHelperBook(helper)
        self.gpu = gpu ?? (source == nil ? ProcessGPUBook() : nil)
        self.totals = totals ?? (source == nil ? ProcessTotalsBook() : nil)
        let live = LiveProcessFacts { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }
        book = (facts ?? (source == nil ? live : nil)).map { ProcessFactBook($0) }
        let liveGroups: (any CoalitionReader)? = source == nil ? LiveCoalitions() : nil
        groups = (coalitions ?? liveGroups).map { ProcessGroupBook($0) }
    }

    /// Asks no more facts and groups, also not in a reading that runs.
    nonisolated func close() {
        book?.close()
        groups?.close()
        totals?.close()
        gpu?.close()
        helper.close()
    }

    /// #3151: what `rows` have used of the GPU so far, for the shares of the next reading.
    nonisolated func startGPU(_ rows: [ProcessRow]) { _ = gpu?.fill(rows, .gpu) }

    /// `first`: the rows on screen, whose facts are asked first. `mac`: what is read of the whole Mac besides the columns' totals.
    /// `isSeen`: #3201: somebody sees the list, so the root helper may be asked.
    /// `names`: #3402: nil: nobody wants the names of the teams; true: those that are not known are asked for.
    func read(_ tree: FlatTree, _ search: RowSearch, _ reads: ProcessReads, mac: ProcessReads = [], first: Set<ProcessIdentity> = [],
              past: ProcessRowPast = ProcessRowPast(), notes: ProcessNoteLook = ProcessNoteLook(), sessions: ProcessSessionLook? = nil,
              services: ProcessServiceLook? = nil, windows: ProcessWindowNews? = nil, arguments: ProcessArgumentLook? = nil, isSeen: Bool = false, names: Bool? = nil) async -> Reading? {
        async let ofMac = totals?.read(reads.union(mac))
        let read: [ProcessRow]?
        let reading = Perf.begin("process.read"), helped = helper.next(isSeen: isSeen)
        if let source { read = await source(reads) } else { read = table.read(reads, helped: helped) }
        Perf.end("process.read", reading)
        guard var rows = read else { return nil }
        let time = Date(), steady = NetworkReader.monotonicSeconds()        // #3133: of the numbers, not of the facts after them
        if let gpu { rows = gpu.fill(rows, reads) }
        if let flows {
            flows.keep(rows)
            if reads.contains(.network) { rows = await ProcessDetailWork.kernel { [rows] in flows.fill(rows) } }
        }
        // Who belongs together is one of the facts.
        let isGrouped = groups != nil && !reads.isDisjoint(with: .groups)
        if let book {
            let hidden = past.isListSeen ? search.hiddenBySigner(in: past.last, fitting: past.fitting) : nil
            rows = await book.fill(rows, isGrouped ? reads.union(.ids) : reads, first: first, hidden: hidden)
        }
        if let groups { rows = await groups.fill(rows, reads) }
        if names == true { makers?.ask(rows) }
        let named = names == nil ? nil : makers?.fill(&rows)
        let leaders = ProcessLeaders.of(rows, time: time, steady: steady)
        var all = await ofMac ?? ProcessTotals()
        if reads.contains(.gpu) { all.gpu = ProcessGPU.total(rows) }
        let ordering = Perf.begin("process.order")
        defer { Perf.end("process.order", ordering) }
        let noted = notes.fill(&rows)
        ProcessSessionLook.fill(sessions, &rows)
        services?.fill(&rows)
        ProcessWindowNews.fill(windows, &rows)      // #3369
        ProcessArgumentLook.fill(arguments, &rows)  // #3233
        // #3091: a row that has just ended is searched and put in order like the others, so it stays where it was.
        let marks = past.marks(for: rows), listed = rows + marks.endedRows
        let found = finder.find(search, in: listed)
        var tree = tree
        let flat = tree.rows(of: listed, fitting: found.fitting, hidden: found.hidden, ended: Set(marks.endedRows.lazy.map(\.id)))
        return Reading(reads: reads, rows: rows, found: found, flat: flat, tree: tree, totals: all,
                       traits: ProcessRowTraits.of(rows), marks: marks, leaders: leaders, noted: noted, edition: notes.edition, sessions: sessions?.edition,
                       services: services?.at, windows: windows?.edition, makers: named, arguments: arguments?.edition)
    }

    /// A text typed between two readings. nil: another one was typed before this one's turn came.
    /// #3231: `asksSigners`: those that the search needs are read first; `rows` has them then, else it is nil.
    func find(_ search: RowSearch, in rows: [ProcessRow], ended: [ProcessRow] = [], asksSigners: Bool = false,
              first: Set<ProcessIdentity> = []) async -> (found: RowsFound, rows: [ProcessRow]?)? {
        guard !Task.isCancelled else { return nil }
        var signed: [ProcessRow]?
        if asksSigners, search.needsSigners, let book, rows.contains(where: \.isSignerAwaited) {
            signed = await book.fill(rows, .signing, first: first)
            if Task.isCancelled { return nil }
        }
        if search.asksNames, let makers {           // #3402
            var named = signed ?? rows
            if asksSigners { makers.ask(named) }
            makers.fill(&named)
            signed = named
        }
        return (finder.find(search, in: (signed ?? rows) + ended), signed)
    }
}

/// #3023: what stands beside the search field.
struct RowSearchStatus: Equatable, Sendable {
    var isOn = false
    /// Rows on screen that fit; their dim parents are not counted.
    var shown = 0
    var total = 0
    /// No row at all is left. With a hit in a branch the person closed there still is its parent.
    var isEmpty = false
    /// #3124: and the rules of the View menu are why.
    var isRuled = false
    var problem: RowSearchProblem?

    var count: String { "\(shown) of \(total) shown" }
    var spoken: String { problem?.rawValue ?? count }
}

/// #3022: the rows of the Process Inspector's window, read again and again from `start` to `stop`. One window has
/// one model; a stopped model is not started again. A reading ends before the wait for the next one begins, so a
/// slow one delays the next and two never run together.
/// #3023: it publishes the search and its status only, not the rows: a refresh draws no SwiftUI view.
/// #3025: paused, it has no task at all, and the rows of the last reading stay.
@MainActor
final class ProcessInspectorModel: ObservableObject {
    typealias Pause = @Sendable (Duration) async throws -> Void
    static let coveredInterval = Duration.seconds(5)
    /// VoiceOver hears the count once the typing rests this long.
    static let rest = Duration.milliseconds(700)

    @Published private(set) var search = RowSearch()
    @Published private(set) var status = RowSearchStatus()
    @Published private(set) var refresh: ProcessRefreshState
    private(set) var rows: [FlatRow] = [] { didSet { tellTools() } }
    private(set) var tree = FlatTree() { didSet { tellTools() } }
    /// #3170: for Save, Collapse All and Expand All in the toolbar.
    private func tellTools() { frame.toolState.take(.init(hasRows: !rows.isEmpty, isTree: tree.isTree)) }
    /// #3117: of the reading that gave the rows.
    private(set) var totals = ProcessTotals()
    /// #3087: the shown columns, left to right in the person's order (#3090); the name is always the first.
    private(set) var columns: [ProcessColumn]
    /// The table's refresh, called after each change of `rows`; and after each change of `columns`.
    var onChange: (() -> Void)?, onColumns: (() -> Void)?
    /// #3230: the widths that differ from the usual ones, by the stored names; the table hears of a change that it did not make.
    private(set) var widths: [String: Double] = [:]
    var onWidths: (() -> Void)?, keepWidths: ([String: Double]) -> Void = { _ in }
    private var areWidthsKept = true
    /// How the numbers are shown.
    var numbers = ProcessDigits.plain
    /// #3124: this one has started since the last reading, and has a row; the table sets it.
    var onNew: ((ProcessIdentity) -> Void)?
    /// #3122: all processes, after each reading; for the windows of single programs.
    var onReading: (([ProcessRow]) -> Void)?
    /// #3133: hears of each reading who led. It is the window's, and stays when the window closes.
    var leaders: ProcessLeaderHistory?
    /// #3116: what the windows of single programs need of each reading, besides the columns.
    var alsoReads: () -> ProcessReads = { [] }
    /// #3091: other colours, the same rows.
    var onColours: (() -> Void)?
    /// #3088: the processes on screen; the table sets it.
    var onScreen: (() -> Set<ProcessIdentity>)?
    /// Give the keys to the search field, or to the table; the views set them. `pick`: with nothing selected, select a row.
    var focusField: (() -> Void)?, focusTable: ((_ pick: Bool) -> Void)?
    var announce: (String) -> Void = { text in
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
    }

    /// #3024: End, Force End and the details of the selected rows.
    let actions: ProcessActions
    /// #3090: the panels in which the columns are chosen, and the sets.
    let choice: ProcessColumnChoice
    /// #3094: what stands around the table.
    let frame = ProcessFrame()
    /// A panel or a question has the keys now.
    var isAsking: Bool { actions.othersCard != nil || actions.question != nil || choice.panel != nil || frame.services.actions.question != nil }

    /// Nothing of the window can be seen. Seen again, it is read at once and not at the end of the long wait.
    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            frame.services.look()       // #3148
            frame.network.look()        // #3374
            frame.disk.look()           // #3661
            if isCovered, !oldValue { dropMarks() }
            if refresh.isPaused { askNames() } else { followNames() }       // #3402: paused, no reading asks
            guard oldValue, !isCovered, !refresh.isPaused, !isReading else { return }
            run()
        }
    }

    /// Rows are hidden by a search now.
    var isSearching: Bool { found.fitting != nil }
    /// #3124: a rule of the View menu hides it, and a search has no part in that.
    func isRuledOut(_ id: ProcessIdentity) -> Bool { found.hidden.contains(id) }
    /// The text with the rules: what the rows are looked through for.
    private var query: RowSearch {
        var all = search
        all.hides = frame.settings.hides
        return all
    }

    // #3091: the row colours: the ones that are switched off, what is true of each process, and the new and ended ones.
    private(set) var coloursOff: Set<ProcessRowKind>
    private var traits: [ProcessIdentity: ProcessRowTraits] = [:]
    private(set) var marks = ProcessRowMarks() { didSet { keepGraphs(of: Set(marks.ended.keys)) } }
    /// #3092: the past of every program, for the graphs in the table. nil: they stay empty.
    var history: ProcessHistory?
    private var keptGraphs: Set<ProcessIdentity> = []
    /// Since the last reading the list was not looked at for a while: the next one marks nothing.
    private var isGap = true
    private var round = 0, expired = 0
    private var roundEnds: [Int: SuspendingClock.Instant] = [:]
    /// The one timer of the marks; none without marks.
    private(set) var marking: Task<Void, Never>?

    private(set) var last: [ProcessRow] = []
    /// What `last` was read with.
    private var lastReads = ProcessReads(), lastStatusReads = ProcessReads()
    private var lastLeaders: ProcessLeaders?
    /// #3124: when the person last scrolled or typed.
    private var touched: SuspendingClock.Instant?
    private var found = RowsFound()
    private var hasRead = false, isStarted = false, isStopped = false
    private var task: Task<Void, Never>?, matching: Task<Void, Never>?, saying: Task<Void, Never>?
    private var isReading = false
    /// Asked for during a reading: one more follows it, however often it was asked.
    private var isAskedAgain = false
    /// How long the last reading took, on a clock that stands still while the Mac sleeps.
    private var took = Duration.zero
    private var begun: SuspendingClock.Instant?
    /// #3095
    let notes: ProcessNoteStore?
    private let readArguments: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments>
    private var noteLook = ProcessNoteLook(), noted: [ProcessIdentity: ProcessNote] = [:]
    private var noteWatch: AnyCancellable?
    /// #3183: why this program cannot always be in the background, or nil. The window sets it.
    var backgroundRefusal: (ProcessRow) -> String? = { _ in "the Process Inspector is off" }
    /// Those that were there once with a known entry: a branch is closed when its program appears, and not again.
    private var folded = Set<ProcessIdentity>()
    /// #3196: "Collapse All at Start" was on when the window opened, and the first list has not come yet.
    private var isToFold = false
    private let reader: ProcessReader
    /// #3507: reads for the columns of the network, and for the windows of single programs. nil: nothing is read.
    let flows: ProcessFlowDesk?
    private let pause: Pause, resting: Pause, highlighting: Pause
    private let keepColours: (Set<ProcessRowKind>) -> Void
    private let keep: (ProcessInterval) -> Void, keepColumns: ([ProcessColumn]) -> Void
    private let now: () -> SuspendingClock.Instant

    /// `interval`, `columns` and `sets` as they were kept, and `keep`, `keepColumns` and `keepSets` for new ones.
    init(source: ProcessReader.Source? = nil,
         facts: (any ProcessFactReader)? = nil,
         coalitions: (any CoalitionReader)? = nil,
         totals: ProcessTotalsBook? = nil,
         gpu: ProcessGPUBook? = nil,
         flows: ProcessFlowDesk? = nil,
         helper: ProcessHelperSource = .none,
         makers: ProcessMakerStore? = nil,
         signals: ProcessSignals = ProcessSignals(apps: .live),
         interval: ProcessInterval = .usual,
         keep: @escaping (ProcessInterval) -> Void = { _ in },
         columns: [ProcessColumn] = ProcessColumn.usual,
         keepColumns: @escaping ([ProcessColumn]) -> Void = { _ in },
         sets: [ProcessColumnSet] = [],
         keepSets: @escaping ([ProcessColumnSet]) -> Void = { _ in },
         notes: ProcessNoteStore? = nil,
         readArguments: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments> = { _ in .not(.refused) },
         coloursOff: Set<ProcessRowKind> = [],
         keepColours: @escaping (Set<ProcessRowKind>) -> Void = { _ in },
         now: @escaping () -> SuspendingClock.Instant = { SuspendingClock.now },
         pause: @escaping Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) },
         resting: @escaping Pause = { try await Task.sleep(for: $0) },
         ending: @escaping Pause = { try await Task.sleep(for: $0) },
         highlighting: @escaping Pause = { try await Task.sleep(for: $0) }) {
        refresh = ProcessRefreshState(interval: interval)
        actions = ProcessActions(signals: signals, pause: ending)
        choice = ProcessColumnChoice(sets: sets, keep: keepSets)
        (self.notes, self.readArguments) = (notes, readArguments)
        noteLook.notes = notes?.notes ?? ProcessNotes()
        reader = ProcessReader(source: source, helper: helper, facts: facts, coalitions: coalitions, totals: totals, gpu: gpu, flows: flows, makers: makers)
        self.flows = flows
        self.makers = makers
        self.keep = keep
        self.columns = columns
        self.keepColumns = keepColumns
        self.now = now
        self.pause = pause
        self.resting = resting
        self.highlighting = highlighting
        self.coloursOff = coloursOff
        self.keepColours = keepColours
        choice.model = self
        frame.services.join(self)
        frame.network.join(self)        // #3374
        frame.disk.join(self)           // #3661
        actions.announce = { [weak self] in self?.announce($0) }
        actions.asks = { [weak self] in self?.frame.settings.asksToEnd ?? true }       // #3543
        actions.onWaited = { [weak self] in self?.refreshNow() }
        actions.goTo = { [weak self] in self?.go(to: $0) }
        actions.showHidden = { [weak self] in self?.showHidden($0) }
        guard let notes else { return }
        actions.noteItems = { [weak self] in self?.noteItems($0) ?? [] }
        noteWatch = notes.changes.sink { [weak self] in MainActor.assumeIsolated { self?.notesChanged() } }
    }

    deinit {
        task?.cancel()
        matching?.cancel()
        saying?.cancel()
        marking?.cancel()
        reader.close()
        if let naming { makers?.end(naming) }       // #3402
        flows?.hold(ObjectIdentifier(self), false)
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        isToFold = frame.settings.foldsAtStart      // #3196
        _ = takeTreeOptions()
        frame.services.start()          // #3148
        frame.network.start()           // #3374
        frame.disk.start()              // #3661
        if let problem = notes?.problem { actions.tell(ProcessIdentity(pid: -1, startSeconds: 0, startMicroseconds: 0), problem) }      // #3095
        run()
    }

    func stop() {
        isStopped = true
        for running in [task, matching, saying, marking] { running?.cancel() }
        (task, matching, saying, marking) = (nil, nil, nil, nil)
        (onColours, traits, roundEnds) = (nil, [:], [:])
        marks = ProcessRowMarks()
        (noteWatch, noteLook, noted, folded) = (nil, ProcessNoteLook(), [:], [])
        actions.noteItems = nil
        reader.close()
        followNames()       // #3402: nobody any more
        followFlows()
        saveWidths()
        (onWidths, keepWidths) = (nil, { _ in })
        (onChange, onColumns, onNew, onScreen, focusField, focusTable) = (nil, nil, nil, nil, nil, nil)
        (onReading, history, leaders, alsoReads, sessions, services) = (nil, nil, nil, { [] }, nil, { nil })
        argumentBook?.stop()        // #3233
        argumentBook = nil
        windowBook?.leave(self)
        windowBook = nil
        actions.stop()
        choice.stop()
        frame.stop()
        coming = nil
        search = RowSearch()
        status = RowSearchStatus()
        found = RowsFound()
        rows = []
        last = []
        totals = ProcessTotals()
    }

    // MARK: when it reads (#3025)

    /// The next wait: the chosen interval, longer while covered, and never shorter than the last reading was, so that
    /// a slow Mac spends at most half its time on readings.
    private var wait: Duration {
        max(refresh.interval.time, isCovered ? Self.coveredInterval : .zero, took)
    }

    /// Pausing during a reading lets it end and show its rows.
    func togglePause() {
        guard !isStopped else { return }
        refresh.isPaused.toggle()
        if refresh.isPaused { dropMarks() }
        followFlows()
        announce(refresh.spoken)
        guard !isReading else { return }
        if refresh.isPaused { rest() } else { run() }
    }

    /// Counts at once: where it changes the wait, the list is read now and the new wait begins.
    func choose(_ interval: ProcessInterval) {
        guard interval != refresh.interval, !isStopped else { return }
        let before = wait
        refresh.interval = interval
        keep(interval)
        announce("Every \(interval.title)" + (refresh.isPaused ? ", paused" : ""))
        if !refresh.isPaused, !isReading, wait != before { run() }
    }

    /// #3151: a page with the GPU was turned to, and the list does not ask for it: its use so far is read now, so the next
    /// reading has a share. That one is not brought forward: it would be one more in all the graphs.
    func startGPU() {
        guard isStarted, !isStopped, last.contains(where: { $0.gpu == .notAsked }) else { return }
        let reader = reader, rows = last
        Task.detached { reader.startGPU(rows) }
    }

    /// One reading, also while paused.
    func refreshNow() {
        if isReading { isAskedAgain = true } else { run() }
    }

    /// Ends the wait; the task that waited does nothing more.
    private func rest() {
        task?.cancel()
        task = nil
    }

    /// Reads now and goes on from there, in place of the running wait. Never called during a reading.
    private func run() {
        guard isStarted, !isStopped else { return }
        rest()
        let reader = reader, pause = pause
        task = Task { [weak self] in
            while let (tree, search, reads, mac, first, past, notes, sessions, services, windows, arguments, isSeen, names) = self?.beginReading() {
                let reading = await reader.read(tree, search, reads, mac: mac, first: first, past: past, notes: notes, sessions: sessions,
                                                services: services, windows: windows, arguments: arguments, isSeen: isSeen, names: names)
                if Task.isCancelled { return }              // closed meanwhile: the reading is dropped
                guard let next = self?.endReading(reading, startedWith: tree, search) else { return }
                switch next {
                case .read: continue
                case .rest: return
                case .wait(let time):
                    do { try await pause(time) } catch { return }
                }
                if Task.isCancelled { return }
            }
        }
        isReading = true                // from here on, before the task's first step: a second ask starts no second one
    }

    private enum Next { case read, wait(Duration), rest }

    private func beginReading() -> (FlatTree, RowSearch, ProcessReads, ProcessReads, Set<ProcessIdentity>, ProcessRowPast, ProcessNoteLook, ProcessSessionLook?, ProcessServiceLook?, ProcessWindowNews?, ProcessArgumentLook?, Bool, Bool?) {
        followNames()
        followFlows(isRead: true)
        isReading = true
        begun = now()
        round += 1
        // #3116: nobody sees the GPU column of a covered window; the windows of single programs show its readings too.
        // #3198: and nobody asks for the sessions then.
        // #3231: nor for the signers: what is known of them stays.
        let reads = (isCovered ? reads.subtracting([.gpu, .sessions, .services, .windows, .signing]) : reads).union(alsoReads()).union(statusReads.intersection(.coalitions))
        lastStatusReads = statusReads
        return (tree, query, reads, statusReads, reads.isDisjoint(with: .facts) ? [] : onScreen?() ?? [],
                ProcessRowPast(last: last, marks: marks, isGap: isGap, round: round, off: coloursOff, isListSeen: !isCovered && frame.otherList == nil, fitting: found.fitting), noteLook, sessionLook, serviceLook, windowLook, argumentLook, !isCovered, wantsNames ? naming != nil : nil)
    }

    /// nil reading: the list could not be read; the old rows stay until the next try.
    private func endReading(_ reading: ProcessReader.Reading?, startedWith started: FlatTree, _ searched: RowSearch) -> Next {
        isReading = false
        defer { followFlows() }
        took = begun.map { $0.duration(to: now()) } ?? .zero
        let query = query
        var came = Set<ProcessIdentity>()
        if let reading {
            came = newcomers(in: reading.rows)
            last = reading.rows
            // #3095: written during the reading: these rows, the new entries.
            let isNoted = reading.edition == noteLook.edition
            noted = isNoted ? reading.noted : noteLook.fill(&last)
            // #3198: an answer that came during the reading, or the column went: these rows, what is known now.
            // #3402: the names of the teams likewise.
            let isAnswered = !markPaused() && reading.sessions == sessionLook?.edition && reading.services == serviceLook?.at && reading.windows == windowLook?.edition
                && reading.arguments == argumentLook?.edition
                && (!wantsNames || reading.makers == makers?.edition)
            if !isAnswered {
                if wantsNames { makers?.fill(&last) }
                ProcessSessionLook.fill(sessionLook, &last)
                serviceLook?.fill(&last)
                ProcessWindowNews.fill(windowLook, &last)
                ProcessArgumentLook.fill(argumentLook, &last)
            }
            if reading.reads.contains(.sessions) { sessions?.ask(last) }
            if !isCovered, frame.otherList == nil { argumentBook?.ask(last) }       // #3233
            if isToFold {                                   // #3196: before the entries, which can also close launchd
                isToFold = false
                tree.setAllOpen(false, in: last)
            }
            foldNew()
            lastReads = reading.reads
            totals = reading.totals
            if !isCovered {
                frame.numbers.take(totals, disk: showsDisk)
                lastLeaders = reading.leaders
            }
            frame.numbers.take(processes: Set(last.lazy.map(\.id)).count)
            hasRead = true
            keepGraphs(of: Set(reading.marks.ended.keys))   // before the history hears that they are gone
            onReading?(bare(last))
            leaders?.take(reading.leaders)
            takeMarks(of: reading)
            if !isAnswered { traits = ProcessRowTraits.of(last) }       // #3369
            if query != searched || !isNoted || !isAnswered, query.isNeeded {
                match()                                     // typed during the reading: these rows, the new text
            } else {
                matching?.cancel()                          // it would bring older rows' answer
                found = query == searched ? reading.found : RowsFound()
                if tree == started, query == searched, isNoted, isAnswered, marks == reading.marks {
                    tree = reading.tree
                    show(reading.flat)
                } else {
                    reorder()                               // a click came during the reading
                }
            }
        }
        if reading != nil { askArguments() }
        goToComing()
        goToNewest(of: came)
        if isAskedAgain {
            isAskedAgain = false
            isReading = true
            return .read
        }
        if refresh.isPaused {
            task = nil
            return .rest
        }
        return .wait(wait)
    }

    /// #3094: the status bar has the same numbers as the header, from the same reading. Covered or hidden it asks for none.
    /// #3160: a graph of the toolbar that says who led needs the groups, as "Highest CPU" does.
    private var statusReads: ProcessReads {
        guard !isCovered else { return [] }
        let settings = frame.settings, isLed = settings.showsToolbar && !frame.graphsShown.isDisjoint(with: ProcessToolGraph.led)
        return (settings.showsStatusBar ? settings.fields : []).reduce(into: isLed ? .coalitions : []) { $0.formUnion($1.reads) }
    }
    private var showsDisk: Bool { !frame.settings.fields.isDisjoint(with: [.diskRead, .diskWritten]) }

    /// #3124: another choice of fields. What the last reading did not take is read now; paused it is a dash until the next one.
    func fieldsChanged() {
        guard !isStopped, hasRead else { return }
        if !isCovered { frame.numbers.take(totals, disk: showsDisk) }
        tellList()
        if !refresh.isPaused, !lastStatusReads.isSuperset(of: statusReads) { refreshNow() }
    }

    /// #3160: other graphs are in the toolbar. In the middle of a layout: nothing is published here.
    func graphsChanged(_ shown: Set<String>) {
        frame.graphsShown = shown
        if !isStopped, hasRead, !refresh.isPaused, !lastStatusReads.isSuperset(of: statusReads) { refreshNow() }
    }

    /// What the status bar says of the list itself.
    func tellList() {
        guard !isStopped, hasRead else { return }
        let fields = frame.settings.fields, chosen = Set(actions.selected)
        var new = ProcessListNumbers()
        if !found.hidden.isEmpty {
            new.hidden = found.hidden.subtracting(rows.lazy.map(\.id)).subtracting(marks.ended.keys).count
            new.rules = frame.settings.hides
        }
        new.waiting = found.waiting
        new.waiting += found.unnamed        // #3402
        if fields.contains(.visible) { new.visible = rows.lazy.filter { !self.isEnded($0.id) }.count }
        if fields.contains(.topCPU) { new.topCPU = lastLeaders?.cpu }
        if fields.contains(.topDisk) { new.topDisk = lastLeaders?.disk }
        if fields.contains(.selectedMemory), !chosen.isEmpty {
            var once = Set<ProcessIdentity>(), of = Set<ProcessIdentity?>()      // #3198: the masters
            for row in last where chosen.contains(row.id) && once.insert(row.id).inserted {
                if let memory = row.numbers?.memory { new.selectedMemory = (new.selectedMemory ?? 0) + Double(memory) } else { new.untold += 1 }
                of.insert(row.session?.master)
                if row.session?.master != nil { new.selectedSession = row.session }
            }
            if of.count != 1 || of.contains(nil) { new.selectedSession = nil }
        }
        if fields.contains(.selectedResident), !chosen.isEmpty {        // #3238
            var once = Set<ProcessIdentity>()
            for row in last where chosen.contains(row.id) && once.insert(row.id).inserted {
                if let resident = row.numbers?.residentMemory { new.selectedResident = (new.selectedResident ?? 0) + Double(resident) } else { new.untoldResident += 1 }
            }
        }
        frame.numbers.take(new)
    }

    // MARK: the rules of the View menu, and new programs (#3124)

    /// The rows stay as they are until the reader has looked at them, as with a text. The branches and the choice stay too.
    func hidesChanged() {
        guard !isStopped else { return }
        matching?.cancel()
        guard hasRead else { return }                       // the first reading does it
        if query.isNeeded { return match() }
        found = RowsFound()
        reorder()
    }

    /// #3151: where the list was when the tab Processes was left; its table is made anew when it comes back.
    var listPlace: ProcessListPlace<ProcessIdentity>?
    /// #3149: the row that the table of the tab Processes shows when it comes.
    private(set) var wanted: ProcessIdentity?
    func takeWanted() -> ProcessIdentity? {
        defer { wanted = nil }
        return wanted
    }

    /// #3149: from a service to its program: the tab Processes with its row chosen. #3231: a search or a rule that hides it
    /// stays, and a line in that tab names it and has a button for it. nil: the row or that line is shown.
    /// `id`: only this very program, and no other that has its number now (#3442).
    func goToProgram(_ pid: Int32, _ id: ProcessIdentity? = nil) -> String? {
        let gone = "its program is not in the list of Processes. It may have ended, or the list is older"
        guard !isStopped, !isAsking, let row = last.last(where: { $0.id.pid == pid }), id == nil || id == row.id, !isEnded(row.id),
              actions.isThere(EndTarget(id: row.id, name: row.shownName)) else { return gone }
        if isFilteredOut(row.id) {
            tellHidden(row)
            return nil
        }
        if tree.isTree {
            var once = Set<ProcessIdentity>()
            let all = ProcessTable.treeOrder(last.filter { once.insert($0.id).inserted }.sorted(by: FlatTree.older))
            if let place = all.firstIndex(where: { $0.row.id == row.id }) {
                var depth = all[place].depth
                for item in all[..<place].reversed() where item.depth < depth {
                    tree.setOpen(item.row.id, true, inSearch: isSearching)
                    depth = item.depth
                }
            }
        }
        reorder()
        guard rows.contains(where: { $0.id == row.id }) else { return gone }
        actions.select([row.id])
        wanted = row.id
        // #3150: the table that is there already chooses it now; one that comes with the tab asks for it.
        if frame.otherList == nil, let pick = actions.pick {
            wanted = nil
            pick(row.id)
        }
        frame.change { $0.tab = ProcessTab.processes.name }
        announce("\(row.shownName), in the tab Processes")
        return nil
    }

    /// #3441: from the small window: an app, the first, with its helpers, by number and start time. One that a search or a rule hides
    /// is left out; where that is the app itself, a line says so.
    func goToPrograms(_ ids: [ProcessIdentity]) -> String? {
        let there = ids.filter { id in !isEnded(id) && last.contains { $0.id == id } }
        guard let first = there.first else { return "it has ended" }
        if tree.isTree, !isAsking {
            let above = Dictionary(last.map { ($0.id.pid, $0) }, uniquingKeysWith: { one, _ in one })
            for id in there {
                var at = above[id.pid], seen: Set = [id.pid]
                while let parent = at.flatMap({ above[$0.parentPID] }), seen.insert(parent.id.pid).inserted {
                    tree.setOpen(parent.id, true, inSearch: isSearching)
                    at = parent
                }
            }
        }
        if let why = goToProgram(first.pid) { return why }
        guard there.count > 1, rows.contains(where: { $0.id == first }) else { return nil }
        actions.select(there.filter { id in rows.contains { $0.id == id } })
        if wanted == nil, let pickAll = actions.pickAll { pickAll(there) } else { wantedAll = there }
        return nil
    }
    private var wantedAll: [ProcessIdentity]?
    func takeWantedAll() -> [ProcessIdentity]? {
        defer { wantedAll = nil }
        return wantedAll
    }

    // MARK: hidden, show it? (#3231)

    /// The search or a rule keeps its row out of the list. One that stands there grey, above its programs, is there.
    private func isFilteredOut(_ id: ProcessIdentity) -> Bool {
        (isRuledOut(id) || found.fitting.map { !$0.contains(id) } ?? false) && !rows.contains { $0.id == id }
    }

    /// What hides it, by what is set now and not by the last answer of the reader.
    private func hiders(of row: ProcessRow) -> (rules: Set<ProcessHideRule>, search: Bool) {
        (frame.settings.hides.filter { $0.hides(row) }, search.isOn && found.fitting.map { !$0.contains(row.id) } ?? false)
    }

    private func tellHidden(_ row: ProcessRow) {
        let (rules, isSearch) = hiders(of: row), text = ProcessText.shown(search.text.trimmingCharacters(in: .whitespaces))
        let by = ProcessHideRule.allCases.filter(rules.contains).map { "\u{201C}\($0.title)\u{201D} in the View menu" }
            + (isSearch ? ["the search \u{201C}\(text.count > 40 ? String(text.prefix(39)) + "\u{2026}" : text)\u{201D}"] : [])
        frame.change { $0.tab = ProcessTab.processes.name }
        guard !by.isEmpty else { return coming = row.id }           // taken away already; the answer is on its way
        actions.say([EndNote(id: row.id, text: "\(row.shownName) (\(row.id.pid)) is hidden by \(by.joined(separator: " and "))", isRunning: true, isHidden: true)])
    }

    /// To a row that may be hidden, as from the card to the parent.
    private func go(to id: ProcessIdentity) {
        if rows.contains(where: { $0.id == id }) { actions.pick?(id) } else if let why = goToProgram(id.pid) { actions.tell(id, "Go to Process: \(why)") }
    }

    /// The program that is chosen as soon as it is no longer hidden.
    private var coming: ProcessIdentity?

    /// "Show It": only what hides this one goes.
    func showHidden(_ id: ProcessIdentity) {
        guard !isStopped, !isAsking, let row = last.last(where: { $0.id == id }) else { return }
        coming = id
        let (rules, isSearch) = hiders(of: row)
        if !rules.isEmpty {
            frame.change { $0.hides.subtract(rules) }
            hidesChanged()
        }
        if isSearch { type("") }
        goToComing()
    }

    /// After each answer about what is hidden. Where the person has hidden it again meanwhile, that stays.
    private func goToComing() {
        guard let id = coming else { return }
        guard let row = last.last(where: { $0.id == id }) else { return coming = nil }
        let (rules, isSearch) = hiders(of: row)
        guard rules.isEmpty, !isSearch else { return coming = nil }
        guard !isRuledOut(id) else { return }           // the answer is on its way
        coming = nil
        if let why = goToProgram(id.pid) { actions.tell(id, "Go to Process: \(why)") }
    }

    func turnOffRules() {
        guard !isAsking else { return }
        frame.change { $0.hides = [] }
        hidesChanged()
    }

    func setAllOpen(_ open: Bool) {
        guard !isStopped else { return }
        tree.setAllOpen(open, in: last + marks.endedRows, inSearch: isSearching)
        reorder()
    }

    /// #3196: true: the tree is another one now.
    private func takeTreeOptions() -> Bool {
        let old = tree, now = frame.settings
        var new = old
        (new.sortsChildren, new.sortsRoots, new.sumsClosed) = (now.sortsChildren, now.sortsRoots, now.sumsClosed)
        if new != old { tree = new }
        return new != old
    }

    /// #3196: at once, also while paused, with the rows of the last reading; one that runs now puts its rows in the new order.
    func treeOptionsChanged() {
        guard !isStopped, takeTreeOptions(), hasRead else { return }
        reorder()
    }

    /// A row that a rule hides is not selected any more, also while no table is there to say so.
    private func dropRuledOut() {
        guard actions.selected.contains(where: found.hidden.contains) else { return }
        let there = Set(rows.lazy.map(\.id))
        actions.select(actions.selected.filter { there.contains($0) || !found.hidden.contains($0) })
    }

    static let calm = Duration.seconds(2)
    func touch() { touched = now() }
    /// The person does nothing now that a list moving by itself would disturb.
    var isCalm: Bool { !isAsking && !frame.isPressed() && (touched.map { $0.duration(to: now()) >= Self.calm } ?? true) }

    /// Those that have started since the last reading. After a gap none: nobody knows when they came. One that the kernel only
    /// left out of the last list is older than the newest there.
    private func newcomers(in rows: [ProcessRow]) -> Set<ProcessIdentity> {
        func start(_ id: ProcessIdentity) -> (Int, Int32) { (id.startSeconds, id.startMicroseconds) }
        guard frame.settings.scrollsToNew, hasRead, !isGap, let newest = last.lazy.map({ start($0.id) }).max(by: <) else { return [] }
        let before = Set(last.lazy.map(\.id))
        return Set(rows.lazy.map(\.id).filter { !before.contains($0) && start($0) >= newest })
    }

    /// Of several the last one that has a row. One that is hidden moves nothing.
    private func goToNewest(of came: Set<ProcessIdentity>) {
        guard !came.isEmpty else { return }
        let seen = rows.lazy.filter { came.contains($0.id) && $0.fits }.map(\.id)
        if let newest = seen.max(by: { ($0.startSeconds, $0.startMicroseconds, $0.pid) < ($1.startSeconds, $1.startMicroseconds, $1.pid) }) { onNew?(newest) }
    }

    // MARK: comments and highlights (#3095)

    /// Written now, or the arguments of a program have come: the rows on screen, without another reading.
    private func notesChanged() {
        guard !isStopped else { return }
        noteLook.notes = notes?.notes ?? ProcessNotes()
        noteLook.edition += 1
        guard hasRead else { return }                       // the first reading does it
        noted = noteLook.fill(&last)
        askArguments()
        foldNew()
        reorder()
        onColours?()
        if query.isNeeded { match() }
    }

    /// Before the rows are put in order. Only what has just come is closed: a tick set now closes nothing under the person's eyes.
    private func foldNew() {
        guard notes != nil else { return }
        var there = Set<ProcessIdentity>(minimumCapacity: last.count)
        for row in last {
            // Its arguments are asked for only now: one that was there before stays as the person has it.
            if noteLook.isLate(row) {
                if folded.contains(row.id) { there.insert(row.id) }
                continue
            }
            there.insert(row.id)
            if !folded.contains(row.id), noted[row.id]?.isCollapsed == true { tree.setOpen(row.id, false) }
        }
        folded = there
    }

    /// Only of programs that have an entry with arguments, once each.
    private func askArguments() {
        guard !isStopped, notes != nil else { return }
        let paths = Dictionary(last.lazy.map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a })
        noteLook.programs = noteLook.programs.filter { paths[$0.key] == .some($0.value.path) }
        let wanted = last.compactMap { row -> ProcessIdentity? in
            guard let path = row.path, noteLook.notes.needsArguments(path), noteLook.programs[row.id] == nil else { return nil }
            noteLook.programs[row.id] = .init(path: path)
            return row.id
        }
        guard !wanted.isEmpty else { return }
        let read = readArguments
        Task { [weak self] in
            let told = await ProcessDetailWork.files { wanted.map { ($0, read($0)) } }
            guard let self, !isStopped else { return }
            for (id, answer) in told {
                noteLook.programs[id]?.isLate = false
                if let found = answer.value, !found.isCut { noteLook.programs[id]?.arguments = found.list }
            }
            notesChanged()
        }
    }

    /// Of a program without a readable path there is none; one whose arguments are still being read is passed over.
    func noteTargets(_ ids: [ProcessIdentity]) -> [NoteTarget] {
        let wanted = Set(ids)
        var once = Set<ProcessIdentity>()
        return last.compactMap { row in
            guard wanted.contains(row.id), let path = row.path, !noteLook.isLate(row), once.insert(row.id).inserted else { return nil }
            return NoteTarget(id: row.id, key: noted[row.id]?.key ?? .init(path: path), note: noted[row.id])
        }
    }
    /// #3183: also those that `noteTargets` passes over, so that it can be said why.
    func backgroundTargets(_ ids: [ProcessIdentity]) -> [BackgroundTarget] {
        let wanted = Set(ids), keys = Dictionary(noteTargets(ids).map { ($0.id, $0.key) }, uniquingKeysWith: { a, _ in a })
        var once = Set<ProcessIdentity>()
        return last.filter { wanted.contains($0.id) && once.insert($0.id).inserted }.map { BackgroundTarget(row: $0, key: keys[$0.id]) }
    }
    func hasChildren(_ id: ProcessIdentity) -> Bool { last.contains { $0.parentPID == id.pid && $0.id != id } }

    // MARK: row colours (#3091)

    private func allTraits(of id: ProcessIdentity) -> ProcessRowTraits {
        var all = traits[id] ?? []
        if marks.new[id] != nil { all.insert(ProcessRowTraits(.new)) }
        if isEnded(id) { all.insert(ProcessRowTraits(.ended)) }
        return all
    }

    /// #3543: whatever colour the row has, and also with that colour off; but new and ended rows are marked only with theirs on.
    func isBold(_ id: ProcessIdentity) -> Bool {
        let bold = frame.settings.boldKinds
        guard !bold.isEmpty else { return false }
        let all = allTraits(of: id)
        return bold.contains { all.contains(ProcessRowTraits($0)) }
    }

    func toggleBold(_ kind: ProcessRowKind) { setBold(frame.settings.boldKinds.symmetricDifference([kind])) }

    func setBold(_ new: Set<ProcessRowKind>) {
        let old = frame.settings.boldKinds
        guard new != old, !isStopped else { return }
        frame.change { $0.boldKinds = new }
        choice.coloursChanged()
        let changed = new.symmetricDifference(old)
        announce(changed.count == 1 ? changed.first.map { "\($0.name), \(new.contains($0) ? "bold" : "not bold")" } ?? "" : "No row is bold")
        onColours?()
    }

    func kind(of id: ProcessIdentity) -> ProcessRowKind? {
        let kind = ProcessRowKind.first(allTraits(of: id), off: coloursOff)
        // #3095: the person's own colour goes before all but the second of one that has just come or gone.
        return kind == .new || kind == .ended ? kind : noted[id]?.kind ?? kind
    }

    /// Its row is still there, for a second, and nothing can be done with it.
    func isEnded(_ id: ProcessIdentity) -> Bool { marks.ended[id] != nil }

    func toggleColour(_ kind: ProcessRowKind) { setColoursOff(coloursOff.symmetricDifference([kind])) }

    func setColoursOff(_ new: Set<ProcessRowKind>) {
        guard new != coloursOff, !isStopped else { return }
        let changed = new.symmetricDifference(coloursOff)
        coloursOff = new
        keepColours(new)
        choice.coloursChanged()
        if changed.count == 1, let only = changed.first {
            announce("\(only.name), \(new.contains(only) ? "off" : "on")")
        } else {
            announce(new.isEmpty ? "All colours on" : "Colours changed")
        }
        change { $0.drop(new) }
        onColours?()
    }

    /// What happened meanwhile wins: a pause, a cover, marks whose second is over, a colour switched off.
    private func takeMarks(of reading: ProcessReader.Reading) {
        traits = reading.traits
        marks = isGap ? ProcessRowMarks() : reading.marks
        isGap = refresh.isPaused || isCovered
        marks.expire(through: expired)
        marks.drop(coloursOff)
        if marks.has(round: round) { roundEnds[round] = now().advanced(by: ProcessMarkTime.now) }
        waitForMarks()
    }

    /// Paused or covered: the marks go now, no timer stays, and the next reading makes none.
    private func dropMarks() {
        isGap = true
        change { $0 = ProcessRowMarks() }
    }

    /// The rows are put in order again only when an ended one goes.
    private func change(_ body: (inout ProcessRowMarks) -> Void) {
        var new = marks
        body(&new)
        guard new != marks else { return }
        let isLess = new.ended.count != marks.ended.count
        marks = new
        if isLess { reorder() } else { onColours?() }
        waitForMarks()
    }

    private func waitForMarks() {
        guard let oldest = marks.oldest else {
            marking?.cancel()
            marking = nil
            roundEnds = [:]
            return
        }
        guard marking == nil else { return }            // it waits for an older round, and then for this one
        let time = max(roundEnds[oldest].map { now().duration(to: $0) } ?? .zero, .zero), highlighting = highlighting
        marking = Task { [weak self] in
            do { try await highlighting(time) } catch { return }
            guard !Task.isCancelled, let self else { return }
            marking = nil
            expired = max(expired, oldest)
            roundEnds[oldest] = nil
            change { $0.expire(through: oldest) }
            waitForMarks()
        }
    }

    /// #3092: an ended row keeps its graph as long as it is shown; then the history frees it.
    private func keepGraphs(of ended: Set<ProcessIdentity>) {
        guard ended != keptGraphs else { return }
        for id in ended.subtracting(keptGraphs) { history?.hold(id) }
        for id in keptGraphs.subtracting(ended) { history?.release(id, isLast: false) }
        keptGraphs = ended
    }

    // MARK: columns (#3087)

    /// What the next reading has to take: for the shown columns and for the one the rows are sorted by.
    /// #3231: and for the search and the rules.
    private var reads: ProcessReads {
        let all = needed(for: columns, sort: tree.sort).union(query.needsSigners ? .signing : [])
        return showsFlows ? all : all.subtracting(.network)
    }

    /// #3569: without the totals in the header only the graphs in the rows need the numbers of the whole Mac.
    private func needed(for columns: [ProcessColumn], sort: ProcessSort?) -> ProcessReads {
        let all = ProcessColumn.reads(columns, sort: sort)
        return frame.settings.hasHeaderTotals ? all : all.subtracting(.totals).union(ProcessColumn.reads(columns.filter { $0.spec.total == nil }, sort: nil))
    }

    /// #3569: the header is as high as it needs at once. What the last reading did not take is read now; paused it is a dash.
    func turnHeaderTotals() {
        frame.change { $0.hasHeaderTotals.toggle() }
        onWidths?()
        if !isStopped, hasRead, !refresh.isPaused, !lastReads.isSuperset(of: reads) { refreshNow() }
    }

    // MARK: the network (#3507)

    /// One of its columns is on screen.
    private var showsFlows: Bool {
        isStarted && !isStopped && !isCovered && frame.otherList == nil && columns.contains { $0.spec.reads.contains(.network) }
    }
    /// `isRead`: for the one reading that is asked for while paused.
    private func followFlows(isRead: Bool = false) {
        let isPaused = refresh.isPaused && isStarted && !isStopped && columns.contains { $0.spec.reads.contains(.network) }
        flows?.hold(ObjectIdentifier(self), showsFlows && (isRead || !refresh.isPaused), isPaused: isPaused)
    }

    /// Another tab, the cover or the pause. What the last reading did not take is read now.
    func flowsChanged() {
        followFlows()
        guard showsFlows, hasRead else { return }
        if !refresh.isPaused {
            if !lastReads.contains(.network) { refreshNow() }
        } else if markPaused() {
            reorder()
        }
    }
    /// A number that was never read says so while nothing reads.
    private func markPaused() -> Bool {
        guard refresh.isPaused, showsFlows, last.contains(where: { $0.network == .notAsked }) else { return false }
        for place in last.indices where last[place].network == .notAsked { last[place].network = .paused }
        return true
    }
    /// Since when the three totals count.
    private func flowsSince(_ column: ProcessColumn) -> String? {
        [.networkReceived, .networkSent, .networkTotal].contains(column) ? flows?.since.map(ProcessColumnSpec.countedSince) : nil
    }

    /// #3198: who finds the sessions. nil: the column stays empty.
    var sessions: ProcessSessionBook?
    var wantsSessions: Bool { !isStopped && reads.contains(.sessions) }
    private var sessionLook: ProcessSessionLook? { wantsSessions ? sessions?.last : nil }

    /// #3232: which programs are services. nil: the services are not read yet.
    var services: () -> ProcessServiceLook? = { nil }
    var wantsServices: Bool { !isStopped && reads.contains(.services) }
    private var serviceLook: ProcessServiceLook? { wantsServices ? services() : nil }

    /// #3369: the titles of the windows, and which apps take no events. nil: neither is known.
    var windowBook: ProcessWindowBook?
    var wantsTitles: Bool { !isStopped && reads.contains(.windows) }
    private var windowLook: ProcessWindowNews? { isStopped ? nil : windowBook?.look(titles: wantsTitles) }

    /// #3233: the arguments and the working folders. nil: neither is read.
    var argumentBook: ProcessArgumentBook? { didSet { argumentBook?.hear = { [weak self] in self?.windowsChanged() }; followArguments() } }
    private var showsArguments: Bool { !isStopped && !reads.isDisjoint(with: [.arguments, .folders]) }
    private func followArguments() { argumentBook?.follow(arguments: !isStopped && reads.contains(.arguments), folders: !isStopped && reads.contains(.folders)) }
    private var argumentLook: ProcessArgumentLook? { showsArguments ? argumentBook?.look : nil }
    /// Rows for those who do not show arguments.
    private func bare(_ rows: [ProcessRow]) -> [ProcessRow] {
        guard showsArguments else { return rows }
        var rows = rows
        ProcessArgumentLook.fill(nil, &rows)
        return rows
    }
    /// The pointer is on the name of this program; nil: on none.
    func point(at row: ProcessRow?) { argumentBook?.point(at: frame.settings.tipsArguments && !isStopped ? row : nil) }
    /// What stands under the tip of its name.
    func argumentTip(_ row: ProcessRow) -> String? {
        guard frame.settings.tipsArguments, !isStopped, let argumentBook else { return nil }
        return ProcessArgumentWords.tip(argumentBook.pointed(row))
    }

    /// Another reading of the windows. Seen again, the list is read at once and has it then.
    func windowsChanged() { if !isCovered { sessionsChanged() } }
    /// The colours that this Mac can give: without an answer of macOS there is no line for it in the legend.
    var kinds: [ProcessRowKind] { ProcessRowKind.allCases.filter { $0 != .notResponding || windowBook?.tellsHangs == true } }
    /// Why a column has nothing to show on this Mac.
    func whyEmpty(_ column: ProcessColumn) -> String? { column == .windowTitle && windowBook?.lacksTitles == true ? ProcessWindowList.noTitles : nil }
    /// More about a column, for its header.
    func about(_ column: ProcessColumn) -> String? {
        let all = [column.spec.about, flowsSince(column), whyEmpty(column)].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: "\n")
    }

    /// #3198: an answer has come, or the column went: the rows on screen, without another reading.
    func sessionsChanged() {
        guard !isStopped, hasRead else { return }
        let before = last
        ProcessSessionLook.fill(sessionLook, &last)
        serviceLook?.fill(&last)
        ProcessWindowNews.fill(windowLook, &last)
        ProcessArgumentLook.fill(argumentLook, &last)
        guard last != before else { return }
        traits = ProcessRowTraits.of(last)
        reorder()
        if query.isNeeded { match() }
    }

    // MARK: the names of the teams (#3402)

    private let makers: ProcessMakerStore?
    /// While the names can be seen: the number of this window in the store. Without one no file is read for it.
    private var naming: Int?
    private var wantsNames: Bool { !isStopped && (columns.contains(.signer) || query.asksNames) }

    private func followNames() {
        let isSeen = wantsNames && isStarted && !isCovered && frame.otherList == nil
        if isSeen, naming == nil {
            naming = makers?.begin { [weak self] in Task { @MainActor in self?.makersChanged() } }
        } else if !isSeen, let old = naming {
            naming = nil
            makers?.end(old)
        }
    }

    /// Without another reading: the column is new, or the window is seen again while it is paused.
    private func askNames() {
        followNames()
        guard naming != nil, hasRead, let makers else { return }
        let rows = last
        Task.detached(priority: .utility) { [weak self] in
            makers.ask(rows)
            await self?.makersChanged()
        }
    }

    /// All names that were asked for have come, or will not: the rows on screen are put in order once.
    private func makersChanged() {
        guard hasRead, wantsNames, let makers else { return }
        let before = last
        makers.fill(&last)
        if query.asksNames { match() } else if last != before { reorder() }
    }

    /// A column shown anew goes to the end.
    func setShown(_ column: ProcessColumn, _ isShown: Bool) {
        guard isShown != columns.contains(column) else { return }
        show(isShown ? columns + [column] : columns.filter { $0 != column })
    }

    /// #3090: these columns in this order, with the name first: one save and at most one reading, however many are new.
    /// One that needs what the last reading did not take is read at once. Paused it is not: the rows stay as they are, and
    /// the dash says that the value comes with the next reading. A mere move reads nothing.
    func show(_ wanted: [ProcessColumn]) {
        let new = ProcessColumn.arranged(wanted), old = columns
        guard new != old, !isStopped else { return }
        columns = new
        keepColumns(new)
        onColumns?()
        choice.columnsChanged()
        if let sorted = tree.sort?.column, old.contains(sorted), !new.contains(sorted) {
            tree.sort = nil
            reorder()
        }
        if old.contains(.session), !new.contains(.session) {
            sessions?.settle()
            sessionsChanged()
        }
        if new.contains(.signer), !old.contains(.signer) { askNames() } else { followNames() }
        let came = needed(for: new.filter { !old.contains($0) }, sort: nil)
        // #3369: the titles go with their column; they come at once when the list of windows has just read them.
        if old.contains(.windowTitle) != new.contains(.windowTitle) {
            windowBook?.follow(self, wantsTitles: wantsTitles) { [weak self] in self?.windowsChanged() }
            sessionsChanged()
        }
        if came.contains(.services) { sessionsChanged() }       // #3232: they are there already, also while it is paused
        // #3233: what a column showed goes with it.
        if ([.arguments, .folder] as [ProcessColumn]).contains(where: { old.contains($0) != new.contains($0) }) {
            followArguments()
            let before = marks
            marks.forget(arguments: !new.contains(.arguments), folders: !new.contains(.folder))
            sessionsChanged()
            if marks != before {
                reorder()
                if query.isNeeded { match() }
            }
        }
        if refresh.isPaused { flowsChanged() } else { followFlows() }       // #3507
        // #3198: what was found for a column that went is not kept.
        if !refresh.isPaused, !lastReads.isSuperset(of: came) || came.contains(.sessions) { refreshNow() }
    }

    /// `place` is the one it has afterwards. false: nothing moved; the name stays where it is, and nothing goes before it.
    @discardableResult
    func move(_ column: ProcessColumn, to place: Int) -> Bool {
        guard column != .name, place > 0, let from = columns.firstIndex(of: column), columns.indices.contains(place),
              place != from, !isStopped else { return false }
        var new = columns
        new.remove(at: from)
        new.insert(column, at: place)
        show(new)
        return true
    }

    // MARK: widths (#3230)

    func change(widths new: [String: Double], isSaved: Bool = true) {
        guard new != widths, !isStopped else { return }
        (widths, areWidthsKept) = (new, false)
        guard isSaved else { return }
        saveWidths()
        onWidths?()
        choice.columnsChanged()
    }
    func saveWidths() {
        guard !areWidthsKept else { return }
        areWidthsKept = true
        keepWidths(widths)
    }

    func sort(by new: ProcessSort?) {
        guard new != tree.sort, !isStopped else { return }
        tree.sort = new
        reorder()
    }

    // MARK: the person's clicks and keys

    func click(_ column: ProcessColumn) {
        tree.sort = .after(tree.sort, click: column)
        reorder()
    }

    func setOpen(_ id: ProcessIdentity, _ open: Bool) {
        tree.setOpen(id, open, inSearch: isSearching)
        reorder()
    }

    func type(_ text: String) {
        var new = search
        new.text = text
        change(to: new)
    }

    func toggle(_ mode: RowSearch.Mode) {
        var new = search
        new.toggle(mode)
        change(to: new)
    }

    /// Escape in the field: first the text goes, then the keys go back to the table.
    func escape() {
        if search.text.isEmpty { leaveSearch() } else { type("") }
    }

    private func change(to new: RowSearch) {
        guard new != search, !isStopped else { return }
        touch()
        let wasOn = search.isOn
        search = new
        followNames()       // #3402
        matching?.cancel()
        saying?.cancel()
        tree.searchChanged()
        guard new.isOn else {
            guard wasOn else { return }
            found = RowsFound(hidden: query.hides.isEmpty ? [] : found.hidden)      // #3231: a rule may have gone with the same button
            if hasRead, query.isNeeded { match() }          // a rule whose answer was on its way
            reorder()
            return
        }
        if hasRead { match() }                              // else the first reading does it
        let resting = resting
        saying = Task { [weak self] in
            do { try await resting(Self.rest) } catch { return }
            await self?.matching?.value
            guard !Task.isCancelled, let self, status.isOn else { return }
            announce(status.spoken)
        }
    }

    /// The rows stay as they are until the reader has the answer: matching never holds the main thread.
    /// #3231: `after`: so many signers were missing the last time. Asked again until none comes any more; the rest have the
    /// next reading. During a reading nobody is asked: its end does it.
    private func match(after: Int = .max) {
        matching?.cancel()
        let reader = reader, search = query, rows = last, ended = marks.endedRows, asks = !isCovered && !isReading
        let first = asks && search.needsSigners ? onScreen?() ?? [] : []
        matching = Task { [weak self] in
            guard let (found, signed) = await reader.find(search, in: rows, ended: ended, asksSigners: asks, first: first), !Task.isCancelled, let self else { return }
            if let signed { last = signed }
            self.found = found
            reorder()
            goToComing()
            if signed != nil, found.waiting > 0, found.waiting < after { match(after: found.waiting) }
        }
    }

    private func reorder() {
        show(tree.rows(of: last + marks.endedRows, fitting: found.fitting, hidden: found.hidden, ended: Set(marks.endedRows.lazy.map(\.id))))
    }

    private func show(_ new: [FlatRow]) {
        rows = new
        var now = RowSearchStatus()
        if search.isOn {
            let total = Set(last.map(\.id)).count
            now = RowSearchStatus(isOn: true, shown: new.lazy.filter { $0.fits && !self.isEnded($0.id) }.count, total: total,
                                  isEmpty: new.isEmpty && total > 0, problem: found.problem)
        }
        if new.isEmpty, !last.isEmpty, !found.hidden.isEmpty, found.fitting?.isEmpty != true {
            (now.isEmpty, now.isRuled, now.total) = (true, true, Set(last.lazy.map(\.id)).count)
        }
        if status != now { status = now }
        actions.take(bare(last), new)
        onChange?()
        dropRuledOut()
        actions.dropHidden { isFilteredOut($0) }
        tellList()
        actions.fillCard()
    }
}
