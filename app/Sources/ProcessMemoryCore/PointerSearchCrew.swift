import Foundation

/// #3194: several workers go through one search and find what one would find.
///
/// Whoever comes to a place it would go on from can hand it out instead, as a branch of its own. The step that came to it
/// has decided by then that it counts, and the branch brings along the way it was reached by, so nothing depends on who
/// goes on. With one worker nothing is handed out: it is `PointerSearch.run`, order and all. With more the order is free.
///
/// The end: `unfinished` counts the branches that wait or are being gone through. One is added while the branch it comes
/// from still counts, so zero means that nothing is left and nothing can come. While it is not zero, a branch waits and a
/// free worker takes it, or somebody works, and each branch ends. Whoever sleeps does so on `gate`, and all that can end
/// a sleep is changed under it and called out.
///
/// #3627: what a cancelled crew has not gone through is `rest`, and another crew goes on from there.
///
/// A crew searches once. `cancel`, `workers` and `progress` are for any thread, also from inside the closures of `run`.
public final class PointerSearchCrew: @unchecked Sendable, PointerMapPrivate {
    /// For tests; the rest of the app takes them as they are.
    struct Limits {
        /// Branches that wait. When it is full, whoever finds one goes on with it.
        var queue = 64
        /// Paths handed over at once, and how many such pieces wait for the caller before the workers wait for it.
        var piece = 256
        var pieces = 16
        /// The least time from one progress to the next.
        var pace = Duration.milliseconds(250)
        /// See `PointerSearch.patience`.
        var patience = PointerSearch.patience
        /// On a worker's thread, each time it is about to look for a branch.
        var arrives: @Sendable () -> Void = {}
    }

    struct Job: PointerMapPrivate {
        let search: PointerSearch
        /// Of the whole search, 0 to 1.
        let part: Double
        /// #3627: what somebody has left open of it, and how much of it was done by then, 0 to 1.
        var steps: [PointerSearchRest.Step] = []
        var share = 0.0

        func rest(_ steps: [PointerSearchRest.Step]) -> PointerSearchRest.Part { .init(branch: search.branch, part: part, steps: steps) }
    }

    private enum Turn { case piece([PointerPath]), time, end }

    public static let workerNumbers = 1...64
    /// Two processors stay free for the rest of the Mac.
    public static var usualWorkers: Int { clamped(ProcessInfo.processInfo.activeProcessorCount - 2) }

    public let search: PointerSearch
    private let limits: Limits
    private let deepest: Int

    private let gate = NSCondition()
    // All below under the gate.
    private var target: Int
    private var isStarted = false, isCancelled = false, isRefused = false
    private var queue: [Job]
    private var unfinished: Int
    /// What the workers had open when they were cancelled, and at the end that and the queue.
    private var open: [PointerSearchRest.Part] = []
    private var left: PointerSearchRest?
    private var pieces: [[PointerPath]] = []
    /// Paths that were let into `pieces`; never more than the most paths.
    private var accepted = 0
    private var notGiven = 0
    private var now = PointerSearchCrewProgress()
    /// What `now.share` follows. Goes back when a branch is handed out.
    private var share = 0.0
    /// Threads that have not ended, and of them those that hold a branch but have to wait for their turn.
    private var threads = 0
    private var paused = 0
    private var counts = (handedOut: 0, mostQueued: 0, pauses: 0)

    public convenience init(_ search: PointerSearch, workers: Int = PointerSearchCrew.usualWorkers) {
        self.init(search, workers: workers, limits: Limits())
    }

    convenience init(_ search: PointerSearch, workers: Int, limits: Limits) {
        var now = PointerSearchCrewProgress()
        now.thrownAway = search.nothingYet.thrownAway
        self.init(search, workers, limits, [Job(search: search, part: 1)], now)
    }

    /// #3627: goes on where another crew was cancelled. `search` has to be the same one: the same map, address and settings,
    /// and the same maps to compare with in the same order. It finds what the other has not given and nothing else.
    ///
    /// Every number of `progress` begins where it was, the paths too: `mostPaths` holds for all pieces together. So the
    /// caller adds nothing, and the share does not jump back. Looks at the whole rest, so not on the main thread.
    public convenience init(_ search: PointerSearch, from rest: PointerSearchRest,
                            workers: Int = PointerSearchCrew.usualWorkers) throws(PointerSearchRestFault) {
        try self.init(search, from: rest, workers: workers, limits: Limits())
    }

    convenience init(_ search: PointerSearch, from rest: PointerSearchRest, workers: Int, limits: Limits) throws(PointerSearchRestFault) {
        self.init(search, workers, limits, try rest.begun(on: search), rest.progress)
    }

    private init(_ search: PointerSearch, _ workers: Int, _ limits: Limits, _ jobs: [Job], _ now: PointerSearchCrewProgress) {
        (self.search, self.limits, target) = (search, limits, Self.clamped(workers))
        (queue, unfinished, self.now, accepted) = (jobs, jobs.count, now, now.paths)
        // All but what is still to be done.
        share = jobs.reduce(1) { $0 - $1.part * (1 - $1.share) }
        deepest = max(search.settings.depth - 3, search.branch.depth + 1)
    }

