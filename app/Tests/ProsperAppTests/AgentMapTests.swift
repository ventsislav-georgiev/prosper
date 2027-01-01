import AppKit
import Combine
import ProsperDCH
import SwiftUI
import XCTest
@testable import ProsperApp

// #2912: the agents map's slots, drops, words, arrows, its model with a reader and a clock of the row's own, and its
// drawing off screen (no window is shown). Sessions are made up. Of the life cycle rows, "failed rollback" and "foreign
// signer" do not apply: the map writes nothing and loads no code.

private func mKey(_ name: String) -> AgentSessionKey { AgentSessionKey(dir: "/d", name: name) }

private func mRow(_ name: String, group: String = "", state: AgentState = .working, fresh: Bool = true, questions: Int = 0,
                  harness: String = "claude", pooled: Bool = false) -> AgentMapRow {
    AgentMapRow(key: mKey(name), sessionID: "id-" + name, harness: harness, group: group, title: name, state: state, fresh: fresh,
                questions: questions, isPooled: pooled)
}

private func mRows(_ n: Int, group: String = "") -> [AgentMapRow] { (0..<n).map { mRow("s\($0)", group: group) } }

/// A pool whose answers come when the row says, and a clock that stands still.
@MainActor private final class MapRig {
    /// Held by an open reader alone.
    final class Token {}
    final class Wait {
        let delay: TimeInterval, fire: @MainActor @Sendable () -> Void
        var isOn = true
        init(_ delay: TimeInterval, _ fire: @escaping @MainActor @Sendable () -> Void) { self.delay = delay; self.fire = fire }
    }

    var time = 1_000_000.0
    var isOn = true
    var levels: [AgentMapLevel] = []
    private(set) var asked: [[AgentMapSession]] = []
    private(set) var levelReads = 0, opened = 0, closed = 0
    private(set) var waits: [Wait] = []
    private(set) weak var token: Token?
    private var gates: [AsyncStream<AgentMapUseAnswer?>.Continuation] = []

    var timers: [TimeInterval] { waits.filter(\.isOn).map(\.delay) }

    func model() -> AgentMapModel {
        AgentMapModel(pool: { self.isOn ? self.pool : nil }, power: MapPowerFake().power, now: { self.time }, after: { delay, fire in
            let w = Wait(delay, fire)
            self.waits.append(w)
            return AnyCancellable { w.isOn = false }
        })
    }

    private var pool: AgentMapPool {
        AgentMapPool(open: {
            self.opened += 1
            let token = Token()
            self.token = token
            return AgentMapReader(read: { sessions, _ in
                _ = token
                self.asked.append(sessions)
                let (stream, gate) = AsyncStream<AgentMapUseAnswer?>.makeStream()
                self.gates.append(gate)
                return Task { for await a in stream { return a }; return nil }
            }, close: { self.closed += 1 })
        }, levels: { _ in self.levelReads += 1; return self.levels })
    }

    /// Answers the read number `i` and lets everything that waits for it run.
    func answer(_ i: Int, _ use: [String: AgentMapUse]?, isOld: Bool = false) async {
        guard gates.indices.contains(i) else { return XCTFail("no read \(i)") }
        gates[i].yield(use.map { AgentMapUseAnswer(use: $0, at: time, isOld: isOld) })
        gates[i].finish()
        for _ in 0..<200 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    /// Runs the timer that is on, at its time.
    func fire() {
        guard let w = waits.last, w.isOn else { return XCTFail("no timer is on") }
        time += w.delay
        w.isOn = false
        w.fire()
    }
}

@MainActor
final class AgentMapTests: XCTestCase {
    // MARK: Slots

    func testColumnsAndSlotSizes() {
        XCTAssertEqual([1, 2, 3, 4, 5, 8, 10, 11, 40, 41].map(AgentMapSlots.columns(for:)), [1, 2, 3, 4, 4, 4, 4, 5, 8, 9])
        XCTAssertEqual(AgentMapSlots.columns(for: 0), 1)
        let size = CGSize(width: 1040, height: 620)
        func grid(_ n: Int) -> AgentMapGrid { AgentMapGrid(slots: n, columns: AgentMapSlots.columns(for: n), in: size) }
        XCTAssertEqual(grid(1).slot, CGSize(width: 320, height: 320), "one session does not fill the window")
        XCTAssertEqual(grid(1).frame(0).midX, 520, "in the middle")
        XCTAssertEqual([grid(8).columns, grid(8).rows], [4, 2])
        XCTAssertEqual([grid(40).columns, grid(40).rows], [8, 5])
        XCTAssertEqual([grid(41).columns, grid(41).rows], [9, 5])
        for n in [1, 8, 40, 41] {
            let g = grid(n)
            XCTAssertFalse(g.scrolls, "\(n)")
            for i in 0..<n { XCTAssertTrue(CGRect(origin: .zero, size: size).contains(g.frame(i)), "\(n): slot \(i)") }
        }
        // Too small a window: the least size, fewer columns, and it scrolls down only.
        let small = AgentMapGrid(slots: 40, columns: 8, in: CGSize(width: 500, height: 300))
        XCTAssertEqual(small.slot.height, 84)
        XCTAssertGreaterThanOrEqual(small.slot.width, 104)
        XCTAssertEqual([small.columns, small.rows], [4, 10])
        XCTAssertTrue(small.scrolls)
        XCTAssertLessThanOrEqual(small.content.width, 500)
        // The UI size counts.
        let big = AgentMapGrid(slots: 40, columns: 8, in: CGSize(width: 500, height: 300), scale: 1.5)
        XCTAssertEqual(big.slot.height, 126)
        // Before the view knows its size.
        XCTAssertEqual(AgentMapGrid(slots: 8, columns: 4, in: .zero).columns, 1)
        XCTAssertEqual(AgentMapGrid(slots: 8, columns: 4, in: CGSize(width: CGFloat.infinity, height: .nan)).columns, 1)
    }

