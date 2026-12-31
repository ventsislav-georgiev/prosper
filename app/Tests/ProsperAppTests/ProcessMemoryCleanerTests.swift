import CCPoolKeeperCore
import Darwin
import Foundation
@testable import ProcessMemoryRestore
@testable import ProcessMemoryRestoreMach
@testable import ProcessMemoryRestoreWire
import ProsperAppStageCore
import XCTest

/// #3433: the clean-up process itself, on practice programs, with a stand-in for the memory tool that is killed at each step
/// (matrix of the design #3211, section 6). Every program here was started by the row or by one that the row has started.
final class ProcessMemoryCleanerTests: XCTestCase {
    private typealias Trouble = MemoryPracticeTests.Trouble

    private func start() throws -> CleanerRig {
        let rig = try CleanerRig(folder: tempDir())
        addTeardownBlock { rig.end() }
        return rig
    }

    private func skipWithoutRegisters() throws { try XCTSkipIf(MachMarkTarget.slots.stops < 2, "this Mac has no debug registers") }

    // MARK: the matrix, 1 to 9

    /// The stand-in is brought to step `step` and stands there.
    private func play(_ all: CleanerRig, _ step: Int) throws {
        let at = "0x" + String(all.at, radix: 16)
        try all.startCleaner()
        if step >= 2 { try all.tell("turn") }
        if step >= 3 { try all.tell("ready") }
        switch step {
        case 4: try all.tell("note code \(at)")
        case 5: try all.tell("note code \(at)", "noted")
        case 6: try all.tell("note port", "noted", "put")
        case 7: try all.tell("note slots \(at)", "noted", "put 1")
        case 8: try all.tell("note slots \(at)", "noted", "put", "done")
        case 9:
            try all.tell("note unborn \(at)", "noted", "put", "done")
            // Born with our mark, and in nobody's list.
            XCTAssertTrue(try all.rig.child.ask("thread").hasPrefix("ok thread "))
        default: break
        }
    }

    private func killed(after steps: ClosedRange<Int>) throws {
        for step in steps {
            let all = try start()
            try play(all, step)
            all.killTool()
            let fate = all.fate()
            // Before the proof was through nobody has said anything.
            if step > 2 { XCTAssertEqual(fate, .told(step >= 6 ? .allBack : .nothingToDo), "step \(step)") } else { XCTAssertNotNil(fate, "step \(step)") }
            try all.check("step \(step)")
        }
    }

    func testTheToolKilledAfterEachStepUpToThePort() throws { try killed(after: 1...6) }

    func testTheToolKilledWithDebugRegistersSet() throws {
        try skipWithoutRegisters()
        try killed(after: 7...9)
    }

    func testTheToolKilledWhileItWrites() throws {
        // The page is open and can not be run, and nothing is written yet.
        let open = try start()
        try open.ready()
        try open.tell("note code 0x\(String(open.at, radix: 16))", "noted", "open")
        open.killTool()
        XCTAssertNotNil(open.fate())
        try open.check("open page")
        for turn in 0..<8 {
            let all = try start()
            try all.ready()
            try all.tell("note code 0x\(String(all.at, radix: 16))", "noted", "busy")
            usleep(UInt32(turn) * 1700)
            all.killTool()
            XCTAssertNotNil(all.fate(), "turn \(turn)")
            try all.check("turn \(turn)")
        }
    }

    // MARK: breakpoints

    private func hit(_ all: CleanerRig) -> Later<String> { Later { (try? all.rig.child.ask("answer")) ?? "no answer" } }

    func testAHitWaitsWhileTheToolLivesAndGoesOnWhenItIsDead() throws {
        let all = try start(), says = "ok answer 42 0x\(String(all.at, radix: 16))"
        try all.ready()
        try all.mark()
        let answer = hit(all)
        try all.tell("born")   // it came to the clean-up process, which asks the tool
        XCTAssertNil(answer.value(within: 0.2), "nobody answers for the tool while it lives")
        all.killTool()
        XCTAssertEqual(answer.value(within: 20), says)
        XCTAssertEqual(all.fate(), .told(.allBack))
        try all.check("a waiting hit")
    }

