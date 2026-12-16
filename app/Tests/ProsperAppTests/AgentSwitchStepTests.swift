import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #2500: agents.switch (AgentWindowModel.select) records its steps as their own floored ops, as term.drain and
/// sidebar.refresh do, so a slow switch in the field names the step it spent its time in. Fakes only: AgentWindowD1Tests'
/// model with two claude sessions (agent rows: a shell row has no X-ray target), shown, no window, no dch.
@MainActor
final class AgentSwitchStepTests: XCTestCase {
    /// The steps select records, in the order they run, then the whole op.
    static let order = ["pick", "layout", "follow", "xray"].map { "agents.switch.\($0)" } + ["agents.switch"]
    static let steps = Set(order.dropLast())
    private let d1 = AgentWindowD1Tests()

    /// Shown, "api" picked; `other` is "web"'s row.
    private func model() -> (m: AgentWindowModel, other: AgentSidebar.RowID) {
        let m = d1.windowModel(d1.store([d1.session("api", .idle, agent: "claude"), d1.session("web", .idle, agent: "claude")]))
        // as XrayDrawerFollowTests' rig: a fake attach, never a real dch
        m.terminal.request = { AgentTerminalSpawn.local($0, cols: $1, rows: $2, dch: "/opt/example/bin/dch", env: [:]) }
        m.terminal.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        m.setVisible(true)   // only a shown window tells its drawer
        m.select(.live(AgentSessionKey(dir: "/tmp/dch-test", name: "api")))
        return (m, .live(AgentSessionKey(dir: "/tmp/dch-test", name: "web")))
    }

    /// The op names written to `perf`, in order, that start with "agents.switch" or are the row's own probe.
    private func names(_ perf: PerfStore) -> [String] {
        perf.flush()
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: perf.dir.path)) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
        return files.flatMap { f -> [String] in
            let text = (try? String(contentsOf: perf.dir.appending(path: f), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { line in
                let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                guard o?["type"] as? String == "op", let n = o?["op"] as? String,
                      n.hasPrefix("agents.switch") || n == "test.tell" else { return nil }
                return n
            }
        }
    }

    /// One pick records pick, layout, follow and xray in that order inside agents.switch; the X-ray drawer is told once,
    /// inside the xray step (after follow's end), as follow()'s last act was before; every step is floored and reportable.
    func testSwitchRecordsItsStepsInOrderAndTellsTheDrawerInItsOwnStep() {
        XCTAssertTrue(Self.steps.isSubset(of: PerfRecorder.flooredOps))
        XCTAssertEqual(PerfRecorder.flooredOps.filter { $0.hasPrefix("agents.switch") }, Self.steps)
        XCTAssertFalse(PerfRecorder.flooredOps.contains("agents.switch"))   // the whole switch: one line per switch, as before
        XCTAssertTrue(Self.order.allSatisfy(PerfDiagnostics.isOpName))
        let (m, other) = model()
        defer { m.close() }
        var tells = 0
        m.xrayShownChanged = { _, _ in
            tells += 1
            PerfRecorder.recordOp("test.tell", ns: 0)   // unfloored: its line lands where the tell ran
        }
        let perf = PerfStore(dir: tempDir())
        PerfRecorder.sink = perf
        PerfRecorder.floorForTests = 0
        defer { PerfRecorder.sink = nil; PerfRecorder.floorForTests = nil }
        m.select(other)
        XCTAssertEqual(m.selection, other)
        XCTAssertEqual(tells, 1)
        XCTAssertEqual(names(perf), ["agents.switch.pick", "agents.switch.layout", "agents.switch.follow", "test.tell",
                                     "agents.switch.xray", "agents.switch"])
    }

    /// The same pick again changes neither the focused pane nor its session: the drawer is not told, the steps still run.
    func testRepeatedPickTellsTheDrawerNothing() {
        let (m, other) = model()
        defer { m.close() }
        m.select(other)
        var tells = 0
        m.xrayShownChanged = { _, _ in tells += 1 }
        let perf = PerfStore(dir: tempDir())
        PerfRecorder.sink = perf
        PerfRecorder.floorForTests = 0
        defer { PerfRecorder.sink = nil; PerfRecorder.floorForTests = nil }
        m.select(other)
        XCTAssertEqual(tells, 0)
        XCTAssertEqual(names(perf), Self.order)
    }

    /// A closed window's pick tells the drawer nothing, as follow() returned before its X-ray note.
    func testClosedWindowPickTellsTheDrawerNothing() {
        let (m, other) = model()
        var tells = 0
        m.xrayShownChanged = { _, _ in tells += 1 }
        m.close()
        m.select(other)
        XCTAssertEqual(tells, 0)
    }
}