    func testOrderIsTheGroupsThenFirstSeen() {
        var s = AgentMapSlots()
        s.take([mRow("web"), mRow("api"), mRow("docs", group: "g1")])
        XCTAssertEqual(s.keys, [mKey("web"), mKey("api"), mKey("docs")])
        // The list's own order, a state and a second row of one key change nothing.
        s.take([mRow("api", state: .blocked), mRow("api"), mRow("web"), mRow("docs", group: "g1")])
        XCTAssertEqual(s.keys, [mKey("web"), mKey("api"), mKey("docs")])
        // New in the main list: the next free slot, not the main list's end.
        s.take([mRow("web"), mRow("api"), mRow("ios"), mRow("docs", group: "g1")])
        XCTAssertEqual(s.keys, [mKey("web"), mKey("api"), mKey("docs"), mKey("ios")])
        XCTAssertEqual(s.columns, 4, "one row grows to four")
        // A session changes its group: all move once, in order.
        s.take([mRow("web", group: "g1"), mRow("api"), mRow("ios"), mRow("docs", group: "g1")].sorted { $0.group < $1.group })
        XCTAssertEqual(s.keys, [mKey("api"), mKey("ios"), mKey("web"), mKey("docs")])
        // The groups change their order: the same.
        s.take([mRow("web", group: "g1"), mRow("docs", group: "g1"), mRow("api"), mRow("ios")])
        XCTAssertEqual(s.keys, [mKey("web"), mKey("docs"), mKey("api"), mKey("ios")])
    }

    func testAnEndedSessionLeavesItsSlotEmptyUntilAQuarterIs() {
        var s = AgentMapSlots()
        let all = mRows(8)
        s.take(all)
        XCTAssertEqual(s.columns, 4)
        s.take(all.filter { $0.title != "s2" })
        XCTAssertEqual(s.keys, (0..<8).map { $0 == 2 ? nil : mKey("s\($0)") }, "nobody moves")
        s.take(all.filter { $0.title != "s2" } + [mRow("new")])
        XCTAssertEqual(s.keys, (0..<8).map { $0 == 2 ? mKey("new") : mKey("s\($0)") }, "the free slot is taken")
        s.take(all.filter { !["s2", "s5"].contains($0.title) } + [mRow("new")])
        XCTAssertEqual(s.keys.count, 8, "one of eight is empty")
        s.take(all.filter { !["s2", "s5", "s0"].contains($0.title) } + [mRow("new")])
        XCTAssertEqual(s.keys, ["s1", "s3", "s4", "s6", "s7", "new"].map(mKey), "two of eight: all move once, first seen first")
        s.take([])
        XCTAssertEqual(s.keys, [])
        // Past the laid out rows there are more rows, not more columns.
        s.take(mRows(8))
        s.take(mRows(41))
        XCTAssertEqual(s.columns, 4)
        XCTAssertEqual(s.keys, (0..<41).map { mKey("s\($0)") })
    }

    func testTheListIsTheSidebarsWithoutNeedsYou() {
        func session(_ name: String, state: String = "working", agent: String? = "claude", dir: String = "/d", group: String? = nil,
                     block: DchListRow.Block? = nil) -> AgentSession {
            var s = AgentSession(key: AgentSessionKey(dir: dir, name: name), alias: "", activity: 0, state: AgentState(dch: state), agents: 0,
                                 claudeSessionID: agent == "claude" ? "id-" + name : nil, block: block)
            s.agent = agent
            s.group = group
            if agent == "codex" { s.usage = DchListRow.Usage(source: .codex, models: []) }
            return s
        }
        var asks = session("api", state: "blocked")
        asks.questions = 2
        asks.fresh = false
        let list = [session("web-qa"), session("web", state: "a word of tomorrow"), asks, session("docs", agent: "codex"), session("sh", agent: ""),
                    session("far", dir: "@other"), session("page", agent: "", block: DchListRow.Block(type: "web", title: "Preview", beside: "api"))]
        let groups = SessionGroup.sidekicks("-qa")
        let rows = AgentMapRow.list(list, groups: groups, blocks: true) { $0.name == "web" }
        XCTAssertEqual(rows.map { $0.usage?.models.count }, [nil, nil, 0, nil, nil, nil])
        XCTAssertEqual(rows.map(\.title), ["api", "Preview", "docs", "sh", "web", "web-qa"], "by name, a block after its agent, not another Mac's")
        XCTAssertEqual(rows.map(\.group), ["", "", "", "", "", SessionGroup.sidekicksID])
        XCTAssertEqual(rows.map(\.harness), ["claude", "", "codex", "", "claude", "claude"])
        XCTAssertEqual(rows.map(\.sessionID), ["id-api", "", "", "", "id-web", "id-web-qa"])
        XCTAssertEqual(rows.map(\.isPooled), [false, false, false, false, true, false])
        XCTAssertEqual(rows.map(\.questions), [2, 0, 0, 0, 0, 0])
        XCTAssertEqual(rows.map(\.fresh), [false, true, true, true, true, true])
        XCTAssertEqual(rows.first { $0.title == "web" }?.state?.label, "Idle", "an unknown word reads as Idle, as in the sidebar")
        XCTAssertEqual(AgentMapRow.list(list, groups: groups).map(\.title), ["api", "docs", "page", "sh", "web", "web-qa"], "blocks off: a row like others")
    }

