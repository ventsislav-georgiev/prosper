import CCPoolKeeperCore
import Darwin
import Foundation
@testable import ProcessMemoryRestore
@testable import ProcessMemoryRestoreMach
@testable import ProcessMemoryRestoreWire
import ProsperAppStageCore
import XCTest

/// #3433: a practice program, the stand-in for the memory tool (Sources/MemoryPracticeTool) and the real ProsperMemoryCleaner,
/// which that one starts. The row owns the first two and the pipe that Prosper would have.
final class CleanerRig: @unchecked Sendable {   // used by one test, on its own thread, but for `rig.child` in a Later
    typealias Trouble = MemoryPracticeTests.Trouble

    struct State: Equatable {
        var bytes: [UInt8], region: MarkRegion, handler: MarkHandler, unborn: MarkRegisters
        var registers: [UInt64: MarkRegisters], handlers: [UInt64: MarkHandler], holds: Int
    }

    let rig: PracticeRig, target: MachMarkTarget, at: UInt64
    /// What the program was like before anything started.
    private(set) var before: State
    private(set) var cleaner: MachProgram?
    let prosper: MarkFateReader
    private let tool = Process(), pipe: Int32, folder: URL
    static var folderOfPrograms: URL { MemoryPracticeTests.Practice.program.deletingLastPathComponent() }
    static var program: URL { folderOfPrograms.appendingPathComponent("ProsperMemoryCleaner") }

