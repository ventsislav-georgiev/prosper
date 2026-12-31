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

/// Why a library gives no range. The words are in `ScanWords.library`.
public enum LibraryRangeFault: Error, Equatable, CaseIterable, Sendable {
    case empty, notLoaded, severalLibraries
    /// Its size is not known.
    case noSize
}

extension ScanRange {
    /// #3397: one library, from its first to its last segment, by its name or as many folders before it as tell it apart.
    /// The program itself goes by its file name, or by "program" where no library is called that.
    public init(library text: String, in libraries: PlaceLibraries) throws(LibraryRangeFault) {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw .empty }
        let entry: PlaceEntry
        do throws(PlaceFault) {
            guard let library = try libraries.library(typed: name) ?? (name == PlaceText.program ? .program : nil) else {
                throw .notLoaded
            }
            entry = try libraries.entry(of: library)
        } catch { throw error == .severalLibraries ? .severalLibraries : .notLoaded }
        guard entry.size > 0 else { throw .noSize }
        let (end, over) = entry.start.addingReportingOverflow(entry.size)
        self.init(start: entry.start, end: over ? .max : end)
    }
}

/// #3397: where a first search looks. Later ones look only at what is held.
public struct ScanArea: Equatable, Sendable {
    public var range = ScanRange.all
    /// In place of a step.
    public var ending: ScanEnding?
    public var pages = RegionFilter.usual

    public init(range: ScanRange = .all, ending: ScanEnding? = nil, pages: RegionFilter = .usual) {
        (self.range, self.ending, self.pages) = (range, ending, pages)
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
