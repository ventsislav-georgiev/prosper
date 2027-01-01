import Foundation

/// A row of the table of names: 16 bytes, its name in the block of all names.
struct ImageEntry {
    /// Nought when it has no place here.
    var address: UInt64
    /// In the block; before the names are read, in the file's table of texts.
    var start: UInt32
    var length: UInt16 = 0
    var marks: Marks

    struct Marks: OptionSet {
        let rawValue: UInt16
        static let data = Marks(rawValue: 1)
        static let imported = Marks(rawValue: 2)
        static let exported = Marks(rawValue: 4)
        static let elsewhere = Marks(rawValue: 8)
        static let resolver = Marks(rawValue: 16)
        /// A start of a function that no name was found for.
        static let nameless = Marks(rawValue: 32)
        static let placeless = Marks(rawValue: 64)
        /// Not from a table of names but from a class.
        static let method = Marks(rawValue: 128)
    }
}

enum ImageSort {
    /// Sorts in blocks and joins them, and asks between the blocks whether it is still wanted.
    static func sort<T>(_ all: inout [T], _ work: ImageWork, by less: (T, T) -> Bool) throws(ImageFault) {
        let count = all.count
        var run = 16_384, at = 0
        while at < count {
            let end = min(at + run, count)
            try work.step(end - at)
            all[at..<end].sort(by: less)
            at = end
        }
        while run < count {
            var next: [T] = []
            next.reserveCapacity(count)
            at = 0
            while at < count {
                let middle = min(at + run, count), end = min(middle + run, count)
                var left = at, right = middle
                while left < middle, right < end {
                    try work.step()
                    if less(all[right], all[left]) {
                        next.append(all[right])
                        right += 1
                    } else {
                        next.append(all[left])
                        left += 1
                    }
                }
                next.append(contentsOf: all[left..<middle])
                next.append(contentsOf: all[right..<end])
                at = end
            }
            all = next
            run *= 2
        }
    }
}

/// Where the sections lie, for many questions one after another.
struct ImageRooms {
    private let rooms: [(start: UInt64, end: UInt64, isCode: Bool)]

    init(_ head: ImageHead) {
        // The ends were checked when the segments were read.
        rooms = head.segments.flatMap(\.sections).filter { $0.size > 0 }.map { ($0.address, $0.address + $0.size, $0.isCode) }
            .sorted { $0.start < $1.start }
    }

    func isCode(_ address: UInt64) -> Bool {
        var low = 0, high = rooms.count
        while low < high {
            let middle = low + (high - low) / 2
            if rooms[middle].start <= address { low = middle + 1 } else { high = middle }
        }
        return low > 0 && address < rooms[low - 1].end && rooms[low - 1].isCode
    }
}

/// Reads the tables of one image, one after another; a damaged one is noted and leaves the others whole.
struct ImageNameReader {
    private let reader: ImageReader
    private let head: ImageHead
    private let rooms: ImageRooms
    private(set) var damage: [ImageDamage]
    /// All names, one behind the other.
    private(set) var block: [UInt8] = []
    private(set) var entries: [ImageEntry] = []
    /// Of functions, in order, each once.
    private(set) var starts: [UInt64] = []

    init(_ reader: ImageReader, _ head: ImageHead) {
        (self.reader, self.head, rooms, damage) = (reader, head, ImageRooms(head), head.damage.filter { $0.part != .libraries })
    }

    private var work: ImageWork { reader.work }

    private mutating func note(_ part: ImageDamage.Part, _ reason: ImageDamage.Reason) {
        let new = ImageDamage(part, reason)
        if !damage.contains(new) { damage.append(new) }
    }

    mutating func readAll() throws(ImageFault) {
        try readSymbols(stubs: try readStubs())
        try readExports()
        try readStarts()
    }

    // MARK: Table of names

