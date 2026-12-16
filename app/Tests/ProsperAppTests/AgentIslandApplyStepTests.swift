import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2451: island.apply records each step as its own floored op, island.apply.<step>, so a slow apply names its step in the
/// field. The controller on the seams AgentIslandControllerTests uses (a bare never-ordered panel, a poller that lists
/// nothing, no dch, no monitor); the ops are read from a PerfStore in a temp dir with the 2 ms floor off.
@MainActor
final class AgentIslandApplyStepTests: XCTestCase {
    /// The full path's steps in order; the layout step is island.layout.
    static let fullPath = ["overlay", "planUsage", "storeSessions", "reprobe", "follow", "autoAllow", "publish", "filters",
                           "history", "cards"].map { "island.apply.\($0)" } + ["island.layout", "island.apply"]
    static let steps = Set((fullPath + ["island.apply.deferred"]).filter { $0.hasPrefix("island.apply.") })

    static let now: TimeInterval = 1_800_000_000

    func list(ago: TimeInterval, idle: Bool = false) -> [AgentSession] {
        (1...3).map {
            AgentSession(key: AgentSessionKey(dir: "/tmp/dch-test", name: "api-\($0)"), alias: "", activity: Self.now - ago,
                         state: $0 == 3 && idle ? .idle : .working, agents: 0)
        }
    }

    @MainActor final class Rig {
        let c = AgentIslandController()
        let store: PerfStore
        var applies = 0
        init(_ store: PerfStore) { self.store = store }
    }

    func rig() -> Rig {
        let r = Rig(PerfStore(dir: tempDir()))
        let c = r.c
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.after = { _, _ in }
        c.monitorClicks = { _ in nil }
        c.currentGeometry = { AgentIslandControllerTests.geometry }
        c.pollEvery = 3600
        c.makePoller = { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }) }
        c.onSessions = { [weak r] in if $0 != nil { r?.applies += 1 } }
        c.orderPanelFront = { _ in }
        let now = Self.now
        c.planUsage = { _, _ in AgentPlanUsage(util: ["five_hour": 0.4], at: now - 60, reset: [:], now: now) }
        let panel = AgentIslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        waitUntil("the launch tick applied") { r.applies == 1 }
        c.panel = panel
        return r
    }

    func waitUntil(_ what: String, _ ok: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !ok(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(ok(), what)
    }

    /// One list through the hop, landed; the island.apply* / island.layout op names it recorded, in order.
    func apply(_ r: Rig, _ sessions: [AgentSession]) throws -> [String] {
        let hop = try XCTUnwrap(r.c.hop)
        let before = r.applies
        let seen = names(r).count
        PerfRecorder.sink = r.store
        PerfRecorder.floorForTests = 0
        defer { PerfRecorder.sink = nil; PerfRecorder.floorForTests = nil }
        hop.send(sessions, [])
        waitUntil("applied") { r.applies > before }
        return Array(names(r).dropFirst(seen))
    }

    func names(_ r: Rig) -> [String] {
        r.store.flush()
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: r.store.dir.path)) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
        return files.flatMap { f -> [String] in
            let text = (try? String(contentsOf: r.store.dir.appending(path: f), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { line in
                let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                guard o?["type"] as? String == "op", let n = o?["op"] as? String,
                      n.hasPrefix("island.apply") || n == "island.layout" else { return nil }
                return n
            }
        }
    }

    /// (a) a full apply (the island expanded, a status changed) records every step once, in the order they run.
    func testAFullApplyRecordsEveryStepInOrder() throws {
        let r = rig()
        r.c.store?.expanded = true
        let got = try apply(r, list(ago: 30))
        XCTAssertEqual(got, Self.fullPath)
        XCTAssertEqual(try apply(r, list(ago: 20, idle: true)), Self.fullPath)
    }

    /// (b) every step name is floored (a step under 2 ms writes nothing), and no other name was added.
    func testEveryStepIsAFlooredOp() {
        XCTAssertEqual(Self.steps.count, 11)
        XCTAssertTrue(Self.steps.isSubset(of: PerfRecorder.flooredOps))
        XCTAssertEqual(PerfRecorder.flooredOps.filter { $0.hasPrefix("island.apply.") }, Self.steps)
        XCTAssertTrue(PerfRecorder.flooredOps.contains("island.layout"))
        XCTAssertTrue(Self.steps.allSatisfy(PerfDiagnostics.isOpName))
    }

    /// (c) a deferred apply (collapsed, only ages moved) records the steps it runs and no more.
    func testADeferredApplyRecordsOnlyItsSteps() throws {
        let r = rig()
        XCTAssertEqual(try apply(r, list(ago: 30)).last, "island.apply")
        let got = try apply(r, list(ago: 20))
        XCTAssertEqual(got, ["island.apply.overlay", "island.apply.deferred", "island.apply"])
    }
}
