import Foundation

/// #3363: who may ask the person now: one memory tool at a time in all of Prosper, so that never two questions stand at the same
/// place. A tool that was told to stop still runs for a moment (seconds, when it hangs), and the next one is wanted at once: another
/// program is picked, the window is closed and opened again, the extension is turned off and on. The next one waits until the
/// process before it is gone.
@MainActor
final class ProcessLabTurns {
    static let shared = ProcessLabTurns()

    private typealias Waiting = (leave: @MainActor () -> Void, begin: @MainActor (ProcessLabTurn) -> Void)
    /// `leave` of the one that has the turn.
    private var holder: (number: Int, leave: @MainActor () -> Void)?
    private var waiting: Waiting?
    private var last = 0

    /// `begin`: with the turn, at once when nobody has it. `leave`: another one wants it. Whoever has it or waits for it is asked
    /// to end; the last one that came is the next.
    func take(leave: @escaping @MainActor () -> Void, begin: @escaping @MainActor (ProcessLabTurn) -> Void) {
        guard let holder else { return give((leave, begin)) }
        let before = waiting
        waiting = (leave, begin)
        before?.leave()
        holder.leave()
    }

    private func give(_ next: Waiting) {
        last += 1
        let mine = last
        holder = (mine, next.leave)
        next.begin(ProcessLabTurn { [weak self] in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.ended(mine) } }
        })
    }

    private func ended(_ number: Int) {
        guard holder?.number == number else { return }
        holder = nil
        guard let next = waiting else { return }
        waiting = nil
        give(next)
    }
}

/// The turn of one tool. It ends once: when its process is gone, or with whoever holds it when there never was one.
final class ProcessLabTurn: @unchecked Sendable {
    private let lock = NSLock()
    private var ended: (@Sendable () -> Void)?
    private var kept: AnyObject?

    init(_ ended: @escaping @Sendable () -> Void) { self.ended = ended }
    deinit { end() }

    /// Any thread.
    func end() {
        let (tell, last): ((@Sendable () -> Void)?, AnyObject?) = lock.withLock {
            defer { (ended, kept) = (nil, nil) }
            return (ended, kept)
        }
        withExtendedLifetime(last) { tell?() }      // let go outside the lock
    }

    /// Until the turn ends: a tool that was told to stop and hangs is ended hard by its client, so that one has to stay.
    func keep(_ one: AnyObject) { lock.withLock { if ended != nil { kept = one } } }
}
