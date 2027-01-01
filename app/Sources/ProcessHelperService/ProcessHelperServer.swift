import Darwin
import Dispatch
import Foundation
import ProcessHelperCore

/// What one call found. `errno` only beside `.unreadable`.
struct HelperReading: Sendable, Equatable {
    var result: HelperResult
    var data: Data?
    var errno: Int32 = 0
}

/// #3662: what the acts on programs need of the Mac. A test gives its own.
struct ProcessHelperActing: Sendable {
    var system: OperatingSystemVersion
    /// What it has may take seconds.
    var eyes: @Sendable (_ person: uid_t) -> HelperEyes
    var act: @Sendable (HelperAction, ProcessRef) -> (result: HelperResult, errno: Int32)
    /// Nanoseconds from now on.
    var later: @Sendable (UInt64, _ work: @escaping @Sendable () -> Void) -> Void
    /// #3678: the connection as it was when the person was asked, and its program.
    var close: @Sendable (HelperConnection, ProcessRef) -> (result: HelperResult, errno: Int32) = { _, _ in (.unreadable, 0) }
    /// #3679
    var jobs = HelperJobOutside.none

    /// From 15.4 on macOS notes in a program what started it. Without that every program would be refused, one after the other.
    var knowsParents: Bool { (system.majorVersion, system.minorVersion) >= (15, 4) }
}

/// What the server needs of the Mac. A test gives its own.
struct ProcessHelperOutside: Sendable {
    /// CLOCK_MONOTONIC_RAW, nanoseconds.
    var now: @Sendable () -> UInt64
    /// nil: nobody, or not known.
    var userAtScreen: @Sendable () -> uid_t?
    var reads: @Sendable () -> HelperSwitch
    /// 0, or the errno; then the old switch is still there.
    var save: @Sendable (HelperSwitch) -> Int32
    var right: ReadsRightOutside
    var acting: ProcessHelperActing
    var look: @Sendable (_ pid: Int32) -> ProcessRef.Look
    /// May take long, or never come back.
    var read: @Sendable (_ call: HelperCall, _ person: uid_t) -> HelperReading
    /// #3666: for `diskTrace`, which is no `read`.
    var disk = DiskTraceOutside.none
    /// #3677
    var purge = PurgeOutside.none
    var log: @Sendable (HelperLogLine) -> Void
    /// Ends the program.
    var end: @Sendable (HelperLogLine.End) -> Void
}

/// #3200: the one that keeps `HelperGate` and starts the calls. Everything mutable only on `queue`. A call works on the queue
/// of its connection, so one that hangs holds neither the gate nor another connection.
final class ProcessHelperServer: @unchecked Sendable {
    typealias Reply = @Sendable (Int32, Data?) -> Void
    typealias SwitchReply = @Sendable (Int32) -> Void

    static let idleTime: DispatchTimeInterval = .seconds(30), endTime: DispatchTimeInterval = .seconds(2)
    /// How old the switch may be, in nanoseconds.
    static let switchAge: UInt64 = 1_000_000_000

    private struct Caller {
        let user: uid_t
        let work = DispatchQueue(label: "eu.illegible.prosper.processhelper.call")
        /// Of the call that waits.
        var waiting: Reply?
        /// #3662: calls about an action that have no answer yet, but for the one that waits for the person.
        var acts = 0
    }

    let queue = DispatchQueue(label: "eu.illegible.prosper.processhelper.gate")
    private let outside: ProcessHelperOutside
    private let idleTime: DispatchTimeInterval, endTime: DispatchTimeInterval
    private var gate: HelperGate
    private var callers: [UInt64: Caller] = [:]
    private var lastID: UInt64 = 0
    /// Calls that work now, those of callers who left too.
    private var running = 0
    private var switchReadAt: UInt64

