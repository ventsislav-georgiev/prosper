import Foundation

extension PointerMapRoom {
    /// #3478: as `open`, for a file of paths.
    package func openPaths(_ file: URL) throws(PointerMapFault) -> PointerResults {
        defer { unlink(file.path) }
        return try PointerResults(opening: file)
    }
}

/// #3478: one search for paths on an open map, from its start to the open file of what was found. It works on the map alone and never
/// asks the program for anything. `run` works on the caller's thread until it ends, once; the rest is for any thread.
///
/// The crew knows no limit. All are kept in here: at one `run` stops taking paths, and soon every worker waits for that, until somebody
/// says to go on. So nothing is searched twice and nothing found is lost, and a search that has just as many paths as it may is done.
package final class PointerPathsJob: @unchecked Sendable, PointerMapPrivate {
    private let map: PointerMap, comparison: PointerComparison?, wish: MemoryPathsWish, room: PointerMapRoom, workers: Int
    private let limits: PointerResultsWriter.Limits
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

    private init(_ map: PointerMap, _ comparison: PointerComparison?, _ wish: MemoryPathsWish, _ room: PointerMapRoom,
                 _ limits: PointerResultsWriter.Limits, _ workers: Int, _ freeSpace: @escaping @Sendable () -> UInt64) {
        (self.map, self.comparison, self.wish, self.room, self.limits, self.workers) = (map, comparison, wish, room, limits, workers)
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
            return MemoryPathsProgress(addresses: UInt64(clamping: now?.addresses ?? 0), paths: UInt64(clamping: kept),
                                       share: UInt16(clamping: Int((min(max(now?.share ?? 0, 0), 1) * 1000).rounded(.down))))
        }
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

    /// `onAsk`, on the caller's thread: from here on it waits.
    package func run(onAsk: (MemoryPathsAsk) -> Void) throws(PointerMapFault) -> (held: PointerPathsHeld, end: MemoryPathsFound.End) {
        guard wish.makesSense else { throw .notWhole }
        var open = wish.settings
        open.mostPaths = .max
        let search: PointerSearch
        do throws(PointerSearchFault) {
            let from = PointerSearchBranch(address: wish.target)
            if let comparison { search = try PointerSearch(comparison, from: from, settings: open) } else { search = try PointerSearch(map, from: from, settings: open) }
        } catch { throw .notWhole }
        let file = room.newFile(), crew = PointerSearchCrew(search, workers: workers)
        let writer = try PointerResultsWriter(file: file, map: map, target: wish.target, settings: wish.settings, starts: comparison?.starts ?? 1,
                                              limits: limits, block: block, calls: calls)
        // After an end without paths its file goes at once, not with this job. After a good one this does nothing.
        defer { writer.discard() }
        let isWanted = gate.withLock {
            (self.crew, self.writer) = (crew, writer)
            // One that came before did not know them.
            if isCancelled { crew.cancel() }
            return !isDiscarded
        }
        guard isWanted else { throw .cancelled }

        var stand = Stand(limits: limits, most: wish.settings.mostPaths), fault: PointerMapFault?, enough: MemoryPathsFound.End?
        let outcome: PointerSearchCrewOutcome
        do throws(PointerSearchCrewFault) {
            outcome = try crew.run(found: { paths in
                do throws(PointerMapFault) {
                    enough = try take(paths, writer, &stand, onAsk)
                } catch { fault = error }
                return fault == nil && enough == nil
            })
        } catch { throw .closed }
        if let fault { throw fault }
        let end: MemoryPathsFound.End = enough ?? (outcome.end == .done ? .done : .cancelled)
        try writer.finish(PointerResultsEnd(end))
        let results = try room.openPaths(file)
        if gate.withLock({ isDiscarded }) { throw .cancelled }
        return (PointerPathsHeld(results, map), end)
    }

    /// The limits as they stand now.
    private struct Stand {
        var limits: PointerResultsWriter.Limits
        var most: Int
    }

    /// Takes all of them, however often it has to ask. Not nil: it is enough, at this limit.
    private func take(_ paths: [PointerPath], _ writer: PointerResultsWriter, _ stand: inout Stand, _ onAsk: (MemoryPathsAsk) -> Void) throws(PointerMapFault) -> MemoryPathsFound.End? {
        var left = paths[...]
        while !left.isEmpty {
            let before = writer.count
            guard before < stand.most else {
                guard stand.most < MemoryPathsWish.mostPaths, waits(.paths, UInt64(stand.most), before, onAsk) else { return .paths }
                // Below 2^27, so this does not run over.
                stand.most = min(stand.most * 2, MemoryPathsWish.mostPaths)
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
                let (more, over) = stand.limits.file.multipliedReportingOverflow(by: 2)
                guard waits(.size, stand.limits.file, after, onAsk) else { return .size }
                stand.limits.file = over ? .max : more
            case .free:
                guard waits(.freeSpace, stand.limits.free, after, onAsk) else { return .freeSpace }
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
