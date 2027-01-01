import Foundation
import ProcessMemoryCore
import ProcessMemoryToolAppSide
import ProsperEngineKernel
import StatsCore

/// #3400: the one place in Prosper that makes the memory tool (ProcessMemoryToolTargetTests).
struct ProcessLabToolCalls: Sendable {
    var numbers: @Sendable (Int32) -> MemoryToolStart.Numbers? = MemoryToolStart.numbers
    /// As `ProcessIdentity.startedMicroseconds`.
    var start: @Sendable (Int32) -> UInt64? = { KillProcessSupport.startTime($0) }
    var path: @Sendable (Int32) -> String? = { ProcessStanding.path($0) }

    /// Whether the program runs in one of Prosper's sessions. Only with `none` the tool opens anything.
    var session: @MainActor @Sendable (ProcessIdentity) async -> MemoryToolStart.Session = { await ProcessLabToolCalls.session(of: $0, .live()) }

    /// #3690: after each end of a tool, on any thread. Nothing by itself, so that a test never comes to the real folder.
    var left: @Sendable () -> Void = {}
    static let live = ProcessLabToolCalls(left: { ProcessLabLeft.live.later() })

    /// #3210: by the reader of the Process Inspector, also while that one is off.
    @MainActor static func session(of id: ProcessIdentity, _ tools: ProcessSessionBook.Tools) async -> MemoryToolStart.Session {
        switch await tools.place(of: id) {
        case .none: .none
        case .agent: .agent
        case .master: .master
        case .unknown: .unknown
        }
    }

    /// sec-1, W1: the numbers FIRST, then start and path of the same pid, and both must be those of the program that was chosen.
    /// Whoever takes the pid, or starts another file under it, after the first look has other numbers, and the tool finds that out.
    /// nil: it is not the program that was chosen any more.
    func check(_ choice: ProcessLabChoice) -> MemoryToolStart.Numbers? {
        let pid = choice.id.pid
        guard let numbers = numbers(pid), let chosen = choice.id.startedMicroseconds else { return nil }
        guard start(pid) == chosen else { return nil }
        guard path(pid) == choice.path else { return nil }
        return numbers
    }

    /// The program is checked twice: at the press, and when the word about the sessions is there, right before the tool is made.
    @MainActor static func maker(_ calls: ProcessLabToolCalls = .live, clock: ProcessLabClock = .live, turns: ProcessLabTurns = .shared,
                                 program: String = ProcessLabToolCalls.program) -> ProcessLabSession.Maker {
        { choice, news in
            guard calls.check(choice) != nil else { return nil }
            return ProcessLabOpening(ask: { await calls.session(choice.id) }, clock: clock, turns: turns, news: news) { session, gone in
                calls.tool(choice, session, reach: .lab, program: program, news, gone)
            }
        }
    }

    /// #3561: the same for the memory windows of the Process Inspector: another tool, started as only reading, and the Inspector gets
    /// no more of it than a `MemoryReading`.
    @MainActor static func reader(_ calls: ProcessLabToolCalls = .live, clock: ProcessLabClock = .live, turns: ProcessLabTurns = .shared,
                                  program: String = ProcessLabToolCalls.program) -> ProcessMemoryDesk.Maker {
        { choice, news, taken in
            guard calls.check(choice) != nil else { return nil }
            var made: ProcessLabOpening?
            let reading = MemoryReading(news: news) { news in
                made = ProcessLabOpening(ask: { await calls.session(choice.id) }, clock: clock, turns: turns, owner: .inspector, taken: taken, news: news) { session, gone in
                    calls.tool(choice, session, reach: .onlyReading, program: program, news, gone)
                }
                return made
            }
            guard let reading, let made else { return nil }
            return ProcessMemoryAccess(reading: reading, start: { made.start() }, stop: { made.stop() })
        }
    }

    /// The one call that makes a tool. Whoever calls says what it may do.
    @MainActor private func tool(_ choice: ProcessLabChoice, _ session: MemoryToolStart.Session, reach: MemoryToolStart.Reach, program: String,
                                 _ news: @escaping @Sendable (MemoryNews) -> Void, _ ended: @escaping @Sendable () -> Void) -> (any MemoryTool)? {
        let gone: @Sendable () -> Void = { [left] in
            ended()
            left()
        }
        return check(choice).map {
            MemoryToolStart.make(pid: choice.id.pid, $0, path: choice.path, asker: "Prosper", session: session, reach: reach, program: program, news, gone: gone)
        }
    }

