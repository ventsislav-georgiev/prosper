import Foundation

/// #3071: a session by its dch master, never by its name: a new session of the same name is another one.
public struct SessionToken: Hashable, Sendable {
    public let masterPID: Int32
    /// Microseconds since 1970, as the kernel gives the start of a process.
    public let start: UInt64

    public init(masterPID: Int32, start: UInt64) {
        (self.masterPID, self.start) = (masterPID, start)
    }
}

/// One running program. A later one with the same number has another start; the same one after an exec another version.
public struct TargetToken: Hashable, Sendable {
    public let pid: Int32
    public let start: UInt64
    public let version: Int32

    public init(pid: Int32, start: UInt64, version: Int32) {
        (self.pid, self.start, self.version) = (pid, start, version)
    }
}

/// A program over all its runs: what a no counts for.
public struct ProgramIdentity: Hashable, Sendable {
    public let path: String
    public let id: String

    public init(path: String, id: String) {
        (self.path, self.id) = (path, id)
    }
}

/// What the function that asks for the port takes. Only this file can make one, and it does so in one place: where the
/// person's button comes in. No message and no start argument can say "allowed". Never make it Codable.
///
/// Who takes it, one for each tool process, accepts only a `number` above the last it accepted, so a copy opens nothing.
public struct PortPermit: Hashable, Sendable {
    public let target: TargetToken
    public let session: SessionToken
    public let access: AgentPermission.Access
    /// From 1 on, one more for each yes. A copy has the same.
    public let number: UInt64

    fileprivate init(target: TargetToken, session: SessionToken, number: UInt64, access: AgentPermission.Access) {
        (self.target, self.session, self.number, self.access) = (target, session, number, access)
    }
}

/// The noes of all sessions. It outlives the tools, so a no counts after a restart of the program too. It can only
/// refuse: nothing in it allows anything.
public struct AgentRefusals: Equatable, Sendable {
    private struct Key: Hashable { let session: SessionToken, program: ProgramIdentity }
    private var noes: [Key: AgentPermission.Access] = [:]

    public init() {}

    /// `.read`: everything is refused. `.change`: changing only. nil: no no.
    public func refused(_ program: ProgramIdentity, in session: SessionToken) -> AgentPermission.Access? {
        noes[Key(session: session, program: program)]
    }

    /// For `Order.rememberNo`. A no to everything is not made smaller by a later one to changing.
    public mutating func remember(_ access: AgentPermission.Access, _ program: ProgramIdentity, in session: SessionToken) {
        let key = Key(session: session, program: program)
        if noes[key] != .read { noes[key] = access }
    }

    /// The person pressed "Ask Me Again".
    public mutating func askAgain(_ program: ProgramIdentity, in session: SessionToken) {
        noes[Key(session: session, program: program)] = nil
    }

    public mutating func ended(_ session: SessionToken) {
        noes = noes.filter { $0.key.session != session }
    }
}

/// The permission of one session for one running program: events in, orders out. It does nothing itself and has no clock.
///
/// The orders are carried out one after the other, in the order given. Whoever started the tool carries out what a dead
/// or hanging tool cannot: `endToolProcess`, and the answers to the agent.
///
/// Times count from any fixed moment, on a clock that stands still while the Mac sleeps, else a tool looks hung after it.
public struct AgentPermission: Equatable, Sendable {
    public enum Access: Hashable, Sendable { case read, change }
    public enum Button: Equatable, Sendable { case dontAllow, allowReading, allowReadingAndChanging }

    public enum Command: Equatable, Sendable {
        /// Search, hits, read, wait, list.
        case read
        /// Write, keep with a hold, undo. Each write that follows comes as `writeWanted` too.
        case change
        /// Into a file, at most this many bytes. One at a time, ended by `saveDone`.
        case save(bytes: UInt64)
        /// The agent's `lab.close`. For its `putBack`, `putBack` follows once that is offered.
        case close
    }

