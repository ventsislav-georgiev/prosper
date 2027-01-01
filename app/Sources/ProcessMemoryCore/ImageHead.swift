import Foundation

public enum ImageProcessor: Hashable, Sendable {
    /// arm64e: also its later kinds, for which a file may have a part each.
    case arm64, arm64e, x86_64
    /// 32 bit, or of no Mac.
    case other(UInt32)

    init(cpu: UInt32, subtype: UInt32) {
        // The highest byte of the subtype holds marks.
        self = switch cpu {
        case 0x0100_000C: subtype & 0xFF_FFFF >= 2 ? .arm64e : .arm64
        case 0x0100_0007: .x86_64
        default: .other(cpu)
        }
    }
}

/// One processor's part of a file.
public struct ImagePart: Hashable, Sendable {
    public let offset: UInt64
    public let size: UInt64
    public let processor: ImageProcessor

    init(offset: UInt64, size: UInt64, processor: ImageProcessor) {
        (self.offset, self.size, self.processor) = (offset, size, processor)
    }

    /// The parts of a file. A file without a list of parts is one part.
    public static func all(_ file: any ImageSource) throws(ImageFault) -> [ImagePart] {
        let reader = ImageReader(source: file, work: ImageWork { true })
        let head = try reader.bytes(0..<8 + UInt64(ImageLimit.parts) * 32, block: 4_096)
        guard let first = head.image32(0) else { throw .notAnImage }
        guard first == ImageHead.wide || first.byteSwapped == 0xCAFE_BABE || first.byteSwapped == 0xCAFE_BABF else {
            throw ImageHead.refusal(first)
        }
        guard first != ImageHead.wide else {
            guard let cpu = head.image32(4), let subtype = head.image32(8) else { throw .notAnImage }
            return [ImagePart(offset: 0, size: .max, processor: ImageProcessor(cpu: cpu, subtype: subtype))]
        }
        // This list has the highest byte first.
        guard let count = head.image32(4)?.byteSwapped, count > 0, count <= ImageLimit.parts else { throw .notAnImage }
        let isWide = first.byteSwapped == 0xCAFE_BABF
        var result: [ImagePart] = []
        for number in 0..<Int(count) {
            let at = 8 + number * (isWide ? 32 : 20)
            guard let cpu = head.image32(at)?.byteSwapped, let subtype = head.image32(at + 4)?.byteSwapped,
                  let offset = isWide ? head.image64(at + 8)?.byteSwapped : head.image32(at + 8).map({ UInt64($0.byteSwapped) }),
                  let size = isWide ? head.image64(at + 16)?.byteSwapped : head.image32(at + 12).map({ UInt64($0.byteSwapped) })
            else { break }
            result.append(ImagePart(offset: offset, size: size, processor: ImageProcessor(cpu: cpu, subtype: subtype)))
        }
        guard !result.isEmpty else { throw .notAnImage }
        return result
    }
}

public enum ImageKind: Hashable, Sendable {
    case object, program, core, library, linker, bundle, libraryStub, debugFile, kernelExtension
    case other(UInt32)

    init(_ number: UInt32) {
        self = switch number {
        case 1: .object
        case 2: .program
        case 4: .core
        case 6: .library
        case 7: .linker
        case 8: .bundle
        case 9: .libraryStub
        case 10: .debugFile
        case 11: .kernelExtension
        default: .other(number)
        }
    }
}

public struct ImageVersion: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let number: UInt32

    public init(_ number: UInt32) { self.number = number }

    public static func < (a: Self, b: Self) -> Bool { a.number < b.number }
    public var description: String {
        "\(number >> 16).\(number >> 8 & 0xFF)" + (number & 0xFF == 0 ? "" : ".\(number & 0xFF)")
    }
}

public struct ImagePlatform: Hashable, Sendable {
    /// PLATFORM_ of <mach-o/loader.h>: 1 macOS, 2 iOS, 6 iOS apps on the Mac.
    public let number: UInt32
    public let lowest: ImageVersion
}

public struct ImageSection: Equatable, Sendable, PointerMapPrivate {
    /// Counted from 1 through all segments, as the names' table counts them.
    public let number: Int
    public let name: String
    public let segmentName: String
    public let address: UInt64
    public let size: UInt64
    /// Its type and marks, S_ of <mach-o/loader.h>.
    public let flags: UInt32
    let first: UInt32
    let step: UInt32