    // MARK: Arrows

    func testTheNextSlotByArrow() {
        // 4 columns:  0 1 . 3 / . . . . / 8 . . . / . 13
        var taken = Array(repeating: false, count: 14)
        for i in [0, 1, 3, 8, 13] { taken[i] = true }
        func go(_ a: AgentMapArrow, _ from: Int?) -> Int? { a.next(from: from, taken: taken, columns: 4) }
        XCTAssertEqual(AgentMapArrow.allCases.map { go($0, nil) }, [0, 0, 0, 0], "none selected: the first")
        XCTAssertEqual(go(.right, 1), 3, "over the empty one")
        XCTAssertEqual(go(.left, 3), 1)
        XCTAssertEqual(go(.left, 0), 0, "edges stay")
        XCTAssertEqual(go(.right, 3), 3)
        XCTAssertEqual(go(.up, 3), 3)
        XCTAssertEqual(go(.down, 13), 13)
        XCTAssertEqual(go(.right, 8), 8, "never into another row")
        XCTAssertEqual(go(.down, 3), 8, "over an empty row, to the nearest there is")
        XCTAssertEqual(go(.down, 8), 13)
        XCTAssertEqual(go(.up, 13), 8)
        XCTAssertEqual(go(.up, 8), 0)
        XCTAssertEqual(go(.right, 99), 0, "a slot that is gone: the first")
        XCTAssertNil(AgentMapArrow.down.next(from: nil, taken: [], columns: 4))
        XCTAssertNil(AgentMapArrow.down.next(from: 0, taken: [false], columns: 0))
    }

    // MARK: Drops

    func testTheAreaFollowsTheShare() {
        XCTAssertEqual(AgentMapDrops.area(0.4, largest: 0.4), 1)
        XCTAssertEqual(AgentMapDrops.area(0.2, largest: 0.4), 0.58, accuracy: 1e-9)
        XCTAssertEqual(AgentMapDrops.area(0, largest: 0.4), 0.16)
        XCTAssertEqual(AgentMapDrops.area(.nan, largest: 0.4), 0.16)
        XCTAssertEqual(AgentMapDrops.area(0.1, largest: 0), 0.16)
    }

    func testADropChangesAtMostEveryTenSecondsAndOnlyByMoreThanAStep() {
        let a = mKey("a"), b = mKey("b"), c = mKey("c")
        var d = AgentMapDrops()
        func take(_ share: Double, _ now: Double) -> Double? {
            d.take([a: .share(0.5), b: .share(share), c: .noUseToday, mKey("x"): .notKnown], now: now)
            return d.area(b)
        }
        func want(_ share: Double) -> Double { AgentMapDrops.area(share, largest: 0.5) }
        XCTAssertEqual(take(0.1, 100), want(0.1))
        XCTAssertEqual(d.area(a), 1)
        XCTAssertEqual(d.area(c), 0.16, "no use today is the least drop")
        XCTAssertNil(d.area(mKey("x")), "no number, no drop")
        XCTAssertEqual(take(0.4, 109.9), want(0.1), "too soon")
        XCTAssertEqual(take(0.4, 110), want(0.4))
        XCTAssertEqual(take(0.42, 200), want(0.4), "0.034 of the slot")
        XCTAssertEqual(take(0.44, 300), want(0.44), "two small ones together are over the step")
        XCTAssertEqual(take(0.1, 50), want(0.1), "a clock set back holds nothing")
        d.take([a: .share(0.5)], now: 60)
        XCTAssertNil(d.area(b), "gone with its session")
    }

    // MARK: Words

    func testTheWordsOfStateAndUse() {
        XCTAssertEqual(["blocked", "working", "done", "idle", "", "a word of tomorrow"].map { AgentState(dch: $0).label },
                       ["Needs input", "Working", "Done", "Idle", "Idle", "Idle"])
        XCTAssertEqual(Set(AgentState.allCases.map(AgentMapLook.symbol)).count, 4, "a mark of its own for each, Done and Idle too")
        for s in AgentState.allCases {
            XCTAssertTrue(NSImage(systemSymbolName: AgentMapLook.symbol(s), accessibilityDescription: nil) != nil, "\(s)")
        }
        let uses: [(AgentMapUse, String, String, String)] = [
            (.share(0.38), "38% of the use seen today", "38% of use", "38 percent of the use seen today"),
            (.share(1), "100% of the use seen today", "100% of use", "100 percent of the use seen today"),
            (.share(0.998), "99% of the use seen today", "99% of use", "99 percent of the use seen today"),
            (.share(0.004), "Under 1% of the use seen today", "Under 1%", "Under 1 percent of the use seen today"),
            (.noUseToday, "No use today", "No use today", "No use today"),
            (.notKnown, "Use not known", "Use not known", "Use not known"),
            (.share(.nan), "No use today", "No use today", "No use today"),
        ]
        for (u, long, short, spoken) in uses {
            XCTAssertEqual(AgentMapWords.use(u), long)
            XCTAssertEqual(AgentMapWords.use(u, short: true), short)
            XCTAssertEqual(AgentMapWords.use(u, spoken: true), spoken)
        }
        XCTAssertEqual([0, -3, 1, 2, 99, 100, .max].map(AgentMapWords.badge), [nil, nil, "1", "2", "99", "99+", "99+"])
    }

