import Foundation
import ProcessHelperAppSide
import StatsCore

/// #3666: the lines of the tab Disk, from the root helper, which runs Apple's tool while it is asked. It asks about once a second between
/// `start` and `stop`, and never else. What comes is for the person at the window: nothing of it is logged, kept or handed on.
final class DiskTraceOfHelper: DiskTraceSource, @unchecked Sendable {       // everything mutable only under the lock
    private let client: ProcessHelperClient
    private let pause: @Sendable () async throws -> Void
    private let lock = NSLock()
    /// Raised by each start and stop: what belongs to an older one is not told.
    private var round = 0
    /// The last thing that was begun; the next one waits for it, so that no question overtakes another.
    private var work: Task<Void, Never>?
    /// The helper may have a run for us.
    private var isGoing = false
    /// Between `start` and `stop`.
    private var isWanted = false
    /// #3676: when `others` was last asked, and the seconds between two questions.
    private var askedAt: Double?
    private static let pace = 1.0
    private let now: @Sendable () -> Double

    /// `client`: the app's one, which the switch of the facts has.
    init(_ client: ProcessHelperClient, pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(100)) },
         now: @escaping @Sendable () -> Double = { NetworkReader.monotonicSeconds() }) {
        (self.client, self.pause, self.now) = (client, pause, now)
    }

    func start(_ tell: @escaping @Sendable (DiskTraceEvent) -> Void) {
        begin(true) { [self] mine in await ask(mine, tell) }
    }

    /// The helper ends it at once; without this it would after 15 s.
    func stop() {
        begin(false) { [self] _ in if lock.withLock({ isGoing }) { _ = await client.ask(.endDiskTrace); lock.withLock { isGoing = false } } }
    }

    /// #3676: whose the threads are, also of the programs of other users. The tab asks when a line names a thread that nobody knows.
    func others() async -> OtherThreads? {
        let time = now()
        let mine = lock.withLock { () -> Int? in
            guard isWanted, isGoing, askedAt.map({ !(0..<Self.pace).contains(time - $0) }) ?? true else { return nil }
            askedAt = time
            return round
        }
        guard let mine, let answer = await client.ask(.threadOwners)?.answer, lock.withLock({ mine == round }) else { return nil }
        return OtherThreads(answer.entries, isCut: answer.isCut)
    }

    private func begin(_ isStart: Bool, _ body: @escaping @Sendable (_ mine: Int) async -> Void) {
        lock.withLock {
            round += 1
            isWanted = isStart
            let mine = round, before = work
            before?.cancel()            // ends its pause, not its question
            work = Task.detached(priority: .userInitiated) {
                await before?.value
                await body(mine)
            }
        }
    }

    private func ask(_ mine: Int, _ tell: @Sendable (DiskTraceEvent) -> Void) async {
        /// Under the lock, so that nothing is told after `stop` has come back.
        func say(_ event: DiskTraceEvent) { lock.withLock { if mine == round { tell(event) } } }
        while lock.withLock({ mine == round }) {
            let reply = await client.ask(.diskTrace), told = reply?.answer?.disk
            lock.withLock { isGoing = reply?.result == .done && told?.end == nil }
            if let told {
                if !told.text.isEmpty { say(.bytes(told.text)) }
                if told.lost > 0 { say(.lost(told.lost)) }
                if let end = told.end { return say(.end(end == .busy ? .busy : .ended)) }
            } else {
                switch reply?.result {
                case .tooEarly?: break          // one that was stopped a moment ago
                case .busy?: return say(.end(.busy))
                // `unknownCall`: an older helper. The switch says so where it is turned on.
                case .switchedOff?, .unknownCall?: return say(.end(.notAllowed))
                case nil where !client.isOn: return say(.end(.notAllowed))
                default: return say(.end(.ended))
                }
            }
            do { try await pause() } catch { return }
        }
    }
}

extension DiskThreads {
    /// This Mac's, of this person's programs.
    static let live: Read = { ThreadOwners.read().map { DiskThreads(owners: $0.owners, programs: $0.programs) } }
}