    public enum EndCause: Equatable, Sendable, CaseIterable {
        /// Stop, or the bar closed by the person. Counts as a no, also while Put Back is offered or running, which goes
        /// on then. Closing the bar of the offer itself is `leave`, and not a no.
        case stopped
        case closedByAgent, targetEnded
        /// The number belongs to another program now: an exec, or another process.
        case targetReplaced
        case sessionEnded, extensionOff, agentControlOff, prosperGone, toolCrashed
        /// The bar's window could not be made. A sleeping or locked display is not this.
        case noBar
        case refusedByMacOS, noPort

        /// Whether the program still runs and the tool may stay for the old values.
        var offersPutBack: Bool {
            switch self {
            case .stopped, .closedByAgent, .sessionEnded: true
            case .targetEnded, .targetReplaced, .extensionOff, .agentControlOff, .prosperGone, .toolCrashed, .noBar,
                 .refusedByMacOS, .noPort: false
            }
        }
    }

    public enum WriteResult: Equatable, Sendable {
        /// `row` is the number of the change: later writes to the same place carry the same one.
        case changed(row: Int)
        /// The old value stands again.
        case undone(row: Int)
        case failed
    }

    public enum PutBackResult: Equatable, Sendable {
        case back
        /// Another value than the agent's stands there: left alone.
        case different
        case failed
    }

    public struct PutBackCount: Equatable, Sendable {
        public internal(set) var back = 0
        public internal(set) var different = 0
        public internal(set) var failed = 0
    }

    public enum Event: Equatable, Sendable {
        case ask(Access, from: SessionToken)
        case button(Button)
        case barShown
        case macOSAnswered(Bool)
        /// The session found at the master's number now; nil: none.
        case sessionFound(SessionToken?)
        /// The program the port leads to; nil: no port.
        case port(TargetToken?)
        case command(Command, from: SessionToken)
        case saveDone(wrote: UInt64)
        /// Right before each write, those of a hold too.
        case writeWanted
        /// The one answer to `finishWrite` too. During Put Back its result counts for nothing.
        case writeDone(WriteResult)
        case end(EndCause)
        /// `letGoOfHolds` and what came with it are carried out.
        case cleanedUp
        case putBack
        /// Undo of one change, from the change log.
        case undo(row: Int)
        case rowPutBack(row: Int, PutBackResult)
        case leave
        case toolGone
        /// "Ask Me Again" in Process Lab. `AgentRefusals.askAgain` goes with it.
        case askMeAgain
        /// The display sleeps or is locked: ends nothing.
        case displayAway
        /// Only time has passed.
        case tick
    }

    public enum Refusal: Equatable, Sendable {
        case notAllowedYet, asking, byPerson, noAnswer, readOnly, busy, tooLarge, byMacOS
        /// Another session's permission: answered like one that does not exist.
        case unknown
        case nothingToUndo
        case ended(EndCause)
    }

    public enum Answer: Equatable, Sendable {
        case asking
        case allowed(Access)
        case refused(Refusal)
    }

    public enum Order: Equatable, Sendable {
        case showQuestion(Access, readsAlready: Bool)
        case closeQuestion
        /// Nobody answered: the question becomes a line in Process Lab. Its "Allow…" comes in as `ask`.
        case foldQuestion
        case tellAgent(Answer)
        case rememberNo(Access)
        case showBar
        case askMacOS
        case checkSession
        case askForPort(PortPermit)
        case run(Command)
        case refuse(Refusal)
        case write
        /// First at every end: take no command any more, and end the running ones with this cause.
        case endCommands(EndCause)
        /// Finish the write in flight or undo it, never half; then `writeDone`. During Put Back that is the row in hand:
        /// begin no other one, and answer `writeDone` at once when none is in hand.
        case finishWrite
        case letGoOfHolds
        /// Hits, list and saved files. The old values of the changes stay until the tool closes.
        case deleteSearch
        case offerPutBack(count: Int)
        /// Each row answers with `rowPutBack`, over the port the tool still has. A row that fails stops none.
        case putBack(rows: [Int])
        case tellPutBack(PutBackCount)
        /// The tool ends itself, and with it the port, the bar and the old values. A write in hand got `finishWrite`
        /// before this. Should the tool still have one, it owes the same before it ends: finished or undone, never half.
        case closeTool
        /// It did not answer for `toolTime`: end the process that was started, no other. Only this can cut a write.
        case endToolProcess
    }

