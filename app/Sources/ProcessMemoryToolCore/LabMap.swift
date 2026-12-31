import Foundation
import ProcessMemoryCore

/// #3467: the one map of pointers of the opened program. It stays open in here, and nobody hears where its file was: the
/// search for paths (LabPaths) asks it here. It works on a queue of its own, so that calls are answered meanwhile; all here is
/// for any thread.
final class LabMap: @unchecked Sendable {   // all that changes under `lock`
    /// The least time between two words on how far it is, in seconds.
    static let pace = 0.1

    /// Beside the files of a search, in a folder of its own.
    static func room(_ settings: ScanSettings) -> PointerMapRoom {
        PointerMapRoom(folder: settings.folder.appendingPathComponent("maps", isDirectory: true))
    }

    private let source: PointerMapJob.Source, settings: ScanSettings
    private let queue = DispatchQueue(label: "eu.illegible.prosper.memory-tool.map", qos: .userInitiated)
    private let over = DispatchGroup()
    private let lock = NSLock()
    private var job: PointerMapJob?
    private var held: PointerMap?
    private var isClosed = false

    init(_ source: PointerMapJob.Source, settings: ScanSettings) { (self.source, self.settings) = (source, settings) }

    var isRunning: Bool { lock.withLock { job != nil } }
    /// Of the last work that was done, until the next one begins.
    var made: PointerMap? { lock.withLock { held } }
    var news: LabNews? {
        lock.withLock { job }.map { job in
            let now = job.progress
            return .mapProgress(MemoryMapProgress(done: now.done, all: now.all, pointers: now.pairs))
        }
    }

    /// false: one is being made, or the program is closed. `onEnd`, on the queue of the work: how it ended; nil: the target is gone.
    func start(_ wish: MemoryMapWish, onEnd: @escaping @Sendable (LabNews?) -> Void) -> Bool {
        var wanted = wish.settings
        wanted.freeSpace = settings.freeSpace
        let job = PointerMapJob(source, room: Self.room(settings), settings: wanted)
        let isFirst = lock.withLock {
            guard self.job == nil, !isClosed else { return false }
            (self.job, held) = (job, nil)
            return true
        }
        guard isFirst else { return false }
        over.enter()
        queue.async { [self] in
            let news = work(job)
            over.leave()
            onEnd(news)
        }
        return true
    }

    private func work(_ job: PointerMapJob) -> LabNews? {
        var made: PointerMapJob.Made?, why = PointerMapStop.cancelled
        do throws(PointerMapStop) { made = try job.run() } catch { why = error }
        return lock.withLock {
            self.job = nil
            guard let made, !isClosed else { return Self.news(why) }
            held = made.map
            return .mapMade(MemoryMapMade(pointers: UInt64(made.map.count), size: UInt64(made.map.size), hasGaps: made.hasGaps, hasLoaded: made.hasLoaded))
        }
    }

    func cancel() { lock.withLock { job }?.cancel() }

    /// The program is closed: no map is held or made from here on.
    func clear() {
        let job = lock.withLock {
            (isClosed, held) = (true, nil)
            return self.job
        }
        job?.cancel()
    }

    /// `then` on `queue`, once: when no work goes on any more, so that no file stays behind, or at the latest after so many seconds.
    func whenOver(within seconds: Double, on queue: DispatchQueue, _ then: @escaping @Sendable () -> Void) {
        guard isRunning else { return then() }
        DispatchQueue.global(qos: .userInitiated).async { [over] in
            _ = over.wait(timeout: .now() + seconds)
            queue.async(execute: then)
        }
    }

    static func news(_ why: PointerMapStop) -> LabNews? {
        switch why {
        case .targetGone: nil
        case .cancelled: .mapStopped(.cancelled, limit: 0)
        case .nothingToRead, .badStep: .mapStopped(.nothingToRead, limit: 0)   // a bad step never gets this far (LabWork)
        case .unreadable: .mapStopped(.unreadable, limit: 0)
        case .noList: .mapStopped(.noModuleList, limit: 0)
        case .tooManyFiles: .mapStopped(.tooManyModules, limit: 0)
        case .changing: .mapStopped(.changing, limit: 0)
        case .size(let limit): .mapStopped(.size, limit: limit)
        case .freeSpace(let limit): .mapStopped(.freeSpace, limit: limit)
        case .file: .mapStopped(.file, limit: 0)
        }
    }
}
