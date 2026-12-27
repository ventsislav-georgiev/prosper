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

    var id: ProcessIdentity { row.id }
}

/// #3022: which rows of a reading are visible, and in which order. Pure: `rows(of:)` may run on any thread.
struct FlatTree: Equatable, Sendable {
    var sort: ProcessSort?
    private(set) var closed: Set<ProcessIdentity> = []

    mutating func setOpen(_ id: ProcessIdentity, _ open: Bool) {
        if open { closed.remove(id) } else { closed.insert(id) }
    }

    /// Also forgets the closed branches of processes that are not in this reading.
    mutating func rows(of reading: [ProcessRow]) -> [FlatRow] {
        // A process that ends while the kernel lists them can be listed twice; a row's identity must be unique.
        var ids = Set<ProcessIdentity>(minimumCapacity: reading.count)
        let rows = reading.filter { ids.insert($0.id).inserted }
        closed.formIntersection(ids)
        if let sort {
            return Self.sorted(rows, by: sort).map { FlatRow(row: $0, depth: 0, hasChildren: false, isOpen: false) }
        }
        let tree = ProcessTable.treeOrder(rows.sorted(by: Self.older))
        var result: [FlatRow] = []
        result.reserveCapacity(tree.count)
        var closedDepth = Int.max           // of the closed branch being skipped
        for (place, item) in tree.enumerated() where item.depth <= closedDepth {
            let next = place + 1
            let hasChildren = next < tree.count && tree[next].depth > item.depth
            let isOpen = hasChildren && !closed.contains(item.row.id)
            closedDepth = hasChildren && !isOpen ? item.depth : .max
            result.append(FlatRow(row: item.row, depth: item.depth, hasChildren: hasChildren, isOpen: isOpen))
        }
        return result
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
