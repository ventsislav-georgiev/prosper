import Foundation

/// The bits of each form, as the Arm Architecture Reference Manual gives them (A64, chapter C6 for the general ones and
/// C7 for those with a point). This file is the one place for them.
enum ArmForm: CaseIterable {
    case nop, ret, br, blr
    case b, bl, bIf, cbz, cbnz, tbz, tbnz, adr, adrp
    /// A constant into a whole register: one of movz, movn and orr. `ArmConstant` says which.
    case set
    case movk
    case addConstant, addsConstant, subConstant, subsConstant
    case add, adds, sub, subs, and, orr, eor, ands, mul
    case fmovConstant, fmov, fmovToGeneral, fmovFromGeneral, fadd, fsub, fmul, fdiv
    /// One register or two, and memory. `ArmAccess` has their bits.
    case access, pair

    /// `wide` is added when the first register is an x or a d. `slots` are the lowest bits of the registers, in the order
    /// in which they are written.
    var row: (word: UInt32, wide: UInt32, slots: [UInt32]) {
        switch self {
        case .nop:              (0xd503_201f, 0, [])
        case .ret:              (0xd65f_0000, 0, [5])
        case .br:               (0xd61f_0000, 0, [5])
        case .blr:              (0xd63f_0000, 0, [5])
        // The distance in instructions: 26 bits from bit 0.
        case .b:                (0x1400_0000, 0, [])
        case .bl:               (0x9400_0000, 0, [])
        // 19 bits from bit 5. b.cond has its condition at bit 0.
        case .bIf:              (0x5400_0000, 0, [])
        case .cbz:              (0x3400_0000, 0x8000_0000, [0])
        case .cbnz:             (0x3500_0000, 0x8000_0000, [0])
        // 14 bits from bit 5. The tested bit: its low five from bit 19, its highest at bit 31, where the others have `wide`.
        case .tbz:              (0x3600_0000, 0x8000_0000, [0])
        case .tbnz:             (0x3700_0000, 0x8000_0000, [0])
        // The low two bits of the distance at bit 29, 19 more from bit 5. adrp counts pages.
        case .adr:              (0x1000_0000, 0, [0])
        case .adrp:             (0x9000_0000, 0, [0])
        // ArmConstant.
        case .set:              (0, 0x8000_0000, [0])
        // 16 bits from bit 5, which quarter at bit 21.
        case .movk:             (0x7280_0000, 0x8000_0000, [0])
        // 12 bits from bit 10; bit 22 for "lsl #12".
        case .addConstant:      (0x1100_0000, 0x8000_0000, [0, 5])
        case .addsConstant:     (0x3100_0000, 0x8000_0000, [0, 5])
        case .subConstant:      (0x5100_0000, 0x8000_0000, [0, 5])
        case .subsConstant:     (0x7100_0000, 0x8000_0000, [0, 5])
        // The shift's kind at bit 22, how far from bit 10.
        case .add:              (0x0b00_0000, 0x8000_0000, [0, 5, 16])
        case .adds:             (0x2b00_0000, 0x8000_0000, [0, 5, 16])
        case .sub:              (0x4b00_0000, 0x8000_0000, [0, 5, 16])
        case .subs:             (0x6b00_0000, 0x8000_0000, [0, 5, 16])
        case .and:              (0x0a00_0000, 0x8000_0000, [0, 5, 16])
        case .orr:              (0x2a00_0000, 0x8000_0000, [0, 5, 16])
        case .eor:              (0x4a00_0000, 0x8000_0000, [0, 5, 16])
        case .ands:             (0x6a00_0000, 0x8000_0000, [0, 5, 16])
        // madd with zero to add.
        case .mul:              (0x1b00_7c00, 0x8000_0000, [0, 5, 16])
        // 8 bits from bit 13.
        case .fmovConstant:     (0x1e20_1000, 0x0040_0000, [0])
        case .fmov:             (0x1e20_4000, 0x0040_0000, [0, 5])
        case .fmovToGeneral:    (0x1e26_0000, 0x8040_0000, [0, 5])
        case .fmovFromGeneral:  (0x1e27_0000, 0x8040_0000, [0, 5])
        case .fmul:             (0x1e20_0800, 0x0040_0000, [0, 5, 16])
        case .fdiv:             (0x1e20_1800, 0x0040_0000, [0, 5, 16])
        case .fadd:             (0x1e20_2800, 0x0040_0000, [0, 5, 16])
        case .fsub:             (0x1e20_3800, 0x0040_0000, [0, 5, 16])
        case .access:           (0, 0, [0])
        case .pair:             (0, 0, [0, 10])
        }
    }
}

