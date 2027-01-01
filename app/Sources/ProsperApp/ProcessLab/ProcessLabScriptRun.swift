import Foundation
import LuaRuntime
import StatsCore

/// #3537: one run of a script: one runtime, one stop and one thread, none of them used again.
///
/// The runtime and `Pace` live on the script's thread only. `mail` is behind the lock; it goes to the main actor at most ten
/// times a second, and once more at the end. The thread keeps this object, never the runner.
final class ProcessLabScriptRun: @unchecked Sendable {
    struct Mail: Sendable {
        var output = ProcessLabScriptOutput()
        var isWaiting = false
        var end: End?
    }
    enum End: Sendable { case ended, stopped, failed(ProcessLabScriptFault) }

    static let pause = 0.1
    static let threadName = "process-lab-script"

    /// #3545: what the person calls the script, and the program it was started on.
    let name: String, program: ProcessIdentity?
    /// #3592: whether it may write, and what it wrote. Made with the run.
    @MainActor var way: ProcessLabScriptWay?
    /// #3593: its own results of searches. Made with the run; nil: nobody searches for scripts.
    @MainActor var search: ProcessLabScriptSearch?
    /// Seconds between the end of one question to the person and the next one.
    static let rest = 1.0

    private let stop = LuaStop()
    private let time: any ProcessLabScriptTime
    private let limits: ProcessLabScriptLimits
    private let calls: [ProcessLabScriptCall]
    private let deliver: @MainActor @Sendable (Mail) -> Void

    private let lock = NSLock()
    private var mail = Mail()
    private var isAsked = false, isOver = false
    private var lastTold = -Double.infinity
    /// Ends the wait for an answer, while there is one.
    private var letGo: (@Sendable () -> Void)?
    /// On the script's thread only: when the person was last asked.
    private var lastAsked = -Double.infinity

    init(calls: [ProcessLabScriptCall], limits: ProcessLabScriptLimits, time: any ProcessLabScriptTime, name: String = "", program: ProcessIdentity? = nil,
         deliver: @escaping @MainActor @Sendable (Mail) -> Void) {
        (self.calls, self.limits, self.time, self.name, self.program, self.deliver) = (calls, limits, time, name, program, deliver)
    }

    /// False from the moment Stop is pressed, the program goes or the script ends, and never true again: nothing is written, held
    /// or asked for this run from then on. Ask it on the main actor right before the act: Stop is pressed there.
    var mayAct: Bool { !stop.isStopped }

    func begin(_ text: String) {
        let thread = Thread { self.work(text) }
        thread.name = Self.threadName
        // The language lets 200 calls through C stand in each other (a gsub in a gsub ...): about 450 KB, and 1,100 KB in a debug
        // build. A thread has 512 KB if nobody asks for more, and there a script is told "C stack overflow" sooner (#3544).
        thread.stackSize = 8 << 20
        thread.start()
    }

    /// Any thread, any number of times.
    func halt() {
        guard mayAct else { return }
        stop.stop()
        time.wake()
        lock.withLock { letGo }?()
        // #3597: what it holds goes now, not when its thread has heard the stop.
        if Thread.isMainThread { MainActor.assumeIsolated { way?.onEnd() } } else { DispatchQueue.main.async { self.way?.onEnd() } }
        // #3593: its search is cancelled, and what it found goes.
        if Thread.isMainThread { MainActor.assumeIsolated { search?.end() } } else { DispatchQueue.main.async { self.search?.end() } }
    }

    /// #3593: what the script waits for is there. Any thread.
    func wake() { time.wake() }

    // MARK: - Waiting for the main actor (#3545), on the script's thread

    /// What `body` gives; nil: the script was stopped. A stop ends the wait at once and cancels `body`, whose answer goes nowhere then.
    /// The main actor never waits for this thread, so it may be busy for as long as it likes.
    func wait<Value: Sendable>(for body: @escaping @MainActor @Sendable () async -> Value) -> Value? {
        let answer = ProcessLabScriptWait<Value>()
        let task = Task { @MainActor in
            guard self.mayAct else { return }
            answer.give(await body())
        }
        let letGo: @Sendable () -> Void = {
            answer.leave()
            task.cancel()
        }
        lock.withLock { self.letGo = letGo }
        defer { lock.withLock { self.letGo = nil } }
        if !mayAct { letGo() }      // it came before there was anything to let go
        return answer.take()
    }

