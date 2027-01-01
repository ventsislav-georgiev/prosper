import AppKit
import ApplicationServices
import Foundation
import ProsperClipboard
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
import ProsperExtensions
import ProsperLauncher
import UniformTypeIdentifiers
import UserNotifications

/// #2749 (OQ-257, plan #2745 phase 4): the host-facing Mac layer. A Mac host passes this to ExtensionHost as is, or
/// conforms its own type to ExtensionHostServicesForwarding with this as `base` and writes only what it answers
/// differently. It answers the clipboard (over ProsperClipboard's Pasteboard), the focused window's frame
/// (Accessibility), notifications, plain URL opening and the default browser, and the app picker; every other
/// requirement goes to `base`, EngineExtensionHostServices. `installDefaults()` gives a panel link press an opener
/// when the host set none.
///
/// `@unchecked Sendable`: the stored properties are `base` (itself Sendable) and Sendable closures; all AppKit and
/// main-actor access is funnelled through `mainSync`.
///
/// #2761 (plan #2734 phase 3): public for a host app: the type, `base`, the host's init below and the requirement
/// witnesses (a public protocol's witnesses on a public type are public). Every seam stays `package`.
public final class MacExtensionHostServices: ExtensionHostServicesForwarding, @unchecked Sendable {
    public let base: any ExtensionHostServices
    package let pickers: MacPickers
    package let clipboard: MacClipboard
    package let workspace: MacWorkspace
    /// The frontmost app's focused window; rows pass `{ nil }`, so no AX call reaches a real window.
    package let focusedWindow: @MainActor @Sendable () -> AXUIElement?
    /// Posts one notification; reached only past `mayNotify`. Rows pass a recorder.
    package let notifier: @Sendable (_ title: String, _ body: String) -> Void
    /// #2750: host.perms.has for accessibility and full disk access; rows pass fakes.
    package let permissions: MacPermissions
    /// #2750: the power assertions caffeinate takes and resetResources releases; rows pass one over recorders.
    package let resources: ExtensionResources
    /// #2751 (plan #2745 phase 6a): the host's engine, held weakly (the host owns it). The DCH and launcher rows answer
    /// through their component only while this engine runs it; with none, or once it is gone, they answer inert.
    package private(set) weak var engine: Engine?
    /// #2751: what those rows run while their component runs; rows pass fixtures, so no real dch or index is reached.
    package let calls: MacComponentCalls
    /// #2759 (plan #2734 phase 1): whether a component runs, which `runs(_:)` reads. nil (the default) reads the
    /// engine's `running`; a host that wires a component itself and builds no Engine (Prosper: DCH and the launcher)
    /// passes its own answer, so its services need not repeat these rows.
    package let componentRuns: (@Sendable (EngineComponent) -> Bool)?

    /// Any services fit as `base` (#2750 5b: a row passes a recorder over the engine's). #2761: `base` has no default
    /// here, so `MacExtensionHostServices()` and `MacExtensionHostServices(engine:)` mean the public init alone. This
    /// init touches neither PanelLink.open nor PanelLink.openSet (Prosper's LiveExtensionHostServices uses it and
    /// AppDelegate sets its own opener).
    package init(base: any ExtensionHostServices,
                 pickers: MacPickers = .live,
                 clipboard: MacClipboard = .live,
                 workspace: MacWorkspace = .live,
                 focusedWindow: @escaping @MainActor @Sendable () -> AXUIElement? = { MacExtensionHostServices.focusedWindowElement() },
                 notifier: @escaping @Sendable (_ title: String, _ body: String) -> Void = { MacExtensionHostServices.postNotification(title: $0, body: $1) },
                 permissions: MacPermissions = .live,
                 resources: ExtensionResources = .shared,
                 engine: Engine? = nil,
                 calls: MacComponentCalls = .live,
                 componentRuns: (@Sendable (EngineComponent) -> Bool)? = nil) {
        self.base = base
        self.pickers = pickers
        self.clipboard = clipboard
        self.workspace = workspace
        self.focusedWindow = focusedWindow
        self.notifier = notifier
        self.permissions = permissions
        self.resources = resources
        self.engine = engine
        self.calls = calls
        self.componentRuns = componentRuns
    }

