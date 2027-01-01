import Foundation
@testable import ProcessHelperAppSide
@testable import ProcessHelperCore
@testable import ProcessHelperService
import XCTest

/// #3667: one action on programs, asked by the app. The helper, macOS' reference and every program are made up: nothing is signalled,
/// no dialog appears.
@MainActor
final class HelperActingTests: XCTestCase {
    private enum Step: String, CaseIterable { case info, begin, add, approve, perform }

    /// Answers `done` at once where nothing else is set. Everything only under the lock. ProcessOthersEndTests has it too.
    final class Wire: @unchecked Sendable {
        enum How { case say(HelperResult), raw(Int32, Data?), hold, lose, twice }

        let flag: ProcessHelperFlag
        private let lock = NSLock()
        private var _how: [String: [How]] = [:], _sent: [String] = [], _held: [String: @Sendable () -> Void] = [:], _lost: (@Sendable () -> Void)?
        private var _groups: UInt32 = 3, _results: [HelperResult]?, _added = 0
        private var _permits = 0, _freed: [UInt64] = [], _hasPermit = true, _made = 0, _closed = 0
        @MainActor init() { flag = raisedHelperFlag() }

        /// For the next call of that name only.
        func next(_ name: String, _ how: How) { lock.withLock { _how[name, default: []].append(how) } }
        func set(groups: UInt32) { lock.withLock { _groups = groups } }
        func set(results: [HelperResult]?) { lock.withLock { _results = results } }
        func noPermits() { lock.withLock { _hasPermit = false } }
        var sent: [String] { lock.withLock { _sent } }
        func times(_ name: String) -> Int { sent.filter { $0.hasPrefix(name) }.count }
        var permits: Int { lock.withLock { _permits } }
        var freed: [UInt64] { lock.withLock { _freed } }
        var made: Int { lock.withLock { _made } }
        var closed: Int { lock.withLock { _closed } }
        /// The held call gets its `done`. It stays held, so it can come twice.
        func answer(_ name: String) { lock.withLock { _held[name] }?() }

        private func take(_ name: String, _ line: String, _ reply: @escaping @Sendable (Int32, Data?) -> Void, _ done: @escaping @Sendable () -> Void) {
            let (how, lost) = lock.withLock { () -> (How?, (@Sendable () -> Void)?) in
                _sent.append(line)
                let how = _how[name].flatMap { $0.isEmpty ? nil : $0.first }
                if how != nil { _how[name]?.removeFirst() }
                if case .hold? = how { _held[name] = done }
                return (how, _lost)
            }
            switch how {
            case nil: done()
            case .say(let result): reply(result.rawValue, nil)
            case .raw(let number, let data): reply(number, data)
            case .hold: break
            case .lose: lost?()
            case .twice: done(); done()
            }
        }

        private func data(_ call: HelperActCall) -> Data? {
            lock.withLock {
                switch call {
                case .begin: _added = 0; return HelperActAnswer.data(request: 7)
                case .add: _added += 1; return nil
                case .perform: return HelperActAnswer.data(_results ?? Array(repeating: .done, count: _added))
                case .approve, .withdraw, .addJob: return nil
                }
            }
        }

