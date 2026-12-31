import Foundation

/// #3408: the tool's side: no change without "noted", and the whole take-back by itself when the person stops or the
/// clean-up process ends first. What each side holds: `MarkCleaner`.
package final class MarkTool {
    package enum Phase: Equatable, Sendable {
        case new
        case taking(until: UInt64)
        case ready
        /// The clean-up process is asked for its hold.
        case stopping(until: UInt64)
        case takingBack
    }

    package let takeBack: MarkTakeBack
    package private(set) var phase = Phase.new
    /// False from the first sign that it is dead. Nothing is armed then.
    package private(set) var hasCleaner = false
    /// A thread was born with our marks: the tool notes it, sets its port on it and calls `isMine`.
    package var isBorn: (UInt64) -> Void = { _ in }

    private let target: any MarkTarget, link: any MarkCleanerLink, handler: MarkHandler
    private var oldHandler: MarkHandler?, cleanersHandler: MarkHandler?
    private var last: UInt32 = 0
    private var open: [UInt32: UInt64] = [:], allowed: Set<UInt32> = []
    /// The changes that the clean-up process still has a line for.
    private var known: Set<UInt32> = []
    private var leftUntil: UInt64?, hasLeft = false

    /// `handler`: the tool's own port, for the task when the clean-up process is dead.
    package init(target: any MarkTarget, link: any MarkCleanerLink, handler: MarkHandler) {
        (self.target, self.link, self.handler) = (target, link, handler)
        takeBack = MarkTakeBack(target: target)
        takeBack.staysForCopies = false
        takeBack.isBack = { [unowned self] in leaveCleaner() }
    }

    package var journal: MarkJournal { takeBack.journal }
    package var isEnded: Bool { takeBack.phase == .ended && leftUntil == nil }

    /// The clean-up process was started and has proven itself. How the task's handler was is read before it comes.
    package func begin() throws(MarkFault) {
        guard phase == .new else { return }
        oldHandler = try target.handler(of: .task)
        let identity = try target.identity()
        (phase, hasCleaner) = (.taking(until: target.now() + MarkLimits.noteTime), true)
        link.send(.take(identity))
    }

    // MARK: changes

    /// Nothing may be changed yet: `mayChange`.
    package func note(_ marks: [Mark]) throws(MarkRefusal) -> UInt32 {
        guard hasCleaner else { throw phase == .new ? .notReady : .noCleaner }
        switch phase {
        case .new, .taking: throw .notReady
        case .stopping, .takingBack: throw .takingBack
        case .ready: break
        }
        guard open.count < MarkLimits.mostOpen else { throw .tooManyOpen }
        try takeBack.journal.note(last + 1, marks, on: target)
        last += 1
        open[last] = target.now() + MarkLimits.noteTime
        // Its own number of our port means nothing to the other side.
        link.send(.note(last, marks.map { if case .threadHandler(let thread, _) = $0 { .threadHandler(thread: thread, ours: nil) } else { $0 } }))
        return last
    }

    /// The other side has said "noted", and "done" was not said yet.
    package func mayChange(_ number: UInt32) -> Bool { phase == .ready && hasCleaner && allowed.contains(number) }

    package func done(_ number: UInt32) {
        guard allowed.remove(number) != nil else { return }
        _ = takeBack.journal.done(number, on: target)
        link.send(.done(number))
    }

    /// Before each further write at the places of a change, also the one that takes it off.
    package func reopen(_ number: UInt32) throws(MarkRefusal) {
        guard phase == .ready, hasCleaner else { throw .noCleaner }
        guard open.count < MarkLimits.mostOpen else { throw .tooManyOpen }
        guard open[number] == nil, takeBack.journal.reopen(number) else { throw .badNumber }
        open[number] = target.now() + MarkLimits.noteTime
        link.send(.reopen(number))
    }

    /// The tool took the change off. False: it is not off.
    package func gone(_ number: UInt32) -> Bool {
        guard phase == .ready, open[number] == nil, takeBack.journal.gone(number, on: target) == .dropped else { return false }
        allowed.remove(number)
        link.send(.gone(number))
        return true
    }

    package func isMine(thread: UInt64) { link.send(.yours(thread: thread)) }

    // MARK: words

    package func receive(_ word: MarkCleanerWord) {
        guard hasCleaner else { return }
        switch word {
        case .ready:
            // The person may have stopped meanwhile.
            guard case .taking = phase else { return }
            cleanersHandler = try? target.handler(of: .task)
            phase = .ready
        case .refused(let number, _):
            if number == 0 { return cleanerIsBroken() }
            guard open.removeValue(forKey: number) != nil else { return cleanerIsBroken() }
            // A change that was known before stays; only its opening was refused.
            if known.contains(number) { _ = takeBack.journal.done(number, on: target) } else { takeBack.journal.changes.removeAll { $0.number == number } }
        case .noted(let number), .reopened(let number):
            guard open.removeValue(forKey: number) != nil else { return cleanerIsBroken() }
            known.insert(number)
            allowed.insert(number)
        case .dropped(let number): known.remove(number)
        case .stillThere: break
        case .areYouThere(let number): link.send(.alive(number))
        case .newThread(let thread): if phase == .ready { isBorn(thread) }
        case .goAhead: if case .stopping = phase { startTakeBack() }
        case .left: (hasLeft, leftUntil) = (true, nil)
        }
    }

    // MARK: the end

    /// The person stops, the window closes, Prosper is gone.
    package func stop() {
        switch phase {
        case .new, .taking: startTakeBack()
        case .ready:
            phase = .stopping(until: target.now() + MarkLimits.noteTime)
            link.send(.takingBack)
        case .stopping, .takingBack: break
        }
    }

    private func startTakeBack() {
        phase = .takingBack
        (open, allowed) = ([:], [])
        takeBack.start()
    }

    private func cleanerIsBroken() {
        link.endCleaner()
        cleanerEnded()
    }

    /// Its exit event or the end of its pipe. From here on hits at the task come to the tool.
    package func cleanerEnded() {
        guard hasCleaner else { return }
        (hasCleaner, leftUntil, takeBack.staysForCopies) = (false, nil, true)
        guard !hasLeft, let oldHandler, !target.isGone() else {
            if phase != .takingBack { startTakeBack() }
            return
        }
        takeBack.journal.takeTaskHandler(handler, after: cleanersHandler, old: oldHandler, on: target)
        if phase == .takingBack { takeBack.startAgain() } else { startTakeBack() }
    }

    /// A hit that came to the tool's port while it takes back, or for the task when the clean-up process is dead.
    package func trap(_ trap: MarkTrap) { takeBack.trap(trap) }

    /// The clean-up process looks itself, gives the task's handler back and ends.
    private func leaveCleaner() {
        guard hasCleaner, !hasLeft, leftUntil == nil else { return }
        leftUntil = target.now() + MarkLimits.noteTime
        link.send(.leave)
    }

    // MARK: time

    package var nextTick: UInt64? {
        var all = [takeBack.nextTick, leftUntil] + open.values.map { $0 }
        switch phase {
        case .taking(let until), .stopping(let until): all.append(until)
        case .new, .ready, .takingBack: break
        }
        return all.compactMap(\.self).min()
    }

    package func tick() {
        let now = target.now()
        takeBack.tick()
        if takeBack.phase != .idle, phase != .takingBack { (phase, open, allowed) = (.takingBack, [:], []) }
        // It will look after what is left once the tool has ended.
        if let until = leftUntil, now >= until { leftUntil = nil }
        switch phase {
        case .taking(let until) where now >= until: cleanerIsBroken()
        // It lives or not: as long as the tool lives, nobody else writes.
        case .stopping(let until) where now >= until: startTakeBack()
        default: if open.values.contains(where: { now >= $0 }) { cleanerIsBroken() }
        }
    }
}