    func testTheSentenceVoiceOverReads() {
        func tile(_ use: AgentMapUse, _ state: AgentState = .blocked, fresh: Bool = true, questions: Int = 0) -> String {
            AgentMapWords.spoken(AgentMapTile(key: mKey("api"), slot: 0, title: "api", state: state, fresh: fresh, questions: questions, use: use, area: nil))
        }
        XCTAssertEqual(tile(.share(0.38), questions: 2), "api, Needs input, 2 questions, 38 percent of the use seen today")
        XCTAssertEqual(tile(.noUseToday, .done, questions: 1), "api, Done, 1 question, no use today")
        XCTAssertEqual(tile(.notKnown, .idle, fresh: false), "api, Idle, use not known, not up to date")
    }

    func testTheWordsOfTheLevel() {
        func level(_ free: Double?, _ known: Int, _ accounts: Int, _ age: Double?) -> AgentMapLevel {
            AgentMapLevel(harness: "claude", title: "Claude", free: free, known: known, accounts: accounts, age: age)
        }
        let rows: [(AgentMapLevel, String)] = [
            (level(0.62, 4, 5, 60), "Week: 62% free, 4 of 5 accounts known"),
            (level(0.62, 4, 5, 3600), "Week: 62% free, 4 of 5 accounts known"),
            (level(0.81, 1, 1, 3 * 3600 + 5), "Week: 81% free, 1 of 1 account known, read 3 h ago"),
            (level(0.5, 2, 2, 50 * 3600), "Week: 50% free, 2 of 2 accounts known, read 2 days ago"),
            (level(0, 2, 2, nil), "Week: 0% free, 2 of 2 accounts known"),
            (level(0.004, 1, 2, nil), "Week: under 1% free, 1 of 2 accounts known"),
            (level(nil, 0, 3, nil), "Not known yet"),
        ]
        for (l, words) in rows { XCTAssertEqual(AgentMapWords.level(l), words) }
        XCTAssertEqual([-1, 0, 0.62, 1, 2, .nan].map { AgentMapLiquid.height($0, in: 100) }, [0, 0, 62, 100, 100, 0])
        XCTAssertEqual(AgentMapLook.motion(reduceMotion: true), nil, "Reduce Motion: at once")
        XCTAssertNotNil(AgentMapLook.motion(reduceMotion: false))
    }

    // MARK: The model

    func testItAsksAtOpenAndThenEveryTenSecondsWhileItIsOnShow() async {
        let rig = MapRig()
        rig.levels = [AgentMapLevel(harness: "claude", title: "Claude", free: 0.5, known: 1, accounts: 1, age: 1),
                      AgentMapLevel(harness: "codex", title: "Codex", free: nil, known: 0, accounts: 2, age: nil)]
        let m = rig.model()
        XCTAssertEqual([rig.opened, rig.asked.count, rig.timers.count], [0, 0, 0], "nothing before it opens")
        m.open([mRow("api", pooled: true), mRow("web", harness: "codex"), AgentMapRow(key: mKey("sh"), title: "sh", state: .idle)])
        XCTAssertEqual(rig.asked, [[AgentMapSession(id: "id-api", harness: "claude", isPooled: true), AgentMapSession(id: "id-web", harness: "codex")]],
                       "a session without an id is not asked about")
        XCTAssertEqual(m.shown.levels, rig.levels, "both kinds, before the first answer")
        XCTAssertEqual(m.shown.tiles.map(\.use), [.notKnown, .notKnown, .notKnown])
        XCTAssertEqual(rig.timers, [], "one read at a time")
        await rig.answer(0, ["id-api": .share(1), "id-web": .notKnown])
        XCTAssertEqual(m.shown.tiles.map(\.use), [.share(1), .notKnown, .notKnown])
        XCTAssertEqual(m.shown.tiles.map(\.area), [1, nil, nil])
        XCTAssertEqual(rig.timers, [10])
        rig.fire()
        XCTAssertEqual([rig.asked.count, rig.levelReads, rig.opened], [2, 2, 1], "the same reader")
        // A slow answer: the next read is due ten seconds after the last was asked for, not after it came.
        rig.time += 7
        await rig.answer(1, ["id-api": .share(1)], isOld: true)
        XCTAssertTrue(m.shown.useIsOld)
        XCTAssertEqual(rig.timers, [3])
        rig.fire()
        rig.time += 60
        await rig.answer(2, nil)
        XCTAssertEqual(m.shown.tiles.first?.use, .share(1), "a read without an answer changes nothing")
        XCTAssertEqual(rig.asked.count, 4, "overdue: at once")
        m.close()
    }

