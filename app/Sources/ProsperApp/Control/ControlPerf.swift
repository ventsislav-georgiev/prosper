import Foundation
import ProsperControl
import ProsperEngineKernel

/// #2286: perf.report, a read over the #2079 performance store (PerfStore): per-op count and p50/p95/max, the stalls
/// with their event kinds and the slowest few, for a date range; #2285: MetricKit hangs per day (count, total, longest
/// and the longest's top frames) and the other diagnostics by kind. Numbers, op names, event kinds and frame names
/// ("binaryName+0xoffset") only. The store is flushed and read off main.
@MainActor
enum ControlPerf {
    // MARK: - Seams (rows swap these; the defaults are the app's)

    static var now: () -> Date = { Date() }
    static var store: @MainActor () -> PerfStore = { PerfRecorder.shared.store }
    static var enabled: @MainActor () -> Bool = { EngineSettings.current.perfDiagnosticsEnabled }

    nonisolated static let day: Double = 86_400
    nonisolated static let maxRange: Double = 14 * day
    nonisolated static let maxEpoch: Double = 10_000_000_000
    nonisolated static let slowestDefault = 20, slowestMax = 200
    nonisolated static let events = ["click", "key", "none", "other", "scroll"]

    static func report(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        let (since, until, n) = try range(args, now: now().timeIntervalSince1970)
        let store = store()
        let on = enabled()
        return await Task.detached(priority: .userInitiated) {
            store.flush()
            return json(store.read(since: since, until: until), since: since, until: until, slowest: n, enabled: on)
        }.value
    }

    /// `until` defaults to now, `since` to 24 h before `until`; at most 14 days apart. `slowest` 0 to 200, default 20.
    nonisolated static func range(_ args: [String: ControlJSON], now: Double) throws -> (since: Double, until: Double, slowest: Int) {
        func epoch(_ key: String) throws -> Double? {
            guard case .number(let v)? = args[key] else { return nil }
            guard v.isFinite, v >= 0, v <= maxEpoch else { throw ControlError("argument '\(key)' must be epoch seconds from 0 to 10000000000") }
            return v
        }
        let until = try epoch("until") ?? now
        let since = try epoch("since") ?? until - day
        guard since <= until else { throw ControlError("argument 'since' is after 'until'") }
        guard until - since <= maxRange else { throw ControlError("argument 'since' is more than 14 days before 'until'") }
        var n = slowestDefault
        if case .number(let v)? = args["slowest"] {
            guard v.isFinite, v == v.rounded(), v >= 0, v <= Double(slowestMax) else {
                throw ControlError("argument 'slowest' must be a whole number from 0 to \(slowestMax)")
            }
            n = Int(v)
        }
        return (since, until, n)
    }

