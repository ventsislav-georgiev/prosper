import Darwin
import Foundation
@testable import ProcessHelperCore
@testable import ProcessHelperService
import ProtectedPrograms
import Security
import XCTest

/// #3677: clearing the memory caches, from the numbers to the tool, with a made-up macOS: the true tool is never started, no dialog
/// appears, and the only true children are a shell of the row's own.
final class ProcessHelperPurgeTests: XCTestCase {
    private static func ref(_ pid: Int32) -> ProcessRef { ProcessRef(pid: pid, uniqueID: UInt64(pid) + 1_000, pidVersion: 3) }

    /// Everything only under the lock.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var clock: UInt64 = 5_000_000_000, user: uid_t? = 501, rule: [String: Any]?
        private var lines: [String] = [], ends = 0, texts: [String] = [], sent: [Int32] = [], started = 0, acted = 0
        private var obeys: Set<Int32> = [], status: Int32?, command: [String]?, failure: Int32 = 0, version = (26, 0), pid: Int32 = 0

        func set(user: uid_t?) { lock.withLock { self.user = user } }
        func set(version: (Int, Int)) { lock.withLock { self.version = version } }
        /// nil: it runs until it gets a signal of `obeys`.
        func set(status: Int32?, obeys: Set<Int32> = []) { lock.withLock { (self.status, self.obeys) = (status, obeys) } }
        func fail(_ errno: Int32) { lock.withLock { failure = errno } }
        /// A true child in its place.
        func use(_ script: String) { lock.withLock { command = ["-c", script] } }
        func pass(_ seconds: Double) { lock.withLock { clock += UInt64(seconds * 1e9) } }
        var log: [String] { lock.withLock { lines } }
        var ended: Int { lock.withLock { ends } }
        var prompts: [String] { lock.withLock { texts } }
        var signals: [Int32] { lock.withLock { sent } }
        var starts: Int { lock.withLock { started } }
        var acts: Int { lock.withLock { acted } }
        var child: Int32 { lock.withLock { pid } }

        var purge: PurgeOutside {
            PurgeOutside(spawn: { told in
                let (failure, command) = self.lock.withLock { self.started += 1; return (self.failure, self.command) }
                if failure != 0 { return (nil, failure) }
                if let command {
                    let made = DiskTraceOutside.start("/bin/sh", command, ended: told)
                    self.lock.withLock { self.pid = made.child?.pid ?? 0 }
                    return made
                }
                return (DiskTraceChild(pid: 4_242, read: { _, _ in usleep(1_000); return 0 }, hasEnded: {
                    guard let status = self.lock.withLock({ self.status }) else { return false }
                    told(status)
                    return true
                }, close: {}), 0)
            }, signal: { pid, signal in
                let isTrue = self.lock.withLock { () -> Bool in
                    self.sent.append(signal)
                    if self.command == nil, self.obeys.contains(signal) { self.status = signal }
                    return self.command != nil && pid == self.pid && pid > 1
                }
                if isTrue { _ = kill(pid, signal) }
            })
        }