    public struct Question: Equatable, Sendable {
        /// Not public: a permit waits in it from the button on, and leaves only in `Order.askForPort`.
        enum Step: Equatable, Sendable {
            case question, bar(PortPermit), macOS(PortPermit), session(PortPermit), port(PortPermit)
        }

        public let wants: Access
        public let since: Duration
        var step = Step.question
    }

    public enum Closing: Equatable, Sendable { case waiting(since: Duration), gone }

    public enum After: Equatable, Sendable {
        case offered(until: Duration)
        case puttingBack(until: Duration, since: Duration, waiting: Set<Int>)
        case closed(Closing)
    }

    /// `write`: waits for `writeDone`, for a row of Put Back too when that may not go on.
    public enum EndStep: Equatable, Sendable { case write, cleaning }

    public enum State: Equatable, Sendable {
        case none
        case asking(Question)
        /// With the question for changing, while one is open.
        case reading(Question?)
        case changing
        case ending(EndCause, EndStep, since: Duration, offers: Bool)
        case ended(EndCause, After)
        /// The person said no. Counts until the session ends.
        case refused(Closing)
    }

    public static let answerTime = Duration.seconds(600)
    public static let offerTime = Duration.seconds(600)
    public static let toolTime = Duration.seconds(2)
    /// Bytes in saved files, all of one permission together.
    public static let saveLimit: UInt64 = 64 << 20

    public let session: SessionToken
    public let target: TargetToken
    public private(set) var state: State
    /// Changes that stand and can be put back.
    public private(set) var changes: Set<Int> = []
    public private(set) var saved: UInt64 = 0

    private var now: Duration
    private var refusesChange: Bool
    private var writes = false
    private var saving: UInt64?
    private var toldNo = false
    private var count = PutBackCount()
    /// The number of the last permit.
    private var permits: UInt64 = 0

    /// `refused` is what `AgentRefusals` says about the program.
    public init(target: TargetToken, session: SessionToken, refused: Access?, at time: Duration) {
        (self.target, self.session, now) = (target, session, time)
        state = refused == .read ? .refused(.gone) : .none
        refusesChange = refused == .change
    }

    /// A deadline that has passed counts before the event does, so a yes after it finds no question.
    public mutating func handle(_ event: Event, at time: Duration) -> [Order] {
        now = max(now, time)
        let late = timePassed()
        switch state {
        case .none: return late + atNone(event)
        case .asking(let question): return late + atAsking(question, event)
        case .reading(let question): return late + atReading(question, event)
        case .changing: return late + atChanging(event)
        case .ending(let cause, let step, let since, let offers):
            return late + atEnding(cause, step, since: since, offers: offers, event)
        case .ended(let cause, let after): return late + atEnded(cause, after, event)
        case .refused(let closing): return late + atRefused(closing, event)
        }
    }

    private mutating func timePassed() -> [Order] {
        switch state {
        case .none, .changing: return []
        case .asking(let question):
            guard question.step == .question, now - question.since >= Self.answerTime else { return [] }
            state = .none
            return [.foldQuestion, .tellAgent(.refused(.noAnswer))]
        case .reading(let question):
            guard let question, question.step == .question, now - question.since >= Self.answerTime else { return [] }
            state = .reading(nil)
            return [.foldQuestion, .tellAgent(.refused(.noAnswer))]
        case .ending(let cause, _, let since, _):
            guard isSilent(since) else { return [] }
            closed(cause, .gone)
            return [.endToolProcess]
        case .ended(let cause, .offered(let until)):
            return now >= until ? close(cause) : []
        case .ended(let cause, .puttingBack(_, let since, _)),
             .ended(let cause, .closed(.waiting(let since))):
            guard isSilent(since) else { return [] }
            closed(cause, .gone)
            return [.endToolProcess]
        case .refused(.waiting(let since)):
            guard isSilent(since) else { return [] }
            state = .refused(.gone)
            return [.endToolProcess]
        case .ended(_, .closed(.gone)), .refused(.gone): return []
        }
    }

