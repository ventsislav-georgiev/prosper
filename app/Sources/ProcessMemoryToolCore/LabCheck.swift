import Foundation
import ProcessMemoryCore

/// #3616: one check of the list of paths that is there, from its start to its end: those that lead to an address of the program as it runs now go
/// into a new list. The old one is only read, so after any stop it is still right. `run` works on the queue of LabPaths, once; the rest is for any
/// thread. It never asks at a limit: a list that lacks paths for want of room would look like one whose paths missed.
final class LabCheck: @unchecked Sendable {   // all that changes under `lock`
    enum End {
        case done(PointerPathsHeld, MemoryPathsChecked)
        case stopped(MemoryPathsCheckStop, limit: UInt64)
    }

    private let address: UInt64
    private let lock = NSLock()
    private var old: PointerPathsHeld?
    private var job: PointerCheck?
    private var wantsNoMore = false

    init(_ old: PointerPathsHeld, for address: UInt64) { (self.old, self.address) = (old, address) }

    var isCancelled: Bool { lock.withLock { wantsNoMore } }

    /// nil until the program was looked at, which is short.
    var progress: MemoryPathsCheckProgress? {
        lock.withLock { job }.map { job in
            let now = job.progress
            return MemoryPathsCheckProgress(done: UInt64(clamping: now.done), all: UInt64(clamping: now.all), kept: UInt64(clamping: now.kept))
        }
    }

    func cancel() {
        let job = lock.withLock {
            wantsNoMore = true
            return self.job
        }
        job?.cancel()
    }

    func isOver() { lock.withLock { (old, job) = (nil, nil) } }

    func run(in source: PointerMapJob.Source, _ settings: ScanSettings, _ limits: PointerResultsWriter.Limits) -> End {
        guard let old = lock.withLock({ old }) else { return .stopped(.file, limit: 0) }
        let ground: PointerPathsGround?
        do throws(ProgramModuleFault) { ground = try source.ground(for: old.results, isCancelled: { [self] in isCancelled }) } catch {
            return .stopped(isCancelled ? .cancelled : error == .targetGone ? .programEnded : .unreadable, limit: 0)
        }
        guard let ground else { return .stopped(isCancelled ? .cancelled : .unreadable, limit: 0) }
        var limits = limits, wish = PointerCheckWish(.address(address))
        // The person may have let the search go beyond it, and the new list is never longer than the old one.
        limits.file = max(limits.file, UInt64(clamping: old.results.size))
        wish.findsMoves = false
        let room = LabPaths.room(settings), file = room.newFile()
        let job = PointerCheck(old.results, against: ground.place, wish: wish, to: file, limits: limits, freeSpace: settings.freeSpace)
        let isWanted = lock.withLock {
            self.job = job
            return !wantsNoMore
        }
        // One that came before did not know the job.
        guard isWanted else { return .stopped(.cancelled, limit: 0) }
        switch job.run() {
        case .done(let done):
            guard let results = try? room.openPaths(file) else { return .stopped(.file, limit: 0) }
            guard let held = PointerPathsHeld(results, in: ground.libraries, isCancelled: { [self] in isCancelled }) else { return .stopped(.cancelled, limit: 0) }
            return .done(held,
                         MemoryPathsChecked(before: UInt64(clamping: done.before), kept: UInt64(clamping: done.kept), missing: UInt32(clamping: done.missing.count), changed: UInt32(clamping: done.changed.count)))
        case .stopped(.cancelled): return .stopped(.cancelled, limit: 0)
        case .stopped(.targetGone): return .stopped(.programEnded, limit: 0)
        case .stopped(.file(.diskFull)): return .stopped(.freeSpace, limit: limits.free)
        case .stopped: return .stopped(.file, limit: 0)
        }
    }

    // MARK: a list from an earlier start

    struct No: Error { let why: LabNo }

    /// A clone of this tool's own, open and without a name. Here every row is read once anyway, for the order, so each is looked at too.
    static func take(_ handed: LabHanded, in source: PointerMapJob.Source, _ settings: ScanSettings, isCancelled: @escaping () -> Bool) throws(ProgramModuleFault) -> Result<(held: PointerPathsHeld, isOtherBuild: Bool), No> {
        // A clone takes no room, but what is written beside it does.
        guard settings.freeSpace() >= ScanLimits().mustStayFree else { return .failure(No(why: .noFreeSpace)) }
        guard !isCancelled(), let descriptor = handed.file.copyForTheTool(),
              let results = try? LabPaths.room(settings).takePaths(descriptor, size: handed.size, limit: LabHanded.mostBytes),
              results.count <= MemoryPathsWish.mostPaths else { return .failure(No(why: .cannotTake)) }
        guard let ground = try source.ground(for: results, isCancelled: isCancelled) else { return .failure(No(why: .unreadable)) }
        guard results.isOf(ground.program) else { return .failure(No(why: .otherProgram)) }
        guard (try? results.check(isCancelled: isCancelled)) != nil else { return .failure(No(why: .cannotTake)) }
        guard let held = PointerPathsHeld(results, in: ground.libraries, isCancelled: isCancelled) else { return .failure(No(why: .cannotTake)) }
        return .success((held, results.program != ground.program.uuid))
    }
}
