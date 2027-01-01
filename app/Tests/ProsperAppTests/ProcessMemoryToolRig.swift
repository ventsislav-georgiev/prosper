import Darwin
import Foundation
import ProcessMemoryCore
import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppBlock
import ProsperAppStageCore
import XCTest

/// #3053: the memory tool's server in this process, with the test at the other end of its pipe. Nothing here asks macOS for a
/// port: the read port is always the test's own answer.
final class LabToolRig: @unchecked Sendable {
    static let target = LabTarget(pid: 4711, unique: 99, version: 7, path: "/Users/example/Games/Practice")
    static let facts = LabFacts(pid: 4711, unique: 99, version: 7, users: [getuid(), getuid(), getuid()], path: target.path, flags: 0)

    /// What the tool asks, and one answer for all; nil: the question stays open.
    final class Asker: LabAsking {
        let asked = Shared<[LabQuestion]>([])
        /// How often the question was taken back.
        let withdrawn = Shared(0)
        enum Answer { case no, read, change, other(LabAbout) }
        let answer: Answer?
        /// Before the answer.
        let before: @Sendable () -> Void
        init(_ answer: Answer?, before: @escaping @Sendable () -> Void = {}) { (self.answer, self.before) = (answer, before) }
        func withdraw() { withdrawn.change { $0 += 1 } }
        func ask(_ question: LabQuestion, answer: @escaping @Sendable (LabAnswer) -> Void) {
            asked.change { $0.append(question) }
            let mine: LabAnswer
            switch self.answer {
            case nil: return
            case .no: mine = .no
            case .read: mine = .yes(LabYes(question.about, .read))
            case .change: mine = .yes(LabYes(question.about, .change))
            case .other(let about): mine = .yes(LabYes(about, .read))
            }
            before()
            answer(mine)
            answer(mine)   // only the first counts
        }
    }

    let prosper: Int32
    let ports = Shared(0)
    /// How often the port that can change was asked for (#3411).
    let controls = Shared(0)
    let exit = Shared<StageExit?>(nil)
    let server: LabServer
    private var decoder = LabDecoder(longest: LabWire.longestReply)
    private var isClosed = false

    /// A system that knows one made-up program and gives no port.
    static func system(_ port: @escaping @Sendable (LabYes) -> (kern_return_t, mach_port_t) = { _ in (KERN_FAILURE, 0) }) -> LabSystem {
        var system = LabSystem(readPort: port, controlPort: { _ in (KERN_FAILURE, 0) })
        system.home = nil
        system.look = { $0 == LabToolRig.target.pid ? LabToolRig.facts : nil }
        system.judge = { _, _ in .ask(maker: "TEAM123456", lines: [.runsCommands], ownBuildBox: false) }
        system.watch = { _, _ in LabWatch(nil) }
        return system
    }

    init(_ system: LabSystem, asker: (any LabAsking)?, folder: URL, open: Double = 60, progress: Double = 0.25, first: [UInt8] = [],
         peer change: (inout StagePeer) -> Void = { _ in }, limits alter: (inout LabServerLimits) -> Void = { _ in },
         settings adjust: (inout ScanSettings) -> Void = { _ in }) throws {
        let ends = try XCTUnwrap(StagePipe.pair())
        prosper = ends.prosper
        var peer = StagePeer(identifier: "org.example.right") { getpid() }
        peer.skipsSignature = true
        change(&peer)
        var limits = LabServerLimits()
        (limits.open, limits.progress) = (open, progress)
        alter(&limits)
        var system = system
        let ports = ports, exit = exit, real = system.readPort
        system.readPort = { yes in
            ports.change { $0 += 1 }
            return real(yes)
        }
        let controls = controls, control = system.controlPort
        system.controlPort = { yes in
            controls.change { $0 += 1 }
            return control(yes)
        }
        if !first.isEmpty { XCTAssertEqual(Darwin.send(prosper, first, first.count, 0), first.count) }
        var settings = ScanSettings(folder: folder, freeSpace: { 1 << 50 })
        adjust(&settings)
        server = LabServer(pipe: ends.helper, queue: DispatchQueue(label: "lab-rig"), peer: peer, system: system, asker: asker,
                           settings: settings, limits: limits, onEnd: { end in exit.value = end })
        server.start()
    }

    deinit { close() }

    func close() {
        if !isClosed { Darwin.close(prosper) }
        isClosed = true
    }

