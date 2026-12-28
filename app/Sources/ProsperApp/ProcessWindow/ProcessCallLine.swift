import Foundation

/// #3160: the calls of all program windows that may wait for good stand in one line. At most `most` are out, however many
/// windows are open; the others wait their turn, first come, first served. A call that comes back frees its place; one that
/// nobody wants any more leaves the line at `sweep`.
final class ProcessCallLine: @unchecked Sendable {      // everything mutable only under the lock
    private struct Waiting {
        let isLast: Bool
        let isWanted: @Sendable () -> Bool, go: @Sendable (_ hasTurn: Bool) -> Void
    }
    private let lock = NSLock()
    private var line: [Waiting] = [], out = 0, lastOut = 0
    private let most: Int, mostLast: Int
    private let queue = DispatchQueue(label: "eu.illegible.prosper.process-line", qos: .userInitiated, attributes: .concurrent)
    private let lastQueue = DispatchQueue(label: "eu.illegible.prosper.process-line-last", qos: .background, attributes: .concurrent)

    /// `mostLast`: how many of the places the calls that go behind all others can have.
    init(most: Int, mostLast: Int) { (self.most, self.mostLast) = (most, mostLast) }

    /// For tests.
    var counts: (waiting: Int, out: Int) { lock.withLock { (line.count, out) } }

    /// nil: before its turn came nobody wanted it any more, and it was not made.
    func run<Value: Sendable>(isLast: Bool = false, isWanted: @escaping @Sendable () -> Bool = { true }, _ call: @escaping @Sendable () -> Value) async -> Value? {
        await withCheckedContinuation { waiting in
            let one = Waiting(isLast: isLast, isWanted: isWanted) { [self] hasTurn in
                guard hasTurn else { return waiting.resume(returning: nil) }
                (isLast ? lastQueue : queue).async { [self] in
                    let value = call()
                    move {
                        out -= 1
                        if isLast { lastOut -= 1 }
                    }
                    waiting.resume(returning: value)
                }
            }
            move { line.append(one) }
        }
    }

    /// Somebody has stopped wanting something.
    func sweep() { move {} }

    /// After each change: who is not wanted goes, and who has a place now starts. Both outside the lock.
    private func move(_ change: () -> Void) {
        let (left, ready) = lock.withLock { () -> ([Waiting], [Waiting]) in
            change()
            guard !line.isEmpty else { return ([], []) }
            var left: [Waiting] = [], ready: [Waiting] = []
            line.removeAll { one in
                guard !one.isWanted() else { return false }
                left.append(one)
                return true
            }
            while out < most, let at = line.firstIndex(where: { !$0.isLast }) ?? (lastOut < mostLast ? line.indices.first : nil) {
                let one = line.remove(at: at)
                out += 1
                if one.isLast { lastOut += 1 }
                ready.append(one)
            }
            return (left, ready)
        }
        for one in left { one.go(false) }
        for one in ready { one.go(true) }
    }
}
