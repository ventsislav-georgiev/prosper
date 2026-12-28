import Foundation
import StatsCore

struct ProcessSort: Equatable, Sendable {
    let column: ProcessColumn
    let ascending: Bool

    /// A header click: first way, other way, back to the tree (nil). Another column starts at its first way:
    /// texts from A, numbers from the largest.
    static func after(_ now: ProcessSort?, click column: ProcessColumn) -> ProcessSort? {
        let isText = column.spec.isText
        guard let now, now.column == column else { return ProcessSort(column: column, ascending: isText) }
        return now.ascending == isText ? ProcessSort(column: column, ascending: !isText) : nil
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
    /// #3124: a parent that a rule of the View menu hides, shown only because of a program below it.
    var isRuled = false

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

    /// #3124: every branch at once. launchd and the kernel stay open: nearly everything stands below them, and the list would be one row.
    mutating func setAllOpen(_ open: Bool, in reading: [ProcessRow], inSearch: Bool = false) {
        var all = Set<ProcessIdentity>(), once = Set<ProcessIdentity>(minimumCapacity: reading.count)
        if !open {
            let tree = ProcessTable.treeOrder(reading.filter { once.insert($0.id).inserted })
            for (item, next) in zip(tree, tree.dropFirst()) where next.depth > item.depth && item.row.id.pid > 1 { all.insert(item.row.id) }
        }
        if inSearch { closedInSearch = all } else { closed = all }
    }

    /// Another text, other modes, or no search any more.
    mutating func searchChanged() { closedInSearch = [] }

    /// Also forgets the closed branches of processes that are not in this reading. `fitting`: the processes a search
    /// found, nil without one. In the tree the rows above them are shown too; sorted by a column they are not. #3124: so it is
    /// with `hidden`, what the rules of the View menu hide; they open no branch that the person closed.
    mutating func rows(of reading: [ProcessRow], fitting: Set<ProcessIdentity>? = nil, hidden: Set<ProcessIdentity> = []) -> [FlatRow] {
        // A process that ends while the kernel lists them can be listed twice; a row's identity must be unique.
        var ids = Set<ProcessIdentity>(minimumCapacity: reading.count)
        let rows = reading.filter { ids.insert($0.id).inserted }
        closed.formIntersection(ids)
        closedInSearch.formIntersection(ids)
        let allowed = hidden.isEmpty ? fitting : (fitting ?? ids).subtracting(hidden)
        if let sort {
            let hits = allowed.map { allowed in rows.filter { allowed.contains($0.id) } } ?? rows
            return sort.column.spec.sorted(hits, sort.ascending).map { FlatRow(row: $0, depth: 0, hasChildren: false, isOpen: false) }
        }
        var tree = ProcessTable.treeOrder(rows.sorted(by: Self.older))
        if let allowed { tree = Self.withParents(tree, allowed) }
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
                                  fits: allowed?.contains(item.row.id) ?? true, isRuled: hidden.contains(item.row.id)))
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

    /// #3093: `ids` and every process below them, hidden or not, a parent always before its children. launchd's own branch
    /// is never taken: what stands there only lost its parent.
    static func branch(of ids: Set<ProcessIdentity>, in reading: [ProcessRow]) -> [ProcessRow] {
        var once = Set<ProcessIdentity>(minimumCapacity: reading.count), result: [ProcessRow] = []
        var top = Int.max                   // the depth of the one of `ids` whose branch this is
        var launchd = Int.max               // its depth while its branch is skipped
        for item in ProcessTable.treeOrder(reading.filter { once.insert($0.id).inserted }.sorted(by: older)) where item.depth <= launchd {
            launchd = .max
            if item.depth <= top {
                guard ids.contains(item.row.id), item.row.id.pid > 1 else {
                    top = .max
                    continue
                }
                top = item.depth
            } else if item.row.id.pid <= 1 {
                launchd = item.depth
            }
            result.append(item.row)
        }
        return result
    }

    /// The order of rows that are otherwise equal: pid, then start time.
    static func older(_ a: ProcessRow, _ b: ProcessRow) -> Bool {
        (a.id.pid, a.id.startSeconds, a.id.startMicroseconds) < (b.id.pid, b.id.startSeconds, b.id.startMicroseconds)
    }
}

extension ProcessRow {
    /// Read and written together, bytes per second.
    var diskRate: Double? { rates.map { $0.diskRead + $0.diskWritten } }
}
