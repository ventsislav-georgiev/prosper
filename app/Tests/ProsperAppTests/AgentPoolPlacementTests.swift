import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool

// #1261: a new or moving conversation is placed by the capacity score of ccpool v1.9.0 (ccpool_proxy.py place()
// 150-166, util_now 215-217, capacity 220-226). Pure rows on values (no server, no wait, no clock), plus two store
// rows in the row's tempDir() for the riders R1260-g and R1260-f. Fakes only. Capacities are binary-exact
// (dollars and points in quarters), so every score below is exact.

private let orgA = "Example Org A", orgB = "Example Org B", orgC = "Example Org C"
private let t0: Double = 1_800_000_000
private let later: Double = t0 + 3600
private let opus = "claude-opus-5"

private func id(_ name: String) -> String { "id-example-" + String(name.suffix(1)).lowercased() }

/// A sampled row in the window `later`: `dollars` over `points` (capacity dollars / points), running max `util`.
private func row(cap dollars: Double = 0.25, points: Double = 0.25, util: Double = 0, reset: Double = later) -> AgentPoolCapacityState {
    AgentPoolCapacityState(reset: reset, maxUtilization: util, pendingDollars: 0, dollars: dollars, points: points)
}

/// A pool in `order`; rows, five-hour resets and benches by name; pins "key": account, seen 5 s ago unless given.
private func pool(_ order: [String] = [orgA, orgB, orgC], current: String? = orgA, rows: [String: AgentPoolCapacityState] = [:],
                  resets: [String: Int] = [:], bench: Set<String> = [], pins: [String: String] = [:],
                  seen: [String: Double] = [:]) -> AgentPoolState {
    var accounts: [String: AgentPoolState.Account] = [:]
    for n in order {
        accounts[n] = AgentPoolState.Account(id: id(n), cooldown: bench.contains(n) ? [AgentPoolCore.fiveHour: Int(t0) + 600] : [:],
                                          reset: resets[n].map { [AgentPoolCore.fiveHour: $0] } ?? [:])
    }
    var st = AgentPoolState(current: current, order: order, accounts: accounts,
                         pins: pins.mapValues { AgentPoolState.Pin(account: $0, seen: t0 - 5) })
    for (k, s) in seen { st.pins[k]?.seen = s }
    for (n, r) in rows { st.capacity[id(n)] = r }
    return st
}

private func place(_ st: AgentPoolState, exclude: Set<String> = []) -> String? {
    AgentPoolCore.place(st, model: opus, exclude: exclude, now: t0)
}

private func route(_ st: AgentPoolState, _ key: String?, quota: Bool = false, exclude: Set<String> = [])
    -> (account: String?, state: AgentPoolState, followed: Bool) {
    AgentPoolCore.route(st, key: key, quotaCheck: quota, model: opus, exclude: exclude, now: t0)
}

/// `n` live sessions (one conversation each) pinned to `account`.
private func sessions(_ n: Int, on account: String, from first: Int = 1) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (0..<n).map { ("sess-example-\(first + $0)/", account) })
}

final class AgentPoolPlacementTests: XCTestCase {

    // MARK: The reference's place cases, ported (test_ccpool_proxy.py)

    /// Ports :315-318 "three sessions land on three accounts", "a session's subagent joins it there", "and the
    /// session stays put". No learned numbers: every capacity is 1.0, so the live sessions decide, then the order.
    func testReferenceThreeSessionsLandOnThreeAccounts() {
        var st = pool()
        for (sid, want) in [("sess-example-1/", orgA), ("sess-example-2/", orgB), ("sess-example-3/", orgC)] {
            let r = route(st, sid)
            XCTAssertEqual(r.account, want, sid)
            XCTAssertFalse(r.followed, sid)
            st = r.state
        }
        XCTAssertEqual(st.pins.mapValues(\.account), ["sess-example-1/": orgA, "sess-example-2/": orgB, "sess-example-3/": orgC])
        let sub = route(st, "sess-example-1/agent-example-1")
        XCTAssertEqual(sub.account, orgA, "the subagent joins its session")
        XCTAssertTrue(sub.followed)
        XCTAssertEqual(route(st, "sess-example-1/").account, orgA, "and the session stays put")
        XCTAssertEqual(st.current, orgA, "route never moves current; the reply of a placement does")
    }

    /// Ports :326-333: the session's account runs out (benched); the session moves to the best other, its subagent
    /// follows it there (not a fresh placement), the other sessions stay.
    func testReferenceSpentAccountMovesItsSessionOnly() {
        let st = pool(bench: [orgA], pins: ["sess-example-1/": orgA, "sess-example-2/": orgB, "sess-example-3/": orgC])
        let moved = route(st, "sess-example-1/")
        XCTAssertEqual(moved.account, orgB, "B and C both hold one session: a tie, B first by label")
        XCTAssertFalse(moved.followed)
        XCTAssertEqual(route(moved.state, "sess-example-1/agent-example-1").account, orgB, "its subagent follows it")
        XCTAssertEqual(route(moved.state, "sess-example-2/").account, orgB)
        XCTAssertEqual(route(moved.state, "sess-example-3/").account, orgC)
    }

    /// Ports :335-338 "a session idle on its user still holds its account": a pin 600 s old counts as live.
    func testReferenceIdlePinWithinTheHourStillCounts() {
        let st = pool([orgA, orgB], pins: ["sess-example-9/": orgA], seen: ["sess-example-9/": t0 - 600])
        XCTAssertEqual(route(st, "sess-example-1/").account, orgB)
    }

    /// Ports :339-344 "a new session skips a nearly full account" and "unless every account is nearly full".
    func testReferenceNearlyFullAccountIsSkippedUnlessAllAre() {
        XCTAssertEqual(place(pool(rows: [orgA: row(util: 0.95)])), orgB)
        let all = pool(rows: [orgA: row(util: 0.95), orgB: row(util: 0.95), orgC: row(util: 0.95)])
        XCTAssertEqual(place(all), orgA, "all equal: still placed, by label")
    }

    /// Ports :365-372 "a new session goes to the bigger plan, even part used" and "the small plan is last while a bigger
    /// one has headroom". A learned 12 $/pt, B 1 $/pt, C unknown (the median of the known, upper: 12).
    /// Scores: A 0.75 x 12 = 9, B 1 x 1 = 1, C 0.875 x 12 = 10.5 with "x/" pinned there: 5.25.
    func testReferenceBiggerPlanWinsEvenPartUsed() {
        var st = pool(rows: [orgA: row(cap: 3, util: 0.25), orgB: row(cap: 0.25, util: 0), orgC: row(cap: 0, points: 0, util: 0.125)],
                      pins: ["x/": orgC])
        for (sid, want) in [("sess-example-1/", orgA), ("sess-example-2/", orgC), ("sess-example-3/", orgA)] {
            // A: 9, then 4.5; C: 5.25; then A 4.5 vs C 3.5.
            let r = route(st, sid)
            XCTAssertEqual(r.account, want, sid)
            st = r.state
        }
        XCTAssertFalse(st.pins.values.contains { $0.account == orgB }, "the small plan is last")
    }

    // MARK: The score

    /// Two plans 12x apart (12 $/pt and 1 $/pt, both empty): the large one scores 12 / (n + 1) with n live sessions,
    /// the small one 1. n = 0: 12 > 1; n = 10: 12/11 > 1; n = 11: 12/12 = 1, a tie: the label decides (#1838); n = 12: 12/13 < 1.
    func testTwelveFoldPlanTakesElevenSessionsBeforeTheSmallOneGetsOne() {
        let rows = [orgA: row(cap: 3), orgB: row(cap: 0.25)]
        for (n, want) in [(0, orgA), (10, orgA), (11, orgA), (12, orgB)] {
            XCTAssertEqual(place(pool([orgA, orgB], rows: rows, pins: sessions(n, on: orgA))), want, "n = \(n)")
        }
        XCTAssertEqual(place(pool([orgB, orgA], rows: rows, pins: sessions(11, on: orgA))), orgA,
                       "#1838: the tie goes by label, whatever `order` holds")
    }

