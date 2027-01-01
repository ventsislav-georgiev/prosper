// Per-process network throughput: this person's programs by FlowReader at each tick (#3634), the others via `nettop`.
//
// nettop is the only public source of the byte counts of everybody's programs on macOS. We run it in
// delta mode (`-d -L 2`): the second sample block is bytes transferred over the
// ~1 s interval, i.e. bytes/sec. nettop blocks for that interval, so refresh()
// runs it on a private queue and the poller reads the cached result (one tick of
// lag, never a stall). Coalesced: a refresh while one is in flight is a no-op.
// It rests between two runs, and the list says how old its rows are.
//
// ponytail: nettop's text layout is stable in practice but not contractual — a
// future macOS could reshape it. Parsing is defensive: malformed rows are skipped
// and a run without its second block leaves the rows before it.

import Foundation

public struct NetProcInfo: Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let downBytesPerSec: Double
    public let upBytesPerSec: Double
    /// As `ProcInfo.identity` (#3029).
    public internal(set) var identity: ProcessIdentity?
    public init(pid: Int32, name: String, downBytesPerSec: Double, upBytesPerSec: Double) {
        self.pid = pid; self.name = name
        self.downBytesPerSec = downBytesPerSec; self.upBytesPerSec = upBytesPerSec
    }
}

/// #3634: how old the rows of the programs of macOS and of other people are. This person's own are of the last tick.
public enum NetOthers: Sendable, Equatable {
    /// There is no difference: all rows come from nettop, at each tick.
    case alike
    /// They were not read yet.
    case awaited
    case read(secondsAgo: Double)
}

public final class NetProcessReader: @unchecked Sendable {      // everything mutable is under `lock`; `onUpdate` is set before the first refresh
    /// What it asks. A test gives its own.
    struct Source: Sendable {
        var flows = FlowReader()
        /// All rows of nettop; nil: it failed.
        var all: @Sendable () -> [NetProcInfo]? = { NetProcessReader.sample() }
        var starts = StartReader.live
        var now: @Sendable () -> Double = NetworkReader.monotonicSeconds
        var after: @Sendable (Double, DispatchQueue, @escaping @Sendable () -> Void) -> Void = { $1.asyncAfter(deadline: .now() + $0, execute: $2) }
    }
    /// Seconds from the end of one nettop to the start of the next. Measured on macOS 27.3: one takes about 440 ms of processor
    /// time, a reading of the own connections 5 ms.
    static let pause = 5.0
    /// A rate needs two readings: the second one of a visit does not wait for the tick.
    static let second = 0.25

    private let source: Source
    private let queue = DispatchQueue(label: "com.prosper.stats.nettop", qos: .utility), ownQueue = DispatchQueue(label: "com.prosper.stats.netown", qos: .utility)
    private let lock = NSLock()
    /// `isOn`: from a refresh until `leave`. `isAlone`: macOS did not count the own connections, so nettop tells of all.
    private var isOn = false, isAlone = false, isRunning = false, isOwnRunning = false, isSecondAsked = false, limit = 8
    private var book = ProcessFlowBook(), own: [NetProcInfo] = []
    /// The programs that the own readings of this visit told of: what nettop says of them is older.
    private var known: Set<ProcessIdentity> = []
    private var others: (rows: [NetProcInfo], time: Double)?
    /// Fired (on one of the reader's queues) the moment a fresh result is there,
    /// so the poller can deliver it immediately instead of waiting for its next tick.
    public var onUpdate: (() -> Void)?

    public convenience init() { self.init(Source()) }
    init(_ source: Source) { self.source = source }

    /// Each program once, the own readings first.
    public func latest() -> (rows: [NetProcInfo], others: NetOthers) {
        lock.withLock {
            let pids = Set(own.map(\.pid))
            let rest = (others?.rows ?? []).filter { row in !pids.contains(row.pid) && row.identity.map(known.contains) != true }
            let age = others.map { NetOthers.read(secondsAgo: max(0, source.now() - $0.time)) } ?? .awaited
            return (Self.first(own + rest, limit), isAlone ? .alike : age)
        }
    }