    private func isSilent(_ since: Duration) -> Bool { now - since >= Self.toolTime }

    // MARK: One function per state; each names every event.

    private mutating func atNone(_ event: Event) -> [Order] {
        switch event {
        case .ask(let access, let from):
            guard from == session else { return [.tellAgent(.refused(.unknown))] }
            let question = Question(wants: refusesChange ? .read : access, since: now)
            state = .asking(question)
            return [.showQuestion(question.wants, readsAlready: false), .tellAgent(.asking)]
        case .command(let command, let from):
            guard from == session else { return [.refuse(.unknown)] }
            return command == .close ? end(.closedByAgent) : [.refuse(.notAllowedYet)]
        case .writeWanted: return [.refuse(.notAllowedYet)]
        case .undo: return [.refuse(.nothingToUndo)]
        case .end(let cause): return end(cause)
        case .toolGone: return toolDied()
        case .askMeAgain:
            refusesChange = false
            return []
        case .button, .barShown, .macOSAnswered, .sessionFound, .port, .saveDone, .writeDone, .cleanedUp, .putBack,
             .rowPutBack, .leave, .displayAway, .tick: return []
        }
    }

    private mutating func atAsking(_ question: Question, _ event: Event) -> [Order] {
        switch event {
        case .ask(_, let from): return [.tellAgent(from == session ? .asking : .refused(.unknown))]
        case .button(.dontAllow):
            guard question.step == .question else { return [] }
            state = .refused(.waiting(since: now))
            return [.closeQuestion] + rememberNo(.read) + [.tellAgent(.refused(.byPerson)), .closeTool]
        case .button(.allowReading): return allowed(question, .read)
        case .button(.allowReadingAndChanging): return allowed(question, .change)
        case .barShown, .macOSAnswered, .sessionFound, .port: return towardsPort(question, event)
        case .command(let command, let from):
            guard from == session else { return [.refuse(.unknown)] }
            return command == .close ? end(.closedByAgent) : [.refuse(.asking)]
        case .writeWanted: return [.refuse(.asking)]
        case .undo: return [.refuse(.nothingToUndo)]
        case .end(let cause): return end(cause)
        case .toolGone: return toolDied()
        case .askMeAgain:
            refusesChange = false
            return []
        case .saveDone, .writeDone, .cleanedUp, .putBack, .rowPutBack, .leave, .displayAway, .tick: return []
        }
    }

    private mutating func atReading(_ question: Question?, _ event: Event) -> [Order] {
        switch event {
        case .ask(let access, let from):
            guard from == session else { return [.tellAgent(.refused(.unknown))] }
            if access == .read { return [.tellAgent(.allowed(.read))] }
            if question != nil { return [.tellAgent(.asking)] }
            if refusesChange { return [.tellAgent(.refused(.byPerson))] }
            state = .reading(Question(wants: .change, since: now))
            return [.showQuestion(.change, readsAlready: true), .tellAgent(.asking)]
        case .button(.dontAllow), .button(.allowReading):
            // Reading stands already, so both say no to changing.
            guard question?.step == .question else { return [] }
            state = .reading(nil)
            refusesChange = true
            return [.closeQuestion] + rememberNo(.change) + [.tellAgent(.refused(.byPerson))]
        case .button(.allowReadingAndChanging):
            guard let question else { return [] }
            return allowed(question, .change)
        case .barShown, .macOSAnswered, .sessionFound, .port:
            guard let question else { return [] }
            return towardsPort(question, event)
        case .command(let command, let from): return take(command, from: from, access: .read)
        case .saveDone(let bytes): return saveDone(bytes)
        case .writeWanted: return [.refuse(.readOnly)]
        case .undo: return [.refuse(.nothingToUndo)]
        case .end(let cause): return end(cause)
        case .toolGone: return toolDied()
        case .askMeAgain:
            refusesChange = false
            return []
        case .writeDone, .cleanedUp, .putBack, .rowPutBack, .leave, .displayAway, .tick: return []
        }
    }