    /// #3662: a caller sends a begin, eight programs and one more call at most before it hears of the first.
    static let mostActs = 10
    /// Everything about an action, one after the other and in its order: the looks at programs and the acts themselves take seconds.
    /// It may wait for `queue`, which never waits for it. The books are changed on `queue` alone.
    private let acts = DispatchQueue(label: "eu.illegible.prosper.processhelper.act")
    private var grants = HelperGrants()
    /// An approve that waits for the person.
    private struct Approval {
        let number: UInt64, action: HelperAction, pids: [Int32]
        let reply: Reply
    }
    private var approval: Approval?

    /// #3310: "on" that waits for the person. Only the yes to this one counts; without it the dialog may still be there.
    private struct Question {
        let number: UInt64, id: UInt64, user: uid_t, since: UInt64
        let reply: SwitchReply
    }
    /// Everything with our right, one after the other: no rule is removed between being set and being asked for. Waits for the
    /// person; `queue` never waits for it.
    private let rights = DispatchQueue(label: "eu.illegible.prosper.processhelper.right")
    private let patience: UInt64
    private var questions = HelperQuestions()
    private var question: Question?
    private var lastQuestion: UInt64 = 0

    private var idle: DispatchWorkItem?
    private var isEnding = false
    /// #3666: has a lock of its own, and never waits for anybody.
    private let disk: DiskTrace
    /// #3677: has a lock of its own too. Its run holds `acts` alone.
    private let purge: PurgeRun

    init(_ outside: ProcessHelperOutside, ours: Int32 = getpid(), idleTime: DispatchTimeInterval = ProcessHelperServer.idleTime,
         endTime: DispatchTimeInterval = ProcessHelperServer.endTime, patience: UInt64 = HelperQuestions.patience) {
        (self.outside, self.idleTime, self.endTime, self.patience) = (outside, idleTime, endTime, patience)
        gate = HelperGate(ours: ours)
        disk = DiskTrace(outside.disk, now: outside.now, log: outside.log)
        purge = PurgeRun(outside.purge, now: outside.now, log: outside.log)
        gate.reads = outside.reads()
        switchReadAt = outside.now()
        queue.async { [self] in settle() }
    }

    // MARK: callers

    /// Only after the signature was checked. The user is checked here, before the gate gives one of its places away.
    /// nil: refused, and logged.
    func connect(user: uid_t) -> UInt64? {
        queue.sync {
            guard !isEnding, ProcessHelperClientRule.isAtScreen(user, outside.userAtScreen()),
                  gate.connect(lastID + 1, user: user) == .done else {
                outside.log(.clientRefused(user: user))
                return nil
            }
            lastID += 1
            callers[lastID] = Caller(user: user)
            settle()
            return lastID
        }
    }

    func disconnect(_ id: UInt64) {
        queue.async { [self] in
            drop(id)
            settle()
        }
    }

    /// Its running call goes on, and the gate keeps the place until it has ended.
    private func drop(_ id: UInt64) {
        if question?.id == id { giveUp(.notConnected) }
        giveUp([grants.disconnect(id)].compactMap(\.self), .notConnected)
        disk.end(id, .left)
        gate.disconnect(id)
        callers.removeValue(forKey: id)?.waiting?(HelperResult.notConnected.rawValue, nil)
    }

    // MARK: calls

    /// `call` nil: the numbers were none.
    func ask(_ call: HelperCall?, from id: UInt64, _ reply: @escaping Reply) {
        queue.async { [self] in
            guard let call else { return reply(HelperResult.unknownCall.rawValue, nil) }
            lookAgain()
            follow(gate.begin(call, from: id, now: outside.now(), look: outside.look), call, id, reply)
        }
    }

    /// Before every decision. The switch may be `switchAge` old, the user at the screen is asked for each time.
    private func lookAgain() {
        let now = outside.now()
        if now < switchReadAt || now - switchReadAt >= Self.switchAge {
            gate.reads = outside.reads()
            switchReadAt = now
        }
        seeWhoIsThere()
        watchDisk()
    }