    /// Reads the own programs, and the others when they are due, each unless that runs already. Returns immediately.
    public func refresh(limit: Int = 8) {
        let (mine, all) = lock.withLock { () -> (Bool, Bool) in
            (isOn, self.limit) = (true, limit)
            let mine = !isAlone && !isOwnRunning
            let all = !isRunning && (isAlone || others.map { source.now() - $0.time >= Self.pause } ?? true)
            if mine { isOwnRunning = true }
            if all { isRunning = true }
            return (mine, all)
        }
        if mine { ownQueue.async { [weak self] in self?.readOwn() } }
        if all { queue.async { [weak self] in self?.readAll() } }
    }

    /// Nobody looks: nothing stays open, and nothing of this visit is shown in the next one. A nettop that runs ends by itself.
    public func leave() {
        let wasOn = lock.withLock { () -> Bool in
            defer { (isOn, isAlone, isSecondAsked, book, own, known, others) = (false, false, false, ProcessFlowBook(), [], [], nil) }
            return isOn
        }
        if wasOn { source.flows.leave() }
    }

    /// For tests: what was begun has ended.
    func settle() { ownQueue.sync {}; queue.sync {} }

    private func readAll() {
        guard lock.withLock({ isRunning = isOn; return isOn }) else { return }
        let rows = source.all()
        let isNew = lock.withLock { () -> Bool in
            isRunning = false
            guard isOn, let rows else { return false }
            others = (rows, source.now())
            return true
        }
        if isNew { onUpdate?() }
    }

    private func readOwn() {
        guard lock.withLock({ isOwnRunning = isOn; return isOn }) else { return }
        let began = source.starts.clock(), reading = source.flows.read()
        let (isNew, isOver, again) = lock.withLock { () -> (Bool, Bool, Bool) in
            isOwnRunning = false
            guard isOn else { return (false, true, false) }
            guard reading.isCounted else {
                (isAlone, own, known) = (true, [], [])
                return (false, true, false)
            }
            return take(reading, began)
        }
        if isOver { source.flows.leave() }      // also when the visit ended before this reading opened something
        if again { source.after(Self.second, ownQueue) { [weak self] in self?.readSecond() } }
        if isNew { onUpdate?() }
    }

    private func readSecond() {
        let isDue = lock.withLock { () -> Bool in
            guard isOn, !isAlone, !isOwnRunning else { return false }
            isOwnRunning = true
            return true
        }
        if isDue { readOwn() }
    }

    /// Under the lock.
    private func take(_ reading: FlowReading, _ began: UInt64) -> (isNew: Bool, isOver: Bool, again: Bool) {
        var reading = reading
        reading.flows.removeAll(where: Self.isInside)
        book.take(reading, at: Date())
        let programs = Dictionary(reading.flows.map { ($0.program.id, $0.program.name) }, uniquingKeysWith: { a, _ in a })
        book.keep(Set(programs.keys))
        let rates = programs.keys.compactMap { id in book.network(of: id).value?.rates.map { (id, $0) } }
        guard !rates.isEmpty else {
            own = []
            defer { isSecondAsked = true }
            return (false, false, !isSecondAsked)
        }
        known.formUnion(programs.keys)
        own = rates.compactMap { id, rates in
            guard rates.received > 0 || rates.sent > 0 else { return nil }
            var row = NetProcInfo(pid: id.pid, name: programs[id] ?? "", downBytesPerSec: rates.received, upBytesPerSec: rates.sent)
            row.identity = source.starts.identity(id.pid, began: began).flatMap { $0 == id ? id : nil }
            return row
        }
        return (true, false, false)
    }

