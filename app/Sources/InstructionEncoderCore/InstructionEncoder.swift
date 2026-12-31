import Foundation
import InstructionCore

/// #3413: one line of 64-bit ARM as a person types it, to its 4 bytes. Text and an address in, bytes out: nothing is
/// written anywhere. An address in the text is the place itself, as InstructionReader prints it, not a distance.
public enum InstructionEncoder {
    /// - Parameter target: where a jump, call, adr or adrp goes, when the caller has worked it out from a name. It stands
    ///   for the last operand, which may be missing or hold any text. A number there must be the same one.
    public static func encode(_ text: String, at address: UInt64, target: UInt64? = nil) throws(InstructionFault) -> [UInt8] {
        let made = try ArmOrderMaker.make(text, target: target, at: address)
        let whole = 0 ..< text.utf16.count
        guard address % 4 == 0 else { throw .init(.notAligned(to: 4), whole) }
        let bytes = bytes(made.order, constant: made.constant, at: address)
        guard readsBack(bytes, as: made, at: address) else { throw .init(.readsBackDifferently, whole) }
        return bytes
    }

    /// Whether InstructionReader finds in the bytes what was typed: the name, and by its text the registers, the constant
    /// and the target. The last and the memory also by the reader's own values, which do not go through our reading of text.
    static func readsBack(_ bytes: [UInt8], as made: ArmOrderMade, at address: UInt64) -> Bool {
        guard let all = try? InstructionReader.read(bytes, at: address, as: .arm64), all.count == 1, let one = all.first,
              one.kind != .unreadable, one.bytes == bytes, made.names.contains(one.mnemonic),
              let read = try? ArmOrderMaker.make(one.mnemonic + " " + one.operands, target: nil, at: address) else { return false }
        return read.order == made.order && (one.target ?? one.dataAddress) == made.order.target && one.memory == made.order.memory
    }

    /// Everything in `order` is known to fit.
    static func bytes(_ order: ArmOrder, constant: UInt32? = nil, at address: UInt64) -> [UInt8] {
        let word = word(order, constant, address)
        return (0 ..< 4).map { UInt8(truncatingIfNeeded: word >> ($0 * 8)) }
    }

    private static func word(_ order: ArmOrder, _ constant: UInt32?, _ address: UInt64) -> UInt32 {
        let row = order.form.row, isWide = order.registers.first.map { $0.bank == .x || $0.bank == .d } ?? false
        var word = row.word | (isWide ? row.wide : 0)
        for (slot, register) in zip(row.slots, order.registers) { word |= register.number << slot }
        let value = UInt32(truncatingIfNeeded: order.value)
        /// The low bits of a distance.
        func low(_ distance: UInt64, _ bits: UInt32) -> UInt32 { UInt32(truncatingIfNeeded: distance) & (1 << bits - 1) }
        let distance = (order.target ?? 0) &- address

        switch order.form {
        case .nop, .ret, .br, .blr, .mul, .fmov, .fmovToGeneral, .fmovFromGeneral, .fadd, .fsub, .fmul, .fdiv: break
        case .b, .bl: word |= low(distance >> 2, 26)
        case .bIf: word |= low(distance >> 2, 19) << 5 | value
        case .cbz, .cbnz: word |= low(distance >> 2, 19) << 5
        case .tbz, .tbnz: word |= low(distance >> 2, 14) << 5 | (value & 31) << 19
        case .adr: word |= low(distance, 2) << 29 | low(distance >> 2, 19) << 5
        case .adrp:
            let pages = ((order.target ?? 0) &- (address & ~4095)) >> 12
            word |= low(pages, 2) << 29 | low(pages >> 2, 19) << 5
        case .set: word |= constant ?? ArmConstant.word(order.value, isWide: isWide) ?? 0
        case .movk: word |= value << 5 | UInt32(truncatingIfNeeded: (order.shift?.amount ?? 0) / 16) << 21
        case .addConstant, .addsConstant, .subConstant, .subsConstant:
            word |= value > 4095 ? 1 << 22 | (value >> 12) << 10 : value << 10
        case .add, .adds, .sub, .subs, .and, .orr, .eor, .ands:
            guard let shift = order.shift else { break }
            let kind: UInt32 = switch shift.kind {
            case .lsr: 1
            case .asr: 2
            case .ror: 3
            default: 0
            }
            word |= kind << 22 | UInt32(truncatingIfNeeded: shift.amount) << 10
        case .fmovConstant: word |= (ArmReal.code(Double(bitPattern: order.value)) ?? 0) << 13
        case .access, .pair: word |= memory(order)
        }
        return word
    }

    private static func memory(_ order: ArmOrder) -> UInt32 {
        guard let access = order.access, let memory = order.memory else { return 0 }
        func number(_ name: String?) -> UInt32 {
            guard let name, let digits = UInt32(name.dropFirst()) else { return 31 }   // sp, xzr, wzr
            return digits
        }
        let distance = UInt32(truncatingIfNeeded: memory.distance), scaled = UInt32(truncatingIfNeeded: memory.distance >> Int64(access.sizeBits))
        let word = access.word | number(memory.base) << 5
        if order.form == .pair {
            let way = switch memory.writeBack {
            case .none: ArmAccess.pairPlain
            case .after: ArmAccess.pairAfter
            case .before: ArmAccess.pairBefore
            }
            return word | way | (scaled & 0x7f) << 15
        }
        if let index = memory.index {
            let kind: UInt32 = index.hasPrefix("w") ? (memory.isIndexSigned ? 6 : 2) : (order.isWideIndexSigned ? 7 : 3)
            return word | ArmAccess.indexed | number(index) << 16 | kind << 13 | (memory.scale > 1 ? 1 << 12 : 0)
        }
        switch memory.writeBack {
        case .after: return word | ArmAccess.after | (distance & 0x1ff) << 12
        case .before: return word | ArmAccess.before | (distance & 0x1ff) << 12
        case .none: return word | (order.isUnscaled ? ArmAccess.unscaled | (distance & 0x1ff) << 12 : ArmAccess.scaled | scaled << 10)
        }
    }
}
