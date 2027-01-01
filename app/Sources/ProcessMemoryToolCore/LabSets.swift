import Foundation
import ProcessMemoryCore

/// #3600: the sets of results of one program. A set is one `ScanSession` with its own pages and range, under a number that Prosper gives:
/// from 1 on, going up, none twice. One search at a time over all of them, and one limit for all: the search that runs makes room from its
/// own older steps, never from another set.
///
/// `first`, `make`, `begin` and `drop` are for LabWork.answer, one call after the other; all else comes from any thread.
/// Nothing calls into a session under the lock here: a search asks `beside` under its own lock, and the two would wait for each other.
final class LabSets: @unchecked Sendable {
    /// The program's memory, as every set reads it.
    struct Source: Sendable {
        let pageSize: Int
        let regions: @Sendable (RegionFilter) throws(ReadFault) -> [MemoryRegion]
        let read: @Sendable (UInt64, UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int
    }

    /// The regions of the filter that is set, for ScanSession.
    private final class Pages: TargetMemory, @unchecked Sendable {   // `held` under its lock
        private let source: Source
        private let lock = NSLock()
        private var held = RegionFilter()
        var filter: RegionFilter {
            get { lock.withLock { held } }
            set { lock.withLock { held = newValue } }
        }
        init(_ source: Source) { self.source = source }
        var pageSize: Int { source.pageSize }
        func regions() throws(ReadFault) -> [MemoryRegion] { try source.regions(filter) }
        func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int { try source.read(address, buffer) }
    }

    final class One: Sendable {
        let number: UInt32, isSmall: Bool
        let session: ScanSession
        private let pages: Pages
        /// The same, cut to the range of the search.
        private let ranged: RangedMemory

        fileprivate init(_ number: UInt32, isSmall: Bool, _ source: Source, _ settings: ScanSettings, _ beside: @escaping @Sendable () -> ScanBeside) {
            (self.number, self.isSmall, pages) = (number, isSmall, Pages(source))
            ranged = RangedMemory(pages)
            session = ScanSession(memory: ranged, settings: settings, beside: beside)
        }

        /// Where its next first search looks.
        func look(in filter: RegionFilter, _ range: ScanRange) { (pages.filter, ranged.range) = (filter, range) }
    }

    enum Place { case there(One), new, gone }

    /// What all small sets have together, within the limits of all.
    static let smallDisk: UInt64 = 5_000_000_000, smallMemory = 128 << 20

    private let source: Source, settings: ScanSettings, small: (disk: UInt64, memory: Int)
    /// For tests: a search asks for the others, under its lock.
    private let onBeside: @Sendable () -> Void
    private let lock = NSLock()
    // All below under the lock.
    private var sets: [UInt32: One] = [:]
    /// The highest number that was ever named by a first search, also one that was refused.
    private var highest: UInt32 = 0
    /// Whose search runs, also between two runs of a repeated one. It may be dropped already: until its end nothing else starts.
    private var running: One?

    init(_ source: Source, settings: ScanSettings, small: (disk: UInt64, memory: Int) = (smallDisk, smallMemory), onBeside: @escaping @Sendable () -> Void = {}) {
        (self.source, self.settings, self.small, self.onBeside) = (source, settings, small, onBeside)
    }

    private var all: [One] {
        lock.withLock {
            guard let running, sets[running.number] == nil else { return Array(sets.values) }
            return sets.values + [running]
        }
    }
    private var runs: One? { lock.withLock { running } }

    subscript(_ number: UInt32) -> One? { lock.withLock { sets[number] } }
    var isSearching: Bool { runs != nil }
    func isSearching(_ one: One) -> Bool { runs === one }
    /// How far the search is; nil: none runs.
    var telling: LabNews? {
        guard let one = runs, let now = one.session.progress else { return nil }
        return .progress(done: now.done, all: now.all, set: one.number)
    }

    /// Where a first search goes. From here on the number counts as used, whatever becomes of the search.
    func first(_ number: UInt32) -> Place {
        lock.withLock {
            if let one = sets[number] { return .there(one) }
            guard number > highest else { return .gone }
            highest = number
            return .new
        }
    }

    /// nil: there are too many.
    func make(_ number: UInt32, isSmall: Bool) -> One? {
        var own = settings
        if isSmall { (own.limits.disk, own.limits.memory) = (min(own.limits.disk, small.disk), min(own.limits.memory, small.memory)) }
        let one = One(number, isSmall: isSmall, source, own) { [weak self] in
            guard let self else { return ScanBeside() }
            onBeside()
            return beside(number, isSmall: isSmall)
        }
        return lock.withLock {
            let leaving = running.map { sets[$0.number] == nil } == true ? 1 : 0
            guard sets.count + leaving < LabWire.mostSets else { return nil }
            sets[number] = one
            return one
        }
    }

    /// Before its search starts: the end may come before the start returns. `ended` follows, also when it does not start.
    func begin(_ one: One) { lock.withLock { running = one } }
    /// Before anybody hears of the end, so that whoever does can start the next one.
    func ended(_ number: UInt32) {
        // Let go of after the lock: it may be the last one that holds it.
        let gone: One? = lock.withLock {
            guard let one = running, one.number == number else { return nil }
            running = nil
            return one
        }
        withExtendedLifetime(gone) {}
    }

    /// Frees all it holds and ends its search. Nothing, when there is none.
    func drop(_ number: UInt32) {
        let gone = lock.withLock { sets.removeValue(forKey: number) }
        gone?.session.clear()
    }

    /// 0: whichever searches.
    func cancel(_ number: UInt32) {
        guard let one = runs, number == 0 || one.number == number else { return }
        one.session.cancel()
    }
    func clear() { all.forEach { $0.session.clear() } }

    /// What all other sets hold. For a small one the limits are those of the small ones, so of what the others hold only that counts which does
    /// not fit beside that share.
    private func beside(_ number: UInt32, isSmall: Bool) -> ScanBeside {
        let others = all.filter { $0.number != number }.map { (isSmall: $0.isSmall, held: $0.session.held) }
        let all = Self.sum(others.map(\.held))
        guard isSmall else { return all }
        let share = small, small = Self.sum(others.filter(\.isSmall).map(\.held))
        let disk = settings.limits.disk - min(settings.limits.disk, share.disk), memory = max(0, settings.limits.memory - share.memory)
        return ScanBeside(disk: max(small.disk, all.disk - min(all.disk, disk)), memory: max(small.memory, all.memory - memory), kept: all.kept)
    }

    private static func sum(_ held: [ScanBeside]) -> ScanBeside {
        // 20 sets at most, each within the limits.
        held.reduce(ScanBeside()) { ScanBeside(disk: $0.disk + $1.disk, memory: $0.memory + $1.memory, kept: $0.kept + $1.kept) }
    }
}
