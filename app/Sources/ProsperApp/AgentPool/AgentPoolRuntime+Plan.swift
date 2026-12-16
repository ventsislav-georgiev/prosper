import Foundation
import ProsperAgentPool

/// #2644: the Agent Island's plan reads of the pool (AgentPlanUsage and AgentPlanLimits are island types), kept in the app
/// beside the island while the runtime they read moved to ProsperAgentPool. Moved verbatim from AgentPoolRuntime.swift.
extension AgentPoolRuntime {
    /// #1537: the Agent Island's plan usage line: the current account's last usage sample (relayed replies or a
    /// Refresh) and its reset stamps, as a plain island value. nil without a current account or a sample.
    /// #2011: `harness`'s current account (the focused session's harness; the island passes claude when unknown).
    func planUsage(now: Double, harness: String = ClaudeHarness.id) -> AgentPlanUsage? {
        let st = store.snapshot
        guard let label = st.currents[harness], let account = st.accounts[label], account.harness == harness,
              let sample = store.usageSample(label),
              var u = AgentPlanUsage(util: sample.util, at: sample.at, reset: account.reset, now: now) else { return nil }
        u.plan = Self.planTitles[harness] ?? harness
        // #2203: the pooled free figures (planLimits' pool cells: AgentPoolCore.headroom over the same LiveAccounts) and each
        // account, from the same memory the tick already reads: one pass over the harness's accounts, no file, no network.
        var live: [AgentPoolCore.LiveAccount] = []
        for l in st.order {
            guard let acct = st.accounts[l], acct.harness == harness else { continue }
            let s = l == label ? sample : store.usageSample(l)
            live.append(.init(util: s?.util ?? [:], reset: acct.reset, spent: acct.cooldown, at: s?.at ?? now))
            u.accounts.append(.init(label: l, isCurrent: l == label, util: s?.util ?? [:], at: s?.at, reset: acct.reset,
                                    cooldown: acct.cooldown, claims: Self.lineClaims, now: now, harness: harness))
        }
        u.accounts = AgentPlanLimits.sorted(u.accounts)
        u.sessionPool = AgentPoolCore.headroom(live, claim: "five_hour", at: now)
        u.weekPool = AgentPoolCore.headroom(live, claim: "seven_day", at: now)
        return u
    }

    /// #2203: the line's two windows, in its words, for the help's account rows.
    static let lineClaims: [(claim: String, name: String)] = [("five_hour", "5h"), ("seven_day", "week")]

    /// #2011: the island's harnesses in group order, with their titles.
    static let planHarnesses: [any PoolHarness] = [ClaudeHarness(), AgentPoolCodexHarness()]
    static let planTitles = [ClaudeHarness.id: "Claude", AgentPoolCodexHarness.id: "Codex"]

    /// #2011: a claim's popover word in `harness`'s display (Codex: "5h", "week", "<n>d" as its pane says).
    nonisolated static func claimName(_ claim: String, harness: any PoolHarness) -> String {
        harness.id == AgentPoolCodexHarness.id ? AgentPoolCodexHarness.displayName(claim) : harness.display[claim] ?? claim
    }

    /// #1898: the island's limits popover (read only): every account's limits under the line's stale rule, its earliest
    /// cooldown in force and its sample's age, plus the pool's free share over those same fresh values in the pane's words.
    /// Memory only (the snapshot and the samples): no file, no network.
    /// #2011: one group per harness that has accounts (one pass over the snapshot), each with its own display and current.
    func planLimits(now: Double) -> AgentPlanLimits {
        let st = store.snapshot
        var live: [String: [AgentPoolCore.LiveAccount]] = [:]
        var accounts: [String: [AgentPlanLimits.Account]] = [:]
        for label in st.order {
            guard let acct = st.accounts[label],
                  let h = Self.planHarnesses.first(where: { $0.id == acct.harness }) else { continue }   // an unknown harness: not drawn
            let sample = store.usageSample(label)
            let extra = (sample?.util.keys).map { $0.filter { !h.displayOrder.contains($0) }.sorted() } ?? []
            accounts[h.id, default: []].append(.init(label: label, isCurrent: st.currents[h.id] == label, util: sample?.util ?? [:],
                                                     at: sample?.at, reset: acct.reset, cooldown: acct.cooldown,
                                                     claims: (h.displayOrder + extra).map { ($0, Self.claimName($0, harness: h)) },
                                                     now: now, harness: h.id))
            // #1907: the whole sample and its epoch; headroom applies the stale rule itself (a stale claim has rolled over).
            live[h.id, default: []].append(.init(util: sample?.util ?? [:], reset: acct.reset, spent: acct.cooldown, at: sample?.at ?? now))
        }
        return AgentPlanLimits(groups: Self.planHarnesses.compactMap { h in
            guard let list = accounts[h.id] else { return nil }
            // poolText names a cell by Claude's display; a cell carrying the harness's own word reads the same for Claude.
            let cells = AgentPoolCore.poolCells(live[h.id] ?? [], now: now).map { var c = $0; c.claim = Self.claimName(c.claim, harness: h); return c }
            return .init(harness: h.id, title: Self.planTitles[h.id] ?? h.id, pool: AgentPoolPaneModel.poolText(cells, timeZone: model.timeZone),
                         accounts: list)
        })
    }

    /// #1899: the last hour's usage record samples per account label and claim, for the popover's pace. The day files are read
    /// and decoded off main (the reader's own caps); only the directory and the id -> label map are read here.
    func planPace(now: Double) async -> [String: [String: [AgentPlanLimits.PaceSample]]] {
        let dir = store.usageDirectory
        let labels = AgentPoolUsageStatsModel.labels(store.snapshot)
        return await Task.detached { Self.paceSamples(AgentPoolUsageReader.readNow(directory: dir, range: .hour, now: now).rows, labels: labels) }.value
    }

    /// Pure: rows of accounts still in the pool, every claim with both a use and a reset.
    nonisolated static func paceSamples(_ rows: [AgentPoolUsageEntry], labels: [String: String]) -> [String: [String: [AgentPlanLimits.PaceSample]]] {
        var out: [String: [String: [AgentPlanLimits.PaceSample]]] = [:]
        for row in rows {
            guard let label = labels[row.acct] else { continue }
            for (claim, c) in row.lim {
                guard let u = c.u, let r = c.r else { continue }
                out[label, default: [:]][claim, default: []].append(.init(t: row.t, u: u, r: r))
            }
        }
        return out
    }
}
