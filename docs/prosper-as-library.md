# Prosper as a library: a design study (#2637)

Status: design study, 2026-12-15 (ledger #2637). No code changes. Base: 3d4009b8.

The question: what would it take to expose Prosper's engine as a Swift library, so that a separate macOS app can
link it and run without Prosper.app? The first such app would be Atrium, an external app signed by its author. It
uses dch sessions, ccpool and the ledger. This is **an additional option**. The extension API v2 plan
([extension-api-v2.md](extension-api-v2.md)) continues as planned, and nothing here changes it.

Path prefixes: `P:` is this repo, `PA:` is `app/Sources/ProsperApp/`, `PC:` is `app/Core/Sources/ProsperCore/`.

**Short answer.** It can be done. The engine is mostly Foundation code, but it sits inside the one `ProsperApp`
executable target and reaches UI singletons, `Bundle.main`, fixed Application Support paths and one shared
`UserDefaults` from many places. A useful first library (sessions, the dch client and X-ray reads) is about five
shippable steps, two of them L. The Account Pool can follow as a second product. The extension host and the Lua
tier should stay in the app. Two processes on one Mac need a strict single-owner rule (section 2.5). Without it they
would fight over dch masters, the dch config file, port 8790 and the Keychain.

**Name clash.** `ProsperCore` is taken. It is the platform-neutral package for the Windows work (#2557,
P:app/Core/Package.swift:4-25), and the app already links it (P:app/Package.swift:71, 136). This doc calls the
proposed engine library **ProsperEngine**.

## 1. Inventory

### 1.1 Targets today

`app/Package.swift` declares these targets:

| Target | Kind | What it is | Engine or UI |
| --- | --- | --- | --- |
| `ProsperApp` | executable (P:app/Package.swift:116-158) | everything else: about 390 Swift files, engine and UI mixed | both |
| `ProsperExtensionKit` | library product of the path package app/ExtensionKit (#2667) | the v2 wire types and client, Foundation only | engine, already separate |
| `LuaRuntime`, `CLua` | library targets (:103-114) | the Lua 5.4 VM and its Swift wrapper | engine, already separate |
| `CCPoolKeeperCore`, `CCPoolKeeper` | library and executable (:189-196) | holds the pool proxy's socket across a relaunch | engine, already separate |
| `ProsperHelperProtocol`, `ProsperHelper` | library and root daemon (:162-184) | lid sleep and fan control | app-only (system tier) |
| `StatsCore`, `SMCKit` | library targets (:212-229) | system monitor readers | not engine for this study |
| `ProsperCore` | local package with a product (P:app/Core/Package.swift:24-26) | launcher logic and settings keys, cross-platform | shared base, already separate |
| `E2EHost` | executable (:201-207) | test fixture | neither |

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

## 2. Shape

### 2.1 Products

ProsperEngine would be a separate package beside `app/Core`. That way an outside app resolves none of MLX, Sparkle,
GRDB or llama, as ProsperCore already does (P:app/Core/Package.swift:9-12).

| Product | Contains | Depends on |
| --- | --- | --- |
| **ProsperEngine** | the backend interface, `DchCommand`, the session model and its feed, dch actions, X-ray reads, the host context, the ownership lock, `Perf` signposts | ProsperCore (settings keys), Foundation, Darwin, `os` |
| **ProsperPool** (optional) | the Account Pool store, service, proxy, routing and keeper link, with no pane | ProsperEngine, CCPoolKeeperCore, Security, Network |
| **ProsperControl** (optional, later) | `ControlJSON`, `ControlCommand`, `ControlRegistry`, `ControlServer` as a framework, with no Prosper commands in it | Foundation |
| `ProsperExtensionKit` (exists) | the v2 wire types and client | Foundation |

There is no **ProsperXray** product. X-ray is a dch client, not an index, so its reads belong in ProsperEngine. A
separate product would hold about four files.

### 2.2 Public API (minimal, by type)

ProsperEngine:

- `EngineHost` (struct): what the host app supplies. See 2.4.
- `Engine` (actor): `init(host:)`, `start() async throws`, `stop() async`, `role: OwnerRole`.
- `OwnerRole` (enum): `.owner` or `.follower(ownerPID:)`. See 2.5.
- `SessionRow` (struct, Sendable): today's `AgentSession` minus UI fields. It uses the same strip rule as the v2
  feed: no `transcript_path` and no `*_session_id`.
- `SessionFeed`: `rows: AsyncStream<[SessionRow]>` and `current: [SessionRow]`.
- `SessionActions`: `start(name:cwd:harness:group:)`, `stop(name:)`, `answer(session:qid:text:)`, and
  `attach(session:mode:) -> BackendSpawn` for a terminal the host renders itself.
- `XrayReader`: `questions(session:)`, `refs(session:)`, `search(session:text:scope:)`.
- `SessionBackend`, `BackendInfo`, `BackendSpawn`, `BackendScreen`: the types that exist today
  (SessionBackend.swift:9-80), made public.
- `EngineLog` (protocol): `note(category:message:)` and `error(category:message:)`.

ProsperPool:

- `PoolConfig` (struct): directory, port, Keychain service, keeper path, launcher path.
- `Pool` (actor): `init(config:host:)`, `start()`, `quit()`, `status: PoolStatus`,
  `routing: EnvDelta` (the env a new session gets).
- `PoolStatus`, `PoolAccount`: labels and states only. This matches `host.ccpool.status()` today
  (AgentPoolRuntime.swift:342-344): never a token, Keychain id or usage figure.

Anything not listed stays `internal`.

### 2.3 What stays app-only

The Agents window, the island panel, X-ray drawers, terminals (libghostty), settings panes and themes. The extension
host, the Lua tier and the Marketplace. Hotkeys, event taps, HyperKey, Accessibility and the menu bar. The phone
server on port 8771 (`DchSessionServer`) and its Tailscale owner check. MLX, llama, autocomplete, snippets and
clipboard. Sparkle. `PerfRecorder`. The privileged helper. `Preferences.swift` with its AppKit accessors.

### 2.4 What the host app supplies

```swift
public struct EngineHost: Sendable {
    public var storageRoot: URL          // replaces Application Support/Prosper
    public var defaults: UserDefaults    // replaces Preferences.defaults
    public var log: any EngineLog        // replaces hard-coded Logger subsystems
    public var signpostSubsystem: String // replaces Perf.subsystem
    public var tools: ToolLocator        // dch, CCPoolKeeper, ccpool-launch; replaces Bundle.main lookups
    public var ownerLock: URL            // see "Single owner" below
}
```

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
  today (AgentIslandController.swift:372-382), becomes `engine.setPaused(_:)`, and the host calls it.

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
| Perf, logs | anyone | Each host has its own folder and subsystem. |

**The rule.** One process per user is the **session owner**. It holds an exclusive `flock` on
`~/.local/state/prosper-engine/owner.lock` (a path both apps can reach without a group container), and writes its pid,
bundle id and engine version into it. Only the owner moves masters, writes the dch config and answers prompts. Every
other engine runs as a **follower**. It reads feeds, runs its own actions and never does the owner-only work. When the
owner exits, the lock is released and a follower may take it at its next start, or within a set time. Prosper.app is
always the owner if it is running. A library host then shows "Prosper is managing sessions". The pool is not part
of this lock. It is separated by storage root, port and Keychain service, as the table says.

This also helps Prosper by itself. Today a dev build and an installed build can both move masters. The
single-instance guard only covers one bundle id (PA:main.swift:30-38).

## 3. Effort

Sizes as in extension-api-v2 §10: S ≤ 1 day, M 2-5 days, L more than a week. Each step ships on its own, with no
behaviour change for Prosper users.

| # | Step | Size | Helps Prosper alone? |
| --- | --- | --- | --- |
| 1 | **Host context.** Add `EngineHost` inside ProsperApp. Route the engine's Application Support paths, `Bundle.main` tool lookups, logger subsystems and `Preferences.defaults` reads through it. Today's values are the default. | M | **Yes.** Tests set one context instead of many seams and `XCTestCase` checks (for example AgentPoolRuntime.swift:316, AgentIslandController.swift:2159). |
| 2 | **Split pure from UI in shared files.** Move `AgentSession`, the poller and `DchCommand` out of the UI files. Move the island's feed out of `AgentIslandController` into a `SessionFeed` the controller observes. Drop `SessionBackend`'s references to UI types. | L | **Yes.** Smaller main-actor surface, tests without AppKit, and one feed shared by the island, the Agents window and v2 `sessions.changed` (extension-api-v2 §4 "Sources"). |
| 3 | **Single-owner lock.** Owner and follower roles, as in 2.5. Prosper is always the owner. | S | **Yes.** It guards against two Prosper builds. |
| 4 | **ProsperEngine target in the package.** An internal target that ProsperApp depends on, holding step 2's files plus the X-ray readers and `Perf`. No product yet. | L | **Yes.** It compiles and tests without MLX or AppKit, so it builds faster. |
| 5 | **ProsperPool target.** The `AgentPool/` folder minus the pane and the views. `production()` becomes a `PoolConfig` that Prosper builds. | M | Partly: it makes the existing folder guard a compile-time boundary. |
| 6 | **Products and public API.** Its own package (or repo) with `public` on the 2.2 types only, semantic versions, a changelog, a sample host and CI. | M | **No, library only.** |
| 7 | **ProsperControl framework** (optional). Split the registry and server from Prosper's commands. | M | No, library only. |
| 8 | **Support load.** API stability across Prosper releases, and bug reports from another app's process. | ongoing | No. |

Steps 1 to 4 are worth doing for Prosper even if no library ships. They are the same seams the v2 host data API
needs. Steps 6 to 8 are the real cost of a library, and they never end.

## 4. Alternatives compared

- **Library.** The app links ProsperEngine (and ProsperPool), and Prosper.app need not be installed.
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
| Prosper's work | steps 1-8 | v2 phases 1-8 (already planned) | v2 plus a headless mode (M) and a default extension set | (b) plus installer signing and an uninstall story (M) |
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

1. **Do we take steps 1-4 now, whatever happens to the library?** Recommended: **yes**, after v2 phase 1d. They help
   Prosper's tests and build times, and they give the v2 feeds one session source. They commit us to no public API.
2. **Do we publish a library (steps 6-8)?** Recommended: **not yet.** Wait for the author's summary of needs. If it
   is ledger, kit and sessions, section 5 and v2 mode (b) cover it. Publish only if the author needs their own
   signing or capabilities that Prosper's team cannot hold.
3. **Library name.** `ProsperCore` is taken by the platform-neutral package. Recommended: **ProsperEngine**, with
   **ProsperPool** as the only optional add-on.
4. **Which process owns sessions when both run?** Recommended: **Prosper.app always**, through the owner lock in
   2.5. A library host runs as a follower and shows that Prosper is managing sessions.
5. **Licence for a linking app.** Recommended: **keep GPLv3** for the library, as for the SDK, and tell the author
   early that a linking app must be released under GPLv3-compatible terms. If that does not suit them, mode (b)
   over the raw JSON envelope without the SDK is the alternative. Have a lawyer confirm this before anyone relies
   on it.
