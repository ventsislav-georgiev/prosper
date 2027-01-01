import Foundation
import InstructionCore

/// Which bits of an instruction say where something lies. All others say what it does.
enum CodeAddressParts {
    struct Piece: Equatable {
        let bytes: [UInt8]
        /// 1 in each bit that counts.
        let mask: [UInt8]
    }

    // MARK: ARM

    private static let call: UInt32 = 0xFC00_0000, short: UInt32 = 0xFF00_001F, bit: UInt32 = 0xFFF8_001F
    private static let page: UInt32 = 0x9F00_001F, inPage: UInt32 = 0xFFC0_03FF
    private static let armMasks: Set<UInt32> = [.max, call, short, bit, page, inPage]

    /// What counts in a word that stands alone.
    static func arm(_ word: UInt32) -> UInt32 {
        let top = word >> 24
        if top & 0x1F == 0x10 { return page }                                                       // adr, adrp
        if top & 0x7C == 0x14 { return call }                                                       // b, bl
        if top == 0x54 || top & 0x7E == 0x34 || top & 0x3B == 0x18 { return short }                 // b.cond, cbz, cbnz; a load beside the code
        if top & 0x7E == 0x36 { return bit }                                                        // tbz, tbnz
        return .max
    }

    /// Of instructions side by side, in their order, as far as they can be read. An add, load or store that counts from a register with
    /// the page of an adrp before it holds the rest of an address. In doubt a number stays: a place is then not found, but never a wrong one.
    static func arm(_ all: [Instruction]) -> [Piece?] {
        var pages: Set<UInt32> = []
        return all.map { one in
            guard one.kind != .unreadable, one.bytes.count == 4 else {
                pages = []
                return nil
            }
            let word = one.bytes.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, top = word >> 24
            var mask = arm(word)
            if pages.contains(word >> 5 & 31), word & 0xFFC0_0000 == 0x9100_0000 || word & 0x3B00_0000 == 0x3900_0000 { mask = inPage }
            switch one.kind {
            case .call: pages = pages.filter { (19...28).contains($0) }                              // these come back as they were
            case .jump, .return: pages = []                                                         // who comes behind it came another way
            default:
                if top == 0xD4 { pages = pages.filter { (19...28).contains($0) } }                   // the system may answer in any other
                for name in one.registersWritten { if let number = number(name) { pages.remove(number) } }
                if let memory = one.memory, memory.writeBack != .none, let number = memory.base.flatMap(number) { pages.remove(number) }
                if top & 0x9F == 0x90, word & 31 != 31 { pages.insert(word & 31) }
            }
            return Piece(bytes: one.bytes, mask: (0..<4).map { UInt8(truncatingIfNeeded: mask >> ($0 * 8)) })
        }
    }

    /// Of x8 and w8 the 8.
    private static func number(_ register: String) -> UInt32? {
        guard let letter = register.first, letter == "x" || letter == "w" else { return nil }
        return UInt32(register.dropFirst())
    }

    // MARK: Intel

    /// Nil when it cannot be read, or its distance does not stand where it has to.
    static func intel(_ one: Instruction) -> Piece? {
        guard one.kind != .unreadable else { return nil }
        let bytes = one.bytes, count = bytes.count
        var mask = [UInt8](repeating: 0xFF, count: count)
        let code = bytes.firstIndex { !prefixes.contains($0) } ?? count
        if let memory = one.memory, memory.base == "rip" || memory.base == "eip" {
            guard let at = form(bytes, code), at + 5 <= count, bytes[at] & 0xC7 == 5, distance(bytes[(at + 1)..<(at + 5)]) == memory.distance else { return nil }
            for byte in (at + 1)..<(at + 5) { mask[byte] = 0 }
        }
        if [.jump, .conditionalJump, .call].contains(one.kind), let target = one.target {
            let isShort = code < count && (bytes[code] == 0xEB || (0x70...0x7F).contains(bytes[code]) || (0xE0...0xE3).contains(bytes[code]))
            let size = isShort ? 1 : 4
            guard count > size, distance(bytes.suffix(size)) == Int64(bitPattern: target &- one.address &- UInt64(count)) else { return nil }
            for byte in (count - size)..<count { mask[byte] = 0 }
        }
        return Piece(bytes: bytes, mask: mask)
    }

    private static let prefixes: Set<UInt8> = [0x66, 0x67, 0xF0, 0xF2, 0xF3, 0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65]

    /// Where the byte stands that says how the operands are told; the distance follows it.
    private static func form(_ bytes: [UInt8], _ code: Int) -> Int? {
        var at = code
        if at < bytes.count, bytes[at] & 0xF0 == 0x40 { at += 1 }
        guard at + 1 < bytes.count else { return nil }
        switch bytes[at] {
        case 0xC5: return at + 3
        case 0xC4: return at + 4
        case 0x62: return at + 5
        case 0x0F: return at + (bytes[at + 1] == 0x38 || bytes[at + 1] == 0x3A ? 3 : 2)
        default: return at + 1
        }
    }

    /// 1 or 4 bytes with a sign.
    private static func distance(_ bytes: ArraySlice<UInt8>) -> Int64 {
        let bits = bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return CodeValueType.signed(bits, bytes.count)
    }

    // MARK: From a file

    /// Whether code can have such a mask: one that leaves out more would fit in many places, or in a wrong one.
    static func isMask(_ mask: [UInt8], as processor: InstructionProcessor) -> Bool {
        if processor != .x86_64 {
            guard mask.count % 4 == 0 else { return false }
            return stride(from: 0, to: mask.count, by: 4).allSatisfy { at in
                armMasks.contains(mask[at..<(at + 4)].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            }
        }
        // An instruction never begins with a distance, so two of them never touch.
        guard mask.first == 0xFF, mask.allSatisfy({ $0 == 0xFF || $0 == 0 }) else { return false }
        return mask.split(separator: 0xFF).allSatisfy { $0.count == 1 || $0.count == 4 }
    }
}
