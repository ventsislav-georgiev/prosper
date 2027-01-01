import Foundation
import ProsperAgentPool
import ProsperDCH

// #2904: what the agents map draws from the pool, as plain values without a pool type in them (AgentPoolGuardTests keeps
// those in this folder). The map's model (AgentWindow/AgentMapModel.swift) reads it through AgentMapPool: it makes one
// AgentMapUseSource when the map opens, asks it at most every 10 s while the map is on show, and closes it with the map;
// it asks for the levels at the same moments.

/// One session on the map.
struct AgentMapSession: Equatable, Sendable {
    var id: String
    /// The kind of agent, as the pool names it ("claude", "codex").
    var harness: String
    /// The caller knows that it goes through the pool; the pool's own memory and record are asked either way.
    var isPooled = false
    /// #3227: what dch says it used; nil: dch does not say. Its counts are weighed in ProsperAgentPool and never read here.
    var usage: DchListRow.Usage? = nil
}

enum AgentMapUse: Equatable, Sendable {
    /// The pool does not know the session, and dch does not say what it used. Never drawn as 0.
    case notKnown
    /// Known, and no use in the last 24 hours.
    case noUseToday
    /// Its part of the use of all the sessions asked about, over 0 and up to 1.
    case share(Double)
}

struct AgentMapUseAnswer: Equatable, Sendable {
    /// One value for every session asked about.
    var use: [String: AgentMapUse]
    /// When it was read.
    var at: Double
    /// The newest read failed; this is the one before.
    var isOld: Bool
    /// #3225: the sessions counted by the pool's files, so by conversation: /clear begins a new one. dch's count goes on over it.
    var byConversation: Set<String> = []
}

/// The week of one kind of agent.
struct AgentMapLevel: Equatable, Sendable {
    var harness: String
    var title: String
    /// The mean free part (0 to 1) over the accounts that are known (a fresh sample, or benched for the week); nil when none is.
    var free: Double?
    var known: Int
    var accounts: Int
    /// Seconds since the oldest sample in `free`; nil when no sample is in it.
    var age: Double?
}

/// The use per session for as long as one map is open. No timer: it reads when asked, off main. `close()`, or letting go
/// of it, stops a read under way.
final class AgentMapUseSource: Sendable {
    private let store: AgentPoolStore
    private let reader: AgentPoolSessionUse

    init(store: AgentPoolStore) {
        self.store = store
        reader = AgentPoolSessionUse(directory: store.usageDirectory)
    }

    /// nil: closed, or no read has worked yet, so no session's use is known.
    func read(_ sessions: [AgentMapSession], now: Double) -> Task<AgentMapUseAnswer?, Never> {
        let pinned = Self.pinned(store.snapshot)
        let reading = reader.read(now: now)
        return Task.detached {
            await reading.value.map {
                AgentMapUseAnswer(use: Self.use(sessions, reading: $0, pinned: pinned), at: $0.at, isOld: $0.isOld,
                                  byConversation: Self.pooled(sessions, reading: $0, pinned: pinned))
            }
        }
    }

    func close() { reader.close() }

    /// The Claude sessions the pool follows right now ("<session id>/<agent id>" -> account).
    static func pinned(_ state: AgentPoolState) -> Set<String> {
        Set(state.pins.filter { state.accounts[$0.value.account]?.harness == ClaudeHarness.id }.map { String($0.key.prefix { $0 != "/" }) })
    }

    /// The sessions the pool knows.
    static func pooled(_ sessions: [AgentMapSession], reading: AgentPoolSessionUseReading, pinned: Set<String>) -> Set<String> {
        Set(sessions.filter {
            $0.harness == ClaudeHarness.id && !$0.id.isEmpty && ($0.isPooled || pinned.contains($0.id) || reading.seen.contains($0.id))
        }.map(\.id))
    }

