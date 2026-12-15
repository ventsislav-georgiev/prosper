# Prosper for Windows: app shell design (#2561)

Status: design, 2026-12-14. Base: main at 1cf2527. Builds on #2557-#2564 (ProsperCore on Windows CI).

## 0. Approach in one paragraph

The operator's direction: reuse the code and its fixes, and abstract only what is OS or UI specific, so effort goes
into one shim. That is the shape already on main: `app/Core` (ProsperCore) holds the logic and builds and tests on
Windows (`.github/workflows/windows-core.yml`), and everything an OS must do sits behind seams
(`app/Core/Sources/ProsperCore/PlatformServices.swift`). The "shim" is therefore not a fake AppKit (AppKit and SwiftUI
are tens of thousands of lines of Apple framework; no project ports them, and the app's ~170k lines of
`app/Sources/ProsperApp` call them directly). It is: (1) keep moving each IN feature's decisions into ProsperCore
behind a seam, the #2559-#2562 pattern, so the Mac app and Windows run the same code and the same tests; (2) a small
Windows shell that implements those seams with Win32 and draws three surfaces. A fix to a core decision lands once and
both platforms get it; only the seam implementations and the views are per platform.

Claims about third-party projects (swift-winrt, WinUI, WinSparkle, Inno Setup, Swift-on-Windows runtime packaging,
code-signing products) are from memory, not checked against the web (workers here cannot browse). Each is marked
"(check)" and the slice that first depends on it verifies it in CI.

## 1. Feature scope for v1

Walk of `app/Sources/ProsperApp` (folder, size in Swift lines at base):

