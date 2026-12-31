import Foundation
@testable import ProcessMemoryRestore

/// #3408: a made-up program, the kernel's part in it, and the two processes that change it. Nothing here is real.
enum MadeUp {
    static let page: UInt64 = 0x1_0000_0000, data = page + MarkLimits.page, library = page + 2 * MarkLimits.page, second = page + 3 * MarkLimits.page
    static let brk: [UInt8] = [0x00, 0x00, 0x20, 0xD4]
    static let cleaner = MarkHandler(port: 100, kinds: 64, behaviour: 1, flavour: 7), tool = MarkHandler(port: 200, kinds: 64, behaviour: 1, flavour: 7)
    static let other = MarkHandler(port: 300, kinds: 64, behaviour: 2, flavour: 5)
    static let slot = MarkSlot(address: page + 0x40, control: 0x1E5), foreignSlot = MarkSlot(address: page + 0x80, control: 0x1E5)
    static let watch = MarkSlotPlace(.watch, 0)
}

final class MadeUpProgram {
    struct Page { var bytes: [UInt8], protection: Int32, isShared = false, hasSecondAddress = false }
    struct Thread: Equatable { var registers: MarkRegisters, handler = MarkHandler.none }
    let number: UInt64
    var pages: [UInt64: Page], threads: [UInt64: Thread], unborn: MarkRegisters, handler = MarkHandler.none
    /// Who holds it, and which thread who froze.
    var holds: Set<UInt32> = [], frozen: [UInt64: UInt32] = [:]
    var isGone = false, wasEndedByUs = false, hasExeced = false, hasTargetsFile = true

    static let code = (0..<Int(MarkLimits.page)).map { UInt8(truncatingIfNeeded: $0 % 4 == 3 ? 0x91 : $0 / 4) }

    init(number: UInt64) {
        self.number = number
        let off = MarkRegisters(stops: Array(repeating: .off, count: 6), watches: Array(repeating: .off, count: 4))
        let code = Self.code
        pages = [MadeUp.page: Page(bytes: code, protection: 5), MadeUp.data: Page(bytes: code, protection: 3),
                 MadeUp.library: Page(bytes: code, protection: 5, isShared: true), MadeUp.second: Page(bytes: code, protection: 5)]
        (threads, unborn) = ([1: Thread(registers: off), 2: Thread(registers: off)], off)
    }

    func fork(_ number: UInt64) -> MadeUpProgram {
        let copy = MadeUpProgram(number: number)
        (copy.pages, copy.threads, copy.handler, copy.hasTargetsFile) = (pages, [number * 10: Thread(registers: copy.unborn)], handler, hasTargetsFile)
        return copy
    }

    func bytes(_ at: UInt64, _ count: Int = 4) -> [UInt8] {
        let from = Int(at % MarkLimits.page)
        return Array(pages[at - at % MarkLimits.page]?.bytes[from..<from + count] ?? [])
    }

    func set(_ bytes: [UInt8], _ at: UInt64) {
        let from = Int(at % MarkLimits.page)
        for page in [at - at % MarkLimits.page] + (twins.contains(at - at % MarkLimits.page) ? twins : []) {
            pages[page]?.bytes.replaceSubrange(from..<from + bytes.count, with: bytes)
        }
    }

    /// #3439: the program gives the page `MadeUp.page` a second address, `MadeUp.second`.
    private(set) var twins: [UInt64] = []
    /// macOS opens the page as a copy only.
    var refusesBoth = false
    func makeTwin() {
        pages[MadeUp.second] = pages[MadeUp.page]
        twins = [MadeUp.page, MadeUp.second]
        for page in twins { pages[page]?.hasSecondAddress = true }
    }

    /// The kernel copies a page: its second address is another page from now on.
    func cut(_ page: UInt64) {
        guard twins.contains(page) else { return }
        pages[page]?.hasSecondAddress = false
        twins = []
    }

    func born(_ id: UInt64) { threads[id] = Thread(registers: unborn) }
}

