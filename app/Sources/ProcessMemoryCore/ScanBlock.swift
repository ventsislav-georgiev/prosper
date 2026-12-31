import Foundation

/// The hits of one piece with their values at that scan. Never changed after it is made; a piece without hits has none.
struct ScanBlock: Sendable {
    enum Form: Sendable {
        /// Few hits: their places in the piece, and their values one behind the other.
        case sparse(offsets: [UInt32], values: [UInt8])
        /// A bit per slot, or no bits when every slot is held ("unknown"); the values lie in the file.
        case dense(PieceHits, OldCopy)
    }

    let address: UInt64
    /// Bytes of the piece itself; values that start in them belong to it.
    let starts: Int
    /// Bytes read: with a step below the size of a value a little more than `starts`.
    let length: Int
    let form: Form

    var count: Int {
        switch form {
        case .sparse(let offsets, _): offsets.count
        case .dense(let hits, _): hits.count
        }
    }

    /// Bytes in memory, with a round sum for the block itself.
    var memory: Int {
        switch form {
        case .sparse(let offsets, let values): 128 + offsets.count * 4 + values.count
        case .dense(let hits, let copy): 128 + hits.words.count * 8 + copy.parts.count * 16
        }
    }

    /// Below 1 hit in 64 slots. From there on the bits and a copy in the file cost less memory.
    static func isSparse(count: Int, slots: Int) -> Bool { count < slots / 64 + (slots % 64 == 0 ? 0 : 1) }

    /// The same for texts and bytes, which are longer and may lie over each other: the list only when it takes less memory
    /// than the bits. A few thousand bytes of list are always better than a file.
    static func isSparse(count: Int, slots: Int, width: Int) -> Bool { count * (4 + width) <= max(slots / 8, 4096) }

    /// The places of up to `limit` hits, without the first `skip`, lowest first.
    func offsets(skip: Int, limit: Int) -> [Int] {
        guard skip < count, limit > 0 else { return [] }
        let wanted = skip..<(skip + min(limit, count - skip))
        switch form {
        case .sparse(let offsets, _): return offsets[wanted].map(Int.init)
        case .dense(let hits, _):
            if hits.isAll { return wanted.map { $0 * hits.step } }
            var result: [Int] = [], before = 0
            for (index, word) in hits.words.enumerated() {
                let here = word.nonzeroBitCount
                defer { before += here }
                if before + here <= skip { continue }
                var left = word, number = before
                while left != 0 {
                    if number >= skip { result.append((index * 64 + left.trailingZeroBitCount) * hits.step) }
                    if result.count == wanted.count { return result }
                    left &= left - 1
                    number += 1
                }
            }
            return result
        }
    }
}

/// One place held by a scan, with its value at that scan.
public struct ScanPlace: Equatable, Sendable {
    public let address: UInt64
    /// As they lie in memory, as many as the type has, or the text or pattern that was found.
    public let bytes: [UInt8]
    /// How a text lies there; nil for all else.
    public let form: TextForm?

    init(address: UInt64, bytes: [UInt8], form: TextForm? = nil) {
        (self.address, self.bytes, self.form) = (address, bytes, form)
    }
}

/// What a scan found. Never changed, so it can be read while the next scan runs.
public final class ScanResult: Sendable {
    public let type: ValueType
    public let subject: ScanSubject
    /// The rule of the scan that made it.
    public let kind: RuleKind
    public let step: Int
    public let count: Int
    /// Bytes this scan wanted to read and could not.
    public let notReadBytes: UInt64
    /// Hits of the scan before that lay in memory which is gone or unreadable now.
    public let droppedCount: Int
    public let diskBytes: UInt64
    public let memoryBytes: Int
    let blocks: [ScanBlock]
    let file: OldValueFile?
    /// Bytes of a hit, for each form of a text. With more than one form the numbers in a block are slots, see `ScanWork`.
    let widths: [Int]
    /// Per block, how many hits lie before it.
    private let before: [Int]

    init(type: ValueType, kind: RuleKind, step: Int, subject: ScanSubject, widths: [Int], blocks: [ScanBlock], file: OldValueFile?, diskBytes: UInt64,
         memoryBytes: Int, notReadBytes: UInt64, droppedCount: Int) {
        self.type = type
        self.kind = kind
        self.step = step
        self.subject = subject
        self.widths = widths
        self.blocks = blocks
        self.file = file
        self.diskBytes = diskBytes
        self.memoryBytes = memoryBytes
        self.notReadBytes = notReadBytes
        self.droppedCount = droppedCount
        var before: [Int] = [], sum = 0
        before.reserveCapacity(blocks.count)
        for block in blocks {
            before.append(sum)
            sum += block.count
        }
        self.before = before
        count = sum
    }

    /// Up to `limit` places from the hit number `from` on, in order of address; none beyond the end.
    public func places(from: Int, limit: Int) throws(OldValueFault) -> [ScanPlace] {
        guard from >= 0, from < count, limit > 0 else { return [] }
        // The last block that starts at or before `from`.
        var low = 0, high = blocks.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if before[middle] <= from { low = middle } else { high = middle - 1 }
        }
        var result: [ScanPlace] = []
        var skip = from - before[low]
        for block in blocks[low...] {
            if result.count >= limit { break }
            try add(block, skip: skip, limit: limit - result.count, to: &result)
            skip = 0
        }
        return result
    }

    private func add(_ block: ScanBlock, skip: Int, limit: Int, to result: inout [ScanPlace]) throws(OldValueFault) {
        let forms = widths.count
        // Where the bytes of the next hit begin in the list.
        var at = 0
        if case .sparse(let slots, _) = block.form {
            at = forms == 1 ? skip * widths[0] : slots.prefix(skip).reduce(0) { $0 + widths[Int($1) % forms] }
        }
        for slot in block.offsets(skip: skip, limit: limit) {
            let offset = slot / forms, form = slot % forms, size = widths[form]
            var bytes: [UInt8]
            switch block.form {
            case .sparse(_, let values):
                bytes = Array(values[at..<at + size])
                at += size
            case .dense(_, let copy):
                bytes = [UInt8](repeating: 0, count: size)
                var fault: OldValueFault?
                bytes.withUnsafeMutableBytes { bytes in
                    do throws(OldValueFault) {
                        try copy.load(offset..<offset + size, from: file, into: bytes)
                    } catch { fault = error }
                }
                if let fault { throw fault }
            }
            result.append(ScanPlace(address: block.address + UInt64(offset), bytes: bytes,
                                    form: subject == .text ? TextForm.allCases[form] : nil))
        }
    }
}
