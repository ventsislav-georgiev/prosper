import Foundation

/// #3048: a kind of number the scan can look for. Pure: this target reads bytes it is handed and no other program.
public enum ValueType: String, CaseIterable, Sendable {
    case int8, uint8, int16, uint16, int32, uint32, int64, uint64, float, double

    /// Bytes of one value; also the usual step from one slot to the next.
    public var size: Int {
        switch self {
        case .int8, .uint8: 1
        case .int16, .uint16: 2
        case .int32, .uint32, .float: 4
        case .int64, .uint64, .double: 8
        }
    }

    public var isDecimal: Bool { self == .float || self == .double }

    /// Lowest and highest whole number; nil for decimals.
    var wholeLimits: ClosedRange<Int128>? {
        func limits<T: FixedWidthInteger>(_: T.Type) -> ClosedRange<Int128> { Int128(T.min)...Int128(T.max) }
        switch self {
        case .int8: return limits(Int8.self)
        case .uint8: return limits(UInt8.self)
        case .int16: return limits(Int16.self)
        case .uint16: return limits(UInt16.self)
        case .int32: return limits(Int32.self)
        case .uint32: return limits(UInt32.self)
        case .int64: return limits(Int64.self)
        case .uint64: return limits(UInt64.self)
        case .float, .double: return nil
        }
    }
}