    /// #3666: the run ends with the switch and with the person, like the answers: before every decision, after every call, and while
    /// there is a run about once a second.
    private func watchDisk() {
        guard let user = disk.user, let why = gate.refusal(of: user) else { return }
        disk.end(nil, why == .switchedOff ? .switchedOff : .otherPerson)
    }

    /// On the thread of the run.
    private func diskBeat() {
        queue.async { [self] in
            lookAgain()
            settle()
        }
    }

    /// On the queue of the connection.
    private func find(_ call: HelperCall, _ id: UInt64, _ user: uid_t) -> HelperReading {
        switch call {
        case .diskTrace: return disk.ask(id, user: user) { [weak self] in self?.diskBeat() }
        case .endDiskTrace:
            disk.end(id, .asked)
            return HelperReading(result: .done, data: HelperFrame.Writer(call.name.limits).data)
        default: return outside.read(call, user)
        }
    }

    /// #3662: what the person before was asked, or said yes to, ends with them.
    private func seeWhoIsThere() {
        let before = gate.userAtScreen
        gate.userAtScreen = outside.userAtScreen()
        if gate.userAtScreen != before { giveUp(grants.endAll(), .wrongUser) }
    }

    private func follow(_ decision: HelperGate.Decision, _ call: HelperCall, _ id: UInt64, _ reply: @escaping Reply) {
        switch decision {
        case .run: start(call, id, reply)
        case .wait: callers[id]?.waiting = reply
        case .refuse(let why): answer(call, HelperReading(result: why), reply)
        }
    }

    private func start(_ call: HelperCall, _ id: UInt64, _ reply: @escaping Reply) {
        guard let caller = callers[id] else { return }   // the gate runs no call of a caller who is not there
        running += 1
        caller.work.async { [self] in
            let reading = find(call, id, caller.user)
            queue.async { [self] in
                if callers[id] == nil { disk.end(id, .left) }       // it left while the run began
                ended(id)
                // The switch or the person may be another one since it began.
                answer(call, gate.refusal(of: caller.user).map { HelperReading(result: $0) } ?? reading, reply)
                settle()
            }
        }
    }

    /// After every call, whatever came of it. The one that waited is decided anew.
    private func ended(_ id: UInt64) {
        running -= 1
        lookAgain()
        guard let (next, decision) = gate.finish(id, now: outside.now(), look: outside.look),
              let reply = callers[id]?.waiting else { return }
        callers[id]?.waiting = nil
        follow(decision, next, id, reply)
    }

    private func answer(_ call: HelperCall, _ reading: HelperReading, _ reply: Reply) {
        if reading.result == .unreadable {
            outside.log(.failed(call.name, pid: call.ref?.pid ?? 0, errno: reading.errno))
        }
        if let line = HelperLogLine.line(for: call, reading.result) { outside.log(line) }
        reply(reading.result.rawValue, reading.result == .done ? reading.data : nil)
    }

    // MARK: the switch

    func setReads(_ on: Bool, _ form: HelperForm, from id: UInt64, _ reply: @escaping SwitchReply) {
        queue.async { [self] in
            guard let user = callers[id]?.user else { return reply(HelperResult.notConnected.rawValue) }
            if on { turnOn(form, id, user, reply) } else { turnOff(user, reply) }
        }
    }

