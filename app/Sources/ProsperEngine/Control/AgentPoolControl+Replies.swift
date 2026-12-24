import Foundation
import ProsperAgentPool
import ProsperControl
import ProsperEngineKernel

// #2739: the pool commands' replies, built once over a pool's pane model (moved from PA:AgentPool/AgentPoolControl.swift
// and AgentPoolControlHold.swift, logic unchanged; the app's AgentPoolControl forwards here with its own model).
//
// #1843: the reads pool.status, pool.usage and pool.pin. Labels only: never a token, a Keychain id, the vault path or a
// header value. Built from the pane's own model (rows, proxy state) and store, per call; nothing is kept and nothing is
// written (pin lookups read an expired copy).
//
// #1862: the writes pool.hold and pool.release go through the pane's own `hold` and `release` (the Hold and Release
// buttons), so the store's bench rules are the pane's. Undo puts the account's cooldowns, hold and refusal back as they
// were, so release undoes hold and hold undoes release, only while the account is still as the change left it (#1862
// n171: a later hold, limit or Release is never overwritten). On demand only: no observer, no poll, no proxy call.
extension AgentPoolControlCommands {
    package static let badSession = "session must be 1 to 128 characters of A-Z, a-z, 0-9, - and _"
    package static let badSince = "since must be an epoch in seconds within the last 14 days"
    /// Per-session rows in a usage reply, biggest first.
    package static let sessionsMax = 50
    /// The longest hold: the store's bench cap (AgentPoolCore.maxBench), in hours. A longer ask is refused, never cut short.
    package static let maxHours = Double(AgentPoolCore.maxBench) / 3600
    package static let badHours = "hours must be above 0 and at most \(Int(maxHours))"

    // MARK: pool.status

    @MainActor
    package static func status(_ m: AgentPoolPaneModel) throws -> ControlJSON {
        let now = m.clock()
        let st = m.store.snapshot
        let live = st.liveSessions(now: now)
        let proxy: String
        switch m.service.status {
        case _ where m.proxyBusy: proxy = "busy"
        case .running: proxy = "running"
        case .stopped: proxy = "stopped"
        case .heldByAgentPool, .heldByOther: proxy = "port held"
        case .failed: proxy = "failed"
        }
        // Rows are the pane's (alphabetical, #1838), Refresh-only states included.
        let accounts = m.rows.map { row -> ControlJSON in
            var o = usage(row.label, st, m.store, now: now)
            o["label"] = .string(row.label)
            o["harness"] = .string(st.accounts[row.label]?.harness ?? ClaudeHarness.id)
            o["state"] = .string(row.stateText)
            o["sessions"] = .number(Double(row.sessions))
            if case .held = row.state { o["held"] = .bool(true) } else { o["held"] = .bool(false) }
            if case .limited = row.state { o["benched"] = .bool(true) } else { o["benched"] = .bool(false) }
            return .object(o)
        }
        return .object(["proxy": .string(proxy), "detail": .string(m.proxyText), "port": .number(Double(m.port)),
                        "current": st.current.map { .string($0) } ?? .null,
                        "sessions": .number(Double(live.values.reduce(into: Set<String>()) { $0.formUnion($1) }.count)),
                        "accounts": .array(accounts)])
    }

    /// {"five_hour": {"percent", "resets"}, "seven_day": {...}}: the last sample's whole percent and the window's reset
    /// epoch while it is ahead; null when not seen.
    @MainActor
    package static func usage(_ label: String, _ st: AgentPoolState, _ store: AgentPoolStore, now: Double) -> [String: ControlJSON] {
        let sample = store.usageSample(label)
        var out: [String: ControlJSON] = [:]
        for claim in ["five_hour", "seven_day"] {
            // utils bounds each value to 0...100 (finite), so the product cannot trap.
            let pct = sample?.util[claim].map { ControlJSON.number(Double(Int(($0 * 100).rounded()))) } ?? .null
            let reset = st.accounts[label]?.reset[claim].flatMap { Double($0) > now ? ControlJSON.number(Double($0)) : nil } ?? .null
            out[claim] = .object(["percent": pct, "resets": reset])
        }
        return out
    }

    // MARK: pool.pin

