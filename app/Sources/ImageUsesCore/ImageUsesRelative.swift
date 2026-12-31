import Foundation

/// Pointers of 32 bits, counted from the place each one stands at: the lists of Swift's types and Objective-C's small method
/// lists. Read are the sections whose layout is known here; of the others a result says that they were not read.
enum ImageUsesRelative {
    enum Form: Equatable, Sendable {
        /// One pointer after another; the lowest bit says that it goes to a slot, the next one belongs to the kind.
        case marked
        /// One pointer after another.
        case plain
        case builtins, fields, associated, captures, payloads, methods
    }

    static func form(of section: String) -> Form? {
        switch section {
        case "__swift5_types", "__swift5_types2", "__swift5_protos": .marked
        case "__swift5_proto", "__swift_as_entry", "__swift_as_ret", "__swift_as_cont": .plain
        case "__swift5_builtin": .builtins
        case "__swift5_fieldmd": .fields
        case "__swift5_assocty": .associated
        case "__swift5_capture": .captures
        case "__swift5_mpenum": .payloads
        case "__objc_methlist": .methods
        default: nil
        }
    }

    /// Relative pointers are in it too, in a layout that is not known here. `__swift5_reflstr` has texts alone.
    static func isUnknown(_ section: String) -> Bool {
        section == "__constg_swiftt" || (section.hasPrefix("__swift5_") || section.hasPrefix("__swift_as_")) && section != "__swift5_reflstr" && form(of: section) == nil
    }

    /// `count` rows of so many 32-bit words; a bit of `pointers` for each word that is one.
    struct Run: Equatable {
        let count, words: Int
        let pointers: UInt32
        /// Counts have 32 bits and rows five words at most, so no sum of these runs over.
        var bytes: Int { count * words * 4 }

        static let nothing = Run(0, 1, 0)

        init(_ count: Int, _ words: Int, _ pointers: UInt32) { (self.count, self.words, self.pointers) = (count, words, pointers) }
    }

    /// What stands together, from one place on.
    struct Block: Equatable {
        let head, first, second: Run
        /// Something in it is counted from a place that only the system knows.
        var hasUnread = false
        var bytes: Int { head.bytes + first.bytes + second.bytes }

        init(_ head: Run, _ first: Run = .nothing, _ second: Run = .nothing, hasUnread: Bool = false) {
            (self.head, self.first, self.second, self.hasUnread) = (head, first, second, hasUnread)
        }
    }

    /// `words` are the next four, noughts behind the end; `left` is what the section has from here on. Nil when this is not
    /// what the layout says, or does not fit: nothing behind it can be trusted.
    static func block(_ form: Form, _ words: (UInt32, UInt32, UInt32, UInt32), left: Int) -> Block? {
        let block: Block
        switch form {
        case .marked, .plain:
            guard left >= 4 else { return nil }
            block = Block(Run(left / 4, 1, 1))
        case .builtins:                                         // name, size, alignment, step, spare values
            guard left >= 20 else { return nil }
            block = Block(Run(left / 20, 5, 1))
        case .fields:                                           // type, parent, kind and size of a row, count; flags, type, name
            guard left >= 16, words.2 >> 16 == 12 else { return nil }
            block = Block(Run(1, 4, 0b11), Run(Int(words.3), 3, 0b110))
        case .associated:                                       // type, protocol, count, size of a row; name, type
            guard left >= 16, words.3 == 8 else { return nil }
            block = Block(Run(1, 4, 0b11), Run(Int(words.2), 2, 0b11))
        case .captures:                                         // three counts; types; type and where it comes from
            guard left >= 12 else { return nil }
            block = Block(Run(1, 3, 0), Run(Int(words.0), 1, 1), Run(Int(words.1), 2, 0b11))
        case .payloads:                                         // type; words of bits, their number in the upper half of the first
            guard left >= 8, words.1 >> 16 > 0 else { return nil }
            block = Block(Run(1, 1, 1), Run(Int(words.1 >> 16), 1, 0))
        case .methods:                                          // flags and size of a row, count; name, types, code
            guard left >= 4 else { return nil }
            if words.0 == 0 {                                   // up to the next multiple of 8
                block = Block(Run(1, 1, 0))
            } else {
                guard left >= 8, words.0 & 0xBFFF_FFFC == 0x8000_000C else { return nil }
                // In the shared cache a name may be counted from the first of all names.
                let isShared = words.0 >> 30 & 1 == 1
                block = Block(Run(1, 2, 0), Run(Int(words.1), 3, isShared ? 0b110 : 0b111), hasUnread: isShared && words.1 > 0)
            }
        }
        return block.bytes <= left ? block : nil
    }

    /// Where a pointer at `place` leads; nil for none. One through a slot leads to the slot.
    static func target(_ word: UInt32, at place: UInt64, _ form: Form) -> UInt64? {
        let distance = form == .marked ? word & ~3 : word
        return distance == 0 ? nil : place &+ UInt64(bitPattern: Int64(Int32(bitPattern: distance)))
    }
}