    init(folder: URL) throws {
        self.folder = folder
        let rig = try PracticeRig()
        self.rig = rig
        do {
            target = try MachMarkTarget(port: rig.controlPort())
            at = try rig.made("answer")
            before = try Self.state(target, at, rig)
            let fifo = folder.appendingPathComponent("fate-\(rig.child.pid)").path
            guard mkfifo(fifo, 0o600) == 0 else { throw Trouble(description: "no FIFO") }
            let reader = open(fifo, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard reader >= 0 else { throw Trouble(description: "the FIFO does not open") }
            prosper = MarkFateReader(owning: reader)
            var ends: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw Trouble(description: "no socket pair") }
            pipe = ends[0]
            defer { close(ends[1]) }
            var on: Int32 = 1
            setsockopt(pipe, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(pipe, F_SETFD, FD_CLOEXEC)
            let theirs = FileHandle(fileDescriptor: ends[1], closeOnDealloc: false)
            tool.executableURL = Self.folderOfPrograms.appendingPathComponent("MemoryPracticeTool")
            (tool.standardInput, tool.standardOutput) = (theirs, theirs)
            let giver = MarkPortGiver(control: rig.task, ports: MachServicePorts())
            guard giver.lay() else { throw Trouble(description: "the slot") }
            try tool.run()
            let ready = try line()
            var peer = StagePeer.child(tool.processIdentifier, identifier: "MemoryPracticeTool")
            peer.skipsSignature = true
            guard giver.started(), ready.hasSuffix(" port asked"), let proven = peer.prove(pipe), giver.give(to: proven) else { throw Trouble(description: "not handed over: \(ready)") }
            guard try ask("taken") == "ok taken \(rig.child.pid)" else { throw Trouble(description: "another port") }
        } catch {
            if tool.isRunning { kill(tool.processIdentifier, SIGKILL) }
            rig.end()
            throw error
        }
    }

    // MARK: the stand-in

    @discardableResult func ask(_ command: String) throws -> String {
        let bytes = Array((command + "\n").utf8)
        guard write(pipe, bytes, bytes.count) == bytes.count else { throw Trouble(description: "the stand-in has ended") }
        return try line()
    }

    /// Each has to say "ok".
    func tell(_ commands: String...) throws {
        for command in commands {
            let line = try ask(command)
            guard line.hasPrefix("ok") else { throw Trouble(description: "\(command): \(line)") }
        }
    }

    /// Byte by byte, so that nothing of a later line is taken along.
    private func line() throws -> String {
        var bytes: [UInt8] = []
        while true {
            var wait = pollfd(fd: pipe, events: Int16(POLLIN), revents: 0), byte: UInt8 = 0
            guard poll(&wait, 1, 30_000) > 0, read(pipe, &byte, 1) == 1 else { throw Trouble(description: "no line") }
            if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
    }

    func startCleaner() throws {
        let line = try ask("cleaner \(Self.program.path) \(folder.appendingPathComponent("fate-\(rig.child.pid)").path)")
        guard line.hasPrefix("ok cleaner "), let pid = line.split(separator: " ").last.flatMap({ pid_t($0) }) else { throw Trouble(description: line) }
        cleaner = MachProgram.about(pid)
    }

    func ready() throws {
        try startCleaner()
        try tell("ready")
    }

    /// `brk` where `answer` starts, and the clean-up process knows that it lies there.
    func mark() throws { try tell("note code 0x\(String(at, radix: 16))", "noted", "put", "done") }

    func signalTool(_ number: Int32) { if tool.isRunning { kill(tool.processIdentifier, number) } }
    func killTool() {
        signalTool(SIGKILL)
        tool.waitUntilExit()
    }
    var isToolRunning: Bool { tool.isRunning }

    // MARK: the clean-up process

    /// The same start of it: its number is no other program's.
    var isCleanerAlive: Bool { cleaner.map { MachProgram.about($0.pid)?.program == $0.program } ?? false }
    func signalCleaner(_ number: Int32) { if let cleaner, isCleanerAlive { kill(cleaner.pid, number) } }

    static func waits(_ seconds: Double = 20, _ body: () -> Bool) -> Bool {
        let end = Date(timeIntervalSinceNow: seconds)
        while !body() {
            guard Date() < end else { return false }
            usleep(2000)
        }
        return true
    }

    /// It has ended, and what it told Prosper last.
    func fate(within seconds: Double = 20) -> MarkFate? {
        let isOver = Self.waits(seconds) {
            prosper.read()
            return prosper.isEnded && !isCleanerAlive
        }
        return isOver ? prosper.fate : nil
    }

    // MARK: the program

    private static func state(_ target: MachMarkTarget, _ at: UInt64, _ rig: PracticeRig) throws -> State {
        let threads = try target.threads()
        return State(bytes: try target.read(at: at, count: 16), region: try target.region(at: at), handler: try target.handler(of: .task),
                     unborn: try target.registers(of: .unborn),
                     registers: Dictionary(uniqueKeysWithValues: try threads.map { ($0, try target.registers(of: .thread($0))) }),
                     handlers: Dictionary(uniqueKeysWithValues: try threads.map { ($0, try target.handler(of: .thread($0))) }), holds: rig.suspendCount ?? -1)
    }

    /// Everything as before, for a thread born since as for one that is born without us; and it still answers.
    func check(_ what: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let now = try Self.state(target, at, rig)
        XCTAssertEqual(now.bytes, before.bytes, "\(what): bytes", file: file, line: line)
        XCTAssertEqual(now.region, before.region, "\(what): protection", file: file, line: line)
        XCTAssertEqual(now.handler, before.handler, "\(what): handler", file: file, line: line)
        XCTAssertEqual(now.unborn, before.unborn, "\(what): new threads", file: file, line: line)
        XCTAssertEqual(now.holds, 0, "\(what): held", file: file, line: line)
        for (thread, registers) in now.registers { XCTAssertEqual(registers, before.registers[thread] ?? before.unborn, "\(what): registers", file: file, line: line) }
        for (thread, handler) in now.handlers { XCTAssertEqual(handler, before.handlers[thread] ?? .none, "\(what): handler of a thread", file: file, line: line) }
        XCTAssertEqual(try rig.child.ask("answer"), "ok answer 42 0x\(String(at, radix: 16))", what, file: file, line: line)
        XCTAssertTrue(try rig.secondThreadGoesOn(), what, file: file, line: line)
    }

    /// Ends what is left of the three, each by the pid of its start.
    func end() {
        signalCleaner(SIGKILL)
        if tool.isRunning { killTool() }
        rig.end()
        close(pipe)
    }
}
