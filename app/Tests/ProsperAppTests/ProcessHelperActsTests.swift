import Darwin
@testable import ProcessHelperCore
@testable import ProcessHelperService
import ProsperControl
import ProtectedPrograms
import XCTest

/// #3654: the acting side of the root helper. Made-up kernels, and real calls for a child of the test's own alone.
final class ProcessHelperActsTests: XCTestCase {
    private let ref = ProcessRef(pid: 100, uniqueID: 100, pidVersion: 7)
    private let all: [HelperAction] = [.end, .forceEnd, .priority(7), .background(true), .background(false)]

    /// What was asked of the kernel, in order.
    private final class Made {
        var did: [String] = []
        /// The answers about the token, one after another; the last one stays.
        var tokens: [POSIXErrorCode?] = [nil]
        var answer: Int32 = 0
        var kernel: ProcessHelperActs.Kernel {
            .init(token: { ref in
                self.did.append("token \(ref.pid)")
                let why = self.tokens.count > 1 ? self.tokens.removeFirst() : self.tokens.first ?? nil
                return why.map { .failure(POSIXError($0)) } ?? .success(Data([7]))
            }, signal: { token, signal in
                self.did.append("signal \(signal) \(Array(token))")
                return self.answer
            }, priority: { which, pid, value in
                self.did.append("priority \(which) \(pid) \(value)")
                return self.answer
            })
        }
    }

    func testWhatEachKindAsks() {
        let calls = ["signal 15 [7]", "signal 9 [7]", "priority \(PRIO_PROCESS) 100 7", "priority \(PRIO_DARWIN_PROCESS) 100 \(PRIO_DARWIN_BG)",
                     "priority \(PRIO_DARWIN_PROCESS) 100 0"]
        for (action, call) in zip(all, calls) {
            let made = Made()
            let (result, why) = ProcessHelperActs.act(action, ref, made.kernel)
            XCTAssertEqual(result, .done)
            XCTAssertEqual(why, 0)
            XCTAssertEqual(made.did, ["token 100", call] + (call.hasPrefix("signal") ? [] : ["token 100"]))
        }
    }

    func testEachErrno() {
        for action in all {
            for (why, want) in [(ESRCH, .gone), (EPERM, .protectedByMacOS), (EACCES, .unreadable), (EINVAL, .unreadable), (EIO, .unreadable)] as [(Int32, HelperResult)] {
                let made = Made()
                made.answer = why
                let (result, number) = ProcessHelperActs.act(action, ref, made.kernel)
                XCTAssertEqual(result, want, "\(action) \(why)")
                XCTAssertEqual(number, why)
            }
        }
    }

    /// It ended, did an exec, or its number is another program's: for all three there is no token of this start.
    func testWithoutATokenNothingIsDone() {
        for action in all {
            for (why, want) in [(.ESRCH, .gone), (.EPERM, .protectedByMacOS), (.EIO, .unreadable)] as [(POSIXErrorCode, HelperResult)] {
                let made = Made()
                made.tokens = [why]
                XCTAssertEqual(ProcessHelperActs.act(action, ref, made.kernel).result, want)
                XCTAssertEqual(made.did, ["token 100"], "\(action)")
            }
        }
    }

    func testAnotherProgramUnderThePriority() {
        for action in all.suffix(3) {
            for answer in [0, EPERM, EACCES] {
                let made = Made()
                (made.tokens, made.answer) = ([nil, .ESRCH], answer)
                XCTAssertEqual(ProcessHelperActs.act(action, ref, made.kernel).result, .gone, "what was said was said of another one")
                XCTAssertEqual(made.did.count, 3, "it is not put back by number")
            }
            let made = Made()
            made.tokens = [nil, .EPERM]
            XCTAssertEqual(ProcessHelperActs.act(action, ref, made.kernel).result, .done, "it is still there: macOS only gives no token")
        }
    }

    // MARK: real, a child of its own

