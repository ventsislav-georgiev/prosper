import CoreGraphics
import Foundation
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3396: a made-up tool. It answers when the test says so. Used on the main thread only.
final class LabMadeUpTool: MemoryStartsTool, @unchecked Sendable {
    /// #3617: what was asked about files of saved starts, in its order; of a file its size. Each waits for `give` or `tell`, letting go for nobody.
    enum StartsAsk: Equatable { case map(UInt64), paths, start(Int, UInt64, UInt64), list(UInt64), letGo }
    typealias FileAnswer = Result<any MemoryStartFile, MemoryNo>
    private(set) var startsAsked: [StartsAsk] = []
    private(set) var givers: [@Sendable (FileAnswer) -> Void] = [], tellers: [@Sendable (Answer) -> Void] = []
    func handMap(_ address: UInt64, _ answer: @escaping @Sendable (FileAnswer) -> Void) { startsAsked.append(.map(address)); givers.append(answer) }
    func handPaths(_ answer: @escaping @Sendable (FileAnswer) -> Void) { startsAsked.append(.paths); givers.append(answer) }
    func takeStart(_ number: Int, address: UInt64, _ file: any MemoryStartFile, _ answer: @escaping @Sendable (Answer) -> Void) { startsAsked.append(.start(number, address, file.size)); tellers.append(answer) }
    func takePaths(_ file: any MemoryStartFile, _ answer: @escaping @Sendable (Answer) -> Void) { startsAsked.append(.list(file.size)); tellers.append(answer) }
    /// #3682: of each `letGo`, in its order.
    private(set) var letGoRests: [Bool] = []
    func letGoStarts(restToo: Bool, _ answer: @escaping @Sendable (Answer) -> Void) { startsAsked.append(.letGo); letGoRests.append(restToo); answer(.success(.forgotten)) }
    func give(_ answer: FileAnswer) { if !givers.isEmpty { givers.removeFirst()(answer) } }
    func tell(_ answer: Answer) { if !tellers.isEmpty { tellers.removeFirst()(answer) } }

    typealias Answer = Result<MemoryAnswer, MemoryNo>
    /// #3601: of each cancel, whose search. nil: whatever runs.
    private(set) var cancels: [Int?] = []
    private(set) var said: [String] = [], asked: [MemoryAsk] = []
    private(set) var open: [(ask: MemoryAsk, answer: @Sendable (Answer) -> Void)] = []
    private(set) var mostOpen = 0
    let news: @Sendable (MemoryNews) -> Void
    /// #3462: true: the test answers for the regions too, for the windows that show them.
    let keepsRegions: Bool
    init(keepsRegions: Bool = false, _ news: @escaping @Sendable (MemoryNews) -> Void) { (self.keepsRegions, self.news) = (keepsRegions, news) }

    func start() { said.append("start") }
    func stop() { said.append("stop") }
    func cancel(set: Int?) {
        said.append("cancel")
        cancels.append(set)
    }
    /// #3447: what the program has. Asked for whenever a search can begin, so it is answered at once and kept apart.
    var memory = [MemoryRegion(start: 0x1000, size: 0x3000), MemoryRegion(start: 0x8000, size: 0x1000)]
    /// #3570: what of it is changed.
    var changed = [MemoryRegion(start: 0x2000, size: 0x1000)]
    private(set) var counted: [MemoryAsk] = []

    func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Answer) -> Void) {
        if case .regions(let filter, let from) = question, !keepsRegions {
            let memory = filter.changedOnly ? changed : memory
            counted.append(question)
            // One in each answer.
            return answer(.success(.regions(MachMap(regions: memory.dropFirst(from).prefix(1).map { MachRegion(memory: $0, protection: 3, tag: 1) }, isWhole: true), bytes: memory.reduce(0) { $0 + $1.size }, count: memory.count)))
        }
        asked.append(question)
        open.append((question, answer))
        mostOpen = max(mostOpen, open.count)
    }

    /// The oldest question; what comes without one is a fault of the test.
    /// #3593: the newest question, while an older one waits.
    func answerNewest(_ answer: Answer) { open.popLast()?.answer(answer) }
    func answer(_ answer: Answer, file: StaticString = #filePath, line: UInt = #line) {
        guard !open.isEmpty else { return XCTFail("nothing was asked", file: file, line: line) }
        open.removeFirst().answer(answer)
    }
}

