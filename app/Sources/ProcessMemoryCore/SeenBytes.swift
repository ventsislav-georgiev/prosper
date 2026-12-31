import Foundation

/// #3376: what one reading found from `start` on. A byte that could not be read is a hole, never 0.
public struct SeenBytes: Equatable, Sendable {
    public enum Byte: Equatable, Sendable {
        case value(UInt8)
        case hole
        /// It was not asked for.
        case late
    }

    /// The most that is read at once.
    public static let limit = 1 << 20

    public let start: UInt64
    /// Nil: a hole.
    public let bytes: [UInt8?]

    /// What would lie over the end of the address space is left out.
    public init(start: UInt64, bytes: [UInt8?]) {
        self.start = start
        let room = UInt64.max - start
        self.bytes = !bytes.isEmpty && UInt64(bytes.count - 1) > room ? Array(bytes.prefix(Int(room) + 1)) : bytes
    }

    /// All of it a hole; no more than `limit`.
    public init(holes range: ClosedRange<UInt64>) {
        self.init(start: range.lowerBound, bytes: Array(repeating: nil, count: Self.count(range)))
    }

    public subscript(address: UInt64) -> Byte {
        guard address >= start, address - start < UInt64(bytes.count) else { return .late }
        return bytes[Int(address - start)].map(Byte.value) ?? .hole
    }

    /// #3445: the same stretch, with what a later reading found in it.
    public func renewed(by new: SeenBytes) -> SeenBytes {
        guard !bytes.isEmpty, !new.bytes.isEmpty else { return self }
        let low = max(start, new.start), high = min(start + UInt64(bytes.count - 1), new.start + UInt64(new.bytes.count - 1))
        guard low <= high else { return self }
        var all = bytes
        let from = Int(low - new.start), count = Int(high - low) + 1
        all.replaceSubrange(Int(low - start)..<Int(low - start) + count, with: new.bytes[from..<from + count])
        return SeenBytes(start: start, bytes: all)
    }

    public func covers(_ range: ClosedRange<UInt64>) -> Bool {
        range.lowerBound >= start && range.upperBound - start < UInt64(bytes.count)
    }

    /// Exactly the range that was asked for: what an answer left out is a hole, so that nobody waits for it for ever.
    public func over(_ range: ClosedRange<UInt64>) -> SeenBytes {
        if start == range.lowerBound, bytes.count == Self.count(range) { return self }
        return SeenBytes(start: range.lowerBound, bytes: (0..<Self.count(range)).map { place -> UInt8? in
            if case .value(let byte) = self[range.lowerBound + UInt64(place)] { byte } else { nil }
        })
    }

    /// Reads the range, `limit` bytes of it at most. A page that cannot be read costs that page and no more.
    public init(reading range: ClosedRange<UInt64>, of target: some TargetMemory) throws(ReadFault) {
        let count = Self.count(range)
        var room = [UInt8](repeating: 0, count: count), isRead = [Bool](repeating: false, count: count)
        /// Whether all of it was read.
        func read(_ part: Range<Int>) throws(ReadFault) -> Bool {
            var fault: ReadFault?, given = 0
            room.withUnsafeMutableBytes { room in
                do throws(ReadFault) {
                    given = try target.read(range.lowerBound + UInt64(part.lowerBound), into: UnsafeMutableRawBufferPointer(rebasing: room[part]))
                } catch { fault = error }
            }
            if fault == .targetGone { throw .targetGone }
            let end = part.lowerBound + min(max(fault == nil ? given : 0, 0), part.count)
            for place in part.lowerBound..<end { isRead[place] = true }
            return end == part.upperBound
        }
        if try !read(0..<count) {
            let page = max(target.pageSize, 1)
            var at = 0
            while at < count {
                let inPage = Int((range.lowerBound + UInt64(at)) % UInt64(page)), end = min(count, at + page - inPage)
                _ = try read(at..<end)
                at = end
            }
        }
        self.init(start: range.lowerBound, bytes: zip(room, isRead).map { $1 ? $0 : nil })
    }

    private static func count(_ range: ClosedRange<UInt64>) -> Int {
        Int(min(range.upperBound - range.lowerBound, UInt64(limit - 1))) + 1
    }
}
