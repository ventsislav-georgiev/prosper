import Foundation

/// The constants an instruction has room for.
public enum InstructionRange: Equatable, Sendable {
    /// Each multiple of `step` from the lowest to the highest.
    case whole(lowest: Int64, highest: UInt64, step: UInt64)
    /// For a number with a point: the nearest one below and the nearest one above. Both the same where the room ends.
    case real(below: Double, above: Double)
}

public enum InstructionFaultReason: Equatable, Sendable {
    case notUnderstood
    /// An instruction of the processor, but none this encoder writes.
    case notOffered
    /// With the nearest range that does.
    case constantDoesNotFit(InstructionRange)
    /// How far it would be, and the least and the most that can be reached. Counted from the instruction, for `adrp`
    /// from the start of its page.
    case tooFar(distance: Int64, lowest: Int64, highest: Int64)
    /// It has to be a multiple of this.
    case notAligned(to: UInt64)
    case registerNotPossible
    /// One instruction can not make this constant.
    case needsSeveral
    /// The bytes made do not read back as what was typed: a fault of the encoder, and no bytes are handed out.
    case readsBackDifferently
}

public struct InstructionFault: Error, Equatable, Sendable {
    public var reason: InstructionFaultReason
    /// Where in the text, counted in UTF-16 units as text fields do. Empty at the end where something is missing.
    public var place: Range<Int>

    public init(_ reason: InstructionFaultReason, _ place: Range<Int>) {
        self.reason = reason
        self.place = place
    }
}