    /// The same for a question to the person, a second after the one before at the least: who answers can still press Stop.
    func waitForPerson<Value: Sendable>(_ body: @escaping @MainActor @Sendable () async -> Value) -> Value? {
        let next = lastAsked + Self.rest
        if next > time.now { time.sleep(until: next) { stop.isStopped } }
        defer { lastAsked = time.now }
        return wait(for: body)
    }

    // MARK: - The script's thread

    private func work(_ text: String) {
        let end = autoreleasepool { result(text) }     // the runtime is gone here
        stop.stop()
        lock.withLock { mail.end = end }
        time.later(0) { self.tell() }
    }

    /// What is to be done when. `rest`, `sentence` and `failure` are what the last piece left.
    private final class Pace {
        struct Task {
            var due: Double
            /// The moment its round belongs to, and the seconds between two; nil for the text itself.
            var round: Double, step: Double?
            /// #3593: it goes on when this is there, in its turn since `due`.
            var later: ProcessLabScriptCall.Later?
            var turn: Double { later.map { $0.isThere() ? due : .infinity } ?? due }
        }
        var tasks: [Int: Task] = [:]
        var last = 0
        var rest: Double?, sentence: String?, failure: ProcessLabScriptFault?
        /// #3593: what the last piece began, and what the next one may take.
        var began: ProcessLabScriptCall.Later?, came: ProcessLabScriptCall.Later?
        var hasNews: Bool { tasks.values.contains { $0.later?.isThere() == true } }
    }

    private func result(_ text: String) -> End {
        let pace = Pace()
        do {
            let lua = try LuaRuntime(maxInstructions: limits.steps, memoryLimit: limits.memory, stop: stop)
            if let zero = text.utf8.firstIndex(of: 0) {
                return .failed(.init(line: text.utf8[..<zero].count { $0 == 10 } + 1, sentence: ProcessLabScriptLines.hasZero))
            }
            try prepare(lua, pace)
            try lua.run(ProcessLabScriptLines.check(text))
            try lua.run(ProcessLabScriptLines.script(text))
            pace.tasks[0] = Pace.Task(due: time.now, round: 0, step: nil)
            return try goOn(lua, pace)
        } catch LuaRuntime.LuaError.stopped {
            return .stopped
        } catch LuaRuntime.LuaError.compile(let message) {
            return .failed(ProcessLabScriptLines.mistake(message))
        } catch LuaRuntime.LuaError.runtime(let message) {
            return .failed(ProcessLabScriptLines.fault(message, line: nil))
        } catch {
            return .failed(.init(line: nil, sentence: ProcessLabScriptLines.noMemory))
        }
    }

    private func prepare(_ lua: LuaRuntime, _ pace: Pace) throws {
        lua.register("rest") { pace.rest = ($0.numberArgument(1) ?? 0) / 1_000; return 0 }
        lua.register("task") { [time, limits] lua in
            guard pace.tasks.count < limits.tasks else { return 0 }
            pace.last += 1
            let now = time.now
            pace.tasks[pace.last] = Pace.Task(due: now, round: now, step: (lua.numberArgument(1) ?? 0) / 1_000)
            lua.push(Double(pace.last))
            return 1
        }
        lua.register("out") { self.print($0.stringArgument(1) ?? ""); return 0 }
        lua.register("fault") { lua in
            guard let sentence = pace.sentence else { return 0 }
            pace.sentence = nil
            lua.push(sentence)
            return 1
        }
        lua.register("failed") { pace.failure = ProcessLabScriptLines.fault($0.stringArgument(1), line: $0.stringArgument(2)); return 0 }
        func push(_ answer: ProcessLabScriptCall.Answer) -> Int32 {
            switch answer {
            case .values(let count): return count
            case .fault(let sentence): pace.sentence = sentence; return 0
            }
        }
        lua.register("came") { lua in
            guard let later = pace.came else { return 0 }
            pace.came = nil
            return push(later.finish(lua, self))
        }
        try lua.run(ProcessLabScriptLines.own)
        for call in calls {
            switch call.work {
            case .own: try lua.callGlobal("give", [call.name, "own"])
            case .host(let work):
                lua.register("call " + call.name) { lua in push(work(lua, self)) }
                try lua.callGlobal("give", [call.name, "host"])
            case .waiting(let begin):
                lua.register("call " + call.name) { lua in
                    switch begin(lua, self) {
                    case .later(let later): pace.began = later
                    case .fault(let sentence): pace.sentence = sentence
                    }
                    return 0
                }
                try lua.callGlobal("give", [call.name, "waiting"])
            }
        }
    }

