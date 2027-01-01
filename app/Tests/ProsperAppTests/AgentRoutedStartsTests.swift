import Combine
import Foundation
import ProsperDCH
import XCTest
@testable import ProsperAgentPool
@testable import ProsperApp
@testable import ProsperEngineKernel

// #3595: the kept starts through the pool, and what the agents map over the Agent Sessions window makes of them. dch's records
// and the pool are made up; the kept starts are in the tests' own defaults. Of the life cycle rows "foreign signer" does not
// apply (nothing signed is read) and "failed rollback" does not either (nothing is undone).

@MainActor
final class AgentRoutedStartsTests: XCTestCase {
    private let w = AgentWindowD1Tests()
    private let api = AgentSessionKey(dir: "/tmp/dch-test", name: "api")

    override func setUp() async throws {
        XCTAssertTrue(Preferences.defaults is XCTestDefaults, "the scratch suite, never the app's")
        AgentRoutedStarts.keep([])
        addTeardownBlock { @MainActor in AgentRoutedStarts.keep([]) }
    }

    private func start(_ key: AgentSessionKey, from: Double = 1000.4, to: Double = 1003.2) -> AgentRoutedStart {
        AgentRoutedStart(dir: key.dir, name: key.name, from: from, to: to)
    }

    private nonisolated static func record(_ key: AgentSessionKey, started: Double) -> DchHistoryRecord {
        DchHistoryRecord(key: key, started: started)
    }

    private func claude(_ name: String = "api", dir: String = "/tmp/dch-test", sid: String? = nil) -> AgentSession {
        var s = w.session(name, .idle, dir: dir, agent: "claude")
        s.claudeSessionID = sid
        return s
    }

    /// dch's records as the rows say, and how often they were read.
    private final class Records: @unchecked Sendable {
        private let lock = NSLock()
        private var _started: [AgentSessionKey: Double] = [:], _asked: [[String]] = [], _onMain = false
        var asked: [[String]] { lock.withLock { _asked } }
        var onMain: Bool { lock.withLock { _onMain } }
        func set(_ key: AgentSessionKey, _ started: Double?) { lock.withLock { _started[key] = started } }
        func read(_ s: [AgentSession]) -> [DchHistoryRecord] {
            lock.withLock {
                _asked.append(s.map(\.name))
                if Thread.isMainThread { _onMain = true }
                return s.compactMap { r in _started[r.key].map { AgentRoutedStartsTests.record(r.key, started: $0) } }
            }
        }
    }

    /// A visible window whose map asks a pool that has counted nobody, by the pool's own rule.
    private func window(_ sessions: [AgentSession], _ records: Records) -> (m: AgentWindowModel, store: AgentIslandStore) {
        let store = w.store(sessions), m = w.windowModel(store), island = AgentIslandController()
        island.readLiveRecords = { records.read($0) }
        m.island = { island }
        m.statsBins = { [] }
        m.statsAXPost = { _, _ in }
        m.makeMap = {
            AgentMapModel(pool: {
                AgentMapPool(open: {
                    AgentMapReader(read: { asked, _ in
                        Task { AgentMapUseAnswer(use: AgentMapUseSource.use(asked, reading: .nothing, pinned: []), at: 0, isOld: false) }
                    }, close: {})
                }, levels: { _ in [] })
            }, power: MapPowerFake().power, now: { 1_000_000 }, after: { _, _ in AnyCancellable {} })
        }
        m.setVisible(true)
        m.setMapOn(true)
        addTeardownBlock { @MainActor in m.close() }
        return (m, store)
    }

    private func words(_ m: AgentWindowModel) -> [String] { m.map?.shown.tiles.map { AgentMapWords.use($0.use) } ?? [] }

    /// Until the tiles say `want`; what they say then.
    private func said(_ m: AgentWindowModel, _ want: [String]) async -> [String] {
        for _ in 0..<5000 where words(m) != want { try? await Task.sleep(nanoseconds: 2_000_000) }
        return words(m)
    }

