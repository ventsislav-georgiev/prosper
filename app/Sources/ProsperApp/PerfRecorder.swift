import AppKit
import ProsperEngineKernel
import Foundation
import MetricKit
import os

/// #2079: one line of the performance diagnostics. Numbers, fixed op names and event kinds only: never text,
/// titles, paths or session names. `type` is "stall" (a main run-loop iteration over the threshold), "op"
/// (a named `Perf.begin`/`Perf.end` interval), or from a MetricKit diagnostic payload (#2285) "hang" (ms: the hang's
/// duration) or "diag" (kind: crash, cpu, disk, launch; ms 0), both with the top frames of the payload's call stack.
struct PerfRecord: Codable, Equatable {
    var t: Double          // seconds since 1970
    var type: String
    var ms: Double
    var event: String?     // stall: key, click, scroll, other, none
    var op: String?        // op: the signpost name, a compile-time constant
    var windows: Int?      // stall: visible windows
    var panes: Int?        // stall: agent-window panes, nil while that window is not open
    var kind: String?      // diag: crash, cpu, disk, launch
    var frames: [String]?  // hang, diag: "binaryName+0xoffset", innermost first, at most PerfDiagnostics.maxFrames
    // #2359 (stall; op above too): the slowest op that ended on main inside the stalled iteration and its ms; every
    // window NSApp holds (shown or not); the most common window classes (at most PerfRecorder.topClasses) by count.
    var opMs: Double?
    var allWindows: Int?
    var windowClasses: [String: Int]?
    // #2869 (stall): the CPU time the main thread used in the iteration (far under ms: it waited, or the Mac was busy), and
    // the part of ms after its before-waiting work began: SwiftUI's layout and the Core Animation commit. nil in older lines.
    var cpuMs: Double?
    var commitMs: Double?
    // #3154 ("short": the stalls of one minute from PerfStore.shortFromMs to under longFromMs, t: the first one's, ms: the
    // largest): how many, their summed ms, how many by whole ms from shortFromMs up, by event kind, and by slowest op.
    var n: Int?
    var sum: Double?
    var by: [Int]?
    var events: [String: Int]?
    var ops: [String: Int]?

    static func ms(_ ns: UInt64) -> Double { (Double(ns) / 10_000).rounded() / 100 }
}

/// #2079: JSON lines under Application Support/Prosper/perf, one `yyyy-MM-dd.jsonl` per local day. Records are
/// batched on a utility queue and written at most every `batchDelay`, never from the caller's thread. Caps:
/// `maxDays` day files and `maxBytes` in total, the oldest file deleted first (`prune`); one day file stops growing at
/// `dayMaxBytes` (#2286), so a day of sustained stalls cannot push every older day out. #3154: stalls under `longFromMs`
/// are summed to one "short" line a minute; a full day file still takes severe records up to `reserveBytes` more, and a
/// `yyyy-MM-dd.full` file beside it (one small JSON object, `Full`) says since when and how many records were dropped.
final class PerfStore: @unchecked Sendable {
    /// Under XCTest a throwaway dir, never the real Application Support (as ClipboardStore.defaultDir).
    static var defaultDir: URL {
        if NSClassFromString("XCTestCase") != nil {
            return URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "prosper-xctest-perf", directoryHint: .isDirectory)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appending(path: "Prosper", directoryHint: .isDirectory)
            .appending(path: "perf", directoryHint: .isDirectory)
    }

    let dir: URL
    let maxDays: Int
    let maxBytes: Int
    let batchDelay: TimeInterval
    private let queue = DispatchQueue(label: "eu.illegible.prosper.perf", qos: .utility)
    // Queue-only state.
    private var pending: [PerfRecord] = []
    private var scheduled = false
    /// #3154: the running minute's short stalls, not yet a line.
    private var short: PerfRecord?
    private let clock: @Sendable () -> Date
    private let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init(dir: URL, maxDays: Int = 14, maxBytes: Int = 20_000_000, batchDelay: TimeInterval = 5,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
        self.dir = dir
        self.maxDays = maxDays
        self.maxBytes = maxBytes
        self.batchDelay = batchDelay
    }

    func append(_ r: PerfRecord) {
        queue.async { [self] in enqueue(r) }
    }

