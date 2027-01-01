import Foundation
import ProcessMemoryCore

/// #3617: the part of the session that has to do with saved starts: their files on the way to the tool and back, and the check of a list of paths.
/// sec-1, H6: each way asks `ProcessLabSession.startsTool`, which is there only while the lab's own program is open. What was asked of a tool that
/// is another one by then is answered with nil, and a file that came with it is closed.
@MainActor
final class ProcessLabStartsDoor {
    enum CheckEnd: Equatable {
        case done(MemoryPathsChecked)
        /// The list is as it was. In words for a person; nil: the person cancelled it.
        case stopped(String?)
    }

    weak var session: ProcessLabSession?
    /// Who waits for the check that runs.
    private var checking: (progress: @MainActor (MemoryPathsCheckProgress) -> Void, end: @MainActor (CheckEnd?) -> Void)?
    var isChecking: Bool { checking != nil }
    /// The starts were forgotten: the end of the check that runs is waited for, and what it made is nobody's.
    private var isGivenUp = false

    private func ask<Answer: Sendable>(_ question: (any MemoryStartsTool, @escaping @Sendable (Answer) -> Void) -> Void) async -> Answer? {
        guard let (tool, turn) = session?.startsTool else { return nil }
        let answer = await withCheckedContinuation { waiting in question(tool) { waiting.resume(returning: $0) } }
        return session?.isStill(turn) == true ? answer : nil
    }

    func handMap(_ address: UInt64) async -> Result<any MemoryStartFile, MemoryNo>? { await ask { $0.handMap(address, $1) } }
    func handPaths() async -> Result<any MemoryStartFile, MemoryNo>? { await ask { $0.handPaths($1) } }

    /// Gives whether the program was another version then.
    func takeStart(_ number: Int, address: UInt64, _ file: any MemoryStartFile) async -> Result<Bool, MemoryNo>? {
        let answer: Result<MemoryAnswer, MemoryNo>? = await ask { $0.takeStart(number, address: address, file, $1) }
        switch answer {
        case .success(.startTaken(let isOtherBuild))?: return .success(isOtherBuild)
        case .failure(let no)?: return .failure(no)
        case .success?: session?.disagree()
        case nil: break
        }
        return nil
    }

    /// The list of an earlier start in place of the one that is there. The session hears of it from whoever asked.
    func takePaths(_ file: any MemoryStartFile) async -> Result<(found: MemoryPathsFound, depth: Int, isOtherBuild: Bool), MemoryNo>? {
        let answer: Result<MemoryAnswer, MemoryNo>? = await ask { $0.takePaths(file, $1) }
        switch answer {
        case .success(.pathsTaken(let count, let depth, let isOtherBuild))?:
            return .success((MemoryPathsFound(count: UInt64(clamping: count), end: .done), depth, isOtherBuild))
        case .failure(let no)?: return .failure(no)
        case .success?: session?.disagree()
        case nil: break
        }
        return nil
    }

    /// Whatever the tool still has of saved starts goes too. Nobody waits for it. #3682: `restToo`: the person forgot them, so what a stopped search
    /// with them has left goes as well. Without that it can still go on.
    func letGo(restToo: Bool = false) { session?.startsTool?.tool.letGoStarts(restToo: restToo) { _ in } }

    /// Ends a taking or the check, and nothing else. The tool has one cancel for whatever runs, so it does not hear of this one while a search for a
    /// value, a look for texts or a map runs there. A list that it takes all the same is let go by whoever asked. A check never runs beside those:
    /// either it is refused, or the other one is, and then it is cancelled.
    func cancel() {
        guard let session, !session.runsBesidePaths else { return waitsToCancel = isChecking }
        waitsToCancel = false
        session.startsTool?.tool.cancel()
    }
    /// The person has cancelled the check, which the tool could not be told yet.
    private var waitsToCancel = false
    /// What ran beside it is over.
    func othersEnded() { if waitsToCancel, isChecking { cancel() } }

    // MARK: the check

    /// `end` is called once; nil: the program is gone.
    func check(_ address: UInt64, progress: @escaping @MainActor (MemoryPathsCheckProgress) -> Void, end: @escaping @MainActor (CheckEnd?) -> Void) {
        guard let session, let turn = session.startsTool?.turn, checking == nil else { return end(nil) }
        // Now, not with the answer: a short check may be done before that comes.
        (checking, isGivenUp, waitsToCancel) = ((progress, end), false, false)
        Task { [weak self, weak session] in
            let answer = await session?.reply(.checkPaths(address))
            guard let self, session?.isStill(turn) == true else { return }      // `drop` has told them
            switch answer {
            case .failure(let no)? where no != .over: ends(.stopped(no.words ?? MemoryNo.unreadable.words))
            case .success(.started)?, .failure?, nil: break
            case .success?: session?.disagree()
            }
        }
    }

    func giveUp() {
        guard isChecking else { return }
        isGivenUp = true
        cancel()
    }

    private func ends(_ end: CheckEnd?) {
        let waiting = checking
        checking = nil
        waiting?.end(end)
    }

    func hear(_ news: MemoryNews) {
        guard checking != nil else { return }
        switch news {
        case .checkProgress(let now): checking?.progress(now)
        case .pathsChecked where isGivenUp: ends(nil)
        case .pathsChecked(let checked):
            session?.hasOtherPaths(MemoryPathsFound(count: checked.kept, end: .done, missing: checked.missing, changed: checked.changed))
            ends(.done(checked))
        case .checkStopped(let why, let limit): ends(.stopped(why == .cancelled ? nil : why.words(limit: limit, locale: session?.locale ?? .current)))
        default: break
        }
    }

    /// With the tool.
    func drop() { ends(nil) }
}
