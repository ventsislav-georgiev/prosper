import Foundation

/// #3512: the processor's numbers that are looked at, and the address that was used, in the order of equally good answers.
public enum GroupCompareNumber: Int, CaseIterable, Sendable {
    case x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15
    case x16, x17, x18, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30
    case sp, address
}

public enum GroupCompareGroup: CaseIterable, Sendable { case one, two }

/// One address that an instruction touched, and the processor's numbers at that moment.
public struct GroupCompareRecord: Equatable, Sendable {
    /// Nil: not marked.
    public var group: GroupCompareGroup?
    /// By the raw value of the number.
    private let values: [UInt64?]

    /// `number` is asked once for X0 to X30 and SP. Nil: it was not read.
    public init(address: UInt64, group: GroupCompareGroup? = nil, number: (GroupCompareNumber) -> UInt64?) {
        self.group = group
        values = GroupCompareNumber.allCases.map { $0 == .address ? address : number($0) }
    }

    public subscript(number: GroupCompareNumber) -> UInt64? { values[number.rawValue] }
}

public enum GroupCompareRefusal: Error, Equatable, Sendable {
    case tooManyRecords(limit: Int)
    case nothingMarked
    /// Every record is in this group.
    case onlyGroup(GroupCompareGroup)
    /// The readable ranges are not sorted, or two of them overlap.
    case ranges
}

/// The value that most records of one group share.
public struct GroupCompareSide: Equatable, Sendable {
    /// Of several that are equally common: the one fewer of the other group have, then the lowest.
    public let value: UInt64
    /// So many of the group have it, of so many in which the number was read.
    public let count: Int, read: Int
    /// The same for the other group.
    public let others: Int, othersRead: Int
}

/// What a number looks like in all records in which it was read. No more than that is known.
public enum GroupCompareKind: CaseIterable, Sendable {
    /// Below 65,536.
    case small
    /// An address inside one of the readable ranges. This goes before `small`.
    case readable
}

/// Why a number does not tell the groups apart.
public enum GroupCompareNothing: CaseIterable, Sendable {
    /// Not read in any record of one of the groups.
    case notRead
    case same
    /// No two records have the same.
    case unlike
    /// Some records share a value, but it is no more common in one group than in the other.
    case even
}

/// Addresses to open in the structure compare, as `StructureWaySearch` takes them. Each is there once in a group.
public struct GroupCompareColumns: Equatable, Sendable {
    /// First those of group 1, then those of group 2, the lowest first in each.
    public let addresses: [UInt64]
    /// One for each address: 0 for group 1, 1 for group 2, as the structure window numbers them.
    public let groups: [Int]
    /// How many are taken of each group, and how many there are of both.
    public let first: Int, second: Int, there: Int

    /// Where there are more than the structure compare takes, each group gets half, and what one does not need the other.
    init(_ one: [UInt64], _ two: [UInt64]) {
        let most = StructureCells.mostColumns
        first = min(one.count, max(most / 2, most - two.count))
        second = min(two.count, most - first)
        there = one.count + two.count
        addresses = Array(one.prefix(first) + two.prefix(second))
        groups = Array(repeating: 0, count: first) + Array(repeating: 1, count: second)
    }
}

/// What one number says about the two groups.
public struct GroupCompareAnswer: Equatable, Sendable {
    public let number: GroupCompareNumber
    /// Nil: it was not read in any record of that group.
    public let first: GroupCompareSide?, second: GroupCompareSide?
    /// So many records were compared, and in so many of them the number was read.
    public let records: Int, read: Int
    /// Nil: nothing can be said.
    public let kind: GroupCompareKind?
    /// Only where the number is a readable address in every compared record.
    public let columns: GroupCompareColumns?
    /// Nil: it tells the groups apart, more or less.
    public let nothing: GroupCompareNothing?
    /// How well it does: a share of one group less the share of the other, as `apart` of `whole`. Both are products of
    /// two counts of records, so two of them multiplied stay far below the end of Int.
    fileprivate let apart: Int, whole: Int

    public subscript(group: GroupCompareGroup) -> GroupCompareSide? { group == .one ? first : second }

    fileprivate func isBefore(_ other: GroupCompareAnswer) -> Bool {
        let mine = apart * other.whole, its = other.apart * whole
        if mine != its { return mine > its }
        return read == other.read ? number.rawValue < other.number.rawValue : read > other.read
    }
}

/// Which numbers tell two groups of records apart, the best first. All 33 are there.
public struct GroupCompared: Equatable, Sendable {
    public static let mostRecords = 10_000

    /// Records in each group. Those that were left out are in none.
    public let first: Int, second: Int
    public let answers: [GroupCompareAnswer]