    /// It holds instructions.
    public var isCode: Bool { flags & 0x8000_0400 != 0 }
    var isStubs: Bool { flags & 0xFF == 8 }
    func contains(_ address: UInt64) -> Bool { address >= self.address && address - self.address < size }
}

public struct ImageSegment: Equatable, Sendable, PointerMapPrivate {
    public let name: String
    /// Where it lies: in memory with the slide, else as the file wants it.
    public let address: UInt64
    public let size: UInt64
    /// In its part of the file. In the shared cache these are places in one of the cache's own files.
    public let fileOffset: UInt64
    public let fileSize: UInt64
    public let access: PointerMapAccess
    public let mostAccess: PointerMapAccess
    /// Its bytes in the file say nothing. Never so in memory, where they are plain.
    public let isEncrypted: Bool
    /// #3505: the same of the file, also for an image in memory.
    public let isEncryptedInFile: Bool
    public let sections: [ImageSection]

    /// Nothing can ever be in it: the empty room before a program.
    public var isBarred: Bool { mostAccess.isEmpty && fileSize == 0 }
    func contains(_ address: UInt64) -> Bool { address >= self.address && address - self.address < size }
}

/// An address told by a segment. With the build id it means the same in each run of a program.
public struct ImageSpot: Hashable, Sendable, PointerMapPrivate {
    /// Index into `ImageHead.segments`.
    public let segment: Int
    /// Index into that segment's `sections`; nil between them.
    public let section: Int?
    /// From the start of the segment.
    public let offset: UInt64

    public init(segment: Int, section: Int? = nil, offset: UInt64) {
        (self.segment, self.section, self.offset) = (segment, section, offset)
    }
}

/// What the load commands of a program file say.
///
/// Its segments may lie far apart with those of others between them, as in the system's shared cache: whether an address
/// belongs to it is asked of the segments, and there is no size of the whole.
public struct ImageHead: Equatable, Sendable, PointerMapPrivate {
    static let wide: UInt32 = 0xFEED_FACF

    struct Table: Equatable, Sendable { let offset, size: UInt64 }

    public let processor: ImageProcessor
    public let kind: ImageKind
    /// MH_ of <mach-o/loader.h>.
    public let flags: UInt32
    public private(set) var buildID: UUID?
    /// More than one for a library that serves Mac programs and iOS apps.
    public private(set) var platforms: [ImagePlatform] = []
    public private(set) var segments: [ImageSegment] = []
    /// How far it lies from where its file wants it. Nought for a file.
    public private(set) var slide: UInt64 = 0
    public private(set) var damage: [ImageDamage] = []

    /// #3505: the libraries it asks for, in its order, and where the loader looks for those without a whole path.
    public private(set) var libraries: [ImageLibrary] = [], searchPaths: [String] = []
    /// What a library calls itself.
    public private(set) var ownName: ImageLibrary?

    private(set) var symbols: (table: Table, strings: Table)?
    private(set) var indirect: Table?, exports: Table?, starts: Table?
    /// Where offsets of exports and function starts are counted from.
    private(set) var base: UInt64 = 0
    private let part: ImagePart?
    /// By address, those where nothing can be left out.
    private var order: [Int] = []

    public static func == (a: Self, b: Self) -> Bool {
        a.processor == b.processor && a.kind == b.kind && a.flags == b.flags && a.buildID == b.buildID && a.platforms == b.platforms
            && a.segments == b.segments && a.slide == b.slide && a.damage == b.damage
            && a.libraries == b.libraries && a.searchPaths == b.searchPaths && a.ownName == b.ownName
    }

    public var isInSharedCache: Bool { flags & 0x8000_0000 != 0 }
    var isFile: Bool { part != nil }

    /// A part of a file, one of `ImagePart.all`.
    public init(file: any ImageSource, part: ImagePart, isWanted: @escaping () -> Bool = { true }) throws(ImageFault) {
        try self.init(ImageReader(source: file, work: ImageWork(isWanted)), at: part.offset, part: part)
    }

