import Foundation

/// #3186: what a pointer map holds. All of it is private (addresses, paths, a person's names), so none of these types
/// says more than its own name when it lands in a text, or in a debugger, which asks the mirror.
public protocol PointerMapPrivate: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

public extension PointerMapPrivate {
    var description: String { "\(Self.self)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// One place that held an address: where it stands and where it points, without signature bits.
public struct PointerPair: Hashable, Sendable, PointerMapPrivate {
    public let place: UInt64
    public let value: UInt64

    public init(place: UInt64, value: UInt64) { (self.place, self.value) = (place, value) }
}

public struct PointerMapAccess: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let read = PointerMapAccess(rawValue: 1)
    public static let write = PointerMapAccess(rawValue: 2)
    public static let run = PointerMapAccess(rawValue: 4)
}

public struct PointerMapSegment: Equatable, Sendable, PointerMapPrivate {
    public let name: String
    public let start: UInt64
    public let length: UInt64
    public let access: PointerMapAccess

    public init(name: String, start: UInt64, length: UInt64, access: PointerMapAccess) {
        (self.name, self.start, self.length, self.access) = (name, start, length, access)
    }
}

/// A `PlaceEntry` and what it does not have: the file's UUID, whether it is Apple's, and its segments.
public struct PointerMapLibrary: Equatable, Sendable, PointerMapPrivate {
    public let entry: PlaceEntry
    public let uuid: UUID?
    public let isApple: Bool
    public let segments: [PointerMapSegment]

    public init(entry: PlaceEntry, uuid: UUID?, isApple: Bool, segments: [PointerMapSegment]) {
        (self.entry, self.uuid, self.isApple, self.segments) = (entry, uuid, isApple, segments)
    }
}

public struct PointerMapRegion: Equatable, Sendable, PointerMapPrivate {
    public enum Tag: UInt32, CaseIterable, Sendable { case other, heap, stack }
    public let start: UInt64
    public let length: UInt64
    public let tag: Tag
    public let access: PointerMapAccess

    public init(start: UInt64, length: UInt64, tag: Tag, access: PointerMapAccess) {
        (self.start, self.length, self.tag, self.access) = (start, length, tag, access)
    }

    /// The last address in it. Nil when it is empty or runs over the last address there is.
    var last: UInt64? {
        guard length > 0 else { return nil }
        let (last, over) = start.addingReportingOverflow(length - 1)
        return over ? nil : last
    }
}

/// A row of the person's list and the address it had when the map was made.
public struct PointerMapName: Equatable, Sendable, PointerMapPrivate {
    public let row: KeptID
    public let name: String
    public let address: UInt64

    public init(row: KeptID, name: String, address: UInt64) { (self.row, self.name, self.address) = (row, name, address) }
}

/// An address told by a segment: indexes into `PointerMap.libraries` and its `segments`.
public struct PointerMapSpot: Hashable, Sendable, PointerMapPrivate {
    public let library: Int
    public let segment: Int
    public let offset: UInt64

    public init(library: Int, segment: Int, offset: UInt64) {
        (self.library, self.segment, self.offset) = (library, segment, offset)
    }
}

public enum PointerMapFault: Error, Equatable, CaseIterable, Sendable {
    case missing, cannotRead, notAMap, newer, damaged
    case folder, cannotWrite, diskFull, tooLarge, notWhole, closed, cancelled