    /// #2761 (plan #2734 section 3, OQ-257): a host's init. `engine`: the host's running Engine (held weakly), which
    /// the DCH and launcher rows answer through; nil answers them inert. `base`: the Foundation services underneath
    /// (the engine host's store by default). `chooseApp`: the app picker host.apps.choose shows (nil: an
    /// application-filtered NSOpenPanel). `linkOpener`: where a panel's link press goes after the http(s) check;
    /// nil fills PanelLink.open with the workspace opener only when nothing set it, non-nil replaces it (the host's own
    /// browser hand-off). Either way a host writes nothing for link presses.
    public convenience init(engine: Engine? = nil,
                            base: any ExtensionHostServices = EngineExtensionHostServices(),
                            chooseApp: (@MainActor @Sendable () -> URL?)? = nil,
                            linkOpener: ((URL) -> Void)? = nil) {
        self.init(base: base, pickers: chooseApp.map { MacPickers(chooseApp: $0) } ?? .live, engine: engine)
        if let linkOpener {
            PanelLink.open = linkOpener
        } else {
            Self.installDefaults()
        }
    }

    // MARK: Defaults a host installs once

    /// #2761: the opener installDefaults() fills PanelLink.open with by default; rows swap in a recorder (and put it
    /// back), so no row opens a real URL.
    package nonisolated(unsafe) static var workspaceLinkOpener: (URL) -> Void = { _ = NSWorkspace.shared.open($0) }

    /// Sets PanelLink.open to a workspace opener only when nothing set it, so the app's own opener (AppDelegate sets it
    /// after this) is never replaced; a second call does nothing. PanelLinks.allowed still runs before the opener.
    package static func installDefaults(opener: @escaping (URL) -> Void = MacExtensionHostServices.workspaceLinkOpener) {
        guard !PanelLink.openSet else { return }
        PanelLink.open = opener
    }

    // MARK: Clipboard (the system pasteboard; a scratch one under XCTest)

    public func clipboardRead() -> String? {
        let clip = clipboard
        return mainSync { clip.board().string(forType: .string) }
    }

    public func clipboardWrite(_ text: String) {
        let clip = clipboard
        mainSync {
            let pb = clip.board()
            // A host-originated write must not re-fire `clipboard.changed` — that is
            // the write-back loop a handler which edits the clipboard would spin
            // forever (clean-URL, paste-as-plain-text, …). Only while a monitor runs: a stopped one
            // sees no change to drop, and a flag left set would drop a later real change's event.
            if clip.monitorRunning() { clip.suppressNextChange() }
            pb.clearContents()
            // write("") is a CLEAR: `clearContents()` alone leaves the pasteboard
            // empty, while `setString("")` would leave an empty-string item on it.
            if !text.isEmpty { pb.setString(text, forType: .string) }
        }
    }

    // MARK: Window management (Accessibility — same permission as autocomplete)

    public func focusedWindowFrame() -> WindowFrame? {
        let window = focusedWindow
        return mainSync {
            guard let win = window(),
                  let pos = Self.axValue(win, kAXPositionAttribute, .cgPoint, CGPoint.self),
                  let size = Self.axValue(win, kAXSizeAttribute, .cgSize, CGSize.self)
            else { return nil }
            let winRect = CGRect(origin: pos, size: size)
            let visible = Self.visibleFrameAX(for: winRect)
            return WindowFrame(
                x: Double(winRect.origin.x), y: Double(winRect.origin.y),
                w: Double(winRect.width), h: Double(winRect.height),
                visibleX: Double(visible.origin.x), visibleY: Double(visible.origin.y),
                visibleW: Double(visible.width), visibleH: Double(visible.height))
        }
    }

    public func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool {
        let window = focusedWindow
        return mainSync {
            guard let win = window() else { return false }
            var pos = CGPoint(x: x, y: y)
            var sz = CGSize(width: width, height: height)
            guard let posVal = AXValueCreate(.cgPoint, &pos),
                  let sizeVal = AXValueCreate(.cgSize, &sz) else { return false }
            // Size, then position, then size again: moving across displays can
            // re-clamp the size, and some apps ignore a resize until placed.
            let s1 = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
            let p1 = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
            _ = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
            return s1 == .success && p1 == .success
        }
    }