    /// With one group marked, the records without a mark are the other one.
    ///
    /// `readable` is sorted and does not overlap; without it nothing is said about addresses. Nil: stopped. That is
    /// asked before each number.
    public init?(_ records: [GroupCompareRecord], readable: [Range<UInt64>] = [],
                 isCancelled: () -> Bool = { false }) throws(GroupCompareRefusal) {
        guard records.count <= Self.mostRecords else { throw .tooManyRecords(limit: Self.mostRecords) }
        guard zip(readable, readable.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else { throw .ranges }
        var one: [GroupCompareRecord] = [], two = one, rest = one
        for record in records {
            switch record.group {
            case .one: one.append(record)
            case .two: two.append(record)
            case nil: rest.append(record)
            }
        }
        if one.isEmpty, two.isEmpty { throw .nothingMarked }
        if one.isEmpty { one = rest } else if two.isEmpty { two = rest }
        if one.isEmpty { throw .onlyGroup(.two) }
        if two.isEmpty { throw .onlyGroup(.one) }
        var answers: [GroupCompareAnswer] = []
        for number in GroupCompareNumber.allCases {
            if isCancelled() { return nil }
            let tally = GroupCompareTally(one.compactMap { $0[number] }, two.compactMap { $0[number] }, readable)
            answers.append(tally.answer(number, records: one.count + two.count))
        }
        (first, second) = (one.count, two.count)
        self.answers = answers.sorted { $0.isBefore($1) }
    }
}

/// The values of one number, counted: both groups are sorted and then walked side by side once.
private struct GroupCompareTally {
    private struct Most { var value: UInt64 = 0, count = 0, others = 0 }

    private let read: (one: Int, two: Int)
    private var most = (one: Most(), two: Most())
    private var different: (one: [UInt64], two: [UInt64]) = ([], [])
    private var values = 0, isSmall = true, isReadable = true

    init(_ one: [UInt64], _ two: [UInt64], _ readable: [Range<UInt64>]) {
        read = (one.count, two.count)
        let one = one.sorted(), two = two.sorted()
        var a = 0, b = 0
        while a < one.count || b < two.count {
            let value = a == one.count ? two[b] : b == two.count ? one[a] : min(one[a], two[b])
            let fromA = a, fromB = b
            while a < one.count, one[a] == value { a += 1 }
            while b < two.count, two[b] == value { b += 1 }
            add(value, a - fromA, b - fromB, readable)
        }
    }

    private mutating func add(_ value: UInt64, _ inOne: Int, _ inTwo: Int, _ readable: [Range<UInt64>]) {
        values += 1
        if inOne > 0 { different.one.append(value) }
        if inTwo > 0 { different.two.append(value) }
        Self.take(&most.one, value, inOne, others: inTwo)
        Self.take(&most.two, value, inTwo, others: inOne)
        if value >= 65_536 { isSmall = false }
        if isReadable { isReadable = Self.isInside(value, readable) }
    }

    /// The values come in order, so the lowest stays.
    private static func take(_ most: inout Most, _ value: UInt64, _ count: Int, others: Int) {
        if count > most.count || count == most.count && others < most.others { most = Most(value: value, count: count, others: others) }
    }

    private static func isInside(_ value: UInt64, _ ranges: [Range<UInt64>]) -> Bool {
        var low = 0, high = ranges.count
        while low < high {
            let middle = low + (high - low) / 2
            if ranges[middle].upperBound <= value { low = middle + 1 } else { high = middle }
        }
        return low < ranges.count && ranges[low].contains(value)
    }

    func answer(_ number: GroupCompareNumber, records: Int) -> GroupCompareAnswer {
        let all = read.one + read.two, apart = self.apart
        let nothing: GroupCompareNothing? = read.one == 0 || read.two == 0 ? .notRead : values == 1 ? .same
            : apart > 0 ? nil : values == all ? .unlike : .even
        return GroupCompareAnswer(
            number: number, first: Self.side(most.one, read.one, read.two), second: Self.side(most.two, read.two, read.one),
            records: records, read: all, kind: all == 0 ? nil : isReadable ? .readable : isSmall ? .small : nil,
            columns: isReadable && all == records ? GroupCompareColumns(different.one, different.two) : nil,
            nothing: nothing, apart: apart, whole: max(1, read.one * read.two))
    }

    /// The better of both directions. A value that one record has alone is shared by nobody: any address would look
    /// like a perfect answer then. It counts only where each group is one record.
    private var apart: Int {
        let isPair = read.one == 1 && read.two == 1
        let one = most.one.count > 1 || isPair ? most.one.count * read.two - most.one.others * read.one : 0
        let two = most.two.count > 1 || isPair ? most.two.count * read.one - most.two.others * read.two : 0
        return max(0, one, two)
    }

    private static func side(_ most: Most, _ read: Int, _ othersRead: Int) -> GroupCompareSide? {
        read == 0 ? nil : GroupCompareSide(value: most.value, count: most.count, read: read, others: most.others, othersRead: othersRead)
    }
}

extension GroupCompareRecord: SizesOnly { public var sizes: String { "\(values.count { $0 != nil }) numbers" } }
extension GroupCompareSide: SizesOnly { public var sizes: String { "\(count) of \(read), others \(others) of \(othersRead)" } }
extension GroupCompareColumns: SizesOnly { public var sizes: String { "\(first) and \(second) of \(there)" } }
extension GroupCompareAnswer: SizesOnly { public var sizes: String { "read in \(read) of \(records)" } }
extension GroupCompared: SizesOnly { public var sizes: String { "\(first) and \(second) records, \(answers.count) answers" } }
