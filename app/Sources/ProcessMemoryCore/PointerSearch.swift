import Foundation

/// #3187: a way from a place that is fixed in one of the program's files to an address.
///
/// To follow it: take the start's address; for each offset read the value there and add the offset. Every path a search
/// gives ends at the address that was asked for when it is followed so in the same map.
public struct PointerPath: Hashable, Sendable, PointerMapPrivate {
    public let start: PointerMapSpot
    public let offsets: [Int64]

    public init(start: PointerMapSpot, offsets: [Int64]) { (self.start, self.offsets) = (start, offsets) }
}

/// A place to go back from: reading there and following the offsets leads to the address that was asked for. That is all
/// there is to an open part of a search; the search itself is the branch without offsets.
public struct PointerSearchBranch: Hashable, Sendable, PointerMapPrivate {
    public let address: UInt64
    public let offsets: [Int64]
    public var depth: Int { offsets.count }

    public init(address: UInt64, offsets: [Int64] = []) { (self.address, self.offsets) = (address, offsets) }
}

/// No number in it ever goes back.
public struct PointerSearchProgress: Equatable, Sendable {
    /// Places that point to where the search began, and how many of them are done.
    public internal(set) var branches = 0
    public internal(set) var branchesDone = 0
    /// The same with the next two steps counted in, 0 to 1. A guess: branches are not equally large.
    public internal(set) var share = 0.0
    /// Addresses whose pointers were looked up.
    public internal(set) var addresses = 0
    /// Everything the map was asked: ranges, pairs and values.
    public internal(set) var questions = 0
    public internal(set) var paths = 0
    /// #3479: for each map of the comparison, the paths it threw away. A path is counted once, for the first map that refused
    /// it: the later ones were not asked.
    public internal(set) var thrownAway: [Int] = []
    /// Paths that lead to the address in the searched map: those that count and those that were thrown away.
    public var found: Int { thrownAway.reduce(paths, +) }
}

public struct PointerSearchOutcome: Equatable, Sendable {
    public enum End: Equatable, Sendable {
        case done, cancelled
        /// The most paths were given. There may be more.
        case limit
        /// Whoever takes the paths wants no more.
        case stopped
    }

    public let end: End
    public let progress: PointerSearchProgress
}

/// Goes back over a map from an address to fixed places, one step after the other and each branch to its end before the
/// next, so the same question gives the same paths in the same order.
///
/// A place that holds two values in the map counts with the one `PointerMap.value(at:)` gives, or its paths could not be
/// followed. So every pair is asked for a second time from the other side, and in a map with damaged pairs too only paths
/// are given that hold in it.
public struct PointerSearch: Sendable, PointerMapPrivate {
    public let map: PointerMap
    public let branch: PointerSearchBranch
    public let settings: PointerSearchSettings
    /// Of the map's libraries, those a path can start in.
    private let starts: [Bool]
    /// Where the branch's offsets lead, the address that was asked for last.
    private let behind: [UInt64]

    /// #3479: the other maps a path has to be right in. `searched` in it is `map`, or what that is a twin of.
    let comparison: PointerComparison?

    /// This many questions at most from one look at `isCancelled` to the next, and those one path asks of the other maps.
    static let patience = 2048

    public init(_ map: PointerMap, from branch: PointerSearchBranch,
                settings: PointerSearchSettings = PointerSearchSettings()) throws(PointerSearchFault) {
        try self.init(map, from: branch, settings: settings, comparison: nil)
    }

    /// #3479: only paths that lead to the value in the other maps too. The search goes the same ways as without them, so it
    /// gives the same paths in the same order, less those that are thrown away. `mostPaths` counts what is given.
    public init(_ comparison: PointerComparison, from branch: PointerSearchBranch,
                settings: PointerSearchSettings = PointerSearchSettings()) throws(PointerSearchFault) {
        try self.init(comparison.searched, from: branch, settings: settings, comparison: comparison)
    }

