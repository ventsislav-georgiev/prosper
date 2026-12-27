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
    }

    private var table = ProcessTable()
    private var finder = RowFinder()
    private let source: Source?             // nil: this Mac
    /// #3088: nil: the rows come with their facts, or without.
    private let book: ProcessFactBook?
    /// #3089: nil: the rows come with their groups, or without.
    private let groups: ProcessGroupBook?
    /// #3117: nil: the numbers of the whole Mac are not read.
    private let totals: ProcessTotalsBook?

    init(source: Source? = nil, facts: (any ProcessFactReader)? = nil, coalitions: (any CoalitionReader)? = nil,
         totals: ProcessTotalsBook? = nil) {
        self.source = source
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
    }

    /// `first`: the rows on screen, whose facts are asked first. `mac`: what is read of the whole Mac besides the columns' totals.
    func read(_ tree: FlatTree, _ search: RowSearch, _ reads: ProcessReads, mac: ProcessReads = [], first: Set<ProcessIdentity> = []) async -> Reading? {
        async let ofMac = totals?.read(reads.union(mac))
        let read: [ProcessRow]?
        let reading = Perf.begin("process.read")
        if let source { read = await source(reads) } else { read = table.read(reads) }
        Perf.end("process.read", reading)
        guard var rows = read else { return nil }
        // Who belongs together is one of the facts.
        let isGrouped = groups != nil && !reads.isDisjoint(with: .groups)
        if let book { rows = await book.fill(rows, isGrouped ? reads.union(.ids) : reads, first: first) }
        if let groups { rows = await groups.fill(rows, reads) }
        let all = await ofMac ?? ProcessTotals()
        let ordering = Perf.begin("process.order")
        defer { Perf.end("process.order", ordering) }
        let found = finder.find(search, in: rows)
        var tree = tree
        let flat = tree.rows(of: rows, fitting: found.fitting)
        return Reading(reads: reads, rows: rows, found: found, flat: flat, tree: tree, totals: all)
    }

    /// A text typed between two readings. nil: another one was typed before this one's turn came.
    func find(_ search: RowSearch, in rows: [ProcessRow]) -> RowsFound? {
        Task.isCancelled ? nil : finder.find(search, in: rows)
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
    private(set) var rows: [FlatRow] = []
    private(set) var tree = FlatTree()
    /// #3117: of the reading that gave the rows.
    private(set) var totals = ProcessTotals()
    /// #3087: the shown columns, left to right in the person's order (#3090); the name is always the first.
    private(set) var columns: [ProcessColumn]
    /// The table's refresh, called after each change of `rows`; and after each change of `columns`.
    var onChange: (() -> Void)?, onColumns: (() -> Void)?
    /// #3122: all processes, after each reading; for the windows of single programs.
    var onReading: (([ProcessRow]) -> Void)?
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
    var isAsking: Bool { actions.question != nil || choice.panel != nil }

    /// Nothing of the window can be seen. Seen again, it is read at once and not at the end of the long wait.
    var isCovered = false {
        didSet {
            guard oldValue, !isCovered, !refresh.isPaused, !isReading else { return }
            run()
        }
    }

    /// Rows are hidden by a search now.
    var isSearching: Bool { found.fitting != nil }

    private var last: [ProcessRow] = []
    /// What `last` was read with.
    private var lastReads = ProcessReads()
    private var found = RowsFound()
    private var hasRead = false, isStarted = false, isStopped = false
    private var task: Task<Void, Never>?, matching: Task<Void, Never>?, saying: Task<Void, Never>?
    private var isReading = false
    /// Asked for during a reading: one more follows it, however often it was asked.
    private var isAskedAgain = false
    /// How long the last reading took, on a clock that stands still while the Mac sleeps.
    private var took = Duration.zero
    private var begun: SuspendingClock.Instant?
    private let reader: ProcessReader
    private let pause: Pause, resting: Pause
    private let keep: (ProcessInterval) -> Void, keepColumns: ([ProcessColumn]) -> Void
    private let now: () -> SuspendingClock.Instant

    /// `interval`, `columns` and `sets` as they were kept, and `keep`, `keepColumns` and `keepSets` for new ones.
    init(source: ProcessReader.Source? = nil,
         facts: (any ProcessFactReader)? = nil,
         coalitions: (any CoalitionReader)? = nil,
         totals: ProcessTotalsBook? = nil,
         signals: ProcessSignals = ProcessSignals(),
         interval: ProcessInterval = .usual,
         keep: @escaping (ProcessInterval) -> Void = { _ in },
         columns: [ProcessColumn] = ProcessColumn.usual,
         keepColumns: @escaping ([ProcessColumn]) -> Void = { _ in },
         sets: [ProcessColumnSet] = [],
         keepSets: @escaping ([ProcessColumnSet]) -> Void = { _ in },
         now: @escaping () -> SuspendingClock.Instant = { SuspendingClock.now },
         pause: @escaping Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) },
         resting: @escaping Pause = { try await Task.sleep(for: $0) },
         ending: @escaping Pause = { try await Task.sleep(for: $0) }) {
        refresh = ProcessRefreshState(interval: interval)
        actions = ProcessActions(signals: signals, pause: ending)
        choice = ProcessColumnChoice(sets: sets, keep: keepSets)
        reader = ProcessReader(source: source, facts: facts, coalitions: coalitions, totals: totals)
        self.keep = keep
        self.columns = columns
        self.keepColumns = keepColumns
        self.now = now
        self.pause = pause
        self.resting = resting
        choice.model = self
        actions.announce = { [weak self] in self?.announce($0) }
        actions.onWaited = { [weak self] in self?.refreshNow() }
    }

    deinit {
        task?.cancel()
        matching?.cancel()
        saying?.cancel()
        reader.close()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        run()
    }

    func stop() {
        isStopped = true
        for running in [task, matching, saying] { running?.cancel() }
        (task, matching, saying) = (nil, nil, nil)
        reader.close()
        (onChange, onColumns, onScreen, focusField, focusTable) = (nil, nil, nil, nil, nil)
        onReading = nil
        actions.stop()
        choice.stop()
        frame.stop()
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
            while let (tree, search, reads, mac, first) = self?.beginReading() {
                let reading = await reader.read(tree, search, reads, mac: mac, first: first)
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

    private func beginReading() -> (FlatTree, RowSearch, ProcessReads, ProcessReads, Set<ProcessIdentity>) {
        isReading = true
        begun = now()
        return (tree, search, reads, statusReads, reads.isDisjoint(with: .facts) ? [] : onScreen?() ?? [])
    }

    /// nil reading: the list could not be read; the old rows stay until the next try.
    private func endReading(_ reading: ProcessReader.Reading?, startedWith started: FlatTree, _ searched: RowSearch) -> Next {
        isReading = false
        took = begun.map { $0.duration(to: now()) } ?? .zero
        if let reading {
            last = reading.rows
            lastReads = reading.reads
            totals = reading.totals
            if !isCovered { frame.numbers.take(totals) }
            frame.numbers.take(processes: Set(last.lazy.map(\.id)).count)
            hasRead = true
            onReading?(last)
            if search != searched, search.isOn {
                match()                                     // typed during the reading: these rows, the new text
            } else {
                matching?.cancel()                          // it would bring older rows' answer
                found = search == searched ? reading.found : RowsFound()
                if tree == started, search == searched {
                    tree = reading.tree
                    show(reading.flat)
                } else {
                    reorder()                               // a click came during the reading
                }
            }
        }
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
    private var statusReads: ProcessReads { isCovered || !frame.settings.showsStatusBar ? [] : [.cpuTotal, .memoryTotal] }

    // MARK: columns (#3087)

    /// What the next reading has to take: for the shown columns and for the one the rows are sorted by.
    private var reads: ProcessReads { ProcessColumn.reads(columns, sort: tree.sort) }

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
        let came = ProcessColumn.reads(new.filter { !old.contains($0) }, sort: nil)
        if !refresh.isPaused, !lastReads.isSuperset(of: came) { refreshNow() }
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
        if search.text.isEmpty { focusTable?(false) } else { type("") }
    }

    private func change(to new: RowSearch) {
        guard new != search, !isStopped else { return }
        let wasOn = search.isOn
        search = new
        matching?.cancel()
        saying?.cancel()
        tree.searchChanged()
        guard new.isOn else {
            guard wasOn else { return }
            found = RowsFound()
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
    private func match() {
        matching?.cancel()
        let reader = reader, search = search, rows = last
        matching = Task { [weak self] in
            guard let found = await reader.find(search, in: rows), !Task.isCancelled else { return }
            self?.found = found
            self?.reorder()
        }
    }

    private func reorder() { show(tree.rows(of: last, fitting: found.fitting)) }

    private func show(_ new: [FlatRow]) {
        rows = new
        var now = RowSearchStatus()
        if search.isOn {
            let total = Set(last.map(\.id)).count
            now = RowSearchStatus(isOn: true, shown: new.lazy.filter(\.fits).count, total: total,
                                  isEmpty: new.isEmpty && total > 0, problem: found.problem)
        }
        if status != now { status = now }
        actions.take(last, new)
        onChange?()
        actions.fillCard()
    }
}
