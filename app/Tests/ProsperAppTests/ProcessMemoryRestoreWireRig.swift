import CCPoolKeeperCore
import Darwin
import Foundation
@testable import ProcessMemoryRestore
@testable import ProcessMemoryRestoreWire
@testable import ProsperAppStageCore
import XCTest

/// #3416: the ports of both sides as numbers in one place, as the kernel would hold them.
final class MadeUpPorts: MarkServicePorts, MarkAskedPorts {
    static let control: UInt32 = 4242, service: UInt32 = 71
    var made = MadeUpPorts.service, isSlotSettable: (UInt32) -> Bool = { _ in true }, canAnswer = true
    var slots: [UInt32] = [], questions: [Data] = [], answers: [UInt32] = [], given: [UInt32] = [], dropped: [UInt32] = [], returned: [UInt32] = []
    /// What macOS writes into a message of the clean-up process.
    var asker: () -> Data? = { nil }
    var owner: MarkIdentity? = MarkIdentity(pid: 7, version: 3)

    func make() -> UInt32 { made }
    func setSlot(_ port: UInt32) -> Bool {
        guard isSlotSettable(port) else { return false }
        slots.append(port)
        return true
    }
    func question() -> Data? { questions.isEmpty ? nil : questions.removeFirst() }
    func answer(_ port: UInt32) -> Bool {
        guard canAnswer else { return false }
        given.append(port)
        answers.append(port)
        return true
    }
    func drop(_ port: UInt32) { dropped.append(port) }

    func ask() -> Bool {
        guard let token = asker() else { return false }
        questions.append(token)
        return true
    }
    func answer() -> UInt32? { answers.isEmpty ? nil : answers.removeFirst() }
    func identity(of port: UInt32) -> MarkIdentity? { owner }
    func giveBack(_ port: UInt32) { returned.append(port) }
}

/// Counts calls, from any thread.
final class WireCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var now: Int { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    func next() -> Int { lock.withLock { value += 1; return value } }
}

enum WirePeer {
    static let identifier = "org.example.right"
    /// This process is at both ends of the pair.
    static func right(_ identifier: String = identifier) -> StagePeer {
        var peer = StagePeer(identifier: identifier) { getpid() }
        peer.team = { "TEAM123456" }
        peer.signed = { _, team, identifier in team == "TEAM123456" && identifier == WirePeer.identifier }
        return peer
    }
    /// What the kernel keeps about our start, with this version of the parent.
    static func start(_ version: UInt32) -> Data {
        var info = Data(count: 56)
        withUnsafeBytes(of: version) { info.replaceSubrange(36..<40, with: $0) }
        return info
    }
    static let version: UInt32 = {
        guard let ends = StagePipe.pair() else { return 0 }
        defer { Darwin.close(ends.prosper); Darwin.close(ends.helper) }
        return PortKeeper.systemPeerToken(ends.helper)?.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self) } ?? 0
    }()
    static func changed(_ token: Data?, value: Int) -> Data? {
        guard var token, token.count == 32 else { return nil }
        token[value * 4] ^= 1
        return token
    }
}

/// The tool and the clean-up process of #3408, each behind its end of a real socket pair. The target and the clock are made up.
final class WiredPair {
    let world = MadeUpWorld(), ports = MadeUpPorts()
    let toolCalls: MadeUpCalls, cleanerCalls: MadeUpCalls
    let toolPipe: MarkPipe, cleanerPipe: MarkPipe, giver: MarkPortGiver, prosper: MarkFateReader
    private let fate: MarkFateWriter
    private(set) var tool: MarkTool!, toolEnd: MarkToolEnd!, cleanerEnd: MarkCleanerEnd!
    var isToolDead = false, isCleanerDead = false, isToolHanging = false, endsOfTool = 0, endsOfCleaner = 0
    var toolTraps: [MarkTrap] = []

    /// `forTool`: how the tool looks at the clean-up process.
    init(forTool: (inout StagePeer) -> Void = { _ in }, forCleaner: (inout StagePeer) -> Void = { _ in }, toolsPeer: StagePeer = WirePeer.right(),
         cleanersPeer: StagePeer = WirePeer.right()) throws {
        let ends = try XCTUnwrap(StagePipe.pair()), byte = try XCTUnwrap(MarkFate.pipe())
        (toolPipe, cleanerPipe) = (MarkPipe(owning: ends.prosper), MarkPipe(owning: ends.helper))
        (prosper, fate) = (MarkFateReader(owning: byte.prosper), try XCTUnwrap(MarkFateWriter(owning: byte.cleaner)))
        toolCalls = MadeUpCalls(world, world.target, MadeUp.tool.port)
        cleanerCalls = MadeUpCalls(world, world.target, MadeUp.cleaner.port)
        giver = MarkPortGiver(control: MadeUpPorts.control, ports: ports)
        var ofCleaner = toolsPeer, ofTool = cleanersPeer
        ofTool.starter = { WirePeer.start(WirePeer.version) }
        forTool(&ofCleaner)
        forCleaner(&ofTool)
        let world = world, calls = cleanerCalls
        ports.asker = { [fd = ends.prosper] in PortKeeper.systemPeerToken(fd) }
        toolEnd = MarkToolEnd(pipe: toolPipe, peer: ofCleaner, giver: giver, now: { world.clock }, endCleaner: { [unowned self] in
            endsOfCleaner += 1
            killCleaner()
            return true
        })
        cleanerEnd = MarkCleanerEnd(pipe: cleanerPipe, peer: ofTool, ports: ports, prosper: fate, now: { world.clock }, endTool: { [unowned self] in
            endsOfTool += 1
            return false
        }, make: { port, link in
            XCTAssertEqual(port, MadeUpPorts.control)
            return MarkCleaner(target: calls, link: link, handler: MadeUp.cleaner)
        })
        tool = MarkTool(target: toolCalls, link: toolEnd, handler: MadeUp.tool)
        toolEnd.tool = tool
    }

