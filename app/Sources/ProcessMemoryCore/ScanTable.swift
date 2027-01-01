import Foundation

/// #3447: what one line of the table of several values holds.
public enum ScanTableKind: CaseIterable, Sendable {
    case whole1, whole2, whole4, whole8, float, double
    case text, textAnyCase, wideText, wideTextAnyCase
    case bytes, gap

    /// Nil for what is no number.
    var number: ScanTogether.Kind? {
        switch self {
        case .whole1: .whole1
        case .whole2: .whole2
        case .whole4: .whole4
        case .whole8: .whole8
        case .float: .float
        case .double: .double
        case .text, .textAnyCase, .wideText, .wideTextAnyCase, .bytes, .gap: nil
        }
    }

    init(_ kind: ScanTogether.Kind) {
        self = switch kind {
        case .whole1: .whole1
        case .whole2: .whole2
        case .whole4: .whole4
        case .whole8: .whole8
        case .float: .float
        case .double: .double
        }
    }
}

public struct ScanTableRow: Equatable, Sendable, Identifiable {
    /// Stays while others come and go.
    public let id: Int
    public internal(set) var kind = ScanTableKind.whole4
    /// As typed, or as the line says it.
    public internal(set) var text = ""
    /// The mark of the typed line. It has no control, and is not lost.
    var isPicked = false

    /// Such a line is not sent. A blank is a text.
    var isEmpty: Bool {
        switch kind {
        case .text, .textAnyCase, .wideText, .wideTextAnyCase: text.isEmpty
        default: text.allSatisfy(\.isWhitespace)
        }
    }
}

public enum ScanTableEdit: Equatable, Sendable {
    case add, remove(Int), kind(Int, ScanTableKind), text(Int, String)
}

/// #3447: several values in their two writings, a table and one typed line (`ScanTogether.line`), each following the other.
/// The line is what is searched for. One that cannot be read leaves the table as it was; an edit of the table writes the line
/// anew. The table has the decimal mark of the person, the line always a point.
public struct ScanTable: Equatable, Sendable {
    /// Where a mistake stands.
    public enum Spot: Equatable, Sendable { case line, row(Int), stretch, spacing }

    public private(set) var rows = [ScanTableRow(id: 0)]
    public private(set) var order = ScanTogether.Order.given
    /// Empty: one value right behind the other, and multiples of 4.
    public private(set) var stretch = "", spacing = ""
    public private(set) var line = ""

    private(set) var together: ScanTogether?
    private(set) var fault: TogetherFault? = TogetherFault(.empty)
    /// Where each word of the line stands in the table; none for a line that was typed.
    private var spots: [Spot] = []
    private var nextID = 1

    public init() {}

    var isBlank: Bool { line.allSatisfy(\.isWhitespace) && rows.allSatisfy(\.isEmpty) }
    public var canAdd: Bool { rows.count < ScanTogether.mostValues }

    /// Where the mistake stands, if there is one.
    var spot: Spot? {
        guard let fault else { return nil }
        if let at = fault.at { return spots.indices.contains(at - 1) ? spots[at - 1] : .line }
        guard !spots.isEmpty else { return .line }
        return switch fault.reason {
        case .needsStretch, .stretchTooShort, .stretchTooLong: .stretch
        case .badStep: .spacing
        default: .line
        }
    }

    // MARK: the line

    mutating func type(line text: String, locale: Locale) {
        (line, spots) = (text, [])
        read()
        guard let together else {
            if fault?.reason == .empty, text.allSatisfy(\.isWhitespace) { (rows, order, stretch, spacing) = ([ScanTableRow(id: 0)], .given, "", "") }
            return
        }
        let mark = locale.decimalSeparator ?? "."
        rows = together.values.enumerated().map { index, value in
            var row = ScanTableRow(id: rows.indices.contains(index) ? rows[index].id : newID())
            (row.kind, row.text) = Self.shown(value.what, mark)
            row.isPicked = value.isPicked
            return row
        }
        order = together.order
        let sum = together.parts.reduce(0) { $0 + $1.size }
        stretch = together.order == .given && together.stretch == sum ? "" : "\(together.stretch)"
        spacing = together.step == 4 ? "" : "\(together.step)"
    }

    private static func shown(_ what: ScanTogether.What, _ mark: String) -> (ScanTableKind, String) {
        func own(_ text: String) -> String { text.replacingOccurrences(of: ".", with: mark) }
        return switch what {
        case .number(let kind, let text): (ScanTableKind(kind), own(text))
        case .range(let kind, let low, let high): (ScanTableKind(kind), "\(own(low)) \(ScanWords.rangeWord) \(own(high))")
        case .any(let kind): (ScanTableKind(kind), ScanWords.anyWord)
        case .same(let kind, let other): (ScanTableKind(kind), "=\(other + 1)")
        case .text(let text, .utf8, let ignoresCase): (ignoresCase ? .textAnyCase : .text, text)
        case .text(let text, .utf16, let ignoresCase): (ignoresCase ? .wideTextAnyCase : .wideText, text)
        case .bytes(let text): (.bytes, text)
        case .gap(let count): (.gap, "\(count)")
        }
    }

