import Foundation

/// #2731 (#2687 phase 4): a serial chain of async ops, appended synchronously in call order, each one awaited before
/// the next starts; the caller never waits. ExtensionHostServices.serialLidSleep's default runs lid-sleep and
/// remote-wake ops on `lidSleep`, so a host without its own chain keeps set(true)/set(false) in order. Prosper's
/// LiveExtensionHostServices uses LidSleepHelper.enqueueApply instead (shared with its other lid callers).
package final class ExtensionSerialChain: @unchecked Sendable {
    package static let lidSleep = ExtensionSerialChain()

    private let lock = NSLock()
    private var tail: Task<Void, Never> = Task {}

    package init() {}

    package func enqueue(_ op: @escaping @Sendable () async -> Void) {
        lock.lock()
        let prev = tail
        tail = Task { await prev.value; await op() }
        lock.unlock()
    }
}