    private func look(_ pid: Int32) throws -> ProcessRef {
        guard case .found(let ref) = ProcessRef.live(pid) else { throw POSIXError(.ESRCH) }
        return ref
    }
    private func child(_ program: String = "/bin/sleep", _ arguments: [String] = ["120"], _ input: Any? = nil) throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: program)
        child.arguments = arguments
        if let input { child.standardInput = input }
        try child.run()
        addTeardownBlock { if child.isRunning { child.terminate() } }
        return child
    }

    func testAChildIsEndedByItsToken() throws {
        for (action, signal) in [(.end, SIGTERM), (.forceEnd, SIGKILL)] as [(HelperAction, Int32)] {
            let child = try child(), ref = try look(child.processIdentifier)
            let (result, why) = ProcessHelperActs.act(action, ref)
            XCTAssertEqual(result, .done)
            XCTAssertEqual(why, 0)
            guard result == .done else { continue }
            child.waitUntilExit()
            XCTAssertEqual(child.terminationReason, .uncaughtSignal)
            XCTAssertEqual(child.terminationStatus, signal)
            XCTAssertEqual(ProcessHelperActs.act(action, ref).result, .gone, "it has ended")
        }
    }

    /// The token of before the exec, as if it happened between the token and the signal: macOS itself says no.
    func testAChildThatDidAnExecIsLeftAlone() async throws {
        let hold = Pipe(), child = try child("/bin/sh", ["-c", "read x; exec /bin/sleep 120"], hold)
        let pid = child.processIdentifier, before = try look(pid), token = ProcessHelperReads.token(before)
        XCTAssertTrue((try? token.get()) != nil, "control")
        try hold.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        await eventually("the exec") { ProcessRef.live(pid) != .found(before) }
        var kernel = ProcessHelperActs.Kernel()
        XCTAssertEqual(ProcessHelperActs.act(.forceEnd, before, kernel).result, .gone)
        kernel.token = { _ in token }
        let (result, why) = ProcessHelperActs.act(.forceEnd, before, kernel)
        XCTAssertEqual(result, .gone)
        XCTAssertEqual(why, ESRCH)
        XCTAssertEqual(ProcessHelperActs.act(.priority(5), before).result, .gone)
        XCTAssertEqual(getpriority(PRIO_PROCESS, id_t(pid)), getpriority(PRIO_PROCESS, 0), "as it was")
        let now = try look(pid)
        XCTAssertEqual(now.uniqueID, before.uniqueID)
        XCTAssertNotEqual(now.pidVersion, before.pidVersion)
        XCTAssertTrue(child.isRunning)
    }

    func testThePriorityOfAChild() throws {
        let child = try child(), ref = try look(child.processIdentifier)
        XCTAssertEqual(ProcessHelperActs.act(.priority(20), ref).result, .done)
        XCTAssertEqual(getpriority(PRIO_PROCESS, id_t(ref.pid)), 20)
        if getuid() != 0 {
            let (result, why) = ProcessHelperActs.act(.priority(0), ref)
            XCTAssertEqual(result, .unreadable, "only root may go back")
            XCTAssertEqual(why, EACCES)
        }
        for isOn in [true, false] { XCTAssertEqual(ProcessHelperActs.act(.background(isOn), ref).result, .done) }
    }

    /// Comments too. The list of ProcessHelperServiceSourceTests has the words it may use.
    func testNoSignalGoesByNumber() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProcessHelperService/ProcessHelperActs.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        for word in ["kill(", "killpg(", "terminate(", "sigqueue", "delegate("] { XCTAssertFalse(text.contains(word), word) }
        XCTAssertEqual(text.components(separatedBy: "proc_signal_with_audittoken(").count, 2, "the one way")
    }
}