    /// A at 4 $/pt: no session 4, one session 4/2 = 2, two sessions 4/3. B at 2 ties with one, B at 1.5 sits between.
    func testOneMoreLiveSessionDividesTheScoreByItsCount() {
        let at2 = [orgA: row(cap: 1), orgB: row(cap: 0.5)]
        XCTAssertEqual(place(pool([orgA, orgB], rows: at2)), orgA, "4 > 2")
        XCTAssertEqual(place(pool([orgA, orgB], rows: at2, pins: sessions(1, on: orgA))), orgA, "2 = 2: the label (#1838)")
        XCTAssertEqual(place(pool([orgB, orgA], rows: at2, pins: sessions(1, on: orgA))), orgA, "2 = 2: the label, whatever `order` holds")
        let at15 = [orgA: row(cap: 1), orgB: row(cap: 0.375)]
        XCTAssertEqual(place(pool([orgA, orgB], rows: at15, pins: sessions(1, on: orgA))), orgA, "2 > 1.5")
        XCTAssertEqual(place(pool([orgA, orgB], rows: at15, pins: sessions(2, on: orgA))), orgB, "4/3 < 1.5")
    }

    /// One session with its main conversation and a subagent counts once: A 4/2 = 2 > B 1.5 (twice would be 4/3 < 1.5).
    func testTwoConversationsOfOneSessionCountOnce() {
        let st = pool([orgA, orgB], rows: [orgA: row(cap: 1), orgB: row(cap: 0.375)],
                      pins: ["sess-example-1/": orgA, "sess-example-1/agent-example-1": orgA])
        XCTAssertEqual(place(st), orgA)
    }

    /// A pin idle more than an hour is not live: A keeps 4 > B 2.5; exactly an hour is still live: 2 < 2.5.
    func testExpiredPinDoesNotCountAndTheInputIsUntouched() {
        let rows = [orgA: row(cap: 1), orgB: row(cap: 0.625)]
        let expired = pool([orgA, orgB], rows: rows, pins: ["sess-example-1/": orgA], seen: ["sess-example-1/": t0 - 3601])
        XCTAssertEqual(place(expired), orgA)
        XCTAssertEqual(expired.pins["sess-example-1/"]?.seen, t0 - 3601, "a lookup changes nothing")
        let edge = pool([orgA, orgB], rows: rows, pins: ["sess-example-1/": orgA], seen: ["sess-example-1/": t0 - 3600])
        XCTAssertEqual(place(edge), orgB)
    }

    /// A at 90% in a window that rolled over (reset at or before now) counts 0: 1 = B's 1 (the median), order: A.
    /// The same 90% while the window is ahead: 0.1 < 1: B.
    func testRolledOverWindowCountsZero() {
        XCTAssertEqual(place(pool([orgA, orgB], rows: [orgA: row(util: 0.9, reset: t0)])), orgA)
        XCTAssertEqual(place(pool([orgA, orgB], rows: [orgA: row(util: 0.9, reset: t0 - 100)])), orgA)
        XCTAssertEqual(place(pool([orgA, orgB], rows: [orgA: row(util: 0.9, reset: t0 + 1)])), orgB)
    }

    /// Equal scores: the soonest five-hour reset (pick's resetAt: a past or unseen one is +inf), then the order.
    func testTieGoesToTheSoonerResetThenToTheOrder() {
        XCTAssertEqual(place(pool()), orgA)
        XCTAssertEqual(place(pool(resets: [orgB: Int(t0) + 100, orgC: Int(t0) + 50])), orgC)
        XCTAssertEqual(place(pool(resets: [orgB: Int(t0) + 50, orgC: Int(t0) + 50])), orgB)
        XCTAssertEqual(place(pool(resets: [orgA: Int(t0) - 1, orgC: Int(t0) + 50])), orgC, "a past reset is unseen")
    }

    // MARK: Never wider than pick

    func testExcludedBenchedAndOutsideAccountsAreNeverReturned() {
        let rows = [orgA: row(cap: 3), orgB: row(cap: 0.5), orgC: row()]   // 12, 2, 1
        XCTAssertEqual(place(pool(rows: rows)), orgA)
        XCTAssertEqual(place(pool(rows: rows, bench: [orgA])), orgB, "benched")
        XCTAssertEqual(place(pool(rows: rows), exclude: [orgA]), orgB, "excluded")
        var gone = pool(rows: rows)
        gone.accounts.removeValue(forKey: orgA)
        XCTAssertEqual(place(gone), orgB, "listed but not in the pool")
        var unlisted = pool(rows: rows)
        unlisted.order = [orgB, orgC]
        XCTAssertEqual(place(unlisted), orgB, "in the pool but not listed")
        XCTAssertTrue(place(pool(rows: rows, bench: [orgA, orgB, orgC])) == nil)
        XCTAssertTrue(place(pool(rows: rows), exclude: [orgA, orgB, orgC]) == nil)
        XCTAssertTrue(place(pool([])) == nil)
    }