    /// #2285: a MetricKit diagnostic payload (`MXDiagnosticPayload.jsonRepresentation()`), parsed and batched on the
    /// store's queue, never on the caller's thread. The seam the MetricKit subscriber calls and the tests drive.
    func ingestDiagnostics(_ json: Data) {
        queue.async { [self] in
            for r in PerfDiagnostics.records(json, now: Date()) { enqueue(r) }
        }
    }

    /// #3154: a stall from `shortFromMs` (the recorder's threshold) to under `longFromMs` is counted, not written.
    static let shortFromMs = 8.0, longFromMs = 16.0
    /// Stalls of 8 ms a minute can hold: more in one line only after the clock was set back, and then a second line is begun.
    static let maxShort = 7_500

    private static func minute(_ t: Double) -> Double { (t / 60).rounded(.down) }

    /// Queue only. A short stall joins its minute's sum; the first one of another minute makes the sum a line. A sum alone
    /// schedules no write, so nothing wakes the Mac for it: it waits for the next record, a flush or `settle`.
    private func enqueue(_ r: PerfRecord) {
        guard r.type == "stall", r.ms >= Self.shortFromMs, r.ms < Self.longFromMs else { return push(r) }
        if let s = short, Self.minute(s.t) != Self.minute(r.t) || (s.n ?? 0) >= Self.maxShort {
            short = nil
            push(s)
        }
        var s = short ?? PerfRecord(t: r.t, type: "short", ms: 0, n: 0, sum: 0, by: Array(repeating: 0, count: Read.Short.buckets),
                                    events: [:], ops: [:])
        s.ms = max(s.ms, r.ms)
        s.n = (s.n ?? 0) + 1
        s.sum = (((s.sum ?? 0) + r.ms) * 100).rounded() / 100
        s.by?[Int(r.ms - Self.shortFromMs)] += 1   // 0...7 by the guard above
        s.events?[r.event.flatMap { PerfRecorder.eventKinds.contains($0) ? $0 : nil } ?? "other", default: 0] += 1
        if let op = r.op, PerfDiagnostics.isOpName(op) { s.ops?[op, default: 0] += 1 }
        short = s
    }

    /// Queue only.
    private func push(_ r: PerfRecord) {
        pending.append(r)
        if pending.count >= 512 { write() } else if !scheduled {
            scheduled = true
            queue.asyncAfter(deadline: .now() + batchDelay) { [self] in write() }
        }
    }

    /// A quarter of `maxBytes`: the newest day can push out at most what four full days hold, never the whole history.
    var dayMaxBytes: Int { maxBytes / 4 }
    /// #3154: what a day file at its share still takes of `severe` records, on top of the share (`prune` keeps the total).
    var reserveBytes: Int { dayMaxBytes / 20 }
    static func severe(_ r: PerfRecord) -> Bool { r.ms >= 100 || r.type == "hang" || r.type == "diag" }

    /// #3154: what the `.full` file holds: the time of the first record dropped from that day and how many were.
    struct Full: Codable, Equatable {
        var since: Double
        var dropped: Int
        static let maxDropped = 1_000_000_000
    }

    /// Writes what is pending and waits on the store's queue: tests, perf.report off main (#2286), the app's end (#3154).
    func flush() { queue.sync { write(all: true) } }

    /// #3154: `flush` without the wait: recording was switched off, the running minute's sum must not stay behind.
    func settle() { queue.async { [self] in write(all: true) } }

    func dayFile(_ d: Date) -> URL { dir.appending(path: dayFormat.string(from: d) + ".jsonl") }

    private static func fullFile(_ dayFile: URL) -> URL { dayFile.deletingPathExtension().appendingPathExtension("full") }