    func testAHitInTheHandsOfTheToolComesToTheCleanUpProcess() throws {
        let all = try start(), says = "ok answer 42 0x\(String(all.at, radix: 16))"
        try all.ready()
        try all.tell("note port", "noted", "put", "done")
        try all.mark()
        let answer = hit(all)
        try all.tell("trapped")
        all.killTool()
        XCTAssertEqual(answer.value(within: 20), says)
        XCTAssertEqual(all.fate(), .told(.allBack))
        try all.check("a taken hit")
    }

    /// D1 and D2, while the tool lives: nobody of these waits for it.
    func testACopyIsRepairedAndAStrangerAndTheProgramsOwnAreNotHandled() throws {
        let all = try start(), child = all.rig.child
        try all.ready()
        try all.mark()
        XCTAssertEqual(try child.ask("copy"), "ok copy 42", "a copy with our breakpoint in it")
        XCTAssertEqual(try child.ask("program"), "ok program 55", "its own breakpoint, as if we were not there")
        XCTAssertEqual(try child.ask("own"), "ok own", "the program's own handler had it")
        XCTAssertEqual(try all.target.read(at: all.at, count: 4), [0x20, 0, 0x20, 0xD4], "the mark in the program itself stays")
        XCTAssertTrue(all.isToolRunning && all.isCleanerAlive)
        all.killTool()
        XCTAssertEqual(all.fate(), .told(.allBack))
        try all.check("copy and stranger")
        XCTAssertEqual(try child.ask("copy"), "ok copy 42")
    }

    // MARK: other ends

    func testTheTargetEndsInTheMiddle() throws {
        for isToolDeadFirst in [false, true] {
            let all = try start()
            try all.ready()
            try all.mark()
            if isToolDeadFirst { all.signalTool(SIGKILL) }
            all.rig.child.kill()
            XCTAssertTrue(all.rig.child.ends())
            XCTAssertNotNil(all.fate(), "it ends too")
        }
    }

    func testTheToolEndsInOrder() throws {
        let all = try start()
        try all.ready()
        try all.tell("note port", "noted", "put", "done")
        try all.mark()
        XCTAssertEqual(try all.ask("stop"), "ok stop 0 allBack", "the tool has put it back; the clean-up process had nothing left to do")
        XCTAssertTrue(all.isToolRunning)
        XCTAssertEqual(all.fate(), .told(.nothingToDo))
        try all.check("in order")
    }

    func testTwoAtOnce() throws {
        let one = try start(), two = try start()
        for all in [one, two] {
            try all.ready()
            try all.mark()
        }
        one.killTool()
        XCTAssertEqual(one.fate(), .told(.allBack))
        try one.check("one")
        XCTAssertEqual(try two.target.read(at: two.at, count: 4), [0x20, 0, 0x20, 0xD4], "the other one is not touched")
        XCTAssertTrue(two.isCleanerAlive)
        two.killTool()
        XCTAssertEqual(two.fate(), .told(.allBack))
        try two.check("two")
    }

    /// D3: a tool that hangs, or lives behind a closed pipe, is ended first.
    func testAToolThatHangsOrHangsUpIsEnded() throws {
        for isStopped in [true, false] {
            let all = try start()
            try all.ready()
            try all.mark()
            if isStopped { all.signalTool(SIGSTOP) } else { try all.tell("hangup") }
            XCTAssertEqual(all.fate(within: 60), .told(.allBack), "stopped: \(isStopped)")
            XCTAssertTrue(CleanerRig.waits { !all.isToolRunning })
            try all.check("stopped: \(isStopped)")
        }
    }

    /// What nobody can help: the clean-up process is killed with a hit in its hands. macOS then goes on as if it had said "not
    /// handled", and the program ends by its breakpoint (SIGTRAP; here it is caught, so that no crash report is written).
    func testAHitWithoutAnAnswerEndsTheProgramWhenTheCleanUpProcessIsKilled() throws {
        let all = try start()
        XCTAssertEqual(try all.rig.child.ask("catch"), "ok catch")
        try all.ready()
        try all.mark()
        let answer = hit(all)
        try all.tell("born")
        all.signalCleaner(SIGKILL)
        XCTAssertEqual(answer.value(within: 20), "no answer")
        XCTAssertTrue(all.rig.child.ends())
        XCTAssertEqual(all.rig.child.process.terminationStatus, 55)
    }

    // MARK: the start