    /// Which row of the table of names each stub is for, by row.
    private mutating func readStubs() throws(ImageFault) -> [(symbol: UInt32, address: UInt64)] {
        var result: [(symbol: UInt32, address: UInt64)] = []
        for section in head.segments.lazy.flatMap(\.sections) where section.isStubs && section.size > 0 {
            guard section.step > 0 else {
                note(.stubs, .contradiction)
                continue
            }
            let count = section.size / UInt64(section.step), first = UInt64(section.first)
            guard count <= UInt64(ImageLimit.stubs - result.count) else {
                note(.stubs, .overLimit)
                continue
            }
            guard let table = head.indirect, first + count <= table.size / 4,      // both under 2^33
                  let range = head.range(.init(offset: table.offset + first * 4, size: count * 4)) else {
                note(.stubs, .outside)
                continue
            }
            let bytes = try reader.bytes(range)
            if bytes.count < range.count { note(.stubs, .cutOff) }
            for number in 0..<bytes.count / 4 {
                try work.step()
                // The two highest bits: a stub for something without a name.
                guard let symbol = bytes.image32(number * 4), symbol & 0xC000_0000 == 0 else { continue }
                result.append((symbol, section.address + UInt64(number) * UInt64(section.step)))
            }
        }
        try ImageSort.sort(&result, work) { $0.symbol < $1.symbol }
        return result
    }

    private mutating func readSymbols(stubs: [(symbol: UInt32, address: UInt64)]) throws(ImageFault) {
        guard let (table, strings) = head.symbols, table.size > 0 else {
            if !stubs.isEmpty { note(.stubs, .outside) }
            return
        }
        guard table.size <= UInt64(ImageLimit.symbols) * 16 else { return note(.names, .overLimit) }
        guard let range = head.range(table), let texts = head.range(strings) else { return note(.names, .outside) }
        let sections = head.segments.flatMap(\.sections)
        var byNumber: [Int: ImageSection] = [:], found: [ImageEntry] = [], nextStub = 0, row: UInt32 = 0, at = range.lowerBound
        for section in sections { byNumber[section.number] = section }
        while at < range.upperBound {
            let want = min(65_536, range.upperBound - at)
            let bytes = try reader.bytes(at..<at + want)
            for number in 0..<bytes.count / 16 {
                try work.step()
                guard let text = bytes.image32(number * 16), let marks = bytes.image32(number * 16 + 4),
                      let value = bytes.image64(number * 16 + 8) else { break }
                while nextStub < stubs.count, stubs[nextStub].symbol == row {
                    if text != 0 { found.append(ImageEntry(address: stubs[nextStub].address, start: text, marks: .imported)) }
                    nextStub += 1
                }
                row += 1
                let type = marks & 0xFF
                // Not what is only there for a debugger, and nothing without a name.
                guard type & 0xE0 == 0, text != 0 else { continue }
                var own: ImageEntry.Marks = type & 0x11 == 1 ? .exported : []
                switch type & 0x0E {
                case 0x0E:
                    let address = value &+ head.slide, section = byNumber[Int(marks >> 8 & 0xFF)]
                    // A name may stand at the end of its section, or before the first one: the head of the file has one.
                    let isInside = section.map { address >= $0.address && address - $0.address <= $0.size } ?? false
                    guard isInside || head.spot(of: address) != nil else {
                        note(.names, .contradiction)
                        continue
                    }
                    if section?.isCode != true || !isInside { own.insert(.data) }
                    if head.kind == .object, marks & 0x0100_0000 != 0 { own.insert(.resolver) }
                    found.append(ImageEntry(address: address, start: text, marks: own))
                case 0x0A: found.append(ImageEntry(address: 0, start: text, marks: own.union([.elsewhere, .placeless])))
                default: break          // a name that is wanted from elsewhere, or a number that is no address
                }
            }
            guard bytes.count == Int(want) else {
                note(.names, .cutOff)
                break
            }
            at += want
        }
        if nextStub < stubs.count { note(.stubs, .outside) }
        try readTexts(texts, &found)
    }