final class MadeUpWorld {
    var clock: UInt64 = 10_000
    let target = MadeUpProgram(number: 1)
    var copies: [MadeUpProgram] = []
    var deadPorts: Set<UInt32> = []
    struct Hit { var program: MadeUpProgram, trap: MarkTrap, holder: UInt32 }
    var hits: [UInt64: Hit] = [:], fresh: [MarkTrap] = [], answers: [UInt64: MarkAnswer] = [:], dropped: [UInt64] = []
    private var last: UInt64 = 0

    func isLive(_ handler: MarkHandler) -> Bool { handler.port != 0 && !handler.isDead && !deadPorts.contains(handler.port) }
    func seen(_ handler: MarkHandler) -> MarkHandler {
        guard deadPorts.contains(handler.port) else { return handler }
        var handler = handler
        handler.port = .max
        return handler
    }

    /// A thread runs into a mark: its own handler is asked, then the task's; without one the program ends.
    @discardableResult func hit(_ program: MadeUpProgram, _ thread: UInt64, _ at: UInt64) -> MarkTrap {
        last += 1
        let trap = MarkTrap(number: last, thread: thread, at: at)
        ask(program, trap, [program.threads[thread]?.handler, program.handler])
        return trap
    }

    private func ask(_ program: MadeUpProgram, _ trap: MarkTrap, _ handlers: [MarkHandler?]) {
        guard let handler = handlers.compactMap(\.self).first(where: isLive) else {
            (program.isGone, program.wasEndedByUs) = (true, true)
            return
        }
        hits[trap.number] = Hit(program: program, trap: trap, holder: handler.port)
        fresh.append(trap)
    }

    /// The kernel lifts holds and hands unanswered traps on.
    func end(_ port: UInt32) {
        deadPorts.insert(port)
        for program in [target] + copies {
            program.holds.remove(port)
            program.frozen = program.frozen.filter { $0.value != port }
        }
        fresh.removeAll { hits[$0.number]?.holder == port }
        for hit in hits.values.sorted(by: { $0.trap.number < $1.trap.number }) where hit.holder == port {
            hits[hit.trap.number] = nil
            if !hit.program.isGone { ask(hit.program, hit.trap, [hit.program.handler]) }
        }
    }

    func answer(_ trap: MarkTrap, _ answer: MarkAnswer) {
        guard let hit = hits.removeValue(forKey: trap.number) else { return }
        answers[trap.number] = answer
        let program = hit.program
        guard !program.isGone, let thread = program.threads[trap.thread] else { return }
        if answer == .notHandled {
            if program.handler.port == hit.holder || !isLive(program.handler) { (program.isGone, program.wasEndedByUs) = (true, true) }
        } else if program.bytes(trap.at) == MadeUp.brk || (thread.registers.stops + thread.registers.watches).contains(where: { $0.isOn && $0.address == trap.at }) {
            self.hit(program, trap.thread, trap.at)
        }
    }
}

/// One process's calls into one program.
final class MadeUpCalls: MarkTarget {
    enum Call: String, CaseIterable {
        case identity, hold, letGo, threads, region, read, write, setProtection, flush, registers, setRegisters, handler, swapHandler, sender, answer, copy, living
    }

    let world: MadeUpWorld, program: MadeUpProgram, port: UInt32
    /// Asked before each call: an error of its own.
    var fault: (Call) -> MarkFault? = { _ in nil }
    var before: (Call) -> Void = { _ in }
    var log: [Call] = []
    /// Changed something while the program ran, or asked for a second hold.
    var slips: [String] = []

    init(_ world: MadeUpWorld, _ program: MadeUpProgram, _ port: UInt32) { (self.world, self.program, self.port) = (world, program, port) }

    private func enter(_ call: Call, needsProgram: Bool = true) throws(MarkFault) {
        before(call)
        log.append(call)
        if needsProgram, isGone() { throw .gone }
        if let fault = fault(call) { throw fault }
    }

    private func change(_ call: Call) throws(MarkFault) {
        try enter(call)
        if !program.holds.contains(port) { slips.append("\(call) without a hold") }
    }