    /// The row itself as the parent. Its end of the pipe, the pid.
    private func startAlone(_ arguments: [String]) throws -> (pipe: Int32, pid: pid_t) {
        let ends = try XCTUnwrap(StagePipe.pair()), fate = try XCTUnwrap(MarkFate.pipe())
        defer { for end in [ends.helper, fate.prosper, fate.cleaner] { close(end) } }
        let pid = try XCTUnwrap(MachMarkStart.start(CleanerRig.program.path, arguments, pipe: ends.helper, prosper: fate.cleaner))
        return (ends.prosper, pid)
    }

    private func status(_ pid: pid_t) -> Int32? {
        var how: Int32 = 0
        guard CleanerRig.waits(20, { waitpid(pid, &how, WNOHANG) == pid }) else {
            kill(pid, SIGKILL)   // our own child, not waited for yet
            waitpid(pid, &how, 0)
            return nil
        }
        return how
    }

    func testAStrangerCannotUseItAndItTakesNoWord() throws {
        for (arguments, code) in [([], MarkProgram.Exit.unproven), (["1"], .usage), (["--any-memory-tool-signature", "1"], .usage)] {
            let (pipe, pid) = try startAlone(arguments)
            defer { close(pipe) }
            XCTAssertEqual(status(pid), code.rawValue << 8, "\(arguments)")
        }
    }