    /// The Accessibility element for the frontmost app's focused window, or nil.
    package static func focusedWindowElement() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let win = ref, CFGetTypeID(win) == AXUIElementGetTypeID()
        else { return nil }
        return (win as! AXUIElement)
    }

    /// Read a CGPoint / CGSize AX attribute generically.
    private static func axValue<T>(_ el: AXUIElement, _ attr: String, _ type: AXValueType, _: T.Type) -> T? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXValueGetTypeID()
        else { return nil }
        var out = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { out.deallocate() }
        return AXValueGetValue(v as! AXValue, type, &out.pointee) ? out.pointee : nil
    }

    /// Visible frame (Dock/menu-bar excluded) of the screen the window sits on,
    /// in the AX top-left global space. Picks the screen containing the window
    /// centre, else the largest overlap, else main.
    private static func visibleFrameAX(for winRectAX: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        func toAX(_ r: CGRect) -> CGRect {
            CGRect(x: r.origin.x, y: primaryHeight - r.origin.y - r.height,
                   width: r.width, height: r.height)
        }
        let center = CGPoint(x: winRectAX.midX, y: winRectAX.midY)
        var best: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let fAX = toAX(screen.frame)
            if fAX.contains(center) { best = screen; break }
            let inter = fAX.intersection(winRectAX)
            let area = inter.width * inter.height
            if area > bestArea { bestArea = area; best = screen }
        }
        guard let chosen = best ?? NSScreen.main ?? NSScreen.screens.first else { return winRectAX }
        return toAX(chosen.visibleFrame)
    }

    // MARK: Notifications

    public func notify(title: String, body: String) {
        // UNUserNotificationCenter requires a real bundle; skip in dev/CLI runs and under XCTest.
        guard Self.mayNotify(bundleID: Bundle.main.bundleIdentifier, underXCTest: Self.underXCTest) else { return }
        notifier(title, body)
    }

    package static let underXCTest = NSClassFromString("XCTestCase") != nil

    /// A notification needs a real bundle, and a test run never posts one.
    package static func mayNotify(bundleID: String?, underXCTest: Bool) -> Bool {
        bundleID != nil && !underXCTest
    }

    package static func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { center.add(request) }
        }
    }

    // MARK: URLs (plain: no browser hand-off; Prosper keeps its own urlOpen)

    public func urlOpen(_ url: String, bundleID: String?) -> Bool {
        guard let target = URL(string: url), let scheme = target.scheme, !scheme.isEmpty else { return false }
        return workspace.open(target, bundleID)
    }

    public func urlDefaultBrowser() -> String { workspace.defaultBrowser() }

    // MARK: App picker

    /// `{bundleID, name}` as a JSON string for the picked app, or "" when cancelled or not an app bundle.
    public func chooseApp() -> String {
        let pick = pickers.chooseApp
        guard let url = mainSync({ pick() }) else { return "" }
        return Self.appJSON(url)
    }

    package static func appJSON(_ url: URL) -> String {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return "" }
        // Prefer the user-facing display name; some apps set only one of the two.
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        let obj: [String: String] = ["bundleID": id, "name": name]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return "" }
        return s
    }

    // MARK: Privacy grants (#2750, plan row 52)

    /// Accessibility and full disk access only; every other name (lid-helper, calendar, automation, unknown) is
    /// false here: those grants are the app's, and Prosper keeps its own permissionGranted.
    public func permissionGranted(_ name: String) -> Bool {
        switch name {
        case "accessibility": return permissions.accessibility()
        case "full-disk-access": return permissions.fullDiskAccess()
        default: return false
        }
    }

    // MARK: Power / caffeinate (#2750, plan rows 85, 89, 90: the calls Prosper made, over the moved types)

    public func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool) {
        resources.setAssertion(extID: extensionID, kind: kind, on: on)
    }

    public func caffeinatePreventIdleSleep(extensionID: String, kind: String, on: Bool, owner: Int) {
        resources.setAssertion(extID: extensionID, kind: kind, on: on, owner: owner)
    }

    public func caffeinateLockScreen() {
        // User-space lock (no entitlement): the CGSession menu-extra suspends the
        // session, then the panel is blanked. Blanking must come AFTER the lock —
        // the login window turns the display back on, so the reverse order (what
        // openlid used to do from Lua, racing two independent commands) left a lit
        // screen behind a closed lid. Executed directly, NOT through ShellRunner:
        // that one spawns `zsh -lc` and sources login profiles, hundreds of ms we
        // may not have before the system suspends us on a lid close.
        Task.detached {
            Self.runTool("/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession",
                         ["-suspend"])
            Self.runTool("/usr/bin/pmset", ["displaysleepnow"])
        }
    }

    /// Run a binary to completion, no shell, output discarded.
    private static func runTool(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        p.waitUntilExit()
    }

    public func caffeinateStartScreensaver() {
        Task.detached { _ = await ShellRunner.run("/usr/bin/open -a ScreenSaverEngine") }
    }

    /// `base` first (the engine's fs watches and take owners), then the power assertions this layer took. The app's
    /// override adds its pmset lid record after this.
    public func resetResources(extensionID: String) {
        base.resetResources(extensionID: extensionID)
        resources.releaseAll(extID: extensionID)
    }

    // MARK: Battery / network / screen (read-only; plan rows 92-96)

    public func batteryPowerSource() -> String { SystemInfo.powerSource() }
    public func batteryPercentage() -> Int { SystemInfo.batteryPercentage() ?? -1 }

    public func networkIsReachable() -> Bool { SystemInfo.networkReachable() }

    public func screenAllJSON() -> String { mainSync { SystemInfo.screensJSON() } }

    public func screenLidClosed() -> Int {
        switch SystemInfo.lidClosed() {
        case .some(true): return 1
        case .some(false): return 0
        case nil: return -1
        }
    }

    // MARK: App control / scripting / keyboard (plan rows 25-32)

    public func appLaunchOrFocus(_ nameOrBundleID: String) {
        Task { @MainActor in AppControl.launchOrFocus(nameOrBundleID) }
    }
    public func appFrontmostJSON() -> String { mainSync { AppControl.frontmostJSON() } }
    public func appWindowCount(bundleID: String) -> Int { mainSync { AppControl.windowCount(bundleID: bundleID) } }
    public func appHide(bundleID: String) { Task { @MainActor in AppControl.hide(bundleID: bundleID) } }
    public func runAppleScript(_ source: String) -> String { Scripting.runAppleScript(source) }
    // Carbon TIS must be called on the main thread — these handlers fire on the
    // off-main async event lane (e.g. app.activated → per-app input switching), where
    // TISSelectInputSource silently no-ops. Funnel through mainSync like every other
    // AppKit/system call here.
    public func keyboardCurrentSource() -> String { mainSync { KeyboardSource.currentSourceID() } }
    public func keyboardLayoutsJSON() -> String { mainSync { KeyboardSource.layoutsJSON() } }
    public func keyboardSetSource(_ id: String) -> Bool { mainSync { KeyboardSource.setSource(id) } }

    // MARK: Component rows (#2751, plan #2745 phase 6a: DCH and the launcher)

    /// Whether `component` runs now. With `componentRuns` set (#2759), its answer. Otherwise the host's engine: false
    /// with no engine, once the engine is gone, and before its start() or after its stop(). `.launcher` is not startable
    /// yet, so the launcher rows answer inert in a library host.
    package func runs(_ component: EngineComponent) -> Bool {
        if let componentRuns { return componentRuns(component) }
        return engine?.running.contains(component) == true
    }

    public func dchSessionsJSON() -> String { runs(.dch) ? calls.dchSessionsJSON() : "[]" }

    public func appsSearch(_ query: String) -> String { runs(.launcher) ? calls.appsSearch(query) : "[]" }

    public func menusList() -> String { runs(.launcher) ? calls.menusList() : "[]" }
    public func menusPress(_ id: String) -> Bool { runs(.launcher) ? calls.menusPress(id) : false }

    public func filesSearch(_ optsJSON: String) async -> String {
        guard runs(.launcher) else { return "[]" }
        return await calls.filesSearch(optsJSON)
    }

    public func filesAct(id: String, path: String) {
        guard runs(.launcher) else { return }
        calls.filesAct(id, path)
    }

    public func quicklinksAll() -> String { runs(.launcher) ? calls.quicklinksAll() : "[]" }

    public func quicklinkSave(json: String) {
        guard runs(.launcher) else { return }
        calls.quicklinkSave(json)
    }

    // MARK: Main-thread bridge

    /// Run a MainActor-isolated body synchronously from any thread. Extensions
    /// run off-main, so `DispatchQueue.main.sync` cannot deadlock here.
    private func mainSync<T: Sendable>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(body)
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }
}

