import Foundation

public struct ImageName: Equatable, Sendable, PointerMapPrivate {
    public enum Kind: Sendable { case function, data, imported }

    /// As it stands in the file. A stranger's text: `ImageReadable.shown` makes what may be drawn of it.
    public let name: String
    /// Nil for a name that this file only passes on from another library.
    public let address: UInt64?
    /// Says nothing of a name that is elsewhere.
    public let kind: Kind
    public let isExported: Bool
    /// It is in another library, which is not looked for.
    public let isElsewhere: Bool
    /// What it stands for is chosen when the program starts; the address is only that of the way there.
    public let hasResolver: Bool
    /// No name stands in the file; this one was made from the place.
    public let isNameless: Bool
}

/// A name and how far behind it an address is.
public struct ImageNear: Equatable, Sendable, PointerMapPrivate {
    public let name: ImageName
    public let offset: UInt64

    /// "name + 0x1c"
    public var text: String { offset == 0 ? name.name : "\(name.name) + 0x\(String(offset, radix: 16))" }
}

public struct ImageFunction: Equatable, Sendable, PointerMapPrivate {
    public let start: UInt64
    /// Up to so many bytes: no file tells the size. It is the distance to the next start, or to the end of the section.
    public let upTo: UInt64
}

/// The names of one image and the starts of its functions, for questions from both sides. Never changes: any thread may ask.
///
/// Rows are numbered by address; names without a place are the last ones.
public struct ImageTable: Sendable, PointerMapPrivate {
    public let head: ImageHead
    /// Of the head and of all tables.
    public let damage: [ImageDamage]
    /// In order.
    public let starts: [UInt64]
    private let entries: [ImageEntry]
    private let block: [UInt8]
    /// The rows with a name of the file, by that name.
    private let byName: [UInt32]
    /// Rows before this one have an address.
    private let placed: Int

    public init(_ head: ImageHead, from source: any ImageSource, isWanted: @escaping () -> Bool = { true }) throws(ImageFault) {
        try self.init(head, ImageReader(source: source, work: ImageWork(isWanted)))
    }

    init(_ head: ImageHead, _ reader: ImageReader) throws(ImageFault) {
        var names = ImageNameReader(reader, head)
        try names.readAll()
        try names.join()
        let (entries, block) = (names.entries, names.block)
        var byName = entries.indices.filter { !entries[$0].marks.contains(.nameless) }.map { UInt32($0) }
        try block.withUnsafeBufferPointer { block throws(ImageFault) in
            try ImageSort.sort(&byName, reader.work) { a, b in
                let order = Self.compare(block, entries[Int(a)], entries[Int(b)])
                return order == 0 ? a < b : order < 0
            }
        }
        (self.head, self.entries, self.block, self.byName) = (head, entries, block, byName)
        (damage, starts) = (names.damage, names.starts)
        placed = Self.first(entries.count) { entries[$0].marks.contains(.placeless) }
    }

    private init(_ old: ImageTable, _ entries: [ImageEntry], _ block: [UInt8], _ byName: [UInt32], placed: Int, damage: [ImageDamage]) {
        (head, starts, self.entries, self.block, self.byName) = (old.head, old.starts, entries, block, byName)
        (self.placed, self.damage) = (placed, damage)
    }