    func testASlowFirstReadDoesNotHoldItsDropsThroughTheSecond() async {
        let rig = MapRig(), m = rig.model()
        m.open(mRows(2))
        rig.time += 0.3
        await rig.answer(0, ["id-s0": .share(0.1), "id-s1": .share(0.4)])
        XCTAssertEqual(m.shown.tiles.map(\.area), [AgentMapDrops.area(0.1, largest: 0.4), 1])
        rig.fire()
        await rig.answer(1, ["id-s0": .share(0.4), "id-s1": .share(0.1)])
        XCTAssertEqual(m.shown.tiles.map(\.use), [.share(0.4), .share(0.1)])
        XCTAssertEqual(m.shown.tiles.map(\.area), [1, AgentMapDrops.area(0.1, largest: 0.4)], "the drops follow the words")
        m.close()
    }

    func testASessionWhoseKeyChangedHasTheDropOfItsNumberAtOnce() async {
        let rig = MapRig(), m = rig.model()
        m.open(mRows(2))
        await rig.answer(0, ["id-s0": .share(0.2), "id-s1": .share(0.4)])
        var rows = mRows(2)
        rows[0].key = mKey("renamed")
        m.update(rows)
        let tile = m.shown.tiles.first { $0.key == mKey("renamed") }
        XCTAssertEqual(tile?.use, .share(0.2), "its number is known by its session")
        XCTAssertEqual(tile?.area ?? 0, 0.58, accuracy: 1e-9, "its own drop, not the least one")
        XCTAssertEqual(m.shown.tiles.first { $0.key == mKey("s1") }?.area, 1, "the others stay")
        XCTAssertEqual(rig.asked.count, 1, "without a read")
        m.update(rows + [mRow("new")])
        let new = m.shown.tiles.first { $0.key == mKey("new") }
        XCTAssertTrue(new?.use == .notKnown && new?.area == nil, "no number: the ring")
        m.close()
    }

    /// Hosted alone, so nothing above it draws it again.
    func testAVesselFollowsTheThemeAndTheSizeByItself() {
        let before = ThemeRuntime.scale
        defer { ThemeStore.shared.setScale(before) }
        ThemeStore.shared.setScale(1)
        let level = AgentMapLevel(harness: "claude", title: "Claude", free: 0.5, known: 1, accounts: 1, age: 1)
        let (win, host) = AXTreeSupport.hosted(AgentMapVessel(level: level, still: true).fixedSize(), CGSize(width: 400, height: 500))
        defer { win.contentView = nil; win.close() }
        func width() -> CGFloat {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            return host.fittingSize.width
        }
        let small = width()
        XCTAssertGreaterThan(small, 0)
        ThemeStore.shared.setScale(1.3)
        XCTAssertGreaterThan(width(), small, "drawn again at the new size")
    }