    func say(_ message: LabMessage) {
        let frame = LabWire.frame(message)
        // #3615, #3616: its file goes with the first byte.
        let handed: LabHanded
        switch message {
        case .call(_, .takeStart(_, _, let file)), .call(_, .takePaths(let file)): handed = file
        default: return say(raw: frame)
        }
        var sent = 0
        let end = Date(timeIntervalSinceNow: 60)
        while sent <= 0, Date() < end {
            sent = frame.withUnsafeBytes { handed.file.send($0, to: prosper).count }
            if sent <= 0 { usleep(1000) }
        }
        say(raw: Array(frame.dropFirst(max(0, sent))))
    }
    /// In pieces, when it is more than the pipe holds.
    func say(raw: [UInt8]) {
        var rest = raw[...]
        let end = Date(timeIntervalSinceNow: 60)
        while !rest.isEmpty, Date() < end {
            let sent = rest.withUnsafeBytes { Darwin.send(prosper, $0.baseAddress, $0.count, 0) }
            if sent > 0 { rest = rest.dropFirst(sent) } else { usleep(1000) }
        }
        XCTAssertTrue(rest.isEmpty, "not all of it went out")
    }

    /// The next word of the tool; nil: it ended, or said nothing for a minute.
    func next() throws -> LabMessage? {
        let end = Date(timeIntervalSinceNow: 60)
        while Date() < end {
            if let message = try decoder.next() { return message }
            switch StagePipe.receiveLoad(prosper) {
            case .load(let load): decoder.push(load)
            case .end: return nil
            case .nothing: usleep(1000)
            }
        }
        XCTFail("nothing for a minute")
        return nil
    }

    /// Takes the ask and names the program.
    func open(_ target: LabTarget = LabToolRig.target, asker: String = "Claude in session \"api\"", session: LabSession = .none, reach: LabReach) throws {
        XCTAssertEqual(try next(), .ask)
        say(.open(LabOpen(target: target, asker: asker, session: session, reach: reach)))
    }

    func ended() -> StageExit? {
        waitFor { self.exit.value != nil }
        return exit.value
    }

    @discardableResult
    func waitFor(_ isTrue: () -> Bool) -> Bool {
        let end = Date(timeIntervalSinceNow: 60)
        while !isTrue(), Date() < end { usleep(1000) }
        return isTrue()
    }
}

/// One start of the real program ProsperMemoryTool, as the app would start it, with a made-up answer. Its port is the practice
/// program's own: the tool asks for it by a service port of this test (LabPort.gift), never macOS.
final class LabRealTool: Sendable {
    static let word = "--made-up-memory-asker"

    let events = LabEvents(), exit = Shared<Int32?>(nil)
    /// #3451: of the process this started; 0 before that.
    let pid = Shared<pid_t>(0)
    /// How often the tool asked for the port.
    let asked = Shared(0)
    /// What the hand-over met, with the kernel's answers.
    let notes = Shared<[String]>([])

