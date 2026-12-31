import Foundation

/// Why a typed ending is none.
public enum EndingFault: Error, Equatable, CaseIterable, Sendable {
    case notHex
    /// More than `ScanEnding.mostDigits`.
    case tooLong
    /// "0x" and nothing behind it.
    case unfinished
}

/// #3397: the last hex digits of an address: "8", "10", "4A0". Memory moves by whole pages when a program starts again,
/// so the last three digits of a place stay.
public struct ScanEnding: Equatable, Sendable {
    public static let mostDigits = 4

    public let value: UInt16
    /// "08" is not "8": it has two.
    public let digits: Int

    /// Nil when the value has more digits than that.
    public init?(_ value: UInt16, digits: Int) {
        guard (1...Self.mostDigits).contains(digits), Int(value) < 1 << (4 * digits) else { return nil }
        (self.value, self.digits) = (value, digits)
    }

    /// Hex digits in capitals or not, 0x before them or not.
    public init(_ text: String) throws(EndingFault) {
        var digits = text[...]
        if digits.hasPrefix("0x") || digits.hasPrefix("0X") {
            digits = digits.dropFirst(2)
            if digits.isEmpty { throw .unfinished }
        }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw .notHex }
        guard digits.count <= Self.mostDigits, let value = UInt16(digits, radix: 16) else { throw .tooLong }
        (self.value, self.digits) = (value, digits.count)
    }

    /// From one such address to the next.
    public var step: Int { 1 << (4 * digits) }

    /// The first such address from here on; nil when there is none left.
    func first(from address: UInt64) -> UInt64? {
        let step = UInt64(step), past = address % step, value = UInt64(value)
        let (first, over) = address.addingReportingOverflow(value >= past ? value - past : step - past + value)
        return over ? nil : first
    }
}
