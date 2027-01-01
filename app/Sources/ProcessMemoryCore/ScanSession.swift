import Foundation

/// How much a scan may take. At a limit the scan ends and says which; the result before it stays.
public struct ScanLimits: Equatable, Sendable {
    /// Hits of one scan. "Unknown" is not counted: it holds everything and lists nothing.
    public var results = Int.max
    /// Bytes of memory for the hits of all results that are kept (#3458). The buffers come on top.
    public var memory = 512 << 20
    /// Bytes in the files of all of them. While a next scan runs the step for undo may still lie beside them.
    public var disk: UInt64 = 20_000_000_000
    /// Bytes of the disk no scan touches.
    public var mustStayFree: UInt64 = 10_000_000_000

    public init() {}
}

/// #3600: what other sessions of the same program hold already. It counts in the limits of this one, and nothing of it is ever dropped here.
package struct ScanBeside: Equatable, Sendable {
    package var disk: UInt64, memory: Int
    /// Finished searches, each with a file of its own perhaps.
    package var kept: Int
    package init(disk: UInt64 = 0, memory: Int = 0, kept: Int = 0) { (self.disk, self.memory, self.kept) = (disk, memory, kept) }
}

/// Why a scan ended early. Nothing of it is kept.
public enum ScanStop: Error, Equatable, Sendable {
    case cancelled
    case targetGone
    /// The list of regions could not be read.
    case noRegions
    /// The limits, each with its own number: "stopped at ...".
    case results(limit: Int)
    case memory(limit: Int)
    case disk(limit: UInt64)
    case freeSpace(mustStay: UInt64)
    case file(OldValueFault)
    /// #3483: of a repeated search: the one it compares with is not kept any more.
    case baseGone
}

public enum ScanEnd: Equatable, Sendable {
    /// `ScanSession.result` is the new one.
    case done
    case stopped(ScanStop)
}

/// Why a scan did not start. Nothing has changed.
public enum ScanRefusal: Error, Equatable, Sendable {
    /// One scan at a time; none waits in line.
    case alreadyScanning
    /// Below 1, or the pieces of memory are no multiple of it.
    case badStep
    /// The rule compares with an earlier scan and there is none.
    case needsEarlierScan
    /// "Unknown" only starts a search.
    case firstScanOnly
    case otherType(ValueType)
    /// The results are places of a text or of bytes.
    case otherSubject(ScanSubject)
    /// The parts of the rule contradict each other (`ScanRule.makesSense`), or it would hold nearly every byte there is.
    case badRule
    /// #3458: the search to compare with is not kept any more, or never was.
    case baseGone
}

public struct ScanProgress: Equatable, Sendable {
    public let done: UInt64
    /// 0 until the regions are known.
    public let all: UInt64
}

public struct ScanSettings: Sendable {
    /// A folder of our own for the files of old values. Made when it is missing.
    public var folder: URL
    public var limits: ScanLimits
    /// Threads of one scan. Each has two buffers of one piece, whatever the size of the target.
    public var workers: Int
    /// Free bytes on the disk of `folder`, asked before each write.
    public var freeSpace: @Sendable () -> UInt64
    /// Seconds between the end of one run of a repeated search and the next (#3458).
    var repeatPause = 0.4
    /// #3483: longer after a run that wrote much, at so many bytes a second. Else it would write to the disk without end.
    var repeatRate = 50_000_000.0
    /// A seam: calls back after so many seconds.
    var later: @Sendable (Double, @escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + $0, execute: $1) }
    var pieceSize = 4 << 20
    var calls = FileCalls()
    let buffers = LiveCount()
    let files = LiveCount()

    /// With at most 8 workers the buffers take at most 64 MB.
    public init(folder: URL, limits: ScanLimits = ScanLimits(),
                workers: Int = min(8, ProcessInfo.processInfo.activeProcessorCount),
                freeSpace: (@Sendable () -> UInt64)? = nil) {
        self.folder = folder
        self.limits = limits
        self.workers = workers
        self.freeSpace = freeSpace ?? { OldValueFile.freeSpace(of: folder) }
    }

    func pause(after written: UInt64) -> Double { max(repeatPause, Double(written) / repeatRate) }
}

/// One search: a first scan, next scans over what is left, and one step back. Earlier results stay as long as there is room for
/// them, so that a next scan can compare with each (#3458). Safe from any thread.
///
/// `done` is called once for each scan that started, on a thread of the scan, after its buffers are gone. When the
/// session is dropped the scan ends within one piece, says `cancelled`, and leaves no file.
public final class ScanSession: @unchecked Sendable {
    private let memory: any TargetMemory
    private let settings: ScanSettings
    private let beside: @Sendable () -> ScanBeside
    private let lock = NSLock()
    let shelf = ScanShelf()
    /// Between two runs of a repeated scan the one that is over, so that nothing else starts and `cancel` is heard.
    private var running: ScanWork?