@MainActor
final class LabSessionRig {
    final class Beat {
        let seconds: Double, repeats: Bool, body: @MainActor () -> Void
        init(_ seconds: Double, _ repeats: Bool, _ body: @escaping @MainActor () -> Void) { (self.seconds, self.repeats, self.body) = (seconds, repeats, body) }
    }
    /// #3451: which program is in front, and the time.
    final class Front {
        var pid: pid_t?, now = 0.0, watches: [() -> Beat?] = []
        /// #3469: made up. nil: macOS gives no list.
        var taps: [CGEventTapInformation]? = [], tapsAsked = 0
    }
    let front = Front()
    func inFront(_ pid: pid_t?, at now: Double) {
        (front.pid, front.now) = (pid, now)
        frontWatches.forEach { $0.body() }
    }
    var frontWatches: [Beat] { front.watches.compactMap { $0() } }
    private final class Beats { var all: [() -> Beat?] = [] }
    private final class Tools { var all: [LabMadeUpTool] = [], isThere = true }
    private let made = Beats(), held = Tools()
    let session: ProcessLabSession

    init(locale: String = "en_US", keepsRegions: Bool = false) {
        let made = made, held = held, front = front
        let seam = ProcessLabFront(pid: { front.pid }, watch: { body in
            let watch = Beat(0, true, body)
            front.watches.append { [weak watch] in watch }
            return watch
        }, now: { front.now }, taps: {
            front.tapsAsked += 1
            return front.taps
        })
        func beat(_ repeats: Bool) -> @MainActor (Double, @escaping @MainActor () -> Void) -> AnyObject {
            { seconds, body in
                let beat = Beat(seconds, repeats, body)
                made.all.append { [weak beat] in beat }
                return beat
            }
        }
        session = ProcessLabSession(locale: Locale(identifier: locale), clock: ProcessLabClock(every: beat(true), once: beat(false)), front: seam) { _, news in
            guard held.isThere else { return nil }
            let tool = LabMadeUpTool(keepsRegions: keepsRegions, news)
            held.all.append(tool)
            return tool
        }
    }

    var tools: [LabMadeUpTool] { held.all }
    var tool: LabMadeUpTool { held.all.last ?? LabMadeUpTool { _ in } }
    var isThere: Bool { get { held.isThere } set { held.isThere = newValue } }
    /// Those that still run.
    var beats: [Beat] { made.all.compactMap { $0() } }
    var ticks: [Beat] { beats.filter(\.repeats) }
    var alarms: [Beat] { beats.filter { !$0.repeats } }

    static func program(_ pid: Int32, _ path: String = "/Applications/Shop.app/Contents/MacOS/Shop", bundleID: String? = "com.example.shop",
                        start: Int = 10, name: String = "Shop") -> ProcessLabChoice {
        ProcessLabChoice(id: labID(pid, start: start), path: path, bundleID: bundleID, name: name)
    }

    /// All that waits for the main thread is done.
    func settle() async { for _ in 0..<6 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }
    func say(_ news: MemoryNews, _ tool: LabMadeUpTool? = nil) async { (tool ?? self.tool).news(news); await settle() }
    func answer(_ answer: LabMadeUpTool.Answer, _ tool: LabMadeUpTool? = nil) async { (tool ?? self.tool).answer(answer); await settle() }
    func beat() async { ticks.forEach { $0.body() }; await settle() }

    func open(_ choice: ProcessLabChoice = LabSessionRig.program(7)) async {
        session.open(choice)
        await say(.opened)
    }
    /// A first search with this many hits.
    func search(_ found: Int, value: String = "5", set: Int = 1) async {
        session.send(.value(value))
        session.send(.search)
        await answer(.success(.started))
        await say(.done(found: found, set: set))
    }

    /// #3469: a made-up line of the list of macOS.
    static func tap(_ pid: pid_t, _ options: CGEventTapOptions = .defaultTap, isOn: Bool = true, onlyOf other: pid_t = 0) -> CGEventTapInformation {
        var tap = CGEventTapInformation()
        (tap.tappingProcess, tap.options, tap.enabled, tap.processBeingTapped) = (pid, options, isOn, other)
        return tap
    }

    static func bytes(_ number: Int32) -> [UInt8] { withUnsafeBytes(of: number.littleEndian) { Array($0) } }
    /// Each hit holds its own place in the list.
    static func rows(_ places: Range<Int>, now: Int32? = nil) -> LabMadeUpTool.Answer {
        .success(.rows(places.map { MemoryRow(address: UInt64(0x1000 + $0 * 4), old: bytes(Int32($0)), now: bytes(now ?? Int32($0))) }))
    }
}