        func client(limit: Double = 60, idle: Double = 60, personLimit: Double = 60, performLimit: Double = 60,
                    system: OperatingSystemVersion = .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)) -> ProcessHelperClient {
            ProcessHelperClient(flag, limit: limit, pause: 0, idle: idle, personLimit: personLimit, performLimit: performLimit, system: system, permit: {
                self.lock.withLock { () -> HelperPermit? in
                    guard self._hasPermit else { return nil }
                    self._permits += 1
                    let number = UInt64(self._permits)
                    return HelperPermit(form: HelperForm(number, 0, 0, 0), free: { self.lock.withLock { self._freed.append(number) } })
                }
            }, connect: { lost in
                self.lock.withLock { self._made += 1; self._lost = lost }
                return HelperLine(send: { _, reply in
                    self.take("read", "read", reply) { reply(HelperResult.switchedOff.rawValue, nil) }
                }, info: { reply in
                    let groups = self.lock.withLock { self._groups }
                    self.take("info", "info", { _, _ in }) { reply(3, groups) }
                }, setReads: { _, _, _ in }, act: { call, reply in
                    let line = switch call {
                    case .begin(let action): "begin \(action)"
                    case .add(let number, let ref): "add \(number) \(ref.pid) \(ref.uniqueID) \(ref.pidVersion)"
                    case .approve(let number, let form): "approve \(number) \(form.first)"
                    case .perform(let number): "perform \(number)"
                    case .withdraw(let number): "withdraw \(number)"
                    case .addJob(let number, let key): "addJob \(number) \(key == HelperJobKey(label: "com.example.agent"))"
                    }
                    let data = self.data(call)
                    self.take("\(call.name)", line, reply) { reply(HelperResult.done.rawValue, data) }
                }, close: { self.lock.withLock { self._closed += 1 } })
            })
        }
    }

    private static func programs(_ count: Int) -> [HelperActProgram] {
        (0..<count).map { HelperActProgram(pid: Int32(100 + $0), uniqueID: UInt64(1_000 + $0), pidVersion: 3, name: "api \($0)") }
    }
    private func run(_ client: ProcessHelperClient, _ count: Int = 2, _ action: HelperAction = .end) -> HelperActRun {
        HelperActRun(client, action, Self.programs(count))
    }
    /// The call has been sent and waits.
    private func held(_ wire: Wire, _ step: Step, line: UInt = #line) async { await eventually("\(step) is sent", line: line) { wire.times(step.rawValue) == 1 } }

    /// The place is free again: a run of its own goes through.
    private func isFree(_ client: ProcessHelperClient, _ what: String, line: UInt = #line) async {
        let outcome = await run(client, 1).start()
        XCTAssertEqual(outcome, .results([HelperActDone(program: Self.programs(1)[0], what: .done)]), what, line: line)
    }

    // MARK: the way through

    func testOnePasswordForAllPrograms() async {
        let wire = Wire(), client = wire.client(), programs = Self.programs(3)
        wire.set(results: [.gone, .done, .protectedByMacOS])
        let run = HelperActRun(client, .priority(5), programs), outcome = await run.start()
        XCTAssertEqual(wire.sent, ["info", "begin priority(5)", "add 7 100 1000 3", "add 7 101 1001 3", "add 7 102 1002 3", "approve 7 1", "perform 7"])
        XCTAssertEqual(outcome, .results(zip(programs, [.gone, .done, .protectedByMacOS]).map { HelperActDone(program: $0, what: $1) }), "in the order given")
        XCTAssertTrue(outcome.sentence == nil)
        XCTAssertEqual([wire.permits, wire.made], [1, 1])
        XCTAssertEqual(wire.freed, [1])
        let again = await run.start(), more = await run.askAgain()
        XCTAssertEqual(again, .nothing(.anotherRun))
        XCTAssertEqual(more, .nothing(.helper(.needsApproval)))
        run.giveUp()
        XCTAssertEqual(wire.times("perform"), 1)
        XCTAssertEqual(wire.times("begin"), 1, "a run is used once")
    }

    /// #3677: the one kind without a program: no add, and one result for all of it.
    func testTheKindWithoutAProgram() async {
        let wire = Wire(), client = wire.client()
        for result in HelperResult.allCases {
            wire.set(results: [result])
            let outcome = await HelperActRun(client, .purge, []).start()
            XCTAssertEqual(outcome, .alone(result))
            XCTAssertEqual(outcome.sentence == nil, result == .done || result == .declined, "\(result)")
        }
        XCTAssertEqual(Array(wire.sent.prefix(4)), ["info", "begin purge", "approve 7 1", "perform 7"])
        XCTAssertEqual(wire.times("add"), 0)
        for results in [[], [.done, .done]] as [[HelperResult]] {
            wire.set(results: results)
            let outcome = await HelperActRun(client, .purge, []).start()
            XCTAssertEqual(outcome, .notKnown, "\(results)")
        }
        let none = await HelperActRun(client, .end, []).start()
        XCTAssertEqual(none, .nothing(.noProgram), "every other kind needs one")
        wire.next("begin", .say(.tooEarly))
        let early = await HelperActRun(client, .purge, []).start()
        XCTAssertEqual(early.sentence, "This was done a moment ago, so nothing was done now. Try again in half a minute.")
        wire.set(results: [.done])
        await isFree(client, "after all of them")
    }

    /// The helper ends its tool after 22 s at the latest, and is waited for longer.
    func testTheAnswerIsWaitedForLongerThanTheToolMayTake() {
        XCTAssertGreaterThan(ProcessHelperClient.usualPerformLimit, Double(PurgeRun.limit + PurgeRun.grace) / 1e9 + 5)
    }

    func testHowManyAtOnce() async {
        XCTAssertEqual(HelperActRun.mostPrograms, 8)
        let wire = Wire(), client = wire.client()
        let nine = await run(client, 9).start(), none = await run(client, 0).start()
        XCTAssertEqual(nine, .nothing(.tooMany(9)))
        XCTAssertEqual(nine.sentence, "9 programs are too many at once, so nothing was done. Choose 8 at most.")
        XCTAssertEqual(none, .nothing(.noProgram))
        let odd = await run(client, 1, .priority(21)).start(), below = await run(client, 1, .priority(-1)).start()
        XCTAssertEqual([odd, below], [.nothing(.helper(.unknownCall)), .nothing(.helper(.unknownCall))], "not brought into the limits")
        XCTAssertEqual(wire.sent, [])
        XCTAssertEqual(wire.made, 0)
        let eight = await run(client, 8).start()
        XCTAssertEqual(eight, .results(Self.programs(8).map { HelperActDone(program: $0, what: .done) }))
        XCTAssertEqual(wire.times("add"), 8)
    }

    func testAnOlderHelperIsAskedNothing() async {
        let wire = Wire(), client = wire.client()
        wire.set(groups: 1)
        let outcome = await run(client).start()
        XCTAssertEqual(outcome, .nothing(.tooOld))
        XCTAssertEqual(outcome.sentence, "The helper that runs is of an older Prosper, so nothing was done. Turn it on again, then try again.")
        XCTAssertEqual(wire.sent, ["info"])
        wire.set(groups: 2)
        await isFree(client, "the bit of the group alone counts")
    }

    // MARK: every answer at every step

    func testEveryRefusalAtEveryStep() async {
        let ofAProgram: Set<HelperResult> = [.gone, .unreadable, .notAllowed, .protectedProgram, .protectedByMacOS, .usedByAnother]
        for step in [Step.begin, .add, .approve, .perform] {
            for result in HelperResult.allCases where result != .done && !(step == .approve && result == .busy) {
                let wire = Wire(), client = wire.client(), what = "\(step) \(result)"
                if step == .add { wire.next("add", .twice) }       // the second program is the one refused
                wire.next(step.rawValue, .say(result))
                let outcome = await run(client).start()
                let isNamed = step == .add && ofAProgram.contains(result)
                XCTAssertEqual(outcome, .nothing(isNamed ? .program(Self.programs(2)[1], result) : .helper(result)), what)
                XCTAssertEqual(wire.times("approve"), step == .begin || step == .add ? 0 : 1, what)
                XCTAssertEqual(wire.times("perform"), step == .perform ? 1 : 0, what)
                XCTAssertEqual(wire.freed.count, wire.permits, what)
                XCTAssertEqual(outcome.sentence == nil, result == .declined, what)
                if let sentence = outcome.sentence { XCTAssertTrue(sentence.localizedCaseInsensitiveContains("nothing was done"), what + sentence) }
                await isFree(client, what)
            }
        }
    }

    func testTheWordsOfARefusal() {
        func said(_ result: HelperResult) -> String? { HelperActOutcome.nothing(.helper(result)).sentence }
        XCTAssertTrue(said(.declined) == nil, "the person knows")
        XCTAssertEqual(said(.needsNewerMacOS), "This needs macOS 15.4 or later. Nothing was done.")
        XCTAssertEqual(said(.timeout), "Nobody answered macOS in time, so nothing was done. Try again.")
        XCTAssertEqual(said(.busy), "Another question is open, or three were declined in a row. Nothing was done. Try again in a minute.")
        XCTAssertEqual(HelperActOutcome.busy.sentence, said(.busy))
        XCTAssertEqual(HelperActOutcome.nothing(.anotherRun).sentence, said(.busy))
        for result in [HelperResult.switchedOff, .notConnected, .wrongUser, .needsApproval] {
            XCTAssertEqual(said(result), "The request ended before it was used, so nothing was done. Ask again.", "\(result)")
        }
        XCTAssertEqual(said(.tooMany)?.contains("8 at most"), true)
        XCTAssertTrue(HelperActOutcome.nothing(.givenUp).sentence == nil)
        XCTAssertEqual(HelperActOutcome.notKnown.sentence, "The helper gave no answer, so it is not known what was done. Look at the list again.")

        let one = Self.programs(1)[0], known = HelperActProgram(pid: 5, uniqueID: 1, pidVersion: 1, name: "db", whyNot: "It keeps passwords.")
        func said(_ program: HelperActProgram, _ result: HelperResult) -> String? { HelperActOutcome.nothing(.program(program, result)).sentence }
        XCTAssertEqual(said(one, .gone), "\u{2068}api 0\u{2069} (100) has ended or is another program now. Nothing was done. Try again without it.")
        XCTAssertEqual(said(one, .unreadable), "\u{2068}api 0\u{2069} (100) could not be checked. Nothing was done. Try again without it.")
        XCTAssertEqual(said(one, .usedByAnother), "\u{2068}api 0\u{2069} (100) was not the last program to use this connection. Nothing was done. Try again without it.")
        XCTAssertEqual(said(one, .protectedByMacOS), "macOS does not allow it for \u{2068}api 0\u{2069} (100). Nothing was done. Try again without it.")
        XCTAssertEqual(said(one, .notAllowed)?.hasPrefix("\u{2068}api 0\u{2069} (100): Prosper leaves it alone: "), true)
        XCTAssertEqual(said(known, .notAllowed), "\u{2068}db\u{2069} (5): It keeps passwords. Nothing was done. Try again without it.")
    }

    func testEveryResultOfAProgram() async {
        let wire = Wire(), client = wire.client()
        let want: [HelperResult: HelperActDone.What] = [
            .done: .done, .gone: .gone, .protectedByMacOS: .protectedByMacOS, .notAllowed: .notAllowed, .protectedProgram: .notAllowed, .unreadable: .unreadable,
            .switchedOff: .leftOut, .notConnected: .leftOut, .wrongUser: .leftOut, .needsApproval: .leftOut, .stillThere: .stillThere]
        for result in HelperResult.allCases {
            wire.set(results: [result])
            let outcome = await run(client, 1).start()
            XCTAssertEqual(outcome, .results([HelperActDone(program: Self.programs(1)[0], what: want[result] ?? .notKnown)]), "\(result)")
        }
    }

    /// #3678
    func testOneConnectionOfOneProgram() async {
        let wire = Wire(), client = wire.client()
        let two = await run(client, 2, .close(7)).start()
        XCTAssertEqual(two, .nothing(.tooMany(2)))
        XCTAssertEqual(wire.sent, [])
    }

    func testTheWordsOfAResult() {
        func said(_ what: HelperActDone.What, _ action: HelperAction = .end, _ name: String = "api") -> String {
            HelperActDone(program: HelperActProgram(pid: 100, uniqueID: 1, pidVersion: 1, name: name), what: what).sentence(action)
        }
        XCTAssertEqual(said(.done), "\u{2068}api\u{2069} (100) was asked to end.", "not that it has ended")
        XCTAssertEqual(said(.done, .forceEnd), "\u{2068}api\u{2069} (100) was told to end at once.")
        XCTAssertEqual(said(.done, .priority(7)), "\u{2068}api\u{2069} (100) was set to priority 7.")
        XCTAssertEqual(said(.done, .background(true)), "\u{2068}api\u{2069} (100) was set to run slower, in the background.")
        XCTAssertEqual(said(.done, .background(false)), "\u{2068}api\u{2069} (100) was set to run at normal speed again.")
        XCTAssertEqual(said(.gone), "\u{2068}api\u{2069} (100) was left alone: it has ended or is another program now.")
        XCTAssertEqual(said(.protectedByMacOS), "\u{2068}api\u{2069} (100) was left alone: macOS does not allow it.")
        XCTAssertEqual(said(.unreadable), "\u{2068}api\u{2069} (100) was left alone: it could not be checked. Try again.")
        XCTAssertEqual(said(.leftOut), "\u{2068}api\u{2069} (100) was left alone: the request ended before its turn. Ask again.")
        XCTAssertEqual(said(.notKnown), "It is not known what was done to \u{2068}api\u{2069} (100). Look at the list again.")
        XCTAssertTrue(said(.notAllowed).hasPrefix("\u{2068}api\u{2069} (100) was left alone. Prosper leaves it alone: "))

        XCTAssertEqual(said(.done, .end, "a\u{202E}b\n\u{7}c\u{200B}"), "\u{2068}abc\u{2069} (100) was asked to end.", "no sign turns, breaks or hides the line")
        XCTAssertEqual(said(.done, .end, "\u{202E}\n"), "process 100 was asked to end.")
        XCTAssertEqual(said(.done, .end, String(repeating: "x", count: 500)), "\u{2068}" + String(repeating: "x", count: 39) + "…\u{2069} (100) was asked to end.")
        XCTAssertEqual(said(.done, .end, "a/b.app"), "\u{2068}a/b.app\u{2069} (100) was asked to end.", "a name, not a path")
    }

    // MARK: a job of the whole Mac (#3679)

    private func job(_ client: ProcessHelperClient, _ what: HelperActJob.What = .restart) -> HelperActRun { HelperActRun(client, HelperActJob(label: "com.example.agent", what: what)) }

    func testOneJobAndNoProgram() async {
        let wire = Wire(), client = wire.client()
        wire.next("perform", .raw(0, HelperActAnswer.data(.done, .startsAgain)))
        let outcome = await job(client).start()
        XCTAssertEqual(wire.sent, ["info", "begin job(ProcessHelperCore.HelperJobAct.restart)", "addJob 7 true", "approve 7 1", "perform 7"])
        XCTAssertEqual(outcome, .job(HelperActJobDone(result: .done, outcome: .startsAgain)))
        XCTAssertTrue(outcome.sentence == nil)
        await isFree(client, "over")

        wire.next("perform", .raw(0, HelperActAnswer.data([.done])))
        let odd = await job(client).start()
        XCTAssertEqual(odd, .notKnown, "the answer for a program is none for a job")
    }

    func testAJobThatIsLeftAlone() async {
        let wire = Wire(), client = wire.client()
        wire.next("addJob", .raw(HelperResult.jobRefused.rawValue, HelperActAnswer.data(.system)))
        let outcome = await job(client).start()
        XCTAssertEqual(outcome, .nothing(.job(.system)))
        XCTAssertEqual(outcome.sentence, "This job is a part of macOS, so Prosper leaves it alone. Nothing was done.")
        XCTAssertEqual(wire.times("approve"), 0)
        wire.next("addJob", .raw(HelperResult.jobRefused.rawValue, Data([1])))
        let bare = await job(client).start()
        XCTAssertEqual(bare, .nothing(.job(nil)))
        XCTAssertEqual(bare.sentence, "The helper leaves this job alone. Nothing was done.")
        wire.next("approve", .say(.declined))
        let no = await job(client).start()
        XCTAssertEqual(no, .nothing(.helper(.declined)))
        XCTAssertTrue(no.sentence == nil)
        wire.next("perform", .lose)
        let lost = await job(client).start()
        XCTAssertEqual(lost, .notKnown)
        await isFree(client, "over")
    }

    /// The helper looks for a minute at most; before that the app must not hang up.
    func testAJobHasMoreTime() async {
        let wire = Wire(), client = wire.client(performLimit: 0.05)
        wire.next("perform", .hold)
        let run = job(client), waiting = Task { await run.start() }
        await held(wire, .perform)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(wire.closed, 0)
        client.end()
        let outcome = await waiting.value
        XCTAssertEqual(outcome, .notKnown)
        // 60 s and 5 more for a job whose file says so, and the looks before: two files and a process, 3 s each, and the sessions.
        XCTAssertGreaterThan(ProcessHelperClient.jobLimit, 65 + 15 + 9)
    }

    func testTheWordsForAJob() {
        func said(_ outcome: HelperJobOutcome?, _ what: HelperActJob.What, _ result: HelperResult = .done) -> String? { HelperActJobDone(result: result, outcome: outcome).sentence(what) }
        let reached: [(HelperJobOutcome, HelperActJob.What)] = [(.runs, .start), (.anotherProcess, .restart), (.loaded, .stop), (.notLoaded, .stop), (.runs, .load), (.notLoaded, .unload), (.isOn, .switchOn), (.isOff, .switchOff)]
        for what in HelperActJob.What.allCases {
            for outcome in HelperJobOutcome.allCases { XCTAssertEqual(said(outcome, what) == nil, reached.contains { $0.0 == outcome && $0.1 == what }, "\(outcome) \(what)") }
            XCTAssertEqual(said(.notKnownYet, what), "it is not known yet what became of it. Look at the list again in a moment.")
            XCTAssertEqual(said(nil, what), said(.notKnownYet, what))
            XCTAssertEqual(said(nil, what, .gone), "it was left alone: it is not as it was when you were asked. Look at the list and try again.")
            XCTAssertEqual(what.act, HelperJobAct.allCases[HelperActJob.What.allCases.firstIndex(of: what)!])
        }
        XCTAssertEqual(said(.startsAgain, .stop), "it ended, and macOS starts it again by itself.")
        XCTAssertEqual(said(.loaded, .restart), "it ended and does not run again.")
        for result in HelperResult.allCases where result != .done { XCTAssertTrue(said(nil, .stop, result) != nil, "\(result)") }
    }

    // MARK: no answer

    /// Before perform nothing can have happened; after it nobody knows.
    private func without(_ step: Step) -> HelperActOutcome { step == .perform ? .notKnown : .nothing(.noHelper) }

    func testTheConnectionIsLostAtEachStep() async {
        for step in Step.allCases {
            let wire = Wire(), client = wire.client(), what = "\(step)"
            wire.next(step.rawValue, .lose)
            let outcome = await run(client).start()
            XCTAssertEqual(outcome, without(step), what)
            XCTAssertEqual(wire.times("perform"), step == .perform ? 1 : 0, "never sent a second time: \(what)")
            XCTAssertEqual(wire.times("info"), 1, "the run ends: \(what)")
            XCTAssertEqual(wire.freed.count, wire.permits, what)
            await isFree(client, what)
        }
    }

    /// The step that waits has a short limit, and a late answer changes nothing.
    func testEachStepHasItsLimit() async {
        XCTAssertEqual(ProcessHelperClient.usualLimit, 5)
        XCTAssertEqual(ProcessHelperClient.usualPersonLimit, 130)
        XCTAssertEqual(ProcessHelperClient.usualPerformLimit, 30)
        for step in Step.allCases {
            let wire = Wire(), what = "\(step)"
            let client = switch step {
            case .info, .begin, .add: wire.client(limit: 0.5)
            case .approve: wire.client(personLimit: 0.05)
            case .perform: wire.client(performLimit: 0.05)
            }
            wire.next(step.rawValue, .hold)
            let outcome = await run(client).start()
            XCTAssertEqual(outcome, without(step), what)
            XCTAssertEqual(wire.closed, 1, "so the helper begins nothing more: \(what)")
            XCTAssertEqual(wire.times("perform"), step == .perform ? 1 : 0, what)
            wire.answer(step.rawValue)
            XCTAssertEqual(wire.freed.count, wire.permits, what)
            XCTAssertEqual(wire.times("perform"), step == .perform ? 1 : 0, "a late answer starts nothing: \(what)")
        }
    }

    func testAnAnswerThatComesTwice() async {
        let wire = Wire(), client = wire.client()
        for step in Step.allCases { wire.next(step.rawValue, .twice) }
        let outcome = await run(client, 1).start()
        XCTAssertEqual(outcome, .results([HelperActDone(program: Self.programs(1)[0], what: .done)]))
        XCTAssertEqual(wire.sent, ["info", "begin end", "add 7 100 1000 3", "approve 7 1", "perform 7"])
        XCTAssertEqual(wire.freed, [1])
    }

    func testAnAnswerThatIsNone() async {
        let one = HelperActAnswer.data([.done]), number = HelperActAnswer.data(request: 7)
        for (step, raw, data) in [(Step.begin, Int32(0), nil), (.begin, 0, Data([1, 2])), (.begin, 0, one), (.begin, 99, number), (.add, 99, nil), (.approve, -1, nil),
                                  (.perform, 0, nil), (.perform, 0, Data([9])), (.perform, 0, one), (.perform, 0, number), (.perform, 99, one)] as [(Step, Int32, Data?)] {
            let wire = Wire(), client = wire.client(), what = "\(step) \(raw) \(data?.count ?? 0)"
            wire.next(step.rawValue, .raw(raw, data))
            let outcome = await run(client).start()
            XCTAssertEqual(outcome, without(step), what)
            XCTAssertEqual(wire.times("perform"), step == .perform ? 1 : 0, what)
            await isFree(client, what)
            XCTAssertEqual(wire.times("withdraw"), step == .add || step == .approve ? 1 : 0, "the helper may still have the request: \(what)")
        }
    }

    func testWithoutAReferenceNobodyIsAsked() async {
        let wire = Wire(), client = wire.client()
        wire.noPermits()
        let outcome = await run(client).start()
        XCTAssertEqual(outcome, .nothing(.noHelper))
        await eventually("it is withdrawn") { wire.times("withdraw") == 1 }
        XCTAssertEqual(wire.times("approve"), 0)
    }

    // MARK: given up

    func testGivenUpBeforeItBegins() async {
        let wire = Wire(), client = wire.client(), run = run(client)
        run.giveUp()
        let outcome = await run.start()
        XCTAssertEqual(outcome, .nothing(.givenUp))
        XCTAssertEqual(wire.sent, [])
        let other = self.run(client), task = Task { () -> HelperActOutcome in
            while !Task.isCancelled { await Task.yield() }
            return await other.start()
        }
        task.cancel()
        let second = await task.value
        XCTAssertEqual(second, .nothing(.givenUp))
        XCTAssertEqual(wire.sent, [])
    }

    /// By the sheet and by the task. What the helper has is withdrawn while the step still waits, and nothing more is sent.
    func testGivenUpDuringEachStep() async {
        for step in [Step.info, .begin, .add, .approve] {
            for byTask in [false, true] {
                let wire = Wire(), client = wire.client(), run = run(client), what = "\(step) \(byTask)"
                wire.next(step.rawValue, .hold)
                let task = Task { await run.start() }
                await held(wire, step)
                if byTask { task.cancel() } else { run.giveUp() }
                if step == .add || step == .approve { await eventually("withdrawn: \(what)") { wire.times("withdraw 7") == 1 } }
                wire.answer(step.rawValue)
                let outcome = await task.value
                XCTAssertEqual(outcome, .nothing(.givenUp), what)
                XCTAssertTrue(outcome.sentence == nil, what)
                run.giveUp()
                await isFree(client, what)
                XCTAssertEqual(wire.times("withdraw"), step == .info ? 0 : 1, "its number may come with the answer: \(what)")
                XCTAssertEqual(wire.times("perform"), 1, "only the one of the next run: \(what)")
                XCTAssertEqual(wire.freed.count, wire.permits, what)
            }
        }
    }

    /// Too late: what was done is told.
    func testGivenUpDuringPerform() async {
        for byTask in [false, true] {
            let wire = Wire(), client = wire.client(), run = run(client)
            wire.next("perform", .hold)
            let task = Task { await run.start() }
            await held(wire, .perform)
            if byTask { task.cancel() } else { run.giveUp() }
            wire.answer("perform")
            let outcome = await task.value
            XCTAssertEqual(outcome, .results(Self.programs(2).map { HelperActDone(program: $0, what: .done) }))
            await isFree(client, "after perform")
            XCTAssertEqual(wire.times("withdraw"), 0)
        }
    }

    // MARK: busy

    func testBusyKeepsTheRequest() async {
        let wire = Wire(), client = wire.client(idle: 0.05), run = run(client, 1)
        wire.next("approve", .say(.busy))
        wire.next("approve", .say(.busy))
        let first = await run.start(), second = await run.askAgain()
        XCTAssertEqual([first, second], [.busy, .busy])
        XCTAssertEqual(wire.times("approve"), 2, "it does not go round by itself")
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(wire.closed, 0, "the request would end with the connection")
        let other = await self.run(client, 1).start()
        XCTAssertEqual(other, .nothing(.anotherRun))
        let third = await run.askAgain()
        XCTAssertEqual(third, .results([HelperActDone(program: Self.programs(1)[0], what: .done)]))
        XCTAssertEqual([wire.times("begin"), wire.times("add"), wire.times("withdraw")], [1, 1, 0])
        XCTAssertEqual(wire.freed, [1, 2, 3], "each form has its own reference")
        await eventually("unused, it is closed") { wire.closed == 1 }
    }

    func testBusyAndThenGivenUp() async {
        for letsGo in [false, true] {
            let wire = Wire(), client = wire.client()
            var run: HelperActRun? = self.run(client, 1)
            wire.next("approve", .say(.busy))
            let first = await run?.start()
            XCTAssertEqual(first, .busy)
            XCTAssertEqual(wire.times("withdraw"), 0)
            if !letsGo {
                run?.giveUp()
                let late = await run?.askAgain()
                XCTAssertEqual(late, .nothing(.helper(.needsApproval)))
            }
            run = nil
            await eventually("withdrawn") { wire.times("withdraw 7") == 1 }
            await isFree(client, "\(letsGo)")
            XCTAssertEqual(wire.times("withdraw"), 1)
        }
    }

    // MARK: beside others

    func testTwoRunsAtATime() async {
        let wire = Wire(), client = wire.client(), run = run(client)
        wire.next("approve", .hold)
        let task = Task { await run.start() }
        await held(wire, .approve)
        let before = wire.sent, second = await self.run(client).start()
        XCTAssertEqual(second, .nothing(.anotherRun))
        XCTAssertEqual(wire.sent, before, "it would have ended the first one's request")
        wire.answer("approve")
        let outcome = await task.value
        XCTAssertEqual(outcome, .results(Self.programs(2).map { HelperActDone(program: $0, what: .done) }))
        await isFree(client, "then the next one")
    }

    func testAReadAndARunDoNotWaitForEachOther() async {
        let wire = Wire(), client = wire.client()
        wire.next("read", .hold)
        let read = Task { await client.ask(.processNumbers) }
        await eventually("the read is sent") { wire.times("read") == 1 }
        await isFree(client, "while the read hangs")
        wire.answer("read")
        let first = await read.value
        XCTAssertEqual(first?.result, .switchedOff)

        wire.next("approve", .hold)
        let run = run(client, 1), task = Task { await run.start() }
        await eventually("the person is asked") { wire.times("approve") == 2 }
        let second = await client.ask(.processNumbers)
        XCTAssertEqual(second?.result, .switchedOff)
        wire.answer("approve")
        let outcome = await task.value
        XCTAssertEqual(outcome.sentence == nil, true)
        XCTAssertEqual([wire.closed, wire.made], [0, 1])
    }

    /// A read without an answer closes the connection, and the request would end with it while a person types the password.
    func testAReadWithoutAnAnswerEndsNoQuestion() async {
        let wire = Wire(), client = wire.client(limit: 1), run = run(client, 1)
        wire.next("approve", .hold)
        let task = Task { await run.start() }
        await held(wire, .approve)
        wire.next("read", .hold)
        let late = await client.ask(.processNumbers)
        XCTAssertTrue(late == nil)
        XCTAssertEqual(wire.closed, 0)
        let next = await client.ask(.processNumbers)
        XCTAssertEqual(next?.result, .switchedOff, "the next one is asked")
        wire.answer("approve")
        let outcome = await task.value
        XCTAssertEqual(outcome, .results([HelperActDone(program: Self.programs(1)[0], what: .done)]))
    }

    /// The switch, or the end of the client: whoever waits is told at once, and nothing more is sent.
    func testTheSwitchGoesOffDuringEachStep() async {
        for step in Step.allCases {
            for byFlag in [false, true] {
                let wire = Wire(), client = wire.client(), run = run(client), what = "\(step) \(byFlag)"
                wire.next(step.rawValue, .hold)
                let task = Task { await run.start() }
                await held(wire, step)
                let sent = wire.sent
                if byFlag { wire.flag.set(false) } else { client.end() }
                let outcome = await task.value
                XCTAssertEqual(outcome, without(step), what)
                wire.answer(step.rawValue)
                XCTAssertEqual(wire.sent, sent, what)
                XCTAssertEqual(wire.freed.count, wire.permits, what)
                wire.flag.set(true)
                await isFree(client, what)
            }
        }
        let wire = Wire(), client = wire.client()
        wire.flag.set(false)
        let off = await run(client).start()
        XCTAssertEqual(off, .nothing(.noHelper))
        XCTAssertEqual(wire.made, 0)
    }

    // MARK: through XPC, in this process

    func testARunThroughXPC() async throws {
        let service = MadeUpActHelper(), listener = NSXPCListener.anonymous()
        listener.delegate = service
        listener.resume()
        defer { listener.invalidate() }
        let door = listener.endpoint, requirement = try ownCodeRequirement()
        let client = ProcessHelperClient(raisedHelperFlag(), limit: 20, pause: 0, permit: { HelperPermit(form: HelperForm(11, 12, 13, 14), free: {}) }) {
            HelperLine.over(NSXPCConnection(listenerEndpoint: door), requirement, $0)
        }
        let programs = [HelperActProgram(pid: 100, uniqueID: 1_000, pidVersion: -1, name: "api"), HelperActProgram(pid: 101, uniqueID: 1_001, pidVersion: 3, name: "api-qa")]
        let outcome = await HelperActRun(client, .background(true), programs).start()
        XCTAssertEqual(outcome, .results([HelperActDone(program: programs[0], what: .done), HelperActDone(program: programs[1], what: .gone)]))
        XCTAssertEqual(service.calls, [[2, 1, 2, 4, 1, 0, 0, 0], [2, 2, 4, 7, 100, 1_000, 0xFFFF_FFFF, 0], [2, 2, 4, 7, 101, 1_001, 3, 0],
                                       [2, 3, 5, 7, 11, 12, 13, 14], [2, 4, 1, 7, 0, 0, 0, 0]])
        client.end()
        withExtendedLifetime(service) {}
    }
}

/// Says yes to everything and does nothing.
private final class MadeUpActHelper: NSObject, ProcessHelperProtocol, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var all: [[UInt64]] = []
    var calls: [[UInt64]] { lock.withLock { all } }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
    func helperInfo(reply: @escaping @Sendable (Int32, UInt32) -> Void) { reply(3, 3) }
    func ask(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64,
             reply: @escaping @Sendable (Int32, Data?) -> Void) { reply(HelperResult.switchedOff.rawValue, nil) }
    func setReads(on: Bool, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, reply: @escaping @Sendable (Int32) -> Void) {
        reply(HelperResult.declined.rawValue)
    }
    func act(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, fifth: UInt64,
             reply: @escaping @Sendable (Int32, Data?) -> Void) {
        lock.withLock { all.append([UInt64(groups), UInt64(number), UInt64(count), first, second, third, fourth, fifth]) }
        reply(0, number == 1 ? HelperActAnswer.data(request: 7) : number == 4 ? HelperActAnswer.data([.done, .gone]) : nil)
    }
}
