import Foundation

/// How much a scan may take. At a limit the scan ends and says which; the result before it stays.
public struct ScanLimits: Equatable, Sendable {
    /// Hits of one scan. "Unknown" is not counted: it holds everything and lists nothing.
    public var results = Int.max
    /// Bytes of memory for the hits of two results, the one now and the one before. The buffers come on top.
    public var memory = 512 << 20
    /// Bytes in the files of two results. While a next scan runs the step for undo may still lie beside them.
    public var disk: UInt64 = 20_000_000_000
    /// Bytes of the disk no scan touches.
    public var mustStayFree: UInt64 = 10_000_000_000

    public init() {}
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
}

/// One search: a first scan, next scans over what is left, and one step back. Safe from any thread.
///
/// `done` is called once for each scan that started, on a thread of the scan, after its buffers are gone. When the
/// session is dropped the scan ends within one piece, says `cancelled`, and leaves no file.
public final class ScanSession: @unchecked Sendable {
    private let memory: any TargetMemory
    private let settings: ScanSettings
    private let lock = NSLock()
    private var current: ScanResult?
    private var earlier: ScanResult?
    private var running: ScanWork?

    public init(memory: any TargetMemory, settings: ScanSettings) {
        self.memory = memory
        self.settings = settings
    }

    deinit { running?.stop(.cancelled) }

    public var result: ScanResult? { lock.withLock { current } }
    /// What `undo` goes back to.
    public var undoResult: ScanResult? { lock.withLock { earlier } }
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
            ScanWork(rule: rule, step: step, ending: ending, base: nil, memory: memory, settings: settings)
        }
    }

    /// Looks again at the places still held. "Before" is always the last scan, or the one `undo` went back to.
    public func next(_ rule: ScanRule, done: @escaping @Sendable (ScanEnd) -> Void) throws(ScanRefusal) {
        guard rule.kind != .unknown else { throw .firstScanOnly }
        guard rule.makesSense else { throw .badRule }
        try start(done) { base throws(ScanRefusal) in
            guard let base else { throw .needsEarlierScan }
            guard base.subject == rule.subject else {
                throw base.subject.isNumber ? .otherType(base.type) : .otherSubject(base.subject)
            }
            return ScanWork(rule: rule, step: base.step, base: base, memory: memory, settings: settings)
        }
    }

    /// Ends the running scan within one piece; `result` stays as it is. Nothing happens when none runs.
    public func cancel() { lock.withLock { running }?.stop(.cancelled) }

    /// Back to the result before the last next scan, one step. False when there is none or a scan runs.
    @discardableResult
    public func undo() -> Bool {
        var freed: ScanResult?
        defer { withExtendedLifetime(freed) {} }
        return lock.withLock {
            guard running == nil, let back = earlier else { return false }
            freed = current
            current = back
            earlier = nil
            return true
        }
    }

    /// Frees all results and their files, and cancels a running scan. A new scan can start after that one's `done`.
    public func clear() {
        var freed: [ScanResult?] = []
        lock.withLock {
            running?.stop(.cancelled)
            freed = [current, earlier]
            (current, earlier) = (nil, nil)
        }
        withExtendedLifetime(freed) {}
    }

    private func start(_ done: @escaping @Sendable (ScanEnd) -> Void,
                       _ make: (ScanResult?) throws(ScanRefusal) -> ScanWork) throws(ScanRefusal) {
        lock.lock()
        defer { lock.unlock() }
        guard running == nil else { throw .alreadyScanning }
        let work = try make(current)
        running = work
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            done(Self.run(work) { self })
        }
    }

    /// Holds the session only after the scan, and lets go of everything the scan made before `done` is called.
    private static func run(_ work: ScanWork, _ session: () -> ScanSession?) -> ScanEnd {
        let made = work.run()
        guard let session = session() else { return .stopped(.cancelled) }
        return session.finish(work, made)
    }

    private func finish(_ work: ScanWork, _ made: ScanResult?) -> ScanEnd {
        // Freed after the lock: closing a large file takes a moment.
        var freed: [ScanResult?] = []
        defer { withExtendedLifetime(freed) {} }
        return lock.withLock {
            running = nil
            // Asked again under the lock: a cancel that came before this line counts, one after it finds no scan.
            guard let made, work.stopped == nil else { return .stopped(work.stopped ?? .cancelled) }
            freed = [earlier, work.isFirst ? current : nil]
            earlier = work.isFirst ? nil : current
            current = made
            return .done
        }
    }
}
