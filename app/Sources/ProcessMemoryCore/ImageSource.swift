import Foundation

/// #3398: where the bytes of a program file come from. Only the ranges its load commands name are ever asked for.
/// A call that never returns holds the reader: cancel is seen between calls.
public protocol ImageSource: Sendable {
    /// Fills `buffer` with the bytes from `offset` on and gives how many it read, counted from the front; fewer at the end.
    func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int
}

/// The bytes of a file. The caller opened it, or mapped it: a big one is then never in memory as a whole.
public struct ImageFile: ImageSource, PointerMapPrivate {
    private let bytes: Data

    public init(_ bytes: Data) { self.bytes = bytes }

    public func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        guard offset < UInt64(bytes.count) else { return 0 }
        let from = Int(offset), count = min(buffer.count, bytes.count - from)
        bytes.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[from..<from + count])) }
        return count
    }
}

/// An image as it lies in a program's memory: an offset is an address there.
public struct ImageMemory: ImageSource, PointerMapPrivate {
    private let memory: any TargetMemory

    public init(_ memory: any TargetMemory) { self.memory = memory }

    public func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        try memory.read(offset, into: buffer)
    }
}

/// Why there is nothing to say of a file at all.
public enum ImageFault: Error, Equatable, CaseIterable, Sendable {
    case notAnImage, severalParts, bits32, otherProcessor, tooLarge, noText
    case unreadable, targetGone, stopped
}

/// A part that could not be read whole. What was read of it before stays; the other parts are not touched by it.
public struct ImageDamage: Hashable, Sendable {
    public enum Part: CaseIterable, Sendable { case commands, segments, names, exports, stubs, starts, classes, libraries }
    public enum Reason: CaseIterable, Sendable {
        /// The bytes end before the part does.
        case cutOff
        /// It points to where nothing of this file is.
        case outside
        /// More of it than any real program has.
        case overLimit
        /// It leads back to where it was.
        case circle
        /// Its own numbers do not fit together.
        case contradiction
        /// #3424: names that count from a place which nothing here tells.
        case unknownBase
        /// Of a kind that is not known, or that could mean more than one thing.
        case notCertain
        /// A file does not have it in a form that can be read.
        case onlyInMemory
    }
    public let part: Part
    public let reason: Reason

    public init(_ part: Part, _ reason: Reason) { (self.part, self.reason) = (part, reason) }
}

public enum ImageWords {
    public static func fault(_ fault: ImageFault) -> String {
        switch fault {
        case .notAnImage: "This is not a program or library."
        case .severalParts: "This file has parts for several processors. Choose one."
        case .bits32: "This is a 32-bit program. Only 64-bit programs can be read."
        case .otherProcessor: "This was made for a processor that no Mac has."
        case .tooLarge: "There are more load commands than any real program has."
        case .noText: "It does not say where its code lies."
        case .unreadable: "Its first bytes cannot be read."
        case .targetGone: "The program has ended."
        case .stopped: "This was cancelled."
        }
    }

    public static func damage(_ damage: ImageDamage) -> String {
        let part = switch damage.part {
        case .commands: "The list of its parts"
        case .segments: "The list of its segments"
        case .names: "The table of names"
        case .exports: "The list of exported names"
        case .stubs: "The list of imported functions"
        case .starts: "The list of function starts"
        case .classes: "The list of classes"
        case .libraries: "The list of its libraries"
        }
        let reason = switch damage.reason {
        case .cutOff: " ends too early."
        case .outside: " points outside of the file."
        case .overLimit: " is larger than the limit."
        case .circle: " leads in a circle."
        case .contradiction: " contradicts itself."
        case .unknownBase: " has names that count from an unknown place."
        case .notCertain: " has parts that cannot be told for certain."
        case .onlyInMemory: " can only be read while the program runs."
        }
        return part + reason
    }

    /// Of a segment whose bytes in the file say nothing.
    public static let encrypted = "This part of the file is encrypted. It can only be read while the program runs."
}