    func now() -> UInt64 { world.clock }
    func isGone() -> Bool { program.isGone || program.hasExeced }
    func identity() throws(MarkFault) -> MarkIdentity {
        try enter(.identity)
        return MarkIdentity(pid: 7, version: 3)
    }
    func hold() throws(MarkFault) {
        try enter(.hold)
        if !program.holds.insert(port).inserted { slips.append("two holds") }
    }
    func letGo() throws(MarkFault) {
        try enter(.letGo)
        if program.holds.remove(port) == nil { slips.append("no hold") }
    }
    func threads() throws(MarkFault) -> [UInt64] {
        try enter(.threads)
        return program.threads.keys.sorted()
    }
    private func page(_ address: UInt64) throws(MarkFault) -> MadeUpProgram.Page {
        guard let page = program.pages[address - address % MarkLimits.page] else { throw .nothingThere }
        return page
    }
    func region(at address: UInt64) throws(MarkFault) -> MarkRegion {
        try enter(.region)
        let page = try page(address)
        return MarkRegion(protection: page.protection, isShared: page.isShared, hasSecondAddress: page.hasSecondAddress)
    }
    func read(at address: UInt64, count: Int) throws(MarkFault) -> [UInt8] {
        try enter(.read)
        _ = try page(address)
        return program.bytes(address, count)
    }
    func write(_ bytes: [UInt8], at address: UInt64) throws(MarkFault) {
        try change(.write)
        guard try page(address).protection & 2 != 0 else { throw .refused(2) }
        program.set(bytes, address)
    }
    func setProtection(_ protection: Int32, page: UInt64, atEachAddress: Bool) throws(MarkFault) {
        try change(.setProtection)
        let before = try self.page(page).protection
        if before & 4 != 0, protection & ~before & 2 != 0 {
            if !atEachAddress { program.cut(page) } else if program.refusesBoth { throw .refused(2) }
        }
        program.pages[page]?.protection = protection
    }
    func flush(at address: UInt64, count: Int) throws(MarkFault) { try enter(.flush) }
    func registers(of threads: MarkThreads) throws(MarkFault) -> MarkRegisters {
        try enter(.registers)
        guard case .thread(let id) = threads else { return program.unborn }
        guard let thread = program.threads[id] else { throw .noThread }
        return thread.registers
    }
    func setRegisters(_ registers: MarkRegisters, of threads: MarkThreads) throws(MarkFault) {
        try change(.setRegisters)
        guard case .thread(let id) = threads else { return program.unborn = registers }
        guard program.threads[id] != nil else { throw .noThread }
        program.threads[id]?.registers = registers
    }
    func handler(of whose: MarkHandlers) throws(MarkFault) -> MarkHandler {
        try enter(.handler)
        guard case .thread(let id) = whose else { return world.seen(program.handler) }
        guard let thread = program.threads[id] else { throw .noThread }
        return world.seen(thread.handler)
    }
    func swapHandler(_ handler: MarkHandler, of whose: MarkHandlers) throws(MarkFault) -> MarkHandler {
        let old = try self.handler(of: whose)
        try enter(.swapHandler)
        if case .thread(let id) = whose { program.threads[id]?.handler = handler } else { program.handler = handler }
        return old
    }
    func sender(of trap: MarkTrap) throws(MarkFault) -> MarkSender {
        try enter(.sender, needsProgram: false)
        guard let from = world.hits[trap.number]?.program else { throw .gone }
        return MarkSender(program: from.number, isTarget: from === world.target && !from.hasExeced, hasExeced: from.hasExeced, hasTargetsFile: from.hasTargetsFile)
    }
    func answer(_ trap: MarkTrap, _ answer: MarkAnswer) throws(MarkFault) {
        try enter(.answer, needsProgram: false)
        world.answer(trap, answer)
    }
    func copy(of trap: MarkTrap) throws(MarkFault) -> any MarkTarget {
        try enter(.copy, needsProgram: false)
        guard let from = world.hits[trap.number]?.program else { throw .gone }
        return MadeUpCalls(world, from, port)
    }
    func dropPort(of trap: MarkTrap) { world.dropped.append(trap.number) }
    func hasLivingCopies(besides repaired: Set<UInt64>) throws(MarkFault) -> Bool {
        try enter(.living, needsProgram: false)
        return world.copies.contains { !$0.isGone && !$0.hasExeced && !repaired.contains($0.number) }
    }
}

