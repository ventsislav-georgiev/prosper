import Foundation

/// #3193: how a search whose paths were kept has ended.
public enum PointerResultsEnd: UInt32, CaseIterable, Sendable {
    case done, cancelled
    /// The most paths were given. There may be more.
    case limit
    case stopped
    /// The file or the disk had no room for more. What was found before that is there.
    case disk

    public init(_ end: PointerSearchOutcome.End) {
        self = switch end {
        case .done: .done
        case .cancelled: .cancelled
        case .limit: .limit
        case .stopped: .stopped
        }
    }
}

/// #3480: what the paths of a file were last checked against.
public struct PointerResultsChecked: Equatable, Sendable, PointerMapPrivate {
    /// A saved map, and not a program that was running.
    public let isMap: Bool
    /// When that map was made, or the check.
    public let at: Date
    /// The program's own file in it.
    public let program: UUID?
    /// Where the paths led. Nil: something else than an address was asked for.
    public let address: UInt64?
}

/// A segment paths start in.
public struct PointerResultsSegment: Hashable, Sendable, PointerMapPrivate {
    public let name: String
    /// How many segments of the same name the library has before this one. Hardly ever more than 0.
    public let before: Int
    /// #3258: how far from its library this segment began: `PointerMapSegment.start` less `PlaceEntry.start`, both addresses
    /// in the running program when the map was made. To be shown and never to find a segment by: another version of the
    /// library has other distances.
    public let distance: UInt64

    public init(name: String, before: Int = 0, distance: UInt64) {
        (self.name, self.before, self.distance) = (name, before, distance)
    }

    /// `number` is one of the library's segments. Nil: it begins before its library.
    init?(_ number: Int, of library: PointerMapLibrary) {
        let segment = library.segments[number]
        let (distance, under) = segment.start.subtractingReportingOverflow(library.entry.start)
        guard !under else { return nil }
        self.init(name: segment.name, before: library.segments[..<number].count { $0.name == segment.name }, distance: distance)
    }

    /// Bytes in the file.
    var size: UInt64 { UInt64(4 + name.utf8.count + 4 + 8) }
}

/// A library paths start in, with those of its segments they start in, each in the order in which it was first met.
public struct PointerResultsLibrary: Equatable, Sendable, PointerMapPrivate {
    public let path: String
    public let name: String
    public let uuid: UUID?
    public let isProgram: Bool
    public let isApple: Bool
    public internal(set) var segments: [PointerResultsSegment] = []

    init(path: String, name: String, uuid: UUID?, isProgram: Bool, isApple: Bool) {
        (self.path, self.name, self.uuid, self.isProgram, self.isApple) = (path, name, uuid, isProgram, isApple)
    }

    init(_ library: PointerMapLibrary) {
        self.init(path: library.entry.path, name: library.entry.name, uuid: library.uuid,
                  isProgram: library.entry.isProgram, isApple: library.isApple)
    }

    /// Bytes in the file without the segments.
    var size: UInt64 { UInt64(4 + path.utf8.count + 4 + name.utf8.count + 4 + 24 + 4) }
}

/// A `PointerPath` out of a file. A type of its own, because `library` and `segment` are numbers in the file's own table
/// and mean something else in every map: `PointerResultsMatch` leads back to one.
public struct PointerResultsPath: Hashable, Sendable, PointerMapPrivate {
    public let library: Int
    public let segment: Int
    /// From the start of the segment.
    public let offset: UInt64
    public let offsets: [Int64]

    public init(library: Int, segment: Int, offset: UInt64, offsets: [Int64]) {
        (self.library, self.segment, self.offset, self.offsets) = (library, segment, offset, offsets)
    }
}

public enum PointerResultsWords {
    public static func fault(_ fault: PointerMapFault) -> String {
        switch fault {
        case .missing: "These saved paths are no longer there."
        case .cannotRead: "These saved paths cannot be read."
        case .notAMap: "This file does not hold saved paths."
        case .newer: "These paths were saved by a newer version of Prosper."
        case .damaged: "These saved paths are damaged."
        case .folder: "The folder for saved paths cannot be used."
        case .cannotWrite: "The paths could not be saved."
        case .diskFull: "There is not enough free space to save paths."
        case .tooLarge: "The limit for the file is too small to save paths."
        case .notWhole: "A path does not fit the map or the settings, so nothing was saved."
        case .closed: "These saved paths take no more."
        case .cancelled: "This was cancelled."
        }
    }
}

