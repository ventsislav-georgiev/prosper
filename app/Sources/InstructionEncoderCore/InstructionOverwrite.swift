import Foundation
import InstructionCore

public enum InstructionOverwriteRefusal: Error, Equatable, Sendable {
    /// Nothing to write, or more than InstructionReader takes at once.
    case length
    /// On ARM an instruction is 4 bytes and lies at a multiple of 4.
    case notWholeInstructions
    /// The old instructions handed in do not begin at the address, have a gap, or end before the new bytes do.
    case oldNotKnown
}

/// New bytes over old instructions, and what the line loses by it: for a window that shows it before anything is written.
public struct InstructionOverwrite: Equatable, Sendable {
    public enum Warning: Equatable, Sendable {
        /// The function ends here. Without it the program runs on into what lies behind.
        case isReturn(UInt64)
        /// Another instruction comes here by a jump or call.
        case isJumpTarget(UInt64)
        /// No instruction: it may be data.
        case isUnreadable(UInt64)
    }

    public var address: UInt64
    /// What to write: the new bytes, then `filled` bytes that do nothing. It always ends where an old instruction ends.
    public var bytes: [UInt8]
    /// What must stand there now, as many bytes.
    public var expected: [UInt8]
    /// The addresses of the old instructions the new bytes cover from start to end.
    public var whole: [UInt64]
    /// The one of which the new bytes take only the first part. The rest of it is filled.
    public var cut: UInt64?
    public var filled: Int
    /// By address.
    public var warnings: [Warning]

    /// - Parameters:
    ///   - old: what stands there, as InstructionReader read it. More before and behind does no harm, and its jumps count.
    ///   - jumpTargets: places that are jumped to from elsewhere, as far as the caller knows them.
    public init(_ new: [UInt8], at address: UInt64, over old: [Instruction], as processor: InstructionProcessor,
                jumpTargets: Set<UInt64> = []) throws(InstructionOverwriteRefusal) {
        guard !new.isEmpty, new.count <= InstructionReader.mostBytes else { throw .length }
        if processor != .x86_64 {
            guard new.count % 4 == 0, address % 4 == 0 else { throw .notWholeInstructions }
        }
        guard let first = old.firstIndex(where: { $0.address == address }) else { throw .oldNotKnown }
        var expected: [UInt8] = [], whole: [UInt64] = [], warnings: [Warning] = []
        var cut: UInt64?
        let targets = jumpTargets.union(old.compactMap(\.target))
        for one in old[first...] {
            guard expected.count < new.count else { break }
            guard one.length > 0, one.address == address &+ UInt64(expected.count) else { throw .oldNotKnown }
            expected += one.bytes
            if expected.count <= new.count { whole.append(one.address) } else { cut = one.address }
            if one.kind == .return { warnings.append(.isReturn(one.address)) }
            if one.kind == .unreadable { warnings.append(.isUnreadable(one.address)) }
            // Also into the middle of it, as Intel code may.
            if (0 ..< one.length).contains(where: { targets.contains(one.address &+ UInt64($0)) }) { warnings.append(.isJumpTarget(one.address)) }
        }
        guard expected.count >= new.count else { throw .oldNotKnown }
        let filled = expected.count - new.count
        // On ARM only behind an old end that was no whole instruction.
        guard let rest = filled == 0 ? [] : InstructionBytes.doNothing(filled, as: processor) else { throw .notWholeInstructions }
        self.address = address
        bytes = new + rest
        self.expected = expected
        self.whole = whole
        self.cut = cut
        self.filled = filled
        self.warnings = warnings
    }

    /// "Switch off": the range does nothing afterwards.
    public static func switchOff(_ count: Int, at address: UInt64, over old: [Instruction], as processor: InstructionProcessor,
                                 jumpTargets: Set<UInt64> = []) throws(InstructionOverwriteRefusal) -> InstructionOverwrite {
        guard count > 0, count <= InstructionReader.mostBytes else { throw .length }
        guard let new = InstructionBytes.doNothing(count, as: processor) else { throw .notWholeInstructions }
        return try .init(new, at: address, over: old, as: processor, jumpTargets: jumpTargets)
    }

    /// "Return at once". Right at the first instruction of a function; further in, what it put on the stack stays there.
    public static func returnAtOnce(at address: UInt64, over old: [Instruction], as processor: InstructionProcessor,
                                    jumpTargets: Set<UInt64> = []) throws(InstructionOverwriteRefusal) -> InstructionOverwrite {
        try .init(InstructionBytes.returnAtOnce(as: processor), at: address, over: old, as: processor, jumpTargets: jumpTargets)
    }
}

public enum InstructionBytes {
    /// Intel's own forms for 1 to 9 bytes, then prefixes before the longest one.
    private static let intel: [[UInt8]] = [
        [0x90],
        [0x66, 0x90],
        [0x0f, 0x1f, 0x00],
        [0x0f, 0x1f, 0x40, 0x00],
        [0x0f, 0x1f, 0x44, 0x00, 0x00],
        [0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00],
        [0x0f, 0x1f, 0x80, 0x00, 0x00, 0x00, 0x00],
        [0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00],
        [0x66, 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00],
    ] + (0 ..< 6).map { [UInt8](repeating: 0x66, count: $0) + [0x66, 0x2e, 0x0f, 0x1f, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00] }

    /// As few instructions as possible that do nothing. nil when the length can not be made of whole ones, is not above
    /// zero, or is more than InstructionReader takes at once.
    public static func doNothing(_ count: Int, as processor: InstructionProcessor) -> [UInt8]? {
        guard count > 0, count <= InstructionReader.mostBytes else { return nil }
        guard processor == .x86_64 else {
            guard count % 4 == 0 else { return nil }
            return (0 ..< count / 4).flatMap { _ in InstructionEncoder.bytes(.init(form: .nop), at: 0) }
        }
        var out: [UInt8] = []
        while out.count < count { out += intel[min(count - out.count, intel.count) - 1] }
        return out
    }

    public static func returnAtOnce(as processor: InstructionProcessor) -> [UInt8] {
        processor == .x86_64 ? [0xc3] : InstructionEncoder.bytes(.init(form: .ret, registers: [.init(bank: .x, number: 30)]), at: 0)
    }
}
