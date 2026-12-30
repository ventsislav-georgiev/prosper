import Foundation

/// #3305: whether there is a helper to ask: a remembered yes or no. Reading it asks nobody and waits for nobody, so every thread
/// may, the client's queue too. #3202 sets it from what macOS and the person said.
package final class ProcessHelperFlag: @unchecked Sendable {        // everything mutable only under the lock
    private let lock = NSLock()
    private var value = false
    private var ends: [@Sendable () -> Void] = []

    package init() {}

    package var isOn: Bool { lock.withLock { value } }

    /// Off: when this comes back, the client's connection is closed and whoever waited has got nil.
    @MainActor package func set(_ isOn: Bool) {
        let ends = lock.withLock {
            value = isOn
            return isOn ? [] : self.ends
        }
        for end in ends { end() }       // not under the lock: the client's queue may be reading `isOn`
    }

    func whenOff(_ end: @escaping @Sendable () -> Void) { lock.withLock { ends.append(end) } }
}