| Feature | Where | Verdict | Why |
|---|---|---|---|
| Calculator, units, time zones, currency, emoji | `app/Core/Sources/ProsperCore/Commands/` (Calc.swift, UnitConvert.swift, TimeConvert.swift, Currency.swift, Emoji.swift) | IN, already core | Nothing to move (below) |
| Launcher (command palette) | `Commands/` (2626), `RunnerPanel.swift`, `CommandRouter.swift` | IN | Answer steps are core; app search and ranking need one core move (C1) |
| App index for the launcher | `Commands/AppIndex.swift` (272, AppKit) | IN | Windows source is the Start menu; search logic moves (C1) |
| Clipboard history | `Clipboard/` (2258) + core store | IN | Store, item, crypto are core (#2560-#2564); capture policy and list model move (C2, C3) |
| Snippets / text expansion | `Snippets/` (781) + core expander | IN | Expander is core (#2559, #2563); keyword merge moves (C4) |
| Quicklinks | `Commands/` + `Resources/extensions/quicklinks` (Lua) | LATER | Lives in a Lua extension; needs the extension host |
| Extensions (Lua host) | `Extensions/` (14716), `LuaRuntime`, `CLua` | LATER | Lua runtime imports Foundation only and is portable; the host API is AppKit/IOKit/Carbon. v1 runs native answers with no host (calc is then ungated, `CommandRouterCore.swift:106-109`) |
| File search, quickdirs, file actions | `Commands/FileSearchEngine.swift`, `Quickdirs.swift`, `FileActions.swift` | LATER | Spotlight/UTType today; Windows Search is its own project |
| Settings window | `SettingsWindow.swift`, `Preferences.swift`, `Theme/` | IN (minimal) | v1: a JSON settings file plus tray-menu toggles; no settings UI port |
| Analytics, CalendarBar, Theme (beyond light/dark) | `Analytics/`, `CalendarBar/`, `Theme/` | LATER | Not core to the asked set |
| Licensing / supporter / sync | `Licensing/` (1986) | LATER | Every feature is free (`Licensing/Entitlements.swift:2-4`); sync payload is LZFSE, Apple-only |
| Remote/phone server, dch, Control CLI | `Server/`, `SessionBackend/`, `Control/` | LATER | Phone clipboard and snippets arrive through these |
| Local LLMs, autocomplete | `MLXEngine.swift`, `Model*.swift`, `LoRA*.swift`, `Autocomplete/` | OUT | Operator: no local LLMs; MLX is Apple silicon |
| AgentIsland, AgentWindow, Harness, Kit, AgentPool | `AgentIsland/`, `AgentWindow/`, `Harness/`, `Kit/`, `AgentPool/` | OUT | Operator: no agent island, no account pool |
| Hammerspoon compatibility, HyperKey, mouse, window layout | `app/Examples/extensions/hammerspoon-compat`, `Extensions/HyperKey.swift`, `Mouse/`, `WindowLayout.swift`, `DragSnapController.swift` | OUT | Operator: no Hammerspoon; the rest is macOS input/window plumbing |
| Menu bar manager, System stats, fan, lid sleep, audio mixer | `MenuBar*.swift`, `SystemStats/`, `LidSleepHelper.swift`, `AudioMixer/` | OUT | Darwin-only (AX, SMC, IOKit, CoreAudio taps) |
| Finder, ScreenTools, TextViewer, ManagedConfig | `Finder/`, `ScreenTools/`, `TextViewer/`, `ManagedConfig*/` | OUT (Finder, ScreenTools), LATER (TextViewer, ManagedConfig) | Finder AX and ScreenCaptureKit are Mac only |

**The calculator** lives in ProsperCore today: `app/Core/Sources/ProsperCore/Commands/Calc.swift`, reached through
`CommandRouterCore.calcResult` (`CommandRouterCore.swift:121`), which asks the `calc.eval` Lua extension when a host is
live and otherwise answers with native `Calc`. `CalcTests` already runs in windows-core.yml. Nothing to move: the
Windows launcher calls `CommandRouterCore.calcResult(q, host: { nil })` and gets the native answer. The calc
extension's extra functions (`Resources/extensions/calc/init.lua`, 197 lines) come back when the Lua host does.

**Recommendation:** v1 = launcher (calc, units, time, currency, emoji, app launch), clipboard history (text, links,
emails, colors, files; images one slice later), snippet expansion from the local snippets file, tray icon, start at
login, updater. Reason: each is either core already or one seam away, and together they are the "core" the operator
named.

## 2. What is still Mac-only in each IN feature, and the core moves

| Feature | Mac-only today (file:line) | Seam it needs |
|---|---|---|
| Launcher answers | none (core) | `LauncherPreferences` (exists) |
| Launcher search and ranking | `CommandRouter.swift:436` `unifiedSearch` reads `AppIndex.shared`, `MenuCommandIndex`, `QuicklinkStore`, `ExtensionRegistry` directly | C1: `AppCatalog` seam |
| App index | `AppIndex.swift:5` `AppEntry` (bundle URL, bundle id), `:108` search, `:126` aliases; scan dirs are Mac paths | C1 moves entry + search; source per OS |
| Clipboard capture | `ClipboardMonitor.swift:79` concealed markers, `:95` size caps, `:215` poll by change count, `:374` event payload, all mixed with `NSPasteboard` reads (#2566: moved to `ProsperCore/Clipboard/ClipboardCapture.swift`) | C2: `ClipboardSnapshot` value in, `CaptureDecision` out |
| Clipboard change signal | `ClipboardStore.swift:25-29`, `:810`: `@Published`/`ObservableObject` only `#if canImport(Combine)`; on Windows nothing tells a view the list changed | C2 adds `onChange` closure |
| Clipboard list model | `ClipboardHistoryModel.swift` query + kind filter, day sections, visual order, filter cycle, reselect and after-delete (moved from `ClipboardPanel.swift` by #2570; section titles stay in the panel) | C3 (done): `ClipboardHistoryModel` over `[ClipboardItem]`, sections take an injected `now` and `Calendar` |
| Clipboard copy-back and paste | `ClipboardServices.swift:80` (NSPasteboard), `ClipboardPanel.swift:211` (synthetic Cmd-V) | per-OS shell code, no move |
| Device key | `ClipboardServices.swift:15`, `DatabaseKey.swift:63` | `ClipboardCrypto.KeySource` (exists); Windows: DPAPI |
| Snippet keywords | `SnippetKeywords.swift` `SnippetKeywords.effectiveKeywords` merge (store, collections, phone, Text Replacements; moved from `SnippetServices.swift` by #2576) | C4 (done): pure merge in core, phones as `PhoneKeywordSet`; Windows passes no phone sets, no replacements |
| Snippet keyboard | `SnippetServices.swift:89` `MacSnippetKeyboard` (CGEvent, pasteboard, RTF) | `SnippetKeyboard` (exists); Windows implements it |
| Settings keys | `Preferences.swift` (Mac defaults keys and default values) and `Shortcuts.swift` `ShortcutStore` (hotkey keys and default combos) (#2578: the v1 subset moved to `ProsperCore/Settings/SettingsKeys.swift`) | C5 (done): `SettingsKeys` (key strings, `SettingsKeys.Defaults`, `SettingsKeys.HotKey` = the Mac `KeyCombo` JSON); Mac `Preferences` and `ShortcutStore` read them; the rest stays Mac-only |

Core-move entries (each one worker, about 60 tool calls, same pattern as #2559-#2562: move, keep the Mac behaviour
byte-for-byte, Mac wrapper calls the core, core tests run on Windows CI):

- **C1 Launcher app catalog and unified ranking.** Move `AppEntry` (without `NSImage`), `AppIndex` search, lowercased
  cache and `aliasTarget` into `ProsperCore/Commands/AppCatalog.swift`, behind `protocol AppCatalogSource { func
  scan() -> [AppEntry] }`; move the app-and-quicklink ranking half of `unifiedSearch` (`CommandRouter.swift:436-590`)
  as `UnifiedRanker.rank(query:apps:links:)`. Menus, bookmarks and the registry stay in the app. Done: Mac rows for
  `AppIndexTests`/`UnifiedSearch*` green unchanged; new core rows run on Windows.
- **C2 Clipboard capture policy and change signal.** Core `ClipboardCapture.decide(_ snapshot: ClipboardSnapshot)`
  where the snapshot is `{changeCount, markers: Set<String>, text?, pngBytes+size?, fileURLs}`; the decision covers
  concealed/transient markers, the soft/hard size caps, `suppressNext`, `skipHistoryChange` and the
  `clipboard.changed` payload clip. `ClipboardMonitor` builds the snapshot from NSPasteboard and applies the decision.
  Add `public var onChange: (() -> Void)?` to `ClipboardStore`, called where `items`/`notice`/`receiving` change.
- **C3 Clipboard history list model.** Move `bucket` (sections), the query/kind filter, `cycleFilter`, `reselect`,
  `afterDelete` and `clipboardVisualOrder` from `ClipboardPanel.swift` into `ProsperCore/Clipboard/
  ClipboardHistoryModel.swift`; the SwiftUI panel renders the model. Calendar-dependent rows take an injected `now`
  and `Calendar` so they are deterministic on both CI hosts.
- **C4 Snippet keyword merge.** Move `effectiveKeywords(_:collections:phone:replacements:)` and `effectiveTrigger`
  into core with the phone set as a plain value type (PhoneSnippetStore stays Mac). Small; can pair with C5.
- **C5 Settings key catalog.** A core `SettingsKeys` enum with the v1 subset (launcher and clipboard hotkeys,
  `clipboardHistoryMaxItems`, snippet switches and ignored apps, emoji prefs) and their defaults; Mac `Preferences`
  reads its keys from it. Both shells then read the same names from their own `UserDefaults`. Done in #2578
  (`ProsperCore/Settings/SettingsKeys.swift`): `clipboardHistoryEnabled`, `clipboardHistoryMaxItems` (500, clamped
  10...5000), `snippetsEnabled`, `snippetsAutoExpand`, `snippetsExpandOnWordBoundary`, `snippetsRestoreClipboard`,
  `snippetsIgnoredBundleIds` (the Mac's list; Windows seeds its own exe names), `emojiSuggestionsEnabled`,
  `emojiSkinTone`, `emojiGender`, and the hotkeys `shortcut.runner` (Cmd+Space), `shortcut.runnerSpace`
  (Option+Space), `shortcut.clipboard` (Shift+Option+A), each stored as the Mac's `KeyCombo` JSON (macOS kVK key code
  plus Carbon modifier mask, `SettingsKeys.HotKey`). Windows keeps them in its settings file, not `UserDefaults`
  (section 4, Data folder), and W5/W10 map a stored combo to Win32 codes: Carbon option to `MOD_ALT`, shift to
  `MOD_SHIFT`, control to `MOD_CONTROL`, command to `MOD_WIN`, and the kVK code through a kVK-to-VK table (kVK_Space
  0x31 to `VK_SPACE`, kVK_ANSI_A 0x00 to 'A' 0x41, letters and digits by their ANSI position). Mapped, the Mac
  defaults read Win+Space (Windows' own input-language switch, so W5 does not register `shortcut.runner` by default),
  Alt+Space (section 4's launcher default) and Alt+Shift+A; section 4 named Alt+Shift+V for the clipboard list, an
  open choice for W5/W7 (open question in the #2578 report).

C1-C5 touch disjoint files and can run in parallel (C2 and C3 both touch the Clipboard folder of the app but not the
same files; run them one after the other if the supervisor prefers one Clipboard writer at a time).

## 3. UI technology

None of SwiftUI is shared in any option; the shared code is ProsperCore plus whatever C1-C5 move. Options:

| | (a) Swift + WinUI 3 via swift-winrt | (b) C# WinUI/WPF front end + ProsperCore DLL (C ABI) | (c) Swift + Win32 |
|---|---|---|---|
| Build on windows-2022 from Macs | SwiftPM plus generated WinRT bindings and the Windows App SDK NuGet; bindings must match the Swift toolchain (check) | `dotnet` is on the image (check), plus the Swift DLL build and runtime DLL staging; two build systems | Plain `swift build`; `import WinSDK` ships with the toolchain; the pipeline already green in windows-core.yml |
| Maturity | swift-winrt is The Browser Company's (Arc for Windows); its maintenance after that company's 2025 change of hands is uncertain (check). No XAML compiler in Swift: views in code | WPF and WinUI from C# are mature | Win32 is frozen and stable; Swift's WinSDK overlay is used by the toolchain itself |
| Threading | WinUI dispatcher on the UI thread; Swift `@MainActor` work must be pumped onto it | The core's `@MainActor` types (`ClipboardStore`, `SnippetExpander`) would run on a thread C# does not own; every call crosses a C ABI and needs a pump (check) | One process, one UI thread that runs the message loop and drains Swift's main queue; the keyboard hook callback runs on that thread, like the Mac tap callback on main |
| UI code shared | none | none | none |
| Look | Fluent, modern | Fluent (WinUI) or classic (WPF) | Classic controls; dark mode and rounded corners by DWM attributes and owner draw |
| Effort for 3 surfaces | High (bindings, runtime install of Windows App SDK, packaging) | Medium-high (C ABI surface for every call, JSON marshaling, two test suites) | Medium (one popup, one list, one tray; about 1.5-2.5k lines) |

**Pick: (c) Swift + Win32.** Reasons: every Windows proof is a CI run, and (c) adds no toolchain, package or runtime
beyond what windows-core.yml already builds; the threading model matches the Mac's (hook, UI and `@MainActor` on one
thread), so the core's `@MainActor` seams are called the way the Mac calls them; it needs no C ABI and no second
language. The cost is looks: the launcher and list are owner-drawn (DirectWrite later), with dark mode via
`DwmSetWindowAttribute(DWMWA_USE_IMMERSIVE_DARK_MODE)` and a per-monitor-v2 DPI manifest. The views sit behind a
small internal `WindowsSurface` protocol in the shell, so a WinUI front end can replace them later without touching
services or core. This departs from the entry title's "WinUI views via swift-winrt": that was written before this
comparison; (a) stays the upgrade path once swift-winrt's state is checked.

Main-queue pumping is the one technical risk in (c) and is proven first (slice W2): the Win32 loop waits with
`MsgWaitForMultipleObjectsEx` and drains Swift's main dispatch queue each turn (on Windows, corelibs Foundation's
`RunLoop.main` / the `_dispatch_main_queue_callback_4CF` handle are the known hooks; check which one Swift 6.4.3
exposes).

## 4. Windows platform services

All live in the Windows shell package (`app/Windows`, see section 6), one file per service, each behind the same seam
the Mac implements where one exists.

- **Global hotkey.** `RegisterHotKey(hwnd, id, MOD_ALT | MOD_NOREPEAT, VK_SPACE)` on the shell's message-only window,
  `WM_HOTKEY` dispatches by id, `UnregisterHotKey` on change. A combo another app holds fails with
  `ERROR_HOTKEY_ALREADY_REGISTERED`: report it like the Mac's rejected combo (`GlobalHotKey.swift:50`), not silently.
  Defaults: launcher Alt+Space (PowerToys Run's default; it pre-empts the window system menu), clipboard history
  Ctrl+Shift+V would collide with paste-as-plain in many apps, so Alt+Shift+V; Win+V is Windows' own history and stays
  untouched. Both configurable in settings.json.
- **Clipboard listener.** `AddClipboardFormatListener(hwnd)`, `WM_CLIPBOARDUPDATE`. `GetClipboardSequenceNumber()` is
  the Mac `changeCount` (C2's snapshot field; Prosper's own writes are skipped by number). Read with
  `OpenClipboard` retried a few times (another process can hold it), `CF_UNICODETEXT`, `CF_HDROP` (files), and for
  images the registered "PNG" format or `CF_DIBV5` converted to PNG with WIC (COM; its own slice). Privacy markers,
  the Windows equivalents of `org.nspasteboard.ConcealedType` (`ClipboardCapture.concealedMarkers`, ProsperCore, #2566): the registered formats
  `ExcludeClipboardContentFromMonitorProcessing`, `Clipboard Viewer Ignore`, and `CanIncludeInClipboardHistory` with
  a zero DWORD; any one present means skip (check which ones current password managers set). Copy-back:
  `EmptyClipboard` + `SetClipboardData` (`CF_UNICODETEXT`, `CF_HDROP` built as `DROPFILES`).
- **Text expansion.** `SetWindowsHookExW(WH_KEYBOARD_LL, …)` installed on its own hook thread with its own message loop (#2592), so
  main-queue work never delays a keystroke; the callback hands each key to the main queue (at most 0.1 s) which feeds
  `SnippetExpander.handle(keyCode:typed:controlHeld:…)` (`SnippetExpander.swift:106`) and must return fast: Windows
  drops a low-level hook that exceeds `LowLevelHooksTimeout` (about 1 s on Windows 10+, check), so the injection runs
  through `SnippetKeyboard.afterKey` (posted message), never inside the callback. Typed text from
  `ToUnicodeEx` with the foreground thread's layout and the "do not change keyboard state" flag (bit 2, Windows 10
  1607+, check) so dead keys are not consumed. Injection: `SendInput` with `KEYEVENTF_UNICODE` for text, `VK_BACK`
  and `VK_LEFT` for erase and caret, `dwExtraInfo` = `0x50524F53` ('PROS', the Mac's `syntheticEventMagic`,
  `SnippetServices.swift:237`) and the hook skips events carrying it. Long bodies paste via clipboard plus Ctrl+V and
  restore the previous clipboard by sequence number, as the Mac does. `ignoresApp(bundleId)`: the lowercased exe
  name from `QueryFullProcessImageNameW`; `frontmostPID`: `GetForegroundWindow` + `GetWindowThreadProcessId`.
- **Secure input, fail closed.** Windows has no system secure-input flag. The core already defaults
  `secureInputActive` to true (`SnippetExpander.swift:77`); Windows reports false only when it has positively
  established the focused control is not a password field: a `SetWinEventHook(EVENT_OBJECT_FOCUS,
  WINEVENT_OUTOFCONTEXT)` handler asks UI Automation for the focused element's `UIA_IsPasswordPropertyId` and, for a
  classic EDIT, checks `ES_PASSWORD`; it caches `notSecure = true` for that element only on a definite "no". Unknown,
  UIA error, timeout, a focus change not yet evaluated, an elevated foreground window (UIPI blocks both hook and
  injection), or the secure desktop: all read as secure. Expansion then simply does not fire.
- **App index.** Scan `%ProgramData%\Microsoft\Windows\Start Menu\Programs` and `%APPDATA%\Microsoft\Windows\Start
  Menu\Programs` recursively for `.lnk` (and `.url`, `.appref-ms`), skipping links and reparse points; the display
  name is the file name, launch is `ShellExecuteExW` (`SEE_MASK_FLAG_NO_UI`) on the shortcut itself, on a thread of
  its own with its own COM, so a slow handler never blocks the loop and a failure shows in the popup (no target
  resolution, so admin-installed and per-user shortcuts behave as in Explorer). Store/UWP apps (`shell:AppsFolder`)
  are LATER. The scan runs off the loop thread: warmed at startup, again on a popup show when the last scan started a
  minute ago or more, never two at once; the popup shows at once with the last scan's rows (#2598).
- **Tray icon.** `Shell_NotifyIconW(NIM_ADD)` with `NOTIFYICON_VERSION_4` and a callback message; right click shows
  `TrackPopupMenu` (after `SetForegroundWindow`, the documented requirement) with Launcher, Clipboard history,
  Start at login, Open settings file, Check for updates, Quit. Re-add on the `TaskbarCreated` message (Explorer
  restart). Tray failure is non-fatal (CI runners may lack a shell).
- **Start at login.** `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, value `Prosper` =
  `"<install dir>\Prosper.exe" --background`, toggled from the tray. (With MSIX it would be a `StartupTask`; not
  chosen, section 5.)
- **Data folder.** `SHGetKnownFolderPath(FOLDERID_LocalAppData)` + `\Prosper`: `clipboard\` (the store's `dir`),
  `snippets.json` (the Mac's `~/.config/prosper/snippets.json`, `SnippetServices.swift:26-28`), `settings.json`,
  `device.key`, `logs\`. `UserDefaults` for the core stores that take one (FrecencyStore, CurrencyService,
  SnippetStore): keep it, so the shared code is unchanged; where corelibs Foundation persists it on Windows is to be
  shown in W1's output (check).
- **Settings (#2578, QA q1562).** Windows settings are local, not roaming: they live in
  `%LOCALAPPDATA%\Prosper\settings.json` (W10 builds the reader and writer), named by C5's `SettingsKeys` with its
  defaults for anything absent. Never a loose `<suite>.plist` at the root of `%LOCALAPPDATA%`: W1 showed corelibs
  `UserDefaults` writes `C:\Users\<u>\AppData\Local\<suite>.plist`, so any `UserDefaults` a core store still takes on
  Windows is pointed under the `Prosper` folder too.
- **Device key.** 32 bytes from `BCryptGenRandom`, sealed with DPAPI `CryptProtectData` (user scope,
  `CRYPTPROTECT_UI_FORBIDDEN`) into `device.key`; read with `CryptUnprotectData`; fed to
  `ClipboardCrypto.key(secret:)` like the Mac's file secret. Same rule as `DatabaseKey.fetchOrCreate`
  (`DatabaseKey.swift:63-77`): a file that exists but does not unprotect throws and is never overwritten, so the store
  shows its key notice (`ClipboardStore.keyNotice`) and holds clips in memory (#1285) instead of losing history.
  DPAPI binds the key to the Windows user, stronger than the Mac file's obfuscation.

## 5. Packaging, signing, updates

- **Installer: Inno Setup, per user** (`PrivilegesRequired=lowest`, installs to `%LOCALAPPDATA%\Programs\Prosper`, no
  admin prompt), plus the same files as a portable zip. MSIX is cleaner (atomic install, App Installer updates,
  `StartupTask`) but cannot install unsigned and a self-signed MSIX makes every user import a certificate first; it
  becomes the better choice only once a trusted certificate exists. WiX is heavier for a per-user app. Inno Setup is
  free, scriptable from CI (`ISCC.exe`; preinstalled on windows-2022 or one `choco install innosetup`, check).
- **What ships.** `Prosper.exe`, the Swift runtime DLLs (swiftCore, swift_Concurrency, Foundation and its ICU data,
  dispatch, BlocksRuntime, swiftWinSDK, swiftCRT; exact list from the toolchain's redist folder, check) and the MSVC
  runtime app-locally, the tray `.ico`, a manifest (per-monitor-v2 DPI, common controls v6). No Visual C++ or Swift
  installer for the user.
- **Signing** (operator question Q2): unsigned works but SmartScreen warns on every new download until reputation
  builds. The installer, `Prosper.exe` and the DLLs are signed with `signtool` in CI when a signing secret is present,
  and skipped with a warning when it is not, as release.yml already does for Sparkle (`release.yml:432-440`).
- **Updates: WinSparkle** (C DLL, reads a Sparkle appcast; EdDSA `sparkle:edSignature` support since 0.8, check),
  loaded by the shell, checking a separate `appcast-windows.xml` so the Mac feed and its Sparkle clients are never
  touched. The item's EdDSA signature is made with the same Sparkle `sign_update` the Mac job already fetches
  (`release.yml:358-366`), so no new key. WinSparkle's release is pinned by sha256 like Sparkle's. The Windows
  `sparkle:version` (and the build version the shell hands WinSparkle) is `MAJ.MIN.PAT.PRE`, PRE 999 for a release,
  0 for `-ci.N` and N for `-beta.N`, not the Mac's single-integer `CFBundleVersion`: WinSparkle 0.9.4 compares
  digit runs with `atoi`, and that integer passes `INT_MAX` from 2.147.483 on, where every version compares equal
  (QA q1612). `scripts/windows_appcast.py` writes it and merges the Windows feed itself, rewriting a published item
  still on the old integer from its `shortVersionString`; `merge_appcast.py` stays the Mac feed's.
  Two Windows feeds (#2613, QA q1614): WinSparkle 0.9.4 ignores `sparkle:channel` and offers the newest item of its
  feed, so the channel is the URL. `appcast-windows.xml` holds stable items only and is read by a release build;
  `appcast-windows-beta.xml` holds betas and stables (a beta install is offered the next stable) and is read by any
  pre-release build, `-ci.N` included (`UpdaterConfig.isPrerelease`, the same "-" rule as release.yml's
  PRERELEASE). #2614 (QA q1615 n1): the choice is settings.json's `"allowBetaUpdates"` (the Mac's key; read at launch,
  `UpdaterConfig.appcastURL(allowBeta:)`), defaulting to the build's own channel; a pre-release build writes `true` into
  a file that lacks it, so a beta tester stays on betas past a stable, and a stable install joins them by setting it
  (tray, "Open settings file"). Both are assets of the latest stable Release: a stable tag adds its item to both; a beta tag adds its
  item to the beta feed only and rewrites the stable feed without any pre-release item, then re-attaches both to the
  latest stable. Until a beta feed is published, the beta feed starts from the stable feed (which held the betas).
- **Release flow.** `scripts/release.sh` needs no change: it only tags (`release.sh:96-101`). `release.yml` gains a
  `windows` job on windows-2022 on the same `v*` tag, in parallel with the Mac job: build release, stage DLLs, Inno
  Setup, sign if a secret exists, upload the installer and zip as job artifacts. The Mac job (or a small final job
  that `needs:` both) downloads them, signs with `sign_update`, writes `appcast-windows.xml` (betas tagged the same
  way the Mac appcast does) and attaches all to the one GitHub Release. A `-beta.N` tag is a pre-release for both
  platforms; on Windows the beta channel is the separate beta feed above, not the channel tag.

## 6. Phase plan (ledger-ready slices)

The shell is a new SwiftPM package `app/Windows` (depends on `../Core` by path), so neither the Mac app's
`app/Package.swift` nor its CI resolves it. windows-core.yml grows to build and test it (its `paths:` gain
`app/Windows/**`). Every slice's proof is a windows-core.yml run; the Mac suite must stay green for the C slices.

| # | Title | Done when | CI proof | Files | Parallel |
|---|---|---|---|---|---|
| W1 | Smallest end-to-end: a Windows exe that links ProsperCore | `prosper-smoke.exe calc "2+3*4"` prints `14`, `units "5 km to mi"` prints a value, and `clip-roundtrip` writes text and a PNG into a temp ClipboardStore under a fixed test key, reloads it in a new store, prints the item count, exits non-zero on any mismatch; it also prints where `UserDefaults` persisted | windows-core.yml: `swift build -c release --product prosper-smoke`, run the three commands and check output, upload `prosper-smoke.exe` plus the runtime DLLs as an artifact (`actions/upload-artifact`) | `app/Windows/Package.swift`, `app/Windows/Sources/ProsperSmoke/main.swift`, `.github/workflows/windows-core.yml` | Yes, with C1-C5 |
| W2 | Win32 shell skeleton and main-actor pump | GUI-subsystem `Prosper.exe` with a message-only window, a tray icon (non-fatal), Quit; `--selftest` posts a message, runs a `@MainActor` Task and a `DispatchQueue.main.async` block through the loop and exits 0 | windows-core.yml runs `Prosper.exe --selftest` with a 60 s step timeout | `app/Windows/Sources/ProsperWin/{main,MessageLoop,Tray}.swift`, workflow | After W1 |
| W3 | Data folder and DPAPI device key | `WindowsDeviceKey` creates, rereads (same key), refuses to overwrite a corrupt file (throws), and a ClipboardStore sealed under it round-trips | `swift test` in `app/Windows` (real DPAPI on the runner, temp folders) | `.../WindowsDeviceKey.swift`, `.../DataFolder.swift`, tests | After W2; parallel with W4 code |
| W4 | Clipboard listener and history capture | text, link, email, color, files captured through C2's decision; privacy formats skipped; own writes skipped by sequence number; copy-back | seam rows with a fake clipboard source; one runner-only row writes the runner's real clipboard (an ephemeral VM) and reads it back | `.../ClipboardListener.swift`, tests | Needs C2, W2 |
| W5 | Global hotkey and launcher popup | Alt+Space shows a borderless topmost popup; typing runs calc/units/time/currency/emoji via CommandRouterCore with no host; Enter copies the answer; Esc hides | hotkey registration row (registers and unregisters an unusual combo); popup model rows without showing a window | `.../HotKey.swift`, `.../LauncherPopup.swift`, tests | After W2; parallel with W4 |
| W6 | Start-menu app index | apps listed and ranked through C1; Enter launches the `.lnk` | scanner rows over a temp folder of fake `.lnk` files; ranking rows are core | `.../StartMenuCatalog.swift`, tests | Needs C1, W5 |
| W7 | Clipboard history list | Alt+Shift+V shows the list (C3 model): search, kind filter, pin, delete, Enter copies and pastes into the previous foreground window | model rows are core; paste path behind a seam with a recorder | `.../ClipboardList.swift`, tests | Needs C3, W4 |
| W8 | Clipboard images | PNG/DIB captured via WIC, shown as a size row, copied back | WIC encode/decode rows on the runner | `.../ClipboardImages.swift`, tests | After W4 |
| W9 | Snippet expansion | keyboard hook, `WindowsSnippetKeyboard`, secure-input focus tracker; snippets from `snippets.json` | seam rows: expander driven with fake key events, recorder for SendInput batches, secure-input states (unknown = secure); no hook installed in tests | `.../KeyboardHook.swift`, `.../WindowsSnippetKeyboard.swift`, `.../SecureFocus.swift`, tests | Needs C4, W2 |
| W10 | Settings file and start at login | `settings.json` (C5 keys) read at launch and on change; tray toggles start at login (HKCU Run) | rows over a temp settings file; Run-key writer behind a seam (CI writes under a test key name only) | `.../Settings.swift`, `.../LoginItem.swift`, tests | After W2 |
| W11 | Installer and portable zip | Inno Setup script builds `Prosper-Setup-<ver>.exe` and a zip with all DLLs | windows-core.yml (or a new windows-package job) builds both and installs silently into the runner's profile, runs `Prosper.exe --selftest` from the install dir, uninstalls | `app/Windows/Installer/prosper.iss`, workflow | After W2 |
| W12 | Updater and release job | WinSparkle wired to `appcast-windows.xml`; release.yml windows job; signed appcast item | a `workflow_dispatch` dry run on a `ci/**` tag that produces the artifacts and the appcast without publishing | `app/Windows/Sources/ProsperWin/Updater.swift`, `.github/workflows/release.yml`, `scripts/windows_appcast.py` (its own merge, not `merge_appcast.py`) | After W11 |
| W13 | Code signing | signtool step active with the operator's chosen certificate | release dry run shows signed files (`signtool verify /pa`) | release.yml | Waits on Q2 |

Core moves C1-C5 (section 2) can start now, in parallel with W1-W2. Suggested order for one lane: W1, C2, W2, W3,
W4, C3, W7 (clipboard history first: the most asked-for and the most core already), then C1, W5, W6, then C4, W9,
then W10-W12. Slices that edit `.github/` or `scripts/` must say so in the entry, since workers do not touch those by
default.

## 7. Operator questions

- **Q1 Distribution.** (a) GitHub Releases of this public repo, same tags as the Mac app; (b) also winget (a manifest
  PR to microsoft/winget-pkgs per release, needs a stable installer URL); (c) Microsoft Store (needs MSIX and a
  developer account). Recommend (a) for v1, (b) once signed.
- **Q2 Code signing (money and a secret).** (a) Unsigned: free, SmartScreen "Windows protected your PC" on each new
  version until reputation builds; (b) an OV certificate from a public CA (yearly fee, and since 2023 the key must
  live in an HSM, so CI signing goes through the CA's cloud signing service); (c) Microsoft's Azure Trusted Signing
  (low monthly fee; eligibility for individual developers outside some countries was limited, check); (d) EV (more
  expensive; no longer gives instant SmartScreen reputation, check). Recommend (a) for the first betas, then (c) if
  eligible, else (b), before any public announcement. The certificate and its secret are the operator's to buy and
  hold; CI only reads a secret named in W13.
- **Q3 Release cadence.** Ship Windows on every `v*` tag alongside the Mac (recommended: one version number, one
  changelog, the Windows job may fail without blocking the Mac release while it is beta), or only on chosen tags.
- **Q4 Scope call: phone features.** Phone clipboard and phone snippets need the remote server (`Server/`), LATER in
  this plan. Recommend leaving them out of v1; confirm.
- **Q5 Scope call: extensions.** v1 has no Lua extension host (native answers only; quicklinks, bookmarks, translate
  and the rest of the bundled Lua extensions come later). Recommend confirming this, since quicklinks is a launcher
  feature some users treat as core.

## 8. Rulings and binding review notes

**Operator rulings, 2026-12-14 (OQ-244):** Q2 signing: unsigned for the first betas, then Azure Trusted Signing if
eligible, else an OV certificate, before any public announcement. Q1: GitHub Releases. Q4 and Q5: v1 leaves out the
phone features and the Lua extension host. UI: Swift + Win32. Q3 (the supervisor's call, as recommended): Windows ships
on every `v*` tag, and its jobs never block the Mac release while Windows is beta.

**QA q1556, binding on the slices named** (they override section 4 and 5 where they differ):

- **W9, secure input.** The WinEvent focus callback and the low-level hook arrive unordered, and in browser and
  Electron pages every field shares one HWND, so a cached "not secure" can belong to the previous element. Therefore:
  (a) at injection time, in `afterKey` and never in the hook, re-check the focused element through UI Automation
  synchronously and inject only on a definite "not a password field"; (b) on every key, `GetGUIThreadInfo`'s
  `hwndFocus` must equal the cached HWND, else secure; (c) the typed buffer lives in memory only, is cleared on any
  focus change or secure reading, and never reaches logs or Perf (the Windows hook does see password keystrokes);
  (d) positive check: a foreground process that is elevated, or that `OpenProcess` cannot open, reads as secure.
  Accepted limit, stated in the slice: terminals (sudo, ssh, runas prompts) never report IsPassword; the shipped
  `ignoresApp` defaults list the common terminals (Windows Terminal, conhost, PowerShell, cmd).
- **W4, privacy formats.** (a) Inside one `OpenClipboard`, test the markers with `IsClipboardFormatAvailable` or
  `EnumClipboardFormats` BEFORE any `GetClipboardData`: a delayed-rendering password manager would otherwise render the
  secret for us; (b) drop the read when the sequence number changed between before and after; (c) honour
  `CanUploadToCloudClipboard` = 0 as well as the three markers of section 4; (d) a source-app ignore list
  (`GetClipboardOwner`, its process id, its exe name), since web and Electron password managers set no marker.
- **W7 and W9, own writes.** Unlike the Mac, Prosper's own clipboard writes land in Win+V history and the cloud
  clipboard: every write Prosper makes (copy-back, the long-snippet paste and its restore) also sets
  `ExcludeClipboardContentFromMonitorProcessing`, `CanIncludeInClipboardHistory` = 0 and
  `CanUploadToCloudClipboard` = 0.
- **W12, release jobs.** The Windows appcast and the Release attachments get their own job, so a Windows failure never
  holds the Mac job (Q3); section 5's "the Mac job, or a final job that needs both" is replaced by this. WinSparkle
  pins the EdDSA public key so an unsigned or wrongly signed item is refused.
- **W11 and W13, Defender.** An unsigned exe with a low-level keyboard hook and `SendInput` may be flagged by Defender
  or SmartScreen heuristics: W11 runs a Defender scan of the installer on the runner and records the result, and the
  false-positive submission path is part of W13.
