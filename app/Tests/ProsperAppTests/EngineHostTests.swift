import XCTest
@testable import ProsperApp

/// #2639 (docs/prosper-as-library.md section 2.4, step 1a): the engine folders' Application Support paths and bundled
/// tools come from EngineHost.current. The default is today's values; an injected host moves each one; and no engine
/// folder looks Application Support or a bundled tool up by itself. Every row restores EngineHost.current (tearDown).
/// No row creates, runs or reads anything under the default host's paths: they are only compared.
final class EngineHostTests: XCTestCase {
    nonisolated(unsafe) private var saved: EngineHost?

    override func setUp() {
        super.setUp()
        saved = EngineHost.current
    }

    override func tearDown() {
        if let saved { EngineHost.current = saved }
        super.tearDown()
    }

    private var support: URL {
        get throws { try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first) }
    }

    // MARK: Defaults: today's values exactly

    func testTheDefaultStorageRootIsApplicationSupportProsper() throws {
        let support = try self.support
        let today = support.appendingPathComponent("Prosper", isDirectory: true)
        XCTAssertEqual(EngineHost.current.storageRoot, today)
        XCTAssertEqual(EngineHost.standard.storageRoot, today)
        XCTAssertEqual(EngineHost.standardStorageRoot.path, support.path + "/Prosper")
    }

    @MainActor
    func testTheDefaultToolsAreTheBundlesCopies() {
        let tools = EngineHost.current.tools
        XCTAssertEqual(tools.dch?.path, Bundle.main.resourceURL?.appendingPathComponent("dch").path)
        XCTAssertEqual(tools.poolKeeper.path, Bundle.main.bundleURL.appending(path: "Contents/MacOS/CCPoolKeeper").path)
        XCTAssertEqual(tools.poolLauncher?.path, AgentPoolRuntime.launcherPath(extensionsDir: ExtensionRegistry.bundledSystemDir))
        XCTAssertEqual(EngineHost.standard.tools.dch, tools.dch)
        XCTAssertEqual(EngineHost.standard.tools.poolKeeper, tools.poolKeeper)
        XCTAssertEqual(EngineHost.standard.tools.poolLauncher, tools.poolLauncher)
    }

    /// The layout rule on a fake app (xctest's own bundle has no extensions folder): the paths each site used before.
    @MainActor
    func testTheBundleLayoutIsTheOneTheSitesUsed() {
        let app = URL(fileURLWithPath: "/Users/example/Applications/Example.app", isDirectory: true)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        let extensions = resources.appendingPathComponent("extensions", isDirectory: true)
        let t = ToolLocator.located(resources: resources, bundle: app, extensions: extensions)
        XCTAssertEqual(t.dch?.path, "/Users/example/Applications/Example.app/Contents/Resources/dch")
        XCTAssertEqual(t.poolKeeper.path, "/Users/example/Applications/Example.app/Contents/MacOS/CCPoolKeeper")
        XCTAssertEqual(t.poolLauncher?.path, "/Users/example/Applications/Example.app/Contents/Resources/extensions/ccpool/bin/ccpool-launch")
        XCTAssertEqual(t.poolLauncher?.path, AgentPoolRuntime.launcherPath(extensionsDir: extensions))
        let bare = ToolLocator.located(resources: nil, bundle: app, extensions: nil)
        XCTAssertTrue(bare.dch == nil && bare.poolLauncher == nil, "no resource folder: no dch; no extensions folder: no launcher")
    }

    /// Each routed path under the default host, against the expression the site used before #2639.
    func testEveryRoutedPathIsTodaysUnderTheDefaultHost() throws {
        let support = try self.support
        XCTAssertEqual(AgentPoolStore.defaultDirectory, support.appendingPathComponent("Prosper/agentpool", isDirectory: true))
        XCTAssertEqual(ControlServer.defaultPath, support.appendingPathComponent("Prosper/control.sock").path)
        XCTAssertEqual(LlamaAgentEngine.fileURL(fileName: "agent.gguf"), support.appendingPathComponent("Prosper/models/gguf/agent.gguf"))
        let bun = BunHarness.appSupportBun()
        XCTAssertEqual(bun.lastPathComponent, "bun")
        XCTAssertEqual(bun.deletingLastPathComponent().deletingLastPathComponent().path, support.appendingPathComponent("Prosper").path)
        XCTAssertTrue(bun.path.hasPrefix(support.path + "/Prosper/bun-v"), bun.path)
        guard case .success(let roots) = ManagedConfigRoots.production(loginEnvironment: [:]) else { return XCTFail("roots") }
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(roots.stateDir, home.appendingPathComponent("Library/Application Support/Prosper/managed-config", isDirectory: true))
        if let resources = Bundle.main.resourceURL {
            XCTAssertEqual(DchCommand.controlCandidates.first, resources.appendingPathComponent("dch").path)
        }
    }

    // MARK: An injected host moves each routed path and tool

    func testAnInjectedHostMovesEveryStoragePath() throws {
        let root = tempDir().appendingPathComponent("Engine", isDirectory: true)
        EngineHost.current = EngineHost(storageRoot: root, tools: EngineHost.current.tools)
        XCTAssertEqual(AgentPoolStore.defaultDirectory, root.appendingPathComponent("agentpool", isDirectory: true))
        XCTAssertEqual(ControlServer.defaultPath, root.path + "/control.sock")
        XCTAssertEqual(LlamaAgentEngine.fileURL(fileName: "agent.gguf").path, root.path + "/models/gguf/agent.gguf")
        let bun = BunHarness.appSupportBun()
        XCTAssertEqual(bun.lastPathComponent, "bun")
        XCTAssertEqual(bun.deletingLastPathComponent().deletingLastPathComponent().path, root.path)
        guard case .success(let roots) = ManagedConfigRoots.production(loginEnvironment: [:]) else { return XCTFail("roots") }
        XCTAssertEqual(roots.stateDir.path, root.path + "/managed-config")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "reading a path creates nothing")
    }

    func testAnInjectedHostMovesEveryTool() throws {
        let dir = tempDir()
        // A fake executable that no row runs: SessionBackends.bundledPath only checks that it is executable.
        let dch = dir.appendingPathComponent("dch")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: dch)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dch.path)
        EngineHost.current = EngineHost(storageRoot: EngineHost.current.storageRoot,
                                        tools: ToolLocator(dch: dch, poolKeeper: dir.appendingPathComponent("keeper"),
                                                           poolLauncher: dir.appendingPathComponent("launch")))
        XCTAssertEqual(SessionBackends.bundledPath, dch.path)
        XCTAssertEqual(DchCommand.controlCandidates.first, dch.path)
        // No dch at the host's path: the old fallbacks, never the bundle's copy.
        EngineHost.current.tools.dch = dir.appendingPathComponent("absent/dch")
        XCTAssertNotEqual(SessionBackends.bundledPath, dch.path)
        XCTAssertEqual(DchCommand.controlCandidates.first, dir.path + "/absent/dch")
        EngineHost.current.tools.dch = nil
        XCTAssertEqual(DchCommand.controlCandidates.first, "/opt/homebrew/bin/dch")
    }

    // MARK: Guards

    private var sourcesDir: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp")
    }
    static let engineFolders = ["SessionBackend", "Server", "AgentIsland", "AgentWindow", "AgentPool", "Control", "Harness", "ManagedConfig"]

    private func engineSources() throws -> [(name: String, text: String)] {
        var out: [(String, String)] = []
        for folder in Self.engineFolders {
            let dir = sourcesDir.appendingPathComponent(folder, isDirectory: true)
            let files = (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
                .filter { $0.pathExtension == "swift" }
            XCTAssertFalse(files.isEmpty, "the guard found \(folder)/")
            for f in files { out.append(("\(folder)/\(f.lastPathComponent)", try String(contentsOf: f, encoding: .utf8))) }
        }
        return out
    }

    /// A new Application Support lookup, a Prosper store path spelled out, or a Bundle.main lookup of a file in the
    /// bundle, in an engine folder, goes through EngineHost instead. The bundled bun and plugin host (Harness) are
    /// not engine tools yet and are the known Bundle.main file lookups.
    func testNoEngineFolderLooksUpSupportOrBundledTools() throws {
        let support = try NSRegularExpression(pattern: #"applicationSupportDirectory|"[^"\n]*Application Support/Prosper"#)
        let bundle = try NSRegularExpression(pattern: #"Bundle\.main\.(resourceURL|resourcePath|bundleURL|bundlePath|url\(|path\(|executable|auxiliaryExecutable|builtInPlugIns|privateFrameworks|sharedSupport)|\bbundledSystemDir\b"#)
        var supportHits: [String] = [], bundleHits: [String] = []
        let sources = try engineSources()
        XCTAssertGreaterThan(sources.count, 50, "the guard read the engine folders")
        for (name, text) in sources {
            for (i, line) in text.components(separatedBy: "\n").enumerated()
            where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                let range = NSRange(line.startIndex..., in: line)
                if support.firstMatch(in: line, range: range) != nil { supportHits.append("\(name):\(i + 1)") }
                if bundle.firstMatch(in: line, range: range) != nil { bundleHits.append(name) }
            }
        }
        XCTAssertEqual(supportHits, [])
        XCTAssertEqual(bundleHits.sorted(), ["Harness/BunHarness.swift", "Harness/BunHarness.swift"])
    }

    /// The tool sites no row can run (each returns nil under XCTest, and stays so) read the host's tools.
    func testTheXCTestGuardedToolSitesReadTheHost() throws {
        let sources = Dictionary(try engineSources().map { ($0.name, $0.text) }, uniquingKeysWith: { a, _ in a })
        let runtime = try XCTUnwrap(sources["AgentPool/AgentPoolRuntime.swift"])
        XCTAssertTrue(runtime.contains("let tools = EngineHost.current.tools"))
        XCTAssertTrue(runtime.contains("let keeperExe = tools.poolKeeper.path"))
        XCTAssertTrue(runtime.contains("launcherPath: tools.poolLauncher?.path)"))
        let island = try XCTUnwrap(sources["AgentIsland/AgentIslandController.swift"])
        XCTAssertTrue(island.contains(#"guard NSClassFromString("XCTestCase") == nil, let p = EngineHost.current.tools.dch?.path,"#))
    }
}
