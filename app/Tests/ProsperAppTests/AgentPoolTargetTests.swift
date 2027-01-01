import ProsperExtensions
import Foundation
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool

/// #2644 (docs/prosper-as-library.md section 3 step 8): ProsperAgentPool is the account pool component's internal target: the
/// proxy, its store, the Keychain secrets, the keeper link, the usage record, the Codex login and the pane's model, moved
/// out of ProsperApp's AgentPool/ folder. It depends on the kernel, ProsperDCH and CCPoolKeeperCore, never imports AppKit,
/// SwiftUI or ProsperApp, and declares `public` only the host API (#2714: PoolConfig, Pool, PoolStatus, PoolAccount).
/// The pane, the usage view, the migration, the control verbs and Prosper's PoolConfig stay in the app. Text rows only, plus the folder-picker seam (saved and restored); no Keychain,
/// no port, no window.
final class AgentPoolTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let poolDir = appDir.appendingPathComponent("Sources/ProsperAgentPool", isDirectory: true)
    private static let prosperAppDir = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)

    static let poolFiles = [
        "AgentPoolCapacity.swift", "AgentPoolConnection.swift", "AgentPoolCore.swift", "AgentPoolEventRecord.swift",
        "AgentPoolHarness+Codex.swift", "AgentPoolHarness.swift", "AgentPoolKeeperLink.swift", "AgentPoolPaneModel.swift",
        "AgentPoolRuntime.swift", "AgentPoolSecrets.swift", "AgentPoolService.swift", "AgentPoolSessionEnv.swift", "AgentPoolSessionUse.swift",
        "AgentPoolSocket.swift", "AgentPoolStore.swift", "AgentPoolUpstream.swift", "AgentPoolUsage.swift",
        "AgentPoolUsageReader.swift", "AgentPoolUsageRecord.swift", "AgentPoolUsageStatsModel.swift", "AgentPoolUsageTap.swift",
        "AgentPoolVaultImport.swift", "CodexCredential.swift", "CodexLogin.swift", "CodexTokenKeeper.swift", "Pool.swift", "PoolConfig.swift",
    ]
    /// What stays in the app's AgentPool/ folder: the pane and its usage view (SwiftUI), the v1 migration (Preferences,
    /// the extension registry), the control verbs (the app's control registry types), the island's plan reads (island
    /// types), the agents map's values (#2904) and Prosper's own PoolConfig with installProsper().
    static let appFiles = [
        "AgentPoolControl.swift", "AgentPoolMigration.swift", "AgentPoolPane.swift",   // #2739: AgentPoolControlHold moved to ProsperEngine/Control
        "AgentPoolProsperHost.swift", "AgentPoolRuntime+Map.swift", "AgentPoolRuntime+Plan.swift", "AgentPoolUsageStatsView.swift",
    ]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.poolDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    /// Comments and string literals out, so a doc line naming SwiftUI is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    private static func app(_ path: String) throws -> String {
        try String(contentsOf: prosperAppDir.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: The target

    /// The moved files are in ProsperAgentPool and nowhere in ProsperApp; the app's AgentPool/ keeps exactly its own files.
    func testThePoolLivesInProsperAgentPoolAndIsGoneFromTheApp() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.poolFiles.sorted())
        let kept = try FileManager.default.contentsOfDirectory(at: Self.prosperAppDir.appendingPathComponent("AgentPool"),
                                                               includingPropertiesForKeys: nil).map(\.lastPathComponent)
        XCTAssertEqual(kept.sorted(), Self.appFiles)
        let all = (FileManager.default.enumerator(at: Self.prosperAppDir, includingPropertiesForKeys: nil)?.allObjects
            as? [URL] ?? [])
        XCTAssertTrue(all.count > 100, "the guard walked ProsperApp")
        XCTAssertEqual(all.map(\.lastPathComponent).filter { Self.poolFiles.contains($0) }, [], "no copy in ProsperApp")
        XCTAssertFalse(all.contains { $0.lastPathComponent == "OrderedJSON.swift" }, "OrderedJSON is the kernel's")
        let view = Self.code(try Self.app("AgentPool/AgentPoolUsageStatsView.swift"))
        XCTAssertTrue(view.contains("struct AgentPoolUsageStatsSection: View"), "the usage view stays in the app")
        XCTAssertFalse(view.contains("class AgentPoolUsageStatsModel"), "its model moved to the pool")
        let runtime = Self.code(try String(contentsOf: Self.poolDir.appendingPathComponent("AgentPoolRuntime.swift"), encoding: .utf8))
        for gone in ["AgentPlanUsage", "AgentPlanLimits", "ExtensionPoolStatus", "LiveStatusPublisher", "FolderPicker"] {
            XCTAssertFalse(runtime.contains(gone), gone)
        }
    }

    /// ProsperAgentPool imports Foundation, Darwin, Combine, Network, Security, os.log, CCPoolKeeperCore, ProsperDCH and the
    /// kernel only: never AppKit, SwiftUI or ProsperApp.
    func testProsperAgentPoolImportsNoUIAndNoApp() throws {
        let allowed: Set<String> = ["Foundation", "Darwin", "Combine", "Network", "Security", "os.log", "CCPoolKeeperCore",
                                    "ProsperDCH", "ProsperEngineKernel"]
        let files = try files()
        XCTAssertEqual(files.count, Self.poolFiles.count, "the guard read ProsperAgentPool")
        var imports: [String] = [], seen = 0
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperAgentPool builds without AppKit, SwiftUI or ProsperApp")
    }

    /// Package.swift: the target depends on exactly the kernel, ProsperDCH and CCPoolKeeperCore and links Security;
    /// ProsperApp, the umbrella and the tests depend on it, and the package still has no product.
    func testThePackageWiresProsperAgentPoolAsAnInternalTarget() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperAgentPool",\s*dependencies: \[([^\]]*)\],\s*linkerSettings: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", "ProsperDCH", "CCPoolKeeperCore""#)
        XCTAssertEqual(String(target.2), #".linkedFramework("Security")"#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperAgentPool","#), "ProsperApp depends on ProsperAgentPool")
        let engine = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(engine.1.contains(#""ProsperAgentPool""#), "the umbrella links the pool")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperAgentPool""#), "the rows import ProsperAgentPool")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
    }

    /// #2714 (docs 2.2): the host API, by file, in source order. Everything else `package` at most; nothing `open`.
    static let publicAPI = [
        "Pool.swift: public struct PoolAccount", "Pool.swift: public enum State", "Pool.swift: public let label",
        "Pool.swift: public let state", "Pool.swift: public let until", "Pool.swift: public struct PoolStatus",
        "Pool.swift: public let running", "Pool.swift: public let port", "Pool.swift: public let current",
        "Pool.swift: public let accounts", "Pool.swift: public class Pool", "Pool.swift: public let routing",
        "Pool.swift: public init", "Pool.swift: public func start", "Pool.swift: public func quit", "Pool.swift: public var status",
        "PoolConfig.swift: public struct PoolConfig", "PoolConfig.swift: public var directory", "PoolConfig.swift: public var port",
        "PoolConfig.swift: public var keychainService", "PoolConfig.swift: public var keeperPath",
        "PoolConfig.swift: public var launcherPath", "PoolConfig.swift: public init",
    ]

    /// `package` access at most, except the host API (#2714), never `open`.
    func testProsperAgentPoolDeclaresOnlyTheHostAPIPublic() throws {
        var hits: [String] = [], packaged = 0
        for f in try files().sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+)?(?:let|var|func|init|struct|enum|class|protocol)\b/.wordBoundaryKind(.simple)).count
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|class|convenience|nonisolated(?:\(unsafe\))?|override|mutating|private\(set\))\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b[ \t]*(\w*)/.wordBoundaryKind(.simple)) {
                hits.append("\(f.lastPathComponent): \("\(m.1) \(m.2) \(m.3)".trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertTrue(packaged > 100, "the guard read the declarations")
        XCTAssertEqual(hits, Self.publicAPI, "package access, except the host API")
    }

    // MARK: The seams

    /// The pane model's folder chooser is inert in the pool (nothing chosen, no panel) until the host sets it; Prosper's
    /// installProsper() sets it to FolderPicker.choose (which itself answers nil under XCTest).
    @MainActor
    func testTheFolderPickerSeamIsInertAndProsperInstallsIt() throws {
        let saved = (AgentPoolRuntime.productionConfig, AgentPoolRuntime.statusSink, AgentPoolRuntime.relaunchNotification,
                     AgentPoolPaneModel.folderPicker)
        defer {
            AgentPoolRuntime.productionConfig = saved.0
            AgentPoolRuntime.statusSink = saved.1
            AgentPoolRuntime.relaunchNotification = saved.2
            AgentPoolPaneModel.folderPicker = saved.3
        }
        var answered: [URL?] = []
        AgentPoolPaneModel.folderPicker("pick", { answered.append($0) })
        XCTAssertEqual(answered.count, 1, "the default answers at once")
        XCTAssertTrue(answered.first == .some(nil), "and chooses nothing")
        var asked: [String] = []
        AgentPoolPaneModel.folderPicker = { message, done in asked.append(message); done(URL(fileURLWithPath: "/Users/example/codex")) }
        AgentPoolRuntime.installProsper()
        AgentPoolPaneModel.folderPicker("pick", { answered.append($0) })
        XCTAssertEqual(asked, [], "installProsper replaced the recorder with Prosper's chooser")
        XCTAssertEqual(answered.count, 2)
        XCTAssertTrue(answered.last == .some(nil), "FolderPicker answers nil under XCTest (no panel)")
        let host = Self.code(try Self.app("AgentPool/AgentPoolProsperHost.swift"))
        XCTAssertTrue(host.contains("AgentPoolPaneModel.folderPicker = { FolderPicker.choose(message: $0, $1) }"))
        let model = Self.code(try String(contentsOf: Self.poolDir.appendingPathComponent("AgentPoolPaneModel.swift"), encoding: .utf8))
        XCTAssertTrue(model.contains("AgentPoolPaneModel.folderPicker(\"\", $0)"), "the instance seam reads the host's chooser")
    }

    /// The pool core's stale rule is PoolPlanWindow's, and the island's AgentPlanUsage forwards to it (one rule).
    func testTheIslandForwardsToThePoolsPlanWindows() {
        XCTAssertEqual(AgentPlanUsage.sessionWindow, PoolPlanWindow.sessionWindow)
        XCTAssertEqual(AgentPlanUsage.weekWindow, PoolPlanWindow.weekWindow)
        XCTAssertEqual(PoolPlanWindow.sessionWindow, 5 * 3600)
        XCTAssertEqual(PoolPlanWindow.weekWindow, 7 * 86400)
        XCTAssertEqual(AgentPlanUsage.window("five_hour"), 5 * 3600)
        XCTAssertEqual(AgentPlanUsage.window("seven_day_opus"), 7 * 86400)
        let now = 1_000_000.0
        let fresh = AgentPlanUsage.fresh("five_hour", util: ["five_hour": 0.4], at: now - 60, reset: [:], now: now)
        XCTAssertEqual(fresh?.value, 0.4)
        XCTAssertTrue(AgentPlanUsage.fresh("five_hour", util: ["five_hour": 0.4], at: now - 6 * 3600, reset: [:], now: now) == nil,
                      "past its window with no reset: stale")
        XCTAssertTrue(PoolPlanWindow.fresh("seven_day", util: ["seven_day": 0.5], at: now, reset: ["seven_day": Int(now) - 1], now: now) == nil,
                      "a reset already passed: stale")
    }
}
