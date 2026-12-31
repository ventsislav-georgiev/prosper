import Foundation

/// #3445: the regions of a program that can be read, as they were at one moment.
public struct ByteRegions: Equatable, Sendable {
    /// In order of address; none overlap.
    public let all: [MachRegion]
    /// False when the walk ended early: then "nothing lies there" is not known.
    public let isWhole: Bool

    public init(_ regions: [MachRegion], isWhole: Bool = true) {
        var all: [MachRegion] = [], end: UInt64 = 0
        // Two walks can meet in one answer: of an overlap the first one counts.
        for region in regions.sorted(by: { $0.memory.start < $1.memory.start }) where region.memory.size > 0 {
            let (sum, isOver) = region.memory.start.addingReportingOverflow(region.memory.size)
            guard !isOver, all.isEmpty || region.memory.start >= end else { continue }
            all.append(region)
            end = sum
        }
        (self.all, self.isWhole) = (all, isWhole)
    }

    public func region(at address: UInt64) -> MachRegion? {
        var low = 0, high = all.count
        while low < high {
            let middle = low + (high - low) / 2
            if all[middle].memory.start <= address { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let region = all[low - 1]
        return address - region.memory.start < region.memory.size ? region : nil
    }
}

/// #3445: eight bytes as an address.
public enum BytePointer {
    /// The last address a program can have. What stands above it in a pointer is its signature or a mark.
    public static let last: UInt64 = 0x7FFF_FFFF_FFFF

    /// Lowest byte first. Nil: not eight bytes. `isMarked`: something was taken off.
    public static func address(_ bytes: [UInt8]) -> (address: UInt64, isMarked: Bool)? {
        guard bytes.count == 8 else { return nil }
        let bits = bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return (bits & last, bits > last)
    }
}

/// Why nothing can be looked for, in words.
public struct ByteWantedFault: Error, Equatable, Sendable, PointerMapPrivate { public let words: String }

/// #3445: what Find in the byte window looks for. It has nothing to do with the search of the lab.
public struct ByteWanted: Equatable, Sendable, PointerMapPrivate {
    public enum Kind: Hashable, Sendable {
        case number(ValueType), text, bytes
        public static let all = [Kind.text, .bytes] + ValueType.allCases.map(Kind.number)
        public var title: String {
            switch self {
            case .number(let type): KeptWords.kind(type)
            case .text: "Text"
            case .bytes: "Bytes"
            }
        }
    }

    let patterns: [ScanPattern]
    /// Bytes of the longest one.
    var longest: Int { patterns.map(\.count).max() ?? 1 }

    /// A text is looked for as UTF-8 and as UTF-16. A number has exactly these bits, a decimal one too.
    public init(_ text: String, _ kind: Kind, ignoresCase: Bool, locale: Locale) throws(ByteWantedFault) {
        do {
            switch kind {
            case .number(let type):
                let bytes = try KeptValue.bytes(text, kind: type, hex: false, locale: locale)
                patterns = [ScanPattern(ways: [bytes], masks: [UInt8](repeating: 0xFF, count: bytes.count), cuts: [])]
            case .text: patterns = try TextForm.allCases.map { try ScanPattern.text(text, $0, ignoresCase: ignoresCase) }
            case .bytes: patterns = [try ScanPattern.bytes(text)]
            }
        } catch let miss as KeptMiss {
            throw ByteWantedFault(words: KeptWords.miss(miss))
        } catch let refusal as PatternRefusal {
            throw ByteWantedFault(words: ScanWords.pattern(refusal, kind == .text ? .text : .bytes, locale: locale))
        } catch { throw ByteWantedFault(words: "This cannot be looked for.") }
    }

    /// The first or the last hit that begins in `starts`. `parts` lie one behind the other from `start` on; a nil could not be
    /// read, and no hit goes over it.
    public func hit(in parts: [(count: Int, bytes: [UInt8]?)], from start: UInt64, starts: ClosedRange<UInt64>, last: Bool) -> ClosedRange<UInt64>? {
        var best: ClosedRange<UInt64>?, run: [UInt8] = [], at = start, runStart = start
        func look() {
            guard !run.isEmpty, starts.upperBound >= runStart else { return }
            let from = starts.lowerBound > runStart ? starts.lowerBound - runStart : 0, to = starts.upperBound - runStart
            guard from < UInt64(run.count) else { return }
            let first = Int(from), end = Int(min(to, UInt64(run.count - 1))) + 1
            run.withUnsafeBytes { bytes in
                for pattern in patterns where pattern.count <= run.count {
                    pattern.find(in: bytes, first..<run.count, starts: end) { place in
                        let low = runStart + UInt64(place), hit = low...low + UInt64(pattern.count - 1)
                        if let old = best, last ? old.lowerBound >= low : old.lowerBound <= low { return }
                        best = hit
                    }
                }
            }
        }
        for part in parts {
            if let bytes = part.bytes, bytes.count == part.count { run += bytes } else {
                look()
                (run, runStart) = ([], at + UInt64(part.count))
            }
            at += UInt64(part.count)
        }
        look()
        return best
    }
}

/// #3445: the way of one find through the readable regions: from a place to the end of them, then around to that place again,
/// or the other way. It reads nothing: it says which piece is next.
public struct ByteFind: Sendable {
    public enum Way: Sendable { case next, back }
    public struct Piece: Equatable, Sendable {
        /// A hit begins in `starts`; `read` goes on so far that one over the end of it is whole.
        public let read: ClosedRange<UInt64>, starts: ClosedRange<UInt64>
        /// Behind the end of the memory it goes on from the other side.
        public let isAround: Bool
    }
    public enum Step: Equatable, Sendable {
        case piece(Piece)
        /// `limit` bytes were looked through: `goOn` takes as many again.
        case limit
        case end
    }

    /// Places where a hit can begin, of one piece.
    public static let size: UInt64 = 240 << 10
    public static let limit: UInt64 = 256 << 20

    public let way: Way
    /// All bytes there are to look through, and those that were.
    public let all: UInt64
    public private(set) var done: UInt64 = 0
    private let limit: UInt64, size: UInt64, more: UInt64
    private var room: UInt64
    /// The next one last. `end`: the last readable byte behind it.
    private var parts: [(starts: ClosedRange<UInt64>, end: UInt64, isAround: Bool)] = []

    /// From `place` on, itself last of all.
    public init(_ wanted: ByteWanted, in regions: ByteRegions, from place: UInt64, _ way: Way, limit: UInt64 = ByteFind.limit, size: UInt64 = ByteFind.size) {
        (self.way, self.limit, self.size, room) = (way, max(limit, 1), max(size, 1), max(limit, 1))
        more = UInt64(wanted.longest - 1)
        var near: [(starts: ClosedRange<UInt64>, end: UInt64, isAround: Bool)] = [], far = near
        for range in AddressRange.joined(regions.all.map(\.memory)) where range.start <= BytePointer.last {
            let first = range.start, last = min(range.end - 1, BytePointer.last)
            // The place itself belongs to the far side, whichever way it goes.
            let below = way == .next ? place : place == 0 ? nil : place - 1
            if let below, first <= below {
                let part = (first...min(last, below), last, way == .next)
                if way == .next { far.append(part) } else { near.append(part) }
            }
            let above = way == .next ? (place == .max ? nil : place + 1) : place
            if let above, last >= above {
                let part = (max(first, above)...last, last, way == .back)
                if way == .next { near.append(part) } else { far.append(part) }
            }
        }
        all = (near + far).reduce(0) { $0 + ($1.starts.upperBound - $1.starts.lowerBound) + 1 }
        parts = way == .next ? (near + far).reversed() : far + near
    }

    public mutating func goOn() { room = limit }

    public mutating func next() -> Step {
        guard let part = parts.last else { return .end }
        guard room > 0 else { return .limit }
        let there = part.starts.upperBound - part.starts.lowerBound, take = min(there, size - 1, room - 1)
        let starts = way == .next ? part.starts.lowerBound...part.starts.lowerBound + take : part.starts.upperBound - take...part.starts.upperBound
        parts.removeLast()
        if take < there {
            parts.append((way == .next ? starts.upperBound + 1...part.starts.upperBound : part.starts.lowerBound...starts.lowerBound - 1, part.end, part.isAround))
        }
        room -= take + 1
        done += take + 1
        return .piece(Piece(read: starts.lowerBound...starts.upperBound + min(more, part.end - starts.upperBound), starts: starts, isAround: part.isAround))
    }
}