    private func until(_ done: () -> Bool) async {
        for _ in 0..<5000 where !done() { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    // MARK: The kept starts

    func testTheStoreOutlivesARestartAndHoldsOnlyTheStart() throws {
        let d: UserDefaults = XCTestDefaults(suiteName: "prosper-routed-\(UUID().uuidString)")!
        XCTAssertEqual(AgentRoutedStarts.kept(in: d), [])
        AgentRoutedStarts.began(api, start(api), in: d)
        AgentRoutedStarts.began(AgentSessionKey(dir: "/d", name: "web"), nil, in: d)
        let data = try XCTUnwrap(d.data(forKey: AgentRoutedStarts.storeKey))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]])
        XCTAssertEqual(plist.map { $0.keys.sorted() }, [["dir", "from", "name", "to"]], "no address, token or account")
        XCTAssertEqual(AgentRoutedStarts.kept(in: d), [start(api)])
        AgentRoutedStarts.began(api, start(api, from: 2000, to: 2001), in: d)
        XCTAssertEqual(AgentRoutedStarts.kept(in: d), [start(api, from: 2000, to: 2001)], "one for each session")
        AgentRoutedStarts.began(api, nil, in: d)
        XCTAssertTrue(d.object(forKey: AgentRoutedStarts.storeKey) == nil)
        d.set(Data("no list".utf8), forKey: AgentRoutedStarts.storeKey)
        XCTAssertEqual(AgentRoutedStarts.kept(in: d), [], "spoiled: nobody")
        let many = (0..<(AgentRoutedStarts.most + 5)).map { start(AgentSessionKey(dir: "/d", name: "s\($0)")) }
        AgentRoutedStarts.keep(many, in: d)
        XCTAssertEqual(AgentRoutedStarts.kept(in: d), Array(many.suffix(AgentRoutedStarts.most)), "the oldest go")
    }

    func testAStartIsOfTheSessionThatBeganInIt() {
        let s = start(api)
        let rows: [(Double, Bool)] = [(999, false), (1000, true), (1003, true), (1004, false), (0, false)]
        for (at, want) in rows { XCTAssertEqual(s.isOf(Self.record(api, started: at)), want, "\(at)") }
        XCTAssertFalse(s.isOf(Self.record(AgentSessionKey(dir: "/other", name: "api"), started: 1001)), "the same name elsewhere")
    }

    // MARK: The map

    func testTheMapSaysNoUseTodayOfOneStartedThroughThePoolAlone() async {
        let records = Records()
        for name in ["api", "hand", "web"] { records.set(AgentSessionKey(dir: "/tmp/dch-test", name: name), 1001) }
        AgentRoutedStarts.keep([start(api), start(AgentSessionKey(dir: "@mini.local", name: "web")), start(AgentSessionKey(dir: "/other", name: "hand"))])
        let (m, _) = window([claude(), claude("hand", sid: "s-hand"), claude("web", sid: "s-web")], records)
        XCTAssertEqual(records.asked, [], "nothing is read before the map opens")
        m.openMap()
        XCTAssertEqual(words(m), ["Use not known", "Use not known", "Use not known"])
        let want = ["No use today", "Use not known", "Use not known"]
        let got = await said(m, want)
        XCTAssertEqual(got, want, "by hand, and one of another Mac or folder with that name: not known")
        XCTAssertEqual(records.asked, [["api"]], "only one that was kept is looked up")
        XCTAssertFalse(records.onMain)
        m.closeMap()
        m.refresh()
        XCTAssertEqual(records.asked.count, 1, "closed: no read")
        m.openMap()
        let again = await said(m, want)
        XCTAssertEqual(again, want, "opened again")
        XCTAssertEqual(records.asked.count, 2)
    }

    /// What dch counted stays as it is said today.
    func testWhatDchCountedIsNotReplacedByTheYes() async {
        let records = Records()
        records.set(api, 1001)
        AgentRoutedStarts.keep([start(api)])
        var s = claude(sid: "s-1")
        s.usage = DchListRow.Usage(source: .claude, models: [.init(name: "claude-opus-4-5", output: 10)])
        let (m, _) = window([s], records)
        m.openMap()
        let first = await said(m, ["100% of the use seen today"])
        XCTAssertEqual(first, ["100% of the use seen today"])
        await until { !records.asked.isEmpty }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(words(m), ["100% of the use seen today"])
    }

    /// The name was used again, by hand: dch's record says another start. The yes goes for good.
    func testANameUsedAgainIsNotKnown() async {
        let records = Records()
        records.set(api, 5000)
        AgentRoutedStarts.keep([start(api)])
        let (m, _) = window([claude()], records)
        m.openMap()
        await until { AgentRoutedStarts.kept().isEmpty }
        XCTAssertEqual(AgentRoutedStarts.kept(), [])
        XCTAssertEqual(words(m), ["Use not known"])
    }

    /// The same while the map is open: another conversation under the name is looked up anew.
    func testANameUsedAgainUnderTheOpenMapLosesTheYes() async {
        let records = Records()
        records.set(api, 1001)
        AgentRoutedStarts.keep([start(api)])
        let (m, store) = window([claude()], records)
        m.openMap()
        let first = await said(m, ["No use today"])
        XCTAssertEqual(first, ["No use today"])
        records.set(api, 5000)
        store.sessions = [claude(sid: "s-2")]
        m.refresh()
        let then = await said(m, ["Use not known"])
        XCTAssertEqual(then, ["Use not known"])
        await until { AgentRoutedStarts.kept().isEmpty }
        XCTAssertEqual(AgentRoutedStarts.kept(), [])
    }

    /// A start while the map is open is looked up with the next list.
    func testAStartUnderTheOpenMapIsFound() async {
        let records = Records()
        let (m, store) = window([claude("web")], records)
        m.openMap()
        XCTAssertEqual(records.asked, [], "nothing kept: no read")
        let now = Date().timeIntervalSince1970
        records.set(api, now.rounded(.down))
        AgentRoutedStarts.began(api, start(api, from: now, to: now + 1))
        store.sessions = [claude(), claude("web")]
        m.refresh()
        let want = ["Use not known", "No use today"]   // the tile that was there keeps its place
        let got = await said(m, want)
        XCTAssertEqual(got, want)
    }

    /// One that is gone leaves the store at a look; one just started, which the list does not have yet, stays; so does one
    /// whose record cannot be read, though it is not known. A list with nobody says nothing.
    func testWhatIsGoneLeavesTheStore() async {
        let records = Records(), now = Date().timeIntervalSince1970
        let gone = AgentSessionKey(dir: "/tmp/dch-test", name: "gone"), new = AgentSessionKey(dir: "/tmp/dch-test", name: "new")
        let all = [start(gone), start(api), start(new, from: now, to: now)]
        AgentRoutedStarts.keep(all)
        let look = AgentRoutedLook()
        look.look([], read: { records.read($0) }, done: { XCTFail("nobody is known") })
        XCTAssertEqual(AgentRoutedStarts.kept(), all)
        let (m, _) = window([claude()], records)
        m.openMap()
        await until { AgentRoutedStarts.kept().count == 2 }
        XCTAssertEqual(AgentRoutedStarts.kept().map(\.name), ["api", "new"])
        XCTAssertEqual(words(m), ["Use not known"], "no record: never a guess")
    }

    /// The map closes while the records are read: the answer goes nowhere, and the store is as it was.
    func testAMapClosedDuringTheReadTakesNoAnswer() async {
        let gate = DispatchSemaphore(value: 0), ended = expectation(description: "read")
        AgentRoutedStarts.keep([start(api)])
        var look: AgentRoutedLook? = AgentRoutedLook()
        let key = api
        look?.look([claude()], read: { _ in
            gate.wait()
            ended.fulfill()
            return [Self.record(key, started: 5000)]
        }, done: { XCTFail("closed") })
        look = nil
        gate.signal()
        await fulfillment(of: [ended], timeout: 60)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(AgentRoutedStarts.kept(), [start(api)])
    }
}