/// In the order of their numbers, by the names InstructionReader prints.
enum ArmCondition {
    static let names = ["eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le", "al", "nv"]
    static let otherNames = ["cs": "hs", "cc": "lo"]

    static func number(_ name: String) -> UInt64? {
        names.firstIndex(of: otherNames[name] ?? name).map { UInt64($0) }
    }
}

/// Loads and stores.
struct ArmAccess: Equatable {
    /// Size at bit 30, "with a point" at bit 26, load or store at bit 22 (for ldrsw 23).
    var word: UInt32
    /// 0 for one byte to 3 for eight.
    var sizeBits: UInt64

    // The word every one of them has, by the way the address is given.
    static let scaled: UInt32 = 0x3900_0000        // 12 bits from bit 10, in steps of the size
    static let unscaled: UInt32 = 0x3800_0000      // 9 bits with a sign from bit 12
    static let after: UInt32 = 0x3800_0400
    static let before: UInt32 = 0x3800_0c00
    static let indexed: UInt32 = 0x3820_0800       // the index at bit 16, its kind at bit 13, "times the size" at bit 12

    static let pairPlain: UInt32 = 0x2900_0000     // 7 bits with a sign from bit 15, in steps of the size
    static let pairAfter: UInt32 = 0x2880_0000
    static let pairBefore: UInt32 = 0x2980_0000

    /// nil: this name does not go with this kind of register.
    static func single(_ name: String, _ bank: ArmRegister.Bank) -> ArmAccess? {
        switch (name, bank) {
        case ("ldrb", .w): .init(word: 0x0040_0000, sizeBits: 0)
        case ("strb", .w): .init(word: 0x0000_0000, sizeBits: 0)
        case ("ldrh", .w): .init(word: 0x4040_0000, sizeBits: 1)
        case ("strh", .w): .init(word: 0x4000_0000, sizeBits: 1)
        case ("ldrsw", .x): .init(word: 0x8080_0000, sizeBits: 2)
        case ("ldr", .w): .init(word: 0x8040_0000, sizeBits: 2)
        case ("str", .w): .init(word: 0x8000_0000, sizeBits: 2)
        case ("ldr", .x): .init(word: 0xc040_0000, sizeBits: 3)
        case ("str", .x): .init(word: 0xc000_0000, sizeBits: 3)
        case ("ldr", .s): .init(word: 0x8440_0000, sizeBits: 2)
        case ("str", .s): .init(word: 0x8400_0000, sizeBits: 2)
        case ("ldr", .d): .init(word: 0xc440_0000, sizeBits: 3)
        case ("str", .d): .init(word: 0xc400_0000, sizeBits: 3)
        default: nil
        }
    }

    static func pair(isLoad: Bool, _ bank: ArmRegister.Bank) -> ArmAccess {
        let load: UInt32 = isLoad ? 0x0040_0000 : 0
        return switch bank {
        case .w: .init(word: load, sizeBits: 2)
        case .x: .init(word: 0x8000_0000 | load, sizeBits: 3)
        case .s: .init(word: 0x0400_0000 | load, sizeBits: 2)
        case .d: .init(word: 0x4400_0000 | load, sizeBits: 3)
        }
    }
}