/// #2751: what the DCH and launcher rows run while their component runs, a seam: rows pass fixtures, so no real dch,
/// app index, menu walk, Spotlight query, file action or quicklink store is reached.
package struct MacComponentCalls: Sendable {
    package var dchSessionsJSON: @Sendable () -> String
    package var appsSearch: @Sendable (_ query: String) -> String
    package var menusList: @Sendable () -> String
    package var menusPress: @Sendable (_ id: String) -> Bool
    package var filesSearch: @Sendable (_ optsJSON: String) async -> String
    package var filesAct: @Sendable (_ id: String, _ path: String) -> Void
    package var quicklinksAll: @Sendable () -> String
    package var quicklinkSave: @Sendable (_ json: String) -> Void

    package init(dchSessionsJSON: @escaping @Sendable () -> String,
                 appsSearch: @escaping @Sendable (_ query: String) -> String,
                 menusList: @escaping @Sendable () -> String,
                 menusPress: @escaping @Sendable (_ id: String) -> Bool,
                 filesSearch: @escaping @Sendable (_ optsJSON: String) async -> String,
                 filesAct: @escaping @Sendable (_ id: String, _ path: String) -> Void,
                 quicklinksAll: @escaping @Sendable () -> String,
                 quicklinkSave: @escaping @Sendable (_ json: String) -> Void) {
        self.dchSessionsJSON = dchSessionsJSON
        self.appsSearch = appsSearch
        self.menusList = menusList
        self.menusPress = menusPress
        self.filesSearch = filesSearch
        self.filesAct = filesAct
        self.quicklinksAll = quicklinksAll
        self.quicklinkSave = quicklinkSave
    }

    /// The real calls: MacComponentBodies.
    package static let live = MacComponentCalls(
        dchSessionsJSON: { MacComponentBodies.dchSessionsJSON() },
        appsSearch: { MacComponentBodies.appsSearch($0) },
        menusList: { MacComponentBodies.menusList() },
        menusPress: { MacComponentBodies.menusPress($0) },
        filesSearch: { await MacComponentBodies.filesSearch($0) },
        filesAct: { MacComponentBodies.filesAct(id: $0, path: $1) },
        quicklinksAll: { MacComponentBodies.quicklinksAll() },
        quicklinkSave: { MacComponentBodies.quicklinkSave(json: $0) })
}

