import Foundation

/// #3157: where to look: from `start` up to, but without, `end`. A value has to lie in it whole.
public struct ScanRange: Equatable, Sendable {
    public let start: UInt64
    public let end: UInt64

    public static let all = ScanRange(start: 0, end: .max)

    public init(start: UInt64, end: UInt64) {
        self.start = start
        self.end = end
    }
}

/// The memory of a program, cut to a range. A first scan asks for the regions once, when it starts, and a next scan
/// looks only at what is held, so set `range` right before each first scan.
public final class RangedMemory: TargetMemory, @unchecked Sendable {
    private let base: any TargetMemory
    private let lock = NSLock()
    private var held = ScanRange.all

    public init(_ base: any TargetMemory) { self.base = base }

    public var range: ScanRange {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }

    public var pageSize: Int { base.pageSize }

    public func regions() throws(ReadFault) -> [MemoryRegion] {
        let range = range
        var result: [MemoryRegion] = []
        for region in try base.regions() {
            let (sum, over) = region.start.addingReportingOverflow(region.size)
            let start = max(region.start, range.start), end = min(over ? .max : sum, range.end)
            if start < end { result.append(MemoryRegion(start: start, size: end - start)) }
        }
        return result
    }

    public func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        try base.read(address, into: buffer)
    }
}