    package static func validSession(_ s: String) -> Bool {
        (1...128).contains(s.unicodeScalars.count) && s.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
        }
    }

    /// The label pinned for "<session>/" (the main agent), else the session's most recently seen agent pin (ties: the
    /// smaller key), with that account's 5h/7d utilization, and every live "<session>/<agent>" pin. {"pinned": false}
    /// when none is live.
    @MainActor
    package static func pin(_ m: AgentPoolPaneModel, _ session: String) throws -> ControlJSON {
        guard validSession(session) else { throw ControlError(badSession) }
        let now = m.clock()
        let st = m.store.snapshot
        var live = st
        live.expirePins(now: now)   // a copy: a lookup never changes the file
        let prefix = session + "/"
        let mine = live.pins.filter { $0.key.hasPrefix(prefix) && st.accounts[$0.value.account] != nil }
        guard !mine.isEmpty else { return .object(["pinned": .bool(false)]) }
        let label = mine[prefix]?.account
            ?? mine.max { ($0.value.seen, $1.key) < ($1.value.seen, $0.key) }?.value.account ?? ""
        var o = usage(label, st, m.store, now: now)
        o["pinned"] = .bool(true)
        o["label"] = .string(label)
        o["harness"] = .string(st.accounts[label]?.harness ?? ClaudeHarness.id)
        o["agents"] = .array(mine.sorted { $0.key < $1.key }.map {
            .object(["agent": .string(String($0.key.dropFirst(prefix.count))), "label": .string($0.value.account),
                     "harness": .string(st.accounts[$0.value.account]?.harness ?? ClaudeHarness.id)])
        })
        return .object(o)
    }

    // MARK: pool.usage

    /// Token totals per account label and per session (short id, the biggest `sessionsMax`) since `since` (default 24 h
    /// ago, at most 14 days). The day files are read and summed off main, bounded by the reader's own caps.
    @MainActor
    package static func usage(_ m: AgentPoolPaneModel, since: Double?) async throws -> ControlJSON {
        let now = m.clock()
        let from = since ?? now - AgentPoolUsageRange.day.seconds
        guard from.isFinite, now.isFinite, from <= now, now - from <= AgentPoolUsageRange.fortnight.seconds else { throw ControlError(badSince) }
        let range: AgentPoolUsageRange = now - from <= AgentPoolUsageRange.day.seconds ? .day
            : now - from <= AgentPoolUsageRange.week.seconds ? .week : .fortnight
        let dir = m.store.usageDirectory
        let labels = AgentPoolUsageStatsModel.labels(m.store.snapshot)
        return await Task.detached {
            AgentPoolControlCommands.usageJSON(AgentPoolUsageReader.readNow(directory: dir, range: range, now: now), since: from, now: now, labels: labels)
        }.value
    }

    /// Pure, off main. A Keychain id no account holds now reads "removed account"; ids never reach the reply.
    package static func usageJSON(_ r: AgentPoolUsageReadResult, since: Double, now: Double, labels: [String: String]) -> ControlJSON {
        let rows = r.rows.filter { $0.t >= since }
        func label(_ id: String) -> String { labels[id] ?? "removed account" }
        func totals(_ t: AgentPoolUsageTotals) -> [String: ControlJSON] {
            ["requests": .number(Double(t.requests)), "input": .number(Double(t.input)), "output": .number(Double(t.output)),
             "cache_read": .number(Double(t.cacheRead)), "cache_write_5m": .number(Double(t.cacheWrite5m)),
             "cache_write_1h": .number(Double(t.cacheWrite1h)), "total": .number(Double(t.total))]
        }
        var byLabel: [String: AgentPoolUsageTotals] = [:]
        // #2042: the harness of each account id as its rows say (the newest row wins); a label shared by ids takes the first id's.
        var harnessOf: [String: String] = [:], byLabelHarness: [String: String] = [:]
        for row in rows { harnessOf[row.acct] = row.harness }
        for (id, t) in AgentPoolUsageStats.tokens(rows, by: .account) {
            var sum = byLabel[label(id), default: AgentPoolUsageTotals()]
            sum.input += t.input; sum.output += t.output; sum.cacheRead += t.cacheRead
            sum.cacheWrite5m += t.cacheWrite5m; sum.cacheWrite1h += t.cacheWrite1h; sum.requests += t.requests
            byLabel[label(id)] = sum
            if byLabelHarness[label(id)] == nil { byLabelHarness[label(id)] = harnessOf[id] ?? ClaudeHarness.id }
        }
        let accounts = byLabel.keys.sorted(by: AgentPoolCore.labelFirst).map { l -> ControlJSON in
            var o = totals(byLabel[l] ?? AgentPoolUsageTotals())
            o["label"] = .string(l)
            o["harness"] = .string(byLabelHarness[l] ?? ClaudeHarness.id)
            return .object(o)
        }
        let top = AgentPoolUsageStats.topSessions(rows, limit: sessionsMax + 1)
        let sessions = top.prefix(sessionsMax).map { s -> ControlJSON in
            var o = totals(s.totals)
            o["session"] = .string(AgentPoolUsageStatsModel.shortSession(s.sess))
            o["accounts"] = .array(Array(Set(s.accounts.map(label))).sorted(by: AgentPoolCore.labelFirst).map { .string($0) })
            return .object(o)
        }
        return .object(["since": .number(since), "until": .number(now), "rows": .number(Double(rows.count)),
                        "skipped": .number(Double(r.skippedTotal)), "truncated": .bool(r.truncated),
                        "more_sessions": .bool(top.count > sessionsMax),
                        "accounts": .array(accounts), "sessions": .array(Array(sessions))])
    }

    // MARK: pool.hold and pool.release

    /// Above 0 and at most the bench cap; NaN and infinity are refused.
    package static func validHours(_ hours: Double) -> Bool { hours.isFinite && hours > 0 && hours <= maxHours }

    /// The account's cooldown state: what hold and release change, and what their undo puts back.
    private struct Bench: Equatable {
        var cooldown: [String: Int]
        var held: Int?
        var refused: Int?
        init(_ a: AgentPoolState.Account) { (cooldown, held, refused) = (a.cooldown, a.held, a.refused) }
    }

    /// The account named `label` (exact, trimmed) in `m`; the store must be readable (the pane refuses account changes
    /// then too).
    @MainActor
    private static func target(_ m: AgentPoolPaneModel, _ label: String) throws -> (String, Bench) {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { throw ControlError("argument 'label' is empty") }
        if let why = m.storeProblem { throw ControlError(why) }
        guard let a = m.store.snapshot.accounts[label] else {
            throw ControlError("no pool account named \(OutsideText.shown(label, max: 64)) (pool.status lists them)")
        }
        return (label, Bench(a))
    }

    /// Puts `b` back while the account is still `after` (what the change left); removed or changed since: nothing.
    @MainActor
    private static func undo(_ m: AgentPoolPaneModel, _ label: String, _ b: Bench, after: Bench?) -> @MainActor () -> Void {
        { [weak m] in
            guard let m else { return ControlChange.undoRefused() }
            let back = m.store.mutate { st -> Bool in
                guard let a = st.accounts[label], Bench(a) == after else { return false }
                st.accounts[label]?.cooldown = b.cooldown
                st.accounts[label]?.held = b.held
                st.accounts[label]?.refused = b.refused
                return true
            }
            if !back { ControlChange.undoRefused() }
            m.objectWillChange.send()
        }
    }

    /// Hold the account out of rotation for `hours` (the Hold buttons).
    @MainActor
    package static func hold(_ m: AgentPoolPaneModel, label: String, hours: Double) throws -> ControlChange {
        guard validHours(hours) else { throw ControlError(badHours) }
        let (label, before) = try target(m, label)
        m.hold(label, hours: hours)
        guard let a = m.store.snapshot.accounts[label], let held = a.held, held != before.held else {
            throw ControlError("the hold was not applied")
        }
        // n171: what the store applied (a longer limit already on the account wins), not what was asked.
        let applied = String(format: "%.1f", (Double(held) - m.clock()) / 3600)
        return ControlChange(summary: "hold \(OutsideText.shown(label, max: 64)) for \(applied) h", result: .string(label),
                             verb: "held a pool account", undo: undo(m, label, before, after: Bench(a)))
    }

    /// Release the account: every cooldown, a hold and a token refusal go (the Release button).
    @MainActor
    package static func release(_ m: AgentPoolPaneModel, label: String) throws -> ControlChange {
        let (label, before) = try target(m, label)
        let now = m.clock()
        guard before.refused != nil || before.held.map({ Double($0) > now }) == true
                || before.cooldown.values.contains(where: { Double($0) > now }) else {
            throw ControlError("\(OutsideText.shown(label, max: 64)) has no hold or limit to release")
        }
        m.release(label)
        let after = m.store.snapshot.accounts[label].map(Bench.init)
        return ControlChange(summary: "release \(OutsideText.shown(label, max: 64))", result: .string(label),
                             verb: "released a pool account", undo: undo(m, label, before, after: after))
    }
}
