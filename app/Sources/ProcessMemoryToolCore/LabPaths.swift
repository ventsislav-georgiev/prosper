import Foundation
import ProcessMemoryCore

/// #3478: the one search for paths on the map (LabMap), or (#3616) the one check of the paths that are there, and those paths. As the map they stay open in here without a name on the
/// disk: Prosper gets a page at a time. The search works on a queue of its own and never asks the program for anything, a check (LabCheck)
/// on the same one; all here is for any thread, but `page` and `take`, which read the program, for the queue of the calls.
final class LabPaths: @unchecked Sendable {   // all that changes under `lock`
    /// Beside the maps, with the same rules.
    static func room(_ settings: ScanSettings) -> PointerMapRoom {
        PointerMapRoom(folder: settings.folder.appendingPathComponent("paths", isDirectory: true))
    }

    private let settings: ScanSettings, limits: PointerResultsWriter.Limits
    /// #3615: whatever is in there goes with the end of a search.
    private let starts: LabStarts
    /// Before a comparison is made, on `queue`. For tests.
    var onComparing: @Sendable () -> Void = {}
    /// #3616: before a check begins, and when its new list is whole but not yet the one that is there. On `queue`. For tests.
    var onChecking: @Sendable () -> Void = {}, onChecked: @Sendable () -> Void = {}
    private let queue = DispatchQueue(label: "eu.illegible.prosper.memory-tool.paths", qos: .userInitiated)
    private let over = DispatchGroup()
    private let lock = NSLock()
    /// #3617: `held` was taken from an earlier start, or a check made it of such a one.
    private var isTaken = false
    private var cancelled = 0
    /// Never both.
    private var search: LabPathsSearch?, check: LabCheck?
    private var held: PointerPathsHeld?
    /// #3628: what the search that found `held` has left. In here only, and never without `held`.
    private var rest: PointerPathsRest?
    /// #3682: the person forgot the starts while `search` ran: what that leaves of them is not kept.
    private var wasForgotten = false
    private var isClosed = false

    init(_ settings: ScanSettings, limits: PointerResultsWriter.Limits = .init(), starts: LabStarts) { (self.settings, self.limits, self.starts) = (settings, limits, starts) }

    var isRunning: Bool { running != nil }
    /// What runs, as the word for a call that must wait for it.
    var running: LabNo? { lock.withLock { search != nil ? .pathsRun : check != nil ? .checkRuns : nil } }
    /// Of the last search or check that was done, or as it was taken, until the next search begins.
    var found: PointerPathsHeld? { lock.withLock { held } }
    /// At a limit, for an answer.
    var isWaiting: Bool { lock.withLock { search }?.job?.isWaiting ?? false }
    /// nil also while it waits for an answer, and while a comparison is made: then there is nothing new until that comes.
    var news: LabNews? {
        let (search, check) = lock.withLock { (self.search, self.check) }
        return search?.job?.progress.map(LabNews.pathsProgress) ?? check?.progress.map(LabNews.checkProgress)
    }

    /// false: one runs, or the program is closed. `onNews`, on the queue of the work: each question, then how it ended. `chosen`: with none it is
    /// the plain search. When the end is said no start is held here any more.
    func start(_ wish: MemoryPathsWish, on map: PointerMap, comparing chosen: [LabStart] = [], onNews: @escaping @Sendable (LabNews) -> Void) -> Bool {
        let search = LabPathsSearch(chosen)
        if chosen.isEmpty { search.goesOn(with: PointerPathsJob(map, wish, room: Self.room(settings), limits: limits, freeSpace: settings.freeSpace)) }
        let isFirst = lock.withLock {
            guard self.search == nil, check == nil, !isClosed else { return false }
            (self.search, held, rest, isTaken, wasForgotten) = (search, nil, nil, false, false)
            return true
        }
        guard isFirst else { return false }
        begin(search, wish, map, onNews)
        return true
    }

    // MARK: #3628

