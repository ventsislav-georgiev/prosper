import Foundation

/// #3408: takes back what the journal holds, in the order of the design (#3211, section 3): hold; the state for new threads;
/// each thread; code and pages, last first; the task's handler; answer the traps; let go; listen a little longer.
///
/// `MarkCleaner` and `MarkTool` each own one and say when it may begin. Until `start` it only holds, keeps traps and
/// repairs copies: it writes nothing into the target. Calls come one after the other. It has no timer: `nextTick` says when
/// `tick` is due, and nil that nothing is.
package final class MarkTakeBack {
    package enum Phase: Equatable, Sendable {
        case idle
        /// Something is not back. It is tried again, and a thread that runs into it waits.
        case guarding
        case listening(until: UInt64)
        /// The target is done with, a copy of it (fork) with old marks in it lives.
        case staying
        case ended
    }

    package let target: any MarkTarget
    package internal(set) var journal = MarkJournal()
    package private(set) var phase = Phase.idle
    package internal(set) var report = MarkReport()
    package private(set) var isHeld = false
    /// Threads at a mark of ours.
    package private(set) var waiting: [MarkTrap] = []

    /// All is back and the target runs.
    var isBack: () -> Void = {}
    /// First when something is left, and at the end.
    var tells: (MarkReport.Code) -> Void = { _ in }
    /// The tool leaves that to a clean-up process that lives.
    var staysForCopies = true

    private var heldSince: UInt64 = 0, letGoAgain: UInt64?
    /// Whose they are, or a copy's bytes, could not be settled yet.
    private var unsettled: [MarkTrap] = []
    private var unanswered: [(trap: MarkTrap, answer: MarkAnswer)] = []
    /// Copies of the target that are as the target was.
    private var repaired: Set<UInt64> = []
    private var nextTry: UInt64?, triesSince: UInt64 = 0

    package init(target: any MarkTarget) { self.target = target }

    // MARK: the hold

    @discardableResult func hold() -> Bool {
        letGoAgain = nil
        guard !isHeld else { return true }
        guard (try? target.hold()) != nil else { return false }
        (isHeld, heldSince) = (true, target.now())
        return true
    }

    func letGo() {
        guard isHeld else { return }
        if (try? target.letGo()) != nil || target.isGone() {
            (isHeld, letGoAgain) = (false, nil)
        } else {
            letGoAgain = target.now() + MarkLimits.exitTime
        }
    }

    // MARK: the steps

    /// Nobody else writes into the target any more.
    func start() {
        guard phase == .idle else { return }
        run(tries: MarkLimits.tries)
    }

    /// Something was added to the journal after `start`.
    func startAgain() {
        guard phase != .idle else { return start() }
        guard !target.isGone() else { return }
        run(tries: MarkLimits.tries)
    }

    private func run(tries: Int) {
        guard !target.isGone() else { return targetEnded() }
        var isWhole = journal.changes.isEmpty
        // Held for a write of the tool so far, and that hold is used up.
        if isHeld, target.now() - heldSince >= MarkLimits.exitHold + MarkLimits.soon / 2 { letGo() }
        for _ in 0..<tries where !isWhole {
            guard !target.isGone(), hold() else { continue }
            let end = heldSince + MarkLimits.mostHold
            guard target.now() < end else { break }
            isWhole = tryOnce(until: end)
            if target.isGone() { break }
        }
        guard !target.isGone() else { return targetEnded() }
        let traps = waiting + unsettled
        (waiting, unsettled) = ([], [])
        for trap in traps { _ = self.trap(trap) }
        letGo()
        journal.prunePast(on: target, besides: repaired)
        let now = target.now()
        if isWhole, unanswered.isEmpty {
            (report.left, nextTry) = (0, unsettled.isEmpty ? nil : now + MarkLimits.soon)
            phase = .listening(until: now + MarkLimits.listenTime)
            isBack()
        } else {
            report.left = max(1, journal.parts.count { !$0.isBack })
            if phase != .guarding { (phase, triesSince) = (.guarding, now) }
            planNextTry(now)
            tells(report.code)
        }
    }

    private func planNextTry(_ now: UInt64) {
        nextTry = now + (now - triesSince < MarkLimits.soonFor ? MarkLimits.soon : MarkLimits.later)
    }

    /// True: nothing of ours is in the target any more. A place that fails keeps no other one from being tried.
    private func tryOnce(until end: UInt64) -> Bool {
        var isWhole = putAllBack(until: end) { if case .newThreads = $0 { true } else { false } }
        isWhole = putAllBack(until: end) { $0.thread != nil } && isWhole
        let isSwept = sweep(until: end)
        isWhole = putAllBack(until: end) { place in
            switch place {
            case .code, .protection: true
            case .register, .newThreads, .step, .taskHandler, .threadHandler: false
            }
        } && isWhole && isSwept
        for change in journal.marks where change.parts.allSatisfy(\.isBack) {
            let isOfNew = change.parts.contains { if case .newThreads = $0.place { true } else { false } }
            if isSwept || !isOfNew { journal.drop(change) }
        }
        guard isWhole, journal.marks.isEmpty else { return false }
        // Only now: until here a hit had to come to us.
        guard putAllBack(until: end, where: { $0 == .taskHandler }) else { return false }
        journal.changes = []
        return true
    }

    private func putAllBack(until end: UInt64, where fits: (MarkPlace) -> Bool) -> Bool {
        var isWhole = true
        for change in journal.changes.indices.reversed() {
            for at in journal.changes[change].parts.indices.reversed() {
                var part = journal.changes[change].parts[at]
                guard fits(part.place), !part.isBack else { continue }
                guard target.now() < end else { return false }
                do throws(MarkFault) {
                    let outcome = try part.putBack(on: target)
                    part.isBack = true
                    if outcome == .foreign { report.foreign += 1 }
                    if outcome == .back, part.place != .taskHandler { report.back += 1 }
                    journal.wasPutBack(part)
                } catch {
                    isWhole = false
                }
                // Also after an error: it knows then what state the page is in.
                journal.changes[change].parts[at] = part
                if part.isCutApart { journal.cutApart(part.place) }
            }
        }
        return isWhole
    }

    /// Threads born with our marks have no line of their own. Listed twice, should one have come during the first round.
    private func sweep(until end: UInt64) -> Bool {
        let born = journal.parts.filter { if case .newThreads = $0.place { true } else { false } }
        guard !born.isEmpty else { return true }
        var seen: Set<UInt64> = [], isWhole = true
        for _ in 0..<2 {
            guard let threads = try? target.threads() else { return false }
            for thread in threads where seen.insert(thread).inserted {
                for line in born {
                    guard case .newThreads(let slot) = line.place, !journal.hasLine(thread, slot) else { continue }
                    guard target.now() < end else { return false }
                    var part = MarkPart(place: .register(thread: thread, slot: slot), old: line.old, ours: line.ours)
                    do throws(MarkFault) {
                        // Exactly ours, or it is not from birth.
                        guard try part.owner(on: target) == .ours else { continue }
                        if try part.putBack(on: target) == .back { report.back += 1 }
                    } catch {
                        if (try? part.hasVanished(error, target)) != true { isWhole = false }
                    }
                }
            }
        }
        return isWhole
    }

    // MARK: traps

    /// True: it stands at a mark of ours and waits.
    @discardableResult func trap(_ trap: MarkTrap) -> Bool {
        let sender: MarkSender
        do throws(MarkFault) { sender = try target.sender(of: trap) } catch {
            if !journal.marks.isEmpty {
                unsettled.append(trap)
                planUnsettled()
            } else {
                // Nothing of ours is left to stand at: a few times "go on" harm nobody, whoever it is.
                target.dropPort(of: trap)
                answer(trap, journal.takesLate(trap) ? .goOn : .notHandled)
            }
            return false
        }
        guard sender.isTarget else {
            ofAnother(trap, sender)
            return false
        }
        target.dropPort(of: trap)
        switch journal.standsAt(trap, on: target) {
        case .ours:
            waiting.append(trap)
            return true
        case .back: answer(trap, .goOn)
        case .notOurs: answer(trap, .notHandled)
        }
        return false
    }

    /// The tool has set its port on this thread: the same hit comes again, and to the tool.
    func goOn(thread: UInt64) {
        let all = waiting.filter { $0.thread == thread }
        waiting.removeAll { $0.thread == thread }
        for trap in all { answer(trap, .goOn) }
    }

    private func ofAnother(_ trap: MarkTrap, _ sender: MarkSender) {
        // A program of its own. Its port is not used.
        guard !sender.hasExeced, sender.hasTargetsFile, journal.knowsCode(at: trap.at) else { return drop(trap, .notHandled) }
        // A second thread of it, whose message was under way during the repair.
        if repaired.contains(sender.program) { return drop(trap, .goOn) }
        do throws(MarkFault) {
            let copy = try target.copy(of: trap)
            guard try journal.isOurs(at: trap.at, in: copy) else { return drop(trap, .notHandled) }
            try repair(copy)
            repaired.insert(sender.program)
            drop(trap, .goOn)
        } catch {
            if error == .gone { return drop(trap, .notHandled) }
            unsettled.append(trap)
            planUnsettled()
        }
    }

    private func drop(_ trap: MarkTrap, _ answer: MarkAnswer) {
        target.dropPort(of: trap)
        self.answer(trap, answer)
    }

    /// All code at once, as nobody comes a second time. The lines stay: they are the target's.
    private func repair(_ copy: any MarkTarget) throws(MarkFault) {
        try copy.hold()
        var fault: MarkFault?
        for change in (journal.past + journal.changes).reversed() {
            for var part in change.parts.reversed() {
                guard case .code = part.place else { continue }
                do throws(MarkFault) { _ = try part.putBack(on: copy) } catch { fault = error }
            }
        }
        if fault == nil, let old = journal.oldTaskHandler, let ours = journal.ourTaskHandler {
            var part = MarkPart(place: .taskHandler, old: .handler(old), ours: .handler(ours))
            do throws(MarkFault) { _ = try part.putBack(on: copy) } catch { fault = error }
        }
        do throws(MarkFault) { try copy.letGo() } catch { fault = fault ?? error }
        if let fault { throw fault }
    }

    private func planUnsettled() { nextTry = nextTry ?? target.now() + MarkLimits.soon }

    private func answer(_ trap: MarkTrap, _ answer: MarkAnswer) {
        do throws(MarkFault) { try target.answer(trap, answer) } catch {
            // Its thread waits no more.
            guard error != .gone, error != .noThread else { return }
            unanswered.append((trap, answer))
            planUnsettled()
        }
    }

    private func settle() {
        let answers = unanswered, traps = unsettled
        (unanswered, unsettled) = ([], [])
        for (trap, answer) in answers { self.answer(trap, answer) }
        for trap in traps { _ = self.trap(trap) }
    }

    // MARK: time

    package var nextTick: UInt64? {
        guard phase != .ended else { return nil }
        var all = [letGoAgain, nextTry]
        if case .listening(let until) = phase { all.append(until) }
        return all.compactMap(\.self).min()
    }

    package func tick() {
        guard phase != .ended else { return }
        let now = target.now()
        if phase != .staying, target.isGone() { return targetEnded() }
        if let again = letGoAgain, now >= again { letGo() }
        if let due = nextTry, now >= due {
            nextTry = nil
            settle()
            switch phase {
            case .guarding: return run(tries: 1)
            case .staying: return stay()
            case .idle, .listening, .ended: break
            }
        }
        if case .listening(let until) = phase, now >= until { finish() }
    }

    /// Nothing can be put back into it. Its copies live on.
    package func targetEnded() {
        guard phase != .staying, phase != .ended else { return }
        for change in journal.marks { journal.drop(change) }
        journal.changes = []
        (waiting, isHeld, letGoAgain, report.left) = ([], false, nil, 0)
        finish()
    }

    private func finish() {
        tells(report.code)
        (phase, triesSince) = (.staying, target.now())
        stay()
    }

    private func stay() {
        let now = target.now()
        journal.prunePast(on: target, besides: repaired)
        let hasCopies = staysForCopies && !journal.past.isEmpty
        // A hold that cannot be let go ends with this process, so it ends.
        guard !isHeld, hasCopies || !unsettled.isEmpty || !unanswered.isEmpty else {
            (phase, nextTry) = (.ended, nil)
            return
        }
        planNextTry(now)
    }
}

