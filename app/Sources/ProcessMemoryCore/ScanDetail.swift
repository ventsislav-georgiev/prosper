import Foundation

/// #3435: some of the number types, one bit for each, in the order of `ValueType`.
public struct ScanTypes: Equatable, Sendable {
    static let all: UInt16 = 1 << UInt16(ValueType.allCases.count) - 1

    public let bits: UInt16

    /// Nil when it names none, or one there is not.
    public init?(bits: UInt16) {
        guard bits != 0, bits & ~Self.all == 0 else { return nil }
        self.bits = bits
    }

    public var types: [ValueType] { ValueType.allCases.enumerated().filter { bits & 1 << UInt16($0.offset) != 0 }.map(\.element) }
    /// Bytes of the longest of them.
    public var size: Int { types.map(\.size).max() ?? 0 }

    static func bit(_ type: ValueType) -> UInt16 { 1 << UInt16(ValueType.allCases.firstIndex(of: type) ?? 0) }

    /// Those that need no more than so many bytes.
    static func fitting(_ bytes: Int) -> UInt16 { ValueType.allCases.reduce(0) { $1.size <= bytes ? $0 | bit($1) : $0 } }
}

/// #3435: one value of several that stand together: how far behind the place of the hit, and how many bytes.
public struct ScanPart: Equatable, Sendable {
    public let distance: Int
    public let count: Int

    public init(distance: Int, count: Int) { (self.distance, self.count) = (distance, count) }
}

/// #3435: what a hit says beside its place and its bytes.
public enum ScanDetail: Equatable, Sendable {
    /// All number types at once: what it can still be. Its bytes are those of the longest.
    case types(ScanTypes)
    /// Single bits: the first one of the run in the byte at the place, 0 for the lowest.
    case bit(Int)
    /// Several values: each in the order of the line, without its gaps. Their bytes lie one behind the other.
    case parts([ScanPart])
}