    var hasRest: Bool { lock.withLock { rest != nil } }
    /// Its map is gone.
    func dropRest() { lock.withLock { rest = nil } }

    /// false: something runs, nothing is left, or the program is closed. `map`: the one the search was begun on. As `start`, but the list and the
    /// rest stay until the new list is whole.
    func goOn(on map: PointerMap, comparing chosen: [LabStart] = [], onNews: @escaping @Sendable (LabNews) -> Void) -> Bool {
        let begun: (LabPathsSearch, PointerPathsRest)? = lock.withLock {
            guard search == nil, check == nil, !isClosed, let rest, let held else { return nil }
            let new = LabPathsSearch(chosen, from: (rest, held))
            (search, wasForgotten) = (new, false)
            return (new, rest)
        }
        guard let (new, rest) = begun else { return false }
        begin(new, rest.wish, map, onNews)
        return true
    }

    private func begin(_ search: LabPathsSearch, _ wish: MemoryPathsWish, _ map: PointerMap, _ onNews: @escaping @Sendable (LabNews) -> Void) {
        over.enter()
        queue.async { [self] in
            let news = work(search, wish, map, onNews)
            over.leave()
            onNews(news)
        }
    }

    private func work(_ search: LabPathsSearch, _ wish: MemoryPathsWish, _ map: PointerMap, _ onNews: (LabNews) -> Void) -> LabNews {
        var done: Done?, why = LabNews.pathsStopped(.file, limit: 0)
        do throws(Stop) { done = try run(search, wish, map, onNews) } catch { why = error.news }
        // While it still counts as one that runs: a start that comes later is for the next one.
        search.isOver()
        starts.letGo()
        return lock.withLock {
            self.search = nil
            guard let done, !isClosed else { return why }
            (held, rest) = (done.held, done.rest)
            if wasForgotten, rest?.isOfStarts == true { rest = nil }
            return .pathsFound(MemoryPathsFound(count: UInt64(done.held.count), end: done.end, missing: UInt32(clamping: done.missing), changed: UInt32(clamping: done.changed),
                                                restAt: rest?.share))
        }
    }

    private struct Done { let held: PointerPathsHeld, end: MemoryPathsFound.End, rest: PointerPathsRest?, missing: Int, changed: Int }
    private struct Stop: Error { let news: LabNews }

    /// A function of its own: what it holds of the starts is gone when it comes back.
    private func run(_ search: LabPathsSearch, _ wish: MemoryPathsWish, _ map: PointerMap, _ onNews: (LabNews) -> Void) throws(Stop) -> Done {
        var comparison: PointerComparison?
        let from = search.from, chosen = search.starts
        if let from, chosen.isEmpty {
            search.goesOn(with: PointerPathsJob(map, nil, goingOn: from.rest, after: from.held, room: Self.room(settings), freeSpace: settings.freeSpace))
        } else if search.job == nil {
            onComparing()
            do throws(PointerCompareFault) {
                let made = try PointerComparison(map, with: chosen.map(\.map), isCancelled: { search.isCancelled })
                search.goesOn(with: from.map { PointerPathsJob(made.searched, made, goingOn: $0.rest, after: $0.held, room: Self.room(settings), freeSpace: settings.freeSpace) }
                    ?? PointerPathsJob(made, wish, room: Self.room(settings), limits: limits, freeSpace: settings.freeSpace))
                comparison = made
            } catch { throw Stop(news: Self.news(error, chosen.map(\.number))) }
        }
        guard let job = search.job else { throw Stop(news: .pathsStopped(.file, limit: 0)) }   // it was given one above
        do throws(PointerMapFault) {
            let (held, end, rest) = try job.run { onNews(.pathsAsk($0)) }
            return Done(held: held, end: end, rest: rest, missing: comparison?.missing ?? 0, changed: comparison?.changed ?? 0)
        } catch {
            switch error {
            case .diskFull: throw Stop(news: .pathsStopped(.freeSpace, limit: limits.free))
            case .cancelled where from != nil: throw Stop(news: .pathsStopped(.cancelled, limit: 0))
            case .missing where from != nil: throw Stop(news: .pathsStopped(.otherStarts, limit: 0))
            default: throw Stop(news: .pathsStopped(.file, limit: 0))
            }
        }
    }

