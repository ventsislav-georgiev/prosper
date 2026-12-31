import Foundation

/// #3406: one object beside others: what was read of it for the rows of a page.
public struct StructureColumn: Equatable, Sendable {
    /// Of the caller. The same object keeps it; a column that shows another object gets a new one.
    public let id: Int
    /// 0 to 15.
    public let group: Int
    /// One answer for each piece of the page. Nil: it could not be read.
    public let pieces: [[UInt8]?]

    public init(id: Int, group: Int, pieces: [[UInt8]?]) { (self.id, self.group, self.pieces) = (id, group, pieces) }
}

public enum StructureCompareRefusal: Error, Equatable, Sendable {
    case noColumns
    case tooManyColumns(limit: Int)
    case tooManyGroups(limit: Int)
    /// Two columns with one number.
    case sameColumnTwice
    /// Not a number, below zero, or half and more of the number itself.
    case tolerance
    case tooManyWatched(limit: Int)
    /// Bytes. The other rows are followed.
    case tooMuchKept(limit: Int)
}

/// Rows of a structure and what they hold in 1 to 64 objects.
public struct StructureCells: Equatable, Sendable {
    public static let mostColumns = 64
    public static let mostGroups = 16

    public let page: StructurePage
    public let columns: [StructureColumn]

    public init(page: StructurePage, columns: [StructureColumn]) throws(StructureCompareRefusal) {
        guard !columns.isEmpty else { throw .noColumns }
        guard columns.count <= Self.mostColumns else { throw .tooManyColumns(limit: Self.mostColumns) }
        guard columns.allSatisfy({ (0..<Self.mostGroups).contains($0.group) }) else { throw .tooManyGroups(limit: Self.mostGroups) }
        guard Set(columns.map(\.id)).count == columns.count else { throw .sameColumnTwice }
        (self.page, self.columns) = (page, columns)
    }
}

public struct StructureCompareSettings: Equatable, Sendable {
    /// How far apart the lowest and the highest of some decimals may be to count as alike. What a type loses when it
    /// stores a number is allowed for, so 1.1 and 1 are no more than 0.1 apart.
    public enum Tolerance: Equatable, Sendable {
        case none
        case apart(Double)
        /// Of the one that is further from zero: 0.01 is one in a hundred.
        case share(Double)
    }

    public enum Pointers: CaseIterable, Sendable {
        case number
        /// Zero leads nowhere, everything else somewhere.
        case leadsSomewhere
    }

    public static let usual = StructureCompareSettings()

    public let tolerance: Tolerance
    public let pointers: Pointers

    private init() { (tolerance, pointers) = (.share(0.000_001), .number) }

    public init(tolerance: Tolerance, pointers: Pointers = .number) throws(StructureCompareRefusal) {
        switch tolerance {
        case .none: break
        case .apart(let distance): guard distance.isFinite, distance >= 0 else { throw .tolerance }
        case .share(let share): guard share >= 0, share < 0.5 else { throw .tolerance }
        }
        (self.tolerance, self.pointers) = (tolerance, pointers)
    }
}

/// What one group says in one row.
public enum StructureAnswer: CaseIterable, Sendable {
    /// None of its objects could be read there, or the row has no value of its own.
    case nothing
    /// Alike within the group, one object alone too, and there is nothing to set it against: no other group has an
    /// answer, or one of them is not alike in itself.
    case alike
    case unlike
    /// Each group is alike in itself, and all are the same.
    case groupsAlike
    /// Each group is alike in itself, and they are not the same: the row a person looks for.
    case groupsDiffer
}

public enum StructureDifference: CaseIterable, Sendable { case betweenGroups, withinGroup }

/// The answers for every row and group.
public struct StructureCompared: Equatable, Sendable {
    /// Those that have a column, the lowest first.
    public let groups: [Int]
    public let rowCount: Int
    /// Row by row, in each the groups in order.
    private let answers: [StructureAnswer]
    private let between: [Int]
    private let within: [Int]

    /// Nil: stopped. That is asked before every 64 rows.
    public init?(_ cells: StructureCells, _ settings: StructureCompareSettings = .usual, isCancelled: () -> Bool = { false }) {
        var judge = StructureJudge(cells, settings)
        guard judge.run(isCancelled) else { return nil }
        (groups, rowCount, answers) = (judge.groups, cells.page.rows.count, judge.answers)
        (between, within) = (judge.between.sorted(), judge.within.sorted())
    }

    /// `.nothing` for a row or a group that is not there.
    public func answer(row: Int, group: Int) -> StructureAnswer {
        guard row >= 0, row < rowCount, let at = groups.firstIndex(of: group) else { return .nothing }
        return answers[row * groups.count + at]
    }

    /// All rows that differ in this way, by their number in the page.
    public func rows(_ difference: StructureDifference) -> [Int] {
        switch difference {
        case .betweenGroups: between
        case .withinGroup: within
        }
    }

    /// Nil: from the top. It does not start over at the end.
    public func next(after row: Int?, _ difference: StructureDifference) -> Int? {
        rows(difference).first { $0 > row ?? -1 }
    }

    /// Nil: from the end.
    public func previous(before row: Int?, _ difference: StructureDifference) -> Int? {
        rows(difference).last { $0 < row ?? rowCount }
    }
}

public extension StructureList {
    /// A shared structure of the fields in these rows of the page, as one act.
    ///
    /// Its fields lie where the rows lie from the base, those of a structure inside too. A row behind a pointer has no
    /// place there: the pointer at the top that leads to it is taken. A structure that belongs to one field stays with
    /// that field.
    @discardableResult
    mutating func addStructure(named name: String, of rows: [Int], in page: StructurePage) throws(StructureRefusal) -> StructureID {
        var fields: [StructureField] = [], known: Set<[StructureFieldID]> = []
        for row in Set(rows).sorted() where page.rows.indices.contains(row) {
            let row = page.rows[row]
            guard row.size > 0 else { continue }
            var ids = row.id.fields, field = row.field, place = row.path.offset
            if let first = row.path.pointers.first {
                guard let end = ids.firstIndex(where: { if case .pointer = self[$0]?.type { true } else { false } }),
                      let pointer = self[ids[end]] else { throw .noSuchField }
                (ids, field, place) = (Array(ids[...end]), pointer, first)
            }
            guard known.insert(ids).inserted else { continue }
            guard let offset = Int64(exactly: place) else { throw .outside }
            field.offset = offset
            if let used = field.type.structure, owner(of: used) != nil { field.type = .pointer(nil) }
            fields.append(field)
        }
        guard !fields.isEmpty else { throw .nothingChosen }
        return try addStructure(named: name, fields)
    }
}
