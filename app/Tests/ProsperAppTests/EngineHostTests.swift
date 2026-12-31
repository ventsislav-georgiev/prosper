@testable import ProsperExtensions
import ProsperClipboard
import ProsperControl
import os
@testable import ProsperEngineKernel
import ProsperCore
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool
@testable import ProsperDCH

/// #2639 (docs/prosper-as-library.md section 2.4, step 1a): the engine folders' Application Support paths and bundled
/// tools come from EngineHost.current. The default is today's values; an injected host moves each one; and no engine
/// folder looks Application Support or a bundled tool up by itself. Every row restores EngineHost.current (tearDown).
/// No row creates, runs or reads anything under the default host's paths: they are only compared.
final class EngineHostTests: XCTestCase {
    nonisolated(unsafe) private var saved: EngineHost?
    /// #2640: a row's scratch store (in memory, never the real defaults) and the key it wrote, cleared in tearDown.
    nonisolated(unsafe) private var scratch: (store: UserDefaults, key: String)?

    override func setUp() {
        super.setUp()
        saved = EngineHost.current
    }

    override func tearDown() {
        if let saved { EngineHost.current = saved }
        if let scratch { scratch.store.removeObject(forKey: scratch.key) }
        scratch = nil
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
        XCTAssertEqual(tools.poolKeeper?.path, Bundle.main.bundleURL.appending(path: "Contents/MacOS/CCPoolKeeper").path)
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
        XCTAssertEqual(t.poolKeeper?.path, "/Users/example/Applications/Example.app/Contents/MacOS/CCPoolKeeper")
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

    // MARK: #2640 defaults and logging

    /// The default host reads the app's one store: Preferences.defaults, which under XCTest is still the in-memory
    /// private suite (#535), never UserDefaults.standard.
    func testTheDefaultHostReadsTheAppsOneStore() {
        XCTAssertTrue(EngineHost.current.defaults === Preferences.defaults)
        XCTAssertTrue(EngineHost.standard.defaults === Preferences.defaults)
        XCTAssertTrue(Preferences.defaults is XCTestDefaults, "the private test suite is kept")
        XCTAssertFalse(EngineHost.current.defaults === UserDefaults.standard)
        XCTAssertTrue(EngineHost.current.log is ProsperEngineLog)
    }

    /// A host with its own (scratch) store: an engine site that read Preferences.defaults reads the host's store.
    @MainActor
    func testAnInjectedHostRoutesADefaultsRead() throws {
        let scratch = scratchDefaults("engine-host")
        let key = "engineHostTests.routed"
        scratch.set("api-qa", forKey: key)
        self.scratch = (scratch, key)
        EngineHost.current = EngineHost(storageRoot: EngineHost.current.storageRoot, tools: EngineHost.current.tools,
                                        defaults: scratch)
        XCTAssertEqual(EngineHost.current.defaults.string(forKey: key), "api-qa")
        XCTAssertTrue(Preferences.defaults.string(forKey: key) == nil, "the app's store is not written")
        // AgentPoolPaneModel's defaults argument (Preferences.defaults before #2640) now defaults to the host's store.
        let dir = tempDir()
        let log = AgentPoolCapturingLogger()
        let store = AgentPoolStore(directory: dir.appendingPathComponent("ccpool"), logger: log)
        let secrets = AgentPoolMemorySecrets()
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        let service = AgentPoolService(config: cfg, store: store, secrets: secrets, logger: log)
        let model = AgentPoolPaneModel(store: store, secrets: secrets, service: service, logger: log,
                                       probeBase: cfg.upstream, vaultURL: dir.appendingPathComponent("old"))
        XCTAssertTrue(model.defaults === scratch)
        // The setter swaps the store, as a whole-host assignment does.
        EngineHost.current.defaults = Preferences.defaults
        XCTAssertTrue(EngineHost.current.defaults === Preferences.defaults)
    }

    // MARK: #2652 the engine settings reader

    /// Each setting the reader has: its value when the key is unset (the default Preferences' accessor had before
    /// #2652), then the value written under the key's literal name. A scratch suite, never the app's store.
    func testTheEngineReaderReturnsEachDefaultThenTheWrittenValue() {
        let scratch = scratchDefaults("engine-settings")
        let key = "agentIslandCodexCommand"
        self.scratch = (scratch, key)
        let settings = EngineSettings(store: scratch)
        XCTAssertEqual(EngineSettings.Key.agentIslandCodexCommand, key, "the name Preferences used")
        XCTAssertEqual(settings.agentIslandCodexCommand, "", "unset: empty, the caller runs plain codex")
        scratch.set("codex --search", forKey: key)
        XCTAssertEqual(settings.agentIslandCodexCommand, "codex --search")
        XCTAssertEqual(EngineSettings(store: scratch).agentIslandCodexCommand, "codex --search")
    }

    /// The AgentPool folder's setting reads follow a host that swaps its store: the pool pane's Codex login command
    /// (Preferences.agentIslandCodexCommand before #2652, which read the app's store whatever the host held).
    @MainActor
    func testAgentPoolReadsFollowASwappedHostStore() throws {
        let scratch = scratchDefaults("engine-settings-pool")
        let key = "agentIslandCodexCommand"
        scratch.set("codex --profile api-qa", forKey: key)
        self.scratch = (scratch, key)
        let dir = tempDir()
        let log = AgentPoolCapturingLogger()
        let store = AgentPoolStore(directory: dir.appendingPathComponent("ccpool"), logger: log)
        let secrets = AgentPoolMemorySecrets()
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        let service = AgentPoolService(config: cfg, store: store, secrets: secrets, logger: log)
        let model = AgentPoolPaneModel(store: store, secrets: secrets, service: service, logger: log,
                                       probeBase: cfg.upstream, vaultURL: dir.appendingPathComponent("old"))
        let app = model.codexCommand()
        XCTAssertNotEqual(app, ["codex", "--profile", "api-qa"], "the default host reads the app's store, not the scratch one")
        EngineHost.current.defaults = scratch
        XCTAssertEqual(EngineSettings.current.agentIslandCodexCommand, "codex --profile api-qa")
        XCTAssertEqual(model.codexCommand(), ["codex", "--profile", "api-qa"])
        XCTAssertTrue(Preferences.agentIslandCodexCommand != "codex --profile api-qa", "the app's store is not written")
        // The host's store unset: the default, plain codex.
        scratch.removeObject(forKey: key)
        XCTAssertEqual(model.codexCommand(), ["codex"])
        // Swapped back: the app's store again.
        EngineHost.current.defaults = Preferences.defaults
        XCTAssertEqual(model.codexCommand(), app)
    }

    /// #2652 slice 2: the Server, Harness and SessionBackend settings. Each name is the literal Preferences used, each
    /// unset read is the default Preferences' accessor had (ProsperCore's and the registry's own where it read them),
    /// and each written value reads back. A scratch suite, never the app's store.
    func testTheEngineReaderReturnsTheServerAndHarnessDefaultsThenTheWrittenValues() throws {
        let s = scratchDefaults("engine-settings-server")
        let e = EngineSettings(store: s)
        typealias K = EngineSettings.Key
        let names: [(String, String)] = [
            (K.agentModel, "agentModel"), (K.agentPersona, "agentPersona"), (K.agentMCPServers, "agentMCPServers"),
            (K.agentHooks, "agentHooks"), (K.agentWritableRoots, "agentWritableRoots"), (K.agentTemperature, "agentTemperature"),
            (K.agentTopP, "agentTopP"), (K.remoteTerminalEnabled, "remoteTerminalEnabled"),
            (K.isolateRemoteSessions, "isolateRemoteSessions"), (K.sessionBackendPath, "sessionBackendPath"),
            (K.clipboardHistoryEnabled, SettingsKeys.clipboardHistoryEnabled), (K.clipboardSyncWithPhone, "clipboardSyncWithPhone"),
            (K.runCommandsFromPhone, "runCommandsFromPhone"), (K.remoteAllowWhenTailscaleDown, "remoteAllowWhenTailscaleDown"),
            (K.agentIslandDefaultModel, "agentIslandDefaultModel"), (K.agentIslandDefaultEffort, "agentIslandDefaultEffort"),
            (K.agentIslandSidekickPattern, "agentIslandSidekickPattern"),
            (K.agentIslandSidekickPatternUpdated, "agentIslandSidekickPatternUpdated"),
            (K.agentIslandSessionGroups, "agentIslandSessionGroups"), (K.agentIslandSessionGroupsUpdated, "agentIslandSessionGroupsUpdated"),
            (K.agentIslandSessionGroupAutoColors, "agentIslandSessionGroupAutoColors"),
            // #2652 slice 3: the AgentIsland folder's.
            (K.agentIslandSessions, "agentIslandSessions"), (K.agentIslandClick, "agentIslandClick"),
            (K.agentIslandTerminal, "agentIslandTerminal"), (K.agentIslandShowAgents, "agentIslandShowAgents"),
            (K.agentIslandShowShells, "agentIslandShowShells"), (K.agentIslandShowQuestions, "agentIslandShowQuestions"),
            (K.agentIslandShowOpenPRs, "agentIslandShowOpenPRs"), (K.agentIslandShowMerged, "agentIslandShowMerged"),
            (K.agentIslandShowModel, "agentIslandShowModel"), (K.agentIslandShowEffort, "agentIslandShowEffort"),
            (K.agentIslandShowState, "agentIslandShowState"), (K.agentIslandShowAge, "agentIslandShowAge"),
            (K.agentIslandShowShortcut, "agentIslandShowShortcut"), (K.agentIslandSort, "agentIslandSort"),
            (K.agentIslandSidekickTabs, "agentIslandSidekickTabs"), (K.agentIslandHideEmptyGroups, "agentIslandHideEmptyGroups"),
            (K.agentBlocks, "agentBlocks"),   // #2790
            (K.agentIslandDchGroupsAdoptChecked, "agentIslandDchGroupsAdoptChecked"),
            (K.agentIslandDchGroupNames, "agentIslandDchGroupNames"),   // #3312
            (K.agentIslandDchGroupTried, "agentIslandDchGroupTried"),   // #3384
            (K.agentIslandNewSessionCommand, "agentIslandNewSessionCommand"), (K.agentIslandAutoAllow, "agentIslandAutoAllow"),
            (K.agentIslandFollowsTheme, "agentIslandFollowsTheme"), (K.agentIslandShowPlanUsage, "agentIslandShowPlanUsage"),
            (K.agentIslandOtherMacs, "agentIslandOtherMacs"), (K.agentIslandOtherMacListed, "agentIslandOtherMacListed"),   // #3300
            // #2652 slice 4: the AgentWindow folder's (not its Xray files).
            (K.agentWindowCollapsedSections, "agentWindowCollapsedSections"), (K.agentWindowClipboardWrites, "agentWindowClipboardWrites"),
            (K.agentWindowTerminalFontSize, "agentWindowTerminalFontSize"), (K.agentWindowNewSessionFolder, "agentWindowNewSessionFolder"),
            (K.agentWindowNewSessionStart, "agentWindowNewSessionStart"),
            (K.agentWindowNewSessionFixedFolder, "agentWindowNewSessionFixedFolder"), (K.agentWindowLayouts, "agentWindowLayouts"),
            (K.agentWindowSidebarHidden, "agentWindowSidebarHidden"), (K.agentWindowStyle, "agentWindowStyle"),
            (K.agentWindowRoundedCorners, "agentWindowRoundedCorners"), (K.agentWindowKeepsLastScreen, "agentWindowKeepsLastScreen"),
            (K.agentSidebarMode, "agentSidebarMode"), (K.agentSidebarWidth, "agentSidebarWidth"),
            (K.agentTerminalColours, "agentTerminalColours"), (K.xrayLastTab, "xrayLastTab"), (K.xrayBottomTab, "xrayBottomTab"),
            // #2652 slice 5: the AgentWindow folder's X-ray files.
            (K.xrayFollowsTheme, "xrayFollowsTheme"), (K.xrayHideAgentMessages, "xrayHideAgentMessages"),
            (K.xrayDocked, "xrayDocked"), (K.xrayPlacement, "xrayPlacement"), (K.xrayPlacementTop, "xrayPlacementTop"),
            (K.xrayPlacementBottom, "xrayPlacementBottom"), (K.xrayHiddenBand, "xrayHiddenBand"),
            (K.xraySidebarFraction, "xraySidebarFraction"), (K.xrayDockBottomFraction, "xrayDockBottomFraction"),
            (K.xrayQuakeFractionTop, "xrayQuakeFractionTop"), (K.xrayQuakeFractionBottom, "xrayQuakeFractionBottom"),
            (K.xrayDrawerOpen, "xrayDrawerOpen"), (K.xrayOpenWithNewSessions, "xrayOpenWithNewSessions"),
            (K.xrayRemembered, "xrayRemembered"), (K.xrayDrawerWidth, "xrayDrawerWidth"),
            (K.xrayDrawerWidthBottom, "xrayDrawerWidthBottom"), (K.xrayBottomFraction, "xrayBottomFraction"),
            (K.xrayTopCollapsed, "xrayTopCollapsed"),
        ]
        defer { for (_, k) in names { s.removeObject(forKey: k) } }
        for (name, literal) in names { XCTAssertEqual(name, literal, "the name Preferences used") }
        XCTAssertEqual(Set(names.map(\.1)).count, names.count, "one key per setting")
        let ram = AgentModelRegistry.physicalMemoryGB
        let onDisk = AgentModelRegistry.isOnDisk
        AgentModelRegistry.physicalMemoryGB = 4096   // every built-in model fits, so a stored id reads as itself
        AgentModelRegistry.isOnDisk = { _ in false }   // the seam: no model path is looked at
        defer { AgentModelRegistry.physicalMemoryGB = ram; AgentModelRegistry.isOnDisk = onDisk }

        // Unset: the accessor's default.
        XCTAssertEqual(e.agentModel, AgentModelRegistry.defaultId(physicalMemoryGB: 4096))
        XCTAssertEqual(e.agentPersona, "build")
        XCTAssertEqual(e.mcpServers, [])
        XCTAssertEqual(e.hooks, [])
        XCTAssertEqual(e.agentWritableRoots, [])
        XCTAssertEqual(e.agentTemperature, 0.7)
        XCTAssertEqual(e.agentTopP, 1.0)
        XCTAssertFalse(e.remoteTerminalEnabled)
        XCTAssertFalse(e.isolateRemoteSessions)
        XCTAssertEqual(e.sessionBackendPath, "")
        XCTAssertEqual(e.clipboardHistoryEnabled, SettingsKeys.Defaults.clipboardHistoryEnabled)
        XCTAssertFalse(e.clipboardSyncWithPhone)
        XCTAssertFalse(e.clipboardSyncActive, "the toggle is off when unset")
        XCTAssertFalse(e.runCommandsFromPhone)
        XCTAssertFalse(e.remoteAllowWhenTailscaleDown)
        XCTAssertEqual(e.agentIslandDefaultModel, "")
        XCTAssertEqual(e.agentIslandDefaultEffort, "")
        XCTAssertEqual(e.agentIslandSessionGroups.map(\.pattern), [AgentIsland.sidekickDefault], "the one Sidekicks group")
        XCTAssertEqual(e.agentIslandSessionGroups.first?.id, SessionGroup.sidekicksID)
        XCTAssertFalse(e.agentIslandSessionGroupsStored)
        XCTAssertEqual(e.agentIslandSidekickPattern, AgentIsland.sidekickDefault)
        XCTAssertEqual(e.agentIslandSidekickPatternUpdated, 0)
        XCTAssertEqual(e.agentIslandSessionGroupsUpdated, 0)
        XCTAssertEqual(e.sessionGroupAutoColors, [:])
        XCTAssertTrue(e.legacyRefusal("") == nil, "no list stored: nothing is refused")
        // #2652 slice 3, unset.
        XCTAssertTrue(e.agentIslandSessions == nil, "Show sessions unset: nil (all)")
        XCTAssertTrue(e.agentIslandClick == nil, "row click unset: nil (sessions)")
        XCTAssertTrue(e.agentIslandTerminal == nil, "terminal unset: nil (the fallback)")
        XCTAssertEqual(e.agentIslandRowDetails, AgentIslandRowDetails(), "every toggle its default, no Default model or effort")
        XCTAssertEqual(e.agentIslandSort, .name, "#1913: unset sorts by name")
        XCTAssertFalse(e.agentIslandSidekickTabs)
        XCTAssertFalse(e.agentIslandHideEmptyGroups)
        XCTAssertFalse(e.agentBlocks, "#2790: off when unset")
        XCTAssertFalse(e.agentIslandDchGroupsAdoptChecked)
        XCTAssertEqual(e.agentIslandNewSessionCommand, "")
        XCTAssertFalse(e.agentIslandAutoAllow)
        XCTAssertFalse(e.agentIslandFollowsTheme)
        XCTAssertTrue(e.agentIslandShowPlanUsage, "#1552: on when unset")
        XCTAssertTrue(e.agentIslandOtherMacs, "#3300: on when unset")
        XCTAssertFalse(e.agentIslandOtherMacListed)
        // #2652 slice 4, unset.
        XCTAssertEqual(e.agentWindowCollapsedSections, [])
        XCTAssertTrue(e.agentWindowClipboardWrites, "OQ-66: on when unset")
        XCTAssertTrue(e.agentWindowTerminalFontSize == nil, "#895: unset is today's size")
        XCTAssertTrue(e.agentWindowNewSessionFolder == nil)
        XCTAssertEqual(e.agentWindowNewSessionStart, .focused)
        XCTAssertTrue(e.agentWindowNewSessionFixedFolder == nil)
        // The default store mints fresh layout and pane ids on every decode: compare its shape, not two decodes.
        let layouts = e.agentWindowLayouts
        XCTAssertEqual(layouts.layouts.count, 1, "the default store: one layout")
        XCTAssertEqual(layouts.active, layouts.layouts.first?.id)
        guard case .leaf(let pane)? = layouts.layouts.first?.tree else { return XCTFail("the default layout is one pane") }
        XCTAssertTrue(pane.target == nil, "the default pane shows nothing yet")
        XCTAssertFalse(e.agentWindowSidebarHidden)
        XCTAssertEqual(e.agentWindowStyle, .borderless, "#1478")
        XCTAssertFalse(e.agentWindowRoundedCorners)
        XCTAssertFalse(e.agentWindowKeepsLastScreen)
        XCTAssertEqual(e.agentSidebarMode, .full)
        XCTAssertTrue(e.agentSidebarWidth == nil)
        XCTAssertEqual(e.agentTerminalColours, "prosper")
        XCTAssertEqual(e.xrayLastTab, .tasks, "#2145: unset reads Tasks")
        XCTAssertTrue(s.object(forKey: "xrayBottomTab") == nil, "nothing to migrate: nothing written")
        XCTAssertEqual(EngineSettings.agentWindowTerminalFontRange, 8.0...32.0)
        XCTAssertEqual(Preferences.agentWindowTerminalFontRange, EngineSettings.agentWindowTerminalFontRange, "one range")
        // #2652 slice 5, unset.
        XCTAssertFalse(e.xrayFollowsTheme, "#2041: off when unset")
        XCTAssertTrue(e.xrayHideAgentMessages, "#1815: on when unset")
        XCTAssertTrue(e.xrayDocked, "#2055: on when unset")
        XCTAssertEqual(e.xrayPlacement, .right)
        XCTAssertEqual(e.xrayBandPlacement(.top), .right)
        XCTAssertEqual(e.xrayBandPlacement(.bottom), .right)
        XCTAssertTrue(e.xrayHiddenBand == nil, "both bands shown")
        XCTAssertTrue(e.xraySidebarFraction == nil)
        XCTAssertTrue(e.xrayDockBottomFraction == nil)
        XCTAssertTrue(e.xrayQuakeFraction(.top) == nil)
        XCTAssertTrue(e.xrayQuakeFraction(.bottom) == nil)
        XCTAssertTrue(e.xrayDrawerWidth == nil)
        XCTAssertTrue(e.xrayBandWidth(.top) == nil)
        XCTAssertTrue(e.xrayBandWidth(.bottom) == nil)
        XCTAssertFalse(e.xrayBandWidthSet(.top))
        XCTAssertFalse(e.xrayBandWidthSet(.bottom))
        XCTAssertTrue(e.xrayBottomFraction == nil)
        XCTAssertFalse(e.xrayTopCollapsed)
        XCTAssertEqual(e.xrayBottomTab, .prs, "#2145: PRs unless set")
        // #2263: unset, the drawer's open state seeds from the dropped setting (on when that is unset too), once.
        XCTAssertTrue(e.xrayDrawerOpen, "nothing stored: open")
        XCTAssertEqual(s.object(forKey: "xrayDrawerOpen") as? Bool, true, "seeded into the store read")

        // Written: the value read back.
        let model = try XCTUnwrap(AgentModelRegistry.models.last?.id)
        s.set(model, forKey: "agentModel")
        s.set("plan", forKey: "agentPersona")
        let server = MCPServer(id: "fs")
        s.set(try JSONEncoder().encode([server]), forKey: "agentMCPServers")
        let hook = HookRule(id: "h1")
        s.set(try JSONEncoder().encode([hook]), forKey: "agentHooks")
        s.set(["/Users/example/scratch"], forKey: "agentWritableRoots")
        s.set(0.2, forKey: "agentTemperature")
        s.set(0.9, forKey: "agentTopP")
        for k in ["remoteTerminalEnabled", "isolateRemoteSessions", "clipboardSyncWithPhone", "runCommandsFromPhone",
                  "remoteAllowWhenTailscaleDown"] { s.set(true, forKey: k) }
        s.set(!SettingsKeys.Defaults.clipboardHistoryEnabled, forKey: SettingsKeys.clipboardHistoryEnabled)
        s.set("/Users/example/bin/dch", forKey: "sessionBackendPath")
        s.set("opus", forKey: "agentIslandDefaultModel")
        s.set("high", forKey: "agentIslandDefaultEffort")
        s.set("-api", forKey: "agentIslandSidekickPattern")
        s.set(NSNumber(value: Int64(41)), forKey: "agentIslandSidekickPatternUpdated")
        XCTAssertEqual(e.agentIslandSidekickPattern, "-api", "no list stored: the #571 key")
        XCTAssertEqual(e.agentIslandSessionGroupsUpdated, 41, "groups stamp unset: the sidekick stamp")
        s.set(NSNumber(value: Int64(42)), forKey: "agentIslandSessionGroupsUpdated")
        s.set(["sidekicks": "#112233"], forKey: "agentIslandSessionGroupAutoColors")

        XCTAssertEqual(e.agentModel, model)
        s.set("example/unknown-model", forKey: "agentModel")
        XCTAssertEqual(e.agentModel, AgentModelRegistry.defaultId(physicalMemoryGB: 4096), "an unknown id heals to the default")
        XCTAssertEqual(e.agentPersona, "plan")
        XCTAssertEqual(e.mcpServers, [server])
        XCTAssertEqual(e.hooks, [hook])
        XCTAssertEqual(e.agentWritableRoots, ["/Users/example/scratch"])
        XCTAssertEqual(e.agentTemperature, 0.2)
        XCTAssertEqual(e.agentTopP, 0.9)
        XCTAssertTrue(e.remoteTerminalEnabled)
        XCTAssertTrue(e.isolateRemoteSessions)
        XCTAssertEqual(e.sessionBackendPath, "/Users/example/bin/dch")
        XCTAssertEqual(e.clipboardHistoryEnabled, !SettingsKeys.Defaults.clipboardHistoryEnabled)
        XCTAssertTrue(e.clipboardSyncWithPhone)
        XCTAssertEqual(e.clipboardSyncActive, e.clipboardHistoryEnabled, "the toggle on: history decides")
        s.set(true, forKey: SettingsKeys.clipboardHistoryEnabled)
        XCTAssertTrue(e.clipboardSyncActive, "both on")
        s.set(false, forKey: "clipboardSyncWithPhone")
        XCTAssertFalse(e.clipboardSyncActive, "history on, the toggle off")
        XCTAssertTrue(e.runCommandsFromPhone)
        XCTAssertTrue(e.remoteAllowWhenTailscaleDown)
        XCTAssertEqual(e.agentIslandDefaultModel, "opus")
        XCTAssertEqual(e.agentIslandDefaultEffort, "high")
        XCTAssertEqual(e.agentIslandSidekickPatternUpdated, 41)
        XCTAssertEqual(e.agentIslandSessionGroupsUpdated, 42)
        XCTAssertEqual(e.sessionGroupAutoColors, ["sidekicks": "#112233"])

        // #2652 slice 3, written: each toggle stored against its default, so a key read from the wrong name fails.
        s.set("remote", forKey: "agentIslandSessions")
        s.set("terminal", forKey: "agentIslandClick")
        s.set("example-terminal", forKey: "agentIslandTerminal")
        let d = AgentIslandRowDetails()
        let toggles: [(String, WritableKeyPath<AgentIslandRowDetails, Bool>)] = [
            ("agentIslandShowAgents", \.agents), ("agentIslandShowOpenPRs", \.openPRs), ("agentIslandShowMerged", \.merged),
            ("agentIslandShowModel", \.model), ("agentIslandShowEffort", \.effort), ("agentIslandShowState", \.state),
            ("agentIslandShowAge", \.age), ("agentIslandShowShortcut", \.shortcut), ("agentIslandShowShells", \.shells),
            ("agentIslandShowQuestions", \.questions)]
        var flipped = d
        for (k, path) in toggles { s.set(!d[keyPath: path], forKey: k); flipped[keyPath: path] = !d[keyPath: path] }
        flipped.defaultModel = "opus"   // the stored Default model and effort above
        flipped.defaultEffort = "high"
        s.set("activity", forKey: "agentIslandSort")
        for k in ["agentIslandSidekickTabs", "agentIslandHideEmptyGroups", "agentIslandDchGroupsAdoptChecked",
                  "agentIslandAutoAllow", "agentIslandFollowsTheme", "agentBlocks"] { s.set(true, forKey: k) }
        s.set(false, forKey: "agentIslandShowPlanUsage")
        s.set(false, forKey: "agentIslandOtherMacs")
        s.set(true, forKey: "agentIslandOtherMacListed")
        s.set("headroom wrap claude", forKey: "agentIslandNewSessionCommand")
        XCTAssertEqual(e.agentIslandSessions, "remote")
        XCTAssertEqual(e.agentIslandClick, "terminal")
        XCTAssertEqual(e.agentIslandTerminal, "example-terminal")
        XCTAssertEqual(e.agentIslandRowDetails, flipped, "every toggle read under its own key, the Default model and effort with it")
        XCTAssertEqual(e.agentIslandSort, .activity)
        XCTAssertTrue(e.agentIslandSidekickTabs)
        XCTAssertTrue(e.agentIslandHideEmptyGroups)
        XCTAssertTrue(e.agentBlocks)
        XCTAssertTrue(e.agentIslandDchGroupsAdoptChecked)
        XCTAssertTrue(e.agentIslandAutoAllow)
        XCTAssertTrue(e.agentIslandFollowsTheme)
        XCTAssertFalse(e.agentIslandShowPlanUsage)
        XCTAssertFalse(e.agentIslandOtherMacs)
        XCTAssertTrue(e.agentIslandOtherMacListed)
        XCTAssertEqual(e.agentIslandNewSessionCommand, "headroom wrap claude")

        // #2652 slice 4, written: each value stored away from its default, so a key read from the wrong name fails.
        s.set(["Sidekicks", "group:g9"], forKey: "agentWindowCollapsedSections")
        s.set(false, forKey: "agentWindowClipboardWrites")
        s.set("/Users/example/last", forKey: "agentWindowNewSessionFolder")
        s.set("fixed", forKey: "agentWindowNewSessionStart")
        s.set("/Users/example/fixed", forKey: "agentWindowNewSessionFixedFolder")
        let first = PaneLayout.single(.session(dir: "/tmp/dch-test", name: "api"))
        let second = PaneLayout.single(.session(dir: "/tmp/dch-test", name: "api-qa"))
        s.set(try PaneLayoutStore(layouts: [first, second], active: second.id, mru: [second.id]).encode(), forKey: "agentWindowLayouts")
        for k in ["agentWindowSidebarHidden", "agentWindowRoundedCorners", "agentWindowKeepsLastScreen"] { s.set(true, forKey: k) }
        s.set("noTitleBar", forKey: "agentWindowStyle")
        s.set("mini", forKey: "agentSidebarMode")
        s.set(260.0, forKey: "agentSidebarWidth")
        s.set("ghostty", forKey: "agentTerminalColours")
        s.set("Memory", forKey: "xrayLastTab")
        XCTAssertEqual(e.agentWindowCollapsedSections, [AgentSidebar.groupFold(SessionGroup.sidekicksID), "group:g9"],
                       "#1759: the old Sidekicks title reads as its group's fold key")
        XCTAssertFalse(e.agentWindowClipboardWrites)
        XCTAssertEqual(e.agentWindowNewSessionFolder, "/Users/example/last")
        XCTAssertEqual(e.agentWindowNewSessionStart, .fixed)
        XCTAssertEqual(e.agentWindowNewSessionFixedFolder, "/Users/example/fixed")
        XCTAssertEqual(e.agentWindowLayouts.layouts.count, 2)
        XCTAssertEqual(e.agentWindowLayouts.activeLayout?.id, second.id)
        XCTAssertTrue(e.agentWindowSidebarHidden)
        XCTAssertEqual(e.agentWindowStyle, .noTitleBar)
        XCTAssertTrue(e.agentWindowRoundedCorners)
        XCTAssertTrue(e.agentWindowKeepsLastScreen)
        XCTAssertEqual(e.agentSidebarMode, .mini)
        XCTAssertEqual(e.agentSidebarWidth, 260)
        XCTAssertEqual(e.agentTerminalColours, "ghostty")
        XCTAssertEqual(e.xrayLastTab, .memory)
        // The terminal size: a stored size reads back, one past the range is clamped, and outside data reads as unset.
        s.set(14.0, forKey: "agentWindowTerminalFontSize")
        XCTAssertEqual(e.agentWindowTerminalFontSize, 14)
        s.set(99.0, forKey: "agentWindowTerminalFontSize")
        XCTAssertEqual(e.agentWindowTerminalFontSize, 32, "clamped to the range's top")
        s.set(2.0, forKey: "agentWindowTerminalFontSize")
        XCTAssertEqual(e.agentWindowTerminalFontSize, 8, "clamped to the range's bottom")
        s.set(true, forKey: "agentWindowTerminalFontSize")
        XCTAssertTrue(e.agentWindowTerminalFontSize == nil, "a Bool is not a size")
        s.set(-3.0, forKey: "agentSidebarWidth")
        XCTAssertTrue(e.agentSidebarWidth == nil, "not positive: unset")
        // #2145: a stored Questions tab moves to the bottom pane and the top reads Tasks, in the reader's own store.
        s.set("Questions", forKey: "xrayLastTab")
        XCTAssertEqual(e.xrayLastTab, .tasks)
        XCTAssertEqual(s.string(forKey: "xrayBottomTab"), "Questions", "migrated into the store read")
        XCTAssertEqual(s.string(forKey: "xrayLastTab"), "Tasks")
        XCTAssertEqual(e.xrayBottomTab, .questions, "the migrated tab reads in the bottom pane")
        s.set("Questions", forKey: "xrayLastTab")
        s.set("Agents", forKey: "xrayBottomTab")
        XCTAssertEqual(e.xrayBottomTab, .questions, "the bottom pane's read migrates first, as Preferences' did")
        s.set("Shells", forKey: "xrayBottomTab")
        XCTAssertEqual(e.xrayBottomTab, .shells)

        // #2652 slice 5, written: each value stored away from its default, so a key read from the wrong name fails.
        s.set(true, forKey: "xrayFollowsTheme")
        s.set(false, forKey: "xrayHideAgentMessages")
        s.set(false, forKey: "xrayDocked")
        s.set("bottom", forKey: "xrayHiddenBand")
        s.set(true, forKey: "xrayTopCollapsed")
        XCTAssertTrue(e.xrayFollowsTheme)
        XCTAssertFalse(e.xrayHideAgentMessages)
        XCTAssertFalse(e.xrayDocked)
        XCTAssertEqual(e.xrayHiddenBand, .bottom)
        XCTAssertTrue(e.xrayTopCollapsed)
        // #2483: a band's own placement wins; unset or unknown, the shared one.
        s.set("left", forKey: "xrayPlacement")
        XCTAssertEqual(e.xrayPlacement, .left)
        XCTAssertEqual(e.xrayBandPlacement(.top), .left, "no band key: the shared placement")
        s.set("quake", forKey: "xrayPlacementTop")
        s.set("sidebar", forKey: "xrayPlacementBottom")
        XCTAssertEqual(e.xrayBandPlacement(.top), .quake)
        XCTAssertEqual(e.xrayBandPlacement(.bottom), .sidebar)
        s.set("nowhere", forKey: "xrayPlacementTop")
        XCTAssertEqual(e.xrayBandPlacement(.top), .left, "an unknown band value reads as unset")
        // #2458, #2521: the split fractions, each under its own key; a Bool is not a fraction.
        s.set(0.25, forKey: "xraySidebarFraction")
        s.set(0.5, forKey: "xrayDockBottomFraction")
        s.set(0.3, forKey: "xrayQuakeFractionTop")
        s.set(0.6, forKey: "xrayQuakeFractionBottom")
        XCTAssertEqual(e.xraySidebarFraction, 0.25)
        XCTAssertEqual(e.xrayDockBottomFraction, 0.5)
        XCTAssertEqual(e.xrayQuakeFraction(.top), 0.3)
        XCTAssertEqual(e.xrayQuakeFraction(.bottom), 0.6)
        s.set(true, forKey: "xraySidebarFraction")
        XCTAssertTrue(e.xraySidebarFraction == nil, "a Bool is not a fraction")
        // #1473, #2486: the widths: the bottom reads the top's until its own is stored; not positive reads as unset.
        s.set(560.0, forKey: "xrayDrawerWidth")
        XCTAssertEqual(e.xrayDrawerWidth, 560)
        XCTAssertEqual(e.xrayBandWidth(.top), 560)
        XCTAssertEqual(e.xrayBandWidth(.bottom), 560, "no own width: the top's")
        XCTAssertTrue(e.xrayBandWidthSet(.top))
        XCTAssertFalse(e.xrayBandWidthSet(.bottom))
        s.set(460.0, forKey: "xrayDrawerWidthBottom")
        XCTAssertEqual(e.xrayBandWidth(.bottom), 460)
        XCTAssertTrue(e.xrayBandWidthSet(.bottom))
        s.set(-1.0, forKey: "xrayDrawerWidthBottom")
        XCTAssertEqual(e.xrayBandWidth(.bottom), 560, "not positive: unset, the top's")
        XCTAssertFalse(e.xrayBandWidthSet(.bottom))
        // #2066: the bottom pane's fraction, clamped to 0...1; a Bool reads as unset.
        s.set(0.3, forKey: "xrayBottomFraction")
        XCTAssertEqual(e.xrayBottomFraction, 0.3)
        s.set(1.5, forKey: "xrayBottomFraction")
        XCTAssertEqual(e.xrayBottomFraction, 1, "clamped to the top")
        s.set(-0.2, forKey: "xrayBottomFraction")
        XCTAssertEqual(e.xrayBottomFraction, 0, "clamped to the bottom: folded")
        s.set(true, forKey: "xrayBottomFraction")
        XCTAssertTrue(e.xrayBottomFraction == nil, "a Bool is not a fraction")
        // #2263: a stored open state reads as stored; unset, the dropped setting seeds it and both old keys go.
        s.set(false, forKey: "xrayDrawerOpen")
        XCTAssertFalse(e.xrayDrawerOpen)
        s.removeObject(forKey: "xrayDrawerOpen")
        s.set(false, forKey: "xrayOpenWithNewSessions")
        s.set(["api": true], forKey: "xrayRemembered")
        XCTAssertFalse(e.xrayDrawerOpen, "seeded from the dropped setting")
        XCTAssertEqual(s.object(forKey: "xrayDrawerOpen") as? Bool, false, "written once")
        XCTAssertTrue(s.object(forKey: "xrayOpenWithNewSessions") == nil, "the dropped setting is gone")
        XCTAssertTrue(s.object(forKey: "xrayRemembered") == nil, "the per-session store is gone")

        // A stored list: the groups read it, the pattern is its first non-manual group's, and 0x2d's refusal reads it.
        let list = [SessionGroup(id: "g1", name: "Manual", pattern: ""), SessionGroup(id: "g2", name: "QA", pattern: "-qa"),
                    SessionGroup(id: "g3", name: "Bots", pattern: "-bot")]
        s.set(try JSONEncoder().encode(list), forKey: "agentIslandSessionGroups")
        XCTAssertTrue(e.agentIslandSessionGroupsStored)
        XCTAssertEqual(e.agentIslandSessionGroups.map(\.id), ["g1", "g2", "g3"])
        XCTAssertEqual(e.agentIslandSidekickPattern, "-qa", "the first non-manual group, not the #571 key")
        XCTAssertEqual(EngineSettings.legacyIndex(e.agentIslandSessionGroups), 1)
        XCTAssertEqual(e.legacyRefusal(""), EngineSettings.legacyClearRefused, "clearing g2 would move 0x2d to g3")
        XCTAssertTrue(e.legacyRefusal("-api") == nil)
        XCTAssertEqual(Preferences.legacyClearRefused, EngineSettings.legacyClearRefused, "the 0x2d reply text is one string")
    }

    /// #2652 slice 2: Preferences' setter writes the name the reader reads (one key name, the reader's). The app's store
    /// is the XCTest scratch store here; the value found is put back.
    func testPreferencesWritesTheReadersKey() {
        let before = Preferences.agentIslandDefaultEffort
        defer { Preferences.agentIslandDefaultEffort = before }
        Preferences.agentIslandDefaultEffort = "low"
        XCTAssertEqual(EngineSettings(store: EngineHost.standard.defaults).agentIslandDefaultEffort, "low")
        XCTAssertEqual(Preferences.agentIslandDefaultEffort, "low")
        // #2652 slice 3: the same for an AgentIsland setting the Settings pane writes and the controller reads.
        let command = Preferences.agentIslandNewSessionCommand, plan = Preferences.agentIslandShowPlanUsage
        defer { Preferences.agentIslandNewSessionCommand = command; Preferences.agentIslandShowPlanUsage = plan }
        Preferences.agentIslandNewSessionCommand = "  claude --chrome  "
        XCTAssertEqual(EngineSettings(store: EngineHost.standard.defaults).agentIslandNewSessionCommand, "claude --chrome",
                       "stored trimmed by the setter, read by the reader")
        Preferences.agentIslandShowPlanUsage = !plan
        XCTAssertEqual(EngineSettings(store: EngineHost.standard.defaults).agentIslandShowPlanUsage, !plan)
        // #2652 slice 4: the same for an AgentWindow setting the window writes and reads back (the sidebar's mode).
        let mode = Preferences.agentSidebarMode
        defer { Preferences.agentSidebarMode = mode }
        let other: AgentSidebarMode = mode == .slide ? .mini : .slide
        Preferences.agentSidebarMode = other
        XCTAssertEqual(EngineSettings(store: EngineHost.standard.defaults).agentSidebarMode, other)
        // #2652 slice 5: the same for X-ray drawer state XrayPanel writes and reads back (the bottom pane's fraction).
        let fraction = Preferences.xrayBottomFraction
        defer { Preferences.xrayBottomFraction = fraction }
        Preferences.xrayBottomFraction = 0.35
        XCTAssertEqual(EngineSettings(store: EngineHost.standard.defaults).xrayBottomFraction, 0.35)
    }

    /// #2652 slice 2: Server sites read the host's store. Each is read twice with the scratch value flipped, so the
    /// answer follows the swapped store whatever the app's store holds; the app's store is never written.
    func testServerReadsFollowASwappedHostStore() throws {
        let s = scratchDefaults("engine-settings-server-sites")
        let keys = ["isolateRemoteSessions", "runCommandsFromPhone", "clipboardSyncWithPhone", SettingsKeys.clipboardHistoryEnabled,
                    "agentIslandSidekickPattern", "agentIslandSidekickPatternUpdated", "agentIslandSessionGroups",
                    "agentIslandSessionGroupsUpdated"]
        defer { for k in keys { s.removeObject(forKey: k) } }
        let override = DchCommand.isolateOverride
        DchCommand.isolateOverride = nil
        defer { DchCommand.isolateOverride = override }
        EngineHost.current.defaults = s

        for on in [true, false] {
            s.set(on, forKey: "isolateRemoteSessions")
            XCTAssertEqual(DchCommand.isolateRemote, on, "Remote Terminal's isolation")
            s.set(on, forKey: "runCommandsFromPhone")
            XCTAssertEqual(DchCommandOps().enabled(), on, "Run commands from iPhone")
            s.set(true, forKey: SettingsKeys.clipboardHistoryEnabled)
            s.set(on, forKey: "clipboardSyncWithPhone")
            XCTAssertEqual(DchClipboardOps().enabled(), on, "Sync clipboard history with iPhone")
        }
        s.set("-api", forKey: "agentIslandSidekickPattern")
        s.set(NSNumber(value: Int64(7)), forKey: "agentIslandSidekickPatternUpdated")
        XCTAssertEqual(DchSidekickOps.current(), DchSidekickOps.Value(pattern: "-api", updated: 7), "0x2d's read")
        XCTAssertEqual(DchGroupsOps.current().groups.map(\.pattern), ["-api"], "0x2f's read: the migrated Sidekicks group")
        XCTAssertEqual(DchGroupsOps.current().updated, 7)
        s.set(try JSONEncoder().encode([SessionGroup(id: "g2", name: "QA", pattern: "-api-qa")]), forKey: "agentIslandSessionGroups")
        s.set(NSNumber(value: Int64(9)), forKey: "agentIslandSessionGroupsUpdated")
        XCTAssertEqual(DchSidekickOps.current(), DchSidekickOps.Value(pattern: "-api-qa", updated: 7))
        XCTAssertEqual(DchGroupsOps.current().groups.map(\.id), ["g2"])
        XCTAssertEqual(DchGroupsOps.current().updated, 9)
        XCTAssertTrue(Preferences.agentIslandSessionGroups.map(\.id) != ["g2"], "the app's store is not written")
    }

    /// Prosper's adapter keeps the subsystem each engine category logged under before #2640.
    /// #2652 slice 3: AgentIsland sites read the host's store: the poller's socket dirs (Show sessions and Remote
    /// Terminal's isolation) and the island's Follow theme switch. Each is read with the scratch value flipped, so the
    /// answer follows the swapped store whatever the app's store holds; the app's store is never written.
    @MainActor
    func testAgentIslandReadsFollowASwappedHostStore() throws {
        let s = scratchDefaults("engine-settings-island-sites")
        let keys = ["agentIslandSessions", "isolateRemoteSessions", "agentIslandFollowsTheme"]
        defer { for k in keys { s.removeObject(forKey: k) } }
        let mine = DchCommand.defaultSocketDir, isolated = DchCommand.isolatedSocketDir
        XCTAssertNotEqual(mine, isolated, "the two dirs differ, so the pick shows")
        EngineHost.current.defaults = s

        s.set(true, forKey: "isolateRemoteSessions")
        s.set("remote", forKey: "agentIslandSessions")
        XCTAssertEqual(AgentIsland.liveSocketDirs(), [isolated], "Show sessions: Remote only")
        s.set("mac", forKey: "agentIslandSessions")
        XCTAssertEqual(AgentIsland.liveSocketDirs(), [mine], "Show sessions: This Mac only")
        s.removeObject(forKey: "agentIslandSessions")
        XCTAssertEqual(AgentIsland.liveSocketDirs(), [mine, isolated], "unset: all sessions")
        s.set(false, forKey: "isolateRemoteSessions")
        s.set("remote", forKey: "agentIslandSessions")
        XCTAssertEqual(AgentIsland.liveSocketDirs(), [mine], "isolation off: one dir, whatever the pick")
        for on in [true, false] {
            s.set(on, forKey: "agentIslandFollowsTheme")
            XCTAssertEqual(AgentIslandInk.follows, on, "the island's Follow theme")
        }
        XCTAssertTrue(Preferences.defaults.string(forKey: "agentIslandSessions") != "remote", "the app's store is not written")
    }

    /// #2652 slice 4: AgentWindow sites read the host's store: the New session form's commands (the pick's command and
    /// the argv's Default model and effort) and the terminal's text size. Each is read with the scratch value set and
    /// then removed, so the answer follows the swapped store whatever the app's store holds; the app's store is never
    /// written. tearDown restores EngineHost.current.
    @MainActor
    func testAgentWindowReadsFollowASwappedHostStore() throws {
        let s = scratchDefaults("engine-settings-window-sites")
        let keys = ["agentIslandNewSessionCommand", "agentIslandCodexCommand", "agentIslandDefaultModel",
                    "agentIslandDefaultEffort", "agentWindowTerminalFontSize"]
        defer { for k in keys { s.removeObject(forKey: k) } }
        for k in keys { s.removeObject(forKey: k) }
        EngineHost.current.defaults = s

        XCTAssertEqual(AgentNewSession.command(for: .claude), "claude", "unset: plain claude")
        XCTAssertEqual(AgentNewSession.command(for: .codex), "codex", "unset: plain codex")
        s.set("headroom wrap claude", forKey: "agentIslandNewSessionCommand")
        s.set("codex --search", forKey: "agentIslandCodexCommand")
        XCTAssertEqual(AgentNewSession.command(for: .claude), "headroom wrap claude")
        XCTAssertEqual(AgentNewSession.command(for: .codex), "codex --search")

        XCTAssertEqual(AgentNewSession.argv("claude", shell: nil), ["claude"], "no Default model or effort stored")
        s.set("opus", forKey: "agentIslandDefaultModel")
        s.set("high", forKey: "agentIslandDefaultEffort")
        let argv = AgentNewSession.argv("claude", shell: nil)
        XCTAssertTrue(argv.contains("opus"), "the Default model from the host's store: \(argv)")
        XCTAssertTrue(argv.contains("high"), "the Default effort from the host's store: \(argv)")

        XCTAssertEqual(AgentTerminalController.fontSize, Double(12 * ThemeRuntime.scale), "unset: today's size")
        s.set(20.0, forKey: "agentWindowTerminalFontSize")
        XCTAssertEqual(AgentTerminalController.fontSize, 20, "the stored size from the host's store")
        XCTAssertTrue(Preferences.defaults.string(forKey: "agentIslandCodexCommand") != "codex --search",
                      "the app's store is not written")
    }

    /// #2652 slice 5: the X-ray files' reads follow the host's store: the drawer's Follow theme (XrayInk), the split
    /// fractions (XraySplit.stored: sidebar, bottom dock, Quake) and a band's width (XrayDrawerWidth). Each is read with
    /// the scratch value set and then removed, so the answer follows the swapped store whatever the app's store holds;
    /// the app's store is never written. tearDown restores EngineHost.current.
    @MainActor
    func testXrayReadsFollowASwappedHostStore() throws {
        let s = scratchDefaults("engine-settings-xray-sites")
        let keys = ["xrayFollowsTheme", "xraySidebarFraction", "xrayDockBottomFraction", "xrayQuakeFractionTop",
                    "xrayDrawerWidth", "xrayDrawerWidthBottom"]
        defer { for k in keys { s.removeObject(forKey: k) } }
        for k in keys { s.removeObject(forKey: k) }
        EngineHost.current.defaults = s

        for on in [true, false] {
            s.set(on, forKey: "xrayFollowsTheme")
            XCTAssertEqual(XrayInk.follows, on, "the drawer's Follow theme")
        }
        XCTAssertTrue(XraySplit.stored(.sidebar) == nil, "unset: the default split")
        XCTAssertTrue(XraySplit.stored(.bottom) == nil)
        XCTAssertTrue(XraySplit.stored(.quake(.top)) == nil)
        s.set(0.25, forKey: "xraySidebarFraction")
        s.set(0.45, forKey: "xrayDockBottomFraction")
        s.set(0.55, forKey: "xrayQuakeFractionTop")
        XCTAssertEqual(XraySplit.stored(.sidebar), 0.25, "the sidebar dock's height from the host's store")
        XCTAssertEqual(XraySplit.stored(.bottom), 0.45, "the bottom dock's height from the host's store")
        XCTAssertEqual(XraySplit.stored(.quake(.top)), 0.55, "Quake's height from the host's store")

        XCTAssertEqual(XrayDrawerWidth(.bottom).points, XrayDrawerWidth.standard, "unset: the standard width")
        s.set(560.0, forKey: "xrayDrawerWidth")
        XCTAssertEqual(XrayDrawerWidth(.bottom).points, 560, accuracy: 0.001, "the top's width from the host's store")
        s.set(460.0, forKey: "xrayDrawerWidthBottom")
        XCTAssertEqual(XrayDrawerWidth(.bottom).points, 460, accuracy: 0.001, "the bottom's own width from the host's store")
        XCTAssertTrue(Preferences.defaults.object(forKey: "xrayDrawerWidthBottom") as? Double != 460,
                      "the app's store is not written")
    }

    /// #2652 slice 6: one reader setting, its key name against the literal Preferences used, the value with the key unset
    /// (the default Preferences' getter had), then a stored value and what reads back (clamped where the getter clamps).
    private func checkReader<T: Equatable>(_ s: UserDefaults, _ key: String, _ literal: String, unset: T, store stored: Any,
                                           reads written: T, _ read: () -> T, line: UInt = #line) {
        XCTAssertEqual(key, literal, "the name Preferences used", line: line)
        s.removeObject(forKey: key)
        XCTAssertEqual(read(), unset, "\(key) unset", line: line)
        s.set(stored, forKey: key)
        XCTAssertEqual(read(), written, "\(key) stored", line: line)
        s.removeObject(forKey: key)
    }

    /// The first case of an enum setting that is not `def`, stored by its raw value.
    private func other<E: RawRepresentable & CaseIterable & Equatable>(_ def: E) -> E {
        E.allCases.first { $0 != def } ?? def
    }

    /// #2652 slice 6: the Control folder's settings (ctl's settings table, the agent-control gate, perf, the Sensors
    /// headline, X-ray's gh lookups). A scratch suite, never the app's store.
    func testTheEngineReaderReturnsTheControlDefaultsThenTheWrittenValues() {
        let s = scratchDefaults("engine-settings-control")
        let e = EngineSettings(store: s)
        typealias K = EngineSettings.Key
        checkReader(s, K.agentControlEnabled, "agentControlEnabled", unset: true, store: false, reads: false) { e.agentControlEnabled }
        checkReader(s, K.perfDiagnosticsEnabled, "perfDiagnosticsEnabled", unset: false, store: true, reads: true) { e.perfDiagnosticsEnabled }
        checkReader(s, K.agentChangeCards, "agentChangeCards", unset: true, store: false, reads: false) { e.agentChangeCards }
        checkReader(s, K.agentBrowserPane, "agentBrowserPane", unset: false, store: true, reads: true) { e.agentBrowserPane }
        checkReader(s, K.phoneSignIn, "phoneSignIn", unset: false, store: true, reads: true) { e.phoneSignIn }   // #3253
        checkReader(s, K.launchAtLogin, "launchAtLogin", unset: true, store: false, reads: false) { e.launchAtLogin }
        checkReader(s, K.showMenuBarIcon, "showMenuBarIcon", unset: true, store: false, reads: false) { e.showMenuBarIcon }
        checkReader(s, K.showDockIcon, "showDockIcon", unset: true, store: false, reads: false) { e.showDockIcon }
        checkReader(s, K.runnerPlacement, "runnerPlacement", unset: RunnerPlacement.cursorScreen,
                    store: other(RunnerPlacement.cursorScreen).rawValue, reads: other(RunnerPlacement.cursorScreen)) { e.runnerPlacement }
        checkReader(s, K.runnerPlacement, "runnerPlacement", unset: RunnerPlacement.cursorScreen, store: "nowhere",
                    reads: .cursorScreen) { e.runnerPlacement }
        checkReader(s, K.quickSelectModifier, "quickSelectModifier", unset: QuickSelectModifier.command,
                    store: other(QuickSelectModifier.command).rawValue, reads: other(QuickSelectModifier.command)) { e.quickSelectModifier }
        checkReader(s, K.clipboardHistoryMaxItems, SettingsKeys.clipboardHistoryMaxItems, unset: 500, store: 900, reads: 900) {
            e.clipboardHistoryMaxItems
        }
        checkReader(s, K.clipboardHistoryMaxItems, SettingsKeys.clipboardHistoryMaxItems, unset: 500, store: -4,
                    reads: Preferences.clipboardHistoryMaxRange.lowerBound) { e.clipboardHistoryMaxItems }
        checkReader(s, K.useClipboardContext, "useClipboardContext", unset: false, store: true, reads: true) { e.useClipboardContext }
        checkReader(s, K.liveStatusEnabled, "liveStatusEnabled", unset: true, store: false, reads: false) { e.liveStatusEnabled }
        checkReader(s, K.autocompleteEnabled, "autocompleteEnabled", unset: false, store: true, reads: true) { e.autocompleteEnabled }
        checkReader(s, K.agentEnabled, "agentEnabled", unset: false, store: true, reads: true) { e.agentEnabled }
        checkReader(s, K.hyperKeyEnabled, "hyperKeyEnabled", unset: false, store: true, reads: true) { e.hyperKeyEnabled }
        checkReader(s, K.doubleTapQuitEnabled, "doubleTapQuitEnabled", unset: false, store: true, reads: true) { e.doubleTapQuitEnabled }
        checkReader(s, K.finderF2RenameEnabled, "finderF2RenameEnabled", unset: false, store: true, reads: true) { e.finderF2RenameEnabled }
        checkReader(s, K.finderCutPasteEnabled, "finderCutPasteEnabled", unset: false, store: true, reads: true) { e.finderCutPasteEnabled }
        checkReader(s, K.finderPasteImageEnabled, "finderPasteImageEnabled", unset: false, store: true, reads: true) {
            e.finderPasteImageEnabled
        }
        checkReader(s, K.menuBarIconSize, "menuBarIconSize", unset: MenuBarIconSize.medium, store: "large", reads: .large) { e.menuBarIconSize }
        checkReader(s, K.uiScale, "prosper.uiScale", unset: 1.0, store: 1.2, reads: 1.2) { e.uiScale }
        checkReader(s, K.uiScale, "prosper.uiScale", unset: 1.0, store: 5.0, reads: 1.45) { e.uiScale }
        checkReader(s, K.uiOpacity, "prosper.uiOpacity", unset: 0.9, store: 0.1, reads: 0.35) { e.uiOpacity }
        checkReader(s, K.uiOpacity, "prosper.uiOpacity", unset: 0.9, store: 0.5, reads: 0.5) { e.uiOpacity }
        checkReader(s, K.uiFrost, "prosper.uiFrost", unset: false, store: true, reads: true) { e.uiFrost }
        checkReader(s, K.completionsEnabledByDefault, "completionsEnabledByDefault", unset: true, store: false, reads: false) {
            e.completionsEnabledByDefault
        }
        checkReader(s, K.showAccessoryButton, "showAccessoryButton", unset: true, store: false, reads: false) { e.showAccessoryButton }
        checkReader(s, K.dismissOverlaysOnClick, "dismissOverlaysOnClick", unset: true, store: false, reads: false) {
            e.dismissOverlaysOnClick
        }
        checkReader(s, K.completionLength, "completionLength", unset: CompletionLength.medium, store: "long", reads: .long) {
            e.completionLength
        }
        checkReader(s, K.midlineCompletionsEnabled, "midlineCompletionsEnabled", unset: true, store: false, reads: false) {
            e.midlineCompletionsEnabled
        }
        let emoji = SettingsKeys.Defaults.emojiSuggestionsEnabled
        checkReader(s, K.emojiSuggestionsEnabled, SettingsKeys.emojiSuggestionsEnabled, unset: emoji, store: !emoji, reads: !emoji) {
            e.emojiSuggestionsEnabled
        }
        checkReader(s, K.suppressOnTypo, "suppressOnTypo", unset: false, store: true, reads: true) { e.suppressOnTypo }
        checkReader(s, K.showSuggestedFixes, "showSuggestedFixes", unset: true, store: false, reads: false) { e.showSuggestedFixes }
        checkReader(s, K.trailingSpaceAfterWordAccept, "trailingSpaceAfterWordAccept", unset: false, store: true, reads: true) {
            e.trailingSpaceAfterWordAccept
        }
        let tone = SettingsKeys.Defaults.emojiSkinTone, gender = SettingsKeys.Defaults.emojiGender
        checkReader(s, K.emojiSkinTone, SettingsKeys.emojiSkinTone, unset: tone, store: other(tone).rawValue, reads: other(tone)) {
            e.emojiSkinTone
        }
        checkReader(s, K.emojiGender, SettingsKeys.emojiGender, unset: gender, store: other(gender).rawValue, reads: other(gender)) {
            e.emojiGender
        }
        checkReader(s, K.useScreenshotContext, "useScreenshotContext", unset: true, store: false, reads: false) { e.useScreenshotContext }
        checkReader(s, K.useOCRContext, "useOCRContext", unset: true, store: false, reads: false) { e.useOCRContext }
        checkReader(s, K.improveAppearanceFromScreenshot, "improveAppearanceFromScreenshot", unset: true, store: false, reads: false) {
            e.improveAppearanceFromScreenshot
        }
        checkReader(s, K.collectTypingHistory, "collectTypingHistory", unset: true, store: false, reads: false) { e.collectTypingHistory }
        checkReader(s, K.personalizeWordChoice, "personalizeWordChoice", unset: 0.5, store: 0.0, reads: 0.0) { e.personalizeWordChoice }
        checkReader(s, K.agentNetworkAccess, "agentNetworkAccess", unset: false, store: true, reads: true) { e.agentNetworkAccess }
        checkReader(s, K.analyticsEnabled, "analyticsEnabled", unset: true, store: false, reads: false) { e.analyticsEnabled }
        checkReader(s, K.automaticUpdateChecks, "automaticUpdateChecks", unset: true, store: false, reads: false) { e.automaticUpdateChecks }
        checkReader(s, K.allowBetaUpdates, "allowBetaUpdates", unset: false, store: true, reads: true) { e.allowBetaUpdates }
        checkReader(s, K.systemStatsEnabled, "systemStatsEnabled", unset: false, store: true, reads: true) { e.systemStatsEnabled }
        checkReader(s, K.statsRefreshInterval, "statsRefreshInterval", unset: 5.0, store: 3.0, reads: 3.0) { e.statsRefreshInterval }
        checkReader(s, K.statsRefreshInterval, "statsRefreshInterval", unset: 5.0, store: 99.0, reads: 10.0) { e.statsRefreshInterval }
        checkReader(s, K.statsSensorsInterval, "statsSensorsInterval", unset: 10.0, store: 0.2, reads: 1.0) { e.statsSensorsInterval }
        checkReader(s, K.sensorsHeadlineSensor, "sensorsHeadlineSensor", unset: nil, store: "CPU die", reads: "CPU die") {
            e.sensorsHeadlineSensor
        }
        checkReader(s, K.mixerEnabled, "mixerEnabled", unset: false, store: true, reads: true) { e.mixerEnabled }
        checkReader(s, K.mixerIconEnabled, "mixerIconEnabled", unset: true, store: false, reads: false) { e.mixerIconEnabled }
        checkReader(s, K.dragSnapEnabled, "dragSnapEnabled", unset: true, store: false, reads: false) { e.dragSnapEnabled }
        checkReader(s, K.dragSnapModifier, "dragSnapModifier", unset: DragSnapModifier.none, store: "option", reads: .option) {
            e.dragSnapModifier
        }
        checkReader(s, K.dragSnapEdgeMargin, "dragSnapEdgeMargin", unset: CGFloat(8), store: 1.0, reads: 4) { e.dragSnapEdgeMargin }
        checkReader(s, K.dragSnapEdgeMargin, "dragSnapEdgeMargin", unset: CGFloat(8), store: 20.0, reads: 20) { e.dragSnapEdgeMargin }
        checkReader(s, K.dragSnapCornerSize, "dragSnapCornerSize", unset: CGFloat(70), store: 500.0, reads: 160) { e.dragSnapCornerSize }
        checkReader(s, K.snapMode, "snapMode", unset: SnapMode.edges, store: "layouts", reads: .layouts) { e.snapMode }
        checkReader(s, K.processInspectorSearchEngine, "processInspectorSearchEngine", unset: ProcessSearchEngine.duckDuckGo, store: "bing", reads: .bing) { e.processInspectorSearchEngine }
        checkReader(s, K.processInspectorMenuBar, "processInspectorMenuBar", unset: false, store: true, reads: true) { e.processInspectorMenuBar }
        checkReader(s, K.layoutGap, "layoutGap", unset: CGFloat(8), store: 100.0, reads: 40) { e.layoutGap }
        checkReader(s, K.layoutGap, "layoutGap", unset: CGFloat(8), store: 0.0, reads: 0) { e.layoutGap }
        checkReader(s, K.xrayGithubLookups, "xrayGithubLookups", unset: true, store: false, reads: false) { e.xrayGithubLookups }
        // The clamp ranges are one value: Preferences' constants are the reader's.
        XCTAssertEqual(Preferences.uiScaleRange, EngineSettings.uiScaleRange)
        XCTAssertEqual(Preferences.layoutGapRange, 0...40)
    }

    /// #2652 slice 6: ctl's settings.get answers from the host's store, and the agent-control gate reads it; settings.set
    /// still writes through Preferences (the app's store), not the host's. tearDown restores EngineHost.current; the
    /// app's store (the XCTest scratch store) gets back the value found.
    @MainActor
    func testControlSettingsGetFollowsASwappedHostStoreAndSetWritesThroughPreferences() async throws {
        let s = scratchDefaults("engine-settings-control-sites")
        let keys = ["suppressOnTypo", "agentControlEnabled", "completionLength"]
        defer { for k in keys { s.removeObject(forKey: k) } }
        var r = ControlRegistry()
        ControlRegistry.registerSettings(&r)
        let registry = r
        func call(_ cmd: String, _ args: [String: ControlJSON]) async throws -> ControlReply {
            let data = try JSONEncoder().encode(ControlRequest(cmd: cmd, args: args))
            return await registry.reply(to: data)
        }
        let app = Preferences.suppressOnTypo, length = Preferences.completionLength
        defer { Preferences.suppressOnTypo = app; Preferences.completionLength = length }
        EngineHost.current.defaults = s

        // settings.get: the host's value, both ways, whatever the app's store holds.
        for on in [true, false] {
            Preferences.suppressOnTypo = !on
            s.set(on, forKey: "suppressOnTypo")
            let got = try await call("settings.get", ["key": .string("suppressOnTypo")])
            XCTAssertEqual(got.result, .object(["key": .string("suppressOnTypo"), "value": .bool(on)]), "the host's store")
        }
        s.set("long", forKey: "completionLength")
        let schema = try await call("settings.get", ["key": .string("completionLength")])
        XCTAssertEqual(schema.result, .object(["key": .string("completionLength"), "value": .string("long")]))

        // The gate reads the host's store: off there refuses settings.set and writes nothing.
        Preferences.suppressOnTypo = false
        s.set(false, forKey: "agentControlEnabled")
        let refused = try await call("settings.set", ["values": .object(["suppressOnTypo": .bool(true)])])
        XCTAssertFalse(refused.ok, "Let agents control Prosper is off in the host's store")
        XCTAssertFalse(Preferences.suppressOnTypo, "refused: nothing written")

        // settings.set: written through Preferences into the app's store; the host's store is not written.
        s.removeObject(forKey: "agentControlEnabled")
        s.set(true, forKey: "suppressOnTypo")
        let set = try await call("settings.set", ["values": .object(["suppressOnTypo": .bool(true)])])
        XCTAssertTrue(set.ok, "\(set.error ?? "")")
        XCTAssertTrue(Preferences.suppressOnTypo, "written through Preferences")
        XCTAssertTrue(Preferences.defaults.object(forKey: "suppressOnTypo") as? Bool == true)
        s.set(false, forKey: "suppressOnTypo")
        _ = try await call("settings.set", ["values": .object(["suppressOnTypo": .bool(false)])])
        XCTAssertFalse(Preferences.suppressOnTypo, "the app's store took the write")
        XCTAssertTrue(s.object(forKey: "suppressOnTypo") as? Bool == false, "the host's store holds what the row put there")
    }

    func testProsperLogKeepsTodaysSubsystems() {
        let pairs = ["DchServer": "com.prosper.app", "ccpool": "com.prosper.app", "JSONL": "com.prosper.app",
                     "LLMServer": "com.prosper.app", "BunHarness": "com.prosper.app", "CodexHarness": "com.prosper.app",
                     "agentisland": "eu.illegible.prosper", "clipboard": "eu.illegible.prosper",
                     "agent-terminal": "eu.illegible.prosper", "agent-window-compat": "eu.illegible.prosper",
                     "ext-timers": "com.prosper.app", "extension": "com.prosper.app",   // #2731/#2729: moved from the app
                     "extensions": "com.prosper.app", "async-runtime": "com.prosper.extensions"]   // #2733: the registry's two
        for (category, subsystem) in pairs {
            XCTAssertEqual(ProsperEngineLog.subsystem(for: category), subsystem, category)
        }
        XCTAssertEqual(ProsperEngineLog.bundleSubsystem, "eu.illegible.prosper")
        XCTAssertEqual(ProsperEngineLog.appSubsystem, "com.prosper.app")
        XCTAssertEqual(Perf.subsystem, "eu.illegible.prosper", "signposts are not this step's")
    }

    /// A host's log makes the engine's loggers: AgentPoolOSLog builds its logger per value, so it asks the host it finds.
    func testAnInjectedLogMakesTheEngineLoggers() {
        let recorder = RecordingEngineLog()
        EngineHost.current.log = recorder
        XCTAssertFalse(recorder.categories.contains("ccpool"))
        _ = AgentPoolOSLog()
        XCTAssertTrue(recorder.categories.contains("ccpool"), "\(recorder.categories)")
    }

    /// Every engine logger, by file and category, and the subsystem it had before #2640 (the `static let` ones are
    /// built once, so this source table is what pins their strings).
    func testEveryEngineLoggerNamesTodaysCategory() throws {
        let before: [String: String] = [
            "AgentIsland/AgentIslandController.swift": "agentisland eu.illegible.prosper",
            "AgentIsland/DchConfigWriter.swift": "agentisland eu.illegible.prosper",
            "../ProsperAgentPool/AgentPoolStore.swift": "ccpool com.prosper.app",   // #2644: the ProsperAgentPool target
            "../ProsperTerminal/AgentTerminalCore.swift": "agent-terminal eu.illegible.prosper",   // #2698: the controller's core
            "AgentWindow/AgentTranscriptModel.swift": "agent-window-compat eu.illegible.prosper",
            "Harness/BunHarness.swift": "BunHarness com.prosper.app",
            "Harness/CodexHarness.swift": "CodexHarness com.prosper.app",
            "Harness/JSONLProtocol.swift": "JSONL com.prosper.app",
            "Control/ControlProcesses.swift": "control eu.illegible.prosper",   // #3197
            "Server/DchChat.swift": "DchServer com.prosper.app",
            "Server/DchClipboard.swift": "clipboard eu.illegible.prosper",
            "../ProsperDCH/DchCommand.swift": "DchServer com.prosper.app",   // #2642: DchCommand left DchConnection.swift; #2690: ProsperDCH
            "Server/DchOwnerCheck.swift": "DchServer com.prosper.app",
            "Server/DchSessionServer.swift": "DchServer com.prosper.app",
            "Server/MacKey.swift": "DchServer com.prosper.app",   // #3271
            "Server/ProsperLLMServer.swift": "LLMServer com.prosper.app",
            "../ProsperSnippets/SnippetServices.swift": "snippets eu.illegible.prosper",   // #2702: the expander's log, moved with it
            "../ProsperExtensions/TimerScheduler.swift": "ext-timers com.prosper.app",   // #2731: moved from the app
            "../ProsperExtensions/EngineExtensionHostServices.swift": "extension com.prosper.app",   // #2746: host.log's default ("extension" is an app-subsystem category since ac1d78ef)
        ]
        let site = try NSRegularExpression(pattern: #"EngineHost\.current\.log\.logger\(category: "([^"]+)"\)"#)
        var found: [String: Set<String>] = [:]
        var count = 0
        for (name, text) in try engineSources() {
            for m in site.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(m.range(at: 1), in: text) else { continue }
                let category = String(text[r])
                found[name, default: []].insert("\(category) \(ProsperEngineLog.subsystem(for: category))")
                count += 1
            }
        }
        // #2733: the registry core logs under two categories, so its file holds two.
        var expected = before.mapValues { Set([$0]) }
        expected["../ProsperAppBlock/StageClient.swift"] = ["app-block eu.illegible.prosper"]   // #3061
        expected["../ProsperExtensions/ExtensionRegistry.swift"] = ["extensions com.prosper.app", "async-runtime com.prosper.extensions"]
        XCTAssertEqual(found, expected)
        XCTAssertEqual(count, 25, "DchOwnerCheck builds three, the registry and MacKey two")
    }

    // MARK: Guards

    private var sourcesDir: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp")
    }
    // #2690: ProsperDCH (DchCommand and the backends, out of Server and SessionBackend) is read with them.
    static let engineFolders = ["SessionBackend", "Server", "AgentIsland", "AgentWindow", "AgentPool", "Control", "Harness", "ManagedConfig",
                                "../ProsperDCH", "../ProsperTerminal", "../ProsperAgentPool", "../ProsperLauncher", "../ProsperClipboard", "../ProsperSnippets", "../ProsperControl", "../ProsperExtensions", "../ProsperAppBlock"]   // #2687: the Extensions component; #2646: the ctl framework; #2686: the Launcher too; #2701: the Clipboard; #2702: the Snippets; #2698: the terminal controller's core logs as it did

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
        // #2701: ClipboardStore.defaultDir (ProsperClipboard), the history's folder, is the one known lookup; it came with
        // the move, unchanged (no behaviour change), and is matched by file so a second lookup anywhere still fails.
        XCTAssertEqual(supportHits.map { String($0.split(separator: ":").first ?? "") }, ["../ProsperClipboard/ClipboardServices.swift"])
        XCTAssertEqual(bundleHits.sorted(), ["Harness/BunHarness.swift", "Harness/BunHarness.swift"])
    }

    /// The tool sites no row can run (each returns nil under XCTest, and stays so) read the host's tools.
    func testTheXCTestGuardedToolSitesReadTheHost() throws {
        let sources = Dictionary(try engineSources().map { ($0.name, $0.text) }, uniquingKeysWith: { a, _ in a })
        // #2644: Prosper's PoolConfig reads them (the pool's production(_:) takes the config, no tool lookup of its own).
        let runtime = try XCTUnwrap(sources["../ProsperAgentPool/AgentPoolRuntime.swift"])
        XCTAssertFalse(runtime.contains("EngineHost.current.tools"), "the pool reads no tool path itself")
        let prosper = try XCTUnwrap(sources["AgentPool/AgentPoolProsperHost.swift"])
        XCTAssertTrue(prosper.contains("static func prosper(host: EngineHost = .current) -> PoolConfig"))
        XCTAssertTrue(prosper.contains(#"let keeperExe = tools.poolKeeper?.path ?? """#))
        XCTAssertTrue(prosper.contains("launcherPath: tools.poolLauncher?.path, keeperPeerIdentity: PoolConfig.keeperAppIdentifier)"))
        let island = try XCTUnwrap(sources["AgentIsland/AgentIslandController.swift"])
        XCTAssertTrue(island.contains(#"guard NSClassFromString("XCTestCase") == nil, let p = EngineHost.current.tools.dch?.path,"#))
    }

    /// #2640: an engine folder reads settings from EngineHost.current.defaults and gets its loggers from
    /// EngineHost.current.log. A new UserDefaults.standard, a new direct Preferences.defaults read or a new
    /// `Logger(subsystem:` there fails here. The known Preferences.defaults sites, each Prosper's own and not engine work:
    /// - Control/ControlSettings.swift (3): ctl's table of Prosper's settings (the trace log, the mixer's "Hide inactive
    ///   apps"); it must read the store those app features read, and moves with the ctl split (step 7).
    /// - AgentPool/AgentPoolMigration.swift (1): Prosper's one-time v1 upgrade, run only from AppDelegate; it also
    ///   carries the extension registry's records, which live in the app's store.
    /// - AgentWindow/AgentsWindow.swift (1): titleDoubleClick, the system's title-bar setting read through the app's
    ///   store (global domain); window chrome the Text Viewer shares, not an engine setting.
    func testNoEngineFolderReadsTheAppsDefaultsOrNamesASubsystem() throws {
        let standard = try NSRegularExpression(pattern: #"UserDefaults\s*\.\s*standard\b|UserDefaults\s*=\s*\.standard\b"#)
        let appStore = try NSRegularExpression(pattern: #"\bPreferences\s*\.\s*defaults\b"#)
        let logger = try NSRegularExpression(pattern: #"\bLogger\s*\(\s*subsystem\s*:|OSLog\s*\(\s*subsystem\s*:"#)
        var standardHits: [String] = [], appStoreHits: [String] = [], loggerHits: [String] = []
        let sources = try engineSources()
        XCTAssertGreaterThan(sources.count, 50, "the guard read the engine folders")
        for (name, text) in sources {
            for (i, line) in text.components(separatedBy: "\n").enumerated()
            where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                let range = NSRange(line.startIndex..., in: line)
                if standard.firstMatch(in: line, range: range) != nil { standardHits.append("\(name):\(i + 1)") }
                appStoreHits += Array(repeating: name, count: appStore.numberOfMatches(in: line, range: range))
                if logger.firstMatch(in: line, range: range) != nil { loggerHits.append("\(name):\(i + 1)") }
            }
        }
        XCTAssertEqual(standardHits, [])
        XCTAssertEqual(loggerHits, [])
        XCTAssertEqual(appStoreHits.sorted(), ["AgentPool/AgentPoolMigration.swift", "AgentWindow/AgentsWindow.swift",
                                               "Control/ControlSettings.swift", "Control/ControlSettings.swift",
                                               "Control/ControlSettings.swift"])
    }

    /// #2652: an engine folder reads its settings through EngineSettings (the host's store), not through a
    /// `Preferences.<accessor>`, which reads the app's store whatever the host holds. Every engine folder is moved (#2652
    /// slice 5 was the last), so any such site fails here by file and line unless it is a listed write.
    /// Preferences.defaults is the row above's. Writes stay on Preferences (#2652 slice 2): the write sites
    /// are listed by file and name in `writes`, each exactly once; any other site, a read included, fails.
    /// - Server/DchConnection.swift adoptSidekickPattern, adoptSessionGroups: the phone's 0x2d and 0x2f adopts store
    ///   the winner. sessionGroupColors: it stores the Automatic colours it hands out (#2061) as it reads them.
    /// - #3311, Server/DchGroupEdit.swift editSessionGroups: another Mac's rename or edit of a group, saved as a local one.
    /// - #2652 slice 3, AgentIsland: the Settings pane's commits and picks (AgentIslandPane: the Default model and effort,
    ///   Always allow, the New session and Codex commands, the terminal, Show sessions, the row click), the controller's
    ///   inferred New session command, the dch-groups adopt flag and adopt (editSessionGroups), the retired row-detail
    ///   keys' removal, and sessionGroupColors (stores the Automatic colours; four call sites, one entry each).
    /// - #2652 slice 4, AgentWindow (but its Xray*.swift files): the sidebar's
    ///   mode, hidden flag, collapsed sections and dragged width, the menu's sort and row-detail toggles, the groups edit,
    ///   the layouts save, the last new-session folder, and the terminal's text size (Command-0 and Command-plus/minus).
    /// - #2652 slice 6, Control: settings.set's writable rows (34 setters in ControlSettings, listed per call site: under
    ///   the 40 where one file-level entry would be clearer), the groups edit and sessionGroupColors (ControlSessionGroups).
    ///   ControlSettings' three Preferences.defaults sites (the trace log, the mixer's Hide inactive apps) are the row above's.
    /// - #2652 slice 5, AgentWindow's X-ray files: XrayPanel stores the drawer's state as the person changes it (24 call
    ///   sites, one entry each: xrayBottomFraction and xrayTopCollapsed five times, the band setters twice).
    func testNoEngineFolderUsesAPreferencesAccessor() throws {
        let island = "AgentIsland/AgentIslandController.swift", pane = "AgentIsland/AgentIslandPane.swift"
        let model = "AgentWindow/AgentWindowModel.swift", controls = "AgentWindow/AgentWindowControls.swift"
        var listed: [String] = ["Server/DchConnection.swift adoptSessionGroups", "Server/DchConnection.swift adoptSidekickPattern",
                                "Server/DchConnection.swift sessionGroupColors",
                                "\(island) agentIslandDchGroupsAdoptChecked", "\(island) agentIslandNewSessionCommand",
                                "\(island) agentIslandDchGroupPlaces",   // #3312, #3384: the names in the dch config, and a rename on its way
                                "\(island) editSessionGroups", "\(island) removeRetiredRowDetailKeys",
                                "Server/DchGroupEdit.swift editSessionGroups"]   // #3311: another Mac's edit
        listed += Array(repeating: "\(island) sessionGroupColors", count: 4)
        listed += ["agentIslandAutoAllow", "agentIslandClick", "agentIslandCodexCommand", "agentIslandDefaultEffort",
                   "agentIslandDefaultModel", "agentIslandNewSessionCommand", "agentIslandOtherMacs", "agentIslandSessions",
                   "agentIslandTerminal"].map { "\(pane) \($0)" }
        listed += ["AgentIsland/AgentIslandFar.swift agentIslandOtherMacListed"]   // #3300: set once, when a list names another Mac
        listed += ["AgentWindow/AgentsWindow.swift agentSidebarMode", "\(controls) agentIslandRowDetails", "\(controls) agentIslandSort"]
        listed += ["agentSidebarMode", "agentSidebarWidth", "agentWindowCollapsedSections", "agentWindowNewSessionFolder",
                   "agentWindowSidebarHidden", "editSessionGroups", "setAgentWindowLayouts"].map { "\(model) \($0)" }
        listed += Array(repeating: "AgentWindow/AgentTerminal.swift agentWindowTerminalFontSize", count: 2)
        // #2652 slice 6, Control: ctl's settings.set table writes through Preferences' setters (each writable row's
        // `set:` closure, one call site each), and sessions.groups' edit and its Automatic colours (ControlSessionGroups).
        listed += ["agentBlocks", "agentEnabled", "agentIslandDefaultEffort", "agentIslandDefaultModel", "agentTemperature", "agentTopP",
                   "autocompleteEnabled", "completionLength", "completionsEnabledByDefault", "dismissOverlaysOnClick", "doubleTapQuitEnabled", "dragSnapCornerSize",
                   "dragSnapEdgeMargin", "dragSnapModifier", "emojiGender", "emojiSkinTone", "emojiSuggestionsEnabled",
                   "finderCutPasteEnabled", "finderF2RenameEnabled", "finderPasteImageEnabled", "hyperKeyEnabled",
                   "improveAppearanceFromScreenshot", "layoutGap", "midlineCompletionsEnabled", "perfDiagnosticsEnabled",
                   "personalizeWordChoice", "processInspectorSearchEngine", "quickSelectModifier", "runnerPlacement", "showAccessoryButton", "showSuggestedFixes",
                   "snapMode", "suppressOnTypo", "trailingSpaceAfterWordAccept", "useClipboardContext"]
            .map { "Control/ControlSettings.swift \($0)" }
        listed += ["Control/ControlSessionGroups.swift editSessionGroups", "Control/ControlSessionGroups.swift sessionGroupColors"]
        // #2652 slice 5, AgentWindow's X-ray files (XrayPanel): the drawer's own state as it changes (docked, each band's
        // placement and the shared one, open, Hide agent messages, the last top and bottom tabs, each band's width, the
        // bottom pane's fraction and the top's fold, the hidden band, the sidebar, bottom-dock and Quake split fractions).
        listed += ["setXrayBandWidth", "setXrayBandWidth", "setXrayBandPlacement", "setXrayBandPlacement", "setXrayQuakeFraction",
                   "xrayBottomTab", "xrayDockBottomFraction", "xrayDocked", "xrayDrawerOpen", "xrayHiddenBand",
                   "xrayHideAgentMessages", "xrayLastTab", "xrayPlacement", "xraySidebarFraction"]
            .map { "AgentWindow/XrayPanel.swift \($0)" }
        listed += Array(repeating: "AgentWindow/XrayPanel.swift xrayBottomFraction", count: 5)
        listed += Array(repeating: "AgentWindow/XrayPanel.swift xrayTopCollapsed", count: 5)
        let writes = listed.sorted()
        let accessor = try NSRegularExpression(pattern: #"\bPreferences\s*\.\s*([a-z_][A-Za-z0-9_]*)"#)
        var readHits: [String] = [], writeHits: [String] = []
        let sources = try engineSources()
        XCTAssertGreaterThan(sources.count, 50, "the guard read the engine folders (engineSources checks each one has files)")
        for (name, text) in sources {
            for (i, line) in text.components(separatedBy: "\n").enumerated()
            where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for m in accessor.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    guard let r = Range(m.range(at: 1), in: line), line[r] != "defaults" else { continue }
                    if writes.contains("\(name) \(line[r])") { writeHits.append("\(name) \(line[r])") }
                    else { readHits.append("\(name):\(i + 1)") }
                }
            }
        }
        XCTAssertEqual(readHits, [], "read it through EngineSettings")
        XCTAssertEqual(writeHits.sorted(), writes, "each listed write site once: a second one is a new write, a missing one a stale row")
    }

    /// #2642 (engine step 2): the session backend and the session model, poller, feed and dch command files it reads build
    /// without UI: none imports AppKit, SwiftUI or Cocoa, and none names a UI-only type. Comments and string contents are
    /// stripped first (uiFreeCode), so a doc line or a label never trips it.
    static let uiFreeFiles = ["SessionBackend/SessionBackendApp.swift", "../ProsperDCH/AgentSession.swift",   // #2689: ProsperDCH
                              "../ProsperEngineKernel/SessionBackend.swift", "../ProsperDCH/DchBackends.swift",   // #2690
                              "../ProsperDCH/LoginPath.swift",
                              "../ProsperDCH/AgentIslandPoller.swift", "../ProsperDCH/SessionFeed.swift",   // #2694
                              "AgentIsland/AgentIslandCommands.swift", "AgentIsland/AgentIslandActions.swift",
                              "../ProsperDCH/DchCommand.swift", "../ProsperDCH/DchListRow.swift"]
    static let uiOnlyNames = #"\b(NSView|NSWindow|NSColor|Color|View|AgentTerminalController|XrayPanels|AgentIslandController)\b"#
    static let uiImport = #"(?m)^\s*(@\w+(\([^)\n]*\))?\s+)*import\s+(\w+\s+)?(AppKit|SwiftUI|Cocoa)\b"#   // #2744: @_spi(...) too

    func testTheSessionBackendFilesNameNoUIType() throws {
        let names = try NSRegularExpression(pattern: Self.uiOnlyNames), imports = try NSRegularExpression(pattern: Self.uiImport)
        var hits: [String] = []
        for name in Self.uiFreeFiles {
            let raw = try String(contentsOf: sourcesDir.appendingPathComponent(name), encoding: .utf8)
            let code = Self.uiFreeCode(raw)
            XCTAssertTrue(code.contains("import Foundation"), "\(name): read, and its imports kept")
            for m in imports.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                if let r = Range(m.range, in: code) { hits.append("\(name): \(code[r].trimmingCharacters(in: .whitespacesAndNewlines))") }
            }
            for m in names.matches(in: code, range: NSRange(code.startIndex..., in: code)) {
                if let r = Range(m.range, in: code) { hits.append("\(name): \(code[r])") }
            }
        }
        XCTAssertEqual(hits, [])
    }

    /// The guard's own reader: a name in code is caught, the same name in a comment or a string is not.
    func testTheUIGuardStripsCommentsAndStringsOnly() throws {
        let names = try NSRegularExpression(pattern: Self.uiOnlyNames), imports = try NSRegularExpression(pattern: Self.uiImport)
        func found(_ s: String) -> [String] {
            let code = Self.uiFreeCode(s)
            return (imports.matches(in: code, range: NSRange(code.startIndex..., in: code))
                    + names.matches(in: code, range: NSRange(code.startIndex..., in: code)))
                .compactMap { Range($0.range, in: code).map { String(code[$0]).trimmingCharacters(in: .whitespacesAndNewlines) } }
        }
        XCTAssertEqual(found("let v = NSView() // Color\n"), ["NSView"])
        XCTAssertEqual(found("/* XrayPanels\n View */ let c: Color\n"), ["Color"])
        XCTAssertEqual(found("let s = \"View \\\" NSColor\"; let w = NSWindow()\n"), ["NSWindow"])
        XCTAssertEqual(found("let u = \"https://x\"; AgentIslandController.x\n"), ["AgentIslandController"])
        XCTAssertEqual(found("import SwiftUI\n@preconcurrency import AppKit\nimport struct SwiftUI.Color\n"),
                       ["import SwiftUI", "@preconcurrency import AppKit", "import struct SwiftUI", "Color"])
        XCTAssertEqual(found("let previewColors = sessionColor // NSView\nimport Foundation\n"), [])
    }

    /// Swift source with every `//` and `/* */` comment and every string literal's contents removed (the quotes stay);
    /// newlines are kept. Single-line strings with `\` escapes are what the guarded files hold (no raw or multi-line ones).
    static func uiFreeCode(_ s: String) -> String {
        var out = "", i = s.startIndex
        var inString = false, depth = 0
        while i < s.endIndex {
            let c = s[i], next = s.index(after: i), n: Character? = next < s.endIndex ? s[next] : nil
            if depth > 0 {
                if c == "*", n == "/" { depth -= 1; i = s.index(after: next); continue }
                if c == "/", n == "*" { depth += 1; i = s.index(after: next); continue }
                if c == "\n" { out.append(c) }
                i = next
            } else if inString {
                if c == "\\" { i = n == nil ? next : s.index(after: next); continue }
                if c == "\"" { inString = false; out.append(c) }
                if c == "\n" { inString = false; out.append(c) }
                i = next
            } else if c == "/", n == "/" {
                while i < s.endIndex, s[i] != "\n" { i = s.index(after: i) }
            } else if c == "/", n == "*" {
                depth = 1; i = s.index(after: next)
            } else {
                if c == "\"" { inString = true }
                out.append(c); i = next
            }
        }
        return out
    }
}

/// Records the categories the engine asks a host's log for.
private final class RecordingEngineLog: EngineLog, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []
    var categories: [String] { lock.withLock { asked } }
    func logger(category: String) -> os.Logger {
        lock.withLock { asked.append(category) }
        return os.Logger(subsystem: "test", category: category)
    }
}