    init(_ fault: OldValueFault) {
        self = switch (fault.step, fault.code) {
        case (_, ENOSPC), (_, EDQUOT): .diskFull
        case (.folder, _), (.create, _): .folder
        case (.write, _), (.read, _): .cannotWrite
        }
    }
}

public enum PointerMapWords {
    public static func fault(_ fault: PointerMapFault) -> String {
        switch fault {
        case .missing: "This saved map is no longer there."
        case .cannotRead: "This saved map cannot be read."
        case .notAMap: "This file is not a saved map."
        case .newer: "This map was saved by a newer version of Prosper."
        case .damaged: "This saved map is damaged."
        case .folder: "The folder for saved maps cannot be used."
        case .cannotWrite: "The map could not be saved."
        case .diskFull: "There is not enough free space to save this map."
        case .tooLarge: "This map would be larger than the limit."
        case .notWhole: "The parts of this map do not fit together, so it was not saved."
        case .closed: "This map takes no more parts."
        case .cancelled: "This was cancelled."
        }
    }
}

// MARK: The layout

/// The file, all numbers with the lowest byte first:
///
///     head        256 bytes, see `encoded`
///     by value    16 bytes a pair: value, place; sorted by both
///     by place    16 bytes a pair: place, value; sorted by both
///     libraries   path, name, start, size, flags, UUID, count of segments, then each: name, start, length, access
///     regions     24 bytes each: start, length, tag, access; sorted, none over another
///     names       row, address, name
///
/// Each part begins where the one before it ends and the last ends with the file, so counts and lengths alone give every
/// place. The places are in the file too and have to be exactly those. A text is its length in 4 bytes, then UTF-8.
struct PointerMapHead: Equatable {
    static let size = 256
    static let pairSize = 16
    static let regionSize = 24
    static let version: UInt32 = 1
    /// All parts but the pairs together. They are held in memory; the pairs are not.
    static let tableLimit = 64 << 20
    /// These three keep their place in every later version, so that a newer file can be told from a damaged one.
    private static let mark = Array("PrsprMap".utf8)
    private static let byteOrder: UInt32 = 0x0A0B_0C0D
    private static let sumAt = size - 8

    struct Part: Equatable { var place, length, count: UInt64 }
    struct Table: Equatable { var length: UInt64 = 0, count: UInt64 = 0 }

    var madeMilliseconds: Int64 = 0
    var mask: UInt64 = .max
    var program: UUID?
    var pairs: UInt64 = 0
    /// Of all pairs, in whatever order: see `PointerKey.mixed`.
    var pairSum: UInt64 = 0
    var tableSum: UInt64 = 0
    var libraries = Table(), regions = Table(), names = Table()

    /// The five parts and the length of the file. Nil when any of it runs over.
    var layout: (parts: [Part], total: UInt64)? {
        let (pairBytes, over) = pairs.multipliedReportingOverflow(by: UInt64(Self.pairSize))
        guard !over else { return nil }
        var parts: [Part] = [], at = UInt64(Self.size)
        for (length, count) in [(pairBytes, pairs), (pairBytes, pairs), (libraries.length, libraries.count),
                                (regions.length, regions.count), (names.length, names.count)] {
            parts.append(Part(place: at, length: length, count: count))
            let (end, over) = at.addingReportingOverflow(length)
            guard !over else { return nil }
            at = end
        }
        return (parts, at)
    }

    func encoded() -> [UInt8]? {
        guard let layout else { return nil }
        var out = Self.opening(mark: Self.mark, version: Self.version)
        out.put(madeMilliseconds)
        out.put(mask)
        out.put(program)
        out.put(pairSum)
        out.put(tableSum)
        out.put(layout.total)
        for part in layout.parts { out.put(part.place); out.put(part.length); out.put(part.count) }
        return Self.sealed(out)
    }

    // The shell of a head, the same for every kind of file here: its mark first, the sum of the rest last.

    static func opening(mark: [UInt8], version: UInt32) -> PointerMapBytes {
        var out = PointerMapBytes()
        out.bytes = mark
        out.put(byteOrder)
        out.put(version)
        return out
    }

    static func sealed(_ head: PointerMapBytes) -> [UInt8] {
        var out = head
        out.bytes += [UInt8](repeating: 0, count: sumAt - out.bytes.count)
        out.put(out.bytes.withUnsafeBytes(sum))
        return out.bytes
    }

    /// `file`: the whole file. Gives what comes after the version.
    static func reader(of file: UnsafeRawBufferPointer, mark: [UInt8], newest: UInt32) throws(PointerMapFault) -> PointerMapReader {
        var from = PointerMapReader(file)
        guard file.count >= mark.count, file.prefix(mark.count).elementsEqual(mark) else { throw .notAMap }
        from.at = mark.count
        guard try from.number(UInt32.self) == byteOrder else { throw .notAMap }
        let version = try from.number(UInt32.self)
        guard version <= newest else { throw .newer }
        guard version == newest, file.count >= size else { throw .damaged }
        guard sum(UnsafeRawBufferPointer(rebasing: file[..<sumAt]))
                == UInt64(littleEndian: file.loadUnaligned(fromByteOffset: sumAt, as: UInt64.self)) else { throw .damaged }
        return from
    }

    static func milliseconds(_ date: Date) -> Int64 { Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()) ?? 0 }