// MARK: The layout

/// The file, all numbers with the lowest byte first:
///
///     head        256 bytes, see `encoded`
///     rows        16 bytes and 8 for each step the settings allow (`PointerResultsRow`)
///     settings    as they are encoded, JSON
///     libraries   path, name, flags, UUID, count of segments, then each: name, how many of that name come before,
///                 distance from the start of the library (8 bytes)
///
/// Each part begins where the one before it ends and the last ends with the file. The rows come first because which
/// libraries occur is known only after the last one.
struct PointerResultsHead: Equatable {
    /// Still 1 with the distances of #3258: until then nothing in Prosper had written such a file.
    static let version: UInt32 = 1
    static let settingsLimit: UInt64 = 1 << 16
    /// A map's tables have more in them, so what comes out of a map always fits.
    static let tableLimit = UInt64(PointerMapHead.tableLimit) + settingsLimit
    private static let mark = Array("PrsprPth".utf8)

    var mapMilliseconds: Int64 = 0
    var program: UUID?
    var target: UInt64 = 0
    var end = PointerResultsEnd.done
    var depth: UInt32 = 1
    var count: UInt64 = 0
    /// Of all rows in their order: see `PointerResultsRow.sum`.
    var rowSum: UInt64 = 0
    var settingsLength: UInt64 = 0
    var libraries = PointerMapHead.Table()
    var tableSum: UInt64 = 0
    /// #3479: how many starts of the program its paths have lived through. It stands behind all else in the head, where a file
    /// from before has zeros and an older Prosper does not look, so the version stays. 0: not told.
    var starts: UInt32 = 0
    /// #3480: behind `starts`, in what version 1 keeps free too.
    var checked: PointerResultsChecked?

    /// Where the settings and the libraries begin, and the length of the file. Nil when any of it runs over.
    var layout: (settings: UInt64, libraries: UInt64, total: UInt64)? {
        let (rows, over) = count.multipliedReportingOverflow(by: PointerResultsRow.size(depth: Int(depth)))
        guard !over else { return nil }
        var ends: [UInt64] = [UInt64(PointerMapHead.size)]
        for length in [rows, settingsLength, libraries.length] {
            let (end, over) = (ends.last ?? 0).addingReportingOverflow(length)
            guard !over else { return nil }
            ends.append(end)
        }
        return (ends[1], ends[2], ends[3])
    }

    func encoded() -> [UInt8]? {
        guard let layout else { return nil }
        var out = PointerMapHead.opening(mark: Self.mark, version: Self.version)
        out.put(mapMilliseconds)
        out.put(program)
        out.put(target)
        out.put(end.rawValue)
        out.put(depth)
        out.put(count)
        out.put(rowSum)
        out.put(settingsLength)
        out.put(libraries.length)
        out.put(libraries.count)
        out.put(tableSum)
        out.put(layout.total)
        out.put(starts)
        if let checked {
            out.put(UInt32(checked.isMap ? 2 : 1))
            out.put(UInt32(checked.address == nil ? 0 : 1))
            out.put(PointerMapHead.milliseconds(checked.at))
            out.put(checked.program)
            out.put(checked.address ?? 0)
        }
        return PointerMapHead.sealed(out)
    }

    init() {}

    /// `file`: the whole file. Everything the head says about lengths is compared with the real one here.
    init(reading file: UnsafeRawBufferPointer) throws(PointerMapFault) {
        var from = try PointerMapHead.reader(of: file, mark: Self.mark, newest: Self.version)
        mapMilliseconds = try from.number()
        program = try from.uuid()
        target = try from.number()
        guard let end = PointerResultsEnd(rawValue: try from.number()) else { throw .damaged }
        self.end = end
        depth = try from.number()
        count = try from.number()
        rowSum = try from.number()
        settingsLength = try from.number()
        libraries = .init(length: try from.number(), count: try from.number())
        tableSum = try from.number()
        let total = try from.number(UInt64.self)
        starts = try from.number()
        let checkedBy = try from.number(UInt32.self), hasAddress = try from.number(UInt32.self)
        guard checkedBy <= 2, hasAddress <= 1 else { throw .damaged }
        if checkedBy > 0 {
            let milliseconds = try from.number(Int64.self), program = try from.uuid(), address = try from.number(UInt64.self)
            checked = PointerResultsChecked(isMap: checkedBy == 2, at: Date(timeIntervalSince1970: Double(milliseconds) / 1000),
                                            program: program, address: hasAddress == 1 ? address : nil)
        }
        // Before the layout: this is what makes a row's size a small number.
        guard PointerSearchSettings.depths.contains(Int(depth)) else { throw .damaged }
        guard let layout, layout.total == total, total == UInt64(file.count), settingsLength <= Self.settingsLimit,
              total - layout.settings <= Self.tableLimit else { throw .damaged }
    }
}