/// #2751 (plan #2745 phase 6a): the DCH and launcher bodies, moved from the app's LiveExtensionHostServices. The Mac
/// layer runs them only while their component runs; Prosper's services call them directly (the app builds no Engine,
/// so it keeps answering these rows as it did).
package enum MacComponentBodies {
    // #2751 moved from LiveExtensionHostServices.dchSessionsJSON
    package static func dchSessionsJSON() -> String {
        // 10s = the same window DchSessionServer's keep-awake tick uses, so the
        // Status readout matches exactly what Prosper counts as an active session.
        let arr = DchCommand.sessionsStatus(within: 10).map {
            ["name": $0.name, "alias": $0.alias, "active": $0.active] as [String: Any]
        }
        return (try? JSONSerialization.data(withJSONObject: arr))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    // #2751 moved from LiveExtensionHostServices.appsSearch
    /// Ranked application matches for `query`, encoded as a JSON array string
    /// `[{name, path}]`. Mirrors the native launcher's `o ` search so the `open`
    /// system extension produces the same results. `AppIndex` is MainActor-bound.
    package static func appsSearch(_ query: String) -> String {
        let entries = mainSync { AppIndex.shared.search(query) }
        let arr = entries.map { ["name": $0.name, "path": $0.url.path] }
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let json = String(data: data, encoding: .utf8) else { return "[]" }
        return json
    }

    // #2751 moved from LiveExtensionHostServices.menusList and menusPress
    // Menu commands (§B). Both hit the MainActor-isolated `MenuCommandIndex`; the
    // AX walk itself already ran off-main, so this is a cheap array read / index lookup.
    package static func menusList() -> String { mainSync { MenuCommandIndex.shared.cachedJSON() } }
    package static func menusPress(_ id: String) -> Bool { mainSync { MenuCommandIndex.shared.press(id: id) } }

    // #2751 moved from LiveExtensionHostServices.filesSearch
    /// Ranked file/folder matches for the `host.files.search{…}` options object,
    /// encoded as the JSON array string the Lua wrapper decodes. The Spotlight
    /// gather runs on the main actor (run-loop driven); the extension worker awaits
    /// it off-main via the host bridge. Powers the `files` system extension.
    package static func filesSearch(_ optsJSON: String) async -> String {
        // A refused text is read as a malformed one is: no options.
        await FileSearchEngine.searchJSON(.decode(json: ScriptJSON.refusal(of: optsJSON) == nil ? optsJSON : ""))
    }

    // #2751 moved from LiveExtensionHostServices.filesAct
    /// Runs a built-in file action (`host.files.act`) on the main actor and records
    /// the engagement for frecency ranking. Unknown ids / non-engagements are
    /// no-ops at the relevant layer.
    package static func filesAct(id: String, path: String) {
        mainSync { FileActionDispatcher.live.run(id: id, path: path) }
    }

    // #2751 moved from LiveExtensionHostServices.quicklinksAll and quicklinkSave
    package static func quicklinksAll() -> String {
        Self.jsonString(QuicklinkStore.all().map {
            ["name": $0.name, "target": $0.target, "description": $0.description]
        }) ?? "[]"
    }

    package static func quicklinkSave(json: String) {
        guard let obj = ScriptJSON.object(json, deepest: ScriptJSON.flat) as? [String: Any] else { return }
        QuicklinkStore.save(name: (obj["name"] as? String) ?? "",
                            target: (obj["target"] as? String) ?? "",
                            description: (obj["description"] as? String) ?? "")
    }

    private static func jsonString(_ obj: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    /// Run a MainActor-isolated body synchronously from any thread (the services' own bridge).
    private static func mainSync<T: Sendable>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(body)
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(body) }
    }
}