/// #3654: where a program stands in the sessions, as the helper finds it. Made-up lists; one look at the real one.
final class ProcessHelperEyesTests: XCTestCase {
    private func program(_ pid: Int32, _ parent: Int32, _ name: String = "tool", user: UInt32 = 501, start: Int? = nil, hasEnded: Bool = false,
                         path: String? = nil) -> SessionProgram {
        SessionProgram(id: .init(pid: pid, seconds: start ?? Int(pid), microseconds: 0), parentPID: parent, userID: user, hasEnded: hasEnded, name: name, path: path)
    }
    /// The 56 bytes: the program's own pid version at 32, its parent's at 36.
    private func info(_ version: UInt32, _ parent: UInt32) -> [UInt8] {
        [UInt8](repeating: 0, count: 32) + withUnsafeBytes(of: version) { Array($0) } + withUnsafeBytes(of: parent) { Array($0) } + [UInt8](repeating: 0, count: 16)
    }
    /// launchd's pid version is 5; `strays` were started by another one.
    private func session(_ pid: Int32, _ all: [SessionProgram]?, strays: Set<Int32> = [], now: ((Int32) -> SessionProgram.ID?)? = nil) -> ProgramFacts.Session {
        let programs = ProcessHelperEyes.Programs(all: { all }, startInfo: { $0 == 1 ? self.info(5, 0) : self.info(9, strays.contains($0) ? 8 : 5) },
                                                  now: now ?? { pid in all?.first { $0.id.pid == pid }?.id })
        return ProcessHelperEyes.session(of: ProcessRef(pid: pid, uniqueID: 1, pidVersion: 1), 501, programs)
    }

    /// 20 is a master, 21 its agent, 22 what that one started; 30 an app and its helper; 40 a dch command alone.
    private var mac: [SessionProgram] {
        [program(1, 0, "launchd", user: 0), program(20, 1, "dch"), program(21, 20, "agent"), program(22, 21, user: 0), program(30, 1, "Practice"),
         program(31, 30), program(40, 30, "dch")]
    }

    func testMasterAgentAndNone() {
        XCTAssertEqual([20, 21, 22, 30, 31, 40].map { session($0, mac) }, [.master, .agent, .agent, .none, .none, .unknown])
        let byPath = mac.map { $0.id.pid == 20 ? program(20, 1, "other", path: "/opt/bin/dch") : $0 }
        XCTAssertEqual(session(22, byPath), .agent)
        // A session in a session, and one below a dch that is only a command.
        XCTAssertEqual(session(51, mac + [program(50, 22, "dch"), program(51, 50)]), .agent)
    }

    func testWhatIsNotKnownIsNotNone() {
        XCTAssertEqual(session(30, nil), .unknown, "the list is not to be had")
        XCTAssertEqual(session(30, []), .unknown)
        XCTAssertEqual(session(99, mac), .unknown, "it is not in the list")
        XCTAssertEqual(session(31, mac.filter { $0.id.pid != 30 }), .unknown, "its parent is not in it")
        XCTAssertEqual(session(61, mac + [program(60, 1, "dch", user: 502), program(61, 60)]), .unknown, "a session of another person")
        XCTAssertEqual(session(71, mac + [program(70, 1, start: 90), program(71, 70)]), .unknown, "the parent's number was given again")
        XCTAssertEqual(session(81, mac + [program(80, 81), program(81, 80, start: 80)]), .unknown, "a loop")
        XCTAssertEqual(session(82, mac + [program(82, 1, hasEnded: true)]), .unknown)
        XCTAssertEqual(session(30, mac, now: { _ in nil }), .unknown, "the numbers were read of another one")
    }