    /// With a service port in the slot it comes as far as its question: it lives and waits for the first word.
    func testItHasThreeFilesOfOthersAndNoSignalEndsIt() throws {
        let ports = MachServicePorts(), giver = MarkPortGiver(control: mach_task_self_, ports: ports)
        XCTAssertTrue(giver.lay())
        // One that is not close-on-exec, as another part of the tool could have.
        let other = open("/dev/null", O_RDONLY)
        defer { close(other) }
        _ = fcntl(other, F_SETFD, 0)
        let (pipe, pid) = try startAlone(["--any-memory-tool-signature"])
        XCTAssertTrue(giver.started())
        var isOver = false
        defer { if !isOver { close(pipe) } }
        var news = pollfd(fd: pipe, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&news, 1, 20_000), 1, "its question")
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: 64)
        let size = MemoryLayout<proc_fdinfo>.stride, got = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(64 * size))) / size
        let kinds = files.prefix(got).filter { $0.proc_fdtype != UInt32(PROX_FDTYPE_KQUEUE) }.map(\.proc_fd).sorted()
        XCTAssertEqual(kinds, [0, 1, 2, MarkProgram.pipe, MarkProgram.prosper], "and its own queue")
        for number in [SIGPIPE, SIGHUP, SIGINT, SIGTERM] { XCTAssertEqual(kill(pid, number), 0) }
        isOver = true
        close(pipe)
        XCTAssertEqual(status(pid), MarkProgram.Exit.noTarget.rawValue << 8, "it ended by itself")
    }

    /// Q2: when the pipe is over there may be work left, so the wait is a wait.
    func testATurnWaitsAlsoWhenThePipeIsOver() throws {
        final class NoPorts: MarkAskedPorts {
            func ask() -> Bool { false }
            func answer() -> UInt32? { nil }
            func identity(of port: UInt32) -> MarkIdentity? { nil }
            func giveBack(_ port: UInt32) {}
        }
        let ends = try XCTUnwrap(StagePipe.pair())
        close(ends.prosper)
        let end = MarkCleanerEnd(pipe: MarkPipe(owning: ends.helper), peer: .parent(identifier: MarkProgram.tool), ports: NoPorts(), prosper: nil,
                                 endTool: { false }, make: { _, _ in nil })
        end.begin()
        XCTAssertNotNil(end.end)
        XCTAssertNil(end.nextTick)
        let from = MarkPipe.now()
        end.turn(within: 150)
        XCTAssertGreaterThanOrEqual(MarkPipe.now() - from, 140)
        var asked: [UInt64] = []
        end.turn(within: 77) {
            asked.append($0)
            return true
        }
        XCTAssertEqual(asked, [77], "another way to wait")
    }

    // MARK: messages and copies

    /// The target can send to our port as well. The same bytes as the kernel's, but sent by a program.
    func testAHitCountsOnlyFromTheKernel() throws {
        let traps = try XCTUnwrap(MachTrapPort())
        XCTAssertTrue({ if case .nothing = traps.next() { true } else { false } }())
        let reply = try XCTUnwrap(MachPorts.receiver())
        defer { mach_port_destruct(mach_task_self_, reply, 0, 0) }
        let rights = PracticeRig.rights(mach_task_self_)
        withUnsafeTemporaryAllocation(byteCount: 256, alignment: 8) { buffer in
            memset(buffer.baseAddress!, 0, buffer.count)
            var head = mach_msg_header_t()
            head.msgh_bits = MACH_MSGH_BITS_COMPLEX | MachMarkMessage.bits(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE)
            (head.msgh_size, head.msgh_remote_port, head.msgh_local_port, head.msgh_id) = (84, traps.port, reply, MachMarkMessage.raise)
            buffer.storeBytes(of: head, as: mach_msg_header_t.self)
            buffer.storeBytes(of: 2, toByteOffset: 24, as: UInt32.self)
            for place in [28, 40] {
                var port = mach_msg_port_descriptor_t()
                (port.name, port.disposition) = (mach_task_self_, mach_msg_type_name_t(MACH_MSG_TYPE_COPY_SEND))
                buffer.storeBytes(of: port, toByteOffset: place, as: mach_msg_port_descriptor_t.self)
            }
            for (place, number) in [(60, EXC_BREAKPOINT), (64, 2), (68, 1), (76, 0x4000)] { buffer.storeBytes(of: number, toByteOffset: place, as: Int32.self) }
            XCTAssertEqual(mach_msg(MachMarkMessage.header(buffer), MACH_SEND_MSG | MACH_SEND_TIMEOUT, 84, 0, 0, 0, 0), MACH_MSG_SUCCESS)
            // Received here, so that the sender alone can be what is wrong with it.
            XCTAssertEqual(MachMarkMessage.take(from: traps.port, into: buffer), .whole)
            XCTAssertTrue(MachMarkMessage.readTrap(UnsafeRawBufferPointer(buffer)) == nil)
            memset(buffer.baseAddress! + 84 + 20, 0, 32)
            XCTAssertTrue(MachMarkMessage.readTrap(UnsafeRawBufferPointer(buffer)) != nil, "all else is as the kernel sends it")
            mach_msg_destroy(MachMarkMessage.header(buffer))
        }
        XCTAssertEqual(PracticeRig.rights(mach_task_self_), rights)
    }

    func testWhatMacOSListsOfAProgram() throws {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        let mine = try XCTUnwrap(MachProgram.about(getpid())), child = try XCTUnwrap(MachProgram.about(rig.child.pid))
        XCTAssertEqual(child.parent, mine.program)
        XCTAssertTrue(child.hasExeced, "also after posix_spawn")
        XCTAssertTrue(child.path.hasSuffix("/MemoryPractice"))
        XCTAssertFalse(child.hasFile(of: mine))
        let target = try MachMarkTarget(port: rig.controlPort())
        XCTAssertFalse(try target.hasLivingCopies(besides: []))
        rig.child.kill()
        XCTAssertTrue(rig.child.ends())
        XCTAssertNil(MachProgram.about(rig.child.pid))
        XCTAssertFalse(try target.hasLivingCopies(besides: []), "also when it has ended")
    }

    func testWhichProgramsAreCopies() {
        func one(_ program: UInt64, _ parent: UInt64, execed: Bool = false, path: String = "/a") -> MachProgram {
            MachProgram(pid: pid_t(program), program: program, parent: parent, hasExeced: execed, build: [1], path: path)
        }
        let target = one(10, 1, execed: true)
        let cases: [(String, [MachProgram], Set<UInt64>, Bool)] = [
            ("none", [target], [], false), ("a copy", [target, one(11, 10)], [], true), ("the target has ended", [one(11, 10)], [], true),
            ("repaired", [target, one(11, 10)], [11], false), ("another program since", [target, one(11, 10, execed: true)], [], false),
            ("another file", [target, one(11, 10, path: "/b")], [], false), ("a copy of a repaired copy", [target, one(11, 10), one(12, 11)], [11], true),
            ("the copy between has ended", [target, one(12, 11)], [], true), ("a copy of another start", [target, one(20, 1, execed: true), one(21, 20)], [], false),
            ("older than the target", [target, one(9, 5)], [], false), ("of an older start", [target, one(5, 1, execed: true), one(12, 5)], [], false),
        ]
        for (name, all, repaired, expected) in cases { XCTAssertEqual(MachProgram.hasCopies(of: target, among: all, besides: repaired), expected, name) }
    }
}