    /// `gives`: false throws the tool's question away. `ports`: how many questions are answered. `also` hears what `events` hears.
    func client(_ answer: String, on practice: PracticeRig, folder: URL, asker: String = "", isAnyParent: Bool = true, gives: Bool = true, ports: Int = 1,
                also: @escaping @Sendable (MemoryToolEvent) -> Void = { _ in }) throws -> MemoryToolClient {
        let facts = try XCTUnwrap(LabSystem.systemLook(practice.child.pid))
        let target = LabTarget(pid: facts.pid, unique: facts.unique, version: facts.version, path: try XCTUnwrap(facts.path))
        let url = Bundle(for: LabToolRig.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ProsperMemoryTool")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url.path), "no ProsperMemoryTool in the build folder")
        let base = StageProcess.spawner(executable: url.path, arguments: [Self.word, answer, folder.path] + (isAnyParent ? ["--any-parent"] : []),
                                        testWord: Self.word)
        return MemoryToolClient(LabOpen(target: target, asker: asker, session: .none, reach: .lab), spawner: { [self] pipe, onExit in
            withService(of: practice, gives, ports) {
                let child = base(pipe) { [exit] code in
                    exit.value = code
                    onExit(code)
                }
                pid.value = child?.pid ?? 0
                return child
            }
        }, proof: {
            var peer = StagePeer.child($0, identifier: MemoryToolClient.identifier)
            peer.skipsSignature = true
            return peer
        }, onEvent: { [add = events.add] event in
            add(event)
            also(event)
        })
    }

    /// Everything known of this start, for the text of a red row.
    var story: String { "events \(events.all.value), exit \(String(describing: exit.value)), asked \(asked.value), hand-over \(notes.value)" }

    /// Throws at the first other word, with the reason.
    func opened() throws {
        guard events.first({ _ in true }) == .opened(pageSize: Int(getpagesize())) else { throw MemoryPracticeTests.Trouble(description: "not opened: \(story)") }
    }

    /// The exit code, awaited for a minute.
    func ended() -> Int32? {
        let end = Date(timeIntervalSinceNow: 60)
        while exit.value == nil, Date() < end { usleep(1000) }
        return exit.value
    }

    /// A child started in `body` finds a service port of this test in its third registered slot; the slots are put back.
    private func withService(of practice: PracticeRig, _ gives: Bool, _ ports: Int, _ body: () -> StageChild?) -> StageChild? {
        func failed(_ what: String, _ answer: kern_return_t) -> StageChild? {
            notes.change { $0.append("\(what): \(answer)") }
            return nil
        }
        var service = mach_port_t(MACH_PORT_NULL)
        let made = mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &service)
        guard made == KERN_SUCCESS else { return failed("no service port", made) }
        let right = mach_port_insert_right(mach_task_self_, service, service, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND))
        guard right == KERN_SUCCESS else {
            mach_port_mod_refs(mach_task_self_, service, MACH_PORT_RIGHT_RECEIVE, -1)
            return failed("no right to the service port", right)
        }
        var child: StageChild?
        // It answers, and then takes the port away, also when no child came.
        defer {
            let isStarted = child != nil, task = practice.controlPort(), port = service
            Thread.detachNewThread { [self] in serve(port, task, isStarted, gives, ports) }
        }
        var list: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        let looked = mach_ports_lookup(mach_task_self_, &list, &count)
        guard looked == KERN_SUCCESS, let list, count == 3 else { return failed("no slots (\(count))", looked) }
        var before = [list[0], list[1], list[2]], now = [list[0], list[1], service]
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(3 * MemoryLayout<mach_port_t>.stride))
        let registered = mach_ports_register(mach_task_self_, &now, 3)
        guard registered == KERN_SUCCESS else { return failed("the service port is not registered", registered) }
        defer { mach_ports_register(mach_task_self_, &before, 3) }
        child = body()
        return child ?? failed("the program did not start", KERN_FAILURE)
    }

    /// Answers this many questions with the control port, waits for the first 10 s at most and for others until the tool ends, and
    /// gives all three rights back.
    private func serve(_ service: mach_port_t, _ task: mach_port_t, _ isStarted: Bool, _ gives: Bool, _ ports: Int) {
        let room = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 8)
        defer {
            room.deallocate()
            mach_port_deallocate(mach_task_self_, task)
            mach_port_deallocate(mach_task_self_, service)
            mach_port_mod_refs(mach_task_self_, service, MACH_PORT_RIGHT_RECEIVE, -1)
        }
        guard isStarted else { return }
        for number in 0..<ports where number == 0 || exit.value == nil {
            guard serveOne(room, service, task, gives, within: number == 0 ? 10 : 100) else { return }
        }
    }

    /// false: no more are answered.
    private func serveOne(_ room: UnsafeMutableRawPointer, _ service: mach_port_t, _ task: mach_port_t, _ gives: Bool, within seconds: Double) -> Bool {
        let none = mach_port_name_t(MACH_PORT_NULL), head = room.assumingMemoryBound(to: mach_msg_header_t.self)
        memset(room, 0, 256)
        let end = Date(timeIntervalSinceNow: seconds)
        var got = MACH_RCV_TIMED_OUT
        while got == MACH_RCV_TIMED_OUT, exit.value == nil, Date() < end { got = mach_msg(head, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 256, service, 50, none) }
        guard got == MACH_MSG_SUCCESS, head.pointee.msgh_id == LabPort.giftWord else {
            notes.change { $0.append("the tool did not ask: \(got)") }
            return false
        }
        asked.change { $0 += 1 }
        let reply = head.pointee.msgh_remote_port
        guard gives else {
            notes.change { $0.append("thrown away") }
            mach_port_deallocate(mach_task_self_, reply)
            return false
        }
        memset(room, 0, 256)
        head.pointee.msgh_bits = MACH_MSGH_BITS_COMPLEX | mach_msg_bits_t(MACH_MSG_TYPE_MOVE_SEND_ONCE)
        head.pointee.msgh_size = 40
        head.pointee.msgh_remote_port = reply
        head.pointee.msgh_id = LabPort.giftWord
        // As LabPort.gift reads it; the last word is the kind of right.
        room.storeBytes(of: 1, toByteOffset: 24, as: UInt32.self)
        room.storeBytes(of: task, toByteOffset: 28, as: mach_port_t.self)
        room.storeBytes(of: UInt32(MACH_MSG_TYPE_COPY_SEND) << 16, toByteOffset: 36, as: UInt32.self)
        let sent = mach_msg(head, MACH_SEND_MSG | MACH_SEND_TIMEOUT, 40, 0, none, 10_000, none)
        notes.change { $0.append("answered: \(sent)") }
        if sent != MACH_MSG_SUCCESS { mach_port_deallocate(mach_task_self_, reply) }   // so that the tool hears of it
        return sent == MACH_MSG_SUCCESS
    }
}