    private mutating func atChanging(_ event: Event) -> [Order] {
        switch event {
        case .ask(_, let from): return [.tellAgent(from == session ? .allowed(.change) : .refused(.unknown))]
        case .command(let command, let from): return take(command, from: from, access: .change)
        case .saveDone(let bytes): return saveDone(bytes)
        case .writeWanted: return startWrite()
        case .undo(let row): return changes.contains(row) ? startWrite() : [.refuse(.nothingToUndo)]
        case .writeDone(let result):
            writeEnded(result)
            return []
        case .end(let cause): return end(cause)
        case .toolGone: return toolDied()
        case .button, .barShown, .macOSAnswered, .sessionFound, .port, .cleanedUp, .putBack, .rowPutBack, .leave,
             .askMeAgain, .displayAway, .tick: return []
        }
    }

    private mutating func atEnding(_ cause: EndCause, _ step: EndStep, since: Duration, offers: Bool,
                                   _ event: Event) -> [Order] {
        switch event {
        case .ask(_, let from): return [.tellAgent(.refused(from == session ? .ended(cause) : .unknown))]
        case .command(_, let from): return [.refuse(from == session ? .ended(cause) : .unknown)]
        case .writeWanted, .undo: return [.refuse(.ended(cause))]
        case .writeDone(let result):
            guard step == .write else { return [] }
            // No write of the agent: it was a row of Put Back, and holds and hits went before the offer.
            guard writes else { return close(cause) }
            writeEnded(result)
            state = .ending(cause, .cleaning, since: since, offers: offers)
            return Self.cleaning
        case .cleanedUp:
            guard step == .cleaning else { return [] }
            guard offers, !changes.isEmpty else { return close(cause) }
            (saved, saving) = (0, nil)
            state = .ended(cause, .offered(until: now + Self.offerTime))
            return [.offerPutBack(count: changes.count)]
        case .end(let other):
            // The first cause stays the answer. One that forbids the offer still does, and Stop is still a no.
            state = .ending(cause, step, since: since, offers: offers && other.offersPutBack)
            return other == .stopped ? rememberNo(.read) : []
        case .toolGone:
            closed(cause, .gone)
            return []
        case .askMeAgain:
            // The newest word wins: a Stop after it is a no of its own.
            toldNo = false
            return []
        case .button, .barShown, .macOSAnswered, .sessionFound, .port, .saveDone, .putBack, .rowPutBack, .leave,
             .displayAway, .tick: return []
        }
    }

    private mutating func atEnded(_ cause: EndCause, _ after: After, _ event: Event) -> [Order] {
        switch event {
        case .ask(_, let from): return [.tellAgent(.refused(from == session ? .ended(cause) : .unknown))]
        case .command(_, let from): return [.refuse(from == session ? .ended(cause) : .unknown)]
        case .writeWanted: return [.refuse(.ended(cause))]
        case .putBack: return putBack(changes, cause, after)
        case .undo(let row):
            let orders = putBack(changes.intersection([row]), cause, after)
            return orders.isEmpty ? [.refuse(.nothingToUndo)] : orders
        case .rowPutBack(let row, let result): return rowPutBack(row, result, cause, after)
        case .leave:
            switch after {
            case .offered: return close(cause)
            case .puttingBack: changes = []
            case .closed: break
            }
            return []
        case .end(let other):
            switch after {
            case .closed: return []
            case .offered, .puttingBack:
                // Stop is still a no; the offer stays, as it does for each end that allows one.
                if other == .stopped { return rememberNo(.read) }
                if other.offersPutBack { return [] }
                guard case .puttingBack = after else { return close(cause) }
                state = .ending(cause, .write, since: now, offers: false)
                return [.finishWrite]
            }
        case .toolGone:
            closed(cause, .gone)
            return []
        case .askMeAgain:
            toldNo = false
            return []
        case .button, .barShown, .macOSAnswered, .sessionFound, .port, .saveDone, .writeDone, .cleanedUp, .displayAway,
             .tick: return []
        }
    }

