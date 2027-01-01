import Darwin
import Foundation
@testable import ProcessHelperAppSide
@testable import ProcessHelperCore
@testable import ProcessHelperService
import ProtectedPrograms
import Security
import XCTest

extension ProcessHelperActing {
    /// For rows about the reads and the switch: nothing of it is ever asked.
    static let untouched = ProcessHelperActing(system: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0), eyes: { _ in
        HelperEyes(ours: 9, look: { _ in .unreadable }, facts: { _ in nil }, teams: { nil })
    }, act: { _, _ in XCTFail("an act"); return (.unreadable, 0) }, later: { _, _ in })
}

/// #3662: the calls about an action, from the numbers to the act, with a made-up macOS: no rule is changed, no dialog appears, no timer
/// runs, and the one real signal goes to a child of its row.
final class ProcessHelperActCallsTests: XCTestCase {
    private static func ref(_ pid: Int32) -> ProcessRef { ProcessRef(pid: pid, uniqueID: UInt64(max(pid, 0)) + 1_000, pidVersion: 3) }

    /// Everything only under the lock.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var clock: UInt64 = 5_000_000_000, user: uid_t? = 501, setting = HelperSwitch.off
        private var events: [String] = [], lines: [String] = [], ends: [HelperLogLine.End] = [], texts: [String] = [], done: [String] = []
        private var timers: [(UInt64, @Sendable () -> Void)] = []
        private var dialog: DispatchSemaphore?, acting: DispatchSemaphore?
        private var answer = errAuthorizationSuccess, rule: [String: Any]?, readBack: [String: Any]?
        private var version = (26, 0), errno: Int32 = 0, onAct: (@Sendable (Int32) -> Void)?

        /// #3678
        static let connection = HelperConnection(id: 5, owner: 100, local: .init(address: 0xC000_020A, port: 50_001), remote: .init(address: 0xC000_0207, port: 993), next: 7)

        func set(user: uid_t?) { lock.withLock { self.user = user } }
        func set(_ setting: HelperSwitch) { lock.withLock { self.setting = setting } }
        func set(answer: OSStatus) { lock.withLock { self.answer = answer } }
        func set(readBack: [String: Any]?) { lock.withLock { self.readBack = readBack } }
        func set(version: (Int, Int)) { lock.withLock { self.version = version } }
        func set(errno: Int32) { lock.withLock { self.errno = errno } }
        func whenActing(_ work: @escaping @Sendable (Int32) -> Void) { lock.withLock { onAct = work } }
        func pass(seconds: UInt64) { lock.withLock { clock += seconds * 1_000_000_000 } }
        /// Those that are due after `seconds` at most.
        func ring(seconds: UInt64) {
            let due = lock.withLock {
                let due = timers.filter { $0.0 <= seconds * 1_000_000_000 }
                timers.removeAll { $0.0 <= seconds * 1_000_000_000 }
                return due
            }
            due.forEach { $0.1() }
        }
        func holdDialog() -> DispatchSemaphore { let gate = DispatchSemaphore(value: 0); lock.withLock { dialog = gate }; return gate }
        func holdActs() -> DispatchSemaphore { let gate = DispatchSemaphore(value: 0); lock.withLock { acting = gate }; return gate }
        func letDialogsGo() { lock.withLock { dialog = nil } }

        var did: [String] { lock.withLock { events } }
        func times(_ event: String) -> Int { did.filter { $0 == event }.count }
        var acted: [String] { lock.withLock { done } }
        var log: [String] { lock.withLock { lines } }
        var prompts: [String] { lock.withLock { texts } }
        var ended: [HelperLogLine.End] { lock.withLock { ends } }