/// What a client told, in order.
final class LabEvents: Sendable {
    let all = Shared<[MemoryToolEvent]>([])
    var add: @Sendable (MemoryToolEvent) -> Void { { [all] event in all.change { $0.append(event) } } }
    /// The first that fits, awaited for a minute; nil at once when the end came without one.
    func first(_ fits: (MemoryToolEvent) -> Bool) -> MemoryToolEvent? {
        let end = Date(timeIntervalSinceNow: 60)
        while Date() < end {
            let now = all.value
            if let found = now.first(where: fits) { return found }
            if case .ended? = now.last { return nil }
            usleep(1000)
        }
        return nil
    }
    var end: MemoryToolEvent? { first { if case .ended = $0 { true } else { false } } }
}

extension MemoryToolClient {
    /// The answer, awaited for a minute.
    func answer(_ call: LabCall) -> Reply? {
        let got = Shared<Reply?>(nil), done = DispatchSemaphore(value: 0)
        self.call(call) {
            got.value = $0
            done.signal()
        }
        _ = done.wait(timeout: .now() + 60)
        return got.value
    }
}

/// #3401: a rule writes sizes only (SizesOnly). Those of a test are made up, so a red row says all of it.
extension LabRule {
    var told: String {
        "\(kind) \(type) \(subject) [\(first)] [\(second)] ignoresCase \(ignoresCase) isNot \(isNot) isPercent \(isPercent) \(rounding) [\(locale)]"
    }
}

extension LabCall {
    var told: String {
        switch self {
        case .scanStart(let rule, let step, _, let range, let ending, _, _): "scanStart \(rule.told) step \(step) \(range) \(String(describing: ending))"
        case .scanNext(let rule, let base, let repeats, _): "scanNext \(rule.told) base \(base) repeats \(repeats)"
        case .regions, .readMany, .scanUndo, .forget, .dropSet, .results, .askToChange, .takeBack, .change, .hold, .letGo, .modulesStamp, .modules, .pause, .goOn, .mapStart, .pathsStart, .pathsGoOn, .pathsAnswer, .paths, .textsStart, .textsStop, .texts, .handMap, .handPaths, .takeStart, .takePaths, .checkPaths, .letGoStarts: "\(self)"
        }
    }
}

extension LabHanded {
    /// #3615: a file as it should be (isRight), with these bytes.
    static func madeUp(_ folder: URL, _ bytes: [UInt8] = [7, 7, 7], mode: Int32 = O_RDONLY, keepsName: Bool = false) throws -> LabHanded {
        let url = folder.appendingPathComponent(UUID().uuidString)
        try Data(bytes).write(to: url)
        return try taking(url, mode: mode, keepsName: keepsName)
    }

    /// The name goes, as the tool does it.
    static func taking(_ url: URL, mode: Int32 = O_RDONLY, keepsName: Bool = false) throws -> LabHanded {
        let descriptor = Darwin.open(url.path, mode | O_CLOEXEC)
        defer { Darwin.close(descriptor) }
        if !keepsName { unlink(url.path) }
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0 else { throw MemoryPracticeTests.Trouble(description: "no file: \(errno)") }
        return LabHanded(size: UInt64(info.st_size), file: try XCTUnwrap(StageFile(copying: descriptor)))
    }
}