    private static func clamped(_ workers: Int) -> Int { min(max(workers, workerNumbers.lowerBound), workerNumbers.upperBound) }

    /// How many work at once at most. Fewer: those too many stop at their next look, keep their branch and go on with it
    /// when somebody has ended his.
    public var workers: Int {
        get { gate.withLock { target } }
        set {
            gate.withLock {
                target = Self.clamped(newValue)
                if isStarted, !isOver, unfinished > 0 { hire() }
                gate.broadcast()
            }
        }
    }

    public var progress: PointerSearchCrewProgress { gate.withLock { now } }

    /// #3627: all that was not gone through, once `run` has ended as `cancelled`. Nil before, and after every other end: after
    /// `done` there is nothing, and after `limit` and `stopped` paths were found that nobody got, so a search that went on
    /// behind them would never give them.
    public var rest: PointerSearchRest? { gate.withLock { left } }

    /// Each worker sees it within `PointerSearch.patience` questions. Before `run`: that ends at once.
    public func cancel() {
        gate.withLock {
            isCancelled = true
            gate.broadcast()
        }
    }

    /// Goes on until every worker's thread has done its last thing, so never call it from a Swift task or the main thread.
    ///
    /// Both closures are called on the caller's thread, one call at a time. `found` gets each path once and says whether to
    /// go on; after "no" it is not called again. After a cancel it still gets what was found until then. `progress` comes
    /// at the start and then a few times a second at most, no number in it ever going back.
    ///
    /// The end is what the caller has got: `stopped` if he said so; else `limit` when he has the most paths; else
    /// `cancelled` when something was not gone through; else `done`, also when a cancel came too late to leave anything out.
    public func run(progress report: (PointerSearchCrewProgress) -> Void = { _ in },
                    found: ([PointerPath]) -> Bool) throws(PointerSearchCrewFault) -> PointerSearchCrewOutcome {
        guard start() else { throw .startedBefore }
        let clock = ContinuousClock()
        var next = clock.now
        while true {
            if clock.now >= next {
                report(progress)
                next = clock.now.advanced(by: limits.pace)
            }
            switch turn(until: Date(timeIntervalSinceNow: clock.now.duration(to: next) / .seconds(1))) {
            case .piece(let paths): if !found(paths) { refuse() }
            case .time: break
            case .end: return outcome()
            }
        }
    }

    // MARK: The caller's thread

    private func start() -> Bool {
        gate.withLock {
            guard !isStarted else { return false }
            isStarted = true
            hire()
            return true
        }
    }

    private func turn(until time: Date) -> Turn {
        gate.withLock {
            while pieces.isEmpty, threads > 0 {
                guard gate.wait(until: time) else { return .time }
            }
            guard !pieces.isEmpty else { return .end }
            if pieces.count >= limits.pieces { gate.broadcast() }
            let piece = pieces.removeFirst()
            now.paths += piece.count
            return .piece(piece)
        }
    }

    private func refuse() {
        gate.withLock {
            isRefused = true
            notGiven += pieces.reduce(0) { $0 + $1.count }
            pieces = []
            gate.broadcast()
        }
    }

    private func outcome() -> PointerSearchCrewOutcome {
        gate.withLock {
            let end: PointerSearchOutcome.End = isRefused ? .stopped : now.paths >= search.settings.mostPaths ? .limit
                : unfinished > 0 ? .cancelled : .done
            if end == .done { now.share = 1 }
            if end == .cancelled {
                left = PointerSearchRest(search, progress: now, parts: open + queue.map { $0.rest($0.steps) })
            }
            (open, queue) = ([], [])
            return PointerSearchCrewOutcome(end: end, progress: now, notGiven: notGiven)
        }
    }

    // MARK: Under the gate

    private var isOver: Bool { isCancelled || isRefused || accepted >= search.settings.mostPaths }

    private func hire() {
        while threads < target {
            threads += 1
            let thread = Thread { [self] in work() }
            thread.qualityOfService = .utility
            thread.start()
        }
    }

    // MARK: A worker's thread

    private func work() {
        let map = search.map.twin(), comparison = search.comparison?.twin(map)
        repeat { limits.arrives() } while goThroughNext(on: map, comparison)
        gate.withLock {
            threads -= 1
            gate.broadcast()
        }
    }

