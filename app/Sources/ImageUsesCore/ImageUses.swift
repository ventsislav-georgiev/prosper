import Foundation
import ProcessMemoryCore

/// #3414: who uses an address of a library, found in its bytes alone. It opens no program and no file.
public enum ImageUseKind: UInt32, CaseIterable, Sendable {
    /// A call; the way back is kept.
    case call
    case jump
    case conditionalJump
    /// Code that names a place: it reads, writes or only takes the address.
    case data
    /// A pointer that stands in the library's data.
    case pointer
}

/// Why a result may lack something. What it has is right all the same.
public struct ImageUsesGaps: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let stopped = ImageUsesGaps(rawValue: 1)
    public static let targetGone = ImageUsesGaps(rawValue: 2)
    public static let references = ImageUsesGaps(rawValue: 4)
    public static let texts = ImageUsesGaps(rawValue: 8)
    public static let bytes = ImageUsesGaps(rawValue: 16)
    public static let unreadable = ImageUsesGaps(rawValue: 32)
    public static let encrypted = ImageUsesGaps(rawValue: 64)
    public static let pointerForm = ImageUsesGaps(rawValue: 128)
    public static let pointers = ImageUsesGaps(rawValue: 256)
    public static let longFunction = ImageUsesGaps(rawValue: 512)
    public static let longText = ImageUsesGaps(rawValue: 1_024)
    public static let starts = ImageUsesGaps(rawValue: 2_048)
    public static let relativePointers = ImageUsesGaps(rawValue: 4_096)

    static let all: [ImageUsesGaps] = [.stopped, .targetGone, .references, .texts, .bytes, .unreadable, .encrypted, .pointerForm,
                                       .pointers, .longFunction, .longText, .starts, .relativePointers]

    /// A sentence for each.
    public var words: [String] { Self.all.filter(contains).map(Self.word) }

    private static func word(_ gap: ImageUsesGaps) -> String {
        switch gap {
        case .stopped: "This was cancelled. What was ready until then is here."
        case .targetGone: "The program ended before everything was read."
        case .references: "There are more references than the limit. The rest was left out."
        case .texts: "There are more texts than the limit. The rest was left out."
        case .bytes: "The library is larger than the limit. The rest was not read."
        case .unreadable: "Some of its bytes could not be read."
        case .encrypted: "A part of the file is encrypted and was left out."
        case .pointerForm: "Pointers in the data of this file are written in a way that cannot be read here."
        case .pointers: "The list of pointers in the data is damaged."
        case .longFunction: "A function is longer than the limit. Some of its references may be missing."
        case .longText: "A text is longer than the limit and was left out."
        case .relativePointers: "Some short pointers in Swift's and Objective-C's lists of types and methods are not followed."
        default: "It does not say where its functions start."
        }
    }
}

public enum ImageUsesFault: Error, CaseIterable, Sendable {
    /// Its segments together have more bytes than a place can count.
    case tooLarge
    case otherProcessor
    // Of a kept result.
    case notKept, otherVersion, otherLibrary, damaged, overLimit
    /// Without a build id nobody can say which library a kept result belongs to.
    case noBuildID

    public var words: String {
        switch self {
        case .tooLarge: "This library is too large to be read."
        case .otherProcessor: "This was made for a processor that cannot be read here."
        case .notKept: "This is not a kept result."
        case .otherVersion: "This was kept by another version of Prosper."
        case .otherLibrary: "This was kept for another library or another version of it."
        case .damaged: "This kept result is damaged."
        case .overLimit: "This kept result is larger than the limit."
        case .noBuildID: "This library has no build id, so its result cannot be kept."
        }
    }
}

public struct ImageUsesSettings: Equatable, Sendable {
    public static let mostReferences = 32 << 20, mostTexts = 8 << 20, mostBytes: UInt64 = 2 << 30, mostThreads = 64
    /// The fewest letters that make a text.
    public static let shortestText = 4

    public var threads: Int
    public var shortestText: Int
    public var references: Int
    public var texts: Int
    public var bytes: UInt64