    /// `numbers`: of the starts, in the order they were compared in.
    static func news(_ fault: PointerCompareFault, _ numbers: [UInt32]) -> LabNews {
        func of(_ why: MemoryPathsStop, _ place: Int) -> LabNews { .pathsStopped(why, limit: numbers.indices.contains(place) ? UInt64(numbers[place]) : 0) }
        return switch fault {
        case .tooManyMaps: .pathsStopped(.tooManyStarts, limit: UInt64(LabWire.mostStarts))
        case .sameMap(let place): of(.sameStart, place)
        case .otherProgram(let place): of(.otherProgram, place)
        case .otherMask(let place): of(.otherMask, place)
        case .address(let place): of(.startAddress, place)
        case .otherStep(let place): of(.otherStep, place)
        case .cancelled: .pathsStopped(.cancelled, limit: 0)
        }
    }

    // MARK: #3616

    /// One after the other, never while something runs. `handed` was looked at (LabHanded.isRight). The list that is there goes when the new one is
    /// whole, and stays when that is refused. `since`: `cancels` when it was asked for; any that came later ends it (#3617).
    func take(_ handed: LabHanded, in source: PointerMapJob.Source, since: Int? = nil) throws(ProgramModuleFault) -> LabReply {
        let new: PointerPathsHeld, isOtherBuild: Bool, since = since ?? cancels, isCancelled: () -> Bool = { [self] in lock.withLock { isClosed || cancelled != since } }
        switch try LabCheck.take(handed, in: source, settings, isCancelled: isCancelled) {
        case .success(let taken): (new, isOtherBuild) = taken
        case .failure(let no): return .refused(no.why)
        }
        let isTaken = lock.withLock {
            guard search == nil, check == nil, !isClosed, cancelled == since else { return false }
            (held, rest, self.isTaken) = (new, nil, true)
            return true
        }
        return isTaken ? .pathsTaken(count: UInt64(new.count), depth: UInt8(clamping: new.results.settings.depth), isOtherBuild: isOtherBuild) : .refused(.cannotTake)
    }

    /// false: something runs, there is no list, or the program is closed. `onNews`, on the queue of the work: how it ended.
    func check(for address: UInt64, in source: PointerMapJob.Source, onNews: @escaping @Sendable (LabNews) -> Void) -> Bool {
        let begun: LabCheck? = lock.withLock {
            guard search == nil, check == nil, !isClosed, let held else { return nil }
            let new = LabCheck(held, for: address)
            check = new
            return new
        }
        guard let begun else { return false }
        over.enter()
        queue.async { [self] in
            let news = work(begun, source)
            over.leave()
            onNews(news)
        }
        return true
    }

    private func work(_ check: LabCheck, _ source: PointerMapJob.Source) -> LabNews {
        onChecking()
        let end = check.run(in: source, settings, limits)
        onChecked()
        // It holds the old list no more, whoever still holds this.
        check.isOver()
        return lock.withLock {
            self.check = nil
            switch end {
            case .stopped(let why, let limit): return .checkStopped(why, limit: limit)
            case .done(let new, let checked):
                // One that came after the last look of the work, but before this: the list is as it was.
                guard !isClosed, !check.isCancelled else { return .checkStopped(.cancelled, limit: 0) }
                (held, rest) = (new, nil)
                return .pathsChecked(checked)
            }
        }
    }

    // MARK: the end

    /// #3617: how many there were. Only for whoever takes a list.
    var cancels: Int { lock.withLock { cancelled } }

    func cancel(isAgain: Bool = false) {
        if !isAgain { lock.withLock { cancelled += 1 } }
        let (search, check) = lock.withLock { (self.search, self.check) }
        search?.cancel()
        check?.cancel()
    }

