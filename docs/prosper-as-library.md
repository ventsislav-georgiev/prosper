# Prosper as a library: a design study (#2637)

Status: design study, 2026-12-15 (ledger #2637). Revised 2026-12-16 (#2680) to the operator's widened scope. No code
changes. Base: 062b549b.

The question: what would it take to expose Prosper's engine as a Swift library, so that a separate macOS app can
link it and run without Prosper.app? The first such app would be Atrium, an external app signed by its author. This
is **an additional option**. The extension API v2 plan ([extension-api-v2.md](extension-api-v2.md)) continues as
planned, and nothing here changes it. v2 is the route for an extension that talks to a running Prosper. The engine is
the route for an app with no Prosper running.

**Scope (operator, 2026-12-16).** ProsperEngine is everything that drives Prosper, without its UI and without the heavy
dependencies (the local-model stacks are the named example). It is not an agents or dch engine. The operator: "we
want prosperengine to contain every bit of prosper code other apps would need and leave atrium a simple shell and
config on top, even all the global shortcuts setup should be in the engine as well etc anything atrium duplicates as
effort, not just agent and dch". And: "if we want more modularity the ProsperEngine could be a composed of several
components lime DCH, AgentPool, Shortcuts, etc, and those as well to be some how optional parts of it". So the engine
is a set of optional **components** over a small shared **kernel** (section 2). What Atrium duplicates today decides
the **order** of the work (section 3), not its scope.

Path prefixes: `P:` is this repo, `PA:` is `app/Sources/ProsperApp/`, `PC:` is `app/Core/Sources/ProsperCore/`, `A:`
is the Atrium repo (read at its current main, outside this repo).

**Short answer.** It can be done. Most of what drives Prosper is Foundation code, but it sits inside the one
`ProsperApp` executable target and reaches UI singletons, `Bundle.main`, fixed Application Support paths and one
shared `UserDefaults` from many places. Steps 1-3 (host context, the pure/UI split, the owner lock) are done, and
step 4 (#2643, the AppKit-free session core in its own target) is under way. After it come about ten component
extractions, ordered by what Atrium duplicates first: the terminal and the dch session transport, then global
shortcuts, then the Account Pool. Each component is its own SwiftPM product and starts only when the host asks for
it. Prosper.app becomes the host that turns all of them on, and keeps only its windows, panels, themes, local models
and updater. Two processes on one Mac need a strict single-owner rule (section 2.5). Without it they would fight over
dch masters, the dch config file, port 8790, the Keychain, global hotkeys and the snippet expander. Section 2.6
sketches how Atrium would ship these components as one Prosper plugin.

**Name clash.** `ProsperCore` is taken. It is the platform-neutral package for the Windows work (#2557,
P:app/Core/Package.swift:4-25), and the app already links it (P:app/Package.swift:71, 146). This doc calls the
proposed engine library **ProsperEngine**. Section 2.1 says how the two relate.

## 1. Inventory

### 1.1 Targets today

`app/Package.swift` declares these targets:

| Target | Kind | What it is | Engine or UI |
| --- | --- | --- | --- |
| `ProsperApp` | executable (P:app/Package.swift:126-169) | everything else: about 420 Swift files, engine and UI mixed | both |
| `ProsperExtensionKit` | library product of the path package app/ExtensionKit (#2667); also a product of the repo-root package (#2761), the same sources by path | the v2 wire types and client, Foundation only | engine, already separate |
| `LuaRuntime`, `CLua` | library targets (:113-125) | the Lua 5.4 VM and its Swift wrapper | engine, already separate |
| `CCPoolKeeperCore`, `CCPoolKeeper` | library and executable (:199-208) | holds the pool proxy's socket across a relaunch | engine, already separate |
| `ProsperHelperProtocol`, `ProsperHelper` | library and root daemon (:172-197) | lid sleep and fan control | app-only (system tier) |
| `StatsCore`, `SMCKit` | library targets (:222-240) | system monitor readers, AppKit-free; also the `ProsperStats` product of the repo-root package (#2688), the same targets by path | engine, already separate (the optional Stats component) |
| `ProsperCore` | local package with a product (P:app/Core/Package.swift:24-26); also a product of the repo-root package (#2741, OQ-258), the same sources by path | launcher logic and settings keys, cross-platform | shared base, already separate |
| `ProsperExtensionBrokerCore`, `ProsperExtensionBroker` | library and executable (:92-101) | the v2 mode (b) XPC broker (#2625) | app-only (it serves a running Prosper) |
| `E2EHost` | executable (:211-219) | test fixture | neither |

`ProsperCore` and `ProsperExtensionKit` are the two SwiftPM **products** today, each in its own path package
(app/Core, app/ExtensionKit, #2667); the kit gets its own repo later. Both are also products of the repo-root package
(#2741, #2761). The kit has two entry points: a native extension that depends on nothing else uses the path package; a
host that depends on the repo root uses the root's `ProsperExtensionKit` product and never adds the path package too
(both declare the same module, and SwiftPM refuses a graph that has it twice).

### 1.2 Engine parts inside ProsperApp

The counts below are files that import AppKit or SwiftUI, out of all files in the folder.

| Folder | Files with AppKit/SwiftUI | Lines |
| --- | --- | --- |
| `SessionBackend/` | 0 / 1 | 551 |
| `Server/` (dch client, remote terminal, chat) | 3 / 15 | 10,000 |
| `AgentIsland/` (session model, poller, actions) | 5 / 8 | 11,065 |
| `AgentWindow/` (X-ray, transcripts, Agents window) | 29 / 46 | 38,302 (X-ray files 14,915) |
| `AgentPool/` | 2 / 28 | 9,246 |
| `Control/` | 4 / 25 | 5,027 |
| `Extensions/` | 15 / 26 | 15,477 |
| `Harness/`, `ManagedConfig/`, `Kit/` | 0 / 4, 0 / 7, 2 / 17 | 1,936; 2,551; 5,015 |

**Preferences.defaults.** There is one store, `Preferences.defaults`. It is `UserDefaults.standard` in the app and an
in-memory store under XCTest (PA:Preferences.swift:253-262). `Preferences.swift` imports AppKit (:3). Engine folders
read it through `Preferences.*` accessors: Control 113 uses, AgentWindow 113, AgentIsland 63, Extensions 42,
Server 27, AgentPool 6, Harness 5, SessionBackend 2.

**Group container.** None. No code calls `containerURL(forSecurityApplicationGroupIdentifier:)`. Prosper is not
sandboxed. Every engine store is a fixed path under `~/Library/Application Support/Prosper/`. Each part's paths
are listed below.

**Entitlements.** Prosper's Developer ID build carries `allow-jit` (MLX), Apple Events, calendars, audio input and
`keychain-access-groups` = `<TEAM>.eu.illegible.prosper` (P:scripts/Prosper.entitlements). There is no App Sandbox.
Of these, the engine needs only the keychain group (the Account Pool) and the lack of a sandbox (it spawns `dch`,
`tailscale`, `gh` and the pool keeper, and binds sockets).

#### dch client, session model and feeds

- **Where.** `SessionBackend` and `BackendInfo`, the backend interface (PA:SessionBackend/SessionBackend.swift:9-80).
  `DchCommand`, the dch argv and binary rules (PA:Server/DchCommand.swift). `AgentSession`, the row model
  (PA:AgentIsland/AgentSession.swift). `AgentIslandPoller`, the poll and `--ls-json --follow` stream
  (PA:AgentIsland/AgentIslandPoller.swift). `SessionFeed`, the poller's timer, the list hop, the overlays and the
  landed list (PA:AgentIsland/SessionFeed.swift). `DchActionRunner` (PA:AgentIsland/AgentIslandActions.swift).
  `DchFollows` (PA:Server/DchCtl.swift:520).
- **AppKit/SwiftUI coupling.** Step 2 (#2642) moved the pure parts out of the UI files: `AgentSession` and the
  poller have Foundation-only files, and `AgentState.color` (SwiftUI) lives with its main reader, as an extension
  in PA:AgentIsland/AgentIslandView.swift:9-20. `DchCommand` has its own file (Foundation and `os`), apart from the
  phone server's `NSImage` pasteboard path in `DchConnection.swift`. `SessionBackend.swift` names no UI type
  (step 2c): `DchListRow` and its siblings are in PA:Server/DchListRow.swift, `AgentIsland.listEnv` in
  PA:AgentIsland/AgentIslandCommands.swift, the version minimums in `DchCommand`, the X-ray gate in
  `XrayTabs.gate(_:shim:)`. The guard row `EngineHostTests.testTheSessionBackendFilesNameNoUIType` reads those
  eight files with comments and strings stripped, and fails on `AppKit`/`SwiftUI` imports or a UI type name.
  The feed is `SessionFeed` (Foundation only); `AgentIslandController`, a `@MainActor` class that also owns the
  notch panel, click monitors and screen observers, starts and stops it in `reload()` and `teardown()` and observes
  it through `SessionFeed.onList`. The `--follow` stream is wired in `SessionFeed.start`.
- **Singletons.** `AgentIslandController.shared`, `DchActionRunner.shared`, `AgentKnownCounts.shared`
  (AgentIslandModel.swift), `DchFollows.shared`, `DchSessionServer.shared` (PA:Server/DchSessionServer.swift:95),
  `DchOwnerCheck.shared` (PA:Server/DchOwnerCheck.swift:89).
- **Paths and resources.** The bundled dch is `Bundle.main.resourceURL/dch` (AgentIslandController.swift:2158-2162;
  DchCommand.swift:49-52). It writes dch's own config file, `~/.config/dch/config` or `$DCH_CONFIG`
  (PA:AgentIsland/DchConfigWriter.swift:1-30). The #2378 master move restarts every local master older than the
  bundled dch onto it (AgentIslandController.swift:2247-2249; AgentIslandActions.swift:614-645).
- **Launch wiring.** AppDelegate sets `extLive`, `onSessions` and `onRowDetails` and calls `reload()`
  (PA:AppDelegate.swift:170-176). It also starts the phone server (:375). On quit it stops every `--follow` child
  (:1281).
- **Separate target.** No.

#### Account Pool, ccpool and the proxy

- **Where.** `PA:AgentPool/` (28 files). The keeper is `CCPoolKeeperCore`, already a target.
- **AppKit/SwiftUI coupling.** Low. Only the pane and the usage view import UI. The runtime uses Combine and
  Foundation (PA:AgentPool/AgentPoolRuntime.swift:1-2). A guard test already keeps pool symbols inside the folder
  (P:app/Tests/ProsperAppTests/AgentPoolGuardTests.swift:84).
- **Singletons.** `AgentPoolRuntime.shared`, built by the first live push (AgentPoolRuntime.swift:283, 293-296).
  The runtime itself takes its directory, secrets, config, vault URL and launcher path as arguments (:322-326), so
  the injection points exist. Only `production()` hard-codes them.
- **Paths, ports and Keychain.** `~/Library/Application Support/Prosper/agentpool` (PA:AgentPool/AgentPoolStore.swift:95-99),
  with `keeper/` below it. Port 8790 (PA:AgentPool/AgentPoolService.swift:83). The keeper is at
  `Contents/MacOS/CCPoolKeeper` (AgentPoolRuntime.swift:319). The launcher is the bundled extension's
  `ccpool/bin/ccpool-launch` (:337-339). Tokens are Keychain items, service `eu.illegible.prosper.ccpool`, in the
  data-protection keychain, readable only under Prosper's team access group (PA:AgentPool/AgentPoolSecrets.swift:85-100).
- **Launch wiring.** `AgentPoolMigration.migrateV1()` then `AgentPoolRuntime.setExtensionLive(...)`
  (AppDelegate.swift:156, 179, 407). `quit()` on terminate (:1277). A Sparkle relaunch observer keeps the port
  (AgentPoolRuntime.swift:327-330).
- **Entitlements.** `keychain-access-groups`.
- **Separate target.** No, except the keeper.

#### X-ray indexing and search

- **Where.** X-ray has no index of its own in Prosper. dch indexes, and Prosper reads `dch --xray <n> --search`,
  `--questions`, `--json` and `--ref` (PA:AgentWindow/XraySearch.swift:3-5; PA:AgentWindow/XrayRequests.swift:5-12).
  No X-ray file uses SQLite.
- **AppKit/SwiftUI coupling.** The value types are Foundation only (`XraySearch.swift:1`, `XrayRefs.swift:1`). The
  warm request client imports AppKit and is `@MainActor` (XrayRequests.swift:1, 28, 36). The open-panel registry
  `XrayPanels` is SwiftUI (PA:AgentWindow/XrayPanel.swift:680-684).
- **Singletons.** `XrayPanels.shared` (XrayPanel.swift:682), `XrayPRRefresh.shared`, `XrayRecaps.shared`,
  `XrayAutoMerge.shared` (:3807).
- **Paths.** None of its own. It runs the bundled dch.
- **Launch wiring.** None. It starts with the Agents window.
- **Separate target.** No.

#### The ctl registry

- **Where.** `ControlRegistry.standard()` registers more than 60 commands (PA:Control/ControlRegistry.swift:128-170).
  `ControlServer` serves them on a 0600 Unix socket (PA:Control/ControlServer.swift:3-20).
- **AppKit/SwiftUI coupling.** The registry and server are Foundation only. The handlers are not: ControlXray,
  ControlSessions and ControlSessionsTalk reach `AgentsWindow`, `XrayPanels`, `AgentIslandController` or `NSApp`
  18, 12 and 6 times. `ControlExtensions` finds the registry through `NSApp.delegate as? AppDelegate`
  (PA:Control/ControlExtensions.swift:11).
- **Singletons.** `ControlServer.shared` (ControlServer.swift:23), `ControlChanges.shared` and
  `ControlNotices.shared` (PA:Control/ControlNotice.swift:56, 529).
- **Paths.** `~/Library/Application Support/Prosper/control.sock` (ControlServer.swift:11-15). A stale socket that
  nothing answers is replaced (:57).
- **Launch wiring.** `ControlServer.startShared()` (AppDelegate.swift:118).
- **Separate target.** Yes, `ProsperControl` (#2646 phase 1, 2.203): the registry's types, the request and reply, the
  server, the CLI client and the depth check, Foundation and the kernel only, with a root product (not in the
  umbrella). The app's ties are ports: the change log (`ControlChangeLog`, which `ControlChanges` conforms to and
  which names the sender through `ControlSessions.sender`), the off switch (the kernel's
  `EngineSettings.agentControlEnabled`) and the socket path (`EngineHost.storageRoot`). `standard()` and every
  handler stay in ProsperApp until #2728 lets each started component register its own.
- **Change helper (#2728, first part).** `ControlChange` and `ControlCommand.change` are ProsperControl's
  (ControlChange.swift), so a host builds its state-changing commands the way Prosper does. `ControlChangeLog` is
  public: `sender(for:)` and `record(command:change:sender:)`; `.change` hands every change to the registry's
  `changeLog` (public) after it ran. A log runs an undo through `ControlChange.runUndo(_:refused:)`; an undo that
  changed nothing calls `ControlChange.undoRefused`, during the run or later (#2876). Prosper's log, `ControlChanges`, keeps the notice, its Undo button and `ctl log`
  in the app; it shows no notice for `web.*`, nor for any change but `notify` while "Show a card for each change" is off (#3353). A command reads `registry.sender` (public to read; only the reply path sets it) to name its caller. The
  refusal while the switch is off is the registry's `offMessage`: "agent control is off" by default, and
  `standard()` sets "agent control is off in Settings", Prosper's text since #1808. `describe` is registered by
  ProsperControl's `registerDescribe`, and `Fixtures/ctl-describe.json` pins `standard().describe` for every later
  move.
- **X-ray reads in the engine (#2756).** An engine answers `xray.chapters`, `xray.tasks`, `xray.memory` and
  `xray.recap` itself: the reply shapers, texts and exit reading are `DCHControl`'s
  (ProsperEngine/Control/DCHControl+XrayReads.swift), and Prosper's `ControlXrayReads` forwards to them, so both
  answer the same bytes. The engine applies the same X-ray gate (dch 1.78.0, recap 1.113.0) to its probed version.
  It reads with one cold `dch --xray` run per call, a remote session included; Prosper reads a remote one through the
  drawer's warm `--requests` runner. The replies are the same, only the latency differs; a warm runner for hosts is
  separate work.
  With `host`, a name `remote.list` gives, these four and `sessions.list`, `get`, `wait`, `screen`, `transcript`,
  `xray.search` and `xray.ref` read another Mac's session (#3287, PA:Control/ControlFar.swift). `host` is an argument
  of its own: `mac:session` in `name` is never split, without `host` only this Mac is read, and with it never this
  Mac. An engine refuses it, through `DCHControlPort.far`'s default: it keeps no list of other Macs. The transcript of
  another Mac's session is made of its X-ray chapters: the first line of each prompt and the last answer to it.
  `sessions.rename`, `stop`, `restart` and `focus` take the same `host` (#3341, PA:Control/ControlFarChange.swift): the
  first three run as that session's row in the sidebar runs them (`AgentRemoteActions.begin`), and an engine refuses them
  through `DCHControlPort.farChange`'s default; `focus` shows the session and never attaches it.
  `sessions.say` takes it too (#3354, PA:Control/ControlFarTalk.swift): one `dch --host H --say` on the island's runner,
  only while that Mac lists the session's agent as waiting and in front; what it does not tell is a refusal, and no
  answer is `{"delivered": "unknown"}`. `sessions.new` with `host` takes a prompt, images, a model and an effort
  (`AgentRemoteStart`), and `sessions.resume` of another Mac's record takes a message, sent by the same say once the
  session is listed as waiting, or a model and an effort without a message (#3669, dch 1.320.0 here and there). A message
  goes to dch on its stdin (`DchSay`), to an older dch here or there as its last argument.
- **Open to hosts (#2740, step 13 done).** What moved: DCH's commands (`sessions.*`, `history.pin/unpin`, `xray.*`,
  ProsperEngine/Control/DCHControl*.swift, #2736-#2738, #2756, #2758) and the pool's (`pool.*`, `ccpool.*`,
  AgentPoolControl*.swift, #2739) are the engine's, and `Engine.registerControlCommands(into:)` is public: a host
  registers Prosper's commands for the components its engine lists, then only its own extras, and serves them with
  `ControlServer`. `ControlRegistry.registerDescribe(_:)` is public so a host's registry answers `describe`. The ports
  (`DCHControlPort`, `AgentPoolControlPort`) and the engine's implementations stay `package`: a host gets them
  through `registerControlCommands` and never writes one (OQ-257). `register(_:)` registers a name once: a second
  command of a name already present is refused (the first stays, the call returns false), so a host that registers
  its own command of an engine name before `registerControlCommands` serves its own. Prosper's `standard()` traps on
  a duplicate in a debug build instead. Prosper still builds its registry with `standard()` over its app ports
  (window opening, the warm X-ray runner, the island hold); `describe` and `Fixtures/ctl-describe.json` are unchanged.
  Still Prosper's, not the engine's: snippets, clipboard, extensions, settings, layouts, actions and info commands.
  Examples/EngineHost serves the engine's commands plus `sample.hello`.

#### The extension host and Lua

- **Where.** `PA:Extensions/` (26 files). The Lua VM is `LuaRuntime` and `CLua`, already targets. `ExtensionHostAPI`
  is Foundation plus LuaRuntime (PA:Extensions/ExtensionHostAPI.swift:1-3). `LiveExtensionHostServices` is the
  live implementation and imports AppKit, ApplicationServices and UserNotifications
  (PA:Extensions/LiveExtensionHostServices.swift:1-10).
- **Singletons.** `LiveExtensionHostServices.shared`, `ExtensionPanels.shared`, `TimerScheduler.shared`,
  `EventTapHost.shared`, `HyperKey.shared`, `ExtensionMenuBar.shared` and seven more. Of all folders it has the most.
- **Paths.** Bundled extensions come from `Bundle.main` (PA:Extensions/ExtensionRegistry.swift:488-490).
- **Launch wiring.** `extensions.discover()` and about ten closures set on `LiveExtensionHostServices.shared`
  (AppDelegate.swift:157, 234-279, 1284-1285).
- **Entitlements.** Apple Events, calendars and Accessibility (TCC, not an entitlement).
- **Separate target.** The VM only.

#### Settings storage

- **Where.** The keys and defaults are in `PC:Settings/SettingsKeys.swift` (`SettingsKeys.Defaults`, :76). The Mac
  store and its accessors are in `PA:Preferences.swift` (AppKit, :3). `main.swift` migrates the legacy domain
  before anything reads it (PA:main.swift:5).
- **Separate target.** The keys already are, in ProsperCore. The store is not.

#### Perf

- **Where.** `Perf` is signposts only and imports only Darwin and `os` (P:app/Sources/ProsperEngineKernel/Perf.swift:1-9,
  moved there by #2643). `PerfRecorder` imports AppKit and MetricKit and counts `NSApp.windows`
  (PA:PerfRecorder.swift:1-4, 234-236). It writes to
  `Application Support/Prosper/perf` (:35-43). Its singleton is `PerfRecorder.shared` (:221).
- **Logging.** The subsystem is hard-coded: 20 loggers use `eu.illegible.prosper`, 21 use `com.prosper.app`, and two
  use other names. `Perf.subsystem` is a constant (Perf.swift:7).
- **Separate target.** No.

### 1.3 The rest of what drives Prosper

The parts above are the agents half. The engine is the whole app minus its UI, so the rest counts too.

#### Terminals (libghostty)

- **Where.** `PA:AgentWindow/AgentTerminal.swift` (2,165 lines). `AgentTerminalSpawn` builds the attach argv
  (:34-90; `attach` :66, `backendAttach` :75). `AgentTerminalInbox` and `AgentTerminalWriter` carry the bytes
  (:134-245). `AgentTerminalController` owns one pane's attach, its phases and the back-pressured drain (:246-1249;
  `drain` :893). `AgentTerminalHostView` is the libghostty surface (:1281-1812). `AgentTerminalHostSlot` swaps a kept
  session's view back in whole, surface and scrollback with it (#1782, :1963-1995). `AgentTerminalLook` and the SwiftUI
  pane, card and find bar are the look (:1833-2165). The pty is `PtyChild`, Darwin and Foundation only, with a pump
  that waits for each chunk to be taken (PA:Server/PtyChild.swift:1-12). X-ray ref marks are an overlay view on the
  grid (PA:AgentWindow/XrayGridMarks.swift:6-14, 35).
- **AppKit/SwiftUI coupling.** High. The controller is `@MainActor` and an `ObservableObject` (:244-246). The host view
  is an `NSView`. Only `PtyChild` and the spawn rules are Foundation.
- **Dependency.** `GhosttyTerminal` from the libghostty-spm fork, an 81 MB artifact (P:app/Package.swift:59-68). Only
  AgentTerminal.swift and XrayGridMarks.swift import it.
- **Separate target.** No.

#### Global shortcuts, event taps and window actions

- **Where.** `GlobalHotKey` registers one chord with Carbon's `RegisterEventHotKey` (PA:GlobalHotKey.swift:13-147,
  the call at :123). The model and its storage are `KeyCombo`, `AppShortcut`, `CustomShortcut`, `ShortcutAction`
  and `ShortcutStore` (PA:Shortcuts.swift:8-904). AppDelegate builds every registration in `registerHotKeys()`
  (PA:AppDelegate.swift:872) and binds each action to a window or to `WindowManager.perform` (:931-942).
  `EventTap` wraps `CGEvent.tapCreate` (PA:EventTap.swift:11, 68). `HyperKey` is a pure state machine (PA:Extensions/HyperKey.swift:24-315)
  and a live class (:316). `WindowManager` moves the frontmost window through Accessibility (PA:WindowManager.swift:43-60).
- **AppKit/SwiftUI coupling.** `GlobalHotKey` imports only Carbon and Foundation (:1-2). `Shortcuts.swift` imports
  AppKit and Carbon for key names (:1-4).
- **Permissions.** A Carbon hotkey needs none. An event tap needs Input Monitoring or Accessibility. Window actions
  need Accessibility.
- **Separate target.** No.

#### Launcher, clipboard and snippets

- **Where.** The logic is already in ProsperCore: the command router steps, calc, units, time, currency, emoji,
  frecency and unified search (PC:Commands/), the clipboard store, capture and crypto (PC:Clipboard/; `ClipboardStore`
  is 858 lines), and the snippet store, matcher and expander (PC:Snippets/). The Mac halves are in the app:
  `CommandRouter` (PA:Commands/CommandRouter.swift, Foundation), `AppIndex`, `FileSearchEngine`, `MenuCommandIndex`
  and `SystemCommands` (PA:Commands/), `ClipboardMonitor` (ProsperClipboard/ClipboardMonitor.swift since #2701, AppKit for
  `NSPasteboard`), and the snippet keyboard and expander services (PA:Snippets/SnippetServices.swift:65-312, AppKit
  and CoreGraphics for key events). ProsperCore names what each OS must supply (PC:PlatformServices.swift:10-64).
- **UI.** The clipboard panel (PA:Clipboard/ClipboardPanel.swift, 1,642 lines), the runner panel
  (PA:RunnerPanel.swift) and the snippet fill-in panel (PA:Snippets/SnippetFillInPanel.swift).
- **Storage.** Clipboard history does not use GRDB. `ClipboardStore` is Foundation only.

#### Ledger, forge and transcript reads

- `ExtensionLedger` reads the kit's ledger for the extension host (PA:Extensions/ExtensionLedger.swift). Since #2684
  and #2729 it reads and watches through the Ledger component (`ProsperLedger`), which #2742 made public.
- `GitHubCLI` runs `gh api graphql` for the auto-merge toggle (PA:Server/GitHubCLI.swift:1-8). PR state comes from
  dch's `meta.prs` (PA:Server/DchListRow.swift). `XrayPRRefresh` refreshes it (PA:AgentWindow/XrayPRRefresh.swift:13,
  `@MainActor`).
- `AgentTranscriptModel` decodes Claude Code transcripts for the versions in the fixtures
  (PA:AgentWindow/AgentTranscriptModel.swift, Foundation and `os`).
- The island's prompt reader finds a numbered selection prompt in `dch --read` and answers it
  (PA:AgentIsland/AgentIslandPrompt.swift:1-12, Foundation only).
- `ProcessRun` runs one bounded child (PA:Extensions/ProcessRun.swift:5-11).

#### Notifications

Prosper posts through `UNUserNotificationCenter` from AppDelegate (PA:AppDelegate.swift:1079-1086), the updater, the
permissions manager and the extension host's `host.notify` (PA:Extensions/LiveExtensionHostServices.swift).

### 1.4 Third-party dependencies: in or out

The rule: a dependency is in only if a component needs it to do its job without a window, and then only that
component's product links it.

| Dependency (P:app/Package.swift) | Used by | Weight | In the engine? |
| --- | --- | --- | --- |
| mlx-swift-lm (:24-31) | MLXEngine, chat, the local agent, LoRA, the VLM path | Metal kernels, `allow-jit`, gigabytes of models at run time | **Out.** The local models are the named heavy dependency. |
| swift-transformers (:35-38) | the Hub download and tokenizers behind MLXEngine | large, with its own transitive packages | **Out**, with MLX. |
| llama (binary target, :103-108) | inline autocomplete only | about 6 MB, plus the models | **Out**, with MLX. |
| GRDB (:41-44) | typing history, autocomplete overrides, the browser search import and the coding-agent chat store (PA:TypingHistoryStore.swift, PA:Autocomplete/AppOverrideStore.swift, PA:BrowserSearchImporter.swift, PA:AgentSessionStore.swift:16-21) | medium, SQLite with an optional SQLCipher hook | **Out.** All four users are autocomplete or local-chat features. Clipboard history does not need it (1.3). A component that later needs SQLite uses the SDK's `SQLite3`, as Atrium's ledger reader does (A:plugins/built-in/AtriumKitLedger/Ledger.swift:3). |
| Sparkle (:48-51) | `AppUpdater`, `LiveStatusPublisher` | small | **Out.** Updating is the host's job. A library must never update the app that links it. |
| TOMLDecoder (:54-57) | extension manifests, hooks and MCP config (PA:Extensions/ExtensionLoader.swift, PA:HooksConfigStore.swift, PA:MCPConfigStore.swift) | small, no transitive dependency | **In**, with the Extensions component only. |
| libghostty-spm (:59-68) | the terminal | 81 MB xcframework | **In**, with the Terminal component only. Atrium already pins the same fork at the same exact version (A:Package.swift, `2.2.2026110702-prosper.2`), so it costs Atrium nothing new. |
| ProsperCore (`Core`, :71), with swift-crypto on Windows and Linux only | launcher, clipboard and snippet logic, settings keys | small, Foundation only | **In.** The kernel builds on it (2.1). |
| ProsperExtensionKit (`ExtensionKit`, :75) | the v2 wire types | small, no dependency | **In**, with the Extensions component. |
| Local targets `CCPoolKeeperCore`, `LuaRuntime`/`CLua`, `StatsCore`/`SMCKit` | the pool keeper, the Lua VM, system stats | small | **In**, each with its component. |
| Local targets `ProsperHelper`(`Protocol`), `ProsperExtensionBroker`(`Core`) | the root daemon, the v2 broker | small, but tied to Prosper's signing and launchd plists | **Out.** They serve Prosper.app. |

**Does a host without Terminal fetch libghostty? (#2697, step 6c.)** Since 6c only `ProsperTerminal` (and ProsperApp,
for its look) depends on the `GhosttyTerminal` product. Answered from SwiftPM's documented behaviour and the manifests,
not by resolving anything new:

- *Package fetch.* SwiftPM resolves dependencies by target (SE-0226, Swift 5.2+, tools version 6.0 here): a package a
  dependency's manifest lists is fetched only when a product the host uses reaches a target that needs it. A host on a
  future product built from the kernel, DCH, Shortcuts or Ledger targets alone never needs libghostty-spm, so it neither
  clones it nor pins it in its Package.resolved, and libghostty-spm's own remote `binaryTarget "libghostty"` (its
  Package.swift:66-70, the 81 MB xcframework zip) is never downloaded.
- *But* the umbrella target `ProsperEngine` depends on `ProsperTerminal` today, so a host on an umbrella product fetches
  and links it. And SwiftPM downloads every remote `binaryTarget` declared in a package it does load, used or not: this
  package (app/) declares `llama` (the b11429 xcframework), so any host that depends on app/ as it is downloads llama
  whatever products it uses. A path (local) dependency is also resolved with all its dependencies by some SwiftPM and
  Xcode versions.
- *Recommendation for step 9 (not done here).* Publish the engine from its own package that declares no binary target
  and no MLX or Sparkle dependency, keep the umbrella's Terminal optional (a separate `ProsperEngine` without Terminal
  plus a Terminal product), and put Terminal in its own package if a host must never resolve libghostty-spm even when it
  depends by path. Then a host without Terminal never fetches the 81 MB.

### 1.5 Atrium against Prosper

Atrium's modules (A:Package.swift; A:ARCHITECTURE.md:1-30), each against the Prosper code that does the same job.
**Engine** means Atrium duplicates Prosper's effort and would link the component instead. **Atrium** means it is
Atrium's own look or model and stays.

| Atrium module (lines) | What it does | Prosper code doing the same job | Where it goes |
| --- | --- | --- | --- |
| AtriumPty (544): `PtyProcess`, `ProcessRun`, `SubprocessTransport` (A:Sources/AtriumPty/PtyProcess.swift:14, ProcessRun.swift:4, SubprocessTransport.swift:25) | a child on a pty, one-shot runs, binary lookup | `PtyChild` (PA:Server/PtyChild.swift:12-248), `ProcessRun` (PA:Extensions/ProcessRun.swift:11), `DchCommand`'s bounded runner (PA:Server/DchCommand.swift) | **Engine**: Terminal (the pty), kernel (`ProcessRun`) |
| AtriumTerminal (596): `TerminalAttachment`, `TerminalPool`, `TerminalDropView` (A:Sources/AtriumTerminal/TerminalAttachment.swift:16-303, TerminalPoolView.swift:12-182) | a libghostty surface fed by a connection; recent attaches kept alive while hidden | `AgentTerminalController`, `AgentTerminalHostView`, kept sessions and `AgentTerminalHostSlot` (PA:AgentWindow/AgentTerminal.swift:246-1249, 1281-1812, 1963-1995) | **Engine**: Terminal. The SwiftUI wrapper that places it stays each app's. |
| AtriumSessionTransport (105): `MultiplexerConnection` | the attach lifecycle (pty, active and passive flips, safe detach) for screen, tmux and plugin clients | `SessionBackend`, `DchBackend`, `DchShimBackend`, `SessionBackends` (PA:SessionBackend/SessionBackend.swift:9-80, 117, 197, 444) | **Engine**: DCH holds the backend interface, Terminal the attach lifecycle |
| AtriumDch and AtriumDchFeed (1,419; A:plugins/built-in/AtriumDch, AtriumDchFeed) | dch argv and checks, the shared `--ls-json --follow` feed, attach, the stream tap, session reads | `DchCommand` (PA:Server/DchCommand.swift), `SessionFeed` and the poller (PA:AgentIsland/SessionFeed.swift, AgentIslandPoller.swift), `DchActionRunner` (PA:AgentIsland/AgentIslandActions.swift), `DchFollows` (PA:Server/DchCtl.swift:520), `AgentTerminalSpawn.attach` (PA:AgentWindow/AgentTerminal.swift:66-90) | **Engine**: DCH. Atrium's provider becomes a thin adapter onto the component's types. |
| AtriumStream (902): prompt recognizers, `PRLinks`, `TerminalScreen`, `TranscriptFiles`, `TranscriptPRs` (A:Sources/AtriumStream; A:ARCHITECTURE.md:193-252) | prompts and PR links from the screen; a VT reducer; files and PRs from a transcript's tail | the island's prompt reader (PA:AgentIsland/AgentIslandPrompt.swift), `AgentTranscriptModel`, dch's `--xray --questions` and `meta.prs` (PA:AgentWindow/XraySearch.swift:3-5) | **Engine**: DCH. Prosper asks dch, Atrium reads the screen; one recognizer set, dch first and the screen as a fallback. |
| AtriumKitLedger (202; A:plugins/built-in/AtriumKitLedger/Ledger.swift:7-202) | read-only ledger questions and a watcher | Moved (#2684, #2729, #2742): the reader, the watch target and the live FSEvents watcher `LiveExtensionLedgerWatcher` are in `ProsperLedger` (LedgerReader.swift, LedgerWatch.swift), and its public API is `Ledger` (Ledger.swift, the `ProsperLedger` product). The app keeps the extension feed's glue, `ExtensionLedger` and `ExtensionLedgerPaths` (PA:Extensions/ExtensionLedger.swift) | **Engine**: Ledger (done) |
| AtriumForge (968; A:plugins/built-in/AtriumForge) | gh and glab PR lists and details | `GitHubCLI` (PA:Server/GitHubCLI.swift), `XrayPRRefresh`, dch's `meta.prs` | **Engine**: DCH (PR reads). glab is new to Prosper. |
| AtriumSessions (1,289): local shells, GNU screen, tmux, the archive (A:plugins/built-in/AtriumSessions; A:ARCHITECTURE.md:1492-1566) | session sources besides dch | none for screen and tmux; the Terminal's pty is close to a local shell | **Engine, later**: each becomes a `SessionBackend`. Atrium chooses which to enable. |
| Atrium app: `GlobalShortcut`, `KeyChordEvent` (A:Sources/Atrium/GlobalShortcut.swift:8-86, the call at :77) | one global chord through `RegisterEventHotKey`, layout-aware key names | `GlobalHotKey` (PA:GlobalHotKey.swift:13-147), `KeyCombo` and `ShortcutStore` (PA:Shortcuts.swift:8-904) | **Engine**: Shortcuts |
| AtriumProsper and AtriumProsperSessions (1,810; A:Sources/AtriumProsper/ProsperLink.swift:54) | sessions from a running Prosper over v2 mode (b) | the v2 kit (P:app/ExtensionKit) | **Atrium**: the v2 route, unchanged |
| Atrium app: `Config`, `ConfigFile`, `Profiles`, `SmartDefaults`, `SettingsView` (A:Sources/Atrium) | `atrium.json`, profiles, the settings window | `Preferences`, `EngineSettings` (PA:Preferences.swift, PA:EngineSettings.swift) | **Atrium**: this is the "simple shell and config". The store under it can be the kernel's. |
| Atrium app: plugin browser, catalog, installer, publisher | Atrium's plugin catalog | the Marketplace (PA:MarketplaceWindow.swift, PA:Extensions/MarketClient.swift) | **Atrium**: its plugin model |
| AtriumPluginHost, AtriumPluginRuntime, AtriumContracts (2,060) | JSON-lines external plugins, the in-process broker | the extension host and Lua (PA:Extensions/) | **Atrium**: a different plugin model |
| AtriumDomain (2,740) | topics, questions, PRs, the `Provider` protocol, `DomainStore` | `AgentSession` and the 2.2 value types | **Atrium**: its domain; it maps engine types into it |
| AtriumBoard (4,639), AtriumViews (3,895), AtriumUI (3,667), AtriumGallery (759) | board layout, roles, animation, the quake reveal, style tokens, components | the Agents window, X-ray drawers, the island, themes | **Atrium**: its look |
| AtriumMarkdown (236) | swift-markdown into the board's text blocks | `XrayRichText` (PA:AgentWindow/XrayRichText.swift, SwiftUI) | **Atrium**: rendering is look |

About 3,900 Atrium lines (Pty, Terminal, SessionTransport, Dch, DchFeed, Stream, KitLedger and the shortcut) do jobs
Prosper's code already does, about 4,900 with the forge reads. That is the effort the engine removes. What is left
in Atrium is its domain, its board and views, its plugin model and its config: a shell on top.

### 1.6 What Prosper has that Atrium has no module for yet

- **The Account Pool and CCPoolKeeper** (PA:AgentPool/, 9,259 lines; `CCPoolKeeperCore`). Nothing in Atrium routes
  accounts.
- **X-ray search and refs** (PA:AgentWindow/XraySearch.swift, XrayRequests.swift).
- **Transcript decoding** pinned to tested Claude Code versions (`AgentTranscriptModel`).
- **Prompt answering and Always allow**, with the dch config writer (PA:AgentIsland/AgentIslandPrompt.swift,
  DchConfigWriter.swift). Owner-only (2.5).
- **The owner lock and the #2378 master move** (P:app/Sources/ProsperEngineKernel/EngineOwnerLock.swift:112).
- **Many global shortcuts** with a recorder, per-action storage and conflict checks. Atrium registers one chord.
- **Window actions** through Accessibility (`WindowManager`).
- **Notifications.** Atrium posts none.
- **The launcher, clipboard history and snippets** (ProsperCore plus the Mac services).
- **The ctl socket** (PA:Control/).

## 2. Shape

### 2.1 Components, the kernel and ProsperCore

ProsperEngine is a set of **components** over one small **kernel**. Each component is optional. It would live in its
own package beside `app/Core`, so an outside app resolves none of MLX, swift-transformers, llama, GRDB or Sparkle
(1.4), as ProsperCore already does (P:app/Core/Package.swift:9-12).

**The kernel** (`ProsperEngineKernel`) is what every component needs and nothing more:

- the host context, `EngineHost` and `ToolLocator` (today P:app/Sources/ProsperEngineKernel/EngineHost.swift:17-117, step 1);
- settings storage: reads and writes by `SettingsKeys` name on `host.defaults`, without `Preferences.swift`'s AppKit
  accessors (PA:Preferences.swift:3);
- logging (`EngineLog`), `Perf` signposts (P:app/Sources/ProsperEngineKernel/Perf.swift) and the owner lock
  (P:app/Sources/ProsperEngineKernel/EngineOwnerLock.swift:112);
- the ports components meet at, so they need not link each other: `SessionBackend`, `BackendSpawn`, `BackendInfo`,
  `BackendScreen` (today PA:SessionBackend/SessionBackend.swift:9-80) and a `Notifier` the host implements;
- `ProcessRun`, the bounded one-shot child (PA:Extensions/ProcessRun.swift:11).

It is Foundation, Darwin and `os` only, with no AppKit.

**The components.** Order and sizes are in section 3.

| Component (product) | Contains | Depends on, besides the kernel | AppKit? | Prosper.app keeps |
| --- | --- | --- | --- | --- |
| **DCH** (`ProsperDCH`) | `DchBackend`, `DchCommand`, the session model and `SessionFeed`, `DchActionRunner`, `DchFollows`, X-ray reads (search, questions, refs), transcript decoding, the prompt reader and answerer, `DchConfigWriter`, the #2378 master move, PR reads (`GitHubCLI`) | none | no | the island, the Agents window, X-ray drawers, the phone server on port 8771 and its Tailscale check |
| **Terminal** (`ProsperTerminal`) | `PtyChild`, the attach spawn, inbox and writer, the controller's attach, drain and kept-session logic, the libghostty host view and slot, find, screen reads; it attaches any `SessionBackend` | GhosttyTerminal | yes | `AgentTerminalLook` (theme colours and fonts), the SwiftUI pane, card and find bar, X-ray grid marks |
| **Shortcuts** (`ProsperShortcuts`) | `GlobalHotKey`, the `KeyCombo` and `ShortcutStore` model, a registration manager lifted out of `AppDelegate.registerHotKeys()` (the host binds each action to a closure), `EventTap`, `HyperKey`, `WindowManager`'s window actions | Carbon, ApplicationServices | yes (key names) | the recorder and the Shortcuts pane, which action opens which window |
| **AgentPool** (`ProsperAgentPool`) | `PA:AgentPool/` minus the pane and the usage view, the keeper link, `CCPoolKeeperCore` and the `CCPoolKeeper` executable, `PoolConfig` | **DCH** (it adds its routing env to new sessions through DCH's env contributors, today `AgentIslandController.sessionEnvContributors`, PA:AgentPool/AgentPoolSessionEnv.swift:5-8), Security, Network | no | the pane, the usage view |
| **Launcher** (`ProsperLauncher`) | the Mac services behind ProsperCore's router: `AppIndex`, `FileSearchEngine`, `MenuCommandIndex`, `SystemCommands`, `Quickdirs`, `FileActions` (moved, #2686). `CommandRouter` stays in the app until step 14 gives it a registry port: it reaches the extension registry, the extension view types, the local models and the app's preferences | ApplicationServices (menu commands) | yes (`NSWorkspace`) | the runner panel, `CommandRouter` (until step 14) |
| **Clipboard** (`ProsperClipboard`) | `ClipboardMonitor`, the Mac key source and services for ProsperCore's `ClipboardStore`, `Pasteboard`, with `ClipboardAccess` and `ScreenGate` (moved, #2701). `DatabaseKey` stays in the app (the typing history, the agent sessions and licensing read it): the device file's key reaches the target through `ClipboardCrypto.deviceFileKey`, set at launch, so `EngineComponent.clipboard` stays unavailable | none | yes (`NSPasteboard`) | the clipboard panel, `DatabaseKey` |
| **Snippets** (`ProsperSnippets`) | the Mac snippet keyboard, library and expander, rich snippets and the phone snippet store (moved, #2702). What they read from the app (the snippet settings, the extension registry, the tap's after-key queue, the fill-in panel) goes through `MacSnippetHost`, set at launch by `SnippetsSeams.install()`, so `EngineComponent.snippets` stays unavailable. `E2EConfig` went to the kernel and `SecureInput` to Shortcuts (#2702), as the app reads both too | **Shortcuts** (it shares the event tap, SnippetServices.swift:8) | yes | the fill-in panel, the Snippets pane |
| **Ledger** (`ProsperLedger`) | the read-only ledger reader, the watch target and the live FSEvents watcher (moved from `ExtensionLedger`, #2684 and #2729), and the public `Ledger` API (#2742) | SQLite3 from the SDK | no | the extension feed's glue (`ExtensionLedger`, `ExtensionLedgerPaths`) |
| **Control** (`ProsperControl`) | `ControlJSON`, `ControlCommand`, `ControlRegistry` and `ControlServer` as a framework; each listed component's commands are the engine's (DCH's sessions.*, history.* and xray.*, the pool's pool.* and ccpool.*), which a host registers with `Engine.registerControlCommands(into:)` (#2740) | none | no | the commands that reach windows (`ControlXray`, `ControlSessions` window parts), the app's ports, and the commands of components not yet in the engine (snippets, clipboard, extensions, settings) |
| **Extensions** (`ProsperExtensions`; the Mac services `ProsperExtensionsMac`; #2761: both root products, not in the umbrella) | the extension host without panels and views: registry, loader, manifests, grants, audit, feeds, timers, the Lua tier | LuaRuntime, TOMLDecoder, ProsperExtensionKit; it reaches DCH, Terminal, Shortcuts and Clipboard only through kernel ports, when they are started (ProsperExtensionsMac links the umbrella) | partly | panels, views, settings panes, the Marketplace window, menu bar items |
| **Web block** (`ProsperWebBlock`, #2793; a root product, not in the umbrella) | web pages in guarded views, by id (`WebBlocks`): which addresses open, the content rules, the page script and the refusals around a page, opening and closing. `open(id, url, strict: true)` (#2825) opens the page with WebKit's lockdown on: WebRTC is really gone, the page is slower and loses features such as IndexedDB, WebAssembly and PDF; the open fails if a check finds that this macOS does not keep that promise. It starts and owns the proxy its pages go through (#2832); the host never sees it. When the proxy dies every open block ends as a crashed one, and the next open starts a new proxy. The next open of a crashed block builds a new view, so a host takes it from `view(for:)` each time. A block that ends takes the process of its page with it, and an open on a page that gives no sign of life for 5 s ends that process and goes on in the same view, with its sign-ins (#2846); both use a call of WebKit that is not public, so an app for the App Store must not ship this product as it is; on a macOS without the call a page that hangs runs until the app quits and such an open builds a new view. `WebBlockCommands` (#2821) adds `web.open`, `web.reload` (#2958), `web.snapshot`, `web.click`, `web.type`, `web.choose` (#2955), `web.wait` (#2795), `web.console` (#2968), `web.point`, `web.close` and `web.list` to a `ControlRegistry`, all refused while agent control is off. A session can have several blocks (#2835), one for each of its parallel workers: `web.open` answers with the id of a new block, every other command but `web.list` needs that id, and another session's block is `gone` like one that never was. The app has 12 at once, so a session must close what it no longer needs, and the host closes (`WebBlocks.close`) any pane the person closed, one whose page did not load too. When all 12 are open, a new block takes the place of the oldest one whose session has ended (#2850): the host says so with `hasEnded(session:)`, false when it does not know. The engine knows a session by its name only, so a host whose sessions can share a name closes the old one's blocks before it passes on a command of the new one. The host says through `WebBlockHost` where a block is shown and which sessions live; the person's strict switch on a pane is `setStrict(_:for:)`, read back with `opensStrict(_:)`, and the session's new blocks follow it. When the person clicks or types on a page an agent may use, or pastes or drops something into it, the page is theirs (#2950): every command on it answers `busy`, reads too, until the host calls `giveBack(_:as:)`; no time, new command or new session of that name ends it. `taking(of:)` tells the host, which asks when it draws; a host without a way to give back leaves the agent outside for good. Scrolling, a selection made by dragging and the Command keys the page does not use take nothing. An agent shows the person an element with `web.point` (#2840); the host draws it over the page. `pointing(of:)` gives the note, the agent's words in plain text, and a number that is new each time; the host asks when it draws, as for `taking(of:)`, and no page is asked. `pointingPlace(of:)` asks the page where the element is now, in the view's coordinates and cut to the view; it is nil while nothing of it can be seen, after a second without an answer too, and it never scrolls. `endPointing(_:_:)` is for the person who dismisses it, with the number so that a late click does not end a newer one. By itself it ends with the document, the page's process, the block, its sharing, and once `pointingPlace(of:)` finds the element gone; not when the person takes the page. A click or key that would end on a list, a date, a colour or a file field is refused, also behind a label, in a closed shadow root or in a frame that cannot be read. What a page opens itself in answer to an agent's click or key (a date or colour picker, suggestions) does not reach the screen either (#2844): for 11 s and as long as the page is busy after that, or until the person's first click or key on the page, the web view's `window` is a stand-in, so a host never compares that. Limits on macOS 15 to 26, where a closed shadow root cannot be seen: a click on an element whose closed root holds a list goes through; so does a key when the host of that root has a tabindex or is `body`; and a key for a text field in a closed root is refused. The proxy has 256 tunnels at once (#2845): a request over that waits up to 15 seconds for a free one, and a tunnel that was silent for 3 seconds gives its place up while others wait, so pages that open together keep their parts; after the 15 seconds the part is missing. Parts are also missing when more than 128 new connections reach the proxy in the same instant: that is the queue of macOS | Control, WebKit, Network | yes | Prosper has the pane and the commands, off by default (#2791); for its users: [browser-pane.md](browser-pane.md). The sample host (`Examples/EngineHost`) opens a page with `--web <address>`. |
| **Stats** (`ProsperStats`, #2688) | `StatsCore` and `SMCKit` (already targets; the product is the two of them, outside the umbrella, no `EngineComponent` case yet) | IOKit | no | the System Stats panes |

There is no X-ray product. X-ray is a dch client, not an index (1.2), so its reads are part of DCH. Notifications
are not a component: the kernel's `Notifier` port is implemented by the host, because a notification is shown under
the host app's name and permission.

**Dependency graph.** Arrows point at what a box depends on. Components depend on each other only where shown.

```
ProsperEngine (umbrella) ──► every component below

AgentPool ──► DCH ───────┐
Terminal ────────────────┤
Snippets ──► Shortcuts ──┤
Launcher ────────────────┤
Clipboard ───────────────┤
Ledger ──────────────────┼──► Kernel ──► ProsperCore (platform-neutral; Windows links it too)
Control ─────────────────┤
Extensions ──────────────┤
Stats ───────────────────┘
(AgentPool and Snippets also point at the kernel directly)
```

In words: every component depends on the kernel, and the kernel on ProsperCore. AgentPool also depends on DCH.
Snippets also depends on Shortcuts. Terminal attaches DCH sessions through the kernel's `SessionBackend` port, so it
never links DCH. Extensions reaches other components through kernel ports, so it links none of them.

**Optional at build time.** One SwiftPM library product per component, plus the kernel's, plus an umbrella
`ProsperEngine` product that brings in all of them. A host links only the products it uses. A component's
third-party dependency is a dependency of its target only, so a host without Terminal links no libghostty. One
thing to check in step 5: SwiftPM may still download a binary artifact for a package it resolves even when no linked
product uses it. If it does, Terminal moves to its own package so that a host without it never fetches the 81 MB.

**Optional at run time.** The host lists what it wants in the host context, and only those start:

```swift
var host = EngineHost(storageRoot: root, defaults: suite, log: log, tools: tools)
let engine = Engine(host: host, components: [.dch, .terminal, .shortcuts])
try await engine.start()   // AgentPool, Clipboard, Snippets, ... never start
```

A component that is linked but not listed builds nothing: no timer, no socket, no event tap, no hotkey, no child
process. A listed component whose dependency is missing (AgentPool without DCH) fails `start()` with a typed error
naming it.

**Hosts.** Prosper.app is the host that enables all of them, with Prosper's own paths, defaults suite and bundled
tools. Atrium is the example of a host that picks a subset: DCH, Terminal and Shortcuts first, then AgentPool and
Ledger (section 3). It keeps its domain, board, views, plugin model and `atrium.json` on top.

**How ProsperEngine relates to ProsperCore.** Three options:

- **Builds on it (recommended).** ProsperCore stays the platform-neutral, Foundation-only base that the Windows build
  also links (#2557). The kernel depends on it for `SettingsKeys` and the `PlatformServices` protocols
  (PC:PlatformServices.swift:10-64). The Mac components are the Mac implementations of those protocols: Launcher,
  Clipboard and Snippets supply what `LauncherPreferences`, `SnippetKeyboard` and `ClipboardStore`'s closures ask
  for. Nothing moves out of ProsperCore, and the Windows build is untouched.
- **Absorbs it.** One package for both. The Windows build would then resolve the Mac components' dependencies
  (libghostty, Carbon), or every file would need `#if os(macOS)`. That undoes #2557.
- **Sits beside it.** The engine would not depend on ProsperCore. It would then duplicate the settings keys and the
  launcher, clipboard and snippet logic, which is the duplication this plan removes.

### 2.2 Public API (minimal, by type)

Kernel:

- `EngineHost` (struct): what the host app supplies. See 2.4.
- `Engine` (actor): `init(host:components:)`, `start() async throws`, `stop() async`, `role: EngineRole?` (nil until
  the host's owner lock has started), `setPaused(_:)`, and a typed accessor per started component, nil when that
  component was not started. DCH's is `engine.sessionFeed` (a `SessionFeed`, #2704); the others come with their
  phases. One engine a host builds runs per process at a time: its seams are process-wide (QA q1761 n2), so a second
  one's `start()` throws `anotherEngineRunning` until the first has stopped. For a host whose set changes while it runs (2.6), it also has `start(_ component:) async
  throws` and `stop(_ component:) async` (stopping a component first stops the components that depend on it),
  `componentStates` (each listed component with `running`, `off`, `unavailable` or `deferred` and a reason), and
  `onRoleChange`.
- `EngineError` (enum): `missingDependency(_:needs:)`, `notGranted(_:reason:)`, `notStarted(_:)`,
  `unavailable(_:reason:)`. A host shows its description as one line.
- `EngineComponent` (enum): `.dch`, `.terminal`, `.shortcuts`, `.agentPool`, `.launcher`, `.clipboard`, `.snippets`,
  `.ledger`, `.control`, `.extensions`, `.stats`.
- `EngineRole` (enum): `.owner` or `.follower(ownerPID:)`. See 2.5. (This study called it `OwnerRole`; the shipped
  name is `EngineRole`.)
- `SessionBackend`, `BackendInfo`, `BackendSpawn`, `BackendScreen`: the types that exist today
  (SessionBackend.swift:9-80), made public. Shipped so far (#2707): `BackendSpawn` (`path`, `args`, `env`), what
  `SessionActions.attach` gives a host; the others stay `package` until a public signature needs them.
- `EngineHost` (struct): `init(storageRoot:tools:defaults:log:)` (defaults: the process's standard store and
  Prosper's subsystems), and `ToolLocator` (struct): `init(dch:poolKeeper:poolLauncher:)`. `poolKeeper` is optional
  (#2708): a DCH-only host names none, and `.agentPool` then refuses to start (`unavailable`).
- `EngineLog` (protocol): `logger(category:) -> os.Logger`. The engine names a category, the host picks the subsystem.
  (This study sketched `note(category:message:)` and `error(category:message:)`; the shipped shape hands out loggers.)
- `Notifier` (protocol): `post(title:body:id:)`. The host implements it.
- `ProcessIdentity` (protocol): `bundleID(of:)`, the owner lock's yield check (2.6). The host implements it.
- `GrantChecker` (protocol): `allows(_ component:) -> EngineGrant`, what a host lets this run start (2.6). Without one,
  every listed component is allowed.
- `PermissionState` (enum): `.granted`, `.denied`, `.notAsked`, for the TCC checks in 2.4.
- Not in code yet (#2704): `Notifier`, `ProcessIdentity`, `GrantChecker` and `PermissionState`, and on `Engine`
  `setPaused(_:)`, `start(_:)`, `stop(_:)`, `componentStates` and `onRoleChange`.

DCH:

- `SessionRow` (struct, Sendable): today's `AgentSession` minus UI fields. It uses the same strip rule as the v2
  feed: no `transcript_path` and no `*_session_id`.
- `SessionFeed`: `rows: AsyncStream<[SessionRow]>` and `current: [SessionRow]`. A host's feed (#2708) lists the
  sessions of dch's default socket dir through the host's own dch (`ToolLocator.dch`), mapped by the library from
  dch's `--ls-json` rows (name, dir, alias, state, activity, agents, cwd, harness, agent, group, the questions count a
  row carries, the master's version). Prosper-only, never in a host's rows: the model and effort, the transcript
  mapping (path, session id, foreground, pty size), the known-count carry, the extension feeds' rows and the Text
  Viewer edit-session rule.
- `SessionActions` (#2707, `engine.sessionActions`, nil until DCH started): `start(name:cwd:harness:group:) -> Bool`
  (`dch --spawn NAME [--group G] -- HARNESS` in the feed's socket dir, the new session's env built as Prosper's: the
  Claude Code identity stripped, then the env contributors), `stop(session:) -> Bool?` (`dch -k`; the shipped
  shape takes the `SessionRow`, so a session is named by its name and socket dir), and
  `attach(session:mode:) -> BackendSpawn` (`.attach`, or `.scrollback(lines:)`) for a terminal the host renders itself.
  Synchronous, bounded dch calls: call them off main. Starting and stopping only the sessions the host started,
  unless the user acts (2.5), is the host's policy. `answer(session:qid:text:) -> Bool` (#2709: an X-ray question's
  answer, `dch --xray NAME --answer QID - --json` with the trimmed text on stdin) makes the Questions tab's checks (the
  qid's shape, the text: not empty, at most 4000 bytes, no hidden character) and refuses below dch 1.189.0. It passes no
  `--notify` (whom dch tells is the app's choice), so the asker reads the ledger on its next heartbeat.
- `XrayReader` (#2709, `engine.xrayReader`): `refs(session:) -> [XrayRef]?` (`text`, `kind`, `title`, `count`, in
  dch's order; a file ref, a path, is left out) and `search(session:text:scope:) -> XraySearchResult?` (`.session` or
  `.project`; hits with `who`, `tool`, `at`, `snippet`, and for `.project` the other sessions' groups by name). One
  cold `dch --xray` read per call (dch 1.78.0; search 1.84.0, `.project` 1.110.0). `questions(session:) -> [XrayQuestion]?`
  (#2712, 2.203; dch 1.171.0): the open questions, active then pending, each with `id` (the qid `SessionActions.answer`
  takes), `text`, `options` and `recommended`; a read dch cut short (partial) returns the rows read so far, with no signal that it was cut.
- `TranscriptReader` (#2709, `engine.transcriptReader`): `prs(session:) -> [SessionPR]?`, labels and URLs only, from
  the PR record dch keeps on the session's `--ls-json` row (nil when it keeps none). `entries(session:tail:) -> [TranscriptEntry]?`
  (#2726, 2.203): the last `tail` (1...200) main-thread entries of the session's Claude Code transcript, each with `at`
  (its byte offset, the order), `kind`, `text` and `error`, as ctl `sessions.transcript` reads them; nil when unknown
  (not a Claude Code session, no transcript). The transcript path and session id never reach a host; an entry's
  text can name the files the conversation worked on (`edit`, `read`, `search`), as the ctl's does.
- `PromptReader` (#2707, `engine.promptReader`): `pending(session:) -> SessionPrompt?` (`question`, the option labels
  `options`, an `id` that changes when the dialog does, the countdown aside) and `answer(_:option:) -> Bool` (`option`
  1 is the first label), which re-reads and types the option's key only when the dialog is unchanged, its caret is on
  no typed-text row and dch says blocked, as the island does today (AgentIslandPrompt.swift:1-12); like the island's
  card it never answers a preview form, a plan approval (any of its rows, "No" ones included; #2710), "Chat about
  this", or (unless it is a "No" option) a mode change or a prompt
  with hidden characters or its head off screen. Owner only for automatic answers (2.5): the host checks
  `engine.role`, the reader does not.
- `SessionEnvContributor`: AgentPool registers one. Shipped as a function type, `@Sendable (argv, env) -> env`, not
  the protocol `env(forNew:) -> EnvDelta` this study sketched (#2704).

Terminal:

- `TerminalView` (an `NSView`, #2705): `init(look: TerminalLook)` or `init(lookProvider:)`, `attach(_ spawn:
  BackendSpawn)` (the spawn as `SessionActions.attach` returns it, run unchanged on the view's own pty), `detach()`,
  `screenText() -> String`, `onExit` (nil: the session ended, else the reason), `onTitle`, `fontSize` (points). It owns
  the libghostty surface, the pty and the back-pressured drain (Prosper's `AgentTerminalCore`, one attach at a time);
  the client starts once the view is in a window. Not shipped: the `mode: .active|.passive` argument (a passive client
  is flipped through the session's backend with its key and the client's pid, and a `BackendSpawn` carries neither),
  `find(_:)` (Prosper's find lives in the app's pane controller with its counts). Dropping a view detaches it (a deinit
  that hops to the main actor, QA q1793); `detach()` still ends the client at once.
- `TerminalLook` (struct, #2705): `background`, `foreground`, `palette`, `colourSpace`, `lines` (config lines that
  replace the colours), `fontFamily`, `cursorStyle`, all optional, and a public init. No size (the view's `fontSize`)
  and no scrollback budget (libghostty's default). The host maps its own theme into it, through a
  `TerminalLookProvider` (protocol: `look`, `onChange`) when the theme can change while views are open; a view follows
  it with `follow(_:)` or `init(lookProvider:)`, keeping any `onChange` set before. Each `follow` adds one link to
  `onChange` that stays (a no-op) after its view is gone: follow a provider from long-lived views.
- `TerminalKeep` (class, #2705): `init(limit:)`, `keep(_ view:, for key:)`, `take(_ key:)`, `keys`, `removeAll()`. It
  keeps up to `limit` whole `TerminalView`s alive by the host's session key while hidden (Atrium's `TerminalPool`), the
  most recent kept and the oldest detached past the limit; one view per key. Each kept view keeps its own client, so
  showing it again needs no new client and no replay. Prosper's own kept sessions (one cap across a window's panes,
  dch's passive flip) stay inside its pane core.

Shortcuts:

- `KeyCombo` (struct, Codable, #2706): `keyCode`, `carbonModifiers`, `display` (the name its builder gave it, as
  Prosper stores it: the recorder writes the current layout's glyphs) and the init. The rest of the model (labels,
  manifest parsing, `ShortcutAction`, the store) stays the app's.
- `Shortcuts` (class, main actor, #2706): `init()`, `register(_ combo:, id:, action: @escaping () -> Void) ->
  Registration`, `unregister(_:)`, `conflicts(for:) -> [ShortcutID]`, a thin wrapper over `ShortcutRegistry` and
  `GlobalHotKey`. Carbon hotkeys: no permission prompt. `ShortcutID` wraps the host's string; `Registration` carries
  `id`, `combo` and `isRegistered`. `conflicts(for:)` lists the ids on that chord the system refused (another app or
  an earlier claim holds it). Host ids start at 65536, apart from Prosper's own ranges.
- `KeyTap` (class, main actor, #2706): `init(mode: .listenOnly | .filtering, handler:)` over a session tap on key
  down, key up and modifier changes, `start() -> Bool`, `stop()`, `isRunning`, and `permission: PermissionState`
  (`.granted`, `.denied`, `.unknown`): Accessibility for `.filtering`, Input Monitoring for `.listenOnly`. It never
  asks by itself: `start()` makes no tap until the permission is granted. The handler's return is the verdict in
  `.filtering` mode (`nil` swallows). HyperKey and snippet expansion in Prosper.app still run on the app's own tap.
- `WindowActions` (#2706): `perform(_ action: WindowAction)` on the frontmost window, `.leftHalf` to `.center` (the
  four drag-snap quarters are public too: a public enum shows every case). Needs Accessibility; it never prompts.

AgentPool:

- `PoolConfig` (struct): directory, port, Keychain service, keeper path, launcher path.
- `Pool` (actor): `init(config:host:)`, `start()`, `quit()`, `status: PoolStatus`,
  `routing: EnvDelta` (the env a new session gets, also offered to DCH as a `SessionEnvContributor`).
- `PoolStatus`, `PoolAccount`: labels and states only. This matches `host.ccpool.status()` today
  (AgentPoolRuntime.swift:342-344): never a token, Keychain id or usage figure.
- Shipped (#2714): `PoolConfig` is public with its five fields and `init` (the keeper peer identity and `clientMode`
  are init-only; a library host passes `clientMode: true`, OQ-251). `Pool` is a `@MainActor` final class over today's
  runtime, not an actor, with `init(config:host:)`, `start() async`, `quit()` and `status`. `routing` is a
  `SessionEnvContributor` itself (`EnvDelta` stays `package`). `PoolStatus` (`running`, `port`, `current`, `accounts`)
  and `PoolAccount` (`label`, `state`: active, ready, limited, held or refused, `until`) are the status answer typed,
  from one mapping. A host reaches its pool as `engine.agentPool` once `Engine(host:components:pool:)` started
  `.agentPool` (nil otherwise; `.agentPool` with no `pool` config fails as `unavailable`), and the engine's
  `sessionActions` then carry its routing. Not yet: `stop(_:)` per component, the `onRoleChange` hand-over of a
  client-mode pool after start, and the pane's actions (adding accounts, the take-over).

Launcher, Clipboard, Snippets:

- Launcher: `Launcher.search(_ text:, limit:) -> [LauncherResult]` and `run(_ result:)`, over ProsperCore's router
  and ranker, with app, file and menu-command indexes.
- Clipboard: `ClipboardHistory` with `items: AsyncStream<[ClipboardItem]>`, `pin`, `delete`, `paste(_:)`. Item types
  are ProsperCore's (PC:Clipboard/ClipboardItem.swift).
- Snippets: `SnippetExpander.start()` and `stop()`, the library as ProsperCore's `SnippetStore`.
- Shipped (#2741, OQ-258, the `ProsperCore` product of the repo-root package; the components link the same target): the
  cross-platform logic (calculator, unit, time and currency conversion, emoji, unified search ranking, frecency, snippet
  matching and expansion, the clipboard model). Its `public` API is host-facing from v2.203.0. A host that uses
  `ClipboardStore` calls its `flush()` when it quits, and the Prosper-only API (#2744: the phone transfer, raw blob
  reads, the test seams, the E2E traces) sits behind `@_spi(ProsperApp)`: unsupported for hosts, outside the version promise, and it may change or go away
  in any release.

Ledger, Control, Extensions:

- Ledger: `LedgerReader.questions(project:)` and `LedgerWatcher.changes: AsyncStream<Void>`. Read-only.
- Shipped (#2742, the `ProsperLedger` product; the umbrella links the same target): `Ledger` (struct, `init()`) with
  `questions(at:project:state:limit:bodyBytes:) -> [LedgerQuestion]?`, `projects(at:limit:) -> [LedgerProject]?` and
  `changes(at:) -> AsyncStream<Void>`. The host passes its ledger path to each call (its config can change the path
  without a new engine). Engine.stop() ends the change streams of `engine.ledger` only: a `Ledger()` the host builds
  itself keeps its streams until their tasks are cancelled (QA q1839 n2). Each read opens the file read-only, reads it and closes it on the caller's thread (it can wait
  half a second on a writer's lock: call it off main); nil when the file is not a ledger. `state` matches the status
  in any case; a negative `limit` reads none; a body is cut at `bodyBytes` on a character boundary (`bodyIsCut`).
  `LedgerQuestion` carries `id`, `project`, `title`, `askedAt`, `status`, `session`, `body` and `bodyIsCut`;
  `LedgerProject` carries `name` and `paths`. `changes(at:)` runs on the engine's live watcher (FSEvents on the
  ledger's folder, filtered to the file and its -wal): the watch starts with the call and stops when the stream ends
  (the consuming task is cancelled, the stream is dropped, or the engine stops); changes that come while the consumer
  is busy fold into one. A host reaches it as `engine.ledger` once `.ledger` started (nil otherwise and after
  `stop()`), or builds its own `Ledger()`. The watcher port, the live watcher and the reader's internals stay
  `package`: a host never writes a watcher of its own (OQ-257).
- Control: `ControlServer(path:)`, `ControlRegistry.register(_ command:)`, `ControlCommand` with its JSON schema.
- Shipped (#2646, the `ProsperControl` product): `ControlJSON`, `ControlError(_:code:)`, `ControlArg`, `ControlCommand(name:summary:args:mutates:run:runAsync:)`, `ControlRegistry()` with `register(_:)`, and `ControlServer(path:registry:)` with `start()` and `stop()`; the rest is `package`. #2728: `ControlChange`, `ControlCommand.change(name:summary:args:apply:)`, `ControlChangeLog` (`sender(for:)`, `record(command:change:sender:)`), and the registry's `changeLog`, `offMessage` and `sender` (read only). #2740: `Engine.registerControlCommands(into:)` (ProsperEngine), `ControlRegistry.registerDescribe(_:)`, and `register(_:)` returns false for a name already registered (the first stays). The ports (`DCHControlPort`, `AgentPoolControlPort`) stay `package`. #2834: `ControlCommand.endsWithCaller`, false by default: true cancels the task of `runAsync` when the caller closes its socket or dies; a caller that only closed its sending side still gets its reply. #3046: `ControlRegistry.sessionFolders`: the folders in which the host's dch sessions have their sockets. `web.*` runs for the session the calling process is found in, below a dch master of one of them, and not for the name the request carries; with no folder, the default, all of `web.*` is refused. `registerControlCommands(into:)` sets it for an engine with `.dch`.
- Extensions: a registry over a folder the host names, enable, disable, trust, run a command. The panel and view calls
  are a protocol the host implements, or no-ops when it has no panels.
- Shipped (#2760 and #2761, the `ProsperExtensions`, `ProsperExtensionsMac` and `ProsperExtensionKit` products; none
  is in the umbrella, so a host on the umbrella alone never compiles Lua or fetches TOMLDecoder):
  `ExtensionRegistry(systemDir:userDir:hostVersion:defaults:services:callTimeout:)` (`userDir` has no default: the
  host names its own folder, never Prosper's `ExtensionRegistry.defaultUserDir`, OQ-260), `start()` and `stop()`,
  `discover()`, `records` (read only), `record(id:)`, `setEnabled(_:id:)`, `trust(id:)`, `untrust(id:)`,
  `grantPrivilege(id:)` and `revokePrivilege(id:)` (OQ-259), `invokeAsync(commandID:query:)`; `ExtensionRecord`'s
  `id`, `title`, `version`, `enabled`, `trusted`, `privileged`, `isSystem`, `isLive`; `ExtensionError`; the
  `ExtensionHostServices` protocol (every requirement has an inert default) and `ExtensionHostServicesForwarding`
  (`base` plus a forward per requirement); `EngineExtensionHostServices(defaults:)`, the Foundation services; and
  `MacExtensionHostServices(engine:base:chooseApp:linkOpener:)` (ProsperExtensionsMac), the Mac services over them.
  A Mac host with an engine writes no service member:
  `let registry = ExtensionRegistry(userDir: myFolder, services: MacExtensionHostServices(engine: engine))`, then
  `try registry.start()`. A host with its own UI writes one `ExtensionHostServicesForwarding` type whose `base` is
  `MacExtensionHostServices(engine:)` and only the members it answers (menu bar, dialogs, windows, panels, the LLM
  calls). An extension runs only once the host trusts it (after its own review) and it is enabled. A panel's link
  press goes, after the http(s) check, to the default browser unless the host passes `linkOpener` (its own browser
  hand-off); a host writes nothing for it. One registry per process: `start()` throws
  `ExtensionError.anotherRegistryRunning` while another is started, since the timer and file-watch hooks are
  process-wide. The lid order (`serialLidSleep`) is one chain per process too, shared by every registry and engine
  in it, which is right for one machine's lid. `ProsperExtensionsMac` links the umbrella, so a host on it fetches
  what the umbrella fetches (libghostty-spm through ProsperTerminal); a host that wants extensions with no engine uses
  `ProsperExtensions` and `EngineExtensionHostServices` alone. `stop()` ends what disabling every extension would
  end at runtime (VMs on both lanes, the event-tap VM, resident helpers, menu-bar items, file watches and the two
  delivery hooks) and frees the slot, without saving anything: enabled, trusted, grants and stored timers stay. A
  host may stop and start a registry in-process, the same one again or another one after it (#2762); while stopped
  it builds no VM and delivers no event. Examples/EngineHost's
  `--extensions <folder>` lists a folder this way. The manifest model, the loader, `ExtensionHost`, the ports, install
  and the Marketplace, and the panel and view calls stay `package`.

Anything not listed stays `internal`.

### 2.3 What Prosper.app keeps

Its UI: the Agents window, the island panel, X-ray drawers, the terminal's look and SwiftUI chrome, settings panes,
themes, the menu bar item and menu bar manager, the clipboard, runner and snippet panels, the Marketplace window and
the extension panels. Its heavy dependencies: MLX, mlx-swift-lm, swift-transformers, llama, and with them chat,
the local agent, autocomplete, LoRA and the vision path; GRDB and the stores that use it. Sparkle. `PerfRecorder`.
The privileged helper and the v2 broker. The phone server on port 8771 (`DchSessionServer`) and its Tailscale owner
check. `Preferences.swift`'s AppKit accessors, as an adapter on the kernel's store.

### 2.4 What the host app supplies

```swift
public struct EngineHost: Sendable {
    public var storageRoot: URL          // replaces Application Support/Prosper
    public var defaults: UserDefaults    // replaces Preferences.defaults
    public var log: any EngineLog        // replaces hard-coded Logger subsystems
    public var signpostSubsystem: String // replaces Perf.subsystem
    public var tools: ToolLocator        // dch, CCPoolKeeper, ccpool-launch; replaces Bundle.main lookups
    public var ownerLock: URL            // see "Single owner" below
    public var notifier: (any Notifier)? // nil: components post nothing
    public var processIdentity: (any ProcessIdentity)? // nil: no yield request is honored (2.6)
    public var grants: (any GrantChecker)? // nil: every listed component may start (2.6)
}
```

The components to start are passed beside it (`Engine(host:components:)`, 2.2).

- **Storage.** Every engine path is computed from `storageRoot`. Prosper passes
  `~/Library/Application Support/Prosper`, so nothing moves for Prosper users. Another app passes its own folder.
- **Defaults.** The engine reads keys by `SettingsKeys` name from `host.defaults`. Prosper passes
  `Preferences.defaults`. Another app passes its own suite. The engine never calls `.standard`.
- **Logging.** All `Logger(subsystem:)` calls in engine code go through `host.log`. Prosper's adapter keeps today's
  subsystems.
- **Tools.** The host says where dch and the keeper are. Prosper uses its bundle. Another app ships its own copies,
  and must ship the same dch rules (trusted path, probed version, DchCommand.swift:103-117).
- **Lifecycle.** `start()` and `stop()` replace the AppDelegate wiring and terminate calls (AppDelegate.swift:170-179,
  1273-1281). The engine never touches `NSApp`, `NSWorkspace` or the screen. Screen sleep, which pauses the poller
  today (AgentIslandController.swift:372-382), becomes `engine.setPaused(_:)`, and the host calls it. Terminal,
  Shortcuts, Launcher, Clipboard and Snippets are AppKit components and run on the main actor, but they too never
  open a window, a menu or an alert. The host places the `TerminalView` and draws every panel.
- **Permissions (TCC).** macOS grants privacy permissions to the signed app, not to a library. When another app
  hosts a component, that app asks for its own grants, and Prosper's grants never carry over:
  - Accessibility: Shortcuts' window actions, `KeyTap` when it filters or posts keys (HyperKey, snippet expansion),
    Launcher's menu commands.
  - Input Monitoring: `KeyTap` in listen-only mode.
  - None: Carbon global hotkeys (`RegisterEventHotKey`), as Atrium's own registration already notes
    (A:Sources/Atrium/GlobalShortcut.swift:5-6). Clipboard reads, too, although macOS may show its paste-access
    prompt when the host reads another app's copy.
  - Apple Events and calendars (the extension host): the host's own `Info.plist` usage strings and entitlements.
  - Notifications: the host's own authorization, through its `Notifier`.

  A component never prompts by itself. It reports `PermissionState`, and the host decides when to ask and what to
  say. Prosper keeps its current onboarding. The Keychain works the same way: items are readable only by the signing
  team (2.5).

### 2.5 Two processes on one Mac: the single-owner rule

Prosper.app and an app that links the library may run at the same time. Some things are safe to share and some
must have one owner.

| Resource | Who may touch it | Why |
| --- | --- | --- |
| dch masters (restart, the #2378 move) | **owner only** | Two movers holding different bundled dch versions would restart each other's masters. The version floor means it settles, but every restart costs a reconnect. |
| `~/.config/dch/config` (auto_allow, groups) | **owner only** | Two writers overwrite each other's lines (DchConfigWriter.swift:1-5). |
| Answering permission prompts (the island's engine) | **owner only** | Two answerers would both answer the same prompt. |
| `dch --ls-json --follow`, X-ray reads, `--answer` | anyone | dch serves many readers. One answer per question is dch's job. |
| Starting and stopping named sessions | anyone, but only for sessions it started, unless the user acts | Stops have no undo. |
| Pool state, port 8790, the keeper folder | **one pool per storage root and port** | `state.json` has one writer. The port binds once. `takeOver` would SIGTERM the other holder (AgentPoolService.swift:337-346). |
| Pool tokens in the Keychain | **the signing team** | Another team cannot read Prosper's items at all (AgentPoolSecrets.swift:85-100). A library host has its own pool, with its own accounts, port and folder. Or it reads Prosper's pool status as a client. |
| `control.sock` | **one server per path** | A second server finds the live one answering and does not bind. Only a stale socket file is replaced (ControlServer.swift:56-57). A library host serves on its own path, or not at all. |
| Port 8771 (phone) | Prosper only | It stays app-only. |
| Global hotkeys | **each host for its own chords** | A chord registered by two apps reaches only one of them. `Shortcuts.conflicts(for:)` reports a chord that fails to register (`GlobalHotKey` already returns `false` when Carbon rejects one, PA:GlobalHotKey.swift:50), and the host asks the user to pick another. |
| HyperKey (the Caps Lock mapping) | **owner only** | The mapping is system-wide. Two mappers would undo each other. |
| Snippet expansion | **owner only** | Two expanders would both type the expansion. A follower's Snippets component does not start its tap. |
| Clipboard history | anyone | Each host keeps its own history under its own storage root. Both read the same pasteboard, and neither writes it unasked. |
| Terminals | anyone | Each attach is its own dch client. A passive attach never resizes the session. |
| The ledger | anyone, read-only | SQLite read-only opens. |
| Perf, logs | anyone | Each host has its own folder and subsystem. |

**The rule.** One process per user is the **session owner**. It holds an exclusive `flock` on
`~/.local/state/prosper-engine/owner.lock` (a path both apps can reach without a group container), and writes its pid,
bundle id and engine version into it. Only the owner moves masters, writes the dch config, answers prompts, maps
HyperKey and expands snippets. Every
other engine runs as a **follower**. It reads feeds, runs its own actions and never does the owner-only work. When the
owner exits, the lock is released and a follower may take it at its next start, or within a set time. Prosper.app is
always the owner if it is running. A library host then shows "Prosper is managing sessions". The pool is not part
of this lock. It is separated by storage root, port and Keychain service, as the table says.

This also helps Prosper by itself. Today a dev build and an installed build can both move masters. The
single-instance guard only covers one bundle id (PA:main.swift:30-38).

### 2.6 A Prosper plugin in Atrium

Atrium's author asked on 2026-12-16 (#2692) for one Prosper plugin in Atrium. It would be installed once, with its
capabilities granted one by one. It would compose DCH, Terminal, Shortcuts, AgentPool and Ledger, feed Atrium's New
Session, Focus, Budgets, Questions and PRs surfaces, and work without Prosper.app. This section sketches that plugin
on the 2.1 components and the 2.5 rule, and changes neither. Prosper.app still owns sessions whenever it runs, and v2
mode (b) stays the route to a running Prosper.

**What Atrium's plugin model offers today.**

- An external plugin is a long-lived process of its own that speaks JSON lines (A:ARCHITECTURE.md:1695-1699).
- Protocol 2 adds grants per plugin (A:docs/plugin-runtime.md:92-100, 193-199). Message contracts are granted
  one by one. Five provider permissions are also granted one by one: `terminal`, `selection`, `files`, `prDetail`
  and `prActions` (A:Sources/AtriumDomain/Models.swift:37-38). The `terminalContents` grant is separate.
- A plugin with `terminal` names a `terminalCommand`. Atrium runs that command on a pty in Atrium's own process, with
  `ATRIUM_SESSION_PROVIDER` and `ATRIUM_SESSION_KEY` set, and only for an active attach
  (A:Sources/AtriumPluginHost/ExternalTerminals.swift:33-50).
- A grant change restarts the plugin with a fresh hello (A:ARCHITECTURE.md:1585-1592). A revoked grant also stops
  the plugin's terminal clients (A:docs/plugin-runtime.md:195, 207).
- The hello carries only the plugin's own config (A:Sources/AtriumPluginHost/PluginWire.swift:173). External plugins
  get no state folder; only built-ins do (A:Sources/AtriumDomain/Plugin.swift:311).
- Atrium already chooses where its sessions come from: `sessions.from` is `dch` or `prosper`, the latter over v2
  (A:Sources/AtriumProsper/ProsperLink.swift:5-40).

**The shape.** The plugin is one folder with two GPLv3 executables. Atrium's own process holds the rest:

- `prosper-atrium`, the plugin process. It links the kernel, DCH, AgentPool and Ledger.
- `prosper-attach`, the plugin's `terminalCommand`. It finds one session's attach through DCH's `SessionBackend` and
  runs it in its own place.
- Atrium's process holds the terminal view and the global shortcuts. These can be Prosper's Terminal and Shortcuts
  components or Atrium's own code; see (a).

The plugin uses its own id (`prosper` here), because Atrium leaves out an external plugin whose id is already taken,
and the built-in dch plugin holds `dch` (A:ARCHITECTURE.md:1710-1711).

#### (a) Which pieces live in Atrium's process

**Recommendation.** Rendering, each attach's pty and the global shortcuts live in Atrium's process. The feed, dch
commands, prompt reading and answering, the pool, the ledger and the owner lock live in the plugin process. Across the
pipe go snapshots out and actions in. For a terminal, only the session key crosses. Terminal bytes and hotkey presses
never cross.

| Piece | Process | Why | What crosses |
| --- | --- | --- | --- |
| DCH: `SessionFeed` and its `--follow` child, session actions, X-ray, transcript and PR reads | plugin | Foundation only (1.2). One feed per plugin serves every surface | `topics`, `questions`, `pullRequests` and `health` snapshots out; `spawn`, `stop`, `revive` and `answer` actions in (A:ARCHITECTURE.md:1737-1785) |
| DCH owner work: the prompt answerer, `DchConfigWriter`, the #2378 master move, and the owner lock that gates them | plugin | The gate and the work it gates belong in one process (P:app/Sources/ProsperEngineKernel/EngineOwnerLock.swift:18-22, 26-59) | the role, as the components state in (b) |
| Terminal attach argv (`SessionBackend.attach`, today `AgentTerminalSpawn`, PA:AgentWindow/AgentTerminal.swift:35-90) | plugin (`prosper-attach`) | The dch rules (trusted path, version floor, shim) stay with DCH (PA:Server/DchCommand.swift:103-117) | the session key, in the environment Atrium sets. `prosper-attach` runs the `BackendSpawn` in its own place, so the pty talks to dch directly |
| Terminal: the pty, the drain, the libghostty surface, kept sessions, find | Atrium | The surface is an `NSView` (PA:AgentWindow/AgentTerminal.swift:1282), and a view cannot sit in another process's window. The pty pump hands each chunk to the renderer and waits for it to be taken (PA:Server/PtyChild.swift:6-11), and a pipe hop per chunk would add a copy and lose that back-pressure | nothing: the bytes go from the pty to the surface inside one process |
| Shortcuts: Carbon hotkeys, `KeyTap`, window actions | Atrium | A Carbon hotkey reaches the application event target of the process that registered it, pumped by that process's main run loop (PA:GlobalHotKey.swift:6-12, 92-107, 123-131). Atrium's own chord works the same way (A:Sources/Atrium/GlobalShortcut.swift:54, 77). The action shows an Atrium window, and the pipe has no message that tells Atrium to show one | nothing |
| AgentPool: the proxy, the routing env, the status | plugin | Foundation, Security and Network (2.1). It must outlive any window | the pool state on a contract (b). The routing env is applied inside the plugin's own `spawn` |
| Ledger reader and watcher | plugin | read-only SQLite (2.5) | `questions` snapshots |
| `Notifier` | Atrium | A notification shows under the posting app's name and permission (2.1) | a notify event on a contract (b) |

**GPLv3 on each side.** `prosper-atrium` and `prosper-attach` link ProsperEngine, so they are GPLv3 programs. Atrium
ships them in the plugin folder with their source. Atrium's process talks to them only over the JSON-lines pipe, and
it runs `prosper-attach` as a child on a pty, as it does for any external plugin. That is the separate-program case in
section 4's table. If Atrium's process also links `ProsperTerminal` or `ProsperShortcuts` (in place of AtriumTerminal
and `GlobalShortcut`, 1.5), Atrium itself becomes a combined work and must be released under GPLv3-compatible terms
(question 5). If it keeps its own terminal and hotkey code, its process links no Prosper code. This describes the
split. It is not legal advice, and question 5's lawyer check still stands.

**Alternatives.**

- **The pty in the plugin process, with the bytes sent over the pipe.** The pipe carries no terminal transport
  (A:ARCHITECTURE.md:1682), and each chunk would cost a copy and a JSON frame.
- **Hotkeys in the plugin process.** The plugin would need a main run loop for Carbon's event target, plus a "show"
  message back to Atrium that the pipe does not have.
- **Everything in Atrium's process, as a built-in plugin.** There would be no process boundary. But all of Atrium
  would then be bound by GPLv3, and an engine crash would take Atrium down with it.

#### (b) Discovery, start and stop, and a revoked grant

**Recommendation.** On every hello, the plugin turns Atrium's grants and its own config switches into a set of
components and starts that set through `Engine(host:components:)`. It publishes what runs as a retained state. A
revoked grant reaches the plugin as a restart with a smaller set, which it handles like any other start.

| Component | Atrium surface | Declared in plugin.json | Gate | When it is off |
| --- | --- | --- | --- | --- |
| DCH sessions | New Session, the topic list | `topics`, `spawn`, `stop`, `revive` | enabling the plugin | no sessions. The plugin reports `down` with the reason |
| DCH prompts and transcripts | Questions | `questions`, `answer`, `terminalContents` | the terminal-contents grant (A:ARCHITECTURE.md:1800-1806) | no questions read from the screen. dch's `--xray --questions` still come through |
| DCH PR reads | PRs | `prs` (later `prDetail`, `prActions`) | none for `prs`. Detail and merge need their own grants | PR links without detail |
| Terminal attach | Focus | `terminal` and `terminalCommand` | the `terminal` provider grant | topics are shown with no terminal |
| AgentPool | Budgets, and New Session's routing | publishes the state contract `eu.illegible.prosper.pool.status.v1` | its message grant, plus a "Run the pool" config switch | no routing env and no budget data |
| Ledger | Questions | `questions` | a config switch and the ledger path | no ledger questions |
| Shortcuts | none: they are Atrium's own (a) | none | Atrium's settings | not applicable |

Atrium has no Budgets surface in its source yet (a search for it finds only frame and scrollback budgets). The pool's
state contract is what such a surface would read.

- **Discovery.** plugin.json declares every capability that any component can serve. Atrium reads plugin.json before
  the plugin runs, and a change to the manifest needs a relaunch (A:docs/plugin-runtime.md:94-95). At each hello the
  plugin works out which components can run. It looks at:
  - the config switches and the dch path in the hello;
  - the tools it can find (`ToolLocator`);
  - the pool probe in (c);
  - the owner lock.

  Its handshake then narrows the capabilities to what will really run (A:ARCHITECTURE.md:1739-1743;
  A:docs/plugin-runtime.md:99-100). It also publishes `eu.illegible.prosper.components.v1` as a retained state, with one
  entry per component: `{id, state: running | off | unavailable | deferred, reason}`. Atrium's surfaces read the
  handshake to learn what they may ask for, and the state to learn what to show. Contract names follow Atrium's
  reverse-DNS rule (A:docs/plugin-runtime.md:19-21).
- **Start and stop.** `Engine(host:components:)` starts only the components it lists (2.1). Some changes happen inside
  one run: Prosper.app starts or quits (c), or a tool appears. For those, the engine needs `start(_ component:)` and
  `stop(_ component:)` beside `start()` and `stop()` (added to 2.2). Stopping a component ends its children, timers
  and sockets and leaves the other components running. Stopping DCH stops AgentPool first, because the pool depends on
  it (2.1). On the pipe's `stop` message (A:ARCHITECTURE.md:1785) the plugin calls `engine.stop()`, which also closes
  the owner lock.
- **A revoked grant.** Atrium does the stopping. A grant change restarts the plugin with a fresh hello, and a revoked
  `terminal` grant also closes every attach (A:docs/plugin-runtime.md:195, 207). The new run never starts the affected
  component, and the components state marks it `off` and gives the reason. An action can still reach a component that
  is not running, for example one routed before the restart. The plugin answers it with
  `{"type": "reply", "ok": false, "line": ...}`, the line taken from `EngineError.notGranted(.agentPool, reason:)` or
  `.notStarted(...)`. Atrium shows that line, and the plugin stays `live`.

Atrium has two gaps here, both for its author to decide:

1. **A missing permission blocks the whole plugin.** A declared provider permission without its grant refuses the
   whole plugin (A:Sources/AtriumPluginHost/ExternalPlugin.swift:84-86; A:Sources/Atrium/Plugins.swift:262-265). So
   revoking `terminal` would also stop DCH, AgentPool and Ledger. The host already narrows inside the provider
   (ExternalPlugin.swift:144-145). If a plugin could start with an optional permission withheld, grants would really
   work one by one.
2. **The plugin cannot see its grants.** The hello carries only config, so the plugin learns about a missing message
   grant only from a `denied` reply (A:docs/plugin-runtime.md:113-117). If the hello carried the grants, the plugin
   could report `off: not granted` from the start.

Until those change, the plugin declares only `terminal` among the five provider permissions, and the user grants it
when enabling the plugin.

**Alternatives.**

- **One Atrium plugin per component (five folders).** Each grant would be its own switch today. But that means five
  processes and five owner-lock clients, and the pool could not see the sessions DCH spawns.
- **Polling the grants instead of restarting.** The pipe has no message that asks for grants.
- **A built-in plugin compiled into Atrium.** Its plugin switch would be its grant (A:ARCHITECTURE.md:1800-1806), at
  the GPLv3 cost described in (a).

#### (c) Ownership, duplicate feeds and pool proxies

**Recommendation.** There is one owner per machine, chosen through the owner lock, and Prosper.app is always the owner
when it runs (2.5).

- **While Prosper.app runs, the plugin defers.** It runs no feed, no owner work and no pool of its own. Atrium reads
  sessions from Prosper over v2 mode (b). Terminal attaches keep working, because each attach is just another dch
  client.
- **While Prosper.app is down, the plugin is the owner** and runs everything.
- **The plugin never starts a pool while any ccpool proxy answers on the port.**

| | Prosper.app up | Prosper.app down |
| --- | --- | --- |
| Session feed | Prosper's `SessionFeed`. Atrium reads `sessions.changed` over v2 | the plugin's: one `--follow` child |
| Master move, dch config writes, prompt answers | Prosper (the owner) | the plugin (the owner) |
| Pool proxy | Prosper's, or a standalone ccpool. The plugin routes to whichever answers | the plugin's, only when nothing answers and the operator allows it (question 9) |
| Terminal attach | `prosper-attach`, a dch client like any other | the same |

- **Prosper.app starts while the plugin is the owner.**
  - Prosper's lock finds a holder that is not the release bundle. It asks that holder to yield, through a distributed
    notification, then retries once a second, five times (P:app/Sources/ProsperEngineKernel/EngineOwnerLock.swift:257-282).
  - The plugin is not the release build, so it yields when the asker's bundle id is `eu.illegible.prosper` (:292-302).
    For that check the plugin needs a pid-to-bundle-id lookup. When the lookup is unset, every yield request is
    ignored (:173-177), so the plugin's `EngineHost` supplies one: `processIdentity`, below.
  - When its role changes to follower, the plugin stops its feed, its owner work and any pool proxy it ran. It marks
    those components `deferred: Prosper is managing sessions`, and Atrium moves to `sessions.from: prosper`.
  - Today `sessions.from` is a setting in atrium.json. To follow Prosper.app starting and quitting, Atrium would switch
    it by itself, driven by the components state. That is a change for Atrium's author.
  - Prosper's pool probes a held port again only when an event comes in, never in a loop
    (PA:AgentPool/AgentPoolRuntime.swift:48-50). If the plugin still holds the port when Prosper's pool settles,
    Prosper shows "Another ccpool proxy holds port" (PA:AgentPool/AgentPoolPaneModel.swift:170-172). Section 3 adds a
    probe again when the holder's pid exits.
- **Prosper.app quits.**
  - Prosper closes the lock when it terminates (PA:AppDelegate.swift:1293; EngineOwnerLock.swift:213-225).
  - The plugin follows the owner's pid. It tries the lock as soon as that pid exits (:167-172, 284-290) and becomes the
    owner. Its role-change handler then starts the feed and the owner work, as Prosper's own promotion does
    (PA:AgentIsland/AgentIslandController.swift:2528-2532).
  - Masters that Prosper moved stay on Prosper's bundled dch. The plugin moves only masters older than its own dch
    (2.5), so a master never moves down a version.
  - Prosper's pool stops at quit, and its keeper exits unless the quit is an update relaunch
    (AgentPoolRuntime.swift:38-43). During an update relaunch the keeper holds port 8790 without accepting connections
    (P:app/Sources/CCPoolKeeperCore/PortKeeper.swift:7-9). The plugin's probe then times out to "held by another
    program", so the plugin waits.
- **Duplicate feeds.** There is one feed per machine: Prosper's while it runs, and the plugin's while it does not.
  Inside Atrium, though, the built-in dch plugin runs its own `--follow`
  (A:plugins/built-in/AtriumDchFeed/SessionFeed.swift:5, 69). It would list every session a second time, under its
  own provider id. So when the Prosper plugin is enabled, the built-in dch plugin and its stream and files features
  are turned off. Atrium could do that with a "replaces" field in the manifest (another change for its author); until
  then, the user turns them off. The standalone read-only dch plugin (A:plugins/standalone/dch/README.md) is a
  substitute for the built-in, and the same applies to it.
- **Standalone dch.** Each dch master is a process of its own. It outlives both Prosper and the plugin, and it serves
  any number of clients (2.5: anyone may read `--follow` and X-ray). A person who runs `dch` in a shell is one more
  client and never conflicts with anything. The owner lock coordinates only the owner work in 2.5's table.
- **Pool proxies.** Before it binds, the plugin's AgentPool probes the port as Prosper does. It sends
  `GET /ccpool/health`. A `Server` header whose first word is `ccpool` names a ccpool proxy, and the JSON answer
  carries its `pid` and `impl` (PA:AgentPool/AgentPoolService.swift:625, 633-697). Prosper never binds over another
  ccpool (:205-214), and the plugin keeps the same rule. The probe has three answers:
  - **`.ccpool(pid, impl)`: use it.** The plugin binds nothing. It gives the sessions it spawns
    `ANTHROPIC_BASE_URL=http://127.0.0.1:<port>`, as `ccpool-launch` does
    (PA:Resources/extensions/ccpool/bin/ccpool-launch:1-10), and it publishes the holder's health (the current
    account and the sessions, never a token) as the pool state.
  - **`.other`: held.** Another program has the port, or a keeper is holding it through a relaunch. The plugin binds
    nothing and routes nothing, and it probes again later.
  - **`.free`: may start.** The plugin starts its own proxy only if question 9 allows it.

  This client mode is new. Today Prosper routes only through a pool it runs itself
  (PA:AgentPool/AgentPoolSessionEnv.swift:279-280). The keeper does not help the plugin either. It hands its socket only
  to a peer signed as `eu.illegible.prosper` by its own team (PortKeeper.swift:22-23, 162), and a host without a team
  gets no keeper link (PA:AgentPool/AgentPoolKeeperLink.swift:9-12). The plugin runs without a keeper. When the plugin
  restarts, its proxy closes the port and binds it again.

**Alternatives.**

- **The plugin stays a follower engine while Prosper runs,** with its own feed and Prosper doing the owner work. This
  works under 2.5, but it gives two `--follow` children and two session models, against the ruling that v2 is the
  route while Prosper runs.
- **The plugin's pool on its own port and storage root** (2.5's "one pool per storage root and port"). This avoids any
  race with Prosper on port 8790, but two pools would then spend the same accounts without seeing each other's
  benching.
- **Atrium reads only v2 and never runs the plugin's DCH.** Atrium would then need Prosper.app, which the request rules
  out.

#### Sketch: DCH and Terminal through the SessionBackend port

This is a sketch and has not been compiled. Names follow 2.2. `start(_:)`, `stop(_:)`, `onRoleChange`,
`componentStates`, `EngineError`, `ProcessIdentity`, `GrantChecker` and `TerminalLookProvider` are this section's
additions (2.2, 2.4). The helpers (`appSupport`, `.inFolder`, `EngineHost.plugin(folder:)`,
`EngineHost.sharedOwnerLock`, `SessionKey(atriumKey:)` and the `Pipe` types) are the plugin's own.

```swift
// prosper-attach: the plugin's terminalCommand (GPLv3). Atrium runs it on its own pty for one active attach.
import Darwin
import ProsperEngineKernel     // SessionBackend, BackendSpawn
import ProsperDCH              // DchBackend

let env = ProcessInfo.processInfo.environment
guard let key = SessionKey(atriumKey: env["ATRIUM_SESSION_KEY"] ?? "") else { exit(64) }   // outside text: checked
let host = EngineHost.plugin(folder: pluginFolder)          // the dch Atrium ships, the plugin's storage root
guard let dch = host.tools.dch else { exit(69) }
let backend: any SessionBackend = DchBackend(path: dch.path)
let spawn: BackendSpawn = backend.attach(key, create: nil, force: false, scrollback: nil)
execve(spawn.path, spawn.args, spawn.env)                   // from here on the pty talks to dch directly

// Atrium's side, only if Atrium links ProsperTerminal (the GPLv3 choice in (a)). Terminal never links DCH: it
// attaches whatever BackendSpawn it gets, here one that runs prosper-attach.
@MainActor func focus(_ topic: Topic, look: TerminalLookProvider) -> TerminalView {
    let view = TerminalView(look: look.look)
    view.attach(BackendSpawn(path: pluginFolder + "/prosper-attach", args: [],
                             env: ["ATRIUM_SESSION_PROVIDER": "prosper", "ATRIUM_SESSION_KEY": topic.key]))
    // (#2705: no mode argument shipped; a BackendSpawn's init is not public yet, so a host takes it from SessionActions.)
    return view
}

// prosper-atrium: the plugin process (GPLv3). One hello builds one engine.
@MainActor func run(_ hello: Hello, pipe: Pipe) async throws {
    let host = EngineHost(storageRoot: appSupport("Atrium/prosper"),   // no state folder for external plugins
                          defaults: UserDefaults(suiteName: "org.example.atrium.prosper")!,
                          log: PipeLog(pipe), signpostSubsystem: "org.example.atrium.prosper",
                          tools: .inFolder(pluginFolder),
                          ownerLock: EngineHost.sharedOwnerLock,      // ~/.local/state/prosper-engine/owner.lock
                          notifier: PipeNotifier(pipe),               // eu.illegible.prosper.notify.v1
                          processIdentity: CodeSignIdentity(),        // pid -> signing id, for the yield check
                          grants: HelloGrants(hello))                 // GrantChecker over the hello
    var wanted: [EngineComponent] = [.dch]
    if hello.bool("pool") { wanted.append(.agentPool) }
    if hello.bool("ledger") { wanted.append(.ledger) }
    let allowed = wanted.filter { (host.grants?.allows($0) ?? .granted) == .granted }
    let engine = Engine(host: host, components: allowed)
    try await engine.start()
    pipe.handshake(narrowedTo: engine.componentStates)
    pipe.state("eu.illegible.prosper.components.v1", engine.componentStates)
    engine.onRoleChange = { role in Task {
        if case .follower(let pid?) = role,                      // Prosper.app took over: defer
           host.processIdentity?.bundleID(of: pid) == "eu.illegible.prosper" {
            await engine.stop(.agentPool); await engine.stop(.dch)
        } else if role == .owner {                                // Prosper.app quit: run again
            try? await engine.start(.dch)
            if allowed.contains(.agentPool) { try? await engine.start(.agentPool) }
        }
        pipe.state("eu.illegible.prosper.components.v1", engine.componentStates)
    } }
    if let feed = await engine.sessionFeed {
        Task { for await rows in feed.rows { pipe.topics(rows.map(Topic.init(row:))) } }
    }
}
```

**What Atrium implements.** These are the types the plugin (built by Atrium's author, GPLv3) and Atrium's process fill
in:

```swift
// Plugin process: EngineHost (2.4), with two new fields.
public protocol EngineLog: Sendable { ... }              // 2.2: to the plugin's stderr log (Atrium keeps it per plugin)
public protocol Notifier: Sendable {                     // 2.2: sends a notify event; Atrium posts it under its own name
    func post(title: String, body: String, id: String)
}
public protocol ProcessIdentity: Sendable {              // new: who asks to yield (EngineOwnerLock.bundleIDOf today)
    func bundleID(of pid: pid_t) -> String?              // e.g. the code-signing identifier by pid; no AppKit needed
}
public protocol GrantChecker: Sendable {                 // new: what this run may start
    func allows(_ component: EngineComponent) -> EngineGrant
}
public enum EngineGrant: Sendable, Equatable { case granted, denied(reason: String) }

// Atrium's process, only when it links Terminal and Shortcuts (a).
@MainActor public protocol TerminalLookProvider: AnyObject {   // Atrium's theme mapped into TerminalLook (2.2)
    var look: TerminalLook { get }
    var onChange: (@MainActor (TerminalLook) -> Void)? { get set }
}
// Shortcuts: Atrium registers its own chords and binds them to its own actions.
let reveal = shortcuts.register(combo, id: "atrium.reveal") { board.reveal() }
```

## 3. Effort

Sizes as in extension-api-v2 §10: S ≤ 1 day, M 2-5 days, L more than a week. Each step ships on its own, with no
behaviour change for Prosper users.

| # | Step | Size | Worth doing for Prosper alone? | Ledger |
| --- | --- | --- | --- | --- |
| 1 | **Host context.** Add `EngineHost` inside ProsperApp. Route the engine's Application Support paths, `Bundle.main` tool lookups, logger subsystems and `Preferences.defaults` reads through it. Today's values are the default. | M | **Yes.** Tests set one context instead of many seams and `XCTestCase` checks (for example AgentPoolRuntime.swift:316, AgentIslandController.swift:2159). | #2639, #2640 (done) |
| 2 | **Split pure from UI in shared files.** Move `AgentSession`, the poller and `DchCommand` out of the UI files. Move the island's feed out of `AgentIslandController` into a `SessionFeed` the controller observes. Drop `SessionBackend`'s references to UI types. | L | **Yes.** Smaller main-actor surface, tests without AppKit, and one feed shared by the island, the Agents window and v2 `sessions.changed` (extension-api-v2 §4 "Sources"). | #2642 (done) |
| 3 | **Single-owner lock.** Owner and follower roles, as in 2.5. Prosper is always the owner. | S | **Yes.** It guards against two Prosper builds. | #2641 (done) |
| 4 | **ProsperEngine target in the package.** An internal target that ProsperApp depends on, holding step 2's files plus the X-ray readers and `Perf`. No product yet. | L | **Yes.** It compiles and tests without MLX or AppKit, so it builds faster. | #2643 (in progress, first) |
| 5 | **Kernel and DCH split.** Step 4's target becomes two: `ProsperEngineKernel` (host context, settings store, logging, `Perf`, owner lock, `ProcessRun`, the `SessionBackend` and `Notifier` ports) and `ProsperDCH` (the rest of step 4). `Preferences.swift` becomes an adapter on the kernel's store. `Engine(host:components:)` starts only what it is given. Check whether SwiftPM fetches an unused binary artifact (2.1). | M | **Yes.** Every later step has one base, and the settings store loses its AppKit import. | new entry |
| 6 | **Terminal component.** `PtyChild`, the attach spawn, inbox and writer, the controller's attach, drain and kept-session logic, and the libghostty host view and slot move to `ProsperTerminal`. `AgentTerminalLook` becomes a `TerminalLook` that Prosper fills from its theme. The pane, card and find bar stay. | L | **Yes.** The terminal's tests run without the Agents window and its model, and about 1,000 lines leave a `@MainActor` file of 2,165. | new entry |
| 7 | **Shortcuts component.** `GlobalHotKey`, the `KeyCombo` and `ShortcutStore` model, a registration manager lifted out of `AppDelegate.registerHotKeys()`, `EventTap`, `HyperKey` and `WindowManager`. The host binds actions to closures. | M | **Yes.** AppDelegate loses its registration code, and conflicts can be tested without a running app. | new entry |
| 8 | **AgentPool component.** The `AgentPool/` folder minus the pane and the views, plus the keeper. `production()` becomes a `PoolConfig` that Prosper builds. Routing reaches DCH as a `SessionEnvContributor`. | M | Partly: it makes the existing folder guard a compile-time boundary. | #2644 |
| 9 | **Products and public API.** The package is the repo-root `Package.swift` (OQ-252: no new repo; #2703 adds it), which re-declares the engine targets from app/Sources (plus ProsperCore and CCPoolKeeperCore as targets) by `path:`, with no MLX, GRDB, Sparkle or llama; app/Package.swift stays the app's, and RootManifestTests keeps the two in step. One product each for the kernel, DCH, Terminal, Shortcuts and AgentPool plus the umbrella, then `public` on their 2.2 types only, a changelog, a sample host and CI (#2645). It is versioned by the app's v2.x tags, so hosts pin `.upToNextMinor(from:)`: an engine API break can land in an app minor. The rule: the public API stays additive across a v2 minor where it can, and a break is named in the changelog. Later components are added in minor versions. | M | **No, library only.** | #2703 (root manifest), #2645 |
| 10 | **Ledger component.** `ExtensionLedger`'s reader and watcher move to `ProsperLedger`. The extension host reads through it. | S | Partly: one reader for the extension host and any other caller. | #2684 (the reader, the watch target and port), #2729 (the live watcher), #2742 (the public `Ledger` API, `engine.ledger` and the `ProsperLedger` product) |
| 11 | **Session reads in DCH.** One recognizer set: dch's questions and `meta.prs` first, the screen (prompts, PR links) and the transcript tail (files, PRs) as fallbacks, as Atrium's `AtriumStream` does today (A:ARCHITECTURE.md:193-252). | M | Partly: sessions whose dch row has no PRs get them from the transcript. | new entry |
| 12 | **Launcher, Clipboard and Snippets components.** The Mac halves of ProsperCore's seams (#2557, #2559) become three products. The panels stay. Snippets depends on Shortcuts for the tap. | L (three M parts) | **Yes.** The Mac and Windows halves get the same shape, and the services test without panels. | new entry (or three) |
| 13 | **ProsperControl framework** (optional). Split the registry and server from Prosper's commands. Each started component registers its own commands. | M | No, library only. | Done. #2646 phase 1 (2.203): the target and product; #2728: the change helper, the host's refusal text and sender; #2736-#2739: each component's commands; #2740: `Engine.registerControlCommands(into:)` public, the sample host serves them |
| 14 | **Extensions component.** The extension host without panels and views. Its calls into other components go through kernel ports. | L | Partly: the host's tests stop needing the app's singletons. | #2687 (the target); phase 2: #2729 moved the live ledger watcher out of the app into `ProsperLedger`, and #2742 made the Ledger component public; #2760 and #2761 (plan #2734) made the host public: the `ProsperExtensions`, `ProsperExtensionsMac` and `ProsperExtensionKit` products, `ExtensionRegistry.start()`, `MacExtensionHostServices(engine:)`, and Examples/EngineHost's `--extensions` |
| 15 | **More session backends** (optional). tmux, GNU screen and local shells as `SessionBackend`s, from Atrium's sources if the author offers them under GPLv3-compatible terms (A:ARCHITECTURE.md:1492-1566). | L | Partly: Prosper could show tmux and screen sessions. Only if the operator wants them in Prosper. | new entry |
| 16 | **Stats component** (optional). `StatsCore` and `SMCKit` as a product. | S | No: they are already targets. | #2688 (done: the `ProsperStats` product of the repo-root package, outside the umbrella; a `.stats` component in `Engine` is later work) |
| 17 | **Support load.** API stability across Prosper releases, and bug reports from another app's process. | ongoing | No. | none |

**Why this order.** After #2643, the order follows what Atrium duplicates most and needs first. The terminal and
the dch session transport (steps 5 and 6) come first. Atrium carries about 2,700 lines for them (AtriumPty,
AtriumTerminal, AtriumSessionTransport, AtriumDch and AtriumDchFeed, 1.5), and its board is built around the
terminal. Both apps already pin the same libghostty fork, so the swap costs Atrium no new dependency. Prosper's
terminal carries fixes Atrium would otherwise find again: the pty pump that waits for each chunk (PtyChild.swift:6-11),
the slave fd kept until the reap (#1804, :14-16), kept sessions (#1782) and scroll momentum (#1468). Shortcuts (step 7)
is small, but the operator named it, and Atrium has its own copy. AgentPool (step 8) is something Atrium has no
module for at all. Publishing (step 9) comes as soon as those four exist, because Atrium can use nothing before it.
Ledger and the session reads (steps 10-11) remove the rest of Atrium's duplicates. Launcher, Clipboard, Snippets,
Control and Extensions (steps 12-14) are what drives Prosper but Atrium does not duplicate today, so they come last.

**Added for the Atrium plugin (2.6, #2692).** These fold into existing steps, so no step is renumbered:

- **Step 5.** `Engine.start(_:)` and `stop(_:)` per component, `componentStates`, `onRoleChange` and `EngineError`
  (2.2). The `ProcessIdentity` and `GrantChecker` host fields (2.4). The owner lock's `bundleIDOf` seam becomes
  `host.processIdentity`. (S on top of step 5.)
- **Step 8.** A client mode for AgentPool. Before it binds, the pool probes the port. If a ccpool proxy answers, the
  pool routes new sessions to it and binds nothing. If anything else answers, the pool waits. `PoolConfig` gains the
  keeper's peer identity, which `PortKeeper.appIdentifier` fixes today
  (P:app/Sources/CCPoolKeeperCore/PortKeeper.swift:22-23), or a host runs without a keeper. Prosper's own pool probes
  again when the pid that held its port exits; the pid comes from the holder's health answer
  (PA:AgentPool/AgentPoolService.swift:625). Without that probe, Prosper started after a plugin pool shows the port
  as held until the user clicks (2.6 (c)). Worth doing for Prosper alone: today a standalone ccpool that quits leaves
  Prosper's pool stopped until the next event, such as an add, an enable or a click
  (PA:AgentPool/AgentPoolRuntime.swift:48-50). (M on top of step 8.)
- **Step 9.** The sample host is the plugin skeleton from 2.6: `prosper-atrium` and `prosper-attach`, with an Atrium
  protocol 2 `plugin.json`.
- **Not Prosper work.** For Atrium's author, three changes would help. Starting a plugin with an optional provider
  permission withheld, instead of refusing the plugin whole. Putting the grants in the hello. Switching `sessions.from`
  (and turning off the built-in dch plugin) from the plugin's components state. The plugin works without them, but
  then the `terminal` grant is all-or-nothing and the user switches sources by hand.

**Step 13 for a host (#2728).** What a host gets from ProsperControl without writing Prosper's parts again:

- **The refusal.** With the host's `agentControlEnabled` off, a state-changing command replies the registry's
  `offMessage`, "agent control is off" unless the host sets its own. It never names Prosper's Settings.
- **The caller.** A host that sets `changeLog` is asked `sender(for:)` once per state-changing request that names its
  session (`from`); the command reads the answer as `registry.sender`. A read never asks.
- **Undo.** `ControlCommand.change` hands each change, its `undo` included, to the log's `record`. With no log (the
  default) the change still runs and replies, and nothing is recorded or can be undone. The summaries keep Prosper's
  wording, so a clause such as "Undo puts the old title back" holds only where the host keeps a change log that calls
  `undo`; `describe` is the same text in every host.
- **Prosper's commands (#2740, done).** `ControlRegistry.registerDescribe(&r)`, then
  `engine.registerControlCommands(into: &r)` (the commands of the components the engine lists, reading its started
  components; "<component> is not started" before `start()` and after `stop()`), then the host's own with
  `register(_:)`. A name is registered once: `register` returns false for a second command of a name and keeps the
  first, so a host's command registered before the engine's of that name is the one served. Examples/EngineHost does
  this with `sample.hello` and serves it with `ControlServer` behind `--ctl <socket path>`.

Steps 1 to 4 are worth doing for Prosper even if no library ships. They are the same seams the v2 host data API
needs. Steps 5 to 8, 10 to 12 and 14 also pay for themselves in Prosper. Steps 9, 13 and 17 are the real cost of a
library, and the support load never ends.

## 4. Alternatives compared

- **Library.** The app links the ProsperEngine components it wants, and Prosper.app need not be installed.
- **(a) Extension, mode (b).** The app is its own app and talks to a running Prosper over the XPC service
  (extension-api-v2 §3, mode (b)).
- **(b) Prosper headless.** Prosper is installed with its UI off (an install or launch flag), and the Atrium
  extension is installed by default. The user sees only Atrium. No such flag exists today: launch always installs the
  Edit menu, registers hotkeys and builds the menu bar item (AppDelegate.swift:111, 386, 441-450; main.swift:42-50).
- **(c) Atrium installer.** Prosper builds and signs an installer that sets up (b).

| | Library | (a) Extension over XPC | (b) Prosper headless | (c) Prosper-signed installer |
| --- | --- | --- | --- | --- |
| Who signs Atrium | the author, with their own Developer ID | Prosper's Marketplace, under Prosper's team (v2 §7, route 1). Or the author for a side-load | as (a) | Prosper |
| Apple fee | the author | Prosper | Prosper | Prosper |
| Push and other capabilities | the author's App ID, set up as they choose | Prosper's team. Each capability needs an App ID and a profile under Prosper's account, per extension | as (a) | as (a) |
| Updates | the author's own (Sparkle or similar). Engine fixes arrive only when the author rebuilds | Prosper updates itself, and the Marketplace updates the extension (v2 §7) | as (a) | as (a), plus the installer |
| dch and the keeper | the author ships them and keeps them current | Prosper's | Prosper's | Prosper's |
| GPLv3 | linking a GPLv3 library makes the distributed app a combined work, so Atrium must be released under GPLv3-compatible terms | the SDK is GPLv3 (v2 §3), so linking it has the same effect. A client that speaks the JSON envelope over XPC without the SDK is a separate program | as (a) | as (a), and Prosper distributes Atrium, so Prosper must be able to give out its source |
| Two-process conflicts | the 2.5 rule applies whenever Prosper also runs | none: one engine | none | none |
| Account Pool | its own accounts and Keychain items. It cannot read Prosper's | Prosper's pool through `ccpool.status` | Prosper's | Prosper's |
| What the user sees | one app, Atrium | two apps: Prosper in the menu bar and Atrium | one app. Prosper runs out of sight | as (b), after one install step |
| Prosper's work | steps 1-17, of which 9, 13 and 17 are for the library alone | v2 phases 1-8 (already planned) | v2 plus a headless mode (M) and a default extension set | (b) plus installer signing and an uninstall story (M) |
| Risk to Prosper | a public API that holds back internal refactors | the v2 protocol, which is already versioned | a hidden Prosper the user did not choose may surprise them | the same, plus support for a second install path |

**Reading the table.** If the author must own signing and capabilities (push, for example), only the library
gives them that. It comes at the price of GPL-compatible licensing, shipping dch themselves, and the 2.5 rule. If the
author is happy with Prosper signing, (a) is already planned and costs Prosper nothing more. (b) adds little over (a)
except hiding Prosper's UI. (c) is (b) with more packaging, which the operator has already called an unnecessary
complication.

## 5. Not Swift: what the author has without any library

An author who mostly wants the agent kit and the ledger needs no Swift library.

- **The ledger and the agent kit.** These are Python tools with SQLite, shipped as a Prosper kit, outside this repo.
  Any process can run them. The ledger file can be read directly, and v2 adds a read-only `ledger.questions` feed
  (extension-api-v2 §4, Feeds) for apps that prefer not to open the file.
- **The ctl socket.** It is one newline-terminated JSON request per connection on a 0600 Unix socket
  (ControlServer.swift:3-6). `ProsperApp ctl <cmd> --json '<args>'` is the CLI form (PA:Control/ControlCLI.swift:23-24).
  `describe` lists every command with its argument schema (ControlRegistry.swift:138-140). It already covers
  `sessions.list`, `sessions.new`, `sessions.stop`, `sessions.say`, `sessions.screen`, `sessions.wait`, `xray.search`,
  `xray.ref` and the pool's `pool.*` commands (PA:Control/ControlAgentPool.swift:4). Any language with Unix sockets and
  JSON can use it, with no signing and no SDK. It is same-user and owner-uid only (:3).
- **The v2 XPC feeds.** The envelope is plain JSON (extension-api-v2 §4). Any language with an XPC binding can send it.
  On macOS that means a small Swift or Objective-C shim, or PyObjC, which is still no Prosper library. Pushes (such as
  `sessions.changed`) come with it, which ctl does not have.
- **dch itself.** `dch --ls-json --follow` and `dch --xray ... --json` are the sources Prosper reads. A tool may read
  them directly, as Atrium does today (extension-api-v2 §9). It then follows the 2.5 rule as a follower: no master
  moves and no config writes.

## 6. Open questions for the operator

Questions 1-5 were answered on 2026-12-15: steps 1-4 start now (done but #2643), the library is planned (#2644-#2646),
Prosper.app always owns sessions, the name is ProsperEngine, and the licence stays GPLv3. The 2026-12-16 scope
change widened the plan to every component in 2.1. The questions below are kept with those answers. 6-8 were new on
2026-12-16, and 9 comes from the Atrium plugin sketch (2.6, #2692).

1. **Do we take steps 1-4 now, whatever happens to the library?** Recommended: **yes**, after v2 phase 1d. They help
   Prosper's tests and build times, and they give the v2 feeds one session source. They commit us to no public API.
   Answered: start now.
2. **Do we publish a library (now step 9)?** Answered: plan it. Publish once steps 5-8 exist (kernel, DCH,
   Terminal, Shortcuts, AgentPool), and add later components in minor versions.
3. **Library name.** `ProsperCore` is taken by the platform-neutral package. Answered: **ProsperEngine**, as the
   umbrella product, with one product per component (`ProsperDCH`, `ProsperTerminal`, `ProsperShortcuts`,
   `ProsperAgentPool`, ...) over `ProsperEngineKernel`.
4. **Which process owns sessions when both run?** Recommended: **Prosper.app always**, through the owner lock in
   2.5. A library host runs as a follower and shows that Prosper is managing sessions.
5. **Licence for a linking app.** Recommended: **keep GPLv3** for the library, as for the SDK, and tell the author
   early that a linking app must be released under GPLv3-compatible terms. If that does not suit them, mode (b)
   over the raw JSON envelope without the SDK is the alternative. Have a lawyer confirm this before anyone relies
   on it.
6. **How does ProsperEngine relate to ProsperCore?** Recommended: **it builds on it** (2.1). ProsperCore stays the
   platform-neutral base the Windows build links, and the kernel depends on it.
7. **Does Prosper want tmux, GNU screen and local-shell sessions (step 15)?** Recommended: **not now.** They matter
   to Atrium, which already has them. Take them into the engine only if the author contributes them under
   GPLv3-compatible terms and Prosper wants to show them.
8. **Is the umbrella product enough for Prosper.app, or does it list components one by one?** Recommended: **the
   umbrella.** Prosper enables every component, and the umbrella keeps its `Package.swift` short.
9. **May the pool run in a non-Prosper host while Prosper.app is down?** In 2.6 (c), the Atrium plugin uses any ccpool
   proxy that answers on the port and never starts a second one. This question is about the case where nothing
   answers. Answered (2026-12-16): **yes, on port 8790,** with the host's own storage root, accounts and Keychain service (2.5).
   It starts only when the probe finds the port free, and stops when Prosper.app takes the owner lock. Prosper's own
   pool then probes again (section 3, step 8). The alternative is client-only: the plugin routes only to a proxy that
   is already running, and sessions started while Prosper.app is down run without the pool. A third option, the
   host's pool on its own port, avoids the handover but lets two pools spend the same accounts blind to each other.