    public init(threads: Int = 1, shortestText: Int = shortestText, references: Int = mostReferences, texts: Int = mostTexts,
                bytes: UInt64 = mostBytes) {
        self.threads = min(max(threads, 1), Self.mostThreads)
        self.shortestText = min(max(shortestText, 1), 1_024)
        self.references = min(max(references, 0), Self.mostReferences)
        self.texts = min(max(texts, 0), Self.mostTexts)
        self.bytes = min(bytes, Self.mostBytes)
    }
}

/// Bytes read of those there are. Told from several threads: a smaller number may come after a larger one.
public struct ImageUsesProgress: Equatable, Sendable {
    public enum Stage: Sendable { case code, texts }
    public let stage: Stage
    public let done, total: UInt64
}

enum ImageUsesLimit {
    static let piece: UInt64 = 256 << 10
    static let function: UInt64 = 4 << 20
    static let pointedText = 4_096
    static let commands: UInt32 = 8 << 20
    static let table: UInt32 = 64 << 20
    static let imports: UInt32 = 1 << 20
    static let nameBytes = 64 << 20
    static let name = 4_096
    static let starts = 16 << 20
    static let page = 1_000
    /// Of one function, for a hint.
    static let hint = 4_096
}

/// One reference: 12 bytes. Places are numbers of `ImageUsesLayout`.
struct ImageUseRow: Equatable {
    var user, target, kind: UInt32
}

struct ImageTextRow: Equatable {
    var place, length, coding: UInt32
}

struct ImageSlotRow: Equatable {
    var place, name: UInt32
}

/// The segments of a library one behind the other, so that 32 bits tell a place also where they lie far apart, as in the
/// shared cache; the tables of the file are left out. The numbers are the same for the file and for each run of it.
struct ImageUsesLayout: Sendable {
    struct Span: Equatable, Sendable {
        let start, end: UInt64
        let first: UInt32
        let segment: Int
        /// Of a segment whose bytes are never run.
        let isData: Bool
    }

    enum Use: Equatable, Sendable {
        case code, stubs, texts, wideTexts, selectors, constantTexts, empty, other
        case relative(ImageUsesRelative.Form)
        /// With relative pointers that are not read; all else in it is.
        case unknownRelative
    }

    struct Room: Sendable {
        let start, end: UInt64
        let use: Use
        /// Pointers may stand in it.
        let isData: Bool
        let isEncrypted: Bool
        /// Its type says that the program puts imported addresses into it when it starts.
        let isSlots: Bool
        var isCode: Bool { use == .code || use == .stubs }
    }

    let spans: [Span]
    let rooms: [Room]
    let total: UInt32

