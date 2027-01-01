import Foundation

/// #3545: how the script's thread waits for an answer of the main actor. Whichever comes first ends it: the answer or a stop.
/// The value of a wait that was left goes nowhere.
final class ProcessLabScriptWait<Value: Sendable>: @unchecked Sendable {     // all under `lock`
    private let lock = NSCondition()
    private var value: Value?, isLeft = false

    func give(_ new: Value) {
        lock.withLock {
            value = new
            lock.broadcast()
        }
    }
    func leave() {
        lock.withLock {
            isLeft = true
            lock.broadcast()
        }
    }
    /// `take` would not wait.
    var isThere: Bool { lock.withLock { value != nil } }
    /// nil: it was left.
    func take() -> Value? {
        lock.withLock {
            while value == nil, !isLeft { lock.wait() }
            return isLeft ? nil : value
        }
    }
}