    /// Nearest rank over ascending values: the smallest value with at least p of them at or below it; 0 when empty.
    nonisolated static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }

    nonisolated static func stats(_ ms: [Double]) -> [String: ControlJSON] {
        let s = ms.sorted()
        return ["count": .number(Double(s.count)), "p50": .number(percentile(s, 0.5)),
                "p95": .number(percentile(s, 0.95)), "max": .number(s.last ?? 0)]
    }

    /// #3154: count, p50, p95 and max over every stall, the ones a day file holds as counts included. A counted one stands
    /// at the middle of its whole ms (8.5 to 15.5), so a percentile of 16 ms or more is exact and a smaller one is at most
    /// 0.5 ms off and named in `estimated`. `long` and `short` split them at 16 ms, for old lines and counts alike.
    nonisolated static func stalls(_ r: PerfStore.Read) -> [String: ControlJSON] {
        let ms = r.stalls.map(\.ms), long = ms.filter { $0 >= PerfStore.longFromMs }, c = r.short
        let n = ms.count + c.n
        var all: [(ms: Double, n: Int)] = ms.map { ($0, 1) }
        for (i, k) in c.by.enumerated() { all.append((PerfStore.shortFromMs + 0.5 + Double(i), k)) }
        all.sort { $0.ms < $1.ms }
        func rank(_ p: Double) -> Double {
            var left = max((p * Double(n)).rounded(.up), 1)
            for (v, k) in all {
                left -= Double(k)
                if left <= 0 { return v }
            }
            return 0
        }
        let p = ["p50": rank(0.5), "p95": rank(0.95)]
        let few = ms.filter { $0 < PerfStore.longFromMs }
        var out = p.mapValues { ControlJSON.number($0) }
        out["count"] = .number(Double(n))
        out["max"] = .number(max(ms.max() ?? 0, c.max))
        out["estimated"] = .array(c.n == 0 ? [] : p.filter { $0.value < PerfStore.longFromMs }.keys.sorted().map { .string($0) })
        out["long"] = .object(stats(long))
        out["short"] = .object(["count": .number(Double(few.count + c.n)), "max": .number(max(few.max() ?? 0, c.max)),
                                "totalMs": .number(((few.reduce(0, +) + c.sum) * 100).rounded() / 100)])
        return out
    }

    nonisolated static func json(_ r: PerfStore.Read, since: Double, until: Double, slowest: Int, enabled: Bool) -> ControlJSON {
        let ops = r.ops.map { (name: $0.key, p95: percentile($0.value.sorted(), 0.95), s: stats($0.value)) }
            .sorted { ($0.p95, $1.name) > ($1.p95, $0.name) }
        var stall = stalls(r)
        var byEvent = Dictionary(uniqueKeysWithValues: events.map { ($0, Double(r.short.events[$0] ?? 0)) })
        for s in r.stalls { byEvent[events.contains(s.event ?? "") ? s.event! : "other", default: 0] += 1 }
        stall["events"] = .object(byEvent.mapValues { .number($0) })
        var byOp = r.short.ops
        for s in r.stalls { if let op = s.op { byOp[op, default: 0] += 1 } }
        stall["ops"] = .object(byOp.mapValues { .number(Double($0)) })
        let slow = r.stalls.sorted { ($0.ms, $1.t) > ($1.ms, $0.t) }.prefix(slowest).map { s -> ControlJSON in
            var o: [String: ControlJSON] = [
                "t": .number(s.t), "ms": .number(s.ms), "event": .string(events.contains(s.event ?? "") ? s.event! : "other"),
                "windows": s.windows.map { .number(Double($0)) } ?? .null, "panes": s.panes.map { .number(Double($0)) } ?? .null]
            // #2359: additive, only when the record carries them (records written before it have none).
            if let op = s.op { o["op"] = .string(op) }
            if let v = s.opMs { o["opMs"] = .number(v) }
            if let v = s.cpuMs { o["cpuMs"] = .number(v) }   // #2869
            if let v = s.commitMs { o["commitMs"] = .number(v) }
            if let v = s.allWindows { o["allWindows"] = .number(Double(v)) }
            if let c = s.windowClasses { o["windowClasses"] = .object(c.mapValues { .number(Double($0)) }) }
            return .object(o)
        }
        return .object([
            "enabled": .bool(enabled),
            "range": .object(["since": .number(since), "until": .number(until)]),
            "ops": .array(ops.map { o in .object(o.s.merging(["op": .string(o.name)]) { $1 }) }),
            "stalls": .object(stall),
            "slowest": .array(Array(slow)),
            "hangs": .array(r.hangs.keys.sorted().map { day in
                let hs = r.hangs[day] ?? []
                let longest = hs.max { ($0.ms, $1.t) < ($1.ms, $0.t) }
                return .object(["day": .string(day), "count": .number(Double(hs.count)),
                                "totalMs": .number(hs.reduce(0) { $0 + $1.ms }), "longestMs": .number(longest?.ms ?? 0),
                                "frames": .array((longest?.frames ?? []).map { .string($0) })])
            }),
            "diagnostics": .object(Dictionary(uniqueKeysWithValues: PerfDiagnostics.diagKinds.map { ($0, .number(Double(r.diags[$0] ?? 0))) })),
            "days": .array(r.days.map { .object(["day": .string($0.day), "bytes": .number(Double($0.bytes))]) }),
            "full": .array(r.full.map { .object(["day": .string($0.day), "since": .number($0.full.since), "dropped": .number(Double($0.full.dropped))]) }),
            "skipped": .number(Double(r.skipped)),
        ])
    }
}

extension ControlRegistry {
    /// #2286: wired in ControlRegistry.standard().
    static func registerPerf(_ r: inout ControlRegistry) {
        r.register(ControlCommand(
            name: "perf.report",
            summary: "The recorded performance diagnostics for a date range (default the last 24 h, at most 14 days): per named operation count and p50/p95/max ms (slowest p95 first), main-thread stalls with counts by event kind and by the slowest operation inside them (stalls under 16 ms are recorded as counts per minute, so p50 or p95 under 16 ms is within 0.5 ms and then named in estimated; long: those of 16 ms or more, exact; short: the others) and the slowest few of those recorded one by one (each with the slowest operation inside it, cpuMs: the main thread's CPU time in it, commitMs: its part in layout and the display commit, and the window counts by class), MetricKit hangs per day (count, totalMs, longestMs and the longest hang's top call-stack frames as binaryName+0xoffset, innermost first), other MetricKit diagnostics counted by kind (crash, cpu, disk, launch), the day files read, and in full each day whose file was full: since, the time of the first record it dropped, and dropped, how many. Numbers, operation, frame and window class names only; enabled tells whether recording is on.",
            args: ["since": ControlArg(type: "number", summary: "epoch seconds; default 24 h before until"),
                   "until": ControlArg(type: "number", summary: "epoch seconds; default now; at most 14 days after since"),
                   "slowest": ControlArg(type: "number", summary: "how many of the slowest stalls to list, 0 to 200, default 20")],
            mutates: false,
            run: { _, _ in throw ControlError("perf.report reads files: send it through the control channel") },
            runAsync: { _, args in try await ControlPerf.report(args) }))
    }
}