    /// nil: that day dropped nothing, or the file is not one this class writes.
    static func full(_ dayFile: URL) -> Full? {
        guard let h = try? FileHandle(forReadingFrom: fullFile(dayFile)) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 1024), let f = try? JSONDecoder().decode(Full.self, from: d),
              f.since.isFinite, f.since >= 0, f.dropped > 0, f.dropped <= Full.maxDropped else { return nil }
        return f
    }

    /// `all`: the running minute's short stalls too; else only those of a minute that has passed.
    private func write(all: Bool = false) {
        scheduled = false
        if let s = short, all || Self.minute(s.t) != Self.minute(clock().timeIntervalSince1970) {
            short = nil
            pending.append(s)
        }
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = []
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        var byFile: [URL: [(line: Data, r: PerfRecord)]] = [:]
        for r in batch {
            guard let line = try? enc.encode(r) else { continue }
            byFile[dayFile(Date(timeIntervalSince1970: r.t)), default: []].append((line + Data("\n".utf8), r))
        }
        for (url, lines) in byFile {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            var data = Data()
            var lost: Full?
            for (l, r) in lines {
                // a day at its share stops growing; #3154: but for severe records, and what it drops is counted
                if size + data.count + l.count <= dayMaxBytes + (Self.severe(r) ? reserveBytes : 0) { data.append(l); continue }
                lost = Full(since: min(lost?.since ?? r.t, r.t), dropped: (lost?.dropped ?? 0) + (r.n ?? 1))
            }
            if let lost {
                let was = Self.full(url)
                let now = Full(since: min(was?.since ?? lost.since, lost.since), dropped: min((was?.dropped ?? 0) + lost.dropped, Full.maxDropped))
                try? enc.encode(now).write(to: Self.fullFile(url), options: .atomic)
            }
            guard !data.isEmpty else { continue }
            if !fm.fileExists(atPath: url.path) {
                try? data.write(to: url)
            } else if let h = try? FileHandle(forWritingTo: url) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
                try? h.close()
            }
        }
        prune(now: clock())
    }

    /// #2286: what perf.report reads: op durations by name, the stalls, the day files read, the unparsable lines;
    /// #2285: the hangs by local day (the day file's name) and the other diagnostics counted by kind.
    struct Read {
        var ops: [String: [Double]] = [:]
        var stalls: [PerfRecord] = []
        var hangs: [String: [PerfRecord]] = [:]
        var diags: [String: Int] = [:]
        var days: [(day: String, bytes: Int)] = []
        var skipped = 0
        /// #3154: the "short" lines added up, and the days whose file was full, oldest first.
        var short = Short()
        var full: [(day: String, full: Full)] = []

        struct Short {
            static let buckets = Int(PerfStore.longFromMs - PerfStore.shortFromMs)
            var n = 0
            var sum = 0.0, max = 0.0
            var by = Array(repeating: 0, count: Short.buckets)
            var events: [String: Int] = [:]
            var ops: [String: Int] = [:]
        }
    }

    /// #3154: a "short" line as this class writes it, checked again on read: every count bounded, so no sum can overflow,
    /// and the counts by ms and by event kind each add up to `n`.
    private static func validShort(_ r: PerfRecord) -> Bool {
        guard let n = r.n, let sum = r.sum, let by = r.by, let events = r.events, let ops = r.ops else { return false }
        func counts<C: Collection>(_ c: C) -> Bool where C.Element == Int { c.allSatisfy { $0 >= 0 && $0 <= n } }
        return n > 0 && n <= maxShort && r.ms >= shortFromMs && r.ms < longFromMs && sum.isFinite && sum >= 0
            && by.count == Read.Short.buckets && counts(by) && by.reduce(0, +) == n
            && events.keys.allSatisfy({ PerfRecorder.eventKinds.contains($0) }) && counts(events.values) && events.values.reduce(0, +) == n
            && ops.keys.allSatisfy(PerfDiagnostics.isOpName) && counts(ops.values)
    }

    /// #2286: the records with `since <= t <= until` from the day files whose local day lies in that range, oldest first.
    /// Streams each file in 64 KB chunks, line by line. A line that is not a stall, short, op, hang or diag record counts in
    /// `skipped`, as does one whose op name or frames fall outside their character sets (a hand-edited line must not put
    /// free text in front of an agent). Blocks on file reads: call it off main.
    func read(since: Double, until: Double) -> Read {
        var out = Read()
        let fm = FileManager.default
        let first = dayFormat.string(from: Date(timeIntervalSince1970: since)) + ".jsonl"
        let last = dayFormat.string(from: Date(timeIntervalSince1970: until)) + ".jsonl"
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.count == first.count && $0.hasSuffix(".jsonl") && $0 >= first && $0 <= last }.sorted()
        let dec = JSONDecoder()
        func valid(_ r: PerfRecord) -> Bool {
            guard r.t.isFinite, r.ms.isFinite, (r.frames ?? []).allSatisfy(PerfDiagnostics.isFrame),
                  (r.frames?.count ?? 0) <= PerfDiagnostics.maxFrames else { return false }
            switch r.type {
            case "stall":
                // #2359: the added fields, when present, are bounded like the rest (a hand-edited line puts no text out).
                return PerfRecorder.eventKinds.contains(r.event ?? "") && (r.op.map(PerfDiagnostics.isOpName) ?? true)
                    && (r.opMs.map { $0.isFinite && $0 >= 0 } ?? true) && (r.allWindows ?? 0) >= 0
                    && (r.windowClasses.map(PerfRecorder.validClasses) ?? true)
                    && [r.cpuMs, r.commitMs].allSatisfy { $0.map { $0.isFinite && $0 >= 0 } ?? true }   // #2869
            case "short": return Self.validShort(r)
            case "op": return r.op.map(PerfDiagnostics.isOpName) ?? false
            case "hang": return r.ms >= 0
            case "diag": return PerfDiagnostics.diagKinds.contains(r.kind ?? "")
            default: return false
            }
        }
        var day = ""
        func take(_ line: Data) {
            guard !line.isEmpty else { return }
            guard let r = try? dec.decode(PerfRecord.self, from: line), valid(r) else { out.skipped += 1; return }
            guard r.t >= since, r.t <= until else { return }
            switch r.type {
            case "stall": out.stalls.append(r)
            case "short":
                out.short.n += r.n ?? 0
                out.short.sum += r.sum ?? 0
                out.short.max = max(out.short.max, r.ms)
                for (i, c) in (r.by ?? []).enumerated() { out.short.by[i] += c }   // as many as buckets: validShort
                out.short.events.merge(r.events ?? [:], uniquingKeysWith: +)
                out.short.ops.merge(r.ops ?? [:], uniquingKeysWith: +)
            case "hang": out.hangs[day, default: []].append(r)
            case "diag": out.diags[r.kind ?? "", default: 0] += 1
            default: if let op = r.op { out.ops[op, default: []].append(r.ms) }
            }
        }
        for name in names {
            let url = dir.appending(path: name)
            guard let h = try? FileHandle(forReadingFrom: url) else { continue }
            day = String(name.dropLast(6))
            out.days.append((day, (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0))
            if let f = Self.full(url) { out.full.append((day, f)) }
            var buf = Data()
            while let chunk = try? h.read(upToCount: 1 << 16), !chunk.isEmpty {
                buf.append(chunk)
                var start = buf.startIndex
                while let nl = buf[start...].firstIndex(of: 0x0A) {
                    take(buf[start..<nl])
                    start = nl + 1
                }
                buf.removeSubrange(..<start)
            }
            take(buf)
            try? h.close()
        }
        return out
    }

    /// Deletes day files older than `maxDays` (today counts as one), then the oldest while the total is over `maxBytes`.
    func prune(now: Date) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        var files = names.filter { $0.hasSuffix(".jsonl") }.sorted()   // yyyy-MM-dd sorts oldest first
        let cutoff = dayFormat.string(from: Calendar.current.date(byAdding: .day, value: -(maxDays - 1), to: now) ?? now) + ".jsonl"
        while let first = files.first, first < cutoff {
            try? fm.removeItem(at: dir.appending(path: first))
            files.removeFirst()
        }
        var sizes = files.map { (try? fm.attributesOfItem(atPath: dir.appending(path: $0).path)[.size] as? Int) ?? 0 }
        var total = sizes.reduce(0, +)
        while total > maxBytes, files.count > 1 {
            try? fm.removeItem(at: dir.appending(path: files.removeFirst()))
            total -= sizes.removeFirst()
        }
        // #3154: a day's `.full` file goes with its day file.
        for n in names where n.hasSuffix(".full") && !files.contains(String(n.dropLast(5)) + ".jsonl") {
            try? fm.removeItem(at: dir.appending(path: n))
        }
    }
}

