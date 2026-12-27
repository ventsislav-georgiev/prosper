import Foundation

/// #3112: the moves asked of one program, one after the other on `queue`, for each can wait until a hanging program
/// answers. Of the moves that wait only the newest for each window is carried out, so at most one waits for each.
/// After `end` none starts any more, and one that runs asks `isOver` before every call into the program.
package final class StageMoves: @unchecked Sendable {
    private let queue: DispatchQueue, lock = NSLock()
    private var waiting: [UInt32: @Sendable () -> Void] = [:], over = false

    package init(on queue: DispatchQueue) { self.queue = queue }

    package var isOver: Bool { lock.withLock { over } }

    package func add(_ window: UInt32, _ move: @escaping @Sendable () -> Void) {
        let isFirst = lock.withLock { () -> Bool in
            guard !over else { return false }
            return waiting.updateValue(move, forKey: window) == nil
        }
        guard isFirst else { return }   // the turn of the one it replaces is its own
        queue.async {
            let newest = self.lock.withLock { self.waiting.removeValue(forKey: window) }
            newest?()
        }
    }

    /// Holds as soon as it returns; it waits for no move.
    package func end() { lock.withLock { (over, waiting) = (true, [:]) } }
}