    /// `file`: the whole file. Everything the head says about places is compared with the real length here.
    init(reading file: UnsafeRawBufferPointer) throws(PointerMapFault) {
        var from = try Self.reader(of: file, mark: Self.mark, newest: Self.version)
        madeMilliseconds = try from.number(Int64.self)
        mask = try from.number(UInt64.self)
        program = try from.uuid()
        pairSum = try from.number(UInt64.self)
        tableSum = try from.number(UInt64.self)
        let total = try from.number(UInt64.self)
        var parts: [Part] = []
        for _ in 0..<5 {
            parts.append(Part(place: try from.number(), length: try from.number(), count: try from.number()))
        }
        pairs = parts[0].count
        libraries = Table(length: parts[2].length, count: parts[2].count)
        regions = Table(length: parts[3].length, count: parts[3].count)
        names = Table(length: parts[4].length, count: parts[4].count)
        guard let layout, layout.parts == parts, layout.total == total, total == UInt64(file.count),
              let tables = tableRange(in: file.count), tables.count <= Self.tableLimit else { throw .damaged }
    }

    init() {}

    /// The three tables together.
    func tableRange(in length: Int) -> Range<Int>? {
        guard let layout, let first = Int(exactly: layout.parts[2].place), first <= length else { return nil }
        return first..<length
    }

    /// FNV-1a. Finds damage, not intent: who writes a file can write its sum too, so nothing is trusted because of it.
    static func sum(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
        var sum: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes { sum = (sum ^ UInt64(byte)) &* 0x100_0000_01B3 }
        return sum
    }
}

/// A pair as it lies in a part: what the part is sorted by comes first.
struct PointerKey: Comparable {
    var first: UInt64
    var second: UInt64

    static func < (a: PointerKey, b: PointerKey) -> Bool {
        a.first < b.first || a.first == b.first && a.second < b.second
    }

    var swapped: PointerKey { PointerKey(first: second, second: first) }

    /// Added up over all pairs, it is the same for the same pairs in any order.
    static func mixed(place: UInt64, value: UInt64) -> UInt64 {
        var z = place &* 0x9E37_79B9_7F4A_7C15 ^ (value << 32 | value >> 32)
        z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
        return z ^ z >> 31
    }
}

struct PointerMapBytes {
    var bytes: [UInt8] = []

    mutating func put(_ number: some FixedWidthInteger) {
        withUnsafeBytes(of: number.littleEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func put(_ uuid: UUID?) {
        put(UInt64(uuid == nil ? 0 : 1))
        withUnsafeBytes(of: (uuid ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))).uuid) { bytes.append(contentsOf: $0) }
    }

    mutating func put(_ text: String) throws(PointerMapFault) {
        guard let count = UInt32(exactly: text.utf8.count) else { throw .tooLarge }
        put(count)
        bytes.append(contentsOf: text.utf8)
    }
}

/// Reads one thing after the other and never past the end: what is not there is damage.
struct PointerMapReader {
    private let bytes: UnsafeRawBufferPointer
    var at = 0

    init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    var isAtEnd: Bool { at == bytes.count }

    mutating func number<T: FixedWidthInteger>(_: T.Type = T.self) throws(PointerMapFault) -> T {
        guard bytes.count - at >= MemoryLayout<T>.size else { throw .damaged }
        defer { at += MemoryLayout<T>.size }
        return T(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: T.self))
    }

    mutating func uuid() throws(PointerMapFault) -> UUID? {
        let has = try number(UInt64.self)
        guard has <= 1, bytes.count - at >= 16 else { throw .damaged }
        defer { at += 16 }
        return has == 0 ? nil : UUID(uuid: bytes.loadUnaligned(fromByteOffset: at, as: uuid_t.self))
    }

    mutating func text() throws(PointerMapFault) -> String {
        let count = Int(try number(UInt32.self))
        guard bytes.count - at >= count else { throw .damaged }
        defer { at += count }
        let part = bytes[at..<at + count], text = String(decoding: part, as: UTF8.self)
        guard text.utf8.elementsEqual(part) else { throw .damaged }
        return text
    }
}

/// The parts that are not pairs. Both the writer and the opener go through `isWhole`.
struct PointerMapTables: Equatable {
    var libraries: [PointerMapLibrary] = []
    var regions: [PointerMapRegion] = []
    var names: [PointerMapName] = []

    var program: PointerMapLibrary? { libraries.first { $0.entry.isProgram } }

