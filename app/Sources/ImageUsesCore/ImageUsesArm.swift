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

    /// What `mark` and `read` note of a word; from `slot` on, which of the states kept for later belongs to it.
    enum Mark {
        static let none: UInt8 = 0
        /// Something may come here that brings nothing known.
        static let forget: UInt8 = 1
        static let slot: UInt8 = 2
        /// At the first word of a function: it jumps through a register, to places that nobody sees.
        static let unseen: UInt8 = 255
    }

    /// So many places ahead are remembered at once; what is known at one more is forgotten. LLDB needs 7.
    static let states = 64
    /// For each state 31 pages and, in place of the 32nd, a bit for each register whose page is known; the first is the present one.
    static let room = (states + 1) * 32

    /// Before any function of `count` words is read: where jumps go to that `read` does not see before it is there. That is
    /// backwards, and into another function.
    static func mark(_ words: UnsafePointer<UInt32>, count: Int, function: Range<Int>, marks: UnsafeMutablePointer<UInt8>) {
        let end = UInt64(count) << 2
        var next = function.lowerBound
        while next < function.upperBound {                      // plain loops and numbers: this is done for each word
            let index = next
            next += 1
            let word = words[index], top = word >> 24 & 0x7F
            guard top >= 0x14, top <= 0x57, top <= 0x17 || (top >= 0x34 && top <= 0x37) || top == 0x54 || top >= 0x56 else { continue }
            if top >= 0x56 {
                if word >> 25 == 0x6B, word >> 21 & 7 == 0 { marks[function.lowerBound] = Mark.unseen }
            } else if let (kind, target) = branch(word, at: UInt64(index) << 2), kind != .call, target < end {
                let place = Int(target >> 2)
                if place <= index || !function.contains(place), marks[place] == Mark.none { marks[place] = Mark.forget }
            }
        }
    }

    /// Of the registers in `mask`, those that have the same page in both.
    private static func same(_ mask: UInt32, _ one: UnsafeMutablePointer<UInt64>, _ other: UnsafeMutablePointer<UInt64>) -> UInt32 {
        var rest = mask, result = mask
        while rest != 0 {
            let register = rest.trailingZeroBitCount
            rest &= rest - 1
            if one[register] != other[register] { result &= ~(1 << UInt32(register)) }
        }
        return result
    }

    private static func copy(_ mask: UInt32, _ from: UnsafeMutablePointer<UInt64>, _ to: UnsafeMutablePointer<UInt64>) {
        var rest = mask
        while rest != 0 {
            let register = rest.trailingZeroBitCount
            rest &= rest - 1
            to[register] = from[register]
        }
    }

    /// One function: `count` words from `address` on. `marks` has a byte for each word, as `mark` left them; `pages` has `room`
    /// numbers, and what stands in them before does not matter. Where ways meet, a page stays known when every way brings the
    /// same one. `isPart`: a piece of a function, so that other pieces may jump here. `hasLandings`: when a call in it throws, it
    /// goes on at a place that nobody sees; that place may stand behind a call that never returns, with registers of its own.
    static func read(_ words: UnsafePointer<UInt32>, count: Int, at address: UInt64, isPart: Bool, hasLandings: Bool,
                     marks: UnsafeMutablePointer<UInt8>, pages: UnsafeMutablePointer<UInt64>, _ found: Found) {
        guard count > 0 else { return }
        let end = address &+ UInt64(count) << 2, isJoined = !isPart && marks[0] != Mark.unseen
        // Of which registers the page is known; those that came over a call in a function with landings; which states are free.
        var known: UInt32 = 0, doubtful: UInt32 = 0, free: UInt64 = .max
        // Whether the word before goes on to this one.
        var isReached = true
        func state(_ mark: UInt8) -> UnsafeMutablePointer<UInt64> { pages + (Int(mark - Mark.slot) + 1) * 32 }
        /// A jump forward brings what is known to its target.
        func bring(to place: Int) {
            let mark = marks[place], sure = isJoined ? known & ~doubtful : 0
            guard mark != Mark.forget else { return }
            if mark == Mark.none {
                guard sure != 0, free != 0 else { return marks[place] = Mark.forget }
                let slot = free.trailingZeroBitCount
                free &= free - 1
                marks[place] = Mark.slot + UInt8(slot)
                copy(sure, pages, state(marks[place]))
                state(marks[place])[31] = UInt64(sure)
            } else {
                let kept = state(mark), left = same(sure & UInt32(truncatingIfNeeded: kept[31]), pages, kept)
                kept[31] = UInt64(left)
                if left == 0 {
                    free |= 1 << UInt64(mark - Mark.slot)
                    marks[place] = Mark.forget
                }
            }
        }
        var next = 0
        while next < count {
            let index = next
            next += 1
            let word = words[index], here = address &+ UInt64(index) << 2, mark = marks[index]
            if mark != 0 || !isReached {
                if mark >= Mark.slot, mark != Mark.unseen {
                    let kept = state(mark), brought = UInt32(truncatingIfNeeded: kept[31])
                    if isReached {
                        known = same(known & ~doubtful & brought, pages, kept)
                    } else {
                        known = brought
                        copy(known, kept, pages)
                    }
                    free |= 1 << UInt64(mark - Mark.slot)
                } else {
                    known = 0                                   // who comes here may bring another page
                }
                (doubtful, isReached) = (0, true)
            }
            let top = word >> 24
            if top & 0x1F == 0x10 {                             // adr, adrp
                let distance = Int64(Int32(bitPattern: word << 8) >> 13) << 2 | Int64(word >> 29 & 3), register = Int(word & 31)
                if word >> 31 == 0 {
                    found(here, here &+ UInt64(bitPattern: distance), .data)
                    known &= ~(1 << UInt32(register))
                } else if register < 31 {
                    pages[register] = (here & ~0xFFF) &+ UInt64(bitPattern: distance << 12)
                    known |= 1 << UInt32(register)
                    doubtful &= ~(1 << UInt32(register))
                }
                continue
            }
            if let (kind, target) = branch(word, at: here) {
                found(here, target, kind)
                if kind == .call {
                    known &= 0x3FF8_0000                        // x19 to x29 come back as they were
                    if hasLandings { doubtful = known }
                    continue
                }
                if target > here, target < end { bring(to: Int(target - address) >> 2) }
                if kind == .jump { (known, isReached) = (0, false) }
                continue
            }
            if top & 0x3B == 0x18 {                             // a load beside the code
                found(here, here &+ UInt64(bitPattern: Int64(Int32(bitPattern: word << 8) >> 13) << 2), .data)
            }
            if top & 0xFC == 0xD4, top >= 0xD6 || word == 0xD420_0020 {
                // Through a register: a call, or away; or brk #1, where a compiler wants the program to end.
                if top >= 0xD6, word >> 21 & 7 == 1 {
                    known &= 0x3FF8_0000
                    if hasLandings { doubtful = known }
                } else {
                    (known, isReached) = (0, false)
                }
                continue
            }
            guard known != 0 else { continue }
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