/// #2079: the main run-loop stall recorder. One CFRunLoopObserver times each iteration from after-waiting to
/// before-waiting; one over `thresholdNs` is recorded with the kind of user event it handled. Off (the default):
/// no observer is installed and `sink` is nil, so `Perf.begin` costs one load more than the bare signpost.
@MainActor
final class PerfRecorder {
    static let shared = PerfRecorder(store: PerfStore(dir: PerfStore.defaultDir))
    nonisolated static let thresholdNs: UInt64 = 8_000_000

    /// The store while recording, nil while off. Written on main only (setEnabled); read by Perf.begin/end, whose
    /// timed ops all run on main today. shortcut: unsynchronized, add a lock if an off-main op is moved onto it.
    /// #2643: Perf (ProsperEngineKernel) records through Perf.opRecorder, set here with the sink, so it is non-nil exactly while
    /// the sink is (setEnabled and the rows that set the sink directly alike).
    nonisolated(unsafe) static var sink: PerfStore? {
        didSet { Perf.opRecorder = sink == nil ? nil : opRecorder }
    }
    /// What Perf.opRecorder holds while the sink is set.
    nonisolated static let opRecorder: @Sendable (String, UInt64) -> Void = { name, ns in PerfRecorder.recordOp(name, ns: ns) }