    /// An image in memory whose first byte lies at `address`.
    public init(memory: any ImageSource, at address: UInt64, isWanted: @escaping () -> Bool = { true }) throws(ImageFault) {
        try self.init(ImageReader(source: memory, work: ImageWork(isWanted)), at: address, part: nil)
    }

    static func refusal(_ first: UInt32) -> ImageFault {
        switch first {
        case 0xFEED_FACE: .bits32
        case 0xCFFA_EDFE, 0xCEFA_EDFE: .otherProcessor
        case 0xBEBA_FECA, 0xBFBA_FECA: .severalParts
        default: .notAnImage
        }
    }

    init(_ reader: ImageReader, at start: UInt64, part: ImagePart?) throws(ImageFault) {
        let (after, isOver) = start.addingReportingOverflow(32)
        guard !isOver else { throw .notAnImage }
        let head = try reader.bytes(start..<after, block: 4_096)
        guard let first = head.image32(0) else { throw part == nil ? .unreadable : .notAnImage }
        guard first == Self.wide else { throw Self.refusal(first) }
        guard let cpu = head.image32(4), let subtype = head.image32(8), let type = head.image32(12), let count = head.image32(16),
              let length = head.image32(20), let flags = head.image32(24), head.count == 32 else { throw .notAnImage }
        processor = ImageProcessor(cpu: cpu, subtype: subtype)
        if case .other = processor { throw .otherProcessor }
        (kind, self.flags, self.part) = (ImageKind(type), flags, part)
        guard count <= ImageLimit.commands else { throw .tooLarge }
        try reader.work.takeCommands(length)
        let (end, isPast) = after.addingReportingOverflow(UInt64(length))
        let commands = try reader.bytes(after..<(isPast ? .max : end), block: 4_096)
        try read(commands, count: count, start: start, reader.work)
    }

    private mutating func note(_ part: ImageDamage.Part, _ reason: ImageDamage.Reason) {
        let new = ImageDamage(part, reason)
        if !damage.contains(new) { damage.append(new) }
    }

    // MARK: Load commands

    private mutating func read(_ bytes: [UInt8], count: UInt32, start: UInt64, _ work: ImageWork) throws(ImageFault) {
        var at = 0, places: [(at: Int, size: Int)] = [], locked: [Range<UInt64>] = []
        func table(_ place: Int) -> Table? {
            guard let offset = bytes.image32(place), let size = bytes.image32(place + 4) else { return nil }
            return Table(offset: UInt64(offset), size: UInt64(size))
        }
        for _ in 0..<count {
            try work.step()
            guard let command = bytes.image32(at), let long = bytes.image32(at + 4) else {
                note(.commands, .cutOff)
                break
            }
            // `long` is under 2^32 and `at` inside the bytes: no sum here can run over.
            let size = Int(long)
            guard size >= 8 else {
                note(.commands, .contradiction)
                break
            }
            guard size <= bytes.count - at else {
                note(.commands, .cutOff)
                break
            }
            switch command {
            case 0x19: places.append((at, size))
            case 0x1B where size >= 24 && buildID == nil:
                buildID = bytes[at + 8..<at + 24].withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            case 0x32 where size >= 16:
                if let number = bytes.image32(at + 8), let lowest = bytes.image32(at + 12) { platform(number, lowest) }
            case 0x24, 0x25, 0x2F, 0x30:
                let number: UInt32 = command == 0x24 ? 1 : command == 0x25 ? 2 : command == 0x2F ? 3 : 4
                if size >= 12, let lowest = bytes.image32(at + 8) { platform(number, lowest) }
            case 0x2 where size >= 24 && symbols == nil:
                if let offset = bytes.image32(at + 8), let count = bytes.image32(at + 12), let strings = table(at + 16) {
                    symbols = (Table(offset: UInt64(offset), size: UInt64(count) * 16), strings)
                }
            case 0xB where size >= 64 && indirect == nil:
                if let offset = bytes.image32(at + 56), let count = bytes.image32(at + 60) {
                    indirect = Table(offset: UInt64(offset), size: UInt64(count) * 4)
                }
            case 0x22 where size >= 48, 0x8000_0022 where size >= 48: exports = exports ?? table(at + 40)
            case 0x8000_0033 where size >= 16: exports = exports ?? table(at + 8)
            case 0x26 where size >= 16: starts = starts ?? table(at + 8)
            case 0xC, 0xD, 0x20, 0x8000_0018, 0x8000_001F, 0x8000_0023: library(command, bytes, at, size)
            case 0x8000_001C:
                if hasRoom(), let path = name(bytes, at, size, after: 12) { searchPaths.append(path) }
            case 0x2C where size >= 20:
                if bytes.image32(at + 16) != 0, let range = table(at + 8), range.size > 0 {
                    locked.append(range.offset..<range.offset + range.size)     // both under 2^32
                }
            default: break
            }
            at += size
        }
        try findSlide(bytes, places.map(\.at), start: start)
        try readSegments(bytes, places, locked, work)
    }

