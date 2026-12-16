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
dch masters, the dch config file, port 8790, the Keychain, global hotkeys and the snippet expander.

**Name clash.** `ProsperCore` is taken. It is the platform-neutral package for the Windows work (#2557,
P:app/Core/Package.swift:4-25), and the app already links it (P:app/Package.swift:71, 146). This doc calls the
proposed engine library **ProsperEngine**. Section 2.1 says how the two relate.

## 1. Inventory

### 1.1 Targets today

`app/Package.swift` declares these targets:

| Target | Kind | What it is | Engine or UI |
| --- | --- | --- | --- |
| `ProsperApp` | executable (P:app/Package.swift:126-169) | everything else: about 420 Swift files, engine and UI mixed | both |
| `ProsperExtensionKit` | library product of the path package app/ExtensionKit (#2667) | the v2 wire types and client, Foundation only | engine, already separate |
| `LuaRuntime`, `CLua` | library targets (:113-125) | the Lua 5.4 VM and its Swift wrapper | engine, already separate |
| `CCPoolKeeperCore`, `CCPoolKeeper` | library and executable (:199-208) | holds the pool proxy's socket across a relaunch | engine, already separate |
| `ProsperHelperProtocol`, `ProsperHelper` | library and root daemon (:172-197) | lid sleep and fan control | app-only (system tier) |
| `StatsCore`, `SMCKit` | library targets (:222-240) | system monitor readers, AppKit-free | engine, already separate (a later optional component) |
| `ProsperCore` | local package with a product (P:app/Core/Package.swift:24-26) | launcher logic and settings keys, cross-platform | shared base, already separate |
| `ProsperExtensionBrokerCore`, `ProsperExtensionBroker` | library and executable (:92-101) | the v2 mode (b) XPC broker (#2625) | app-only (it serves a running Prosper) |
| `E2EHost` | executable (:211-219) | test fixture | neither |

`ProsperCore` and `ProsperExtensionKit` are the two SwiftPM **products** today, each in its own path package
(app/Core, app/ExtensionKit, #2667); the kit gets its own repo later.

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
- **Separate target.** No.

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

- **Where.** `Perf` is signposts only and imports only `os` (PA:Perf.swift:1-17). `PerfRecorder` imports AppKit and
  MetricKit and counts `NSApp.windows` (PA:PerfRecorder.swift:1-4, 234-236). It writes to
  `Application Support/Prosper/perf` (:35-43). Its singleton is `PerfRecorder.shared` (:221).
- **Logging.** The subsystem is hard-coded: 20 loggers use `eu.illegible.prosper`, 21 use `com.prosper.app`, and two
  use other names. `Perf.subsystem` is a constant (Perf.swift:6).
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
  and `SystemCommands` (PA:Commands/), `ClipboardMonitor` (PA:Clipboard/ClipboardMonitor.swift:12, AppKit for
  `NSPasteboard`), and the snippet keyboard and expander services (PA:Snippets/SnippetServices.swift:65-312, AppKit
  and CoreGraphics for key events). ProsperCore names what each OS must supply (PC:PlatformServices.swift:10-64).
- **UI.** The clipboard panel (PA:Clipboard/ClipboardPanel.swift, 1,642 lines), the runner panel
  (PA:RunnerPanel.swift) and the snippet fill-in panel (PA:Snippets/SnippetFillInPanel.swift).
- **Storage.** Clipboard history does not use GRDB. `ClipboardStore` is Foundation only.

#### Ledger, forge and transcript reads

- `ExtensionLedger` reads the kit's ledger for the extension host (PA:Extensions/ExtensionLedger.swift:17-469).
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
| AtriumKitLedger (202; A:plugins/built-in/AtriumKitLedger/Ledger.swift:7-202) | read-only ledger questions and a watcher | `ExtensionLedger`, `ExtensionLedgerPaths`, `LiveExtensionLedgerWatcher` (PA:Extensions/ExtensionLedger.swift:17-469) | **Engine**: Ledger |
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
- **The owner lock and the #2378 master move** (PA:EngineOwnerLock.swift:111).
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

- the host context, `EngineHost` and `ToolLocator` (today PA:EngineHost.swift:16-114, step 1);
- settings storage: reads and writes by `SettingsKeys` name on `host.defaults`, without `Preferences.swift`'s AppKit
  accessors (PA:Preferences.swift:3);
- logging (`EngineLog`), `Perf` signposts (PA:Perf.swift:1-17) and the owner lock (PA:EngineOwnerLock.swift:111);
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
| **Launcher** (`ProsperLauncher`) | the Mac services behind ProsperCore's router: `CommandRouter`, `AppIndex`, `FileSearchEngine`, `MenuCommandIndex`, `SystemCommands`, `Quickdirs`, `FileActions` | ApplicationServices (menu commands) | yes (`NSWorkspace`) | the runner panel |
| **Clipboard** (`ProsperClipboard`) | `ClipboardMonitor`, the Mac key source and services for ProsperCore's `ClipboardStore`, `Pasteboard` | none | yes (`NSPasteboard`) | the clipboard panel |
| **Snippets** (`ProsperSnippets`) | the Mac snippet keyboard, library and expander (PA:Snippets/SnippetServices.swift), rich snippets | **Shortcuts** (it shares the event tap, SnippetServices.swift:8) | yes | the fill-in panel, the Snippets pane |
| **Ledger** (`ProsperLedger`) | the read-only ledger reader and watcher (today `ExtensionLedger`) | SQLite3 from the SDK | no | nothing |
| **Control** (`ProsperControl`) | `ControlJSON`, `ControlCommand`, `ControlRegistry` and `ControlServer` as a framework; each started component registers its own commands | none | no | the commands that reach windows (`ControlXray`, `ControlSessions` window parts) |
| **Extensions** (`ProsperExtensions`) | the extension host without panels and views: registry, loader, manifests, grants, audit, feeds, timers, the Lua tier | LuaRuntime, TOMLDecoder, ProsperExtensionKit; it reaches DCH, Terminal, Shortcuts and Clipboard only through kernel ports, when they are started | partly | panels, views, settings panes, the Marketplace window, menu bar items |
| **Stats** (`ProsperStats`), later | `StatsCore` and `SMCKit` (already targets) | IOKit | no | the System Stats panes |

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
- `Engine` (actor): `init(host:components:)`, `start() async throws`, `stop() async`, `role: OwnerRole`,
  `setPaused(_:)`, and a typed accessor per started component (`engine.dch`, `engine.terminal`, ...), nil when that
  component was not started.
- `EngineComponent` (enum): `.dch`, `.terminal`, `.shortcuts`, `.agentPool`, `.launcher`, `.clipboard`, `.snippets`,
  `.ledger`, `.control`, `.extensions`, `.stats`.
- `OwnerRole` (enum): `.owner` or `.follower(ownerPID:)`. See 2.5.
- `SessionBackend`, `BackendInfo`, `BackendSpawn`, `BackendScreen`: the types that exist today
  (SessionBackend.swift:9-80), made public.
- `EngineLog` (protocol): `note(category:message:)` and `error(category:message:)`.
- `Notifier` (protocol): `post(title:body:id:)`. The host implements it.
- `PermissionState` (enum): `.granted`, `.denied`, `.notAsked`, for the TCC checks in 2.4.

DCH:

- `SessionRow` (struct, Sendable): today's `AgentSession` minus UI fields. It uses the same strip rule as the v2
  feed: no `transcript_path` and no `*_session_id`.
- `SessionFeed`: `rows: AsyncStream<[SessionRow]>` and `current: [SessionRow]`.
- `SessionActions`: `start(name:cwd:harness:group:)`, `stop(name:)`, `answer(session:qid:text:)`, and
  `attach(session:mode:) -> BackendSpawn` for a terminal the host renders itself.
- `XrayReader`: `questions(session:)`, `refs(session:)`, `search(session:text:scope:)`.
- `TranscriptReader`: `entries(session:tail:)` and `prs(session:)`, labels and URLs only.
- `PromptReader`: `pending(session:) -> SessionPrompt?` (question, options, an id) and `answer(_:option:)`, which
  re-reads and answers only when the prompt is unchanged, as the island does today (AgentIslandPrompt.swift:1-12).
  Owner only for automatic answers (2.5).
- `SessionEnvContributor` (protocol): `env(forNew:) -> EnvDelta`. AgentPool registers one.

Terminal:

- `TerminalView` (an `NSView`): `init(look: TerminalLook)`, `attach(_ spawn: BackendSpawn, mode: .active|.passive)`,
  `detach()`, `find(_:)`, `screenText() -> String`, `onExit`, `onTitle`. It owns the libghostty surface, the pty, the
  back-pressured drain and the kept-session swap.
- `TerminalLook` (struct): font, size, colours, cursor and scrollback budget. The host maps its own theme into it.
- `TerminalKeep` (class): keeps the recent attaches alive while hidden (Prosper's kept sessions, Atrium's
  `TerminalPool`), with a size limit the host sets.

Shortcuts:

- `KeyCombo` (struct, Codable): key code, modifiers, display name on the current layout.
- `Shortcuts` (class, main actor): `register(_ combo:, id:, action: @escaping () -> Void) -> Registration`,
  `unregister(_:)`, `conflicts(for:) -> [ShortcutID]`. Carbon hotkeys: no permission prompt.
- `KeyTap` (class): a listen-only or filtering event tap for HyperKey and snippet expansion. `permission:
  PermissionState`. It never asks by itself.
- `WindowActions`: `perform(_ action: WindowAction)`, `.leftHalf` to `.center`. Needs Accessibility.

AgentPool:

- `PoolConfig` (struct): directory, port, Keychain service, keeper path, launcher path.
- `Pool` (actor): `init(config:host:)`, `start()`, `quit()`, `status: PoolStatus`,
  `routing: EnvDelta` (the env a new session gets, also offered to DCH as a `SessionEnvContributor`).
- `PoolStatus`, `PoolAccount`: labels and states only. This matches `host.ccpool.status()` today
  (AgentPoolRuntime.swift:342-344): never a token, Keychain id or usage figure.

Launcher, Clipboard, Snippets:

- Launcher: `Launcher.search(_ text:, limit:) -> [LauncherResult]` and `run(_ result:)`, over ProsperCore's router
  and ranker, with app, file and menu-command indexes.
- Clipboard: `ClipboardHistory` with `items: AsyncStream<[ClipboardItem]>`, `pin`, `delete`, `paste(_:)`. Item types
  are ProsperCore's (PC:Clipboard/ClipboardItem.swift).
- Snippets: `SnippetExpander.start()` and `stop()`, the library as ProsperCore's `SnippetStore`.

Ledger, Control, Extensions:

- Ledger: `LedgerReader.questions(project:)` and `LedgerWatcher.changes: AsyncStream<Void>`. Read-only.
- Control: `ControlServer(path:)`, `ControlRegistry.register(_ command:)`, `ControlCommand` with its JSON schema.
- Extensions: `ExtensionHost(services:)`, `discover(in:)`, `enable(_:)`, `disable(_:)`. The panel and view calls are
  a protocol the host implements, or no-ops when it has no panels.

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
| 9 | **Products and public API.** Its own package (or repo) with `public` on the 2.2 types of the kernel, DCH, Terminal, Shortcuts and AgentPool only, one product each plus the umbrella, semantic versions, a changelog, a sample host and CI. Later components are added in minor versions. | M | **No, library only.** | #2645 |
| 10 | **Ledger component.** `ExtensionLedger`'s reader and watcher move to `ProsperLedger`. The extension host reads through it. | S | Partly: one reader for the extension host and any other caller. | new entry |
| 11 | **Session reads in DCH.** One recognizer set: dch's questions and `meta.prs` first, the screen (prompts, PR links) and the transcript tail (files, PRs) as fallbacks, as Atrium's `AtriumStream` does today (A:ARCHITECTURE.md:193-252). | M | Partly: sessions whose dch row has no PRs get them from the transcript. | new entry |
| 12 | **Launcher, Clipboard and Snippets components.** The Mac halves of ProsperCore's seams (#2557, #2559) become three products. The panels stay. Snippets depends on Shortcuts for the tap. | L (three M parts) | **Yes.** The Mac and Windows halves get the same shape, and the services test without panels. | new entry (or three) |
| 13 | **ProsperControl framework** (optional). Split the registry and server from Prosper's commands. Each started component registers its own commands. | M | No, library only. | #2646 |
| 14 | **Extensions component.** The extension host without panels and views. Its calls into other components go through kernel ports. | L | Partly: the host's tests stop needing the app's singletons. | new entry |
| 15 | **More session backends** (optional). tmux, GNU screen and local shells as `SessionBackend`s, from Atrium's sources if the author offers them under GPLv3-compatible terms (A:ARCHITECTURE.md:1492-1566). | L | Partly: Prosper could show tmux and screen sessions. Only if the operator wants them in Prosper. | new entry |
| 16 | **Stats component** (optional). `StatsCore` and `SMCKit` as a product. | S | No: they are already targets. | new entry |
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
change widened the plan to every component in 2.1. The questions below are kept with those answers, and 6-8 are new.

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