    /// #3458: a next scan that runs again and again.
    private struct Repeat {
        let rule: ScanRule, chosen: Int?
        /// After each run, with its result.
        let tell: @Sendable (ScanResult) -> Void
        var runs = 0
    }
    private var repeated: Repeat?

    public convenience init(memory: any TargetMemory, settings: ScanSettings) { self.init(memory: memory, settings: settings) { ScanBeside() } }

    /// #3600: `beside` is asked at each write, from any thread and under the lock of a scan: it asks no session for more than `held`.
    package init(memory: any TargetMemory, settings: ScanSettings, beside: @escaping @Sendable () -> ScanBeside) {
        (self.memory, self.settings, self.beside) = (memory, settings, beside)
    }

    /// #3600: all that is kept here, the step back too. Takes the lock of the shelf alone.
    package var held: ScanBeside { shelf.held }

    deinit { running?.stop(.cancelled) }

    public var result: ScanResult? { shelf.current }
    /// What `undo` goes back to.
    public var undoResult: ScanResult? { shelf.back }
    /// #3458: the finished scans whose results are kept, the present one last. Each has its number, from 1 on, and none comes twice.
    /// All runs of a repeated scan are one.
    public var kept: [Int] { shelf.numbers }
    /// Those dropped for want of room since this was last asked.
    public func takeDropped() -> [Int] { shelf.takeDropped() }

    /// #3458: the places held now, with the values they had at the scan `base`; nil: at the last one.
    public func places(from: Int, limit: Int, base: Int?) throws(OldValueFault) -> Result<[ScanPlace], ScanRefusal> {
        guard let result else { return .success([]) }
        guard let base else { return .success(try result.places(from: from, limit: limit)) }
        guard let old = shelf.result(base) else { return .failure(.baseGone) }
        return .success(try result.places(from: from, limit: limit, base: old))
    }
    /// Nil when no scan runs.
    public var progress: ScanProgress? { lock.withLock { running }?.progress }

    /// Starts a new search. When it is done everything of the search before is freed; when it stops early that stays.
    /// `step` nil means the size of the type. All but a number of one type is
    /// looked for at every byte, or says its steps itself. An ending takes the place of
    /// the step, for numbers: only such addresses are visited.
    public func first(_ rule: ScanRule, step: Int? = nil, ending: ScanEnding? = nil,
                      done: @escaping @Sendable (ScanEnd) -> Void) throws(ScanRefusal) {
        guard step == nil || ending == nil else { throw .badStep }
        let step = ending?.step ?? step ?? rule.type.size
        guard step >= 1, settings.pieceSize % step == 0 else { throw .badStep }
        guard rule.subject.isNumber || step == 1 else { throw .badStep }
        guard rule.makesSense else { throw .badRule }
        guard !rule.needsOldBytes else { throw .needsEarlierScan }
        guard rule.subject.isNumber || !rule.isNot else { throw .badRule }
        try start(done) { _ throws(ScanRefusal) in
            ScanWork(rule: rule, step: step, ending: ending, base: nil, memory: memory, settings: settings, beside: beside)
        }
    }

    /// Looks again at the places still held. "Before" is the last scan, or the one `undo` went back to; or with `base` the scan
    /// with this number. With `again` it runs on and on, a few times a second at most, until `cancel`, or until nothing is left:
    /// one step for `undo`, and one `done` at the end. "Before" is then the run before.
    public func next(_ rule: ScanRule, base: Int? = nil, again: (@Sendable (ScanResult) -> Void)? = nil,
                     done: @escaping @Sendable (ScanEnd) -> Void) throws(ScanRefusal) {
        guard rule.kind != .unknown else { throw .firstScanOnly }
        guard rule.makesSense else { throw .badRule }
        try start(done, again.map { Repeat(rule: rule, chosen: base, tell: $0) }) { last throws(ScanRefusal) in
            guard let last else { throw .needsEarlierScan }
            guard last.subject == rule.subject else {
                throw last.subject.isNumber ? .otherType(last.type) : .otherSubject(last.subject)
            }
            return try work(rule, last, base)
        }
    }

    private func work(_ rule: ScanRule, _ last: ScanResult, _ chosen: Int?) throws(ScanRefusal) -> ScanWork {
        var base = last
        if let chosen {
            guard let old = shelf.result(chosen) else { throw .baseGone }
            base = old
        }
        return ScanWork(rule: rule, step: base.step, base: base, before: last, shelf: shelf, chosen: chosen, memory: memory, settings: settings, beside: beside)
    }

    /// Ends the running scan within one piece; `result` stays as it is. Nothing happens when none runs.
    public func cancel() { lock.withLock { running }?.stop(.cancelled) }

    /// Back to the result before the last next scan, one step. False when there is none or a scan runs.
    @discardableResult
    public func undo() -> Bool {
        var freed: ScanResult?
        defer { withExtendedLifetime(freed) {} }
        return lock.withLock {
            guard running == nil else { return false }
            freed = shelf.undo()
            return freed != nil
        }
    }

