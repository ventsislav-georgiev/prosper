import Foundation

/// #3480: goes through a file of found paths when the program was started again, and makes a new file of those that still
/// lead to what is looked for. Rows keep their order. The old file is only read, so going back is opening it again.
///
/// `run` works on the caller's thread until it ends, once. The rest is for any thread. In memory it has `piece` paths, a
/// block of the new file, `PointerCheckMissed` and the libraries of both sides: some megabytes for any number of paths.
/// Nothing of it is written to a log.
public final class PointerCheck: @unchecked Sendable, PointerMapPrivate {
    struct Stretch: PointerMapPrivate { let start: UInt64, length: UInt64 }

    let results: PointerResults
    let wish: PointerCheckWish
    private let ground: PointerCheckGround
    private let file: URL
    private let limits: PointerResultsWriter.Limits
    /// Paths that are followed together.
    let piece: Int
    private let block: Int
    private let calls: PointerMapCalls
    private let match: PointerResultsMatch
    /// Where each segment of the old file's libraries lies now. Nil: nowhere.
    private let stretches: [[Stretch?]]
    /// How far the starts of each library are moved.
    let moved: [Int64]

    private let lock = NSLock()
    // All below under `lock`.
    private var now = PointerCheckProgress()
    private var isCancelled = false
    private var hasBegun = false

    /// - Parameter file: a new name in a folder of Process Lab's own: see `PointerResultsWriter`.
    public convenience init(_ results: PointerResults, against ground: PointerCheckGround, wish: PointerCheckWish, to file: URL,
                            limits: PointerResultsWriter.Limits = .init()) {
        self.init(results, against: ground, wish: wish, to: file, limits: limits, piece: 1 << 14, block: 1 << 20, calls: .neverOver)
    }

    /// #3616. `freeSpace`: free bytes on the disk of `file`.
    package convenience init(_ results: PointerResults, against ground: PointerCheckGround, wish: PointerCheckWish, to file: URL,
                             limits: PointerResultsWriter.Limits, freeSpace: @escaping @Sendable () -> UInt64) {
        var calls = PointerMapCalls.neverOver
        calls.free = { _ in freeSpace() }
        self.init(results, against: ground, wish: wish, to: file, limits: limits, piece: 1 << 14, block: 1 << 20, calls: calls)
    }

    init(_ results: PointerResults, against ground: PointerCheckGround, wish: PointerCheckWish, to file: URL,
         limits: PointerResultsWriter.Limits, piece: Int, block: Int, calls: PointerMapCalls) {
        (self.results, self.ground, self.wish, self.file) = (results, ground, wish, file)
        (self.limits, self.piece, self.block, self.calls) = (limits, piece, block, calls)
        let match = PointerResultsMatch(results.libraries, ground.libraries), libraries = results.libraries
        self.match = match
        let moved = libraries.map { library in wish.moves.first { $0.library == library.path }?.distance ?? 0 }
        self.moved = moved
        stretches = libraries.indices.map { library in
            libraries[library].segments.indices.map { segment in
                guard let spot = Self.spot(library, segment, match) else { return nil }
                let there = ground.libraries[spot.library], now = there.segments[spot.segment]
                // A moved start is told by the new distance from its library, and this one would have none.
                if moved[library] != 0, now.start < there.entry.start { return nil }
                return Stretch(start: now.start, length: now.length)
            }
        }
        now.all = results.count
    }

    private static func spot(_ library: Int, _ segment: Int, _ match: PointerResultsMatch) -> PointerMapSpot? {
        match.path(PointerResultsPath(library: library, segment: segment, offset: 0, offsets: []))?.start
    }

    public var progress: PointerCheckProgress { lock.withLock { now } }

    /// Ends the work within one page, and leaves no file. After the file has its name this does nothing.
    public func cancel() { lock.withLock { isCancelled = true } }

    private var isStopped: Bool { lock.withLock { isCancelled } }

    private func goOn() throws(PointerCheckStop) { if isStopped { throw .cancelled } }

    public func run() -> PointerCheckEnd {
        let isFirst = lock.withLock {
            defer { hasBegun = true }
            return !hasBegun
        }
        guard isFirst else { return .stopped(.file(.closed)) }
        do throws(PointerCheckStop) { return .done(try work()) } catch { return .stopped(error) }
    }

    private static func filed<T>(_ work: () throws(PointerMapFault) -> T) throws(PointerCheckStop) -> T {
        do throws(PointerMapFault) { return try work() } catch { throw error == .cancelled ? .cancelled : .file(error) }
    }

