import Foundation
import ProcessMemoryCore

/// #3478: the one search for paths on the map (LabMap), and the paths it found. As the map they stay open in here without a name on the
/// disk: Prosper gets a page at a time. The search works on a queue of its own and never asks the program for anything; all here is for
/// any thread, but `page`, which reads the program, for the queue of the calls.
final class LabPaths: @unchecked Sendable {   // all that changes under `lock`
    /// Beside the maps, with the same rules.
    static func room(_ settings: ScanSettings) -> PointerMapRoom {
        PointerMapRoom(folder: settings.folder.appendingPathComponent("paths", isDirectory: true))
    }

    private let settings: ScanSettings, limits: PointerResultsWriter.Limits
    private let queue = DispatchQueue(label: "eu.illegible.prosper.memory-tool.paths", qos: .userInitiated)
    private let over = DispatchGroup()
    private let lock = NSLock()
    private var job: PointerPathsJob?
    private var held: PointerPathsHeld?
    private var isClosed = false

    init(_ settings: ScanSettings, limits: PointerResultsWriter.Limits = .init()) { (self.settings, self.limits) = (settings, limits) }

    var isRunning: Bool { lock.withLock { job != nil } }
    /// Of the last search that was done, until the next one begins.
    var found: PointerPathsHeld? { lock.withLock { held } }
    /// At a limit, for an answer.
    var isWaiting: Bool { lock.withLock { job }?.isWaiting ?? false }
    /// nil also while it waits for an answer: then there is nothing new until that comes.
    var news: LabNews? { lock.withLock { job }?.progress.map(LabNews.pathsProgress) }

    /// false: one runs, or the program is closed. `onNews`, on the queue of the work: each question, then how it ended.
    func start(_ wish: MemoryPathsWish, on map: PointerMap, onNews: @escaping @Sendable (LabNews) -> Void) -> Bool {
        let job = PointerPathsJob(map, wish, room: Self.room(settings), limits: limits, freeSpace: settings.freeSpace)
        let isFirst = lock.withLock {
            guard self.job == nil, !isClosed else { return false }
            (self.job, held) = (job, nil)
            return true
        }
        guard isFirst else { return false }
        over.enter()
        queue.async { [self] in
            let news = work(job, onNews)
            over.leave()
            onNews(news)
        }
        return true
    }

    private func work(_ job: PointerPathsJob, _ onNews: (LabNews) -> Void) -> LabNews {
        var done: (held: PointerPathsHeld, end: MemoryPathsFound.End)?, why = PointerMapFault.cancelled
        do throws(PointerMapFault) { done = try job.run { onNews(.pathsAsk($0)) } } catch { why = error }
        return lock.withLock {
            self.job = nil
            guard let done, !isClosed else { return why == .diskFull ? .pathsStopped(.freeSpace, limit: limits.free) : .pathsStopped(.file, limit: 0) }
            held = done.held
            return .pathsFound(MemoryPathsFound(count: UInt64(done.held.count), end: done.end))
        }
    }

    func cancel() { lock.withLock { job }?.cancel() }

    /// false: no search waits for the answer to this question.
    func answer(_ number: UInt32, goOn: Bool) -> Bool { lock.withLock { job }?.answer(number, goOn: goOn) ?? false }

    /// The program is closed: no paths are held or searched for from here on.
    func clear() {
        let job = lock.withLock {
            (isClosed, held) = (true, nil)
            return self.job
        }
        job?.discard()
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