    /// For a table of states, the answer is one of the names pick could return (in the pool, listed, not excluded,
    /// eligible), and there is an answer exactly when pick has one.
    func testAnswerIsAlwaysAnEligibleNotExcludedName() {
        let names = [orgA, orgB, orgC]
        let rowSets: [[String: AgentPoolCapacityState]] = [[:], [orgA: row(cap: 3)], [orgB: row(cap: 3, util: 1)],
                                                        [orgC: row(cap: .nan)], [orgA: row(cap: 3), orgC: row(util: -1)]]
        var checked = 0
        for mask in 0..<64 {
            let bench = Set(names.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element))
            let exclude = Set(names.enumerated().filter { mask & (8 << $0.offset) != 0 }.map(\.element))
            for rows in rowSets {
                let st = pool(rows: rows, bench: bench, pins: sessions(2, on: orgA))
                let allowed = Set(names).subtracting(bench).subtracting(exclude)
                let got = place(st, exclude: exclude)
                XCTAssertTrue(got.map { allowed.contains($0) } ?? allowed.isEmpty, "\(bench) \(exclude) \(got ?? "nil")")
                XCTAssertEqual(got == nil, AgentPoolCore.pick(st, model: opus, exclude: exclude, now: t0) == nil)
                checked += 1
            }
        }
        XCTAssertEqual(checked, 320)
    }

    /// An account at or above 100% is never placed on while another eligible one is below it, even one scoring 0
    /// (capacity 0). All there: one is still placed (the reference does too), by reset, then order.
    func testFullAccountIsNotPlacedOnWhileAnotherIsBelow() {
        XCTAssertEqual(place(pool([orgA, orgB], rows: [orgA: row(cap: 3, util: 1), orgB: row(cap: 0.25)],
                                  pins: sessions(5, on: orgB))), orgB, "12 x 0 = 0 < 1/6")
        XCTAssertEqual(place(pool([orgA, orgB], rows: [orgA: row(cap: 3, util: 1), orgB: row(cap: 0)])), orgB,
                       "B scores 0 too but is below 100%")
        XCTAssertEqual(place(pool([orgA, orgB], rows: [orgA: row(cap: 3, util: 1.5), orgB: row(cap: 0.25)])), orgB)
        let both = [orgA: row(util: 1), orgB: row(util: 1.25)]
        XCTAssertEqual(place(pool([orgA, orgB], rows: both)), orgA, "all full: order")
        XCTAssertEqual(place(pool([orgA, orgB], rows: both, resets: [orgB: Int(t0) + 60])), orgB, "all full: sooner reset")
    }

    /// Rows built in memory with a NaN, an infinity or a negative: no trap, and the account never wins over a sane one
    /// (B: no row, capacity 1). Alone, it is still placed (eligible is the only gate).
    func testBadNumbersNeverTrapAndNeverWin() {
        let bad: [(String, AgentPoolCapacityState)] = [
            ("NaN dollars", row(cap: .nan)), ("NaN points", row(points: .nan)), ("NaN max", row(cap: 3, util: .nan)),
            ("inf dollars", row(cap: .infinity)), ("inf points", row(cap: 3, points: .infinity)),
            ("-inf max", row(cap: 3, util: -.infinity)), ("inf reset", row(cap: 3, reset: .infinity)),
            ("NaN reset", row(cap: 3, reset: .nan)), ("negative max", row(cap: 3, util: -1)),
            ("negative dollars", row(cap: -3)), ("negative points", row(cap: 3, points: -0.25)),
            ("huge dollars", row(cap: 2e12)), ("max above the cap", row(cap: 3, util: 11)),
        ]
        for (why, r) in bad {
            XCTAssertEqual(place(pool([orgA, orgB], rows: [orgA: r])), orgB, why)
            XCTAssertEqual(place(pool([orgB, orgA], rows: [orgA: r], pins: sessions(3, on: orgB))), orgB, why)
            XCTAssertEqual(place(pool([orgA], rows: [orgA: r])), orgA, "alone: \(why)")
            // A bad row of a third account does not move the median the others read: C 4 $/pt wins over A unknown.
            XCTAssertEqual(place(pool([orgA, orgB, orgC], rows: [orgB: r, orgC: row(cap: 1)], pins: sessions(1, on: orgC))),
                           orgA, "median of the sane rows: A = 4 > C 2: \(why)")
        }
    }

    // MARK: route

    /// A new key goes to the best score (B 4 $/pt over A, current, at 1) and is pinned there; route leaves current.
    func testNewKeyIsPlacedByTheScoreAndPinnedThere() {
        let st = pool([orgA, orgB], rows: [orgA: row(), orgB: row(cap: 1)])
        XCTAssertEqual(AgentPoolCore.pick(st, model: opus, exclude: [], now: t0), orgA, "pick would keep current")
        let r = route(st, "sess-example-1/")
        XCTAssertEqual(r.account, orgB)
        XCTAssertFalse(r.followed)
        XCTAssertEqual(r.state.pins.mapValues(\.account), ["sess-example-1/": orgB])
        XCTAssertEqual(r.state.current, orgA)
    }

    /// A usable pin wins over any score (A pinned, B 12 $/pt), for a request and a quota check, main and subagent.
    func testPinnedKeyFollowsItsPinWhateverTheScores() {
        let st = pool([orgA, orgB], rows: [orgA: row(cap: 0.25, util: 0.9), orgB: row(cap: 3)], pins: ["sess-example-1/": orgA])
        for quota in [false, true] {
            let r = route(st, "sess-example-1/", quota: quota)
            XCTAssertEqual(r.account, orgA, "\(quota)")
            XCTAssertTrue(r.followed)
            XCTAssertEqual(r.state, st)
        }
        XCTAssertEqual(route(st, "sess-example-1/agent-example-1").account, orgA)
    }

    /// No usable key: pick's answer, current, exactly as AgentPoolPinRoutingTests.testNoKeyFollowsCurrentAndChangesNothing.
    func testNoKeyGetsPicksAnswer() {
        let st = pool([orgA, orgB], rows: [orgB: row(cap: 3)], pins: ["sess-example-9/": orgA])
        for key in [nil, "", "sess example-1/"] as [String?] {
            let r = route(st, key)
            XCTAssertEqual(r.account, orgA, key ?? "nil")
            XCTAssertEqual(r.state, st)
        }
    }

    /// A quota check is placed like a request (the reference's choose(stick=False)) but makes no pin.
    func testQuotaCheckIsPlacedButMakesNoPin() {
        let st = pool([orgA, orgB], rows: [orgA: row(), orgB: row(cap: 1)])
        let q = route(st, "sess-example-1/", quota: true)
        XCTAssertEqual(q.account, orgB)
        XCTAssertTrue(q.state.pins.isEmpty)
        XCTAssertEqual(q.state, st)
    }

    /// The one move after a refusal (A in exclude): the best other by score (C 4 $/pt over B 1, first in order and
    /// pick's answer), never A again however big.
    func testMoveAfterARefusalIsPlacedWithTheRefusingAccountExcluded() {
        let st = pool(rows: [orgA: row(cap: 3), orgB: row(), orgC: row(cap: 1)], pins: ["sess-example-1/": orgA])
        XCTAssertEqual(AgentPoolCore.pick(st, model: opus, exclude: [orgA], now: t0), orgB)
        let r = route(st, "sess-example-1/", exclude: [orgA])
        XCTAssertEqual(r.account, orgC)
        XCTAssertFalse(r.followed)
        XCTAssertEqual(r.state.pins.mapValues(\.account), ["sess-example-1/": orgC])
    }

    /// A benched account with the biggest score never gets a new key; route falls to the next by score.
    func testBenchedAccountGetsNoNewKey() {
        let st = pool(rows: [orgA: row(cap: 3), orgB: row(), orgC: row(cap: 1)], bench: [orgA])
        XCTAssertEqual(route(st, "sess-example-1/").account, orgC)
    }

    // MARK: The riders of entry 1260 (store rows; the state file in tempDir())

    private final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    /// R1260-g / R1260-q1: a row the check refuses (a non-finite number, a total past 1e12) is not written, and the
    /// save of everything else still happens; the file reads back with the sane row only.
    func testUncheckedRowIsNotWrittenAndTheSaveStillHappens() throws {
        let dir = tempDir().appendingPathComponent("ccpool")
        let s = AgentPoolStore(directory: dir, clock: { t0 })
        let secrets = AgentPoolMemorySecrets()
        let a = try s.addAccount(label: orgA, token: "tok-example-a", secrets: secrets)
        let b = try s.addAccount(label: orgB, token: "tok-example-b", secrets: secrets)
        let c = try s.addAccount(label: orgC, token: "tok-example-c", secrets: secrets)
        s.mutate { st in
            st.capacity[a] = row(cap: .infinity)
            st.capacity[b] = row(cap: 2e12)
            st.capacity[c] = row(cap: 1)
            st.current = orgC
        }
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: s.stateURL)) as? [String: Any]
        XCTAssertEqual(obj?["current"] as? String, orgC, "the save happened")
        XCTAssertEqual((obj?["capacity"] as? [String: Any]).map { Set($0.keys) }, [c], "only the checked row")
        let again = AgentPoolStore(directory: dir, clock: { t0 }).snapshot
        XCTAssertTrue(again.capacity == [c: row(cap: 1)], "\(again.capacity)")
        XCTAssertEqual(again.current, orgC)
    }

    /// R1260-f: a row for an id that is no longer in the pool is not part of the file, so it rewrites nothing.
    func testRowOfAnIdOutsideThePoolWritesNothing() throws {
        let dir = tempDir().appendingPathComponent("ccpool")
        let writes = Writes()
        let s = AgentPoolStore(directory: dir, clock: { t0 }, writer: { data, url in writes.bump(); return AgentPoolStore.atomicWrite(data, url) })
        _ = try s.addAccount(label: orgA, token: "tok-example-a", secrets: AgentPoolMemorySecrets())
        let file = try Data(contentsOf: s.stateURL)
        let w = writes.value
        s.mutate { $0.capacity["id-example-gone"] = row(cap: 1) }
        XCTAssertEqual(writes.value, w, "no write")
        XCTAssertEqual(try Data(contentsOf: s.stateURL), file)
    }

    // MARK: #1677 the share (the pane's "Move off an account at") is a soft preference

    /// A 12 $/pt at 0.85 scores 1.8, B 1 $/pt at 0.3 scores 0.7: the score takes A; a share of 0.8 takes B (A is over
    /// it); 0.9 takes A again (both under). A share never turns an answer into none.
    func testShareSteersANewPlacementToTheAccountUnderIt() {
        let st = pool([orgA, orgB], rows: [orgA: row(cap: 3, util: 0.85), orgB: row(cap: 0.25, util: 0.3)])
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, share: 1.0), orgA)
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, share: 0.8), orgB)
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, share: 0.9), orgA)
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [orgB], now: t0, share: 0.8), orgA, "only A left: still placed")
        XCTAssertEqual(AgentPoolCore.route(st, key: "sess-example-1/", quotaCheck: false, model: opus, exclude: [], now: t0,
                                        share: 0.8).account, orgB)
    }

    /// Every account at or over the share: placed exactly as without it (score, then the full ones last). #2647: the
    /// second case's B was at 0.9, which now ranks over (nearFullFiveHour) at the default share too; it sits at 0.875 so
    /// "without the share" stays all under.
    func testEveryAccountOverTheSharePlacesAsToday() {
        let cases: [[String: AgentPoolCapacityState]] = [
            [orgA: row(cap: 3, util: 0.85), orgB: row(cap: 0.25, util: 0.9)],
            [orgA: row(cap: 0.25, util: 0.85), orgB: row(cap: 3, util: 0.875)],
            [orgA: row(cap: 3, util: 1), orgB: row(cap: 0.25, util: 0.9)],
            [orgA: row(util: 0.8), orgB: row(util: 0.8)],
        ]
        for rows in cases {
            let st = pool([orgA, orgB], rows: rows)
            XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, share: 0.8), place(st), "\(rows)")
        }
        let full = pool([orgA, orgB], rows: [orgA: row(cap: 3, util: 1), orgB: row(cap: 0.25, util: 0.9)])
        XCTAssertEqual(AgentPoolCore.place(full, model: opus, exclude: [], now: t0, share: 0.8), orgB, "a full account is still last")
    }

    /// A pin on an account over the share is followed: no move for the share alone.
    func testShareNeverMovesAPinnedConversation() {
        let st = pool([orgA, orgB], rows: [orgA: row(util: 0.85), orgB: row(util: 0.1)], pins: ["sess-example-1/": orgA])
        let r = AgentPoolCore.route(st, key: "sess-example-1/", quotaCheck: false, model: opus, exclude: [], now: t0, share: 0.5)
        XCTAssertEqual(r.account, orgA)
        XCTAssertTrue(r.followed)
        let sub = AgentPoolCore.route(st, key: "sess-example-1/agent-example-1", quotaCheck: false, model: opus, exclude: [], now: t0,
                                   share: 0.5)
        XCTAssertEqual(sub.account, orgA, "a subagent follows its session")
    }

    /// The share reads the same number the score does: a rolled-over window is 0, so under any share.
    func testShareReadsTheLiveWindowOnly() {
        let st = pool([orgA, orgB], rows: [orgA: row(cap: 3, util: 0.95, reset: t0 - 1), orgB: row(cap: 0.25, util: 0.1)])
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, share: 0.5), orgA)
    }

    // MARK: #1855: an account that just refused a placement (a 429 that spent nothing) ranks last for a short window

    /// Shunned A ranks after B and C, after a FULL account too; at the window's end (exactly) it is back; never excluded:
    /// all shunned, or the others excluded, still answers.
    func testShunnedAccountRanksAfterEveryOtherUntilItsWindowEnds() {
        var st = pool()
        XCTAssertEqual(place(st), orgA, "the label tie without a shun")
        st.shun(orgA, seconds: 30, now: t0)
        XCTAssertEqual(place(st), orgB, "A just refused: B")
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0 + 29.5), orgB, "still inside the window")
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0 + 30), orgA, "the window ended: A again")
        let full = { () -> AgentPoolState in
            var f = pool([orgA, orgB], rows: [orgA: row(cap: 3), orgB: row(cap: 0.25, util: 1)])
            f.shun(orgA, seconds: 30, now: t0)
            return f
        }()
        XCTAssertEqual(place(full), orgB, "a shunned account ranks after a full one")
        XCTAssertEqual(place(st, exclude: [orgB, orgC]), orgA, "a shun never excludes")
        st.shun(orgB, seconds: 30, now: t0)
        st.shun(orgC, seconds: 30, now: t0)
        XCTAssertEqual(place(st), orgA, "all shunned: the order without the shun")
    }

    /// A pin is followed whatever the shun (place only), and a shun is memory only: not encoded, not part of ==.
    func testShunIsMemoryOnlyAndNeverStopsAPin() throws {
        var st = pool(pins: ["sess-example-1/": orgA])
        let before = st
        st.shun(orgA, seconds: 30, now: t0)
        XCTAssertEqual(route(st, "sess-example-1/").account, orgA, "a pin is followed")
        XCTAssertTrue(st == before, "== ignores the shun, so the store writes nothing for it")
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        let text = String(decoding: try enc.encode(st), as: UTF8.self)
        XCTAssertFalse(text.contains("shun"), text)
        XCTAssertEqual(text, String(decoding: try enc.encode(before), as: UTF8.self))
    }

    /// The window: Retry-After when 1...60 s, else 30 s. A longer existing shun is kept; an unknown label is ignored;
    /// expired entries are dropped on the next shun, so the map stays small.
    func testShunWindowAndBookkeeping() {
        let rows: [(String?, Int)] = [(nil, 30), ("1", 1), ("7", 7), ("60", 60), ("61", 30), ("0", 30), ("-3", 30),
                                      ("3600", 30), ("soon", 30), (" 12 ", 12), ("99999999999999999999", 30)]
        for (raw, want) in rows { XCTAssertEqual(AgentPoolCore.shunSeconds(retryAfter: raw), want, raw ?? "nil") }
        var st = pool()
        st.shun(orgA, seconds: 60, now: t0)
        st.shun(orgA, seconds: 5, now: t0)
        XCTAssertEqual(st.shunned, [orgA: t0 + 60], "never shortened")
        st.shun("Example Org Gone", seconds: 30, now: t0)
        XCTAssertEqual(st.shunned, [orgA: t0 + 60], "a label outside the pool is ignored")
        st.shun(orgB, seconds: 10, now: t0 + 61)
        XCTAssertEqual(st.shunned, [orgB: t0 + 71], "the expired entry went")
        st.shun(orgC, seconds: 10, now: .nan)
        XCTAssertEqual(st.shunned, [orgB: t0 + 71], "a bad clock changes nothing")
    }

    // MARK: #2556: the week weighs in (weekPace): a nearly spent week stops taking new sessions well before it runs out

    /// A sample of `util` (claim -> fraction) taken a minute before t0.
    private func sample(_ util: [String: Double]) -> AgentPoolUsageSample { AgentPoolUsageSample(util: util, at: t0 - 60) }

    /// `st` with each account's weekly reset `seven_day` set (its five-hour one kept).
    private func weekly(_ st: AgentPoolState, _ resets: [String: Int]) -> AgentPoolState {
        var st = st
        for (n, r) in resets { st.accounts[n]?.reset["seven_day"] = r }
        return st
    }

    private func pace(_ week: Double, reset: Int?, model: String? = opus, util: [String: Double]? = nil, at: Double = t0 - 60) -> Double {
        let acct = AgentPoolState.Account(id: "id-example-x", reset: reset.map { ["seven_day": $0, "seven_day_opus": $0] } ?? [:])
        return AgentPoolCore.weekPace(acct, AgentPoolUsageSample(util: util ?? ["seven_day": week], at: at), model: model, now: t0)
    }

    /// The reported pool at 11:20Z: A 94% of a week resetting in 50 h 40 min (182400 s), B 4% resetting in 158 h 40 min
    /// (571200 s), C 65% resetting in 47 h 40 min (171600 s). Pace = free share / share of the week left (604800 s).
    func testWeekPaceOnTheReportedNumbers() {
        XCTAssertEqual(pace(0.94, reset: Int(t0) + 182_400), 0.06 / (182_400.0 / 604_800), accuracy: 1e-9, "about 0.2")
        XCTAssertEqual(pace(0.04, reset: Int(t0) + 571_200), 0.96 / (571_200.0 / 604_800), accuracy: 1e-9, "0.96 / 0.944: a little under pace (#2716: no longer held at 1)")
        XCTAssertEqual(pace(0.65, reset: Int(t0) + 171_600), 0.35 / (171_600.0 / 604_800), accuracy: 1e-9, "0.35 / 0.284: the week resets soon, so 65% is under pace: 1.23")
        XCTAssertLessThanOrEqual(pace(1.0, reset: Int(t0) + 182_400), 0, "a spent week")
        XCTAssertEqual(AgentPoolCore.weekPace(nil, nil, model: opus, now: t0), 1, "no sample: nothing known")
    }

    /// Only a fresh sample of the model's weekly claims counts; the five-hour claim never does; a reset further out than a
    /// week counts as a whole week; the lowest claim decides.
    func testWeekPaceReadsTheFreshWeeklyClaimsOfTheModelOnly() {
        XCTAssertEqual(pace(0.94, reset: Int(t0), at: t0), 1, "a sample at the reset t0: nothing known of the new week")
        XCTAssertEqual(pace(0.94, reset: nil), 0.06, accuracy: 1e-9, "no reset, a sample inside the window: a whole week left")
        XCTAssertEqual(pace(0.94, reset: nil, at: t0 - 604_800), 1, "no reset, a sample a week old: stale")
        XCTAssertEqual(pace(0, reset: Int(t0) + 302_400, util: ["five_hour": 0.99]), 1, "the five-hour claim is not the week")
        XCTAssertEqual(pace(0.9, reset: Int(t0) + 30 * 86_400), 0.1, accuracy: 1e-9, "a reset past a week: one week left")
        let opusWeek = ["seven_day": 0.1, "seven_day_opus": 0.9]
        XCTAssertEqual(pace(0, reset: Int(t0) + 302_400, util: opusWeek), 0.2, accuracy: 1e-9, "opus reads its own weekly: 0.1 / 0.5")
        XCTAssertEqual(pace(0, reset: Int(t0) + 302_400, model: "claude-haiku-5", util: opusWeek), 1.8, accuracy: 1e-9,
                       "haiku does not read the opus weekly: 0.9 / 0.5")
    }

    /// The reported pool: A (a bigger plan, 4 $/pt) 5h 13% with 8 sessions, B 5h 2% with 9, C 5h 36% with 6. Without the
    /// week A scores 0.87 x 4 / 9 = 0.39 against B 0.098 and C 0.091 and takes every new session (the reported fault).
    /// With the week A (pace 0.2) ranks after B and C. #2716: B (pace 1.02) scores 0.98 / 10 x 1.02 = 0.0996 and C, whose
    /// 35% free would expire in two days (pace 1.23), 0.64 / 7 x 1.23 = 0.113: C gets it, and the pin (before #2716, with
    /// the pace held at 1, B did).
    func testNearlySpentWeekStopsNewSessionsOnTheReportedNumbers() {
        let st = weekly(pool(rows: [orgA: row(cap: 1, util: 0.13), orgB: row(util: 0.02), orgC: row(util: 0.36)],
                             pins: sessions(8, on: orgA).merging(sessions(9, on: orgB, from: 20)) { a, _ in a }
                                .merging(sessions(6, on: orgC, from: 40)) { a, _ in a }),
                        [orgA: Int(t0) + 182_400, orgB: Int(t0) + 571_200, orgC: Int(t0) + 171_600])
        let usage = [orgA: sample(["five_hour": 0.13, "seven_day": 0.94]), orgB: sample(["five_hour": 0.02, "seven_day": 0.04]),
                     orgC: sample(["five_hour": 0.36, "seven_day": 0.65])]
        XCTAssertEqual(place(st), orgA, "the parent's order: the week is not read")
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, usage: usage), orgC)
        let r = AgentPoolCore.route(st, key: "sess-example-90/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: usage)
        XCTAssertEqual(r.account, orgC)
        XCTAssertFalse(r.followed)
        XCTAssertEqual(r.state.pins["sess-example-90/"]?.account, orgC)
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [orgC], now: t0, usage: usage), orgB, "without C: B, not A")
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [orgB, orgC], now: t0, usage: usage), orgA,
                       "a soft preference: only A left, still placed")
    }

    /// A running conversation on the nearly spent account keeps its pin (its prompt cache lives there); a pin idle more than
    /// the hour (the cache gone: the existing re-pin point) is placed again, now off A.
    func testNearlySpentWeekNeverMovesARunningConversation() {
        let base = pool([orgA, orgB], rows: [orgA: row(cap: 1)], pins: ["sess-example-1/": orgA])
        let usage = [orgA: sample(["seven_day": 0.94])]
        let live = weekly(base, [orgA: Int(t0) + 182_400])
        let r = AgentPoolCore.route(live, key: "sess-example-1/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: usage)
        XCTAssertEqual(r.account, orgA)
        XCTAssertTrue(r.followed)
        var idle = live
        idle.pins["sess-example-1/"]?.seen = t0 - 3601
        let moved = AgentPoolCore.route(idle, key: "sess-example-1/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: usage)
        XCTAssertEqual(moved.account, orgB)
        XCTAssertFalse(moved.followed)
        XCTAssertEqual(route(idle, "sess-example-1/").account, orgA, "the parent's order: back on A")
    }

    /// Below the floor (0.5) an account ranks after every account on pace, whatever its score; at or above it the score is
    /// only scaled. A 12 $/pt, B 1 $/pt, both empty. A's week 77.5% used, half a week left: 0.45, under the floor: B.
    /// 70% used: 0.6, A's 12 x 0.6 = 7.2 still beats B's 1: A.
    func testWeekPaceFloorAndScale() {
        let st = weekly(pool([orgA, orgB], rows: [orgA: row(cap: 3), orgB: row(cap: 0.25)]), [orgA: Int(t0) + 302_400])
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, usage: [orgA: sample(["seven_day": 0.775])]), orgB)
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, usage: [orgA: sample(["seven_day": 0.7])]), orgA)
        // Equal plans: A at pace 0.6 scores 0.6 against B's 1: B (unscaled, the tie would go to A by label).
        let even = weekly(pool([orgA, orgB]), [orgA: Int(t0) + 302_400])
        XCTAssertEqual(AgentPoolCore.place(even, model: opus, exclude: [], now: t0, usage: [orgA: sample(["seven_day": 0.7])]), orgB)
        XCTAssertEqual(place(even), orgA)
    }

    /// A spent week ranks with the full accounts (tier 2), not with the over-pace ones: B's five-hour window is full, C's
    /// week is spent; both last, both scoring 0, the label gives B (over-pace C would come first).
    func testSpentWeekRanksWithTheFullOnes() {
        let st = weekly(pool([orgB, orgC], current: orgB, rows: [orgB: row(util: 1)]), [orgC: Int(t0) + 302_400])
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, usage: [orgC: sample(["seven_day": 1.0])]), orgB)
    }

    /// Balanced pools place exactly as before: every account exactly on pace (50% used half a week before the reset, 75%
    /// a quarter week before it: pace 1; #2716: under pace now lifts the score, so these rows sit on it) or with no sample
    /// gives the parent's answer, for every case of this class's score rows.
    func testOnPaceWeeksPlaceAsBefore() {
        let cases: [AgentPoolState] = [
            pool(),
            pool(rows: [orgA: row(cap: 3, util: 0.25), orgB: row(cap: 0.25, util: 0), orgC: row(cap: 0, points: 0, util: 0.125)],
                 pins: ["x/": orgC]),
            pool([orgA, orgB], rows: [orgA: row(cap: 3), orgB: row(cap: 0.25)], pins: sessions(11, on: orgA)),
            pool([orgA, orgB], rows: [orgA: row(cap: 3), orgB: row(cap: 0.25)], pins: sessions(12, on: orgA)),
            pool(rows: [orgA: row(util: 0.95)]),
            pool(resets: [orgB: Int(t0) + 100, orgC: Int(t0) + 50]),
        ]
        let resets = [orgA: Int(t0) + 302_400, orgB: Int(t0) + 302_400, orgC: Int(t0) + 151_200]
        let usage = [orgA: sample(["seven_day": 0.5]), orgB: sample(["seven_day": 0.5]), orgC: sample(["seven_day": 0.75])]
        for n in [orgA, orgB, orgC] {
            XCTAssertEqual(AgentPoolCore.weekPace(weekly(pool(), resets).accounts[n], usage[n], model: opus, now: t0), 1, n)
        }
        for (i, st) in cases.enumerated() {
            let w = weekly(st, resets)
            XCTAssertEqual(AgentPoolCore.place(w, model: opus, exclude: [], now: t0, usage: usage), place(st), "case \(i)")
            XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, usage: [:]), place(st), "case \(i), no samples")
        }
    }

    // MARK: #2638: a ready account with headroom sat at 0 sessions for hours while a bigger one ran its week to 99%

    /// The reported pool, four accounts. A: a twelve-fold plan (12 $/pt), five-hour 10%, 6 sessions, its week 99% used and
    /// resetting in 34 h 30 min (124200 s). B: one-fold, five-hour 25%, 0 sessions, its week 41% used, five days left.
    /// C: held (a five-hour bench). D: four-fold (4 $/pt), five-hour 20%, 6 sessions, week 78% used, five days left.
    /// The parent's order (no week read, release v2.198.0) scores A 0.9 x 12 / 7 = 1.54 over B 0.75 and D 0.46: every new
    /// session went to A until its week ran out. With the week (#2556) A's pace is 0.01 / 0.205 = 0.05 and D's 0.22 / 0.71
    /// = 0.31, both under the 0.5 floor: B (pace 0.83) takes the next eight new sessions in a row, and A keeps only the
    /// conversations already pinned to it.
    func testWeekAt99PercentLeavesNewSessionsToTheReadyAccountWithHeadroom() {
        let orgD = "Example Org D"
        let pins = sessions(6, on: orgA).merging(sessions(6, on: orgD, from: 40)) { a, _ in a }
        var st = weekly(pool([orgA, orgB, orgC, orgD], rows: [orgA: row(cap: 3, util: 0.1), orgB: row(util: 0.25),
                                                            orgD: row(cap: 1, util: 0.2)],
                             bench: [orgC], pins: pins),
                        [orgA: Int(t0) + 124_200, orgB: Int(t0) + 432_000, orgD: Int(t0) + 432_000])
        let usage = [orgA: sample(["five_hour": 0.1, "seven_day": 0.99]), orgB: sample(["five_hour": 0.25, "seven_day": 0.41]),
                     orgD: sample(["five_hour": 0.2, "seven_day": 0.78])]
        XCTAssertEqual(place(st), orgA, "the parent's order: the week is not read, A takes the new session")
        XCTAssertLessThan(AgentPoolCore.weekPace(st.accounts[orgA], usage[orgA], model: opus, now: t0), AgentPoolCore.weekPaceFloor)
        var placed: [String?] = []
        for i in 0..<8 {
            let r = AgentPoolCore.route(st, key: "sess-example-\(100 + i)/", quotaCheck: false, model: opus, exclude: [], now: t0,
                                        usage: usage)
            XCTAssertFalse(r.followed)
            placed.append(r.account)
            st = r.state
        }
        XCTAssertEqual(placed, Array(repeating: orgB, count: 8))
        XCTAssertEqual(st.liveSessions(now: t0)[orgB]?.count, 8)
        XCTAssertEqual(st.liveSessions(now: t0)[orgA]?.count, 6, "A's running sessions stay put")
        let running = AgentPoolCore.route(st, key: "sess-example-1/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: usage)
        XCTAssertEqual(running.account, orgA)
        XCTAssertTrue(running.followed)
    }

    // MARK: #2647: a nearly full five-hour window ranks with the over-share ones at any share

    /// `busy` (A) at five-hour `util` on weekly pace (50% used, half a week left: pace 1), `spare` (B) with an empty window and
    /// its week `spareWeek` used half a week before the reset (pace = (1 - spareWeek) / 0.5). Equal plans unless `busyCap`.
    private func nearFull(_ util: Double, spareWeek: Double, busyCap: Double = 0.25)
        -> (state: AgentPoolState, usage: [String: AgentPoolUsageSample]) {
        let st = weekly(pool([orgA, orgB], rows: [orgA: row(cap: busyCap, util: util), orgB: row(util: 0)]),
                        [orgA: Int(t0) + 302_400, orgB: Int(t0) + 302_400])
        return (st, [orgA: sample(["five_hour": util, "seven_day": 0.5]), orgB: sample(["five_hour": 0, "seven_day": spareWeek])])
    }

    /// The reported pair at the default share: A at 99% of its five-hour window and on pace, B empty at pace 0.49 (just
    /// under the floor). Before, A stayed tier 0 (score 0.01) and beat B (tier 1, 0.49): the new session landed on the
    /// nearly full window. Now both rank tier 1 and the score gives B, and the pin.
    func testNearlyFullFiveHourLeavesTheNewSessionToTheEmptyAccountJustUnderTheWeekFloor() {
        let (st, usage) = nearFull(0.99, spareWeek: 0.755)
        let pace = AgentPoolCore.weekPace(st.accounts[orgB], usage[orgB], model: opus, now: t0)
        XCTAssertLessThan(pace, AgentPoolCore.weekPaceFloor)
        XCTAssertGreaterThan(pace, 0.48)
        XCTAssertEqual(AgentPoolCore.weekPace(st.accounts[orgA], usage[orgA], model: opus, now: t0), 1, "A is on pace")
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, usage: usage), orgB)
        let r = AgentPoolCore.route(st, key: "sess-example-1/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: usage)
        XCTAssertEqual(r.account, orgB)
        XCTAssertFalse(r.followed)
        XCTAssertEqual(r.state.pins["sess-example-1/"]?.account, orgB)
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [orgB], now: t0, usage: usage), orgA, "never excluded: alone, A")
        var pinned = st
        pinned.pins["sess-example-2/"] = AgentPoolState.Pin(account: orgA, seen: t0 - 5)
        let kept = AgentPoolCore.route(pinned, key: "sess-example-2/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: usage)
        XCTAssertEqual(kept.account, orgA, "a running conversation keeps its pin on the nearly full window")
        XCTAssertTrue(kept.followed)
    }

    /// The bound is inclusive: at exactly 0.9 A ranks tier 1 (score 0.1 against B's 0.49: B); at 0.875 it is tier 0 and
    /// still beats the account under the week floor, as before.
    func testNearFullBoundIsInclusive() {
        XCTAssertEqual(AgentPoolCore.nearFullFiveHour, 0.9)
        let at = nearFull(0.9, spareWeek: 0.755)
        XCTAssertEqual(AgentPoolCore.place(at.state, model: opus, exclude: [], now: t0, usage: at.usage), orgB, "at the bound")
        let under = nearFull(0.875, spareWeek: 0.755)
        XCTAssertEqual(AgentPoolCore.place(under.state, model: opus, exclude: [], now: t0, usage: under.usage), orgA, "under it")
    }

    /// A at 92% against B at pace 0.3 (85% of the week used, half a week left): both tier 1, so the score decides. Equal
    /// plans: A 0.08 against B 0.3: B. A a twelve-fold plan: 0.08 x 12 = 0.96 against 0.3: A. A full window (100%) is
    /// still tier 2: B even against the twelve-fold plan; a spent week (B 100% used) is tier 2 too: A.
    func testNearlyFullAgainstUnderTheFloorTheScoreDecides() {
        let even = nearFull(0.92, spareWeek: 0.85)
        XCTAssertEqual(AgentPoolCore.weekPace(even.state.accounts[orgB], even.usage[orgB], model: opus, now: t0), 0.3, accuracy: 1e-9)
        XCTAssertEqual(AgentPoolCore.place(even.state, model: opus, exclude: [], now: t0, usage: even.usage), orgB)
        let big = nearFull(0.92, spareWeek: 0.85, busyCap: 3)
        XCTAssertEqual(AgentPoolCore.place(big.state, model: opus, exclude: [], now: t0, usage: big.usage), orgA)
        let full = nearFull(1, spareWeek: 0.85, busyCap: 3)
        XCTAssertEqual(AgentPoolCore.place(full.state, model: opus, exclude: [], now: t0, usage: full.usage), orgB, "a full window: tier 2")
        let spent = nearFull(0.92, spareWeek: 1)
        XCTAssertEqual(AgentPoolCore.place(spent.state, model: opus, exclude: [], now: t0, usage: spent.usage), orgA, "a spent week: tier 2")
    }

    /// The bound is min(share, 0.9): a user share under 0.9 still puts an 85% window over (B, the score alone takes the
    /// twelve-fold A); a share above 0.9, or a NaN one, never lifts the bound: a 92% window is over at 1.0, 0.95 and NaN.
    func testUserShareBelowTheBoundStillWins() {
        let st = pool([orgA, orgB], rows: [orgA: row(cap: 3, util: 0.85), orgB: row(cap: 0.25, util: 0.3)])
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0), orgA, "under 0.9, default share: the score")
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, share: 0.8), orgB, "share 0.8: A is over it")
        let high = pool([orgA, orgB], rows: [orgA: row(cap: 1, util: 0.92), orgB: row(cap: 0.25, util: 0.75)])
        for share in [1.0, 0.95, .nan] {
            // A 4 $/pt at 92%: 0.08 x 4 = 0.32 against B 0.25: A on the score; over the bound it ranks after B.
            XCTAssertEqual(AgentPoolCore.place(high, model: opus, exclude: [], now: t0, share: share), orgB, "share \(share)")
        }
        let under = pool([orgA, orgB], rows: [orgA: row(cap: 1, util: 0.875), orgB: row(cap: 0.25, util: 0.75)])
        XCTAssertEqual(AgentPoolCore.place(under, model: opus, exclude: [], now: t0, share: 0.95), orgA, "87.5%: under 0.9 and 0.95, the score")
    }

    // MARK: #2716: a week that would expire unused lifts the score (weekPace above 1, up to weekPaceCeiling)

    /// A premium seat (A, 5 $/pt: its plan allows 5 times a standard seat's, 6.25x against 1.25x the individual plan) and a
    /// standard seat (B, 1 $/pt), no sessions. Each: five-hour `util`, its week `week` used, the weekly reset `reset` s away.
    private func seats(premium: (util: Double, week: Double, reset: Int), standard: (util: Double, week: Double, reset: Int))
        -> (state: AgentPoolState, usage: [String: AgentPoolUsageSample]) {
        let st = weekly(pool([orgA, orgB], rows: [orgA: row(cap: 1.25, util: premium.util), orgB: row(util: standard.util)]),
                        [orgA: Int(t0) + premium.reset, orgB: Int(t0) + standard.reset])
        return (st, [orgA: sample(["five_hour": premium.util, "seven_day": premium.week]),
                     orgB: sample(["five_hour": standard.util, "seven_day": standard.week])])
    }

    private func placeSeats(_ s: (state: AgentPoolState, usage: [String: AgentPoolUsageSample])) -> String? {
        AgentPoolCore.place(s.state, model: opus, exclude: [], now: t0, usage: s.usage)
    }

    /// Above 1 now, held at the ceiling: an empty week 24 h before its reset is 7, held at 4; six days before it 7/6;
    /// exactly on pace 1. The lowest claim still decides whichever comes first, and nothing fresh is 1, never the ceiling.
    func testWeekPaceRisesAboveOneUpToTheCeiling() {
        XCTAssertEqual(AgentPoolCore.weekPaceCeiling, 4)
        XCTAssertEqual(pace(0, reset: Int(t0) + 86_400), 4, "7, held at the ceiling")
        XCTAssertEqual(pace(0, reset: Int(t0) + 3_600), 4, "168, held at the ceiling")
        XCTAssertEqual(pace(0.25, reset: Int(t0) + 302_400), 1.5, accuracy: 1e-9, "0.75 / 0.5: under the ceiling, as is")
        XCTAssertEqual(pace(0, reset: Int(t0) + 518_400), 604_800.0 / 518_400, accuracy: 1e-9, "six days left: 7/6")
        XCTAssertEqual(pace(0.5, reset: Int(t0) + 302_400), 1, "on pace")
        XCTAssertEqual(pace(0, reset: Int(t0) + 302_400, util: ["seven_day": 0.9, "seven_day_opus": 0.1]), 0.2, accuracy: 1e-9,
                       "the lowest claim: seven_day 0.1 / 0.5, not opus 0.9 / 0.5")
        // #2723: a reset that passed after the sample is a new, empty week (before: stale, 1), so a seat whose week rolled
        // over can win a placement again. A day ago: six days of it left, 7/6.
        XCTAssertEqual(pace(0, reset: Int(t0) - 86_400, at: t0 - 2 * 86_400), 604_800.0 / 518_400, accuracy: 1e-9, "rolled over a day ago: 7/6")
        XCTAssertEqual(pace(0, reset: nil, at: t0 - 604_800), 1, "stale (a week old): 1")
        XCTAssertEqual(pace(0, reset: Int(t0) + 86_400, util: ["five_hour": 0]), 1, "only the five-hour claim: 1")
    }

    /// (a) The reported fault: B's week is empty 24 h before its reset (pace 7, held at 4: score 4); A is at 50% of its
    /// five-hour window with five days of week left, on pace (0.5 x 5 x 1 = 2.5). Before (pace held at 1) A won 2.5 to 1
    /// and B's week expired unused; now B takes the new session, and the pin.
    func testExpiringStandardWeekWinsOverAHalfUsedPremiumWindow() {
        let s = seats(premium: (0.5, 2.0 / 7, 432_000), standard: (0, 0, 86_400))
        XCTAssertEqual(AgentPoolCore.weekPace(s.state.accounts[orgA], s.usage[orgA], model: opus, now: t0), 1, accuracy: 1e-9)
        XCTAssertEqual(AgentPoolCore.place(s.state, model: opus, exclude: [], now: t0), orgA, "the week not read: A")
        XCTAssertEqual(placeSeats(s), orgB)
        let r = AgentPoolCore.route(s.state, key: "sess-example-1/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: s.usage)
        XCTAssertEqual(r.account, orgB)
        XCTAssertFalse(r.followed)
        XCTAssertEqual(r.state.pins["sess-example-1/"]?.account, orgB)
        // B now holds a session: 4 / 2 = 2 against A's 2.5: the next new one goes to A.
        let next = AgentPoolCore.route(r.state, key: "sess-example-2/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: s.usage)
        XCTAssertEqual(next.account, orgA)
    }

    /// (b) B's week is empty but resets in six days (7/6), A's the same: A's five-hour window under 20% scores at least
    /// 0.8 x 5 x 7/6 = 4.7 against B's 1.17: A, every time.
    func testStandardWeekWithSixDaysLeftNeverBeatsAPremiumWindowUnder20Percent() {
        for util in [0.0, 0.1, 0.19] {
            XCTAssertEqual(placeSeats(seats(premium: (util, 0, 518_400), standard: (0, 0, 518_400))), orgA, "A at \(util)")
        }
    }

    /// The ceiling's bound: B's week is empty an hour before its reset (168, held at 4). A on pace with five days left at
    /// 19% scores 0.81 x 5 = 4.05: A (without the ceiling B's 168 would win); at 25%, 3.75: B. So a standard seat about
    /// to lose its week takes over from a premium seat on pace only past 20% (1 - 4/5) of its five-hour window.
    func testStandardSeatAtItsResetNeverBeatsAPremiumWindowUnder20Percent() {
        XCTAssertEqual(placeSeats(seats(premium: (0.19, 2.0 / 7, 432_000), standard: (0, 0, 3_600))), orgA, "19%: A")
        XCTAssertEqual(placeSeats(seats(premium: (0, 2.0 / 7, 432_000), standard: (0, 0, 3_600))), orgA, "idle: A")
        XCTAssertEqual(placeSeats(seats(premium: (0.25, 2.0 / 7, 432_000), standard: (0, 0, 3_600))), orgB, "25%: B")
    }

    /// The mirror: A near its own reset with free share (half its week left a day before it: 3.5) at 50% of its five-hour
    /// window scores 0.5 x 5 x 3.5 = 8.75: A, over B on pace (1) and over B with its own week expiring (held at 4).
    func testPremiumSeatNearItsOwnResetWithFreeShareWins() {
        XCTAssertEqual(placeSeats(seats(premium: (0.5, 0.5, 86_400), standard: (0, 2.0 / 7, 432_000))), orgA, "B on pace")
        XCTAssertEqual(placeSeats(seats(premium: (0.5, 0.5, 86_400), standard: (0, 0, 86_400))), orgA, "B expiring too")
    }

    // MARK: #2723: a week whose reset passed after its last sample rolled over: an empty week, not "nothing known"

    /// The reset passed two days ago and the sample (90% used) is from before it: the new week is empty with five of its
    /// seven days left, 1 / (5/7) = 1.4. More than a week ago it rolls on by whole weeks: eight days ago, k = 2, six days
    /// left, 7/6; sixteen days ago, k = 3, 1.4 again. Exactly at now: a whole new week, 1. Finite, at most the ceiling: an
    /// hour of the new week left is 168, held at 4.
    func testPassedResetWithAnOlderSampleIsAnEmptyNewWeek() {
        let day = 86_400
        XCTAssertEqual(pace(0.9, reset: Int(t0) - 2 * day, at: t0 - 3 * 86_400), 1.4, accuracy: 1e-9, "two days into the new week")
        XCTAssertEqual(pace(0.9, reset: Int(t0) - 8 * day, at: t0 - 9 * 86_400), 604_800.0 / 518_400, accuracy: 1e-9, "k = 2: 7/6")
        XCTAssertEqual(pace(0.9, reset: Int(t0) - 16 * day, at: t0 - 17 * 86_400), 1.4, accuracy: 1e-9, "k = 3")
        XCTAssertEqual(pace(0.9, reset: Int(t0), at: t0 - 60), 1, accuracy: 1e-9, "rolled over at now: a whole week, 1")
        let late = pace(0.9, reset: Int(t0) - 7 * day + 3_600, at: t0 - 8 * 86_400)
        XCTAssertTrue(late.isFinite)
        XCTAssertEqual(late, AgentPoolCore.weekPaceCeiling, "168, held at the ceiling")
    }

    /// Every other case keeps the parent's 1 (nothing known): a sample taken after (or at) the passed reset, no util for
    /// the claim, a util outside 0...100, a non-finite sample clock.
    func testPassedResetWithoutAnOlderUsableSampleStaysUnknown() {
        let r = Int(t0) - 2 * 86_400
        XCTAssertEqual(pace(0.9, reset: r, at: t0 - 60), 1, "sampled in the new week: nothing known of it")
        XCTAssertEqual(pace(0.9, reset: r, at: Double(r)), 1, "sampled at the reset")
        XCTAssertEqual(pace(0, reset: r, util: ["five_hour": 0.5], at: t0 - 3 * 86_400), 1, "no weekly util")
        XCTAssertEqual(pace(0, reset: r, util: ["seven_day": 101], at: t0 - 3 * 86_400), 1, "a util out of range")
        XCTAssertEqual(pace(0.9, reset: r, at: -.infinity), 1, "a non-finite sample clock")
    }

    /// The reported fault: B (standard) last sampled 90% used a day before its week reset, which passed 6 days 23 h ago, so
    /// an hour of its new week is left (168, held at 4: score 4). Before, B was stale (pace 1, score 1) and never won, so it
    /// was never sampled again. A (premium, on pace, five days left) takes the new session up to 20% of its five-hour
    /// window (19%: 4.05) and B above it (21%: 3.95; 25%: 3.75), as a standard seat about to lose its week does (#2716).
    func testRolledOverStandardWeekBeatsAPremiumWindowOnlyAbove20Percent() {
        func rolled(_ util: Double) -> (state: AgentPoolState, usage: [String: AgentPoolUsageSample]) {
            var s = seats(premium: (util, 2.0 / 7, 432_000), standard: (0, 0.9, -(7 * 86_400 - 3_600)))
            s.usage[orgB] = AgentPoolUsageSample(util: ["five_hour": 0, "seven_day": 0.9], at: t0 - 8 * 86_400)
            return s
        }
        let s = rolled(0.25)
        XCTAssertEqual(AgentPoolCore.weekPace(s.state.accounts[orgB], s.usage[orgB], model: opus, now: t0), 4, "rolled over")
        XCTAssertEqual(placeSeats(s), orgB, "25%: B")
        let r = AgentPoolCore.route(s.state, key: "sess-example-1/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: s.usage)
        XCTAssertEqual(r.account, orgB)
        XCTAssertFalse(r.followed)
        XCTAssertEqual(placeSeats(rolled(0.21)), orgB, "21%: B")
        XCTAssertEqual(placeSeats(rolled(0.19)), orgA, "19%: A")
        XCTAssertEqual(placeSeats(rolled(0)), orgA, "idle: A")
        var fresh = rolled(0.25)
        fresh.usage[orgB] = AgentPoolUsageSample(util: ["five_hour": 0, "seven_day": 0.9], at: t0 - 60)
        XCTAssertEqual(placeSeats(fresh), orgA, "sampled after the reset: nothing known, pace 1, A as before")
    }

    // MARK: #2765: no sample at all (none since launch) and a passed weekly reset: the week rolled over all the same

    /// An account with the weekly resets `resets` (claim -> epoch s) and no sample.
    private func unsampled(_ resets: [String: Int], model: String? = opus, now: Double = t0) -> Double {
        AgentPoolCore.weekPace(AgentPoolState.Account(id: "id-example-x", reset: resets), nil, model: model, now: now)
    }

    /// The reset passed two days ago and nothing was sampled since launch: the same empty new week as a sample from before
    /// the reset gives (#2723), 1 / (5/7) = 1.4, not 1. The lowest claim decides as on the sampled path: opus's own
    /// weekly passed eight days ago (six days left, 7/6) wins for opus, in either claim; haiku does not read it. An hour
    /// of the new week left: 168, held at the ceiling.
    func testNoSampleWithAPassedWeeklyResetIsTheRolledOverWeek() {
        let r = Int(t0) - 2 * 86_400
        let p = unsampled(["seven_day": r, "seven_day_opus": r])
        XCTAssertTrue(p.isFinite)
        XCTAssertGreaterThan(p, 1)
        XCTAssertLessThanOrEqual(p, AgentPoolCore.weekPaceCeiling)
        XCTAssertEqual(p, 1.4, accuracy: 1e-9)
        XCTAssertEqual(p, pace(0.9, reset: r, at: t0 - 3 * 86_400), "the sampled roll for the same reset and now")
        let both = ["seven_day": r, "seven_day_opus": Int(t0) - 8 * 86_400]
        XCTAssertEqual(unsampled(both), 604_800.0 / 518_400, accuracy: 1e-9, "the lowest claim: 7/6")
        XCTAssertEqual(unsampled(both, model: "claude-haiku-5"), 1.4, accuracy: 1e-9, "haiku reads seven_day only")
        let first = ["seven_day": Int(t0) - 8 * 86_400, "seven_day_opus": r]
        XCTAssertEqual(unsampled(first), 604_800.0 / 518_400, accuracy: 1e-9, "the lowest claim first in the order: 7/6, not 1.4")
        XCTAssertEqual(unsampled(["seven_day": Int(t0) - 7 * 86_400 + 3_600]), AgentPoolCore.weekPaceCeiling, "168, held at 4")
    }

    /// No sample and nothing rolled over keeps the parent's 1: no account, no resets, only a passed five-hour reset, every
    /// weekly reset still ahead, a non-finite clock.
    func testNoSampleWithoutAPassedWeeklyResetStaysOne() {
        XCTAssertEqual(AgentPoolCore.weekPace(nil, nil, model: opus, now: t0), 1, "no account")
        XCTAssertEqual(unsampled([:]), 1, "no reset")
        XCTAssertEqual(unsampled([AgentPoolCore.fiveHour: Int(t0) - 3_600]), 1, "the five-hour claim is not the week")
    }

    func testNoSampleWithTheWeeklyResetAheadStaysOne() {
        XCTAssertEqual(unsampled(["seven_day": Int(t0) + 86_400, "seven_day_opus": Int(t0) + 86_400]), 1, "a reset ahead")
        XCTAssertEqual(unsampled(["seven_day": Int(t0) + 1]), 1, "a second ahead")
        XCTAssertEqual(unsampled(["seven_day": Int(t0) - 86_400], now: .nan), 1, "a NaN clock")
        XCTAssertEqual(unsampled(["seven_day": Int(t0) - 86_400], now: .infinity), 1, "an infinite clock")
    }

    /// The reported fault after a relaunch: B (standard, 1 $/pt) took no reply since launch, so it has no sample; its
    /// five-hour reset passed (its window reads 0) and its weekly one four days ago (three days of the new week left:
    /// 7/3). A (premium, 5 $/pt) at 44% of its five-hour window, on pace, one live session: 0.56 x 5 / 2 = 1.4. Before,
    /// B scored 1 x 1 and lost to A every time, so it was never sampled again; now 7/3 wins, and the pin.
    func testUnsampledStandardSeatWhoseWeekRolledOverBeatsAPremiumSeatAt44Percent() {
        let st = weekly(pool([orgA, orgB], rows: [orgA: row(cap: 1.25, util: 0.44), orgB: row(util: 0.3, reset: t0 - 60)],
                             resets: [orgB: Int(t0) - 60], pins: sessions(1, on: orgA)),
                        [orgA: Int(t0) + 432_000, orgB: Int(t0) - 4 * 86_400])
        let usage = [orgA: sample(["five_hour": 0.44, "seven_day": 2.0 / 7])]
        XCTAssertTrue(usage[orgB] == nil)
        XCTAssertEqual(AgentPoolCore.weekPace(st.accounts[orgA], usage[orgA], model: opus, now: t0), 1, accuracy: 1e-9)
        XCTAssertEqual(AgentPoolCore.weekPace(st.accounts[orgB], nil, model: opus, now: t0), 7.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(AgentPoolCore.place(st, model: opus, exclude: [], now: t0, usage: usage), orgB)
        let r = AgentPoolCore.route(st, key: "sess-example-2/", quotaCheck: false, model: opus, exclude: [], now: t0, usage: usage)
        XCTAssertEqual(r.account, orgB)
        XCTAssertFalse(r.followed)
        XCTAssertEqual(r.state.pins["sess-example-2/"]?.account, orgB)
        var ahead = st
        ahead.accounts[orgB]?.reset["seven_day"] = Int(t0) + 259_200
        XCTAssertEqual(AgentPoolCore.place(ahead, model: opus, exclude: [], now: t0, usage: usage), orgA,
                       "B's weekly reset still ahead and no sample: pace 1, A as before")
    }
}
