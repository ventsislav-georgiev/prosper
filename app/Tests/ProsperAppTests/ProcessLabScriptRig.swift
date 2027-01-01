import Combine
import Foundation
@testable import LuaRuntime
@testable import ProsperApp
import XCTest

/// #3537: a clock made by hand. It moves only when a script sleeps (at once to the end of the sleep, or not at all when `holds`)
/// or calls `pass`. What is to come `later` comes when the clock gets there, on the main actor.
final class ScriptHandTime: ProcessLabScriptTime, @unchecked Sendable {
    private let lock = NSCondition()
    private let holds: Bool
    private var clock = 1_000.0
    private var coming: [(at: Double, body: @MainActor @Sendable () -> Void)] = []
    private var sleeps: [Int] = []

    init(holds: Bool = false) { self.holds = holds }

    var now: Double { lock.withLock { clock } }
    /// Milliseconds since the beginning, and of each sleep.
    var passed: Int { Int(((now - 1_000) * 1_000).rounded()) }
    var slept: [Int] { lock.withLock { sleeps } }

    func pass(_ seconds: Double) { move(to: now + seconds) }

    private func move(to moment: Double, all: Bool = false) {
        let due: [@MainActor @Sendable () -> Void] = lock.withLock {
            clock = max(clock, moment)
            let due = coming.filter { all || $0.at <= clock }.map(\.body)
            coming.removeAll { all || $0.at <= clock }
            return due
        }
        for body in due { DispatchQueue.main.sync { MainActor.assumeIsolated { body() } } }
    }

    func sleep(until moment: Double, unless isOver: () -> Bool) {
        lock.withLock { sleeps.append(Int(((moment - clock) * 1_000).rounded())) }
        guard holds else { return move(to: moment) }
        move(to: now, all: true)
        lock.withLock { while !isOver() { lock.wait() } }
    }

    /// The clock stands still meanwhile.
    func sleep(unless isOver: () -> Bool) {
        move(to: now, all: true)
        lock.withLock { while !isOver() { lock.wait() } }
    }

    func wake() { lock.withLock { lock.broadcast() } }

    func later(_ seconds: Double, _ body: @escaping @MainActor @Sendable () -> Void) {
        if seconds > 0 { return lock.withLock { coming.append((clock + seconds, body)) } }
        DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
    }
}

/// What the calls of a test saw, from the script's thread.
final class ScriptSeen: @unchecked Sendable {
    private struct Weak { weak var it: AnyObject? }
    private let lock = NSLock()
    private var texts: [String] = []
    private var things: [Weak] = []
    private var runs: [ProcessLabScriptRun] = []

    func note(_ text: String) { lock.withLock { texts.append(text) } }
    func see(_ thing: AnyObject) { lock.withLock { things.append(Weak(it: thing)) } }
    func keep(_ run: ProcessLabScriptRun) { lock.withLock { runs.append(run) } }
    var notes: [String] { lock.withLock { texts } }
    var seen: Int { lock.withLock { things.count } }
    var alive: Int { lock.withLock { things.count { $0.it != nil } } }
    var kept: [ProcessLabScriptRun] { lock.withLock { runs } }
}

/// One runner with calls for tests: note(text), pass(ms) of the clock, late(s) of the runtime's own clock, at() the time in ms,
/// bad() a fault, press() Stop, gone() the end of the program, turn() lets the main actor do what waits there, keep() the run itself, meet() the thread and the runtime.
@MainActor
final class ScriptRig {
    let runner: ProcessLabScriptRunner, time: ScriptHandTime, seen = ScriptSeen()
    private(set) var states: [ProcessLabScriptState] = []
    private(set) var tellings = 0
    private var listening: AnyCancellable?

    /// A round may last an hour here, so that a slow machine turns no row red; the row of that limit sets it back.
    init(holds: Bool = false, limits: ProcessLabScriptLimits = .init(round: .seconds(3_600)), places: ProcessLabScriptPlaces? = nil) {
        final class Hand: @unchecked Sendable { weak var runner: ProcessLabScriptRunner? }   // set once, before any start
        let time = ScriptHandTime(holds: holds), seen = self.seen, hand = Hand()
        func call(_ name: String, _ body: @escaping @Sendable (LuaRuntime, ProcessLabScriptRun) -> ProcessLabScriptCall.Answer) -> ProcessLabScriptCall {
            ProcessLabScriptCall(name: name, help: "", example: "", work: .host(body))
        }
        let more = [
            call("note") { lua, _ in seen.note(lua.stringArgument(1) ?? "none"); return .values(0) },
            call("pass") { lua, _ in time.pass((lua.numberArgument(1) ?? 0) / 1_000); return .values(0) },
            call("late") { lua, _ in lua.advanceClock(seconds: UInt32(clamping: lua.integerArgument(1) ?? 0)); return .values(0) },
            call("at") { lua, _ in lua.push(Int64(time.passed)); lua.push("ms"); return .values(2) },
            call("bad") { _, _ in .fault("Cannot read 0x10: nothing is there.") },
            call("press") { _, run in
                DispatchQueue.main.sync { MainActor.assumeIsolated { hand.runner?.stop() } }
                seen.note("mayAct \(run.mayAct)")
                return .values(0)
            },
            call("gone") { _, _ in DispatchQueue.main.sync { MainActor.assumeIsolated { hand.runner?.programEnded() } }; return .values(0) },
            call("turn") { _, _ in DispatchQueue.main.sync {}; return .values(0) },
            call("keep") { _, run in seen.keep(run); return .values(0) },
            call("meet") { lua, _ in seen.see(lua); seen.see(Thread.current); return .values(0) },
        ]
        self.time = time
        runner = ProcessLabScriptRunner(calls: ProcessLabScriptCall.basic + more, limits: limits, places: places ?? ProcessLabScriptPlaces()) { time }
        hand.runner = runner
        listening = runner.objectWillChange.sink { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tellings += 1
                if self.states.last != self.runner.state { self.states.append(self.runner.state) }
            }
        }
    }

    var lines: [String] { Array(runner.output.lines) }
    /// Every state so far, in order.
    var way: [ProcessLabScriptState] { states.last == runner.state ? states : states + [runner.state] }

    /// Runs `text` to its end.
    func play(_ text: String, file: StaticString = #filePath, line: UInt = #line) async {
        XCTAssertNil(runner.start(text), file: file, line: line)
        await until("the end", file: file, line: line) { !self.runner.state.isActive }
    }

    /// The fault as "line: sentence".
    var fault: String {
        guard case .failed(let fault) = runner.state else { return "no fault" }
        return "\(fault.line.map { "\($0)" } ?? "-"): \(fault.sentence)"
    }
}

/// Waits for a word of another thread; the minute is for one that never comes.
@MainActor
func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isThere: @MainActor () -> Bool) async {
    let end = ContinuousClock.now + .seconds(60)
    while !isThere() {
        guard ContinuousClock.now < end else { return XCTFail("never: \(what)", file: file, line: line) }
        try? await Task.sleep(for: .milliseconds(1))
    }
}