    init(_ head: ImageHead) throws(ImageUsesFault) {
        var spans: [Span] = [], rooms: [Room] = [], total: UInt64 = 0
        let order = head.segments.indices.filter {
            let one = head.segments[$0]
            return one.size > 0 && one.name != "__LINKEDIT" && !(one.mostAccess.isEmpty && one.fileSize == 0)
        }.sorted { (head.segments[$0].address, $0) < (head.segments[$1].address, $1) }
        for number in order {
            let one = head.segments[number]
            // Its end was checked when the head was read. No program is so far up, and no sum near an address here can run over.
            guard one.size < UInt64(UInt32.max) - total, one.address + one.size <= 1 << 63 else { throw .tooLarge }
            spans.append(Span(start: one.address, end: one.address + one.size, first: UInt32(total), segment: number,
                              isData: !one.access.contains(.run)))
            total += one.size
            for section in one.sections where section.size > 0 {
                rooms.append(Room(start: section.address, end: section.address + section.size, use: Self.use(section),
                                  isData: !one.access.contains(.run), isEncrypted: one.isEncrypted,
                                  isSlots: [6, 7, 0x10, 0x14].contains(section.flags & 0xFF)))
            }
        }
        (self.spans, self.total) = (spans, UInt32(total))
        self.rooms = rooms.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    private static func use(_ section: ImageSection) -> Use {
        switch section.flags & 0xFF {
        case 1, 0xC, 0x12: return .empty
        case 2: return .texts
        case 8: return .stubs
        default: break
        }
        if section.isCode { return .code }
        switch section.name {
        case "__swift5_reflstr": return .texts
        case "__ustring": return .wideTexts
        case "__objc_selrefs": return .selectors
        case "__cfstring": return .constantTexts
        default: break
        }
        if let form = ImageUsesRelative.form(of: section.name) { return .relative(form) }
        return ImageUsesRelative.isUnknown(section.name) ? .unknownRelative : .other
    }

    private static func last<T>(_ all: [T], _ isBefore: (T) -> Bool) -> T? {
        let count = count(all, isBefore)
        return count > 0 ? all[count - 1] : nil
    }
    private static func count<T>(_ all: [T], _ isBefore: (T) -> Bool) -> Int {
        var low = 0, high = all.count
        while low < high {
            let middle = low + (high - low) / 2
            if isBefore(all[middle]) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func span(of address: UInt64) -> Span? {
        guard let span = Self.last(spans, { $0.start <= address }), address < span.end else { return nil }
        return span
    }

    func number(of address: UInt64) -> UInt32? {
        guard let span = span(of: address) else { return nil }
        return span.first + UInt32(address - span.start)        // under `total`
    }

    /// Of a number under `total`.
    func address(of number: UInt32) -> UInt64 {
        guard let span = Self.last(spans, { $0.first <= number }) else { return 0 }
        return span.start + UInt64(number - span.first)
    }

    /// The part of the range in the segment its first byte is in.
    func numbers(_ range: Range<UInt64>) -> Range<UInt32>? {
        guard !range.isEmpty, let span = span(of: range.lowerBound) else { return nil }
        let first = span.first + UInt32(range.lowerBound - span.start)
        return first..<span.first + UInt32(min(range.upperBound, span.end) - span.start)
    }

    /// The part of the range in all segments, from the first to the last one it touches.
    func numbers(over range: ClosedRange<UInt64>) -> Range<UInt32> {
        guard let low = spans.first(where: { $0.end > range.lowerBound }), let high = Self.last(spans, { $0.start <= range.upperBound }) else { return 0..<0 }
        let first = low.first + UInt32(max(range.lowerBound, low.start) - low.start)        // both under `total`
        return first..<max(first, high.first + UInt32(min(range.upperBound, high.end - 1) - high.start) + 1)
    }

    /// #3623: whether a place is data of the library's own, and up to which number the answer is the same. The rule: its segment is
    /// never run as code, and its section holds no code, no texts (also no constant strings and no selectors' slots, which stand for
    /// a text) and no slots of imported names. A place between the sections counts as its segment does.
    func ownData(at number: UInt32) -> (isIt: Bool, end: UInt32) {
        guard let span = Self.last(spans, { $0.first <= number }) else { return (false, .max) }
        let address = span.start + UInt64(number - span.first), after = Self.count(rooms) { $0.start <= address }
        let near = after < rooms.count ? min(span.end, rooms[after].start) : span.end
        func until(_ end: UInt64) -> UInt32 { span.first + UInt32(end - span.start) }       // behind `address`, and not over the segment
        guard after > 0, address < rooms[after - 1].end else { return (span.isData, until(near)) }
        let room = rooms[after - 1], isText = [.texts, .wideTexts, .constantTexts, .selectors].contains(room.use)
        return (span.isData && !room.isCode && !isText && !room.isSlots, until(min(near, room.end)))
    }

    func room(of address: UInt64) -> Room? {
        guard let room = Self.last(rooms, { $0.start <= address }), address < room.end else { return nil }
        return room
    }

    /// The selector's slot or the constant string that a pointer at this address is a part of.
    func holder(of address: UInt64) -> Range<UInt64>? {
        guard let room = room(of: address) else { return nil }
        let size: UInt64
        switch room.use {
        case .selectors: size = 8
        case .constantTexts: size = 32
        default: return nil
        }
        let start = address - (address - room.start) % size
        return start..<min(start + size, room.end)
    }
}
