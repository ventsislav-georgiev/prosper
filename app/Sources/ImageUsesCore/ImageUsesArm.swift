import Foundation

/// The words of ARM code that name a place, without making a text of any of them.
enum ImageUsesArm {
    typealias Found = (_ user: UInt64, _ target: UInt64, _ kind: ImageUseKind) -> Void

    static func branch(_ word: UInt32, at address: UInt64) -> (kind: ImageUseKind, target: UInt64)? {
        func far(_ distance: Int32) -> UInt64 { address &+ UInt64(bitPattern: Int64(distance) << 2) }
        switch word >> 24 {
        case 0x94...0x97: return (.call, far(Int32(bitPattern: word << 6) >> 6))
        case 0x14...0x17: return (.jump, far(Int32(bitPattern: word << 6) >> 6))
        case 0x54:                                              // conditions 14 and 15 are "always"
            return (word & 0x1E == 0xE ? .jump : .conditionalJump, far(Int32(bitPattern: word << 8) >> 13))
        case 0x34, 0x35, 0xB4, 0xB5: return (.conditionalJump, far(Int32(bitPattern: word << 8) >> 13))
        case 0x36, 0x37, 0xB6, 0xB7: return (.conditionalJump, far(Int32(bitPattern: word << 13) >> 18))
        default: return nil
        }
    }

    /// The registers a word may write, one bit each. When in doubt, more: a page forgotten too early costs a reference, one
    /// kept too long gives a wrong one.
    static func written(_ word: UInt32) -> UInt32 {
        func bit(_ at: UInt32) -> UInt32 { (1 << (word >> at & 31)) & 0x7FFF_FFFF }
        switch word >> 25 & 0xF {
        case 0x8, 0x9: return bit(0)                            // with a number in it
        case 0x5, 0xD:                                          // between registers
            return word & 0x3FE0_0000 == 0x3A40_0000 ? 0 : bit(0)       // ccmp has flags there
        case 0x7, 0xF:                                          // fmov, fcvt; umov, smov; else a vector register
            return word & 0x7F00_FC00 == 0x1E00_0000 || word & 0x7F00_0000 == 0x1E00_0000 && word >> 21 & 1 == 0
                || word & 0xBFE0_EC00 == 0x0E00_2C00 ? bit(0) : 0
        case 0xA, 0xB:                                          // mrs, sysl
            return word & 0xFFE0_0000 == 0xD520_0000 ? bit(0) : 0
        case 0x4, 0x6, 0xC, 0xE:
            let isVector = word >> 26 & 1 == 1
            switch word >> 28 & 3 {
            case 0:                                             // exclusive, compare and swap (pairs too); ld1 and its kind
                if isVector { return word >> 23 & 1 == 1 ? bit(5) : 0 }
                let status = bit(16), both = bit(0) | bit(10)
                return (both | status | (both | status) << 1) & 0x7FFF_FFFF
            case 1:
                if word >> 24 & 1 == 0 { return isVector ? 0 : bit(0) }        // a load beside the code
                return bit(0) | bit(5) | bit(16)                // copies, tags, ldapur
            case 2:                                             // pairs
                let back = word >> 23 & 1 == 1 ? bit(5) : 0
                return back | (isVector || word >> 22 & 1 == 0 ? 0 : bit(0) | bit(10))
            default:
                if word >> 24 & 1 == 1 { return isVector || word >> 22 & 3 == 0 ? 0 : bit(0) }
                let isWide = word >> 21 & 1 == 1, low = word >> 10 & 3
                let back = low == 3 || (low == 1 && !isWide) ? bit(5) : 0
                let isStore = word >> 22 & 3 == 0 && !(isWide && low != 2)
                return back | (isVector || isStore ? 0 : bit(0))
            }
        default: return bit(0)                                  // SVE and what is not known
        }
    }

    /// One function: `count` words from `address` on. `marks` has room for a byte for each word and `pages` for 32 numbers;
    /// what stands in them before does not matter.
    static func read(_ words: UnsafePointer<UInt32>, count: Int, at address: UInt64, marks: UnsafeMutablePointer<UInt8>,
                     pages: UnsafeMutablePointer<UInt64>, _ found: Found) {
        let end = address &+ UInt64(count) << 2
        marks.update(repeating: 0, count: count)
        for index in 0..<count {
            let word = words[index], top = word >> 24 & 0x7F
            guard top >= 0x14, top <= 0x17 || (top >= 0x34 && top <= 0x37) || top == 0x54 else { continue }
            if let (kind, target) = branch(word, at: address &+ UInt64(index) << 2), kind != .call, target >= address, target < end {
                marks[Int(target - address) >> 2] = 1
            }
        }
        // Of which registers the page is known.
        var known: UInt32 = 0
        for index in 0..<count {
            let word = words[index], here = address &+ UInt64(index) << 2
            if marks[index] != 0 { known = 0 }                  // who jumps here may bring another page
            let top = word >> 24
            if top & 0x1F == 0x10 {                             // adr, adrp
                let distance = Int64(Int32(bitPattern: word << 8) >> 13) << 2 | Int64(word >> 29 & 3), register = Int(word & 31)
                if word >> 31 == 0 {
                    found(here, here &+ UInt64(bitPattern: distance), .data)
                    known &= ~(1 << UInt32(register))
                } else if register < 31 {
                    pages[register] = (here & ~0xFFF) &+ UInt64(bitPattern: distance << 12)
                    known |= 1 << UInt32(register)
                }
                continue
            }
            if let (kind, target) = branch(word, at: here) {
                found(here, target, kind)
                if kind == .call { known &= 0x3FF8_0000 }       // x19 to x29 come back as they were
                if kind == .jump { known = 0 }                  // what follows is reached from elsewhere
                continue
            }
            if top & 0x3B == 0x18 {                             // a load beside the code
                found(here, here &+ UInt64(bitPattern: Int64(Int32(bitPattern: word << 8) >> 13) << 2), .data)
            }
            guard known != 0 else { continue }
            if word & 0xFE00_0000 == 0xD600_0000 {              // through a register: a call, or away
                known = word >> 21 & 7 == 1 ? known & 0x3FF8_0000 : 0
                continue
            }
            if top == 0xD4 {                                    // the system may answer in any of these
                known &= 0x3FF8_0000
                continue
            }
            let base = Int(word >> 5 & 31)
            if known >> UInt32(base) & 1 == 1 {
                if word & 0xFFC0_0000 == 0x9100_0000 {          // add, not shifted
                    found(here, pages[base] &+ UInt64(word >> 10 & 0xFFF), .data)
                } else if word & 0x3B00_0000 == 0x3900_0000 {   // a load or store with a distance
                    let isLong = word >> 26 & 1 == 1 && word >> 23 & 1 == 1 && word >> 30 == 0
                    found(here, pages[base] &+ UInt64(word >> 10 & 0xFFF) << UInt64(isLong ? 4 : word >> 30), .data)
                }
            }
            known &= ~written(word)
        }
    }
}