/// Both processes and the two pipes between them. A word lies in its pipe until `pump`.
final class MadeUpPair: MarkToolLink, MarkCleanerLink {
    let world = MadeUpWorld()
    let toolCalls: MadeUpCalls, cleanerCalls: MadeUpCalls
    private(set) var cleaner: MarkCleaner!, tool: MarkTool!
    var toTool: [MarkCleanerWord] = [], toCleaner: [MarkToolWord] = []
    var isToolDead = false, isCleanerDead = false, isToolHanging = false
    var told: [MarkReport.Code] = [], sent: [MarkCleanerWord] = [], endsOfTool = 0, isProsperDead = false
    /// The tool ends by itself while the clean-up process writes this word.
    var toolDiesAt: (MarkCleanerWord) -> Bool = { _ in false }
    var toolTraps: [MarkTrap] = []

    init() {
        toolCalls = MadeUpCalls(world, world.target, MadeUp.tool.port)
        cleanerCalls = MadeUpCalls(world, world.target, MadeUp.cleaner.port)
        cleaner = MarkCleaner(target: cleanerCalls, link: self, handler: MadeUp.cleaner)
        tool = MarkTool(target: toolCalls, link: self, handler: MadeUp.tool)
    }

    var program: MadeUpProgram { world.target }

    /// The two hold each other.
    func close() { (cleaner, tool) = (nil, nil) }

    func send(_ word: MarkCleanerWord) -> Bool {
        sent.append(word)
        if toolDiesAt(word) { killTool() }
        guard !isToolDead else { return false }
        toTool.append(word)
        return true
    }
    func endTool() -> Bool {
        endsOfTool += 1
        return false
    }
    func tell(_ code: MarkReport.Code) -> Bool {
        told.append(code)
        return !isProsperDead
    }
    func send(_ word: MarkToolWord) -> Bool {
        guard !isCleanerDead else { return false }
        toCleaner.append(word)
        return true
    }
    func endCleaner() -> Bool {
        killCleaner()
        return true
    }

    func killTool() {
        guard !isToolDead else { return }
        (isToolDead, toTool, toolTraps) = (true, [], [])
        world.end(MadeUp.tool.port)
    }
    func killCleaner() {
        guard !isCleanerDead else { return }
        (isCleanerDead, toCleaner) = (true, [])
        world.end(MadeUp.cleaner.port)
    }

    func pump() {
        while true {
            if tool?.phase == .takingBack, !toolTraps.isEmpty { tool.trap(toolTraps.removeFirst()) }
            if !world.fresh.isEmpty {
                let trap = world.fresh.removeFirst()
                guard let hit = world.hits[trap.number] else { continue }
                if hit.holder == MadeUp.cleaner.port { cleaner.trap(trap) } else if hit.holder == MadeUp.tool.port {
                    if tool.phase == .takingBack { tool.trap(trap) } else { toolTraps.append(trap) }
                }
            } else if !toCleaner.isEmpty {
                cleaner.receive(toCleaner.removeFirst())
            } else if !toTool.isEmpty, !isToolHanging {
                tool.receive(toTool.removeFirst())
            } else { return }
        }
    }

    /// Tells each side what it would see of the other's end, once.
    func tellEnds() {
        if isToolDead, !isCleanerDead {
            pump()
            cleaner.pipeClosed()
            cleaner.toolExited()
        }
        if isCleanerDead, !isToolDead { tool.cleanerEnded() }
        pump()
    }

