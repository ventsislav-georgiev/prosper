import Darwin
import Foundation
import ProcessMemoryRestore
import ProcessMemoryRestoreMach
import ProcessMemoryRestoreWire
import ProsperAppStageCore

// #3433: stands in for the memory tool in the rows of the clean-up process: the tool's real side (MarkTool, MarkToolEnd,
// MachMarkTarget) with one line on standard input for each step, so that a row can kill it between any two. It gets the port of
// a practice program from the row that starts it, opens nothing itself and ends with its input. Never in the app.
//
//   taken                      takes the port; whose it is
//   cleaner PATH FIFO          starts the clean-up process with the FIFO as Prosper's pipe; its pid. It is not looked at yet
//   turn | ready               one look at it; until it is ready
//   note code AT | slots AT | unborn AT | port | step    asks for one change; the answer is not awaited
//   noted                      until the change may be made
//   put [N]                    makes the first N parts of it, or all
//   open                       of a change of code: only holds the program and opens the page
//   busy                       from now on writes and takes back the code without a pause
//   done                       tells the clean-up process
//   born | trapped             until the clean-up process speaks of an unknown thread; until a hit came to our own port
//   hangup                     closes the pipe and lives
//   stop                       takes back in order; how the clean-up process has left
// In between it answers the clean-up process.

struct Trouble: Error { let text: String }

final class Stand {
    private let asked = MachAskedPorts()
    private var port: UInt32 = 0, target: MachMarkTarget?, tool: MarkTool?, end: MarkToolEnd?, traps: MachTrapPort?
    private var pipe: MarkPipe?, marks: [Mark] = [], number: UInt32 = 0, born: [UInt64] = [], hits: [MarkTrap] = [], isBusy = false
    private var cleaner: pid_t = 0

    func run() -> Never {
        say(asked.ask() ? "ready \(getpid()) port asked" : "ready \(getpid()) port not-taken")
        var line: [UInt8] = []
        while true {
            var input = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
            if poll(&input, 1, isBusy || end != nil ? 0 : -1) > 0 {
                var byte: UInt8 = 0
                guard read(0, &byte, 1) == 1 else { exit(0) }
                if byte != 10 {
                    line.append(byte)
                    continue
                }
                let words = String(decoding: line, as: UTF8.self).split(separator: " ").map(String.init)
                line = []
                do { say("ok " + (try obey(words))) } catch { say("error \((error as? Trouble)?.text ?? "\(error)")") }
            } else if isBusy {
                do { try flip() } catch { isBusy = false }
            } else {
                look(within: 5)
            }
        }
    }

    private func say(_ text: String) {
        let bytes = Array((text + "\n").utf8)
        guard Darwin.write(1, bytes, bytes.count) == bytes.count else { exit(0) }
    }

    private func look(within time: UInt64) {
        end?.turn(within: time)
        guard let target, let traps, case .trap(let message) = traps.next() else { return }
        let trap = target.take(message)
        // While it takes back the journal answers; before that nobody does.
        if tool?.phase == .takingBack { tool?.trap(trap) } else { hits.append(trap) }
    }

    private func until(_ what: String, _ body: () -> Bool) throws {
        let last = MarkPipe.now() + 20_000
        while !body() {
            guard MarkPipe.now() < last else { throw Trouble(text: "\(what) did not come; the pipe: \(end?.end.map { "\($0)" } ?? "open")") }
            look(within: 5)
        }
    }

    private func obey(_ words: [String]) throws -> String {
        guard let command = words.first else { throw Trouble(text: "nothing") }
        if command == "taken" {
            guard let port = asked.answer(), port != 0, let who = asked.identity(of: port),
                  mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS else { throw Trouble(text: "no port") }
            (self.port, target) = (port, try MachMarkTarget(port: port))
            return "taken \(who.pid)"
        }
        guard let target else { throw Trouble(text: "no port yet") }
        if command == "cleaner", words.count == 3 { return "cleaner \(try start(words[1], words[2], target))" }
        guard let tool, let end else { throw Trouble(text: "no clean-up process yet") }
        switch command {
        case "turn": look(within: 1000)
        case "ready": try until("ready") { tool.phase == .ready }
        case "note":
            marks = try marks(Array(words.dropFirst()), target)
            number = try tool.note(marks)
        case "noted": try until("noted") { tool.mayChange(number) }
        case "put":
            guard tool.mayChange(number) else { throw Trouble(text: "not noted") }
            for mark in marks.prefix(words.count > 1 ? Int(words[1]) ?? 0 : marks.count) { try put(mark, target) }
        case "open":
            guard tool.mayChange(number), case .code(let at, _)? = marks.first else { throw Trouble(text: "no code") }
            try target.hold()
            try target.setProtection(MarkProtection.writing, page: at - at % MarkLimits.page)
        case "busy": isBusy = true
        case "done": tool.done(number)
        case "born": try until("a new thread") { !born.isEmpty }
        case "trapped": try until("a hit") { !hits.isEmpty }
        case "hangup":
            pipe?.close()
            self.end = nil
        case "stop":
            tool.stop()
            try until("the end") { tool.isEnded && end.end != nil }
            var how: Int32 = 0
            guard waitpid(cleaner, &how, 0) == cleaner else { throw Trouble(text: "no child") }
            return "stop \(how & 0x7f == 0 ? (how >> 8) & 0xff : 128 + (how & 0x7f)) \(tool.takeBack.report.code)"
        default: throw Trouble(text: "no such command")
        }
        return command
    }