    private init(_ map: PointerMap, from branch: PointerSearchBranch, settings: PointerSearchSettings,
                 comparison: PointerComparison?) throws(PointerSearchFault) {
        if let fault = settings.faults.first { throw fault }
        guard let behind = map.trail(from: branch.address, offsets: branch.offsets) else { throw .foreignBranch }
        (self.map, self.branch, self.settings, self.behind) = (map, branch, settings, behind)
        self.comparison = comparison
        starts = map.libraries.map {
            $0.entry.isProgram ? settings.startsInProgram
                : $0.isApple ? settings.startsInAppleLibraries : settings.startsInOwnLibraries
        }
    }

    /// Works on the caller's thread until it ends. `found` gets each path once, at once, and says whether to go on.
    /// Holds no more than one open step for each step of a path (ten at most).
    public func run(isCancelled: () -> Bool = { false }, progress report: (PointerSearchProgress) -> Void = { _ in },
                    found: (PointerPath) -> Bool) -> PointerSearchOutcome {
        run(isCancelled: isCancelled, progress: report, handsOut: { _, _ in false }, found: found)
    }

    /// `handsOut` is asked before a place is gone on from, with the steps from there to the end, and says whether somebody
    /// else does it. That one runs the search `branch` gives, which is `part` of this one, 0 to 1 (0: too small to count).
    ///
    /// #3627: `left` is called once at the end when that is `cancelled` or `stopped`, with the steps that are still open. A run
    /// `from` them gives the paths this one did not; its numbers begin at 0, its branches and its share where this one was.
    /// None: nothing was begun. Only steps that `PointerSearchRest.begun` has looked at, or that come from this very search.
    func run(from steps: [PointerSearchRest.Step] = [], patience: Int = PointerSearch.patience,
             isCancelled: () -> Bool, progress report: (PointerSearchProgress) -> Void,
             handsOut: (_ depth: Int, _ branch: () -> (search: PointerSearch, part: Double)) -> Bool,
             left: ([PointerSearchRest.Step]) -> Void = { _ in }, found: (PointerPath) -> Bool) -> PointerSearchOutcome {
        var (open, now) = opened(steps), nextLook = 0
        func ended(_ end: PointerSearchOutcome.End) -> PointerSearchOutcome {
            now.count(open)
            if end == .done { (now.branchesDone, now.share) = (now.branches, 1) }
            if end == .cancelled || end == .stopped { left(open.map(\.rest)) }
            return PointerSearchOutcome(end: end, progress: now)
        }
        if isCancelled() { return ended(.cancelled) }
        if open.isEmpty, branch.depth < settings.depth {
            open.append(step(to: branch.address, offset: 0, depth: branch.depth, &now))
            now.branches = open.last?.count ?? 0
        }
        while let top = open.indices.last {
            if now.questions >= nextLook {
                nextLook = now.questions + patience
                if isCancelled() { return ended(.cancelled) }
                now.count(open)
                report(now)
            }
            /// Steps from the address that was asked for to this one.
            let depth = branch.depth + top
            let isFull = depth > 0 && settings.offsetsPerStep.map { open[top].hits >= $0 } ?? false
            guard let holder = open[top].next(), !isFull || open[top].offset(of: holder) == open[top].lastHit else {
                open.removeLast()
                continue
            }
            now.questions += 1
            // Only in a damaged map does a pair lie outside.
            guard open[top].values.contains(holder.value) else { continue }
            let offset = open[top].offset(of: holder)
            guard offset % Int64(settings.step) == 0 else { continue }
            let start = map.spot(of: holder.place).flatMap { starts[$0.library] ? $0 : nil }
            let isNew = offset != open[top].lastHit, goesOn = depth + 1 < settings.depth
            // Nothing can come of it, so the question is saved.
            if !isNew, !goesOn, start == nil { continue }
            now.questions += 1
            guard map.value(at: holder.place) == holder.value else { continue }
            if isNew { open[top].hit(offset) }
            // Counted as a hit all the same: which offsets a step takes depends on its address alone.
            guard !open.contains(where: { $0.address == holder.place }), !behind.contains(holder.place) else { continue }
            if let start, depth + 1 >= settings.lastOffsets.count {
                if settings.lowestStart <= holder.place, holder.place <= settings.highestStart {
                    let offsets = [offset] + open.dropFirst().reversed().map(\.offset) + branch.offsets
                    let path = PointerPath(start: start, offsets: offsets)
                    if let comparison, let map = comparison.refusal(of: path, &now.questions) {
                        now.thrownAway[map] += 1
                    } else {
                        now.paths += 1
                        guard found(path) else {
                            // Nobody has looked behind this place yet, and the step before has done with it: so it is open.
                            if goesOn, !settings.stopsAtStart {
                                open.append(step(to: holder.place, offset: offset, depth: depth + 1, &now))
                            }
                            return ended(.stopped)
                        }
                        if now.paths >= settings.mostPaths { return ended(.limit) }
                    }
                }
                if settings.stopsAtStart { continue }
            }
            guard goesOn, !handsOut(depth + 1, { handedOut(holder.place, offset, open) }) else { continue }
            open.append(step(to: holder.place, offset: offset, depth: depth + 1, &now))
        }
        return ended(.done)
    }