    /// Frees all results and their files, and cancels a running scan. A new scan can start after that one's `done`.
    public func clear() {
        var freed: [ScanResult] = []
        lock.withLock {
            running?.stop(.cancelled)
            freed = shelf.clear()
        }
        withExtendedLifetime(freed) {}
    }

    private func start(_ done: @escaping @Sendable (ScanEnd) -> Void, _ again: Repeat? = nil,
                       _ make: (ScanResult?) throws(ScanRefusal) -> ScanWork) throws(ScanRefusal) {
        lock.lock()
        defer { lock.unlock() }
        guard running == nil else { throw .alreadyScanning }
        let work = try make(shelf.current)
        (running, repeated) = (work, again)
        launch(work, done)
    }

    private enum Outcome { case over(ScanEnd), again(ScanResult, @Sendable (ScanResult) -> Void) }

    private func launch(_ work: ScanWork, _ done: @escaping @Sendable (ScanEnd) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self, settings] in
            switch Self.run(work, { self }) {
            case .over(let end): done(end)
            case .again(let result, let tell):
                let pause = settings.pause(after: result.diskBytes)
                tell(result)
                Self.rest(pause, settings, done) { [weak self] in self }
            }
        }
    }

    /// The pause, in parts no longer than the shortest one, so that a stop in it is heard as soon as ever.
    private static func rest(_ left: Double, _ settings: ScanSettings, _ done: @escaping @Sendable (ScanEnd) -> Void, _ session: @escaping @Sendable () -> ScanSession?) {
        let part = min(left, max(settings.repeatPause, 0.01))
        settings.later(part) {
            if left > part, session()?.isStopped == false { return rest(left - part, settings, done, session) }
            if let end = goOn(done, session) { done(end) }
        }
    }
    private var isStopped: Bool { lock.withLock { running.map { $0.stopped != nil } ?? true } }

    /// Holds the session only after the scan, and lets go of everything the scan made before `done` is called.
    private static func run(_ work: ScanWork, _ session: () -> ScanSession?) -> Outcome {
        let made = work.run()
        guard let session = session() else { return .over(.stopped(.cancelled)) }
        return session.finish(work, made)
    }

    /// The next run of a repeated scan; or how it ended meanwhile.
    private static func goOn(_ done: @escaping @Sendable (ScanEnd) -> Void, _ session: () -> ScanSession?) -> ScanEnd? {
        guard let session = session() else { return .stopped(.cancelled) }
        // Freed after the lock.
        var freed: [ScanResult] = []
        defer { withExtendedLifetime(freed) {} }
        let others = session.beside()   // before the lock: it asks other sessions
        return session.lock.withLock {
            guard let work = session.running, let again = session.repeated else { return .stopped(.cancelled) }
            if let why = work.stopped { return session.ended(why, others, &freed) }
            guard let last = session.shelf.current else { return session.ended(.cancelled, others, &freed) }
            // The one way to fail: the chosen one is not kept any more.
            guard let next = try? session.work(again.rule, last, again.chosen) else { return session.ended(.baseGone, others, &freed) }
            session.running = next
            session.launch(next, done)
            return nil
        }
    }

    /// Under the lock. A repeated scan that was stopped after its first run is done: what it found is the result.
    /// The one it compared with was in use until now, and may have to make room.
    private func ended(_ why: ScanStop, _ others: ScanBeside, _ freed: inout [ScanResult]) -> ScanEnd {
        let hasRun = (repeated?.runs ?? 0) > 0 && shelf.current != nil
        if hasRun { freed += shelf.trim(settings.limits, beside: others, chosen: repeated?.chosen) }
        (running, repeated) = (nil, nil)
        return hasRun && why == .cancelled ? .done : .stopped(why)
    }

    private func finish(_ work: ScanWork, _ made: ScanResult?) -> Outcome {
        // Freed after the lock: closing a large file takes a moment.
        var freed: [ScanResult] = []
        defer { withExtendedLifetime(freed) {} }
        let others = beside()   // before the lock: it asks other sessions
        return lock.withLock {
            // Asked again under the lock: a cancel that came before this line counts, one after it finds no scan.
            guard let made, work.stopped == nil else { return .over(ended(work.stopped ?? .cancelled, others, &freed)) }
            let runs = repeated?.runs ?? 0
            freed = shelf.put(made, work.isFirst ? .first : runs > 0 ? .again : .next)
            // Without a hit no run finds anything any more.
            let tell = made.count > 0 ? repeated?.tell : nil
            // #3483: the next run compares with the chosen one too.
            freed += shelf.trim(settings.limits, beside: others, chosen: work.chosen, isInUse: tell != nil)
            if let tell {
                repeated?.runs = runs + 1
                return .again(made, tell)
            }
            (running, repeated) = (nil, nil)
            return .over(.done)
        }
    }
}
