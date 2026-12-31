import Foundation

/// The loop behind `StructureCompared`. It goes piece by piece: the bytes of that piece of all columns are put side by
/// side once, and cells with the same bytes are never looked at closer.
struct StructureJudge {
    /// What one group holds in one row.
    private struct Group {
        var first: UnsafeRawPointer?
        var isMixed = false
        /// Decimals only.
        var spread = Spread()
    }

    /// The numbers of some decimals, as far as "alike" needs them.
    private struct Spread {
        var low = Double.infinity, high = -Double.infinity
        var hasNumber = false, hasNoNumber = false

        mutating func add(_ value: Double) {
            if value.isNaN { hasNoNumber = true; return }
            hasNumber = true
            if value < low { low = value }
            if value > high { high = value }
        }

        mutating func add(_ other: Spread) {
            if other.hasNoNumber { hasNoNumber = true }
            if other.hasNumber { add(other.low); add(other.high) }
        }
    }

    private enum Rule { case bytes, text, wideText, leads, float, double }

    private static let block = 64

    let groups: [Int]
    private(set) var answers: [StructureAnswer]
    private(set) var between: [Int] = []
    private(set) var within: [Int] = []
    private let cells: StructureCells
    private let settings: StructureCompareSettings
    /// Group by group.
    private let columns: [StructureColumn]
    /// The columns of each group.
    private let ranges: [Range<Int>]
    /// Bytes there are of the piece in each column; -1 when it was not read.
    private var have: [Int]
    private var found: [Group]

    init(_ cells: StructureCells, _ settings: StructureCompareSettings) {
        (self.cells, self.settings) = (cells, settings)
        let groups = Set(cells.columns.map(\.group)).sorted()
        var columns: [StructureColumn] = [], ranges: [Range<Int>] = []
        for group in groups {
            let start = columns.count
            columns += cells.columns.filter { $0.group == group }
            ranges.append(start..<columns.count)
        }
        (self.groups, self.columns, self.ranges) = (groups, columns, ranges)
        answers = Array(repeating: .nothing, count: cells.page.rows.count * groups.count)
        have = Array(repeating: -1, count: columns.count)
        found = Array(repeating: Group(), count: groups.count)
    }

    /// False: stopped.
    mutating func run(_ isCancelled: () -> Bool) -> Bool {
        let page = cells.page
        var rows: [[Int]] = Array(repeating: [], count: page.pieces.count)
        for row in page.spots.indices { if let spot = page.spots[row] { rows[spot.piece].append(row) } }
        let longest = page.pieces.map(\.size).max() ?? 0
        let room = UnsafeMutableRawPointer.allocate(byteCount: max(1, longest * columns.count), alignment: 16)
        defer { room.deallocate() }
        var judged = 0
        for piece in page.pieces.indices {
            let stride = page.pieces[piece].size
            fill(room, piece, stride)
            for row in rows[piece] {
                if judged % Self.block == 0, isCancelled() { return false }
                judged += 1
                guard let spot = page.spots[row] else { continue }
                judge(row, room + spot.at, stride, end: spot.at + page.rows[row].size, page.rows[row].field.type)
            }
        }
        return true
    }

    private mutating func fill(_ room: UnsafeMutableRawPointer, _ piece: Int, _ stride: Int) {
        for column in columns.indices {
            have[column] = -1
            // The same as `StructurePage.bytes`: answers for another page are none.
            guard columns[column].pieces.count == cells.page.pieces.count, let bytes = columns[column].pieces[piece] else { continue }
            let count = min(bytes.count, stride)
            have[column] = count
            bytes.withUnsafeBytes { from in
                if let start = from.baseAddress, count > 0 { memcpy(room + column * stride, start, count) }
            }
        }
    }

    /// `start` is the cell in the first column, `end` where it ends in the piece.
    private mutating func judge(_ row: Int, _ start: UnsafeMutableRawPointer, _ stride: Int, end: Int, _ type: StructureType) {
        let rule = self.rule(type), size = type.size, isDecimal = rule == .float || rule == .double
        var known = 0, isAnyMixed = false
        for group in ranges.indices {
            var one = Group()
            for column in ranges[group] {
                if have[column] < end { continue }
                let cell = UnsafeRawPointer(start + column * stride)
                guard let first = one.first else {
                    one.first = cell
                    if isDecimal { one.spread.add(number(cell, rule)) }
                    continue
                }
                if memcmp(first, cell, size) == 0 { continue }
                if isDecimal { one.spread.add(number(cell, rule)) }
                // More objects never bring a group together again.
                if !(isDecimal ? isAlike(one.spread, rule) : isSame(first, cell, size, rule)) {
                    one.isMixed = true
                    break
                }
            }
            if one.first != nil { known += 1 }
            if one.isMixed { isAnyMixed = true }
            found[group] = one
        }
        guard known > 0 else { return }
        let isSet = known > 1 && !isAnyMixed, isAllSame = isSet && isOneValue(size, rule)
        if isAnyMixed { within.append(row) } else if isSet, !isAllSame { between.append(row) }
        for group in found.indices where found[group].first != nil {
            answers[row * groups.count + group] = found[group].isMixed ? .unlike : !isSet ? .alike : isAllSame ? .groupsAlike : .groupsDiffer
        }
    }

