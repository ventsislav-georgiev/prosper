import Foundation

/// #3363: who may ask the person now: one memory tool at a time in all of Prosper, so that never two questions stand at the same
/// place. A tool that was told to stop still runs for a moment (seconds, when it hangs), and the next one is wanted at once: another
/// program is picked, the window is closed and opened again, the extension is turned off and on. The next one waits until the
/// process before it is gone.
@MainActor
final class ProcessLabTurns {
    static let shared = ProcessLabTurns()
    /// #3561
    enum Owner { case lab, inspector }

    private typealias Waiting = (owner: Owner, leave: @MainActor () -> Void, begin: @MainActor (ProcessLabTurn) -> Void)
    /// `leave` of the one that has the turn.
    private var holder: (number: Int, owner: Owner, leave: @MainActor () -> Void)?
    private weak var turn: ProcessLabTurn?
    private var waiting: Waiting?
    private var last = 0

    /// #3561: Process Lab has a program open or asks for one. The Process Inspector looks here first: it takes nothing away from the
    /// lab, and the lab may take it from the Inspector. Not a tool of the lab that was told to stop: for that one it waits.
    var isTaken: Bool { waiting?.owner == .lab || holder?.owner == .lab && turn?.isLeaving == false }

    /// `begin`: with the turn, at once when nobody has it. `leave`: another one wants it. Whoever has it or waits for it is asked
    /// to end; the last one that came is the next.
    func take(for owner: Owner = .lab, leave: @escaping @MainActor () -> Void, begin: @escaping @MainActor (ProcessLabTurn) -> Void) {
        guard let holder else { return give((owner, leave, begin)) }
        let before = waiting
        waiting = (owner, leave, begin)
        before?.leave()
        holder.leave()
    }

    private func give(_ next: Waiting) {
        last += 1
        let mine = last
        let turn = ProcessLabTurn { [weak self] in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.ended(mine) } }
        }
        (holder, self.turn) = ((mine, next.owner, next.leave), turn)
        next.begin(turn)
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
    /// Told to stop, or over.
    var isLeaving: Bool { lock.withLock { ended == nil || kept != nil } }
}
