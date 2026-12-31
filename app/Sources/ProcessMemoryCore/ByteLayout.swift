import Foundation

/// #3376: one row of the byte view.
public struct ByteRow: Equatable, Sendable {
    /// Its bytes. Fewer than a whole row at the first and the last address.
    public let range: ClosedRange<UInt64>
    /// Empty places in front of them.
    public let lead: Int
    public var count: Int { Int(range.upperBound - range.lowerBound) + 1 }
}

/// Which byte stands where. Rows begin at multiples of the row's length, so a number of 2, 4 or 8 bytes never lies in
/// two rows. When the first address is no multiple, the first row begins with empty places. All columns are counted in
/// characters of one width.
public struct ByteLayout: Equatable, Sendable {
    /// Bytes of a row; all are multiples of 8.
    public static let lengths = [8, 16, 24, 32, 48, 64]
    /// Bytes between two wider gaps, to choose from.
    public static let groups = [2, 4, 8]
    static let gap = 2

    /// Both ends belong to it, so the last byte of the address space can be shown too.
    public let span: ClosedRange<UInt64>
    public let way: ByteWay
    public let length: Int
    /// #3387: bytes between two wider gaps. Always 8 but for single bytes in hex.
    public let group: Int
    /// #3387: the rows say how far they are from here. Nil: they say their address.
    public let start: UInt64?

    /// A length that is no multiple of 8 becomes the next lower one; 8 at least, 64 at most. A start outside becomes the
    /// nearest address.
    public init(span: ClosedRange<UInt64>, way: ByteWay = .hex1, length: Int = 16, group: Int = 8, start: UInt64? = nil) {
        (self.span, self.way) = (span, way)
        self.length = min(max(length / 8, 1), 8) * 8
        self.group = way == .hex1 && Self.groups.contains(group) ? group : 8
        self.start = start.map { min(max($0, span.lowerBound), span.upperBound) }
    }

    /// The longest of `lengths` that fits, and 8 if none does.
    public init(span: ClosedRange<UInt64>, way: ByteWay, columns: Int, group: Int = 8, start: UInt64? = nil) {
        let fits = Self.lengths.last { ByteLayout(span: span, way: way, length: $0, group: group, start: start).columns <= columns }
        self.init(span: span, way: way, length: fits ?? 8, group: group, start: start)
    }

    // MARK: Rows

    private var firstRow: UInt64 { span.lowerBound / UInt64(length) }
    public var lastRow: UInt64 { span.upperBound / UInt64(length) - firstRow }

    /// An address outside belongs to the nearest row.
    public func row(of address: UInt64) -> UInt64 { inside(address) / UInt64(length) - firstRow }

    /// A number over the last one gives the last row.
    public func row(_ number: UInt64) -> ByteRow {
        // At or below the last address, so neither the sum nor the product runs over.
        let start = (firstRow + min(number, lastRow)) * UInt64(length)
        let low = max(start, span.lowerBound)
        let high = start + min(UInt64(length - 1), span.upperBound - start)
        return ByteRow(range: low...high, lead: Int(low - start))
    }

    public func inside(_ address: UInt64) -> UInt64 { min(max(address, span.lowerBound), span.upperBound) }

    /// The place of an address in its row, empty places counted.
    public func place(of address: UInt64) -> Int { Int(inside(address) % UInt64(length)) }

    /// The nearest address to a place of a row.
    public func address(row number: UInt64, place: Int) -> UInt64 {
        let row = row(number)
        return row.range.lowerBound + UInt64(min(max(place - row.lead, 0), row.count - 1))
    }

    // MARK: Numbers

    /// All bytes of the number that holds this address.
    public func number(at address: UInt64) -> ClosedRange<UInt64> {
        let rest = UInt64(way.size - 1), address = inside(address)
        return max(address & ~rest, span.lowerBound)...min(address | rest, span.upperBound)
    }

    /// Numbers in a whole row.
    public var numbers: Int { length / way.size }

    /// The text of number `index` of a row: "??" when a byte of it cannot be read or lies outside; empty where there is
    /// none, or while it is not read.
    public func text(_ index: Int, of row: ByteRow, in seen: SeenBytes, locale: Locale) -> String {
        let from = max(index * way.size, row.lead), to = min((index + 1) * way.size, row.lead + row.count)
        guard from < to else { return "" }
        var bytes: [UInt8] = [], isLate = false
        for place in from..<to {
            switch seen[row.range.lowerBound + UInt64(place - row.lead)] {
            case .value(let byte): bytes.append(byte)
            case .late: isLate = true
            case .hole: break
            }
        }
        return isLate ? "" : way.text(bytes, locale: locale) ?? "??"
    }

    // MARK: Columns

    /// Hex digits of an address: as many as the last one has, 8 at least.
    public var digits: Int { max(8, PlaceText.hex(span.upperBound).count) }
    public func text(address: UInt64) -> String {
        let text = PlaceText.hex(address)
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }

    /// Characters of the first column: one more for the sign when it counts from a start.
    public var labelWidth: Int { digits + (start == nil ? 0 : 1) }
    /// What a row begins with: its address, or the way to it from the start.
    public func label(address: UInt64) -> String {
        guard let start else { return text(address: address) }
        return address < start ? "-" + text(address: start - address) : "+" + text(address: address - start)
    }
    /// The same in words, since a voice may leave out a sign. Nil without a start.
    public func distance(to address: UInt64) -> String? {
        guard let start else { return nil }
        if address == start { return "at the start" }
        return address < start ? "\(PlaceText.hex(start - address)) before the start" : "\(PlaceText.hex(address - start)) after the start"
    }

    /// Where a number begins; it is `way.width` wide.
    public func column(number index: Int) -> Int {
        labelWidth + Self.gap + index * (way.width + 1) + (way.size < group ? index * way.size / group : 0)
    }
    /// Where the character of a place stands.
    public func column(text place: Int) -> Int { column(number: numbers - 1) + way.width + Self.gap + place }
    /// Of the whole row.
    public var columns: Int { column(text: length) }

    /// The place of a row that a click means; the nearest one beside and between the numbers.
    public func place(atColumn column: Int) -> Int {
        let text = self.column(text: 0)
        if column >= text { return min(column - text, length - 1) }
        // The last number that begins at or before it.
        let index = (0..<numbers).last { self.column(number: $0) <= column } ?? 0
        return index * way.size
    }

    // MARK: Scrolling

    /// Steps of the scroll bar. What a scroll bar gives is a fraction; it becomes a step at once and never an address.
    public static let steps: UInt64 = 1 << 30

    /// The first row on screen. The first and the last step reach the ends exactly.
    public static func top(step: UInt64, last: UInt64) -> UInt64 {
        steps.dividingFullWidth(last.multipliedFullWidth(by: min(step, steps))).quotient
    }
    /// Rounded up, since `top` rounds down: rounded down twice, a step and its way back ended one lower.
    public static func step(top: UInt64, last: UInt64) -> UInt64 {
        guard last > 0 else { return 0 }
        let (step, rest) = last.dividingFullWidth(steps.multipliedFullWidth(by: min(top, last)))
        // With a rest it is below the last row, so the sum is `steps` at most.
        return rest == 0 ? step : step + 1
    }

    /// `rows` further, never over an end.
    public static func moved(_ top: UInt64, by rows: Int, last: UInt64) -> UInt64 {
        let far = UInt64(rows.magnitude), top = min(top, last)
        return rows < 0 ? top - min(far, top) : top + min(far, last - top)
    }
}