    let store: PerfStore
    /// The agent window's pane count, set by the app delegate; nil while that window is closed.
    var paneCount: (() -> Int?)?
    private(set) var observer: CFRunLoopObserver?
    /// #2869: the first before-waiting observer: it only notes when that work began (commitFrom).
    private(set) var commitObserver: CFRunLoopObserver?
    private var start: UInt64 = 0
    /// #2869: the main thread's CPU time at after-waiting, and when this iteration's before-waiting work began (0: not yet).
    private var cpuStart: UInt64 = 0, commitFrom: UInt64 = 0
    private var lastEventTime: TimeInterval = -1
    /// #2359: the windows at a recorded stall (never per iteration). A row swaps it; the default reads NSApp.windows.
    var windowCensus: () -> WindowCensus = {
        PerfRecorder.census((NSApp?.windows ?? []).map { (NSStringFromClass(type(of: $0)), $0.isVisible) })
    }
    /// #2359: the slowest op that ended on main since the last after-waiting, and its ns. Main only (recordOp checks).
    nonisolated(unsafe) static var iterationOp: String?
    nonisolated(unsafe) static var iterationOpNs: UInt64 = 0

    /// #2285: the MetricKit subscriber, installed while recording is on and removed when it is turned off.
    private(set) var metricSubscriber: PerfMetricSubscriber?
    /// #2285: adds (true) or removes (false) a subscriber on MXMetricManager.shared. Under XCTest a no-op: MetricKit
    /// cannot be driven there, and a test swaps this to watch the calls.
    static var metricManager: (PerfMetricSubscriber, Bool) -> Void = { sub, on in
        guard NSClassFromString("XCTestCase") == nil else { return }
        if on { MXMetricManager.shared.add(sub) } else { MXMetricManager.shared.remove(sub) }
    }

    init(store: PerfStore) { self.store = store }

    nonisolated static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    /// #2869: the CPU time the calling thread has used (ns), waits not counted.
    nonisolated static func threadCPU() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    func apply() { setEnabled(Preferences.perfDiagnosticsEnabled) }

