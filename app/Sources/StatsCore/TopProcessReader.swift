// The programs that use most CPU and energy, for the Stats popup.
//
// macOS tells a program without root the numbers of its own user's processes only (proc_pid_rusage). It does tell what
// each of its groups ("coalitions", CoalitionReader) has used, root's too, and to which group a process belongs. So
//   - a process that tells its numbers has its own, as ProcSampler just read them;
//   - of a group with processes that do not, the rest stands for them: the group's use less that of the others in it.
//     Nearly each of root's programs is alone in its group; where several are, the one with the lowest pid stands for all.
// #3239: until then /usr/bin/top was started once a second. launchd is not listed any more: it shares its group with the
// kernel, whose use would be shown as launchd's. (The kernel itself, pid 0, never was.)
//
// Each number is the use between two readings, about a second apart, so the first reading after an opening gives none. The
// calls are made on a queue of their own: one that hangs keeps that queue, and the poller goes on.
//
// ENERGY IMPACT. Activity Monitor's "Energy" number is not %CPU: it is a weighted score (the weights live in
// /usr/share/pmenergy/Mac-<board>.plist). The two terms that dominate and can be read for each process are:
//     energy = 100·(kcpu_time·cpu_fraction + kcpu_wakeups·idle_wakeups_per_sec)
// with the standard weights kcpu_time = 1, kcpu_wakeups = 0.0002 (so the displayed value is cpu% + 0.02·wakeups/s).
// ponytail: GPU/disk/network weights from the plist are ~0, so they are skipped. Wire the plist only if a model needs the
// GPU term.

import Foundation

/// The kernel's answers about groups and names.
struct TopProcessSource: Sendable {
    var now: @Sendable () -> Double
    /// The group of a process; told of the programs of all users.
    var group: @Sendable (Int32) -> UInt64?
    var usage: @Sendable (UInt64) -> CoalitionUsage?
    /// Of a process that told its numbers, and of one that did not.
    var ownName: @Sendable (Int32) -> String
    var otherName: @Sendable (Int32) -> String?
    var starts: StartReader

    static let live = TopProcessSource(
        now: NetworkReader.monotonicSeconds, group: LiveProcessFacts.coalition,
        usage: { LiveCoalitions().usage($0).value }, ownName: ProcSampler.name,
        otherName: { pid in
            // proc_name says nothing of another user's process. The list call does, and the path completes a cut name.
            (try? ProcessDetailSource.record(pid).get()).map {
                ProcessTable.name(short: $0.shortName, path: ProcessSource.livePath(pid))
            }
        }, starts: .live)
}

public final class TopProcessReader {
    /// Readings closer to each other are not compared, the rows shown last stay. After a longer pause (the popup was
    /// closed) the mean of that pause is not what a program uses now.
    static let shortestSpan = 0.4, longestSpan = 5.0

    // Standard Activity Monitor energy weights (default.plist; identical across the
    // per-model plists for these two terms). Displayed value = 100 × rate.
    static let kCPU = 1.0
    static let kWakeups = 0.0002

    private struct Group { let usage: CoalitionUsage, time: Double }
    private struct Used { var cpu = 0.0, wakeups = 0.0 }      // cores, and wakeups per second
    private struct Row { let pid: Int32, group: UInt64?, cpu: Double, energy: Double }

    private let queue = DispatchQueue(label: "com.prosper.stats.top", qos: .utility)
    private let lock = NSLock()
    private var cached: [ProcInfo] = []
    private var running = false
    private let source: TopProcessSource
    /// Fired (on the reader's queue) the moment a fresh non-empty result is cached,
    /// so the poller can deliver it immediately instead of waiting for its next tick.
    public var onUpdate: (() -> Void)?

    // Of the reading before; touched on `queue` only. Each holds no more than that reading had.
    private var before: ProcReading?
    private var groups: [UInt64: Group] = [:]
    /// The groups of the processes that tell their numbers. A process never leaves its group.
    private var homes: [Int32: (started: UInt64, group: UInt64)] = [:]

    public convenience init() { self.init(source: .live) }

    init(source: TopProcessSource) { self.source = source }

    public func latest() -> [ProcInfo] { lock.withLock { cached } }

