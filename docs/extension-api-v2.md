# Extension API v2: native extensions, a typed host data API, and Lua live panels

Status: design, 2026-12-15 (ledger #2617). The ExtensionKit spike is #2618 and Lua live panels are #2619.
Driving client: Atrium, an externally developed native board of dch sessions, questions, PRs and files.

Path prefixes: `P:` is this repo and `PA:` is `app/Sources/ProsperApp/`. `A:` is the Atrium tree, read as data at
the revision the research report #2616 used. Any line marked **TO VERIFY IN SPIKE** is a belief about Apple's
ExtensionKit that nobody has tested yet. #2618 must confirm or correct each one before phase 1 starts.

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
- No webviews.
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
team_id = "ABCDE12345"                        # must match the appex's signature
```

When both halves carry the same `id` and the team id matches the signature, Settings → Extensions shows **one
record**. That record has one Trust switch, one grant set and one audit trail. The Lua half supplies commands,
keybindings, settings rows and X-ray refs. The native half supplies the scenes. Either half can be missing: a Lua-only
v2 extension is normal, and so is a native-only one, whose record comes from its `Info.plist`. Grants a half asks for
but the other does not still belong to the one record, and the enable sheet lists their union.

## 3. Native extension points (ExtensionKit)

**The pieces:**

- **Host.** Prosper declares one `AppExtensionPoint` with id `eu.illegible.prosper.ui`. It finds extensions with
  `AppExtensionIdentity.matching(appExtensionPointIDs:)` and hosts each scene in an `EXHostViewController` whose
  `configuration` is `EXHostViewController.Configuration(appExtension:sceneID:)`. The host's delegate opens the
  scene's `NSXPCConnection` (`makeXPCConnection()`).
- **Extension.** It conforms to `AppExtension`. Its `configuration` is an `AppExtensionConfiguration` that accepts
  the XPC connection and exports the extension's side of section 4. Its `body` is an `AppExtensionScene` made of
  `PrimitiveAppExtensionScene(id:)`, one per scene id.
- **SDK.** A small Swift package, `ProsperExtensionKit` (a separate repo, GPLv3 like Prosper (P:LICENSE:1-2)),
  carries the Codable message types of section 4, a client actor, and a `ProsperTerminalStream` helper. Prosper
  depends on the same message types.

**TO VERIFY IN SPIKE:**

- (a) macOS minimum. Prosper targets macOS 15 (P:app/Package.swift:18-19, P:scripts/Info.plist:23-24). ExtensionKit
  hosting dates from macOS 13. The `@AppExtensionPoint` declaration macro may need a newer SDK or OS. Atrium targets
  macOS 26 (A:README.md:9).
- (b) Whether an appex must have the App Sandbox entitlement. We believe it must, and the design assumes it.
- (c) Whether the host must be sandboxed. Prosper is not (P:scripts/Prosper.entitlements has no app-sandbox key), and
  we believe a host need not be.
- (d) Whether a host built by SwiftPM plus `bundle.sh` can declare a point. It may need a generated
  `.appextensionpoint` file under `Contents/Extensions`, signed with the app (P:scripts/bundle.sh:190-213).
- (e) Whether the host sees an appex inside a **third-party** app bundle in `/Applications`, and whether the user
  must first enable it in a system UI (`EXAppExtensionBrowserViewController` or System Settings). If the host cannot
  see it, that extension uses mode (b) alone (below); nothing else in the design changes.
- (f) Whether one appex can serve several scene ids. If it cannot, we fall back to one extension point per surface
  (`eu.illegible.prosper.panel`, `.tile`, ...).
- (g) Whether an `EXHostViewController` can sit inside a SwiftUI hierarchy (through `NSViewControllerRepresentable`)
  and inside a non-activating panel.
- (h) How the hosted view takes keyboard focus. That is, whether key events reach the remote view only while the
  host's `EXHostViewController` view is first responder.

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
  **TO VERIFY IN SPIKE:** where it is registered: a launchd-registered service declared from the Prosper bundle
  (a `MachServices` entry of a bundled launch agent, registered with `SMAppService`), or an anonymous
  `NSXPCListener` whose endpoint the app reaches another way. A sandboxed client may also need a
  `com.apple.security.temporary-exception.mach-lookup.global-name` entitlement for the name.
- **Verifying the peer.** On every new connection Prosper reads the peer's audit token, not its pid, and checks the
  peer's code against the requirement `anchor apple generic and certificate leaf[subject.OU] = "<team_id>"` plus the
  app's bundle id from the record (the Marketplace listing or the enable sheet's record, section 7). A peer that
  matches no enabled record is refused before any op runs. **TO VERIFY IN SPIKE:** the API for this
  (`NSXPCConnection.setCodeSigningRequirement` on macOS 13+, or `SecCodeCopyGuestWithAttributes` with the audit token)
  and whether a private audit token read is still needed.
- **Lifecycle.** Grants, scopes and the audit trail belong to the record, not the connection, so they persist across
  reconnects. When Prosper quits or restarts, the connection is invalidated: the SDK client reconnects with backoff
  (1 s doubling to 30 s) and resubscribes, and the host resends each feed's whole state. Terminal streams end as in
  section 5 ("the extension dies") and the app reattaches. When the app quits, Prosper treats it as the extension's
  death (section 5). Prosper never launches the app itself.
- **Focus.** The terminal focus gate (section 5) uses the app's own key window in place of the hosted scene's: the
  app sends `terminal.focus` and Prosper also checks that the app is frontmost.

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

- the island's `dch --ls-json --follow` stream (PA:AgentIsland/AgentIslandController.swift:394-399, parsed at
  PA:AgentIsland/AgentIslandModel.swift:897-902);
- X-ray's `--questions` and `--json` refs reads (PA:AgentWindow/XrayRequests.swift:112, 138;
  PA:AgentWindow/XrayRefs.swift:3-8);
- the pool status (PA:Extensions/ExtensionHostAPI.swift:1720-1723).

### Feeds

| Op / event | Shape | Mode | Grant | Limits |
| --- | --- | --- | --- | --- |
| `sessions.list` / `sessions.changed` | `{rows:[SessionRow]}`, always the whole list | pull, and push on every list change | `feed.sessions` | push coalesced to ≤ 4/s; ≤ 2,000 rows; strings ≤ 4 KB |
| `sessions.state` (event only) | `{name, from, to, reason, at}` | push | `feed.sessions` | ≤ 20/s per extension |
| `questions.list{session?}` / `questions.changed` | `{session, questions:[{qid, text, asker, options:[String], asked_at, state}]}` | pull, and push when X-ray re-reads | `feed.questions` | text ≤ 8 KB; ≤ 200 per session |
| `prs.list{session?}` / `prs.changed` | `{session, prs:[{url, repo, number, title, state, mergeable, checks}]}` from the row's `meta.prs` | pull and push | `feed.prs` | ≤ 100 per session |
| `refs.list{session}` | `{session, refs:[{kind: file\|pull\|issue\|ticket\|commit\|url, value, defined, count}]}` | pull | `feed.files` | ≤ 500 refs; one call per session per 2 s |
| `files.open{session, path}` | a read-only `FileHandle` over XPC (Lua: `host.fs.read` rules, 1 MiB text) | pull | `feed.files` | the path must be one of that session's refs, must exist, and must not be a secret path (P:extensions.md:421); 8 open at once |
| `ledger.questions` / `ledger.changed` | `{questions:[{id, project, text, asked_at, state, session?}]}` | pull, and push on a WAL change | `feed.ledger` | read-only (`SQLITE_OPEN_READONLY`) on the file the user picked in the record's Settings; ≤ 500 rows |
| `ccpool.status` / `ccpool.changed` | today's shape `{running, port, current, accounts:[{label, state, until}]}` | pull and push | `feed.ccpool` | ≤ 1/s |
| `forge.prs` / `forge.detail{url}` | not planned: forge access goes through the resident helper (section 9) | | | |

`SessionRow` is the full `--ls-json` row as Atrium decodes it (A:plugins/built-in/AtriumDchFeed/SessionRow.swift:33-57,
83-86): `name, alias, state, state_reason, activity_epoch, agents, cwd, group, harness, shells, subagents, meta,
clients, passive_clients, cols, rows`, plus `host` for a remote session. Two fields are always **removed**:
`transcript_path` and every `*_session_id`. They point into `~/.claude`, which is never exposed (section 6).
`meta` passes through as dch sends it, so a new dch field reaches extensions without a Prosper release.

### Actions

| Op | Args | Result | Grant | Limits and checks |
| --- | --- | --- | --- | --- |
| `questions.answer` | `{session, qid, text}` | `{delivered:true}` or an error | `act.answer` | runs X-ray's own answer path, `dch --xray <n> --answer <qid> - --json --notify <asker>` with the text on stdin (PA:AgentWindow/XrayAnswer.swift:9-12); text ≤ 16 KB; ≤ 10/min; the qid must be open in the latest `questions.list` |
| `sessions.start` | `{name, cwd, harness: claude\|codex\|shell, group?, host?}` | `{name}` | `act.sessions.start` | the same path as `ctl sessions.new` (PA:Control/ControlSessions.swift:424); `cwd` must be an existing directory and not a secret path; ≤ 6/min. No free-form command: an arbitrary argv would be the System Access tier under another name |
| `sessions.stop` | `{name}` | `{stopped:true}` | `act.sessions.stop` | named sessions only, never all (PA:AgentIsland/AgentIslandActions.swift:1110-1111); ≤ 6/min; no undo, which the enable sheet says |
| `terminal.attach` | section 5 | a stream id | `terminal.read`, plus `terminal.write` for active | section 5 |
| `panel.open{scene}` / `panel.close{scene}` | | | none (the extension's own scenes) | ≤ 2/s |

Every action is checked again on the host at call time: the grant, the session scope, the rate, and the size.
Nothing about an action is trusted from the client.

## 5. Terminal attach

Prosper owns the dch client and the extension owns the pixels. The extension renders with its own libghostty.
Atrium and Prosper pin the same fork, `ventsislav-georgiev/libghostty-spm` at `2.2.2026110702-prosper.2`
(P:app/Package.swift:65-68; A:Package.swift:23). A version skew therefore affects only rendering, never the byte
stream.

- **Attach.** `terminal.attach{session, cols, rows, mode: "passive"|"active"}` makes the host spawn
  `dch -E --passive -a <name>` on a pty it owns, with `DCH_SOCKET_DIR` set as AgentTerminal sets it. That is
  AgentTerminal's attach (PA:AgentWindow/AgentTerminal.swift:47, `dch -E -a <name>` with `DCH_SOCKET_DIR`) plus dch's
  attach-time `--passive`, as Atrium already does (A:plugins/built-in/AtriumDch/DchTerminal.swift:124-125). The host records
  the client's pid. The reply is `{stream, cols, rows}`.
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
- **Limits.** At most 8 streams per extension and 16 per app.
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

A native extension is in its own sandbox container and reaches none of these by itself (TO VERIFY IN SPIKE (b)).

## 7. Distribution

**Marketplace kind `native`.** A listing, not a package. The server stores no app binary, so today's 256 KB packed
cap (P:server/src/market.ts:101-103) stays for `extension` and `theme` blobs and the 512 KB kit cap (:104) stays for
kits. A `native` listing is a signed manifest of at most 16 KB:

```json
{"kind":"native","id":"io.github.example.board","title":"Board","version":"1.4.0",
 "app_bundle_id":"io.github.example.Board","appex_bundle_id":"io.github.example.Board.ProsperUI",
 "team_id":"ABCDE12345","min_macos":"15.0","min_prosper":"2.300.0",
 "grants":["feed.sessions","feed.questions","terminal.read"],
 "get":{"homebrew_cask":"example-board","download":"https://example.org/Board.zip"}}
```

The server needs a third kind beside `theme` and `extension` (market.ts:129), with its own size check, and the same
rule that a kind never changes (market.ts:219-221).

A `native` listing can be either mode, or both: `appex_bundle_id` is present for mode (a) and omitted for an
own-windows-only extension, whose checks below apply to the app at `app_bundle_id`. The listing's `app_bundle_id`
and `team_id` are also what mode (b)'s XPC peer check matches (section 3).

**Install path.**

1. The user picks the listing.
2. Prosper shows the cask command to copy and the download link. Prosper does not install apps itself.
3. When the appex appears (section 3 (e)), or a mode (b) app first connects, Prosper checks it:
   - the signature, with `SecStaticCodeCheckValidity` and the requirement `anchor apple generic and certificate
     leaf[subject.OU] = "<team_id>"`;
   - notarization (Gatekeeper assessment of the containing app, TO VERIFY IN SPIKE);
   - that `appex_bundle_id` and the plist `ProsperExtension.id` both match the listing.
4. A mismatch is refused with a reason.
5. Then the enable sheet appears.

An appex found without a listing (a local build) gets the same checks except the listing match. It is labelled
"Not from the Marketplace".

**Updates.** The app updates itself through its own updater or Homebrew. Prosper re-checks the signature whenever the
appex's `CFBundleVersion` changes, and holds new grants for review. **Removal.** When the app is deleted, its identity
disappears from the matching sequence. Prosper then closes the scenes, drops the record's grants, and keeps the audit
lines.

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
| `dch -E --passive -a`, `--active/--passive` (A:DchTerminal.swift:124-128) | `terminal.attach` |
| `dch --xray <n> --answer` (A:ARCHITECTURE.md:283-300) | `questions.answer` |
| spawn and stop | `sessions.start` / `sessions.stop` |
| `dch --read --recent 500` and transcript reads, for prompts, PR links and files (A:ARCHITECTURE.md:253-275) | `questions.changed`, `prs.changed`, `refs.list` and `files.open`; no transcript access |
| Kit ledger SQLite (A:plugins/built-in/AtriumKitLedger) | `ledger.questions` |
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
  - on revoke, Prosper kills the helper (the pid it started, SIGTERM then SIGKILL).

## 10. Phases

Each phase ships on its own. Sizes: S ≤ 1 day, M 2-5 days, L more than a week.

| # | Phase | Size | Entries |
| --- | --- | --- | --- |
| 0 | ExtensionKit spike (#2618) | M | answers TO VERIFY items (a)-(h); sample appex, panel scene, XPC echo |
| 1 | **Atrium's board inside Prosper, read-only** | L | 1a mode (b) first, since it has no ExtensionKit unknowns: the XPC Mach service, peer signature check, reconnect, enable sheet (M); 1a2 mode (a) host point, discovery and appex signature check, after the spike (M); 1b `ProsperExtensionKit` SDK, XPC envelope, subscribe (M); 1c panel point with window, hotkey and placeholder (M); 1d feeds `sessions`, `questions`, `prs`, `ccpool` with the field strip and limits (M); 1e grants store, Settings Grants section, scoping and audit log with `ctl extensions.audit` (M) |
| 2 | Lua live panels (#2619) | M | 2a `contributes.views` panel and `host.panel.*` (M); 2b new node kinds and the `board` root (M); 2c the same feeds as Lua events (S) |
| 3 | Actions | M | 3a `questions.answer` (S); 3b `sessions.start` / `sessions.stop` with the once-per-extension first-use strip (M) |
| 4 | Terminal attach | L | 4a passive stream with backpressure and death handling (M); 4b active mode with the focus gate, resize and held size (M) |
| 5 | Files and ledger | M | 5a `refs.list` and `files.open` (M); 5b `ledger.questions` and the ledger path setting (S) |
| 6 | Resident helper supervision | M | 6a `system.helper` grant, footer entry and revoke (S); 6b helper start, restart with backoff, stop on disable, revoke or quit, stdio JSON lines relayed as v2 envelopes, and the start and stop audit lines (M) |
| 7 | More surfaces | M | 7a `xray-tab` (S); 7b `sessions-section` (S); 7c `settings` (S); 7d `tile.*` in Agent Sessions panes (M) |
| 8 | Marketplace `native` kind | M | 8a server kind, size check and listing UI (M); 8b install-path checks and update re-check (S) |

Phase 1 is usable by Atrium from a local build, before phase 8 lists it. Mode (b) does not wait for the spike; phase 0
gates only the mode (a) parts (1a2, 1c and phase 7).

## 11. Open questions

Decided 2026-12-15:

- SDK licence: `ProsperExtensionKit` is GPLv3, like Prosper (section 3).
- Feed grants: one click, granted together in the enable sheet (section 6).
- Action grants: confirmed once per extension at first use, not per session (section 6).
- Forge: the extension's resident helper under an explicit System Access grant, not a host-side feed (section 9).
- Native modes: hosted ExtensionKit scenes and own windows over Prosper's XPC service are two equal, first-class
  modes, and one extension can use both (sections 2 and 3).

1. **Operator.** Is "Prosper never installs apps, only links to Homebrew or a download" right, or should it run the
   cask?
2. **Operator.** Should `v1 host.dch.sessions()` stay ungated forever, or move behind `feed.sessions` at `api_level 2`
   only (as proposed)?
3. **Author.** Is macOS 15 (Prosper's floor) acceptable for the scene target, or is macOS 26 firm?
4. **Author.** Do you need screen, tmux or local-shell sessions inside Prosper, or only dch sessions?
5. **Author.** Which native mode does Atrium start in: own windows (plugins run as today) or hosted scenes (the
   plugin host runs in the resident helper)? Plugins work in both (section 9).
6. **Author.** Which ledger fields does your ledger square need beyond `{id, project, text, asked_at, state}`?
7. **Author.** Are Atrium's settings fine in your container, or should they show in Prosper's Settings page scene from
   phase 1?
