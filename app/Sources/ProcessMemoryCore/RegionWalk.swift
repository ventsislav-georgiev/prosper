/// #3462: one walk through the pages of `MemoryAsk.regions`, for everybody who makes one. The tool keeps one list and reads it anew
/// whenever anybody asks from 0 on. So a later page can be of a list that another walk asked for: with another filter, or of a
/// later moment. Then the walk starts anew, a few times at most, and at last gives what it has as not whole.
package struct RegionWalk {
    /// How often it starts anew.
    package static let anew = 3

    package private(set) var regions: [MachRegion] = []
    /// No further page is to be asked for.
    package private(set) var isOver = false
    /// All pages are there, and as far as can be told they are of one list.
    package private(set) var isOneList = false
    private let most: Int
    /// What each page says of the whole list.
    private var first: (count: Int, bytes: UInt64, isWhole: Bool)?
    /// The address after the last region, and the bytes of all so far.
    private var end: UInt64 = 0, sum: UInt64 = 0, left = RegionWalk.anew

    /// `most`: with so many regions it ends, not whole.
    package init(most: Int) { self.most = most }

    /// Where the next page begins.
    package var from: Int { regions.count }
    /// Also that the tool came to the end of the program's memory.
    package var isWhole: Bool { isOneList && first?.isWhole == true }

    /// The answer to a question from `from` on.
    package mutating func take(_ page: MachMap, bytes: UInt64, count: Int) {
        guard fits(page, bytes, count) else { return startAnew() }
        if first == nil { first = (count, bytes, page.isWhole) }
        for region in page.regions { sum &+= region.memory.size }   // only compared
        if let last = page.regions.last?.memory {
            let (next, isPast) = last.start.addingReportingOverflow(last.size)
            end = isPast ? .max : next
        }
        regions += page.regions
        guard regions.count >= count else { return isOver = regions.count >= most }
        guard sum == bytes else { return startAnew() }
        (isOver, isOneList) = (true, true)
    }

    /// Whether it can be the next page of the list that the first one was of.
    private func fits(_ page: MachMap, _ bytes: UInt64, _ count: Int) -> Bool {
        if let first, first.count != count || first.bytes != bytes || first.isWhole != page.isWhole { return false }
        // Nothing comes only when nothing is missing, and never more than is missing.
        guard let next = page.regions.first?.memory else { return count == regions.count }
        guard page.regions.count <= count - regions.count else { return false }
        return regions.isEmpty || next.start >= end   // they come in order of address and do not overlap
    }

    private mutating func startAnew() {
        guard left > 0 else { return isOver = true }
        left -= 1
        (regions, first, end, sum) = ([], nil, 0, 0)
    }
}