    private mutating func newID() -> Int {
        defer { nextID += 1 }
        return nextID
    }

    private mutating func read() {
        do throws(TogetherFault) { (together, fault) = (try ScanTogether(line: line), nil) } catch { (together, fault) = (nil, error) }
    }

    // MARK: the table

    mutating func edit(_ edit: ScanTableEdit, locale: Locale) {
        switch edit {
        case .add:
            guard canAdd else { return }
            rows.append(ScanTableRow(id: newID(), kind: rows.last?.kind ?? .whole4))
        case .remove(let id):
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
            rows.remove(at: index)
            if rows.isEmpty { rows = [ScanTableRow(id: newID())] }
            // "The same as line 3" follows its line.
            for at in rows.indices {
                guard let other = Self.other(rows[at]), other > index else { continue }
                rows[at].text = "=\(other == index + 1 ? 0 : other - 1)"
            }
        case .kind(let id, let kind):
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[index].kind = kind
        case .text(let id, let text):
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[index].text = text
        }
        write(locale)
    }

    mutating func set(order: ScanTogether.Order, locale: Locale) { self.order = order; write(locale) }
    mutating func set(stretch: String, locale: Locale) { self.stretch = stretch; write(locale) }
    mutating func set(spacing: String, locale: Locale) { self.spacing = spacing; write(locale) }

    /// The first line, from what was typed for another kind.
    mutating func begin(_ kind: ScanTableKind, _ text: String, locale: Locale) {
        guard isBlank, let first = rows.first else { return }
        rows = [ScanTableRow(id: first.id, kind: kind, text: text)]
        write(locale)
    }

    /// The number of the line that this one is the same as, from 1.
    private static func other(_ row: ScanTableRow) -> Int? {
        let bare = bare(row.text)
        return row.kind.number != nil && bare.first == "=" ? Int(bare.dropFirst()) : nil
    }

    private static func bare(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    /// The line as the table says it, also with its mistakes: they are read there, and each is told at its own place.
    private mutating func write(_ locale: Locale) {
        var words: [(Spot, String)] = []
        if !Self.bare(spacing).isEmpty { words.append((.spacing, "BA:" + Self.bare(spacing))) }
        if !Self.bare(stretch).isEmpty { words.append((.stretch, "BS:" + Self.bare(stretch))) }
        switch order {
        case .given: break
        case .fitting: words.append((.line, "OOO:A"))
        case .any: words.append((.line, "OOO:U"))
        }
        let sent = rows.indices.filter { !rows[$0].isEmpty }
        for index in sent { words.append((.row(rows[index].id), Self.word(rows[index], sent, locale))) }
        (line, spots) = (words.map(\.1).joined(separator: " "), words.map(\.0))
        read()
    }

    private static func word(_ row: ScanTableRow, _ sent: [Int], _ locale: Locale) -> String {
        let mark = row.isPicked ? "P:" : ":"
        guard let kind = row.kind.number else {
            return switch row.kind {
            case .textAnyCase: "S" + mark + ScanTogether.quoted(row.text)
            case .text: "SX" + mark + ScanTogether.quoted(row.text)
            case .wideTextAnyCase: "SU" + mark + ScanTogether.quoted(row.text)
            case .wideText: "SUX" + mark + ScanTogether.quoted(row.text)
            case .gap: "W" + mark + bare(row.text)
            default: "B" + mark + ScanTogether.quoted(row.text)
            }
        }
        let point = locale.decimalSeparator ?? "."
        func plain(_ text: String) -> String { bare(text).replacingOccurrences(of: point, with: ".") }
        if let ends = row.text.lowercased().firstRange(of: " \(ScanWords.rangeWord) ") {
            let text = row.text.lowercased(), low = plain(String(text[..<ends.lowerBound])), high = plain(String(text[ends.upperBound...]))
            // A sum with a minus would be cut at the wrong one, so each end goes as the number it is.
            if let one = try? ScanTogether([.init(.range(kind, low, high))]), case .range(_, let low, let high)? = one.values.first?.what {
                return kind.rawValue + "R" + mark + low + "-" + high
            }
            return kind.rawValue + "R" + mark + low + "-" + high
        }
        if let other = other(row) {
            // The lines of the table that are left out are not counted in the line.
            return kind.rawValue + mark + "=\((sent.firstIndex(of: other &- 1) ?? -1) + 1)"
        }
        let text = plain(row.text)
        return kind.rawValue + mark + (text.lowercased() == ScanWords.anyWord ? "*" : text)
    }
}

// MARK: - what the results are

/// #3447: how the hits of a search for bits, several values or (#3589) a type of one's own are to be read: the rows of the tool say where, not what.
public struct ScanSought: Equatable, Sendable {
    /// Of a run of bits; 0 for all else.
    public let bits: Int
    public let own: OwnType?
    /// Of several values, in the order of the line, without its gaps.
    private let values: [ScanTogether.Value]
    private let all: [ScanTogether.Value]

