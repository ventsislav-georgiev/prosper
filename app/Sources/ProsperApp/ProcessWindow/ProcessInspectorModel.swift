import AppKit
import Combine
import StatsCore

/// Reads the processes, searches them and puts the rows in order, all off the main thread.
actor ProcessReader {
    typealias Source = @Sendable () async -> [ProcessRow]?
    struct Reading: Sendable {
        let rows: [ProcessRow]
        let found: RowsFound
        let flat: [FlatRow]
        let tree: FlatTree
    }

    private var table = ProcessTable()
    private var finder = RowFinder()
    private let source: Source?             // nil: this Mac

    init(source: Source? = nil) { self.source = source }

    func read(_ tree: FlatTree, _ search: RowSearch) async -> Reading? {
        let read: [ProcessRow]?
        if let source { read = await source() } else { read = table.read() }
        guard let rows = read else { return nil }
        let found = finder.find(search, in: rows)
        var tree = tree
        let flat = tree.rows(of: rows, fitting: found.fitting)
        return Reading(rows: rows, found: found, flat: flat, tree: tree)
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
@MainActor
final class ProcessInspectorModel: ObservableObject {
    typealias Pause = @Sendable (Duration) async throws -> Void
    static let interval = Duration.seconds(2), coveredInterval = Duration.seconds(5)
    /// VoiceOver hears the count once the typing rests this long.
    static let rest = Duration.milliseconds(700)

    @Published private(set) var search = RowSearch()
    @Published private(set) var status = RowSearchStatus()
    private(set) var rows: [FlatRow] = []
    private(set) var tree = FlatTree()
    /// The table's refresh, called after each change of `rows`.
    var onChange: (() -> Void)?
    /// Give the keys to the search field, or to the table; the views set them. `pick`: with nothing selected, select a row.
    var focusField: (() -> Void)?, focusTable: ((_ pick: Bool) -> Void)?
    var announce: (String) -> Void = { text in
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
    }

    /// #3024: End, Force End and the details of the selected rows.
    let actions: ProcessActions

    /// Nothing of the window can be seen. Seen again, it is read at once and not at the end of the long wait.
    var isCovered = false {
        didSet {
            guard oldValue, !isCovered, task != nil, !isReading else { return }
            task?.cancel()
            run()
        }
    }

    /// Rows are hidden by a search now.
    var isSearching: Bool { found.fitting != nil }

    private var last: [ProcessRow] = []
    private var found = RowsFound()
    private var hasRead = false, isStopped = false
    private var task: Task<Void, Never>?, matching: Task<Void, Never>?, saying: Task<Void, Never>?
    private var isReading = false
    private let reader: ProcessReader
    private let pause: Pause, resting: Pause

    init(source: ProcessReader.Source? = nil,
         signals: ProcessSignals = ProcessSignals(),
         pause: @escaping Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) },
         resting: @escaping Pause = { try await Task.sleep(for: $0) },
         ending: @escaping Pause = { try await Task.sleep(for: $0) }) {
        actions = ProcessActions(signals: signals, pause: ending)
        reader = ProcessReader(source: source)
        self.pause = pause
        self.resting = resting
        actions.announce = { [weak self] in self?.announce($0) }
    }

    deinit {
        task?.cancel()
        matching?.cancel()
        saying?.cancel()
    }

    func start() {
        guard task == nil else { return }
        run()
    }

    func stop() {
        isStopped = true
        for running in [task, matching, saying] { running?.cancel() }
        (task, matching, saying) = (nil, nil, nil)
        (onChange, focusField, focusTable) = (nil, nil, nil)
        actions.stop()
        search = RowSearch()
        status = RowSearchStatus()
        found = RowsFound()
        rows = []
        last = []
    }

    private func run() {
        let reader = reader, pause = pause
        task = Task { [weak self] in
            while let (tree, search) = self?.beginReading() {
                let reading = await reader.read(tree, search)
                if Task.isCancelled { return }              // closed meanwhile: the reading is dropped
                guard let wait = self?.endReading(reading, startedWith: tree, search) else { return }
                do { try await pause(wait) } catch { return }
                if Task.isCancelled { return }
            }
        }
    }

    private func beginReading() -> (FlatTree, RowSearch) {
        isReading = true
        return (tree, search)
    }

    /// nil reading: the list could not be read; the old rows stay until the next try.
    private func endReading(_ reading: ProcessReader.Reading?, startedWith started: FlatTree, _ searched: RowSearch) -> Duration {
        isReading = false
        if let reading {
            last = reading.rows
            hasRead = true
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
        return isCovered ? Self.coveredInterval : Self.interval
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