    /// What a run begins to count from.
    var nothingYet: PointerSearchProgress {
        var now = PointerSearchProgress()
        now.thrownAway = [Int](repeating: 0, count: comparison?.maps.count ?? 0)
        return now
    }

    /// The same search from a place that `open` has led to. What lies behind it is known here, so nothing is looked up again.
    init(_ whole: PointerSearch, from branch: PointerSearchBranch, behind: [UInt64]) {
        (map, settings, starts) = (whole.map, whole.settings, whole.starts)
        comparison = whole.comparison
        (self.branch, self.behind) = (branch, behind)
    }

    /// The same search with nothing in it that another thread uses: see `PointerMap.twin`. Both are twins of its own.
    func on(_ twin: PointerMap, _ comparison: PointerComparison?) -> PointerSearch { PointerSearch(self, on: twin, comparison) }

    private init(_ search: PointerSearch, on twin: PointerMap, _ comparison: PointerComparison?) {
        self.comparison = comparison
        var settings = search.settings
        settings.lastOffsets = settings.lastOffsets.map { $0 }
        (map, self.settings, starts) = (twin, settings, search.starts.map { $0 })
        (branch, behind) = (search.branch, search.behind)
    }

    private func handedOut(_ place: UInt64, _ offset: Int64, _ open: [PointerSearchStep]) -> (search: PointerSearch, part: Double) {
        let offsets = [offset] + open.dropFirst().reversed().map(\.offset) + branch.offsets
        let search = PointerSearch(self, from: PointerSearchBranch(address: place, offsets: offsets),
                                   behind: open.reversed().map(\.address) + behind)
        // As `count` weighs it: only the first three steps are looked at.
        return (search, open.count > 3 ? 0 : open.reduce(1) { $0 / Double(max($1.count, 1)) })
    }

    private func step(to address: UInt64, offset: Int64, depth: Int, _ now: inout PointerSearchProgress) -> PointerSearchStep {
        let reach = settings.reach(at: depth)
        now.addresses += 1
        now.questions += reach.above > 0 ? 2 : 1
        return PointerSearchStep(address: address, offset: offset, map: map, middle: Int128(address) - Int128(reach.middle),
                                 below: reach.below, above: reach.above)
    }

    /// #3627: these steps as they were, and the progress of a run from them. Looking them up again is not counted: it was
    /// when they were opened.
    func opened(_ steps: [PointerSearchRest.Step]) -> (open: [PointerSearchStep], now: PointerSearchProgress) {
        var now = nothingYet, notCounted = now
        let open = steps.enumerated().map { top, rest in
            var step = self.step(to: rest.address, offset: rest.offset, depth: branch.depth + top, &notCounted)
            step.goOn(from: rest)
            return step
        }
        now.branches = open.first?.count ?? 0
        now.count(open)
        return (open, now)
    }
}

extension PointerSearchSettings {
    /// The offsets a step takes that is `depth` steps from the address that was asked for: this far below `middle` and above.
    func reach(at depth: Int) -> (middle: Int64, below: UInt64, above: UInt64) {
        let known = lastOffsets.count - 1 - depth
        guard lastOffsets.indices.contains(known) else { return (0, largestOffset, negativeOffsets ? largestOffset : 0) }
        return (lastOffsets[known], lastOffsetDifference, lastOffsetDifference)
    }
}