    /// From this Mac to itself: nettop leaves these out by their interface (`-t external`), which a flow does not tell.
    static func isInside(_ flow: NetFlow) -> Bool {
        func isLoop(_ one: ProcessSocket.Address) -> Bool { one.host.hasPrefix("127.") || one.host == "::1" || one.zone == "lo0" }
        let near = flow.socket.local, far = flow.socket.remote
        if near.map(isLoop) == true || far.map(isLoop) == true { return true }
        guard let near, let far else { return false }
        return near.host == far.host && near.zone == far.zone
    }

    /// The busiest ones.
    static func first(_ rows: [NetProcInfo], _ limit: Int) -> [NetProcInfo] {
        Array(rows.sorted { ($0.downBytesPerSec + $0.upBytesPerSec) > ($1.downBytesPerSec + $1.upBytesPerSec) }.prefix(limit))
    }

    /// Every row. nil: nettop did not start, or ended before its second block, whose rows are the rates.
    static func sample(starts: StartReader = .live, read: () -> String? = output) -> [NetProcInfo]? {
        var isWhole = false
        let rows = run(limit: .max, starts: starts) {
            let text = read()
            isWhole = (text?.components(separatedBy: "bytes_in").count ?? 0) > 2
            return text
        }
        return isWhole ? rows : nil
    }

    /// `-n`: no name lookups of addresses. Only bytes per process are read, and the lookups took 4 s of a reading (#3011).
    static let arguments = ["-n", "-P", "-L", "2", "-d", "-x", "-J", "bytes_in,bytes_out", "-t", "external"]

    /// #3029: the pids come from nettop, so each row's process is looked up here, at once, against the moment before
    /// nettop started.
    static func run(limit: Int, starts: StartReader = .live, read: () -> String? = output) -> [NetProcInfo] {
        let began = starts.clock()
        guard let text = read() else { return [] }
        return parse(text, limit: limit).map { row in
            var row = row
            row.identity = starts.identity(row.pid, began: began)
            return row
        }
    }

    static func output() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }

        // Watchdog: a reading takes ~1 s, the interval between the two samples (the ~5 s
        // seen before were the name lookups that `-n` turns off, not contention). A
        // too-tight timeout kills nettop before the second sample flushes, so parse sees
        // no delta rows, the cache never fills, and the popup is stuck on "Sampling…"
        // forever. 10 s leaves headroom; a genuinely wedged process is still bounded
        // (running stays true and coalesces until then).
        let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        return String(data: data, encoding: .utf8)
    }

    /// Parse nettop delta output into per-process rates. Pure (no I/O) for testing.
    static func parse(_ text: String, limit: Int) -> [NetProcInfo] {
        // Two sample blocks, each preceded by a header line containing "bytes_in".
        // Rows after the LAST header are the delta block (bytes over the interval).
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard let lastHeader = lines.lastIndex(where: { $0.contains("bytes_in") }) else { return [] }

        var out: [NetProcInfo] = []
        for line in lines[(lastHeader + 1)...] {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 3 else { continue }
            // First column is "name.pid"; the process name itself may contain dots, so
            // split on the LAST dot and require a plausible pid (rejects rows whose
            // trailing segment isn't a real pid, e.g. an indented flow sub-row).
            let nameCol = cols[0]
            guard let dot = nameCol.lastIndex(of: "."),
                  let pid = Int32(nameCol[nameCol.index(after: dot)...]),
                  pid > 0, pid < 4_194_304 else { continue }   // macOS PID_MAX = 99999, headroom kept
            let name = String(nameCol[..<dot])
            guard !name.isEmpty else { continue }
            let down = Double(cols[1]) ?? 0
            let up = Double(cols[2]) ?? 0
            guard down > 0 || up > 0 else { continue }
            out.append(NetProcInfo(pid: pid, name: name, downBytesPerSec: down, upBytesPerSec: up))
        }
        return first(out, limit)
    }
}