        var outside: ProcessHelperOutside {
            let version = lock.withLock { self.version }
            return ProcessHelperOutside(
                now: { self.lock.withLock { self.clock } }, userAtScreen: { self.lock.withLock { self.user } }, reads: { .off }, save: { _ in 0 },
                right: ReadsRightOutside(
                    set: { _, rule in
                        self.lock.lock()
                        defer { self.lock.unlock() }
                        self.rule = rule
                        return errAuthorizationSuccess
                    },
                    get: { _ in
                        self.lock.lock()
                        defer { self.lock.unlock() }
                        return self.rule
                    },
                    ask: { right, _, text in self.lock.withLock { self.texts.append("\(right.rawValue): \(text)") }; return errAuthorizationSuccess },
                    remove: { _ in errAuthorizationSuccess }),
                acting: ProcessHelperActing(system: .init(majorVersion: version.0, minorVersion: version.1, patchVersion: 0), eyes: { person in
                    HelperEyes(ours: 9, look: { .found(ProcessHelperPurgeTests.ref($0)) }, facts: { _ in
                        var facts = ProgramFacts(ourTeam: "OURTEAM001", person: person, session: .none)
                        (facts.signature, facts.team, facts.user, facts.path) = (.valid, "STRANGER01", 501, "/Applications/Practice.app")
                        return facts
                    }, teams: { [] })
                }, act: { _, _ in self.lock.withLock { self.acted += 1 }; return (.done, 0) }, later: { _, _ in }),
                look: { .found(ProcessHelperPurgeTests.ref($0)) }, read: { _, _ in HelperReading(result: .done) }, purge: purge,
                log: { line in self.lock.withLock { self.lines.append(line.text) } }, end: { _ in self.lock.withLock { self.ends += 1 } })
        }
    }

    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(HelperResult?, Data?)] = []
        func take(_ result: Int32, _ data: Data?) { lock.withLock { all.append((HelperResult(rawValue: result), data)) } }
        var last: (HelperResult?, Data?)? { lock.withLock { all.last } }
    }

    private var lastForm: UInt64 = 0
    private func server(_ mac: Mac, endTime: DispatchTimeInterval = .seconds(60)) -> ProcessHelperServer {
        ProcessHelperServer(mac.outside, ours: 9, idleTime: .seconds(60), endTime: endTime)
    }
    private func wait(_ what: String, line: UInt = #line, _ until: () -> Bool) {
        let end = Date() + 30
        while !until() {
            guard Date() < end else { return XCTFail("not in time: \(what)", line: line) }
            usleep(2_000)
        }
    }
    private func send(_ call: HelperActCall?, _ server: ProcessHelperServer, _ id: UInt64, line: UInt = #line) -> (HelperResult?, Data?) {
        let answers = Answers()
        server.act(call, from: id) { answers.take($0, $1) }
        wait("an answer", line: line) { answers.last != nil }
        return answers.last ?? (nil, nil)
    }
    private func begin(_ server: ProcessHelperServer, _ id: UInt64, _ action: HelperAction = .purge, line: UInt = #line) -> UInt64 {
        let (result, data) = send(.begin(action), server, id, line: line)
        XCTAssertEqual(result, .done, line: line)
        return data.flatMap(HelperActAnswer.request) ?? 0
    }
    private func approve(_ number: UInt64, _ server: ProcessHelperServer, _ id: UInt64, line: UInt = #line) -> HelperResult? {
        lastForm += 1
        return send(.approve(number, HelperForm(lastForm, 0, 0, 0)), server, id, line: line).0
    }
    private func approved(_ server: ProcessHelperServer, _ id: UInt64, line: UInt = #line) -> UInt64 {
        let number = begin(server, id, line: line)
        XCTAssertEqual(approve(number, server, id, line: line), .done, line: line)
        return number
    }
    private func perform(_ number: UInt64, _ server: ProcessHelperServer, _ id: UInt64, line: UInt = #line) -> [HelperResult]? {
        send(.perform(number), server, id, line: line).1.flatMap(HelperActAnswer.results)
    }

    // MARK: what is started

    func testTheToolAndItsWords() throws {
        XCTAssertEqual(PurgeOutside.path, "/usr/sbin/purge")
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProcessHelperService").standardized
        let run = try String(contentsOf: dir.appendingPathComponent("PurgeRun.swift"), encoding: .utf8)
        XCTAssertEqual(run.components(separatedBy: "DiskTraceOutside.start(path, [], ended: $0)").count, 2, "no argument, and nothing of a caller")
        XCTAssertEqual(run.components(separatedBy: ".start(").count, 2, "one place starts it")
        let daemon = try String(contentsOf: dir.appendingPathComponent("ProcessHelperDaemon.swift"), encoding: .utf8)
        XCTAssertEqual(daemon.components(separatedBy: "purge: .live,").count, 2, "the program has the true one")
    }

    // MARK: the whole way

    func testFromTheRequestToTheTool() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(status: 0)
        XCTAssertEqual(send(HelperActCall(groups: 2, number: 1, values: [5, 1]), server, id).0, .unknownCall, "no value")
        let number = approved(server, id)
        XCTAssertEqual(mac.prompts, ["eu.illegible.prosper.process.act: Prosper wants to clear this Mac's memory caches. Programs then read their files from the disk again, so this Mac is slower for a moment."])
        XCTAssertEqual(mac.starts, 0, "a yes alone does nothing")
        XCTAssertEqual(perform(number, server, id), [.done])
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval, "a yes is used once")
        XCTAssertEqual([mac.starts, mac.acts, mac.signals.count], [1, 0, 0])
        XCTAssertEqual(mac.log, ["approval kind=purge value=0 pids= done", "purge end status=0", "action kind=purge value=0 pid=0 done errno=0"])
    }

    /// Of all kinds this one alone goes without a program, and it takes none.
    func testOnlyThisKindGoesWithoutAProgram() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(status: 0)
        for action in [HelperAction.end, .forceEnd, .priority(3), .background(true)] {
            let number = begin(server, id, action)
            XCTAssertEqual(approve(number, server, id), .notAllowed, "\(action)")
            XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval, "\(action)")
        }
        XCTAssertEqual(mac.prompts, [], "nobody was asked")
        let number = begin(server, id)
        XCTAssertEqual(send(.add(number, Self.ref(100)), server, id).0, .notAllowed)
        XCTAssertEqual(approve(number, server, id), .needsApproval, "the request has ended")
        let bare = begin(server, id)
        XCTAssertEqual(send(.perform(bare), server, id).0, .needsApproval, "without a yes")
        XCTAssertEqual([mac.starts, mac.acts, mac.prompts.count], [0, 0, 0])
    }

    /// A grant runs once, and one of another kind never this way.
    func testAGrantOfAnotherKindRunsNothingAlone() throws {
        var gate = HelperGate(ours: 9), grants = HelperGrants(), questions = HelperQuestions()
        gate.userAtScreen = 501
        XCTAssertEqual(gate.connect(1, user: 501), .done)
        let caller = try XCTUnwrap(gate.caller(1).1), eyes = Mac().outside.acting.eyes(501)
        for (kind, want) in [(UInt32(1), [HelperResult.needsApproval, .needsApproval]), (5, [.done, .needsApproval])] {
            let (_, number) = grants.begin(kind: kind, value: 0, from: caller, now: 0, eyes: eyes)
            if kind == 1 { XCTAssertEqual(grants.add(number, Self.ref(100), from: caller, now: 0, eyes: eyes), .done) }
            _ = grants.approve(number, HelperForm(UInt64(kind), 0, 0, 0), from: caller, now: 0, questions: &questions)
            XCTAssertEqual(grants.answered(number, .yes, now: 0, questions: &questions), .done)
            let grant = try XCTUnwrap(grants.perform(number, from: caller, now: 0).1)
            XCTAssertEqual([grant.runAlone(stop: { nil }, act: { .done }), grant.runAlone(stop: { nil }, act: { .done })], want, "\(kind)")
        }
        // The last look before the tool: the person or the connection went after the yes was used.
        let (_, number) = grants.begin(kind: 5, value: 0, from: caller, now: 0, eyes: eyes)
        _ = grants.approve(number, HelperForm(6, 0, 0, 0), from: caller, now: 0, questions: &questions)
        XCTAssertEqual(grants.answered(number, .yes, now: 0, questions: &questions), .done)
        let late = try XCTUnwrap(grants.perform(number, from: caller, now: 0).1)
        var acted = false
        XCTAssertEqual(late.runAlone(stop: { .wrongUser }, act: { acted = true; return .done }), .wrongUser)
        XCTAssertFalse(acted)
    }

    func testWhoLeftOrAnotherPersonStartsNothing() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, other = server.connect(user: 501) ?? 0
        mac.set(status: 0)
        let number = approved(server, id)
        XCTAssertEqual(send(.perform(number), server, other).0, .needsApproval, "of another connection")
        mac.set(user: 502)
        XCTAssertEqual(send(.perform(number), server, id).0, .wrongUser)
        mac.set(user: 501)
        XCTAssertEqual(send(.perform(number), server, id).0, .needsApproval, "it ended with the person")
        let late = approved(server, id)
        mac.pass(31)
        XCTAssertEqual(send(.perform(late), server, id).0, .needsApproval, "older than 30 s")
        let left = approved(server, id)
        server.disconnect(id)
        XCTAssertEqual(send(.perform(left), server, id).0, .notConnected)
        XCTAssertEqual(mac.starts, 0)
    }

    /// No program is judged, so what macOS notes of programs does not matter.
    func testBeforeMacOSNotedTheParent() {
        let mac = Mac()
        mac.set(version: (15, 3))
        mac.set(status: 0)
        let server = server(mac), id = server.connect(user: 501) ?? 0
        XCTAssertEqual(send(.begin(.end), server, id).0, .needsNewerMacOS, "control")
        XCTAssertEqual(perform(approved(server, id), server, id), [.done])
    }

    func testOnceInThirtySecondsInTheWholeHelper() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, other = server.connect(user: 501) ?? 0
        mac.set(status: 0)
        let first = approved(server, id), second = approved(server, other)
        XCTAssertEqual(perform(first, server, id), [.done])
        XCTAssertEqual(perform(second, server, other), [.tooEarly], "asked before, and the other one was faster")
        XCTAssertEqual(mac.starts, 1)
        mac.pass(29.9)
        XCTAssertEqual(send(.begin(.purge), server, id).0, .tooEarly, "nobody is asked for nothing")
        XCTAssertEqual(send(.begin(.end), server, other).0, .done, "the other kinds go on")
        XCTAssertEqual(mac.prompts.count, 2)
        mac.pass(0.1)
        XCTAssertEqual(perform(approved(server, id), server, id), [.done])
        XCTAssertEqual(mac.starts, 2)
    }

    // MARK: how it ends

    func testWhatIsNoGoodEnd() {
        for (status, failure) in [(Int32(3 << 8), Int32(0)), (SIGKILL, 0), (0, ENOENT)] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
            mac.set(status: status)
            mac.fail(failure)
            XCTAssertEqual(perform(approved(server, id), server, id), [.failed], "\(status) \(failure)")
            XCTAssertEqual(mac.log.last, "action kind=purge value=0 pid=0 failed errno=\(failure)")
            XCTAssertEqual(mac.log.contains("purge end status=\(status)"), failure == 0)
            XCTAssertEqual(mac.signals, [], "it ended by itself")
        }
    }

    /// The clock is made up: 20 seconds, the first signal, 2 more, the second.
    func testOneThatTakesTooLong() {
        for obeys in [[SIGINT, SIGKILL], [SIGKILL]] as [Set<Int32>] {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = approved(server, id), answers = Answers()
            mac.set(status: nil, obeys: obeys)
            server.act(.perform(number), from: id) { answers.take($0, $1) }
            wait("its start") { mac.starts == 1 }
            mac.pass(19.9)
            usleep(50_000)
            XCTAssertEqual(mac.signals, [])
            mac.pass(0.1)
            wait("the first signal") { mac.signals == [SIGINT] }
            if !obeys.contains(SIGINT) {
                mac.pass(1.9)
                usleep(50_000)
                XCTAssertEqual(mac.signals, [SIGINT])
                XCTAssertTrue(answers.last == nil, "it goes on, so nothing is told yet")
                mac.pass(0.1)
            }
            wait("the answer") { answers.last != nil }
            XCTAssertEqual(answers.last?.1.flatMap(HelperActAnswer.results), [.failed])
            XCTAssertEqual(mac.signals, obeys.contains(SIGINT) ? [SIGINT] : [SIGINT, SIGKILL])
        }
    }

    /// Also when the second signal does not help at once.
    func testTheHelperEndsAfterItsChild() {
        let mac = Mac(), server = server(mac, endTime: .milliseconds(20)), id = server.connect(user: 501) ?? 0, number = approved(server, id)
        mac.set(status: nil)
        server.act(.perform(number), from: id) { _, _ in }
        wait("its start") { mac.starts == 1 }
        server.stop()
        wait("the first signal") { mac.signals == [SIGINT] }
        mac.pass(2)
        wait("the second signal") { mac.signals == [SIGINT, SIGKILL] }
        usleep(200_000)
        XCTAssertEqual(mac.ended, 0, "the child is still there")
        mac.set(status: SIGKILL)
        wait("its end") { mac.ended > 0 }
        XCTAssertEqual(mac.signals, [SIGINT, SIGKILL])
    }

    /// The helper ended between the yes and the tool.
    func testNothingBeginsOnceTheHelperEnds() {
        let mac = Mac(), run = PurgeRun(mac.purge, now: { 1 }, log: { _ in })
        mac.set(status: 0)
        run.stop()
        XCTAssertTrue(run.run() == (.notConnected, 0))
        XCTAssertEqual(mac.starts, 0)
        XCTAssertFalse(run.isRunning)
    }

    // MARK: a true child

    private func isGone(_ pid: Int32) -> Bool { pid > 1 && waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD }

    func testATrueChildAndItsStatus() {
        for (script, want, line) in [("exit 0", HelperResult.done, "purge end status=0"), ("exit 3", .failed, "purge end status=768")] {
            let mac = Mac(), lines = Mac()
            mac.use(script)
            let run = PurgeRun(mac.purge, now: { 1 }, log: { line in lines.outside.log(line) })
            XCTAssertTrue(run.run() == (want, 0), script)
            XCTAssertEqual(lines.log, [line])
            XCTAssertTrue(isGone(mac.child), "no dead child is left")
        }
    }

    func testATrueChildThatDoesNotListen() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, number = approved(server, id), answers = Answers()
        let listens = FileManager.default.temporaryDirectory.appendingPathComponent("purge-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: listens) }
        // It fills the pipe first: what nobody reads would hold it up. The file says that the shell is past its `trap`.
        mac.use("trap '' INT; : > '\(listens.path)'; /usr/bin/head -c 200000 /dev/zero; exec /bin/sleep 120")
        server.act(.perform(number), from: id) { answers.take($0, $1) }
        wait("its start") { mac.child > 1 && FileManager.default.fileExists(atPath: listens.path) }
        mac.pass(20)
        wait("the first signal") { mac.signals == [SIGINT] }
        mac.pass(2)
        wait("its end") { answers.last != nil }
        XCTAssertEqual(answers.last?.1.flatMap(HelperActAnswer.results), [.failed])
        XCTAssertEqual(mac.signals, [SIGINT, SIGKILL])
        XCTAssertTrue(isGone(mac.child))
    }
}
