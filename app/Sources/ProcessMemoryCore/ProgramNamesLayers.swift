import Foundation

/// An image without its table of names: what is left are its exported names and the starts of its functions, which are
/// short and lie together. For the first layer; the bytes of the table are never asked for.
struct ProgramExportsSource: ImageSource {
    private let source: any ImageSource
    private let left: [Range<UInt64>]

    init(_ source: any ImageSource, _ head: ImageHead) {
        self.source = source
        left = [head.symbols?.table, head.indirect].compactMap { $0 }.compactMap(head.range)
    }

    func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        guard !left.contains(where: { $0.contains(offset) }) else { return 0 }
        return try source.read(offset, into: buffer)
    }

    /// Without that of the tables which were left out.
    static func damage(_ table: ImageTable?) -> [ImageDamage] { (table?.damage ?? []).filter { $0.part != .names && $0.part != .stubs } }
}

/// Finds a name by its readable form. The forms themselves are not kept, there can be hundreds of thousands: only a number
/// made of each, and the row it belongs to.
struct ProgramReadableIndex: Sendable, PointerMapPrivate {
    private struct Entry {
        let hash: UInt64
        let row: UInt32
    }

    private let entries: [Entry]

    init(_ table: ImageTable, isWanted: @escaping () -> Bool) throws(ImageFault) {
        let work = ImageWork(isWanted)
        var found: [Entry] = []
        for row in 0..<table.count {
            // A readable form takes up to some hundred microseconds: 64 of them between two questions.
            try work.step(256)
            guard let name = table.name(row), !name.isNameless, name.address != nil else { continue }
            let text = ImageReadable.text(name.name)
            if text != name.name { found.append(Entry(hash: Self.hash(text), row: UInt32(row))) }
        }
        try ImageSort.sort(&found, work) { ($0.hash, $0.row) < ($1.hash, $1.row) }
        entries = found
    }

    /// The same names in a table whose rows were moved, in the same order.
    init(_ other: ProgramReadableIndex, moved: [UInt32]) {
        entries = other.entries.map { Entry(hash: $0.hash, row: moved[Int($0.row)]) }
    }

    var bytes: Int { entries.count * MemoryLayout<Entry>.stride }

    func addresses(of text: String, in table: ImageTable) -> [UInt64] {
        let wanted = Self.hash(text)
        var low = 0, high = entries.count
        while low < high {
            let middle = low + (high - low) / 2
            if entries[middle].hash < wanted { low = middle + 1 } else { high = middle }
        }
        // Two forms can have the same number.
        return entries[low...].prefix { $0.hash == wanted }.compactMap { entry in
            guard let name = table.name(Int(entry.row)), ImageReadable.text(name.name) == text else { return nil }
            return name.address
        }
    }

    /// FNV-1a: the same in each run, so a row can rely on it.
    static func hash(_ text: String) -> UInt64 {
        text.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
    }
}
