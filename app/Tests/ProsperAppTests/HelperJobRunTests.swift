import Darwin
import Foundation
@testable import ProcessHelperCore
@testable import ProcessHelperService
import ProtectedPrograms
import Security
import XCTest

/// #3679: one job of the whole Mac, from the numbers of a caller to what the list says afterwards. launchd, its tool, the clock and
/// macOS' dialog are made up: no row starts the tool, and no dialog appears.
final class HelperJobRunTests: XCTestCase {
    private static let label = "com.example.agent", tool = "/usr/local/example/Example Agent", file = "/Library/LaunchDaemons/com.example.agent.plist"
    private static func ref(_ pid: Int32) -> ProcessRef { ProcessRef(pid: pid, uniqueID: UInt64(max(pid, 0)) + 1_000, pidVersion: 3) }

    /// Everything only under the lock.
    private final class Mac: @unchecked Sendable {
        struct State {
            /// `asked`: what the run itself read last. A thread that it leaves behind moves the clock on.
            var clock: UInt64 = 5_000_000_000, asked: UInt64 = 0, user: uid_t? = 501
            /// nil: not loaded.
            var pid: Int32? = 100, isLoaded = true, keeps = HelperJobFile.KeepAlive.no, isOff = false, isPlatform = false
            var spawned: [[String]] = [], killed: [Int32] = [], texts: [String] = [], lines: [String] = [], closed = 0
            /// The tool ends after so many nanoseconds; nil: never by itself. `dies`: when it is ended by force.
            var takes: UInt64? = 0, dies = true, startedAt: UInt64 = 0, failure: Int32 = 0
            var said = errAuthorizationSuccess, rule: [String: Any]?
            var onSpawn: (@Sendable (Mac) -> Void)?, onPause: (@Sendable (Mac, UInt64) -> Void)?
            var output: [UInt8] = []
        }
        private let lock = NSLock()
        private var state = State()
        func change(_ work: (inout State) -> Void) { lock.withLock { work(&state) } }
        var now: State { lock.withLock { state } }

        var jobs: HelperJobOutside {
            HelperJobOutside(eyes: { _ in
                func folder(_ path: String) -> HelperPathFacts { HelperPathFacts([HelperJobRunTests.tool, HelperJobRunTests.file].contains(path) ? .file : .folder, owner: 0, mode: 0o755) }
                func facts(_ path: String) -> ProgramFacts {
                    var made = ProgramFacts(ourTeam: "OURTEAM001", person: 501, session: .none)
                    (made.signature, made.team, made.user, made.path, made.isPlatform) = (.valid, "STRANGER01", 0, path, self.now.isPlatform)
                    return made
                }
                return HelperJobEyes(programs: HelperEyes(ours: 9, look: { .found(HelperJobRunTests.ref($0)) }, facts: { _ in facts(HelperJobRunTests.tool) }, teams: { [] }), file: facts, loaded: {
                    let now = self.now
                    return now.isLoaded ? [HelperJobLoaded(label: HelperJobRunTests.label, pid: now.pid, program: HelperJobRunTests.tool, isOnDemand: now.keeps != .always)] : []
                }, files: {
                    var file = HelperJobFile(path: HelperJobRunTests.file, label: HelperJobRunTests.label, program: HelperJobRunTests.tool, digest: Data([1]))
                    file.keepAlive = self.now.keeps
                    return [file]
                }, isOff: { _ in self.now.isOff }, path: folder)
            }, spawn: { words in
                let (failure, hook) = self.lock.withLock { self.state.spawned.append(words); self.state.startedAt = self.state.clock; return (self.state.failure, self.state.onSpawn) }
                guard failure == 0 else { return (nil, failure) }
                hook?(self)
                return (DiskTraceChild(pid: 700, read: { room, _ in
                    self.lock.withLock {
                        let some = self.state.output.prefix(room.count)
                        guard !some.isEmpty else { return -1 }
                        room.copyBytes(from: some)
                        self.state.output.removeFirst(some.count)
                        return some.count
                    }
                }, hasEnded: {
                    let now = self.now
                    return now.takes.map { now.clock - now.startedAt >= $0 } ?? false || now.dies && !now.killed.isEmpty
                }, close: { self.change { $0.closed += 1 } }), 0)
            }, end: { pid in self.change { $0.killed.append(pid) } }, pause: { time in
                self.change { $0.clock += UInt64(time) * 1_000_000 }
                let now = self.now
                now.onPause?(self, now.clock - now.startedAt)
            })
        }