/// The modal pickers, a seam: rows pass a fake, so no panel is ever shown.
package struct MacPickers: Sendable {
    /// The picked app bundle's URL, or nil when cancelled. Runs on main.
    package var chooseApp: @MainActor @Sendable () -> URL?

    package init(chooseApp: @escaping @MainActor @Sendable () -> URL?) { self.chooseApp = chooseApp }

    /// A modal open panel in /Applications that picks one application (#2750: filtered to `.application`, as the
    /// app's picker is); appJSON answers "" for anything that is not a bundle with an identifier. Callers run off main
    /// (settings actions), so main is not already blocked on their lane.
    package static let live = MacPickers(chooseApp: {
        let panel = NSOpenPanel()
        configureAppPanel(panel)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    })

    /// The app picker's settings, apart from showing it: a row passes a fake panel, so no NSOpenPanel is ever made.
    @MainActor
    package static func configureAppPanel(_ panel: some AppPickerPanel) {
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
    }
}

/// #2750 5b: what configureAppPanel sets on an open panel; NSOpenPanel conforms, rows pass a fake.
@MainActor
package protocol AppPickerPanel: AnyObject {
    var allowedContentTypes: [UTType] { get set }
    var allowsMultipleSelection: Bool { get set }
    var directoryURL: URL? { get set }
}

extension NSOpenPanel: AppPickerPanel {}

/// The clipboard's ties, a seam: rows pass a named scratch board and a recorder.
package struct MacClipboard: Sendable {
    package var board: @MainActor @Sendable () -> NSPasteboard
    package var monitorRunning: @MainActor @Sendable () -> Bool
    package var suppressNextChange: @MainActor @Sendable () -> Void

    package init(board: @escaping @MainActor @Sendable () -> NSPasteboard,
                 monitorRunning: @escaping @MainActor @Sendable () -> Bool,
                 suppressNextChange: @escaping @MainActor @Sendable () -> Void) {
        self.board = board
        self.monitorRunning = monitorRunning
        self.suppressNextChange = suppressNextChange
    }

    /// Pasteboard.general (a private one under XCTest) and the shared ClipboardMonitor.
    package static let live = MacClipboard(board: { Pasteboard.general },
                                           monitorRunning: { ClipboardMonitor.shared.isRunning },
                                           suppressNextChange: { ClipboardMonitor.shared.suppressNextChange() })
}