/// A constant for a whole register.
enum ArmConstant {
    static let movn: UInt32 = 0x1280_0000   // 16 bits from bit 5, which quarter at bit 21; all other bits are ones
    static let movz: UInt32 = 0x5280_0000   // the same, all others zeros
    static let orr: UInt32 = 0x3200_03e0    // a pattern over zero: its three fields from bit 10

    /// movz where it can, then movn, then a pattern: as the usual assemblers choose. nil: one instruction can not make it.
    static func word(_ value: UInt64, isWide: Bool) -> UInt32? {
        for isInverted in [false, true] {
            let bits = isInverted ? (isWide ? ~value : ~value & 0xffff_ffff) : value
            for quarter in 0 ..< (isWide ? 4 : 2) as Range<UInt64> where bits & ~(0xffff << (quarter * 16)) == 0 {
                return word(isInverted: isInverted, UInt32(truncatingIfNeeded: bits >> (quarter * 16)), quarter)
            }
        }
        return pattern(value, isWide: isWide).map { orr | $0 << 10 }
    }

    static func word(isInverted: Bool, _ part: UInt32, _ quarter: UInt64) -> UInt32 {
        (isInverted ? movn : movz) | UInt32(truncatingIfNeeded: quarter) << 21 | (part & 0xffff) << 5
    }

    static func value(isInverted: Bool, _ part: UInt64, _ quarter: UInt64, isWide: Bool) -> UInt64 {
        let bits = (part & 0xffff) << (quarter * 16)
        return (isInverted ? ~bits : bits) & (isWide ? .max : 0xffff_ffff)
    }

    /// The patterns of the logical instructions: a piece of 2, 4 ... 64 bits, said again until the register is full,
    /// that holds one run of ones, turned to the right. 13 bits: N, immr, imms.
    static func pattern(_ value: UInt64, isWide: Bool) -> UInt32? {
        let value = isWide ? value : (value & 0xffff_ffff) * 0x1_0000_0001
        guard value != 0, value != .max else { return nil }
        // The shortest piece that says it all.
        var size: UInt64 = 64
        while size > 2 {
            let half = size / 2, mask = (1 as UInt64) << half - 1
            guard value & mask == (value >> half) & mask else { break }
            size = half
        }
        let mask: UInt64 = size == 64 ? .max : (1 as UInt64) << size - 1
        let piece = value & mask, ones = UInt64(piece.nonzeroBitCount)
        let run = (1 as UInt64) << ones - 1   // never all 64: that is .max
        for turn in 0 ..< size {
            let turned = turn == 0 ? run : (run >> turn | run << (size - turn)) & mask
            guard turned == piece else { continue }
            // imms says the size by its leading ones, then the length of the run less one.
            let length = (~(size * 2 - 1) & 0x3f) | (ones - 1)
            return (size == 64 ? 1 << 12 : 0) | UInt32(truncatingIfNeeded: turn) << 6 | UInt32(truncatingIfNeeded: length)
        }
        return nil
    }
}

/// The 256 numbers fmov has room for: a sign, 16 to 31 sixteenths, times 1/8 to 16.
enum ArmReal {
    static let all: [Double] = (0 ..< 256).map { code in
        let power = Double(sign: .plus, exponent: ((code >> 4 & 7) ^ 4) - 3, significand: 1)
        return (code & 0x80 == 0 ? 1 : -1) * Double(16 + (code & 15)) / 16 * power
    }

    static func code(_ value: Double) -> UInt32? { all.firstIndex(of: value).map { UInt32($0) } }

    static func nearest(_ value: Double) -> InstructionRange {
        let below = all.filter { $0 <= value }.max(), above = all.filter { $0 >= value }.min()
        return .real(below: below ?? above ?? 0, above: above ?? below ?? 0)
    }
}