    /// Kick a refresh unless one is already running. Returns immediately.
    public func refresh(_ reading: ProcReading, limit: Int = 5) {
        let go: Bool = lock.withLock { if running { return false }; running = true; return true }
        guard go else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let rows = self.rows(reading, limit: limit)
            self.lock.withLock {
                if !rows.isEmpty { self.cached = rows }
                self.running = false
            }
            if !rows.isEmpty { self.onUpdate?() }
        }
    }

    /// The first `limit` by CPU and the first `limit` by energy, sorted by CPU. Empty: nothing to compare with yet.
    func rows(_ now: ProcReading, limit: Int) -> [ProcInfo] {
        let span = before.map { now.time - $0.time }
        if let span, (0..<Self.shortestSpan).contains(span) { return [] }

        var silent: [UInt64: Int32] = [:]       // group: the lowest pid in it that does not tell its numbers
        for pid in now.silent {
            guard let group = source.group(pid) else { continue }
            silent[group] = min(pid, silent[group] ?? pid)
        }
        var homes: [Int32: (started: UInt64, group: UInt64)] = [:]
        homes.reserveCapacity(now.own.count)
        for (pid, own) in now.own {
            if let known = self.homes[pid], known.started == own.started {
                homes[pid] = known
            } else if let group = source.group(pid) {
                homes[pid] = (own.started, group)
            }
        }
        var groups: [UInt64: Group] = [:]
        for id in silent.keys { groups[id] = source.usage(id).map { Group(usage: $0, time: source.now()) } }

        let old = (before, self.groups)
        (before, self.groups, self.homes) = (now, groups, homes)
        guard let last = old.0, let span, span > 0, span <= Self.longestSpan else { return [] }

        var rows: [Row] = [], told: [UInt64: Used] = [:]
        rows.reserveCapacity(now.own.count + silent.count)
        func add(_ pid: Int32, _ group: UInt64?, _ used: Used) {
            rows.append(Row(pid: pid, group: group, cpu: used.cpu,
                            energy: 100 * (Self.kCPU * used.cpu + Self.kWakeups * used.wakeups)))
        }
        for (pid, own) in now.own {
            var from = last.own[pid]
            if from?.started != own.started {
                // Started since: all it has used, it used in this time.
                guard own.started >= last.began else { continue }
                from = ProcReading.Own(started: own.started, cpuTicks: 0, idleWakeups: 0)
            }
            guard let from else { continue }
            let used = Used(cpu: ProcSampler.cpuRate(from: from.cpuTicks, to: own.cpuTicks, seconds: span),
                            wakeups: ProcSampler.byteRate(from: from.idleWakeups, to: own.idleWakeups, seconds: span))
            add(pid, nil, used)
            if let home = homes[pid]?.group, silent[home] != nil {
                told[home, default: Used()].cpu += used.cpu
                told[home, default: Used()].wakeups += used.wakeups
            }
        }
        for (id, pid) in silent where pid > 0 {
            guard let from = old.1[id], let to = groups[id],
                  let cpuBefore = from.usage.cpuTicks, let cpu = to.usage.cpuTicks else { continue }
            let seconds = to.time - from.time, others = told[id] ?? Used()
            let wakeups = ProcSampler.byteRate(from: from.usage.idleWakeups ?? 0, to: to.usage.idleWakeups ?? 0, seconds: seconds)
            add(pid, id, Used(cpu: max(0, ProcSampler.cpuRate(from: cpuBefore, to: cpu, seconds: seconds) - others.cpu),
                              wakeups: max(0, wakeups - others.wakeups)))
        }
        return shown(rows, limit: limit, began: now.began)
    }

    /// Names are asked for these only. Of two that used the same the one with the lower pid is first.
    private func shown(_ rows: [Row], limit: Int, began: UInt64) -> [ProcInfo] {
        var asked: [Int32: ProcInfo?] = [:]
        func first(_ value: (Row) -> Double) -> [ProcInfo] {
            var found: [ProcInfo] = []
            for row in rows.sorted(by: { (value($0), $1.pid) > (value($1), $0.pid) }) {
                guard found.count < limit else { break }
                let info = asked[row.pid] ?? self.info(row, began: began)
                asked[row.pid] = .some(info)
                if let info { found.append(info) }
            }
            return found
        }
        let byCPU = first(\.cpu), listed = Set(byCPU.map(\.pid))
        return byCPU + first(\.energy).filter { !listed.contains($0.pid) }.sorted { $0.cpu > $1.cpu }
    }

    /// nil: it has ended since, and its pid may be another's. The name is asked first, so what is checked after it still
    /// was the same process then: older than the reading, or in the group whose use this is.
    private func info(_ row: Row, began: UInt64) -> ProcInfo? {
        let name: String, identity: ProcessIdentity?
        if let group = row.group {
            guard let other = source.otherName(row.pid), !other.isEmpty, source.group(row.pid) == group else { return nil }
            (name, identity) = (other, source.starts.identity(row.pid, began: began))
        } else {
            name = source.ownName(row.pid)
            identity = source.starts.identity(row.pid, began: began)
            guard identity != nil else { return nil }
        }
        return ProcInfo(pid: row.pid, name: name, cpu: row.cpu, memory: 0, power: row.energy, identity: identity)
    }
}