    /// Installs (on) or removes (off) the observer, live.
    func setEnabled(_ on: Bool) {
        if on, observer == nil {
            // Last in order, so the before-waiting Core Animation commit (order 2000000) is inside the timing.
            let obs = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity([.afterWaiting, .beforeWaiting]).rawValue, true, CFIndex.max
            ) { [unowned self] _, activity in
                MainActor.assumeIsolated { self.tick(activity, now: Self.now(), event: NSApp?.currentEvent) }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
            observer = obs
            // #2869: first in order, so every before-waiting observer (SwiftUI, AppKit, Core Animation) runs after it.
            let first = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.min) { [unowned self] _, _ in
                MainActor.assumeIsolated { self.commitBegan(now: Self.now()) }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), first, .commonModes)
            commitObserver = first
            Self.sink = store
            let sub = PerfMetricSubscriber(store: store)
            metricSubscriber = sub
            Self.metricManager(sub, true)
        } else if !on, let obs = observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), obs, .commonModes)
            CFRunLoopObserverInvalidate(obs)
            observer = nil
            if let first = commitObserver {
                CFRunLoopRemoveObserver(CFRunLoopGetMain(), first, .commonModes)
                CFRunLoopObserverInvalidate(first)
            }
            commitObserver = nil
            Self.sink = nil
            store.settle()   // #3154
            start = 0
            if let sub = metricSubscriber { Self.metricManager(sub, false) }
            metricSubscriber = nil
        }
    }

    /// One observer callout. `event` is NSApp.currentEvent, which outlives its iteration: an event whose timestamp
    /// differs from the last one seen arrived in this iteration, else the iteration handled no user event ("none").
    /// `cpu`: the main thread's CPU clock (threadCPU), read at after-waiting and for a recorded stall only; a seam for the rows.
    func tick(_ activity: CFRunLoopActivity, now: UInt64, event: NSEvent?, cpu: @autoclosure () -> UInt64 = PerfRecorder.threadCPU()) {
        if activity == .afterWaiting {
            (start, cpuStart, commitFrom) = (now, cpu(), 0)
            Self.iterationOp = nil
            Self.iterationOpNs = 0
            return
        }
        guard start != 0 else { return }
        let ns = now &- start, from = commitFrom
        start = 0
        let op = Self.iterationOp, opNs = Self.iterationOpNs
        Self.iterationOp = nil
        Self.iterationOpNs = 0
        var kind = "none"
        if let event, event.timestamp != lastEventTime {
            lastEventTime = event.timestamp
            if ns > Self.thresholdNs { kind = Self.kind(event.type) }
        }
        guard ns > Self.thresholdNs else { return }
        let used = cpu(), w = windowCensus()
        store.append(PerfRecord(t: Date().timeIntervalSince1970, type: "stall", ms: PerfRecord.ms(ns), event: kind,
                                op: op, windows: w.visible, panes: paneCount?(), opMs: op == nil ? nil : PerfRecord.ms(opNs),
                                allWindows: w.all, windowClasses: w.top,
                                cpuMs: PerfRecord.ms(used >= cpuStart ? used - cpuStart : 0),
                                commitMs: from == 0 || now < from ? nil : PerfRecord.ms(now - from)))
    }

    /// #2869: this iteration's before-waiting work begins; nothing outside a timed iteration.
    func commitBegan(now: UInt64) { if start != 0 { commitFrom = now } }

    /// #2359: a floored op writes its "op" line only at `opFloorNs` or more. 2 ms is a quarter of the 8 ms stall
    /// threshold, so every op that can make up a real share of a stall is still written, and it drops the fast calls of
    /// these per-poll, per-keystroke and per-output ops (the 1 s island poll alone is 86,400 calls a day), which would
    /// fill the 5 MB day file (`PerfStore.dayMaxBytes`) and so drop the day's stall records. Attribution is never floored.
    nonisolated static let opFloorNs: UInt64 = 2_000_000
    /// Test seam for the rows that read every step's op line (nil in the app): the floor those rows use instead.
    nonisolated(unsafe) static var floorForTests: UInt64?
    nonisolated static let flooredOps: Set<String> = [
        "island.apply", "island.layout", "sidebar.refresh", "tap.key", "ax.caret", "term.drain", "transcript.publish",
        "clip.capture", "extmenu.set", "stats.render", "island.far",   // #3300: the other Macs' rows into the store
        // #2451: the steps of island.apply (the layout step is island.layout).
        "island.apply.overlay", "island.apply.deferred", "island.apply.planUsage", "island.apply.storeSessions",
        "island.apply.reprobe", "island.apply.follow", "island.apply.autoAllow", "island.apply.publish",
        "island.apply.filters", "island.apply.history", "island.apply.cards",
        // #2451: the steps of sidebar.refresh (the Agents window's rebuild inside island.apply.storeSessions).
        "sidebar.refresh.build", "sidebar.refresh.settle", "sidebar.refresh.follow", "sidebar.refresh.land",
        // #2509: the build step's re-age path (an activity-only list, a reorder included), split from the full build.
        "sidebar.refresh.reage",
        // #2482: the steps of term.drain (the reveal step runs on an attach's first drain only).
        "term.drain.feed", "term.drain.marks", "term.drain.reveal",
        // #2500: the steps of agents.switch (the whole switch stays unfloored: one line per switch, as before).
        "agents.switch.pick", "agents.switch.layout", "agents.switch.follow", "agents.switch.xray",
        // #2501: the pasteboard reads inside clip.capture (image decode + size, string read).
        "clip.capture.image", "clip.capture.text",
        // #2509: the two halves of AgentIslandController.onSessions (DchSessionServer.islandPublished).
        "island.sessions.live", "island.sessions.watch",
        // #2514: the parts of tap.key that must stay in the key tap callback (they decide the swallow).
        "tap.key.hyper", "tap.key.front", "tap.key.rules", "tap.key.snippet",
    ]

    /// #2359: a floored op also writes at most this many op lines per clock hour; past it, its lines are dropped until
    /// the next hour. Bound: 41 ops x 67 x 24 x ~75 B = ~4.94 MB/day if every one ran at the cap all day, under the 5 MB day
    /// file (`dayMaxBytes`), which stops it as it does any day of stalls; the 42nd, term.drain.reveal, writes at most once per
    /// attach (a pane's first drain). #2500: lowered from 100 when agents.switch's 4 steps joined (33 x 100 would be ~5.9 MB);
    /// #2509: from 80 when island.sessions' 2 steps joined (35 x 80 would be ~5.04 MB); sidebar.refresh.reage made it 36 at 75.
    /// #2514: from 75 when tap.key's 4 steps joined (40 x 75 would be ~5.4 MB). #3300: from 69 when island.far joined.
    nonisolated static let flooredOpsPerHour = 67
    /// Floored names only: name -> (clock hour, lines written in it). recordOp also runs off main, hence the lock.
    private nonisolated static let flooredLines = OSAllocatedUnfairLock(initialState: [String: (hour: Double, count: Int)]())

    /// #2359: takes one of `name`'s op lines for the clock hour of `t`; false once the hour's `flooredOpsPerHour` are used.
    nonisolated static func takeFlooredLine(_ name: String, at t: TimeInterval) -> Bool {
        let hour = (t / 3600).rounded(.down)
        return flooredLines.withLock { m in
            var e = m[name] ?? (hour, 0)
            if e.hour != hour { e = (hour, 0) }
            guard e.count < flooredOpsPerHour else { return false }
            e.count += 1
            m[name] = e
            return true
        }
    }

    /// `now` is a seam for the hourly cap's rows; callers use the default.
    nonisolated static func recordOp(_ name: String, ns: UInt64, now: TimeInterval = Date().timeIntervalSince1970) {
        guard let sink else { return }
        if !flooredOps.contains(name) || ns >= (floorForTests ?? opFloorNs) && takeFlooredLine(name, at: now) {
            sink.append(PerfRecord(t: now, type: "op", ms: PerfRecord.ms(ns), op: name))
        }
        // #2359: the stall record names the slowest op of its iteration, floored or not; only main ops run inside a main iteration.
        if pthread_main_np() != 0, iterationOp == nil || ns > iterationOpNs {
            iterationOp = name
            iterationOpNs = ns
        }
    }

    /// #2359: the window counts a stall record carries.
    struct WindowCensus: Equatable {
        var visible: Int
        var all: Int
        var top: [String: Int]
    }

    nonisolated static let topClasses = 3
    nonisolated static let maxClassBytes = 64

    /// #2359: visible and total counts, and the `topClasses` most common classes over all windows (ties by name), each
    /// name cut to `maxClassBytes` with every byte outside [A-Za-z0-9._] made "_".
    nonisolated static func census(_ windows: [(cls: String, visible: Bool)]) -> WindowCensus {
        var counts: [String: Int] = [:]
        for w in windows {
            let name = String(decoding: w.cls.utf8.prefix(maxClassBytes).map { classByte($0) ? $0 : 0x5F }, as: UTF8.self)
            counts[name.isEmpty ? "_" : name, default: 0] += 1
        }
        let top = counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(topClasses)
        return WindowCensus(visible: windows.count(where: { $0.visible }), all: windows.count,
                            top: Dictionary(uniqueKeysWithValues: top.map { ($0.key, $0.value) }))
    }

    private nonisolated static func classByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x2E || b == 0x5F
    }

    /// #2359: a stored class histogram, checked again on read: at most `topClasses` names in the write-side set, counts >= 0.
    nonisolated static func validClasses(_ c: [String: Int]) -> Bool {
        c.count <= topClasses && c.allSatisfy { !$0.key.isEmpty && $0.key.utf8.count <= maxClassBytes && $0.key.utf8.allSatisfy(classByte) && $0.value >= 0 }
    }

    /// The only `event` values a stall record may carry: `kind(_:)` returns the first four, `tick` writes "none".
    nonisolated static let eventKinds: Set<String> = ["key", "click", "scroll", "other", "none"]

    nonisolated static func kind(_ t: NSEvent.EventType) -> String {
        switch t {
        case .keyDown, .keyUp, .flagsChanged: "key"
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: "click"
        case .scrollWheel, .swipe, .magnify: "scroll"
        default: "other"
        }
    }
}
