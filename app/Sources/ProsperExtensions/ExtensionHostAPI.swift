import CryptoKit
import Foundation
import LuaRuntime
import ProsperEngineKernel
import ProsperExtensionKit

/// #915 (spec 3.5): the account pool's read-only, label-level status behind host.ccpool.status(), as a JSON object
/// {running, port, current?, accounts: [{label, state, until?}]}. Its owner (the native pool) sets `source` at launch;
/// unset, the answer is "not running, no accounts". Never a token, an account id or a header value. Read from any
/// thread (the source reads lock-guarded state only), like the other open reads.
package enum ExtensionPoolStatus {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _source: (@Sendable () -> String)?
    package static let off = #"{"accounts":[],"port":0,"running":false}"#

    package static var source: (@Sendable () -> String)? {
        get { lock.withLock { _source } }
        set { lock.withLock { _source = newValue } }
    }

    package static func json() -> String { source?() ?? off }
}

/// The native capabilities an extension may reach through `host.*`. Abstracted
/// behind a protocol so it can be faked in tests and so the Lua surface is
/// decoupled from the concrete MLX / clipboard / shell implementations.
///
/// All long-running natives are `async`; the host bridges them to synchronous
/// Lua calls with a hard timeout (see `ExtensionHost`). Extensions therefore
/// MUST run off the main thread. See docs/ADR-002-extensibility.md (§D6).
public protocol ExtensionHostServices: AnyObject, Sendable {
    // Clipboard (native store; the capture loop is never exposed).
    func clipboardRead() -> String?
    func clipboardWrite(_ text: String)
    func clipboardHistory(limit: Int) -> [String]
    // Local LLM (queued onto MLX; back-pressured).
    func llmComplete(_ prompt: String) async -> String
    func llmTranslate(_ text: String, target: String, source: String?) async -> String
    func llmChat(_ prompt: String) async -> String
    // Shell (user-permissioned).
    func shellRun(_ command: String) async -> String
    /// host.shell.run: output, whether it hit the cap (never marked in the text), and how
    /// the command ended (nil: nothing ran).
    func shellRunCapped(_ command: String) async -> (text: String, truncated: Bool, exit: ShellExit?)
    // Process control (privileged). Both route through `KillProcessSupport`, the
    // one place the refusal rules live — `processKill` re-checks them itself, so
    // an extension can never reach a signal past a guard.
    func processKillRefusal(pid: Int32) -> String?
    func processKill(pid: Int32, force: Bool) -> String?
    /// #3030: when `pid` started (`KillProcessSupport.startTime`), nil when it cannot be read.
    func processStartTime(pid: Int32) -> UInt64?
    /// #3030: as `processKill(pid:force:)`, only while `pid` is still the process that started at `expectedStart`.
    /// Its own requirement, so a host written before it still compiles; a host that answers one answers both.
    func processKill(pid: Int32, force: Bool, expectedStart: UInt64) -> String?
    // Outbound HTTP (trusted-extension capability; http/https only, size-capped).
    func httpRequest(method: String, url: String, headers: [String: String],
                     body: String?, timeout: TimeInterval) async -> HTTPResponse?
    // Focused-window geometry (Accessibility; same trust domain as the
    // autocomplete caret tracking). Coordinates are a top-left global space.
    func focusedWindowFrame() -> WindowFrame?
    func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool
    // Wall-clock, for cache keys / scheduling (the sandbox removes `os`).
    func currentEpochSeconds() -> Double
    // Local calendar breakdown of "now" (the sandbox removes `os.date`). JSON
    // { epoch, year, month, day, hour, min, sec, wday }. Powers e.g. openlid's
    // "stay awake until HH:MM".
    func currentLocalDateJSON() -> String
    // Per-extension settings (typed values declared in the manifest).
    func prefGet(extensionID: String, key: String) -> String?
    func prefSet(extensionID: String, key: String, value: String)
    // User notification.
    func notify(title: String, body: String)
    // Host-rendered menubar status item (upsert/remove by id), modal dialogs, and
    // a transient alert HUD — the openlid UI surface. Privileged (system
    // extensions only). `json` shapes are documented at the Lua surface. Dialogs
    // are async (they block on the user); the host bridges them to sync Lua calls.
    func menubarSet(extensionID: String, id: String, json: String)
    func menubarRemove(extensionID: String, id: String)
    func dialogPrompt(json: String) async -> String?
    func dialogConfirm(json: String) async -> Bool
    func alertShow(text: String, seconds: Double)
    /// #870 `host.config` (trusted only): `op` is plan/apply/status/remove/repair, `json` the Lua
    /// options, `owner` always the calling extension (never read from `json`). JSON result.
    func managedConfigCall(_ op: String, owner: ManagedConfigOwner, json: String) async -> String
    // App control + scripting + keyboard input source (§G/§P/§F). Control ops
    // (launch/hide/run-script/set-source) are privileged; reads (frontmost,
    // windows, current source, layouts) are open. `*JSON` return documented shapes.
    func appLaunchOrFocus(_ nameOrBundleID: String)
    func appFrontmostJSON() -> String
    func appWindowCount(bundleID: String) -> Int
    func appHide(bundleID: String)
    func runAppleScript(_ source: String) -> String
    func keyboardCurrentSource() -> String
    func keyboardLayoutsJSON() -> String
    func keyboardSetSource(_ id: String) -> Bool
    /// Present a native app chooser (NSOpenPanel over /Applications) and return the
    /// picked app as JSON `{bundleID, name}`, or "" if cancelled. UI affordance for
    /// settings panes (e.g. picking an app to override input source for).
    func chooseApp() -> String
    // Menu commands of the frontmost app (§B). `menusList` returns the cached
    // AX menu-bar walk as a JSON array of {id, path, title, shortcut}; `menusPress`
    // fires the item behind an id, false when the id is stale or unknown. Automation
    // tier — same AX grant `host.app.windows` already needs.
    func menusList() -> String
    func menusPress(_ id: String) -> Bool
    // Declarative per-app key remapping (§D) + synthetic key injection (§E). Rules
    // (a JSON array) are evaluated natively inside the shared event tap — NO Lua in
    // the keystroke path. An extension registers its full set from `on_launch`;
    // passing an empty array clears it. Privileged. `stroke` takes a combo spec
    // ("cmd+alt+i"); `system` a media-key name ("PLAY").
    func keysSetRules(extensionID: String, json: String)
    func keysStroke(_ spec: String)
    func keysSystem(_ name: String)
    // URL handling + default-browser control (§O). open / reads are open; setting the
    // default browser is privileged. When Prosper is the default browser, opened
    // links arrive as the `url.open` event ({ url }).
    func urlOpen(_ url: String, bundleID: String?) -> Bool
    func urlDefaultBrowser() -> String
    func urlSetDefaultBrowser(_ bundleID: String) -> Bool
    // Fallback web-search providers (the runner's Alfred-style "default results").
    // Reads/writes the native FallbackSearchStore; system-only since it edits the
    // launcher's behaviour. `list` → providers JSON array, `save` ← providers JSON,
    // `getMode`/`setMode` toggle always-append vs empty-only, `importBrowser` pulls
    // engines from the default browser and returns the count added.
    func fallbackList() -> String
    func fallbackSave(_ json: String)
    func fallbackMode() -> Bool
    func fallbackSetMode(_ on: Bool)
    func fallbackImport() -> Int
    // Filesystem reads (open) + path watching (privileged, §Q). A watch fires a named
    // handler with payload { paths }. The host owns the FSEventStream; it is released
    // on disable/reset. `hideSecrets` (#921): drop changes under a `SecretPaths` path.
    func fsExists(_ path: String) -> Bool
    func fsAttributesJSON(_ path: String) -> String
    func fsRead(_ path: String) -> String?
    func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool)
    func fsUnwatch(extensionID: String, path: String)
    // Whether a named macOS privacy grant (manifest `permissions`) is currently
    // held — e.g. "full-disk-access" for the bookmarks extension's Safari source.
    // Read-only; lets an extension degrade gracefully when a grant is missing.
    func permissionGranted(_ name: String) -> Bool
    // Filesystem: immediate subdirectory names of a path (tilde-expanded,
    // hidden entries skipped, sorted). Read-only — the only fs capability.
    func listDirectories(_ path: String) -> [String]
    // App launcher: ranked application matches for a query, as a JSON array
    // string `[{ "name": ..., "path": ... }]` (so the Lua layer can decode it
    // through host.json). Powers the `open` system extension's launcher list.
    func appsSearch(_ query: String) -> String
    // Snippets (native store + placeholder engine). All marshalled as JSON
    // strings (decoded Lua-side via host.json), like apps / fs. `snippetExpand`
    // resolves a keyword's snippet through `PlaceholderEngine` (dates, clipboard,
    // arguments, …) and returns the expanded text.
    func snippetsAll() -> String
    func snippetGet(name: String) -> String?
    func snippetSave(json: String)
    func snippetRemove(name: String)
    func snippetExpand(keyword: String, argsJSON: String?) -> String
    // #731: the phones' read-only sets (JSON array) and Settings' Remove of one device's set.
    func snippetsPhone() -> String
    func snippetRemovePhone(deviceID: String)
    // #732: the macOS Text Replacements (JSON array), read-only.
    func snippetsTextReplacements() -> String
    // Snippet management surface used by the extension's Settings page (Tier B):
    // the four expansion toggles (global `Preferences`), collections, ignored apps,
    // and a native "import from file" picker. JSON in/out, decoded Lua-side.
    func snippetConfig() -> String
    func snippetSetConfig(json: String)
    func snippetCollections() -> String
    func snippetSetCollections(json: String)
    func snippetIgnored() -> String
    func snippetSetIgnored(json: String)
    func snippetImportFile() -> String
    // Quicklinks (native QuicklinkStore: UserDefaults runtime store +
    // ~/.config/prosper/quicklinks.json mirror). Same JSON-marshalled pattern as
    // snippets; `save` upserts by name and keeps the file mirror in sync, so
    // importers (the migration extension) go through the store instead of poking
    // another extension's prefs.
    func quicklinksAll() -> String
    func quicklinkSave(json: String)
    // File finder: ranked Spotlight (`NSMetadataQuery`) matches for a structured
    // query. `optsJSON` is the `host.files.search{…}` options object `{ name, kind,
    // ext, in, content, limit }`; returns a JSON array string `[{ name, path,
    // display, isDir, kind, size, modified }]` (decoded Lua-side via host.json).
    // Async (the Spotlight gather is run-loop driven); read-only.
    func filesSearch(_ optsJSON: String) async -> String
    // File action: run a built-in file operation (open / reveal / quick look /
    // copy / trash …) against `path`. `id` is a reserved `file.*` action id. Used
    // by `host.files.act(id, path)`; the runner also dispatches these natively.
    func filesAct(id: String, path: String)
    // Open a standalone host-rendered window from a declarative component tree
    // (`host.window.open`). `nodeJSON` is a JSON `ExtensionViewNode` (e.g. a
    // `converter`); `extensionID` is the owning extension whose Lua globals the
    // window's controls (converter transforms / actions) dispatch back into.
    func openWindow(extensionID: String, nodeJSON: String)
    // Close the currently-open host-rendered window (`host.window.close`). Used by
    // form/dialog submit handlers to dismiss themselves after persisting.
    func closeWindow()
    // #2619 host.panel.*: the extension's own `[[contributes.views]] kind = "panel"` windows (ExtensionPanels).
    // `nodeJSON` is a JSON list/detail/grid tree. open/update return nil on success, else the error Lua gets as
    // `nil, err`; `activate` is true only for a call a person's action started (ExtensionHost decides).
    func panelOpen(extensionID: String, viewID: String, nodeJSON: String, activate: Bool) -> String?
    func panelUpdate(extensionID: String, viewID: String, nodeJSON: String) -> String?
    func panelClose(extensionID: String, viewID: String)
    // #2622 host.feed.* and the feed events: the v2 feeds a Lua extension reads with its grants (ExtensionLuaFeeds).
    // nil: a host with no feeds (every call answers not_granted, no push is subscribed).
    // #2731: the reader port (ExtensionLuaFeedReading); the app's ExtensionLuaFeeds conforms.
    var luaFeeds: (any ExtensionLuaFeedReading)? { get }
    // Open the Prosper Settings window at this extension's settings pane
    // (`host.settings.open(sectionID, anchor)`). `sectionID` nil → the extension's
    // first section; `anchor` is a section TITLE inside that pane to scroll to and
    // highlight (nil → top). Used by menubar "… Settings" items to deep-link.
    func openSettings(extensionID: String, sectionID: String?, anchor: String?)
    // Durable named timer (host.timer). The host owns the timer + persistence and
    // re-invokes a NAMED Lua handler (event "timer.fired") — no resident VM / live
    // closure. `every` distinguishes one-shot (after) from repeating; `seconds` is
    // the delay/period. See TimerScheduler + the stateless model in the plan.
    func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String)
    func timerCancel(extensionID: String, id: String)
    // Whether this extension's timer `id` is scheduled now (host.timer.scheduled, #1165).
    // Read-only; called on the thread that runs the Lua (an extension lane or main).
    func timerIsScheduled(extensionID: String, id: String) -> Bool
    // Structured logging (host.log) → os_log. level ∈ {"info","warn","error"}.
    func log(level: String, message: String)
    // Environment variable read (host.env.get) — the sandbox strips Lua's `os`.
    func envGet(_ name: String) -> String?
    // Power / caffeinate (privileged). Idle-sleep assertions are host-held keyed by
    // extension id (ExtensionResources) and reset on disable/quit. `kind` is
    // "display" | "system". Lid-sleep override goes through privileged pmset.
    func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool)
    func caffeinateSetDisableLidSleep(extensionID: String, on: Bool) async
    // Remote-wake: arm/disarm the daemon's dark-wake poll loop. The host injects
    // the derived wake id + worker URL; the extension supplies only enabled +
    // cadence + battery floor. `enabled == false` disarms.
    func caffeinateSetRemoteWake(extensionID: String, enabled: Bool, deviceID: String, intervalAC: Double, intervalBatt: Double, batteryFloor: Int) async
    /// Detected reachable addresses for this Mac (Tailscale/LAN IPs + hostname),
    /// best first, as a JSON array of strings — candidates for the wake handle.
    func networkAddressesJSON() -> String
    func caffeinateLockScreen()
    func caffeinateStartScreensaver()
    /// Release every Prosper keep-awake hold (lid override + remote-session hold) and
    /// put the Mac to sleep now. The off-switch for a stuck "held by remote session".
    func caffeinateSleepNow()
    // Battery (read-only, open). powerSource() = "AC Power"|"Battery Power"|"".
    func batteryPowerSource() -> String
    func batteryPercentage() -> Int          // -1 when no battery
    // Network reachability (read-only, open).
    func networkIsReachable() -> Bool
    // Screens (read-only, open). all() = JSON array; lidClosed = 1/0/-1(unknown).
    func screenAllJSON() -> String
    func screenLidClosed() -> Int
    /// Live dch (remote terminal) sessions for the Status readout: JSON array of
    /// {name, alias, active} where active = output stamped within the keep-awake
    /// window. Read-only, open.
    func dchSessionsJSON() -> String
    // Release every native resource (power assertions, pmset lid override) an
    // extension holds. Called on disable/reset/quit so a wedged "disable sleep" can
    // never outlive its owner (stateless-resource teardown, plan §2.3).
    func resetResources(extensionID: String)

    // #1550: take() forms. `owner` is the generation of the call that took the key; the take records it, and
    // the undo (`owner:` on a cancel/off/remove/clear) releases (id, key) only while that generation still owns it,
    // so a retired call's undo leaves a live generation's take of the same key alone. resetResources ignores owners.
    func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String, owner: Int)
    func timerCancel(extensionID: String, id: String, owner: Int)
    func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool, owner: Int)
    func caffeinateSetDisableLidSleep(extensionID: String, on: Bool, owner: Int) async
    func menubarSet(extensionID: String, id: String, json: String, owner: Int)
    func menubarRemove(extensionID: String, id: String, owner: Int)
    func keysSetRules(extensionID: String, json: String, owner: Int)
    func keysClearRules(extensionID: String, owner: Int)
    func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool, owner: Int)
    func fsUnwatch(extensionID: String, path: String, owner: Int)

    /// #2731: the host.config op table (which ops exist, which wait for consent). Default: Prosper's (ExtensionConfigOps.standard).
    var configOps: ExtensionConfigOps { get }
    /// #2731: runs a lid-sleep or remote-wake op on a serial chain, in call order, without blocking the VM. Default: the
    /// engine's own chain (ExtensionSerialChain.lidSleep); the app's services use LidSleepHelper's, which its other
    /// lid and remote-wake callers share.
    func serialLidSleep(_ op: @escaping @Sendable () async -> Void)
}