    private func start(_ path: String, _ fifo: String, _ target: MachMarkTarget) throws -> pid_t {
        guard end == nil, let ends = StagePipe.pair(), let traps = MachTrapPort() else { throw Trouble(text: "no pipe") }
        let fate = open(fifo, O_WRONLY | O_NONBLOCK | O_CLOEXEC), giver = MarkPortGiver(control: port, ports: MachServicePorts())
        guard fate >= 0, giver.lay() else { throw Trouble(text: "no FIFO or no slot") }
        let child = MachMarkStart.start(path, ["--any-memory-tool-signature"], pipe: ends.helper, prosper: fate)
        close(ends.helper)
        close(fate)
        guard giver.started(), let child else { throw Trouble(text: "not started") }
        cleaner = child
        var peer = StagePeer.child(child, identifier: MarkProgram.cleaner)
        #if DEBUG
        peer.skipsSignature = true
        #endif
        let pipe = MarkPipe(owning: ends.prosper)
        let end = MarkToolEnd(pipe: pipe, peer: peer, giver: giver, endCleaner: { kill(child, SIGKILL) == 0 })
        let tool = MarkTool(target: target, link: end, handler: traps.handler)
        tool.isBorn = { [unowned self] in born.append($0) }
        end.tool = tool
        (self.pipe, self.end, self.tool, self.traps) = (pipe, end, tool, traps)
        return child
    }

    private func marks(_ words: [String], _ target: MachMarkTarget) throws -> [Mark] {
        let at = words.count == 2 && words[1].hasPrefix("0x") ? UInt64(words[1].dropFirst(2), radix: 16) : nil
        let ours = at.map { MarkSlot(address: $0 & ~3, control: 0x1E5) }, slot = MarkSlotPlace(.stop, 1)
        switch (words.first, ours) {
        // brk #1
        case ("code", let ours?): return [.code(at: ours.address, ours: [0x20, 0x00, 0x20, 0xD4])]
        case ("slots", let ours?): return try target.threads().map { .register(thread: $0, slot: slot, ours: ours) }
        case ("unborn", let ours?): return [.newThreads(slot: slot, ours: ours)]
        case ("port", nil): return try target.threads().map { .threadHandler(thread: $0, ours: traps?.handler) }
        case ("step", nil): return try target.threads().suffix(1).map { .step(thread: $0) }
        default: throw Trouble(text: "no such change")
        }
    }

    private func put(_ mark: Mark, _ target: MachMarkTarget) throws {
        switch mark {
        case .code(let at, let ours): try write(ours, at, target)
        case .protection(let page, let ours): try target.setProtection(ours, page: page)
        case .register(let thread, let slot, let ours): try set(.thread(thread), target) { $0[slot] = ours }
        case .newThreads(let slot, let ours): try set(.unborn, target) { $0[slot] = ours }
        case .step(let thread): try set(.thread(thread), target) { $0.isStepping = true }
        case .threadHandler(let thread, let ours): if let ours { _ = try target.swapHandler(ours, of: .thread(thread)) }
        }
    }

    private func set(_ whose: MarkThreads, _ target: MachMarkTarget, _ change: (inout MarkRegisters) -> Void) throws {
        var registers = try target.registers(of: whose)
        change(&registers)
        try target.setRegisters(registers, of: whose)
    }

    private func write(_ bytes: [UInt8], _ at: UInt64, _ target: MachMarkTarget) throws {
        let page = at - at % MarkLimits.page, before = try target.region(at: at).protection
        try target.hold()
        try target.setProtection(MarkProtection.writing, page: page)
        try target.write(bytes, at: at)
        try target.flush(at: at, count: bytes.count)
        try target.setProtection(before, page: page)
        try target.letGo()
    }

    private var before: [UInt8] = []
    private func flip() throws {
        guard let target, case .code(let at, let ours)? = marks.first else { throw Trouble(text: "no code") }
        if before.isEmpty { before = try target.read(at: at, count: ours.count) }
        try write(ours, at, target)
        try write(before, at, target)
    }
}

signal(SIGPIPE, SIG_IGN)
Stand().run()