    /// One program at most, no segment over the last address, regions in order and none over another.
    var isWhole: Bool {
        guard libraries.count(where: { $0.entry.isProgram }) <= 1 else { return false }
        for segment in libraries.lazy.flatMap(\.segments) where segment.length > 0 {
            guard !segment.start.addingReportingOverflow(segment.length - 1).overflow else { return false }
        }
        var before: UInt64?
        for region in regions {
            guard let last = region.last, before.map({ $0 < region.start }) ?? true else { return false }
            before = last
        }
        return true
    }

    /// The bytes of all three, and the head's words about them.
    func encoded(into head: inout PointerMapHead) throws(PointerMapFault) -> [UInt8] {
        var out = PointerMapBytes()
        for library in libraries {
            try out.put(library.entry.path)
            try out.put(library.entry.name)
            out.put(library.entry.start)
            out.put(library.entry.size)
            out.put(UInt32((library.entry.isProgram ? 1 : 0) | (library.isApple ? 2 : 0)))
            out.put(library.uuid)
            guard let count = UInt32(exactly: library.segments.count) else { throw .tooLarge }
            out.put(count)
            for segment in library.segments {
                try out.put(segment.name)
                out.put(segment.start)
                out.put(segment.length)
                out.put(segment.access.rawValue)
            }
        }
        head.libraries = .init(length: UInt64(out.bytes.count), count: UInt64(libraries.count))
        for region in regions {
            out.put(region.start)
            out.put(region.length)
            out.put(region.tag.rawValue)
            out.put(region.access.rawValue)
        }
        let beforeNames = out.bytes.count
        head.regions = .init(length: UInt64(regions.count * PointerMapHead.regionSize), count: UInt64(regions.count))
        for name in names {
            out.put(name.row.number)
            out.put(name.address)
            try out.put(name.name)
        }
        head.names = .init(length: UInt64(out.bytes.count - beforeNames), count: UInt64(names.count))
        guard out.bytes.count <= PointerMapHead.tableLimit else { throw .tooLarge }
        head.tableSum = out.bytes.withUnsafeBytes(PointerMapHead.sum)
        head.program = program?.uuid
        return out.bytes
    }

    /// `bytes`: the three tables, as long as the head says together. A count is never a size to set room aside for: each
    /// entry has to be there.
    init(reading bytes: UnsafeRawBufferPointer, head: PointerMapHead) throws(PointerMapFault) {
        guard PointerMapHead.sum(bytes) == head.tableSum else { throw .damaged }
        var from = PointerMapReader(bytes)
        func reached(_ length: UInt64) throws(PointerMapFault) {
            guard UInt64(from.at) == length else { throw .damaged }
        }
        var left = head.libraries.count
        while left > 0 {
            left -= 1
            let path = try from.text(), name = try from.text()
            let start = try from.number(UInt64.self), size = try from.number(UInt64.self), flags = try from.number(UInt32.self)
            guard flags <= 3 else { throw .damaged }
            let uuid = try from.uuid()
            var segments: [PointerMapSegment] = [], segmentsLeft = try from.number(UInt32.self)
            while segmentsLeft > 0 {
                segmentsLeft -= 1
                segments.append(PointerMapSegment(name: try from.text(), start: try from.number(), length: try from.number(),
                                                  access: .init(rawValue: try from.number())))
            }
            libraries.append(PointerMapLibrary(
                entry: PlaceEntry(name: name, path: path, start: start, size: size, isProgram: flags & 1 != 0),
                uuid: uuid, isApple: flags & 2 != 0, segments: segments))
        }
        try reached(head.libraries.length)
        left = head.regions.count
        while left > 0 {
            left -= 1
            let start = try from.number(UInt64.self), length = try from.number(UInt64.self)
            guard let tag = PointerMapRegion.Tag(rawValue: try from.number()) else { throw .damaged }
            regions.append(PointerMapRegion(start: start, length: length, tag: tag, access: .init(rawValue: try from.number())))
        }
        // No overflow: the head's layout has added these up.
        try reached(head.libraries.length + head.regions.length)
        left = head.names.count
        while left > 0 {
            left -= 1
            let row = KeptID(number: try from.number()), address = try from.number(UInt64.self)
            names.append(PointerMapName(row: row, name: try from.text(), address: address))
        }
        guard from.isAtEnd, isWhole, head.program == program?.uuid else { throw .damaged }
    }

    init(libraries: [PointerMapLibrary], regions: [PointerMapRegion], names: [PointerMapName]) {
        self.libraries = libraries
        self.regions = regions.sorted { $0.start < $1.start }
        self.names = names
    }
}
