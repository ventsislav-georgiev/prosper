import Foundation
import os

/// #3081: what a look is doing right now, to be told beside "Looking since". The words are in CleanupWords.
enum CleanupProgress: Equatable, Sendable {
    /// History is read; then git names the repositories around the start folders and their work copies.
    case history, starts
    /// So many work copies are done, of all that were found: first their build folders, then the copies themselves.
    case builds(Int, of: Int), copies(Int, of: Int)
    /// The last three run beside each other. `measuring`: of those with nothing against them so far.
    case programs, measuring(Int, of: Int), sessions

    typealias Tell = @Sendable (CleanupProgress) -> Void

    var count: (done: Int, all: Int)? {
        switch self {
        case .history, .starts, .programs, .sessions: nil
        case .builds(let n, let all), .copies(let n, let all), .measuring(let n, let all): (n, all)
        }
    }
}

/// The steps of a look that run beside each other: tells one that is still missing. dch comes last, so it is named when
/// everything else is there.
final class CleanupSteps: Sendable {
    /// `asked`: "sessions" was told, so when dch has answered nothing is left to tell, and no phase comes twice.
    private struct Left { var programs = true, sessions = true, measured = 0, asked = false }
    private let left = OSAllocatedUnfairLock(initialState: Left())
    private let all: Int
    private let tell: CleanupProgress.Tell

    /// `all`: how many are measured. With none there is nothing to wait for, and nothing is told.
    init(of all: Int, _ tell: @escaping CleanupProgress.Tell) {
        self.all = all
        self.tell = tell
        change { _ in }
    }

    func programsSeen() { change { $0.programs = false } }
    func measured(_ n: Int) { change { $0.measured = n } }
    func sessionsKnown() { change { $0.sessions = false } }

    /// Told under the lock, so an older step never comes after a newer one.
    private func change(_ change: @Sendable (inout Left) -> Void) {
        guard all > 0 else { return }
        left.withLock {
            change(&$0)
            if $0.programs { tell(.programs) }
            else if $0.measured < all || !$0.sessions && !$0.asked { tell(.measuring($0.measured, of: all)) }
            else if $0.sessions {
                $0.asked = true
                tell(.sessions)
            }
        }
    }
}

enum CleanupFew {
    /// So many gits, or walks through a folder, run at once.
    static let atOnce = 4

    /// `work` for each of `all`, never more than `atOnce` at a time; the answers in the order of `all`. `done` hears after
    /// each one how many there are. Cancelling the task reaches every one that runs; the rest is still called, cancelled.
    static func each<One: Sendable, Answer: Sendable>(_ all: [One], atOnce: Int, done: @Sendable (Int) -> Void = { _ in },
                                                      _ work: @escaping @Sendable (One) async -> Answer) async -> [Answer] {
        await withTaskGroup(of: (Int, Answer).self) { group in
            var answers = [Answer?](repeating: nil, count: all.count), next = 0, ended = 0
            while next < min(max(atOnce, 1), all.count) {
                let i = next, one = all[i]
                group.addTask { (i, await work(one)) }
                next += 1
            }
            while let (i, answer) = await group.next() {
                answers[i] = answer
                ended += 1
                done(ended)
                guard next < all.count else { continue }
                let j = next, one = all[j]
                group.addTask { (j, await work(one)) }
                next += 1
            }
            return answers.compactMap { $0 }
        }
    }
}