    static var program: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ProsperMemoryTool").path }
    /// #3210: whether this Prosper has it. Asked by ProcessLabGate.isOffered alone.
    static func isThere(_ program: String = ProcessLabToolCalls.program) -> Bool { FileManager.default.isExecutableFile(atPath: program) }
}

/// #3690: what a crash of the tool leaves in its folder, a map or a list of ways, goes with Prosper too, whether Process Lab is on or not. Never on
/// the main thread. Each of the two gives its work back, for the rows.
struct ProcessLabLeft: Sendable {
    /// Seconds from the end of a tool. A file that is younger than a minute stays at a sweep: another tool may be about to open it.
    static let wait = 70.0
    static let live = ProcessLabLeft()

    var folder: @Sendable () -> URL = MemoryToolStart.folder
    var now: @Sendable () -> Date = { Date() }
    var pause: @Sendable (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    /// At the start of Prosper.
    @discardableResult
    func atStart() -> Task<Void, Never> { Task.detached(priority: .utility) { sweep() } }

    /// Once more when what the tool left at its end is old enough.
    @discardableResult
    func later() -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            await pause(Self.wait)
            sweep()
        }
    }

    private func sweep() { MemoryToolStart.sweep(folder(), now: now()) }
}

/// #3210: the tool until there is one: it asks where the program stands in the sessions, waits so long and no longer, and then makes the
/// tool with the answer. Whoever has it knows no difference. #3363: before all that it waits for its turn (ProcessLabTurns).
final class ProcessLabOpening: MemoryTool, @unchecked Sendable {       // on the main thread only, as ProcessLabSession has it
    typealias Session = MemoryToolStart.Session
    /// Seconds. The masters have one of them to answer (ProcessSessions.patience).
    static let patience = 2.0

    private enum State { case new, waiting, made(any MemoryTool), over }
    private var state = State.new, asking: Task<Void, Never>?, alarm: AnyObject?
    private let ask: @MainActor () async -> Session, clock: ProcessLabClock, turns: ProcessLabTurns, news: @Sendable (MemoryNews) -> Void
    private let make: Make
    private let owner: ProcessLabTurns.Owner, taken: @MainActor () -> Void
    private var turn: ProcessLabTurn?, isLeaving = false

    /// `taken`: another one wants the turn, and this tool is told to stop (#3561).
    /// nil: it is not the program that was chosen any more. `gone`: the tool's process has ended, or there never was one.
    typealias Make = @MainActor (_ session: Session, _ gone: @escaping @Sendable () -> Void) -> (any MemoryTool)?

    @MainActor init(ask: @escaping @MainActor () async -> Session, clock: ProcessLabClock, turns: ProcessLabTurns, owner: ProcessLabTurns.Owner = .lab,
                    taken: @escaping @MainActor () -> Void = {}, news: @escaping @Sendable (MemoryNews) -> Void, make: @escaping Make) {
        (self.ask, self.clock, self.turns, self.news, self.make) = (ask, clock, turns, news, make)
        (self.owner, self.taken) = (owner, taken)
    }

    func start() {
        MainActor.assumeIsolated {
            guard case .new = state else { return }
            state = .waiting
            turns.take(for: owner, leave: { [weak self] in
                self?.taken()
                self?.stop()
            }, begin: { [weak self] in self?.begin($0) })
        }
    }

    /// Dropped while it waited: the turn ends with this call.
    @MainActor private func begin(_ turn: ProcessLabTurn) {
        guard case .waiting = state else { return }
        self.turn = turn
        alarm = clock.once(Self.patience) { [weak self] in self?.heard(.unknown) }
        asking = Task { @MainActor [weak self, ask] in
            let answer = await ask()
            self?.heard(answer)
        }
    }

    /// The first word counts: after the time, a cancel or a stop there is nobody who waits for one.
    @MainActor private func heard(_ session: Session) {
        guard case .waiting = state else { return }
        rest()
        guard let turn, let tool = make(session, { turn.end() }) else { return end(MemoryOver(.ended, ProcessLabSession.notTheChosen)) }
        state = .made(tool)
        tool.start()
    }