    /// #3227: every session is counted once, by one source: a Claude session the pool knows (seen in its files, pinned, or
    /// told by the caller) by the pool's files, whatever dch says and also when they hold no use; every other one by dch. A
    /// Codex session is always dch's: the pool's rows name none. `reading` nil: the pool is off, so it knows nobody.
    static func use(_ sessions: [AgentMapSession], reading: AgentPoolSessionUseReading?, pinned: Set<String>) -> [String: AgentMapUse] {
        let pooled = reading.map { Self.pooled(sessions, reading: $0, pinned: pinned) } ?? []
        var outside: [String: Double] = [:]
        // An id given twice counts once, by the first that says anything.
        for s in sessions where !pooled.contains(s.id) && outside[s.id] == nil {
            outside[s.id] = s.usage.flatMap(AgentPoolSessionUseReading.weight)
        }
        let shares = (reading ?? .nothing).shares(among: Array(pooled), outside: outside)
        var out: [String: AgentMapUse] = [:]
        for s in sessions {
            let known = pooled.contains(s.id) || outside[s.id] != nil
            out[s.id] = shares[s.id].map(AgentMapUse.share) ?? (known ? .noUseToday : .notKnown)
        }
        return out
    }
}

extension AgentPoolRuntime {
    func mapUse() -> AgentMapUseSource { AgentMapUseSource(store: store) }

    /// #2912: what the map's model needs of this pool; nil while the pool is off.
    func mapPool() -> AgentMapPool? {
        guard lifecycle.live else { return nil }
        return AgentMapPool(open: { AgentMapReader(self.mapUse()) }, levels: { self.mapLevels(now: $0) },
                            limits: { self.mapLimits($0, now: $1) }, pace: { await self.planPace(now: $0) })
    }

    /// #3225: what the plan usage line's popover shows, of one kind of agent; nil: it has no account. Memory only.
    func mapLimits(_ harness: String, now: Double) -> AgentPlanLimits? {
        planLimits(now: now).group(harness).map { AgentPlanLimits(groups: [$0]) }
    }

    /// The weekly level per kind of agent that has accounts, in the popover's order. Memory only. Unlike the pooled figure
    /// (AgentPoolCore.headroom, where an account without a fresh sample adds a whole free one) such an account is left
    /// out of the mean and shows as `known` below `accounts`; so is one whose token was rejected (#2912: it is out of
    /// routing, whatever its week says). One that is benched for the week is known: 0 free, no age.
    func mapLevels(now: Double) -> [AgentMapLevel] {
        let state = store.snapshot, samples = store.usageSamples()
        return Self.planHarnesses.compactMap { h in
            let labels = state.order.filter { state.accounts[$0]?.harness == h.id }
            guard !labels.isEmpty else { return nil }
            let fresh = labels.compactMap { label -> (free: Double, at: Double?)? in
                guard state.accounts[label]?.refused == nil else { return nil }
                // Refused for the week: used up, whatever the sample says. A bench on another claim says nothing about the week.
                if Double(state.accounts[label]?.cooldown["seven_day"] ?? 0) > now { return (0, nil) }
                guard let s = samples[label], let reset = state.accounts[label]?.reset,
                      let week = PoolPlanWindow.fresh("seven_day", util: s.util, at: s.at, reset: reset, now: now) else { return nil }
                return (max(0, 1 - week.value), s.at)
            }
            return AgentMapLevel(harness: h.id, title: Self.planTitles[h.id] ?? h.id,
                                 free: fresh.isEmpty ? nil : fresh.reduce(0) { $0 + $1.free } / Double(fresh.count),
                                 known: fresh.count, accounts: labels.count, age: fresh.compactMap(\.at).min().map { max(0, now - $0) })
        }
    }
}

extension AgentMapPool {
    /// #2912: the app's own pool, asked anew at each read; nil while it is off (and always under XCTest, which builds none).
    @MainActor static func current() -> AgentMapPool? { AgentPoolRuntime.shared?.mapPool() }
}