    private mutating func atRefused(_ closing: Closing, _ event: Event) -> [Order] {
        switch event {
        case .ask(_, let from): return [.tellAgent(.refused(from == session ? .byPerson : .unknown))]
        case .command(_, let from): return [.refuse(from == session ? .byPerson : .unknown)]
        case .writeWanted: return [.refuse(.byPerson)]
        case .undo: return [.refuse(.nothingToUndo)]
        case .end(let cause):
            if cause == .sessionEnded { state = .ended(cause, .closed(closing)) }
            return []
        case .askMeAgain:
            // The tool is closed or closing: the next ask gets a new permission, which shows the question.
            state = .ended(.stopped, .closed(closing))
            return []
        case .toolGone:
            state = .refused(.gone)
            return []
        case .button, .barShown, .macOSAnswered, .sessionFound, .port, .saveDone, .writeDone, .cleanedUp, .putBack,
             .rowPutBack, .leave, .displayAway, .tick: return []
        }
    }

    // MARK: From the button to the port

    /// At the end of the range it stays, which refuses: back at 0 an old number would be a new one.
    static func number(after last: UInt64) -> UInt64 { last < .max ? last + 1 : last }

    /// The one place that makes a permit. Never more than was asked for: that question has no such button.
    private mutating func allowed(_ question: Question, _ access: Access) -> [Order] {
        guard question.step == .question else { return [] }
        permits = Self.number(after: permits)
        let permit = PortPermit(target: target, session: session, number: permits, access: question.wants == .read ? .read : access)
        switch state {
        case .reading:
            move(question, to: .macOS(permit))
            return [.closeQuestion, .askMacOS]
        case .none, .asking, .changing, .ending, .ended, .refused:
            move(question, to: .bar(permit))
            return [.closeQuestion, .showBar]
        }
    }

    /// Bar, macOS' question, the session once more, port: each step only after the one before it.
    private mutating func towardsPort(_ question: Question, _ event: Event) -> [Order] {
        if case .bar(let permit) = question.step, event == .barShown {
            move(question, to: .macOS(permit))
            return [.askMacOS]
        }
        if case .macOS(let permit) = question.step, case .macOSAnswered(let yes) = event {
            guard yes else { return noPort(.refusedByMacOS) }
            move(question, to: .session(permit))
            return [.checkSession]
        }
        if case .session(let permit) = question.step, case .sessionFound(let found) = event {
            guard found == session else { return end(.sessionEnded) }
            move(question, to: .port(permit))
            return [.askForPort(permit)]
        }
        if case .port(let permit) = question.step, case .port(let found) = event {
            guard let found else { return noPort(.noPort) }
            guard found == target else { return end(.targetReplaced) }
            state = permit.access == .change ? .changing : .reading(nil)
            return [.tellAgent(.allowed(permit.access))]
        }
        return []
    }

    private mutating func move(_ question: Question, to step: Question.Step) {
        var question = question
        question.step = step
        if case .reading = state { state = .reading(question) } else { state = .asking(question) }
    }

    /// Reading stands when only changing got no port. Neither is a no of the person.
    private mutating func noPort(_ cause: EndCause) -> [Order] {
        guard case .reading = state else { return end(cause) }
        state = .reading(nil)
        return [.tellAgent(.refused(.byMacOS))]
    }

    // MARK: Commands and writes