/// URL opening and the default browser, a seam: rows pass a recorder, so no URL is ever opened.
package struct MacWorkspace: Sendable {
    package var open: @Sendable (_ url: URL, _ bundleID: String?) -> Bool
    package var defaultBrowser: @Sendable () -> String

    package init(open: @escaping @Sendable (_ url: URL, _ bundleID: String?) -> Bool,
                 defaultBrowser: @escaping @Sendable () -> String) {
        self.open = open
        self.defaultBrowser = defaultBrowser
    }

    package static let live = MacWorkspace(open: { url, bundleID in
        let ws = NSWorkspace.shared
        if let bundleID, !bundleID.isEmpty, let app = ws.urlForApplication(withBundleIdentifier: bundleID) {
            ws.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        return ws.open(url)
    }, defaultBrowser: {
        guard let url = URL(string: "https://example.com"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: url),
              let id = Bundle(url: appURL)?.bundleIdentifier else { return "" }
        return id
    })
}

/// #2750: the two privacy grants the Mac layer answers, a seam: rows pass fakes, so no row reads a TCC-protected
/// directory or asks Accessibility.
package struct MacPermissions: Sendable {
    package var accessibility: @Sendable () -> Bool
    package var fullDiskAccess: @Sendable () -> Bool

    package init(accessibility: @escaping @Sendable () -> Bool, fullDiskAccess: @escaping @Sendable () -> Bool) {
        self.accessibility = accessibility
        self.fullDiskAccess = fullDiskAccess
    }

    /// AXIsProcessTrusted, and the one full disk access rule (the app's PermissionsManager forwards here too).
    package static let live = MacPermissions(accessibility: { AXIsProcessTrusted() },
                                             fullDiskAccess: { MacPermissions.hasFullDiskAccess() })

    // MARK: Full disk access (#2750 5b: moved from the app's PermissionsManager, one rule for both)

    /// Whether the process holds Full Disk Access. There is no preflight API for FDA, so this attempts a
    /// TCC-protected read: TCC fails it with EPERM until FDA is granted (`access()`/`isReadableFile` only see POSIX
    /// bits and lie). macOS 27 no longer exposes the user TCC.db, so it lists `~/Library/Mail` and `~/Library/Safari`
    /// instead. Read-only and cheap; safe on any thread. Rows pass fake `probes`; the real ones are never run in a test.
    package static func hasFullDiskAccess(probes: [() -> FDAProbeResult] = realFDAProbes) -> Bool {
        fullDiskAccessDecision(lazy: probes)
    }

    /// The two real probes, unevaluated: each reads a TCC-protected directory only
    /// when called. Tests never use these.
    package static var realFDAProbes: [() -> FDAProbeResult] { ["Library/Mail", "Library/Safari"].map { path in
        { () -> FDAProbeResult in
            let dir = (NSHomeDirectory() as NSString).appendingPathComponent(path)
            do {
                _ = try FileManager.default.contentsOfDirectory(atPath: dir)
                return .readable
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return .missing
            } catch {
                return .denied
            }
        }
    } }

    package enum FDAProbeResult: Sendable { case readable, denied, missing }

    /// A missing directory says nothing about the grant, so try the next probe;
    /// the first probe that exists decides. All probes missing reads as no FDA.
    package static func fullDiskAccessDecision(_ probes: [FDAProbeResult]) -> Bool {
        fullDiskAccessDecision(lazy: probes.map { r in { r } })
    }

    /// Same rule, but a probe runs only when every earlier one was missing.
    package static func fullDiskAccessDecision(lazy probes: [() -> FDAProbeResult]) -> Bool {
        for probe in probes {
            let r = probe()
            if r != .missing { return r == .readable }
        }
        return false
    }
}