        var outside: ProcessHelperOutside {
            ProcessHelperOutside(
                now: { self.now.clock }, userAtScreen: { self.now.user }, reads: { .off }, save: { _ in 0 },
                right: ReadsRightOutside(set: { _, rule in self.lock.lock(); defer { self.lock.unlock() }; self.state.rule = rule; return errAuthorizationSuccess },
                                         get: { _ in self.lock.lock(); defer { self.lock.unlock() }; return self.state.rule },
                                         ask: { _, _, text in self.change { $0.texts.append(text) }; return self.now.said }, remove: { _ in errAuthorizationSuccess }),
                acting: ProcessHelperActing(system: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0), eyes: { _ in
                    HelperEyes(ours: 9, look: { .found(HelperJobRunTests.ref($0)) }, facts: { _ in
                        var facts = ProgramFacts(ourTeam: "OURTEAM001", person: 501, session: .none)
                        (facts.signature, facts.team, facts.user, facts.path) = (.valid, "STRANGER01", 0, "/Applications/a.app")
                        return facts
                    }, teams: { [] })
                }, act: { _, _ in XCTFail("an act on a program"); return (.unreadable, 0) }, later: { _, _ in }, jobs: jobs),
                look: { .found(HelperJobRunTests.ref($0)) }, read: { _, _ in HelperReading(result: .unreadable) }, log: { line in self.change { $0.lines.append(line.text) } }, end: { _ in })
        }
    }

    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(HelperResult?, Data?)] = []
        func take(_ result: Int32, _ data: Data?) { lock.withLock { all.append((HelperResult(rawValue: result), data)) } }
        var first: (HelperResult?, Data?)? { lock.withLock { all.first } }
    }
    private func send(_ call: HelperActCall, _ server: ProcessHelperServer, _ id: UInt64, line: UInt = #line) -> (HelperResult?, Data?) {
        let answers = Answers(), end = Date() + 20
        server.act(call, from: id) { answers.take($0, $1) }
        while answers.first == nil, Date() < end { usleep(1_000) }
        XCTAssertNotNil(answers.first, "an answer", line: line)
        return answers.first ?? (nil, nil)
    }
    private func begin(_ action: HelperAction, _ server: ProcessHelperServer, _ id: UInt64) -> UInt64 { send(.begin(action), server, id).1.flatMap(HelperActAnswer.request) ?? 0 }
    private func server(_ mac: Mac) -> (ProcessHelperServer, UInt64) {
        let server = ProcessHelperServer(mac.outside, ours: 9, idleTime: .seconds(60), endTime: .seconds(60))
        return (server, server.connect(user: 501) ?? 0)
    }
    private let key = HelperJobKey(label: HelperJobRunTests.label)
    private var lastForm: UInt64 = 0
    private func form() -> HelperForm { lastForm += 1; return HelperForm(lastForm, 0, 0, 0) }

    private func ask(_ mac: Mac, _ act: HelperJobAct) throws -> HelperJobAsk {
        try HelperJobAsk.find(key, act, mac.jobs.eyes(501), digest: HelperJobKey.init(label:)).get()
    }
    private func run(_ mac: Mac, _ act: HelperJobAct, stop: () -> HelperResult? = { nil }) throws -> HelperJobRun.Done {
        HelperJobRun.run(try ask(mac, act), mac.jobs, 501, now: { mac.change { $0.asked = $0.clock }; return mac.now.asked }, stop: stop)
    }

    // MARK: the whole way

    func testOneJobFromTheNumbersToTheList() {
        let mac = Mac(), (server, id) = server(mac)
        mac.change { $0.onSpawn = { $0.change { $0.pid = 101 } } }
        let number = begin(.job(.restart), server, id)
        XCTAssertEqual(send(.addJob(number, key), server, id).0, .done)
        XCTAssertEqual(mac.now.texts, [], "nobody is asked yet")
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .done)
        XCTAssertEqual(mac.now.texts, ["Prosper wants to end this job of the whole Mac at once, without saving, and start it again:\ncom.example.agent\nProgram: Example Agent"])
        XCTAssertEqual(mac.now.spawned, [], "the yes alone does nothing")
        let (result, data) = send(.perform(number), server, id), told = data.flatMap(HelperActAnswer.job)
        XCTAssertEqual(result, .done)
        XCTAssertEqual(told?.0, .done)
        XCTAssertEqual(told?.1, .anotherProcess)
        XCTAssertEqual(mac.now.spawned, [["/bin/launchctl", "kickstart", "-k", "system/com.example.agent"]])
        XCTAssertEqual(mac.now.closed, 1)
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval, "one use")
        XCTAssertEqual(mac.now.spawned.count, 1)
        XCTAssertEqual(mac.now.lines, ["approval kind=job value=2 pids=100 done", "action kind=job value=2 pid=100 done errno=0"], "a number and never a name")
    }

    func testWhatIsRefusedBeforeAnybodyIsAsked() {
        let mac = Mac(), (server, id) = server(mac)
        mac.change { $0.isPlatform = true }
        var number = begin(.job(.stop), server, id)
        let (result, data) = send(.addJob(number, key), server, id)
        XCTAssertEqual(result, .jobRefused)
        XCTAssertEqual(data.flatMap(HelperActAnswer.refusal), .programOfMacOS)
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .needsApproval, "the request has ended")
        mac.change { $0.isPlatform = false }

        number = begin(.job(.stop), server, id)
        XCTAssertEqual(send(.addJob(number, HelperJobKey(label: "com.example.other")), server, id).1.flatMap(HelperActAnswer.refusal), .noSuchJob)
        // One job, and no program beside it.
        number = begin(.job(.stop), server, id)
        XCTAssertEqual(send(.addJob(number, key), server, id).0, .done)
        XCTAssertEqual(send(.addJob(number, key), server, id).0, .tooMany)
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .needsApproval)
        number = begin(.job(.stop), server, id)
        XCTAssertEqual(send(.add(number, Self.ref(100)), server, id).0, .notAllowed)
        XCTAssertEqual(send(.addJob(number, key), server, id).0, .needsApproval)
        number = begin(.end, server, id)
        XCTAssertEqual(send(.addJob(number, key), server, id).0, .notAllowed)
        number = begin(.job(.stop), server, id)
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .notAllowed, "no job")
        XCTAssertEqual(mac.now.texts, [])
        XCTAssertEqual(mac.now.spawned, [])
    }

    func testANoStartsNothing() {
        let mac = Mac(), (server, id) = server(mac), number = begin(.job(.stop), server, id)
        mac.change { $0.said = errAuthorizationCanceled }
        XCTAssertEqual(send(.addJob(number, key), server, id).0, .done)
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .declined)
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval)
        XCTAssertEqual(mac.now.spawned, [])
    }

    func testAYesIsForTheJobAsItWas() {
        let mac = Mac(), (server, id) = server(mac), number = begin(.job(.stop), server, id)
        XCTAssertEqual(send(.addJob(number, key), server, id).0, .done)
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .done)
        mac.change { $0.pid = 102 }
        let told = send(.perform(number), server, id).1.flatMap(HelperActAnswer.job)
        XCTAssertEqual(told?.0, .gone)
        XCTAssertTrue(told.map { $0.1 == nil } ?? false)
        XCTAssertEqual(mac.now.spawned, [])
        XCTAssertEqual(mac.now.lines.last, "action kind=job value=3 pid=100 gone errno=0")
    }

    // MARK: the run

    /// However the tool ends: what counts is the list.
    func testTheListIsTheAnswer() throws {
        let slow = Mac()
        slow.change { $0.onPause = { mac, passed in if passed >= 11_000_000_000 { mac.change { $0.pid = 101 } } } }
        XCTAssertEqual(try run(slow, .restart), .init(result: .done, outcome: .anotherProcess), "launchd starts a job once in 10 s")
        XCTAssertGreaterThanOrEqual(slow.now.clock, 16_000_000_000)

        let same = Mac()
        XCTAssertEqual(try run(same, .stop), .init(result: .done, outcome: .sameProcess), "the tool ended well, and the job goes on")

        let kept = Mac()
        kept.change { $0.keeps = .always; $0.onSpawn = { $0.change { $0.pid = nil } } }
        XCTAssertEqual(try run(kept, .stop), .init(result: .done, outcome: .startsAgain))
    }

    func testTheToolIsCutOffAndThenNothingIsKnown() throws {
        let mac = Mac()
        mac.change { $0.takes = nil }
        XCTAssertEqual(try run(mac, .restart), .init(result: .done, outcome: .notKnownYet))
        XCTAssertEqual(mac.now.killed, [700], "once")
        XCTAssertEqual(mac.now.closed, 1)
        // What the list shows counts all the same, and the tool has its 15 s.
        let seen = Mac()
        seen.change { $0.takes = nil; $0.onSpawn = { $0.change { $0.pid = 101 } } }
        XCTAssertEqual(try run(seen, .restart), .init(result: .done, outcome: .anotherProcess))
        XCTAssertEqual(seen.now.killed, [700])
        XCTAssertEqual((seen.now.clock - 5_000_000_000) / 1_000_000_000, 15)
    }

    func testAToolThatCannotBeEndedHoldsNobodyUp() throws {
        let mac = Mac()
        mac.change { $0.takes = nil; $0.dies = false; $0.onSpawn = { $0.change { $0.pid = 101 } } }
        XCTAssertEqual(try run(mac, .restart), .init(result: .done, outcome: .anotherProcess))
        XCTAssertEqual(mac.now.killed, [700])
        XCTAssertLessThan(mac.now.asked, 60_000_000_000)
        mac.change { $0.dies = true }
        let end = Date() + 10
        while mac.now.closed == 0, Date() < end { usleep(1_000) }
        XCTAssertEqual(mac.now.closed, 1, "it is waited for all the same")
    }

    func testNobodyIsThereAnyMore() throws {
        let before = Mac()
        XCTAssertEqual(try run(before, .stop, stop: { .wrongUser }), .init(result: .wrongUser))
        XCTAssertEqual(before.now.spawned, [])
        let meanwhile = Mac()
        XCTAssertEqual(try run(meanwhile, .restart, stop: { meanwhile.now.spawned.isEmpty ? nil : .notConnected }), .init(result: .done, outcome: .notKnownYet))
        XCTAssertEqual(meanwhile.now.spawned.count, 1)
        XCTAssertEqual(meanwhile.now.closed, 1)
        let failed = Mac()
        failed.change { $0.failure = EAGAIN }
        XCTAssertEqual(try run(failed, .stop), .init(result: .unreadable, errno: EAGAIN))
    }

    func testTheSeamOfOtherRowsKnowsNoJob() {
        let refused = HelperJobAsk.find(key, .stop, HelperJobOutside.none.eyes(501), digest: HelperJobKey.init(label:))
        XCTAssertEqual(refused, .failure(.notTold))
        XCTAssertTrue(HelperJobOutside.none.spawn(["/bin/launchctl"]).child == nil)
    }

    // MARK: what is switched off

    func testWhatIsSwitchedOff() {
        let text = "\tdisabled services = {\n\t\t\"com.example.a\" => disabled\n\t\t\"com.example.b\" => enabled\n\t\t\"com.example.c\" => true\n\t\t\"com.example.d\" => false\n\t}\n"
        XCTAssertEqual(["com.example.a", "com.example.b", "com.example.c", "com.example.d", "com.example", "example.a", "com.example.e"].map { HelperJobRun.isOff($0, in: text) },
                       [true, false, true, false, nil, nil, nil])
        XCTAssertTrue(HelperJobRun.isOff("com.example.a", in: "\"com.example.a\" => disabled") == nil, "no such list")

        let mac = Mac()
        mac.change { $0.output = Array(text.utf8) }
        XCTAssertEqual(HelperJobRun.overrides(mac.jobs, now: { mac.now.clock }), text)
        XCTAssertEqual(mac.now.spawned, [["/bin/launchctl", "print-disabled", "system"]])
        XCTAssertEqual(mac.now.closed, 1)
        let long = Mac()
        long.change { $0.takes = nil; $0.output = [UInt8](repeating: 65, count: 2 << 20) }
        XCTAssertTrue(HelperJobRun.overrides(long.jobs, now: { long.now.clock }) == nil, "too much")
        XCTAssertEqual(long.now.killed, [700])
    }

    // MARK: the numbers

    func testTheAnswersOfAJob() {
        for outcome in HelperJobOutcome.allCases {
            let told = HelperActAnswer.job(HelperActAnswer.data(.done, outcome))
            XCTAssertEqual(told?.0, .done)
            XCTAssertEqual(told?.1, outcome)
        }
        for data in [Data(), HelperActAnswer.data([.done]), HelperActAnswer.data([.done, .needsNewerMacOS]), HelperActAnswer.data([.done, .done, .done]), HelperActAnswer.data(request: 1)] {
            XCTAssertTrue(HelperActAnswer.job(data) == nil)
        }
        let all = HelperJobRefusal.all
        XCTAssertEqual(all.map(\.number), (1...Int32(all.count)).map { $0 }, "each is there once")
        for why in all { XCTAssertEqual(HelperActAnswer.refusal(HelperActAnswer.data(why)), why) }
        for number: Int32 in [0, -1, .min, .max, Int32(all.count) + 1] { XCTAssertTrue(HelperJobRefusal(number: number) == nil, "\(number)") }
        XCTAssertTrue(all.contains(.program(.security)) && all.contains(.changeable(.argument, .link(inFolder: true))) && all.contains(.changeable(.file, .unclear)))

        for act in HelperJobAct.allCases { XCTAssertEqual(HelperAction(kind: 7, value: UInt64(act.rawValue)), .job(act)) }
        for value: UInt64 in [0, 8, 1 << 32 + 1, .max] { XCTAssertTrue(HelperAction(kind: 7, value: value) == nil, "\(value)") }
    }
}