enum ImageLimit {
    static let parts: UInt32 = 32              // a Java class begins with the same four bytes; its next number is 45 or more
    static let commandBytes: UInt32 = 8 << 20
    /// Of all files of one program together. The system's 4,000 have about 13 MB.
    static let allCommandBytes: UInt32 = 64 << 20
    static let commands: UInt32 = 65_536
    static let segments = 1_024
    static let sections = 65_536
    /// #3505: libraries and search paths of one file together, and bytes of each name. Few files ask for more than some hundred.
    static let libraries = 4_096
    static let libraryName = 1_024
    static let symbols: UInt32 = 16 << 20
    static let stubs = 1 << 20
    static let trieBytes: UInt64 = 128 << 20
    static let startBytes: UInt64 = 64 << 20
    static let name = 65_535                   // `ImageEntry.length`
    static let names = 256 << 20               // all names of one image together, in bytes
    static let entries = 16 << 20
}

/// Counts what a reader does and asks now and then whether it is still wanted.
final class ImageWork {
    static let every = 16_384
    private let isWanted: () -> Bool
    private var left = 0
    private(set) var steps = 0
    /// Bytes of load commands that may still be read.
    private var commandRoom = ImageLimit.allCommandBytes

    init(_ isWanted: @escaping () -> Bool) { self.isWanted = isWanted }

    func step(_ count: Int = 1) throws(ImageFault) {
        steps += count
        left -= count
        guard left < 0 else { return }
        left = Self.every
        guard isWanted() else { throw .stopped }
    }

    func takeCommands(_ length: UInt32) throws(ImageFault) {
        guard length <= min(ImageLimit.commandBytes, commandRoom) else { throw .tooLarge }
        commandRoom -= length
    }
}

struct ImageReader {
    let source: any ImageSource
    let work: ImageWork

    /// The bytes of the range, or those before the first that cannot be read. Asked for in blocks that end where a page
    /// does, so that a page that is not there costs only itself; memory is taken only for what came.
    func bytes(_ range: Range<UInt64>, block: UInt64 = 1 << 16) throws(ImageFault) -> [UInt8] {
        var result: [UInt8] = [], at = range.lowerBound
        while at < range.upperBound {
            let want = Int(min(block - at % block, range.upperBound - at))      // at most `block`
            try work.step(want / 64 + 1)
            let old = result.count
            result.append(contentsOf: repeatElement(0, count: want))
            var got = 0, fault: ReadFault?
            result.withUnsafeMutableBytes {
                let room = UnsafeMutableRawBufferPointer(rebasing: $0[old...])
                do throws(ReadFault) { got = min(max(try source.read(at, into: room), 0), want) } catch { fault = error }
            }
            if fault == .targetGone { throw .targetGone }
            if got < want {
                result.removeLast(want - got)
                break
            }
            at += UInt64(want)
        }
        return result
    }
}

/// Numbers out of bytes, the lowest first; nil where the bytes do not reach.
extension [UInt8] {
    func image32(_ at: Int) -> UInt32? {
        guard at >= 0, count >= 4, at <= count - 4 else { return nil }
        return withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
    }

    func image64(_ at: Int) -> UInt64? {
        guard at >= 0, count >= 8, at <= count - 8 else { return nil }
        return withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt64.self)) }
    }

    /// A name in a field of 16 bytes.
    func imageName(_ at: Int) -> String? {
        guard at >= 0, count >= 16, at <= count - 16 else { return nil }
        return String(decoding: self[at..<at + 16].prefix { $0 != 0 }, as: UTF8.self)
    }
}

extension UnsafeRawBufferPointer {
    /// Seven bits a byte, the lowest first. Nil when it does not end before `end` or does not fit; `at` then says nothing.
    func imageNumber(_ at: inout Int, end: Int) -> UInt64? {
        var value: UInt64 = 0, shift: UInt64 = 0
        while at < end {
            let byte = UInt64(self[at])
            at += 1
            guard shift < 63 || (shift == 63 && byte <= 1) else { return nil }
            value |= (byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }
}