    /// False: there is nothing left to do.
    private func goThroughNext(on map: PointerMap, _ comparison: PointerComparison?) -> Bool {
        guard let job = next() else { return false }
        var paths: [PointerPath] = [], counted = job.search.nothingYet, open: [PointerSearchRest.Step] = []
        counted.share = job.share
        func handOver() -> Bool {
            defer { paths = [] }
            return take(paths)
        }
        func count(_ progress: PointerSearchProgress) {
            add(progress, since: counted, part: job.part)
            counted = progress
        }
        let outcome = job.search.on(map, comparison).run(from: job.steps, patience: limits.patience, isCancelled: {
            !handOver() || !keepsTurn()
        }, progress: count, handsOut: { depth, branch in
            isWorthIt(depth) && put(branch, of: job)
        }, left: { open = $0 }, found: {
            // A "no" can be a cancel too, so the place of this path is open then.
            paths.append($0)
            return paths.count < limits.piece || handOver()
        })
        // Before the branch counts as ended, or the paths could come after the end.
        _ = handOver()
        count(outcome.progress)
        gate.withLock {
            now.working -= 1
            if outcome.end == .done { unfinished -= 1 } else { self.open.append(job.rest(open)) }
            if unfinished == 0 || paused > 0 || !queue.isEmpty { gate.broadcast() }
        }
        return true
    }

    private func next() -> Job? {
        gate.withLock {
            while !isOver, unfinished > 0 {
                // Who was made to wait in the middle of a branch comes first.
                if !queue.isEmpty, paused == 0, now.working < target {
                    now.working += 1
                    return queue.removeFirst()
                }
                gate.wait()
            }
            return nil
        }
    }

    /// Three steps left to go, or the first step: that one has no brake, so all there is can lie side by side in it.
    private func isWorthIt(_ depth: Int) -> Bool { depth <= deepest }

    /// Only as many as there are workers without anything to do, those counted who are still on their way.
    private func put(_ branch: () -> (search: PointerSearch, part: Double), of job: Job) -> Bool {
        gate.withLock {
            guard !isOver, queue.count < limits.queue, target - now.working - paused > queue.count else { return false }
            let (search, part) = branch()
            queue.append(Job(search: search, part: job.part * part))
            unfinished += 1
            // The one who hands it out will count it as done.
            share -= job.part * part
            counts.handedOut += 1
            counts.mostQueued = max(counts.mostQueued, queue.count)
            gate.broadcast()
            return true
        }
    }

    /// False: it is over. What was found is in by then all the same, or is counted as not given.
    private func take(_ paths: [PointerPath]) -> Bool {
        gate.withLock {
            guard !paths.isEmpty else { return !isOver }
            while pieces.count >= limits.pieces, !isOver { gate.wait() }
            let room = isRefused ? 0 : min(search.settings.mostPaths - accepted, paths.count)
            notGiven += paths.count - room
            if room > 0 {
                accepted += room
                pieces.append(Array(paths.prefix(room)))
                gate.broadcast()
            }
            return !isOver
        }
    }

    /// Waits while there are more at work than there should be. False: it is over.
    private func keepsTurn() -> Bool {
        gate.withLock {
            if now.working > target, !isOver {
                now.working -= 1
                paused += 1
                counts.pauses += 1
                while now.working >= target, !isOver { gate.wait() }
                paused -= 1
                now.working += 1
                // The others may have waited for this one to go first.
                gate.broadcast()
            }
            return !isOver
        }
    }

    private func add(_ progress: PointerSearchProgress, since before: PointerSearchProgress, part: Double) {
        gate.withLock {
            now.addresses += progress.addresses - before.addresses
            now.questions += progress.questions - before.questions
            for index in now.thrownAway.indices { now.thrownAway[index] += progress.thrownAway[index] - before.thrownAway[index] }
            share += part * (progress.share - before.share)
            now.share = min(max(now.share, share), 1)
        }
    }

    // MARK: For tests

    var seen: (threads: Int, handedOut: Int, mostQueued: Int, pauses: Int) {
        gate.withLock { (threads, counts.handedOut, counts.mostQueued, counts.pauses) }
    }
}

/// No number in it ever goes back, `working` apart.
public struct PointerSearchCrewProgress: Equatable, Sendable {
    /// As in `PointerSearchProgress`; each worker adds its own every few thousand questions.
    public internal(set) var addresses = 0
    public internal(set) var questions = 0
    /// Those the caller was given.
    public internal(set) var paths = 0
    /// #3479: as in `PointerSearchProgress`: for each map of the comparison, the paths it was the first to refuse.
    public internal(set) var thrownAway: [Int] = []
    /// Paths the caller was given and those that were thrown away. See `PointerSearchCrewOutcome.notGiven` for the rest.
    public var found: Int { thrownAway.reduce(paths, +) }
    /// Workers that are going through a branch.
    public internal(set) var working = 0
    /// 0 to 1. A guess: it takes all branches of a step for equally large.
    public internal(set) var share = 0.0
}

public struct PointerSearchCrewOutcome: Equatable, Sendable {
    public let end: PointerSearchOutcome.End
    public let progress: PointerSearchCrewProgress
    /// Paths that were found and not given: after a "no", or more than the most paths. None after a mere cancel.
    public let notGiven: Int
}

public enum PointerSearchCrewFault: Error, Equatable, Sendable {
    /// A crew searches once: this one is at it, or was.
    case startedBefore
}