    /// Nil where a rule does not say it: the hits are what they were.
    public init?(_ rule: ScanRule) {
        own = rule.own?.type
        if own != nil {
            (bits, values, all) = (0, [], [])
        } else if let bits = rule.bits {
            (self.bits, values, all) = (bits.count, [], [])
        } else if let together = rule.together {
            (bits, all) = (0, together.values)
            values = together.values.filter { if case .gap = $0.what { false } else { true } }
        } else { return nil }
    }

    /// Values of one hit.
    public var count: Int { values.count }

    /// Value `index` as a row of the kept list; `size` is what the hit says of it.
    public func kind(_ index: Int, size: Int) -> KeptKind? {
        guard values.indices.contains(index), let length = KeptLength(size) else { return nil }
        var what = values[index].what
        while case .same(_, let other) = what, all.indices.contains(other) { what = all[other].what }
        return switch what {
        case .number(let kind, let text): .number(kind.type(holding: text))
        case .range(let kind, _, let high): .number(kind.type(holding: high))
        case .any(let kind), .same(let kind, _): .number(kind.signed)
        case .text(_, let form, _): .text(form, length, isEnded: false)
        case .bytes: .bytes(length)
        case .gap: nil
        }
    }

    /// A run of bits, the highest first. `bit` is that of its lowest one in the first byte. Nil when there are too few bytes.
    public static func bits(_ bytes: [UInt8], from bit: Int, count: Int) -> String? {
        guard (0..<8).contains(bit), (1...ScanBits.most).contains(count), bytes.count <= 9, bytes.count * 8 >= bit + count else { return nil }
        let whole = bytes.reversed().reduce(UInt128(0)) { $0 << 8 | UInt128($1) } >> UInt128(bit)
        return String((0..<count).reversed().map { whole >> UInt128($0) & 1 == 1 ? "1" : "0" })
    }
}

extension ScanTogether.Kind {
    /// With a sign, unless the number is too large for that.
    func type(holding text: String) -> ValueType {
        guard let limits = signed.wholeLimits, let number = Int128(text) else { return signed }
        return number > limits.upperBound ? unsigned : signed
    }
}

extension ScanTypes {
    /// The order in which a type is taken for the likely one: programs of today keep most whole numbers in 4 bytes, and a
    /// decimal that reads as the typed number does so by chance almost never; one byte does all the time. With a sign first.
    public static let likely: [ValueType] = [.int32, .float, .double, .int64, .int16, .int8, .uint32, .uint64, .uint16, .uint8]

    public var likeliest: ValueType? { Self.likely.first(where: types.contains) }
}

// MARK: - bits as a number

/// Why a number of so many bits is none.
enum BitsFault: Error, Equatable, Sendable {
    case number(TypedValueRefusal)
    /// Said at the count.
    case badCount
    case tooWide(count: Int)
}

extension ScanBits {
    /// How many bits have to fit.
    var known: Int { mask.nonzeroBitCount }
    /// Nil when one does not matter.
    var number: UInt64? { known == count ? value : nil }

    static func count(_ text: String) -> Int? {
        Int(text.filter { !$0.isWhitespace }).flatMap { (1...most).contains($0) ? $0 : nil }
    }

    /// A number as its bits: one below zero as programs keep it.
    static func text(_ typed: String, count: String, locale: Locale) throws(BitsFault) -> String {
        var number: Int128?
        do throws(TypedValueRefusal) {
            if case .whole(let whole) = try TypedValue(typed, as: .int64, locale: locale).number { number = whole }
        } catch {
            guard error == .tooLarge else { throw .number(error) }
            do throws(TypedValueRefusal) {
                if case .whole(let whole) = try TypedValue(typed, as: .uint64, locale: locale).number { number = whole }
            } catch { throw .number(error) }
        }
        guard let count = Self.count(count) else { throw .badCount }
        guard let number, number < Int128(1) << Int128(count), number >= -(Int128(1) << Int128(count - 1)) else { throw .tooWide(count: count) }
        let bits = UInt64(truncatingIfNeeded: number)
        return String((0..<count).reversed().map { bits >> UInt64($0) & 1 == 1 ? "1" : "0" })
    }
}