public extension PointerMap {
    /// Where this row of the list was. Nil: the map does not know it.
    func address(ofRow row: KeptID) -> UInt64? { names.first { $0.row == row }?.address }
}

extension PointerMap {
    /// The addresses one comes by when following the offsets, the end last. Nil where nothing is known to be held.
    func trail(from address: UInt64, offsets: [Int64]) -> [UInt64]? {
        var trail: [UInt64] = []
        for offset in offsets {
            guard let value = value(at: trail.last ?? address),
                  let next = UInt64(exactly: Int128(value) + Int128(offset)) else { return nil }
            trail.append(next)
        }
        return trail
    }
}

/// An address the search is going back from: the pointers to it that are still to be looked at.
struct PointerSearchStep {
    let address: UInt64
    /// From the value held at `address` to the step before.
    let offset: Int64
    /// What a pointer has to hold.
    let values: ClosedRange<UInt64>
    /// Nearest first: `lower` from its end, `upper` from its start.
    private var lower: Slice<PointerMapPairs>?
    private var upper: Slice<PointerMapPairs>?
    private let middle: UInt64
    let count: Int
    private(set) var taken = 0
    private(set) var hits = 0
    private(set) var lastHit: Int64?

    /// `middle` can lie outside of all addresses; what is left of the range counts.
    init(address: UInt64, offset: Int64, map: PointerMap, middle: Int128, below: UInt64, above: UInt64) {
        func pairs(_ low: Int128, _ high: Int128) -> Slice<PointerMapPairs>? {
            let low = max(low, 0), high = min(high, Int128(UInt64.max))
            return low <= high ? map.pairs(pointingInto: UInt64(low)...UInt64(high))[...] : nil
        }
        (self.address, self.offset) = (address, offset)
        self.middle = UInt64(clamping: middle)
        let low = UInt64(clamping: middle - Int128(below)), high = UInt64(clamping: middle + Int128(above))
        values = low...high
        lower = pairs(middle - Int128(below), middle)
        upper = above > 0 ? pairs(middle + 1, middle + Int128(above)) : nil
        count = (lower?.count ?? 0) + (upper?.count ?? 0)
    }

    /// The nearest one left; of two as near the one with the lower value.
    mutating func next() -> PointerPair? {
        let low = lower?.last, high = upper?.first
        guard low != nil || high != nil else { return nil }
        taken += 1
        // Damaged values can lie anywhere, so nothing here may run over.
        if let high, low.map({ high.value &- middle < middle &- $0.value }) ?? true {
            upper?.removeFirst()
            return high
        }
        lower?.removeLast()
        return low
    }

    /// Right for every value in `values`.
    func offset(of pair: PointerPair) -> Int64 { Int64(bitPattern: address &- pair.value) }

    mutating func hit(_ offset: Int64) { (hits, lastHit) = (hits + 1, offset) }

    /// #3627: all that has to be kept of it. The order is fixed by the map, so two counts say which pairs are left.
    var rest: PointerSearchRest.Step {
        .init(address: address, offset: offset, lower: lower?.count ?? 0, upper: upper?.count ?? 0, hits: hits, lastHit: lastHit)
    }

    /// Of a step that was just opened. More pairs than there are is all of them: who has not made `rest` himself compares.
    mutating func goOn(from rest: PointerSearchRest.Step) {
        (lower, upper) = (lower?.prefix(rest.lower), upper?.suffix(rest.upper))
        (hits, lastHit) = (rest.hits, rest.lastHit)
        taken = count - (lower?.count ?? 0) - (upper?.count ?? 0)
    }
}

private extension PointerSearchProgress {
    /// A step with another open after it is still busy with the last one it took.
    mutating func count(_ open: [PointerSearchStep]) {
        guard !open.isEmpty else { return }
        var share = 0.0
        for index in open.indices.prefix(3).reversed() {
            let done = open[index].taken - (index + 1 < open.count ? 1 : 0)
            share = (Double(done) + share) / Double(max(open[index].count, 1))
            if index == 0 { branchesDone = done }
        }
        self.share = share
    }
}