/// #1550 defaults (test fakes and minimal hosts): forward to the plain calls, owner ignored.
extension ExtensionHostServices {
    public func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String, owner: Int) {
        timerSchedule(extensionID: extensionID, id: id, every: every, seconds: seconds, handler: handler)
    }
    public func timerCancel(extensionID: String, id: String, owner: Int) { timerCancel(extensionID: extensionID, id: id) }
    public func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool, owner: Int) {
        caffeinatePreventIdleSleep(extensionID: extensionID, kind: kind, on: on)
    }
    public func caffeinateSetDisableLidSleep(extensionID: String, on: Bool, owner: Int) async {
        await caffeinateSetDisableLidSleep(extensionID: extensionID, on: on)
    }
    public func menubarSet(extensionID: String, id: String, json: String, owner: Int) {
        menubarSet(extensionID: extensionID, id: id, json: json)
    }
    public func menubarRemove(extensionID: String, id: String, owner: Int) { menubarRemove(extensionID: extensionID, id: id) }
    public func keysSetRules(extensionID: String, json: String, owner: Int) { keysSetRules(extensionID: extensionID, json: json) }
    public func keysClearRules(extensionID: String, owner: Int) { keysSetRules(extensionID: extensionID, json: "[]") }
    public func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool, owner: Int) {
        fsWatch(extensionID: extensionID, path: path, handler: handler, hideSecrets: hideSecrets)
    }
    public func fsUnwatch(extensionID: String, path: String, owner: Int) { fsUnwatch(extensionID: extensionID, path: path) }
}

extension ExtensionHostServices {
    /// #2760 (OQ-257): the last twelve requirements with no default get inert ones, so every requirement has a
    /// protocol default (a requirement added in a minor release never breaks a host that conforms directly; the
    /// guard row EngineExtensionHostServicesTests.testEveryRequirementHasAProtocolDefault pins it). Inert, never
    /// working: a fake that conforms directly gets no clipboard, network, shell or notification by accident.
    /// EngineExtensionHostServices answers the working ones, which a host reaches through its `base`.
    public func clipboardRead() -> String? { nil }
    public func clipboardWrite(_ text: String) {}
    public func clipboardHistory(limit: Int) -> [String] { [] }
    /// The wall clock, as the engine answers it (a clock has no inert value a scheduler could use).
    public func currentEpochSeconds() -> Double { Date().timeIntervalSince1970 }
    public func focusedWindowFrame() -> WindowFrame? { nil }
    public func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool { false }
    public func httpRequest(method: String, url: String, headers: [String: String],
                            body: String?, timeout: TimeInterval) async -> HTTPResponse? { nil }
    public func listDirectories(_ path: String) -> [String] { [] }
    public func notify(title: String, body: String) {}
    public func prefGet(extensionID: String, key: String) -> String? { nil }
    public func prefSet(extensionID: String, key: String, value: String) {}
    public func shellRun(_ command: String) async -> String { "" }

    /// #2746 default: no local model (test / minimal hosts): "". The app's live host answers MLX.
    public func llmComplete(_ prompt: String) async -> String { "" }
    public func llmTranslate(_ text: String, target: String, source: String?) async -> String { "" }
    public func llmChat(_ prompt: String) async -> String { "" }

    /// Default (test fakes): the plain shellRun, never truncated, exit 0.
    public func shellRunCapped(_ command: String) async -> (text: String, truncated: Bool, exit: ShellExit?) {
        (await shellRun(command), false, .exit(0))
    }

    /// Default: no application index (test / minimal hosts). The live host
    /// (`LiveExtensionHostServices`) overrides this with a real `AppIndex` search.
    public func appsSearch(_ query: String) -> String { "[]" }

    /// Default: no menu index (test / minimal hosts). The live host
    /// (`LiveExtensionHostServices`) overrides these with `MenuCommandIndex.shared`.
    public func menusList() -> String { "[]" }
    public func menusPress(_ id: String) -> Bool { false }

    /// Default: empty snippet store (test / minimal hosts). The live host
    /// (`LiveExtensionHostServices`) overrides these with the real `SnippetStore`.
    public func snippetsAll() -> String { "[]" }
    public func snippetGet(name: String) -> String? { nil }
    public func snippetConfig() -> String { "{}" }
    public func snippetSetConfig(json: String) {}
    public func snippetCollections() -> String { "[]" }
    public func snippetSetCollections(json: String) {}
    public func snippetIgnored() -> String { "[]" }
    public func snippetSetIgnored(json: String) {}
    public func snippetImportFile() -> String { "" }
    public func snippetSave(json: String) {}
    public func snippetRemove(name: String) {}
    public func snippetExpand(keyword: String, argsJSON: String?) -> String { "" }
    public func snippetsPhone() -> String { "[]" }
    public func snippetRemovePhone(deviceID: String) {}
    public func snippetsTextReplacements() -> String { "[]" }

    /// Default: no quicklink store (test / minimal hosts). The live host
    /// (`LiveExtensionHostServices`) overrides these with the real `QuicklinkStore`.
    public func quicklinksAll() -> String { "[]" }
    public func quicklinkSave(json: String) {}

    /// Default: no Spotlight backend (test / minimal hosts). The live host
    /// overrides this with a real `FileSearchEngine` (`NSMetadataQuery`) query.
    public func filesSearch(_ optsJSON: String) async -> String { "[]" }

    /// Default: no-op file actions (test / minimal hosts). The live host overrides
    /// this to drive `FileActions`.
    public func filesAct(id: String, path: String) {}


    /// Default: no windowing (test / minimal hosts). The live host opens a real
    /// `ExtensionViewPanel`.
    public func openWindow(extensionID: String, nodeJSON: String) {}

    /// Default: no windowing (test / minimal hosts).
    public func closeWindow() {}

    /// #2619 default: no panels (test / minimal hosts). The live host forwards to ExtensionPanels.
    public func panelOpen(extensionID: String, viewID: String, nodeJSON: String, activate: Bool) -> String? {
        ExtensionHost.panelsUnavailable
    }
    public func panelUpdate(extensionID: String, viewID: String, nodeJSON: String) -> String? {
        ExtensionHost.panelsUnavailable
    }
    public func panelClose(extensionID: String, viewID: String) {}

    /// #2731 default: no feeds (test / minimal hosts): every host.feed call answers not_granted. The app's
    /// LiveExtensionHostServices answers its hub (ExtensionLuaFeeds.app).
    public var luaFeeds: (any ExtensionLuaFeedReading)? { nil }

    /// Default: no settings window (test / minimal hosts). The live host opens the
    /// real Prosper Settings window at the extension's pane.
    public func openSettings(extensionID: String, sectionID: String?, anchor: String?) {}

    /// Default: no scheduler (test / minimal hosts). The live host overrides these
    /// to drive `TimerScheduler`.
    public func timerSchedule(extensionID: String, id: String, every: Bool, seconds: Double, handler: String) {}
    public func timerCancel(extensionID: String, id: String) {}
    public func timerIsScheduled(extensionID: String, id: String) -> Bool { false }

    /// Default: stderr log + no environment (test / minimal hosts).
    public func log(level: String, message: String) {}
    public func envGet(_ name: String) -> String? { ProcessInfo.processInfo.environment[name] }

