import Foundation
import ProcessMemoryCore

/// #3514: the one look for texts in the memory of the opened program, and where the texts of the last one lie: places only, no text. It
/// works on a queue of its own; all here is for any thread, but `page`, which reads the program, for the queue of the calls. A start
/// takes the place of the one before: that is cancelled, and nothing of it is kept.
final class LabTexts: @unchecked Sendable {   // all that changes under `lock`
    private let source: MemoryTextsJob.Source, limits: MemoryTextsLimits
    private let queue = DispatchQueue(label: "eu.illegible.prosper.memory-tool.texts", qos: .userInitiated)
    private let lock = NSLock()
    /// The newest start, until it ends. One before it may still be on its way out.
    private var job: MemoryTextsJob?
    private var held: MemoryTextsHeld?
    private var isClosed = false

    init(_ source: MemoryTextsJob.Source, limits: MemoryTextsLimits = .init()) { (self.source, self.limits) = (source, limits) }

    var isRunning: Bool { lock.withLock { job != nil } }
    var found: MemoryTextsHeld? { lock.withLock { held } }
    var news: LabNews? { lock.withLock { job }.map { .textsProgress($0.progress) } }

    /// false: the program is closed. `onEnd`, on the queue of the work, once for each start: how it ended; nil: the target is gone.
    func start(_ wish: MemoryTextsWish, onEnd: @escaping @Sendable (LabNews?) -> Void) -> Bool {
        let job = MemoryTextsJob(source, wish, limits: limits)
        let before: MemoryTextsJob?
        let isOpen: Bool
        (isOpen, before) = lock.withLock {
            guard !isClosed else { return (false, nil) }
            defer { (self.job, held) = (job, nil) }
            return (true, self.job)
        }
        guard isOpen else { return false }
        before?.cancel()
        queue.async { [self] in onEnd(work(job)) }
        return true
    }

    private func work(_ job: MemoryTextsJob) -> LabNews? {
        let end = job.run()
        return lock.withLock {
            let isNewest = self.job === job
            if isNewest { self.job = nil }
            switch end {
            case .gone: return nil
            case .stopped(let why): return .textsStopped(number: job.wish.number, why)
            case .found(let places, let found):
                // Of no more use to anybody: another one has started, or the window is closed.
                guard isNewest, !isClosed else { return .textsFound(MemoryTextsFound(number: job.wish.number, count: 0, end: .cancelled)) }
                held = places
                return .textsFound(found)
            }
        }
    }

    /// `keeps`: what was found stays for `page`.
    func stop(keeps: Bool) {
        let job = lock.withLock {
            if !keeps { held = nil }
            defer { if !keeps { self.job = nil } }
            return self.job
        }
        job?.cancel()
    }

    /// The program is closed: no places are held or looked for from here on.
    func clear() {
        lock.withLock { isClosed = true }
        stop(keeps: false)
    }

    /// `read`: of the program.
    func page(_ number: UInt32, from: UInt64, count: Int, read: (UInt64, Int) throws(ReadFault) -> [UInt8]?) throws(ReadFault) -> LabReply {
        guard let found, found.number == number else { return .refused(.textsGone) }
        return .texts(try found.page(from: Int(clamping: from), count: count, room: LabWire.mostBytes, read: read))
    }
}