    /// Piece after piece, the one that is due first, until nothing is left to do.
    private func goOn(_ lua: LuaRuntime, _ pace: Pace) throws -> End {
        let isOver = { [stop] in stop.isStopped || pace.hasNews }
        // Each is asked once whether what it waits for is there: that can come between two looks.
        while let (turn, id, task) = pace.tasks.map({ ($0.value.turn, $0.key, $0.value) }).min(by: { ($0.0, $0.1) < ($1.0, $1.1) }) {
            if turn > time.now {
                show(isWaiting: true)
                if turn == .infinity { time.sleep(unless: isOver) } else { time.sleep(until: turn, unless: isOver) }
                if stop.isStopped { return .stopped }
                if pace.hasNews { continue }    // the first in turn may be another one now
            }
            show(isWaiting: false)
            (pace.rest, pace.began, pace.came) = (nil, nil, task.later)
            pace.tasks[id]?.later = nil
            let answer: String?
            do {
                answer = try lua.callGlobal("go", ["\(id)"], limit: task.step == nil ? nil : limits.round)
            } catch LuaRuntime.LuaError.timeLimit {
                return .failed(.init(line: line(lua, id), sentence: ProcessLabScriptLines.roundTooLong))
            } catch LuaRuntime.LuaError.runtime("execution budget exceeded") {
                return .failed(.init(line: line(lua, id), sentence: ProcessLabScriptLines.tooManySteps))
            }
            if let failure = pace.failure { return .failed(failure) }
            if answer == "over" {
                pace.tasks[id] = nil
            } else if let later = pace.began {
                pace.tasks[id]?.later = later
                pace.tasks[id]?.due = time.now
            } else if let rest = pace.rest {
                pace.tasks[id]?.due = time.now + rest
            } else if let step = task.step {
                // The rounds it was too late for are left out.
                let next = task.round + (max(0, ((time.now - task.round) / step).rounded(.down)) + 1) * step
                pace.tasks[id]?.round = next
                pace.tasks[id]?.due = next
            }
        }
        return .ended
    }

    private func line(_ lua: LuaRuntime, _ id: Int) -> Int? {
        ProcessLabScriptLines.fault("", line: (try? lua.callGlobal("where", ["\(id)"])) ?? nil).line
    }

    // MARK: - To the main actor

    private func print(_ text: String) {
        var new = ProcessLabScriptOutput()   // made before the lock, which the main actor takes too
        new.add(text: text, ProcessLabScriptLines.plain)
        change { $0.output.add(new); return true }
    }

    private func show(isWaiting: Bool) {
        change { mail in
            defer { mail.isWaiting = isWaiting }
            return mail.isWaiting != isWaiting
        }
    }

    /// `body`: whether there is something to tell.
    private func change(_ body: (inout Mail) -> Bool) {
        let delay: Double? = lock.withLock {
            guard body(&mail), !isAsked else { return nil }
            isAsked = true
            return max(0, lastTold + Self.pause - time.now)
        }
        if let delay { time.later(delay) { self.tell() } }
    }

    /// Everything that came since the last time, in one piece; nothing after the end.
    @MainActor private func tell() {
        let news: Mail? = lock.withLock {
            guard !isOver else { return nil }
            defer { mail.output = ProcessLabScriptOutput() }
            (isAsked, isOver, lastTold) = (false, mail.end != nil, time.now)
            return mail
        }
        guard let news else { return }
        if news.end != nil { way?.onEnd() }
        if news.end != nil { search?.end() }
        deliver(news)
    }
}