/// What a row is made of: words of 8 bytes. The first holds the library (24 bits), the segment (32) and the count of
/// offsets (8), the second the start's offset, then come the offsets in the order in which one follows them; those a path
/// does not have are 0.
enum PointerResultsRow {
    /// Depth 5: 56 bytes, a million paths 56 MB.
    static func size(depth: Int) -> UInt64 { UInt64(16 + 8 * depth) }

    /// `library` and `segment` fit: the limit of the tables is below 2^24 libraries and 2^32 segments.
    static func first(library: Int, segment: Int, count: Int) -> UInt64 {
        UInt64(library) | UInt64(segment) << 24 | UInt64(count) << 56
    }

    static func parts(ofFirst word: UInt64) -> (library: Int, segment: Int, count: Int) {
        (Int(word & 0xFF_FFFF), Int(word >> 24 & 0xFFFF_FFFF), Int(word >> 56))
    }

    /// Each word in turn, so rows that changed places are found too. By chance and not by proof.
    static func sum(_ sum: UInt64, _ word: UInt64) -> UInt64 { PointerKey.mixed(place: word, value: sum) }
}

/// What stands behind the rows.
struct PointerResultsTables: Equatable {
    var settings: PointerSearchSettings
    var libraries: [PointerResultsLibrary] = []

    static func encoded(_ settings: PointerSearchSettings) throws(PointerMapFault) -> [UInt8] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        do { return [UInt8](try encoder.encode(settings)) } catch { throw .notWhole }
    }

    /// The bytes of both, and the head's words about them.
    func encoded(into head: inout PointerResultsHead) throws(PointerMapFault) -> [UInt8] {
        var out = PointerMapBytes()
        out.bytes = try Self.encoded(settings)
        head.settingsLength = UInt64(out.bytes.count)
        for library in libraries {
            try out.put(library.path)
            try out.put(library.name)
            out.put(UInt32((library.isProgram ? 1 : 0) | (library.isApple ? 2 : 0)))
            out.put(library.uuid)
            out.put(UInt32(clamping: library.segments.count))
            for segment in library.segments {
                try out.put(segment.name)
                out.put(UInt32(clamping: segment.before))
                out.put(segment.distance)
            }
        }
        head.libraries = .init(length: UInt64(out.bytes.count) - head.settingsLength, count: UInt64(libraries.count))
        head.tableSum = out.bytes.withUnsafeBytes(PointerMapHead.sum)
        return out.bytes
    }

    /// `bytes`: both, as long as the head says. A count is never a size to set room aside for: each entry has to be there.
    init(reading bytes: UnsafeRawBufferPointer, head: PointerResultsHead) throws(PointerMapFault) {
        guard PointerMapHead.sum(bytes) == head.tableSum, let length = Int(exactly: head.settingsLength),
              length <= bytes.count else { throw .damaged }
        do {
            settings = try JSONDecoder().decode(PointerSearchSettings.self, from: Data(bytes[..<length]))
        } catch {
            throw error as? PointerSearchFault == .newer ? .newer : .damaged
        }
        guard settings.faults.isEmpty, settings.depth == Int(head.depth) else { throw .damaged }
        var from = PointerMapReader(bytes), left = head.libraries.count
        from.at = length
        while left > 0 {
            left -= 1
            let path = try from.text(), name = try from.text(), flags = try from.number(UInt32.self)
            guard flags <= 3 else { throw .damaged }
            var library = PointerResultsLibrary(path: path, name: name, uuid: try from.uuid(), isProgram: flags & 1 != 0,
                                                isApple: flags & 2 != 0)
            var segmentsLeft = try from.number(UInt32.self)
            while segmentsLeft > 0 {
                segmentsLeft -= 1
                library.segments.append(PointerResultsSegment(name: try from.text(), before: Int(try from.number(UInt32.self)),
                                                              distance: try from.number()))
            }
            libraries.append(library)
        }
        guard from.isAtEnd, libraries.count(where: \.isProgram) <= 1 else { throw .damaged }
    }

    init(settings: PointerSearchSettings) { self.settings = settings }
}