extension MarkJournal {
    enum Stand { case ours, back, notOurs }

    /// Where a thread of the target stands. The program's own breakpoint is never held back.
    mutating func standsAt(_ trap: MarkTrap, on target: any MarkTarget) -> Stand {
        let left = parts.filter { !$0.isBack }
        if left.contains(where: { $0.covers(trap.at) }) { return .ours }
        if let word = try? target.read(at: trap.at, count: 4), Self.isBreakpoint(word) { return .notOurs }
        if takesLate(trap, codeOnly: true) { return .back }
        let isOfThread = left.contains { part in
            switch part.place {
            case .register(let thread, _), .step(let thread): thread == trap.thread
            case .newThreads: true
            case .code, .protection, .taskHandler, .threadHandler: false
            }
        }
        if isOfThread { return .ours }
        return takesLate(trap) ? .back : .notOurs
    }

    /// The other marks in this page lie at its lost second address as well.
    mutating func cutApart(_ place: MarkPlace) {
        guard case .code(let at, _) = place else { return }
        for change in changes.indices {
            for part in changes[change].parts.indices {
                guard case .code(let other, _) = changes[change].parts[part].place, other / MarkLimits.page == at / MarkLimits.page else { continue }
                changes[change].parts[part].isCutApart = true
            }
        }
    }

    /// Of a copy: where a line was or is.
    func knowsCode(at address: UInt64) -> Bool { (past + changes).contains { $0.parts.contains { $0.covers(address) } } }

    /// Do our bytes lie there in this copy?
    func isOurs(at address: UInt64, in copy: any MarkTarget) throws(MarkFault) -> Bool {
        let word = try copy.read(at: address, count: 4)
        return (past + changes).flatMap(\.parts).contains { part in
            guard part.covers(address), case .code(let start, _) = part.place, case .bytes(let ours)? = part.ours else { return false }
            let from = Int(address - start)
            return from + 4 <= ours.count && Array(ours[from..<from + 4]) == word
        }
    }
}

extension MarkPart {
    func covers(_ address: UInt64) -> Bool {
        guard case .code(let at, let count) = place else { return false }
        return address >= at && address - at < UInt64(count)
    }
}