        var outside: ProcessHelperOutside {
            let version = lock.withLock { self.version }
            return ProcessHelperOutside(
                now: { self.lock.withLock { self.clock } }, userAtScreen: { self.lock.withLock { self.user } },
                reads: { self.lock.withLock { self.setting } }, save: { setting in self.lock.withLock { self.setting = setting; return 0 } },
                right: ReadsRightOutside(
                    set: { right, rule in
                        self.lock.lock()
                        defer { self.lock.unlock() }
                        self.events.append("set \(right.rawValue)")
                        self.rule = rule
                        return errAuthorizationSuccess
                    },
                    get: { right in
                        self.lock.lock()
                        defer { self.lock.unlock() }
                        self.events.append("get \(right.rawValue)")
                        return self.readBack ?? self.rule
                    },
                    ask: { right, _, text in
                        let held = self.lock.withLock { self.events.append("ask \(right.rawValue)"); self.texts.append(text); return self.dialog }
                        if let held { _ = held.wait(timeout: .now() + 20) }
                        return self.lock.withLock { self.answer }
                    },
                    remove: { right in self.lock.withLock { self.events.append("remove \(right.rawValue)") }; return errAuthorizationSuccess }),
                acting: ProcessHelperActing(
                    system: .init(majorVersion: version.0, minorVersion: version.1, patchVersion: 0),
                    eyes: { person in
                        HelperEyes(ours: 9, look: { $0 < 200 ? .found(ProcessHelperActCallsTests.ref($0)) : .none }, facts: { ref in
                            var facts = ProgramFacts(ourTeam: "OURTEAM001", person: person, session: .none)
                            (facts.signature, facts.team, facts.user, facts.path) = (.valid, "STRANGER01", 0, "/Applications/secret-name \(ref.pid).app")
                            return facts
                        }, teams: { self.lock.withLock { self.events.append("teams") }; return [] }, connection: { $0 == 5 ? .found(Self.connection) : .none })
                    },
                    act: { action, ref in
                        let (held, hook, errno) = self.lock.withLock { self.done.append("\(action) \(ref.pid)"); return (self.acting, self.onAct, self.errno) }
                        hook?(ref.pid)
                        if let held { _ = held.wait(timeout: .now() + 20) }
                        return errno == 0 ? (.done, 0) : (.unreadable, errno)
                    },
                    later: { time, work in self.lock.withLock { self.timers.append((time, work)) } },
                    close: { connection, ref in self.lock.withLock { self.done.append("close \(connection == Self.connection) \(ref.pid)") }; return (.stillThere, 65) }),
                look: { .found(ProcessHelperActCallsTests.ref($0)) }, read: { _, _ in HelperReading(result: .done, data: Data([1])) },
                log: { line in self.lock.withLock { self.lines.append(line.text) } }, end: { why in self.lock.withLock { self.ends.append(why) } })
        }
    }

    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(HelperResult?, Data?)] = []
        func take(_ result: Int32, _ data: Data?) { lock.withLock { all.append((HelperResult(rawValue: result), data)) } }
        var results: [HelperResult?] { lock.withLock { all.map(\.0) } }
        var data: Data? { lock.withLock { all.last?.1 } }
    }

    private let dialog = "ask eu.illegible.prosper.process.act"
    private var lastForm: UInt64 = 0

    private func server(_ mac: Mac, _ outside: ProcessHelperOutside? = nil) -> ProcessHelperServer {
        ProcessHelperServer(outside ?? mac.outside, ours: 9, idleTime: .seconds(60), endTime: .seconds(60))
    }
    private func wait(_ what: String, line: UInt = #line, _ until: () -> Bool) {
        let end = Date() + 10
        while !until() {
            guard Date() < end else { return XCTFail("not in time: \(what)", line: line) }
            usleep(2_000)
        }
    }
    private func send(_ call: HelperActCall?, _ server: ProcessHelperServer, _ id: UInt64, line: UInt = #line) -> (HelperResult?, Data?) {
        let answers = Answers()
        server.act(call, from: id) { answers.take($0, $1) }
        wait("an answer", line: line) { !answers.results.isEmpty }
        return (answers.results.first ?? nil, answers.data)
    }
    private func form() -> HelperForm { lastForm += 1; return HelperForm(lastForm, 0, 0, 0) }

    /// A request with these programs, not approved yet.
    private func open(_ server: ProcessHelperServer, _ id: UInt64, _ pids: [Int32] = [100], _ action: HelperAction = .end, line: UInt = #line) -> UInt64 {
        let (result, data) = send(.begin(action), server, id, line: line), number = data.flatMap(HelperActAnswer.request)
        XCTAssertEqual(result, .done, line: line)
        XCTAssertNotNil(number, line: line)
        for pid in pids { XCTAssertEqual(send(.add(number ?? 0, Self.ref(pid)), server, id, line: line).0, .done, line: line) }
        return number ?? 0
    }
    private func approved(_ server: ProcessHelperServer, _ id: UInt64, _ pids: [Int32] = [100], _ action: HelperAction = .end, line: UInt = #line) -> UInt64 {
        let number = open(server, id, pids, action, line: line)
        XCTAssertEqual(send(.approve(number, form()), server, id, line: line).0, .done, line: line)
        return number
    }
    /// An approve whose dialog is on the screen.
    private func asked(_ mac: Mac, _ server: ProcessHelperServer, _ id: UInt64, _ number: UInt64, line: UInt = #line) -> Answers {
        let answers = Answers(), before = mac.times(dialog)
        server.act(.approve(number, form()), from: id) { answers.take($0, $1) }
        wait("the dialog", line: line) { mac.times(dialog) == before + 1 }
        return answers
    }
    private func perform(_ number: UInt64, _ server: ProcessHelperServer, _ id: UInt64, line: UInt = #line) -> [HelperResult]? {
        let (result, data) = send(.perform(number), server, id, line: line)
        XCTAssertEqual(result, .done, line: line)
        return data.flatMap(HelperActAnswer.results)
    }
    /// macOS' dialog was just let go: the server has heard its answer when this comes back.
    private func heard(_ mac: Mac, _ server: ProcessHelperServer, _ id: UInt64, line: UInt = #line) {
        mac.letDialogsGo()
        wait("the next question may be asked", line: line) { send(.approve(open(server, id), form()), server, id).0 != .busy }
    }

    // MARK: the numbers

    func testTheCallsAndTheirNumbers() {
        let form = HelperForm(1, 2, 3, .max), ref = ProcessRef(pid: 70, uniqueID: .max, pidVersion: -5)
        let calls: [(HelperActCall, UInt32, [UInt64])] = [
            (.begin(.priority(7)), 1, [3, 7]), (.add(8, ref), 2, [8, 70, .max, 4_294_967_291]), (.approve(8, form), 3, [8, 1, 2, 3, .max]),
            (.perform(8), 4, [8]), (.withdraw(.max), 5, [.max]), (.addJob(8, HelperJobKey(1, 2, 3, .max)), 6, [8, 1, 2, 3, .max])]
        for (call, number, values) in calls {
            XCTAssertEqual(HelperActCall(groups: 2, number: number, values: values), call)
            XCTAssertEqual([call.name.rawValue], [number])
            XCTAssertEqual(call.values, values)
            XCTAssertLessThanOrEqual(values.count, HelperActCall.mostValues)
            for groups: UInt32 in [0, 1, 3, 4, 6, .max] { XCTAssertTrue(HelperActCall(groups: groups, number: number, values: values) == nil, "\(groups)") }
            XCTAssertTrue(HelperActCall(groups: 2, number: number, values: values + [0]) == nil, "one too many")
            XCTAssertTrue(HelperActCall(groups: 2, number: number, values: Array(values.dropLast())) == nil, "one too few")
        }
        XCTAssertEqual(Set(calls.map { $0.0.name }), Set(HelperActCall.Name.allCases), "control")
        for number: UInt32 in [0, 7, .max] { XCTAssertTrue(HelperActCall(groups: 2, number: number, values: [1]) == nil) }
        for values: [UInt64] in [[0, 0], [5, 1], [1, 1], [3, 21], [4, 2], [1 << 32 + 1, 0]] { XCTAssertTrue(HelperActCall(groups: 2, number: 1, values: values) == nil, "\(values)") }
        for values: [UInt64] in [[8, 1 << 31, 7, 3], [8, .max, 7, 3], [8, 70, 7, 1 << 32]] { XCTAssertTrue(HelperActCall(groups: 2, number: 2, values: values) == nil, "\(values)") }
        XCTAssertEqual(HelperActCall.add(1, ProcessRef(pid: -4, uniqueID: 1, pidVersion: 1)).values.dropFirst().first, 0)
        XCTAssertTrue(HelperCall(groups: 3, number: 1, values: []) == nil, "both groups at once, by the other way")
        XCTAssertTrue(HelperCall(groups: 2, number: 1, values: []) == nil)
    }

    func testTheAnswersBytes() {
        XCTAssertEqual(HelperActAnswer.request(HelperActAnswer.data(request: .max - 1)), .max - 1)
        let results: [HelperResult] = [.done, .gone, .protectedByMacOS, .wrongUser, .done, .done, .done, .unreadable]
        XCTAssertEqual(HelperActAnswer.results(HelperActAnswer.data(results)), results)
        XCTAssertTrue(HelperActAnswer.results(HelperActAnswer.data(request: 1)) == nil)
        XCTAssertTrue(HelperActAnswer.request(HelperActAnswer.data([.done])) == nil)
        XCTAssertTrue(HelperActAnswer.results(Data([1, 2, 3])) == nil)
    }

    // MARK: the whole way

    func testFromTheRequestToTheAct() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        let number = approved(server, id, [100, 101], .forceEnd)
        XCTAssertEqual(mac.did, ["teams", "set eu.illegible.prosper.process.act", "get eu.illegible.prosper.process.act", dialog], "the rule before the question")
        XCTAssertEqual(mac.prompts, ["Prosper wants to end at once, without saving:\n1. secret-name 100 (root)\n2. secret-name 101 (root)"])
        XCTAssertEqual(mac.acted, [], "a yes alone does nothing")
        XCTAssertEqual(perform(number, server, id), [.done, .done])
        XCTAssertEqual(mac.acted, ["forceEnd 100", "forceEnd 101"])
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval, "a yes is used once")
        XCTAssertEqual(mac.acted.count, 2)
        XCTAssertEqual(send(nil, server, id).0, .unknownCall)
        XCTAssertEqual(send(.perform(number), server, 99).0, .notConnected)
    }

    /// The names are in the dialog and nowhere else.
    /// #3678: not by the act of the others, with what was found at add, and the log has no address.
    func testAConnectionIsClosedByItsOwnWay() throws {
        let mac = Mac(), server = server(mac), id = try XCTUnwrap(server.connect(user: 501))
        let number = approved(server, id, [100], .close(5))
        XCTAssertEqual(mac.prompts, ["Prosper wants to close one connection.\nTo: 192.0.2.7, port 993\nProgram: secret-name 100 (root)"])
        XCTAssertEqual(mac.acted, [])
        XCTAssertEqual(perform(number, server, id), [.stillThere])
        XCTAssertEqual(mac.acted, ["close true 100"])
        XCTAssertEqual(mac.log.suffix(2), ["approval kind=close value=5 pids=100 done", "action kind=close value=5 pid=100 stillThere errno=65"])
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval, "one yes, one connection")
    }

    func testTheLogHasNumbersOnly() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(errno: EIO)
        XCTAssertEqual(perform(approved(server, id, [100, 101]), server, id), [.unreadable, .unreadable])
        mac.set(answer: errAuthorizationCanceled)
        XCTAssertEqual(send(.approve(open(server, id, [102], .priority(5)), form()), server, id).0, .declined)
        XCTAssertTrue(mac.prompts.joined().contains("secret-name"), "control")
        XCTAssertEqual(mac.log, ["approval kind=end value=0 pids=100,101 done", "action kind=end value=0 pid=100 unreadable errno=5",
                                 "action kind=end value=0 pid=101 unreadable errno=5", "approval kind=priority value=5 pids=102 declined"])
    }

    func testARefusedProgramEndsTheRequest() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        for (ref, why) in [(Self.ref(9), .notAllowed), (Self.ref(200), .gone), (ProcessRef(pid: 101, uniqueID: 5, pidVersion: 3), .gone), (Self.ref(100), .notAllowed)] as [(ProcessRef, HelperResult)] {
            let number = open(server, id)
            XCTAssertEqual(send(.add(number, ref), server, id).0, why, "\(ref)")
            XCTAssertEqual(send(.add(number, Self.ref(102)), server, id).0, .needsApproval, "told once")
        }
        let many = open(server, id, Array(100..<108))
        XCTAssertEqual(send(.add(many, Self.ref(108)), server, id).0, .tooMany)
        XCTAssertEqual(send(.approve(open(server, id, []), form()), server, id).0, .notAllowed, "no program")
        XCTAssertEqual(mac.times(dialog), 0)
    }

    // MARK: the rule and the version

    func testARuleThatIsNotOursAsksNobody() {
        for other in [["class": "allow"], ReadsRight.rule.merging(["timeout": 300]) { $1 }] as [[String: Any]] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
            mac.set(readBack: other)
            let number = open(server, id)
            XCTAssertEqual(send(.approve(number, form()), server, id).0, .unreadable)
            XCTAssertEqual(mac.times(dialog), 0)
            XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval)
            mac.set(readBack: nil)
            XCTAssertEqual(send(.approve(open(server, id), form()), server, id).0, .done, "the next one is free to ask")
        }
        XCTAssertEqual(HelperRight.allCases.map(\.rawValue), ["eu.illegible.prosper.process.reads", "eu.illegible.prosper.process.act"])
    }

    func testBeforeMacOSNotedTheParent() {
        for (version, want) in [((15, 0), .needsNewerMacOS), ((15, 3), .needsNewerMacOS), ((14, 9), .needsNewerMacOS), ((15, 4), .done), ((26, 0), .done)] as [((Int, Int), HelperResult)] {
            let mac = Mac()
            mac.set(version: version)
            let server = server(mac), id = server.connect(user: 501) ?? 0
            XCTAssertEqual(send(.begin(.end), server, id).0, want, "\(version)")
            XCTAssertEqual(mac.did, want == .done ? ["teams"] : [], "nobody is asked and nothing is looked at")
        }
    }

    /// #3688: the app says it before the question, and both mean the same versions.
    @MainActor func testTheAppKnowsTheSameVersions() {
        for (major, minor) in [(14, 9), (15, 0), (15, 3), (15, 4), (15, 5), (16, 0), (26, 0), (27, 3)] {
            var acting = ProcessHelperActing.untouched
            acting.system = .init(majorVersion: major, minorVersion: minor, patchVersion: 0)
            let why = HelperActingTests.Wire().client(system: acting.system).whyNoActs
            XCTAssertEqual(why, acting.knowsParents ? nil : "this needs macOS 15.4 or later", "\(major).\(minor)")
        }
    }

    // MARK: before, during and after the question

    func testEachCallBeforeDuringAndAfterTheQuestion() {
        let mac = Mac(), server = server(mac), ids = (0..<2).map { _ in server.connect(user: 501) ?? 0 }
        guard let id = ids.first, let other = ids.last else { return }
        for call in [.add(1, Self.ref(100)), .approve(1, form()), .perform(1), .withdraw(1)] as [HelperActCall] {
            XCTAssertEqual(send(call, server, id).0, .needsApproval, "before a begin: \(call.name)")
        }
        let first = open(server, id), number = open(server, id)
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval, "no yes yet")
        XCTAssertEqual(send(.add(first, Self.ref(101)), server, id).0, .needsApproval, "the second begin gave the first one up")
        let mine = open(server, other), held = mac.holdDialog(), answers = asked(mac, server, id, number)
        XCTAssertEqual(send(.begin(.end), server, id).0, .busy)
        XCTAssertEqual(send(.add(number, Self.ref(101)), server, id).0, .busy)
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .busy)
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval)
        XCTAssertEqual(send(.approve(mine, form()), server, other).0, .busy, "one dialog in the whole helper")
        for call in [.withdraw(number), .perform(number)] as [HelperActCall] { XCTAssertEqual(send(call, server, other).0, .needsApproval, "not its request") }
        XCTAssertEqual(answers.results, [])
        held.signal()
        wait("the yes") { answers.results == [.done] }
        XCTAssertEqual(send(.add(number, Self.ref(101)), server, id).0, .needsApproval, "nothing comes to what was approved")
        XCTAssertEqual(send(.perform(number), server, other).0, .needsApproval)
        XCTAssertEqual(mac.acted, [])
        XCTAssertEqual(perform(number, server, id), [.done])
        mac.letDialogsGo()
        XCTAssertEqual(send(.approve(mine, form()), server, other).0, .done, "its request was still there")
    }

    func testWithdrawnWhileTheDialogIsThere() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        let number = open(server, id), held = mac.holdDialog(), answers = asked(mac, server, id, number)
        XCTAssertEqual(send(.withdraw(number), server, id).0, .done)
        XCTAssertEqual(answers.results, [.needsApproval], "told at once, not when the person has answered")
        XCTAssertEqual(send(.withdraw(number), server, id).0, .needsApproval)
        XCTAssertEqual(send(.approve(open(server, id), form()), server, id).0, .busy, "macOS still shows it")
        held.signal()
        heard(mac, server, id)
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval, "a late yes counts for nothing")
        XCTAssertEqual(answers.results, [.needsApproval], "answered once")
        XCTAssertEqual(mac.log.first, "approval kind=end value=0 pids=100 needsApproval")
    }

    /// The switch and an action wait for the same dialog.
    func testTheSwitchAsksMeanwhile() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = open(server, id), held = mac.holdDialog(), on = Answers()
        server.setReads(true, form(), from: id) { on.take($0, nil) }
        wait("its dialog") { mac.times("ask eu.illegible.prosper.process.reads") == 1 }
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .busy)
        held.signal()
        wait("on") { on.results == [.done] }
        let answers = asked(mac, server, id, number), again = Answers()
        server.setReads(true, form(), from: id) { again.take($0, nil) }
        wait("the other way round") { again.results == [.busy] }
        held.signal()
        wait("the yes") { answers.results == [.done] }
    }

    // MARK: times

    func testAYesThatComesTooLate() {
        for (seconds, want) in [(119, .done), (121, .timeout)] as [(UInt64, HelperResult)] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = open(server, id), held = mac.holdDialog()
            let answers = asked(mac, server, id, number)
            mac.pass(seconds: seconds)
            held.signal()
            wait("the answer") { answers.results == [want] }
            XCTAssertEqual(send(.perform(number), server, id).0, want == .done ? .done : .needsApproval)
        }
    }

    func testNobodyAnswersInTime() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = open(server, id), held = mac.holdDialog()
        let answers = asked(mac, server, id, number)
        mac.pass(seconds: 121)
        mac.ring(seconds: 121)
        wait("given up by the timer") { answers.results == [.timeout] }
        held.signal()
        heard(mac, server, id)
        XCTAssertEqual(answers.results, [.timeout], "answered once")
    }

    func testAYesLastsThirtySeconds() {
        for (seconds, want) in [(29, .done), (31, .needsApproval)] as [(UInt64, HelperResult)] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = approved(server, id)
            mac.pass(seconds: seconds)
            XCTAssertEqual(send(.perform(number), server, id).0, want)
        }
        // Without a perform the timer takes it away; until then it is there to be withdrawn.
        for (rings, want) in [(false, .done), (true, .needsApproval)] as [(Bool, HelperResult)] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = approved(server, id)
            mac.pass(seconds: 31)
            if rings { mac.ring(seconds: 31) }
            XCTAssertEqual(send(.withdraw(number), server, id).0, want)
        }
    }

    // MARK: who asks

    func testThePersonIsLookedAtBeforeEachCall() {
        for user: uid_t? in [502, nil] {
            for name in HelperActCall.Name.allCases {
                let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
                let number = name == .perform ? approved(server, id) : open(server, id)
                mac.set(user: user)
                let call: HelperActCall = switch name {
                case .begin: .begin(.end)
                case .add: .add(number, Self.ref(101))
                case .approve: .approve(number, form())
                case .perform: .perform(number)
                case .withdraw: .withdraw(number)
                case .addJob: .addJob(number, HelperJobKey(label: "com.example.a"))
                }
                XCTAssertEqual(send(call, server, id).0, .wrongUser, "\(name)")
                XCTAssertEqual(mac.acted, [])
                mac.set(user: 501)
                XCTAssertEqual(send(.withdraw(number), server, id).0, .needsApproval, "what was asked before has ended")
            }
        }
    }

    func testAnotherPersonSitsDownDuringTheQuestion() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = open(server, id), held = mac.holdDialog()
        let answers = asked(mac, server, id, number)
        mac.set(user: 502)
        held.signal()
        wait("the answer") { answers.results == [.wrongUser] }
        mac.set(user: 501)
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval)
    }

    func testAnotherPersonSitsDownBetweenTwoPrograms() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = approved(server, id, [100, 101, 102])
        mac.whenActing { [weak mac] _ in mac?.set(user: 502) }
        XCTAssertEqual(perform(number, server, id), [.done, .wrongUser, .wrongUser])
        XCTAssertEqual(mac.acted, ["end 100"])
        XCTAssertEqual(mac.log.suffix(2), ["action kind=end value=0 pid=101 wrongUser errno=0", "action kind=end value=0 pid=102 wrongUser errno=0"])
    }

    func testTheConnectionCloses() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, other = server.connect(user: 501) ?? 0
        let ready = approved(server, id)
        server.disconnect(id)
        XCTAssertEqual(send(.perform(ready), server, id).0, .notConnected)
        XCTAssertEqual(send(.perform(ready), server, other).0, .needsApproval, "a yes belongs to its connection")
        let number = open(server, other), held = mac.holdDialog(), answers = asked(mac, server, other, number)
        server.disconnect(other)
        wait("given up") { answers.results == [.notConnected] }
        let third = server.connect(user: 501) ?? 0
        held.signal()
        heard(mac, server, third)
        XCTAssertEqual(mac.acted, [])
        XCTAssertEqual(answers.results, [.notConnected], "answered once")
    }

    func testTheHelperEnds() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, other = server.connect(user: 501) ?? 0
        let number = approved(server, id, [100, 101]), acting = mac.holdActs(), done = Answers()
        let held = mac.holdDialog(), answers = asked(mac, server, other, open(server, other))
        server.act(.perform(number), from: id) { done.take($0, $1) }
        wait("the first act") { mac.acted.count == 1 }
        server.stop()
        wait("the question") { answers.results == [.notConnected] }
        XCTAssertEqual(mac.ended, [], "an act is being done")
        acting.signal()
        wait("the end") { mac.ended == [.term] }
        XCTAssertEqual(done.data.flatMap(HelperActAnswer.results), [.done, .notConnected])
        XCTAssertEqual(mac.acted.count, 1)
        held.signal()
    }

    // MARK: the switch

    func testTheSwitchIsNoCondition() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, read = Answers(), number = approved(server, id)
        server.ask(.threads(Self.ref(100)), from: id) { read.take($0, $1) }
        wait("the read") { read.results == [.switchedOff] }
        XCTAssertEqual(perform(number, server, id), [.done], "off already: an act goes on")
        mac.set(answer: errAuthorizationCanceled)
        XCTAssertEqual(send(.approve(open(server, id), form()), server, id).0, .declined)
    }

    func testTurningTheReadsOffEndsWhatIsAskedAndApproved() {
        let mac = Mac(), server = server(mac), ids = (0..<2).map { _ in server.connect(user: 501) ?? 0 }, off = Answers()
        guard let id = ids.first, let other = ids.last else { return }
        let ready = approved(server, other), number = open(server, id), held = mac.holdDialog(), answers = asked(mac, server, id, number)
        server.setReads(false, HelperForm(0, 0, 0, 0), from: id) { off.take($0, nil) }
        wait("off") { off.results == [.done] }
        XCTAssertEqual(answers.results, [.switchedOff])
        held.signal()
        heard(mac, server, id)
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval)
        XCTAssertEqual(send(.perform(ready), server, other).0, .needsApproval)
        XCTAssertEqual(mac.acted, [])
    }

    // MARK: the queues

    func testAReadIsAnsweredWhileAnActHangs() {
        let mac = Mac()
        mac.set(.on(user: 501))
        let server = server(mac), id = server.connect(user: 501) ?? 0, number = approved(server, id), held = mac.holdActs(), done = Answers(), read = Answers()
        server.act(.perform(number), from: id) { done.take($0, $1) }
        wait("the act") { mac.acted.count == 1 }
        server.ask(.threads(Self.ref(100)), from: id) { read.take($0, $1) }
        wait("the read") { read.results == [.done] }
        XCTAssertEqual(done.results, [])
        // Nine more may wait; what comes then is refused at once.
        let more = Answers()
        for _ in 0..<12 { server.act(.withdraw(number), from: id) { more.take($0, $1) } }
        wait("three are refused") { more.results == [.busy, .busy, .busy] }
        held.signal()
        wait("the act has ended") { done.results == [.done] }
        wait("the others") { more.results.count == 12 }
        XCTAssertEqual(more.results.filter { $0 == .needsApproval }.count, 9)
        XCTAssertEqual(send(.withdraw(number), server, id).0, .needsApproval, "there is room again")
    }

    // MARK: in truth

    /// As the same user: the helper's own look and its own act. Only what the child is called and who made it is made up, as a program of
    /// macOS would be refused.
    func testAChildIsEnded() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["120"]
        try child.run()
        addTeardownBlock { if child.isRunning { child.terminate() } }
        let pid = child.processIdentifier
        guard case .found(let ref) = ProcessRef.live(pid) else { return XCTFail("it runs") }
        let mac = Mac()
        var outside = mac.outside
        outside.acting.eyes = { person in
            HelperEyes(ours: getpid(), look: ProcessRef.live, facts: { asked in
                guard asked == ref, case .success = ProcessHelperReads.token(asked) else { return nil }
                var facts = ProgramFacts(ourTeam: "OURTEAM001", person: person, session: .none)
                (facts.signature, facts.team, facts.user, facts.path) = (.valid, "STRANGER01", getuid(), "/Applications/Practice.app")
                return facts
            }, teams: { [] })
        }
        outside.acting.act = { action, asked in asked == ref ? ProcessHelperActs.act(action, asked) : (.notAllowed, 0) }
        let server = server(mac, outside), id = server.connect(user: 501) ?? 0
        let (begun, data) = send(.begin(.end), server, id), number = data.flatMap(HelperActAnswer.request) ?? 0
        XCTAssertEqual(begun, .done)
        XCTAssertEqual(send(.add(number, ref), server, id).0, .done)
        XCTAssertEqual(send(.approve(number, form()), server, id).0, .done)
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(perform(number, server, id), [.done])
        guard mac.log.last == "action kind=end value=0 pid=\(pid) done errno=0" else { return XCTFail("\(mac.log)") }
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGTERM)
    }

    // MARK: through XPC, in this process

    private func proxy(_ listener: NSXPCListener, _ interface: Protocol, _ failed: @escaping @Sendable () -> Void = { XCTFail("no answer") }) -> (NSXPCConnection, Any) {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: interface)
        connection.resume()
        return (connection, connection.remoteObjectProxyWithErrorHandler { _ in failed() })
    }

    func testTheGroupThroughXPC() throws {
        let mac = Mac()
        mac.set(user: getuid())
        let server = server(mac), listener = NSXPCListener.anonymous(), door = ProcessHelperListener(server, requirement: try ownCodeRequirement())
        door.serve(listener)
        defer { listener.invalidate() }
        let (connection, far) = proxy(listener, ProcessHelperProtocol.self), helper = try XCTUnwrap(far as? ProcessHelperProtocol)
        defer { connection.invalidate() }
        func tell(_ groups: UInt32, _ number: UInt32, _ count: UInt32, _ values: [UInt64], line: UInt = #line) -> (HelperResult?, Data?) {
            let all = values + [0, 0, 0, 0, 0], answers = Answers()
            helper.act(groups: groups, number: number, count: count, first: all[0], second: all[1], third: all[2], fourth: all[3], fifth: all[4]) { answers.take($0, $1) }
            wait("an answer", line: line) { !answers.results.isEmpty }
            return (answers.results.first ?? nil, answers.data)
        }
        for (groups, number, count) in [(1, 1, 2), (3, 1, 2), (2, 9, 2), (2, 1, 6), (2, 1, .max), (2, 1, 1), (2, 1, 3)] as [(UInt32, UInt32, UInt32)] {
            XCTAssertEqual(tell(groups, number, count, [1, 0]).0, .unknownCall, "\(groups) \(number) \(count)")
        }
        let (begun, data) = tell(2, 1, 2, [1, 0, 77, 88]), number = data.flatMap(HelperActAnswer.request) ?? 0
        XCTAssertEqual(begun, .done, "what stands beside the count is not looked at, as with the reads")
        XCTAssertEqual(tell(2, 2, 4, HelperActCall.add(number, Self.ref(100)).values).0, .done)
        XCTAssertEqual(tell(2, 3, 5, HelperActCall.approve(number, HelperForm(1, 2, 3, 4)).values).0, .done)
        let (done, results) = tell(2, 4, 1, [number])
        XCTAssertEqual(done, .done)
        XCTAssertEqual(results.flatMap(HelperActAnswer.results), [.done])
        XCTAssertEqual(mac.acted, ["end 100"])
        withExtendedLifetime(door) {}
    }

    /// The app of version 2 has never heard of the group: its calls go on as they were.
    func testAnOlderAppAtThisHelper() throws {
        let mac = Mac()
        mac.set(user: getuid())
        mac.set(.on(user: getuid()))
        let server = server(mac), listener = NSXPCListener.anonymous(), door = ProcessHelperListener(server, requirement: try ownCodeRequirement())
        door.serve(listener)
        defer { listener.invalidate() }
        let (connection, far) = proxy(listener, HelperProtocolOfVersionTwo.self), helper = try XCTUnwrap(far as? HelperProtocolOfVersionTwo)
        defer { connection.invalidate() }
        let info = Answers(), read = Answers(), off = Answers()
        helper.helperInfo { version, groups in
            XCTAssertEqual(version, 6)
            info.take(Int32(groups & HelperCall.reads == 0 ? 1 : 0), nil)
        }
        helper.ask(groups: 1, number: 1, count: 0, first: 0, second: 0, third: 0, fourth: 0) { read.take($0, $1) }
        wait("the read") { read.results == [.done] }      // off takes the answer of one that runs
        helper.setReads(on: false, first: 0, second: 0, third: 0, fourth: 0) { off.take($0, nil) }
        wait("all three") { [info, read, off].allSatisfy { $0.results == [.done] } }
        XCTAssertEqual(read.data, Data([1]))
        withExtendedLifetime(door) {}
    }

    /// This app at a helper of version 2: the version and the reads come as before. An act there does nothing and is no answer.
    func testThisAppAtAnOlderHelper() async throws {
        let old = HelperOfVersionTwo(), listener = NSXPCListener.anonymous()
        listener.delegate = old
        listener.resume()
        defer { listener.invalidate() }
        let door = listener.endpoint, requirement = try ownCodeRequirement(), flag = await raisedHelperFlag()
        let client = ProcessHelperClient(flag, limit: 20, pause: 0) { HelperLine.over(NSXPCConnection(listenerEndpoint: door), requirement, $0) }
        let info = await client.info(), reply = await client.ask(.processNumbers), off = await client.setReads(false)
        XCTAssertEqual(info, HelperInfo(version: 2, groups: 1))
        XCTAssertEqual(reply?.result, .done)
        XCTAssertEqual(off, .done)
        client.end()
        XCTAssertEqual((info?.groups ?? 0) & HelperAction.group, 0, "what the app has to look at before it asks")

        let failed = Answers(), told = Answers()
        let (connection, far) = proxy(listener, ProcessHelperProtocol.self) { failed.take(0, nil) }
        defer { connection.invalidate() }
        try XCTUnwrap(far as? ProcessHelperProtocol).act(groups: 2, number: 1, count: 2, first: 1, second: 0, third: 0, fourth: 0, fifth: 0) { told.take($0, $1) }
        await eventually("macOS says that there is no such call") { !failed.results.isEmpty }
        XCTAssertEqual(told.results, [])
    }
}

/// ProcessHelperProtocol as it was before #3662. The names of its calls are what crosses the border.
@objc private protocol HelperProtocolOfVersionTwo {
    func helperInfo(reply: @escaping @Sendable (_ version: Int32, _ groups: UInt32) -> Void)
    func ask(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64,
             reply: @escaping @Sendable (_ result: Int32, _ data: Data?) -> Void)
    func setReads(on: Bool, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, reply: @escaping @Sendable (_ result: Int32) -> Void)
}

private final class HelperOfVersionTwo: NSObject, HelperProtocolOfVersionTwo, NSXPCListenerDelegate, Sendable {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: HelperProtocolOfVersionTwo.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }
    func helperInfo(reply: @escaping @Sendable (Int32, UInt32) -> Void) { reply(2, 1) }
    func ask(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64,
             reply: @escaping @Sendable (Int32, Data?) -> Void) { reply(0, HelperFrame.Writer(HelperCall.Name.processNumbers.limits).data) }
    func setReads(on: Bool, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, reply: @escaping @Sendable (Int32) -> Void) { reply(0) }
}
