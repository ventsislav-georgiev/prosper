import Foundation

/// #3230: how the Mac's language writes a number: its decimal sign, its groups and its digits. The texts of the columns stay as
/// StatsFormat and ProcessFormat make them, which is also what Copy and Save take; only what is shown goes through `dress`.
/// The formatter is asked when this is made, once for a window, and never for a cell.
struct ProcessDigits: Equatable, Sendable {
    /// As the texts are made: a full stop and no groups.
    static let plain = ProcessDigits()

    private var decimal = Array(".".utf8), group: [UInt8] = []
    /// Digits in the last group and in each one before it, and from how many on there are groups.
    private var last = 3, others = 3, least = Int.max
    /// Empty: 0 to 9.
    private var digits: [[UInt8]] = []

    private init() {}

    init(_ locale: Locale) {
        let format = NumberFormatter()
        format.locale = locale
        format.numberStyle = .decimal
        format.maximumFractionDigits = 0
        func text(_ number: Int) -> String { format.string(from: number as NSNumber) ?? String(number) }
        if let sign = format.decimalSeparator, !sign.isEmpty { decimal = Array(sign.utf8) }
        let signs = (0...9).map { Array(text($0).utf8) }
        if signs != (0...9).map({ Array(String($0).utf8) }) { digits = signs }
        guard format.usesGroupingSeparator, format.groupingSize > 0, let sign = format.groupingSeparator, !sign.isEmpty else { return }
        (group, last) = (Array(sign.utf8), format.groupingSize)
        others = format.secondaryGroupingSize > 0 ? format.secondaryGroupingSize : last
        // Some languages leave a number of four digits whole.
        least = text(1_234).contains(sign) ? last + 1 : last + 2
    }

    /// Every number in a text that this app has made: "1234.5 MB" is "1,234.5 MB" or "1 234,5 MB". Never for a name or a path.
    func dress(_ text: String) -> String {
        guard self != .plain else { return text }
        let all = Array(text.utf8)
        func isDigit(_ place: Int) -> Bool { place < all.count && (48...57).contains(all[place]) }
        var new: [UInt8] = []
        new.reserveCapacity(all.count + 8)
        func add(_ digit: UInt8) { if digits.isEmpty { new.append(digit) } else { new += digits[Int(digit) - 48] } }
        var place = 0
        while place < all.count {
            guard isDigit(place) else {
                new.append(all[place])
                place += 1
                continue
            }
            var end = place
            while isDigit(end) { end += 1 }
            let count = end - place
            for n in place..<end {
                let left = end - n
                if count >= least, n > place, left == last || left > last && (left - last) % others == 0 { new += group }
                add(all[n])
            }
            place = end
            guard end < all.count, all[end] == 46, isDigit(end + 1) else { continue }
            new += decimal
            place += 1
            while isDigit(place) {
                add(all[place])
                place += 1
            }
        }
        return String(decoding: new, as: UTF8.self)
    }
}

extension FlatRow {
    /// What the cell shows; `text` is what is copied. nil: a dash. A number too small for its column is not shown as none.
    func shown(_ column: ProcessColumn, _ numbers: ProcessDigits) -> String? {
        let spec = column.spec
        guard let text = self.text(column), let number = spec.number, !spec.isCode else { return self.text(column) }
        if spec.least != nil, let value = below.isEmpty || !column.addsUp ? number.value(row) : column.sum(row, below), let tiny = spec.tiny(value) {
            return numbers.dress(tiny)
        }
        return numbers.dress(text)
    }
}

extension ProcessColumnSpec {
    /// "<0.01%"; nil: the value is none, or large enough for its own text.
    func tiny(_ value: Double) -> String? {
        guard let least, value > 0, value < least else { return nil }
        return number?.text(least).map { "<" + $0 }
    }

    /// `least`: the smallest number that the column can write.
    func from(_ least: Double) -> Self {
        var spec = self
        spec.least = least
        return spec
    }
    /// A number that names something and counts nothing: without groups in every language.
    var asCode: Self {
        var spec = self
        spec.isCode = true
        return spec
    }
}
