import AppKit
import Foundation
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
import ProsperExtensions
import ProsperExtensionsMac
import XCTest
@testable import ProsperApp

/// #2751 (plan #2745 phase 6a): MacExtensionHostServices answers the DCH and launcher rows through their component only
/// while the host's Engine runs it, and the protocol's inert answer otherwise. The rows' calls are fixtures (a recorder
/// that answers fixed rows), so no real dch, app index, menu walk, Spotlight query, file action or quicklink store runs.
/// The engines take the host's seams (`.host`: no ProsperDCH seam touched, no library slot taken) and a poller over
/// closures, so no dch runs and no socket dir is read. `.launcher` is not startable yet: its rows set the engine's
/// running snapshot directly (the fake engine state).
final class MacExtensionHostServicesEngineTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _items: [String] = []
        var items: [String] { lock.withLock { _items } }
        func add(_ s: String) { lock.withLock { _items.append(s) } }
    }

    private static let dchRows = #"[{"name":"api","alias":"","active":true}]"#

    /// Fixture calls: each records its name and answers a fixed non-inert value.
    private func calls(_ rec: Calls) -> MacComponentCalls {
        MacComponentCalls(dchSessionsJSON: { rec.add("dch"); return Self.dchRows },
                          appsSearch: { rec.add("apps \($0)"); return #"[{"name":"Example"}]"# },
                          menusList: { rec.add("menus"); return #"[{"id":"m1"}]"# },
                          menusPress: { rec.add("press \($0)"); return true },
                          filesSearch: { rec.add("files \($0)"); return #"[{"path":"/Users/example/a.txt"}]"# },
                          filesAct: { rec.add("act \($0) \($1)") },
                          quicklinksAll: { rec.add("quicklinks"); return #"[{"name":"q"}]"# },
                          quicklinkSave: { rec.add("save \($0)") })
    }

    private func host() -> EngineHost {
        let d = tempDir()
        return EngineHost(storageRoot: d, tools: ToolLocator.located(resources: d, bundle: d, extensions: nil),
                          defaults: scratchDefaults("mac-engine"), log: ProsperEngineLog())
    }

    private func engine(_ components: [EngineComponent]) -> Engine {
        Engine(host: host(), components: components, dchSeams: .host,
               makePoller: { AgentIslandPoller(dirs: { ["/Users/example/dch"] }, list: { _, _ in [] }, listOnly: { true }) })
    }

    private func services(_ engine: Engine?, _ rec: Calls,
                          componentRuns: (@Sendable (EngineComponent) -> Bool)? = nil) -> MacExtensionHostServices {
        MacExtensionHostServices(base: EngineExtensionHostServices(defaults: scratchDefaults("mac-engine")),
                                 pickers: MacPickers(chooseApp: { nil }),
                                 workspace: MacWorkspace(open: { _, _ in false }, defaultBrowser: { "" }),
                                 focusedWindow: { nil }, notifier: { _, _ in },
                                 permissions: MacPermissions(accessibility: { false }, fullDiskAccess: { false }),
                                 resources: ExtensionResources(createAssertion: { _, _ in 1 }, releaseAssertion: { _ in }),
                                 engine: engine, calls: calls(rec), componentRuns: componentRuns)
    }

    /// Every launcher row, called once; what each answered.
    private func launcherAnswers(_ mac: MacExtensionHostServices) async -> [String] {
        let apps = mac.appsSearch("ex"), menus = mac.menusList(), press = mac.menusPress("m1")
        let files = await mac.filesSearch("{}")
        mac.filesAct(id: "open", path: "/Users/example/a.txt")
        let links = mac.quicklinksAll()
        mac.quicklinkSave(json: #"{"name":"q"}"#)
        return [apps, menus, String(press), files, links]
    }

    // MARK: DCH

    /// No engine: the inert answer, and the call never runs.
    func testDCHRowIsInertWithNoEngine() {
        let rec = Calls()
        XCTAssertEqual(services(nil, rec).dchSessionsJSON(), "[]")
        XCTAssertEqual(rec.items, [])
    }

    /// An engine listing DCH: inert before start(), live while it runs, inert again after stop().
    func testDCHRowAnswersOnlyWhileTheEngineRunsDCH() async throws {
        let rec = Calls(), e = engine([.dch])
        let mac = services(e, rec)
        XCTAssertEqual(mac.dchSessionsJSON(), "[]", "not started")
        XCTAssertEqual(rec.items, [])

        try await e.start()
        XCTAssertEqual(mac.dchSessionsJSON(), Self.dchRows, "DCH runs: the call's rows")
        XCTAssertEqual(rec.items, ["dch"])

        await e.stop()
        XCTAssertEqual(mac.dchSessionsJSON(), "[]", "stopped")
        XCTAssertEqual(rec.items, ["dch"], "no call after stop()")
    }

    /// An engine that runs another component (the ledger) does not open the DCH row.
    func testDCHRowIsInertWhileOnlyAnotherComponentRuns() async throws {
        let rec = Calls(), e = engine([.ledger])
        let mac = services(e, rec)
        try await e.start()
        XCTAssertTrue(e.running.contains(.ledger), "the ledger runs")
        XCTAssertEqual(mac.dchSessionsJSON(), "[]")
        XCTAssertEqual(rec.items, [])
        await e.stop()
    }

    // MARK: Launcher

    /// `.launcher` not running (no engine, an engine not running it, or one running DCH only): every launcher row
    /// answers inert and no call runs.
    func testLauncherRowsAreInertWhileTheLauncherIsNotRunning() async {
        let rec = Calls()
        let inert = ["[]", "[]", "false", "[]", "[]"]
        let none = await launcherAnswers(services(nil, rec))
        XCTAssertEqual(none, inert, "no engine")
        let e = engine([.dch])
        e.runningState.set([.dch])
        let dchOnly = await launcherAnswers(services(e, rec))
        XCTAssertEqual(dchOnly, inert, "DCH runs, the launcher does not")
        XCTAssertEqual(rec.items, [], "no launcher call ran")
    }

    /// `.launcher` running (the fake engine state): every launcher row answers through its call, with its arguments.
    func testLauncherRowsAnswerThroughTheirCallsWhileTheLauncherRuns() async {
        let rec = Calls(), e = engine([.dch])
        e.runningState.set([.launcher])
        let answers = await launcherAnswers(services(e, rec))
        XCTAssertEqual(answers, [#"[{"name":"Example"}]"#, #"[{"id":"m1"}]"#, "true",
                                 #"[{"path":"/Users/example/a.txt"}]"#, #"[{"name":"q"}]"#])
        XCTAssertEqual(rec.items, ["apps ex", "menus", "press m1", "files {}", "act open /Users/example/a.txt",
                                   "quicklinks", #"save {"name":"q"}"#])
    }

    // MARK: The engine handle

    /// The Mac layer holds the engine weakly: once the host drops it, the handle is nil and the rows answer inert.
    func testTheEngineIsHeldWeakly() {
        let rec = Calls()
        var e: Engine? = engine([.dch])
        e?.runningState.set([.dch, .launcher])
        let mac = services(e, rec)
        XCTAssertTrue(mac.engine === e, "the handle is the host's engine")
        XCTAssertEqual(mac.dchSessionsJSON(), Self.dchRows)
        e = nil
        XCTAssertTrue(mac.engine == nil, "the host dropped it: the Mac layer does not keep it")
        XCTAssertEqual(mac.dchSessionsJSON(), "[]")
        XCTAssertEqual(mac.menusList(), "[]")
        XCTAssertEqual(rec.items, ["dch"])
    }

    // MARK: componentRuns (#2759, plan #2734 phase 1)

    /// `componentRuns` answering true, with no engine at all: every DCH and launcher row answers through its call.
    func testComponentRunsTrueAnswersThroughTheCallsWithNoEngine() async {
        let rec = Calls()
        let mac = services(nil, rec, componentRuns: { _ in true })
        XCTAssertTrue(mac.engine == nil, "no engine")
        XCTAssertEqual(mac.dchSessionsJSON(), Self.dchRows)
        let answers = await launcherAnswers(mac)
        XCTAssertEqual(answers, [#"[{"name":"Example"}]"#, #"[{"id":"m1"}]"#, "true",
                                 #"[{"path":"/Users/example/a.txt"}]"#, #"[{"name":"q"}]"#])
        XCTAssertEqual(rec.items, ["dch", "apps ex", "menus", "press m1", "files {}", "act open /Users/example/a.txt",
                                   "quicklinks", #"save {"name":"q"}"#])
    }

    /// `componentRuns` answering false wins over an engine that runs both: every row is inert and no call runs.
    func testComponentRunsFalseAnswersInertEvenWhileTheEngineRunsThem() async {
        let rec = Calls(), e = engine([.dch])
        e.runningState.set([.dch, .launcher])
        let mac = services(e, rec, componentRuns: { _ in false })
        XCTAssertEqual(mac.dchSessionsJSON(), "[]")
        let answers = await launcherAnswers(mac)
        XCTAssertEqual(answers, ["[]", "[]", "false", "[]", "[]"])
        XCTAssertEqual(rec.items, [], "no call ran")
    }

    /// `componentRuns` is asked per component: DCH only opens the DCH row, not the launcher's.
    func testComponentRunsIsAskedPerComponent() async {
        let rec = Calls()
        let mac = services(nil, rec, componentRuns: { $0 == .dch })
        XCTAssertEqual(mac.dchSessionsJSON(), Self.dchRows)
        let answers = await launcherAnswers(mac)
        XCTAssertEqual(answers, ["[]", "[]", "false", "[]", "[]"])
        XCTAssertEqual(rec.items, ["dch"])
    }

    /// The default (no `componentRuns`) still follows the engine's `running`: the rows above that pass an engine and
    /// no closure; here the handle is nil by default and flips with the snapshot.
    func testTheDefaultFollowsTheEnginesRunning() {
        let rec = Calls(), e = engine([.dch])
        let mac = services(e, rec)
        XCTAssertTrue(mac.componentRuns == nil, "no closure by default")
        XCTAssertFalse(mac.runs(.dch))
        e.runningState.set([.dch])
        XCTAssertTrue(mac.runs(.dch))
        XCTAssertFalse(mac.runs(.launcher))
        e.runningState.set([])
        XCTAssertFalse(mac.runs(.dch))
    }
}

/// #2751: Engine.running, the snapshot a caller off the actor reads, follows start() and stop().
final class EngineRunningTests: XCTestCase {
    private func engine(_ components: [EngineComponent]) -> Engine {
        let d = tempDir()
        let host = EngineHost(storageRoot: d, tools: ToolLocator.located(resources: d, bundle: d, extensions: nil),
                              defaults: scratchDefaults("engine-running"), log: ProsperEngineLog())
        return Engine(host: host, components: components, dchSeams: .host,
                      makePoller: { AgentIslandPoller(dirs: { ["/Users/example/dch"] }, list: { _, _ in [] }, listOnly: { true }) })
    }

    /// Empty before start(), the started components after it, empty after stop(), and again after a second start.
    func testRunningFollowsStartAndStop() async throws {
        let e = engine([.dch, .ledger])
        XCTAssertEqual(e.running, [])
        try await e.start()
        XCTAssertEqual(e.running, [.dch, .ledger])
        await e.stop()
        XCTAssertEqual(e.running, [])
        try await e.start()
        XCTAssertEqual(e.running, [.dch, .ledger])
        await e.stop()
        XCTAssertEqual(e.running, [])
    }

    /// A refused start() leaves nothing running.
    func testARefusedStartLeavesNothingRunning() async {
        let e = engine([.dch, .launcher])
        do {
            try await e.start()
            XCTFail("the launcher is not startable")
        } catch {
            XCTAssertEqual(error as? EngineError, .unavailable(.launcher, reason: "not in this engine yet"))
        }
        XCTAssertEqual(e.running, [])
    }
}