    /// #3424: with the methods of its classes. At each address the names of the tables come first, then those of methods that
    /// the tables do not have; only a row without a name goes where a method has one. `moved`: the new number of each old
    /// row, or of the row that stands in its place.
    func joined(_ classes: ImageClasses, _ work: ImageWork) throws(ImageFault) -> (table: ImageTable, moved: [UInt32]) {
        let new = classes.entries
        var rows: [ImageEntry] = [], names = block, moved: [UInt32] = [], added: [UInt32] = [], next = 0
        rows.reserveCapacity(entries.count + new.count)
        moved.reserveCapacity(entries.count)
        func add() {
            var entry = new[next]
            let from = Int(entry.start)
            // Both blocks are under 257 MB.
            entry.start = UInt32(names.count)
            names.append(contentsOf: classes.block[from..<from + Int(entry.length)])
            added.append(UInt32(rows.count))
            rows.append(entry)
            next += 1
        }
        var row = 0
        while row < placed {
            let address = entries[row].address
            while next < new.count, new[next].address < address {
                try work.step()
                add()
            }
            var end = row + 1
            while end < placed, entries[end].address == address { end += 1 }
            try work.step(end - row)
            let isFilled = entries[row].marks.contains(.nameless) && next < new.count && new[next].address == address
            for number in row..<end {
                moved.append(UInt32(rows.count))
                if !isFilled { rows.append(entries[number]) }
            }
            // Both are in the order of their letters.
            while next < new.count, new[next].address == address {
                try work.step()
                var order: Int32 = -1
                while row < end {
                    order = Self.compare(letters(entries[row]), classes.block[Int(new[next].start)..<Int(new[next].start) + Int(new[next].length)])
                    if order >= 0 { break }
                    row += 1
                }
                if order == 0 { next += 1 } else { add() }
            }
            row = end
        }
        while next < new.count {
            try work.step()
            add()
        }
        let placed = rows.count
        for number in self.placed..<entries.count {
            moved.append(UInt32(rows.count))
            rows.append(entries[number])
        }
        // The old rows are in the order of their names already, and stay in it.
        var byName: [UInt32] = []
        byName.reserveCapacity(self.byName.count + added.count)
        try names.withUnsafeBufferPointer { names throws(ImageFault) in
            func isBefore(_ a: UInt32, _ b: UInt32) -> Bool {
                let order = Self.compare(names, rows[Int(a)], rows[Int(b)])
                return order == 0 ? a < b : order < 0
            }
            try ImageSort.sort(&added, work, by: isBefore)
            var next = 0
            for old in self.byName {
                try work.step()
                let own = moved[Int(old)]
                while next < added.count, isBefore(added[next], own) {
                    byName.append(added[next])
                    next += 1
                }
                byName.append(own)
            }
            byName += added[next...]
        }
        return (ImageTable(self, rows, names, byName, placed: placed, damage: damage + classes.damage), moved)
    }