    /// In the order they stand in the file: each piece of the texts, which can be a part of one for a whole system, is asked
    /// for once and none that no name is in.
    private mutating func readTexts(_ range: Range<UInt64>, _ found: inout [ImageEntry]) throws(ImageFault) {
        try ImageSort.sort(&found, work) { $0.start < $1.start }
        let piece: UInt64 = 1 << 16
        var held: [(number: UInt64, bytes: [UInt8])] = []
        entries.reserveCapacity(found.count)
        for var entry in found {
            let first = block.count
            var at = UInt64(entry.start), reason: ImageDamage.Reason? = .cutOff
            if at >= UInt64(range.count) { reason = .outside }
            while reason == .cutOff, at < UInt64(range.count) {
                let number = at / piece
                if !held.contains(where: { $0.number == number }) {
                    if held.count == 2 { held.removeFirst() }
                    let from = range.lowerBound + number * piece
                    held.append((number, try reader.bytes(from..<from + min(piece, range.upperBound - from))))
                }
                guard let bytes = held.first(where: { $0.number == number })?.bytes, Int(at % piece) < bytes.count else { break }
                let from = Int(at % piece)
                let length = bytes.withUnsafeBytes { all in
                    memchr(all.baseAddress! + from, 0, all.count - from).map { $0 - UnsafeMutableRawPointer(mutating: all.baseAddress! + from) }
                }
                let taken = length ?? bytes.count - from
                try work.step(taken / 16 + 1)
                guard block.count - first + taken <= ImageLimit.name else {
                    reason = .overLimit
                    break
                }
                block.append(contentsOf: bytes[from..<from + taken])
                if length != nil { reason = nil }
                at += UInt64(taken)
            }
            if let reason {
                note(.names, reason)
                block.removeLast(block.count - first)
                continue
            }
            guard block.count > first else { continue }
            guard block.count <= ImageLimit.names else {
                block.removeLast(block.count - first)
                return note(.names, .overLimit)
            }
            entry.start = UInt32(first)
            entry.length = UInt16(block.count - first)
            entries.append(entry)
        }
    }

    // MARK: Exported names

    /// A tree of beginnings: what a name says stands where its last letter leads. Each place is looked at once, so a
    /// circle ends; and since no byte belongs to two places, all of them together have no more bytes than the table.
    private mutating func readExports() throws(ImageFault) {
        guard let table = head.exports, table.size > 0 else { return }
        guard table.size <= ImageLimit.trieBytes else { return note(.exports, .overLimit) }
        guard let range = head.range(table) else { return note(.exports, .outside) }
        let bytes = try reader.bytes(range)
        if bytes.count < range.count { note(.exports, .cutOff) }
        guard !bytes.isEmpty else { return }
        let found = try walk(bytes)
        for reason in found { note(.exports, reason) }
    }

    private struct Branch {
        let place: Int
        /// How much of the name so far belongs to it, and the letters that lead to it.
        let kept: Int, label: Range<Int>
    }

    private mutating func walk(_ all: [UInt8]) throws(ImageFault) -> [ImageDamage.Reason] {
        var reasons: [ImageDamage.Reason] = [], name: [UInt8] = [], used = 0
        var seen = [UInt64](repeating: 0, count: all.count / 64 + 1)
        var open = [Branch(place: 0, kept: 0, label: 0..<0)]
        let count = all.count
        while let branch = open.popLast() {
            try work.step()
            let (word, bit) = (branch.place / 64, UInt64(1) << UInt64(branch.place % 64))
            guard seen[word] & bit == 0 else {
                reasons.append(.circle)
                continue
            }
            seen[word] |= bit
            name.removeLast(name.count - branch.kept)
            guard name.count + branch.label.count <= ImageLimit.name else {
                reasons.append(.overLimit)
                continue
            }
            name.append(contentsOf: all[branch.label])
            var at = branch.place
            let reason: ImageDamage.Reason? = all.withUnsafeBytes { bytes in
                guard let long = bytes.imageNumber(&at, end: count), long <= UInt64(count - at) else { return .cutOff }
                let end = at + Int(long)
                var isWrong = false
                if long > 0 { isWrong = !take(bytes, at, end, name) }
                at = end
                guard at < count else { return .cutOff }
                let edges = bytes[at]
                at += 1
                for _ in 0..<edges {
                    guard let zero = memchr(bytes.baseAddress! + at, 0, count - at) else { return .cutOff }
                    let stop = zero - UnsafeMutableRawPointer(mutating: bytes.baseAddress!)
                    let label = at..<stop
                    at = stop + 1
                    guard at < count, let next = bytes.imageNumber(&at, end: count) else { return .cutOff }
                    guard next < UInt64(count) else { return .outside }
                    open.append(Branch(place: Int(next), kept: name.count, label: label))
                }
                return isWrong ? .contradiction : nil
            }
            if let reason { reasons.append(reason) }
            used += at - branch.place
            try work.step((at - branch.place) / 16)
            guard used <= count else {
                reasons.append(.contradiction)
                break
            }
            guard block.count <= ImageLimit.names, entries.count <= ImageLimit.entries else {
                reasons.append(.overLimit)
                break
            }
        }
        return Array(Set(reasons))
    }

