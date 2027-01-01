# Extension API v2: native extensions, a typed host data API, and Lua live panels

Status: design, 2026-12-15 (ledger #2617). The ExtensionKit spike is #2618 and Lua live panels are #2619.
Driving client: Atrium, an externally developed native board of dch sessions, questions, PRs and files.

Path prefixes: `P:` is this repo and `PA:` is `app/Sources/ProsperApp/`. `A:` is the Atrium tree, read as data at
the revision the research report #2616 used. The spike #2618 (2026-12-15, macOS 27.2.1, Xcode 27.3) built and launched
a throwaway host and sample app on a Mac and settled every item that was marked TO VERIFY IN SPIKE. Each now reads
**VERIFIED**, **PARTLY VERIFIED** or **DIFFERENT**, with its finding and what it changes in this design.

## 1. Goals and non-goals

Goals:

1. Third-party extensions can ship rich native GUIs without loading third-party code into Prosper's process. That
   process holds Accessibility, event taps and the ccpool proxy (P:extensions.md:418-419, 582).
2. One typed host data API serves both tiers: Lua gets it as `host.*` plus events, and native extensions get it over
   XPC.
3. Every dch action is available (read feeds, answer, terminal attach, start and stop), and each sits behind a grant
   the user can see and revoke.
4. Lua extensions get live, extension-owned panels.
5. Atrium's board appears inside Prosper with read-only feeds as early as possible (phase 1).

Non-goals:

- No change to v1 Lua extensions. Every `extension.toml` with `api_level` 1 (P:extensions.md:73-75) loads and
  behaves exactly as today. That includes `host.dch.sessions()`, which keeps returning `{name, alias, active}` with
  no grant (PA:Extensions/LiveExtensionHostServices.swift:979-987, PA:Extensions/ExtensionHostAPI.swift:1709-1719).
- No in-process native plugins (dylibs or bundles loaded into Prosper).
- No webviews for third-party extensions: they get no web view inside Prosper. Prosper's own browser pane is not an
  extension's.
- No host-side copy of a third party's layout engine or look. Atrium keeps its own SwiftUI.
- Native extensions never get the Lua system tier (`host.shell.run`, `host.process.run`,
  P:extensions.md:419). They get the grants below and nothing more. The one route to system-tier power is the
  resident helper behind the explicit `system.helper` grant (section 9).

## 2. Tiers

| Tier | Runs where | UI | Data | Declared by |
| --- | --- | --- | --- | --- |
| **Lua** (v1, unchanged) | in-process Lua 5.4 VM, sandboxed, with budgets (P:extensions.md:201-209) | snapshot views (PA:Extensions/ExtensionView.swift:10-20) in one shared panel (PA:AppDelegate.swift:229-243) | `host.*` by trust tier | `extension.toml`, `api_level = 1` |
| **Lua v2** | same VM | v1 plus **live panels** (section 8) | v1 plus the **host data API** (section 4) behind grants | `extension.toml`, `api_level = 2` |
| **Native, mode (a) hosted** | its own sandboxed ExtensionKit process | SwiftUI scenes hosted in Prosper surfaces (section 3) | the host data API over XPC, behind grants | the appex's `Info.plist` (below) |
| **Native, mode (b) own windows** | the extension's own app process, an ordinary signed app that need not be sandboxed | the app's own windows, drawn however it likes | the same host data API over Prosper's XPC Mach service (section 3), behind the same grants | the app's `Info.plist`: the same `ProsperExtension` dict at its top level, without `scenes` |

**Two equal native modes.** Mode (a) puts ExtensionKit scenes inside Prosper's windows. Mode (b) lets the
extension's own app keep its own windows and connect to Prosper over XPC. Neither is a fallback: an author may use
Prosper's windows through ExtensionKit, or go fully their own way. Both modes get the same v2 protocol (section 4),
the same grants, the same audit log, the same terminal streams (section 5) and the same resident helper rules
(section 9). **One extension can use both**, for example a hosted tile plus its own main window. Both halves carry the
same `id` and team id and form one record, like the Lua and native halves below.

**The native manifest** is the appex's own `Info.plist`, so the host can read it without launching the extension:

```xml
<key>EXAppExtensionAttributes</key>
<dict>
  <key>EXExtensionPointIdentifier</key><string>eu.illegible.prosper.ui</string>
  <key>ProsperExtension</key>
  <dict>
    <key>id</key><string>io.github.example.board</string>        <!-- same id space as extension.toml -->
    <key>api_level</key><integer>2</integer>
    <key>min_prosper</key><string>2.300.0</string>
    <key>grants</key><array><string>feed.sessions</string><string>terminal.read</string></array>
    <key>scenes</key>
    <array>
      <dict><key>id</key><string>panel.board</string><key>title</key><string>Board</string>
            <key>size</key><string>900x600</string><key>hotkey</key><string>ctrl+opt+space</string></dict>
      <dict><key>id</key><string>xray-tab</string><key>title</key><string>Board</string></dict>
    </array>
  </dict>
</dict>
```

`eu.illegible.prosper` is Prosper's bundle id (P:scripts/Prosper.entitlements, keychain group). Each scene's `id`
prefix names its extension point (section 3). The host reads `grants` before the first launch and shows them in the
enable sheet.

**One extension in both tiers.** A Lua extension can name its native half in its manifest:

```toml
[extension]
id = "io.github.example.board"
[extension.host]
api_level = 2
[extension.native]
appex = "io.github.example.Board.ProsperUI"   # the appex bundle id
team_id = "ABCDE12345"                        # see below
```

`team_id` must match the appex's signature. For a Marketplace listing (route 1, section 7) that is Prosper's own
team, since the Marketplace signs every native extension; the Marketplace fills the field in and the author leaves it
out. For a local side-load of the author's own build (route 2, section 7) it is the team of that build's own
signature, which Prosper records at side-load (an ad-hoc build has none, and Prosper records its `cdhash` instead).
(built, #2658, mode (b): Add an App… refuses an app whose signing team or bundle id differs from the installed Lua
half's `[extension.native]` `team_id` or `app`/`appex`, naming what differs, PA:Extensions/ExtensionModeBEnableSheet.swift
`ModeBAddFlow.candidate`, `ModeBAddFlow.nativeMismatch`; a Lua half installed or updated after the app is checked the
same way against the identity recorded at add and refused with the same words before anything is copied,
PA:Extensions/ExtensionRegistry.swift `nativeHalfRefusal`; with no `[extension.native]` the halves join and the Trust
step's grants section lists the union, so only the person's pick and the sheet stand between. A native-only app's
team, or its `cdhash` when ad-hoc, is recorded at add and the XPC peer check pins exactly that identity. Add an App…
also refuses an `api_level` above `ExtensionLoader.supportedNativeAPILevel` or a `min_prosper` above the running
Prosper, with the Lua manifest's comparison and words, `ModeBAddFlow.hostRefusal`, `ExtensionLoader.hostMeets`.)

When both halves carry the same `id` and the team id matches the signature, Settings → Extensions shows **one
record**. That record has one Trust switch, one grant set and one audit trail. The Lua half supplies commands,
keybindings, settings rows and X-ray refs. The native half supplies the scenes. Either half can be missing: a Lua-only
v2 extension is normal, and so is a native-only one, whose record comes from its `Info.plist`. Grants a half asks for
but the other does not still belong to the one record, and the enable sheet lists their union. (built, #2658, mode
(b): the app's `ProsperExtension` dict is kept with its identity in ModeBIdentityStore (`ModeBNativeManifest`,
PA:Extensions/ExtensionModeBEnableSheet.swift); with no Lua half it is a native-only record with its own row, Trust and
grants, unknown grant names listed as issues (PA:Extensions/ExtensionsSettingsView.swift `NativeAppRow`,
PA:Extensions/ExtensionRegistry.swift `nativeOnlyRecords`, `setNativeTrust`); with one, the Lua record's Trust is the
switch and its grant set is the union (`grantHolder(for:)`), kept across an update of the Lua half.
Uninstalling the Lua half leaves the native-only record with the app's grants; Remove App leaves the Lua record with
its own. The same union is what the Lua feeds hold (`reconcileLuaFeeds`, re-run when the identities change) and what
`ctl extensions.grants`, `revoke` and `list` show, native-only records included (PA:Control/ControlExtensions.swift
`subject`, `rows`).) A Lua half that first joins an app connected on its own starts with nothing: the app's grants,
ledger file and stored trust are reset, so the record waits for Trust and each grant is asked or switched on again
(built, #2665, PA:Extensions/ExtensionRegistry.swift `installLocal`).

## 3. Native extension points (ExtensionKit)

**The pieces:**

- **Host.** Prosper declares one `AppExtensionPoint` with id `eu.illegible.prosper.ui` (item (d)). It finds extensions
  with `AppExtensionPoint.Monitor` on macOS 26 and later, which also reports how many wait for approval (item (e)),
  and with `AppExtensionIdentity.matching(appExtensionPointIDs:)` (macOS 13, deprecated in 26) before that. It hosts
  each scene in an `EXHostViewController` whose
  `configuration` is `EXHostViewController.Configuration(appExtension:sceneID:)`. The host's delegate opens the
  scene's `NSXPCConnection` (`makeXPCConnection()`).
- **Extension.** It conforms to `AppExtension`. Its `configuration` is an `AppExtensionConfiguration` that accepts
  the XPC connection and exports the extension's side of section 4. Its `body` is an `AppExtensionScene` made of
  `PrimitiveAppExtensionScene(id:)`, one per scene id.
- **SDK.** A small Swift package, `ProsperExtensionKit` (a separate repo, GPLv3 like Prosper (P:LICENSE:1-2)),
  carries the Codable message types of section 4, a client actor, and a `ProsperTerminalStream` helper. Prosper
  depends on the same message types. Built in-repo as app/ExtensionKit (#2623, #2667); its typed calls (#2672):
  - `ProsperExtensionClient`: one wrapper per op the host serves. Feeds: `sessionsList`, `sessionsHistory`,
    `questionsList`, `prsList`, `refsList`, `ledgerQuestions(project:state:)`, `ledgerProjects`, `ccpoolStatus`.
    Actions: `questionsAnswer(session:qid:text:)`, `sessionsStart(name:cwd:harness:group:)`,
    `sessionsStop(name:)`, `sessionsRevive(name:)`, `sessionsRead(name:recent:)`, `helperSend(_:)`. Files:
    `filesClose(handle:)`. Terminal: `terminalAttach`, `terminalAck`, `terminalInput`, `terminalFocus`,
    `terminalResize`, `terminalDetach`. Each takes and returns the section 4 and 5 shapes as Codable types
    (`AnswerArgs` / `AnswerDelivered`, `SessionStartArgs`, `SessionStopped`, `LedgerQuestions`, `HelperSent`,
    `TerminalAttachArgs`, `TerminalSize`, `TerminalFocus`, `TerminalWritten`, `TerminalAcked`, `TerminalOutput`, ...);
    `call(_:args:)` stays for raw JSON. `panel.open` / `panel.close` have no wrapper: the host serves no handler for
    them yet (mode (a) scenes wait for #2627/#2628).
  - `ProsperExtensionSession`: `open(path:session:)` / `close(_:)` for files (#2668, #2675), a typed
    `call(_:_:as:)` with any of the types above, and `attachTerminal(session:cols:rows:mode:)`, all with the
    session's state checks and failed-send count.
  - `ProsperTerminalStream`: an actor over one attached stream. `attach(client:session:cols:rows:mode:)` runs
    `terminal.attach` and routes that stream's `terminal.output` and `terminal.resync` pushes (sent outside any
    subscribe) to its `updates`, decoded and in order, including output the host pushed before the attach reply
    arrived (the client holds an unknown stream's pushes while an attach is in flight, at most
    `heldMax`). It owns the section 5 credit: it acks every received byte once `ackEvery` (256 KiB, a quarter of the
    1 MiB the host lets go unacknowledged) are pending, in one `terminal.ack`, and keeps acking across a resync (the
    host keeps its count across a reattach); `ack()` flushes early. An ack answered `not_found` (the session's client
    exited) ends it. `input(_:)`, `focus(_:)`, `resize(cols:rows:)` and `detach()` send the stream's own ops;
    `detach()` ends `updates` even when the host refuses it.

**Spike results (#2618, macOS 27.2.1, Xcode 27.3, SDK 27.3).** The host was an unsandboxed AppKit app with its own
bundle id. The sample app carried a sandboxed SwiftUI appex with two scenes, a counter and a text field. Every window
was offscreen, ordered back, and never key; the host app never activated.

- (a) **VERIFIED, with a split.** `EXHostViewController`, its `Configuration(appExtension:sceneID:)`, `AppExtension`,
  `PrimitiveAppExtensionScene` and `AppExtensionIdentity.matching` are macOS 13. `AppExtensionPoint`, its
  `@AppExtensionPoint.Definition` builder and `AppExtensionPoint.Monitor` are macOS 26.0 (SDK 27.3 swiftinterface).
  A host and an appex with deployment target 15.0, with the point definition inside `@available(macOS 26.0, *)`,
  build and run. Prosper's macOS 15 floor (P:app/Package.swift:18-19) therefore stays. Not run on macOS 15 itself:
  whether macOS 15 reads the generated point file (`EXVersion` 2, item (d)) is open, so phase 1a2 checks it on a
  macOS 15 machine and, if it fails, shows hosted scenes on macOS 26 and later only. Mode (b) has no such limit.
  Atrium targets macOS 26 (A:README.md:9).
- (b) **DIFFERENT.** The sandboxed appex ran in its container (home `~/Library/Containers/<appex id>/Data`; a listing
  of `/Users/Shared` was refused). An appex signed **without** `com.apple.security.app-sandbox` is dropped by the
  deprecated `matching`, but `AppExtensionPoint.Monitor` still returns it, and it hosts and runs **unsandboxed**
  (home is the user's home; `/Users/Shared` readable). ExtensionKit does not enforce the sandbox. **Consequence:**
  Prosper checks it. Before it hosts an appex, it reads the appex's signed entitlements
  (`SecCodeCopySigningInformation`, the entitlements dictionary) and refuses one without
  `com.apple.security.app-sandbox` = true, with the reason "not sandboxed". Section 6's "never exposed" list rests on
  this check.
- (c) **VERIFIED.** The host had no entitlements at all (Prosper has no app-sandbox key,
  P:scripts/Prosper.entitlements). It declared the point and hosted both scenes.
- (d) **VERIFIED, with one build step.** Xcode writes the point file only when `EX_ENABLE_EXTENSION_POINT_GENERATION
  = YES`: its "ExtensionPointExtractor" step runs `exutil extract-extension-points` over the Swift const values and
  writes `Contents/Extensions/<Module>.appexpt`. That file is a small binary plist:
  `{"eu.illegible.prosper.spike.ui": {EXExtensionPointName: "ui", EXPresentsUserInterface: true,
  EXRequiresEnhancedSecurity: false, _EXScopeRestriction: "none"}, EXVersion: 2}`. LaunchServices registered the point
  ("Type: 3rd party", parent bundle the host) when the host was registered and launched. A SwiftPM build has no such
  step, so `bundle.sh` copies a checked-in `Prosper.appexpt` (generated once with `exutil`, or written with `plutil`)
  into `Contents/Extensions/` before it signs the app (P:scripts/bundle.sh:190-213). `_EXScopeRestriction` must be
  `none` (`Scope(restriction: .none)`), or only the host's own appexes can bind.
- (e) **DIFFERENT.** A third-party app's appex is discovered but not returned until the user approves it:
  `AppExtensionPoint.Monitor` reported `unapprovedCount` 1 and no identities, and `matching` returned nothing.
  `pluginkit -e use` marks the plug-in elected but does not approve it. An appex inside the **host's own** bundle
  needed no approval. Registration also depends on quarantine (section 7, "Marketplace-delivered apps"): an app copied
  to `~/Applications` without quarantine had its appex registered by LaunchServices; a quarantined copy did not.
  **Consequence:** the enable sheet (section 6) embeds `EXAppExtensionBrowserViewController`, so the system approval
  and Prosper's grants happen in one sheet, and Settings → Extensions shows "Waiting for approval" from the monitor's
  `unapprovedCount`. Hosting a third-party appex **after** approval was not run, because approval needs a user click
  and this machine was in use; phase 1a2 starts with that one check. Mode (b) needs no system approval.
- (f) **VERIFIED.** One appex served `panel.counter` and `tile.second`. Both hosts talked to the same extension
  process (one pid in both replies). One point, `eu.illegible.prosper.ui`, serves every surface; the fallback of one
  point per surface is dropped.
- (g) **VERIFIED.** One `EXHostViewController` was a window's `contentViewController`; a second sat in a SwiftUI
  hierarchy (`NSHostingView` → `VStack` → `NSViewControllerRepresentable`) inside an `NSPanel` with
  `.nonactivatingPanel`. Both activated (`hostViewControllerDidActivate`) 131 to 162 ms after `configuration` was set,
  with the app inactive and neither window key. The remote content is an `NSRemoteView`. Resizes reached the scene's
  `GeometryReader` within 6 ms (window 480x320 → 700x500 gave 480x288 → 700x468, the content below the title bar).
  An appex launched for the first time after it was re-signed took 2.7 s instead, so the 5 s placeholder rule below
  holds.
- (h) **PARTLY VERIFIED.** `makeFirstResponder` on the host view succeeds (the first responder is `_EXHostView`), even
  though that view reports `acceptsFirstResponder` false. Key events sent in-process (`NSWindow.sendEvent`) to a window
  that is **not key** did not reach the scene's text field; the same event reached a host text field. A key window
  was not tried, because the spike never makes a window key on a machine that is in use. **Consequence:** the panel rule
  stays: a click or the hotkey makes the panel key and the host view first responder. Phase 1c checks typing into a
  key panel and that Esc reaches the host first.

**Lifecycle seen in the spike.** When the extension process dies, the host gets
`hostViewControllerWillDeactivate(_:error:)` with `com.apple.extensionKit.errorDomain` code 15 ("Extension process …
exited"), and `EXHostViewController`'s `placeholderView` shows again. That is the trigger for the "stopped"
placeholder and the relaunch budget below. The XPC envelope of section 4 worked both ways over `makeXPCConnection()`:
the host's echo was answered in under 1 ms, and the scene pushed `hello`, `appear` and `size` events to the host.

Prosper ships no app extension today. At BASE a `git grep` finds no `.appex`, no WidgetKit target and no
`ProsperWidgets`. The build is SwiftPM plus `scripts/bundle.sh`, which signs nested code itself
(P:scripts/bundle.sh:148-213). Prosper only **hosts**, so its build gains at most the point declaration of item (d).
The spike's sample appex is built with `xcodebuild`, which `build.sh` already invokes (P:scripts/build.sh:90-95).

### Mode (b): own windows over Prosper's XPC service

Decided 2026-12-15: this is a first-class mode, not only the fallback for spike (e). It has no ExtensionKit unknowns.
A mode (b) app is an ordinary signed app and is not required to be sandboxed; only the grants gate what it gets from
Prosper.

- **The service.** Prosper listens on one XPC Mach service, `eu.illegible.prosper.extensions`. Each connection
  exports the same `send(_ envelope:reply:)` method as a hosted scene (section 4) and carries pushes the same way.
  **VERIFIED, through a broker.** Prosper is started by the user, not by launchd, so the app process cannot own a
  launchd Mach name. The spike shipped a tiny broker executable in the bundle with a launch agent plist at
  `Contents/Library/LaunchAgents/<label>.plist` (`BundleProgram` = the broker, `MachServices` = the name) and
  registered it with `SMAppService.agent(plistName:)`. Status went from 3 (not found) to 1 (enabled) with no user
  approval, and launchd started the broker on the first lookup. The running app opens an `NSXPCListener.anonymous()`
  and checks its endpoint in with the broker; a client asks the broker for the endpoint and then connects straight to
  the app. `unregister()` removed the job. The broker hands out the endpoint only, so it needs no grants logic; in
  Prosper it accepts `checkIn` only from a peer that meets Prosper's own designated requirement: Prosper's bundle id
  (`identifier "eu.illegible.prosper"`) and Prosper's own leaf certificate (`certificate leaf = H"<sha1 of Prosper's
  signing certificate>"`), not only the team. With route 1 (section 7) every Marketplace extension is signed under
  Prosper's team, so a team-only requirement would let a same-team extension check in as the host. Route 1 signs
  extensions with a dedicated certificate (section 7), so the leaf pin alone refuses an extension's `checkIn`; the
  `identifier` pin, with the Marketplace refusing any id under `eu.illegible.prosper.*`, is defence in depth. The pin
  is computed by `bundle.sh` from the signing identity at signing time, never checked in, since it changes when
  Prosper's certificate is renewed. A sandboxed client would still
  need the `com.apple.security.temporary-exception.mach-lookup.global-name` entitlement for the name (not run: the
  spike's client was unsandboxed, as mode (b) allows).
- **Verifying the peer.** On every new connection Prosper reads the peer's audit token, not its pid, and checks the
  peer's code against the requirement `anchor apple generic and certificate leaf[subject.OU] = "<team_id>"` plus the
  app's bundle id from the record (the Marketplace listing or the enable sheet's record, section 7). A peer that
  matches no enabled record is refused before any op runs. **VERIFIED:** `NSXPCConnection.setCodeSigningRequirement`
  (macOS 13), called in `listener(_:shouldAcceptNewConnection:)` before `resume()`, does it; the system checks the
  peer itself, and Prosper needs no private audit token read (the SDK has no public `auditToken`). With
  `anchor apple generic and certificate leaf[subject.OU] = "<team>" and identifier "<bundle id>"`, the Apple
  Development signed sample was accepted, while an ad-hoc signed copy and the same sample checked against another team
  id were refused: the connection was invalidated right after it opened and no message reached the host's object. The
  refused client sees only "interrupted" and "Couldn't communicate with a helper application", so the SDK reports
  "refused" after three failed sends in a row and stops retrying. With route 1 every Marketplace
  extension carries Prosper's team, so the `identifier` clause is the only thing that separates one extension from
  another; the Marketplace keeps `app_bundle_id` and `appex_bundle_id` unique across listings and refuses any id in
  Prosper's own namespace (`eu.illegible.prosper.*`) (section 7). For an ad-hoc local side-load (section 7, route 2)
  the requirement pins its code directory hash instead (`cdhash H"<hash>"`), recorded at side-load.
- **Lifecycle.** Grants, scopes and the audit trail belong to the record, not the connection, so they persist across
  reconnects. When Prosper quits or restarts, the connection is invalidated: the SDK client reconnects with backoff
  (1 s doubling to 30 s) and resubscribes, and the host resends each feed's whole state. Terminal streams end as in
  section 5 ("the extension dies") and the app reattaches. When the app quits, Prosper treats it as the extension's
  death (section 5). Prosper never launches the app itself. **VERIFIED:** when the spike host quit, the client got
  `interruptionHandler` then `invalidationHandler`; it retried after 1, 2, 4 and 8 s (the broker answered "no
  endpoint" while the host was down), reconnected to the relaunched host on the 8 s retry, and reset its backoff.
  Because the wait can reach 30 s, the broker also pushes "host is back" to clients waiting on it, so they reconnect
  at once.
- **Focus.** The terminal focus gate (section 5) uses the app's own key window in place of the hosted scene's: the
  app sends `terminal.focus` and Prosper also checks that the app is frontmost. The check compares the pid of the
  process that opened the XPC connection, so an app whose connection is opened by a helper process never goes active:
  open it from the app itself (#2662).

**Rules for every point.** The host draws the chrome named below. The scene draws everything inside it. A scene that
has not connected within 5 s, or whose XPC connection drops, gets a host placeholder ("<title> stopped. Reload")
instead. The host relaunches the scene at most 3 times in 60 s before it gives up. Scenes never take a window
front or key by themselves. Only a user action (a click, a hotkey) moves focus into them. Esc always reaches the
host first when the scene is a panel, so a panel can always be closed.

| Point (scene id prefix) | Size | Lifecycle | Focus and keyboard | Host draws |
| --- | --- | --- | --- | --- |
| **Panel** `panel.<name>` | its own window; default from `size`, min 320x240, user-resizable, frame saved per scene | created on the first open (hotkey, launcher command `Open <title>`, menu), kept alive while open, and torn down 30 s after close | key only after a click or the hotkey. The `hotkey` toggles show and hide (Quake style: optional anchor and display). Esc closes | the window frame, title, close button and the "stopped" placeholder |
| **Board tile** `tile.<name>` | a pane in Agent Sessions' split layout (PA:AgentWindow/AgentPaneLayout.swift:1-4); min 240x160 | lives while its pane is in the layout and the window is open (PA:AgentWindow/AgentsWindow.swift:6-8) | focus moves with the panes' own focus keys. The host's pane shortcuts win | the pane header (title, close, the pane menu) |
| **X-ray tab** `xray-tab` | the drawer's bottom pane, full width (PA:AgentWindow/XrayPanel.swift:2705-2711) | created when the tab is first chosen and kept while the drawer is open. It gets `context.session` = the drawer's session, pushed again when that changes | clicking into the tab focuses it. Tab and Shift-Tab leave it | the tab strip entry beside PRs, Questions, Schedules, Agents and Shells |
| **Sessions sidebar section** `sessions-section` | the sidebar's width, height from the scene's ideal size capped at 240 pt | lives while the sidebar is shown. It is hidden in mini mode (PA:AgentWindow/AgentsWindow.swift:36-38) | not focusable by arrow keys. A click focuses it | a collapsible section header with the title |
| **Settings page** `settings` | the Settings detail column | created when the page is selected and torn down when the user leaves it | normal tab order | the sidebar entry under the extension's record, plus a fixed host footer with the grant list and Revoke buttons, so the scene can never hide them |

## 4. The host data API

There is one protocol, version 2, defined once in `ProsperExtensionKit` as Codable types.

**On the wire (native).** Each direction exports one `@objc` method on the XPC connection,
`send(_ envelope: Data, reply: (Data) -> Void)`. The envelope is JSON:

```
{"v":2, "id":"<uuid>", "op":"sessions.list", "args":{...}}
```

The reply is `{"id", "ok":true, "result"}` or `{"id", "ok":false, "error":{"code","message"}}`. Pushes travel the
other way as `{"v":2, "event":"sessions.changed", "seq":N, "data":{...}}`. One generic method keeps versioning in the
JSON rather than in `NSXPCInterface` selectors. Codes: `not_granted`, `out_of_scope`, `rate_limited`, `too_large`,
`not_found`, `failed`, `unsupported`. A native extension subscribes with `{"op":"subscribe","args":{"events":[...]}}`.

**In Lua.** The same ops are `host.feed.*` and `host.act.*` functions. Pushes are `[[contributes.events]]` handlers
with the same names and payloads, like the v1 event table (P:extensions.md:222-239). A Lua call made without its
grant returns `nil, "not_granted"`, the same pattern as today's refused calls (P:extensions.md:425).

**Sources.** Prosper already holds every source, so the API adds no new dch polling:

- the island's `dch --ls-json --follow` stream (PA:AgentIsland/SessionFeed.swift, `SessionFeed.start`; the rows
  the feeds read are `SessionFeed.rowData()`), parsed by `AgentIsland.followed` (PA:AgentIsland/AgentIslandModel.swift);
- X-ray's `--questions` and `--json` refs reads (PA:AgentWindow/XrayRequests.swift:112, 138;
  PA:AgentWindow/XrayRefs.swift:3-8);
- the pool status (PA:Extensions/ExtensionHostAPI.swift:1720-1723).

### Feeds

| Op / event | Shape | Mode | Grant | Limits |
| --- | --- | --- | --- | --- |
| `sessions.list` / `sessions.changed` | `{rows:[SessionRow]}`, always the whole list | pull, and push on every list change | `feed.sessions` | push coalesced to ≤ 4/s; ≤ 2,000 rows; strings ≤ 4 KB |
| `sessions.state` (event only) | `{name, from, to, reason, at}` | push | `feed.sessions` | ≤ 20/s per extension |
| `sessions.history` / `sessions.history.changed` | `{rows:[{name, title, alias?, cwd, group, harness, ended_at, started_at, end, pinned, agent?:{kind, name}}]}`, always the whole list | pull, and push when the list changed (a session ended, was revived, or the island read History again) | `feed.sessions`, with its scope per row | ≤ 2,000 rows; strings ≤ 4 KB (built, #2670: see "Ended sessions" below) |
| `questions.list{session?}` / `questions.changed` | `{session, questions:[{qid, text, asker, options:[String], asked_at, state}]}` | pull, and push when the stored list changes (an X-ray read or a session's open count moving, #2669) | `feed.questions` | text ≤ 8 KB; ≤ 200 per session |
| `prs.list{session?}` / `prs.changed` | `{session, prs:[{url, repo, number, title, state, mergeable, checks}]}` from the row's `meta.prs` | pull and push | `feed.prs` | ≤ 100 per session |
| `refs.list{session}` / `refs.changed` | `{session, refs:[{kind: file\|pull\|issue\|ticket\|commit\|url, value, defined, count}]}` | pull, and push when a read of that session's refs differs from the last one pushed (#2671) | `feed.files`, with its scope per session | ≤ 500 refs; one call per session per 2 s (built, #2631: PA:Extensions/ExtensionFiles.swift `refsList`, the Refs tab's `--json` read through ControlXray.reader, parsed by XrayRefs.parse; refs into `~/.claude` left out) |
| `files.open{session, path}` | `{session, path, handle}` and a read-only `FileHandle` over XPC (Lua: `host.fs.read` rules, 1 MiB text) | pull | `feed.files` | the path must be one of that session's refs, must exist, and must not be a secret path (P:extensions.md:421); 8 open at once (built, #2631: PA:Extensions/ExtensionFiles.swift `open`; the handle comes back through ProsperExtensionHostXPC `open(_:reply:)`, P:app/ExtensionKit/Sources/ProsperExtensionKit/XPCContract.swift, never over `send`; a handle counts as open until `files.close` names it (#2675, the next row) or its connection ends; a mode (b) app calls it as `ProsperExtensionSession.open(path:session:)`, #2668, which returns the result and the `FileHandle` as a `FileOpenReply`, and gives it back with `ProsperExtensionSession.close(_:)`, which closes the `FileHandle` and sends `files.close`; Lua `host.feed` does not serve it yet) |
| `files.close{handle}` | `{closed: true}` | pull | `feed.files` | built, #2675 (PA:Extensions/ExtensionFiles.swift `close`): `handle` is the id `files.open` answered (`f` and a number, never reused while the app runs); the handle's slot in the 8-open cap is free at once, so the next `files.open` is served without ending the connection. The host keeps no copy of a handle it gave (the reply hands it over), so there is no host descriptor to close: the extension closes its own `FileHandle` (`ProsperExtensionSession.close(_:)` does both; the client's wrapper is `ProsperExtensionClient.filesClose(handle:)`). A connection handler: only a handle given on the same XPC connection is closed; another extension's, this extension's on another of its connections, an unknown id and one already closed (or freed by its connection's end) are `not_found` and change nothing; a missing or empty `handle` is `failed`; over a link with no connection it is `unsupported`. A refusal writes one `refused` audit line as `files.open`'s do; a close that frees writes none |
| `ledger.questions` / `ledger.changed` | `{questions:[{id, project, text, body, asked_at, state, session?}]}` (`body` #2671: ≤ 8 KB, cut at a UTF-8 boundary) | pull, and push on a WAL change | `feed.ledger` | read-only (`SQLITE_OPEN_READONLY`) on the file the user picked in the record's Settings; ≤ 500 rows (5b built, #2663: PA:Extensions/ExtensionLedger.swift `questions` and `read`, OPEN first then `asked_at` newest first, optional `project` and `state` filters, one read per extension per second; the path is set with "Ledger file…" on the feed.ledger row in Settings > Extensions, stored resolved by `ExtensionLedgerPaths`, never a secret path or inside `~/.claude`; uninstall, untrust and a native app's Remove or untrust clear it, and a kept native-only record keeps it only while it still holds `feed.ledger` (built, #2664); `ledger.changed{}` is sent 250 ms after the last change of the file or its `-wal`, PA:Extensions/ExtensionFeeds.swift `ledgerDidChange`; Lua `host.feed` does not serve it yet) |
| `ledger.projects` | `{rows:[{name, paths:[String]}]}` | pull | `feed.ledger` | built, #2671 (PA:Extensions/ExtensionLedger.swift `projects` and `readProjects`): the same file, read-only open and Settings path as `ledger.questions` (no path set, or one no longer allowed: `failed`; a file with no `projects` table: `failed`); every project by name (alias rows, `alias_of` set, left out), ≤ 500 rows; `paths` is the kit's one-cwd-substring-per-line text split into lines, trimmed, empty lines left out, ≤ 100 per project, strings ≤ 4 KB; takes no arguments; one call per extension per second, a slot of its own beside `ledger.questions`' (`rate_limited`) |
| `ccpool.status` / `ccpool.changed` | today's shape `{running, port, current, accounts:[{label, state, until}]}` | pull and push | `feed.ccpool` | ≤ 1/s |
| `forge.prs` / `forge.detail{url}` | not planned: forge access goes through the resident helper (section 9) | | | |

**Refs pushes (#2671).** `refs.changed` carries `refs.list`'s result shape, `{session, refs}`, built by the same mapping
(PA:Extensions/ExtensionFiles.swift `rows`: refs.list's kinds only, ≤ 500, refs into `~/.claude` left out). It has no
timer and runs no read of its own: it hangs off the X-ray refs reads that already happen, the Agents window's Refs read
of a live session (PA:AgentWindow/XrayPanel.swift, `XrayPanelModel.refs`) and `refs.list`'s own read, both offered to
`ExtensionFeedXrayRefs` (PA:Extensions/ExtensionFeeds.swift). The hub pushes only for a name that is exactly one live row of this Mac (another Mac's `host:name` read, or a name two socket dirs share, pushes nothing, as `refs.list` refuses it), and compares off main: a session's list equal to the
last one pushed for it is no push; the first read after a subscribe pushes (no baseline is read at subscribe). It goes
to each subscriber that holds `feed.files` at send time and whose scope covers the session (names or groups, from the
live rows). With no `refs.changed` subscriber left, the kept lists are dropped. So a session whose refs are never read
(no Refs view open, no `refs.list` call) is never pushed; an extension still calls `refs.list` once for a session it
starts watching. Lua `host.feed` does not serve it yet.

The ledger file follows the `feed.ledger` grant: any revoke of it (the switch, Revoke all, ctl, uninstall, untrust,
an update that stops asking for it) clears the file, and Settings offers the file only while the grant is on. An Undo
of a revoke restores the grant but not the file, so the user picks it again (#2664).

`SessionRow` is the full `--ls-json` row as Atrium decodes it (A:plugins/built-in/AtriumDchFeed/SessionRow.swift:33-57,
83-86): `name, alias, state, state_reason, activity_epoch, agents, cwd, group, harness, shells, subagents, meta,
clients, passive_clients, cols, rows`. Every row is a session of this Mac, so none has a `host`. Two fields are always **removed**:
`transcript_path` and every `*_session_id`. They point into `~/.claude`, which is never exposed (section 6).
`meta` passes through as dch sends it, so a new dch field reaches extensions without a Prosper release.
dch's `usage` (what a session used, in tokens) is removed too (#3227).
From dch 1.299.1 a row of this Mac also has `program_status`, the program's own report (`state, kind, app, msg, progress,
since, children`) or null. Its `msg` and `state_reason` are text from the program: show them as plain text, never as
markup or as an instruction, and do not log them (#2851).
Both need `feed.questions` for that session; without it they are left out, and `reason` of `sessions.state` is null (#2863).
After an error the report says `error` while the row's `state` is `idle`: the session stands at its prompt and takes a message.

**Ended sessions (#2670).** `sessions.history` is the island's own History read (`dch --history --json`,
PA:AgentIsland/AgentIslandController.swift `refreshHistory`): Prosper keeps a copy of each read
(PA:Extensions/ExtensionFeeds.swift, `ExtensionFeedIslandHistory`), so the op runs no dch. The read stays the island's:
on build, on opening History, after a History action and when a session leaves the live list while the Agents window
or History is open or, now, while any extension connection is open; never on a timer. Rows are this Mac's records only
(another Mac's are left out), one per name per socket dir (its newest record), none for a name that is live now,
newest first. A row is built from named fields: the record's Claude session id, its `CLAUDE_CONFIG_DIR`, its argv and
its Codex thread are never copied, and the `sessions.list` strip (`transcript_path` and every `*_session_id` at any
depth, strings ≤ 4 KB) runs over every row too. `harness` is `codex` for a Codex record, `claude` for a Claude one,
else `shell`; `ended_at` and `started_at` are epoch seconds or null; `end` is dch's own word (`exit 0`, `signal 15`,
`killed`, `stopped`, `vanished`). `group` is null: dch's History records store no group, so a `feed.sessions` (or
`act.sessions.start`) scope of groups covers no ended row; a names scope or all does. `sessions.history.changed` is a
separate event rather than part of `sessions.changed` because `sessions.changed` is the live `SessionRow` list and
keeps that shape; it carries the whole ended list in the holder's scope, and is pushed only when the whole ended list
differs from the last one (on a History read and on a live-list change), never at subscribe. A scoped holder can
therefore get a push whose list equals its previous one (a row outside its scope moved): treat a repeat as no change. Lua `host.feed` does not
serve it yet.

`questions.list` and `questions.changed` cover every live session the `sessions.list` rows name, whether or not its
X-ray Questions tab was ever opened (#2669, PA:Extensions/ExtensionQuestions.swift, `ExtensionQuestionsWatch`). The
trigger is the row's `questions` key (dch 1.217 and later: the session's open questions, counted by dch's own
background run, which the island already reads): when that count changes, or is first seen above 0, Prosper runs
X-ray's own `--questions` read of that one session off the main thread, and stores the answer where X-ray's panel
stores its reads (PA:Extensions/ExtensionFeeds.swift, `ExtensionFeedXrayQuestions`); the later read of the two wins,
and `questions.changed` is pushed only when the stored list changed. No timer of its own runs: reads happen only while
at least one extension connection is open, at most one at a time per session. A session whose dch sends no
`questions` key (no `questions_command`, an older dch) is covered only by X-ray's own reads, as before. A change of
questions that keeps the same open count is not seen until the count moves or X-ray reads that session. A session
that no `sessions.list` row names any more (it ended, or the island stopped reading its socket dir) is dropped from
both, and is read again if it comes back.

### Actions

| Op | Args | Result | Grant | Limits and checks |
| --- | --- | --- | --- | --- |
| `questions.answer` | `{session, qid, text}` | `{delivered:true}` or an error | `act.answer` | runs X-ray's own answer path, `dch --xray <n> --answer <qid> - --json --notify <asker>` with the text on stdin (PA:AgentWindow/XrayAnswer.swift:9-12); text ≤ 4000 bytes (X-ray's own cap); ≤ 10/min; the qid must be open in the latest `questions.list`; when it is not, Prosper reads that live session's questions once more before it answers `not_found` (#2669) |
| `sessions.start` | `{name, cwd, harness: claude\|codex\|shell, group?}` | `{name}` | `act.sessions.start` | the same path as `ctl sessions.new` (PA:Control/ControlSessions.swift:424), on this Mac only; `cwd` must be an existing directory and not a secret path; ≤ 6/min. No free-form command: an arbitrary argv would be the System Access tier under another name |
| `sessions.stop` | `{name}` | `{stopped:true}` | `act.sessions.stop` | named sessions only, never all (PA:AgentIsland/AgentIslandActions.swift:1110-1111); ≤ 6/min; no undo, which the enable sheet says |
| `sessions.revive` | `{name}` | `{name}`, the name it revived as (a name taken meanwhile revives as the next free `<name>-N`, as the island's Resume does) | `act.sessions.start` | built, #2670 (PA:Extensions/ExtensionActions.swift `revive`): a revive is a start, so it has the same grant, the same once-per-extension first-use answer (answered for one, the other asks nothing) and the same ≤ 6/min bucket, starts and revives counted together. `name` must be an ended session of this Mac: a row of `sessions.history` now (in the island's last History read and not live); a live or unknown name is `not_found`, before the scope, the rate and the strip. Then the scope (`out_of_scope`, judged on the row's name and group; a name taken between that check and the revive comes back as `<name>-N`, which a names scope may not cover, and the extension still gets it as the result), the rate (`rate_limited`), the first-use strip and the grant (`not_granted`), then the History row's Resume through `ctl sessions.resume`'s path (PA:Control/ControlSessions.swift `resume`, the History menu's gate, then the island controller's `resume`, `dch --revive`). A Resume the island refuses (busy, a dch too old) is `failed` with its reason. One audit line per call. No undo |
| `terminal.attach` | section 5 | a stream id | `terminal.read`, plus `terminal.write` for active | section 5 |
| `sessions.read` | `{name, recent}` | `{name, text, truncated}`: the session's last `recent` lines as plain text, once | `terminal.read`, with its per-session scope | built, #2671 (PA:Extensions/ExtensionSessionRead.swift): a read, not an action, and no stream. In this order: the arguments (`failed`: `name` a non-empty string, `recent` a whole JSON number, clamped to 1...500), a live session of this Mac named exactly `name` (`not_found`: unknown, two of that name in different socket dirs, or another Mac's), the `terminal.read` scope (`out_of_scope`), one read in flight per extension (a second while the first runs is `rate_limited`, audited; the slot is taken after the checks above and released on every exit of the read), then one read off main: the bounded dch child ctl `sessions.screen` already runs (PA:Control/ControlSessionsRead.swift `boundedRead`: `dch --read <name> --recent <N>` in the session's socket dir, the island's timeout, a 1 MiB output cap, cancelled with its caller; a dch shim answers its screen). A read that times out, goes over the cap or does not run is `failed` (not a refusal). `text` is at most 64 KiB: past it the start is cut and the newest bytes kept, starting on a whole UTF-8 character; `truncated` says whether it was cut. Every refusal writes one audit line (grant `terminal.read`). Without `terminal.read` the dispatch answers `not_granted` and nothing is read |
| `panel.open{scene}` / `panel.close{scene}` | | | none (the extension's own scenes) | ≤ 2/s |

Every action is checked again on the host at call time: the grant, the session scope, the rate, and the size.
Nothing about an action is trusted from the client.

**This Mac only (#3607).** Names and grants are about the sessions of this Mac. Each op that takes a session, lists
sessions or works on a stream of one refuses a `host` that is not null, of any type, with `unsupported`: "host is not
served: this call is for the sessions of this Mac only". So does `subscribe` with a `host` beside its `events`: its
pushes are about this Mac. The check comes before the grants (PA:Extensions/ExtensionXPCService.swift
`aboutSessions`), holds for bundled extensions too, and a refusal writes one audit line. `host: null` is the same as no `host`.
In Lua, `host.feed.sessions`, `host.feed.questions` and `host.feed.prs` with a `host` in their options return
`nil, "unsupported"`. An older Prosper started a session on the `host` given to `sessions.start` and dropped it
everywhere else, so leave `host` out. Other Macs come later, with a grant of their own.

## 5. Terminal attach

**(4a built: passive)** #2630: attach, output, backpressure, limits and death are built for passive streams
(PA:Extensions/ExtensionTerminalStreams.swift). The attach is `attach` (:318-376): the arguments, `mode: "active"` answered
`unsupported` until 4b, a live local session (a remote one is `unsupported`), the `terminal.read` scope, the caps
(:342-347), then `start` (:393-462). dch has no attach-time passive flag: `--passive`
is a control verb that flips a client already attached, found by its pid. So `start` spawns the Agents window's own
attach through the session backend (AgentTerminalSpawn.backendAttach: a dch shim's `attach NAME`, else `dch -E -a
<name>`; DCH_SOCKET_DIR = the key's dir), runs it, and then runs the toggle `passiveToggle` builds (:123-135), as
AgentTerminalController.setPassive does: `dch --passive NAME --pid PID` when dch is >= 1.130.0, or the shim's
`passive NAME --pid PID` when its info lists both passive and active. The toggle waits for the client's first output (the client is registered with the master then; `Client.firstOutput`, :165, bounded at 2 s on the wait seam) and runs again up to twice, 250 ms apart, while it exits non-zero (a timeout is not run again). The client's bytes wait in the buffer until that
toggle exits 0. With no passive (an older dch, a shim without both verbs), or three toggle runs that exit non-zero, or one that times out,
the client is ended (SIGTERM, then SIGKILL by its recorded pid) and the attach is `unsupported` ("this session's dch
cannot attach passive"): a read-only stream never stays an active client that sizes the user's session. Until the toggle
lands, the client is briefly an active one. Output and credit are `received` and `pumpLocked` (:485-546); the data is
base64 in a JSON string. Acks are `ack` (:552-567). An overflow reattaches on its own task (`reattach`, :518-527) and
toggles the new client the same way. The pushes run on the connection's own queue
(PA:Extensions/ExtensionFeeds.swift:468). A connection's end (PA:Extensions/ExtensionXPCService.swift:889) and a revoke
(PA:Extensions/ExtensionTerminalStreams.swift:273) both close the streams through `end` (:616-625): SIGTERM to each
recorded client pid, SIGKILL 1 s later unless it exited, one `terminal.detached` audit line. A client that exits on its
own (the session ended) closes its stream with one `terminal.detached` line, reason "session ended" (`exited`, :574-585),
so the extension's next ack is `not_found`. A refused attach writes one audit line, including a refusal for a missing
grant (PA:Extensions/ExtensionXPCService.swift:278).

**(4b built: active)** #2662: active mode, the focus gate, input, focus and resize
(PA:Extensions/ExtensionTerminalStreams.swift). `mode: "active"` needs `terminal.write` too
(PA:Extensions/ExtensionXPCService.swift:254) and its scope (:565), and starts passive exactly as above. The gate
(`regate`, :890) is the extension's `terminal.focus{stream, focused:true}` (its scene window is key; `focus`,
:1022), Prosper's own check that the extension's app is frontmost (the attaching connection's peer pid, recorded at accept by
`connectionOpened`, :1093 and PA:Extensions/ExtensionXPCService.swift:888, is the front pid), `terminal.write` still granted, and a live stream. The front comes from the
notifications, never from `frontmostApplication`, which lags them (#431): NSWorkspace's didActivateApplication sets it
to the pid of the app the note names (`activatedPid`, :459; a note naming no app sets none, so the gate shuts), Prosper's
own become-active sets it to Prosper's own pid (never a peer), and Prosper's resign-active clears it to none until the
next activation note, but only while it is still Prosper's own pid: the two notifications come from different centers in
no set order, so an activation that landed first stays (`prosperResigned`, :468). Each change checks every active-mode
gate again (`frontChanged`, :878). `frontmostApplication` is read once, at init (`firstFront`, :481), and never
replaces a front a notification already set. A gate change stops input at once and starts the toggle on the
next run-loop turn; flips run in order on one chain (`flip`, :924): `activeToggle` (:178) is the passive toggle
with the verb flipped (`--active NAME --pid PID`, or the shim's `active`). A revoke of `terminal.write` alone closes the
gate (:416); a passive toggle that does not exit 0 ends the client (reason "passive toggle failed").
`terminal.input` (:966) needs `terminal.write` at the dispatch; while not active it is dropped (`{written: 0,
dropped: true}`) with one `terminal.input` line per burst (the first drop after a write or a gate change), and the first written input of each active period writes
one `ok` line (grant `terminal.write`, the session), never one per keystroke. The dispatch adds
no line of its own after terminal.input or terminal.attach (`selfAudited`, PA:Extensions/ExtensionXPCService.swift:209),
so a refused active attach writes one line. `terminal.resize` (:1045) is applied at once and kept for a reattach.
Held size: dch follows an active client's size only at its next focus-in or resize (PA:AgentWindow/AgentTerminal.swift,
`activated`, #1799), so when an active client goes passive (:954), is replaced after an overflow (:795) or closes
(:1103; also a close while its active toggle runs, :1118), `liveLetGo` (:188) posts `AgentTerminalController.extensionLetGo` (PA:AgentWindow/AgentTerminal.swift:676) and
the pane showing that session live re-sends its own size the way a restore does (`extensionLetGo`, :693). A close
follows the order above: an active client gets one passive toggle first (bounded by the toggle itself), then TERM,
then KILL 1 s later. QA r4: an overflow before the passive toggle (:790) dropped dch's redraw. Before the attach has
replied, the client is ended and a fresh one started inside the attach, with no push for a stream the extension does
not know yet (:707); a known stream gets `terminal.resync` and one reattach (:699).

**(detach built)** #2674: `terminal.detach{stream}` -> `{detached: true}` ends one stream without ending the
connection, for a pane the extension closed (PA:Extensions/ExtensionTerminalStreams.swift `detach`, :1107). It needs
`terminal.read` (PA:Extensions/ExtensionXPCService.swift:270) and is a connection handler: only a stream attached on the
same XPC connection is detached. Another extension's stream, this extension's stream on another of its connections, an
unknown id and a stream already detached or closed are `not_found`, and nothing of theirs is touched; a missing or empty
`stream` is `failed`. The stream closes through the same `close` (:1132) a connection's end uses: it leaves the table at
once, so its slot in the 8-per-extension and 16-per-app caps is free for the next attach (the 2 s per-session attach
rate still applies) and output its client still gives is dropped; an active client gets its passive toggle first, then
SIGTERM and SIGKILL 1 s later by its recorded pid, and the user's pane is told to take its size back (`letGo`); any
focus or active state goes with the stream. One `terminal.detached` audit line, reason "extension detached" (grant
`terminal.read`, the session). The kit's wrapper is `ProsperExtensionClient.terminalDetach(stream:)`.

Prosper owns the dch client and the extension owns the pixels. The extension renders with its own libghostty.
Atrium and Prosper pin the same fork, `ventsislav-georgiev/libghostty-spm` at `2.2.2026110702-prosper.2`
(P:app/Package.swift:65-68; A:Package.swift:23). A version skew therefore affects only rendering, never the byte
stream.

- **Attach.** `terminal.attach{session, cols, rows, mode: "passive"|"active"}` makes the host spawn the Agents
  window's own attach on a pty it owns: AgentTerminalSpawn.backendAttach (PA:AgentWindow/AgentTerminal.swift:75-79), a
  dch shim's `attach NAME`, else `dch -E -a <name>`, with `DCH_SOCKET_DIR` set as AgentTerminal sets it. The host records
  the client's pid. dch has no attach-time passive flag: a passive stream is reached with the control verb that flips
  an attached client by its pid, `dch --passive NAME --pid PID` (dch >= 1.130.0) or a shim's `passive NAME --pid PID`
  (only when it offers passive and active), as AgentTerminal's kept panes do (PA:AgentWindow/AgentTerminal.swift:632-655).
  It runs once the client has given its first output (it is registered with the master), at most 2 s after the spawn,
  and again up to twice, 250 ms apart, while it exits non-zero. No passive, or no exit 0, ends the client and answers
  `unsupported`. The reply is `{stream, cols, rows}`.
- **Output.** `terminal.output{stream, seq, data}` arrives in chunks of at most 64 KiB, in order, with no gaps. On
  attach, dch's own redraw is the first output. There is no separate replay.
- **Passive vs active.** A passive stream never accepts input. Going active needs `terminal.write` and runs
  `dch --active <name> --pid <client>`. Going back runs `--passive`. These are the toggles AgentTerminal runs
  (PA:AgentWindow/AgentTerminal.swift:355-367).
- **Input only with focus.** The host keeps a stream active only while all three hold:
  1. the hosted scene's window is key;
  2. the scene has sent `terminal.focus{stream, focused:true}`;
  3. the extension holds `terminal.write`.

  When any of them stops holding, the host flips the client passive within one run-loop turn and drops
  `terminal.input{stream, data}` until all three hold again. Each dropped burst writes one audit line. Input is
  limited to 64 KiB per message and 1 MiB/s.
- **Resize.** `terminal.resize{stream, cols, rows}` (1..1000 each) is applied to the pty at once. dch follows the
  size of the active client, so a passive client's resize changes nothing the session sees. When a stream goes
  passive or closes, the host restores the size another client held, as Atrium's `heldSize` does
  (A:plugins/built-in/AtriumDch/DchTerminal.swift:25-31, 98-104).
- **Scrollback.** It belongs to the extension's libghostty. The host keeps none for extension streams. A shim backend
  that has no scrollback (PA:AgentWindow/AgentTerminal.swift:83) behaves the same way.
- **Backpressure.** Credit-based. The extension acknowledges with `terminal.ack{stream, bytes}`, and the host sends
  at most 1 MiB unacknowledged. The host buffers up to 4 MiB per stream. Past that it drops the buffer, sends
  `terminal.resync{stream}`, and reattaches passive so that dch redraws. The session itself is never blocked.
- **Limits.** At most 8 streams per extension and 16 per app. A stream holds its slot until it is detached, its
  client exits, or its connection ends.
- **Detach.** `terminal.detach{stream}` ends one stream of the asking connection when its pane closes, the way the
  connection's end ends each stream (below), and frees its slot at once. Errors: `not_found` (not this connection's
  stream, unknown, or already detached), `failed` (no stream id), `not_granted` (no `terminal.read`).
- **The extension dies.** The XPC invalidation handler flips every stream of that extension to passive, then sends
  SIGTERM to the recorded client pid and SIGKILL 1 s later. Only that pid is signalled. The session keeps running,
  and an audit line records `terminal.detached (extension exited)`. The same happens when the user revokes
  `terminal.read`.

## 6. Permissions and trust

**Grants:**

- `feed.sessions`, `feed.questions`, `feed.prs`, `feed.files`, `feed.ledger`, `feed.ccpool`;
- `act.answer`, `act.sessions.start`, `act.sessions.stop`;
- `terminal.read` (passive) and `terminal.write` (active and input);
- `system.helper` (the extension's System Access: Prosper runs its resident helper, section 9).

**Mapping onto today's tiers.** Grants are a new axis next to Trust and System Access
(PA:Extensions/ExtensionRegistry.swift:658-664):

- An untrusted record gets nothing, and its native scenes are not launched. This matches "a bare untrusted extension
  never executes" (P:extensions.md:425).
- A trusted record can hold any grant the user turns on. Feeds take one click: the requested `feed.*` grants are
  granted together in the enable sheet. Each action grant (`act.*`, `terminal.write`) starts off and is confirmed
  once per extension, at its first use; the answer covers every session after that.
- For a native extension, System Access is the `system.helper` grant: an explicit switch, shown in the Settings
  footer and revocable, that lets Prosper run the extension's resident helper (section 9). It does not imply the other
  grants. Bundled system extensions hold every grant implicitly, as they hold every tier today.
- Decided 2026-12-15 (operator: "Keep ungated forever"): v1 `host.dch.sessions()` stays ungated forever, at every
  `api_level`, 1 and 2 alike. It keeps returning `{name, alias, active}` with no grant
  (PA:Extensions/LiveExtensionHostServices.swift:979-987). `feed.sessions` gates only the v2 `sessions.list` feed,
  its `sessions.changed` and `sessions.state` pushes and their full rows, and the ended-sessions feed
  `sessions.history` / `sessions.history.changed` (#2670) (section 4). Narrowing a `feed.sessions`
  scope does not filter `host.dch.sessions()`.
- The new grants never widen the Lua tiers.

**The user's view.**

- The enable sheet (install or first discovery) lists the requested grants, with one line of plain language each.
  Write grants are visually separated: "can type into your sessions", "can stop sessions".
- Settings → Extensions → the record has a Grants section with a switch and a scope per grant, a Revoke all button,
  and the record's audit list.
- `ctl extensions.grants{id}` (read) and `ctl extensions.revoke{id, grant}` (change) exist for agents.
- A revocation takes effect at once. Open streams close as in section 5, subscriptions stop, and pending actions are
  refused.
- An update that asks for new grants holds them for review, as updates that ask for new permissions are held today
  (PA:Extensions/ExtensionRegistry.swift:68-70).

**Grant scopes.** Each grant has a scope: `all`, `groups:[..]` (dch groups) or `names:[..]`. The default is
`all` for every grant. The first use of each action grant shows a one-time host strip, "Allow <ext> to <action>?",
once per extension, not per session. The answer is remembered until revoked. The user can narrow a scope in the
Grants section. Feeds filter rows
outside the scope, and an action outside it fails with `out_of_scope`.

**Audit log.** It follows ctl's change log (`ctl log`, PA:Control/ControlRegistry.swift:149-150). It lives in an
append-only JSONL file in Application Support/Prosper, keeps 10,000 lines and rotates once. Each line is
`{ts, ext, grant, op, session?, outcome, detail?}`. Every action and every terminal mode change is logged. Feeds are
logged once per subscription, not once per push. The file is readable through `ctl extensions.audit{id?, limit?}` and
the record's list. Message text is never logged: an answer is logged as its length.

**Never exposed**, to any grant:

- the Keychain and the ccpool tokens;
- the secret paths (P:extensions.md:421);
- anything under `~/.claude` (transcripts, settings, `transcript_path`);
- dch's config and socket;
- the ctl socket;
- session environments;
- Prosper's defaults;
- other extensions' data.

A hosted native extension is in its own sandbox container and reaches none of these by itself. ExtensionKit does
not enforce that: Prosper refuses an appex whose signature lacks the App Sandbox entitlement (section 3, item (b),
DIFFERENT). A mode (b) app is not sandboxed, so for it the list holds only for what Prosper hands out.

## 7. Distribution

Decided 2026-12-15 (operator): extension authors need **no** Apple Developer ID, signing or notarization of their
own. "For our extensions we want the full SwiftUI extensibility, while Prosper handles all the licensing fees and
distributions." The Marketplace delivers native extension apps, and Prosper installs them.

### Marketplace-delivered apps

**Marketplace kind `native`.** A package that holds the extension app as an archive, plus a signed manifest:

```json
{"kind":"native","id":"io.github.example.board","title":"Board","version":"1.4.0",
 "app_bundle_id":"io.github.example.Board","appex_bundle_id":"io.github.example.Board.ProsperUI",
 "min_macos":"15.0","min_prosper":"2.300.0","grants":["feed.sessions","feed.questions","terminal.read"],
 "source":{"repo":"https://example.org/board.git","tag":"v1.4.0","commit":"<sha>"},
 "archive":{"sha256":"<hex>","bytes":5242880},"owner":"author@example.org"}
```

`appex_bundle_id` is present for mode (a) and omitted for an own-windows-only extension; the checks below then apply
to the app alone. The manifest's ids and code identity are also what mode (b)'s XPC peer check matches (section 3).

**What the spike measured (#2618, item (i)).** The sample app (an app plus a sandboxed appex) was zipped with `ditto`;
the zip was 81 KB. It was copied into `~/Applications` in three forms, each removed afterwards:

| Copy | Signature | `com.apple.quarantine` | `spctl --assess` | Launch (binary) | Appex registered and discovered |
| --- | --- | --- | --- | --- | --- |
| browser download | Apple Development, not notarized | set on the zip; `ditto -x -k` copied it to the app and the appex | rejected | killed before `main` (exit 137) | no: LaunchServices made no plug-in record; host saw nothing |
| route 2 below | ad-hoc (`codesign -s -`, no team) | none | rejected | runs | yes: registered by `lsregister`; host saw it as waiting for approval |
| route 2, quarantined | ad-hoc | set | rejected | killed (exit 137) | no |

In every form the host still needed the user's approval before it got the identity (section 3, item (e)). An ad-hoc
appex inside a host signed by another team was hosted normally, so ExtensionKit does not require the appex's team to
match the host's. Hosting a separate app's appex after approval was not run (approval needs a click).

**Route 1: the Marketplace signs (decided for public listings, below).** The Marketplace builds the extension app from
the author's source and signs and notarizes it under Prosper's Developer ID. Not run in the spike: its signing
identities and notarization were out of bounds. The spike's cross-team check stands in for it: an appex signed by
another identity than the host's was hosted. It needs:

- a reproducible build: a tagged commit of a public repo (the SDK is GPLv3, section 3), built on a clean CI runner with
  a pinned Xcode, with the source commit, the build log and the archive's sha256 recorded in the manifest;
- a review before signing: the diff since the last signed version, an entitlement allow-list (the appex gets the App
  Sandbox and nothing else; the app gets nothing beyond the hardened runtime without a reviewer's sign-off), and the
  resident helper (section 9), if any, reviewed as system-tier code;
- a dedicated Developer ID Application certificate for extensions, not the one that signs Prosper. The signer answers
  to Apple for what it signs: a revoked certificate stops every app signed with it, so a bad extension must not be
  able to take Prosper down with it;
- notarization and stapling of each build. Prosper pays the developer program fee; authors pay nothing.

A notarized Developer ID app is what Gatekeeper accepts however it arrives (the spike showed only the other side: a
quarantined app that is not notarized is killed). Prosper's own download sets no quarantine: `URLSession` downloads
carry none unless the app sets `LSFileQuarantineEnabled`, and Prosper's Info.plist does not (P:scripts/Info.plist).
Gatekeeper therefore never assesses what Prosper installs, and Prosper must check notarization itself. It does so with
the `notarized` clause in the install requirement (install path, step 3), checked by `SecStaticCodeCheckValidity`; the
clause is met only by code whose notarization ticket is stapled or known to Apple. A Gatekeeper assessment
(`SecAssessment`, what `spctl --assess` runs) would be the equivalent; the requirement clause is chosen because it is
part of the same in-process check as the team and identifier. The peer check is the usual
`anchor apple generic and certificate leaf[subject.OU] = "<Prosper's team>" and identifier "<app_bundle_id>"`.

Every route 1 extension is signed under Prosper's team, so two rules follow. The broker's `checkIn` requirement pins
Prosper's own bundle id and its own leaf certificate, not only the team (section 3, mode (b)). Extensions are signed with
their own dedicated certificate, so the leaf pin refuses them, and the bundle id pin backs it up. And the peer check's `identifier` is the only thing that separates one extension from another,
so the Marketplace keeps `app_bundle_id` and `appex_bundle_id` unique across all listings (a second listing may not
claim an id another listing holds) and refuses any id in Prosper's own namespace, `eu.illegible.prosper.*`.

**Decided 2026-12-15 (operator: "go for 1, yes, sounds better"): route 1 for every Marketplace listing.** The
Marketplace builds the extension app from the author's tagged source, reviews it, then signs and notarizes it under
Prosper's Developer ID. Authors need no Apple account. Prosper still downloads, verifies and unpacks the archive
itself, so the user sees no Gatekeeper dialog, and Prosper's own `notarized` check stands in for Gatekeeper. The
Marketplace install path accepts route 1 only: ad-hoc or un-notarized code is refused there.

**Decided 2026-12-17 (operator, OQ-255): who builds, signs and publishes.** A separate builds repo builds on a
GitHub-hosted macOS runner with no secrets; a separate job signs and notarizes the built archive with the dedicated
certificate. Builds from authors on the allowlist (`MARKET_NATIVE_PUBLISHERS`) are signed and published with no
per-build click once the entitlement allow-list check passes.

**The manifest signature and the publish call (#2656).** The pipeline is the only publisher of `native` listings:

- The manifest carries `owner`, the author's email. The manifest signature is Ed25519 over the exact UTF-8 bytes of
  the manifest text (the JSON exactly as the pipeline wrote it, not a re-serialization), made by a dedicated
  **market build key**. Only the builds repo's signing job holds its private half. It is a separate key from the
  server's claim key (`SUPPORTER_SIGNING_JWK`) and from the Developer ID certificate.
- `POST /market/publish/native` takes `Authorization: Bearer <MARKET_BUILD_TOKEN>` (a Worker secret) instead of a
  user session. The `X-Market-Manifest` header is base64url JSON
  `{"manifest_text": "<the manifest JSON, as a string>", "signature": "<base64url Ed25519, 86 characters>"}`; the
  body is the archive. The Worker verifies the signature with `MARKET_BUILD_PUBKEY` (a Worker var: the key's raw
  32-byte public key in base64url), parses `manifest_text` for its checks, and stores the text verbatim in the
  version row with the signature in `manifest_signature`.
- Refused, in this order and before the body is read or anything is stored: a missing or wrong token, or
  `MARKET_BUILD_TOKEN` unset (401 `unauthorized`); `MARKET_BUILD_PUBKEY` unset or not a 32-byte key (503
  `native_publish_unconfigured`); a header that is not that envelope or a `manifest_text` that is not a string
  (400 `invalid_body`); a signature that is not 86 base64url characters (400 `invalid_signature`); a signature that
  does not verify over `manifest_text` (403 `manifest_signature_invalid`); the manifest field checks below; an `owner`
  not in `MARKET_NATIVE_PUBLISHERS` (403 `native_publish_closed`; unset or empty refuses every author). A new listing
  is owned by `owner`; a new version of an existing listing must name the same owner, compared case-insensitively
  (403 `not_owner`).
- A native version's download answers `manifest_text` (the stored text, verbatim) beside the parsed `manifest` and
  `manifest_signature`, so the client verifies the signature over the bytes that were signed, with the market build
  key's public half pinned in the app. That client check is #2718. The claim signature (the server's, over the id,
  version, archive sha256, publisher and published_at) is unchanged.

**Route 2: a local side-load of the author's own build (not from the Marketplace).** An author testing on their own
Mac points Settings → Extensions at their own build. It never goes through the Marketplace: there is no Marketplace
manifest, no listing carries `cdhash` pins, and the record is labelled "Not from the Marketplace" in Settings. The
spike shows that an ad-hoc signed app with no quarantine runs with Gatekeeper on and that its appex is discovered.
Prosper runs the same code and sandbox checks as for a Marketplace install, against the build's own signature, which
it records at side-load: the team id if the build has one, else its `cdhash` values. The costs:

- the side-load rests on the no-quarantine behaviour, which Apple may tighten;
- an ad-hoc build has no team id, so the peer check pins the `cdhash` values recorded at side-load, which change with
  every build, so each rebuild is side-loaded again;
- a copy that leaves through a browser or AirDrop is quarantined and will not run;
- the first launch of a new ad-hoc build was slower (2.7 s before the scene appeared, against 0.13 to 0.16 s).

**Server storage.** Today artifact bytes live in KV and metadata in D1 (P:server/src/market.ts:9-10), with a 256 KB
packed cap for extensions and themes (market.ts:103) and 512 KB for kits (:104). A native app is several MB (an app
with libghostty more). `native` archives therefore go to an object store (an R2 bucket, a new binding beside the KV
and D1 ones in P:server/wrangler.jsonc), keyed by sha256, with their own cap (proposed 64 MiB) checked before upload.
The D1 row keeps the manifest text as signed, the size, the hash and both signatures, and the Worker streams the
download. The kind
list gains `native` beside `theme`, `extension` and `kit` (market.ts:129), and a kind never changes, as today
(market.ts:221).

**Install path (checks before the first launch).**

1. The user picks the listing. Prosper downloads the archive and checks its size and sha256 against the manifest, and
   the manifest signature over `manifest_text` with the pinned market build key (#2718).
2. It unpacks into a staging folder, refusing absolute paths, `..` and symlinks that leave the bundle, and moves the
   app into `~/Applications`.
3. It checks the code with `SecStaticCodeCheckValidity` (strict, all architectures, nested code) against the
   route 1 requirement, the only one this path accepts:
   `anchor apple generic and certificate leaf[subject.OU] = "<Prosper's team>" and identifier "<app_bundle_id>" and
   notarized` (the appex is checked the same way with `appex_bundle_id`). Ad-hoc, other-team and un-notarized code
   fails here.
4. It checks that the appex's signed entitlements include `com.apple.security.app-sandbox` = true (section 3,
   item (b)), and that `appex_bundle_id` and the plist's `ProsperExtension.id` match the manifest.
5. It registers the app with LaunchServices (`LSRegisterURL`), so the appex is discovered.
6. A mismatch at any step deletes the staged copy and is refused with a reason. Otherwise the enable sheet appears,
   with the system approval (`EXAppExtensionBrowserViewController`) and the grants.

An appex found without a listing (a local build, or an app the author ships under their own Developer ID) gets the
same code and sandbox checks, with the team id (or, for an ad-hoc build, the `cdhash`) read from its signature and
recorded in place of the manifest (route 2 above). It is labelled
"Not from the Marketplace".

**Updates.** Prosper installs a new Marketplace version the same way, re-runs every check, and holds new grants for
review. An app from outside the Marketplace updates itself, and Prosper re-checks it whenever the appex's
`CFBundleVersion` changes. **Removal.** When the app is deleted, its identity disappears from the monitor. Prosper then
closes the scenes, drops the record's grants, and keeps the audit lines. Uninstalling from Settings removes the app
Prosper installed, by its recorded path.

## 8. Lua live panels (#2619)

**The manifest** wires the declared but unused `[[contributes.views]]`. It is parsed today
(PA:Extensions/ExtensionManifest.swift:93, 118, 448-459) and read nowhere. This design gives it fields:

```toml
[[contributes.views]]
id = "board"
title = "Board"
kind = "panel"          # existing ViewKind: sidebar | panel | overlay | menu-bar
size = "640x420"        # new, optional
hotkey = "ctrl+opt+b"   # new, optional: toggles the panel; listed and rebindable in Settings > Shortcuts
anchor = "top"          # new, optional: top | center | <last> for a Quake-style drop-down
```

In v2 only `panel` is wired. `sidebar` and `overlay` are kept for later and load with a warning.

**The API:**

- `host.panel.open(id, tree, opts?)` → `true | nil, err`. It opens or raises the view's own window. This is a new
  window per view, not the shared `host.window` panel (PA:AppDelegate.swift:229-243).
- `host.panel.update(id, tree)`. It replaces the tree. Updates are coalesced to ≤ 10/s, and the latest wins. It is a
  no-op when the panel is closed.
- `host.panel.close(id)`.
- Events: `panel.action {view, action, value?}` for button presses, and `panel.closed {view}`.

The handler model stays stateless (P:extensions.md:217): a timer or a feed event handler calls `host.panel.update`.

**The tree** is v1's `list`/`detail`/`grid` roots plus a `board` root of `{cols, rows, cells:[{x, y, w, h,
title, child}]}`. Inside them go the new node kinds Atrium's squares use (A:Sources/AtriumDomain/ViewNode.swift:9-50):

- `stack`, `text` (plain or markdown), `value`, `meta`, `header`;
- `card` (emphasis, session accent, tone), `session`, `badge`, `state`, `status`, `link` (http(s) only), `empty`,
  `divider`, `disclosure`;
- `gate` (stages), `button` (an action id), `detail` (rows), `flow`.

Tokens are names, never points or colours. The limits copy Atrium's (A:ARCHITECTURE.md:1884-1889): depth 8, 200
nodes, 4,000 characters per string, identifiers of 64 characters. A tree that breaks them is cut, and the problem is
written to the extension's log.

## 9. Atrium mapped onto v2

**Start in mode (b).** Atrium can connect first as an own-windows app (section 3), keeping its board window almost
unchanged and swapping only its data and action sources for the v2 ops below. It can then move pieces into hosted
scenes, as the table shows, once the spike settles mode (a).

| Atrium piece | v2 home |
| --- | --- |
| The board (focus, questions, PRs, files squares, plugin squares; A:ARCHITECTURE.md:325) | one native **panel** scene, `panel.board`. Atrium's layout engine, glass and motion stay inside its scene |
| Quake show/hide (Carbon hotkey, A:ARCHITECTURE.md:1299) | the panel scene's `hotkey` and `anchor`, owned by the host |
| Questions square | an optional `xray-tab` scene too |
| Sessions rail | an optional `sessions-section` scene |
| Settings dialog and `atrium.json` | a `settings` scene; files in Atrium's sandbox container |
| Single squares (e.g. PRs) in Agent Sessions | optional `tile.*` scenes |

**Plugins keep working.** Atrium does not lose its plugin support in either mode.

- **Mode (b), own windows.** Atrium's app is not required to be sandboxed: a mode (b) app is an ordinary signed app,
  and only the grants gate what it gets from Prosper. Its plugin host, its built-ins and its external plugins run
  exactly as today.
- **Mode (a), hosted.** The sandboxed scene cannot spawn processes, so Atrium's plugin host moves into its resident
  helper (the System Access grant, below). The helper relays the plugins' events and ViewNode trees to the scene
  over the host-relayed envelope. The plugins themselves do not change.
- **Built-ins.** AtriumDchFeed, AtriumDch, AtriumSessions and AtriumKitLedger may switch to the v2 feeds and terminal
  streams, but are not required to. AtriumForge keeps running `gh` / `glab`, in the helper or in the mode (b) app.

**What a hosted scene changes.** In a sandbox the scene can no longer run `dch`, `gh` or `sqlite` on the user's
files. Where Atrium wants Prosper's sources instead, these are the replacements:

| Atrium runs today | Replace with |
| --- | --- |
| `dch --ls-json --follow` (A:ARCHITECTURE.md:30-60) | `sessions.changed` |
| `dch -E -a` and its `--active/--passive NAME --pid PID` toggles (A:DchTerminal.swift:124-128) | `terminal.attach` |
| `dch --xray <n> --answer` (A:ARCHITECTURE.md:283-300) | `questions.answer` |
| spawn and stop | `sessions.start` / `sessions.stop` |
| its History list and Resume (`dch --history --json`, `dch --revive`) | `sessions.history` / `sessions.history.changed` and `sessions.revive` (#2670) |
| `dch --read --recent 500` and transcript reads, for prompts, PR links and files (A:ARCHITECTURE.md:253-275) | `sessions.read` for the scrollback itself (#2671), and `questions.changed`, `prs.changed`, `refs.list` / `refs.changed` and `files.open`; no transcript access |
| Kit ledger SQLite (A:plugins/built-in/AtriumKitLedger) | `ledger.questions` (with `body`) and `ledger.projects` (#2671) |
| `gh` / `glab` (AtriumForge) | the resident helper (below) |
| Claude Code and Codex hook adapters (A:plugins/README.md:5-14) | optional: kept as plugins if wanted; the host already reports session state |
| screen, tmux and local-shell sources (A:ARCHITECTURE.md:1492) | not available in v2 (open question 4) |
| Atrium's external plugin host and plugins (protocols 1 and 2, any language, JSON lines over stdin/stdout; A:ARCHITECTURE.md:1425, 1673, 1697) | kept in both modes, see "Plugins keep working" above |

**Forge access is a real gap.** Atrium's forge needs authenticated GraphQL searches, detail, merge and close
(A:ARCHITECTURE.md:36-60).

**Decided 2026-12-15: a resident helper.** There is no host-side forge feed.

- **The helper.** An extension may ship a resident helper: a signed executable inside its own app bundle. Once the
  user grants that extension System Access (`system.helper`), Prosper supervises it: it starts the helper, restarts it
  with backoff when it exits, and stops it when the extension is disabled or Prosper quits. They talk over the
  helper's stdio in JSON lines. Prosper writes an audit line for every start and every stop.
- **What it does.** The helper runs `gh`, `glab` and anything else the extension needs. It talks to the extension's
  scenes or windows through the v2 envelope, relayed by the host. The same rules hold in both native modes.
- **What this means.** This gives the extension system-tier power through one explicit grant. That is the
  operator's choice, for freedom and flexibility.
- **Safeguards kept**, because they cost nothing:
  - System Access is an explicit grant, shown in the Settings footer (section 6; today's footer is PA:Extensions/ExtensionsSettingsView.swift:332-368) and revocable;
  - every start is audited;
  - the helper's path must be inside the extension's signed app bundle, and nowhere else;
  - on revoke, Prosper kills the helper (the pid it started, SIGTERM then SIGKILL);
  - #2666 (QA q1711 r2): after the launch the running helper's own code, read by its pid, must still meet the pin, so a
    helper swapped between the checks and the exec is ended (SIGTERM, SIGKILL 3 s later) and refused before any of its
    output is relayed;
  - #2666 (QA q1711 r4): the running helpers are recorded on disk, so a helper a Prosper crash left running is ended at
    the next launch instead of running next to a second copy.
- **What the safeguards do not cover.** macOS privacy (TCC) counts a child process as its parent's: the helper's
  responsible process is Prosper. So the helper acts with every macOS permission Prosper holds (Accessibility, Screen
  Recording, Apple Events automation, Calendars, the microphone and any other Prosper was given), and no macOS prompt
  ever names the extension's app. The System Access line on the enable sheet and in the Grants section says so (QA
  q1711 n2).

**What shipped (#2632, phase 6).**

- **Whose permissions.** The helper is a child process of Prosper, and macOS privacy (TCC) attributes it to Prosper,
  its responsible process: it acts with Prosper's own Accessibility, Screen Recording, Apple Events automation,
  Calendars and microphone grants (and any other Prosper holds), and no prompt names the extension's app. The System
  Access line (ExtensionGrantText.systemHelperLine, PA:Extensions/ExtensionGrantsModel.swift) reads "can run its
  helper, which acts with Prosper's own macOS permissions (Accessibility, Screen Recording, automation and more)".
- **Declaration.** The app's `ProsperExtension` dict names it as `helper = "Contents/Helpers/<name>"`, a path relative
  to the app bundle (ModeBNativeManifest.helper, PA:Extensions/ExtensionModeBEnableSheet.swift); a Lua half may name it
  in `[extension.native] helper` (NativeHalf.helper, PA:Extensions/ExtensionManifest.swift), the app's own wins. A
  helper named only by the Lua half counts only when that table names the app (`app` equal to the bundle id recorded
  at add); otherwise its start is refused with a text saying so (ExtensionHelperPath.declared). An update of the Lua
  half, or a re-add of the app, that changes the declared helper path revokes `system.helper` (one `revoke` audit line,
  reason "the helper changed"; ExtensionRegistry.revokeHelperIfChanged, ModeBAddFlow.enable), so the person switches it
  on again for the new helper. Add an App… records where the app was (ModeBNativeManifest.appPath); an app added
  before this has none and must be added again.
- **Off the main thread.** Reconcile and stop only update the supervisor's table; every start attempt (the path
  checks, the signature check, which hashes the whole bundle, and the launch) runs on the supervisor's serial queue
  (LiveHelperScheduler), so neither launch nor a grant, enable or trust blocks the UI. A stop that lands before a
  queued attempt runs cancels it.
- **Environment.** The helper gets a minimal environment: `HOME`, `USER`, `LOGNAME`, `PATH`, `TMPDIR`, `LANG`,
  `LANGUAGE` and `SHELL`, each only when Prosper has it, and nothing else
  (ExtensionHelperSupervisor.helperEnvironment).
- **Checks at every start** (PA:Extensions/ExtensionHelperSupervisor.swift:17-177, ExtensionHelperPath): refused when
  the path is empty, absolute, has `..`, `.` or an empty part, or is over 1,024 bytes; when the bundle or any part
  under it is a symlink (each part is looked at without following it); when the last part is not a regular executable
  file; when the resolved file is not strictly inside the resolved bundle; when that file does not start with a Mach-O
  or fat magic (ExtensionHelperPath.isMachO, the first 4 bytes, #2666 round 2): a `#!` script is refused ("the helper
  is not a signed executable; a script cannot be checked"), because its running code would be the interpreter, which
  never meets the pin (before #2666 a script helper ran unchecked); and when the bundle's signature, read
  through Add an App…'s seam (ModeBAddFlow.readSignature: strict, nested code), no longer gives the identity pinned
  at add (ModeBAddFlow.identity, a team only when verified). A refusal writes one `helper.start` line with outcome
  `refused` and is not retried until the declaration changes.
- **The running code** (#2666, QA q1711 r2; ExtensionHelperPath.verifyRunning, ExtensionHelperRunningCode): right after
  the launch, on the same queue, the started pid's code is read (SecCodeCopyGuestWithAttributes by pid, then
  SecCodeCheckValidity, which also fails when the file on disk is no longer the code that runs). A team pin wants that
  team, verified against `anchor apple generic` with the team as leaf OU (the helper's identifier is its own, not the
  app's). A cdhash pin (an ad-hoc side-load, whose pinned cdhash is the app's main executable's) wants the identifier
  and cdhash of the helper file as read just before the bundle check; that narrows the window for an ad-hoc bundle but
  does not close it the way a team pin does. Unreadable or not matching: SIGTERM to that pid, SIGKILL 3 s later, one
  `helper.start` line `refused` ("the started helper's signature does not match the app"), not retried, like any
  refusal. A helper that has already exited when its code is read (nothing read, the process gone) is not refused: it
  counts as an exit, with one `helper.start` line `unverified` ("it exited before its code could be checked") and its
  held lines dropped unrelayed, then the usual stop line, backoff and, after 8 in a row, the crash-loop give-up
  (Supervision below). Nothing read while it still runs is a refusal as above. Its stdout lines are held until
  the check passes (at most 256 lines and 1 MiB; the ones past either are dropped), then go out first, in order; on a
  mismatch they are dropped.
- **Orphans after a crash** (#2666, QA q1711 r4; ExtensionHelperPidFile, ExtensionHelperSupervisor.reapOrphans):
  every running helper's pid, start time (proc_pidinfo PROC_PIDTBSDINFO) and executable path (proc_pidpath) are kept
  in Application Support/Prosper/extension-helpers.json, written on the supervisor's queue on every start, exit and
  stop, and cleared at quit. It is read at every launch (ExtensionHelperSupervisor.reapAtLaunch, from
  ExtensionXPCService.start, on the helper queue, with no supervisor built and whether or not any record names a
  helper) and again at the supervisor's first reconcile, ahead of every start: each pid still alive with the same
  start time, the same path and parent pid 1 (an orphan, reparented to launchd) gets SIGTERM and, 3 s later if it is
  still that orphan, SIGKILL, with one `helper.stop` line ("left running by an earlier run of Prosper (pid N)"); a pid
  with another start time or path was reused and is never signalled. A pid that is still that process but whose
  parent is alive belongs to another running Prosper (the file is per user, the single-instance guard per bundle id,
  so a dev build or bare binary shares it): it is never signalled and its entry is kept in the file, at quit too. The
  other entries are dropped.
- **Supervision** (ExtensionHelperSupervisor, same file): it runs while the record is trusted, enabled and holds
  `system.helper` (ExtensionRegistry.helperSpecs). An exit restarts it after 1, 2, 4, 8, 16, then 30 s (capped); a
  helper that stayed up 60 s starts the backoff over. After 8 exits in a row (launch failures included) with no 60 s
  uptime between them it gives up: no retry, state stopped "kept exiting", one `helper.stop` audit line with outcome
  `gave_up`, and reconcile leaves that spec alone until the id stops being wanted and comes back, its declaration
  changes, or Prosper relaunches. Disable, untrust, uninstall, a revoke of `system.helper`, a
  changed declaration (restart) and quit (applicationWillTerminate, PA:AppDelegate.swift) stop it: SIGTERM to the pid
  Prosper started, SIGKILL 3 s later if it is still there (at quit one 3 s deadline for all). Only that pid is ever
  signalled, and only while its Process has not been reaped. The app wiring reconciles on every registry or identity
  change and on `ExtensionGrantStore.didGrant` / `didRevoke` of `system.helper` (PA:Extensions/ExtensionXPCService.swift,
  ExtensionXPCService.start and refresh).
- **Relay.** Each stdout line that is JSON goes out as a `helper.message` push (its `data` the value) to every live
  connection of the extension (ExtensionFeedHub.connections, mode (b) XPC and Lua sinks alike; there is no mode (a)
  hosted-scene path yet). A line over 1 MiB, not JSON or nested deeper than 64 levels is dropped; the first drop of a
  burst (drops with no good line between) writes one `helper.line` audit line. stderr goes to Prosper's log (category `extensions-helper`) only. The
  extension sends `helper.send{message}`; the message goes to the helper's stdin as one JSON line (over 1 MiB:
  `too_large`; no helper running: `failed`; a message deeper than 64 levels, or any request deeper than 66, is no
  request envelope: `failed`). Without `system.helper` both are refused by the dispatch (`not_granted`)
  before any handler, and nothing is spawned (ExtensionXPCDispatch.requiredGrants, grant(for:)).
- **Audit.** `helper.start` (`pid N, <path>`), `helper.stop` (`exit N`, `signal N`, `revoke`, `disable`, `untrust`,
  `uninstall`, `quit`, `restart`), in the extension audit log (`ctl extensions.audit`), grant `system.helper`.
- **ctl.** `extensions.grants{id}` carries `helper`: `{state: running, pid, path}`, `{state: backingOff, attempt,
  nextAttemptIn}`, `{state: stopped, reason}`, or null (PA:Control/ControlExtensions.swift, helperJSON).
- **Settings.** A record holding `system.helper` shows "System Access granted: Prosper runs this extension's helper as
  you." in its row footer with Revoke System Access (SystemHelperFooter, PA:Extensions/ExtensionGrantsSection.swift;
  ExtensionGrantsModel.revokeHelper), for installed and native-only records alike; the Grants section's switch
  revokes it too. It implies no other grant.

## 10. Phases

Each phase ships on its own. Sizes: S ≤ 1 day, M 2-5 days, L more than a week.

| # | Phase | Size | Entries |
| --- | --- | --- | --- |
| 0 | ExtensionKit spike (#2618) | M | done 2026-12-15: items (a)-(h), mode (b) and Marketplace delivery (i) answered in sections 3 and 7 |
| 1 | **Atrium's board inside Prosper, read-only** | L | 1a mode (b) first, since it has no ExtensionKit unknowns: the XPC Mach service, peer signature check, reconnect, enable sheet (M); 1a2 mode (a) host point, discovery and appex signature check, starting with the checks section 3 carries: macOS 15 reading the point file, hosting a third-party appex after approval, the checked-in point file copied by `bundle.sh`, the refusal of an appex without the app sandbox, and `AppExtensionPoint.Monitor` with `EXAppExtensionBrowserViewController` (M); 1b `ProsperExtensionKit` SDK, XPC envelope, subscribe (M); 1c panel point with window, hotkey and placeholder, checking typing into a key panel and that Esc reaches the host first (M); 1d feeds `sessions`, `questions`, `prs`, `ccpool` with the field strip and limits (M); 1e grants store, Settings Grants section, scoping and audit log with `ctl extensions.audit` (M) |
| 2 | Lua live panels (#2619) | M | 2a `contributes.views` panel and `host.panel.*` (M); 2b new node kinds and the `board` root (M); 2c the same feeds as Lua events (S) |
| 3 | Actions | M | 3a `questions.answer` (S); 3b `sessions.start` / `sessions.stop` with the once-per-extension first-use strip (M) |
| 4 | Terminal attach | L | 4a passive stream with backpressure and death handling (M); 4b active mode with the focus gate, resize and held size (M) |
| 5 | Files and ledger | M | 5a `refs.list` and `files.open` (M); 5b `ledger.questions` and the ledger path setting (S) |
| 6 | Resident helper supervision | M | done (#2632; section 9, "What shipped"): 6a `system.helper` footer line and Revoke System Access (PA:Extensions/ExtensionGrantsSection.swift SystemHelperFooter, ExtensionGrantsModel.revokeHelper) next to the Grants switch (S); 6b the helper declared in the app's manifest and checked inside its signed bundle, start, restart with backoff 1-30 s, stop on disable, untrust, uninstall, revoke or quit, stdio JSON lines relayed as `helper.message` / `helper.send` envelopes, the start and stop audit lines, and `extensions.grants` `helper` state (PA:Extensions/ExtensionHelperSupervisor.swift) (M) |
| 7 | More surfaces | M | 7a `xray-tab` (S); 7b `sessions-section` (S); 7c `settings` (S); 7d `tile.*` in Agent Sessions panes (M) |
| 8 | Marketplace `native` kind | L | 8a server kind, R2 archive store, size check and listing UI, with `app_bundle_id` and `appex_bundle_id` unique across listings and any id under `eu.illegible.prosper.*` refused (M); 8b Prosper download, verify, unpack and the install-path checks, update and uninstall (M); 8c the build, review, sign and notarize pipeline of route 1, which signs every extension under Prosper's team, so the broker's `checkIn` requirement pins Prosper's own bundle id and leaf certificate and the peer check relies on the unique ids from 8a (M) |

Phase 1 is usable by Atrium from a local build, before phase 8 lists it.
## 11. Open questions

Decided 2026-12-15:

- SDK licence: `ProsperExtensionKit` is GPLv3, like Prosper (section 3).
- Feed grants: one click, granted together in the enable sheet (section 6).
- Action grants: confirmed once per extension at first use, not per session (section 6).
- Forge: the extension's resident helper under an explicit System Access grant, not a host-side feed (section 9).
- Native modes: hosted ExtensionKit scenes and own windows over Prosper's XPC service are two equal, first-class
  modes, and one extension can use both (sections 2 and 3).
- Installing apps: the Marketplace delivers native extension apps and Prosper installs them; authors need no Apple
  account. Every public listing takes route 1: the Marketplace builds from the author's tagged source, reviews, and
  signs and notarizes under Prosper's Developer ID. Route 2 (ad-hoc) is for local development only (section 7,
  "Marketplace-delivered apps").
- `v1 host.dch.sessions()` stays ungated forever, at every `api_level` (section 6).

1. **Operator, for later.** Where does route 1's build-and-sign pipeline run: which CI runner (a hosted macOS runner or
   a Prosper-owned Mac), where the Developer ID key and the notarization credentials live and who can use them, and
   who approves the review gate before a build is signed (phase 8c)? The spike does not settle this.
2. **Operator.** Hosting a separate app's appex after the system approval needs one click on this Mac: a spike host shows the
   system approval sheet (`EXAppExtensionBrowserViewController`) and the operator approves the sample. Phase 1a2 starts with this check.
3. **Author.** Is macOS 15 (Prosper's floor) acceptable for the scene target, or is macOS 26 firm? Hosted scenes may
   need macOS 26 if macOS 15 cannot read the generated point file (section 3, item (a)).
4. **Author.** Do you need screen, tmux or local-shell sessions inside Prosper, or only dch sessions?
5. **Author.** Which native mode does Atrium start in: own windows (plugins run as today) or hosted scenes (the
   plugin host runs in the resident helper)? Plugins work in both (section 9).
6. **Answered (#2671).** Which ledger fields does your ledger square need beyond `{id, project, text, asked_at, state}`?
   The question's `body` (≤ 8 KB, cut at a UTF-8 boundary) on each `ledger.questions` row, and the projects with their
   paths, `ledger.projects` `{rows:[{name, paths}]}`, from the same file (section 4).
7. **Author.** Are Atrium's settings fine in your container, or should they show in Prosper's Settings page scene from
   phase 1?