    private func work() throws(PointerCheckStop) -> PointerCheckDone {
        if let fault = wish.fault { throw fault }
        let paths = Set(results.libraries.map(\.path))
        guard wish.moves.allSatisfy({ paths.contains($0.library) }) else { throw .badMove }
        if case .map = ground.kind, case .value = wish.goal { throw .needsProgram }
        var info = stat()
        guard lstat(file.path, &info) != 0 else { throw .nameTaken }
        try goOn()
        // A damaged row would only be missing in the new file.
        try Self.filed { () throws(PointerMapFault) in try results.check { isStopped } }
        let writer = try Self.filed { () throws(PointerMapFault) in
            try PointerCheckWriter(file: file, old: results, libraries: told(), limits: limits, block: block, calls: calls)
        }
        let follower = PointerCheckFollower(ground) { () throws(PointerCheckStop) in try self.goOn() }
        var missed = PointerCheckMissed(libraries: results.libraries.count), low = 0
        while low < results.count {
            try goOn()
            let rows = low..<low + min(piece, results.count - low)
            try look(at: rows, follower, writer, &missed)
            low = rows.upperBound
        }
        var proposed: [PointerCheckMove] = []
        // Something can be read nearly everywhere, so that says nothing about a move.
        if wish.findsMoves, wish.goal != .readable {
            lock.withLock { now.isTryingMoves = true }
            proposed = try moves(for: missed, follower)
        }
        lock.withLock { (now.isTryingMoves, now.isWriting) = (false, true) }
        try Self.filed { () throws(PointerMapFault) in
            try writer.finish(ground.told(wish.goal, now: Date())) { isStopped }
        }
        return PointerCheckDone(before: results.count, kept: progress.kept, missing: match.missing.map { results.libraries[$0].path },
                                changed: match.changed.map { results.libraries[$0].path }, proposed: proposed)
    }

    /// The libraries for the new file. Moved starts are those of the version that is there now, the others stay as they are.
    private func told() -> [PointerResultsLibrary] {
        results.libraries.enumerated().map { number, old in
            guard moved[number] != 0,
                  let there = old.segments.indices.compactMap({ Self.spot(number, $0, match) }).first
                      .map({ ground.libraries[$0.library] }) else { return old }
            var new = PointerResultsLibrary(there)
            new.segments = old.segments.indices.map { segment in
                Self.spot(number, segment, match).flatMap { PointerResultsSegment($0.segment, of: there) } ?? old.segments[segment]
            }
            return new
        }
    }

    /// Of the segment the path starts in, as it is now.
    func length(of path: PointerResultsPath) -> UInt64? { stretches[path.library][path.segment]?.length }

    /// Where a path starts now, its library's starts moved by `distance`. Nil: not in its segment any more.
    func start(of path: PointerResultsPath, movedBy distance: Int64) -> UInt64? {
        guard let stretch = stretches[path.library][path.segment], let offset = PointerCheckFollower.sum(path.offset, distance),
              offset < stretch.length else { return nil }
        let (start, over) = stretch.start.addingReportingOverflow(offset)
        return over ? nil : start
    }

    private func look(at rows: Range<Int>, _ follower: PointerCheckFollower, _ writer: PointerCheckWriter,
                      _ missed: inout PointerCheckMissed) throws(PointerCheckStop) {
        var paths: [PointerResultsPath] = [], numbers: [Int] = []
        for row in rows {
            guard let path = results.row(row) else { throw .file(.damaged) }
            guard wish.library == nil || results.libraries[path.library].path == wish.library, wish.takes(path.offsets) else { continue }
            paths.append(path)
            numbers.append(row)
        }
        let starts = paths.map { start(of: $0, movedBy: moved[$0.library]) }
        let right = try follower.right(try follower.ends(of: starts) { paths[$0].offsets }, wish.goal)
        var kept = 0
        for (at, path) in paths.enumerated() {
            guard right[at] != wish.keepsBroken else {
                missed.take(numbers[at], of: path.library)
                continue
            }
            // A start that is there was moved without a fault; one that is not there is kept as broken only, and never moved.
            let offset = PointerCheckFollower.sum(path.offset, moved[path.library]) ?? path.offset
            try Self.filed { () throws(PointerMapFault) in try writer.add(path, offset: offset) }
            kept += 1
        }
        lock.withLock {
            now.done += rows.count
            now.kept += kept
        }
    }
}