    // MARK: Libraries (#3505)

    private mutating func hasRoom() -> Bool {
        guard libraries.count + searchPaths.count < ImageLimit.libraries else {
            note(.libraries, .overLimit)
            return false
        }
        return true
    }

    private mutating func library(_ command: UInt32, _ bytes: [UInt8], _ at: Int, _ size: Int) {
        guard size >= 24, let mark = bytes.image32(at + 12), let wanted = bytes.image32(at + 16), let lowest = bytes.image32(at + 20) else {
            return note(.libraries, .contradiction)
        }
        var way = ImageLibrary.way(command), fixed = 24
        if way != nil, mark == ImageLibrary.marker, size >= 28, let more = bytes.image32(at + 24) {
            way?.formUnion(.init(rawValue: more & 15))
            fixed = 28
        }
        guard way == nil ? ownName == nil : hasRoom() else { return }
        let new = ImageLibrary(name: name(bytes, at, size, after: fixed) ?? "", wanted: ImageVersion(wanted), lowest: ImageVersion(lowest), way: way ?? [])
        if way == nil { ownName = new } else { libraries.append(new) }
    }

    /// The text that stands in a command behind its numbers, which end at `fixed`. Nil: it would lie outside of the command.
    private mutating func name(_ bytes: [UInt8], _ at: Int, _ size: Int, after fixed: Int) -> String? {
        // `at + size` is not past the bytes: the walk has checked it.
        guard let place = bytes.image32(at + 8), place >= fixed, place < size else {
            note(.libraries, .outside)
            return nil
        }
        let room = bytes[(at + Int(place))..<(at + size)], text = room.prefix(ImageLimit.libraryName).prefix { $0 != 0 }
        if text.count == room.count { note(.libraries, .cutOff) } else if text.count == ImageLimit.libraryName, room.dropFirst(text.count).first != 0 { note(.libraries, .overLimit) }
        return String(decoding: text, as: UTF8.self)
    }

    private mutating func platform(_ number: UInt32, _ lowest: UInt32) {
        let new = ImagePlatform(number: number, lowest: ImageVersion(lowest))
        if platforms.count < 8, !platforms.contains(new) { platforms.append(new) }
    }

    /// The first bytes of an image are those of the segment with its code.
    private mutating func findSlide(_ bytes: [UInt8], _ places: [Int], start: UInt64) throws(ImageFault) {
        let text = places.first { bytes.imageName($0 + 8) == "__TEXT" }.flatMap { bytes.image64($0 + 24) }
        if part == nil {
            guard let text else { throw .noText }
            slide = start &- text
        }
        base = (text ?? 0) &+ slide
    }

