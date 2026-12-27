import Foundation

/// #3050: a stretch of the target's memory.
public struct MemoryRegion: Equatable, Sendable {
    public let start: UInt64
    public let size: UInt64

    public init(start: UInt64, size: UInt64) {
        self.start = start
        self.size = size
    }
}

public enum ReadFault: Error, Equatable, Sendable {
    /// This range, or a part of it, cannot be read now. The scan tries smaller parts.
    case unreadable
    /// The program ended. The scan ends too.
    case targetGone
}

/// The memory a scan looks at. The core never opens another program: it is handed one of these. Called from several
/// threads at once. A call that never returns holds the scan: cancel is seen between calls.
public protocol TargetMemory: Sendable {
    /// Bytes of one page of the target: the smallest part that is tried on its own.
    var pageSize: Int { get }
    /// The regions to look through, in any order.
    func regions() throws(ReadFault) -> [MemoryRegion]
    /// Fills `buffer` with the bytes from `address` on and gives how many it read, counted from the front.
    func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int
}

/// From `start` up to, but without, `end`.
struct AddressRange: Equatable, Sendable {
    var start: UInt64
    var end: UInt64
    var size: UInt64 { end - start }

    /// Sorted, and joined where they touch or overlap, so a value over such a border is found and none is found twice.
    /// Regions with room between them stay apart. A region over the end of the address space ends there.
    static func joined(_ regions: [MemoryRegion]) -> [AddressRange] {
        var result: [AddressRange] = []
        for region in regions.sorted(by: { $0.start < $1.start }) where region.size > 0 {
            let (sum, over) = region.start.addingReportingOverflow(region.size)
            let end = over ? .max : sum
            if let last = result.last, region.start <= last.end {
                result[result.count - 1].end = max(last.end, end)
            } else {
                result.append(AddressRange(start: region.start, end: end))
            }
        }
        return result
    }
}