    /// Over groups that are each alike in themselves.
    private func isOneValue(_ size: Int, _ rule: Rule) -> Bool {
        if rule == .float || rule == .double {
            var all = Spread()
            for group in found { all.add(group.spread) }
            return isAlike(all, rule)
        }
        var first: UnsafeRawPointer?
        for group in found {
            guard let cell = group.first else { continue }
            guard let one = first else { first = cell; continue }
            if !isSame(one, cell, size, rule) { return false }
        }
        return true
    }

    private func rule(_ type: StructureType) -> Rule {
        switch type {
        case .value(.float): .float
        case .value(.double): .double
        // Whole numbers of one type are the same number only with the same bytes.
        case .value, .bytes, .inner: .bytes
        case .pointer: settings.pointers == .number ? .bytes : .leads
        case .text: .text
        case .wideText: .wideText
        }
    }

    private func number(_ cell: UnsafeRawPointer, _ rule: Rule) -> Double {
        rule == .float ? Double(cell.loadUnaligned(as: Float.self)) : cell.loadUnaligned(as: Double.self)
    }

    private func isSame(_ a: UnsafeRawPointer, _ b: UnsafeRawPointer, _ size: Int, _ rule: Rule) -> Bool {
        switch rule {
        case .bytes, .float, .double:
            return memcmp(a, b, size) == 0
        case .leads:
            return (a.loadUnaligned(as: UInt64.self) == 0) == (b.loadUnaligned(as: UInt64.self) == 0)
        case .text:
            let length = StructureText.length(a, size, isWide: false)
            return length == StructureText.length(b, size, isWide: false) && memcmp(a, b, length) == 0
        case .wideText:
            let length = StructureText.length(a, size, isWide: true)
            return length == StructureText.length(b, size, isWide: true) && memcmp(a, b, length) == 0
        }
    }

    private func isAlike(_ spread: Spread, _ rule: Rule) -> Bool {
        guard spread.hasNumber else { return true }
        guard !spread.hasNoNumber else { return false }
        let low = spread.low, high = spread.high
        // 0 and -0, and an infinity with itself.
        if low == high { return true }
        let distance = high - low
        guard distance.isFinite else { return false }
        let furthest = max(abs(low), abs(high))
        let reach: Double = switch settings.tolerance {
        case .none: 0
        case .apart(let most): most
        case .share(let share): furthest * share
        }
        // Each number may be half a step of its type away from the one that was meant. Where a step is longer than the
        // tolerance, that would swallow a real difference: so never more than a tenth of it.
        let step = rule == .float ? Double(Float(furthest).ulp) : furthest.ulp
        return distance <= reach + min(step, reach / 10)
    }
}

enum StructureText {
    /// Bytes before the zero that ends the text; all of them when none does.
    static func length(_ start: UnsafeRawPointer, _ size: Int, isWide: Bool) -> Int {
        var from = 0
        // A zero byte ends a wide text only when it is the first of a pair of them.
        while from < size, let zero = memchr(start + from, 0, size - from) {
            let at = start.distance(to: UnsafeRawPointer(zero))
            if !isWide { return at }
            let pair = at - at % 2
            guard pair + 1 < size else { return size }
            if start.load(fromByteOffset: pair, as: UInt8.self) == 0, start.load(fromByteOffset: pair + 1, as: UInt8.self) == 0 { return pair }
            from = pair + 2
        }
        return size
    }

    /// Without what lies behind the end of a text. All other types mean every byte.
    static func meant(_ bytes: [UInt8], _ type: StructureType) -> [UInt8] {
        let isWide: Bool
        switch type {
        case .text: isWide = false
        case .wideText: isWide = true
        case .value, .pointer, .bytes, .inner: return bytes
        }
        let length = bytes.withUnsafeBytes { bytes in bytes.baseAddress.map { length($0, bytes.count, isWide: isWide) } ?? 0 }
        return Array(bytes.prefix(length))
    }
}