    private func rest() {
        asking?.cancel()
        (asking, alarm) = (nil, nil)
    }
    private func end(_ over: MemoryOver) {
        rest()
        state = .over
        turn?.end()
        news(.over(over))
    }

    func cancel(set: Int?) {
        switch state {
        case .made(let tool): tool.cancel(set: set)
        case .new, .waiting: if set == nil { end(MemoryOver(.cancelled, "The program was not opened.")) }
        case .over: break
        }
    }
    func stop() {
        switch state {
        case .made(let tool):
            guard !isLeaving else { return }
            isLeaving = true
            turn?.keep(self)
            tool.stop()
        case .new, .waiting: end(MemoryOver(.stopped, "The program was closed here."))
        case .over: break
        }
    }
    func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        switch state {
        case .made(let tool): tool.ask(question, answer)
        case .new, .waiting: answer(.failure(.notOpen))
        case .over: answer(.failure(.over))
        }
    }
}

/// The files that a program has loaded, for the library as a range and for the addresses of the hits.
enum ProcessLabLibraries {
    /// From the first to the last region of each file.
    static func of(_ regions: [StatsCore.MemoryRegion], program: String?, number: UInt64) -> PlaceLibraries {
        var places: [String: Int] = [:], all: [(path: String, start: UInt64, end: UInt64)] = []
        for region in regions {
            guard let path = region.file?.path, !path.isEmpty else { continue }
            let (sum, isOver) = region.address.addingReportingOverflow(region.size), end = isOver ? .max : sum
            guard let place = places[path] else {
                places[path] = all.count
                all.append((path, region.address, end))
                continue
            }
            (all[place].start, all[place].end) = (min(all[place].start, region.address), max(all[place].end, end))
        }
        return PlaceLibraries(all.map { one in
            PlaceEntry(name: (one.path as NSString).lastPathComponent, path: one.path, start: one.start, size: one.end - one.start, isProgram: one.path == program)
        }, number: number)
    }

    /// nil: they could not be read.
    @Sendable static func live(_ choice: ProcessLabChoice, _ number: UInt64) async -> PlaceLibraries? {
        await Task.detached(priority: .userInitiated) {
            let source = ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }
            guard case .given(let map) = source.memory(choice.id, { true }) else { return nil }
            return of(map.regions, program: choice.path, number: number)
        }.value
    }
}

/// #3617: sec-1, H6: only the tool of the lab gives files of saved starts and takes them. One that was started as only reading would refuse; it
/// is not even asked.
extension ProcessLabOpening: MemoryStartsTool {
    private var forStarts: Result<any MemoryStartsTool, MemoryNo> {
        guard owner == .lab else { return .failure(.onlyReading) }
        switch state {
        case .made(let tool): return (tool as? any MemoryStartsTool).map { .success($0) } ?? .failure(.cannotHand)
        case .new, .waiting: return .failure(.notOpen)
        case .over: return .failure(.over)
        }
    }

    func handMap(_ address: UInt64, _ answer: @escaping @Sendable (Result<any MemoryStartFile, MemoryNo>) -> Void) {
        switch forStarts { case .success(let tool): tool.handMap(address, answer); case .failure(let no): answer(.failure(no)) }
    }
    func handPaths(_ answer: @escaping @Sendable (Result<any MemoryStartFile, MemoryNo>) -> Void) {
        switch forStarts { case .success(let tool): tool.handPaths(answer); case .failure(let no): answer(.failure(no)) }
    }
    func takeStart(_ number: Int, address: UInt64, _ file: any MemoryStartFile, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        switch forStarts { case .success(let tool): tool.takeStart(number, address: address, file, answer); case .failure(let no): answer(.failure(no)) }
    }
    func takePaths(_ file: any MemoryStartFile, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        switch forStarts { case .success(let tool): tool.takePaths(file, answer); case .failure(let no): answer(.failure(no)) }
    }
    func letGoStarts(restToo: Bool, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
        switch forStarts { case .success(let tool): tool.letGoStarts(restToo: restToo, answer); case .failure(let no): answer(.failure(no)) }
    }
}
