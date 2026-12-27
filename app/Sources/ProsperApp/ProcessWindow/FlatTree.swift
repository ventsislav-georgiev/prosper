import Foundation
import StatsCore

/// #3022: the columns of the Process Inspector's table, left to right.
enum ProcessColumn: String, CaseIterable, Sendable {
    case name, pid, cpu, memory, disk, user

    var isText: Bool { self == .name || self == .user }
}

struct ProcessSort: Equatable, Sendable {
    let column: ProcessColumn
    let ascending: Bool

    /// A header click: first way, other way, back to the tree (nil). Another column starts at its first way:
    /// texts from A, numbers from the largest.
    static func after(_ now: ProcessSort?, click column: ProcessColumn) -> ProcessSort? {
        guard let now, now.column == column else { return ProcessSort(column: column, ascending: column.isText) }
        return now.ascending == column.isText ? ProcessSort(column: column, ascending: !column.isText) : nil
    }
}

/// A row as the table shows it. While sorted every row has depth 0 and no children.
struct FlatRow: Equatable, Sendable {
    let row: ProcessRow
    let depth: Int
    let hasChildren: Bool
    let isOpen: Bool
    /// false: a parent that a search shows only because a process below it fits.
    var fits = true

    var id: ProcessIdentity { row.id }
}

/// #3022: which rows of a reading are visible, and in which order. Pure: `rows(of:)` may run on any thread.
struct FlatTree: Equatable, Sendable {
    var sort: ProcessSort?
    private(set) var closed: Set<ProcessIdentity> = []

    /// Closed by the person during this search. A search starts with every branch open and leaves `closed` alone.
    private(set) var closedInSearch: Set<ProcessIdentity> = []

    mutating func setOpen(_ id: ProcessIdentity, _ open: Bool, inSearch: Bool = false) {
        switch (inSearch, open) {
        case (false, true): closed.remove(id)
        case (false, false): closed.insert(id)
        case (true, true): closedInSearch.remove(id)
        case (true, false): closedInSearch.insert(id)
        }
    }

    /// Another text, other modes, or no search any more.
    mutating func searchChanged() { closedInSearch = [] }

    /// Also forgets the closed branches of processes that are not in this reading. `fitting`: the processes a search
    /// found, nil without one. In the tree the rows above them are shown too; sorted by a column they are not.
    mutating func rows(of reading: [ProcessRow], fitting: Set<ProcessIdentity>? = nil) -> [FlatRow] {
        // A process that ends while the kernel lists them can be listed twice; a row's identity must be unique.
        var ids = Set<ProcessIdentity>(minimumCapacity: reading.count)
        let rows = reading.filter { ids.insert($0.id).inserted }
        closed.formIntersection(ids)
        closedInSearch.formIntersection(ids)
        if let sort {
            let hits = fitting.map { fitting in rows.filter { fitting.contains($0.id) } } ?? rows
            return Self.sorted(hits, by: sort).map { FlatRow(row: $0, depth: 0, hasChildren: false, isOpen: false) }
        }
        var tree = ProcessTable.treeOrder(rows.sorted(by: Self.older))
        if let fitting { tree = Self.withParents(tree, fitting) }
        let closed = fitting == nil ? closed : closedInSearch
        var result: [FlatRow] = []
        result.reserveCapacity(tree.count)
        var closedDepth = Int.max           // of the closed branch being skipped
        for (place, item) in tree.enumerated() where item.depth <= closedDepth {
            let next = place + 1
            let hasChildren = next < tree.count && tree[next].depth > item.depth
            let isOpen = hasChildren && !closed.contains(item.row.id)
            closedDepth = hasChildren && !isOpen ? item.depth : .max
            result.append(FlatRow(row: item.row, depth: item.depth, hasChildren: hasChildren, isOpen: isOpen,
                                  fits: fitting?.contains(item.row.id) ?? true))
        }
        return result
    }

    /// The rows that fit and every row above them. Read from the end, a row's parent is the next one less deep.
    private static func withParents(_ tree: [ProcessTreeRow], _ fitting: Set<ProcessIdentity>) -> [ProcessTreeRow] {
        var kept: [ProcessTreeRow] = [], below = 0      // the depth of the kept row whose parent is still to come
        for item in tree.reversed() where item.depth < below || fitting.contains(item.row.id) {
            kept.append(item)
            below = item.depth
        }
        return kept.reversed()
    }

    /// #3024, #3025: how many processes stand below `ids`, all levels, without those in `known`: the rows a person sees.
    /// So these are hidden in a closed branch or by a search. One that stands below two of `ids` counts once.
    /// `closed`: rows on the list with a closed branch of their own, which says by itself that more stands below it.
    static func hidden(below ids: Set<ProcessIdentity>, in reading: [ProcessRow], without known: Set<ProcessIdentity>,
                       closed: Set<ProcessIdentity> = []) -> Int {
        var once = Set<ProcessIdentity>(minimumCapacity: reading.count), count = 0
        var top = Int.max                   // the depth of the one of `ids` whose branch this is
        var shut = Int.max                  // the depth of the closed row below it whose branch this is
        for item in ProcessTable.treeOrder(reading.filter { once.insert($0.id).inserted }) {
            if item.depth <= top {
                top = ids.contains(item.row.id) ? item.depth : .max
                shut = .max
            } else if item.depth <= shut {
                shut = closed.contains(item.row.id) ? item.depth : .max
                if !known.contains(item.row.id) { count += 1 }
            }
        }
        return count
    }

    /// The order of rows that are otherwise equal: pid, then start time.
    private static func older(_ a: ProcessRow, _ b: ProcessRow) -> Bool {
        (a.id.pid, a.id.startSeconds, a.id.startMicroseconds) < (b.id.pid, b.id.startSeconds, b.id.startMicroseconds)
    }

    /// Rows without a value go last both ways.
    private static func sorted(_ rows: [ProcessRow], by sort: ProcessSort) -> [ProcessRow] {
        func order<Key: Comparable>(_ key: (ProcessRow) -> Key?) -> [ProcessRow] {
            rows.map { (row: $0, key: key($0)) }.sorted { a, b in
                switch (a.key, b.key) {
                case let (x?, y?) where x != y: return sort.ascending ? x < y : x > y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return older(a.row, b.row)
                }
            }.map(\.row)
        }
        // Folded once per row: a locale's own comparison for each pair costs many times more.
        func folded(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        }
        switch sort.column {
        case .name: return order { folded($0.name) }
        case .user: return order { $0.user.map(folded) }
        case .pid: return order { $0.id.pid }
        case .memory: return order { $0.numbers?.memory }
        case .cpu: return order { $0.rates.flatMap { $0.cpu.isFinite ? $0.cpu : nil } }
        case .disk: return order { $0.diskRate.flatMap { $0.isFinite ? $0 : nil } }
        }
    }
}

extension ProcessRow {
    /// Read and written together, bytes per second.
    var diskRate: Double? { rates.map { $0.diskRead + $0.diskWritten } }
}
