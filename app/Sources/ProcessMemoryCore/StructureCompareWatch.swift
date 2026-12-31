import Foundation

/// What happened to one cell since it is followed.
public struct StructureChange: Equatable, Sendable {
    /// Before the last change. Of a text only the part up to its end.
    public let before: [UInt8]
    public let times: Int
    /// The round that found the value it has now. The first reading is round 1.
    public let round: Int
}

public struct StructureWatchLimits: Equatable, Sendable {
    /// That can be asked for.
    public var rows = 10_000
    /// For all values that are kept, with what goes with each.
    public var bytes = 128 << 20

    public init() {}
}

/// #3406: what changed since. It keeps the last value of the rows in the newest round and of those asked for, and
/// nothing of any other. It reads nothing itself.
///
/// A change is one of the bytes, for a text of those up to its end: no tolerance hides one. A cell that cannot be read
/// keeps its last value, so coming back with it is no change.
public struct StructureWatch: Sendable {
    private struct Cell {
        var now: [UInt8]
        var before: [UInt8]?
        var times = 0
        var round = 0
        /// Whether it was read a second time.
        var isCompared = false
    }

    private struct Row {
        let type: StructureType
        let path: StructurePath
        var cells: [Int: Cell] = [:]
    }

    /// Of one cell, beside its two values.
    static let besides = 160

    public let limits: StructureWatchLimits
    public private(set) var asked: Set<StructureRowID> = []
    public private(set) var round = 0
    /// Why some cells of the newest round are not followed; nil when all are.
    public private(set) var shortage: StructureCompareRefusal?
    private(set) var kept = 0
    private var rows: [StructureRowID: Row] = [:]

    public init(limits: StructureWatchLimits = StructureWatchLimits()) { self.limits = limits }

    var rowCount: Int { rows.count }

    /// These rows are followed while they are off screen too. All or none.
    public mutating func ask(for more: some Sequence<StructureRowID>) throws(StructureCompareRefusal) {
        let all = asked.union(more)
        guard all.count <= limits.rows else { throw .tooManyWatched(limit: limits.rows) }
        asked = all
    }

    /// What is no longer on screen of them is forgotten with the next round.
    public mutating func stopAsking(for less: some Sequence<StructureRowID>) { asked.subtract(less) }

    /// Everything: the values, the rounds and what was asked for.
    public mutating func forget() { self = StructureWatch(limits: limits) }

    /// One round: the rows on screen, and those asked for as far as they were read. Columns that are in none of the parts
    /// are forgotten; none at all means that nothing is on screen, and the columns are not known.
    public mutating func see(_ parts: [StructureCells]) {
        round += 1
        (shortage, kept) = (nil, 0)
        let old = rows, columns = Set(parts.flatMap { $0.columns.map(\.id) })
        rows = [:]
        var places: [StructureRowID: [(part: Int, row: Int)]] = [:], shown: [StructureRowID] = []
        for part in parts.indices {
            for (at, row) in parts[part].page.rows.enumerated() where row.size > 0 {
                if places[row.id] == nil { shown.append(row.id) }
                places[row.id, default: []].append((part, at))
            }
        }
        // Those asked for come first when there is no room for all.
        for id in asked where places[id] == nil {
            guard var row = old[id] else { continue }
            if !parts.isEmpty { row.cells = row.cells.filter { columns.contains($0.key) } }
            kept += row.cells.count * Self.cost(row.type)
            rows[id] = row
        }
        for isAsked in [true, false] {
            for id in shown where asked.contains(id) == isAsked {
                var done: Set<Int> = []
                for place in places[id] ?? [] { follow(id, old[id], place.row, parts[place.part], &done) }
            }
        }
    }

    /// Nil: it did not change, or it is not followed.
    public func change(_ row: StructureRowID, column: Int) -> StructureChange? {
        guard let cell = rows[row]?.cells[column], let before = cell.before else { return nil }
        return StructureChange(before: before, times: cell.times, round: cell.round)
    }

    /// Rows of the page in which any cell changed, or in which some were read twice and none changed. A row that was
    /// read only once so far is in neither.
    public func rows(of page: StructurePage, changed: Bool) -> [Int] {
        page.rows.indices.filter { at in
            guard let cells = rows[page.rows[at].id]?.cells.values else { return false }
            let hasChange = cells.contains { $0.times > 0 }
            return changed ? hasChange : !hasChange && cells.contains(where: \.isCompared)
        }
    }

    private static func cost(_ type: StructureType) -> Int { besides + 2 * type.size }

    private mutating func follow(_ id: StructureRowID, _ old: Row?, _ at: Int, _ part: StructureCells, _ done: inout Set<Int>) {
        let shown = part.page.rows[at], type = shown.field.type
        var row = rows[id] ?? Row(type: type, path: shown.path)
        // Other bytes are looked at now: what was known says nothing about them.
        let isSame = old.map { Self.reads($0.type, as: type) && $0.path == shown.path } ?? false
        for column in part.columns where done.insert(column.id).inserted {
            let bytes = part.page.bytes(of: at, in: column.pieces), known = isSame ? old?.cells[column.id] : nil
            guard bytes != nil || known != nil else { continue }
            guard kept + Self.cost(type) <= limits.bytes else {
                shortage = .tooMuchKept(limit: limits.bytes)
                continue
            }
            kept += Self.cost(type)
            guard let bytes else { row.cells[column.id] = known; continue }
            let now = StructureText.meant(bytes, type)
            guard var cell = known else { row.cells[column.id] = Cell(now: now); continue }
            cell.isCompared = true
            if cell.now != now { (cell.before, cell.now, cell.times, cell.round) = (cell.now, now, cell.times + 1, round) }
            row.cells[column.id] = cell
        }
        rows[id] = row
    }

    /// Where a pointer leads to changes nothing about its bytes.
    private static func reads(_ a: StructureType, as b: StructureType) -> Bool {
        if case .pointer = a, case .pointer = b { return true }
        return a == b
    }
}