    private func turnOn(_ form: HelperForm, _ id: UInt64, _ user: uid_t, _ reply: @escaping SwitchReply) {
        guard ProcessHelperClientRule.isAtScreen(user, outside.userAtScreen()) else { return reply(HelperResult.wrongUser.rawValue) }
        let now = outside.now()
        if let why = questions.begin(form, now: now) { return reply(why.rawValue) }
        lastQuestion += 1
        let number = lastQuestion
        question = Question(number: number, id: id, user: user, since: now, reply: reply)
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: patience))) { [weak self] in
            if let self, question?.number == number { giveUp(.timeout) }
        }
        rights.async { [self] in
            let said = ReadsRight.ask(.reads, form, ReadsRight.prompt, outside.right) { queue.sync { question?.number == number } }
            queue.async { [self] in heard(said, number) }
        }
    }

    private func heard(_ said: HelperSaid?, _ number: UInt64) {
        let now = outside.now()
        questions.ended(said, now: now)
        guard let said, let asked = question, asked.number == number else { return }
        question = nil
        let (result, outcome) = turnedOn(said, asked, now)
        outside.log(.reads(.on, user: asked.user, outcome))
        asked.reply(result.rawValue)
    }

    /// The caller is there and the helper is not ending: else there were no question any more. Time and person are looked at anew.
    private func turnedOn(_ said: HelperSaid, _ asked: Question, _ now: UInt64) -> (HelperResult, HelperLogLine.Outcome) {
        switch said {
        case .no: return (.declined, .declined)
        case .notOurRule: return (.unreadable, .declined)
        case .failed(let status): return (.unreadable, .failed(status))
        case .yes:
            guard HelperQuestions.isInTime(since: asked.since, now: now, patience: patience) else { return (.timeout, .declined) }
            guard ProcessHelperClientRule.isAtScreen(asked.user, outside.userAtScreen()) else { return (.wrongUser, .declined) }
            let failure = store(.on(user: asked.user))
            return failure == 0 ? (.done, .done) : (.notStored, .failed(failure))
        }
    }

    /// For everyone who got in, also when it is on for another user: off is the safe side. An open question is given up first,
    /// even if the file then cannot be made.
    private func turnOff(_ user: uid_t, _ reply: SwitchReply) {
        giveUp(.switchedOff)
        giveUp(grants.endAll(), .switchedOff)
        disk.end(nil, .switchedOff)
        let failure = store(.off)
        outside.log(.reads(.off, user: user, failure == 0 ? .done : .failed(failure)))
        guard failure == 0 else { return reply(HelperResult.notStored.rawValue) }
        rights.async { [self] in _ = outside.right.remove(.reads) }       // left behind it opens nothing
        reply(HelperResult.done.rawValue)
    }

    /// The gate knows it at once, not after `switchAge`.
    private func store(_ setting: HelperSwitch) -> Int32 {
        let failure = outside.save(setting)
        if failure == 0 { (gate.reads, switchReadAt) = (setting, outside.now()) }
        return failure
    }

    /// macOS may still show its dialog; what is answered there counts for nothing now.
    private func giveUp(_ why: HelperResult) {
        guard let asked = question else { return }
        question = nil
        outside.log(.reads(.on, user: asked.user, .declined))
        asked.reply(why.rawValue)
    }

    // MARK: acts on programs (#3662)

    /// `call` nil: the numbers were none. The switch of the reads is no condition: each action has a yes of its own.
    func act(_ call: HelperActCall?, from id: UInt64, _ reply: @escaping Reply) {
        queue.async { [self] in
            guard let call else { return reply(HelperResult.unknownCall.rawValue, nil) }
            guard let waiting = callers[id]?.acts else { return reply(HelperResult.notConnected.rawValue, nil) }
            guard waiting < Self.mostActs else { return reply(HelperResult.busy.rawValue, nil) }
            callers[id]?.acts += 1
            running += 1
            acts.async { [self] in
                let answer = work(call, id, reply)
                queue.async { [self] in
                    callers[id]?.acts -= 1
                    running -= 1
                    if let (result, data) = answer { reply(result.rawValue, data) }
                    settle()
                }
            }
        }
    }

    private typealias Answer = (HelperResult, Data?)

    /// Before every step of every call: who sits at the screen is read anew, then the gate says who asks. Never on `queue`.
    private func step(_ id: UInt64, _ work: (HelperCaller, _ now: UInt64) -> Answer?) -> Answer? {
        queue.sync {
            seeWhoIsThere()
            let (why, caller) = gate.caller(id)
            guard let caller else { return (why, nil) }
            return work(caller, outside.now())
        }
    }

    /// On `acts`. nil: the person is asked, and `reply` is told later.
    private func work(_ call: HelperActCall, _ id: UInt64, _ reply: @escaping Reply) -> Answer? {
        var asks: HelperCaller?
        if let refused = step(id, { caller, _ in asks = caller; return nil }) { return refused }
        guard let person = asks?.user else { return (.notConnected, nil) }
        switch call {
        case .begin(let action):
            guard outside.acting.knowsParents || !action.takesPrograms else { return (.needsNewerMacOS, nil) }
            if action == .purge, purge.isTooEarly { return (.tooEarly, nil) }        // #3677: nobody is asked for nothing
            let teams = outside.acting.eyes(person).teams()
            return step(id) { caller, now in
                let (result, number) = grants.begin(kind: action.kind.rawValue, value: action.value, from: caller, now: now, teams: teams)
                guard result == .done else { return (result, nil) }
                expire(after: HelperGrants.patience)
                return (.done, HelperActAnswer.data(request: number))
            }
        case .add(let number, let ref):
            var candidate: HelperGrants.Candidate?
            let refused = step(id) { caller, now in
                let (result, found) = grants.consider(number, ref, from: caller, now: now)
                candidate = found
                return found == nil ? (result, nil) : nil
            }
            guard let candidate else { return refused }
            let judged = candidate.judged(outside.acting.eyes(person))
            return step(id) { _, now in (grants.add(candidate, judged, now: now), nil) }
        case .addJob(let number, let key):
            var act: HelperJobAct?
            let refused = step(id) { caller, now in
                let (result, found) = grants.considerJob(number, from: caller, now: now)
                act = found
                return found == nil ? (result, nil) : nil
            }
            guard let act else { return refused }
            let found = HelperJobAsk.find(key, act, outside.acting.jobs.eyes(person), digest: HelperJobKey.init(label:))
            return step(id) { caller, now in
                let result = grants.addJob(number, found, from: caller, now: now)
                guard result == .jobRefused, case .failure(let why) = found else { return (result, nil) }
                return (result, HelperActAnswer.data(why))
            }
        case .approve(let number, let form):
            return step(id) { caller, now in
                switch grants.approve(number, form, from: caller, now: now, questions: &questions) {
                case .refuse(let why): return (why, nil)
                case .ask(let text, let action, let pids):
                    approval = Approval(number: number, action: action, pids: pids, reply: reply)
                    ask(number, form, text)
                    return nil
                }
            }
        case .withdraw(let number):
            return step(id) { caller, _ in
                guard grants.has(number, from: caller) else { return (.needsApproval, nil) }
                giveUp([grants.withdraw(number, from: caller)].compactMap(\.self), .needsApproval)
                return (.done, nil)
            }
        case .perform(let number):
            var grant: HelperGrant?
            let refused = step(id) { caller, now in
                let (result, found) = grants.perform(number, from: caller, now: now)
                grant = found
                return found == nil ? (result, nil) : nil
            }
            guard let grant else { return refused }
            if case .job = grant.action { return (.done, performJob(grant, id, person)) }
            return (.done, HelperActAnswer.data(perform(grant, id, person)))
        }
    }

    /// The same right, rule and queue as the switch's question, with a name of its own.
    private func ask(_ number: UInt64, _ form: HelperForm, _ text: String) {
        rights.async { [self] in
            let said = ReadsRight.ask(.act, form, text, outside.right) { queue.sync { approval?.number == number } }
            queue.async { [self] in
                seeWhoIsThere()
                // Always told, also when nobody waits any more: only then the next question may be asked.
                guard let result = grants.answered(number, said, now: outside.now(), questions: &questions) else { return }
                giveUp([number], result)
                if result == .done { expire(after: HelperGrants.life) }
            }
        }
    }

    /// The yes is used up. One line in the log for each program, at once for one that was acted on.
    private func perform(_ grant: HelperGrant, _ id: UInt64, _ person: uid_t) -> [HelperResult] {
        guard grant.action.takesPrograms else { return [performAlone(grant, id)] }
        var acted: Set<ProcessRef> = []
        let results = grant.run(outside.acting.eyes(person), stop: { step(id) { _, _ in nil }?.0 }) { action, ref in
            let (result, errno) = grant.connection.map { outside.acting.close($0.connection, ref) } ?? outside.acting.act(action, ref)
            acted.insert(ref)
            outside.log(.action(action, pid: ref.pid, result, errno: errno))
            return result
        }
        for (ref, result) in zip(grant.programs, results) where !acted.contains(ref) {
            outside.log(.action(grant.action, pid: ref.pid, result, errno: 0))
        }
        return results
    }

    /// #3677
    private func performAlone(_ grant: HelperGrant, _ id: UInt64) -> HelperResult {
        var errno: Int32 = 0
        let result = grant.runAlone(stop: { self.step(id) { _, _ in nil }?.0 }) {
            let (result, why) = purge.run()
            errno = why
            return result
        }
        outside.log(.action(grant.action, pid: 0, result, errno: errno))
        return result
    }

    /// #3679: the same for a job. The log has the number of its process and never its label.
    private func performJob(_ grant: HelperGrant, _ id: UInt64, _ person: uid_t) -> Data {
        guard let job = grant.takeJob() else { return HelperActAnswer.data(.needsApproval, nil) }
        let done = HelperJobRun.run(job, outside.acting.jobs, person, now: outside.now) { step(id) { _, _ in nil }?.0 }
        outside.log(.action(grant.action, pid: job.pid, done.result, errno: done.errno))
        return HelperActAnswer.data(done.result, done.outcome)
    }

    /// A moment later than that: `expire` goes by the clock nobody can set, and an early look would find nothing.
    private func expire(after time: UInt64) {
        outside.acting.later(time + 100_000_000) { [weak self] in
            guard let self else { return }
            queue.async { [self] in giveUp(grants.expire(now: outside.now()), .timeout) }
        }
    }

    /// Tells the one who waits for the person, if it is one of these requests: once, whatever comes later.
    private func giveUp(_ numbers: [UInt64], _ why: HelperResult) {
        guard let asked = approval, numbers.contains(asked.number) else { return }
        approval = nil
        outside.log(.approval(asked.action, pids: asked.pids, why))
        asked.reply(why.rawValue, nil)
    }

    // MARK: the end

    /// SIGTERM: nobody new, what waits is refused, what runs may end, for `endTime` at most.
    func stop() {
        queue.async { [self] in
            guard !isEnding else { return }
            isEnding = true
            purge.stop()
            for id in Array(callers.keys) { drop(id) }
            queue.asyncAfter(deadline: .now() + endTime) { [self] in
                guard disk.user != nil || purge.isRunning else { return outside.end(.term) }
                endWithTheChild()      // #3666: its second signal comes only now
            }
            settle()
        }
    }

    /// #3677: never before the tool: nobody else would wait for it, or end it.
    private func endWithTheChild() {
        queue.asyncAfter(deadline: .now() + endTime) { [self] in
            if purge.isRunning { endWithTheChild() } else { outside.end(.term) }
        }
    }

    /// After every change of who is here and what runs.
    private func settle() {
        idle?.cancel()
        idle = nil
        guard running == 0, disk.user == nil else { return }
        // The last answer needs a moment to leave the program.
        if isEnding { return queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in outside.end(.term) } }
        guard callers.isEmpty else { return }
        let item = DispatchWorkItem { [self] in outside.end(.idle) }
        idle = item
        queue.asyncAfter(deadline: .now() + idleTime, execute: item)
    }
}
