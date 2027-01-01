import Foundation
import ProsperEngine
import ProsperExtensions
import ProsperExtensionsMac
import XCTest
@testable import ProsperApp

/// #2759 (plan #2734 phase 1): Prosper's services stop repeating what the engine and the Mac layer answer. envGet is
/// the protocol default; the DCH and launcher rows are the Mac layer's, which Prosper opens with `componentRuns` (it
/// wires both components itself and builds no Engine). The calls are a recorder, so no real dch, app index, menu walk,
/// Spotlight query, file action or quicklink store runs.
final class LiveExtensionHostServicesTests: XCTestCase {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _items: [String] = []
        var items: [String] { lock.withLock { _items } }
        func add(_ s: String) { lock.withLock { _items.append(s) } }
    }

    private static let dchRows = #"[{"name":"api","alias":"","active":true}]"#

    private func live(_ rec: Calls) -> LiveExtensionHostServices {
        LiveExtensionHostServices(defaults: scratchDefaults("live2759"), calls: MacComponentCalls(
            dchSessionsJSON: { rec.add("dch"); return Self.dchRows },
            appsSearch: { rec.add("apps \($0)"); return #"[{"name":"Example"}]"# },
            menusList: { rec.add("menus"); return #"[{"id":"m1"}]"# },
            menusPress: { rec.add("press \($0)"); return true },
            filesSearch: { rec.add("files \($0)"); return #"[{"path":"/Users/example/a.txt"}]"# },
            filesAct: { rec.add("act \($0) \($1)") },
            quicklinksAll: { rec.add("quicklinks"); return #"[{"name":"q"}]"# },
            quicklinkSave: { rec.add("save \($0)") }))
    }

    /// Prosper's appsSearch reaches the Mac layer's call (the recorder) with no engine.
    func testAppsSearchReachesTheCalls() throws {
        let rec = Calls(), services = live(rec)
        let mac = try XCTUnwrap(services.base as? MacExtensionHostServices)
        XCTAssertTrue(mac.engine == nil, "the app passes no engine")
        XCTAssertEqual(services.appsSearch("ex"), #"[{"name":"Example"}]"#)
        XCTAssertEqual(rec.items, ["apps ex"])
    }

    /// Prosper's dch.sessions reaches the Mac layer's call: the app says it runs DCH.
    func testDCHSessionsReachTheCalls() {
        let rec = Calls()
        XCTAssertEqual(live(rec).dchSessionsJSON(), Self.dchRows)
        XCTAssertEqual(rec.items, ["dch"])
    }

    /// Every other launcher row answers through its call too, with its arguments.
    func testTheOtherLauncherRowsReachTheCalls() async {
        let rec = Calls(), services = live(rec)
        XCTAssertEqual(services.menusList(), #"[{"id":"m1"}]"#)
        XCTAssertTrue(services.menusPress("m1"))
        let files = await services.filesSearch("{}")
        XCTAssertEqual(files, #"[{"path":"/Users/example/a.txt"}]"#)
        services.filesAct(id: "open", path: "/Users/example/a.txt")
        XCTAssertEqual(services.quicklinksAll(), #"[{"name":"q"}]"#)
        services.quicklinkSave(json: #"{"name":"q"}"#)
        XCTAssertEqual(rec.items, ["menus", "press m1", "files {}", "act open /Users/example/a.txt", "quicklinks",
                                   #"save {"name":"q"}"#])
    }

    /// The app's closure: DCH and the launcher, nothing else.
    func testTheAppRunsDCHAndTheLauncherOnly() {
        let on = EngineComponent.allCases.filter { LiveExtensionHostServices.componentRuns($0) }
        XCTAssertEqual(Set(on), [.dch, .launcher])
    }

    /// host.env.get is the protocol default through `base`: the process environment.
    func testEnvGetIsTheProcessEnvironment() {
        let services = live(Calls())
        XCTAssertEqual(services.envGet("PATH"), ProcessInfo.processInfo.environment["PATH"])
        XCTAssertTrue(services.envGet("PROSPER_TEST_2759_UNSET") == nil)
    }

    /// Comments out, then no declaration of envGet or the eight component rows: `base` answers them.
    func testLiveDeclaresNoneOfTheNineMembers() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/Extensions/LiveExtensionHostServices.swift")
        let raw = try String(contentsOf: url, encoding: .utf8)
        let code = raw.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
        XCTAssertTrue(code.contains("final class LiveExtensionHostServices"), "the guard read the file")
        XCTAssertTrue(code.contains("componentRuns: Self.componentRuns"), "the app passes its closure to the Mac layer")
        let members = /\bfunc\s+(envGet|dchSessionsJSON|appsSearch|menusList|menusPress|filesSearch|filesAct|quicklinksAll|quicklinkSave)\s*\(/.wordBoundaryKind(.simple)
        XCTAssertEqual(code.matches(of: members).map { String($0.1) }, [])
    }
}