    /// Time goes on until both have ended or nothing is due before `limit`.
    func run(_ limit: UInt64 = 5000) {
        let end = world.clock + limit
        while true {
            pump()
            if tool.isEnded, !isToolDead, !isToolHanging {
                killTool()
                tellEnds()
            }
            // A side that has nothing more to do is a process that has ended.
            if cleaner.isEnded, !isCleanerDead { killCleaner() }
            let ticks = [isCleanerDead ? nil : cleaner.nextTick, isToolDead || isToolHanging ? nil : tool.nextTick].compactMap(\.self)
            guard let next = ticks.min(), next <= end else {
                world.clock = max(world.clock, end)
                return
            }
            world.clock = max(world.clock + 1, next)
            if !isCleanerDead, let due = cleaner.nextTick, due <= world.clock { cleaner.tick() }
            if !isToolDead, !isToolHanging, let due = tool.nextTick, due <= world.clock { tool.tick() }
        }
    }

    // MARK: what the tool does (C4 later)

    func open() throws {
        try tool.begin()
        pump()
    }

    /// Holds as the tool's own calls do.
    func held(_ body: () throws -> Void) rethrows {
        let isNew = program.holds.insert(MadeUp.tool.port).inserted
        try body()
        if isNew { program.holds.remove(MadeUp.tool.port) }
    }

    func write(_ bytes: [UInt8], _ at: UInt64) {
        let page = at - at % MarkLimits.page, old = program.pages[page]?.protection ?? 5
        held {
            program.pages[page]?.protection = 3
            program.set(bytes, at)
            program.pages[page]?.protection = old
        }
    }

    @discardableResult func put(_ marks: [Mark], isDone: Bool = true) throws -> UInt32 {
        let number = try tool.note(marks)
        pump()
        guard tool.mayChange(number) else { return number }
        for mark in marks {
            switch mark {
            case .code(let at, let ours): write(ours, at)
            case .protection(let page, let ours): program.pages[page]?.protection = ours
            case .register(let id, let slot, let ours): program.threads[id]?.registers[slot] = ours
            case .newThreads(let slot, let ours): program.unborn[slot] = ours
            case .step(let id): program.threads[id]?.registers.isStepping = true
            case .threadHandler(let id, _): program.threads[id]?.handler = MadeUp.tool
            }
        }
        if isDone { tool.done(number) }
        pump()
        return number
    }

    /// Takes a change of code off, as the tool does while it runs.
    func takeOff(_ number: UInt32) throws {
        try tool.reopen(number)
        pump()
        guard tool.mayChange(number), let change = tool.journal.marks.first(where: { $0.number == number }) else { return }
        for part in change.parts { if case .code(let at, _) = part.place, case .bytes(let old) = part.old, .bytes(program.bytes(at, old.count)) == part.ours { write(old, at) } }
        _ = tool.gone(number)
        pump()
    }
}

struct MadeUpDice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The six questions of the design, asked after each death.
struct MadeUpSnapshot: Equatable {
    var isAlive: Bool, bytes: [UInt64: [UInt8]], protections: [UInt64: Int32], registers: [UInt64: MarkRegisters], unborn: MarkRegisters
    var handlers: [UInt64: MarkHandler], isStanding: Bool

    init(_ world: MadeUpWorld, threads: Set<UInt64>? = nil) {
        let program = world.target
        isAlive = !program.isGone
        bytes = program.pages.mapValues(\.bytes)
        protections = program.pages.mapValues(\.protection)
        registers = program.threads.filter { threads?.contains($0.key) ?? true }.mapValues(\.registers)
        unborn = program.unborn
        // 0: the task's.
        handlers = program.threads.filter { threads?.contains($0.key) ?? true }.mapValues { world.seen($0.handler) }
        handlers[0] = world.seen(program.handler)
        // What another debugger was asked is not our matter.
        isStanding = !program.holds.isEmpty || !program.frozen.isEmpty || world.hits.values.contains { $0.program === program && $0.holder != MadeUp.other.port }
    }

    /// Which of the six are not as they were.
    func wrong(_ before: MadeUpSnapshot) -> [String] {
        [isAlive == before.isAlive ? nil : "alive", bytes == before.bytes ? nil : "bytes", protections == before.protections ? nil : "protection",
         registers == before.registers && unborn == before.unborn ? nil : "registers", handlers == before.handlers ? nil : "handlers",
         isStanding ? "standing" : nil].compactMap(\.self)
    }
}