    func testANewNumberMovesNoSlot() async {
        let rig = MapRig()
        let m = rig.model(), rows = mRows(8)
        m.open(rows)
        await rig.answer(0, Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.sessionID, .share(Double($0 + 1) / 36)) }))
        let before = m.shown
        XCTAssertEqual(before.tiles.map(\.slot), Array(0..<8))
        rig.fire()
        await rig.answer(1, Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.sessionID, .share(Double(8 - $0) / 36)) }))
        XCTAssertNotEqual(m.shown.tiles.map(\.area), before.tiles.map(\.area))
        XCTAssertEqual(m.shown.tiles.map(\.key), before.tiles.map(\.key))
        XCTAssertEqual(m.shown.tiles.map(\.slot), before.tiles.map(\.slot))
        XCTAssertEqual(m.shown.columns, 4)
        // A session with a new id (/clear) has no number until the next read.
        var cleared = rows
        cleared[0].sessionID = "id-other"
        m.update(cleared)
        XCTAssertEqual(m.shown.tiles.first?.use, .notKnown)
        XCTAssertTrue(m.shown.tiles.first.map { $0.area == nil } ?? false)
        XCTAssertEqual(rig.asked.count, 2, "a new list reads nothing")
        m.close()
    }

    func testHiddenMeansNoReadAndNoTimer() async {
        let rig = MapRig()
        let m = rig.model()
        m.open(mRows(2), shown: false)
        XCTAssertEqual([rig.asked.count, rig.levelReads, rig.timers.count], [0, 0, 0])
        XCTAssertEqual(m.shown.tiles.count, 2, "the tiles are there")
        m.setShown(true)
        XCTAssertEqual(rig.asked.count, 1, "seen: at once")
        await rig.answer(0, [:])
        m.setShown(false)
        XCTAssertEqual(rig.timers, [], "hidden while it waits")
        rig.time += 4
        m.setShown(true)
        XCTAssertEqual(rig.timers, [6], "not sooner than ten seconds after the last")
        rig.fire()
        m.setShown(false)   // hidden during a read
        await rig.answer(1, ["id-s0": .share(1)])
        XCTAssertEqual(rig.timers, [])
        XCTAssertEqual(rig.asked.count, 2)
        rig.time -= 5000   // the clock is set back while it is hidden
        m.setShown(true)
        XCTAssertEqual(rig.timers, [10])
        m.close()
    }

    func testClosedBeforeDuringAndAfterARead() async {
        let rig = MapRig()
        rig.levels = [AgentMapLevel(harness: "claude", title: "Claude", free: 0.5, known: 1, accounts: 1, age: 1)]
        let m = rig.model()
        // Before: never on show, so nothing was opened.
        m.open(mRows(2), shown: false)
        m.close()
        XCTAssertEqual([rig.opened, rig.closed], [0, 0])
        // During: the late answer changes nothing.
        m.open(mRows(2))
        m.select(mKey("s1"))
        XCTAssertTrue(rig.token != nil)
        m.close()
        XCTAssertEqual([rig.opened, rig.closed], [1, 1])
        XCTAssertTrue(rig.token == nil, "the reader is let go")
        await rig.answer(0, ["id-s0": .share(1)], isOld: true)
        XCTAssertEqual(m.shown, AgentMapModel.Shown())
        XCTAssertNil(m.selected)
        XCTAssertEqual(rig.timers, [])
        // Closed and opened again during a read: the first one's answer is not the second one's.
        m.open(mRows(2))
        m.close()
        m.open(mRows(2))
        await rig.answer(1, ["id-s0": .share(1)], isOld: true)
        XCTAssertEqual(m.shown.tiles.map(\.use), [.notKnown, .notKnown])
        XCTAssertFalse(m.shown.useIsOld)
        XCTAssertEqual(rig.timers, [], "its own read is still under way")
        await rig.answer(2, ["id-s0": .share(1)])
        XCTAssertEqual(m.shown.tiles.map(\.use), [.share(1), .notKnown])
        // After: all of it goes, and nothing starts it but a new opening.
        m.close()
        m.close()
        XCTAssertEqual([rig.opened, rig.closed], [3, 3], "each reader is closed once")
        XCTAssertEqual(m.shown, AgentMapModel.Shown())
        m.update(mRows(3))
        m.setShown(true)
        XCTAssertEqual(m.shown, AgentMapModel.Shown())
        XCTAssertEqual(rig.timers, [])
        XCTAssertEqual(rig.asked.count, 3)
        XCTAssertTrue(rig.token == nil)
    }

    func testLettingGoOfTheModelEndsItsReadAndItsTimer() async {
        let rig = MapRig()
        var m: AgentMapModel? = rig.model()
        weak let gone = m
        m?.open(mRows(1))
        XCTAssertTrue(rig.token != nil)
        m = nil
        XCTAssertTrue(gone == nil, "a read under way does not hold it")
        XCTAssertTrue(rig.token == nil, "and its reader goes with it")
        await rig.answer(0, [:])
        XCTAssertEqual(rig.timers, [])
        m = rig.model()
        m?.open(mRows(1))
        await rig.answer(1, [:])
        XCTAssertEqual(rig.timers, [10])
        m = nil
        XCTAssertEqual(rig.timers, [], "the timer goes with it")
    }

    func testThePoolOffAndTurnedOffWhileOpen() async {
        let rig = MapRig()
        rig.levels = [AgentMapLevel(harness: "claude", title: "Claude", free: 0.5, known: 1, accounts: 1, age: 1)]
        rig.isOn = false
        let m = rig.model()
        m.open(mRows(1))
        XCTAssertTrue(m.shown.poolIsOff)
        XCTAssertEqual(m.shown.levels, [])
        XCTAssertEqual([rig.opened, rig.asked.count], [0, 0])
        rig.isOn = true
        rig.fire()
        XCTAssertFalse(m.shown.poolIsOff)
        XCTAssertEqual(m.shown.levels, rig.levels)
        await rig.answer(0, ["id-s0": .share(1)])
        XCTAssertEqual(m.shown.tiles.first?.use, .share(1))
        rig.isOn = false
        rig.fire()
        XCTAssertTrue(m.shown.poolIsOff)
        XCTAssertEqual(m.shown.levels, [])
        XCTAssertEqual(m.shown.tiles.first?.use, .notKnown, "nothing is known any more")
        XCTAssertEqual([rig.opened, rig.closed], [1, 1])
        XCTAssertTrue(AgentMapWords.poolOff.contains("Account Pool"))
        m.close()
        XCTAssertEqual(rig.closed, 1)
    }

    /// #3227: dch's own count of a session goes to the reader, also of one without an id (Codex).
    func testWhatDchCountedIsAskedAboutToo() async {
        let rig = MapRig(), m = rig.model()
        let used = DchListRow.Usage(source: .codex, models: [.init(name: "gpt-5", output: 10)])
        let codex = AgentMapRow(key: mKey("web"), harness: "codex", title: "web", state: .idle, usage: used)
        m.open([mRow("api"), codex, AgentMapRow(key: mKey("docs"), harness: "codex", title: "docs", state: .idle)])
        XCTAssertEqual(rig.asked, [[AgentMapSession(id: "id-api", harness: "claude"), AgentMapSession(id: codex.useID, harness: "codex", usage: used)]],
                       "neither an id nor a count: not asked about")
        XCTAssertNotEqual(codex.useID, AgentMapRow(key: AgentSessionKey(dir: "/other", name: "web"), title: "web", state: .idle).useID)
        await rig.answer(0, ["id-api": .share(0.25), codex.useID: .share(0.75)])
        XCTAssertEqual(m.shown.tiles.map { AgentMapWords.use($0.use) }, ["25% of the use seen today", "75% of the use seen today", "Use not known"])
        XCTAssertEqual(m.shown.tiles.map { $0.area == nil }, [false, false, true])
        m.close()
    }

    /// #3595: a session found to go through the pool while the map is open is asked about at once, or right after the read under
    /// way; one that dch has no id for too. The same list again asks nothing.
    func testOneFoundToBePooledIsAskedAboutAtOnce() async {
        let rig = MapRig(), m = rig.model()
        var new = AgentMapRow(key: mKey("web"), harness: "claude", title: "web", state: .idle)
        m.open([mRow("api"), new])
        XCTAssertEqual(rig.asked.map { $0.map(\.id) }, [["id-api"]])
        new.isPooled = true
        m.update([mRow("api"), new])
        XCTAssertEqual(rig.asked.count, 1, "one read at a time")
        await rig.answer(0, ["id-api": .share(1)])
        XCTAssertEqual(rig.asked.count, 2, "right after it")
        XCTAssertEqual(rig.asked.last?.last, AgentMapSession(id: new.useID, harness: "claude", isPooled: true))
        await rig.answer(1, ["id-api": .share(1), new.useID: .noUseToday])
        XCTAssertEqual(m.shown.tiles.map { AgentMapWords.use($0.use) }, ["100% of the use seen today", "No use today"])
        XCTAssertEqual(rig.timers, [10])
        m.update([mRow("api", pooled: true), new])
        XCTAssertEqual(rig.asked.count, 3, "at once")
        await rig.answer(2, [:])
        m.update([mRow("api", state: .idle, pooled: true), new])
        XCTAssertEqual(rig.asked.count, 3, "known before: no read")
        m.setShown(false)
        m.update([mRow("api", state: .idle, pooled: true), new, mRow("docs", pooled: true)])
        XCTAssertEqual(rig.asked.count, 3, "hidden: no read")
        m.setShown(true)
        XCTAssertEqual(rig.asked.count, 4)
        m.close()
    }

    /// #3227: with the pool off dch's counts still make the tiles, each state in its own words; the levels stay away.
    func testThePoolOffStillShowsWhatDchCounted() {
        let rig = MapRig(), m = rig.model()
        rig.isOn = false
        rig.levels = [AgentMapLevel(harness: "claude", title: "Claude", free: 0.5, known: 1, accounts: 1, age: 1)]
        func row(_ name: String, _ out: Int?) -> AgentMapRow {
            var r = AgentMapRow(key: mKey(name), harness: "codex", title: name, state: .working)
            r.usage = out.map { DchListRow.Usage(source: .codex, models: $0 == 0 ? [] : [.init(name: "gpt-5", output: $0)]) }
            return r
        }
        m.open([row("api", 300), row("web", 100), row("docs", 0), row("cli", nil)])
        func words() -> [String] { m.shown.tiles.map { AgentMapWords.use($0.use) } }
        XCTAssertEqual(words(), ["75% of the use seen today", "25% of the use seen today", "No use today", "Use not known"])
        XCTAssertEqual(m.shown.tiles.map { $0.area.map { ($0 * 1000).rounded() } }, [1000, 440, 160, nil], "not known has no drop")
        XCTAssertEqual(m.shown.tiles.last.map { AgentMapWords.spoken($0) }, "cli, Working, use not known")
        XCTAssertTrue(m.shown.poolIsOff && m.shown.levels.isEmpty)
        XCTAssertEqual([rig.opened, rig.asked.count, rig.levelReads], [0, 0, 0])
        XCTAssertEqual(rig.timers, [10], "the same one timer")
        // New counts come with the next look, and a key that went away is not known, not none.
        m.update([row("api", nil), row("web", 100), row("docs", 0), row("cli", nil)])
        XCTAssertEqual(words().first, "75% of the use seen today", "a new list alone weighs nothing")
        rig.fire()
        XCTAssertEqual(words(), ["Use not known", "100% of the use seen today", "No use today", "Use not known"])
        XCTAssertEqual(m.shown.tiles.map(\.area), [nil, 1, AgentMapDrops.least, nil])
        XCTAssertFalse(AgentMapWords.poolOff.contains("use"), "the use is known without the pool")
        m.close()
    }

    func testTheArrowsSelectATile() {
        let rig = MapRig()
        let m = rig.model()
        m.open(mRows(8), shown: false)
        m.size = CGSize(width: 980, height: 620)
        m.move(.right)
        XCTAssertEqual(m.selected, mKey("s0"))
        m.move(.right)
        m.move(.down)
        XCTAssertEqual(m.selected, mKey("s5"))
        m.update(mRows(8).filter { $0.title != "s5" })
        XCTAssertNil(m.selected, "its session ended")
        m.select(mKey("s1"))
        m.move(.down)
        XCTAssertEqual(m.selected, mKey("s4"), "the slot below is empty: the nearest in that row")
        m.close()
        m.move(.down)
        XCTAssertNil(m.selected)
    }

    // MARK: The drawing

    private static let names = ["api", "api-qa", "web", "web-qa", "docs", "search", "ios", "android", "checkout-page-redesign", "cli"]

    /// Made-up sessions: every state, use, a badge, an old row, a long name.
    private func sample(_ n: Int) async -> AgentMapModel {
        let rig = MapRig(), states: [AgentState] = [.working, .blocked, .working, .done, .idle, .working, .done]
        rig.levels = [AgentMapLevel(harness: "claude", title: "Claude", free: 0.62, known: 4, accounts: 5, age: 60),
                      n > 8 ? AgentMapLevel(harness: "codex", title: "Codex", free: nil, known: 0, accounts: 2, age: nil)
                          : AgentMapLevel(harness: "codex", title: "Codex", free: 0.81, known: 2, accounts: 2, age: 3 * 3600 + 60)]
        let rows = (0..<n).map { i in
            mRow(Self.names[i % Self.names.count] + (i < Self.names.count ? "" : "-\(i / Self.names.count + 1)"), state: states[i % states.count],
                 fresh: i != 4, questions: i % 7 == 1 ? 2 : 0)
        }
        let m = rig.model()
        m.open(rows)
        let shares: [Double] = [0.32, 0.06, 0.09, 0.23, 0.03, 0.21, 0.004]
        var use: [String: AgentMapUse] = [:]
        for (i, r) in rows.enumerated() {
            if i % 9 == 7 { use[r.sessionID] = .notKnown } else if i % 11 == 6 { use[r.sessionID] = .noUseToday } else { use[r.sessionID] = .share(shares[i % 7]) }
        }
        await rig.answer(0, use)
        rig.waits.last?.isOn = false
        m.select(rows.last?.key)
        keep.append(rig)
        return m
    }
    private var keep: [MapRig] = []

    func testTheTilesAreButtonsWithOneSentenceEach() async {
        let m = await sample(8)
        var picked: [AgentSessionKey] = []
        let view = AgentMapView(map: m, pick: { picked.append($0) }, close: {})
        let want = m.shown.tiles.map(AgentMapWords.spoken)
        XCTAssertEqual(want.count, 8)
        let vessels = ["Claude, Week: 62% free, 4 of 5 accounts known", "Codex, Week: 81% free, 2 of 2 accounts known, read 3 h ago"]
        let tree = AXTreeSupport.tree(view, CGSize(width: 1160, height: 700)) { t in (want + vessels).allSatisfy { w in t.contains { $0.reads(w) } } }
        for w in want {
            let hits = tree.filter { $0.reads(w) }
            XCTAssertEqual(hits.map(\.role).filter { $0 == NSAccessibility.Role.button.rawValue }.count, 1, w)
        }
        for v in vessels {
            XCTAssertEqual(tree.filter { $0.reads(v) }.count, 1, "one element: \(tree.filter { $0.names.contains { $0.contains("Week") } })")
        }
        XCTAssertEqual(tree.filter { $0.selected && !$0.ignored }.map(\.label).filter { !$0.isEmpty }, want.suffix(1).map { $0 })
        XCTAssertEqual(picked, [], "drawing presses nothing")

        XCTAssertGreaterThan(m.size.width, 800, "the view told the model its room")
    }

    func testThePicturesOffScreen() async throws {
        let savedPalette = ThemeRuntime.palette, savedIC = ThemeRuntime.increaseContrast
        defer { ThemeRuntime.increaseContrast = savedIC; ThemeRuntime.palette = savedPalette }
        let daylight = try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" })
        let looks: [(String, ThemePalette, NSAppearance.Name, Bool)] = [
            ("dark", .default, .darkAqua, false), ("light", ThemePalette.load(for: daylight), .aqua, false),
            ("light-contrast", ThemePalette.load(for: daylight), .aqua, true), ("dark-contrast", .default, .darkAqua, true)]
        let folder = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        let size = CGSize(width: 1160, height: 700)
        func draw(_ m: AgentMapModel, _ name: String, _ appearance: NSAppearance.Name) throws -> Data {
            let (win, host) = AXTreeSupport.hosted(AgentMapView(map: m, pick: { _ in }, close: {}), size)
            defer { win.close() }
            win.appearance = NSAppearance(named: appearance)
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertFalse(win.isVisible)
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            if let folder { try png.write(to: folder.appendingPathComponent("map-\(name).png")) }
            return png
        }
        for n in [1, 8, 40] {
            let m = await sample(n)
            var pictures = Set<Data>()
            for (look, palette, appearance, contrast) in looks {
                ThemeRuntime.palette = palette
                ThemeRuntime.increaseContrast = contrast
                for s in AgentState.allCases {
                    XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(AgentMapLook.ink(s), Neon.card), 3, "\(look): \(s)")
                }
                pictures.insert(try draw(m, "\(n)-\(look)", appearance))
            }
            XCTAssertEqual(pictures.count, looks.count, "each look is drawn as its own")
        }
        ThemeRuntime.palette = .default
        ThemeRuntime.increaseContrast = false
        let rig = MapRig()
        rig.isOn = false
        let m = rig.model()
        m.open([])
        let empty = try draw(m, "empty-pool-off", .darkAqua)
        XCTAssertFalse(empty.isEmpty)
    }
}
