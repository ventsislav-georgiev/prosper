import Foundation

/// #3570: keeps of the regions of a walk, given lowest first, the pages that the program has changed. The kernel is asked for
/// each page, not for each region: what it counts for a region also holds pages of a file that wait to be written back.
///
/// Left out is only what surely is as it came: a page that never was there, and one of a file or library that the program has
/// no copy of its own of. Everything else counts as changed, a page that only was read too, and all when the kernel gives no
/// answer. What lies behind `limit` is not asked for and counts as changed, whole. A page that is changed after the walk is not seen.
struct ChangedPages {
    private(set) var found: [MachRegion] = []
    private let pageSize: UInt64
    /// What the kernel says of so many pages from the address on; nil: nothing.
    private let ask: (_ address: UInt64, _ count: Int) -> [Int32]?
    /// #3580: pages that this walk may still ask for, over all its regions.
    private var left: Int
    /// The last region, and whether its last page counts as changed.
    private var last: (region: MachRegion, isChanged: Bool)?

    /// Bytes looked at on both sides of a changed page, so that a value, text or pattern that lies over its border is found. A
    /// multiple of every step that the panel has, and less than half a page.
    static let beside = UInt64(ScanPattern.mostBytes)
    /// Pages in one question: 64 MB of most programs.
    static let most = 4096
    /// Pages in one walk, 32 GB of most programs: a used page takes about 0.3 µs, and Cancel does not reach the walk.
    static let limit = 1 << 21

    init(pageSize: Int, limit: Int = ChangedPages.limit, ask: @escaping (_ address: UInt64, _ count: Int) -> [Int32]?) {
        (self.pageSize, self.ask, left) = (UInt64(max(1, pageSize)), ask, max(0, limit))
    }

    static func isChanged(_ says: Int32) -> Bool {
        if says == 0 { return false }
        let file = VM_PAGE_QUERY_PAGE_PRESENT | VM_PAGE_QUERY_PAGE_EXTERNAL
        return says & file != file || says & (VM_PAGE_QUERY_PAGE_DIRTY | VM_PAGE_QUERY_PAGE_PAGED_OUT | VM_PAGE_QUERY_PAGE_COPIED) != 0
    }

    /// `canTell` false: a file that is shared. Its changed pages look untouched once they are written back.
    mutating func take(_ region: MachRegion, canTell: Bool) {
        let start = region.memory.start, size = region.memory.size
        guard canTell, size >= 2 * Self.beside, start % pageSize == 0, size % pageSize == 0, pageSize > 2 * Self.beside else {
            return add(region, [0..<size])
        }
        var runs: [Range<UInt64>] = [], at: UInt64 = 0
        func join(_ part: Range<UInt64>) {
            if let last = runs.last, last.upperBound == part.lowerBound { runs[runs.count - 1] = last.lowerBound..<part.upperBound } else { runs.append(part) }
        }
        while at < size {
            guard left > 0 else {
                join(at..<size)
                break
            }
            let count = Int(min(UInt64(min(Self.most, left)), (size - at) / pageSize)), says = ask(start + at, count)
            left -= count
            for index in 0..<count {
                let page = at + UInt64(index) * pageSize
                // Fewer or more answers than pages: nobody knows which is whose.
                if let says, says.count == count, !Self.isChanged(says[index]) { continue }
                join(page..<page + pageSize)
            }
            at += UInt64(count) * pageSize
        }
        add(region, runs)
    }

    /// `runs`: what is changed, counted from the start of the region.
    private mutating func add(_ region: MachRegion, _ runs: [Range<UInt64>]) {
        let size = region.memory.size, beginsChanged = runs.first?.lowerBound == 0, endsChanged = runs.last?.upperBound == size
        // The same over the border of two regions that touch.
        if let last, last.region.memory.start + last.region.memory.size == region.memory.start, last.isChanged != beginsChanged {
            if beginsChanged {
                let all = last.region.memory.size, part = min(all, Self.beside)
                put(last.region, all - part..<all)
            } else { put(region, 0..<min(size, Self.beside)) }
        }
        for run in runs {
            put(region, run.lowerBound - min(run.lowerBound, Self.beside)..<run.upperBound + min(size - run.upperBound, Self.beside))
        }
        last = (region, endsChanged)
    }

    private mutating func put(_ region: MachRegion, _ part: Range<UInt64>) {
        found.append(MachRegion(memory: MemoryRegion(start: region.memory.start + part.lowerBound, size: part.upperBound - part.lowerBound),
                                protection: region.protection, tag: region.tag, isOutside: region.isOutside))
    }
}