    private static func compare(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> Int32 {
        a.withUnsafeBytes { a in b.withUnsafeBytes { compare(a, $0) } }
    }

    /// What it holds in memory, about.
    public var bytes: Int { entries.count * MemoryLayout<ImageEntry>.stride + block.count + byName.count * 4 + starts.count * 8 }

    // MARK: By number

    public var count: Int { entries.count }

    public func name(_ number: Int) -> ImageName? {
        guard entries.indices.contains(number) else { return nil }
        let entry = entries[number], marks = entry.marks
        return ImageName(name: marks.contains(.nameless) ? made(entry) : String(decoding: letters(entry), as: UTF8.self),
                         address: marks.contains(.placeless) ? nil : entry.address,
                         kind: marks.contains(.imported) ? .imported : marks.contains(.data) ? .data : .function,
                         isExported: marks.contains(.exported), isElsewhere: marks.contains(.elsewhere),
                         hasResolver: marks.contains(.resolver), isNameless: marks.contains(.nameless))
    }

    /// Those of the numbers that there are.
    public func names(_ numbers: Range<Int>) -> [ImageName] { numbers.clamped(to: 0..<count).compactMap(name) }

    private func letters(_ entry: ImageEntry) -> ArraySlice<UInt8> { block[Int(entry.start)..<Int(entry.start) + Int(entry.length)] }

    /// Counted from the head, so it is the same in each run of the program.
    private func made(_ entry: ImageEntry) -> String { "sub_" + String(entry.address &- head.base, radix: 16) }

    // MARK: By address

    /// The nearest name at or before the address, in the same section and no further off than `within`.
    public func near(_ address: UInt64, within: UInt64 = 1 << 20) -> ImageNear? {
        guard let spot = head.spot(of: address) else { return nil }
        var after = Self.first(placed) { entries[$0].address > address }
        guard after > 0 else { return nil }
        let place = entries[after - 1].address
        guard address - place <= within, let other = head.spot(of: place), other.segment == spot.segment,
              other.section == spot.section else { return nil }
        if entries[after - 1].marks.contains(.method) {
            // Those of the tables come before the methods, and one of them is the name. Of methods alone it is the first.
            let methods = Self.first(placed) { entries[$0].address > place || (entries[$0].address == place && entries[$0].marks.contains(.method)) }
            guard methods > 0, entries[methods - 1].address == place else {
                return name(methods).map { ImageNear(name: $0, offset: address - place) }
            }
            after = methods
        }
        // Of several names, one that others may use; a file can give one place any number of them.
        var best = after - 1
        for number in stride(from: after - 1, through: max(0, after - 64), by: -1) {
            guard entries[number].address == place else { break }
            if entries[number].marks.contains(.exported) || !entries[best].marks.contains(.exported) { best = number }
        }
        return name(best).map { ImageNear(name: $0, offset: address - place) }
    }

    /// The function an address lies in, when its start is known.
    public func function(at address: UInt64) -> ImageFunction? {
        let after = Self.first(starts.count) { starts[$0] > address }
        guard after > 0, let spot = head.spot(of: address), let own = head.spot(of: starts[after - 1]),
              own.segment == spot.segment, own.section == spot.section else { return nil }
        let start = starts[after - 1], end = head.end(of: own)
        return ImageFunction(start: start, upTo: (after < starts.count ? min(end, starts[after]) : end) - start)
    }

    // MARK: By name

    /// Every place with exactly this name, "sub_1c0" too, in order; also the stubs over which a library calls a function of
    /// its own. None for a name that is only passed on, or whose bytes are no text.
    public func addresses(of name: String) -> [UInt64] {
        let wanted = Array(name.utf8)
        func order(_ number: Int) -> Int32 {
            let own = letters(entries[Int(byName[number])])
            return own.withUnsafeBytes { a in wanted.withUnsafeBytes { Self.compare(a, $0) } }
        }
        let from = Self.first(byName.count) { order($0) >= 0 }
        var result: [UInt64] = []
        for number in from..<byName.count {
            guard order(number) == 0 else { break }
            let entry = entries[Int(byName[number])]
            if !entry.marks.contains(.placeless) { result.append(entry.address) }
        }
        if result.isEmpty, name.hasPrefix("sub_"), let offset = UInt64(name.dropFirst(4), radix: 16) {
            let address = head.base &+ offset, at = Self.first(placed) { entries[$0].address >= address }
            if at < placed, entries[at].address == address, entries[at].marks.contains(.nameless), made(entries[at]) == name {
                result = [address]
            }
        }
        return result
    }

    static let longestFilter = 1_024

    /// The numbers of all rows whose name holds the text, A and a being one letter. Nil when it was no longer wanted.
    public func numbers(holding text: String, isWanted: @escaping () -> Bool = { true }) -> [Int]? {
        let wanted = text.utf8.prefix(Self.longestFilter + 1).map(Self.small), work = ImageWork(isWanted)
        guard wanted.count <= Self.longestFilter else { return [] }
        do throws(ImageFault) {
            return try block.withUnsafeBufferPointer { block throws(ImageFault) in
                let block = UnsafeRawBufferPointer(block)
                var result: [Int] = []
                for (number, entry) in entries.enumerated() {
                    try work.step(Int(entry.length) / 16 + 1)
                    let isFound = if entry.marks.contains(.nameless) {
                        Array(made(entry).utf8).withUnsafeBytes { Self.holds($0, wanted) }
                    } else {
                        Self.holds(UnsafeRawBufferPointer(rebasing: block[Int(entry.start)..<Int(entry.start) + Int(entry.length)]), wanted)
                    }
                    if isFound { result.append(number) }
                }
                return result
            }
        } catch { return nil }
    }

    private static func small(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte | 32 : byte }

    private static func holds(_ name: UnsafeRawBufferPointer, _ wanted: [UInt8]) -> Bool {
        guard let first = wanted.first else { return true }
        guard name.count >= wanted.count else { return false }
        var at = 0
        let last = name.count - wanted.count
        while at <= last {
            if small(name[at]) == first {
                var same = 1
                while same < wanted.count, small(name[at + same]) == wanted[same] { same += 1 }
                if same == wanted.count { return true }
            }
            at += 1
        }
        return false
    }

    // MARK: Order

    /// The first number that fits, when all after it do; `count` when none does.
    private static func first(_ count: Int, where fits: (Int) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = low + (high - low) / 2
            if fits(middle) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    static func compare(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer) -> Int32 {
        let order = a.isEmpty || b.isEmpty ? 0 : memcmp(a.baseAddress!, b.baseAddress!, min(a.count, b.count))
        return order != 0 ? order : a.count < b.count ? -1 : a.count > b.count ? 1 : 0
    }

    static func compare(_ block: UnsafeBufferPointer<UInt8>, _ a: ImageEntry, _ b: ImageEntry) -> Int32 {
        guard a.length > 0, b.length > 0, let base = block.baseAddress else { return Int32(a.length) - Int32(b.length) }
        let order = memcmp(base + Int(a.start), base + Int(b.start), Int(min(a.length, b.length)))
        return order != 0 ? order : Int32(a.length) - Int32(b.length)
    }
}
