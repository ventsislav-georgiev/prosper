import Foundation
import StatsCore

/// Reads the processes and puts the rows in order, both off the main thread.
actor ProcessReader {
    typealias Source = @Sendable () async -> [ProcessRow]?
    struct Reading: Sendable {
        let rows: [ProcessRow]
        let flat: [FlatRow]
        let tree: FlatTree
    }

    private var table = ProcessTable()
    private let source: Source?             // nil: this Mac

    init(source: Source? = nil) { self.source = source }

    func read(_ tree: FlatTree) async -> Reading? {
        let read: [ProcessRow]?
        if let source { read = await source() } else { read = table.read() }
        guard let rows = read else { return nil }
        var tree = tree
        let flat = tree.rows(of: rows)
        return Reading(rows: rows, flat: flat, tree: tree)
    }
}

/// #3022: the rows of the Process Inspector's window, read again and again from `start` to `stop`. One window has
/// one model; a stopped model is not started again. A reading ends before the wait for the next one begins, so a
/// slow one delays the next and two never run together.
@MainActor
final class ProcessInspectorModel {
    typealias Pause = @Sendable (Duration) async throws -> Void
    static let interval = Duration.seconds(2), coveredInterval = Duration.seconds(5)

    private(set) var rows: [FlatRow] = []
    private(set) var tree = FlatTree()
    /// The table's refresh, called after each change of `rows`.
    var onChange: (() -> Void)?

    /// Nothing of the window can be seen. Seen again, it is read at once and not at the end of the long wait.
    var isCovered = false {
        didSet {
            guard oldValue, !isCovered, task != nil, !isReading else { return }
            task?.cancel()
            run()
        }
    }

    private var last: [ProcessRow] = []
    private var task: Task<Void, Never>?
    private var isReading = false
    private let reader: ProcessReader
    private let pause: Pause

    init(source: ProcessReader.Source? = nil,
         pause: @escaping Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) }) {
        reader = ProcessReader(source: source)
        self.pause = pause
    }

    deinit { task?.cancel() }

    func start() {
        guard task == nil else { return }
        run()
    }

    func stop() {
        task?.cancel()
        task = nil
        onChange = nil
        rows = []
        last = []
    }

    private func run() {
        let reader = reader, pause = pause
        task = Task { [weak self] in
            while let tree = self?.beginReading() {
                let reading = await reader.read(tree)
                if Task.isCancelled { return }              // closed meanwhile: the reading is dropped
                guard let wait = self?.endReading(reading, startedWith: tree) else { return }
                do { try await pause(wait) } catch { return }
                if Task.isCancelled { return }
            }
        }
    }

    private func beginReading() -> FlatTree {
        isReading = true
        return tree
    }

    /// nil reading: the list could not be read; the old rows stay until the next try.
    private func endReading(_ reading: ProcessReader.Reading?, startedWith started: FlatTree) -> Duration {
        isReading = false
        if let reading {
            last = reading.rows
            if tree == started {
                tree = reading.tree
                rows = reading.flat
                onChange?()
            } else {
                reorder()                                   // a click came during the reading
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
        tree.setOpen(id, open)
        reorder()
    }

    private func reorder() {
        rows = tree.rows(of: last)
        onChange?()
    }
}