    /// #3662, sec-1: one whose parent has ended is let through here, as a person reads its name and gives a password. Every other
    /// program that is not known stays refused, and the app's own rule refuses this one too.
    func testAProgramWhoseParentHasEnded() {
        XCTAssertEqual([30, 31].map { session($0, mac, strays: [30]) }, [.none, .none])
        XCTAssertEqual(session(21, mac, strays: [20]), .agent, "a session that lost its shell is one")
        XCTAssertEqual(session(20, mac, strays: [20]), .master)
        XCTAssertEqual(session(40, mac.map { $0.id.pid == 40 ? program(40, 1, "dch") : $0 }, strays: [40]), .unknown, "a dch without an answer")
        XCTAssertEqual(session(61, mac + [program(60, 1, "dch", user: 502), program(61, 60)], strays: [60]), .unknown, "below another person's")
        XCTAssertEqual(session(30, mac, strays: [30], now: { _ in nil }), .unknown, "the numbers were read of another one")
        func bare(_ starter: UInt32, _ launchd: [UInt8]?) -> ProgramFacts.Session {
            let programs = ProcessHelperEyes.Programs(all: { self.mac }, startInfo: { $0 == 1 ? launchd : self.info(9, starter) },
                                                      now: { pid in self.mac.first { $0.id.pid == pid }?.id })
            return ProcessHelperEyes.session(of: ProcessRef(pid: 30, uniqueID: 1, pidVersion: 1), 501, programs)
        }
        XCTAssertEqual([bare(8, info(5, 0)), bare(0, info(5, 0)), bare(8, nil), bare(8, [1])], [.none, .unknown, .unknown, .unknown], "macOS did not note it, or launchd's own is not known")
        let all = mac
        XCTAssertEqual(SessionProgram.place(of: program(30, 1).id, in: all, masters: [], startInfo: { $0 == 1 ? self.info(5, 0) : self.info(9, 8) },
                                            now: { pid in all.first { $0.id.pid == pid }?.id }), .unknown, "the app's answer is as it was")
    }

    /// Only `none` lets an action through.
    func testTheVerdictFollowsIt() {
        for (pid, want) in [(20, .never(.liveSession)), (22, .never(.liveSession)), (40, .never(.unreadable)), (30, .may)] as [(Int32, ActionVerdict)] {
            var facts = ProgramFacts(ourTeam: "OURTEAM001", person: 501, session: session(pid, mac))
            (facts.signature, facts.team, facts.path) = (.valid, "STRANGER01", "/opt/tool")
            for action in [ActionVerdict.Action.end, .forceEnd, .priority, .background] {
                XCTAssertEqual(ActionVerdict.of(facts, pid: pid, ours: 9, action: action, extensionTeams: []), want, "\(pid) \(action)")
            }
        }
    }

    /// The list of this Mac has the tests and their child as they are; their facts are of that start alone.
    func testTheRealListAndTheRealFacts() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["120"]
        try child.run()
        defer { child.terminate() }
        let pid = child.processIdentifier, all = try XCTUnwrap(ProcessHelperEyes.all())
        let found = try XCTUnwrap(all.first { $0.id.pid == pid }), entry = try XCTUnwrap(CallerSession.live.entry(pid))
        XCTAssertEqual(found, SessionProgram(id: .init(pid: pid, seconds: entry.seconds, microseconds: entry.microseconds), parentPID: getpid(), userID: getuid(),
                                             hasEnded: false, name: "sleep", path: "/bin/sleep"))
        XCTAssertEqual(ProcessHelperEyes.now(pid), found.id)
        XCTAssertEqual(ProcessHelperEyes.startInfo(pid)?.count, 56)
        XCTAssertTrue(all.contains { $0.id.pid == 1 && $0.parentPID == 0 })
        XCTAssertEqual(Set(all.map(\.id.pid)).count, all.count)

        guard case .found(let ref) = ProcessRef.live(pid) else { return XCTFail("it runs") }
        var programs = ProcessHelperEyes.Programs()
        programs.all = { nil }
        let blind = try XCTUnwrap(ProcessHelperEyes.facts(ref, getuid(), programs))
        XCTAssertEqual(blind.session, .unknown)
        XCTAssertEqual(blind.path, "/bin/sleep")
        XCTAssertEqual(blind.signature, .valid)
        programs.all = { [self.program(1, 0, "launchd"), self.program(20, 1, "dch", user: getuid()), self.program(pid, 20)] }
        XCTAssertEqual(ProcessHelperEyes.facts(ref, getuid(), programs)?.session, .agent)
        let other = ProcessRef(pid: pid, uniqueID: ref.uniqueID, pidVersion: ref.pidVersion &+ 1)
        XCTAssertTrue(ProcessHelperEyes.facts(other, getuid(), programs) == nil, "another version")
        let eyes = ProcessHelperEyes.live(person: getuid(), programs: programs)
        XCTAssertEqual(eyes.ours, getpid())
        XCTAssertEqual(eyes.look(pid), .found(ref))
        XCTAssertEqual(eyes.facts(ref)?.session, .agent)
    }
}
