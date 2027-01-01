import ProsperExtensionsMac
import ProsperExtensions
import ProsperSnippets
import ProsperControl
import ProsperLauncher
import ProsperClipboard
import AppKit
import ProsperAgentPool
import ProsperDCH
import ProsperEngineKernel
import Carbon
import CoreServices
import ProsperCore
import ProsperShortcuts
import ProsperWebBlock
import UserNotifications

/// Owns the app's long-lived objects and wires them together on launch.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// Builds the `/bin/sh` argv for the relaunch waiter. Pure + injection-safe:
    /// `pid` and `bundlePath` are passed as positional args (`$1`/`$2`), never
    /// interpolated into the script body, so a bundle path containing quotes,
    /// `$`, or spaces can't break out. The waiter polls until this process is
    /// gone, waits a short grace for LaunchServices to deregister the dead
    /// instance (otherwise `open` can race the stale registration and just
    /// activate a corpse instead of relaunching), then re-opens the bundle. The
    /// loop is bounded (~60s) so a cancelled `terminate` can't leave an immortal
    /// spinner — and `open` on a still-alive app is a harmless activate, so the
    /// final `open` is safe either way.
    nonisolated static func relaunchShellArguments(bundlePath: String, pid: Int32) -> [String] {
        [
            "-c",
            "i=0; while kill -0 \"$1\" 2>/dev/null && [ $i -lt 600 ]; "
                + "do sleep 0.1; i=$((i+1)); done; sleep 0.3; exec /usr/bin/open \"$2\"",
            "sh",            // $0
            String(pid),     // $1
            bundlePath,      // $2
        ]
    }

    /// #2871: the person chose Quit. Only then does the end of the app turn the lid override off; an update, Restart,
    /// a move of the app, a logout or a script leaves it, so the Mac with a closed lid stays up until Prosper is back.
    private(set) static var personQuit = false

    /// Every place where a person chooses Quit. `terminate` is a seam: a row does not end the test process.
    static func quitByPerson(terminate: @MainActor () -> Void = { NSApp.terminate(nil) }) {
        personQuit = true
        terminate()
    }

    /// Relaunches the app: spawns a detached waiter (survives our exit — AppKit
    /// doesn't reap child processes), then terminates self. `open` re-activates
    /// the bundle once we're gone (LSUIElement, so no Dock bounce to fight).
    static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = relaunchShellArguments(
            bundlePath: Bundle.main.bundlePath,
            pid: ProcessInfo.processInfo.processIdentifier
        )
        // If the waiter can't even spawn, do NOT terminate — a Restart click must
        // never degrade into a silent Quit with no relaunch.
        do {
            try task.run()
        } catch {
            NSLog("AppDelegate.relaunch: failed to spawn relaunch waiter: \(error)")
            return
        }
        endForRelaunch()
    }

    /// relaunch()'s end, apart so a row can run it.
    static func endForRelaunch(terminate: @MainActor () -> Void = { NSApp.terminate(nil) }) {
        personQuit = false
        terminate()
    }

    private var menuBar: MenuBarController?
    private let hotKeyRegistry = ShortcutRegistry()   // #2683: the registration manager (ProsperShortcuts)
    private var runnerPanel: RunnerPanel?
    private var clipboardPanel: ClipboardPanel?
    private var settingsWindow: SettingsWindow?
    /// Reusable host for `host.window.open` (extension-driven standalone windows,
    /// e.g. the Base64 converter). Lazily presented; survives close.
    private let extensionViewPanel = ExtensionViewPanel()
    private var modelSetup: ModelSetup?
    /// Watches `~/.config/prosper/mcp.json` for external edits/imports. App-lifetime.
    private var mcpConfigWatcher: FileWatcher?
    private var hooksConfigWatcher: FileWatcher?
    private var syncAppliedObserver: NSObjectProtocol?
    private let autocomplete = AutocompleteEngine()
    /// Extension system. Discovers bundled system extensions (calc, …) + any
    /// user-installed ones, and backs the migrated command-router handlers.
    /// The async host-call ceiling is raised well past the 5 s default: a
    /// model-backed command (e.g. Translate) runs on-device generation that can
    /// take tens of seconds, and a short timeout would silently drop the result.
    /// #2732: Prosper passes its bundled folder and version (the registry's own defaults are a host's nil and 2.0.0).
    private let extensions = ExtensionRegistry(systemDir: ExtensionRegistry.bundledSystemDir,
                                               userDir: ExtensionRegistry.defaultUserDir,   // #2760 (OQ-260): no default
                                               hostVersion: ExtensionRegistry.bundleVersion,
                                               services: LiveExtensionHostServices.shared, callTimeout: 60)   // #2733: no default in the core
    /// #1818: read by actions.list / actions.run (Control/ControlActions.swift).
    var extensionRegistry: ExtensionRegistry { extensions }
    /// #1818: each built-in's hotkey payload, kept by registerHotKeys so actions.run fires the same closure.
    private(set) var builtInPayloads: [ShortcutAction: () -> Void] = [:]
    /// Native watchers (battery / network / wake / lid) → extension events.
    private let systemEventWatchers = SystemEventWatchers()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Writing to a pipe whose reader died (a crashed codex/bun subprocess) raises
        // SIGPIPE, whose default action terminates the app. Ignore it process-wide so
        // the write fails with EPIPE instead — our pipe writes already handle the throw.
        signal(SIGPIPE, SIG_IGN)

        // #2690: ProsperDCH's seams that reach ProsperApp's code (DchBackend.naming, DchCommand.transportCheck), first.
        ProsperDCHWiring.install()
        // #2686: ProsperLauncher's seams (the text viewer, the board, the viewer's document rule).
        LauncherSeams.install()
        // #2701: ProsperClipboard's seam (the device secret file's key, read through the app's DatabaseKey).
        ClipboardSeams.install()
        // #2702: ProsperSnippets' seams (the snippet preferences, the registry, the tap queue, the fill-in panel, the phone cap).
        SnippetsSeams.install()
        // #2732: ExtensionRegistry's ports (ExtensionRegistry+App.swift), before anything reads the registry's stores
        // (its lazy grant, mode (b) and ledger stores) and before its first discover.
        ExtensionRegistry.modeBIdentity = ExtensionRegistry.prosperModeBIdentity
        ExtensionRegistry.ledgerPathStore = ExtensionRegistry.prosperLedgerPathStore
        ExtensionRegistry.onSystemUsage = ExtensionRegistry.prosperSystemUsage
        ExtensionRegistry.onXrefContributions = ExtensionRegistry.prosperXrefContributions
        // #2733: the ports the core's move into ProsperExtensions left (kit ids, downloads, market update, ...).
        ExtensionRegistry.installProsperCorePorts()
        extensions.reviewNewPermissions = { ExtensionRegistry.newPermissionsAlert(title: $0, added: $1) }

        // Headless quality bench (PROSPER_BENCH_CORPUS=...): runs the corpus
        // through the inline-completion pipeline directly, writes JSON, and
        // (with PROSPER_BENCH_QUIT=1) exits — see BenchRunner. No-op otherwise.
        BenchRunner.runIfRequested()

        // Strip our own quarantine flag so post-update relaunches (and every
        // launch after the first) skip the Gatekeeper "unidentified developer"
        // dialog. No-op in dev (.build) and when already clean. See README.
        QuarantineStripper.stripSelf()

        // Refresh our LaunchServices registration for the CURRENT bundle path so the
        // http/https URL-scheme declaration (CFBundleURLTypes) is indexed and Prosper
        // shows up in System Settings → Default web browser. A bundle that moved /
        // updated / was renamed can leave a stale handler record keyed to the old path
        // (see ExtensionSystemServices.defaultBrowserBundleID's dangling-id note); a
        // self-register on launch heals it. Skipped for bare-binary dev runs so we
        // never index a throwaway .build/ or /tmp path.
        registerAsURLHandler()

        // Install a standard Edit menu so Cut/Copy/Paste/Select All/Undo/Redo
        // work in every text field across the app. We're an accessory (no menu
        // bar is shown), but NSApplication still routes a main menu's key
        // equivalents to whatever responder is key — without one, ⌘C/⌘V/⌘X/⌘Z
        // are dropped in our borderless panels (runner, clipboard, settings,
        // quicklink form, shortcut recorder). Set before any window appears.
        installEditMenu()

        // #2641: the single-owner lock (docs/prosper-as-library.md §2.5), before the session poller starts (the island's
        // reload below): only the owner moves dch masters, writes the dch config and answers permission prompts.
        startEngineOwnerLock()

        // `prosper agent <prompt>` CLI: listen for kicks from CLI invocations and
        // drain prompts queued while the app was down. See AgentCLI.
        AgentCLI.observeAndDrain()

        // #1807: the agent control socket (`ProsperApp ctl ...`); binds off main, idle until a client connects.
        ControlServer.startShared()

        // Debug completion endpoint (env-gated, no-op unless PROSPER_DEBUG_ENDPOINT=1):
        // headless warm-cache latency measurement against the resident model.
        DebugCompletionEndpoint.observeIfEnabled()

        // Warm the bundled completion lexicon (prefix/bigram/typo dictionaries)
        // off the main thread so it's ready before the first keystroke. Degrades
        // to the OS lexicon if the bundle is missing. See Autocomplete/Lexicon.
        Lexicon.warmUp()

        // Open the per-app override store (WS3), run the one-time migration of the
        // legacy scattered per-app prefs, and prime its synchronous read cache — all
        // off the main thread — so the first keystroke resolves overrides against a
        // warm cache instead of an empty one. See Autocomplete/AppOverrideStore.
        Task.detached(priority: .utility) { await AppOverrideStore.shared.warmUp() }

        // Compile Vision's text recognizer off the main thread (~25 s once per update on
        // macOS 27) so the first Copy Text from Region read is not silent. See VisionOCR.
        VisionOCR.prewarm()

        // Install the off-peak LoRA training scheduler (WS6). Fires periodically; each
        // fire trains only when the machine is idle + on wall power AND the feature is
        // enabled with enough samples — otherwise a cheap no-op. See LoRATrainer.
        LoRATrainer.startScheduler()

        // Initialize the core with the persisted/default connection settings.
        CoreBridge.initialize(
            host: Preferences.coreHost,
            model: Preferences.coreModel,
            timeoutMs: Preferences.coreTimeoutMs
        )

        // Discover extensions and expose the registry to the command router so
        // migrated system extensions (calc, …) handle their queries, with the
        // native engines as fallback. See docs/ADR-002-extensibility.md.
        // #2012: the ccpool names move to the Agent Account Pool's (record sets, keys, folder) before discover() reads
        // the record sets and before the pool runtime builds; after the first launch, one marker read.
        AgentPoolMigration.migrateV1()
        extensions.withheldBuiltIns = ProcessLabGate.withheld(isOffered: ProcessLabGate.isOffered)   // #3210: asked once
        extensions.discover()
        // System Stats menu-bar monitors. No-ops entirely when disabled (the
        // default) — no poller, no status items until the user opts in.
        StatsController.shared.reload()
        // Menu-bar calendar: gated on its (opt-in) extension; no EventKit access
        // and no status item until the user enables it.
        CalendarBarController.shared.openSettingsHandler = { [weak self] in
            self?.openSettings()
        }
        CalendarBarController.shared.extLive = calendarExtLive
        CalendarBarController.shared.reload()
        // Agent Island: opt-in notch overlay of dch sessions; no panel, no poll timer
        // and no dch fork until the user enables it.
        AgentIslandController.shared.extLive = agentIslandExtLive
        // #523: Live status on iPhone reads the island's list (no second dch poll).
        // #765: and the phone's list and watch stream (no second dch poll either).
        AgentIslandController.shared.onSessions = { DchSessionServer.islandPublished($0) }   // #2509: each half a floored op
        AgentIslandController.shared.onRowDetails = { DchSessionServer.shared.sidekickChanged() }
        LiveStatusPublisher.shared.start()
        AgentIslandController.shared.reload()
        // ccpool (#871): opt-in account pool; no store, no Keychain read and no listener until the
        // user enables it. Live with an account: the proxy starts off main.
        // #2644: the pool's config and seams first (Prosper's folder, port, Keychain service and tools).
        AgentPoolRuntime.installProsper()
        AgentPoolRuntime.setExtensionLive(ccpoolExtLive)
        AgentsWindow.shared.mapOn = agentsMapExtLive   // #2905: opt-in; off, nothing of the map exists
        AgentsWindow.shared.cleanupOn = agentsCleanupExtLive   // #2965: opt-in too
        ProcessInspectorWindow.shared.extLive = processInspectorExtLive   // #3021: opt-in too
        ProcessMenuBar.openSmall = { ProcessInspectorWindow.shared.small.clicked($0, $1) }
        ProcessMenuBar.shared.extLive = processInspectorExtLive   // #3440: its item in the menu bar, off at first
        ProcessLabGate.shared.isOn = processLabExtLive   // #3210: opt-in too
        ProcessLabLeft.live.atStart()   // #3690: also with the lab off, and in a Prosper without it

        // Per-app volume mixer: opt-in, so no status item and no audio taps
        // until the preference is on (the controller re-checks it on reload).
        MixerPanelController.shared.reload()
        // Headless self-check of the settings code paths (ordering + bookmarks FDA
        // gate). Set PROSPER_VERIFY=1 to dump and exit — used to verify on a locked
        // display where windows won't render. No effect on normal launches.
        if ProcessInfo.processInfo.environment["PROSPER_VERIFY"] != nil {
            // Async so Tier-B Lua renders can be awaited; the NSApp run loop
            // executes this Task once didFinishLaunching returns. Skip normal setup.
            Task { @MainActor in
                await ProsperVerify.run(registry: extensions)
                exit(0)
            }
            return
        }
        // Poll user extensions' update_url for newer versions (throttled to once
        // a day inside checkForUpdates). Off the launch critical path.
        Task { await extensions.checkForUpdates() }
        CommandRouter.registry = extensions
        SettingsHooks.shared.extensionRegistry = extensions
        // Opt-in resident event-tap VM (hammerspoon-compat raw eventtaps). Set the
        // registry ref before any extension's system.launch handler installs rules,
        // so the keysSetRules → refresh hook can build/evict the VM as needed.
        EventTapHost.shared.registry = extensions
        // #2625: mode (b) extensions (own-window apps over XPC): register the broker's launch agent, publish the enabled
        // mode (b) records, open the listeners and check in with the broker. Nothing under XCTest.
        ExtensionXPCService.start(registry: extensions)
        // Opt-out usage analytics (default ON; gated on Preferences.analyticsEnabled).
        AnalyticsService.shared.start()
        // #2779: Prosper Remote messages are routed and typed by ChannelDelivery (the client holds it weakly).
        ChannelClient.shared.delivery = ChannelDelivery.shared
        // Apply any cached supporter status (fail-open to free) and refresh it best-effort.
        SupporterClient.shared.startup()
        // Self-heal a stale privileged-helper registration left by a Sparkle in-place
        // update (SMAppService pins the daemon to the bundle version at register()
        // time → launchd refuses the updated binary, EX_CONFIG crash-loop, lid sleep
        // + remote wake silently dead). No-op unless the helper is already enabled.
        // One-time: retire the legacy `.lidhelper` daemon label and re-pin lid-sleep
        // under the new generic `.helper` label so the override survives the upgrade.
        LidSleepHelper.migrateLegacyLabelOnLaunch()
        LidSleepHelper.healStaleRegistrationOnLaunch()
        // Re-assert saved manual fan targets (no-op unless fan control is enabled).
        // The daemon never persists fan state, so the app re-applies on every launch.
        FanControlHelper.reapplyFromPreferences()
        // Cross-device settings sync (no-op unless signed in + enabled).
        SyncCoordinator.shared.startup()
        // After a pulled snapshot is written to disk, reconcile live subsystems
        // (hotkeys, extensions, agent config, UI toggles) to the synced values.
        syncAppliedObserver = NotificationCenter.default.addObserver(
            forName: .prosperSyncApplied, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reapplyAfterSync() }
        }
        // Let extensions open their own host-rendered windows (host.window.open).
        // The runner is dismissed first (the new window takes over), and the
        // window's controls dispatch back into the owning extension: converter
        // panes transform and button actions run on its background lane (actions
        // may return a new component tree).
        LiveExtensionHostServices.shared.windowPresenter = { [weak self] extID, node in
            guard let self else { return }
            self.runnerPanel?.dismiss()
            Self.presentExtensionView(extID: extID, node: node, registry: self.extensions,
                                      panel: self.extensionViewPanel)
        }
        // #2619: extension-owned panels (host.panel.*): views resolve through the registry (live extensions only),
        // actions and closes go out as panel.action / panel.closed through the v1 event path, and disable,
        // untrust and uninstall close an extension's panels.
        let panels = ExtensionPanels.shared
        panels.view = { [weak self] ext, view in self?.extensions.panelView(extensionID: ext, viewID: view) }
        panels.emit = { [weak self] ext, event, payload in
            guard let registry = self?.extensions else { return }
            Task { await registry.deliverPanelEvent(extensionID: ext, event: event, payloadJSON: payload) }
        }
        panels.presenter = LiveExtensionPanelPresenter(panels: panels)
        LiveExtensionHostServices.shared.panels = panels
        extensions.panelCloser = { ext in ExtensionPanels.shared.closeAll(extensionID: ext) }
        panels.isLoaded = { [weak self] ext in self?.extensions.record(id: ext)?.isLive == true }
        extensions.onDiscovered = { ExtensionPanels.shared.reconcile() }
        // #2730: a panel's link press (PanelLinks.openLive, after the http(s) check) goes through the app's URL path.
        PanelLink.open = { URLServices.open($0.absoluteString, bundleID: nil) }
        // host.window.close → dismiss the open extension window (form/dialog submit).
        LiveExtensionHostServices.shared.windowCloser = { [weak self] in
            self?.extensionViewPanel.close()
        }
        // host.settings.open(section) → restore the target sidebar pane, then show
        // the window. SettingsRootView binds the selection via @AppStorage, so
        // writing the default selects the pane whether the window is new or reused.
        LiveExtensionHostServices.shared.settingsOpener = { [weak self] selection in
            Preferences.defaults.set(settingsPaneAlias(selection), forKey: "settingsSelectedPane")   // #2012
            self?.openSettings()
        }
        // Snippet auto-expand toggling on (with inline autocomplete off) must bring
        // the keystroke tap up — it's the surface snippet expansion rides.
        LiveExtensionHostServices.shared.snippetConfigChanged = { [weak self] in
            self?.reconcileKeyTap()
        }
        // Durable timers: deliver a fired timer's "timer.fired" event into the
        // owning extension's serialized invoke lane, then re-arm persisted timers
        // (overdue one-shots fire once — openlid's expiry depends on it).
        // #2760: the registry wires both hooks (this one and the filesystem watch's, §Q): the same closures that were here.
        extensions.wireDelivery()
        TimerScheduler.shared.restore()
        // Native system watchers (battery / network / wake / lid) broadcast their
        // events to subscribing extensions. Started once; each watcher is cheap and
        // the broadcast is a no-op when nothing subscribes.
        systemEventWatchers.emit = { [weak self] event, payload in
            self?.extensions.broadcastEvent(event, payloadJSON: payload)
        }
        // Skip building the per-switch app.activated payload when no extension wants it.
        systemEventWatchers.shouldEmit = { [weak self] event in
            self?.extensions.hasSubscribers(event) ?? false
        }
        systemEventWatchers.start()
        // Same pair for `clipboard.changed`: the gate is checked before the payload
        // (and its 8 KB text copy) is built, so a copy costs nothing when nothing
        // subscribes. Whether the poll runs at all is `reconcileClipboardMonitor`.
        ClipboardMonitor.shared.shouldEmitChange = { [weak self] in
            self?.extensions.hasSubscribers("clipboard.changed") ?? false
        }
        ClipboardMonitor.shared.emitChange = { [weak self] payload in
            self?.extensions.broadcastEvent("clipboard.changed", payloadJSON: payload)
        }
        // A host-rendered menubar item's menu click re-invokes the extension's
        // named Lua handler on its serialized lane (stateless, like timers/events).
        ExtensionMenuBar.shared.route { [weak self] extID, handler, payload in
            await self?.extensions.deliverEvent(
                extensionID: extID, handler: handler, payloadJSON: payload)
        }
        // A filesystem watch (§Q) re-invokes its named handler the same way: set by wireDelivery() above (#2760).
        // #870 managed config: host.config, the uninstall hook, and the status refresh. Resolving
        // reads CLAUDE_CONFIG_DIR from the login shell, so it runs off main. The refresh starts on
        // the first resolve that works: this launch attempt, or any later get() (r2, R2-3). The
        // hook is set before anything else can call get(); a config cached first still fires it (r3).
        ManagedConfigRefresh.follow(.live) { [weak self] in
            self?.extensions.records.map(\.loaded.managedConfigOwner) ?? []
        }
        LiveExtensionHostServices.shared.managedConfig = .live
        extensions.managedConfig = ManagedConfigProvider.live
        // #918 S5: the kit runtimes' owner (nil config home under XCTest: no runtime is built, no real home is reached)
        KitRuntimes.shared = KitRuntimes(configHome: ManagedConfigProvider.live.stateOnly()?.roots.configHome,
                                         records: { [weak self] in self?.extensions.records ?? [] }, loginPath: { LoginPath.read() },
                                         make: { KitRuntime(provider: .live, store: $0, isTrusted: $1) })
        // #2372: the registry is loaded (discover() above): validate the live kits again off main, then a Stats view
        // opened meanwhile without its tool reads the bins again
        KitRuntimes.shared?.restoreAtLaunch { AgentsWindow.shared.model?.kitBinsChanged() }
        Task.detached { _ = ManagedConfigProvider.live.get() }
        // An `.invoke` key rule (hammerspoon-compat hotkeys) re-invokes its named Lua
        // handler off-main on the owning extension's lane, exactly like a timer/event.
        ExtensionKeyRules.shared.invoke = { [weak self] extID, handler, payload in
            Task { @MainActor in
                await self?.extensions.deliverEvent(
                    extensionID: extID, handler: handler, payloadJSON: payload)
            }
        }
        // Rules register during extension activation (possibly after the launch-time
        // tap check, and off-main on an extension lane). Re-reconcile the tap on every
        // change so the first key-rule extension brings the tap up regardless of order.
        ExtensionKeyRules.shared.onRulesChanged = { [weak self] in
            Task { @MainActor in self?.reconcileKeyTap() }
        }
        // #1189: an extension's key rules moved a chord, so Open Agent Sessions' default may stand down or come back.
        // On the next main turn, outside the engine's own setRules call; registerHotKeys never fires this (no loop).
        // #1204: a burst of changes queues ONE re-run (CoalescedRerun). Formed here on the main actor; request()
        // and the run closure both run on the main actor (the engine is @MainActor, the default schedule hops to it).
        let chordRerun = CoalescedRerun { [weak self] in self?.registerHotKeys() }
        ExtensionKeyRules.shared.onExtensionChordsChanged = { chordRerun.request() }
        // A resident eventtap (hammerspoon-compat) activates AFTER its rules are set
        // (the probe runs once rules install). Re-reconcile when that flips so the tap
        // comes up for a pure-eventtap config even with inline autocomplete off.
        EventTapHost.shared.onActiveChanged = { [weak self] in
            Task { @MainActor in self?.reconcileKeyTap() }
        }
        // When Prosper is the default browser, opened links arrive as a GURL Apple
        // Event — forward them to extensions as the `url.open` event ({ url }).
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        // Extensions are discovered: deliver links that cold-launched us.
        openedLinks.ready()
        // #1106: and the text documents (the viewer's enable gate needs the registry).
        let viewer = TextViewerIntake.shared
        viewer.isEnabled = { [weak self] in self?.extensions.record(id: "com.prosper.textviewer")?.isLive ?? false }
        viewer.notifyOff = {
            LiveExtensionHostServices.shared.notify(title: "Text Viewer is off", body: "Turn it on in Settings \u{203A} Extensions.")
        }
        viewer.ready()
        // One-shot startup event so a stateless extension can render its menubar /
        // restore its session at launch (the equivalent of openlid's M.start()).
        extensions.broadcastEvent("system.launch")
        // Bring up the Remote Terminal (DchTerm) server if the user left it enabled.
        // No-op + harmless when off or when Tailscale isn't running.
        DchSessionServer.shared.syncToPreference()
        if WebSignIns.hasPhoneFrames { PhoneSignInSwitch.shared.startLive() }   // #3486
        // Each configured quickdir contributes its own runtime mode prefix (e.g.
        // `p ` → browse ~/projects) on top of the static `qd ` trigger.
        extensions.dynamicModeProvider = { QuickdirStore.modeSpecs() }
        // An LLM-using extension toggling on/off changes whether the local model
        // must stay resident — reconcile load/unload when it does. Also re-register
        // global hotkeys: an extension-owned shortcut (e.g. Translate's ⌥L) must
        // register/unregister live as its extension is enabled/disabled.
        extensions.onEnabledChanged = { [weak self] in
            guard let self else { return }
            self.reconcileModelResidency()
            self.registerHotKeys()
            // Trust/untrust/enable/disable changes which extensions are live, so the
            // set of contributed themes changes too. Re-push it so a just-trusted
            // theme appears in the selector immediately (no relaunch). setAvailable
            // re-applies the persisted selection and suppresses no-op rebuilds.
            ThemeStore.shared.setAvailable(self.extensions.contributedThemes())
            // Drag-snap is a window-extension feature: enabling/disabling that ext
            // must start/stop its passive monitors.
            DragSnapController.shared.windowExtLive = self.windowExtLive
            DragSnapController.shared.reconcile()
            // Menu Bar Management is its own system extension; enabling/disabling it
            // builds/tears down the divider status items.
            MenuBarManager.shared.menubarExtLive = self.menubarExtLive
            MenuBarManager.shared.reconcile()
            // The menu-bar calendar comes and goes with its extension: enabling
            // builds the status item (and prompts for Calendar access), disabling
            // tears everything down.
            CalendarBarController.shared.extLive = self.calendarExtLive
            CalendarBarController.shared.reload()
            AgentIslandController.shared.extLive = self.agentIslandExtLive
            AgentIslandController.shared.reload()
            AgentPoolRuntime.setExtensionLive(self.ccpoolExtLive)
            AgentsWindow.shared.mapOn = self.agentsMapExtLive
            AgentsWindow.shared.cleanupOn = self.agentsCleanupExtLive
            ProcessInspectorWindow.shared.extLive = self.processInspectorExtLive   // off closes the window
            ProcessMenuBar.shared.extLive = self.processInspectorExtLive   // off takes the item away
            ProcessLabGate.shared.isOn = self.processLabExtLive   // likewise
            self.reconcileMouse()
        }

        // Reconcile quicklinks with their human-editable file
        // (~/.config/prosper/quicklinks.json) so external edits / imports are
        // picked up and in-app changes are mirrored back out.
        QuicklinkStore.bootstrap()
        // Same reconciliation for quickdirs (~/.config/prosper/quickdirs.json).
        QuickdirStore.bootstrap()
        // Same reconciliation for snippets (~/.config/prosper/snippets.json).
        SnippetStore.bootstrap()

        // Coding-agent MCP servers mirror to a human-editable
        // (~/.config/prosper/mcp.json), reconciled at launch and hot-reloaded on an
        // external edit/import: a clean parse replaces the loaded servers and respawns
        // the agent harness so they start/stop on the next run. A broken file is ignored.
        MCPConfigStore.bootstrap()
        mcpConfigWatcher = Self.makeMCPConfigWatcher()

        // Agent personas (~/.config/prosper/agents) and slash-commands
        // (~/.config/prosper/commands) — ensure the dirs exist for external editing.
        AgentPersonaStore.bootstrap()
        CommandStore.bootstrap()

        // Same lifecycle for the agent's lifecycle hooks (~/.config/prosper/hooks.json).
        HooksConfigStore.bootstrap()
        hooksConfigWatcher = Self.makeHooksConfigWatcher()

        // Bun plugin host: run opencode JS/TS plugins dropped in ~/.config/prosper/plugins
        // and bridge them to codex hooks. No-op (and no Bun download) when none present.
        if BunHarness.hasPlugins() { Task { await BunHarness.shared.start() } }

        // Status-bar menu.
        let menuBar = MenuBarController(
            onOpenRunner: { [weak self] in self?.toggleRunnerPanel() },
            onOpenClipboard: { [weak self] in self?.toggleClipboardPanel() },
            onOpenSettings: { [weak self] in self?.openSettings() },
            onCheckForUpdates: { AppUpdater.shared.checkForUpdates() },
            onRerunSetup: { [weak self] in self?.runModelSetup(force: true) },
            onRestart: { AppDelegate.relaunch() },
            onQuit: { AppDelegate.quitByPerson() }
        )
        self.menuBar = menuBar

        // Theming. SwiftUI windows redraw themselves (the Themed{} root wrapper
        // observes ThemeStore); this hook re-skins the AppKit-only surfaces — the
        // menu-bar icon, the dock/app icon, and any open opaque window background.
        // App appearance (aqua/darkAqua) is set inside ThemeStore.apply itself.
        // setAvailable restores the persisted selection and fires onChange once.
        ThemeStore.shared.onChange = { [weak self] in self?.applyThemeToAppKit() }
        ThemeStore.shared.setAvailable(extensions.contributedThemes())

        // Settings-window side effects: keep engines/login item in sync with the
        // SwiftUI panes.
        SettingsHooks.shared.onAutocompleteChanged = { [weak self] on in self?.setAutocomplete(enabled: on) }
        // #2079: the performance recorder, when its switch is on
        PerfRecorder.shared.paneCount = { AgentsWindow.shared.model?.layout.panes.count }
        PerfRecorder.shared.apply()
        // Idle auto-unload of the lazily-loaded model (Translate / host.llm) reads its
        // window from the Translate extension's settings; defaults to 2 min if unset.
        ModelIdleUnloader.shared.minutesProvider = { [weak self] in
            let raw = self?.extensions.prefValue(
                extensionID: "com.prosper.translate", key: "idle_unload_minutes")
            return ModelIdleUnloader.minutes(fromPref: raw)
        }
        // Off-main: SMAppService.register/unregister is a slow synchronous
        // syscall that froze the Settings UI when run on the main runloop tick.
        // The toggle already flips optimistically, so the UI stays snappy.
        SettingsHooks.shared.onLaunchAtLoginChanged = { on in
            Task.detached(priority: .userInitiated) { LaunchAtLogin.setEnabled(on) }
        }
        SettingsHooks.shared.onClipboardHistoryChanged = { [weak self] on in self?.setClipboardHistory(enabled: on) }
        SettingsHooks.shared.onClipboardMaxItemsChanged = { ClipboardStore.shared.applyMaxItemsChange() }

        // Reconcile login-item registration with the persisted preference.
        LaunchAtLogin.syncWithPreference()

        // Live model switch: the picker writes the pref; we unload the old model and
        // download-if-needed + reload the new one, no restart. See ModelSetup.runSwitch.
        SettingsHooks.shared.onModelChanged = { [weak self] _ in self?.switchModel() }

        // Side-effect hook: re-register hotkeys when the user rebinds them.
        SettingsHooks.shared.onShortcutsChanged = { [weak self] in self?.registerHotKeys() }
        SettingsHooks.shared.onHyperKeyChanged = { [weak self] on in
            // Prompt for Accessibility on enable: without the tap the hidutil remap
            // is never installed (and would be a dead Caps Lock if it were).
            if on { _ = PermissionsManager.ensureAccessibilityTrust(prompt: true) }
            self?.reconcileKeyTap()
        }
        SettingsHooks.shared.onFinderCutPasteChanged = { [weak self] on in
            // Same shape as the hyper key: the feature rides the shared tap, so
            // turning it on with every other consumer off must bring the tap up —
            // otherwise the preference reads ON and nothing happens. Turning it off
            // lets the tap come back down if nothing else wants it.
            if on { _ = PermissionsManager.ensureAccessibilityTrust(prompt: true) }
            self?.reconcileKeyTap()
            // Dropping the marks matters: they point at files the user may now move
            // by hand, and a stale mark plus a matching pasteboard would move them
            // again the next time the feature is switched on.
            if !Preferences.finderCutPasteEnabled { FinderCutPaste.shared.cancelPendingCut() }
        }
        SettingsHooks.shared.onCheckForUpdates = { AppUpdater.shared.checkForUpdates() }
        // Lets the runner open Settings (Actions menu / `:settings`) — the only
        // always-present surface, since ⌥\ is rebindable and the menu-bar icon
        // can be hidden.
        SettingsHooks.shared.onOpenSettings = { [weak self] in self?.openSettings() }
        // Lets a bound quickdir shortcut (`ExtensionShortcuts.fire`) open the
        // runner the same way a Command Shortcut does, without exposing this
        // private method outside AppDelegate.
        SettingsHooks.shared.onOpenRunner = { [weak self] prefill in self?.openRunner(prefill: prefill) }
        SettingsHooks.shared.onMenuBarIconChanged = { [weak self] visible in
            self?.menuBar?.setIconVisible(visible)
        }
        // Toggling the Dock-icon preference reconciles the activation policy at
        // once: enabling it shows the icon if a window is already open, disabling
        // it drops back to a pure accessory agent.
        SettingsHooks.shared.onDockIconChanged = { _ in DockPolicy.preferenceChanged() }
        // Drag-to-snap window management: toggling reconciles its passive mouse
        // monitors (prompting for Accessibility on enable, like autocomplete).
        SettingsHooks.shared.onDragSnapChanged = { [weak self] on in self?.setDragSnap(enabled: on) }

        // Accessory button (opt-in) refreshes the ghost suggestion — same as ⌥.
        // (a fresh completion for the focused field, lifting any Esc suppression).
        autocomplete.onAccessoryClicked = { [weak self] in self?.autocomplete.refreshSuggestion() }

        // Offer to move into /Applications on first launch from elsewhere.
        AppRelocator.offerIfNeeded()

        // Register global hotkeys from the (rebindable) shortcut store.
        registerHotKeys()

        // Start Sparkle (background update checks per Info.plist + preference).
        _ = AppUpdater.shared

        // Start clipboard capture if history is on (off by default) or an extension
        // subscribes to `clipboard.changed`.
        reconcileClipboardMonitor()

        // Only preload the language model when inline autocomplete is on —
        // that's the one path where a cold load on the first keystroke is
        // user-visible. The model is the app's largest memory consumer (~4 GB
        // resident). Model-requiring extensions (e.g. Translate) load it
        // LAZILY on first use, so a fresh boot with autocomplete off stays
        // lightweight (~120 MB) even when Translate is enabled. Autocomplete +
        // coding agent are off by default; when a user enables one, General
        // settings surfaces a clickable warning if the needed grant is missing
        // (no first-run wizard — see GeneralPane).
        if Preferences.autocompleteEnabled {
            // Crash-loop guard (#435): a load that aborts the process (jetsam, Metal)
            // would abort every launch before Settings is reachable. Armed only for an
            // on-disk MLX model, so a quit or an offline launch mid-download never
            // reads as a death; a first download that dies re-arms on the next launch.
            // Weights, not readiness: a load that finished an interrupted Settings download
            // (in-progress marker, #1005) and died must still arm it.
            let id = Preferences.coreModel
            if !LlamaInlineEngine.isEnabled, ModelFiles.weightsOnDisk(id),
               let fallback = Preferences.applyLaunchFallback(for: id) { // writes the per-Mac override (OQ-38)
                NSLog("prosper: the previous launch died loading %@, skipping the automatic load once, model now %@",
                      id, fallback.isEmpty ? "none" : fallback)
                if fallback.isEmpty { showNoModel() } // prefs already dropped locally
            } else {
                // The marker clears on the model's first successful eval (MLXEngine.evalSucceeded).
                runModelSetup(force: false)
            }
        }
        startAutocompleteIfReady()
        // Drag-to-snap rides its own passive monitors (NOT the keystroke tap); start
        // them if enabled, the window extension is live, and Accessibility is trusted.
        DragSnapController.shared.windowExtLive = windowExtLive
        DragSnapController.shared.reconcile()

        // Menu Bar Management: build the divider items when its extension is live.
        MenuBarManager.shared.menubarExtLive = menubarExtLive
        MenuBarManager.shared.reconcile()

        reconcileMouse()

        // E2E handshake (gated by PROSPER_E2E=1): tell the launching test process
        // whether the keystroke tap is live so it can proceed — or skip with a
        // clear reason — instead of polling blindly. See the e2e ProsperAppRunner.
        if ProcessInfo.processInfo.environment["PROSPER_E2E"] == "1" {
            let trusted = PermissionsManager.isAccessibilityTrusted()
            FileHandle.standardError.write(Data(
                "PROSPER_E2E_READY accessibility=\(trusted) tap=\(autocomplete.isRunning)\n".utf8))
        }
    }

    /// Reconcile live subsystems with preferences/files that a settings-sync pull
    /// just wrote. Mirrors the launch-time wiring: re-register hotkeys, re-bootstrap
    /// the file-backed stores, hot-reload agent config, re-discover extensions, and
    /// re-apply the UI/engine toggles to the now-synced preference values. Idempotent.
    @MainActor
    private func reapplyAfterSync() {
        // Global hotkeys (shortcut.* keys may have changed).
        registerHotKeys()
        // An open Settings window holds its own copy of the app shortcuts, and its
        // next edit writes that whole array back — which would silently undo whatever
        // the sync just pulled in. Same notification the runner's "Assign Shortcut…"
        // posts, for the same reason.
        NotificationCenter.default.post(name: .appShortcutsChangedExternally, object: nil)

        // File-backed stores reconcile from the freshly written files.
        QuicklinkStore.bootstrap()
        QuickdirStore.bootstrap()
        AgentPersonaStore.bootstrap()
        CommandStore.bootstrap()
        if let servers = MCPConfigStore.reloadIfChanged() {
            NotificationCenter.default.post(name: .mcpServersReloadedExternally, object: servers)
        }
        if let hooks = HooksConfigStore.reloadIfChanged() {
            NotificationCenter.default.post(name: .hooksReloadedExternally, object: hooks)
        }
        AgentController.shared.applyAgentConfigChange()

        // Synced user extensions/plugins: re-discover (discover() also drops the
        // cached off-main Lua VMs via asyncRuntimes.invalidateAll()).
        extensions.discover()

        // UI / engine toggles reconcile to the (now-synced) preferences.
        menuBar?.setIconVisible(Preferences.showMenuBarIcon)
        DockPolicy.preferenceChanged()
        LaunchAtLogin.syncWithPreference()
        ClipboardStore.shared.applyMaxItemsChange()
        setAutocomplete(enabled: Preferences.autocompleteEnabled)
        setClipboardHistory(enabled: Preferences.clipboardHistoryEnabled)
    }

    /// Builds the app's main menu with a single standard Edit submenu. The items
    /// target the first-responder action selectors (`copy:`, `paste:`, …) with
    /// `nil` target, so AppKit dispatches them up the responder chain to whatever
    /// field editor is active. This is what makes the common text-editing
    /// shortcuts work in our windowless/borderless panels, where there is no menu
    /// bar to provide them. Idempotent — safe to call once on launch.
    private func installEditMenu() {
        let mainMenu = NSMenu()

        // First menu = the application menu. macOS bolds it and titles it with the
        // process name ("Prosper"), so when a window is key the user gets the same
        // About / Settings / Updates / Restart / Quit actions as the status-bar menu
        // instead of the bare auto-generated Edit menu. Items target `self` (the app
        // delegate is in the responder chain); Quit/About use the standard selectors.
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "Prosper")
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About Prosper",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: "Settings\u{2026}",
                                       action: #selector(openSettingsFromMenu),
                                       keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(withTitle: "Check for Updates\u{2026}",
                        action: #selector(checkForUpdatesFromMenu),
                        keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Restart",
                        action: #selector(restartFromMenu),
                        keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Quit Prosper",
                        action: #selector(quitFromMenu),
                        keyEquivalent: "q").target = self

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)

        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu

        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = Self.makeWindowMenu()
        windowItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu   // #1726: AppKit adds the window list below the items
    }

    /// #1726: the standard Window menu, built once (the key window's own menus go before it). The first-responder
    /// selectors with a nil target: AppKit runs and validates them on the key window (off when it cannot miniaturize or
    /// zoom). Prosper adds no key equivalent (every item is made with ""). On macOS 27 AppKit gives Minimize the standard
    /// Command-M itself; that is accepted (#1763): it is the system's chord, and AgentsNSWindow minimises with it (#1378).
    static func makeWindowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        return menu
    }

    // App-menu actions (see installEditMenu). Thin wrappers so the menu items
    // reach the same code paths as the status-bar menu / hotkeys.
    @objc private func openSettingsFromMenu() { openSettings() }
    @objc private func checkForUpdatesFromMenu() { AppUpdater.shared.checkForUpdates() }
    @objc private func restartFromMenu() { AppDelegate.relaunch() }
    @objc private func quitFromMenu() { AppDelegate.quitByPerson() }

    /// (Re)registers all global hotkeys from the rebindable `ShortcutStore`.
    /// Every trigger — the command-runner triggers (⌘Space, ⌥Space, plus a spare
    /// slot), Translate (⌥L), Open Settings (⌥\), clipboard, window management —
    /// is rebindable and clearable. Safe to call again after a rebind — it tears
    /// down and rebuilds the whole set.
    /// GURL Apple Event (a link opened while Prosper is the default browser).
    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue
        else { return }
        handleOpenedLink(urlString)
    }

    /// Opened documents (odoc): macOS hands public.html to the default browser, so a
    /// .html file opened from Finder, `open`, or another app lands here as a file://
    /// URL. Also every GURL/odoc that cold-launches Prosper, before the GURL handler
    /// above is installed. #1106, #3325: every file but HTML (Open With, `open`) goes to the
    /// text viewer instead; .html, https and prosper:// take the link path exactly as before.
    func application(_ application: NSApplication, open urls: [URL]) {
        TextViewerRouting.route(urls, document: { TextViewerIntake.shared.receive($0) },
                                link: { handleOpenedLink($0) })
    }

    /// Forward a link to extensions as `url.open` (a url-dispatcher rewrites/re-opens
    /// it in the real browser); unless one answers "handled", OpenedLinkRouter opens it natively.
    private func handleOpenedLink(_ urlString: String) {
        // prosper:// is our own control scheme (e.g. `prosper://sleep`, the remote
        // sleep command). Handle it here, never broadcast it to extensions as a link.
        if let u = URL(string: urlString), u.scheme == "prosper" {
            switch u.host {
            case "sleep": SleepControl.sleepNow()
            // #1665: prosper://agentpool/takeover, the pane's "Stop ccpool and start" without a window.
            // shortcut: #2012 keeps prosper://ccpool/… as an alias for one release; drop "ccpool" here after the next release.
            case "agentpool", "ccpool": AgentPoolRuntime.openLink(u)
            default: break
            }
            return
        }
        openedLinks.receive(urlString)
    }

    private lazy var openedLinks = OpenedLinkRouter(
        listeners: { [weak self] in
            guard let extensions = self?.extensions else { return [] }
            return extensions.eventSubscribers("url.open").map { sub -> OpenedLinkRouter.Listener in
                { await extensions.callExtensionStringAsync(extensionID: sub.extensionID,
                                                            function: sub.handler, args: [$0]) }
            }
        },
        fallbackBrowser: { [weak self] in
            self?.extensions.prefValue(extensionID: "com.prosper.url-dispatcher", key: "fallback")
        })

    /// Re-register this bundle with LaunchServices so its declared http/https
    /// URL-scheme handling is enumerated in the Default-web-browser picker.
    /// LSUIElement does NOT exclude us from that list (it gates Dock/Cmd-Tab
    /// presentation only) — picker membership is driven purely by CFBundleURLTypes
    /// + a live registration, so a stale/missing record is the real cause of
    /// "Prosper doesn't appear". No-op unless we're running from a real `.app`
    /// wrapper (a bare-binary dev run would otherwise register a throwaway path).
    private func registerAsURLHandler() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return }
        LSRegisterURL(bundleURL as CFURL, true)
    }

    /// Re-skin the AppKit-only surfaces for the active theme. SwiftUI windows
    /// handle themselves via the Themed{} wrapper; these have no SwiftUI host.
    private func applyThemeToAppKit() {
        let store = ThemeStore.shared
        // Menu-bar icon: themed image or the bundled default (nil → default).
        menuBar?.setMenuBarImage(store.image("menuBarIcon"))
        // Dock / app icon: nil restores the app bundle's icon.
        NSApp.applicationIconImage = store.image("appIcon")
        // Already-open opaque windows (Settings/Chat/ModelSetup): refresh
        // their backdrop. ponytail: keyed on opacity so we never paint over the
        // borderless transparent panels (runner/clipboard) — they read Neon via
        // SwiftUI and redraw themselves.
        let bg = NSColor(Neon.bgTop)
        for win in NSApp.windows where win.backgroundColor.alphaComponent > 0.9 {
            win.backgroundColor = bg
        }
        // Themed windows (Settings) also follow the live opacity + UI-size settings:
        // flip opaque/clear for transparency and rescale the minimum content size so
        // the scaled sidebar + content column always fit. Borderless floating panels
        // (runner/clipboard) are already transparent and redraw themselves via SwiftUI.
        AppDelegate.applyThemedWindowSizing(NSApp.windows, scale: ThemeRuntime.scale)
    }

    /// The per-window part of applyThemeToAppKit, static so a test can hand it a
    /// private window (#427).
    static func applyThemedWindowSizing(_ windows: [NSWindow], scale: CGFloat) {
        for win in windows {
            switch win.identifier {
            case SettingsWindow.themedIdentifier:
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = SettingsWindow.contentMinSize(scale: scale)
            case ChatWindow.themedIdentifier:
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = NSSize(width: 560 * scale, height: 520 * scale)
            case AgentsWindow.themedIdentifier:   // #860: same chrome as Settings, live
                SettingsWindow.applyWindowOpacity(win)
                if let win = win as? AgentsNSWindow { AgentsWindow.applyMinSize(win, scale: scale) }   // #1932: sets and clamps
            case TextViewerWindows.themedIdentifier:   // #1106
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = TextViewerWindows.contentMinSize(scale: scale)
            case ProcessInspectorWindow.themedIdentifier:   // #3021
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessInspectorWindow.contentMinSize(scale: scale)
            case ProcessLabWindow.themedIdentifier:   // #3210
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabView.smallestSize(scale: scale)
            case ProcessLabFilesWindow.themedIdentifier:   // #3428
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabFilesView.smallestSize(scale: scale)
            case ProcessLabOwnNamesWindow.themedIdentifier:   // #3443
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabOwnNamesView.smallestSize(scale: scale)
            case ProcessLabRegionsWindow.themedIdentifier:   // #3446
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabRegionsView.smallestSize(scale: scale)
            case ProcessLabMemoryTextsWindow.themedIdentifier:   // #3530
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabMemoryTextsView.smallestSize(scale: scale)
            case ProcessLabChangesWindow.themedIdentifier:   // #3503
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabChangesView.smallestSize(scale: scale)
            case ProcessLabScriptsWindow.themedIdentifier:   // #3546
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabScriptsView.smallestSize(scale: scale)
            case ProcessLabBytesWindow.themedIdentifier:   // #3445
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabBytesView.smallestSize(scale: scale)
            case ProcessLabCodeWindow.themedIdentifier:   // #3481
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabCodeView.smallestSize(scale: scale)
            case ProcessLabCodeFindWindow.themedIdentifier:   // #3525
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabCodeFindView.smallestSize(scale: scale)
            case ProcessLabPictureWindow.themedIdentifier:   // #3502
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabPictureView.smallestSize(scale: scale)
            case ProcessLabFileBytesWindow.themedIdentifier:   // #3490
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabBytesView.smallestSize(scale: scale)
            case ProcessLabStructuresWindow.themedIdentifier:   // #3453
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabStructuresView.smallestSize(scale: scale)
            case ProcessLabPathsWindow.themedIdentifier:   // #3497
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabPathsView.smallestSize(scale: scale)
            case ProcessLabSmallPanel.themedIdentifier:   // #3468
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLabSmallPanelView.smallestSize(scale: scale)
            case ProcessDetailWindows.themedIdentifier:   // #3122
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessDetailWindows.contentMinSize(scale: scale)
            case ProcessBytesWindows.themedIdentifier:   // #3562
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessBytesView.smallestSize(scale: scale)
            case ProcessTextsWindows.themedIdentifier:   // #3565
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessTextsView.smallestSize(scale: scale)
            case ProcessTextsWindows.filteredIdentifier:   // #3566
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessTextsFilterView.smallestSize(scale: scale)
            case ProcessStuckWindows.themedIdentifier:   // #3103
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessStuckWindows.contentMinSize(scale: scale)
            case ProcessStackSearchWindow.themedIdentifier:   // #3235
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessStackSearchWindow.contentMinSize(scale: scale)
            case ServiceWindows.themedIdentifier:   // #3155
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ServiceWindows.contentMinSize(scale: scale)
            case SystemInfoWindow.themedIdentifier:   // #3100
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = SystemInfoWindow.contentMinSize(scale: scale)
            case ProcessNoteWindow.themedIdentifier:   // #3169
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessNoteWindow.contentMinSize(scale: scale)
            case ProcessWindowListWindow.themedIdentifier:   // #3234
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessWindowListWindow.contentMinSize(scale: scale)
            case ProcessLogWindow.themedIdentifier:   // #3430
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessLogWindow.contentMinSize(scale: scale)
            case ProcessEndedWindows.themedIdentifier:   // #3430
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessEndedWindows.contentMinSize(scale: scale)
            case ProcessFileFinderWindow.themedIdentifier:   // #3375
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessFileFinderWindow.contentMinSize(scale: scale)
            case ProcessPingWindows.themedIdentifier:   // #3180
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessPingWindows.contentMinSize(scale: scale)
            case ProcessTraceWindows.themedIdentifier:   // #3181
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessTraceWindows.contentMinSize(scale: scale)
            case ProcessWhoisWindows.themedIdentifier:   // #3184
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = ProcessWhoisWindows.contentMinSize(scale: scale)
            case SystemAdapterWindows.themedIdentifier:   // #3578
                SettingsWindow.applyWindowOpacity(win)
                win.contentMinSize = SystemAdapterWindows.contentMinSize(scale: scale)
            default:
                continue
            }
            // A raised min does not resize the open window (#426).
            win.clampToContentMinSize()
        }
    }

    /// #1102/#1113: what each hotkey that opens a window or panel runs: that surface's WindowToggle
    /// path (closed or unfocused: open and focus; focused: close), nil for any other action. Static
    /// over its targets, so a test reads the closure an action is registered with and runs it on fakes.
    /// The command-runner triggers (⌘Space main, ⌥Space alt 1, alt 2 unset) open the universal
    /// launcher, no prefix assumed, and close a focused runner whatever it shows. Translate (⌥L, the
    /// com.prosper.translate extension) is a custom shortcut on the "l " prefix (#1113): a focused runner
    /// showing something else switches to Translate, one already in Translate closes.
    static func windowHotkey(_ action: ShortcutAction, runner: @escaping () -> RunnerPanel,
                             clipboard: @escaping () -> ClipboardPanel,
                             settings: @escaping () -> SettingsWindow) -> (() -> Void)? {
        switch action {
        case .runner, .runnerSpace, .runnerBackslash: return { runner().toggle(mode: .universal, closing: true) }
        case .translate: return { runner().toggle(prefix: "l ") }
        case .clipboard: return { clipboard().toggle(closing: true) }
        case .settings: return { settings().toggleFromShortcut() }
        case .agent: return { ChatWindow.shared.toggleFromShortcut() }
        case .agentSessions: return { AgentsWindow.toggleFromShortcut() }
        // #1536: opens the island expanded on its first card needing input; #1581: pressed again, closes it.
        case .agentIsland: return { AgentIslandController.shared.toggleFocused() }
        case .sessionsMode: return { runner().toggleSessions() }   // #2886
        case .processInspector: return { ProcessInspectorWindow.shared.toggleFromShortcut() }   // #3021
        case .processLab: return { ProcessLabGate.shared.toggleFromShortcut() }   // #3210
        case .calendarTogglePopup: return { CalendarBarController.shared.toggleFromShortcut() }
        default: return nil
        }
    }

    /// Runs `windowHotkey` on this app's panels and windows, each built on first use.
    private func runWindowHotkey(_ action: ShortcutAction) {
        let openSettings: () -> Void = { [weak self] in self?.openSettings() }
        Self.windowHotkey(action, runner: {
            let p = self.runnerPanel ?? RunnerPanel(); self.runnerPanel = p; return p
        }, clipboard: {
            let p = self.clipboardPanel ?? ClipboardPanel(onOpenSettings: openSettings)
            self.clipboardPanel = p; return p
        }, settings: {
            let w = self.settingsWindow ?? SettingsWindow(); self.settingsWindow = w; return w
        })?()
    }

    private func registerHotKeys() {
        hotKeyRegistry.unregisterAll()

        let toggleAutocomplete: () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.setAutocomplete(enabled: !Preferences.autocompleteEnabled) }
        }

        // Every binding goes through hotKeyRegistry with a human label, so a registration conflict can name the
        // offending binding to the user. Every combo is read from the store and
        // skipped when it has no modifier (unset / cleared by the user) so a
        // disabled shortcut never registers a bare key.
        let extensionRegistrations = ExtensionShortcuts.registrations(
            registry: extensions,
            overrides: ShortcutStore.extensionKeybindings(),
            userShortcuts: ShortcutStore.extensionShortcuts())
        // #1177: the chords the person's own bindings hold, so Open Agent Sessions' default stands down on them.
        let held = ShortcutStore.heldChords(
            isAvailable: { $0.isAvailable(registry: extensions) },
            appResolves: { AppControl.resolvedBundleURL($0) != nil },
            extensionCombos: extensionRegistrations.map(\.combo),
            ruleTriggers: ShortcutRulesStore.shared.rules.filter(\.enabled).map(\.trigger),
            extensionRuleChords: ExtensionKeyRules.shared.extensionKeyboardChords)
        // #1189: the built-ins are collected first and registered after the window actions, through
        // ShortcutStore.builtInRegistrations (availability, modifier and stand-down guards), same order as before.
        var builtIns: [(action: ShortcutAction, payload: () -> Void)] = []
        func add(_ action: ShortcutAction, _ handler: @escaping () -> Void) {
            builtIns.append((action, handler))
        }

        // The hotkeys that open a window or panel run `windowHotkey`'s closure for their action,
        // on the next main-queue turn. Registered in this order (the first claim of a combo wins).
        func addWindow(_ action: ShortcutAction) {
            add(action) { [weak self] in DispatchQueue.main.async { self?.runWindowHotkey(action) } }
        }

        // Command runner (universal launcher) on its three rebindable triggers,
        // translate on its own, settings on its own. All rebindable / clearable.
        addWindow(.runner)
        addWindow(.runnerSpace)
        addWindow(.runnerBackslash)
        addWindow(.translate)
        addWindow(.settings)
        addWindow(.clipboard)
        addWindow(.agent)
        add(.toggleAutocomplete, toggleAutocomplete)
        add(.menuBarToggleHidden) { MenuBarManager.shared.toggleHidden() }
        addWindow(.calendarTogglePopup)
        add(.mixerCycleOutput) { AppVolumeMixer.shared.cycleSoundOutput() }
        add(.mixerToggleMicMute) { AudioInputDeviceManager.shared.toggleMicMute() }
        add(.copyScreenText) { ScreenTools.copyScreenText() }
        add(.pickColor) { ScreenTools.pickColor() }
        addWindow(.agentSessions)
        addWindow(.agentIsland)   // #1536: off by default (no combo), so nothing registers until one is recorded
        addWindow(.sessionsMode)  // #2886: off by default too
        addWindow(.processInspector)  // #3021, #3466: only while its extension is on
        addWindow(.processLab)  // #3210: off by default too

        // Built-in window management: snap the frontmost window to a screen edge,
        // maximize, or centre it. Applied via Accessibility to whatever app is
        // frontmost when the shortcut fires.
        let windowActions: [(action: ShortcutAction, op: WindowAction)] = [
            (.windowLeftHalf, .leftHalf),
            (.windowRightHalf, .rightHalf),
            (.windowTopHalf, .topHalf),
            (.windowBottomHalf, .bottomHalf),
            (.windowMaximize, .maximize),
            (.windowCenter, .center),
        ]
        for entry in windowActions {
            let op = entry.op
            add(entry.action) { DispatchQueue.main.async { WindowManager.perform(op) } }
        }
        builtInPayloads = Dictionary(builtIns.map { ($0.action, $0.payload) }, uniquingKeysWith: { first, _ in first })
        let registrations = ShortcutStore.builtInRegistrations(builtIns, isAvailable: { $0.isAvailable(registry: extensions) },
                                                               held: held)
        var builtInResults: [(action: ShortcutAction, isRegistered: Bool)] = []
        for reg in registrations {
            let isRegistered = hotKeyRegistry.register(
                id: reg.action.hotKeyId, combo: reg.combo, label: "\(reg.action.title) (\(reg.combo.label))",
                isDefaultRunner: reg.action == .runner && reg.combo.chord == reg.action.defaultCombo.chord,
                action: reg.payload)
            builtInResults.append((reg.action, isRegistered))
        }
        // #2532: the status menu reads this, so it holds what RegisterEventHotKey accepted, not what was attempted.
        ShortcutStore.registeredBuiltIns = ShortcutStore.registeredActions(builtInResults)

        // User-defined custom shortcuts: each opens the runner pre-seeded with
        // its activation prefix (no need to type "o ", ">", etc.). Ids start at
        // 100 to stay clear of the fixed action ids above.
        //
        // Enumerate the FILTERED list and cap it: the index is the id, so numbering
        // the raw list let a skipped (not-yet-recorded) row still burn an id, and
        // nothing stopped 100 + i from walking into the app-shortcut range at 200 —
        // where the later registrar silently rebinds the user's custom shortcut.
        let customShortcuts = ShortcutStore.customShortcuts()
            // Skip not-yet-recorded combos (no modifier) so we never register a
            // bare key that would swallow ordinary typing.
            .filter { $0.combo.carbonModifiers != 0 }
            .prefix(GlobalHotKey.customMaxRegistered)
        for (i, cs) in customShortcuts.enumerated() {
            let prefix = cs.prefix
            hotKeyRegistry.register(id: GlobalHotKey.customIdBase + UInt32(i), combo: cs.combo,
                                    label: "\(cs.label) (\(cs.combo.label))") { [weak self] in
                DispatchQueue.main.async { self?.openRunner(prefill: prefix) }
            }
        }

        // User-defined app shortcuts: each launches or focuses ONE app directly —
        // no runner, nothing to type (⌘⇧D → DBeaver). Ids start at 200 to stay clear
        // of the fixed (1-16) and custom-shortcut (100+) ids above and the
        // extension-keybinding ids (300+) below; `registrations` enforces that range
        // and skips unset combos / unpicked apps.
        for (id, sc) in AppShortcut.registrations(ShortcutStore.appShortcuts()) {
            let target = sc.target
            // Shortcuts sync across Macs, so a target may name an app this one does
            // not have. Claiming its chord anyway would take the combo away from
            // whatever else wants it and then do nothing on press — worse than not
            // binding it. (Settings still shows the row; only the binding is held back.)
            guard AppControl.resolvedBundleURL(target) != nil else {
                NSLog("prosper: app shortcut '%@' (%@) not registered — no app for '%@' on this Mac",
                      sc.name, sc.combo.label, target)
                continue
            }
            hotKeyRegistry.register(id: id, combo: sc.combo, label: "Launch \(sc.name) (\(sc.combo.label))") {
                // launchOrFocus (not NSRunningApplication.activate) because we
                // fire while Prosper is a background app — see its doc comment.
                DispatchQueue.main.async { AppControl.launchOrFocus(target) }
            }
        }

        // Extension-command hotkeys, in ONE range (300+) with one registrar: the
        // manifest-declared `[[contributes.keybindings]]` of every live extension
        // (with the user's Settings override applied) followed by the shortcuts
        // the user bound to extension actions themselves. Each runs its command
        // through normal dispatch on press — no Lua callback, no resident VM, no
        // visible runner (host API plan §C).
        //
        // Both kinds come from one pure builder so a manifest default and a user
        // binding can never land on the same id, and so a disabled extension drops
        // its hotkeys: the walk is gated on `isLive`, and this whole function
        // re-runs from `extensions.onEnabledChanged`.
        for (i, reg) in extensionRegistrations.enumerated() {
            let commandID = reg.commandID
            let item = reg.item
            // #2619: a panel view's hotkey toggles its panel; every other id runs its command.
            let panel = ExtensionShortcuts.panelTarget(commandID)
            hotKeyRegistry.register(id: GlobalHotKey.extensionIdBase + UInt32(i), combo: reg.combo,
                                    label: reg.label) { [weak self] in
                Task { @MainActor in
                    if let panel {
                        ExtensionPanels.shared.toggle(extensionID: panel.extensionID, viewID: panel.viewID)
                    } else {
                        self?.pressExtensionAction(commandID: commandID, item: item, userAction: true)
                    }
                }
            }
        }

        let spotlightUsesCommandSpace = SpotlightShortcutConflict.spotlightUsesCommandSpace()
        let spotlightConflict = hotKeyRegistry.bindings.contains { binding in
            SpotlightShortcutConflict.shouldPresent(
                isDefaultRunner: binding.isDefaultRunner,
                spotlightUsesCommandSpace: spotlightUsesCommandSpace)
        }
        if spotlightConflict { SpotlightShortcutConflict.presentIfNeeded() }
        reportHotKeyConflicts(hotKeyRegistry.failedLabels)
        ShortcutStore.takenKeys = Dictionary(hotKeyRegistry.bindings.filter(\.handle.isRegistered).map { ($0.combo.chord, $0.label) }, uniquingKeysWith: { first, _ in first })

        // Reserve every successfully-registered native chord so an extension key
        // rule (hammerspoon-compat) on the same chord yields to the dedicated Carbon
        // hotkey instead of swallowing it in the shared tap (e.g. openlid's
        // cmd+alt+ctrl+l). Only registered ones — an unclaimed combo should still
        // let a shim rule handle it.
        let reserved = Set(hotKeyRegistry.registeredChords.map {
            KeyChord(carbonKeyCode: $0.keyCode, carbonModifiers: $0.modifiers)
        })
        ExtensionKeyRules.shared.setReservedChords(reserved)

        // Load the user's native shortcut rules into the shared engine (idempotent;
        // empty by default). Done after reserving chords so a native shortcut never
        // shadows a registered Carbon hotkey.
        ShortcutRulesStore.shared.apply()
    }

    /// Warns the user once when one or more global hotkeys could not be claimed.
    /// The usual cause is another launcher (Raycast owns ⌥Space by default,
    /// Spotlight/Alfred, etc.) already holding the combo — macOS gives the combo
    /// to whoever registered first, so ours silently never fires. We surface the
    /// conflict so the user can rebind in Settings → Shortcuts or free it up in
    /// the other app, instead of staring at a dead shortcut.
    private func reportHotKeyConflicts(_ labels: [String]) {
        guard !labels.isEmpty else { return }
        NSLog("prosper: hotkey conflicts (already claimed by another app): \(labels.joined(separator: ", "))")
        guard Bundle.main.bundleIdentifier != nil else { return } // no UNUserNotification in CLI runs
        let content = UNMutableNotificationContent()
        content.title = "Prosper: shortcut unavailable"
        content.body = labels.count == 1
            ? "\(labels[0]) is already used by another app. Rebind it in Settings → Shortcuts."
            : "These shortcuts are already used by other apps: \(labels.joined(separator: ", ")). Rebind them in Settings → Shortcuts."
        let request = UNNotificationRequest(identifier: "prosper.hotkey.conflict", content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            if granted { center.add(request) }
        }
    }

    /// Opens the command runner from a custom shortcut. The shortcut's activation
    /// prefix is mapped to a locked runner mode (e.g. "o " → openApp, "l " →
    /// translate) so the user lands inside that capability with no prefix to type.
    /// Prefixes without a dedicated mode (":", "base64 ", blank) open the universal
    /// runner pre-seeded with the prefix. #1113: WindowToggle's rule on a runner showing
    /// this prefix (RunnerPanel.toggle(prefix:)).
    private func openRunner(prefill: String) {
        // Window-launching extension commands (manifest `launches_window`) bound to a
        // custom shortcut fire IMMEDIATELY — no visible runner, no typed prefix. The
        // handler opens its own window via host.window.open (→ windowPresenter).
        if Self.openWindowCommand(prefill: prefill, registry: extensions, panel: extensionViewPanel, invoke: { id, pressed in
            Task { @MainActor in
                _ = await self.extensions.invokeAsync(commandID: id, query: prefill, userAction: true)
                self.extensionViewPanel.pressEnded(pressed)
            }
        }) { return }
        let panel = runnerPanel ?? RunnerPanel()
        runnerPanel = panel
        panel.toggle(prefix: prefill)   // #1113: every caller is a hotkey (custom shortcut, bound quickdir)
    }

    /// #1123: openRunner's window-command branch, apart from launch so a row runs it on a fake panel. A prefill
    /// routed to a `launches_window` command follows toggleWindow with the prefill, whole, as its text (#1113:
    /// its own view up: WindowToggle's rule instead); false for any other prefill. Main actor; `invoke` runs
    /// synchronously when the press fires, with the command id and the press's identity, which the caller hands
    /// to ExtensionViewPanel.pressEnded once the invoke has ended.
    static func openWindowCommand(prefill: String, registry: ExtensionRegistry, panel: ExtensionViewPanel,
                                  invoke: (_ commandID: String, _ pressed: ExtensionViewPanel.Identity?) -> Void) -> Bool {
        guard let routed = registry.route(query: prefill), routed.command.launchesWindow else { return false }
        let id = routed.command.id
        let pressed = ExtensionShortcuts.windowIdentity(commandID: id, text: prefill, registry: registry)
        ExtensionShortcuts.toggleWindow(commandID: id, text: prefill, registry: registry, panel: panel) {
            invoke(id, pressed)
        }
        return true
    }

    /// One extension-action press: the hotkey's path, and actions.run's (#1818). #1113/#1123: a window command
    /// whose window holds this press's view toggles it instead. #2619: `userAction` is true for the hotkey (a person
    /// here) and false for actions.run (an agent): only a person's press lets a panel take the keys.
    func pressExtensionAction(commandID: String, item: String, userAction: Bool,
                              done: @escaping @MainActor () -> Void = {}) {
        Self.extensionHotkeyPressed(commandID: commandID, item: item, registry: extensions,
                                    panel: extensionViewPanel) { pressed in
            Task { @MainActor in
                await ExtensionShortcuts.fire(commandID: commandID, item: item, registry: self.extensions,
                                               userAction: userAction)
                self.extensionViewPanel.pressEnded(pressed)
                done()
            }
        }
    }

    /// #1123: an extension hotkey press, apart from registration so a row runs it on a fake panel. Its text is
    /// the query `ExtensionShortcuts.fire` hands the handler for this item. Main actor; `fire` runs synchronously
    /// with the press's identity (nil for a command that opens no window), for ExtensionViewPanel.pressEnded.
    static func extensionHotkeyPressed(commandID: String, item: String, registry: ExtensionRegistry,
                                       panel: ExtensionViewPanel, fire: (_ pressed: ExtensionViewPanel.Identity?) -> Void) {
        let text = ExtensionShortcuts.query(commandID: commandID, item: item, registry: registry)
        let pressed = ExtensionShortcuts.windowIdentity(commandID: commandID, text: text, registry: registry)
        ExtensionShortcuts.toggleWindow(commandID: commandID, text: text, registry: registry, panel: panel) {
            fire(pressed)
        }
    }

    /// #1123: the presenter's view into the panel (host.window.open), apart from launch so a row runs it on a
    /// fake panel. The owner is the extension; the panel matches it against the identity a press left pending.
    /// Called on main (mainSync); `transform` runs on main from the view, `onAction` on the main actor.
    static func presentExtensionView(extID: String, node: ExtensionViewNode, registry: ExtensionRegistry,
                                     panel: ExtensionViewPanel) {
        panel.present(
            owner: extID,
            node: node,
            transform: { fn, input in   // main actor; #1146: the Lua runs on the extension's background lane
                await registry.callExtensionStringAsync(extensionID: extID, function: fn, args: [input]) ?? ""
            },
            onAction: { id, value, form in
                let formJSON = (try? JSONEncoder().encode(form))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                return await registry.callExtensionViewAsync(
                    extensionID: extID, function: id, args: [value ?? "", formJSON])
            })
    }

    private func startAutocompleteIfReady() {
        reconcileKeyTap()
    }

    /// The single CGEvent keystroke tap (owned by AutocompleteEngine) is shared:
    /// inline autocomplete AND extension key rules (hammerspoon-compat hotkeys /
    /// remaps / double-taps) both ride it. Run it when EITHER needs it — so a
    /// trusted key-rule extension works even with inline autocomplete switched off
    /// (the previous coupling left the tap down and silently killed all key rules).
    /// Idempotent: start()/stop() no-op when already in the desired state.
    /// Pure rule for whether the shared CGEvent keystroke tap must run. Four
    /// independent consumers ride it — inline autocomplete, native `ExtensionKeyRules`,
    /// resident `hs.eventtap` callbacks, and snippet auto-expansion — and it runs if
    /// ANY needs it. Extracted + unit-tested precisely because the "every shortcut
    /// dead" bug was a dropped term here (`eventTaps`), which silently kept the tap
    /// down for pure-eventtap configs; the `snippets` term has the same failure mode
    /// (snippets dead whenever inline autocomplete is off).
    /// (`hyper` is the same shape: the Caps-Lock hyper key rides this tap for its
    /// hold/tap edges, and its hidutil remap is only ever installed while the tap is
    /// confirmed up — a remapped Caps Lock with no tap is a dead key.)
    /// (`finderShortcuts` is the same shape again: Finder ⌘X/⌘V rides this tap, and
    /// with the tap down the preference is on but the feature is silently dead —
    /// which is exactly why turning it on has to call `reconcileKeyTap()`.)
    static func needKeyTap(autocomplete: Bool, extRules: Bool, eventTaps: Bool, snippets: Bool,
                           hyper: Bool, finderShortcuts: Bool) -> Bool {
        autocomplete || extRules || eventTaps || snippets || hyper || finderShortcuts
    }

    func reconcileKeyTap() {
        let acEnabled = Preferences.autocompleteEnabled
        let extRules = !ExtensionKeyRules.shared.isEmpty
        // A pure-`hs.eventtap` config (no native key rules) needs the tap too — it is
        // the surface those raw callbacks ride. Without this term the tap stays down
        // when autocomplete is off and the only consumer is a resident eventtap.
        let eventTaps = EventTapHost.shared.isActive
        // Snippet auto-expansion rides the same tap. Without this term the tap stays
        // down when autocomplete is off and snippets are the only consumer.
        let snippets = Preferences.snippetsEnabled && Preferences.snippetsAutoExpand
        let hyper = Preferences.hyperKeyEnabled
        // Finder ⌘X/⌘V and ⌘V-saves-image ride the same tap; either one wants it up.
        let finderShortcuts = Preferences.finderCutPasteEnabled || Preferences.finderPasteImageEnabled
        let needTap = Self.needKeyTap(autocomplete: acEnabled, extRules: extRules, eventTaps: eventTaps,
                                      snippets: snippets, hyper: hyper, finderShortcuts: finderShortcuts)
        let trusted = PermissionsManager.isAccessibilityTrusted()
        NSLog("prosper: reconcileKeyTap autocomplete=%d extRules=%d eventTaps=%d snippets=%d finder=%d needTap=%d axTrusted=%d",
              acEnabled, extRules, eventTaps, snippets, finderShortcuts, needTap, trusted)
        if needTap {
            if trusted { _ = autocomplete.start() }
            else { NSLog("prosper: key tap needed but Accessibility not trusted — tap not started") }
        } else {
            autocomplete.stop()
        }
        // AFTER start/stop, and against the engine's REAL state: the hidutil remap
        // goes in only once the tap that reads it is actually running, and comes out
        // the moment it isn't. Also the crash-recovery path — a leftover ownership
        // marker with the feature off clears the mapping at launch.
        HyperKey.shared.reconcile(tapRunning: autocomplete.isRunning)
    }

    /// #732: the palette activates the app, so `sn` searches the current Text Replacements.
    func applicationDidBecomeActive(_ notification: Notification) {
        TextReplacements.refresh()
    }

    /// The MCP config hot-reload wiring, apart from launch so a test drives it on its own
    /// `MCPConfigStore.fileURL` with a recorder for `apply` (#1144). FileWatcher calls the
    /// closure on the main queue; `apply` runs in a main-actor Task.
    static func makeMCPConfigWatcher(
        apply: @escaping @MainActor @Sendable () -> Void = { AgentController.shared.applyAgentConfigChange() }
    ) -> FileWatcher {
        FileWatcher(url: MCPConfigStore.fileURL) {
            guard let servers = MCPConfigStore.reloadIfChanged() else { return }
            NotificationCenter.default.post(name: .mcpServersReloadedExternally, object: servers)
            Task { @MainActor in apply() }
        }
    }

    /// Same for hooks (`HooksConfigStore.fileURL`).
    static func makeHooksConfigWatcher(
        apply: @escaping @MainActor @Sendable () -> Void = { AgentController.shared.applyAgentConfigChange() }
    ) -> FileWatcher {
        FileWatcher(url: HooksConfigStore.fileURL) {
            guard let hooks = HooksConfigStore.reloadIfChanged() else { return }
            NotificationCenter.default.post(name: .hooksReloadedExternally, object: hooks)
            Task { @MainActor in apply() }
        }
    }

    /// #1108 P3c: Quit (and Restart, and Sparkle's relaunch) waits on unsaved Text Viewer files; a quit that goes on
    /// ends the Text Viewer's terminal edit sessions as their windows' close does (#1109, OQ-118 Q3).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        TextViewerDirty.shared.terminateReply(endSessions: { TextViewerWindows.shared.endEditSessions() }) {
            if !$0 { Self.personQuit = false }   // cancelled: the next end may be an update's
            sender.reply(toApplicationShouldTerminate: $0)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // #523: the phone's card goes offline (waited on up to 1.5 s), unless Sparkle is
        // relaunching into an update (#766).
        LiveStatusPublisher.shared.quit()
        // Before the atexit shortcut below — a hyper remap must never outlive the app.
        HyperKey.shared.clearMapping()
        autocomplete.stop()
        hotKeyRegistry.unregisterAll()
        BunHarness.shared.shutdown()
        // #2039: an unfinished Codex sign-in does not outlive the app (no runtime may be built when the pool is off).
        CodexLogin.Live.terminate()
        // ccpool (#871): the loopback proxy stops with the app (spec 3.2).
        AgentPoolRuntime.shared?.quit()
        // codex app-server and the command it runs: SIGTERM, SIGKILL after 1 s, inline (#361).
        CodexHarness.killLiveGroupsBlocking(grace: 1)
        // #2163: the island's and the window's `dch --ls-json --follow` children, each by its own pid.
        AgentRemoteFollowChild.stopAll()
        // #2632: every extension's resident helper, each by the pid Prosper started: SIGTERM, SIGKILL after 3 s.
        if ExtensionHelperSupervisor.sharedStarted { ExtensionHelperSupervisor.shared.stopAll(.quit) }
        // #2641: a follower Prosper may take the lock at once (it watches this pid's exit too).
        EngineOwnerLock.shared?.close()
        // #3338: macOS's protection notice is put back on the person's own Quit (1.5 s at most), never before an update.
        ProtectionNotice.shared.quit(personQuit: Self.personQuit)
        // Release every extension's native resources (power assertions, pmset lid
        // override) so a "disable sleep" can never outlive the app. The lid off only on
        // the person's own Quit (#2871): any other end is followed by a new Prosper, or
        // leaves the value to the helper's grace.
        LidSleepHelper.releaseLidAtQuit(personQuit: Self.personQuit)
        for record in extensions.records {
            LiveExtensionHostServices.shared.resetResources(extensionID: record.id, keepsLid: !Self.personQuit)
        }
        // #3154: the last batch and the running minute's short stalls (also when recording was switched off a moment ago).
        PerfRecorder.shared.store.flush()
        // llama.cpp's Metal backend aborts in a C++ static destructor when exit()
        // runs while a model is still resident (ggml_metal_device_free →
        // ggml_metal_rsets_free → ggml_abort), so every normal quit filed a SIGABRT
        // crash report. Registering here makes this the LAST atexit handler, which
        // runs FIRST: everything above (and every willTerminate observer, incl.
        // Sparkle's install-on-quit) has already run, so cut exit() short before
        // the static-destructor pass. The kernel reclaims Metal/heap state anyway.
        atexit { _exit(0) }
    }

    /// #2641: takes the session-owner lock (or follows its holder) for this Prosper. A follower promoted later resumes
    /// the owner-only work at once (the master move check runs once). Never under XCTest: no row touches the real lock
    /// or posts a distributed notification.
    private func startEngineOwnerLock() {
        guard NSClassFromString("XCTestCase") == nil, EngineOwnerLock.shared == nil else { return }
        let lock = EngineOwnerLock(bundleID: Bundle.main.bundleIdentifier, version: AppInfo.shortVersion,
                                   channel: DistributedEngineYieldChannel())
        // #2643: the engine has no AppKit; a yield asker's bundle id comes from here (before start: it observes yields).
        lock.bundleIDOf = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        EngineOwnerLock.shared = lock
        lock.start()
        // After start: the first role needs no resume (the island is not built yet; its reload runs the gated work).
        lock.onRoleChange = { role in
            if role == .owner { AgentIslandController.shared.engineOwnerPromoted() }
        }
    }

    // MARK: - Actions

    /// The status menu's: opens or focuses, never closes (the hotkeys go through `windowHotkey`).
    private func toggleRunnerPanel(mode: RunnerMode = .universal, prefill: String? = nil) {
        let panel = runnerPanel ?? RunnerPanel()
        runnerPanel = panel
        panel.toggle(mode: mode, prefill: prefill ?? "", closing: false)
    }

    private func toggleClipboardPanel(closing: Bool = false) {
        let panel = clipboardPanel ?? ClipboardPanel(onOpenSettings: { [weak self] in self?.openSettings() })
        clipboardPanel = panel
        panel.toggle(closing: closing)
    }

    /// Opens or focuses, never closes (the hotkey goes through `windowHotkey`).
    private func openSettings() {
        let window = settingsWindow ?? SettingsWindow()
        settingsWindow = window
        window.show()
    }

    private func setClipboardHistory(enabled: Bool) {
        Preferences.clipboardHistoryEnabled = enabled
        reconcileClipboardMonitor()
    }

    /// The pasteboard poll has two customers: clipboard history, and the
    /// `clipboard.changed` extension event. It runs while either wants it, and
    /// `captureHistory` decides whether a captured clip is also persisted — event-only
    /// mode makes zero `ClipboardStore` writes.
    ///
    /// ponytail: the subscriber set is read at launch and on the history toggle.
    /// Enabling a `clipboard.changed` extension mid-session takes effect on the next
    /// launch; wire a registry change hook here if that ever bites.
    private func reconcileClipboardMonitor() {
        let history = Preferences.clipboardHistoryEnabled
        ClipboardMonitor.shared.captureHistory = history
        if history || extensions.hasSubscribers("clipboard.changed") {
            ClipboardMonitor.shared.start()
        } else {
            ClipboardMonitor.shared.stop()
        }
    }

    /// Whether the window extension is enabled + trusted. Drag-snap is one of its
    /// features, so it only runs while the extension is live.
    private var windowExtLive: Bool {
        extensions.record(id: "com.prosper.window")?.isLive ?? false
    }

    /// Whether the Menu Bar Management extension is enabled + trusted.
    private var menubarExtLive: Bool {
        extensions.record(id: "com.prosper.menubar")?.isLive ?? false
    }

    /// Whether the Calendar extension is enabled + trusted. The menu-bar calendar
    /// (status item + EventKit access) only runs while it is live.
    private var calendarExtLive: Bool {
        extensions.record(id: "com.prosper.calendar")?.isLive ?? false
    }

    /// Whether the Agent Island extension is enabled + trusted (#474).
    private var agentIslandExtLive: Bool {
        extensions.record(id: "com.prosper.agentisland")?.isLive ?? false
    }

    /// Whether the ccpool extension is enabled + trusted (#871). The proxy runs only while it is.
    private var ccpoolExtLive: Bool {
        extensions.record(id: "com.prosper.agentpool")?.isLive ?? false
    }

    /// Whether the Agents map extension is enabled + trusted (#2905).
    private var agentsMapExtLive: Bool {
        extensions.record(id: "com.prosper.agentsmap")?.isLive ?? false
    }

    /// Whether the Cleanup after agents extension is enabled + trusted (#2965).
    private var agentsCleanupExtLive: Bool {
        extensions.record(id: "com.prosper.agentscleanup")?.isLive ?? false
    }

    /// Whether Process Lab is in this Prosper, enabled + trusted (#3210).
    private var processLabExtLive: Bool {
        extensions.record(id: "com.prosper.processlab")?.isLive ?? false
    }

    /// Whether the Process Inspector extension is enabled + trusted (#3021).
    private var processInspectorExtLive: Bool {
        extensions.record(id: "com.prosper.processinspector")?.isLive ?? false
    }

    /// Whether the Mouse extension is enabled + trusted. Every mouse service (scroll
    /// inversion, side-button navigation) creates its CGEvent tap lazily and only
    /// while this is true; flipping it off tears the taps back down.
    private var mouseExtLive: Bool {
        extensions.record(id: "com.prosper.mouse")?.isLive ?? false
    }

    /// Every mouse service owns its own CGEvent tap, created only while the
    /// `com.prosper.mouse` extension is live and that service is switched on.
    /// One line per controller.
    private func reconcileMouse() {
        ScrollInvertController.shared.mouseExtLive = mouseExtLive
        ScrollInvertController.shared.reconcile()
        MouseNavigationController.shared.mouseExtLive = mouseExtLive
        MouseNavigationController.shared.reconcile()
    }

    private func setDragSnap(enabled: Bool) {
        Preferences.dragSnapEnabled = enabled
        // Prompt for Accessibility on enable so the monitors can read/move windows.
        if enabled { _ = PermissionsManager.ensureAccessibilityTrust(prompt: true) }
        DragSnapController.shared.windowExtLive = windowExtLive
        DragSnapController.shared.reconcile()
    }

    private func setAutocomplete(enabled: Bool) {
        Preferences.autocompleteEnabled = enabled
        // Prompt for Accessibility on enable so the tap can actually start.
        if enabled { _ = PermissionsManager.ensureAccessibilityTrust(prompt: true) }
        // Reconcile the shared tap from BOTH inputs (autocomplete pref + extension
        // key rules) — disabling inline autocomplete must NOT tear the tap down
        // while a key-rule extension still needs it.
        reconcileKeyTap()
        // Reconcile after the toggle: load/preload when any LLM consumer is on,
        // unload the multi-GB weights when none remain. Lightweight off-state.
        reconcileModelResidency()
    }

    /// True when a feature needs the local AI model resident *continuously*: only
    /// inline autocomplete, which would otherwise pay a user-visible cold load on
    /// the first keystroke. Model-requiring extensions (e.g. Translate) do NOT keep
    /// it resident — they load it lazily on first use (CommandRouter.runExtension
    /// awaits the load; host.llm callers go through `CoreBridge`, which ensure-loads),
    /// so keeping multi-GB resident just because such an extension is *enabled* is
    /// wasted memory. When false the weights can be freed.
    private func shouldKeepModelResident() -> Bool {
        Preferences.autocompleteEnabled
    }

    /// Reconcile model residency after a toggle. Two independent concerns:
    ///   • Unload: free the multi-GB weights when inline autocomplete is off.
    ///     Model-requiring extensions load lazily on demand, so they don't pin the
    ///     weights — disabling autocomplete frees them even with Translate enabled.
    ///   • Preload: warm the model eagerly ONLY for inline autocomplete, where a
    ///     cold load on the first keystroke is user-visible. Extensions like
    ///     Translate load the model LAZILY on first use (MLXEngine loads on
    ///     demand), so merely enabling Translate must NOT cost 4 GB at idle — the
    ///     lightweight boot is preserved.
    /// Called on autocomplete toggle and on `extensions.onEnabledChanged`.
    private func reconcileModelResidency() {
        if shouldKeepModelResident() {
            // Autocomplete owns residency now — drop any pending idle unload AND any
            // deferred forced unload (a disable→enable toggle during a generation could
            // otherwise free the model the moment that generation finishes).
            ModelIdleUnloader.shared.cancel()
            Task { await MLXEngine.shared.cancelPendingUnload() }
            // Download if missing + warm so the first completion isn't a cold load.
            runModelSetup(force: false)
        } else {
            // requestUnload (not unload) so disabling autocomplete mid-completion defers
            // the free until that generation finishes instead of clearing GPU buffers
            // under an active compute.
            Task { await MLXEngine.shared.requestUnload() }
            // …and the llama.cpp engine, which is the DEFAULT inline/translate path
            // (`LlamaInlineEngine.isEnabled`). Without this, turning autocomplete off
            // freed only the (empty) MLX engine and pinned ~3 GB of GGUF weights + KV
            // for the life of the process. Its actor serializes the free behind any
            // in-flight decode, and `complete`/`generate` re-`ensureLoaded` lazily.
            Task { await LlamaInlineEngine.shared.unload() }
        }
    }

    private func runModelSetup(force: Bool) {
        let setup = modelSetup ?? ModelSetup()
        modelSetup = setup
        setup.runIfNeeded(force: force) { [weak self] ok in
            // Cancelled/failed download with no model on disk → drop to "None" and
            // turn inline completions off (can't complete without weights).
            if !ok, ModelFiles.firstDownloadedModel() == nil {
                self?.dropToNoModel()
            }
        }
    }

    /// Live-switch to the model just chosen in Settings: shows the setup window and
    /// unloads the old model, then downloads-if-needed + loads + warms the new one
    /// (plus its draft/adapter). No app restart. Wired to `onModelChanged`.
    private func switchModel() {
        // Remember the model that was actually active before this switch so we can
        // restore it if the user cancels (or the download fails).
        let previous = ModelFiles.firstDownloadedModel()
        let setup = modelSetup ?? ModelSetup()
        modelSetup = setup
        setup.runSwitch { [weak self] ok in
            guard !ok else { return }
            self?.revertModelSelection(previous: previous)
        }
    }

    /// Revert after a cancelled/failed switch. Prefer the previously-active model;
    /// otherwise the first downloaded model; otherwise "None" (completions off).
    private func revertModelSelection(previous: String?) {
        let fallback = previous ?? ModelFiles.firstDownloadedModel()
        guard let fallback else { dropToNoModel(); return }
        Preferences.coreModel = fallback
        SettingsHooks.shared.revertModelSelection?(fallback)
        // Reload the fallback (already on disk → fast, no UI needed).
        CoreBridge.switchModel(progress: { _ in }, completion: { _ in })
    }

    /// No model available: select "None" in the picker and force inline completions
    /// off — without weights they can't run.
    private func dropToNoModel() {
        Preferences.dropToNoModel()
        showNoModel()
    }

    /// UI/engine side of the no-model drop; the preference writes are Preferences.dropToNoModel.
    private func showNoModel() {
        SettingsHooks.shared.revertModelSelection?(nil)
        setAutocomplete(enabled: false)
    }
}