    /// #3617: the person forgets the saved starts. A search without one goes on, and what it found stays.
    /// #3682: `restToo`: also what a search with starts has left, or will have when it ends. false: they were handed in for a search that came to
    /// nothing, and it can still go on.
    func letGoOfStarts(restToo: Bool) {
        let search = lock.withLock {
            if restToo {
                wasForgotten = true     // also when nothing runs: each search begins with false
                if rest?.isOfStarts == true { rest = nil }
            }
            if isTaken {
                check?.cancel()     // in here: at its end it asks for that under this lock, and would put its list there
                (held, rest, isTaken) = (nil, nil, false)
            }
            return self.search
        }
        if let search, !search.starts.isEmpty { search.cancel() }
        starts.letGo()
    }

    /// false: no search waits for the answer to this question.
    func answer(_ number: UInt32, goOn: Bool) -> Bool { lock.withLock { search }?.job?.answer(number, goOn: goOn) ?? false }

    /// The program is closed: no paths are held or searched for from here on.
    func clear() {
        let (search, check) = lock.withLock {
            (isClosed, held, rest) = (true, nil, nil)
            return (self.search, self.check)
        }
        search?.discard()
        check?.cancel()
    }

    /// `read`: of the program. No paths are an empty page, as no hits are.
    func page(from: UInt64, count: Int, bytes: Int, read: (UInt64, Int) throws(ReadFault) -> [UInt8]?) throws(ReadFault) -> LabReply {
        guard let found, let from = Int(exactly: from) else { return .paths(MemoryPathsPage(count: found?.count ?? 0, libraries: [], rows: [])) }
        return try found.page(from: from, count: count, bytes: bytes, room: LabWire.mostBytes, read: read).map(LabReply.paths) ?? .refused(.file)
    }

    /// As LabMap's.
    func whenOver(within seconds: Double, on queue: DispatchQueue, _ then: @escaping @Sendable () -> Void) {
        guard isRunning else { return then() }
        DispatchQueue.global(qos: .userInitiated).async { [over] in
            _ = over.wait(timeout: .now() + seconds)
            queue.async(execute: then)
        }
    }
}

/// #3615: one search from its start to its end. With saved starts there is no job at first: the comparison is made before, which can take as long
/// as reading every pair once, and a cancel counts then too. For any thread.
private final class LabPathsSearch: @unchecked Sendable {   // all under `lock`
    private let lock = NSLock()
    private var chosen: [LabStart]
    /// #3628
    private var before: (rest: PointerPathsRest, held: PointerPathsHeld)?
    private var work: PointerPathsJob?
    private var wantsNoMore = false, wantsNothing = false

    init(_ chosen: [LabStart], from before: (rest: PointerPathsRest, held: PointerPathsHeld)? = nil) { (self.chosen, self.before) = (chosen, before) }

    var from: (rest: PointerPathsRest, held: PointerPathsHeld)? { lock.withLock { before } }

    var starts: [LabStart] { lock.withLock { chosen } }
    var job: PointerPathsJob? { lock.withLock { work } }
    var isCancelled: Bool { lock.withLock { wantsNoMore } }

    /// A cancel that came before did not know the job.
    func goesOn(with job: PointerPathsJob) {
        let (isCancelled, isDiscarded) = lock.withLock {
            work = job
            return (wantsNoMore, wantsNothing)
        }
        if isDiscarded { job.discard() } else if isCancelled { job.cancel() }
    }

    func cancel() {
        let job = lock.withLock {
            wantsNoMore = true
            return work
        }
        job?.cancel()
    }

    func discard() {
        let job = lock.withLock {
            (wantsNoMore, wantsNothing) = (true, true)
            return work
        }
        job?.discard()
    }

    /// Holds no start and no list any more, whoever still holds this.
    func isOver() { lock.withLock { (chosen, work, before) = ([], nil, nil) } }
}
