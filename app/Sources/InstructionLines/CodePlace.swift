import Foundation
import InstructionCore
import ProcessMemoryCore

/// Instructions side by side, without the parts that say where something lies: those change with each version of a program.
public struct CodePattern: Equatable, Sendable, PointerMapPrivate {
    /// So many instructions are taken in on each side at most.
    public static let neighbours = 16
    /// A lone instruction that is the only one today can go and the same one come elsewhere: a wrong place is worse than none.
    static let fewest = 3
    static let mostBytes = (2 * neighbours + 1) * CodeLimits.longest

    /// 0 in each bit that `mask` leaves out.
    public let bytes: [UInt8]
    /// Which bits count.
    public let mask: [UInt8]
    /// How far the place lies in it.
    public let offset: Int

    /// Of bytes as they lie in memory. Nil for what no code can have given: a file may hold anything.
    init?(_ bytes: [UInt8], mask: [UInt8], offset: Int, own: [UInt8], as processor: InstructionProcessor) {
        guard (1...Self.mostBytes).contains(bytes.count), mask.count == bytes.count, !own.isEmpty,
              offset >= 0, offset < bytes.count, own.count <= bytes.count - offset,
              CodeAddressParts.isMask(mask, as: processor) else { return nil }
        if processor != .x86_64 { guard offset % 4 == 0, own.count == 4 else { return nil } }
        self.bytes = zip(bytes, mask).map { $0 & $1 }
        (self.mask, self.offset) = (mask, offset)
        for (at, byte) in own.enumerated() where byte & mask[offset + at] != self.bytes[offset + at] { return nil }
    }

    var scan: ScanPattern { ScanPattern(ways: [bytes], masks: mask, cuts: []) }
}

/// Why a place has no pattern. It is then good for the same version only.
public enum CodePatternLack: String, CaseIterable, Error, Sendable {
    /// Even with all neighbours the same code stands somewhere else too.
    case severalPlaces
    /// Not all code of the library could be read, so nobody knows whether it stands there once.
    case unread
}

/// #3524: a place in the code of a program, kept so that it is found again in a later version of it.
public struct CodePlace: Equatable, Sendable, PointerMapPrivate {
    /// As the kept rows name it.
    public let library: PlaceLibrary
    public let build: UUID
    public let processor: InstructionProcessor
    /// From the first byte of the library.
    public let distance: UInt64
    /// The instruction itself, as it was when the place was kept.
    public let bytes: [UInt8]
    public let pattern: Result<CodePattern, CodePatternLack>

    init?(library: PlaceLibrary, build: UUID, processor: InstructionProcessor, distance: UInt64, bytes: [UInt8],
          pattern: Result<CodePattern, CodePatternLack>) {
        let isWhole = processor == .x86_64 ? (1...CodeLimits.longest).contains(bytes.count) : bytes.count == 4
        guard isWhole else { return nil }
        (self.library, self.build, self.processor, self.distance) = (library, build, processor, distance)
        (self.bytes, self.pattern) = (bytes, pattern)
    }
}

// MARK: In a file

/// Bytes are written as hex digits. A broken place is refused as a whole.
extension CodePlace: Codable {
    private enum Key: String, CodingKey { case library, build, processor, distance, bytes, pattern, mask, offset, lack }

    /// Longer than any path.
    static let longestName = 4096

    public func encode(to encoder: any Encoder) throws {
        var all = encoder.container(keyedBy: Key.self)
        // None: the program itself. So a library may have any name.
        if case .named(let name) = library { try all.encode(name, forKey: .library) }
        try all.encode(build, forKey: .build)
        try all.encode(processor.rawValue, forKey: .processor)
        try all.encode(distance, forKey: .distance)
        try all.encode(Self.hex(bytes), forKey: .bytes)
        switch pattern {
        case .success(let pattern):
            try all.encode(Self.hex(pattern.bytes), forKey: .pattern)
            try all.encode(Self.hex(pattern.mask), forKey: .mask)
            try all.encode(pattern.offset, forKey: .offset)
        case .failure(let lack): try all.encode(lack.rawValue, forKey: .lack)
        }
    }

    public init(from decoder: any Decoder) throws {
        let all = try decoder.container(keyedBy: Key.self)
        func broken(_ key: Key) -> DecodingError { .dataCorruptedError(forKey: key, in: all, debugDescription: "not a place in code") }
        func bytes(_ key: Key, _ most: Int) throws -> [UInt8] {
            guard let bytes = Self.bytes(try all.decode(String.self, forKey: key), most: most) else { throw broken(key) }
            return bytes
        }
        let name = try all.decodeIfPresent(String.self, forKey: .library)
        if let name, name.isEmpty || name.utf8.count > Self.longestName { throw broken(.library) }
        guard let processor = InstructionProcessor(rawValue: try all.decode(String.self, forKey: .processor)) else { throw broken(.processor) }
        let own = try bytes(.bytes, CodeLimits.longest), pattern: Result<CodePattern, CodePatternLack>
        if all.contains(.lack) {
            guard !all.contains(.pattern), let lack = CodePatternLack(rawValue: try all.decode(String.self, forKey: .lack)) else { throw broken(.lack) }
            pattern = .failure(lack)
        } else {
            guard let read = CodePattern(try bytes(.pattern, CodePattern.mostBytes), mask: try bytes(.mask, CodePattern.mostBytes),
                                         offset: try all.decode(Int.self, forKey: .offset), own: own, as: processor) else { throw broken(.pattern) }
            pattern = .success(read)
        }
        guard let place = CodePlace(library: name.map { .named($0) } ?? .program, build: try all.decode(UUID.self, forKey: .build), processor: processor,
                                    distance: try all.decode(UInt64.self, forKey: .distance), bytes: own, pattern: pattern) else { throw broken(.bytes) }
        self = place
    }

    private static func hex(_ bytes: [UInt8]) -> String { bytes.map(CodeText.pair).joined() }

    /// Nil for anything but pairs of hex digits, 1 to `most` of them.
    private static func bytes(_ text: String, most: Int) -> [UInt8]? {
        let digits = text.utf8
        guard digits.count % 2 == 0, (1...most).contains(digits.count / 2) else { return nil }
        var out: [UInt8] = [], high: UInt8?
        for digit in digits {
            let value: UInt8
            switch digit {
            case 0x30...0x39: value = digit - 0x30
            case 0x61...0x66: value = digit - 0x61 + 10
            case 0x41...0x46: value = digit - 0x41 + 10
            default: return nil
            }
            if let first = high { (out, high) = (out + [first << 4 | value], nil) } else { high = value }
        }
        return out
    }
}