    /// False when it says what cannot be.
    private mutating func take(_ bytes: UnsafeRawBufferPointer, _ from: Int, _ end: Int, _ name: [UInt8]) -> Bool {
        var at = from
        guard !name.isEmpty, let flags = bytes.imageNumber(&at, end: end) else { return false }
        var entry = ImageEntry(address: 0, start: UInt32(truncatingIfNeeded: block.count), length: UInt16(name.count), marks: .exported)
        if flags & 8 != 0 {
            entry.marks.formUnion([.elsewhere, .placeless])
        } else {
            guard let offset = bytes.imageNumber(&at, end: end) else { return false }
            guard flags & 3 != 2 else { return true }       // a number that is no address
            let (place, isOver) = head.base.addingReportingOverflow(offset)
            guard !isOver, head.spot(of: place) != nil else { return false }
            entry.address = place
            if flags & 3 == 1 || !rooms.isCode(place) { entry.marks.insert(.data) }
            if flags & 0x30 != 0 { entry.marks.insert(.resolver) }
        }
        block.append(contentsOf: name)
        entries.append(entry)
        return true
    }

    // MARK: Starts of functions

    /// Each start is told by its distance from the one before, the first from the head.
    private mutating func readStarts() throws(ImageFault) {
        guard let table = head.starts, table.size > 0 else { return }
        guard table.size <= ImageLimit.startBytes else { return note(.starts, .overLimit) }
        guard let range = head.range(table) else { return note(.starts, .outside) }
        let bytes = try reader.bytes(range)
        if bytes.count < range.count { note(.starts, .cutOff) }
        var at = 0, address = head.base
        while at < bytes.count {
            try work.step()
            guard let distance = bytes.withUnsafeBytes({ $0.imageNumber(&at, end: $0.count) }) else { return note(.starts, .cutOff) }
            guard distance > 0 else { return }          // the rest only fills up
            let (next, isOver) = address.addingReportingOverflow(distance)
            guard !isOver, head.spot(of: next) != nil else { return note(.starts, .contradiction) }
            guard starts.count < ImageLimit.entries else { return note(.starts, .overLimit) }
            starts.append(next)
            address = next
        }
    }

    // MARK: Joined

    /// By address, then by name; the same name at the same place once, with the marks of both; then those without a place.
    /// The names stand in the block in that order too.
    mutating func join() throws(ImageFault) {
        try block.withUnsafeBufferPointer { block throws(ImageFault) in
            try ImageSort.sort(&entries, work) { a, b in
                let (first, second) = (a.marks.contains(.placeless), b.marks.contains(.placeless))
                if first != second { return second }
                if a.address != b.address { return a.address < b.address }
                return ImageTable.compare(block, a, b) < 0
            }
        }
        // Without a table of starts, the names of functions are the starts that are known.
        let isTold = !starts.isEmpty
        var joined: [ImageEntry] = [], names: [UInt8] = [], next = 0
        joined.reserveCapacity(entries.count + starts.count)
        names.reserveCapacity(block.count)
        func addNameless(before end: UInt64?) throws(ImageFault) {
            while isTold, next < starts.count, end.map({ starts[next] < $0 }) ?? true {
                try work.step()
                if joined.last.map({ $0.address != starts[next] || $0.marks.contains(.placeless) }) ?? true {
                    joined.append(ImageEntry(address: starts[next], start: 0, marks: .nameless))
                }
                next += 1
            }
        }
        for var entry in entries {
            try work.step()
            if let last = joined.last, last.address == entry.address, last.length == entry.length,
               last.marks.contains(.placeless) == entry.marks.contains(.placeless), !last.marks.contains(.nameless),
               names[Int(last.start)..<Int(last.start) + Int(last.length)]
                .elementsEqual(block[Int(entry.start)..<Int(entry.start) + Int(entry.length)]) {
                joined[joined.count - 1].marks.formUnion(entry.marks)
                continue
            }
            let isPlaced = !entry.marks.contains(.placeless)
            try addNameless(before: isPlaced ? entry.address : nil)
            let from = Int(entry.start)
            entry.start = UInt32(names.count)
            names.append(contentsOf: block[from..<from + Int(entry.length)])
            joined.append(entry)
            if !isTold, isPlaced, entry.marks.isDisjoint(with: [.data, .imported]), starts.last != entry.address {
                starts.append(entry.address)
            }
        }
        try addNameless(before: nil)
        (entries, block) = (joined, names)
    }
}