    /// Default: local calendar breakdown of now (works in any host — pure Foundation).
    public func currentLocalDateJSON() -> String {
        let now = Date()
        let c = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .weekday], from: now)
        let obj: [String: Any] = [
            "epoch": now.timeIntervalSince1970,
            "year": c.year ?? 0, "month": c.month ?? 0, "day": c.day ?? 0,
            "hour": c.hour ?? 0, "min": c.minute ?? 0, "sec": c.second ?? 0,
            "wday": c.weekday ?? 0,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    /// Default: no power/battery/network/screen backing (test / minimal hosts).
    public func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool) {}
    public func caffeinateSetDisableLidSleep(extensionID: String, on: Bool) async {}
    public func caffeinateSetRemoteWake(extensionID: String, enabled: Bool, deviceID: String, intervalAC: Double, intervalBatt: Double, batteryFloor: Int) async {}
    public func caffeinateLockScreen() {}
    public func caffeinateStartScreensaver() {}
    public func caffeinateSleepNow() {}
    public func batteryPowerSource() -> String { "" }
    public func batteryPercentage() -> Int { -1 }
    public func networkIsReachable() -> Bool { true }
    public func networkAddressesJSON() -> String { "[]" }
    public func screenAllJSON() -> String { "[]" }
    public func dchSessionsJSON() -> String { "[]" }
    public func screenLidClosed() -> Int { -1 }

    /// Default: nothing to release (test / minimal hosts). The live host frees native
    /// resources (lid assertion, menubar items, key rules, fs watches) here.
    public func resetResources(extensionID: String) {}

    /// Default: no host UI (test / minimal hosts). The live host drives
    /// `ExtensionMenuBar`.
    public func menubarSet(extensionID: String, id: String, json: String) {}
    public func menubarRemove(extensionID: String, id: String) {}
    public func dialogPrompt(json: String) async -> String? { nil }
    public func dialogConfirm(json: String) async -> Bool { false }
    public func alertShow(text: String, seconds: Double) {}
    public func managedConfigCall(_ op: String, owner: ManagedConfigOwner, json: String) async -> String {
        ExtensionConfigOps.inert(op, message: "managed config is not available in this host")
    }
    /// #2731 default: Prosper's op table, so a host with its own managedConfigCall needs no table of its own.
    public var configOps: ExtensionConfigOps { .standard }
    /// #2731 default: the engine's serial chain, so a host keeps set(true)/set(false) in call order with no code.
    public func serialLidSleep(_ op: @escaping @Sendable () async -> Void) { ExtensionSerialChain.lidSleep.enqueue(op) }

    /// Default: no app/scripting/keyboard backend (test / minimal hosts). The live
    /// host drives `AppControl` / `Scripting` / `KeyboardSource`.
    public func appLaunchOrFocus(_ nameOrBundleID: String) {}
    public func appFrontmostJSON() -> String { "{}" }
    public func appWindowCount(bundleID: String) -> Int { 0 }
    public func appHide(bundleID: String) {}
    public func runAppleScript(_ source: String) -> String { #"{"ok":false,"error":"scripting unavailable"}"# }
    public func keyboardCurrentSource() -> String { "" }
    public func keyboardLayoutsJSON() -> String { "[]" }
    public func keyboardSetSource(_ id: String) -> Bool { false }
    public func chooseApp() -> String { "" }
    public func keysSetRules(extensionID: String, json: String) {}
    public func keysStroke(_ spec: String) {}
    public func keysSystem(_ name: String) {}
    public func urlOpen(_ url: String, bundleID: String?) -> Bool { false }
    public func urlDefaultBrowser() -> String { "" }
    public func urlSetDefaultBrowser(_ bundleID: String) -> Bool { false }
    public func fallbackList() -> String { "[]" }
    public func fallbackSave(_ json: String) {}
    public func fallbackMode() -> Bool { true }
    public func fallbackSetMode(_ on: Bool) {}
    public func fallbackImport() -> Int { 0 }

    /// Default: no process control (test / minimal hosts). The engine's services route
    /// both to the kernel's `KillProcessSupport` (EngineExtensionHostServices, #2747).
    public func processKillRefusal(pid: Int32) -> String? { "process control unavailable" }
    public func processKill(pid: Int32, force: Bool) -> String? { "process control unavailable" }
    public func processStartTime(pid: Int32) -> UInt64? { nil }
    /// Never falls back to `processKill(pid:force:)`: that would drop the check the caller asked for.
    public func processKill(pid: Int32, force: Bool, expectedStart: UInt64) -> String? { "process control unavailable" }
    public func fsExists(_ path: String) -> Bool { false }
    public func fsAttributesJSON(_ path: String) -> String { #"{"exists":false}"# }
    public func fsRead(_ path: String) -> String? { nil }
    public func fsWatch(extensionID: String, path: String, handler: String, hideSecrets: Bool) {}
    public func fsUnwatch(extensionID: String, path: String) {}

    /// Default: no grants (test / minimal hosts). The live host overrides this
    /// with real `PermissionsManager` checks.
    public func permissionGranted(_ name: String) -> Bool { false }
}

/// A captured HTTP response handed back to a Lua extension via `host.http`.
public struct HTTPResponse: Sendable, Equatable {
    public let status: Int
    public let body: String
    public let headers: [String: String]

    public init(status: Int, body: String, headers: [String: String]) {
        self.status = status
        self.body = body
        self.headers = headers
    }
}

/// Focused-window geometry handed to a Lua extension via `host.window.frame()`.
/// All values are in a top-left global coordinate space (y grows downward),
/// matching Accessibility `AXPosition`. `visible*` is the window's screen's
/// visible frame (menu bar / Dock excluded), in the same space.
public struct WindowFrame: Sendable, Equatable {
    public let x, y, w, h: Double
    public let visibleX, visibleY, visibleW, visibleH: Double

    public init(x: Double, y: Double, w: Double, h: Double,
                 visibleX: Double, visibleY: Double, visibleW: Double, visibleH: Double) {
        self.x = x; self.y = y; self.w = w; self.h = h
        self.visibleX = visibleX; self.visibleY = visibleY; self.visibleW = visibleW; self.visibleH = visibleH
    }
}

/// Binds the `host.*` API into a `LuaRuntime` for one extension. Each host call
/// is time-boxed; an extension that exceeds its budget is aborted by the runtime
/// (instruction hook) or times out at the bridge (async natives).
package struct ExtensionHost: Sendable {

    /// Default wall-clock ceiling for a single async host call. Used by tests and
    /// any caller that doesn't override it; the live registry raises this (see
    /// `AppDelegate`) because on-device generation can run for tens of seconds.
    package static let defaultCallTimeout: TimeInterval = 5.0

    package let extensionID: String
    package let services: ExtensionHostServices
    package let callTimeout: TimeInterval
    /// System-only tier. Bundled system extensions get the RCE / destructive
    /// surface (`host.shell` — arbitrary command execution — and `host.files.act`);
    /// everyone else gets error stubs. `isSystem` is derived from the bundle dir,
    /// not the manifest, so a remote extension can't claim it.
    package let privileged: Bool
    /// Automation tier. Trusted (user-reviewed) extensions — plus system ones — get
    /// the automation surface (key rules, app launch/hide, osascript, caffeinate,
    /// host-rendered UI, file read/watch, Lua `load`). This is everything the
    /// `privileged` tier grants EXCEPT the system-only RCE/destructive surface
    /// above. A bare untrusted extension never executes, so it gets neither.
    package let trusted: Bool
    /// #870: the owner of this extension's managed-config pieces (version, kit slug, dir). Its id is
    /// always forced to `extensionID`.
    package let configOwner: ManagedConfigOwner?
    /// #1238: false once the call this VM is serving was retired by a teardown (the off-main lane sets it;
    /// the main-actor VM cannot straddle a teardown and keeps the default). Gates every host function but a read.
    package let isCurrent: @Sendable () -> Bool
    /// #1550: the generation (epoch) of the call this VM is serving, the owner a take records. The lane passes the
    /// running epoch (0 and up); the main-actor VM keeps -1: it never undoes, and it differs from every lane epoch.
    package let generation: @Sendable () -> Int
    /// #2619: true while the call this VM is serving was started by a person running a command: only then may
    /// host.panel.open activate Prosper and make the panel key. A timer, an event or any other handler shows the
    /// panel without taking the keys. Default false (fails quiet).
    package let userAction: @Sendable () -> Bool

    /// #2619: what host.panel.open/update answer in a host with no panels (tests, minimal hosts).
    package static let panelsUnavailable = "panels are not available in this host"

    package init(extensionID: String,
         services: ExtensionHostServices,
         callTimeout: TimeInterval = ExtensionHost.defaultCallTimeout,
         privileged: Bool = true,
         trusted: Bool = true,
         configOwner: ManagedConfigOwner? = nil,
         isCurrent: @escaping @Sendable () -> Bool = { true },
         generation: @escaping @Sendable () -> Int = { -1 },
         userAction: @escaping @Sendable () -> Bool = { false }) {
        self.extensionID = extensionID
        self.services = services
        self.callTimeout = callTimeout
        self.privileged = privileged
        self.trusted = trusted
        self.configOwner = configOwner
        self.isCurrent = isCurrent
        self.generation = generation
        self.userAction = userAction
    }

    /// #1238: the host functions a call retired by a teardown may still make: they only read (nothing is held,
    /// shown, sent or written; `log` and `sleep` stay too). Every other one refuses a retired call.
    package static let retiredReads: Set<String> = [
        "__h_clip_read", "__h_clip_history",
        "__h_proc_refusal", "__h_proc_start", "__h_window_frame", "__h_time", "__h_date", "__h_sleep", "__h_pref_get",
        "__h_perms_has", "__h_json_decode", "__h_json_encode", "__h_fs_list_dirs", "__h_apps_search",
        "__h_snippets_all", "__h_snippets_get", "__h_snippets_expand", "__h_snippets_phone",
        "__h_snippets_replacements", "__h_snippets_config", "__h_snippets_collections", "__h_snippets_ignored",
        "__h_quicklinks_all", "__h_files_search", "__h_timer_scheduled", "__h_log", "__h_env_get",
        "__h_battery_source", "__h_battery_pct", "__h_network_reachable", "__h_network_addresses",
        "__h_screen_all", "__h_screen_lid", "__h_dch_sessions", "__h_ccpool_status", "__h_app_frontmost", "__h_app_windows",
        "__h_kbd_current", "__h_kbd_layouts", "__h_url_default", "__h_fs_exists", "__h_fs_attrs",
        "__h_fallback_list", "__h_fallback_mode_get", "__h_fs_read", "__h_menus_list",
        "__h_feed",   // #2622: host.feed.* reads the feeds; it holds, shows and writes nothing
    ]

    /// #1238: what a retired call gets from each refused host function: the value the function gives when it
    /// declines today. Only a new call is refused: one already inside the function (a shell already started,
    /// a request in flight) runs to its end.
    package static let retiredRefusals: [String: @Sendable (LuaRuntime) -> Int32] = {
        var t: [String: @Sendable (LuaRuntime) -> Int32] = [:]
        for n in ["__h_clip_write", "__h_pref_set", "__h_notify", "__h_snippets_save", "__h_snippets_remove",
                  "__h_snippets_remove_phone", "__h_snippets_set_config", "__h_snippets_set_collections",
                  "__h_snippets_set_ignored", "__h_quicklink_save", "__h_files_act", "__h_window_open",
                  "__h_window_close", "__h_settings_open", "__h_timer_schedule", "__h_timer_cancel", "__h_caf_idle",
                  "__h_caf_lidsleep", "__h_caf_remotewake", "__h_caf_lock", "__h_caf_screensaver", "__h_caf_sleepnow",
                  "__h_menubar_set", "__h_menubar_remove", "__h_alert_show", "__h_fallback_save",
                  "__h_fallback_mode_set", "__h_app_launch", "__h_app_hide", "__h_keys_rules", "__h_keys_stroke",
                  "__h_keys_system", "__h_fs_watch", "__h_fs_unwatch", "__h_panel_close"] { t[n] = { _ in 0 } }
        // #1242: the llm functions too: each starts a model job in CoreBridge's one slot per kind, which cancels
        // a live caller's job, and spends power.
        for n in ["__h_shell_run", "__h_snippets_import_file", "__h_choose_app",
                  "__h_llm_complete", "__h_llm_translate", "__h_llm_chat"] { t[n] = { rt in rt.push(""); return 1 } }
        for n in ["__h_window_set", "__h_dialog_confirm", "__h_url_open", "__h_kbd_set", "__h_url_set_default",
                  "__h_menus_press"] { t[n] = { rt in rt.push(false); return 1 } }
        // #1563: __h_proc_run's nil reads as {ok=false, error=...} in the host.process.run wrapper.
        for n in ["__h_http_request", "__h_dialog_prompt", "__h_proc_run"] { t[n] = { rt in rt.pushNil(); return 1 } }
        // #2619: a retired call opens and updates nothing; Lua sees nil (no error text: nothing to report to a dead call).
        for n in ["__h_panel_open", "__h_panel_update"] { t[n] = { rt in rt.pushNil(); return 1 } }
        t["__h_fallback_import"] = { rt in rt.push(Double(0)); return 1 }
        t["__h_proc_kill"] = { rt in rt.push("host.process: this call was stopped (the extension was turned off, untrusted, reset, reinstalled or removed)"); return 1 }
        t["__h_osascript"] = { rt in rt.push(#"{"ok":false,"error":"not permitted"}"#); return 1 }
        t["__h_config"] = { rt in rt.push(ExtensionConfigOps.inert(rt.stringArgument(1) ?? "")); return 1 }
        return t
    }()

    /// #1238: registers each host function; one that is not a read answers a retired call with its refusal and
    /// does not act. The closure runs where the Lua runs (the lane, or main, where isCurrent is always true).
    private struct RetiredGate {
        let runtime: LuaRuntime
        let isCurrent: @Sendable () -> Bool
        let onRegister: ((String, @escaping (LuaRuntime) -> Int32) -> Void)?
        func register(_ name: String, _ fn: @escaping (LuaRuntime) -> Int32) {
            var fn = fn
            if let (index, deepest) = ScriptJSON.arguments[name] {
                let act = fn
                fn = { rt in
                    guard let text = rt.stringArgument(index), let why = ScriptJSON.refusal(of: text, deepest: deepest),
                          why != .malformed else { return act(rt) }
                    rt.refuseJSON(why)
                    return 0
                }
            }
            var gated = fn
            if !ExtensionHost.retiredReads.contains(name) {
                // An unclassed name is refused with no value (fails closed); ExtensionRetiredCallTests names it.
                let refusal = ExtensionHost.retiredRefusals[name] ?? { _ in 0 }
                let isCurrent = isCurrent
                gated = { rt in isCurrent() ? fn(rt) : refusal(rt) }
            }
            runtime.register(name, gated)
            onRegister?(name, gated)
        }
        func run(_ source: String, name: String) throws { try runtime.run(source, name: name) }
    }

    /// Register every host function and assemble the `host` table. Call before
    /// running the extension's entry script. `onRegister` (tests) sees each name with the closure registered.
    package func install(into runtime: LuaRuntime,
                 onRegister: ((String, @escaping (LuaRuntime) -> Int32) -> Void)? = nil) throws {
        let services = self.services
        let extID = self.extensionID
        let timeout = self.callTimeout
        // Automation tier = system OR trusted. The narrower `privileged` (system-only)
        // tier still gates the RCE/destructive surface (host.shell/agent/files.act).
        let automation = privileged || trusted
        let isCurrent = self.isCurrent
        let lua = RetiredGate(runtime: runtime, isCurrent: isCurrent, onRegister: onRegister)
        // #1238: a take by a retired generation is refused (a no-op: Lua sees the usual empty return). A take a
        // teardown overtook mid-call may land after the teardown's release: undo it at once, since no late
        // release comes if the extension is back on by the time the call returns.
        // #1550: both get this call's generation, read once: the undo releases only what that generation still owns.
        let generation = self.generation
        func take(_ act: (Int) -> Void, undo: (Int) -> Void) {
            guard isCurrent() else { return }
            let owner = generation()
            act(owner)
            if !isCurrent() { undo(owner) }
        }
        // Lua numbers are Doubles: NaN/±inf trap Int()/Int32() and make JSONSerialization
        // raise an uncatchable NSException. Every number crossing into Swift as an Int or
        // a serialized value goes through these: non-finite → nil, finite → clamped to `r`.
        // The warning says "rejected", but only window.set rejects (returns false). The other
        // 7 callers substitute a default: clipboard history limit 50, the two pid callers 0,
        // timer seconds 0, power AC 30 / battery 300 / floor 20. (#295)
        func finiteNumber(_ rt: LuaRuntime, _ i: Int32) -> Double? {
            guard let d = rt.numberArgument(i) else { return nil }
            if d.isFinite { return d }
            services.log(level: "warn", message: "\(extID): non-finite number argument \(i) rejected")
            return nil
        }
        func intArgument(_ rt: LuaRuntime, _ i: Int32, in r: ClosedRange<Int>) -> Int? {
            guard let d = finiteNumber(rt, i) else { return nil }
            // Compare as Double before converting: Double(Int.max) rounds up to 2^63.
            return d >= Double(r.upperBound) ? r.upperBound : d <= Double(r.lowerBound) ? r.lowerBound : Int(d)
        }
        let pidRange = Int(Int32.min)...Int(Int32.max)
        // #921 (OQ-70): below the system tier a secret path answers exactly like a missing one.
        // Only the system tier (`privileged`) reads, lists, stats, watches or finds them.
        let systemTier = privileged
        // One notice per refused path per VM (as #1048 did for hs.execute): a polling extension
        // would otherwise log a line on every call. Capped so varied spellings cannot grow it unbounded,
        // and keyed on the path's SHA-256 (#1201) so a long path is not kept.
        var noticed: Set<SHA256Digest> = []
        // #1201: the roots are resolved once per handler run (one entry into the VM): a root that becomes
        // a symlink during a run is seen from the next run.
        func entryMatcher(_ rt: LuaRuntime) -> SecretPaths.Matcher {
            let roots = rt.entryLocal as? SecretPaths.EntryRoots ?? SecretPaths.EntryRoots()
            rt.entryLocal = roots
            return roots.matcher
        }
        func refused(_ path: String, _ call: String) -> Bool {
            if noticed.count < SecretPaths.noticeCap, noticed.insert(SHA256.hash(data: Data(path.utf8))).inserted {
                SecretPaths.logRefusal(extensionID: extID, call: call)
            }
            return true
        }
        func secret(_ rt: LuaRuntime, _ path: String, _ call: String) -> Bool {
            guard !systemTier else { return false }
            guard entryMatcher(rt).denies(path) else { return false }
            return refused(path, call)
        }

        // --- clipboard ---
        lua.register("__h_clip_read") { rt in
            if let s = services.clipboardRead() { rt.push(s) } else { rt.pushNil() }
            return 1
        }
        lua.register("__h_clip_write") { rt in
            services.clipboardWrite(rt.stringArgument(1) ?? "")
            return 0
        }
        lua.register("__h_clip_history") { rt in
            let limit = intArgument(rt, 1, in: 0...Int.max) ?? 50
            let items = services.clipboardHistory(limit: limit)
            // join as newline-separated for v1 (table marshalling lands with UI, #23)
            rt.push(items.joined(separator: "\n"))
            return 1
        }

        // --- llm (async → sync, time-boxed) ---
        lua.register("__h_llm_complete") { rt in
            let prompt = rt.stringArgument(1) ?? ""
            let out = ExtensionHost.awaitSync(timeout: timeout) {
                await services.llmComplete(prompt)
            }
            rt.push(out ?? "")
            return 1
        }
        lua.register("__h_llm_translate") { rt in
            let text = rt.stringArgument(1) ?? ""
            let target = rt.stringArgument(2) ?? "English"
            let source = rt.stringArgument(3)
            let out = ExtensionHost.awaitSync(timeout: timeout) {
                await services.llmTranslate(text, target: target, source: source)
            }
            rt.push(out ?? "")
            return 1
        }
        lua.register("__h_llm_chat") { rt in
            let prompt = rt.stringArgument(1) ?? ""
            let out = ExtensionHost.awaitSync(timeout: timeout) {
                await services.llmChat(prompt)
            }
            rt.push(out ?? "")
            return 1
        }

        // --- shell (async → sync, time-boxed; system extensions only) ---
        if privileged {
            lua.register("__h_shell_run") { rt in
                let cmd = rt.stringArgument(1) ?? ""
                // keep_running: the timeout hands control back to Lua without killing the
                // command (brew upgrade, scripts), as before #833. Default kills the group.
                let keepRunning = rt.boolArgument(2) ?? false
                let out = ExtensionHost.awaitSync(timeout: timeout, cancelOnTimeout: !keepRunning) {
                    await services.shellRunCapped(cmd)
                }
                // #1055: third return, how it ended. A timeout has no exit status: the
                // default kill ended it ("timeout"), or keep_running left it going ("running").
                guard let out else {
                    rt.push("")
                    rt.pushNil()
                    rt.pushJSON(["type": keepRunning ? "running" : "timeout"])
                    return 3
                }
                rt.push(out.text)
                // Second return: true when the output hit the cap, nil otherwise.
                guard let exit = out.exit else {
                    // Nothing ran (blank command, zsh not launched): no state, today's shape.
                    guard out.truncated else { return 1 }
                    rt.push(true)
                    return 2
                }
                if out.truncated { rt.push(true) } else { rt.pushNil() }
                switch exit {
                case .exit(let code): rt.pushJSON(["type": "exit", "code": Int(code)] as [String: Any])
                case .signal(let sig): rt.pushJSON(["type": "signal", "code": Int(sig)] as [String: Any])
                }
                return 3
            }
        } else {
            lua.register("__h_shell_run") { rt in
                rt.push("error: host.shell is restricted to system extensions")
                return 1
            }
        }

        // --- process control (system extensions only) ---
        // Both return nil when there is nothing to refuse: `refusal(pid)` nil = the
        // kill is allowed, `kill(pid, force)` nil = the signal was sent. Any other
        // return is the refusal reason, straight from KillProcessSupport.
        if privileged {
            lua.register("__h_proc_refusal") { rt in
                let pid = Int32(intArgument(rt, 1, in: pidRange) ?? 0)
                if let why = services.processKillRefusal(pid: pid) { rt.push(why) } else { rt.pushNil() }
                return 1
            }
            // #3030: the start time as decimal text. As a Lua float it would lose digits in tostring ("%.14g").
            lua.register("__h_proc_start") { rt in
                let pid = Int32(intArgument(rt, 1, in: pidRange) ?? 0)
                if let start = services.processStartTime(pid: pid) { rt.push(String(start)) } else { rt.pushNil() }
                return 1
            }
            lua.register("__h_proc_kill") { rt in
                let pid = Int32(intArgument(rt, 1, in: pidRange) ?? 0)
                let force = rt.boolArgument(2) ?? false
                let why: String?
                // #3030: a third argument that is given is a check asked for, also a nil one (start_time of a process
                // that is gone): it is never dropped.
                if rt.argumentCount < 3 {
                    why = services.processKill(pid: pid, force: force)
                } else if let start = rt.stringArgument(3).flatMap({ UInt64($0) }) {
                    why = services.processKill(pid: pid, force: force, expectedStart: start)
                } else {
                    why = "not a start time"
                }
                if let why { rt.push(why) } else { rt.pushNil() }
                return 1
            }
            // #1563: (timeout, max_bytes, argv...) from the host.process.run wrapper, which checked every argv entry
            // is a string with no NUL. Returns the result table (ProcessRun.Result.lua).
            let cwd = configOwner?.extensionDir
            lua.register("__h_proc_run") { rt in
                let limit = finiteNumber(rt, 1).map { min(max($0, 0), ProcessRun.maxTimeout) } ?? ProcessRun.defaultTimeout
                let cap = intArgument(rt, 2, in: 0...ProcessRun.maxBytes) ?? ProcessRun.maxBytes
                let count = rt.argumentCount
                guard count >= 3, count - 2 <= Int32(ProcessRun.maxArgs) else {
                    rt.pushJSON(ProcessRun.refused(count < 3 ? "argv[1] is missing" : "argv is too long").lua)
                    return 1
                }
                let argv = (3...count).map { rt.stringArgument($0) ?? "" }
                // The run ends itself by its deadline plus the kill's slack; past that the bridge drops it (cancel: group kill).
                let out = ExtensionHost.awaitSync(timeout: limit + ProcessRun.killSlack + 1) {
                    await ProcessRun.run(argv: argv, cwd: cwd, timeout: limit, maxBytes: cap)
                }
                rt.pushJSON((out ?? ProcessRun.Result(timedOut: true)).lua)
                return 1
            }
        } else {
            lua.register("__h_proc_refusal") { rt in
                rt.push("host.process is restricted to system extensions")
                return 1
            }
            lua.register("__h_proc_start") { rt in rt.pushNil(); return 1 }
            lua.register("__h_proc_kill") { rt in
                rt.push("host.process is restricted to system extensions")
                return 1
            }
            lua.register("__h_proc_run") { rt in
                rt.pushJSON(ProcessRun.refused("restricted to system extensions").lua)
                return 1
            }
        }

        // --- http (async → sync, time-boxed) ---
        // Args: (method, url, headersJSON, body?, timeoutSeconds?). Returns a JSON
        // string {status, body, headers} or nil on failure / bad scheme.
        lua.register("__h_http_request") { rt in
            let method = rt.stringArgument(1) ?? "GET"
            let url = rt.stringArgument(2) ?? ""
            let headers = Self.decodeStringMap(rt.stringArgument(3) ?? "{}")
            let body = rt.stringArgument(4)
            let reqTimeout = rt.numberArgument(5).map { min(max($0, 0.1), 30) } ?? timeout
            let result = ExtensionHost.awaitSync(timeout: reqTimeout + 1) {
                await services.httpRequest(method: method, url: url, headers: headers,
                                           body: body, timeout: reqTimeout)
            }
            if let resp = result ?? nil {
                rt.push(Self.encodeResponse(resp))
            } else {
                rt.pushNil()
            }
            return 1
        }

        // --- window (Accessibility; sync, main-bridged in the live impl) ---
        // frame() returns a JSON string {x,y,w,h,screen:{x,y,w,h}} or nil (no window,
        // or a non-finite AX frame); set(x,y,w,h) returns a boolean.
        lua.register("__h_window_frame") { rt in
            if let f = services.focusedWindowFrame(), let json = Self.encodeWindowFrame(f) {
                rt.push(json)
            } else {
                rt.pushNil()
            }
            return 1
        }
        lua.register("__h_window_set") { rt in
            // Missing → 0 as before; present but NaN/±inf → false, never handed to AX. (#297)
            let args = (Int32(1)...4).map { rt.numberArgument($0) == nil ? 0 : finiteNumber(rt, $0) }
            guard let x = args[0], let y = args[1], let w = args[2], let h = args[3] else { rt.push(false); return 1 }
            rt.push(services.setFocusedWindowFrame(x: x, y: y, width: w, height: h))
            return 1
        }

        // --- time (sync; wall-clock epoch seconds) ---
        lua.register("__h_time") { rt in
            rt.push(services.currentEpochSeconds())
            return 1
        }
        // --- date (sync; local calendar breakdown JSON; decoded in UI bootstrap) ---
        lua.register("__h_date") { rt in
            rt.push(services.currentLocalDateJSON())
            return 1
        }

        // --- sleep (blocks the extension thread; used for retry backoff) ---
        // Capped so a buggy extension cannot stall its worker indefinitely.
        // Extensions run off the main thread, so this never freezes the UI.
        lua.register("__h_sleep") { rt in
            let secs = min(max(rt.numberArgument(1) ?? 0, 0), 10)
            if secs > 0 { Thread.sleep(forTimeInterval: secs) }
            return 0
        }

        // --- prefs ---
        lua.register("__h_pref_get") { rt in
            let key = rt.stringArgument(1) ?? ""
            if let v = services.prefGet(extensionID: extID, key: key) { rt.push(v) } else { rt.pushNil() }
            return 1
        }
        lua.register("__h_pref_set") { rt in
            services.prefSet(extensionID: extID, key: rt.stringArgument(1) ?? "", value: rt.stringArgument(2) ?? "")
            return 0
        }

        // --- notify ---
        lua.register("__h_notify") { rt in
            services.notify(title: rt.stringArgument(1) ?? "", body: rt.stringArgument(2) ?? "")
            return 0
        }

        // --- perms (read-only privacy-grant check; sync) ---
        lua.register("__h_perms_has") { rt in
            rt.push(services.permissionGranted(rt.stringArgument(1) ?? ""))
            return 1
        }

        // --- json decode (native; sync) ---
        // Heavy JSON parsing belongs in native code, not a char-by-char Lua loop.
        // Foundation parses the string and `pushJSON` materialises the Lua table
        // directly. Exposed as host.json.decode; returns nil on malformed input.
        // Stays alive past the bootstrap nil-out (assembled in the UI bootstrap,
        // alongside the pure-Lua encoder), like http / fs / apps.
        lua.register("__h_json_decode") { rt in
            rt.pushJSON(text: rt.stringArgument(1) ?? "")
            return 1
        }

        // --- json encode (native; sync) ---
        // The reverse of decode: serialise the Lua value at arg 1 to a JSON string
        // natively (no char-by-char Lua loop). Powers host.json.encode AND
        // host.ui.render (which serialises result/view trees on every keystroke).
        lua.register("__h_json_encode") { rt in
            rt.push(rt.encodeJSON(at: 1))
            return 1
        }

        // --- fs (read-only directory listing; sync) ---
        // Returns a JSON array string of immediate subdirectory names so the Lua
        // layer can decode it into a table (assembled in the UI bootstrap, which
        // owns json_decode). Kept alive past the bootstrap nil-out, like http.
        lua.register("__h_fs_list_dirs") { rt in
            let path = rt.stringArgument(1) ?? ""
            var dirs: [String] = []
            if systemTier {
                dirs = services.listDirectories(path)
            } else {
                // #1201 (R921-3): a secret child is not named either. The folder is resolved once; each
                // child costs a string join and the root compares, no file system call (the listing has no cap).
                let m = entryMatcher(rt)
                if let real = m.resolve(path) {
                    if m.covers(real) { _ = refused(path, "fs.list_dirs") }
                    else { dirs = services.listDirectories(path).filter { !m.coversChild($0, of: real) } }
                }
            }
            let data = (try? JSONSerialization.data(withJSONObject: dirs)) ?? Data("[]".utf8)
            rt.push(String(data: data, encoding: .utf8) ?? "[]")
            return 1
        }

        // --- apps (ranked app launcher search; sync) ---
        // Returns a JSON array string `[{name, path}]` so the Lua layer can decode
        // it into a table (assembled in the UI bootstrap, which owns json_decode).
        // Kept alive past the bootstrap nil-out, like http / fs.
        lua.register("__h_apps_search") { rt in
            let q = rt.stringArgument(1) ?? ""
            rt.push(services.appsSearch(q))
            return 1
        }

        // --- snippets (native store + placeholder engine; sync). JSON strings,
        // decoded Lua-side; kept alive past the bootstrap nil-out like apps / fs. ---
        lua.register("__h_snippets_all") { rt in
            rt.push(services.snippetsAll())
            return 1
        }
        lua.register("__h_snippets_get") { rt in
            if let s = services.snippetGet(name: rt.stringArgument(1) ?? "") { rt.push(s) } else { rt.pushNil() }
            return 1
        }
        lua.register("__h_snippets_save") { rt in
            services.snippetSave(json: rt.stringArgument(1) ?? "")
            return 0
        }
        lua.register("__h_snippets_remove") { rt in
            services.snippetRemove(name: rt.stringArgument(1) ?? "")
            return 0
        }
        lua.register("__h_snippets_expand") { rt in
            rt.push(services.snippetExpand(keyword: rt.stringArgument(1) ?? "",
                                           argsJSON: rt.stringArgument(2)))
            return 1
        }
        lua.register("__h_snippets_phone") { rt in
            rt.push(services.snippetsPhone())
            return 1
        }
        lua.register("__h_snippets_remove_phone") { rt in
            services.snippetRemovePhone(deviceID: rt.stringArgument(1) ?? "")
            return 0
        }
        lua.register("__h_snippets_replacements") { rt in
            rt.push(services.snippetsTextReplacements())
            return 1
        }
        lua.register("__h_snippets_config") { rt in
            rt.push(services.snippetConfig())
            return 1
        }
        lua.register("__h_snippets_set_config") { rt in
            services.snippetSetConfig(json: rt.stringArgument(1) ?? "")
            return 0
        }
        lua.register("__h_snippets_collections") { rt in
            rt.push(services.snippetCollections())
            return 1
        }
        lua.register("__h_snippets_set_collections") { rt in
            services.snippetSetCollections(json: rt.stringArgument(1) ?? "")
            return 0
        }
        lua.register("__h_snippets_ignored") { rt in
            rt.push(services.snippetIgnored())
            return 1
        }
        lua.register("__h_snippets_set_ignored") { rt in
            services.snippetSetIgnored(json: rt.stringArgument(1) ?? "")
            return 0
        }
        lua.register("__h_snippets_import_file") { rt in
            rt.push(services.snippetImportFile())
            return 1
        }

        // --- quicklinks (native QuicklinkStore; sync). JSON strings, decoded
        // Lua-side; kept alive past the bootstrap nil-out like snippets. ---
        lua.register("__h_quicklinks_all") { rt in
            rt.push(services.quicklinksAll())
            return 1
        }
        lua.register("__h_quicklink_save") { rt in
            services.quicklinkSave(json: rt.stringArgument(1) ?? "")
            return 0
        }

        // --- files (Spotlight file finder; async → sync, time-boxed) ---
        // Arg is the JSON options object; returns a JSON array string of hits so
        // the Lua layer can decode it (assembled in the UI bootstrap). Kept alive
        // past the bootstrap nil-out, like apps / fs.
        lua.register("__h_files_search") { rt in
            let opts = rt.stringArgument(1) ?? "{}"
            let out = ExtensionHost.awaitSync(timeout: timeout) { await services.filesSearch(opts) }
            rt.push(out.map { systemTier ? $0 : SecretPaths.filterHits($0) } ?? "[]")
            return 1
        }
        // --- files.act (built-in file operation; sync, fire-and-forget) ---
        // Gated to system extensions: actions include destructive ops (trash) and
        // open arbitrary files — the same trust domain as host.shell. Search above
        // is read-only and stays open to all extensions (like host.fs / host.apps).
        if privileged {
            lua.register("__h_files_act") { rt in
                services.filesAct(id: rt.stringArgument(1) ?? "", path: rt.stringArgument(2) ?? "")
                return 0
            }
        } else {
            lua.register("__h_files_act") { _ in 0 }
        }

        // --- window.open (host-rendered standalone window; main-bridged) ---
        // Arg: a JSON ExtensionViewNode string. Side effect only.
        lua.register("__h_window_open") { rt in
            // No undo: no teardown closes a window either.
            guard isCurrent() else { return 0 }
            services.openWindow(extensionID: extID, nodeJSON: rt.stringArgument(1) ?? "")
            return 0
        }
        // --- window.close (dismiss the open host window; main-bridged) ---
        lua.register("__h_window_close") { _ in
            services.closeWindow()
            return 0
        }
        // --- panel (#2619): the extension's own panel windows; main-bridged ---
        // open(id, json, activate) -> true | nil, err. `activate` (false: opts.activate = false) only narrows: the
        // panel takes the keys only when a person's action started this call (userAction).
        let userAction = self.userAction
        lua.register("__h_panel_open") { rt in
            let wants = rt.boolArgument(3) ?? true
            let err = services.panelOpen(extensionID: extID, viewID: rt.stringArgument(1) ?? "",
                                         nodeJSON: rt.stringArgument(2) ?? "", activate: wants && userAction())
            if let err { rt.pushNil(); rt.push(err); return 2 }
            rt.push(true)
            return 1
        }
        // update(id, json) -> true | nil, err (true also when the panel is closed: the update is dropped).
        lua.register("__h_panel_update") { rt in
            let err = services.panelUpdate(extensionID: extID, viewID: rt.stringArgument(1) ?? "",
                                           nodeJSON: rt.stringArgument(2) ?? "")
            if let err { rt.pushNil(); rt.push(err); return 2 }
            rt.push(true)
            return 1
        }
        lua.register("__h_panel_close") { rt in
            services.panelClose(extensionID: extID, viewID: rt.stringArgument(1) ?? "")
            return 0
        }
        // --- settings.open(sectionID?, anchor?) — deep-link to this ext's pane ---
        lua.register("__h_settings_open") { rt in
            let sec = rt.stringArgument(1)
            let anchor = rt.stringArgument(2)
            services.openSettings(extensionID: extID,
                                  sectionID: (sec?.isEmpty ?? true) ? nil : sec,
                                  anchor: (anchor?.isEmpty ?? true) ? nil : anchor)
            return 0
        }

        // --- timer (durable, host-owned; named handler re-invoked on fire) ---
        // schedule(id, every, seconds, handler): every=true → repeating, else
        // one-shot. The host persists + re-arms; the handler is invoked via the
        // "timer.fired" event with a JSON payload {id=...}. cancel(id) removes it.
        lua.register("__h_timer_schedule") { rt in
            let id = rt.stringArgument(1) ?? ""
            let every = rt.boolArgument(2) ?? false
            let seconds = finiteNumber(rt, 3) ?? 0  // NaN traps TimerScheduler's Int(leeway)
            let handler = rt.stringArgument(4) ?? ""
            guard !id.isEmpty, !handler.isEmpty else { return 0 }
            take({ services.timerSchedule(extensionID: extID, id: id, every: every, seconds: seconds, handler: handler, owner: $0) },
                 undo: { services.timerCancel(extensionID: extID, id: id, owner: $0) })
            return 0
        }
        lua.register("__h_timer_cancel") { rt in
            services.timerCancel(extensionID: extID, id: rt.stringArgument(1) ?? "")
            return 0
        }
        // scheduled(id) -> boolean: read-only; asks about this extension's own timers only
        // (extID is the owner). A number id reads as its string form (7 and "7" alike, as
        // schedule stores it); any other non-string id or "" reads false.
        lua.register("__h_timer_scheduled") { rt in
            let id = rt.stringArgument(1) ?? ""
            // Kept: restore() loads a persisted blob that can hold "" without passing schedule's guard.
            rt.push(!id.isEmpty && services.timerIsScheduled(extensionID: extID, id: id))
            return 1
        }

        // --- log (os_log; sync) ---
        lua.register("__h_log") { rt in
            services.log(level: rt.stringArgument(1) ?? "info", message: rt.stringArgument(2) ?? "")
            return 0
        }

        // --- env (read-only environment variable; sync) ---
        lua.register("__h_env_get") { rt in
            if let v = services.envGet(rt.stringArgument(1) ?? "") { rt.push(v) } else { rt.pushNil() }
            return 1
        }

        // --- battery / network / screen (read-only; open to all extensions) ---
        lua.register("__h_battery_source") { rt in rt.push(services.batteryPowerSource()); return 1 }
        lua.register("__h_battery_pct") { rt in rt.push(Double(services.batteryPercentage())); return 1 }
        lua.register("__h_network_reachable") { rt in rt.push(services.networkIsReachable()); return 1 }
        lua.register("__h_network_addresses") { rt in rt.push(services.networkAddressesJSON()); return 1 }
        lua.register("__h_screen_all") { rt in rt.push(services.screenAllJSON()); return 1 }
        lua.register("__h_screen_lid") { rt in rt.push(Double(services.screenLidClosed())); return 1 }
        lua.register("__h_dch_sessions") { rt in rt.push(services.dchSessionsJSON()); return 1 }
        // #915: the account pool, read-only and label-level; open to every extension and kit (spec 3.5).
        lua.register("__h_ccpool_status") { rt in rt.push(ExtensionPoolStatus.json()); return 1 }
        // #2622: the v2 feeds (op, session?) -> json | nil, code. The grants decide, not the tier: an extension that
        // is not live, or lacks the op's grant, gets not_granted; a named session outside the scope out_of_scope.
        lua.register("__h_feed") { rt in
            guard let feeds = services.luaFeeds else {
                rt.pushNil(); rt.push(ErrorCode.notGranted.rawValue); return 2
            }
            let out = feeds.call(extensionID: extID, op: rt.stringArgument(1) ?? "",
                                 session: rt.stringArgument(2))
            if let json = out.json { rt.push(json); return 1 }
            rt.pushNil(); rt.push(out.error ?? ErrorCode.failed.rawValue); return 2
        }

        // --- caffeinate / power (automation: holds system resources + pmset) ---
        if automation {
            lua.register("__h_caf_idle") { rt in
                let kind = rt.stringArgument(1) ?? "display"
                if rt.boolArgument(2) ?? false {
                    take({ services.caffeinatePreventIdleSleep(extensionID: extID, kind: kind, on: true, owner: $0) },
                         undo: { services.caffeinatePreventIdleSleep(extensionID: extID, kind: kind, on: false, owner: $0) })
                } else {
                    services.caffeinatePreventIdleSleep(extensionID: extID, kind: kind, on: false)
                }
                return 0
            }
            lua.register("__h_caf_lidsleep") { rt in
                let on = rt.boolArgument(1) ?? false
                // Fire-and-forget: the Lua caller ignores the result, and the work
                // does privileged XPC + SMAppService IPC that must NEVER block the
                // single-threaded VM (awaitSync here used to freeze openlid for the
                // whole IPC — no toast, dead shortcut). Enqueue on a serial chain
                // appended in VM call order so set(true)/set(false) apply strictly in
                // order and none are dropped (a drop-based coalescer regressed this:
                // a trailing set(false) killed the override → Mac slept on lid close).
                if on {
                    take({ owner in services.serialLidSleep { await services.caffeinateSetDisableLidSleep(extensionID: extID, on: true, owner: owner) } },
                         undo: { owner in services.serialLidSleep { await services.caffeinateSetDisableLidSleep(extensionID: extID, on: false, owner: owner) } })
                } else {
                    services.serialLidSleep { await services.caffeinateSetDisableLidSleep(extensionID: extID, on: false) }
                }
                return 0
            }
            lua.register("__h_caf_remotewake") { rt in
                let enabled = rt.boolArgument(1) ?? false
                let ac = finiteNumber(rt, 2) ?? 60
                let batt = finiteNumber(rt, 3) ?? 300
                let floor = intArgument(rt, 4, in: 0...100) ?? 20
                let devID = rt.stringArgument(5) ?? ""
                // No undo: no teardown disarms remote wake either.
                if enabled && !isCurrent() { return 0 }
                // Same fire-and-forget serial chain as lidsleep — privileged XPC must
                // never block the VM, and order must hold (enable/disable in sequence).
                services.serialLidSleep {
                    await services.caffeinateSetRemoteWake(
                        extensionID: extID, enabled: enabled, deviceID: devID,
                        intervalAC: ac, intervalBatt: batt, batteryFloor: floor)
                }
                return 0
            }
            lua.register("__h_caf_lock") { _ in services.caffeinateLockScreen(); return 0 }
            lua.register("__h_caf_screensaver") { _ in services.caffeinateStartScreensaver(); return 0 }
            lua.register("__h_caf_sleepnow") { _ in services.caffeinateSleepNow(); return 0 }
        } else {
            for name in ["__h_caf_idle", "__h_caf_lidsleep", "__h_caf_remotewake", "__h_caf_lock", "__h_caf_screensaver", "__h_caf_sleepnow"] {
                lua.register(name) { _ in 0 }
            }
        }

        // --- menubar / dialog / alert (automation: host-rendered UI) ---
        if automation {
            lua.register("__h_menubar_set") { rt in
                let id = rt.stringArgument(1) ?? ""
                take({ services.menubarSet(extensionID: extID, id: id, json: rt.stringArgument(2) ?? "{}", owner: $0) },
                     undo: { services.menubarRemove(extensionID: extID, id: id, owner: $0) })
                return 0
            }
            lua.register("__h_menubar_remove") { rt in
                services.menubarRemove(extensionID: extID, id: rt.stringArgument(1) ?? "")
                return 0
            }
            // Dialogs block on the user; bridge with a generous timeout (treat a
            // 5-min no-answer as a cancel rather than wedging the worker forever).
            lua.register("__h_dialog_prompt") { rt in
                let json = rt.stringArgument(1) ?? "{}"
                let out = ExtensionHost.awaitSync(timeout: 300) { await services.dialogPrompt(json: json) }
                if let inner = out, let s = inner { rt.push(s) } else { rt.pushNil() }
                return 1
            }
            lua.register("__h_dialog_confirm") { rt in
                let json = rt.stringArgument(1) ?? "{}"
                let out = ExtensionHost.awaitSync(timeout: 300) { await services.dialogConfirm(json: json) }
                rt.push(out ?? false)
                return 1
            }
            lua.register("__h_alert_show") { rt in
                services.alertShow(text: rt.stringArgument(1) ?? "", seconds: rt.numberArgument(2) ?? 0)
                return 0
            }
        } else {
            for name in ["__h_menubar_set", "__h_menubar_remove", "__h_alert_show"] {
                lua.register(name) { _ in 0 }
            }
            lua.register("__h_dialog_prompt") { rt in rt.pushNil(); return 1 }
            lua.register("__h_dialog_confirm") { rt in rt.push(false); return 1 }
        }

        // --- managed config (#870, spec 2.7): trusted only, never the system-only tier's extra ---
        if trusted {
            var owner = configOwner ?? ManagedConfigOwner(id: extID, version: "0")
            owner.id = extID // the owner is the calling extension, whatever the record says
            let configOwner = owner
            lua.register("__h_config") { rt in
                let op = rt.stringArgument(1) ?? ""
                let json = rt.stringArgument(2) ?? "{}"
                guard services.configOps.operations.contains(op) else { rt.push(ExtensionConfigOps.inert(op, message: "unknown host.config call")); return 1 }
                // The consent sheet runs on main: a write called from a main-thread VM would wait on itself.
                if services.configOps.writes(op), Thread.isMainThread {
                    rt.push(ExtensionConfigOps.inert(op, message: "host.config.\(op) cannot run on the main thread; call it from an async handler"))
                    return 1
                }
                let out = ExtensionHost.awaitSync(timeout: 300) { await services.managedConfigCall(op, owner: configOwner, json: json) }
                rt.push(out ?? ExtensionConfigOps.inert(op, message: "no answer within 5 minutes: nothing was written"))
                return 1
            }
        } else {
            lua.register("__h_config") { rt in rt.push(ExtensionConfigOps.inert(rt.stringArgument(1) ?? "")); return 1 }
        }

        // --- app reads / scripting reads / keyboard reads (open to all) ---
        lua.register("__h_app_frontmost") { rt in rt.push(services.appFrontmostJSON()); return 1 }
        lua.register("__h_app_windows") { rt in
            rt.push(Double(services.appWindowCount(bundleID: rt.stringArgument(1) ?? ""))); return 1
        }
        lua.register("__h_kbd_current") { rt in rt.push(services.keyboardCurrentSource()); return 1 }
        lua.register("__h_kbd_layouts") { rt in rt.push(services.keyboardLayoutsJSON()); return 1 }
        // App chooser (NSOpenPanel) for settings panes. Read-only file pick — ungated.
        lua.register("__h_choose_app") { rt in rt.push(services.chooseApp()); return 1 }
        lua.register("__h_url_open") { rt in
            rt.push(services.urlOpen(rt.stringArgument(1) ?? "", bundleID: rt.stringArgument(2))); return 1
        }
        lua.register("__h_url_default") { rt in rt.push(services.urlDefaultBrowser()); return 1 }
        lua.register("__h_fs_exists") { rt in
            let p = rt.stringArgument(1) ?? ""
            rt.push(secret(rt, p, "fs.exists") ? false : services.fsExists(p)); return 1
        }
        lua.register("__h_fs_attrs") { rt in
            let p = rt.stringArgument(1) ?? ""
            rt.push(secret(rt, p, "fs.attributes") ? #"{"exists":false}"# : services.fsAttributesJSON(p)); return 1
        }

        // --- fallback web-search store (system extensions only; edits the runner) ---
        if privileged {
            lua.register("__h_fallback_list") { rt in rt.push(services.fallbackList()); return 1 }
            lua.register("__h_fallback_save") { rt in services.fallbackSave(rt.stringArgument(1) ?? "[]"); return 0 }
            lua.register("__h_fallback_mode_get") { rt in rt.push(services.fallbackMode()); return 1 }
            lua.register("__h_fallback_mode_set") { rt in services.fallbackSetMode(rt.boolArgument(1) ?? true); return 0 }
            lua.register("__h_fallback_import") { rt in rt.push(Double(services.fallbackImport())); return 1 }
        } else {
            lua.register("__h_fallback_list") { rt in rt.push("[]"); return 1 }
            lua.register("__h_fallback_save") { _ in 0 }
            lua.register("__h_fallback_mode_get") { rt in rt.push(true); return 1 }
            lua.register("__h_fallback_mode_set") { _ in 0 }
            lua.register("__h_fallback_import") { rt in rt.push(Double(0)); return 1 }
        }

        // --- app control / scripting / keyboard set (automation) ---
        if automation {
            lua.register("__h_app_launch") { rt in
                services.appLaunchOrFocus(rt.stringArgument(1) ?? ""); return 0
            }
            lua.register("__h_app_hide") { rt in
                services.appHide(bundleID: rt.stringArgument(1) ?? ""); return 0
            }
            lua.register("__h_osascript") { rt in
                rt.push(services.runAppleScript(rt.stringArgument(1) ?? "")); return 1
            }
            lua.register("__h_kbd_set") { rt in
                rt.push(services.keyboardSetSource(rt.stringArgument(1) ?? "")); return 1
            }
            lua.register("__h_keys_rules") { rt in
                // A set replaces the id's whole rule set (the live generation's too): gated even when empty.
                take({ services.keysSetRules(extensionID: extID, json: rt.stringArgument(1) ?? "[]", owner: $0) },
                     undo: { services.keysClearRules(extensionID: extID, owner: $0) })
                return 0
            }
            lua.register("__h_keys_stroke") { rt in
                services.keysStroke(rt.stringArgument(1) ?? ""); return 0
            }
            lua.register("__h_keys_system") { rt in
                services.keysSystem(rt.stringArgument(1) ?? ""); return 0
            }
            lua.register("__h_url_set_default") { rt in
                rt.push(services.urlSetDefaultBrowser(rt.stringArgument(1) ?? "")); return 1
            }
            lua.register("__h_fs_watch") { rt in
                let p = rt.stringArgument(1) ?? ""
                if !secret(rt, p, "fs.watch") {
                    take({ services.fsWatch(extensionID: extID, path: p, handler: rt.stringArgument(2) ?? "",
                                            hideSecrets: !systemTier, owner: $0) },
                         undo: { services.fsUnwatch(extensionID: extID, path: p, owner: $0) })
                }
                return 0
            }
            lua.register("__h_fs_unwatch") { rt in
                services.fsUnwatch(extensionID: extID, path: rt.stringArgument(1) ?? ""); return 0
            }
            // Read a text file (automation tier — any path but a `SecretPaths` one, which
            // only the system tier reads). Powers the hammerspoon-compat shim loading the
            // user's ~/.hammerspoon/init.lua.
            lua.register("__h_fs_read") { rt in
                let p = rt.stringArgument(1) ?? ""
                if !secret(rt, p, "fs.read"), let s = services.fsRead(p) { rt.push(s) } else { rt.pushNil() }
                return 1
            }
            lua.register("__h_menus_list") { rt in rt.push(services.menusList()); return 1 }
            lua.register("__h_menus_press") { rt in
                rt.push(services.menusPress(rt.stringArgument(1) ?? "")); return 1
            }
        } else {
            for name in ["__h_app_launch", "__h_app_hide", "__h_keys_rules", "__h_keys_stroke",
                         "__h_keys_system", "__h_fs_watch", "__h_fs_unwatch"] {
                lua.register(name) { _ in 0 }
            }
            lua.register("__h_fs_read") { rt in rt.pushNil(); return 1 }
            lua.register("__h_osascript") { rt in rt.push(#"{"ok":false,"error":"not permitted"}"#); return 1 }
            lua.register("__h_kbd_set") { rt in rt.push(false); return 1 }
            lua.register("__h_url_set_default") { rt in rt.push(false); return 1 }
            lua.register("__h_menus_list") { rt in rt.push("[]"); return 1 }
            lua.register("__h_menus_press") { rt in rt.push(false); return 1 }
        }

        // Assemble the namespaced `host` table and hide the raw bindings.
        try lua.run(Self.bootstrap, name: "@host-bootstrap")
        // Layer on the pure-Lua UI helpers (host.json + host.ui builders) used
        // by `mode = "view"` commands to return component trees (ADR-002 §D7).
        try lua.run(Self.uiBootstrap, name: "@host-ui-bootstrap")
    }

    /// Lua that groups the flat `__h_*` bindings under `host.*` then removes the
    /// raw globals so extensions only see the namespaced API.
    private static let bootstrap = """
    -- Capture the raw bindings that the wrappers below reference by name, so they
    -- keep working after the globals are nil'd at the end of this chunk.
    local _timer_schedule   = __h_timer_schedule
    local _timer_cancel     = __h_timer_cancel
    local _log              = __h_log
    local _shell_run        = __h_shell_run
    local _proc_run         = __h_proc_run
    local _fallback_save    = __h_fallback_save
    local _fallback_mode_set = __h_fallback_mode_set
    host = {
        clipboard = {
            read    = __h_clip_read,
            write   = __h_clip_write,
            history = __h_clip_history,
        },
        llm = {
            complete  = __h_llm_complete,
            translate = __h_llm_translate,
            chat      = __h_llm_chat,
        },
        -- run(cmd [, { keep_running = true }]) -> output, truncated (true | nil), state
        -- state (#1055): { type = "exit"|"signal", code = n } | { type = "timeout" }
        -- | { type = "running" }; absent when nothing ran (blank cmd, zsh not launched).
        -- A bad opts raises (naming the key) rather than silently killing at the timeout.
        shell  = { run = function(cmd, opts)
            if opts == false then opts = nil end   -- `cond and { keep_running = true }`
            if opts ~= nil then
                if type(opts) ~= "table" then
                    error("host.shell.run: opts must be a table, got " .. type(opts), 2)
                end
                for k, v in pairs(opts) do
                    if k ~= "keep_running" then
                        error("host.shell.run: unknown option '" .. tostring(k) .. "'", 2)
                    end
                    if type(v) ~= "boolean" then
                        error("host.shell.run: keep_running must be a boolean, got " .. type(v), 2)
                    end
                end
            end
            return _shell_run(cmd, opts ~= nil and opts.keep_running == true)
        end },
        -- Process control. refusal(pid) -> nil when the kill is allowed, else the
        -- reason; kill(pid, force) -> nil when the signal was sent, else the reason.
        -- The rules live natively (KillProcessSupport) and kill re-checks them.
        -- start_time(pid) -> opaque text, or nil; kill(pid, force, start) sends only while the pid still has it (#3030).
        -- run{ argv = { "/abs/path", "arg", ... }, timeout = s (<= 10), max_bytes = n (<= 1 MiB, per stream) }
        -- -> { ok, status, stdout, stderr, timed_out, truncated [, error] } (#1563, system tier). argv[1] runs
        -- directly: no shell, no PATH lookup; each argument is passed as it is.
        process = { refusal = __h_proc_refusal, start_time = __h_proc_start, kill = __h_proc_kill, run = function(opts)
            if type(opts) ~= "table" or type(opts.argv) ~= "table" then
                error("host.process.run: argv must be a table", 2)
            end
            for k in pairs(opts) do
                if k ~= "argv" and k ~= "timeout" and k ~= "max_bytes" then
                    error("host.process.run: unknown option '" .. tostring(k) .. "'", 2)
                end
            end
            local n = #opts.argv
            for i = 1, n do
                local a = opts.argv[i]
                if type(a) ~= "string" then error("host.process.run: argv[" .. i .. "] must be a string", 2) end
                if a:find(string.char(0), 1, true) then error("host.process.run: argv[" .. i .. "] holds a NUL byte", 2) end
            end
            if n > 1024 then error("host.process.run: argv has more than 1024 entries", 2) end
            local r = _proc_run(opts.timeout, opts.max_bytes, table.unpack(opts.argv, 1, n))
            return r or { ok = false, stdout = "", stderr = "", timed_out = false, truncated = false,
                          error = "host.process.run: this call was stopped" }
        end },
        prefs  = { get = __h_pref_get, set = __h_pref_set },
        perms  = { has = __h_perms_has },
        notify = __h_notify,
        time   = __h_time,
        sleep  = __h_sleep,
        -- Durable named-handler timers (host-owned, persisted). schedule with
        -- after= (one-shot) OR every= (repeating); the handler global is invoked
        -- via the "timer.fired" event with a JSON payload {id=...}.
        --   host.timer.schedule{ id=, after=|every=, handler= }
        --   host.timer.cancel(id)
        --   host.timer.scheduled(id) -> true while this extension's timer id is scheduled
        timer  = {
            schedule = function(opts)
                opts = opts or {}
                local every = type(opts.every) == "number"
                local seconds = every and opts.every or (opts.after or 0)
                _timer_schedule(opts.id or "", every, seconds, opts.handler or "")
            end,
            cancel = function(id) _timer_cancel(id or "") end,
            scheduled = __h_timer_scheduled,
        },
        log = {
            info  = function(m) _log("info",  m or "") end,
            warn  = function(m) _log("warn",  m or "") end,
            error = function(m) _log("error", m or "") end,
        },
        env = { get = __h_env_get },
        -- Fallback web-search providers shown in the runner when a query has no
        -- local match (system-only; stubbed for non-system exts). list()/save(json)
        -- round-trip the provider array; get_mode()/set_mode(bool) toggle always-
        -- append vs empty-only; import_browser() pulls engines from the default
        -- browser and returns the count added.
        fallback = {
            list          = __h_fallback_list,
            save          = function(json) _fallback_save(json or "[]") end,
            get_mode      = __h_fallback_mode_get,
            set_mode      = function(on) _fallback_mode_set(on and true or false) end,
            import_browser = __h_fallback_import,
        },
    }
    __h_clip_read = nil; __h_clip_write = nil; __h_clip_history = nil
    __h_llm_complete = nil; __h_llm_translate = nil
    __h_shell_run = nil
    __h_proc_refusal = nil; __h_proc_start = nil; __h_proc_kill = nil; __h_proc_run = nil
    __h_fallback_list = nil; __h_fallback_save = nil
    __h_fallback_mode_get = nil; __h_fallback_mode_set = nil; __h_fallback_import = nil
    __h_pref_get = nil; __h_pref_set = nil
    __h_perms_has = nil
    __h_notify = nil
    __h_time = nil; __h_sleep = nil
    __h_timer_schedule = nil; __h_timer_cancel = nil; __h_timer_scheduled = nil
    __h_log = nil; __h_env_get = nil
    -- __h_http_request, __h_window_frame/__h_window_set and __h_fs_list_dirs stay
    -- alive; host.http, host.window and host.fs are assembled in the UI bootstrap
    -- (they need host.json's decoder, defined there) and nil'd afterwards.
    """

    /// Pure-Lua UI layer: a minimal JSON codec plus `host.ui` builders so a view
    /// command can return a component tree as a JSON string through the existing
    /// `String?` handler contract. No native bindings — runs entirely in-VM.
    /// Extended string delimiters keep Lua's own backslash escapes literal.
    private static let uiBootstrap = #"""
    local function json_encode(v, depth)
        depth = depth or 1
        if depth > 513 then error("a table nests more than 512 levels deep, or holds itself", 0) end
        local t = type(v)
        if t == "nil" then return "null"
        elseif t == "boolean" then return v and "true" or "false"
        elseif t == "number" then
            if v ~= v or v == math.huge or v == -math.huge then return "null" end
            if v == math.floor(v) then return string.format("%d", v) end
            return string.format("%.14g", v)
        elseif t == "string" then
            local out = v:gsub('[%z\1-\31\\"]', function(c)
                local map = { ['"']='\\"', ['\\']='\\\\', ['\n']='\\n', ['\r']='\\r', ['\t']='\\t' }
                return map[c] or string.format('\\u%04x', string.byte(c))
            end)
            return '"' .. out .. '"'
        elseif t == "table" then
            local n = 0
            for _ in pairs(v) do n = n + 1 end
            if n > 0 and #v == n then
                local parts = {}
                for _, item in ipairs(v) do parts[#parts + 1] = json_encode(item, depth + 1) end
                return "[" .. table.concat(parts, ",") .. "]"
            end
            local parts = {}
            for k, val in pairs(v) do
                parts[#parts + 1] = json_encode(tostring(k)) .. ":" .. json_encode(val, depth + 1)
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end
        return "null"
    end

    -- Compact recursive-descent JSON decoder (for the form payload an action
    -- handler receives). Returns the decoded value, or nil on malformed input.
    local function json_decode(s)
        if type(s) ~= "string" then return nil end
        local i, n = 1, #s
        local parse_value
        local function skip()
            while i <= n do
                local c = s:sub(i, i)
                if c == " " or c == "\t" or c == "\n" or c == "\r" then i = i + 1 else break end
            end
        end
        local function parse_string()
            i = i + 1 -- opening quote
            local buf = {}
            while i <= n do
                local c = s:sub(i, i)
                if c == '"' then i = i + 1; return table.concat(buf)
                elseif c == "\\" then
                    local e = s:sub(i + 1, i + 1)
                    local map = { ['"']='"', ['\\']='\\', ['/']='/', n='\n', r='\r', t='\t', b='\b', f='\f' }
                    if e == "u" then
                        local hex = s:sub(i + 2, i + 5)
                        buf[#buf + 1] = utf8.char(tonumber(hex, 16) or 0)
                        i = i + 6
                    else
                        buf[#buf + 1] = map[e] or e
                        i = i + 2
                    end
                else
                    buf[#buf + 1] = c; i = i + 1
                end
            end
            return table.concat(buf)
        end
        local function parse_object()
            i = i + 1; local obj = {}; skip()
            if s:sub(i, i) == "}" then i = i + 1; return obj end
            while true do
                skip(); local key = parse_string(); skip()
                i = i + 1 -- colon
                obj[key] = parse_value(); skip()
                local c = s:sub(i, i); i = i + 1
                if c == "}" then break elseif c ~= "," then break end
            end
            return obj
        end
        local function parse_array()
            i = i + 1; local arr = {}; skip()
            if s:sub(i, i) == "]" then i = i + 1; return arr end
            while true do
                arr[#arr + 1] = parse_value(); skip()
                local c = s:sub(i, i); i = i + 1
                if c == "]" then break elseif c ~= "," then break end
            end
            return arr
        end
        parse_value = function()
            skip()
            local c = s:sub(i, i)
            if c == '"' then return parse_string()
            elseif c == "{" then return parse_object()
            elseif c == "[" then return parse_array()
            elseif c == "t" then i = i + 4; return true
            elseif c == "f" then i = i + 5; return false
            elseif c == "n" then i = i + 4; return nil
            else
                local num = s:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", i)
                if num then i = i + #num; return tonumber(num) end
                return nil
            end
        end
        local ok, result = pcall(parse_value)
        if ok then return result end
        return nil
    end

    -- Both directions are native: heavy JSON work happens in Foundation, not a
    -- char-by-char Lua loop. The pure-Lua json_encode/json_decode defined above
    -- stay as the in-VM fallback for the internal http/agent/window consumers
    -- (small payloads), but the extension-facing host.json — and host.ui.render
    -- below — use the native codec. `raw_json_encode` keeps the binding alive
    -- after the global is cleared.
    local raw_json_encode = __h_json_encode
    host.json = { encode = raw_json_encode, decode = __h_json_decode }
    __h_json_encode = nil
    __h_json_decode = nil

    -- Upgrade host.llm.translate to return a structured table instead of the raw
    -- JSON string the native bridge produces. Shape:
    --   { status = "loading"|"translating"|"enriching"|"done"|"failed"|nil,
    --     primary = "...", detected = "EN"|nil,
    --     candidates = { { text=, label=, note= }, ... } }
    -- A staged snapshot (status present) is passed through even with an empty
    -- primary — the extension renders the stage as a progress row. Only a
    -- status-less empty result (legacy bridge) becomes nil.
    do
        local raw_translate = host.llm.translate
        host.llm.translate = function(text, target, source)
            local raw = raw_translate(text, target, source)
            if raw == nil or raw == "" then return nil end
            local t = json_decode(raw)
            if type(t) ~= "table" then return nil end
            if (t.status == nil or t.status == "")
                and (t.primary == nil or t.primary == "") then return nil end
            if t.detected == "" then t.detected = nil end
            t.candidates = t.candidates or {}
            return t
        end
    end

    -- Upgrade host.llm.chat to a structured table: { status, text }. A staged
    -- snapshot (status present) passes through even with empty text — the
    -- extension renders the stage as a progress row. Status-less empty result
    -- (legacy bridge / failure) becomes nil.
    do
        local raw_chat = host.llm.chat
        host.llm.chat = function(prompt)
            local raw = raw_chat(prompt)
            if raw == nil or raw == "" then return nil end
            local t = json_decode(raw)
            if type(t) ~= "table" then return nil end
            if (t.status == nil or t.status == "")
                and (t.text == nil or t.text == "") then return nil end
            return t
        end
    end

    -- HTTP, with automatic retry + exponential backoff on transient failures
    -- (no response, or 5xx / 408 / 429). The raw binding (__h_http_request)
    -- returns a JSON string {status, body, headers} or nil. Decoded here so
    -- extensions get a Lua table; `body_json()` lazily parses the body.
    --
    --   host.http.request{ url=, method=, headers=, body=, timeout=,
    --                      retries=, backoff= } -> resp | nil, err
    --   host.http.get(url [, opts]) -> resp | nil, err
    --
    -- `resp` = { status, body, headers, ok = (status >= 200 and < 300),
    --            json = <decoded body or nil> }. On total failure returns
    --            nil plus an error string (last status or "request failed").
    -- Capture the raw binding into an upvalue BEFORE it is nil'd below, so the
    -- closure keeps a live reference (Lua resolves globals at call time).
    local raw_http = __h_http_request
    local function http_should_retry(status)
        return status == nil or status == 408 or status == 429
            or (status >= 500 and status <= 599)
    end
    local function http_request(opts)
        opts = opts or {}
        local url = opts.url
        if type(url) ~= "string" or #url == 0 then return nil, "missing url" end
        local method  = opts.method or "GET"
        local timeout = opts.timeout or 0
        local headers = opts.headers and json_encode(opts.headers) or "{}"
        local body    = opts.body
        local retries = opts.retries or 2           -- total attempts = retries + 1
        local backoff = opts.backoff or 0.4         -- seconds, doubled each retry
        local attempt, last_status, raw = 0, nil, nil
        while attempt <= retries do
            raw = raw_http(method, url, headers, body, timeout)
            local resp = raw and json_decode(raw) or nil
            last_status = resp and resp.status or nil
            if resp and not http_should_retry(last_status) then
                resp.ok = last_status >= 200 and last_status < 300
                resp.json = resp.body and json_decode(resp.body) or nil
                return resp
            end
            attempt = attempt + 1
            if attempt <= retries then
                host.sleep(backoff * (2 ^ (attempt - 1)))   -- exponential backoff
            end
        end
        if raw then
            local resp = json_decode(raw)
            if resp then
                resp.ok = (last_status or 0) >= 200 and (last_status or 0) < 300
                resp.json = resp.body and json_decode(resp.body) or nil
                return resp, "http " .. tostring(last_status)
            end
        end
        return nil, last_status and ("http " .. tostring(last_status)) or "request failed"
    end
    host.http = {
        request = http_request,
        get  = function(url, opts) opts = opts or {}; opts.url = url; opts.method = "GET";  return http_request(opts) end,
        post = function(url, opts) opts = opts or {}; opts.url = url; opts.method = "POST"; return http_request(opts) end,
    }
    __h_http_request = nil

    -- Window management (Accessibility). frame() returns the focused window's
    -- rect and its screen's visible frame in a top-left global coordinate space;
    -- set(x,y,w,h) moves/resizes it. Returns nil / false when no window is
    -- focused, Accessibility permission is missing, or the frame is non-finite.
    --   host.window.frame() -> { x, y, w, h, screen = { x, y, w, h } } | nil
    --   host.window.set(x, y, w, h) -> boolean
    local raw_win_frame = __h_window_frame
    local raw_win_set   = __h_window_set
    local raw_win_open  = __h_window_open
    local raw_win_close = __h_window_close
    host.window = {
        frame = function()
            local raw = raw_win_frame()
            return raw and json_decode(raw) or nil
        end,
        set = function(x, y, w, h) return raw_win_set(x, y, w, h) end,
        -- Open a standalone host-rendered window from a declarative node built
        -- with host.ui.* (e.g. host.ui.converter). The host owns every pixel; the
        -- window's controls dispatch back into this extension's Lua globals.
        --   host.window.open(host.ui.converter{ ... })
        open = function(node) raw_win_open(json_encode(node)) end,
        -- Dismiss the open host window. Used by a form/dialog submit handler to
        -- close itself after persisting (host.window.close()).
        close = function() raw_win_close() end,
    }
    __h_window_frame = nil
    __h_window_set = nil
    __h_window_open = nil
    __h_window_close = nil

    -- Live panels (#2619): this extension's own [[contributes.views]] kind = "panel"
    -- windows, one per view. A tree is a host.ui list/detail/grid table (or its
    -- host.ui.render string). Row and button actions arrive as the panel.action
    -- event, a close by the person as panel.closed.
    --   host.panel.open(id, tree [, { activate = false }]) -> true | nil, err
    --   host.panel.update(id, tree) -> true | nil, err   (dropped while closed; <= 10/s)
    --   host.panel.close(id)
    local raw_panel_open   = __h_panel_open
    local raw_panel_update = __h_panel_update
    local raw_panel_close  = __h_panel_close
    local function panel_args(id, tree)
        if type(id) ~= "string" or id == "" then return nil, "panel id must be a non-empty string" end
        if type(tree) == "string" then return tree end
        if type(tree) ~= "table" then return nil, "panel tree must be a table" end
        return json_encode(tree)
    end
    host.panel = {
        open = function(id, tree, opts)
            local json, err = panel_args(id, tree)
            if not json then return nil, err end
            local activate = not (type(opts) == "table" and opts.activate == false)
            return raw_panel_open(id, json, activate)
        end,
        update = function(id, tree)
            local json, err = panel_args(id, tree)
            if not json then return nil, err end
            return raw_panel_update(id, json)
        end,
        close = function(id)
            if type(id) == "string" then raw_panel_close(id) end
        end,
    }
    __h_panel_open = nil
    __h_panel_update = nil
    __h_panel_close = nil

    -- Open the Prosper Settings window at this extension's pane.
    --   host.settings.open()                       -- first declared section
    --   host.settings.open("sectionId")            -- a specific section
    --   host.settings.open("sectionId", "Title")   -- ...scrolled to that section
    local raw_settings_open = __h_settings_open
    host.settings = { open = function(sectionID, anchor)
        raw_settings_open(sectionID or "", anchor or "")
    end }
    __h_settings_open = nil

    -- Filesystem (read-only). Lists the immediate subdirectory names of `path`
    -- (tilde-expanded host-side, hidden entries skipped, sorted) as a Lua array;
    -- {} on a missing/unreadable path. The only filesystem capability exposed.
    --   host.fs.list_dirs(path) -> { "name", ... }
    local raw_fs_list = __h_fs_list_dirs
    host.fs = {
        list_dirs = function(path)
            local raw = raw_fs_list(path or "")
            return raw and json_decode(raw) or {}
        end,
    }
    __h_fs_list_dirs = nil

    -- Live dch (remote terminal) sessions, for the OpenLid Status readout.
    --   host.dch.sessions() -> { {name=, alias=, active=}, ... }
    -- active = the session stamped pty output within the keep-awake window.
    local raw_dch_sessions = __h_dch_sessions
    host.dch = {
        sessions = function()
            local raw = raw_dch_sessions()
            return raw and json_decode(raw) or {}
        end,
    }
    __h_dch_sessions = nil

    -- Claude Account Pool (#915), read-only and label-level: no token, no add, no remove.
    --   host.ccpool.status() -> { running=, port=, current=, accounts = { {label=, state=, until=}, ... } }
    -- state: active | ready | limited | held | refused; until (epoch seconds) for limited and held only.
    local raw_ccpool_status = __h_ccpool_status
    host.ccpool = {
        status = function()
            local raw = raw_ccpool_status()
            return raw and json_decode(raw) or { running = false, port = 0, accounts = {} }
        end,
    }
    __h_ccpool_status = nil

    -- The v2 feeds (#2622, docs/extension-api-v2.md section 4), behind the grants the manifest requests:
    --   host.feed.sessions()            -> { rows = { SessionRow, ... } }                     (feed.sessions)
    --   host.feed.questions{session?}   -> { session=, questions = {...} } | { questions }    (feed.questions)
    --   host.feed.prs{session?}         -> { session=, prs = {...} } | { prs }                (feed.prs)
    --   host.feed.ccpool()              -> { running=, port=, current=, accounts = {...} }     (feed.ccpool)
    -- Without the grant: nil, "not_granted"; a session outside the grant's scope: nil, "out_of_scope".
    -- #3607: the feeds are about the sessions of this Mac; with a host in the options: nil, "unsupported".
    local raw_feed = __h_feed
    local function names_host(opts) return type(opts) == "table" and opts.host ~= nil end
    local function feed(op, opts)
        local session
        if names_host(opts) then return nil, "unsupported" end
        if opts ~= nil then
            if type(opts) ~= "table" then return nil, "failed" end
            session = opts.session
            if session ~= nil and type(session) ~= "string" then return nil, "failed" end
        end
        local raw, err = raw_feed(op, session)
        if raw == nil then return nil, err end
        return json_decode(raw)
    end
    host.feed = {
        sessions  = function(opts)   -- takes no options; only a host is looked for
            if names_host(opts) then return nil, "unsupported" end
            return feed("sessions.list")
        end,
        questions = function(opts) return feed("questions.list", opts) end,
        prs       = function(opts) return feed("prs.list", opts) end,
        ccpool    = function() return feed("ccpool.status") end,
    }
    __h_feed = nil

    -- Power / battery / network / screen (Hammerspoon openlid parity). Reads are
    -- open; the caffeinate writes are privileged (no-op stubs otherwise). Captured
    -- as upvalues before the globals are cleared, like http / fs above.
    local raw_caf_idle        = __h_caf_idle
    local raw_caf_lidsleep    = __h_caf_lidsleep
    local raw_caf_remotewake  = __h_caf_remotewake
    local raw_caf_lock        = __h_caf_lock
    local raw_caf_screensaver = __h_caf_screensaver
    local raw_caf_sleepnow    = __h_caf_sleepnow
    host.caffeinate = {
        -- prevent_idle_sleep(kind, on): kind = "display" | "system".
        prevent_idle_sleep    = function(kind, on) raw_caf_idle(kind or "display", on and true or false) end,
        set_disable_lid_sleep = function(on) raw_caf_lidsleep(on and true or false) end,
        -- set_remote_wake{enabled=, interval_ac=, interval_batt=, battery_floor=}:
        -- arm/disarm the daemon dark-wake poll. The host injects the wake id + URL;
        -- only cadence + floor come from here. enabled=false disarms.
        set_remote_wake       = function(t)
            t = t or {}
            raw_caf_remotewake(t.enabled and true or false,
                               t.interval_ac or 60, t.interval_batt or 300,
                               t.battery_floor or 20, t.device_id or "")
        end,
        lock_screen           = function() raw_caf_lock() end,
        start_screensaver     = function() raw_caf_screensaver() end,
        -- sleep_now(): release every keep-awake hold and sleep the Mac immediately.
        sleep_now             = function() raw_caf_sleepnow() end,
    }
    __h_caf_idle = nil; __h_caf_lidsleep = nil; __h_caf_remotewake = nil; __h_caf_lock = nil; __h_caf_screensaver = nil; __h_caf_sleepnow = nil

    local raw_bat_source = __h_battery_source
    local raw_bat_pct    = __h_battery_pct
    host.battery = {
        power_source = function() return raw_bat_source() end,
        -- nil when there is no battery (host returns -1).
        percentage   = function() local p = raw_bat_pct(); return p >= 0 and p or nil end,
    }
    __h_battery_source = nil; __h_battery_pct = nil

    local raw_net_reach = __h_network_reachable
    local raw_net_addrs = __h_network_addresses
    host.network = {
        is_reachable = function() return raw_net_reach() end,
        -- detected reachable addresses (Tailscale/LAN IPs + hostname), best first.
        addresses    = function() return json_decode(raw_net_addrs()) or {} end,
    }
    __h_network_reachable = nil; __h_network_addresses = nil

    local raw_screen_all = __h_screen_all
    local raw_screen_lid = __h_screen_lid
    host.screen = {
        all   = function() return json_decode(raw_screen_all()) or {} end,
        count = function() local a = json_decode(raw_screen_all()); return a and #a or 0 end,
        -- true | false | nil(unknown, e.g. desktop).
        lid_closed = function() local v = raw_screen_lid(); if v < 0 then return nil end; return v == 1 end,
    }
    __h_screen_all = nil; __h_screen_lid = nil

    -- Local calendar breakdown of now (sandbox has no os.date).
    --   host.date() -> { epoch, year, month, day, hour, min, sec, wday }
    local raw_date = __h_date
    host.date = function() return json_decode(raw_date()) or {} end
    __h_date = nil

    -- Host-rendered menubar + dialogs + alert HUD (openlid UI surface; privileged,
    -- no-op stubs otherwise). The host owns the NSStatusItem; a menu item's
    -- `handler` is a named global re-invoked with `payload` (JSON) on click — the
    -- same stateless event model as timers.
    --   host.menubar.set{ id=, title=, icon=, menu={ {title=, handler=, payload=, enabled=, checked=, stay=} | {separator=true} } }
    --     (a row with no handler, or enabled=false, is disabled; stay=true runs the handler on a click and keeps the menu open; Return still closes it)
    --   host.menubar.remove(id)
    --   host.dialog.prompt{ title=, message=, default=, ok=, cancel= } -> string | nil(cancel)
    --   host.dialog.confirm{ title=, message=, ok=, cancel= }          -> boolean
    --   host.alert.show(text [, seconds])   -- transient on-screen HUD
    local raw_menubar_set    = __h_menubar_set
    local raw_menubar_remove = __h_menubar_remove
    local raw_dialog_prompt  = __h_dialog_prompt
    local raw_dialog_confirm = __h_dialog_confirm
    local raw_alert_show     = __h_alert_show
    host.menubar = {
        set    = function(opts) raw_menubar_set((opts and opts.id) or "", raw_json_encode(opts or {})) end,
        remove = function(id) raw_menubar_remove(id or "") end,
    }
    host.dialog = {
        prompt  = function(opts) return raw_dialog_prompt(raw_json_encode(opts or {})) end,
        confirm = function(opts) return raw_dialog_confirm(raw_json_encode(opts or {})) end,
    }
    host.alert = { show = function(text, seconds) raw_alert_show(text or "", seconds or 0) end }
    __h_menubar_set = nil; __h_menubar_remove = nil
    __h_dialog_prompt = nil; __h_dialog_confirm = nil; __h_alert_show = nil

    -- Managed config (#870, trusted only; untrusted gets inert answers). Every write shows the
    -- native consent sheet. See extensions.md "Managed config (host.config)".
    --   host.config.plan{ pieces = { … } }   -> { ok=, files={ {target=, path=, backup=, diff=, notes=} }, pieces={ {id=, action=} }, refused= }
    --   host.config.apply{ pieces = { … } }  -> { ok=, status=, applied={ids}, removed={ids}, refused={ {id=, target=, why=} }, message= }
    --   host.config.status{ pieces = { … } } -> { {id=, state=, target=, path=} }, or { error="state_unreadable", message= }
    --   host.config.remove{ ids = { … } } / { all = true }; host.config.repair{ ids = { … } } / { all = true } / { pieces = { … } }
    local raw_config = __h_config
    local function config_call(op)
        return function(opts) return json_decode(raw_config(op, raw_json_encode(opts or {}))) end
    end
    host.config = {
        plan = config_call("plan"), apply = config_call("apply"), status = config_call("status"),
        remove = config_call("remove"), repair = config_call("repair"),
    }
    __h_config = nil

    -- App launcher search. Returns a Lua array of { name = , path = } ranked
    -- application matches for `query` ({} when nothing matches), decoded from the
    -- host's JSON array. Powers the `open` system extension.
    --   host.apps.search(query) -> { { name = , path = }, ... }
    --   host.apps.launch_or_focus(name|bundleID)   -- launch if not running, else activate
    --   host.apps.hide(bundleID)
    --   host.apps.frontmost()        -> { name=, bundleID=, pid= }
    --   host.apps.windows(bundleID)  -> integer (AX window count; 0 if no a11y grant)
    local raw_apps_search = __h_apps_search
    local raw_app_launch    = __h_app_launch
    local raw_app_hide      = __h_app_hide
    local raw_app_frontmost = __h_app_frontmost
    local raw_app_windows   = __h_app_windows
    host.apps = {
        search = function(query)
            local raw = raw_apps_search(query or "")
            return raw and json_decode(raw) or {}
        end,
        launch_or_focus = function(name) raw_app_launch(name or "") end,
        hide            = function(bundleID) raw_app_hide(bundleID or "") end,
        frontmost       = function() return json_decode(raw_app_frontmost()) or {} end,
        windows         = function(bundleID) return raw_app_windows(bundleID or "") end,
    }
    __h_apps_search = nil
    __h_app_launch = nil; __h_app_hide = nil; __h_app_frontmost = nil; __h_app_windows = nil

    -- Menu commands of the frontmost app (automation tier; needs the accessibility
    -- grant). The list is whatever the last menu-bar walk cached — empty until the
    -- runner has warmed it, or when the grant is missing.
    --   host.menus.list()    -> { { id=, path={...}, title=, shortcut= }, ... }
    --   host.menus.press(id) -> boolean  (false when the id is stale/unknown)
    local raw_menus_list  = __h_menus_list
    local raw_menus_press = __h_menus_press
    host.menus = {
        list  = function() return json_decode(raw_menus_list()) or {} end,
        press = function(id) return raw_menus_press(id or "") end,
    }
    __h_menus_list = nil; __h_menus_press = nil

    -- AppleScript / JXA bridge (privileged). Returns { ok=, output=, error= }.
    --   host.osascript.run(source) -> { ok=, output=, error= }
    local raw_osascript = __h_osascript
    host.osascript = { run = function(src) return json_decode(raw_osascript(src or "")) or {} end }
    __h_osascript = nil

    -- Keyboard input source (Carbon TIS). Reads open; set privileged.
    --   host.keyboard.current_source()  -> id string
    --   host.keyboard.layouts()         -> { { id=, name= }, ... }
    --   host.keyboard.set_source(id)    -> boolean
    local raw_kbd_current = __h_kbd_current
    local raw_kbd_layouts = __h_kbd_layouts
    local raw_kbd_set     = __h_kbd_set
    host.keyboard = {
        current_source = function() return raw_kbd_current() end,
        layouts        = function() return json_decode(raw_kbd_layouts()) or {} end,
        set_source     = function(id) return raw_kbd_set(id or "") end,
    }
    __h_kbd_current = nil; __h_kbd_layouts = nil; __h_kbd_set = nil

    -- Declarative per-app key remaps (§D) + synthetic injection (§E). Rules are
    -- evaluated NATIVELY in the event tap (no Lua per keystroke) — register the full
    -- set once from on_launch; an empty list clears them.
    --   host.keys.set_rules{
    --     { from = "cmd+shift+i", to = "cmd+alt+i", apps = { "com.apple.Safari" } },
    --     { from = "f8", system = "PLAY" },
    --     { from = "cmd+q", double_tap = "cmd+q" },   -- single swallowed; double quits
    --     { from = "f5", swallow = true },
    --   }
    --   host.keys.stroke("cmd+alt+i")   -- inject a combo
    --   host.keys.system("PLAY")        -- inject a media key
    --
    -- Caps-Lock hyper key (Settings → Shortcuts → Hyper Key) needs NOTHING special
    -- here: it is a pre-pass that unions its modifiers onto the real event before the
    -- chord is built, so a hyper chord is an ordinary chord. Bind it by spelling the
    -- configured modifiers out — with the ⌃⌥⌘⇧ default, holding Caps Lock and pressing
    -- H matches `{ from = "ctrl+alt+cmd+shift+h", launch = "Finder" }`.
    local raw_keys_rules  = __h_keys_rules
    local raw_keys_stroke = __h_keys_stroke
    local raw_keys_system = __h_keys_system
    host.keys = {
        set_rules = function(rules) raw_keys_rules(raw_json_encode(rules or {})) end,
        stroke    = function(spec) raw_keys_stroke(spec or "") end,
        system    = function(name) raw_keys_system(name or "") end,
    }
    __h_keys_rules = nil; __h_keys_stroke = nil; __h_keys_system = nil

    -- URLs + default browser (§O). Set Prosper default to receive opened links as
    -- the "url.open" event ({ url }) — a url-dispatcher then rewrites/forwards them.
    --   host.url.open(url [, bundleID])     -- open (optionally in a chosen browser)
    --   host.url.default_browser()          -> bundle id of current http handler
    --   host.url.set_default_browser(id)    -> boolean  (privileged)
    local raw_url_open        = __h_url_open
    local raw_url_default     = __h_url_default
    local raw_url_set_default = __h_url_set_default
    host.url = {
        open                = function(u, bundleID) return raw_url_open(u or "", bundleID) end,
        default_browser     = function() return raw_url_default() end,
        set_default_browser = function(id) return raw_url_set_default(id or "") end,
    }
    __h_url_open = nil; __h_url_default = nil; __h_url_set_default = nil

    -- Filesystem reads + watch (§Q). watch fires a NAMED handler with { paths } when
    -- the path (file or dir tree) changes — register from on_launch, stateless.
    --   host.fs.exists(path)        -> boolean
    --   host.fs.attributes(path)    -> { exists, isDir, size, mtime }
    --   host.fs.watch(path, "handler_name")   (privileged)
    --   host.fs.unwatch(path)                 (privileged)
    local raw_fs_exists  = __h_fs_exists
    local raw_fs_attrs   = __h_fs_attrs
    local raw_fs_read    = __h_fs_read
    local raw_fs_watch   = __h_fs_watch
    local raw_fs_unwatch = __h_fs_unwatch
    -- EXTEND the existing host.fs (do not reassign — that would drop `list_dirs`
    -- wired above).
    host.fs.exists     = function(p) return raw_fs_exists(p or "") end
    host.fs.attributes = function(p) return json_decode(raw_fs_attrs(p or "")) or {} end
    host.fs.read       = function(p) return raw_fs_read(p or "") end   -- string | nil (automation; secret paths system-only)
    host.fs.watch      = function(p, handler) raw_fs_watch(p or "", handler or "") end
    host.fs.unwatch    = function(p) raw_fs_unwatch(p or "") end
    __h_fs_exists = nil; __h_fs_attrs = nil; __h_fs_read = nil; __h_fs_watch = nil; __h_fs_unwatch = nil

    -- Snippets (host.snippets). Native store + placeholder engine: CRUD plus
    -- expand(keyword [, args]) which returns the resolved text (dates, clipboard,
    -- arguments, … applied). The hackable surface for snippet management.
    --   host.snippets.all()                    -> { { name=, keyword=, text=, ... }, ... }
    --   host.snippets.get(name)                -> { ... } | nil
    --   host.snippets.save{ name=, keyword=, text=, ... }   (upsert by name)
    --   host.snippets.remove(name)
    --   host.snippets.expand(keyword [, args]) -> string
    --   host.snippets.phone()                  -> { { device_id=, device=, count=, updated=, snippets={ { id=, name=, keyword=, text=, group= } } } }
    --   host.snippets.remove_phone(device_id)
    --   host.snippets.replacements()           -> { { id=, name=, keyword=, text= } }  (macOS Text Replacements)
    local raw_sn_all    = __h_snippets_all
    local raw_sn_phone  = __h_snippets_phone
    local raw_sn_remove_phone = __h_snippets_remove_phone
    local raw_sn_replacements = __h_snippets_replacements
    local raw_sn_get    = __h_snippets_get
    local raw_sn_save   = __h_snippets_save
    local raw_sn_remove = __h_snippets_remove
    local raw_sn_expand = __h_snippets_expand
    local raw_sn_config          = __h_snippets_config
    local raw_sn_set_config      = __h_snippets_set_config
    local raw_sn_collections     = __h_snippets_collections
    local raw_sn_set_collections = __h_snippets_set_collections
    local raw_sn_ignored         = __h_snippets_ignored
    local raw_sn_set_ignored     = __h_snippets_set_ignored
    local raw_sn_import_file      = __h_snippets_import_file
    host.snippets = {
        all = function()
            local raw = raw_sn_all()
            return raw and json_decode(raw) or {}
        end,
        get = function(name)
            local raw = raw_sn_get(name or "")
            return raw and json_decode(raw) or nil
        end,
        save = function(s) raw_sn_save(json_encode(s or {})) end,
        remove = function(name) raw_sn_remove(name or "") end,
        expand = function(keyword, args)
            return raw_sn_expand(keyword or "", args and json_encode(args) or nil)
        end,
        -- #731: read-only; a phone snippet expands through expand(<its id>).
        phone = function()
            local raw = raw_sn_phone()
            return raw and json_decode(raw) or {}
        end,
        remove_phone = function(device_id) raw_sn_remove_phone(device_id or "") end,
        -- #732: read-only, inserted literally (the text is the phrase as typed).
        replacements = function()
            local raw = raw_sn_replacements()
            return raw and json_decode(raw) or {}
        end,
        -- Settings-page surface (Tier B). config()/collections()/ignored() return
        -- Lua tables; the set_* counterparts replace the whole value natively (so
        -- SnippetStore's file mirror + change token stay in sync). import_file()
        -- opens a native JSON picker and returns a short summary string.
        config = function()
            local raw = raw_sn_config()
            return raw and json_decode(raw) or {}
        end,
        set_config = function(c) raw_sn_set_config(json_encode(c or {})) end,
        collections = function()
            local raw = raw_sn_collections()
            return raw and json_decode(raw) or {}
        end,
        set_collections = function(c) raw_sn_set_collections(json_encode(c or {})) end,
        ignored = function()
            local raw = raw_sn_ignored()
            return raw and json_decode(raw) or {}
        end,
        set_ignored = function(c) raw_sn_set_ignored(json_encode(c or {})) end,
        import_file = function() return raw_sn_import_file() end,
    }
    __h_snippets_all = nil
    __h_snippets_get = nil
    __h_snippets_save = nil
    __h_snippets_remove = nil
    __h_snippets_expand = nil
    __h_snippets_phone = nil
    __h_snippets_remove_phone = nil
    __h_snippets_replacements = nil
    __h_snippets_config = nil
    __h_snippets_set_config = nil
    __h_snippets_collections = nil
    __h_snippets_set_collections = nil
    __h_snippets_ignored = nil
    __h_snippets_set_ignored = nil
    __h_snippets_import_file = nil

    -- Quicklinks (host.quicklinks). Native QuicklinkStore (UserDefaults store +
    -- ~/.config/prosper/quicklinks.json mirror): read + upsert keyed by name.
    --   host.quicklinks.all()                   -> { { name=, target=, description= }, ... }
    --   host.quicklinks.save{ name=, target=, description= }   (upsert by name)
    local raw_ql_all  = __h_quicklinks_all
    local raw_ql_save = __h_quicklink_save
    host.quicklinks = {
        all = function()
            local raw = raw_ql_all()
            return raw and json_decode(raw) or {}
        end,
        save = function(q) raw_ql_save(json_encode(q or {})) end,
    }
    __h_quicklinks_all = nil
    __h_quicklink_save = nil

    -- File finder (Spotlight). search{…} takes an options table — name plus
    -- optional kind/ext/in/content/limit filters — and returns a Lua array of
    -- { name, path, display, isDir, kind, size, modified, viewable } hits ({} when nothing
    -- matches). act(id, path) runs a built-in file operation (open / reveal /
    -- quicklook / copyPath / copyFile / openWith / enclosingFolder / trash).
    -- Powers the `files` system extension.
    --   host.files.search{ name=, kind=, ext=, in=, content=, limit= } -> { {…}, ... }
    --   host.files.act(id, path)
    local raw_files_search = __h_files_search
    local raw_files_act = __h_files_act
    host.files = {
        search = function(opts)
            local raw = raw_files_search(json_encode(opts or {}))
            return raw and json_decode(raw) or {}
        end,
        act = function(id, path) raw_files_act(id or "", path or "") end,
    }
    __h_files_search = nil
    __h_files_act = nil

    -- Convenience builders: stamp the discriminator so handlers can write
    -- `return host.ui.render(host.ui.list{ items = {...} })`.
    local function tag(kind)
        return function(opts) opts = opts or {}; opts.type = kind; return opts end
    end
    host.ui = {
        list    = tag("list"),
        detail  = tag("detail"),
        form    = tag("form"),
        grid    = tag("grid"),
        -- A live bidirectional two-pane transform window. Open via
        -- host.window.open. `forward`/`backward` name global Lua functions
        -- (text -> text) in this extension; editing the left pane runs `forward`
        -- into the right, editing the right runs `backward` into the left.
        --   host.ui.converter{ title=, left={label,placeholder,value},
        --                      right={...}, forward="fn", backward="fn", mono= }
        converter = tag("converter"),
        -- Loading states for async work: `progress` nil/absent => infinite
        -- spinner; a number in 0..1 => determinate bar. `title`/`subtitle`
        -- optional. Render while awaiting; replace with the result node.
        loading = tag("loading"),
        -- A line or bar chart (#2023): x is text or a number, y a number.
        --   host.ui.chart{ title=, kind="line"|"bar", x_label=, y_label=,
        --                  series={ { name=, points={ {x=, y=}, ... } }, ... }, empty_text= }
        -- At most 12 series, 1000 points each and 2000 in total; a NaN/inf point is dropped.
        chart   = tag("chart"),
        -- Native encode: a view command serialises its result tree on every
        -- keystroke, so this is the hot path that most benefits from going native.
        render  = raw_json_encode,
    }

    -- Native app chooser for settings actions:
    --   host.ui.chooseApp() -> { bundleID=, name= } | nil (cancelled)
    local raw_choose_app = __h_choose_app
    host.ui.chooseApp = function()
        local s = raw_choose_app and raw_choose_app() or ""
        if not s or #s == 0 then return nil end
        return host.json.decode(s)
    end
    __h_choose_app = nil

    -- Declarative Settings sections (Tier B). A `settings_render(section_id, state)`
    -- handler returns host.ui.settings.render(host.ui.settings.ui{ sections = {...} }).
    -- Builders are thin sugar; the only required call is `render` (JSON-encode).
    --   ui{ title=, subtitle=, sections={ section{...}, ... } }
    --   section{ id=, title=, accent=, footer=, rows={ row{...}, records{...} } }
    --   row{ id=, kind="toggle|text|secret|number|enum|path|info|permission|button|link",
    --        key=, title=, subtitle=, value=, options=, optionLabels=, name=, url=,
    --        file=, action=, actionID=, style= }
    --   records{ id=, records={ { id=, title=, subtitle=, icon=, fields={ field } } },
    --            addLabel=, revealFile= }   (kind defaults to "records")
    host.ui.settings = {
        ui      = function(opts) opts = opts or {}; opts.type = "settings"; return opts end,
        section = function(opts) return opts or {} end,
        row     = function(opts) return opts or {} end,
        records = function(opts) opts = opts or {}; opts.kind = "records"; return opts end,
        render  = function(node) return json_encode(node) end,
    }
    """#

    /// Decode a JSON object of string→string (the Lua side encodes the request
    /// headers this way). Non-string values are stringified; malformed input
    /// yields an empty map.
    package static func decodeStringMap(_ json: String) -> [String: String] {
        guard let obj = ScriptJSON.object(json, deepest: ScriptJSON.flat) as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in obj { out[k] = v as? String ?? String(describing: v) }
        return out
    }

    /// Encode an `HTTPResponse` as the JSON string the Lua `host.http` layer
    /// decodes back into a table: `{status, body, headers}`.
    package static func encodeResponse(_ resp: HTTPResponse) -> String {
        let obj: [String: Any] = [
            "status": resp.status,
            "body": resp.body,
            "headers": resp.headers,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8)
        else { return "{\"status\":\(resp.status),\"body\":\"\",\"headers\":{}}" }
        return str
    }

    /// Encode a `WindowFrame` as the JSON string `host.window.frame()` decodes
    /// into `{x, y, w, h, screen = {x, y, w, h}}`. Nil for a non-finite (NaN/inf) AX
    /// frame, so Lua sees "no window" instead of a zero frame it would snap to. (#322)
    package static func encodeWindowFrame(_ f: WindowFrame) -> String? {
        let obj: [String: Any] = [
            "x": f.x, "y": f.y, "w": f.w, "h": f.h,
            "screen": ["x": f.visibleX, "y": f.visibleY, "w": f.visibleW, "h": f.visibleH],
        ]
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8)
        else { return nil }
        return str
    }

    /// Run an async operation to completion synchronously, returning nil if it
    /// does not finish within `timeout`. The calling thread blocks — must not be
    /// the main thread (extensions run on a dedicated queue).
    ///
    /// On timeout the detached task is **cancelled**, not merely abandoned: a hung
    /// `host.http`/`host.llm` would otherwise keep an in-flight URLSession request
    /// (and a cooperative-pool thread) alive long after the extension gave up. The
    /// URLSession async API and structured `Task.sleep` backoff honor cancellation,
    /// so the leaf work actually stops; a non-cancellation-aware op still runs to
    /// completion but its result is discarded (cancel is then a harmless no-op).
    /// `cancelOnTimeout: false` abandons instead (host.shell.run's keep_running).
    package static func awaitSync<T>(timeout: TimeInterval, cancelOnTimeout: Bool = true,
                             _ op: @escaping @Sendable () async -> T) -> T? {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        let task = Task.detached {
            let value = await op()
            box.set(value)
            sem.signal()
        }
        // #1569: an X-ray ref card that drops its lane call cancels this wait's task (process.run: group kill)
        let lane = LaneCall.current, token = lane?.watch { task.cancel() }
        defer { lane?.unwatch(token) }
        if sem.wait(timeout: .now() + timeout) == .success { return box.get() }
        if cancelOnTimeout { task.cancel() }
        return nil
    }

    /// Thread-safe one-shot holder for the bridged async result.
    private final class ResultBox<T>: @unchecked Sendable {
        private var value: T?
        private let lock = NSLock()
        func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
        func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
    }
}
