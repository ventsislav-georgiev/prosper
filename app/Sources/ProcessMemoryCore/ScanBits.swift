import Foundation

/// #3435: a run of bits, typed as a binary number is written: the highest first. A run lies in memory with its lowest bit
/// at any bit of a byte and goes on in the bytes behind it.
public struct ScanBits: Equatable, Sendable {
    public static let most = 64

    /// Bits of the run, with those that do not matter.
    public let count: Int
    /// The last typed bit is the lowest one. 0 where `mask` is 0.
    let value: UInt64
    /// The bits that matter.
    let mask: UInt64

    /// 0 and 1; "?" and "*" stand for a bit that does not matter. Spaces may stand anywhere.
    public init(_ text: String) throws(PatternRefusal) {
        var value: UInt64 = 0, mask: UInt64 = 0, count = 0, place = 0
        for char in text {
            place += 1
            if char.isWhitespace { continue }
            guard "01?*".contains(char) else { throw .notBit(char, at: place) }
            guard count < Self.most else { throw .tooLong(limit: Self.most) }
            count += 1
            value = value << 1 | (char == "1" ? 1 : 0)
            mask = mask << 1 | (char == "0" || char == "1" ? 1 : 0)
        }
        if count == 0 { throw .empty }
        if mask == 0 { throw .onlyGaps }
        (self.value, self.mask, self.count) = (value, mask, count)
    }

    /// The bytes of the run when its lowest bit is this one of the first byte: at most 9.
    private func bytes(_ bits: UInt64, at bit: Int) -> [UInt8] {
        let wide = UInt128(bits) << UInt128(bit)
        return (0..<(bit + count + 7) / 8).map { UInt8(truncatingIfNeeded: wide >> UInt128(8 * $0)) }
    }

    func masks(at bit: Int) -> [UInt8] { bytes(mask, at: bit) }

    /// One for each bit of a byte the run can start at.
    var patterns: [ScanPattern] {
        (0..<8).map { ScanPattern(ways: [bytes(value, at: $0)], masks: masks(at: $0), cuts: []) }
    }
}
