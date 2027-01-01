import Foundation

extension PointerMapRoom {
    /// #3478: as `open`, for a file of paths.
    package func openPaths(_ file: URL) throws(PointerMapFault) -> PointerResults {
        defer { unlink(file.path) }
        return try PointerResults(opening: file)
    }
}

/// #3628: what is left of a search that was stopped, for as long as its map and its list are there. It is never written: a few KB, and the paths
/// that were found but had no room in the list any more, a few thousand at most.
package struct PointerPathsRest: Sendable, PointerMapPrivate {
    package let wish: MemoryPathsWish
    /// In thousandths, as MemoryPathsProgress.
    package let share: UInt16
    /// Without branches: the map and the starts it was begun with.
    let mark: PointerSearchRest
    /// nil: all was gone through, and only `more` is left.
    let search: PointerSearchRest?
    let more: [PointerPath]
    /// Where the libraries of the list and their segments are in the map.
    let sources: [PointerResultsWriter.Source]
    /// To go on is the answer "go on" to the limit it ended at.
    let limits: PointerResultsWriter.Limits, most: Int
    /// #3682: of a search with saved starts: it knows where the value was in each.
    package var isOfStarts: Bool { !mark.compared.isEmpty }
}

/// #3478: one search for paths on an open map, from its start to the open file of what was found. It works on the map alone and never
/// asks the program for anything. `run` works on the caller's thread until it ends, once; the rest is for any thread.
///
/// The crew knows no limit. All are kept in here: at one `run` stops taking paths, and soon every worker waits for that, until somebody
/// says to go on. So nothing is searched twice and nothing found is lost, and a search that has just as many paths as it may is done.
package final class PointerPathsJob: @unchecked Sendable, PointerMapPrivate {
    private let map: PointerMap, comparison: PointerComparison?, wish: MemoryPathsWish, room: PointerMapRoom, workers: Int
    private let limits: PointerResultsWriter.Limits
    /// #3628: what it goes on from. The list is only read.
    private let from: (rest: PointerPathsRest, held: PointerPathsHeld)?
    private let calls: PointerMapCalls
    /// A block of the writer. For tests.
    var block = 1 << 20

    private let gate = NSCondition()
    // All below under `gate`.
    private var crew: PointerSearchCrew?
    private var writer: PointerResultsWriter?
    private var kept = 0
    private var isCancelled = false, isDiscarded = false
    private var asked: UInt32 = 0
    private var waiting: MemoryPathsAsk?
    private var goesOn = false

    /// `freeSpace`: free bytes on the disk of the room.
    package convenience init(_ map: PointerMap, _ wish: MemoryPathsWish, room: PointerMapRoom, limits: PointerResultsWriter.Limits = .init(),
                             workers: Int = PointerSearchCrew.usualWorkers, freeSpace: @escaping @Sendable () -> UInt64) {
        self.init(map, nil, wish, room, limits, workers, freeSpace)
    }

    /// #3613: on the searched map of `comparison`, and only what leads to the value in all its other maps too.
    package convenience init(_ comparison: PointerComparison, _ wish: MemoryPathsWish, room: PointerMapRoom, limits: PointerResultsWriter.Limits = .init(),
                             workers: Int = PointerSearchCrew.usualWorkers, freeSpace: @escaping @Sendable () -> UInt64) {
        self.init(comparison.searched, comparison, wish, room, limits, workers, freeSpace)
    }

    /// #3628: goes on with what another one has left. Its list begins with the paths of `held`, the one that other one made. The same map, and the
    /// same starts in the same order. Any error, also a cancel while the paths are copied, leaves both as they are.
    package convenience init(_ map: PointerMap, _ comparison: PointerComparison?, goingOn rest: PointerPathsRest, after held: PointerPathsHeld, room: PointerMapRoom,
                             workers: Int = PointerSearchCrew.usualWorkers, freeSpace: @escaping @Sendable () -> UInt64) {
        self.init(map, comparison, rest.wish, room, rest.limits, workers, freeSpace, (rest, held))
    }

    private init(_ map: PointerMap, _ comparison: PointerComparison?, _ wish: MemoryPathsWish, _ room: PointerMapRoom,
                 _ limits: PointerResultsWriter.Limits, _ workers: Int, _ freeSpace: @escaping @Sendable () -> UInt64,
                 _ from: (rest: PointerPathsRest, held: PointerPathsHeld)? = nil) {
        (self.map, self.comparison, self.wish, self.room, self.limits, self.workers, self.from) = (map, comparison, wish, room, limits, workers, from)
        var calls = PointerMapCalls()
        calls.free = { _ in freeSpace() }
        self.calls = calls
    }

    package var isWaiting: Bool { gate.withLock { waiting != nil } }

    /// nil: it waits for an answer.
    package var progress: MemoryPathsProgress? {
        gate.withLock {
            guard waiting == nil else { return nil }
            let now = crew?.progress
            return MemoryPathsProgress(addresses: UInt64(clamping: now?.addresses ?? 0), paths: UInt64(clamping: kept), share: share(now))
        }
    }
    private func share(_ now: PointerSearchCrewProgress?) -> UInt16 {
        guard let now else { return from?.rest.share ?? 0 }
        return UInt16(clamping: Int((min(max(now.share, 0), 1) * 1000).rounded(.down)))
    }

    /// What was found stays. While it waits for an answer: that is enough.
    package func cancel() {
        gate.withLock {
            isCancelled = true
            crew?.cancel()
            gate.broadcast()
        }
    }

    /// Nothing is left of it, at whatever step it comes before the end of `run`.
    package func discard() {
        gate.withLock {
            (isCancelled, isDiscarded) = (true, true)
            crew?.cancel()
            writer?.discard()
            gate.broadcast()
        }
    }

    /// false: it does not wait, or for the answer to another question.
    package func answer(_ number: UInt32, goOn: Bool) -> Bool {
        gate.withLock {
            guard waiting?.number == number, !isCancelled else { return false }
            (waiting, goesOn) = (nil, goOn)
            gate.broadcast()
            return true
        }
    }

    /// `onAsk`, on the caller's thread: from here on it waits. `rest`: nil when nothing is left, or no list could take more.
    /// #3628: `missing`: what it goes on from is of another map, or of other starts.
    package func run(onAsk: (MemoryPathsAsk) -> Void) throws(PointerMapFault) -> (held: PointerPathsHeld, end: MemoryPathsFound.End, rest: PointerPathsRest?) {
        guard wish.makesSense else { throw .notWhole }
        var open = wish.settings
        open.mostPaths = .max
        let search: PointerSearch
        do throws(PointerSearchFault) {
            let from = PointerSearchBranch(address: wish.target)
            if let comparison { search = try PointerSearch(comparison, from: from, settings: open) } else { search = try PointerSearch(map, from: from, settings: open) }
        } catch { throw .notWhole }
        let file = room.newFile(), crew: PointerSearchCrew?
        if let from, !from.rest.mark.isOfSame(PointerSearchRest(search, progress: .init(), parts: [])) { throw .missing }
        if let rest = from?.rest.search {
            do throws(PointerSearchRestFault) { crew = try PointerSearchCrew(search, from: rest, workers: workers) } catch { throw .missing }
        } else { crew = from == nil ? PointerSearchCrew(search, workers: workers) : nil }
        var stand = Stand(limits: limits, most: from?.rest.most ?? wish.settings.mostPaths), settings = wish.settings
        settings.mostPaths = stand.most
        let writer = try PointerResultsWriter(file: file, map: map, target: wish.target, settings: settings, starts: comparison?.starts ?? 1,
                                              limits: limits, block: block, calls: calls)
        // After an end without paths its file goes at once, not with this job. After a good one this does nothing.
        defer { writer.discard() }
        let isWanted = gate.withLock {
            (self.crew, self.writer) = (crew, writer)
            // One that came before did not know them.
            if isCancelled { crew?.cancel() }
            return !isDiscarded
        }
        guard isWanted else { throw .cancelled }

        var fault: PointerMapFault?, enough: MemoryPathsFound.End?, left = from?.rest.search, isDone = true
        if let from {
            try copy(from.held.results, from.rest.sources, writer, &stand)
            enough = try take(from.rest.more, writer, &stand, onAsk)
        }
        if let crew, enough == nil {
            let outcome: PointerSearchCrewOutcome
            do throws(PointerSearchCrewFault) {
                outcome = try crew.run(found: { paths in
                    // #3628: after "enough" it is cancelled, not refused: then it tells what it has not gone through, and what it still gives is kept.
                    guard enough == nil else {
                        stand.more += paths
                        return true
                    }
                    do throws(PointerMapFault) {
                        enough = try take(paths, writer, &stand, onAsk)
                        if enough != nil { crew.cancel() }
                    } catch { fault = error }
                    return fault == nil
                })
            } catch { throw .closed }
            if let fault { throw fault }
            (left, isDone) = (crew.rest, outcome.end == .done)
        }
        let end: MemoryPathsFound.End = enough ?? (isDone ? .done : .cancelled), count = writer.count
        try writer.finish(PointerResultsEnd(end))
        let results = try room.openPaths(file)
        if gate.withLock({ isDiscarded }) { throw .cancelled }
        return (PointerPathsHeld(results, map), end, count < MemoryPathsWish.mostPaths ? rest(left, stand, writer, end, PointerSearchRest(search, progress: .init(), parts: [])) : nil)
    }

    /// The limits as they stand now.
    private struct Stand {
        var limits: PointerResultsWriter.Limits
        var most: Int
        /// #3628: found, but there was no room for them.
        var more: [PointerPath] = []

        mutating func raiseFile() {
            let (more, over) = limits.file.multipliedReportingOverflow(by: 2)
            limits.file = over ? .max : more
        }
        /// `most` is below 2^27, so this does not run over.
        mutating func raiseMost() { most = min(most * 2, MemoryPathsWish.mostPaths) }
    }

    /// #3628
    private func rest(_ left: PointerSearchRest?, _ stand: Stand, _ writer: PointerResultsWriter, _ end: MemoryPathsFound.End, _ mark: PointerSearchRest) -> PointerPathsRest? {
        guard left != nil || !stand.more.isEmpty else { return nil }
        var stand = stand
        switch end {
        case .paths: stand.raiseMost()
        case .size: stand.raiseFile()
        case .done, .cancelled, .freeSpace: break
        }
        return PointerPathsRest(wish: wish, share: share(gate.withLock { crew }?.progress), mark: mark, search: left, more: stand.more, sources: writer.sources,
                                limits: stand.limits, most: stand.most)
    }

    /// #3628: the paths that are there, in their order. Nothing is asked: what stops it leaves the old list, which has them all.
    private func copy(_ old: PointerResults, _ sources: [PointerResultsWriter.Source], _ writer: PointerResultsWriter, _ stand: inout Stand) throws(PointerMapFault) {
        var at = 0
        while at < old.count {
            guard !gate.withLock({ isCancelled }) else { throw .cancelled }
            var paths: [PointerPath] = []
            for row in at..<min(at + 4096, old.count) {
                guard let path = old.row(row), sources.indices.contains(path.library), sources[path.library].segments.indices.contains(path.segment) else { throw .damaged }
                let source = sources[path.library]
                paths.append(PointerPath(start: PointerMapSpot(library: source.library, segment: source.segments[path.segment], offset: path.offset), offsets: path.offsets))
            }
            try writer.add(paths)
            at = writer.count
            gate.withLock { kept = at }
            switch writer.lack {
            case nil: break
            case .free: throw .diskFull
            case .file:     // the old one fitted; the larger number of the most paths can take a byte more
                stand.raiseFile()
                try writer.goOn(limits: stand.limits, mostPaths: stand.most)
            }
        }
    }

    /// Takes all of them, however often it has to ask. Not nil: it is enough, at this limit, and the others are in `stand`.
    private func take(_ paths: [PointerPath], _ writer: PointerResultsWriter, _ stand: inout Stand, _ onAsk: (MemoryPathsAsk) -> Void) throws(PointerMapFault) -> MemoryPathsFound.End? {
        var left = paths[...]
        func enough(_ end: MemoryPathsFound.End) -> MemoryPathsFound.End {
            stand.more += left
            return end
        }
        while !left.isEmpty {
            let before = writer.count
            guard before < stand.most else {
                guard stand.most < MemoryPathsWish.mostPaths, waits(.paths, UInt64(stand.most), before, onAsk) else { return enough(.paths) }
                stand.raiseMost()
                try writer.goOn(limits: stand.limits, mostPaths: stand.most)
                continue
            }
            try writer.add(Array(left.prefix(stand.most - before)))
            let after = writer.count
            left = left.dropFirst(after - before)
            gate.withLock { kept = after }
            switch writer.lack {
            case nil: continue
            case .file:
                guard waits(.size, stand.limits.file, after, onAsk) else { return enough(.size) }
                stand.raiseFile()
            case .free:
                guard waits(.freeSpace, stand.limits.free, after, onAsk) else { return enough(.freeSpace) }
            }
            try writer.goOn(limits: stand.limits, mostPaths: stand.most)
        }
        return nil
    }

    /// Until the answer comes. false: enough, also after a cancel, which is never asked about anything any more.
    private func waits(_ why: MemoryPathsAsk.Why, _ limit: UInt64, _ paths: Int, _ onAsk: (MemoryPathsAsk) -> Void) -> Bool {
        let ask: MemoryPathsAsk? = gate.withLock {
            guard !isCancelled else { return nil }
            asked &+= 1
            let ask = MemoryPathsAsk(number: asked, why: why, limit: limit, paths: UInt64(clamping: paths))
            (waiting, goesOn) = (ask, false)
            return ask
        }
        guard let ask else { return false }
        onAsk(ask)
        return gate.withLock {
            while waiting != nil, !isCancelled { gate.wait() }
            waiting = nil
            return goesOn && !isCancelled
        }
    }
}

extension PointerResultsEnd {
    init(_ end: MemoryPathsFound.End) {
        self = switch end {
        case .done: .done
        case .cancelled: .cancelled
        case .paths: .limit
        case .size, .freeSpace: .disk
        }
    }
}