    private mutating func take(_ command: Command, from: SessionToken, access: Access) -> [Order] {
        guard from == session else { return [.refuse(.unknown)] }
        switch command {
        case .read: return [.run(command)]
        case .change: return [access == .change ? .run(command) : .refuse(.readOnly)]
        case .save(let bytes):
            if saving != nil { return [.refuse(.busy)] }
            // `saved` never passes the limit, so this cannot go below zero.
            guard bytes <= Self.saveLimit - saved else { return [.refuse(.tooLarge)] }
            saving = bytes
            return [.run(command)]
        case .close: return end(.closedByAgent)
        }
    }

    /// Counts what lies in the file: a save that failed takes nothing from the rest.
    private mutating func saveDone(_ wrote: UInt64) -> [Order] {
        if let saving { saved += min(wrote, saving) }
        saving = nil
        return []
    }

    private mutating func startWrite() -> [Order] {
        if writes { return [.refuse(.busy)] }
        writes = true
        return [.write]
    }

    private mutating func writeEnded(_ result: WriteResult) {
        guard writes else { return }
        writes = false
        switch result {
        case .changed(let row): changes.insert(row)
        case .undone(let row): changes.remove(row)
        case .failed: break
        }
    }

    // MARK: Ends

    private static let cleaning: [Order] = [.letGoOfHolds, .deleteSearch]

    private mutating func rememberNo(_ access: Access) -> [Order] {
        if access == .read {
            if toldNo { return [] }
            toldNo = true
        }
        return [.rememberNo(access)]
    }

    private mutating func end(_ cause: EndCause) -> [Order] {
        var orders = [Order.endCommands(cause)]
        let hasPort: Bool, question: Question?
        switch state {
        case .none: (hasPort, question) = (false, nil)
        case .asking(let open): (hasPort, question) = (false, open)
        case .reading(let open): (hasPort, question) = (true, open)
        case .changing: (hasPort, question) = (true, nil)
        case .ending, .ended, .refused: return []
        }
        if question?.step == .question { orders.append(.closeQuestion) }
        if cause == .stopped { orders += rememberNo(.read) }
        guard hasPort else { return orders + close(cause) }
        state = .ending(cause, writes ? .write : .cleaning, since: now, offers: cause.offersPutBack)
        return orders + (writes ? [.finishWrite] : Self.cleaning)
    }

    private mutating func close(_ cause: EndCause) -> [Order] {
        closed(cause, .waiting(since: now))
        return [.closeTool]
    }

    /// Every way to the last state, but for a no to the first question, before which there is nothing to keep.
    private mutating func closed(_ cause: EndCause, _ closing: Closing) {
        state = .ended(cause, .closed(closing))
        (changes, saved, saving, writes) = ([], 0, nil, false)
    }

    /// Port, holds and files went with the process.
    private mutating func toolDied() -> [Order] {
        closed(.toolCrashed, .gone)
        return [.endCommands(.toolCrashed)]
    }

    // MARK: Put Back

    private mutating func putBack(_ rows: Set<Int>, _ cause: EndCause, _ after: After) -> [Order] {
        guard !rows.isEmpty else { return [] }
        switch after {
        case .offered(let until): state = .ended(cause, .puttingBack(until: until, since: now, waiting: rows))
        case .puttingBack(let until, _, let waiting):
            state = .ended(cause, .puttingBack(until: until, since: now, waiting: waiting.union(rows)))
        case .closed: return []
        }
        changes.subtract(rows)
        return [.putBack(rows: rows.sorted())]
    }

    private mutating func rowPutBack(_ row: Int, _ result: PutBackResult, _ cause: EndCause, _ after: After) -> [Order] {
        guard case .puttingBack(let until, _, var waiting) = after, waiting.remove(row) != nil else { return [] }
        switch result {
        case .back: count.back += 1
        case .different: count.different += 1
        case .failed: count.failed += 1
        }
        guard waiting.isEmpty else {
            state = .ended(cause, .puttingBack(until: until, since: now, waiting: waiting))
            return []
        }
        if changes.isEmpty || now >= until { return [.tellPutBack(count)] + close(cause) }
        state = .ended(cause, .offered(until: until))
        return [.tellPutBack(count)]
    }
}