    func close() {
        toolPipe.close()
        cleanerPipe.close()
        fate.close()
    }

    var program: MadeUpProgram { world.target }
    var cleaner: MarkCleaner? { cleanerEnd.cleaner }

    /// The tool has started it, and it has begun.
    func start() {
        XCTAssertTrue(giver.lay() && giver.started())
        cleanerEnd.begin()
    }
    func open() {
        start()
        pump()
        XCTAssertEqual(tool.phase, .ready)
    }

    func killTool() {
        guard !isToolDead else { return }
        (isToolDead, toolTraps) = (true, [])
        toolPipe.close()
        world.end(MadeUp.tool.port)
    }
    func killCleaner() {
        guard !isCleanerDead else { return }
        isCleanerDead = true
        cleanerPipe.close()
        fate.close()
        world.end(MadeUp.cleaner.port)
    }
    func tellEnds() {
        pump()
        if isToolDead, !isCleanerDead { cleaner?.toolExited() }
        pump()
    }

    /// Until nothing lies in a pipe or a port.
    func pump(file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<10_000 {
            if tool.phase == .takingBack, !toolTraps.isEmpty { tool.trap(toolTraps.removeFirst()) }
            if !world.fresh.isEmpty {
                let trap = world.fresh.removeFirst()
                guard let hit = world.hits[trap.number] else { continue }
                if hit.holder == MadeUp.cleaner.port { cleaner?.trap(trap) } else if hit.holder == MadeUp.tool.port {
                    if tool.phase == .takingBack { tool.trap(trap) } else { toolTraps.append(trap) }
                }
            } else if !isCleanerDead, cleanerEnd.end == nil, cleanerPipe.hasNews(within: 0) {
                cleanerEnd.read()
            } else if !isToolDead, !isToolHanging, toolEnd.end == nil, toolPipe.hasNews(within: 0) {
                toolEnd.read()
            } else { return }
        }
        XCTFail("it never gets quiet", file: file, line: line)
    }

    func run(_ limit: UInt64 = 5000) {
        let end = world.clock + limit
        while true {
            pump()
            if tool.isEnded, !isToolDead, !isToolHanging {
                killTool()
                tellEnds()
            }
            if !isCleanerDead, cleaner?.isEnded ?? (cleanerEnd.end != nil) { killCleaner() }
            let ticks = [isCleanerDead ? nil : cleanerEnd.nextTick, isToolDead || isToolHanging ? nil : toolEnd.nextTick].compactMap(\.self)
            guard let next = ticks.min(), next <= end else {
                world.clock = max(world.clock, end)
                return
            }
            world.clock = max(world.clock + 1, next)
            if !isCleanerDead { cleanerEnd.tick() }
            if !isToolDead, !isToolHanging { toolEnd.tick() }
        }
    }

    // MARK: one side by hand

    func raw(_ bytes: [UInt8], from pipe: MarkPipe, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Darwin.send(pipe.fd, bytes, bytes.count, 0), bytes.count, file: file, line: line)
    }
    /// What the clean-up process has said, read past the tool.
    func said() throws -> [MarkCleanerWord] {
        var decoder = MarkDecoder<MarkCleanerWord>(), words: [MarkCleanerWord] = []
        while case .bytes(let bytes) = toolPipe.receive() { decoder.push(bytes) }
        while let word = try decoder.next() { words.append(word) }
        return words
    }
}

enum WireWords {
    static let marks: [Mark] = [
        .code(at: 0x1_0000_0100, ours: [0, 0, 0x20, 0xD4]), .code(at: 4, ours: []), .protection(page: 0x1_0000_0000, ours: 3), .protection(page: 0, ours: -1),
        .register(thread: 77, slot: MarkSlotPlace(.stop, 5), ours: MarkSlot(address: 1, control: .max)), .register(thread: .max, slot: MarkSlotPlace(.watch, 255), ours: .off),
        .newThreads(slot: MarkSlotPlace(.watch, 0), ours: MarkSlot(address: 0x0102_0304_0506_0708, control: 0x1E5)), .step(thread: 9), .threadHandler(thread: 10, ours: nil),
    ]
    static let page = Mark.code(at: 0x1_0000_0000, ours: (0..<MarkLimits.mostCode).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    static let tool: [MarkToolWord] = [
        .take(MarkIdentity(pid: 0x0102_0304, version: 0xFFFF_FFFE)), .note(1, marks), .note(.max, []), .note(2, [page]), .done(3), .reopen(4), .gone(0x0A0B_0C0D), .yours(thread: .max), .alive(6), .takingBack, .leave,
    ]
    static let cleaner: [MarkCleanerWord] = [.ready, .noted(2), .reopened(3), .dropped(.max), .stillThere(5), .areYouThere(6), .newThread(0x0102_0304_0506_0708), .goAhead]
        + MarkRefusal.onWire.map { .refused(1, $0) } + [.nothingToDo, .allBack, .someForeign, .notAllBack].map { .left($0) }
}
