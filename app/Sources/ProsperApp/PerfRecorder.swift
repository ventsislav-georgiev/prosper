import AppKit
import Foundation

/// #2079: one line of the performance diagnostics. Numbers, fixed op names and event kinds only: never text,
/// titles, paths or session names. `type` is "stall" (a main run-loop iteration over the threshold) or "op"
/// (a named `Perf.begin`/`Perf.end` interval).
struct PerfRecord: Codable, Equatable {
    var t: Double          // seconds since 1970
    var type: String
    var ms: Double
    var event: String?     // stall: key, click, scroll, other, none
    var op: String?        // op: the signpost name, a compile-time constant
    var windows: Int?      // stall: visible windows
    var panes: Int?        // stall: agent-window panes, nil while that window is not open

    static func ms(_ ns: UInt64) -> Double { (Double(ns) / 10_000).rounded() / 100 }
}

/// #2079: JSON lines under Application Support/Prosper/perf, one `yyyy-MM-dd.jsonl` per local day. Records are
/// batched on a utility queue and written at most every `batchDelay`, never from the caller's thread. Caps:
/// `maxDays` day files and `maxBytes` in total, the oldest file deleted first (`prune`); one day file stops growing at
/// `dayMaxBytes` (#2286), so a day of sustained stalls cannot push every older day out.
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
    private let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init(dir: URL, maxDays: Int = 14, maxBytes: Int = 20_000_000, batchDelay: TimeInterval = 5) {
        self.dir = dir
        self.maxDays = maxDays
        self.maxBytes = maxBytes
        self.batchDelay = batchDelay
    }

    func append(_ r: PerfRecord) {
        queue.async { [self] in
            pending.append(r)
            if pending.count >= 512 { write() } else if !scheduled {
                scheduled = true
                queue.asyncAfter(deadline: .now() + batchDelay) { [self] in write() }
            }
        }
    }

    /// A quarter of `maxBytes`: the newest day can push out at most what four full days hold, never the whole history.
    var dayMaxBytes: Int { maxBytes / 4 }

    /// Writes what is pending and waits on the store's queue: tests, and perf.report off main (#2286).
    func flush() { queue.sync { write() } }

    func dayFile(_ d: Date) -> URL { dir.appending(path: dayFormat.string(from: d) + ".jsonl") }

    private func write() {
        scheduled = false
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = []
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        var byFile: [URL: [Data]] = [:]
        for r in batch {
            guard let line = try? enc.encode(r) else { continue }
            byFile[dayFile(Date(timeIntervalSince1970: r.t)), default: []].append(line + Data("\n".utf8))
        }
        for (url, lines) in byFile {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            var data = Data()
            for l in lines where size + data.count + l.count <= dayMaxBytes { data.append(l) }   // a day at its share stops growing
            guard !data.isEmpty else { continue }
            if !fm.fileExists(atPath: url.path) {
                try? data.write(to: url)
            } else if let h = try? FileHandle(forWritingTo: url) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
                try? h.close()
            }
        }
        prune(now: Date())
    }

    /// #2286: what perf.report reads: op durations by name, the stalls, the day files read, the unparsable lines.
    struct Read {
        var ops: [String: [Double]] = [:]
        var stalls: [PerfRecord] = []
        var days: [(day: String, bytes: Int)] = []
        var skipped = 0
    }

    /// #2286: the records with `since <= t <= until` from the day files whose local day lies in that range, oldest first.
    /// Streams each file in 64 KB chunks, line by line. A line that is not a stall or op record counts in `skipped`.
    /// Blocks on file reads: call it off main.
    func read(since: Double, until: Double) -> Read {
        var out = Read()
        let fm = FileManager.default
        let first = dayFormat.string(from: Date(timeIntervalSince1970: since)) + ".jsonl"
        let last = dayFormat.string(from: Date(timeIntervalSince1970: until)) + ".jsonl"
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.count == first.count && $0.hasSuffix(".jsonl") && $0 >= first && $0 <= last }.sorted()
        let dec = JSONDecoder()
        func take(_ line: Data) {
            guard !line.isEmpty else { return }
            guard let r = try? dec.decode(PerfRecord.self, from: line), r.t.isFinite, r.ms.isFinite,
                  r.type == "stall" || (r.type == "op" && r.op != nil) else { out.skipped += 1; return }
            guard r.t >= since, r.t <= until else { return }
            if r.type == "stall" { out.stalls.append(r) } else if let op = r.op { out.ops[op, default: []].append(r.ms) }
        }
        for name in names {
            let url = dir.appending(path: name)
            guard let h = try? FileHandle(forReadingFrom: url) else { continue }
            out.days.append((String(name.dropLast(6)), (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0))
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
    nonisolated(unsafe) static var sink: PerfStore?

    let store: PerfStore
    /// The agent window's pane count, set by the app delegate; nil while that window is closed.
    var paneCount: (() -> Int?)?
    private(set) var observer: CFRunLoopObserver?
    private var start: UInt64 = 0
    private var lastEventTime: TimeInterval = -1

    init(store: PerfStore) { self.store = store }

    nonisolated static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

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
            Self.sink = store
        } else if !on, let obs = observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), obs, .commonModes)
            CFRunLoopObserverInvalidate(obs)
            observer = nil
            Self.sink = nil
            start = 0
        }
    }

    /// One observer callout. `event` is NSApp.currentEvent, which outlives its iteration: an event whose timestamp
    /// differs from the last one seen arrived in this iteration, else the iteration handled no user event ("none").
    func tick(_ activity: CFRunLoopActivity, now: UInt64, event: NSEvent?) {
        if activity == .afterWaiting { start = now; return }
        guard start != 0 else { return }
        let ns = now &- start
        start = 0
        var kind = "none"
        if let event, event.timestamp != lastEventTime {
            lastEventTime = event.timestamp
            if ns > Self.thresholdNs { kind = Self.kind(event.type) }
        }
        guard ns > Self.thresholdNs else { return }
        store.append(PerfRecord(t: Date().timeIntervalSince1970, type: "stall", ms: PerfRecord.ms(ns), event: kind,
                                windows: NSApp?.windows.count(where: \.isVisible) ?? 0, panes: paneCount?()))
    }

    nonisolated static func recordOp(_ name: String, ns: UInt64) {
        sink?.append(PerfRecord(t: Date().timeIntervalSince1970, type: "op", ms: PerfRecord.ms(ns), op: name))
    }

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
