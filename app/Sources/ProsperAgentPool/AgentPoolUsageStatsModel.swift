import Combine
import Foundation
import ProsperEngineKernel

/// #1484 (#1183 R3, spec 3.6): the "Usage history" card of the account pool pane: five charts over the usage record.
/// Reads only when the card first appears, when the range changes and on Refresh (no live polling). The read and the
/// five aggregations run off main; the model publishes the shaped result on main. Every outside string drawn (labels,
/// models, sessions, agents) goes through OutsideText.shown; a session id is never shown whole; no price anywhere.
@MainActor
package final class AgentPoolUsageStatsModel: ObservableObject {
    package typealias Read = @Sendable (_ directory: URL, _ range: AgentPoolUsageRange, _ now: Double) -> AgentPoolUsageReadResult

    package enum Span: String, CaseIterable, Identifiable, Sendable {
        case day = "24 h", week = "7 d", fortnight = "14 d"
        package var id: String { rawValue }
        package var range: AgentPoolUsageRange {
            switch self {
            case .day: return .day
            case .week: return .week
            case .fortnight: return .fortnight
            }
        }
    }

    package enum Grouping: String, CaseIterable, Identifiable, Sendable {
        case account = "Account", model = "Model", session = "Session", harness = "Harness"
        package var id: String { rawValue }
    }

    /// The five token kinds, in the order of every `kinds` array below.
    /// Marks per chart stay bounded (Swift Charts draws every mark on main): a line is thinned to `pointsMax` buckets (fewer
    /// when there are many lines, so a chart stays near `marksMax` points), hit rate keeps `sessionsMax` sessions, bars
    /// `barsMax` plus "other", utilisation `seriesMax` lines plus "other", time to finish `finishModelsMax` models plus
    /// "other" (two series each; one point per UTC day of the range).
    package nonisolated static let pointsMax = 300, marksMax = 900, sessionsMax = 10, barsMax = 20, seriesMax = 24, finishModelsMax = 11
    /// The model key the left-out models are folded under (never a real model id; sorts after them).
    package nonisolated static let otherModel = "\u{10FFFF}other"

    package nonisolated static let kinds = ["Input", "Cache write 5 min", "Cache write 1 h", "Cache read", "Output (incl. thinking)"]

    package struct Line: Equatable, Sendable {
        package var name: String
        package var points: [AgentPoolUsageStats.Point]
        /// Resets (utilisation) or moves to another account (cache hit rate).
        package var markers: [Double]
    }

    package struct Bar: Equatable, Sendable {
        package var name: String
        package var kinds: [Int]
        package var total: Int
    }

    package struct Finish: Equatable, Sendable {
        package var model: String
        package var day: String
        package var median: Double
        package var p90: Double
        package var count: Int
    }

    package struct Shown: Equatable, Sendable {
        package var rows = 0
        package var skipped = 0
        /// The read's own marks: the row cap was reached, and day files that could not be read.
        package var truncated = false
        package var filesNotRead = 0
        /// Sessions left out of the hit-rate chart (only the busiest few are drawn).
        package var moreSessions = 0
        /// Percent.
        package var utilization: [Line] = []
        package var tokens: [Grouping: [Bar]] = [:]
        /// Percent.
        package var cache: [Line] = []
        package var finish: [Finish] = []

        package static let titles = ["Utilisation per account", "Tokens by kind", "Cache hit rate per session",
                             "Time to finish per model"]

        /// VoiceOver: each chart's label (its title) and a value that says what it shows.
        /// #2042: the Harness grouping is offered only when the rows hold more than one harness.
        package var hasHarnessSplit: Bool { tokens[.harness] != nil }

        package func charts(_ grouping: Grouping) -> [(title: String, summary: String)] {
            let pct = { (v: Double) in String(format: "%.0f%%", v) }
            let util = utilization.map { l in
                "\(l.name): latest \(pct(l.points.last?.value ?? 0)), peak \(pct(l.points.map(\.value).max() ?? 0)), "
                    + Self.count(l.markers.count, "reset")
            }
            let bars = (tokens[grouping] ?? []).map { "\($0.name): \(Self.count($0.total, "token"))" }
            var cacheText = cache.map { "\($0.name): latest \(pct($0.points.last?.value ?? 0)), \(Self.count($0.markers.count, "move"))" }
            if moreSessions > 0 && !cacheText.isEmpty { cacheText.append("and \(moreSessions) more") }
            let finishText = finish.map {
                "\($0.model) on \($0.day): median \(Self.seconds($0.median)), 90th percentile \(Self.seconds($0.p90)), "
                    + Self.count($0.count, "request")
            }
            let parts = [util, bars, cacheText, finishText]
            return zip(Self.titles, parts).map { (title: $0, summary: $1.isEmpty ? "Nothing in this range." : $1.joined(separator: "; ")) }
        }

        package static func count(_ n: Int, _ word: String) -> String { n == 1 ? "1 \(word)" : "\(n) \(word)s" }
        package static func seconds(_ ms: Double) -> String { String(format: "%.1f s", ms / 1000) }
    }

    package let directory: URL
    package let clock: @Sendable () -> Double
    /// Keychain id -> today's label, asked at each read (spec 3.3: the record holds the id, never the label).
    package let labels: @MainActor () -> [String: String]
    package let read: Read

    @Published package private(set) var span: Span = .day
    @Published package var grouping: Grouping = .account
    /// nil until the first read lands.
    @Published package private(set) var shown: Shown?
    @Published package private(set) var loading = false
    private var generation = 0

    package nonisolated static let liveRead: Read = { AgentPoolUsageReader.readNow(directory: $0, range: $1, now: $2) }

    package init(directory: URL, clock: @escaping @Sendable () -> Double, labels: @escaping @MainActor () -> [String: String],
         read: @escaping Read = AgentPoolUsageStatsModel.liveRead) {
        self.directory = directory
        self.clock = clock
        self.labels = labels
        self.read = read
    }

    /// Keychain id -> label from the pool's state.
    package nonisolated static func labels(_ state: AgentPoolState) -> [String: String] {
        Dictionary(state.accounts.map { ($0.value.id, $0.key) }, uniquingKeysWith: { min($0, $1) })
    }

    package func appeared() {
        if shown == nil && !loading { reload() }
    }

    @discardableResult
    package func select(_ span: Span) -> Task<Void, Never>? {
        guard span != self.span else { return nil }
        self.span = span
        return reload()
    }

    /// A later read wins: an earlier one that lands after it is dropped.
    @discardableResult
    package func reload() -> Task<Void, Never> {
        generation += 1
        let g = generation, dir = directory, range = span.range, now = clock(), names = labels(), read = read
        loading = true
        return Task { [weak self] in
            // Spec 3.5: the read and the aggregations off main; only the shaped result is published here.
            let s = await Task.detached { AgentPoolUsageStatsModel.shape(read(dir, range, now), labels: names) }.value
            guard let self, g == self.generation else { return }
            self.shown = s
            if grouping == .harness && !s.hasHarnessSplit { grouping = .account }   // the split went away
            self.loading = false
        }
    }

    // MARK: shaping (pure, off main)

    package nonisolated static func shape(_ r: AgentPoolUsageReadResult, labels: [String: String]) -> Shown {
        let rows = r.rows
        let accts = names(Set(rows.map(\.acct))) { id in labels[id].map { OutsideText.shown($0, max: 40) } ?? "removed account" }
        let sessions = names(Set(rows.compactMap(\.sess)), shortSession)
        let models = names(Set(rows.map(\.model))) { OutsideText.shown($0, max: 64) }
        // #2042: "claude" and "codex" by name; an unknown id is shown as itself.
        let harnesses = names(Set(rows.map(\.harness))) { id in
            id == ClaudeHarness.id ? "Claude" : id == AgentPoolCodexHarness.id ? "Codex" : OutsideText.shown(id, max: 64)
        }
        func kinds(_ t: AgentPoolUsageTotals) -> [Int] { [t.input, t.cacheWrite5m, t.cacheWrite1h, t.cacheRead, t.output] }
        func percent(_ p: [AgentPoolUsageStats.Point]) -> [AgentPoolUsageStats.Point] { p.map { .init(t: $0.t, value: $0.value * 100) } }

        var s = Shown(rows: rows.count, skipped: r.skippedTotal, truncated: r.truncated, filesNotRead: r.filesNotRead)
        // The busiest `seriesMax` lines (most points), kept in the reader's order; the rest are one "other" line of their peaks.
        let util = AgentPoolUsageStats.utilization(rows)
        let lineKeep = Set(util.indices.sorted { (util[$1].points.count, $0) < (util[$0].points.count, $1) }.prefix(seriesMax))
        let cap = lineCap(min(util.count, seriesMax + 1))
        s.utilization = util.indices.filter(lineKeep.contains).map { i in
            let u = util[i]
            let (p, m) = thin(percent(u.points), u.resets.map(\.t), cap: cap, mean: false)
            return Line(name: "\(accts[u.acct] ?? "") \u{00B7} \(u.window == "five_hour" ? "5 h" : "7 d")", points: p, markers: m)
        }
        let rest = util.indices.filter { !lineKeep.contains($0) }.map { util[$0] }
        if !rest.isEmpty {
            let (p, m) = thin(percent(rest.flatMap(\.points).sorted { $0.t < $1.t }), rest.flatMap { $0.resets.map(\.t) }.sorted(),
                              cap: cap, mean: false)
            s.utilization.append(Line(name: "other (\(rest.count))", points: p, markers: m))
        }
        for (g, group, map) in [(Grouping.account, AgentPoolUsageGroup.account, accts), (Grouping.model, AgentPoolUsageGroup.model, models),
                                    (Grouping.session, AgentPoolUsageGroup.session, sessions),
                                    (Grouping.harness, AgentPoolUsageGroup.harness, harnesses)] {
            // #2042: the Harness bars exist only when the rows hold more than one harness.
            if g == .harness && Set(rows.lazy.map(\.harness)).count < 2 { continue }
            s.tokens[g] = capBars(AgentPoolUsageStats.tokens(rows, by: group).map { Bar(name: map[$0.key] ?? "", kinds: kinds($0.totals), total: $0.totals.total) })
        }
        let hits = AgentPoolUsageStats.cacheHitRate(rows)
        let busiest = Set(hits.sorted { ($1.points.count, $0.sess) < ($0.points.count, $1.sess) }.prefix(sessionsMax).map(\.sess))
        let kept = hits.filter { busiest.contains($0.sess) }
        s.moreSessions = hits.count - kept.count
        s.cache = kept.map { c in
            let (p, m) = thin(c.points.map { .init(t: $0.t, value: $0.rate * 100) }, c.points.filter(\.moved).map(\.t),
                              cap: lineCap(kept.count), mean: true)
            return Line(name: sessions[c.sess] ?? "", points: p, markers: m)
        }
        // The `finishModelsMax` models with most finished requests; the others' rows are timed together as "other".
        var fin = AgentPoolUsageStats.finishTimes(rows)
        let use = Dictionary(fin.map { ($0.model, $0.count) }, uniquingKeysWith: +)
        if use.count > finishModelsMax {
            let keep = Set(use.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(finishModelsMax).map(\.key))
            var folded = rows
            for i in folded.indices where !keep.contains(folded[i].model) { folded[i].model = otherModel }
            fin = AgentPoolUsageStats.finishTimes(folded)
        }
        s.finish = fin.map {
            Finish(model: $0.model == otherModel ? "other (\(use.count - finishModelsMax))" : models[$0.model] ?? "", day: $0.day,
                   median: $0.median, p90: $0.p90, count: $0.count)
        }
        return s
    }

    package nonisolated static func lineCap(_ lines: Int) -> Int { max(10, min(pointsMax, marksMax / max(1, lines))) }

    /// A line of oldest-first points cut to at most `cap` time buckets (the largest value, or the mean, in each), and its
    /// markers to one per bucket. Fewer points than `cap`: unchanged.
    package nonisolated static func thin(_ p: [AgentPoolUsageStats.Point], _ markers: [Double], cap: Int, mean: Bool) -> ([AgentPoolUsageStats.Point], [Double]) {
        guard p.count > cap, let lo = p.first?.t, let hi = p.last?.t else { return (p, markers) }
        let width = (hi - lo) / Double(cap)
        func slot(_ t: Double) -> Int {
            let x = width > 0 ? (t - lo) / width : 0
            return x.isFinite ? Int(min(Double(cap - 1), max(0, x))) : 0
        }
        var groups: [Int: (t: Double, sum: Double, n: Double, top: Double)] = [:]
        for q in p {
            let k = slot(q.t)
            let g = groups[k] ?? (q.t, 0, 0, -Double.infinity)
            groups[k] = (g.t, g.sum + q.value, g.n + 1, max(g.top, q.value))
        }
        var seen = Set<Int>()
        return (groups.keys.sorted().compactMap { k in groups[k].map { AgentPoolUsageStats.Point(t: $0.t, value: mean ? $0.sum / $0.n : $0.top) } },
                markers.filter { seen.insert(slot($0)).inserted })
    }

    /// At most `barsMax` bars (the biggest, kept in their order) and one "other" with the rest summed.
    package nonisolated static func capBars(_ bars: [Bar]) -> [Bar] {
        guard bars.count > barsMax else { return bars }
        let top = Set(bars.sorted { ($1.total, $0.name) < ($0.total, $1.name) }.prefix(barsMax).map(\.name))
        var kinds = [0, 0, 0, 0, 0]
        let rest = bars.filter { !top.contains($0.name) }
        for b in rest { for (i, k) in b.kinds.enumerated() where i < kinds.count { kinds[i] += k } }
        return bars.filter { top.contains($0.name) } + [Bar(name: "other (\(rest.count))", kinds: kinds, total: kinds.reduce(0, +))]
    }

    /// Spec 3.6: never the whole id, anywhere: at most its first 8 characters and always fewer than it has, then an ellipsis.
    package nonisolated static func shortSession(_ id: String) -> String {
        let s = OutsideText.shown(id, max: Int.max)
        return String(s.prefix(min(8, max(0, s.count - 1)))) + "\u{2026}"
    }

    /// One display name per key, never two alike (two removed accounts, two sessions cut to the same start): a repeat
    /// gets " (2)", " (3)", in key order.
    package nonisolated static func names(_ keys: Set<String>, _ shown: (String) -> String) -> [String: String] {
        var out: [String: String] = [:], used: Set<String> = []
        for k in keys.sorted() {
            let base = shown(k)
            var name = base, n = 1
            while used.contains(name) { n += 1; name = "\(base) (\(n))" }
            used.insert(name)
            out[k] = name
        }
        return out
    }
}
