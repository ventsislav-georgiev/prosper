import Foundation

/// #3408: what the clean-up process does with each word of the tool and each sign of its end.
///
/// Who holds what. The clean-up process: the journal it read itself, the task's handler, one hold of its own while code is
/// written. The tool (`MarkTool`): the same journal, read by itself, the handlers of the threads, holds of its own. While the
/// tool lives, it alone writes into the target; the one thing the clean-up process sets then is the task's handler. Without
/// the tool's exit event it writes nothing, however long that takes.
package final class MarkCleaner {
    package enum Phase: Equatable, Sendable {
        case new, watching
        /// The tool is on its way out; `isEnded`: we asked for it.
        case waitingForExit(since: UInt64)
        case takingBack
    }

    package let takeBack: MarkTakeBack
    package private(set) var phase = Phase.new
    private let target: any MarkTarget, link: any MarkToolLink, handler: MarkHandler

    /// Ends of our hold, for each change whose code is being written. `everything`: the tool takes back all.
    private var writes: [UInt32: UInt64] = [:]
    private static let everything: UInt32 = 0
    private var isToolTakingBack = false, isLeaving = false
    private var lastQuestion: UInt32 = 0, unansweredQuestions = 0, nextQuestion: UInt64?
    private var nextEnd: UInt64?, letGoAt: UInt64?
    private var told: MarkReport.Code?

    /// `handler`: the port of this process, as it is set on the target.
    package init(target: any MarkTarget, link: any MarkToolLink, handler: MarkHandler) {
        (self.target, self.link, self.handler) = (target, link, handler)
        takeBack = MarkTakeBack(target: target)
        takeBack.tells = { [unowned self] in tell($0) }
        takeBack.isBack = { [unowned self] in if isLeaving { link.send(.left(takeBack.report.code)) } }
    }

    package var isEnded: Bool { takeBack.phase == .ended }

    private func tell(_ code: MarkReport.Code) {
        guard code != told else { return }
        told = code
        link.tell(code)
    }

    // MARK: words

    package func receive(_ word: MarkToolWord) {
        guard phase == .new || phase == .watching else {
            if case .note(let number, _) = word { link.send(.refused(number, .takingBack)) }
            return
        }
        switch word {
        case .take(let identity): take(identity)
        case .note(let number, let marks): note(number, marks)
        case .done(let number):
            guard takeBack.journal.done(number, on: target) else { return toolIsBroken() }
            endWrite(number)
        case .reopen(let number): reopen(number)
        case .gone(let number):
            switch takeBack.journal.gone(number, on: target) {
            case .dropped:
                endWrite(number)
                link.send(.dropped(number))
            case .stillThere: link.send(.stillThere(number))
            case .unknown: toolIsBroken()
            }
        case .yours(let thread): takeBack.goOn(thread: thread)
        case .alive(let number):
            guard number > 0, number <= lastQuestion else { return toolIsBroken() }
            unansweredQuestions = 0
        case .takingBack:
            guard phase == .watching else { return toolIsBroken() }
            isToolTakingBack = true
            takeBack.journal.reopenAll()
            // Without our hold the tool waits for its answer in vain, and then goes on with its own.
            guard takeBack.hold() else { return }
            writes[Self.everything] = target.now() + MarkLimits.mostHold
            link.send(.goAhead)
        case .leave: leave()
        }
    }

    private func take(_ identity: MarkIdentity) {
        guard phase == .new else { return refuse(0, .takenAlready) }
        do throws(MarkFault) {
            guard try target.identity() == identity else { return refuse(0, .wrongTarget) }
            try takeBack.journal.takeTaskHandler(handler, on: target)
        } catch { return refuse(0, .failed(error)) }
        phase = .watching
        link.send(.ready)
    }

    private func refuse(_ number: UInt32, _ why: MarkRefusal) { link.send(.refused(number, why)) }

    private func note(_ number: UInt32, _ marks: [Mark]) {
        guard phase == .watching else { return refuse(number, .notReady) }
        guard !isToolTakingBack else { return refuse(number, .takingBack) }
        let hasCode = marks.contains { if case .code = $0 { true } else { false } }
        // Held before the old bytes are read, and until they are written over.
        guard !hasCode || takeBack.hold() else { return refuse(number, .failed(.refused(0))) }
        do throws(MarkRefusal) {
            try takeBack.journal.note(number, marks, on: target)
        } catch {
            endWrite(number)
            return refuse(number, error)
        }
        if hasCode { writes[number] = target.now() + MarkLimits.writeHold }
        if nextQuestion == nil { (nextQuestion, unansweredQuestions) = (target.now() + MarkLimits.questionTime, 0) }
        link.send(.noted(number))
    }

    private func reopen(_ number: UInt32) {
        guard let change = takeBack.journal.marks.first(where: { $0.number == number }) else { return toolIsBroken() }
        if change.hasCode {
            guard takeBack.hold() else { return refuse(number, .failed(.refused(0))) }
            writes[number] = target.now() + MarkLimits.writeHold
        }
        _ = takeBack.journal.reopen(number)
        link.send(.reopened(number))
    }

    private func endWrite(_ number: UInt32) {
        writes[number] = nil
        if writes.isEmpty { takeBack.letGo() }
    }

    /// Only when nothing of ours is left. What somebody else changed is left as it is and counted.
    private func leave() {
        guard phase == .watching else { return toolIsBroken() }
        for change in takeBack.journal.marks {
            for part in change.parts {
                let owner = takeBack.journal.owner(of: part, on: target)
                guard owner == .old || owner == .foreign, !takeBack.journal.hasBorn(with: part, on: target) else {
                    link.send(.stillThere(change.number))
                    return
                }
            }
        }
        for change in takeBack.journal.marks {
            takeBack.report.foreign += change.parts.count { takeBack.journal.owner(of: $0, on: target) == .foreign }
            takeBack.journal.drop(change)
        }
        isLeaving = true
        begin()
    }

    // MARK: signs of an end

    /// End of the pipe. A tool that still lives a moment later is ended.
    package func pipeClosed() {
        switch phase {
        case .new, .watching: waitForExit(endingAt: target.now() + MarkLimits.exitTime)
        case .waitingForExit, .takingBack: break
        }
    }

    /// It said something that no tool of ours says, or a stranger's token came with it.
    package func toolIsBroken() {
        guard phase == .new || phase == .watching else { return }
        waitForExit(endingAt: target.now())
        endToolIfDue(target.now())
    }

    private func waitForExit(endingAt end: UInt64) {
        let now = target.now()
        (phase, nextQuestion, nextEnd, letGoAt) = (.waitingForExit(since: now), nil, end, now + MarkLimits.exitHold)
        writes = [:]
        if !takeBack.journal.changes.isEmpty { takeBack.hold() }
    }

    /// The exit event. No call of the tool is under way any more.
    package func toolExited() {
        guard phase != .takingBack else { return }
        begin()
    }

    private func begin() {
        phase = .takingBack
        (nextQuestion, nextEnd, letGoAt, writes) = (nil, nil, nil, [:])
        takeBack.start()
    }

    /// A hit that no thread's own handler took.
    package func trap(_ trap: MarkTrap) {
        guard takeBack.trap(trap), phase == .watching else { return }
        // Known to the tool: then it waits for the tool's word, or its end. Else the tool gets the new thread.
        let isKnown = takeBack.journal.parts.contains { $0.place == .threadHandler(thread: trap.thread) }
        if !isKnown { link.send(.newThread(trap.thread)) }
    }

    // MARK: time

    package var nextTick: UInt64? {
        ([nextQuestion, nextEnd, letGoAt, takeBack.nextTick] + writes.values.map { $0 }).compactMap(\.self).min()
    }

    package func tick() {
        let now = target.now()
        takeBack.tick()
        if takeBack.phase != .idle {
            (phase, nextQuestion, nextEnd, letGoAt, writes) = (.takingBack, nil, nil, nil, [:])
            return
        }
        for (number, end) in writes where now >= end { endWrite(number) }
        ask(now)
        endToolIfDue(now)
        if let end = letGoAt, now >= end {
            letGoAt = nil
            takeBack.letGo()
            // The traps keep waiting. Nothing is written.
            if !takeBack.journal.marks.isEmpty { tell(.notAllBack) }
        }
    }

    /// One question for each tick, however late it comes: if this process stood still itself, that is not the tool's fault.
    private func ask(_ now: UInt64) {
        guard let due = nextQuestion, now >= due else { return }
        guard !takeBack.journal.marks.isEmpty else {
            nextQuestion = nil
            return
        }
        guard unansweredQuestions < MarkLimits.mostUnanswered else { return toolIsBroken() }
        lastQuestion += 1
        unansweredQuestions += 1
        nextQuestion = now + MarkLimits.questionTime
        link.send(.areYouThere(lastQuestion))
    }

    private func endToolIfDue(_ now: UInt64) {
        guard case .waitingForExit(let since) = phase, let end = nextEnd, now >= end else { return }
        link.endTool()
        nextEnd = now + (now - since < MarkLimits.soonFor ? MarkLimits.soon : MarkLimits.later)
    }
}
