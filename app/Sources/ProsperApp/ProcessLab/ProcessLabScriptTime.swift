import Foundation

/// #3537: the clock of one run, so that a test needs none. Every method may be called from any thread.
protocol ProcessLabScriptTime: AnyObject, Sendable {
    /// Seconds from any fixed moment; never goes back.
    var now: Double { get }
    /// Holds the calling thread until that moment or until `isOver` after a `wake`.
    func sleep(until moment: Double, unless isOver: () -> Bool)
    /// The same without a moment.
    func sleep(unless isOver: () -> Bool)
    func wake()
    /// Runs `body` once on the main actor.
    func later(_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void)
}

/// Made for one run: `wake` is given by its stop, and by the end of what it waits for (#3593).
final class ProcessLabScriptLiveTime: ProcessLabScriptTime {
    private let bell = DispatchSemaphore(value: 0)

    var now: Double { ProcessInfo.processInfo.systemUptime }

    func sleep(until moment: Double, unless isOver: () -> Bool) {
        while !isOver() {
            let left = moment - now
            guard left > 0 else { return }
            _ = bell.wait(timeout: .now() + left)
        }
    }

    func sleep(unless isOver: () -> Bool) { while !isOver() { bell.wait() } }

    func wake() { bell.signal() }

    func later(_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { body() } }
    }
}