    private mutating func readSegments(_ bytes: [UInt8], _ places: [(at: Int, size: Int)], _ locked: [Range<UInt64>],
                                       _ work: ImageWork) throws(ImageFault) {
        var number = 0
        for (at, room) in places {
            guard segments.count < ImageLimit.segments else {
                note(.segments, .overLimit)
                break
            }
            guard room >= 72, let name = bytes.imageName(at + 8), let linked = bytes.image64(at + 24), let size = bytes.image64(at + 32),
                  let offset = bytes.image64(at + 40), let inFile = bytes.image64(at + 48), let most = bytes.image32(at + 56),
                  let now = bytes.image32(at + 60), let count = bytes.image32(at + 64), let flags = bytes.image32(at + 68) else {
                note(.segments, .contradiction)
                continue
            }
            let isBarred = most & 7 == 0 && inFile == 0
            // The room before a program stays where it is.
            let address = isBarred ? linked : linked &+ slide
            let fits = Int(count) <= (room - 72) / 80, start = number
            if !fits { note(.segments, .contradiction) }
            let told = min(Int(count), (room - 72) / 80)
            number += told
            guard !address.addingReportingOverflow(size).overflow, !offset.addingReportingOverflow(inFile).overflow else {
                note(.segments, .contradiction)
                continue
            }
            if let part, offset + inFile > part.size { note(.segments, .cutOff) }
            guard number <= ImageLimit.sections else {
                note(.segments, .overLimit)
                break
            }
            var sections: [ImageSection] = []
            for index in 0..<told {
                try work.step()
                let place = at + 72 + index * 80
                guard let name = bytes.imageName(place), let own = bytes.imageName(place + 16), let from = bytes.image64(place + 32),
                      let long = bytes.image64(place + 40), let flags = bytes.image32(place + 64), let first = bytes.image32(place + 68),
                      let step = bytes.image32(place + 72) else { break }
                let shifted = from &+ slide
                guard shifted >= address, shifted - address <= size, long <= size - (shifted - address) else {
                    note(.segments, .contradiction)
                    continue
                }
                sections.append(ImageSection(number: start + index + 1, name: name, segmentName: own, address: shifted, size: long,
                                             flags: flags, first: first, step: step))
            }
            let isLocked = flags & 8 != 0 || locked.contains { $0.overlaps(offset..<offset + inFile) }
            segments.append(ImageSegment(name: name, address: address, size: size, fileOffset: offset, fileSize: inFile,
                                         access: PointerMapAccess(rawValue: now & 7), mostAccess: PointerMapAccess(rawValue: most & 7),
                                         isEncrypted: part != nil && isLocked, isEncryptedInFile: isLocked, sections: sections))
        }
        order = segments.indices.filter { !segments[$0].isBarred && segments[$0].size > 0 }
            .sorted { (segments[$0].address, $0) < (segments[$1].address, $1) }
    }

    // MARK: Addresses

    /// Nil: no segment of this image is there, though one may lie before it and another behind.
    public func spot(of address: UInt64) -> ImageSpot? {
        var low = 0, high = order.count
        while low < high {
            let middle = low + (high - low) / 2
            if segments[order[middle]].address <= address { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let number = order[low - 1], segment = segments[number]
        guard segment.contains(address) else { return nil }
        return ImageSpot(segment: number, section: segment.sections.firstIndex { $0.contains(address) }, offset: address - segment.address)
    }

    public func address(of spot: ImageSpot) -> UInt64? {
        guard segments.indices.contains(spot.segment), spot.offset < segments[spot.segment].size else { return nil }
        return segments[spot.segment].address + spot.offset     // inside the segment, whose end was checked
    }

    /// Counted from the start of its part of the file. Nil where the file has no byte for it, and in the shared cache.
    public func placeInFile(of address: UInt64) -> UInt64? {
        guard !isInSharedCache, let spot = spot(of: address), spot.offset < segments[spot.segment].fileSize else { return nil }
        return segments[spot.segment].fileOffset + spot.offset
    }

    /// Up to where a thing at this address can reach: the end of its section, or of its segment between the sections.
    func end(of spot: ImageSpot) -> UInt64 {
        let segment = segments[spot.segment]
        if let section = spot.section { return segment.sections[section].address + segment.sections[section].size }
        let at = segment.address + spot.offset
        return segment.sections.lazy.map(\.address).filter { $0 > at }.min() ?? segment.address + segment.size
    }

    /// Where a table lies that a load command names by its place in the file. In memory all tables are in one segment.
    func range(_ table: Table) -> Range<UInt64>? {
        if let part {
            guard table.offset <= part.size, table.size <= part.size - table.offset else { return nil }
            let (start, isOver) = part.offset.addingReportingOverflow(table.offset)
            let (end, isPast) = start.addingReportingOverflow(table.size)
            return isOver || isPast ? nil : start..<end
        }
        guard let tables = segments.first(where: { $0.name == "__LINKEDIT" }), table.offset >= tables.fileOffset else { return nil }
        let from = table.offset - tables.fileOffset
        guard from <= tables.size, table.size <= tables.size - from else { return nil }
        return tables.address + from..<tables.address + from + table.size
    }
}
