import ProsperExtensions
import ProsperExtensionsMac
import ProsperClipboard
import ProsperLauncher
import AppKit
import ProsperAgentPool
import ProsperDCH
import ProsperEngineKernel
import Charts
import ProsperCore
import Combine
import SwiftUI
import UniformTypeIdentifiers
import ProsperShortcuts
import ProsperWebBlock

/// Hosts the SwiftUI Settings window, toggled from the menu bar (⌘,). The
/// window is built on open and torn down on close (a closed-but-alive hosting
/// view keeps rendering and burns CPU); its frame persists via autosave.
@MainActor
final class SettingsWindow {

    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?

    /// Identifies the Settings window so the theme onChange hook can re-skin it.
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.themedWindow")

    /// Apply the current `ThemeRuntime.opacity` to a window: below 1.0 it goes
    /// non-opaque so the SwiftUI backdrop's faded fill lets the desktop through;
    /// at 1.0 it stays the original opaque neon console.
    /// Idempotent — safe to call repeatedly from the theme onChange hook.
    static func applyWindowOpacity(_ win: NSWindow) {
        // Frost forces non-opaque even at full opacity: the SwiftUI backdrop's
        // `.behindWindow` blur can only sample the desktop through a non-opaque window.
        let frost = ThemeRuntime.frost
        let opaque = !frost && ThemeRuntime.opacity >= 0.999
        win.isOpaque = opaque
        // The titlebar strip is painted ONLY by the window background (content view
        // doesn't extend under it — no .fullSizeContentView). A `.clear` bg made the
        // titlebar vanish entirely below 1.0; fill it with bgTop at the live opacity
        // (or the frost tint) so it stays slightly translucent, matching the backdrop.
        win.backgroundColor = opaque
            ? NSColor(Neon.bgTop)
            : NSColor(Neon.bgTop).withAlphaComponent(ThemeRuntime.backdropFillOpacity)
        win.invalidateShadow()
    }

    /// The sidebar (218·scale) plus the content column need ~820·scale. Below the
    /// 85% preset the width stops shrinking: segmented controls keep their natural
    /// width at every UI size, and the widest (Calendar Font style, 410 pt) only
    /// fits its card from the 85% row up (#427). Height is free so the window can
    /// grow to show more rows.
    static func contentMinSize(scale: CGFloat) -> NSSize {
        NSSize(width: 820 * max(scale, 0.85), height: 480 * scale)
    }

    // Seams (#1102): the shortcut's tests build a plain offscreen window and record the present.
    var build: () -> NSWindow = { SettingsWindow.makeWindow() }
    var present: (NSWindow) -> Void = { win in
        DockPolicy.present(win)
    }
    var dismissed: (NSWindow) -> Void = { DockPolicy.windowDidHide($0) }

    /// #1102: the "Open Settings" hotkey follows WindowToggle's rule; a focused window closes
    /// through `close()`, the close button's willClose teardown. The menu items keep `show`.
    func toggleFromShortcut() {
        WindowToggle.apply(window, open: { show() }, focus: { show() }, close: { window?.close() })
    }

    func show() {
        // #195: show → this transaction committed (pane laid out and handed to the render server).
        let signpost = Perf.signposter.beginInterval("settings.show")
        CATransaction.setCompletionBlock { Perf.signposter.endInterval("settings.show", signpost) }
        if let window { return present(window) }
        let win = build()
        window = win
        // Standard windows close via the title-bar button / ⌘W (performClose),
        // which posts willClose rather than going through an orderOut funnel — so
        // hide the Dock icon from here when the settings window is dismissed.
        // Also tear the window down: the hosting view of an ordered-out window
        // keeps rendering (timers/TimelineView schedules don't pause for it),
        // which burned ~1% CPU forever after the first open. Dropping every
        // strong reference deallocates the SwiftUI tree; the next open rebuilds
        // it and the frame autosave name restores the position.
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { DockPolicy.windowDidHide(win); return }
                self.dismissed(win)
                if let obs = self.closeObserver {
                    NotificationCenter.default.removeObserver(obs)
                }
                self.closeObserver = nil
                self.window = nil
                // Detach the hosting controller once the close finishes: even a
                // dereferenced window can be kept alive by stale stack/autorelease
                // references, and its hosting view would keep rendering.
                DispatchQueue.main.async { win.contentViewController = nil }
            }
        }
        present(win)
    }

    static func makeWindow(autosave: String? = "ProsperSettingsWindow") -> NSWindow {
        let root = SettingsRootView()
        // rebuildOnSizeChangeOnly: true — every Settings surface that needs live
        // Neon.* colors already self-observes ThemeStore (SettingsBackground,
        // NeonPanelSurface, SettingsSidebar, AppearanceSettingsPane), so a plain
        // theme select refreshes in place instead of tearing the window down and
        // losing the Appearance pane's scroll position. See ThemedRoot.swift.
        let hosting = NSHostingController(rootView: Themed(rebuildOnSizeChangeOnly: true) { root })
        // Don't let SwiftUI drive the window size. On macOS 13+ NSHostingController
        // defaults to growing the window to the view's intrinsic height, so a tall
        // pane (the openlid Remote Wake section with its help expanded) stretched the
        // window past the screen — its bottom rows drew offscreen and the NeonScroll
        // never scrolled because it was handed all the height it asked for. The frame
        // is managed manually below (explicit size + min/max + autosave); an empty
        // sizingOptions keeps it that way and lets the inner ScrollView do the work.
        hosting.sizingOptions = []
        let win = CommandWClosableWindow(contentViewController: hosting)
        win.title = "Prosper Settings"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        // The window is a dark, full-bleed neon console: a vertical sidebar owns
        // navigation and the content area paints its own cyberpunk backdrop. Hide
        // the title, make the titlebar transparent, and paint the frame in the
        // backdrop's top color so the titlebar dissolves into the UI. No appearance
        // of its own (#753): it inherits NSApp.appearance, the active theme's.
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        // NOT movable by background: SwiftUI controls hosted in an NSHostingView don't
        // report `mouseDownCanMoveWindow = false` the way native NSControls do, so a
        // background-drag window steals the press from sliders/segmented pickers — a
        // click-drag on a slider moved the whole window instead of the thumb. The
        // titlebar strip (titled style mask, just transparent/hidden) stays draggable.
        win.isMovableByWindowBackground = false
        // Tagged so the theme onChange hook (AppDelegate) can find this window to
        // re-apply opacity + scaled min-size live when the user changes them.
        win.identifier = SettingsWindow.themedIdentifier
        let scale = ThemeRuntime.scale
        win.setContentSize(NSSize(width: 900 * scale, height: 640 * scale))
        // Width is resizable (the sidebar + scrolling cards reflow) down to the minimum.
        win.contentMinSize = SettingsWindow.contentMinSize(scale: scale)
        SettingsWindow.applyWindowOpacity(win)
        win.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                    height: CGFloat.greatestFiniteMagnitude)
        win.isReleasedWhenClosed = false
        if let autosave { win.setFrameAutosaveName(autosave) }   // tests pass nil: no defaults
        if !(autosave.map { win.setFrameUsingName($0) } ?? false) {
            win.centerOnScreen()
        }
        win.clampToContentMinSize()
        return win
    }
}

extension NSWindow {
    /// contentMinSize only blocks *user* resizes: raising it (a larger UI size) leaves
    /// an open window below it, and the hosting view then centres the wider SwiftUI
    /// root and clips both sides (#426). setFrameUsingName clamps on macOS 27, but a
    /// frame autosaved below the min has restored unclamped before (ChatWindow), so
    /// call this after every restore and every min change.
    func clampToContentMinSize() { clampToContentMinSize(within: screen?.visibleFrame) }

    /// setContentSize keeps the top-left corner, so a grown window flush with the
    /// right or bottom edge would hang off `visible`; shift it back (top-left wins
    /// when it is larger than `visible`). Only a grown window moves.
    func clampToContentMinSize(within visible: NSRect?) {
        let size = contentRect(forFrameRect: frame).size
        let min = contentMinSize
        guard size.width < min.width || size.height < min.height else { return }
        setContentSize(NSSize(width: max(size.width, min.width), height: max(size.height, min.height)))
        guard let visible else { return }
        var origin = frame.origin
        origin.x = max(Swift.min(origin.x, visible.maxX - frame.width), visible.minX)
        origin.y = Swift.min(max(origin.y, visible.minY), visible.maxY - frame.height)
        if origin != frame.origin { setFrameOrigin(origin) }
    }
}

extension NSEvent {
    /// The ASCII character the keys type together, small; nil with Option (it types others) or when it is no ASCII one. It
    /// comes before the plain letter: on "Dvorak - QWERTY Command" the key of a plain w is a comma under Command.
    var typedWithoutOption: String? {
        guard !modifierFlags.contains(.option), let typed = characters?.lowercased(), typed.unicodeScalars.count == 1,
              typed.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) }) else { return nil }
        return typed
    }
}

extension NSWindow {
    /// #2329, #3161: a double-click on the title bar (not its buttons, nor a title bar accessory) or where an
    /// AgentWindowDragView is the hit (the Text Viewer's header) is taken here, before any view gets it, so nothing between
    /// the window and the title bar (the hosting view's own mouse handling, the first click's window drag) can keep it from
    /// the setting. A window that cannot be resized, is in full screen or has a question on it leaves it to AppKit.
    /// #3163: `hasStrip` false: the content reaches the top edge (two styles of Agent Sessions), so only a drag view counts.
    func isTitleDoubleClick(_ event: NSEvent, hasStrip: Bool = true) -> Bool {
        guard event.type == .leftMouseDown, event.clickCount == 2 else { return false }
        guard styleMask.contains(.resizable), !styleMask.contains(.fullScreen), attachedSheet == nil else { return false }
        let p = event.locationInWindow
        if hasStrip, p.y >= contentLayoutRect.maxY {
            let buttons: [NSView] = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { standardWindowButton($0) }
            let accessories: [NSView] = titlebarAccessoryViewControllers.filter { !$0.isHidden }.map { $0.view }
            return !(buttons + accessories).contains { $0.convert($0.bounds, to: nil).contains(p) }
        }
        guard let content = contentView, let frame = content.superview else { return false }
        return content.hitTest(frame.convert(p, from: nil)) is AgentWindowDragView
    }
}

/// NSWindow that closes on ⌘W. As a menu-bar agent (LSUIElement) Prosper has no
/// standard File ▸ Close menu item, so the system ⌘W never reaches this window —
/// we handle the key equivalent ourselves. `performClose` honors the close button;
/// the willClose observer then drops the window so it deallocates.
/// #1933: an NSHostingController writes zero over the window's contentMinSize on its update pass (probed offscreen for
/// Settings, Chat and TextViewer), so a window hosting SwiftUI ignores a zero write: its minimum is its owner's alone.
class MinimumKeepingWindow: NSWindow {
    override var contentMinSize: NSSize {
        get { super.contentMinSize }
        set { if newValue != .zero { super.contentMinSize = newValue } }
    }

    /// #2329, #3161: a title-bar double-click; a seam, a row records it. Live: the system setting (Zoom, Minimize, Do
    /// Nothing), as the Agent Sessions header's drag view runs it. No @MainActor in the type: the compiler then gives the
    /// getter two names, and the subclasses in other files do not link.
    var onTitleDoubleClick: (NSWindow) -> Void = { AgentWindowDragView.titleDoubleClick($0) }

    /// #3163: the key that types w under Command in the layout in use, nil: none does. A seam: a row gives the answer.
    var keyOfW: () -> UInt16? = { KeyboardSource.keyOfCommandW() }

    /// #3163: Command-W with any other modifiers, by the letter: the key W (13) is a comma on Dvorak and a Z on AZERTY. A
    /// Cyrillic layout gives the Latin letter in `characters` (not asked with Option, which types other letters). An event
    /// without it, as our own injected Command-W (KeyInjector) can be, counts on the key W if that key types w under
    /// Command, or if no key of the layout does (Azeri, five Sami ones).
    func isCommandW(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        if let typed = event.typedWithoutOption { return typed == "w" }
        if event.charactersIgnoringModifiers?.lowercased() == "w" { return true }
        guard event.keyCode == 13 else { return false }
        let key = keyOfW()
        return key == nil || key == 13
    }

    /// A subclass that takes events of its own passes the rest to super.
    override func sendEvent(_ event: NSEvent) {
        if isTitleDoubleClick(event) { return onTitleDoubleClick(self) }
        super.sendEvent(event)
    }
}

private final class CommandWClosableWindow: MinimumKeepingWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isCommandW(event) {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Tab / ⇧Tab cycle the sidebar sections (forward / backward) so the whole
    /// window is keyboard-navigable. While a text field is being edited the Tab
    /// goes to the field editor as usual (form navigation stays intact).
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 48 /* Tab */ {
            let editingText = firstResponder is NSText || firstResponder is NSTextView
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if !editingText, mods.isSubset(of: [.shift]) {
                NotificationCenter.default.post(
                    name: .prosperSettingsCycleSection, object: nil,
                    userInfo: ["delta": mods.contains(.shift) ? -1 : 1])
                return
            }
        }
        super.sendEvent(event)
    }
}

extension Notification.Name {
    /// Posted by the settings window on Tab/⇧Tab; userInfo["delta"] is +1/-1.
    static let prosperSettingsCycleSection = Notification.Name("prosper.settings.cycleSection")
    /// #2107: the Agent Sessions sidebar's Colour ▸ stored a group's pick (AgentWindowModel.runGroup).
    static let sessionGroupColorPickedInWindow = Notification.Name("prosper.sessionGroups.colorPickedInWindow")
}

// MARK: - Model

/// Bridges `Preferences` (UserDefaults) to SwiftUI. Each property's setter
/// persists immediately and notifies observers.
@MainActor
final class SettingsModel: ObservableObject {
    @Published var autocompleteEnabled: Bool { didSet { Preferences.autocompleteEnabled = autocompleteEnabled } }
    /// Master switch for the coding agent. Toggling it shows/hides the whole
    /// "Coding Agent" settings category and the menu-bar entry.
    @Published var agentEnabled: Bool { didSet { Preferences.agentEnabled = agentEnabled } }
    /// Double-press ⌘Q to quit. Re-applies the shortcut rules so the built-in
    /// double-tap rule is installed/removed in the shared key engine right away.
    @Published var doubleTapQuitEnabled: Bool {
        didSet {
            Preferences.doubleTapQuitEnabled = doubleTapQuitEnabled
            ShortcutRulesStore.shared.apply()
        }
    }

    /// F2 renames the selection in Finder. Same shape as the quit guard — it is one
    /// more built-in rule in the shared key engine, so re-apply on every change.
    @Published var finderF2RenameEnabled: Bool {
        didSet {
            Preferences.finderF2RenameEnabled = finderF2RenameEnabled
            ShortcutRulesStore.shared.apply()
        }
    }

    /// \u{2318}X / \u{2318}V moves files in Finder. Reconciles the shared key tap on
    /// every change: with the tap down (autocomplete off, no other consumer) the
    /// preference would read ON while the feature was silently dead.
    @Published var finderCutPasteEnabled: Bool {
        didSet {
            Preferences.finderCutPasteEnabled = finderCutPasteEnabled
            onFinderCutPasteChanged?(finderCutPasteEnabled)
        }
    }

    /// ⌘V in Finder saves a copied image as a PNG file. Rides the same tap, so it
    /// goes through the same reconcile hook.
    @Published var finderPasteImageEnabled: Bool {
        didSet {
            Preferences.finderPasteImageEnabled = finderPasteImageEnabled
            onFinderCutPasteChanged?(finderPasteImageEnabled)
        }
    }

    /// Caps-Lock hyper key. Each setter re-reconciles the shared key tap, because the
    /// hidutil remap is installed by `AppDelegate.reconcileKeyTap()` only once that
    /// tap is up (and removed as soon as it is not).
    @Published var hyperKeyEnabled: Bool {
        didSet {
            Preferences.hyperKeyEnabled = hyperKeyEnabled
            onHyperKeyChanged?(hyperKeyEnabled)
            // Populated by the reconcile above when another tool owns Caps Lock.
            hyperKeyConflict = HyperKey.shared.conflict
        }
    }
    @Published var hyperKeyModifiers: Int {
        didSet { Preferences.hyperKeyModifiers = hyperKeyModifiers }
    }
    @Published var hyperKeySoloAction: HyperSoloAction {
        didSet { Preferences.hyperKeySoloAction = hyperKeySoloAction }
    }
    /// Set when another tool already owns the Caps Lock mapping; shown in Settings.
    @Published var hyperKeyConflict: String?

    static let hyperModifierChoices: [(String, Int)] = [
        ("\u{2303}", HyperMods.ctrl), ("\u{2325}", HyperMods.alt),
        ("\u{21E7}", HyperMods.shift), ("\u{2318}", HyperMods.cmd),
    ]
    @Published var completionsEnabledByDefault: Bool { didSet { Preferences.completionsEnabledByDefault = completionsEnabledByDefault } }
    @Published var completionLength: CompletionLength { didSet { Preferences.completionLength = completionLength } }
    @Published var customInstructions: String { didSet { Preferences.customInstructions = customInstructions } }
    @Published var userName: String { didSet { Preferences.userName = userName } }
    @Published var userLanguages: String { didSet { Preferences.userLanguages = userLanguages } }
    @Published var voiceStyle: String { didSet { Preferences.voiceStyle = voiceStyle } }
    @Published var launchAtLogin: Bool
    @Published var clipboardHistoryEnabled: Bool
    @Published var clipboardHistoryMaxItems: Int {
        didSet {
            Preferences.clipboardHistoryMaxItems = clipboardHistoryMaxItems
            onClipboardMaxItemsChanged?()
        }
    }
    @Published var useClipboardContext: Bool { didSet { Preferences.useClipboardContext = useClipboardContext } }
    @Published var quickSelectModifier: QuickSelectModifier { didSet { Preferences.quickSelectModifier = quickSelectModifier } }
    @Published var midlineCompletionsEnabled: Bool { didSet { Preferences.midlineCompletionsEnabled = midlineCompletionsEnabled } }
    @Published var emojiSuggestionsEnabled: Bool { didSet { Preferences.emojiSuggestionsEnabled = emojiSuggestionsEnabled } }
    @Published var suppressOnTypo: Bool { didSet { Preferences.suppressOnTypo = suppressOnTypo } }
    @Published var trailingSpaceAfterWordAccept: Bool { didSet { Preferences.trailingSpaceAfterWordAccept = trailingSpaceAfterWordAccept } }
    /// Set while reverting the picker after a cancelled/failed switch so the
    /// `coreModel` write doesn't re-fire `onModelChanged` (which would loop).
    private var suppressModelHook = false
    @Published var coreModel: String {
        didSet {
            guard coreModel != oldValue else { return }
            // A revert's caller already wrote Preferences; writing here would clear the per-Mac override.
            if suppressModelHook { return }
            Preferences.coreModel = coreModel
            // Live switch: download-if-needed + reload the new model (no restart).
            SettingsHooks.shared.onModelChanged?(coreModel)
        }
    }

    /// Reflects an externally-driven model change in the picker WITHOUT triggering
    /// a new switch. `nil` ⇒ "None" (no model downloaded) and inline completions
    /// are forced off.
    func revertCoreModel(to id: String?) {
        suppressModelHook = true
        coreModel = id ?? ""
        if id == nil { autocompleteEnabled = false }
        suppressModelHook = false
    }

    /// Coding-agent model. Swapped in (residency swap) only when agent work runs, so
    /// changing it never disturbs the resident inline model — no live-switch hook.
    @Published var agentModel: String { didSet { if !suppressAgentPersist { Preferences.agentModel = agentModel } } }
    /// Set while healing the mirror so the per-Mac default isn't written to the synced key (#256, #332).
    private var suppressAgentPersist = false

    /// Re-reads `agentModel` from Preferences (healed via canonicalId) WITHOUT saving it.
    func healAgentModelMirror() {
        suppressAgentPersist = true
        agentModel = Preferences.agentModel
        suppressAgentPersist = false
    }

    /// Remote Terminal (DchTerm). Set via the methods below so the server start/stop
    /// side-effect runs only on user action, not during init.
    @Published var remoteTerminalEnabled: Bool
    @Published var isolateRemoteSessions: Bool

    func setRemoteTerminal(_ on: Bool) {
        remoteTerminalEnabled = on
        Preferences.remoteTerminalEnabled = on
        DchSessionServer.shared.syncToPreference()
    }
    func setIsolateRemoteSessions(_ on: Bool) {
        isolateRemoteSessions = on
        Preferences.isolateRemoteSessions = on
    }
    /// #617 "Sync clipboard history with iPhone"; read per handshake and per request.
    @Published var clipboardSyncWithPhone: Bool
    func setClipboardSyncWithPhone(_ on: Bool) {
        clipboardSyncWithPhone = on
        Preferences.clipboardSyncWithPhone = on
    }
    /// #619 "Run commands from iPhone"; read per handshake and per request.
    @Published var runCommandsFromPhone: Bool
    func setRunCommandsFromPhone(_ on: Bool) {
        runCommandsFromPhone = on
        Preferences.runCommandsFromPhone = on
    }
    /// #777 "Allow when Tailscale isn't answering"; read per connection by DchOwnerCheck.
    @Published var allowWhenTailscaleDown: Bool
    func setAllowWhenTailscaleDown(_ on: Bool) {
        allowWhenTailscaleDown = on
        Preferences.remoteAllowWhenTailscaleDown = on
    }
    /// #523 "Live status on iPhone": off posts offline and stops, on posts the list.
    @Published var liveStatusEnabled: Bool
    func setLiveStatus(_ on: Bool) {
        liveStatusEnabled = on
        Preferences.liveStatusEnabled = on
        LiveStatusPublisher.shared.refresh()
    }

    /// MCP servers for the coding agent. Persisted on every mutation; rendered into
    /// codex config.toml on the next harness spawn (changes apply to new runs).
    @Published var mcpServers: [MCPServer] {
        didSet { Preferences.mcpServers = mcpServers; MCPConfigStore.writeFile(mcpServers) }
    }
    /// Lifecycle hooks for the coding agent. Same lifecycle as `mcpServers`: persisted
    /// + mirrored to hooks.json on mutation, rendered into config.toml on next spawn.
    @Published var hooks: [HookRule] {
        didSet { Preferences.hooks = hooks; HooksConfigStore.writeFile(hooks) }
    }
    /// Token for the external-edit observer so the open Settings UI refreshes when
    /// `mcp.json` is edited/imported out-of-band. Removed on deinit.

    @Published var collectTypingHistory: Bool { didSet { Preferences.collectTypingHistory = collectTypingHistory } }
    @Published var personalizeWordChoice: Double { didSet { Preferences.personalizeWordChoice = personalizeWordChoice } }

    @Published var useScreenshotContext: Bool { didSet { Preferences.useScreenshotContext = useScreenshotContext } }
    @Published var useOCRContext: Bool { didSet { Preferences.useOCRContext = useOCRContext } }
    @Published var improveAppearanceFromScreenshot: Bool { didSet { Preferences.improveAppearanceFromScreenshot = improveAppearanceFromScreenshot } }
    @Published var showAccessoryButton: Bool { didSet { Preferences.showAccessoryButton = showAccessoryButton } }
    @Published var dismissOverlaysOnClick: Bool { didSet { Preferences.dismissOverlaysOnClick = dismissOverlaysOnClick } }
    @Published var showSuggestedFixes: Bool { didSet { Preferences.showSuggestedFixes = showSuggestedFixes } }
    /// Opt-out usage analytics. Flipping on (re)starts the daily sender; off stops it.
    @Published var analyticsEnabled: Bool {
        didSet {
            Preferences.analyticsEnabled = analyticsEnabled
            if analyticsEnabled { AnalyticsService.shared.start() }
        }
    }
    @Published var emojiSkinTone: EmojiSkinTone { didSet { Preferences.emojiSkinTone = emojiSkinTone } }
    @Published var emojiGender: EmojiGender { didSet { Preferences.emojiGender = emojiGender } }
    @Published var showMenuBarIcon: Bool
    @Published var showDockIcon: Bool
    @Published var improveCompatBundleIds: [String]

    // Drag-to-snap window management. `dragSnapEnabled` is set via `setDragSnap`
    // (side effect: reconcile the monitors); the rest persist directly on change.
    @Published var dragSnapEnabled: Bool
    @Published var dragSnapStyleVibrancy: Bool { didSet { Preferences.dragSnapStyle = dragSnapStyleVibrancy ? .vibrancy : .flat } }
    @Published var dragSnapModifier: DragSnapModifier { didSet { Preferences.dragSnapModifier = dragSnapModifier } }
    @Published var dragSnapEdgeMargin: Double { didSet { Preferences.dragSnapEdgeMargin = CGFloat(dragSnapEdgeMargin) } }
    @Published var dragSnapCornerSize: Double { didSet { Preferences.dragSnapCornerSize = CGFloat(dragSnapCornerSize) } }
    @Published var dragSnapIgnoredBundleIds: [String]
    // Which screen the command runner / Clipboard History open on.
    @Published var runnerPlacement: RunnerPlacement { didSet { Preferences.runnerPlacement = runnerPlacement } }
    // Window layouts (drag-into-zone). Mode + gap persist directly; the store holds
    // groups/layouts and the active selection.
    @Published var snapMode: SnapMode { didSet { Preferences.snapMode = snapMode } }
    @Published var layoutGap: Double { didSet { Preferences.layoutGap = CGFloat(layoutGap) } }
    // Coalesce the store write to the next runloop tick: a single CRUD action
    // (duplicate, delete) mutates the store several times in one pass, and this
    // collapses that burst into one encode+UserDefaults write.
    // ponytail: per-keystroke name edits land on separate ticks so still write
    // once each — acceptable at µs/KB scale; add a debounce timer only if a
    // profiler ever shows it matters.
    @Published var layoutStore: LayoutStore { didSet { scheduleLayoutStorePersist() } }
    private var layoutStorePersistScheduled = false
    private func scheduleLayoutStorePersist() {
        guard !layoutStorePersistScheduled else { return }
        layoutStorePersistScheduled = true
        // Strong self capture, NOT weak: this write must outlive the view. With
        // [weak self] a settings-window close in the same runloop turn as the final
        // edit would dealloc the model before the block runs and silently drop the
        // last layout change. The closure isn't stored, so GCD releases it (and self)
        // right after it runs — no retain cycle, no leak.
        DispatchQueue.main.async { [self] in
            layoutStorePersistScheduled = false
            Preferences.layoutStore = layoutStore
        }
    }

    @Published var disabledBundleIds: [String]
    @Published var disableTabBundleIds: [String]
    @Published var enabledBundleIds: [String]
    @Published var disabledDomains: [String]

    /// Per-action global shortcuts (rebindable).
    @Published var shortcutCombos: [ShortcutAction: KeyCombo]

    /// #2522: the Agents window's drawer chords (window keys, rebindable).
    @Published var drawerCombos: [AgentsDrawerChord: KeyCombo] =
        Dictionary(uniqueKeysWithValues: AgentsDrawerChord.allCases.map { ($0, ShortcutStore.drawerCombo(for: $0)) })

    /// #2522: why the last recorded combo was refused (a drawer chord taken elsewhere), shown above the shortcut lists;
    /// nil: nothing refused. Cleared by the next bind, reset or clear.
    @Published var shortcutRefusal: String?

    /// User-defined custom shortcuts (open the runner pre-seeded with a prefix).
    @Published var customShortcuts: [CustomShortcut]

    /// User-defined app shortcuts (hotkey launches/focuses one app directly).
    @Published var appShortcuts: [AppShortcut]

    /// User-defined extension shortcuts (hotkey runs one extension command
    /// directly — a System Settings pane, a toggle, a saved script).
    @Published var extensionShortcuts: [ExtensionShortcut]

    /// User overrides of extension-declared default keybindings, by command id.
    @Published var extensionKeybindings: [String: KeyCombo]

    /// Side-effect hooks owned by AppDelegate (start/stop engines, login item).
    var onAutocompleteChanged: ((Bool) -> Void)?
    var onLaunchAtLoginChanged: ((Bool) -> Void)?
    var onClipboardHistoryChanged: ((Bool) -> Void)?
    var onClipboardMaxItemsChanged: (() -> Void)?
    var onShortcutsChanged: (() -> Void)?
    var onHyperKeyChanged: ((Bool) -> Void)?
    var onFinderCutPasteChanged: ((Bool) -> Void)?
    var onMenuBarIconChanged: ((Bool) -> Void)?
    var onDockIconChanged: ((Bool) -> Void)?
    var onDragSnapChanged: ((Bool) -> Void)?

    init() {
        autocompleteEnabled = Preferences.autocompleteEnabled
        agentEnabled = Preferences.agentEnabled
        doubleTapQuitEnabled = Preferences.doubleTapQuitEnabled
        finderF2RenameEnabled = Preferences.finderF2RenameEnabled
        finderCutPasteEnabled = Preferences.finderCutPasteEnabled
        finderPasteImageEnabled = Preferences.finderPasteImageEnabled
        hyperKeyEnabled = Preferences.hyperKeyEnabled
        hyperKeyModifiers = Preferences.hyperKeyModifiers
        hyperKeySoloAction = Preferences.hyperKeySoloAction
        hyperKeyConflict = HyperKey.shared.conflict
        completionsEnabledByDefault = Preferences.completionsEnabledByDefault
        completionLength = Preferences.completionLength
        customInstructions = Preferences.customInstructions
        userName = Preferences.userName
        userLanguages = Preferences.userLanguages
        voiceStyle = Preferences.voiceStyle
        launchAtLogin = LaunchAtLogin.isEnabled
        clipboardHistoryEnabled = Preferences.clipboardHistoryEnabled
        clipboardHistoryMaxItems = Preferences.clipboardHistoryMaxItems
        useClipboardContext = Preferences.useClipboardContext
        quickSelectModifier = Preferences.quickSelectModifier
        midlineCompletionsEnabled = Preferences.midlineCompletionsEnabled
        emojiSuggestionsEnabled = Preferences.emojiSuggestionsEnabled
        suppressOnTypo = Preferences.suppressOnTypo
        trailingSpaceAfterWordAccept = Preferences.trailingSpaceAfterWordAccept
        coreModel = Preferences.coreModel
        agentModel = Preferences.agentModel
        remoteTerminalEnabled = Preferences.remoteTerminalEnabled
        isolateRemoteSessions = Preferences.isolateRemoteSessions
        clipboardSyncWithPhone = Preferences.clipboardSyncWithPhone
        runCommandsFromPhone = Preferences.runCommandsFromPhone
        allowWhenTailscaleDown = Preferences.remoteAllowWhenTailscaleDown
        liveStatusEnabled = Preferences.liveStatusEnabled
        mcpServers = Preferences.mcpServers
        hooks = Preferences.hooks
        collectTypingHistory = Preferences.collectTypingHistory
        personalizeWordChoice = Preferences.personalizeWordChoice
        useScreenshotContext = Preferences.useScreenshotContext
        useOCRContext = Preferences.useOCRContext
        improveAppearanceFromScreenshot = Preferences.improveAppearanceFromScreenshot
        showAccessoryButton = Preferences.showAccessoryButton
        dismissOverlaysOnClick = Preferences.dismissOverlaysOnClick
        showSuggestedFixes = Preferences.showSuggestedFixes
        analyticsEnabled = Preferences.analyticsEnabled
        emojiSkinTone = Preferences.emojiSkinTone
        emojiGender = Preferences.emojiGender
        showMenuBarIcon = Preferences.showMenuBarIcon
        showDockIcon = Preferences.showDockIcon
        dragSnapEnabled = Preferences.dragSnapEnabled
        dragSnapStyleVibrancy = Preferences.dragSnapStyle == .vibrancy
        dragSnapModifier = Preferences.dragSnapModifier
        dragSnapEdgeMargin = Double(Preferences.dragSnapEdgeMargin)
        dragSnapCornerSize = Double(Preferences.dragSnapCornerSize)
        dragSnapIgnoredBundleIds = Preferences.dragSnapIgnoredBundleIds.sorted()
        runnerPlacement = Preferences.runnerPlacement
        snapMode = Preferences.snapMode
        layoutGap = Double(Preferences.layoutGap)
        layoutStore = Preferences.layoutStore
        improveCompatBundleIds = Preferences.improveCompatBundleIds.sorted()
        disabledBundleIds = Preferences.disabledBundleIds.sorted()
        disableTabBundleIds = Preferences.disableTabBundleIds.sorted()
        enabledBundleIds = Preferences.enabledBundleIds.sorted()
        disabledDomains = Preferences.disabledDomains.sorted()
        var combos: [ShortcutAction: KeyCombo] = [:]
        for action in ShortcutAction.allCases { combos[action] = ShortcutStore.combo(for: action) }
        shortcutCombos = combos
        customShortcuts = ShortcutStore.customShortcuts()
        appShortcuts = ShortcutStore.appShortcuts()
        extensionShortcuts = ShortcutStore.extensionShortcuts()
        extensionKeybindings = ShortcutStore.extensionKeybindings()

        // Let AppDelegate silently revert the picker after a cancelled/failed switch.
        SettingsHooks.shared.revertModelSelection = { [weak self] id in
            self?.revertCoreModel(to: id)
        }

        // Reflect an external edit/import of mcp.json into the live list. [weak self]
        // means the registration harmlessly no-ops after self deallocs — no manual
        // removal (which a nonisolated deinit can't do for a MainActor property).
        // ponytail: SettingsModel is app-lifetime; one dangling block observer is fine.
        NotificationCenter.default.addObserver(
            forName: .mcpServersReloadedExternally, object: nil, queue: .main) { [weak self] note in
            guard let self, let servers = note.object as? [MCPServer], self.mcpServers != servers
            else { return }
            self.mcpServers = servers
        }
        NotificationCenter.default.addObserver(
            forName: .hooksReloadedExternally, object: nil, queue: .main) { [weak self] note in
            guard let self, let hooks = note.object as? [HookRule], self.hooks != hooks
            else { return }
            self.hooks = hooks
        }
        // The runner can bind an app shortcut (⌘⇧K) while this window is open — this
        // window and model outlive a single showing, so re-read the store.
        NotificationCenter.default.addObserver(
            forName: .appShortcutsChangedExternally, object: nil, queue: .main) { [weak self] _ in
            // `queue: .main` guarantees main-thread delivery, so the hop is a
            // no-op assertion — it just lets us touch MainActor state without the
            // Sendable-closure warning the observers above still carry.
            MainActor.assumeIsolated {
                guard let self else { return }
                let stored = ShortcutStore.appShortcuts()
                if self.appShortcuts != stored { self.appShortcuts = stored }
            }
        }
        // Same story for a quicklink/quickdir/snippet bound via the runner's own
        // ⌘⇧K (RunnerPanel.presentAssignShortcut) while this window is open.
        NotificationCenter.default.addObserver(
            forName: .extensionShortcutsChangedExternally, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let stored = ShortcutStore.extensionShortcuts()
                if self.extensionShortcuts != stored { self.extensionShortcuts = stored }
            }
        }
    }

    private func persistCustomShortcuts() {
        ShortcutStore.setCustomShortcuts(customShortcuts)
        onShortcutsChanged?()
    }

    /// Adds a custom shortcut for a target. Defaults to the first built-in with no
    /// combo yet; the catalog passes both, since there the row (and therefore the
    /// target) already exists and the recorder is what creates the record.
    func addCustomShortcut(target: ActivationTarget = ActivationTarget.builtins[0],
                           combo: KeyCombo = unsetKeyCombo) {
        customShortcuts.append(CustomShortcut(combo: combo, prefix: target.prefix, label: target.label))
        persistCustomShortcuts()
    }

    func updateCustomShortcutCombo(id: UUID, combo: KeyCombo) {
        guard let i = customShortcuts.firstIndex(where: { $0.id == id }) else { return }
        customShortcuts[i].combo = combo
        persistCustomShortcuts()
    }

    func removeCustomShortcut(id: UUID) {
        customShortcuts.removeAll { $0.id == id }
        persistCustomShortcuts()
    }

    // MARK: - App shortcuts (hotkey → launch/focus one app)

    private func persistAppShortcuts() {
        ShortcutStore.setAppShortcuts(appShortcuts)
        onShortcutsChanged?()  // → AppDelegate.registerHotKeys()
    }

    /// Adds an app-shortcut row. With no arguments it is empty — no app and no
    /// combo — so it registers nothing until the user picks both; the catalog's
    /// footer picker passes the app it just chose.
    func addAppShortcut(target: String = "", name: String = "") {
        appShortcuts.append(AppShortcut(target: target, combo: unsetKeyCombo, name: name))
        persistAppShortcuts()
    }

    func updateAppShortcutTarget(id: UUID, target: String, name: String) {
        guard let i = appShortcuts.firstIndex(where: { $0.id == id }) else { return }
        appShortcuts[i].target = target
        appShortcuts[i].name = name
        persistAppShortcuts()
    }

    func updateAppShortcutCombo(id: UUID, combo: KeyCombo) {
        guard let i = appShortcuts.firstIndex(where: { $0.id == id }) else { return }
        appShortcuts[i].combo = combo
        persistAppShortcuts()
    }

    func removeAppShortcut(id: UUID) {
        appShortcuts.removeAll { $0.id == id }
        persistAppShortcuts()
    }

    // MARK: - Extension shortcuts (hotkey → run one extension command directly)

    private func persistExtensionShortcuts() {
        ShortcutStore.setExtensionShortcuts(extensionShortcuts)
        onShortcutsChanged?()  // → AppDelegate.registerHotKeys()
    }

    /// Adds an extension-shortcut record. With no arguments it is empty — no action
    /// and no combo — so it registers nothing; the catalog passes the action it is
    /// binding, because there the action already has a row and only the combo is new.
    func addExtensionShortcut(commandID: String = "", item: String = "",
                              label: String = "", combo: KeyCombo = unsetKeyCombo) {
        extensionShortcuts.append(
            ExtensionShortcut(commandID: commandID, item: item, combo: combo, label: label))
        persistExtensionShortcuts()
    }

    func updateExtensionShortcutCombo(id: UUID, combo: KeyCombo) {
        guard let i = extensionShortcuts.firstIndex(where: { $0.id == id }) else { return }
        extensionShortcuts[i].combo = combo
        persistExtensionShortcuts()
    }

    func removeExtensionShortcut(id: UUID) {
        extensionShortcuts.removeAll { $0.id == id }
        persistExtensionShortcuts()
    }

    /// Rebinds an extension's declared default keybinding. `nil` restores the
    /// manifest default; `unsetKeyCombo` turns it off and keeps it off.
    func setExtensionKeybinding(_ combo: KeyCombo?, for commandID: String) {
        ShortcutStore.setExtensionKeybinding(combo, for: commandID)
        extensionKeybindings = ShortcutStore.extensionKeybindings()
        onShortcutsChanged?()
    }

    // MARK: - Native key mappings (launch app / remap / media — replaces the old
    // appkeys / app-remaps / media-layer extensions). Each edit re-applies to the
    // shared key-rule engine immediately.

    @Published var keyMappings: [ShortcutRulesStore.Rule] = ShortcutRulesStore.shared.rules

    private func persistKeyMappings() {
        ShortcutRulesStore.shared.setRules(keyMappings)
        onShortcutsChanged?()  // #1189: a rule on ⇧⌥S makes Open Agent Sessions' default stand down at once
    }

    func addKeyMapping() {
        keyMappings.append(ShortcutRulesStore.Rule())
        persistKeyMappings()
    }

    func updateKeyMapping(_ rule: ShortcutRulesStore.Rule) {
        guard let i = keyMappings.firstIndex(where: { $0.id == rule.id }) else { return }
        keyMappings[i] = rule
        persistKeyMappings()
    }

    func removeKeyMapping(id: UUID) {
        keyMappings.removeAll { $0.id == id }
        persistKeyMappings()
    }

    func setShortcut(_ combo: KeyCombo, for action: ShortcutAction) {
        ShortcutStore.setCombo(combo, for: action)
        shortcutCombos[action] = combo
        onShortcutsChanged?()
    }

    func resetShortcut(_ action: ShortcutAction) {
        ShortcutStore.reset(action)
        shortcutCombos[action] = action.defaultCombo
        onShortcutsChanged?()
    }

    /// Disables a shortcut by persisting an empty combo. Registration skips it, so
    /// the trigger stops firing until the user records a new key (or resets it).
    func clearShortcut(_ action: ShortcutAction) {
        ShortcutStore.setCombo(unsetKeyCombo, for: action)
        shortcutCombos[action] = unsetKeyCombo
        onShortcutsChanged?()
    }

    func addDisabledDomain(_ d: String) { mutate(\.disabledDomains, add: d) { Preferences.disabledDomains = Set($0) } }
    func removeDisabledDomain(_ d: String) { mutate(\.disabledDomains, remove: d) { Preferences.disabledDomains = Set($0) } }

    func setAutocomplete(_ on: Bool) {
        autocompleteEnabled = on
        onAutocompleteChanged?(on)
    }

    func setDragSnap(_ on: Bool) {
        dragSnapEnabled = on
        Preferences.dragSnapEnabled = on
        onDragSnapChanged?(on)
    }

    func setLaunchAtLogin(_ on: Bool) {
        launchAtLogin = on
        onLaunchAtLoginChanged?(on)
    }

    func setClipboardHistory(_ on: Bool) {
        clipboardHistoryEnabled = on
        onClipboardHistoryChanged?(on)
    }

    func setShowMenuBarIcon(_ on: Bool) {
        showMenuBarIcon = on
        Preferences.showMenuBarIcon = on
        onMenuBarIconChanged?(on)
    }

    func setShowDockIcon(_ on: Bool) {
        showDockIcon = on
        Preferences.showDockIcon = on
        onDockIconChanged?(on)
    }

    func addCompat(_ id: String) { mutate(\.improveCompatBundleIds, add: id) { Preferences.improveCompatBundleIds = Set($0) } }
    func removeCompat(_ id: String) { mutate(\.improveCompatBundleIds, remove: id) { Preferences.improveCompatBundleIds = Set($0) } }

    /// Per-app custom instructions (bundle id → text).
    func perAppInstruction(_ bundleId: String) -> String {
        Preferences.perAppCustomInstructions[bundleId] ?? ""
    }
    func setPerAppInstruction(_ text: String, for bundleId: String) {
        guard !bundleId.isEmpty else { return }
        var map = Preferences.perAppCustomInstructions
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { map.removeValue(forKey: bundleId) } else { map[bundleId] = trimmed }
        Preferences.perAppCustomInstructions = map
    }

    func addDisabled(_ id: String) { mutate(\.disabledBundleIds, add: id) { Preferences.disabledBundleIds = Set($0) } }
    func removeDisabled(_ id: String) { mutate(\.disabledBundleIds, remove: id) { Preferences.disabledBundleIds = Set($0) } }
    func addDisableTab(_ id: String) { mutate(\.disableTabBundleIds, add: id) { Preferences.disableTabBundleIds = Set($0) } }
    func removeDisableTab(_ id: String) { mutate(\.disableTabBundleIds, remove: id) { Preferences.disableTabBundleIds = Set($0) } }
    func addEnabled(_ id: String) { mutate(\.enabledBundleIds, add: id) { Preferences.enabledBundleIds = Set($0) } }
    func removeEnabled(_ id: String) { mutate(\.enabledBundleIds, remove: id) { Preferences.enabledBundleIds = Set($0) } }
    func addDragSnapIgnored(_ id: String) { mutate(\.dragSnapIgnoredBundleIds, add: id) { Preferences.dragSnapIgnoredBundleIds = $0 } }
    func removeDragSnapIgnored(_ id: String) { mutate(\.dragSnapIgnoredBundleIds, remove: id) { Preferences.dragSnapIgnoredBundleIds = $0 } }

    func resetCustomInstructions() { customInstructions = "" }

    private func mutate(_ key: ReferenceWritableKeyPath<SettingsModel, [String]>,
                        add: String? = nil, remove: String? = nil,
                        persist: ([String]) -> Void) {
        var list = self[keyPath: key]
        if let add, !add.isEmpty, !list.contains(add) { list.append(add) }
        if let remove { list.removeAll { $0 == remove } }
        list.sort()
        self[keyPath: key] = list
        persist(list)
    }
}

// MARK: - Root (vertical sidebar)

private struct SettingsRootView: View {
    @StateObject private var model = SettingsModel()
    // AppStorage (not @State): the window is torn down on close, so plain view
    // state would land every reopen back on General.
    @AppStorage("settingsSelectedPane", store: Preferences.defaults) private var selection = "general"
    @State private var registry = SettingsHooks.shared.extensionRegistry
    // Bumped on every registry change so the sidebar `groups` recompute when an
    // extension is enabled/disabled/installed (its section appears/disappears).
    @State private var registryRev = 0
    /// Sidebar search text. Empty = normal grouped rail.
    @State private var query = ""

    /// `groups` already reads `registryRev`, so the extension half of the index is
    /// recomputed whenever an extension is enabled/disabled/installed.
    private var results: [SettingsIndexEntry] {
        SettingsSearch.results(query, index: settingsSearchIndex(registry: registry, groups: groups))
    }

    /// Clicking a result: switch pane, ask the router to scroll+highlight the
    /// section (held until that pane's NeonScroll mounts), drop back to the rail.
    private func pick(_ entry: SettingsIndexEntry) {
        selection = entry.paneID
        SettingsFocusRouter.shared.request(entry.anchor)
        query = ""
    }

    private var groups: [(String, [SettingsTab])] {
        // Read registryRev so SwiftUI tracks it as a body dependency: the
        // `.onReceive(registryChanges)` bump below must invalidate this view (and
        // recompute the sidebar) the instant an extension is enabled/disabled —
        // otherwise the rail only refreshes on the next unrelated re-render.
        _ = registryRev
        return settingsSidebarGroups(registry: registry)
    }

    /// Registry mutations (enable/disable/install) as a void stream; empty when
    /// there's no registry. `registry` is set once for the view's lifetime.
    private var registryChanges: AnyPublisher<Void, Never> {
        registry?.objectWillChange.map { _ in () }.eraseToAnyPublisher()
            ?? Empty(completeImmediately: false).eraseToAnyPublisher()
    }

    /// Resolve an `ext:<extID>|<sectionID>` sidebar selection to its pane.
    private func extensionSettingsPane(registry: ExtensionRegistry, selection: String) -> ExtensionSettingsPane? {
        let body = String(selection.dropFirst("ext:".count))
        guard let sep = body.firstIndex(of: "|") else { return nil }
        let extID = String(body[..<sep])
        let sectionID = String(body[body.index(after: sep)...])
        guard let (record, section) = registry.settingsSection(extensionID: extID, sectionID: sectionID)
        else { return nil }
        // Translate uses the same local model as inline completions; surface the shared
        // AI Model picker at the top of its settings so the model is changeable even
        // when inline autocomplete is off (its Completions tab is then hidden).
        // Window Management is merged here: the native drag-snap pane rides in as
        // the header above this extension's own (Tier-A) shortcut binds, so there's
        // ONE Window Management section instead of a native tab + an ext section.
        var header: AnyView?
        var footer: AnyView?
        switch extID {
        case "com.prosper.translate": header = AnyView(AIModelSection(model: model))
        // Window: drag-snap config rides in as the FOOTER so the manifest's
        // Permissions + window-move shortcut binds read first on the page.
        case "com.prosper.window": footer = AnyView(WindowManagementPane(model: model))
        // Menu Bar Management: the rich native controls (spacing, hiding toggles,
        // chevron style, relaunch) ride in as the FOOTER below the manifest's reveal
        // shortcut, so there's ONE Menu Bar Management section.
        case "com.prosper.menubar": footer = AnyView(MenuBarPane())
        // Calendar: icon/grid appearance + per-calendar checklist ride in as the
        // FOOTER below the manifest's Permissions row and toggle shortcut.
        case "com.prosper.calendar": footer = AnyView(CalendarPane())
        // Mouse: the per-scope exception lists ride in as the FOOTER below the
        // manifest's Permissions row — the TOML control kinds have no app-list
        // kind, so the picker has to be native.
        case "com.prosper.mouse": footer = AnyView(MousePane())
        // Agent Island: the "Show sessions" picker (Remote Terminal isolation on),
        // then (#571) the sort and sidekick tabs, then (#534) the row-detail toggles.
        case "com.prosper.agentisland":
            footer = AnyView(Group {
                AgentIslandPane(); AgentIslandShortcutSection()   // #1536
                AgentIslandListSection(); AgentIslandRowDetailsSection(); AgentIslandLookSection(); AgentSessionsSection()
                XrayLookSection()   // #2041
            })
        // ccpool (#871): the account pool pane as the FOOTER. The page exists only while the
        // extension is live, and going live built the owner (AppDelegate's onEnabledChanged).
        case "com.prosper.agentpool": footer = AgentPoolRuntime.shared.map { AnyView(AgentPoolPane(model: $0.model)) }
        // Agents map (#2905): nothing to set; one line while Agent Island is off.
        case "com.prosper.agentsmap":
            footer = AgentsMapPane.footer(islandLive: registry.record(id: AgentWindowControls.islandExtensionID)?.isLive == true)
        case "com.prosper.processinspector":   // #3021, #3440, #3442
            footer = AnyView(Group { ProcessInspectorPane(); ProcessMenuBarSettings(); ProcessNoticePane(model: ProcessInspectorWindow.shared.notices) })
        case "com.prosper.processlab": footer = AnyView(ProcessLabPane())   // #3210
        case "com.prosper.agentscleanup":   // #2965: the same
            footer = AgentsMapPane.footer(islandLive: registry.record(id: AgentWindowControls.islandExtensionID)?.isLive == true,
                                          CleanupPageWords.needsIsland)
        default: break
        }
        return ExtensionSettingsPane(registry: registry, record: record, section: section,
                                     header: header, footer: footer)
    }

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(groups: groups, selection: $selection, query: $query,
                            results: results, onPick: pick)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SettingsBackground())
                // Tells every NeonSection/NeonScroll below which pane they are in,
                // which is what makes section anchors unique across panes.
                .environment(\.settingsPaneID, selection)
        }
        .frame(minWidth: sz(820), minHeight: sz(480))
        .onAppear {
            let shared = SettingsHooks.shared
            model.onAutocompleteChanged = shared.onAutocompleteChanged
            model.onLaunchAtLoginChanged = shared.onLaunchAtLoginChanged
            model.onClipboardHistoryChanged = shared.onClipboardHistoryChanged
            model.onClipboardMaxItemsChanged = shared.onClipboardMaxItemsChanged
            model.onShortcutsChanged = shared.onShortcutsChanged
            model.onHyperKeyChanged = shared.onHyperKeyChanged
            model.onFinderCutPasteChanged = shared.onFinderCutPasteChanged
            model.onMenuBarIconChanged = shared.onMenuBarIconChanged
            model.onDockIconChanged = shared.onDockIconChanged
            model.onDragSnapChanged = shared.onDragSnapChanged
        }
        .onReceive(NotificationCenter.default.publisher(for: .prosperSettingsCycleSection)) { note in
            let ids = groups.flatMap { $0.1.map(\.id) }
            guard let delta = note.userInfo?["delta"] as? Int,
                  let idx = ids.firstIndex(of: selection) else { return }
            selection = ids[(idx + delta + ids.count) % ids.count]
        }
        .onReceive(registryChanges) { _ in
            registryRev &+= 1   // force `groups` to recompute (sidebar add/remove)
            healSelection()
        }
        // Toggling a category master switch hides/shows its whole group; if the
        // active pane lived in a now-hidden group, fall back to General.
        .onChange(of: model.autocompleteEnabled) { _, _ in healSelection() }
        .onChange(of: model.agentEnabled) { _, _ in healSelection() }
    }

    /// Reset the selection to General when it points at a tab that's no longer
    /// in the sidebar (a vanished ext section, or a hidden feature category).
    private func healSelection() {
        selection = settingsHealedSelection(selection, groups: groups)
    }

    @ViewBuilder
    private var content: some View {
        switch selection {
        case "general": GeneralPane(model: model)
        case "appearance": AppearanceSettingsPane()
        case "completions": CompletionsPane(model: model)
        case "context": ContextPane(model: model)
        case "apps": AppsPane(model: model)
        case "personalization": PersonalizationPane(model: model)
        case "shortcuts": ShortcutsPane(model: model)
        case "ai-models": AIModelsPane(model: model)
        case "system-stats": SystemStatsPane()
        case "audio-mixer": VolumeMixerPane()
        case "agent": AgentPane(model: model)
        case "agent-mcp": MCPServersPane(model: model)
        case "agent-plugins": PluginsHooksPane(model: model)
        case "agent-commands": CommandsPane()
        case "agent-personas": AgentsPane()
        case "agent-permissions": PermissionsPane()
        case "statistics": StatisticsPane()
        case "account": AccountPane()
        case "sync": SyncPane()
        case "analytics": AnalyticsPane(model: model)
        case "about": AboutPane()
        case "extensions":
            if let registry { ExtensionsPane(registry: registry) } else { GeneralPane(model: model) }
        default:
            if let registry, let kit = settingsKitRecord(registry: registry, selection: selection), let owner = KitRuntimes.shared {
                KitPaneMount(owner: owner, extID: kit.id).id(selection)
            } else if selection.hasPrefix("ext:"), let registry,
               let pane = extensionSettingsPane(registry: registry, selection: selection) {
                // .id(selection) gives each ext section its own view identity, so
                // switching sections rebuilds the pane's @State (loaded UI) instead
                // of reusing a stale render and only swapping the title.
                pane.id(selection)
            } else {
                GeneralPane(model: model)
            }
        }
    }
}

/// #534: Agent Island › Row details, one toggle per detail a session row can
/// draw. Per Mac (not in SyncedKeys). A toggle redraws the open island at once,
/// with no animation.
struct AgentIslandRowDetailsSection: View {
    @State private var show = Preferences.agentIslandRowDetails

    /// #596 (QA #465 INFO-3): label -> the detail its toggle binds, in drawn order. #1455: every part of a session row.
    static let toggles: [(label: String, path: WritableKeyPath<AgentIslandRowDetails, Bool>)] = [
        ("Model", \.model), ("Effort", \.effort), ("State", \.state), ("Agents", \.agents), ("Shells", \.shells), ("Questions", \.questions), ("Merged", \.merged),
        ("Open PRs", \.openPRs), ("Age", \.age), ("Shortcut", \.shortcut),
    ]
    static let footer = "Model and effort show only where they differ from the Default model and effort. "
        + "Shortcut is the Command-1 to 9 chip in Agent Sessions."

    var body: some View {
        // NeonRow + a trailing toggle, as the manifest's own toggle rows above.
        NeonSection("Row details", footer: Self.footer) {
            ForEach(Self.toggles.indices, id: \.self) { i in
                if i > 0 { NeonDivider() }
                NeonRow(Self.toggles[i].label) { Toggle("", isOn: $show[dynamicMember: Self.toggles[i].path]).labelsHidden() }
            }
        }
        .onChange(of: show) { _, v in
            Preferences.agentIslandRowDetails = v
            AgentIslandController.shared.rowDetailsChanged()
        }
    }
}

/// #1452: Agent Island > Look: Follow theme, off by default (the island's own colours). Per Mac (not in SyncedKeys);
/// a change redraws the open island as a theme switch does (the island's views observe ThemeStore).
struct AgentIslandLookSection: View {
    static let label = "Follow theme"
    static let subtitle = "Off: the island keeps its own colours."
    static let usageLabel = "Show plan usage"   // #1552
    static let usageSubtitle = "Your Claude plan usage, from the account pool, when it has a recent figure."
    @State private var follows = Preferences.agentIslandFollowsTheme
    @State private var showUsage = Preferences.agentIslandShowPlanUsage

    var body: some View {
        NeonSection("Look") {
            NeonRow(Self.label, subtitle: Self.subtitle) { Toggle("", isOn: $follows).labelsHidden().accessibilityLabel(Self.label) }
            NeonRow(Self.usageLabel, subtitle: Self.usageSubtitle) { Toggle("", isOn: $showUsage).labelsHidden().accessibilityLabel(Self.usageLabel) }
        }
        .onChange(of: showUsage) { _, v in Preferences.agentIslandShowPlanUsage = v }
        .onChange(of: follows) { _, v in Preferences.agentIslandFollowsTheme = v; ThemeStore.shared.objectWillChange.send() }
    }
}

/// #2041: Agent Island > X-ray > Follow theme, off by default (the island's dark look). Per Mac (not in SyncedKeys), as
/// AgentIslandLookSection; a change redraws an open X-ray drawer as a theme switch does (its views observe ThemeStore).
struct XrayLookSection: View {
    static let title = "X-ray"
    static let label = "Follow theme"
    static let subtitle = "Off: the X-ray drawer and its cards keep the Agent Island's dark look."
    @State private var follows = Preferences.xrayFollowsTheme

    var body: some View {
        NeonSection(Self.title) {
            NeonRow(Self.label, subtitle: Self.subtitle) { Toggle("", isOn: $follows).labelsHidden().accessibilityLabel("X-ray \(Self.label)") }
        }
        .onChange(of: follows) { _, v in Preferences.xrayFollowsTheme = v; ThemeStore.shared.objectWillChange.send() }
    }
}

/// #1536 (OQ-95): Agent Island › Shortcut: the global key for Open Agent Island, off by default (no combo).
/// The same store and recorder as the Shortcuts pane's row; a change re-registers the hotkeys at once.
struct AgentIslandShortcutSection: View {
    static let subtitle = "Opens the island on the first session that needs input, or closes it. Off until you record one."

    /// Saves `c` (unsetKeyCombo turns the shortcut off) and re-registers, as the Shortcuts pane's rows do.
    @MainActor static func save(_ c: KeyCombo) {
        ActionShortcutSection.save(c, for: .agentIsland)
    }

    var body: some View { ActionShortcutSection(action: .agentIsland, subtitle: Self.subtitle) }
}

/// A Shortcut section with the one global key of `action`, for a page whose extension owns it (Agent Island,
/// #3021 Process Inspector).
struct ActionShortcutSection: View {
    let action: ShortcutAction
    let subtitle: String
    @State private var combo: KeyCombo

    init(action: ShortcutAction, subtitle: String) {
        self.action = action
        self.subtitle = subtitle
        _combo = State(initialValue: ShortcutStore.combo(for: action))
    }

    /// Saves `c` (unsetKeyCombo turns the shortcut off) and re-registers, as the Shortcuts pane's rows do.
    @MainActor static func save(_ c: KeyCombo, for action: ShortcutAction) {
        ShortcutStore.setCombo(c, for: action)
        SettingsHooks.shared.onShortcutsChanged?()
    }

    /// #3466: forgets the choice, as the Shortcuts pane does, so that the default can also stand down again.
    @MainActor static func reset(_ action: ShortcutAction) {
        ShortcutStore.reset(action)
        SettingsHooks.shared.onShortcutsChanged?()
    }

    var body: some View {
        NeonSection("Shortcut") {
            NeonRow(action.title, subtitle: subtitle) {
                HStack(spacing: sz(6)) {
                    ShortcutRecorder(combo: combo, actionName: action.title) { combo = $0; Self.save($0, for: action) }
                        .frame(width: sz(142), height: sz(24))
                    if action.defaultCombo != unsetKeyCombo {
                        Button { combo = action.defaultCombo; Self.reset(action) } label: { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.borderless)
                            .help("Reset to default")
                            .accessibilityLabel("Reset \(action.title) shortcut to default")
                    }
                    Button { combo = unsetKeyCombo; Self.save(unsetKeyCombo, for: action) } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.borderless)
                        .help("Turn this shortcut off")
                        .accessibilityLabel("Turn off \(action.title) shortcut")
                        .disabled(combo.carbonModifiers == 0)
                }
            }
        }
    }
}

/// OQ-66: Agent Island › Agent Sessions, the window's terminal. Per Mac (not in SyncedKeys); the
/// terminal reads it on every OSC 52 write, so a change applies at once.
struct AgentSessionsSection: View {
    static let clipboardLabel = "Let sessions set the clipboard while you're viewing them"
    @State private var clipboard = Preferences.agentWindowClipboardWrites
    @State private var style = Preferences.agentWindowStyle
    @State private var rounded = Preferences.agentWindowRoundedCorners
    @State private var lastScreen = Preferences.agentWindowKeepsLastScreen   // #2546
    @State private var sidebar = Preferences.agentSidebarMode
    @State private var colours = Preferences.agentTerminalColours
    @State private var github = Preferences.xrayGithubLookups
    @State private var docked = Preferences.xrayDocked
    @State private var backendPath = Preferences.sessionBackendPath   // #2494
    @State private var start = Preferences.agentWindowNewSessionStart   // #2526
    @State private var fixedFolder = Preferences.agentWindowNewSessionFixedFolder ?? ""
    /// #2526: "New sessions start in": the focused session's folder (the default), the last used one, or This folder.
    static let startLabel = "New sessions start in"
    static let chooseLabel = "Choose…"
    static let chooseMessage = "The folder every new session and shell starts in"
    /// #2526: the row's line: what the choice does; This folder: its path (none chosen yet: home).
    static func startHint(_ mode: AgentNewSession.StartFolder, fixed: String, home: String) -> String {
        switch mode {
        case .focused: "Where the focused session is now; with none (or one on another Mac), the last used folder."
        case .last: "The folder the last new session or shell started in."
        case .fixed: fixed.isEmpty ? "No folder chosen yet: your home folder." : AgentNewSession.abbreviate(fixed, home: home)
        }
    }
    /// #2526: the chooser's answer as stored: the folder's path; nil (cancelled) keeps the one there.
    static func chosen(_ url: URL?) -> String? { url.map(\.path) }
    static let dockedLabel = "Dock the X-ray drawer (the terminal makes room)"   // #2055
    /// #2521: says which placements it applies to (Right and Left; Quake always opens over the terminal).
    static let dockedHint = "Off: the drawer opens over the terminal. Applies to Right and Left; Quake always opens over the terminal."
    static let roundedLabel = "Rounded corners"
    /// #2546: off (the default) opens the window on the screen under the pointer.
    static let lastScreenLabel = "Reopen on the screen it was last on"
    static let lastScreenHint = "Off: the window opens on the screen with the pointer."
    static let githubLabel = "Look up issues and pull requests on GitHub"   // #1623
    static let githubHint = "Read-only, through gh; a remote host uses its own gh login. Off covers this Mac and hosts with dch 1.113.0 or later."
    /// #1456 (OQ-153): the "Terminal colours" choices, stored value first.
    static let colourChoices = [("prosper", "Prosper"), ("ghostty", "My Ghostty theme")]
    static let coloursFooter = "Colours only; Prosper keeps its own keys and clipboard rules."
    /// #1378: the corners toggle's line, fixed per style (a window with a title bar keeps the system's corners).
    static func roundedHint(_ style: AgentWindowStyle) -> String {
        style == .borderless ? "Off: square corners, filling the window to its edges."
            : "Borderless only: a window with a title bar keeps rounded corners."
    }

    /// #2494 (#2489 Q1): the dch shim path row; saved on Return only, so a half-typed path never runs.
    static let backendLabel = "dch shim"
    static func backendHint(_ path: String) -> String {
        if let why = SessionBackends.refusal(path) { return why }
        return path.trimmingCharacters(in: .whitespaces).isEmpty ? "Empty: the dch bundled with Prosper."
            : "A dch shim for another multiplexer (docs/session-backend.md). Press Return to apply."
    }

    /// #2046: what the toggle shows; a titled style always has rounded corners, so the stored choice only shows for Borderless.
    static func roundedShown(style: AgentWindowStyle, stored: Bool) -> Bool { style == .borderless ? stored : true }

    var body: some View {
        NeonSection("Agent Sessions",
                    footer: "A program in a session's terminal, on this Mac or another, can set the clipboard only while that session is selected in the Agent Sessions window and the window is on screen. It can never read your clipboard.") {
            NeonRow(Self.clipboardLabel) { Toggle("", isOn: $clipboard).labelsHidden().accessibilityLabel(Self.clipboardLabel) }
            NeonDivider()
            // #1378: applied to an open window at once (AgentsWindow.restyle). Menu, not segmented: segmented ignores the UI scale.
            NeonRow("Window style") {
                Picker("", selection: $style) {
                    ForEach(AgentWindowStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
            }
            NeonDivider()
            NeonRow(Self.roundedLabel, subtitle: Self.roundedHint(style)) {
                Toggle("", isOn: Binding(get: { Self.roundedShown(style: style, stored: rounded) }, set: { rounded = $0 })).labelsHidden().accessibilityLabel(Self.roundedLabel).disabled(style != .borderless)
            }
            NeonDivider()
            // #2546: read at each open (AgentsWindow.followPointer), so a change applies at the next one.
            NeonRow(Self.lastScreenLabel, subtitle: Self.lastScreenHint) { Toggle("", isOn: $lastScreen).labelsHidden().accessibilityLabel(Self.lastScreenLabel) }
            NeonDivider()
            // #1379: applied to an open window at once (its model); the Go menu sets the same.
            NeonRow("Sidebar", subtitle: sidebar.hint) {
                Picker("", selection: $sidebar) {
                    ForEach(AgentSidebarMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
            }
            NeonDivider()
            // #1456: menu, not segmented (segmented ignores the UI scale); applied to the open terminal at once.
            NeonRow("Terminal colours", subtitle: Self.coloursFooter) {
                Picker("", selection: $colours) {
                    ForEach(Self.colourChoices, id: \.0) { Text($0.1).tag($0.0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
            }
            NeonDivider()
            NeonRow(Self.githubLabel, subtitle: Self.githubHint) { Toggle("", isOn: $github).labelsHidden().accessibilityLabel(Self.githubLabel) }
            NeonDivider()
            // #2055: applied to an open window at once (XrayPanels.docked)
            NeonRow(Self.dockedLabel, subtitle: Self.dockedHint) { Toggle("", isOn: $docked).labelsHidden().accessibilityLabel(Self.dockedLabel) }
            NeonDivider()
            NeonRow(Self.backendLabel, subtitle: Self.backendHint(backendPath)) {
                TextField("Bundled dch", text: $backendPath)
                    .labelsHidden().frame(width: 220).accessibilityLabel(Self.backendLabel)
                    .onSubmit { XrayPanels.shimChange { Preferences.sessionBackendPath = backendPath.trimmingCharacters(in: .whitespaces) } }   // #3298
            }
            NeonDivider()
            // #2526: read at each new session or shell (AgentNewSession.startFolder), so a change applies at once.
            NeonRow(Self.startLabel, subtitle: Self.startHint(start, fixed: fixedFolder, home: NSHomeDirectory())) {
                HStack(spacing: sz(6)) {
                    if start == .fixed {
                        Button(Self.chooseLabel) { FolderPicker.choose(message: Self.chooseMessage) { url in if let p = Self.chosen(url) { fixedFolder = p } } }
                            .accessibilityLabel("\(Self.startLabel): \(Self.chooseLabel)")
                    }
                    Picker("", selection: $start) {
                        ForEach(AgentNewSession.StartFolder.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel(Self.startLabel)
                }
            }
        }
        .onChange(of: start) { _, v in Preferences.agentWindowNewSessionStart = v }
        .onChange(of: fixedFolder) { _, v in Preferences.agentWindowNewSessionFixedFolder = v.isEmpty ? nil : v }
        .onChange(of: docked) { _, v in XrayPanels.shared.docked = v }
        .onChange(of: github) { _, v in Preferences.xrayGithubLookups = v }
        .onChange(of: clipboard) { _, v in Preferences.agentWindowClipboardWrites = v }
        .onChange(of: colours) { _, v in Preferences.agentTerminalColours = v; AgentTerminalLook.refresh(AgentTerminalLook.controller) }
        .onChange(of: style) { _, v in Preferences.agentWindowStyle = v; AgentsWindow.shared.restyle() }
        .onChange(of: rounded) { _, v in Preferences.agentWindowRoundedCorners = v; AgentsWindow.shared.restyle() }
        .onChange(of: lastScreen) { _, v in Preferences.agentWindowKeepsLastScreen = v }
        .onChange(of: sidebar) { _, v in AgentsWindow.shared.setSidebarMode(v) }
    }
}

/// #571: Agent Island › Session list: the sort and the Sessions / Sidekicks
/// tabs (prosper-ios's split). Per Mac (not in SyncedKeys); #760: the first group's pattern
/// syncs with the phone over sidekickSync instead. A change re-sorts
/// or re-splits the open island at once, with no animation.
/// #1758: the one pattern row became the session groups editor: a row per group (name, pattern, move, remove), Add group
/// up to SessionGroup.maxCount. Saved on commit (Return, focus leaving a field, a button), never per keystroke.
struct AgentIslandListSection: View {
    @State private var sort = Preferences.agentIslandSort
    @State private var tabs = Preferences.agentIslandSidekickTabs
    @State private var hideEmpty = Preferences.agentIslandHideEmptyGroups   // #2106
    /// #3364: the switch stands as off until the person sets it, and other Macs' groups show meanwhile.
    static let farGroupsText = "Groups of your other Macs show while they have some"
    static func tabsLine(on: Bool, shim: String? = DchConfigWriter.shimNote(about: DchConfigWriter.groupKeys)) -> String? {
        let far = on || EngineSettings.current.agentIslandSidekickTabsStored ? nil : farGroupsText
        let lines = [shim, far].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }
    /// The groups are in use, so their settings are open.
    static func groupsUsed(on: Bool, _ c: AgentIslandController = .shared) -> Bool {
        on || !EngineSettings.current.agentIslandSidekickTabsStored && c.groupTabsOn
    }
    @State private var editor = SessionGroupsEditor()
    @FocusState private var focus: String?
    /// #1210: dch's picker matches all three (pk_load), so the caption names them.
    static let footer = "Sessions whose name, alias or session title matches the pattern of a group, a regex ignoring case (e.g. -(qa|reviewer)$), go under that group's tab; the first group that matches takes it. No group shows every session together. The first group's pattern syncs with Prosper on iPhone."

    var body: some View {
        NeonSection("Session list",
                    footer: Self.footer) {
            NeonRow("Sort sessions") {
                // Menu, not segmented: segmented controls ignore the UI scale.
                Picker("", selection: $sort) {
                    ForEach(AgentIslandSort.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
            }
            NeonDivider()
            NeonRow("Group tabs", subtitle: Self.tabsLine(on: tabs)) { Toggle("", isOn: $tabs).labelsHidden().accessibilityLabel("Group tabs") }   // #1758: every group's tabs; key stays agentIslandSidekickTabs
            NeonDivider()
            NeonRow("Hide empty groups", subtitle: "Leave out a group with no sessions in the Agent Sessions sidebar") {   // #2106
                Toggle("", isOn: $hideEmpty).labelsHidden().accessibilityLabel("Hide empty groups").disabled(!Self.groupsUsed(on: tabs))
            }
            ForEach($editor.rows) { $g in
                NeonDivider()
                groupRow($g)
            }
            NeonDivider()
            NeonRow("Session groups", subtitle: "\(editor.rows.count) of \(SessionGroup.maxCount)") {
                Button("Add group") { editor.add() }   // an empty pattern: nothing to save yet
                    .disabled(!Self.groupsUsed(on: tabs) || !editor.canAdd)
                    .accessibilityLabel("Add group")
            }
        }
        .onChange(of: sort) { _, v in Preferences.agentIslandSort = v; AgentIslandController.shared.rowDetailsChanged() }
        .onChange(of: tabs) { _, v in Preferences.agentIslandSidekickTabs = v; AgentIslandController.shared.rowDetailsChanged() }
        .onChange(of: hideEmpty) { _, v in Preferences.agentIslandHideEmptyGroups = v; AgentIslandController.shared.rowDetailsChanged() }
        .onChange(of: focus) { old, _ in if old != nil { commit() } }   // focus left a field: its edit is done
        .onDisappear { if focus != nil { commit() } }   // closed mid-edit; a view that was only drawn writes nothing
        // #760: a phone's adopted pattern shows here; the save after it finds the list stored and stamps nothing.
        .onReceive(NotificationCenter.default.publisher(for: .sidekickPatternChangedExternally)) { _ in
            editor = SessionGroupsEditor()
        }
        // #2107: a pick from the sidebar's Colour ▸ shows on its row; the row's other edits stay.
        .onReceive(NotificationCenter.default.publisher(for: .sessionGroupColorPickedInWindow)) { _ in
            editor.adoptColors(Preferences.agentIslandSessionGroups)
        }
    }

    private func commit() { SessionGroupsEditor.save(editor) }

    /// #938: the subtitle is one fixed line (a no-break space when there is nothing to say), so the row never changes height;
    /// #1758: it carries the row's reason for not saving first.
    private func groupRow(_ g: Binding<SessionGroup>) -> some View {
        let row = g.wrappedValue, title = editor.title(row), reason = editor.reason(row)
        let i = editor.rows.firstIndex { $0.id == row.id } ?? 0
        return NeonRow(title, subtitle: reason ?? Self.hintLine(row.pattern)) {
            VStack(alignment: .trailing, spacing: sz(2)) {
                HStack(spacing: sz(4)) {
                    colourSwatch(row, title)
                    TextField("Name", text: g.name).frame(width: sz(110))
                        .focused($focus, equals: row.id + ".name").onSubmit(commit)
                        .accessibilityLabel("Name of group \(title)")
                    // #2062: empty = a manual-only group (sessions join it only by Move to group), so the placeholder says so.
                    TextField(row.isOff ? "None" : "Manual only", text: g.pattern).frame(width: sz(180))
                        .focused($focus, equals: row.id + ".pattern").onSubmit(commit)
                        .accessibilityLabel("Pattern of group \(title)")
                        .accessibilityHint(AgentIsland.sidekickHint(row.pattern).text ?? "")
                    iconButton("chevron.up", "Move group \(title) up", off: i == 0) { editor.move(row.id, by: -1); commit() }
                    iconButton("chevron.down", "Move group \(title) down", off: i == editor.rows.count - 1) { editor.move(row.id, by: 1); commit() }
                    iconButton("minus.circle", "Remove group \(title)", off: false) { editor.remove(row.id); commit() }
                }
                // The button's slot is always laid out; hidden() keeps its size and drops it from the accessibility tree.
                ViewThatFits(in: .horizontal) {
                    exactButton("Match this text exactly", g, title)
                    exactButton("Match exactly", g, title)
                }
                .hidden(!AgentIsland.sidekickCanMatchExactly(row.pattern))
                if reason == nil, let caption = AgentIsland.sidekickCaption(row.pattern, tabs: tabs, sessions: AgentIslandController.shared.store?.sessions ?? []) {
                    Text(caption)
                        .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                }
            }
            .disabled(!tabs)
        }
    }

    /// #2107: the row's colour (a pick, or its automatic one, as the sidebar draws it) and the group menu's Colour items.
    /// A pick is stored as the row's other buttons store an edit (commit), the same list save as the sidebar's pick.
    private func colourSwatch(_ row: SessionGroup, _ title: String) -> some View {
        let shown = editor.shownColors()[row.id]
        return StableMenu(Self.colourMenuID, entries: AgentWindowControls.colourItems(shown: shown, automatic: row.color == nil),
                          run: { (v: AgentSidebarVerb) in
                              guard case .groupColor(let hex) = v else { return }
                              editor.pick(row.id, hex)
                              commit()
                          }) { e, r in
            AgentSidebarMenuEntries(entries: e, run: r)
        } label: { _ in
            Circle().fill(shown.flatMap { Color(hex: $0) } ?? .clear).frame(width: sz(12), height: sz(12))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Colour of group \(title)")
        .accessibilityLabel("Colour of group \(title)")
        .accessibilityValue(SessionGroupsEditor.colourValue(shown, automatic: row.color == nil))
    }
    static let colourMenuID = "settings.sessionGroupColour"

    private func iconButton(_ symbol: String, _ label: String, off: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless).disabled(off).help(label).accessibilityLabel(label)
    }

    /// The hint slot's text: the hint, or a no-break space that keeps the line.
    static func hintLine(_ pattern: String) -> String { AgentIsland.sidekickHint(pattern).text ?? "\u{00A0}" }

    private func exactButton(_ text: String, _ g: Binding<SessionGroup>, _ title: String) -> some View {
        Button(text) { g.wrappedValue.pattern = AgentIsland.sidekickMatchExactly(g.wrappedValue.pattern); commit() }
            .controlSize(AgentIslandPane.aliasesControlSize(ThemeRuntime.scale))
            .fixedSize()
            .accessibilityLabel("Match this text exactly in group \(title)")
    }

    /// The first group's pattern as one edit, here so a test can drive it: an edit stamps, the echo of an adopt does not.
    static func patternEdited(_ v: String, now: Date = Date()) {
        Preferences.editSidekickPattern(v, now: now)
        AgentIslandController.shared.rowDetailsChanged()
    }
}

/// #1758: the groups editor's rows and rules, a value the Settings section holds and a test drives. Rows may hold what is
/// not saved (a bad name, a duplicate name, an invalid or match-everything regex); `saved` is what is stored. #2062: a row
/// with no pattern is a manual-only group and is saved.
struct SessionGroupsEditor: Equatable {
    var rows: [SessionGroup]

    init(_ rows: [SessionGroup] = Preferences.agentIslandSessionGroups) { self.rows = rows }

    var canAdd: Bool { rows.count < SessionGroup.maxCount }

    /// Appends "Group N" (the first N from count + 1 no row has) with an empty pattern and a new short random id.
    mutating func add() {
        guard canAdd else { return }
        let names = Set(rows.map { SessionGroup.nameKey($0.name) })
        var n = rows.count + 1
        while names.contains(SessionGroup.nameKey("Group \(n)")) { n += 1 }
        rows.append(SessionGroup(id: String(UUID().uuidString.prefix(8)).lowercased(), name: "Group \(n)", pattern: ""))
    }

    mutating func remove(_ id: String) { rows.removeAll { $0.id == id } }

    /// #2107: a row's colour pick (nil: Automatic), as the group menu's Colour ▸ sets it.
    mutating func pick(_ id: String, _ hex: String?) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].color = hex
    }

    /// #2107: each stored row's pick as `stored` has it (the sidebar's Colour ▸ stored it); names and patterns stay as edited.
    mutating func adoptColors(_ stored: [SessionGroup]) {
        for i in rows.indices { if let s = stored.first(where: { $0.id == rows[i].id }) { rows[i].color = s.color } }
    }

    /// #2107: each row's colour as the sidebar draws it: SessionGroup.colors over the rows with the stored automatic colours
    /// (read only; Preferences.sessionGroupColors stores them on the list's save).
    func shownColors(auto: [String: String] = Preferences.sessionGroupAutoColors) -> [String: String] {
        SessionGroup.colors(rows, auto: auto)
    }

    /// #2107: the swatch's accessibility value: the palette name (else the hex), ", Automatic" while nothing is picked.
    static func colourValue(_ hex: String?, automatic: Bool) -> String {
        let name = hex.map { h in SessionGroup.palette.first { $0.hex == h }?.name ?? h } ?? AgentWindowControls.automaticColourLabel
        return automatic && hex != nil ? "\(name), \(AgentWindowControls.automaticColourLabel)" : name
    }

    mutating func move(_ id: String, by step: Int) {
        guard let i = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(i + step) else { return }
        rows.swapAt(i, i + step)
    }

    /// What labels the row: its name, or "Group N" by place while the name is blank.
    func title(_ g: SessionGroup) -> String {
        let n = g.name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? "Group \((rows.firstIndex { $0.id == g.id } ?? rows.count) + 1)" : n
    }

    /// #2070 n5: a name dch reads as a flag is not saved (New group…'s rule); not in validName, which filters the stored
    /// list: a stored "-x" stays stored (and off in Move to group).
    private static func passable(_ name: String) -> Bool { AgentIsland.passable(name.trimmingCharacters(in: .whitespaces)) }

    private func patternReason(_ g: SessionGroup) -> String? {
        let p = g.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        // #2062 (dch #721): a manual-only group, saved; a blank Sidekicks is off, not saved, as before #2062.
        if p.isEmpty { return g.isOff ? "No pattern yet: not saved" : nil }
        // #1777 (QA n96): never store a pattern the phone's 0x2d/0x2f cannot echo.
        if g.pattern.utf8.count > DchSidekickOps.maxBytes { return "Pattern over \(DchSidekickOps.maxBytes) bytes: not saved" }
        switch AgentIsland.sidekickMatch(p) {
        case .invalid: return "Not a valid regex: not saved"
        case .matchesEmpty: return "Matches every session: not saved"
        default: return nil
        }
    }

    private func stored(_ id: String, in stored: [SessionGroup]) -> SessionGroup? {
        stored.first { $0.id == id && !$0.isOff }   // #2062: a stored manual-only group is kept as well, a blank Sidekicks is not
    }

    /// Ids of the rows that are not saved. A row that is not saved is stored under its stored name, so a duplicate is
    /// judged against that name, not the edited one (else a row normalized() drops would show no reason); each row
    /// that joins moves its own name to the stored one, so this repeats until none joins.
    private func unsavedIDs(stored st: [SessionGroup]) -> (own: Set<String>, all: Set<String>) {
        let own = Set(rows.filter { !SessionGroup.validName($0.name) || !Self.passable($0.name) || patternReason($0) != nil }.map(\.id))
        var all = own
        while true {
            let keys = rows.map { r in (r.id, all.contains(r.id) ? stored(r.id, in: st).map { SessionGroup.nameKey($0.name) } : SessionGroup.nameKey(r.name)) }
            let dup = rows.filter { r in
                guard !all.contains(r.id), let k = keys.first(where: { $0.0 == r.id })?.1 else { return false }
                return keys.contains { $0.0 != r.id && $0.1 == k }
            }
            if dup.isEmpty { return (own, all) }
            all.formUnion(dup.map(\.id))
        }
    }

    /// Why the row is not saved, nil when it is. `stored` is the list the editor saves over.
    func reason(_ g: SessionGroup, stored st: [SessionGroup] = Preferences.agentIslandSessionGroups) -> String? {
        if SessionGroup.isReserved(g.name) { return "dch uses this name for its own tab: not saved" }
        guard SessionGroup.validName(g.name) else { return "A name is 1-32 bytes, without \"=\": not saved" }
        guard Self.passable(g.name) else { return "\(AgentIsland.dashNameText): not saved" }
        let u = unsavedIDs(stored: st)
        if u.all.contains(g.id) && !u.own.contains(g.id) { return "Another group has this name: not saved" }
        return patternReason(g)
    }

    /// The list to store: each row in order, as edited when it has no reason, else as `stored` has it (same id, a
    /// pattern), else left out; so an invalid edit leaves the stored group as it was.
    func saved(stored st: [SessionGroup]) -> [SessionGroup] {
        let bad = unsavedIDs(stored: st).all
        // #2107: a row not saved still saves its colour pick (always valid) onto its stored group.
        return SessionGroup.normalized(rows.compactMap { g in
            guard bad.contains(g.id) else { return g }
            return stored(g.id, in: st).map { var s = $0; s.color = g.color; return s }
        })
    }

    /// Stores `saved` when it differs (an unchanged editor stores nothing: the migration stays lazy). The first group's
    /// pattern goes through editSidekickPattern first, so the phone's stamp moves as a pattern edit's did; the list is
    /// stored after it, so both agree, and (#1756) the groups stamp moves. Then the island regroups and syncDchConfig
    /// writes dch's lines.
    @MainActor static func save(_ editor: SessionGroupsEditor, now: Date = Date()) {
        let stored = Preferences.agentIslandSessionGroups, list = editor.saved(stored: stored)
        guard list != stored else { return }
        Preferences.editSessionGroups(list, now: now)
        AgentIslandController.shared.rowDetailsChanged()
    }
}

/// Carries AppDelegate side-effect closures into the SwiftUI Settings tree
/// without threading them through the window plumbing.
@MainActor
final class SettingsHooks {
    static let shared = SettingsHooks()
    var onAutocompleteChanged: ((Bool) -> Void)?
    var onLaunchAtLoginChanged: ((Bool) -> Void)?
    var onClipboardHistoryChanged: ((Bool) -> Void)?
    var onClipboardMaxItemsChanged: (() -> Void)?
    var onShortcutsChanged: (() -> Void)?
    /// Caps-Lock hyper key toggled: AppDelegate prompts for Accessibility and
    /// reconciles the shared key tap (which is what installs/removes the remap).
    var onHyperKeyChanged: ((Bool) -> Void)?
    /// Either Finder key-tap toggle changed (\u{2318}X/\u{2318}V move, or \u{2318}V
    /// saves an image as PNG): AppDelegate prompts for Accessibility and reconciles
    /// the shared key tap, which both features ride.
    var onFinderCutPasteChanged: ((Bool) -> Void)?
    var onCheckForUpdates: (() -> Void)?
    /// Opens the Settings window. Lets surfaces outside AppDelegate (the runner's
    /// Actions menu / `:settings`) reach it without exposing the window itself.
    var onOpenSettings: (() -> Void)?
    /// Opens the command runner pre-seeded with a prefill string (same resolution
    /// `AppDelegate.openRunner(prefill:)` gives a Command Shortcut). Lets a bound
    /// quickdir shortcut fired from `ExtensionShortcuts.fire` reach the runner
    /// without exposing AppDelegate's panel to that layer.
    var onOpenRunner: ((String) -> Void)?
    var onMenuBarIconChanged: ((Bool) -> Void)?
    var onDockIconChanged: ((Bool) -> Void)?
    var onDragSnapChanged: ((Bool) -> Void)?
    /// Fired when the user picks a different AI model. AppDelegate drives a live switch
    /// (download-if-needed + reload) via `CoreBridge.switchModel` — no restart needed.
    var onModelChanged: ((String) -> Void)?
    /// Driven by AppDelegate after a cancelled/failed switch: revert the picker to a
    /// downloaded model id, or `nil` for "None" (no model on disk → completions off).
    /// Must NOT re-trigger `onModelChanged`.
    var revertModelSelection: ((String?) -> Void)?
    /// The live extension registry, owned by AppDelegate, so the Extensions pane
    /// can list/install/manage extensions.
    var extensionRegistry: ExtensionRegistry?
}

// MARK: - Pane header

/// Big neon title shown at the top of each pane's scrolling column. Used
/// directly inside `NeonScroll { ... }`, outside any `NeonSection` — round 5's
/// per-section `.id(theme.generation)` (see `NeonSection.card`) doesn't reach
/// it, so it needs its own repaint trigger: a plain non-observing View type
/// embedded as a child does NOT get its own `body` re-evaluated just because
/// an ancestor pane observes ThemeStore and re-runs (SwiftUI skips a child
/// whose constructor params look unchanged) — #078 round 1/2 QA. This type
/// self-observes instead, which is enough on its own: `title`/`subtitle` are
/// written directly in ITS OWN body (not a caller-supplied closure embedding
/// other custom view types, the case `NeonSection.card` has to solve for), so
/// a self-observing view's own inline content re-reads fresh `Neon.*` values
/// every time its body re-runs — no `.id()` needed. #078 round 6: this type
/// used to also carry `.id(theme.generation)`, making it — since it sits
/// directly inside `NeonScroll`'s `LazyVStack` with nothing else wrapping it —
/// a bare explicit id sitting right at the lazy-container child boundary, the
/// same class of node LazyVStack uses to track each child's realized
/// geometry. Two or more such direct children sharing the identical
/// generation-only id value (e.g. this type and `ExtensionsPane`'s
/// marketplace button block, both in the same pane) is undefined behavior in
/// a lazy container and was corrupting LazyVStack's content-size estimation —
/// manual scroll showed roughly double the real content, snapping back into
/// view after scrolling fully past it (beta.11 QA). Removed; self-observation
/// alone was always sufficient here, same as `AppearanceSettingsPane`'s own
/// inline header, which never needed an id either.
struct PaneTitle: View {
    let title: String
    var accent: String? = nil
    let subtitle: String
    @ObservedObject private var theme = ThemeStore.shared
    var body: some View {
        VStack(alignment: .leading, spacing: sz(3)) {
            neonAccentedText(title, accent: accent)
                .font(Neon.font(22, weight: .bold, design: .rounded))
                .foregroundStyle(Neon.textPrimary)
            Text(subtitle)
                .font(Neon.font(12))
                .foregroundStyle(Neon.textSecondary)
        }
        .padding(.bottom, sz(2))
    }
}

// MARK: - General

private struct GeneralPane: View {
    @ObservedObject var model: SettingsModel
    // Deep-link target: writing the shared selection key switches the sidebar
    // pane (SettingsRootView binds it via @AppStorage), so the warning below can
    // jump the user straight to the Context pane's permission grants.
    @AppStorage("settingsSelectedPane", store: Preferences.defaults) private var selection = "general"
    // Autocomplete's keystroke tap is gated by Accessibility. Checked on appear
    // (granting happens out-of-process); the user fixes it on the Context pane
    // and returns. There's no first-run wizard, so this is the only nudge.
    @State private var hasAccessibility = PermissionsManager.isAccessibilityTrusted()
    /// #1808: on by default (operator ruling); Preferences.agentControlEnabled reads the same key.
    @AppStorage(Preferences.agentControlKey, store: Preferences.defaults) private var agentControl = true
    /// #3353: on by default; EngineSettings.agentChangeCards reads the same key.
    @AppStorage(Preferences.agentChangeCardsKey, store: Preferences.defaults) private var changeCards = true
    /// #2791: off by default; off closes every page and browser pane.
    @AppStorage(Preferences.agentBrowserPaneKey, store: Preferences.defaults) private var browserPane = false
    /// #3272: MacKey sets it, MacPairingSheet takes it away.
    @AppStorage(MacKey.pairAgainSetting, store: Preferences.defaults) private var pairAgain = false
    @State private var pairing = false
    /// #2079: off by default; a flip installs or removes the run-loop recorder live.
    @AppStorage(Preferences.perfDiagnosticsKey, store: Preferences.defaults) private var perfDiagnostics = false

    /// #523: the "Live status on iPhone" footnote (LiveStatusPublisher.settingsNote).
    private var liveStatusNote: String {
        LiveStatusPublisher.settingsNote(signedIn: SupporterClient.shared.isSignedIn,
                                         activated: Preferences.liveStatusActivated,
                                         islandOn: AgentIslandController.shared.extLive)
    }

    /// The Prosper Remote companion app — the only client for the Remote Terminal
    /// feature, so the settings row links straight to it.
    static let remoteAppStoreURL = URL(string: "https://apps.apple.com/app/prosper-remote/id6782528095")!

    var body: some View {
        NeonScroll {
            PaneTitle(title: "General", subtitle: "Startup, menu bar and clipboard")

            // The four rows every user touches, in one card at the very top: where
            // Prosper lives (login item, menu bar, Dock) and where its panels open.
            // Each row carries its own subtitle since the merged card can't have four
            // footers; the one shared footer covers only the placement picker, whose
            // options need more room than a subtitle gives.
            NeonSection("Essentials",
                        footer: "Panel placement decides where the command runner (⌥Space) and Clipboard History open on a multi-display setup. “Screen under the cursor” follows your pointer like Raycast and Ditto, and still reopens at the exact spot you dragged it to while you stay on that screen. “Last position” always reuses the last spot; “Main screen” always uses the display with the menu bar.") {
                NeonRow("Launch at login",
                        subtitle: "Start Prosper automatically when you log in.") {
                    Toggle("", isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }))
                        .labelsHidden()
                }
                NeonDivider()
                NeonRow("Show menu bar icon",
                        subtitle: "With the icon hidden, Prosper stays reachable via global shortcuts.") {
                    Toggle("", isOn: Binding(
                        get: { model.showMenuBarIcon },
                        set: { model.setShowMenuBarIcon($0) }))
                        .labelsHidden()
                }
                NeonDivider()
                NeonRow("Show Dock icon while a window is open",
                        subtitle: "Lets you Cmd-Tab back to Prosper. Off keeps it fully hidden from the Dock and app switcher.") {
                    Toggle("", isOn: Binding(
                        get: { model.showDockIcon },
                        set: { model.setShowDockIcon($0) }))
                        .labelsHidden()
                }
                NeonDivider()
                NeonRow("Panel placement",
                        subtitle: "Which display the runner and Clipboard History open on.") {
                    Picker("", selection: $model.runnerPlacement) {
                        ForEach(RunnerPlacement.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: sz(190))
                }
            }

            // Always-visible Accessibility grant. The Context pane has the full
            // permissions list, but it lives under the Inline Autocomplete category
            // and is hidden when that's off — so a clipboard-only user never sees it.
            // Accessibility underpins clipboard paste, autocomplete, drag-snap and
            // shortcuts, so surface it here on the always-present General pane.
            NeonSection("Permissions",
                        footer: "Accessibility lets Prosper paste from Clipboard History, run system-wide autocomplete, snap windows and fire shortcuts. Use “Open” to grant it in System Settings, then “Re-check”.") {
                PermissionStatusRow(
                    title: "Accessibility",
                    subtitle: "Paste clipboard entries, watch keystrokes, move windows, run shortcuts",
                    granted: hasAccessibility) {
                        // Prompt only nudges when NOT yet trusted (no dialog when
                        // granted); always open the pane so "Open" works either way.
                        _ = PermissionsManager.ensureAccessibilityTrust(prompt: !hasAccessibility)
                        PermissionsManager.openAccessibilitySettings()
                        hasAccessibility = PermissionsManager.isAccessibilityTrusted()
                    }
                NeonDivider()
                HStack {
                    Button("Re-check") { hasAccessibility = PermissionsManager.isAccessibilityTrusted() }
                        .buttonStyle(.neon)
                    Spacer()
                }
            }

            ClipboardSettingsSection(model: model)

            // Own group: the modifier drives BOTH runner results and clipboard rows.
            NeonSection("Quick-select") {
                NeonRow("Quick-select modifier",
                        subtitle: "Paste a clipboard row (1…0) or pick a top runner result (1…5).") {
                    Picker("", selection: $model.quickSelectModifier) {
                        ForEach(QuickSelectModifier.allCases, id: \.self) { mod in
                            Text(mod.title).tag(mod)
                        }
                    }
                    .labelsHidden()
                    .frame(width: sz(150))
                }
            }

            NeonSection("Agent control",
                        footer: "Coding agents can change Prosper's settings with the ProsperApp ctl command, and ProsperApp ctl log lists the recent changes. While cards are on, each change shows a short one, the only place with its Undo; pages a session opens in the browser pane show none. A message an agent sends you with notify and a change that fails later show a card either way. While agents may not control Prosper, every change is refused; they can still read.") {
                NeonRow("Let agents control Prosper",
                        subtitle: "Allow agents on this Mac to change Prosper's state.") {
                    Toggle("", isOn: $agentControl).labelsHidden()
                }
                NeonRow("Show a card for each change",
                        subtitle: "What agents change on this Mac, with Undo. ctl log lists it either way.") {
                    Toggle("", isOn: Binding(
                        get: { changeCards },
                        set: { changeCards = $0; ControlNotices.shared.switched(on: $0) }))
                        .labelsHidden()
                }
                NeonRow("Browser pane for Claude", subtitle: AgentWebPages.settingDetail) {
                    Toggle("", isOn: Binding(
                        get: { browserPane },
                        set: { browserPane = $0; AgentWebPages.shared.switched(on: $0) }))
                        .labelsHidden()
                }
                if WebSignIns.hasPhoneFrames { AgentSignInRows(signIns: AgentWebPages.shared.signIns, browserPane: browserPane) }   // #3255
            }

            NeonSection("Diagnostics",
                        footer: "Keeps a local log of slow moments in Prosper: how long they took and whether a key, click or scroll caused them. No text, titles or file names are recorded, and nothing leaves this Mac. Kept for 14 days, at most 20 MB.") {
                NeonRow("Record performance diagnostics",
                        subtitle: "Saved in Application Support/Prosper/perf.") {
                    Toggle("", isOn: Binding(
                        get: { perfDiagnostics },
                        set: { perfDiagnostics = $0; PerfRecorder.shared.setEnabled($0) }))
                        .labelsHidden()
                }
            }

            // Tail of the pane: the two opt-in, hardware-hungry features. Remote
            // Terminal needs a second device, Local AI needs a downloaded model and
            // the RAM to hold it — neither belongs in the first screenful.
            NeonSection("Remote Terminal",
                        footer: "Serves your terminal sessions to the Prosper Remote iPhone/iPad app over Tailscale. The port binds only to your Tailscale address — never the public internet. Requires Tailscale to be running on both devices. Live status on iPhone is separate: it sends only session names and states to your Prosper account.") {
                Toggle("Serve sessions over Tailscale", isOn: Binding(
                    get: { model.remoteTerminalEnabled },
                    set: { model.setRemoteTerminal($0) }))
                NeonDivider()
                Toggle("Isolate sessions", isOn: Binding(
                    get: { model.isolateRemoteSessions },
                    set: { model.setIsolateRemoteSessions($0) }))
                    .disabled(!model.remoteTerminalEnabled)
                NeonDivider()
                ClipboardSyncToggle(model: model)
                NeonDivider()
                RunCommandsToggle(model: model)
                NeonDivider()
                RemoteTerminalStatusRows(model: model)
                NeonDivider()
                NeonRow("Pair iPhone", subtitle: MacPairingText.row(pairAgain: pairAgain)) {
                    Button("Show Code\u{2026}") { pairing = true }
                        .buttonStyle(.neon)
                }
                .sheet(isPresented: $pairing) { MacPairingSheet(enabled: model.remoteTerminalEnabled) }
                NeonDivider()
                NeonRow("Live status on iPhone", subtitle: liveStatusNote) {
                    Toggle("", isOn: Binding(
                        get: { SupporterClient.shared.isSignedIn && model.liveStatusEnabled },
                        set: { model.setLiveStatus($0) }))
                        .labelsHidden()
                }
                .disabled(!SupporterClient.shared.isSignedIn)
                NeonDivider()
                NeonRow("Prosper Remote",
                        subtitle: "There's nothing to connect with on the Mac — the sessions are served to the free Prosper Remote app on your iPhone or iPad.") {
                    Button("Get the app") {
                        NSWorkspace.shared.open(Self.remoteAppStoreURL)
                    }
                    .buttonStyle(.neon)
                }
            }

            // One card for both local-model features: same engine, same download,
            // same RAM cost — and each switch hides its whole settings category.
            NeonSection("Local AI",
                        footer: "Both run entirely on this Mac against a local model — nothing is sent to a server. Turning one off hides its whole settings category in the sidebar; the switch stays here, so it's always re-enableable.") {
                NeonRow("Inline autocomplete",
                        subtitle: "System-wide ghost-text completions as you type in any app.") {
                    Toggle("", isOn: Binding(
                        get: { model.autocompleteEnabled },
                        set: { model.setAutocomplete($0) }))
                        .labelsHidden()
                }
                if model.autocompleteEnabled && !hasAccessibility {
                    NeonDivider()
                    PermissionWarningRow(
                        title: "Accessibility permission needed",
                        message: "Completions can't appear until you grant it. Open Context to fix.") {
                            selection = "context"
                        }
                }
                NeonDivider()
                NeonRow("Coding agent",
                        subtitle: "The chat agent and its menu-bar entry, MCP servers, plugins and personas.") {
                    Toggle("", isOn: $model.agentEnabled).labelsHidden()
                }
            }
        }
        .onAppear { hasAccessibility = PermissionsManager.isAccessibilityTrusted() }
    }
}

/// The General pane's Clipboard section. #210: leads with a line when macOS is set to keep Prosper
/// from reading what other apps copy; `readAccess` is the seam tests replace.
struct ClipboardSettingsSection: View {
    @ObservedObject var model: SettingsModel
    var readAccess: () -> ClipboardAccess = Pasteboard.access
    /// #1292: the center the return-to-Prosper notification is read from; tests pass a private one.
    var activationCenter: NotificationCenter = .default
    @State private var access = ClipboardAccess.unknown

    var body: some View {
        NeonSection("Clipboard",
                    footer: "History is encrypted at rest. Pinned items are always kept and don't count toward the limit.") {
            ClipboardAccessNote(access: access)
            Toggle("Enable clipboard history", isOn: Binding(
                get: { model.clipboardHistoryEnabled },
                set: { model.setClipboardHistory($0) }))
            NeonDivider()
            NeonRow("History size",
                    subtitle: "Most recent entries kept (\(Preferences.clipboardHistoryMaxRange.lowerBound)–\(Preferences.clipboardHistoryMaxRange.upperBound)).") {
                HStack(spacing: sz(10)) {
                    Text("\(model.clipboardHistoryMaxItems)")
                        .font(Neon.font(13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Neon.textPrimary)
                        .frame(minWidth: sz(44), alignment: .trailing)
                    Stepper("", value: $model.clipboardHistoryMaxItems,
                            in: Preferences.clipboardHistoryMaxRange, step: 50)
                        .labelsHidden()
                }
            }
            .disabled(!model.clipboardHistoryEnabled)
            NeonDivider()
            Toggle("Use clipboard text as completion context",
                   isOn: $model.useClipboardContext)
        }
        // No change notification exists for the setting (#210): re-read on appear and on every return to Prosper.
        .onAppear { access = readAccess() }
        .onReceive(activationCenter.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            access = readAccess()
        }
    }
}

/// #210: nothing for allowed / never asked / unknown, so the section keeps its layout.
private struct ClipboardAccessNote: View {
    let access: ClipboardAccess

    var body: some View {
        if let note = access.settingsNote {
            if access.warns {
                PermissionWarningRow(title: "macOS blocks clipboard reading", message: note) {
                    ClipboardAccess.openSettings()
                }
            } else {
                Button(action: { ClipboardAccess.openSettings() }) {
                    Text(note)
                        .font(Neon.font(12))
                        .foregroundStyle(Neon.textSecondary)
                }
                .buttonStyle(.plain)
            }
            NeonDivider()
        }
    }
}

/// #617: Remote Terminal's "Sync clipboard history with iPhone". Off by default; the
/// phone's clipboard ops run only while it and clipboard history are both on
/// (Preferences.clipboardSyncActive). Disabled while Remote Terminal or history is off.
struct ClipboardSyncToggle: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Toggle("Sync clipboard history with iPhone", isOn: Binding(
            get: { model.clipboardSyncWithPhone },
            set: { model.setClipboardSyncWithPhone($0) }))
            .disabled(!model.remoteTerminalEnabled || !model.clipboardHistoryEnabled)
    }
}

/// #619: Remote Terminal's "Run commands from iPhone". Off by default; the phone runs its
/// short allowlist of palette commands (DchCommandOps) only while it is on. Disabled while
/// Remote Terminal is off.
struct RunCommandsToggle: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Toggle("Run commands from iPhone", isOn: Binding(
            get: { model.runCommandsFromPhone },
            set: { model.setRunCommandsFromPhone($0) }))
            .disabled(!model.remoteTerminalEnabled)
    }
}

/// #777: why the phone can't get in: the listener not up (QA #633 INFO 2, e.g. dch serve holds
/// the port) and the owner check's last refusal (DchOwnerCheck.status); then the one relaxation,
/// let a device in while Tailscale isn't answering. Off by default.
struct RemoteTerminalStatusRows: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var check = DchOwnerCheck.shared
    @ObservedObject var server = DchSessionServer.shared

    var body: some View {
        if model.remoteTerminalEnabled {
            // #3272: the TLS listener's line, only when something is wrong.
            let pairing = MacPairingText.status(server.tlsState, plain: server.bindStatus)
            ForEach([server.bindStatus, pairing, check.status].compactMap { $0 }, id: \.self) { status in
                HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Neon.magenta)
                    Text(status)
                        .font(Neon.font(12))
                        .foregroundStyle(Neon.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                NeonDivider()
            }
        }
        NeonRow("Allow when Tailscale isn't answering",
                subtitle: "Only your own Tailscale devices may connect. While Tailscale on this Mac isn't answering, no device can be checked, so all are refused. With this on, any device that can reach this Mac over Tailscale gets in during that time, other people's and tagged devices included.") {
            Toggle("", isOn: Binding(
                get: { model.allowWhenTailscaleDown },
                set: { model.setAllowWhenTailscaleDown($0) }))
                .labelsHidden()
        }
        .disabled(!model.remoteTerminalEnabled)
    }
}

/// A tappable warning row: amber triangle + message, chevron affordance. Used in
/// General to flag a missing permission and deep-link to the pane that fixes it.
private struct PermissionWarningRow: View {
    let title: String
    let message: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: sz(10)) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Neon.magenta)
                VStack(alignment: .leading, spacing: sz(2)) {
                    Text(title)
                        .font(Neon.font(13, weight: .semibold))
                        .foregroundStyle(Neon.textPrimary)
                    Text(message)
                        .font(Neon.font(12))
                        .foregroundStyle(Neon.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(Neon.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - AI Model (shared)

/// The AI Model picker, selecting the local `coreModel` used by BOTH inline
/// completions and the Translate extension. Writing `model.coreModel` drives the live
/// model switch (download-if-needed + reload) via `onModelChanged`. Reused in the
/// Completions pane and prepended to the Translate settings pane, so the model stays
/// changeable even when inline autocomplete is off (and its tab hidden).
struct AIModelSection: View {
    @ObservedObject var model: SettingsModel

    /// Picker-offered models, same order as `Preferences.selectableModelIds`. Each label
    /// ends in the RAM tier the gate compares (#435), derived from the size table.
    static let models: [(String, String)] = [
        (Preferences.qatE2B4Id, "Gemma 4 E2B (QAT 4-bit, ~4.3 GB) — fastest, lightest"),
        (Preferences.qatE2B6Id, "Gemma 4 E2B (QAT 6-bit, ~5.1 GB) — sharper E2B, more RAM"),
        (Preferences.qatE2B8Id, "Gemma 4 E2B (QAT 8-bit, ~5.9 GB) — sharpest E2B, most RAM"),
        (Preferences.qatE4B4Id, "Gemma 4 E4B (QAT 4-bit, ~6.8 GB) — larger base, smarter"),
        (Preferences.qatE4B6Id, "Gemma 4 E4B (QAT 6-bit, ~7.8 GB) — larger base, sharper"),
        (Preferences.qatE4B8Id, "Gemma 4 E4B (QAT 8-bit, ~8.9 GB) — recommended"),
        (Preferences.qat12B4Id, "Gemma 4 12B (QAT 4-bit, ~11.0 GB) — dense 12B, slower"),
        (Preferences.qat12B6Id, "Gemma 4 12B (QAT 6-bit, ~11.9 GB) — sharper 12B"),
        (Preferences.qat12B8Id, "Gemma 4 12B (QAT 8-bit, ~12.7 GB) — sharpest 12B"),
        (Preferences.qat26B4Id, "Gemma 4 26B-A4B MoE (QAT 4-bit, ~15.6 GB) — 4B active"),
        (Preferences.qat26B6Id, "Gemma 4 26B-A4B MoE (QAT 6-bit, ~21.8 GB) — 4B active"),
        (Preferences.qat26B8Id, "Gemma 4 26B-A4B MoE (QAT 8-bit, ~28 GB) — smartest"),
    ].map { row in
        let gb = Preferences.selectableModels.first { $0.id == row.0 }?.gb ?? 0
        return (row.0, "\(row.1), \(Preferences.ramTierGB(sizeGB: gb)) GB+ RAM")
    }

    /// Prepends a "None" row whenever no model is selected (e.g. after cancelling the
    /// first download) so the empty `coreModel` tag has a match — without it SwiftUI
    /// shows a blank selection.
    private var modelOptions: [(String, String)] {
        guard model.coreModel.isEmpty else { return Self.models }
        return [("", "None — no model downloaded (inline completions off)")] + Self.models
    }

    /// GGUF picker state (llama engine). Mirrors `LlamaInlineEngine.selectedModelId`;
    /// selecting an un-downloaded model kicks off its download in place.
    @State private var ggufSelection = LlamaInlineEngine.selectedModelId
    @State private var ggufStatus: String?

    var body: some View {
        if LlamaInlineEngine.isEnabled {
            NeonSection("AI Model", footer: "Inline autocomplete and the Translate extension share this GGUF (llama.cpp engine). Switching downloads the model if needed, then swaps it — no restart required.") {
                Picker("Model", selection: $ggufSelection) {
                    ForEach(LlamaInlineEngine.catalog) { m in
                        Text("\(m.label), \(m.sizeLabel) — \(m.detail)").tag(m.id)
                    }
                }
                .onChange(of: ggufSelection) { switchGGUF(ggufSelection) }
                if let s = ggufStatus {
                    NeonDivider()
                    Text(s).font(Neon.font(.caption)).foregroundStyle(Neon.blue)
                }
                NeonDivider()
                HStack {
                    Spacer()
                    Button("Reveal Model Files in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([LlamaInlineEngine.modelFileURL])
                    }.buttonStyle(.neon)
                }
            }
        } else {
            NeonSection("AI Model", footer: "Switching downloads the model if needed, then reloads it — no restart required.") {
                Picker("Model", selection: $model.coreModel) {
                    ForEach(modelOptions, id: \.0) {
                        Text(ModelFiles.pickerLabel(for: $0.0, base: CustomModelStore.label(for: $0.0, fallback: $0.1))).tag($0.0)
                            .disabled(!Preferences.modelFits($0.0))
                    }
                }
                NeonDivider()
                HStack {
                    Spacer()
                    Button("Reveal Model Files in Finder") { ModelFiles.reveal() }
                        .buttonStyle(.neon)
                }
            }
        }
    }

    private func switchGGUF(_ id: String) {
        LlamaInlineEngine.selectModel(id)
        guard let m = LlamaInlineEngine.catalog.first(where: { $0.id == id }),
              !LlamaInlineEngine.isDownloaded(m) else { ggufStatus = nil; return }
        ggufStatus = "Starting download…"
        Task {
            do {
                try await LlamaInlineEngine.downloadModel(m) { _, status in
                    Task { @MainActor in ggufStatus = status }
                }
                await MainActor.run { ggufStatus = nil }
            } catch {
                await MainActor.run {
                    ggufStatus = "Download failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Completions

private struct CompletionsPane: View {
    @ObservedObject var model: SettingsModel

    /// Fixed (non-rebindable) keys active while a suggestion is on screen. Lives
    /// here, beside the rest of the completion settings, rather than in Shortcuts.
    static let fixedKeys: [(String, String)] = [
        ("Accept full completion", "\u{2192}"),
        ("Accept single word", "Tab \u{00B7} \u{2325}\u{2192}"),
        ("Dismiss suggestion", "Esc"),
    ]

    var body: some View {
        NeonScroll {
            PaneTitle(title: "Completions", subtitle: "Activation, model, length, behavior and AI instructions")

            NeonSection("Activation") {
                Toggle("Enable completions by default (off ⇒ per-app opt-in)",
                       isOn: $model.completionsEnabledByDefault)
                    .disabled(!model.autocompleteEnabled)
                NeonDivider()
                Toggle("Show accessory button near the active text field",
                       isOn: $model.showAccessoryButton)
                    .disabled(!model.autocompleteEnabled)
                NeonDivider()
                Toggle("Hide ghost text and accessory button on mouse click",
                       isOn: $model.dismissOverlaysOnClick)
                    .disabled(!model.autocompleteEnabled)
            }

            AIModelSection(model: model)

            NeonSection("Length") {
                VStack(alignment: .leading, spacing: sz(8)) {
                    Text("Maximum completion length").foregroundStyle(Neon.textPrimary)
                    Picker("", selection: $model.completionLength) {
                        ForEach(CompletionLength.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            NeonSection("Keys (while a suggestion is shown)") {
                ForEach(Array(CompletionsPane.fixedKeys.enumerated()), id: \.element.0) { idx, row in
                    if idx > 0 { NeonDivider() }
                    HStack {
                        Text(row.0).foregroundStyle(Neon.textPrimary)
                        Spacer()
                        Text(row.1).font(Neon.font(.body, design: .monospaced))
                            .foregroundStyle(Neon.blue)
                    }
                }
            }

            NeonSection("Behavior") {
                Toggle("Mid-line completions (suggest with text after the caret)",
                       isOn: $model.midlineCompletionsEnabled)
                NeonDivider()
                Toggle("Emoji suggestions (:name inline + in the command runner)",
                       isOn: $model.emojiSuggestionsEnabled)
                NeonDivider()
                Toggle("Don't complete when a typo is suspected",
                       isOn: $model.suppressOnTypo)
                NeonDivider()
                Toggle("Show suggested fixes (strike typo, propose correction)",
                       isOn: $model.showSuggestedFixes)
                NeonDivider()
                Toggle("Add a space after accepting the last word (Tab)",
                       isOn: $model.trailingSpaceAfterWordAccept)
            }

            NeonSection("Emoji") {
                Picker("Preferred skin tone", selection: $model.emojiSkinTone) {
                    ForEach(EmojiSkinTone.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                NeonDivider()
                Picker("Preferred gender", selection: $model.emojiGender) {
                    ForEach(EmojiGender.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }

            NeonSection("About You",
                        footer: "Optional. Woven into the completion system prompt so suggestions sound like you. Leave blank to skip.") {
                TextField("Your name (e.g. Vince)", text: $model.userName)
                    .textFieldStyle(.roundedBorder)
                NeonDivider()
                TextField("Languages you write in (e.g. English, Bulgarian)", text: $model.userLanguages)
                    .textFieldStyle(.roundedBorder)
                NeonDivider()
                TextField("Preferred voice (e.g. friendly, professional, concise)", text: $model.voiceStyle)
                    .textFieldStyle(.roundedBorder)
            }

            NeonSection("Custom AI Instructions",
                        footer: "Appended to the completion system prompt (tone, languages, style).") {
                NeonTextEditor(text: $model.customInstructions, minHeight: sz(140))
                HStack {
                    Spacer()
                    Button("Reset to Default") { model.resetCustomInstructions() }
                        .buttonStyle(.neon)
                }
            }

            // Translation source/target languages moved to the Translate system
            // extension's own Options (Settings → Extensions → Translate).
        }
    }
}

// MARK: - Context

/// ContextPane's TCC state, outside the private view so a test can drive the #236
/// wiring (QA #64). `last` is a lazy static: ONE synchronous preflight per process,
/// on first open; its generation is static too, so a closed pane's refresh cannot
/// publish last.
@MainActor
enum ContextTCC {
    /// Test seam: the two synchronous preflights. No production caller writes it.
    nonisolated(unsafe) static var probe: @Sendable () -> (screen: Bool, ax: Bool) = {
        (VisionContext.hasScreenRecordingPermission(), PermissionsManager.isAccessibilityTrusted())
    }
    static var last = GenerationCache(probe())

    /// Begins a refresh, probes off-main, then on the main actor stores the result and
    /// calls `apply` only if no newer refresh began meanwhile.
    @discardableResult
    static func refresh(apply: @escaping @MainActor @Sendable (_ screen: Bool, _ ax: Bool) -> Void) -> Task<Void, Never> {
        let gen = last.begin()
        let probe = Self.probe
        return Task.detached(priority: .userInitiated) {
            let (s, a) = probe()
            await MainActor.run {
                guard last.publish((s, a), from: gen) else { return }
                apply(s, a)
            }
        }
    }
}

private struct ContextPane: View {
    @ObservedObject var model: SettingsModel
    // Seeded from the last check (not a fresh TCC call per view init, #196);
    // onAppear's refreshPermissions() replaces them off-main. `ContextTCC.last` is
    // seeded on first open, so the first render already shows the true grant state
    // (no not-granted → granted flip).
    @State private var hasScreenPermission = ContextTCC.last.value.screen
    @State private var hasAccessibility = ContextTCC.last.value.ax
    @State private var hasNotifications = false

    /// Re-reads every privacy grant. The synchronous TCC preflights run on a detached
    /// task (#196) and publish on the main actor unless a newer refresh started; the
    /// notification authorization is fetched async and applied on the main actor.
    private func refreshPermissions() {
        let screen = $hasScreenPermission, ax = $hasAccessibility
        ContextTCC.refresh { s, a in
            screen.wrappedValue = s
            ax.wrappedValue = a
        }
        Task { @MainActor in hasNotifications = await PermissionsManager.notificationStatus() }
    }

    var body: some View {
        NeonScroll {
            PaneTitle(title: "Context", subtitle: "What Prosper sees to sharpen suggestions")

            NeonSection("Screenshots",
                        footer: "Captures a small region around the cursor and feeds it to the local model. OCR recognizes nearby text on-device (Neural Engine) — useful in Slack, Notion and other apps that hide their text from accessibility. Requires Screen Recording permission. Nothing leaves your machine.") {
                Toggle("Use screenshots for context (multimodal)",
                       isOn: $model.useScreenshotContext)
                NeonDivider()
                Toggle("Read on-screen text for context (OCR)",
                       isOn: $model.useOCRContext)
                NeonDivider()
                Toggle("Use screenshots to improve suggestion appearance",
                       isOn: $model.improveAppearanceFromScreenshot)
            }

            NeonSection("Permissions",
                        footer: "macOS privacy grants Prosper needs. Accessibility powers system-wide autocomplete (watching keystrokes and inserting completions); Screen Recording enables screenshot/OCR context; Notifications surface update and status messages. Use “Open” to grant in System Settings, then “Re-check”.") {
                PermissionStatusRow(
                    title: "Accessibility",
                    subtitle: "Watch keystrokes, read focused text fields, and insert completions",
                    granted: hasAccessibility) {
                        // Prompt only nudges when NOT yet trusted (no dialog when
                        // granted); always open the pane so "Open" works either way.
                        _ = PermissionsManager.ensureAccessibilityTrust(prompt: !hasAccessibility)
                        PermissionsManager.openAccessibilitySettings()
                        refreshPermissions()
                    }
                // Recovery for the ad-hoc-signing "toggle on, still not trusted"
                // trap: a rebuild's new code signature no longer matches the old
                // grant. One-step reset + re-request binds a fresh grant to the
                // current binary. (Formerly lived in the now-removed onboarding.)
                if !hasAccessibility {
                    NeonDivider()
                    NeonRow("Enabled in System Settings but still not trusted?",
                            subtitle: "An ad-hoc-signed rebuild changes the app's signature, so macOS's old grant stops matching. Reset and re-add in one step.") {
                        Button("Reset & re-add") {
                            // Off-main: tccutil reset spawns a subprocess and blocks
                            // on waitUntilExit — would freeze the Settings window.
                            Task {
                                await Task.detached(priority: .userInitiated) {
                                    PermissionsManager.resetPrivacyGrant(service: "Accessibility")
                                    // AppleEvents is keyed to the same signature and goes
                                    // stale in exactly the same way, so a rebuild breaks
                                    // the Finder move too — and unlike Accessibility there
                                    // is no toggle to notice it with. Reset both.
                                    PermissionsManager.resetPrivacyGrant(service: "AppleEvents")
                                }.value
                                PermissionsManager.ensureAccessibilityTrust(prompt: true)
                                PermissionsManager.openAccessibilitySettings()
                                refreshPermissions()
                            }
                        }.buttonStyle(.neon)
                    }
                }
                NeonDivider()
                PermissionStatusRow(
                    title: "Screen Recording",
                    subtitle: "Capture on-screen text for screenshot / OCR context",
                    granted: hasScreenPermission) {
                        // Request only nudges when NOT yet granted; always open the
                        // pane so "Open" works even once the grant is in place.
                        if !hasScreenPermission { _ = VisionContext.requestScreenRecordingPermission() }
                        PermissionsManager.openScreenRecordingSettings()
                        refreshPermissions()
                    }
                NeonDivider()
                PermissionStatusRow(
                    title: "Notifications",
                    subtitle: "Show update and status alerts",
                    granted: hasNotifications) {
                        PermissionsManager.openNotificationSettings()
                    }
                NeonDivider()
                HStack {
                    Button("Re-check") { refreshPermissions() }.buttonStyle(.neon)
                    Spacer()
                }
            }

            NeonSection("Clipboard") {
                Toggle("Use clipboard text as completion context",
                       isOn: $model.useClipboardContext)
            }
        }
        .onAppear { refreshPermissions() }
    }
}

/// A permission row in the Context pane: a name + optional subtitle on the left,
/// a granted/not-granted status pill and an "Open" action on the right. Mirrors
/// the Screen Recording status styling used across Settings.
private struct PermissionStatusRow: View {
    let title: String
    var subtitle: String?
    let granted: Bool
    let action: () -> Void

    var body: some View {
        NeonRow(title, subtitle: subtitle) {
            HStack(spacing: sz(10)) {
                Label(granted ? "Granted" : "Not granted",
                      systemImage: granted ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(Neon.font(12, weight: .semibold))
                    .foregroundStyle(granted ? Neon.blue : Neon.magenta)
                Button("Open") { action() }.buttonStyle(.neon)
            }
        }
    }
}

// MARK: - Apps

private struct AppsPane: View {
    @ObservedObject var model: SettingsModel
    @State private var newDisabled = ""
    @State private var newDisableTab = ""
    @State private var newEnabled = ""
    @State private var newDomain = ""
    @State private var newCompat = ""
    @State private var perAppBundle = ""
    @State private var perAppText = ""
    @State private var bundleCounts: [(bundleId: String, count: Int)] = []

    var body: some View {
        NeonScroll {
            PaneTitle(title: "Apps", subtitle: "Per-app and per-domain completion control")

            NeonSection("Disabled apps (no completions)") {
                bundleList(model.disabledBundleIds, remove: model.removeDisabled)
                addRow(text: $newDisabled, placeholder: "com.example.app") {
                    model.addDisabled(newDisabled.trimmingCharacters(in: .whitespaces)); newDisabled = ""
                }
            }

            NeonSection("Disabled browser domains (no completions)",
                        footer: "Matches the host and its subdomains in supported browsers.") {
                bundleList(model.disabledDomains, remove: model.removeDisabledDomain)
                addRow(text: $newDomain, placeholder: "bank.com") {
                    model.addDisabledDomain(newDomain.trimmingCharacters(in: .whitespaces)); newDomain = ""
                }
            }

            if !model.completionsEnabledByDefault {
                NeonSection("Enabled apps (opt-in mode)") {
                    bundleList(model.enabledBundleIds, remove: model.removeEnabled)
                    addRow(text: $newEnabled, placeholder: "com.example.app") {
                        model.addEnabled(newEnabled.trimmingCharacters(in: .whitespaces)); newEnabled = ""
                    }
                }
            }

            NeonSection("Disable Tab key (→ still accepts)") {
                bundleList(model.disableTabBundleIds, remove: model.removeDisableTab)
                addRow(text: $newDisableTab, placeholder: "com.example.ide") {
                    model.addDisableTab(newDisableTab.trimmingCharacters(in: .whitespaces)); newDisableTab = ""
                }
            }

            NeonSection("Improve compatibility (paste insertion)",
                        footer: "Inserts accepted completions via clipboard paste for apps that mishandle synthesized typing.") {
                bundleList(model.improveCompatBundleIds, remove: model.removeCompat)
                addRow(text: $newCompat, placeholder: "com.example.app") {
                    model.addCompat(newCompat.trimmingCharacters(in: .whitespaces)); newCompat = ""
                }
            }

            NeonSection("Per-app custom instructions",
                        footer: "Supplements the global instructions for the given app only.") {
                TextField("Bundle id", text: $perAppBundle)
                    .textFieldStyle(.roundedBorder)
                NeonTextEditor(text: $perAppText, minHeight: sz(80))
                HStack {
                    Button("Load") {
                        perAppText = model.perAppInstruction(perAppBundle.trimmingCharacters(in: .whitespaces))
                    }.buttonStyle(.neon)
                    Button("Save") {
                        model.setPerAppInstruction(perAppText, for: perAppBundle.trimmingCharacters(in: .whitespaces))
                    }
                    .buttonStyle(.neon)
                    .disabled(perAppBundle.trimmingCharacters(in: .whitespaces).isEmpty)
                    Spacer()
                }
            }

            NeonSection("Collected inputs per app") {
                if bundleCounts.isEmpty {
                    Text("No per-app history yet (enable Typing History to collect).")
                        .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                } else {
                    ForEach(Array(bundleCounts.enumerated()), id: \.element.bundleId) { idx, row in
                        if idx > 0 { NeonDivider() }
                        HStack {
                            Text(row.bundleId).font(Neon.font(.body, design: .monospaced))
                                .foregroundStyle(Neon.textPrimary)
                            Spacer()
                            Text("\(row.count)")
                                .font(Neon.font(.body, design: .monospaced))
                                .foregroundStyle(Neon.blue)
                        }
                    }
                }
                NeonDivider()
                HStack {
                    Spacer()
                    Button("Refresh counts") { loadCounts() }.buttonStyle(.neon)
                }
            }
        }
        .onAppear(perform: loadCounts)
    }

    private func loadCounts() {
        Task {
            let counts = await TypingHistoryStore.shared.countsByBundle()
            await MainActor.run { bundleCounts = counts }
        }
    }

    @ViewBuilder
    private func addRow(text: Binding<String>, placeholder: String, add: @escaping () -> Void) -> some View {
        HStack {
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
            Button("Add", action: add)
                .buttonStyle(.neon)
                .disabled(text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
}

/// Bundle-id list with a remove button per row, shared by every per-app opt-in /
/// opt-out section (completions, Tab, compatibility, and the mouse module's
/// exceptions footer). File-scope rather than a method so panes in other files
/// render the same list instead of re-typing it.
@MainActor @ViewBuilder
func bundleList(_ ids: [String], remove: @MainActor @escaping (String) -> Void) -> some View {
    if ids.isEmpty {
        Text("None").foregroundStyle(Neon.textSecondary).font(Neon.font(.caption))
    } else {
        ForEach(Array(ids.enumerated()), id: \.element) { idx, id in
            if idx > 0 { NeonDivider() }
            HStack {
                Text(id).font(Neon.font(.body, design: .monospaced))
                    .foregroundStyle(Neon.textPrimary)
                Spacer()
                Button(role: .destructive) { remove(id) } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(Neon.magenta)
                }.buttonStyle(.borderless)
            }
        }
    }
}

// MARK: - Statistics

private struct StatisticsPane: View {
    // #078 round 5 gave this pane its own `@ObservedObject`/`.id()` to repaint
    // the tile grid below (it sits directly inside NeonScroll, outside any
    // NeonSection). Round 6 moved that observation onto `NeonStatTile` itself
    // instead (see its comment) — the grid needed no explicit id, and this
    // pane doesn't touch ThemeStore for anything else, so the property is
    // gone too.
    @State private var total = CompletionStats.totalCompletions
    @State private var words = CompletionStats.totalWords
    @State private var chars = CompletionStats.totalChars
    @State private var today = CompletionStats.todayCount
    @State private var average = CompletionStats.dailyAverage

    @State private var metric: CompletionStats.Metric = .completions
    @State private var rangeDays = 30
    @State private var series: [CompletionStats.DayPoint] = []

    /// `series` re-keyed to real `Date`s so the chart's x-axis can format clean,
    /// evenly spaced day labels instead of cramming every raw `yyyy-MM-dd` string
    /// (the old axis overlapped them into an unreadable smear).
    private var points: [(date: Date, value: Int)] {
        let fmt = DateFormatter()
        fmt.calendar = Calendar.current
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return series.compactMap { p in
            fmt.date(from: p.day).map { (date: $0, value: p.value) }
        }
    }

    var body: some View {
        NeonScroll {
            PaneTitle(title: "Statistics", subtitle: "Local usage — stored on-device, never transmitted")

            // Headline metric tiles (Raycast-style dashboard).
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: sz(14)), count: 3), spacing: sz(14)) {
                NeonStatTile(value: "\(today)", label: "Today", icon: "bolt.fill")
                NeonStatTile(value: "\(total)", label: "Completions", icon: "checkmark.circle.fill")
                NeonStatTile(value: String(format: "%.1f", average), label: "Daily avg", icon: "chart.line.uptrend.xyaxis")
                NeonStatTile(value: "\(words)", label: "Words", icon: "text.word.spacing")
                NeonStatTile(value: "\(chars)", label: "Characters", icon: "character")
                NeonStatTile(value: rangeLabel, label: "Range", icon: "calendar")
            }

            NeonSection("Activity") {
                ActivityControls(metric: $metric, rangeDays: $rangeDays)
                chart
            }

            NeonSection(footer: "Counts are stored locally and never transmitted.") {
                HStack {
                    Button("Refresh") { refresh() }.buttonStyle(.neon)
                    Spacer()
                    Button(role: .destructive) { CompletionStats.reset(); refresh() } label: {
                        Text("Reset Statistics")
                    }.buttonStyle(.neonDestructive)
                }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: metric) { _, _ in reloadSeries() }
        .onChange(of: rangeDays) { _, _ in reloadSeries() }
    }

    private var rangeLabel: String { "\(rangeDays)d" }

    @ViewBuilder
    private var chart: some View {
        if points.allSatisfy({ $0.value == 0 }) {
            VStack(spacing: sz(6)) {
                Image(systemName: "chart.bar.xaxis")
                    .font(Neon.font(26)).foregroundStyle(Neon.textSecondary.opacity(0.5))
                Text("No activity in this range yet.")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: sz(180))
        } else {
            Chart(points, id: \.date) { point in
                BarMark(
                    x: .value("Day", point.date, unit: .day),
                    y: .value(metric.title, point.value),
                    width: .ratio(0.62)
                )
                .foregroundStyle(Neon.barFill)
            }
            .chartXAxis {
                AxisMarks(preset: .aligned, values: .automatic(desiredCount: 5)) { _ in
                    AxisGridLine().foregroundStyle(Neon.stroke)
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                        .foregroundStyle(Neon.textSecondary)
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(Neon.stroke)
                    AxisValueLabel().foregroundStyle(Neon.textSecondary)
                }
            }
            .frame(height: sz(200))
        }
    }

    private func refresh() {
        total = CompletionStats.totalCompletions
        words = CompletionStats.totalWords
        chars = CompletionStats.totalChars
        today = CompletionStats.todayCount
        average = CompletionStats.dailyAverage
        reloadSeries()
    }

    private func reloadSeries() {
        series = CompletionStats.series(metric: metric, days: rangeDays)
    }
}

/// Metric and range pickers of the Statistics Activity card. Side by side when
/// they fit; stacked at the 85% minimum window, where the row is narrower than
/// both natural widths (#428).
struct ActivityControls: View {
    @Binding var metric: CompletionStats.Metric
    @Binding var rangeDays: Int

    private let ranges = [(7, "7d"), (30, "30d"), (90, "90d")]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: sz(16)) { metricPicker; rangePicker }
            VStack(alignment: .leading, spacing: sz(8)) { metricPicker; rangePicker }
        }
    }

    private var metricPicker: some View {
        Picker("", selection: $metric) {
            ForEach(CompletionStats.Metric.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden()
        .fixedSize()
    }

    private var rangePicker: some View {
        Picker("", selection: $rangeDays) {
            ForEach(ranges, id: \.0) { Text($0.1).tag($0.0) }
        }
        .pickerStyle(.segmented).labelsHidden()
        .fixedSize()
    }
}

// MARK: - Personalization

private struct PersonalizationPane: View {
    @ObservedObject var model: SettingsModel
    @State private var entryCount = 0

    var body: some View {
        NeonScroll {
            PaneTitle(title: "Personalization", subtitle: "Learn from your writing — fully on-device")

            NeonSection("Typing History",
                        footer: "Stored locally (encrypted at rest), never transmitted. Only accepted completions are recorded — never raw keystrokes.") {
                Toggle("Collect accepted completions for personalization",
                       isOn: $model.collectTypingHistory)
            }

            NeonSection("Word-choice personalization",
                        footer: "Biases completions toward words you write often.") {
                HStack {
                    Text("Off").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    Slider(value: $model.personalizeWordChoice, in: 0...1)
                    Text("Max").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                }
                .disabled(!model.collectTypingHistory)
            }

            NeonSection("Existing data") {
                NeonRow("Stored entries") {
                    Text("\(entryCount)")
                        .font(Neon.font(.body, design: .monospaced))
                        .foregroundStyle(Neon.blue)
                }
                NeonDivider()
                HStack {
                    Button("Refresh") { loadCount() }.buttonStyle(.neon)
                    Spacer()
                    Button(role: .destructive) {
                        Task {
                            await TypingHistoryStore.shared.deleteAll()
                            loadCount()
                        }
                    } label: { Text("Delete All History") }
                        .buttonStyle(.neonDestructive)
                }
            }
        }
        .onAppear(perform: loadCount)
    }

    private func loadCount() {
        Task {
            let count = await TypingHistoryStore.shared.entryCount()
            await MainActor.run { entryCount = count }
        }
    }
}

// MARK: - Shortcuts

/// #2522 (operator 2026-12-10: "a reset defaults for shortcuts in general, with confirmation"): the button under the
/// shortcut lists and its confirmation. The destructive button says what happens; Cancel is the default (Return and
/// Escape both cancel). Confirmed: SettingsModel.resetAllShortcuts.
struct ResetAllShortcutsButton: View {
    @ObservedObject var model: SettingsModel
    @State private var asking = false

    static let buttonTitle = "Reset All Shortcuts to Defaults\u{2026}"
    static let alertTitle = "Reset all shortcuts to their defaults?"
    static let alertMessage = "Every built-in Prosper shortcut, the Agents window keys and every extension's own "
        + "keybindings go back to their defaults, including any you turned off. Shortcuts you created yourself "
        + "(runner, app and extension shortcuts) are kept."
    static let confirmTitle = "Reset All Shortcuts"

    var body: some View {
        HStack {
            Spacer()
            Button(Self.buttonTitle) { asking = true }
                .buttonStyle(.neon)
        }
        .alert(Self.alertTitle, isPresented: $asking) {
            Button(Self.confirmTitle, role: .destructive) { model.resetAllShortcuts() }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(Self.alertMessage)
        }
    }
}

/// Settings › Shortcuts: ONE searchable table of actions.
///
/// Every bindable thing is a row — fixed Prosper actions (window snapping
/// included, which used to be reachable only from the Window extension pane),
/// extension-declared keybindings, every extension command and listed item, every
/// runner activation prefix, every app shortcut. You find an action by typing its
/// name and press keys on it; there is no "Add" button and no target dropdown,
/// because a row that already exists needs no picker.
///
/// The four tap-level features (Hyper Key, Quit Guard, Finder keys, Key Remapping)
/// are NOT action bindings — they ride the shared CGEvent tap, with per-app scope
/// and swallow semantics a Carbon hotkey cannot express — so they keep their own
/// sections under a collapsed "Advanced" disclosure rather than pretending to be
/// rows in this table.
private struct ShortcutsPane: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var focus = SettingsFocusRouter.shared
    /// Filled in `.task`. Expanding an extension's bindable items means ASKING each
    /// listing command for its rows, which spins up a Lua VM — that must not be on
    /// the pane-switch render path, so first paint shows the cheap sources and these
    /// merge in when they land.
    @State private var extensionActions: [BindableExtensionAction] = []
    /// #122: expanded by DEFAULT (it is a container, not a teaser). A user who
    /// collapses it still keeps that — the stored `true` wins over this default.
    @AppStorage("settings.shortcuts.advancedCollapsed", store: Preferences.defaults) private var advancedCollapsed = false

    /// Section titles that live inside the Advanced disclosure, so a settings-search
    /// deep link into one of them can open it.
    private static let advancedSections: Set<String> =
        ["Hyper Key", "Quit Guard", "Finder", "Key Remapping"]

    private var catalog: [BindableAction] {
        let registry = SettingsHooks.shared.extensionRegistry
        return ShortcutCatalog.build(
            prosperActions: ShortcutAction.allCases.filter { $0.isAvailable(registry: registry) },
            combos: model.shortcutCombos,
            manifestKeybindings: registry.map {
                ExtensionShortcuts.manifestKeybindings(registry: $0)
            } ?? [],
            keybindingOverrides: model.extensionKeybindings,
            extensionActions: extensionActions,
            extensionShortcuts: model.extensionShortcuts,
            activationTargets: ActivationTarget.allTargets(registry: registry),
            customShortcuts: model.customShortcuts,
            appShortcuts: model.appShortcuts,
            // #111's own check only ever vouches for ⌘Space — it reads the "Show
            // Spotlight search" symbolic hotkey and nothing about ⌥Space — so that's
            // the only chord this can respond with. Read once per catalog build,
            // not per row, and empty (no hint anywhere) whenever Spotlight has been
            // moved off ⌘Space.
            spotlightChords: SpotlightShortcutConflict.spotlightUsesCommandSpace()
                ? [ShortcutAction.runner.defaultCombo.chord] : [],
            // #1189: Open Agent Sessions' default stands down on a key rule's chord; its row says so.
            keyRuleChords: ShortcutStore.keyRuleChords(
                ruleTriggers: model.keyMappings.filter(\.enabled).map(\.trigger),
                extensionRuleChords: ExtensionKeyRules.shared.extensionKeyboardChords),
            savedActions: Set(ShortcutAction.allCases.filter { ShortcutStore.savedCombo(for: $0) != nil }),
            // #2522: the Agents window's drawer chords, while the window is (it goes with Agent Sessions)
            drawerCombos: ShortcutAction.agentSessions.isAvailable(registry: registry) ? model.drawerCombos : nil)
    }

    var body: some View {
        // #122: the ONLY place the pane's real height is knowable — inside
        // `NeonScroll` every height proposal is infinite. `ShortcutTable` needs a
        // finite number to bound its lists with (see `NeonBoundedList` for what
        // the unbounded version actually did to the pane's scroll view).
        GeometryReader { geo in
            NeonScroll {
                PaneTitle(title: "Shortcuts",
                          subtitle: "Trigger Prosper features, jump to commands, and remap keys")

                // The filter fields and the filtered table own their own state
                // INSIDE `ShortcutTable`, so a keystroke re-runs only that subtree
                // — this pane's body (and with it the registry walks behind
                // `catalog`) does not run again until the stores actually change.
                // #2522: a refused drawer chord names what holds its combo (nothing was saved)
                if let why = model.shortcutRefusal {
                    Text("\u{26A0}\u{FE0F} \(why)")
                        .font(Neon.font(.caption))
                        .foregroundStyle(.orange)
                }

                ShortcutTable(rows: catalog, paneHeight: geo.size.height, model: model)

                // #2522 (operator 2026-12-10): one reset for every built-in shortcut, asked first
                ResetAllShortcutsButton(model: model)

                // #122: the four sections live INSIDE this one now. They used to be
                // siblings rendered after it, so "Advanced" read as a button with
                // unrelated cards below rather than as the group that holds them.
                NeonSection("Advanced",
                            footer: "Tap-level features, not action bindings: these ride the shared event tap (per-app scope, swallowed keys, double-taps) rather than a global hotkey, so they keep their own controls.",
                            collapsed: $advancedCollapsed) {
                    HyperKeySection(model: model)
                    QuitGuardSection(model: model)
                    FinderSection(model: model)
                    KeyRemappingSection(model: model)
                }
            }
        }
        .task {
            guard let registry = SettingsHooks.shared.extensionRegistry else { return }
            extensionActions = await ExtensionShortcuts.bindableActions(registry: registry)
        }
        // A settings-search result pointing at an Advanced section has to open it
        // first, or the click lands on a pane with nothing visible. Both hooks are
        // needed for the same reason `NeonScroll` needs both: the request can arrive
        // before this pane mounts.
        .onAppear { expandIfAdvancedTargeted() }
        .onChange(of: focus.pending) { _, _ in expandIfAdvancedTargeted() }
    }

    private func expandIfAdvancedTargeted() {
        guard let pending = focus.pending, pending.pane == "shortcuts",
              Self.advancedSections.contains(pending.section) else { return }
        advancedCollapsed = false
    }

}

/// The searchable half of the pane: two sections, each with its OWN filter field
/// and its own bounded scroll. It owns both queries so typing re-renders THIS view
/// only — building the catalog walks the extension registry, and doing that per
/// keystroke is exactly the stall this pane must not have.
///
/// #122 dropped the shared search bar (it filtered both lists at once, which is
/// why neither section could be searched on its own) and the "Bound only" switch
/// along with it: hiding "All Actions" was a workaround for the unbounded list,
/// and the "Bound" section — always on screen, now searchable on its own — is
/// what that switch was for.
/// Internal, not `private`, for exactly one reason: `ShortcutTableScrollTests`
/// hosts it to prove the bound actually holds (#122's whole point was that the
/// previous perf claim was measured in the model, never in the view).
struct ShortcutTable: View {
    let rows: [BindableAction]
    /// Height of the settings pane, from the caller's `GeometryReader`. Bounds the
    /// lists so the pane's own scroll document stays one screen tall and stops
    /// resizing mid-scroll — see `NeonBoundedList`.
    let paneHeight: CGFloat
    @ObservedObject var model: SettingsModel
    @ObservedObject private var focus = SettingsFocusRouter.shared
    @State private var boundQuery = ""
    @State private var allQuery = ""

    var body: some View {
        let bound = ShortcutCatalog.filter(rows, query: boundQuery, boundOnly: true)
        // #125: "All Actions" is the complete catalog, always — "Bound" is a
        // PINNED VIEW of the subset that has a chord, not a partition. Binding a
        // row used to make it vanish from here and reappear above, moving out
        // from under the cursor at the exact moment of the bind (report: "it
        // disappears, which is unexpected"). A bound row now legitimately shows
        // in both sections; `ShortcutCatalogRow`/`ShortcutRecorder` carry no
        // shared state across the two instances (no `@FocusState`, no static —
        // `RecorderView`'s `recording` flag lives on the AppKit view itself), so
        // recording into one copy cannot reach the other.
        let rest = ShortcutCatalog.filter(rows, query: allQuery)

        Group {
            NeonSection("Bound",
                        footer: "Click a key field to rebind, \u{21A9} to reset to the default, \u{2715} to turn it off or remove it.") {
                filterField("Filter bound\u{2026}", text: $boundQuery)
                if bound.isEmpty {
                    Text(boundQuery.isEmpty ? "Nothing is bound yet." : "No bound action matches.")
                        .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                } else {
                    // Stays inline while it is short; only a long bound list earns
                    // a scrollbar of its own.
                    NeonBoundedList(rowCount: bound.count, paneHeight: paneHeight) { list(bound) }
                }
            }

            NeonSection("All Actions",
                        footer: "Everything that can take a hotkey \u{2014} Prosper's own actions, every extension command and listed item, and every launcher prefix. Press keys on a row to bind it.") {
                // #126: on-device, the picker sitting in Advanced read as
                // disconnected from the list it actually populates — "put it on
                // the same line as the filter, just to the right of it" (v2.151.0
                // report). `filterField` takes the remaining width; the picker
                // keeps its own intrinsic size (`.fixedSize()` already, inside
                // `AppPickerMenu.body`).
                HStack(spacing: sz(8)) {
                    // Explicit `maxWidth: .infinity`, not left to the TextField's
                    // own flex: the picker beside it is `.fixedSize()` and must
                    // never be the one that gives up width at the pane's minimum.
                    filterField("Filter all actions\u{2026}", text: $allQuery)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    AppPickerMenu(label: "\u{FF0B} Launch an app\u{2026}",
                                  help: "Bind a global hotkey that launches or focuses an app \u{2014} no Accessibility permission needed. For per-app scope, media keys, or swallowing the key, use Key Remapping's \u{201C}Launch App\u{201D} action instead.") { target, name in
                        model.addAppShortcut(target: target, name: name)
                        // The new row is unbound and lands at the bottom of this
                        // list (several hundred rows, bounded scroll since #122)
                        // — invisible without this. The picker now lives INSIDE
                        // `ShortcutTable`, so `allQuery` is set directly; no need
                        // to bounce through `SettingsFocusRouter` for a same-view
                        // update (that channel stays for OTHER panes deep-linking
                        // in — see `applyPendingQuery` below).
                        allQuery = name
                    }
                }
                if rest.isEmpty {
                    Text("No matches.")
                        .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                } else {
                    // ALWAYS bounded (threshold 0): this is the hundreds-of-rows
                    // list whose height was driving the pane's scroll document to
                    // 44 screens and re-estimating it mid-scroll.
                    NeonBoundedList(rowCount: rest.count, threshold: 0, paneHeight: paneHeight) {
                        list(rest)
                    }
                }
            }
        }
        // #119: a pane whose recorder moved into this catalog (Window/Menu
        // Bar/Calendar/Volume Mixer) can arrive here with a search prefilled.
        // Consumed once and cleared, so it never re-fires on an unrelated change.
        // It prefills "All Actions" — an unbound recorder that just moved here is
        // by definition not in "Bound".
        .onAppear { applyPendingQuery() }
        .onChange(of: focus.pendingShortcutsQuery) { _, _ in applyPendingQuery() }
    }

    private func applyPendingQuery() {
        guard let q = focus.pendingShortcutsQuery else { return }
        allQuery = q
        focus.pendingShortcutsQuery = nil
    }

    private func filterField(_ prompt: String, text: Binding<String>) -> some View {
        HStack(spacing: sz(7)) {
            Image(systemName: "magnifyingglass")
                .font(Neon.font(11)).foregroundStyle(Neon.blue)
            TextField(prompt, text: text)
                .textFieldStyle(.plain)
                .font(Neon.font(13))
                .foregroundStyle(Neon.textPrimary)
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(RoundedRectangle(cornerRadius: sz(9), style: .continuous).fill(Neon.card)
            .overlay(RoundedRectangle(cornerRadius: sz(9), style: .continuous)
                .strokeBorder(Neon.blue.opacity(0.2), lineWidth: 1)))
    }

    /// LAZY: "All Actions" is every command of every live extension expanded to its
    /// items — hundreds of rows. A plain VStack would build and lay out all of them
    /// on every keystroke. Only lazy for real once bounded — see `NeonBoundedList`.
    @ViewBuilder
    private func list(_ rows: [BindableAction]) -> some View {
        LazyVStack(alignment: .leading, spacing: sz(14)) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                if idx > 0 { NeonDivider() }
                ShortcutCatalogRow(
                    action: row,
                    onRecord: { model.bind($0, to: row) },
                    onReset: { model.resetBinding(row) },
                    onClear: { model.clearBinding(row) },
                    onRetarget: row.kind == .app ? { target, name in
                        guard let id = row.recordID else { return }
                        model.updateAppShortcutTarget(id: id, target: target, name: name)
                    } : nil)
            }
        }
    }
}

/// The one row the whole table is made of, replacing `GlobalShortcutRow`,
/// `CustomShortcutRow`, `ManifestKeybindingRow`, `ExtensionShortcutRow` and
/// `AppShortcutRow`: `icon · title · kind · recorder · reset · clear`, plus a
/// conflict sub-line when something else already claims the chord.
///
/// Deliberately dumb — a value and four closures, no `@ObservedObject` — so one
/// keystroke in the search field cannot fan a store change out into a repaint of
/// every row in the table.
///
/// Internal, not private, only so KeyMappingRowLayoutTests can host it offscreen (#876).
struct ShortcutCatalogRow: View {
    let action: BindableAction
    let onRecord: (KeyCombo) -> Void
    let onReset: () -> Void
    let onClear: () -> Void
    /// App rows only: re-pick which app the hotkey launches.
    var onRetarget: ((_ target: String, _ name: String) -> Void)?

    /// Fixed column widths (#122). Static so every row agrees by construction.
    private static var categoryWidth: CGFloat { sz(96) }
    private static var recorderWidth: CGFloat { sz(142) }
    private static var buttonWidth: CGFloat { sz(22) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            HStack(spacing: sz(10)) {
                Image(systemName: action.icon)
                    .foregroundStyle(Neon.textSecondary)
                    .frame(width: sz(18))

                // #122: every column below has a FIXED width, and the title takes
                // whatever is left. Previously the category was intrinsically sized
                // with a `Spacer` in front of it, so a long category shoved the
                // recorder left and rows never lined up; the reset button was
                // simply absent on rows with no default, which slid the trash
                // column around too.
                Group {
                    if let onRetarget {
                        // The title is the name captured at bind time, so an app that
                        // isn't installed on this machine (synced shortcut, external
                        // drive unmounted) still renders with a readable label.
                        AppPickerMenu(selected: action.target.isEmpty ? [] : [action.target],
                                      label: action.title, onPick: onRetarget)
                    } else {
                        Text(action.title)
                            .foregroundStyle(Neon.textPrimary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(action.category)
                    .font(Neon.font(.caption))
                    .foregroundStyle(Neon.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(width: Self.categoryWidth, alignment: .trailing)

                // Wide enough for a five-modifier chord in #123's compact glyph
                // form (⌃⌥⇧⌘⇪ + key) and NOT `fixedSize()` — the recorder must be
                // the same width on every row whatever it is showing.
                ShortcutRecorder(combo: action.combo, actionName: action.title, onChange: onRecord)
                    .frame(width: Self.recorderWidth, height: sz(24))

                // Same slot whether or not this kind of row offers a reset.
                ZStack {
                    if action.defaultCombo != nil {
                        Button(action: onReset) { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.borderless)
                            .help("Reset to default")
                    }
                }
                .frame(width: Self.buttonWidth)

                Button(action: onClear) {
                    Image(systemName: action.isUserCreated ? "trash" : "xmark.circle")
                }
                .buttonStyle(.borderless)
                .help(action.isUserCreated ? "Remove this shortcut" : "Disable this shortcut")
                // An offered-but-unbound row has no record to remove yet.
                .disabled(action.isUserCreated && action.recordID == nil)
                .frame(width: Self.buttonWidth)
            }

            if let note = action.conflictNote {
                Text("\u{26A0}\u{FE0F} \(note)")
                    .font(Neon.font(.caption))
                    .foregroundStyle(.orange)
                    .padding(.leading, sz(28))
            }
        }
    }
}

/// Hold Caps Lock as a hyper key. Moved verbatim under the Advanced disclosure —
/// the hidutil remap and the solo-tap action are unchanged.
private struct HyperKeySection: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NeonSection("Hyper Key",
                    footer: "Remaps Caps Lock (via \u{201C}hidutil\u{201D}) so holding it presses the modifiers below \u{2014} \(HyperMods.glyphs(model.hyperKeyModifiers))H reaches the frontmost app as an ordinary \(HyperMods.glyphs(model.hyperKeyModifiers))H chord you can bind anywhere. Nothing locks: Caps Lock stops toggling capitals, so the tap action is how you get it back. The remap is removed when you turn this off or quit Prosper. Requires Accessibility permission.") {
            Toggle("Hold Caps Lock as a hyper key", isOn: $model.hyperKeyEnabled)
            if let conflict = model.hyperKeyConflict {
                Text("Caps Lock is already remapped to \(conflict) by another tool \u{2014} Prosper will not overwrite it. Remove that mapping first.")
                    .font(Neon.font(.caption))
                    .foregroundStyle(Neon.textSecondary)
            }
            NeonDivider()
            HStack(spacing: sz(10)) {
                Text("Modifiers").foregroundStyle(Neon.textPrimary)
                Spacer()
                ForEach(SettingsModel.hyperModifierChoices, id: \.1) { label, bit in
                    Toggle(label, isOn: Binding(
                        get: { model.hyperKeyModifiers & bit != 0 },
                        set: { _ in model.hyperKeyModifiers = HyperMods.toggled(model.hyperKeyModifiers, bit: bit) }
                    ))
                    .toggleStyle(.button)
                }
            }
            NeonDivider()
            VStack(alignment: .leading, spacing: sz(8)) {
                Text("Tapping Caps Lock alone").foregroundStyle(Neon.textPrimary)
                Picker("", selection: $model.hyperKeySoloAction) {
                    ForEach(HyperSoloAction.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
    }
}

private struct QuitGuardSection: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NeonSection("Quit Guard",
                    footer: "The first \u{2318}Q is swallowed; press it again within half a second to really quit. Prevents losing a window to a stray \u{2318}Q. Requires Accessibility permission.") {
            Toggle("Require a double-tap of \u{2318}Q to quit", isOn: $model.doubleTapQuitEnabled)
        }
    }
}

private struct FinderSection: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NeonSection("Finder",
                    footer: "The Windows habits, without leaving the home row. F2 sends Return to Finder, which is what Finder already uses to rename. \u{2318}X marks the selection and \u{2318}V moves it into the front window \u{2014} Finder itself keeps the progress window and the \u{2318}Z undo. A copied image pasted with \u{2318}V lands as Pasted_Image_<date>.png in the front window; copied FILES always paste as Finder would. All three only fire with Finder frontmost and no filename being edited. Needs Accessibility permission; the move also needs Automation permission for Finder, which macOS asks for the first time you use it.") {
            Toggle("Press F2 to rename the selected file", isOn: $model.finderF2RenameEnabled)
            NeonDivider()
            Toggle("Press \u{2318}X then \u{2318}V to move files", isOn: $model.finderCutPasteEnabled)
            NeonDivider()
            Toggle("Press \u{2318}V to save a copied image as a PNG file", isOn: $model.finderPasteImageEnabled)
        }
    }
}

private struct KeyRemappingSection: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NeonSection("Key Remapping",
                    footer: "Bind any key or media key to launch an app, remap to another key, send a media key, or disable it \u{2014} for every app or just one. No defaults; add what you want. This needs Accessibility permission; the plain \u{201C}Launch an app\u{2026}\u{201D} picker above does not.") {
            ForEach(Array(model.keyMappings.enumerated()), id: \.element.id) { idx, rule in
                if idx > 0 { NeonDivider() }
                KeyMappingRow(model: model, rule: rule)
            }
            if !model.keyMappings.isEmpty { NeonDivider() }
            HStack {
                Button {
                    model.addKeyMapping()
                } label: { Label("Add Mapping", systemImage: "plus") }
                    .buttonStyle(.neon)
                Spacer()
            }
        }
    }
}

/// The app picker shared by every row that stores an app as a bundle-id or path:
/// app shortcuts, `launchApp` key mappings, and the key-mapping scope list. One
/// place decides what the list contains and what a stored target is CALLED, because
/// two rows disagreeing about the name of the same app is the kind of thing nobody
/// reports and everybody notices.
///
/// A plain `Menu` was a several-hundred-item scroll with no way in but the mouse.
/// This is the same shape as the agent history popover: filter field on top, a
/// short scrolling list under it, Return to take the top match.
struct AppPickerMenu: View {
    /// Bundle ids / paths currently chosen. Single-pick rows pass at most one.
    var selected: Set<String> = []
    /// Multi-select keeps the popover open, marks every chosen row, and offers the
    /// "Any app" reset (an empty scope means every app, so it needs its own row).
    var multiSelect = false
    let label: String
    var help: String = ""
    let onPick: (_ target: String, _ name: String) -> Void
    var onClear: (() -> Void)?

    @State private var showing = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    /// Contains-match first, then a fuzzy subsequence (the same test the launcher
    /// uses), so "dbv" still finds DBeaver. Order stays the index's own A→Z.
    private var filtered: [AppEntry] {
        let apps = AppIndex.shared.ensureBuilt()
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return apps }
        return apps.filter {
            let n = $0.name.lowercased()
            return n.contains(q) || AppIndex.isSubsequence(q, of: n)
        }
    }

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: sz(4)) {
                Text(label).lineLimit(1)
                Image(systemName: "chevron.down").imageScale(.small)
            }
        }
        .buttonStyle(.neon)
        .fixedSize()
        .help(help)
        .popover(isPresented: $showing, arrowEdge: .bottom) { popoverBody }
        // Every open starts from the full list; a stale filter from last time reads
        // as "half my apps are missing".
        .onChange(of: showing) { _, open in if open { query = "" } }
    }

    // Internal, not `private`: `AppPickerMenuTests` hosts this directly to prove
    // the popover's CONTENT actually builds (walks `AppIndex`, lays out real app
    // rows) — #124 was reported as "this button does not work". Pre-seeding
    // `showing` and hosting the whole menu in a bare `NSHostingView`/`NSWindow`
    // does NOT make AppKit actually present the `NSPopover` (verified: no child
    // window, no attached sheet appear even after activating the app and pumping
    // the run loop for a full second) — that is an AppKit/WindowServer mechanic
    // this harness cannot drive, not a sign anything here is broken.
    var popoverBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                Image(systemName: "magnifyingglass")
                    .font(Neon.font(12)).foregroundColor(Neon.blue)
                TextField("Filter apps\u{2026}", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundColor(Neon.textPrimary)
                    .focused($searchFocused)
                    // Return takes the top match: the whole point is picking an app
                    // without reaching for the mouse.
                    .onSubmit { if let first = filtered.first { pick(first) } }
            }
            .padding(.horizontal, sz(12)).padding(.vertical, sz(9))

            Rectangle().fill(Neon.stroke).frame(height: 1)

            ScrollView {
                LazyVStack(spacing: sz(2)) {
                    if multiSelect, query.isEmpty, let onClear {
                        row(title: "Any app", checked: selected.isEmpty) {
                            onClear()
                            showing = false
                        }
                        Rectangle().fill(Neon.stroke).frame(height: 1).padding(.vertical, sz(2))
                    }
                    if filtered.isEmpty {
                        Text("No matches")
                            .font(Neon.font(.caption)).foregroundColor(Neon.textSecondary)
                            .frame(maxWidth: .infinity).padding(.vertical, sz(24))
                    } else {
                        ForEach(filtered) { app in
                            let id = app.bundleId ?? app.url.path
                            row(title: app.name, checked: selected.contains(id)) { pick(app) }
                        }
                    }
                }
                .padding(sz(6))
            }
            // ~10 rows, then scroll — the list is hundreds long and a popover that
            // covers the window is what we're getting away from.
            .frame(maxHeight: sz(260))
        }
        .frame(width: sz(280))
        .background(LinearGradient(colors: [Neon.bgTop, Neon.bgBottom],
                                   startPoint: .top, endPoint: .bottom))
        .tint(Neon.blue)
        .task { searchFocused = true }
    }

    private func row(title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: sz(6)) {
                Image(systemName: "checkmark")
                    .font(Neon.font(10))
                    .foregroundColor(Neon.blue)
                    .opacity(checked ? 1 : 0)
                Text(title).font(Neon.font(12)).foregroundColor(Neon.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, sz(8)).padding(.vertical, sz(4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func pick(_ app: AppEntry) {
        onPick(app.bundleId ?? app.url.path, app.name)
        // Multi-select is a list being assembled, so it stays open (and keeps the
        // filter, which is how you tick three JetBrains IDEs in a row).
        if !multiSelect { showing = false }
    }

    /// The app's display name for a stored bundle-id/path target, else a prompt.
    static func displayName(for target: String) -> String {
        guard !target.isEmpty else { return "Choose App\u{2026}" }
        if let app = AppIndex.shared.ensureBuilt().first(where: {
            $0.bundleId == target || $0.url.path == target
        }) {
            return app.name
        }
        return target
    }
}

/// One native key-mapping row: trigger → action → target, applied to the live engine
/// on every edit. Replaces the old appkeys/app-remaps/media-layer extensions.
/// Internal, not private: `KeyMappingRowLayoutTests` (#868) hosts it offscreen.
struct KeyMappingRow: View {
    @ObservedObject var model: SettingsModel
    let rule: ShortcutRulesStore.Rule

    private static let mediaNames = MediaKey.nameToCode.keys.sorted()

    private func update(_ mutate: (inout ShortcutRulesStore.Rule) -> Void) {
        var r = rule; mutate(&r); model.updateKeyMapping(r)
    }

    private var triggerIsMedia: Bool { rule.trigger.lowercased().hasPrefix("media:") }
    private var triggerCombo: KeyCombo { KeyCombo.parse(rule.trigger) ?? unsetKeyCombo }

    var body: some View {
        HStack(spacing: sz(8)) {
            triggerEditor
            Image(systemName: "arrow.right").foregroundStyle(Neon.textSecondary)
            Picker("", selection: Binding(
                get: { rule.action },
                set: { a in update { $0.action = a; $0.target = "" } }
            )) {
                Text("Launch App").tag(ShortcutRulesStore.ActionKind.launchApp)
                Text("Remap Key").tag(ShortcutRulesStore.ActionKind.remap)
                Text("Send Media").tag(ShortcutRulesStore.ActionKind.sendMedia)
                Text("Disable").tag(ShortcutRulesStore.ActionKind.swallow)
            }
            .labelsHidden().fixedSize()
            targetEditor
            Spacer()
            scopeEditor
            Button { model.removeKeyMapping(id: rule.id) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).help("Remove this mapping")
        }
    }

    @ViewBuilder private var triggerEditor: some View {
        HStack(spacing: sz(2)) {
            if triggerIsMedia {
                Text(String(rule.trigger.dropFirst("media:".count)))
                    .foregroundStyle(Neon.textPrimary).frame(width: sz(96), alignment: .leading)
            } else {
                ShortcutRecorder(combo: triggerCombo, actionName: "Key to remap") { combo in
                    if let s = combo.specString { update { $0.trigger = s } }
                }
                .frame(width: sz(96), height: sz(24)).fixedSize()
            }
            Menu {
                Button("Record Key…") { update { $0.trigger = "" } }
                Divider()
                ForEach(Self.mediaNames, id: \.self) { n in
                    Button(n) { update { $0.trigger = "media:\(n)" } }
                }
            } label: { Image(systemName: "chevron.down").imageScale(.small) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Use a media key as the trigger")
        }
    }

    /// Per-app scope: empty `apps` = every app; otherwise the rule only fires when one
    /// of the listed bundle ids is frontmost. Multi-select with checkmarks.
    @ViewBuilder private var scopeEditor: some View {
        AppPickerMenu(
            selected: Set(rule.apps),
            multiSelect: true,
            label: scopeLabel,
            help: "Limit this mapping to specific apps",
            onPick: { id, _ in
                update {
                    if let i = $0.apps.firstIndex(of: id) { $0.apps.remove(at: i) }
                    else { $0.apps.append(id) }
                }
            },
            onClear: { update { $0.apps = [] } }
        )
    }

    private var scopeLabel: String {
        switch rule.apps.count {
        case 0: return "Any app"
        case 1: return AppPickerMenu.displayName(for: rule.apps[0])
        default: return "\(rule.apps.count) apps"
        }
    }

    @ViewBuilder private var targetEditor: some View {
        switch rule.action {
        case .launchApp:
            AppPickerMenu(
                selected: rule.target.isEmpty ? [] : [rule.target],
                label: rule.target.isEmpty ? "Choose App\u{2026}" : AppPickerMenu.displayName(for: rule.target)
            ) { target, _ in update { $0.target = target } }
        case .remap:
            ShortcutRecorder(combo: KeyCombo.parse(rule.target) ?? unsetKeyCombo, actionName: "Remap to") { combo in
                if let s = combo.specString { update { $0.target = s } }
            }
            .frame(width: sz(96), height: sz(24)).fixedSize()
        case .sendMedia:
            Picker("", selection: Binding(
                get: { rule.target.isEmpty ? Self.mediaNames.first! : rule.target.uppercased() },
                set: { v in update { $0.target = v } }
            )) {
                ForEach(Self.mediaNames, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden().fixedSize()
        case .swallow:
            Text("\u{2014}").foregroundStyle(Neon.textSecondary)
        }
    }
}


// MARK: - About

// MARK: - Analytics

/// Opt-out usage analytics pane: a toggle plus a live, read-only dump of the EXACT
/// payload sent. Transparency by construction — what you see here is what is sent.
private struct AnalyticsPane: View {
    @ObservedObject var model: SettingsModel
    @State private var payload = ""
    @State private var sending = false
    @State private var sendResult: String?
    // Stable tick anchor — see AboutPane. A stored Date keeps the periodic schedule
    // fixed across body rebuilds instead of re-anchoring on every render.
    @State private var clock = Date()

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium; f.timeStyle = .short
        return f
    }()

    /// Compact countdown, matching the About pane's "next check" style.
    private static func fmtCountdown(_ seconds: TimeInterval) -> String {
        let t = Int(seconds.rounded())
        let m = t / 60, s = t % 60
        if m >= 60 { let h = m / 60; return "\(h)h \(m % 60)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    var body: some View {
        NeonScroll {
            PaneTitle(title: "Analytics",
                      subtitle: "Anonymous usage stats — counters and on/off flags only")

            NeonSection("Usage Analytics",
                        footer: "Enabled by default. We collect only anonymous counters and settings flags to understand which features get used — never your text, names, prompts, file paths, links, or any personal data. Sent once a day to Aptabase (EU).") {
                Toggle("Share anonymous usage analytics", isOn: $model.analyticsEnabled)
            }

            if model.analyticsEnabled {
                // TimelineView's periodic schedule pauses while offscreen (the settings
                // window survives close), so the 1 Hz countdown stops burning CPU when
                // hidden — same approach as the About pane's update countdown.
                TimelineView(.periodic(from: clock, by: 1)) { timeline in
                    NeonSection("Send Schedule") {
                        let last = AnalyticsStore.lastSent
                        NeonRow("Last sent",
                                subtitle: last.map(Self.stamp.string(from:)) ?? "Not sent yet") {
                            EmptyView()
                        }
                        NeonDivider()
                        let next = last?.addingTimeInterval(86_400)
                        let remaining = next.map { max(0, $0.timeIntervalSince(timeline.date)) }
                        NeonRow("Next send",
                                subtitle: {
                                    guard let next, let remaining else { return "On next app launch" }
                                    return remaining <= 0
                                        ? "Due now (sends within the hour)"
                                        : "in \(Self.fmtCountdown(remaining)) · \(Self.stamp.string(from: next))"
                                }()) {
                            EmptyView()
                        }
                        NeonDivider()
                        NeonRow("Send now",
                                subtitle: sendResult ?? "Send the current payload immediately") {
                            Button(sending ? "Sending…" : "Send now") {
                                sending = true; sendResult = nil
                                Task { @MainActor in
                                    let ok = await AnalyticsService.shared.sendNow()
                                    sending = false
                                    sendResult = ok ? "Sent just now" : "Send failed — will retry automatically"
                                }
                            }
                            .buttonStyle(.neon)
                            .disabled(sending)
                        }
                    }
                }
            }

            NeonSection("Exactly what is sent",
                        footer: model.analyticsEnabled
                            ? "This is the live payload for the next daily send."
                            : "Analytics are off — nothing is sent.") {
                Text(payload.isEmpty ? "{}" : payload)
                    .font(Neon.font(11, design: .monospaced))
                    .foregroundStyle(Neon.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(model.analyticsEnabled ? 1 : 0.5)
            }
        }
        .onAppear { payload = AnalyticsSnapshot.prettyJSON() }
    }
}

/// Loads the recent-supporters list (`GET /supporters`) for the About pane.
/// Fail-soft: any network error just leaves the list empty so the section hides.
@MainActor
private final class SupportersLoader: ObservableObject {
    @Published private(set) var names: [String] = []
    private var loaded = false

    func loadOnce() async {
        guard !loaded, ProsperServer.isConfigured else { return }
        loaded = true
        var req = URLRequest(url: ProsperServer.baseURL.appending(path: "/supporters"))
        req.timeoutInterval = 15
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode ?? 0 < 300,
              let decoded = try? JSONDecoder().decode(SupportersResponse.self, from: data)
        else { return }
        names = decoded.supporters
    }

    private struct SupportersResponse: Codable { let supporters: [String] }
}

private struct AboutPane: View {
    // Stable tick anchor. Using `.now` inline would re-anchor the periodic schedule on
    // every body rebuild (e.g. each AppUpdater.downloadProgress change), jittering the
    // countdown; a stored Date keeps the schedule fixed across rebuilds.
    @State private var clock = Date()
    @StateObject private var supporters = SupportersLoader()
    // #078 round 5: the icon/title header below sits directly inside NeonScroll,
    // outside any NeonSection — needs its own repaint trigger. Round 6 dropped
    // the `.id(theme.generation)` this used to carry (see `PaneTitle`'s
    // comment for why that was a bug): `appIcon` and the `Text`s below are all
    // written directly in this type's own body, so self-observing alone is
    // enough — no id needed, same as `PaneTitle`. The property itself is
    // unused elsewhere but still required: holding `@ObservedObject` is what
    // subscribes this view to `ThemeStore.objectWillChange` and forces `body`
    // (and thus `appIcon`'s `Neon.*` reads) to re-run on a select.
    @ObservedObject private var theme = ThemeStore.shared
    // @AppStorage so the toggle re-renders on change — a hand-rolled Binding reading
    // UserDefaults.bool directly never invalidates the body, so the switch never flips.
    @AppStorage(TraceLog.key, store: Preferences.defaults) private var traceVerbose = false

    /// One predicate catches both processes (app logs "ProsperTrace(app)", daemon
    /// "ProsperTrace"). `--last 1h` since the wake events happen while away.
    static let traceLogCommand =
        "log show --last 1h --predicate 'eventMessage CONTAINS \"ProsperTrace\"'"

    /// Formats a remaining-seconds interval as a compact countdown.
    private static func fmtCountdown(_ seconds: TimeInterval) -> String {
        let t = Int(seconds.rounded())
        let m = t / 60, s = t % 60
        if m >= 60 { let h = m / 60; return "\(h)h \(m % 60)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    /// The real app icon (neon Vulcan), matching the Dock/bundle icon, rather
    /// than a placeholder SF Symbol. Falls back to the bundled AppIcon then a
    /// symbol if the running app has no icon image (e.g. unbundled debug run).
    @ViewBuilder
    private var appIcon: some View {
        if let icon = NSApp.applicationIconImage
            ?? Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
                .flatMap({ NSImage(contentsOf: $0) }) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: sz(96), height: sz(96))
                .shadow(color: Neon.blue.opacity(0.5), radius: sz(18))
        } else {
            Image(systemName: "character.bubble")
                .font(Neon.font(56))
                .foregroundStyle(Neon.blue)
                .shadow(color: Neon.blue.opacity(0.6), radius: sz(14))
        }
    }

    var body: some View {
        NeonScroll {
            VStack(spacing: sz(14)) {
                appIcon
                Text("PROSPER")
                    .font(Neon.font(26, weight: .heavy, design: .rounded))
                    .tracking(4)
                    .foregroundStyle(Neon.textPrimary)
                Text("Version \(AppInfo.displayVersion)")
                    .font(Neon.font(.callout)).foregroundStyle(Neon.blue)
                Text("System-wide inline autocomplete, command runner, and clipboard history.")
                    .multilineTextAlignment(.center).foregroundStyle(Neon.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, sz(8))

            // TimelineView's periodic schedule pauses while the view is offscreen.
            // The settings window outlives close (isReleasedWhenClosed = false), so
            // a plain Timer.publish ticker here kept re-rendering this pane at 1 Hz
            // forever — ~1% idle CPU with no window on screen.
            TimelineView(.periodic(from: clock, by: 1)) { timeline in
                let now = timeline.date
                NeonSection("Updates") {
                    // Label flips while a manual check / download is in flight; the
                    // section's 1s countdown re-render picks the state up, so no
                    // extra plumbing is needed.
                    let downloading = AppUpdater.shared.isDownloadingUpdate
                    let checking = AppUpdater.shared.isCheckingForUpdates
                    HStack {
                        Button(downloading ? "Downloading update…"
                               : checking ? "Checking for Updates…"
                               : "Check for Updates…") {
                            SettingsHooks.shared.onCheckForUpdates?()
                        }
                        .buttonStyle(.neon)
                        .disabled(checking || downloading)
                        Spacer()
                    }
                    if downloading {
                        NeonProgressBar(progress: AppUpdater.shared.downloadProgress)
                    }
                    if let note = TextViewerDirty.updateNote(downloading: downloading, held: TextViewerDirty.shared.isHoldingUpdate,
                                                                by: TextViewerDirty.shared.holdReason, logins: AgentWebPages.shared.signIns.hasLogins) {
                        Text(note)
                            .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    }
                    NeonDivider()
                    Toggle("Automatically check for updates", isOn: Binding(
                        get: { AppUpdater.shared.automaticChecks },
                        set: { AppUpdater.shared.automaticChecks = $0 }))
                    // Countdown hides while downloading — the next version is already
                    // on its way, so "next check" is noise.
                    if AppUpdater.shared.automaticChecks, !downloading,
                       let next = AppUpdater.shared.nextCheckDate {
                        let remaining = max(0, next.timeIntervalSince(now))
                        Text("Next check in \(Self.fmtCountdown(remaining))")
                            .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    }
                    NeonDivider()
                    Toggle("Receive beta (pre-release) updates", isOn: Binding(
                        get: { AppUpdater.shared.allowBetaUpdates },
                        set: { AppUpdater.shared.allowBetaUpdates = $0 }))
                    Text("Get early builds before they're promoted to everyone. Beta builds are tested but may be less stable.")
                        .font(Neon.font(.caption2)).foregroundStyle(Neon.textSecondary)
                }
            }

            NeonSection("Engine") {
                Text("Inline completions — local inference via Apple MLX (mlx-swift-lm), running a model of your choice (such as Gemma) selectable in Completions.")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                NeonDivider()
                Text("Coding agent — OpenAI's Codex harness over a local OpenAI-compatible server, running a selectable coding model (such as Qwen). Extensible with MCP servers, lifecycle hooks, and JS/TS plugins.")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                NeonDivider()
                Text("Extensions — vendored Lua 5.4 runtime · JS/TS plugins run on Bun.")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                NeonDivider()
                Text("Acknowledgments: mlx-swift, swift-transformers, GRDB.swift (encrypted store), Sparkle (auto-update), TOMLDecoder, Aptabase (anonymous analytics), and Apple's Vision / ScreenCaptureKit for screen context.")
                    .font(Neon.font(.caption2)).foregroundStyle(Neon.textSecondary)
                Text("Inspiration & know-how — System Stats from exelban/Stats, menu-bar management from jordanbaird/Ice, the menu-bar calendar from Itsycal, OpenLid from openlid/openlid, the per-app volume mixer, screen-capture overlay, and Finder habits from vorssaint/vorssaint-utils, the command palette / clipboard history / snippets / QuickLinks from Raycast and Alfred, on-device inline autocomplete from Cotypist, the Lua bridge from Hammerspoon, window snapping from Rectangle, and window layouts from Mosaic. Huge thanks to all — their implementations and UI/UX shaped ours.")
                    .font(Neon.font(.caption2)).foregroundStyle(Neon.textSecondary)
            }

            NeonSection("Troubleshooting",
                        footer: "Logs the remote-wake and keep-awake decision path (app + privileged daemon) to the unified system log, to diagnose why a Mac won't wake or stay awake. Leave off for normal use.") {
                Toggle("Verbose troubleshooting log", isOn: $traceVerbose)
                    .onChange(of: traceVerbose) {
                        // Push the new flag to a running daemon (no-op if remote-wake off).
                        LiveExtensionHostServices.reapplyRemoteWakeForTrace()
                    }
                Text("Read the captured log (events persist across sleep — run after reproducing):")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                HStack(spacing: sz(8)) {
                    Text(Self.traceLogCommand)
                        .font(Neon.font(11, design: .monospaced))
                        .foregroundStyle(Neon.textSecondary)
                        .textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Copy") {
                        Pasteboard.general.clearContents()
                        Pasteboard.general.setString(Self.traceLogCommand, forType: .string)
                    }.buttonStyle(.neon)
                }
            }

            if !supporters.names.isEmpty {
                NeonSection("Supporters ♥",
                            footer: "People who chipped in to keep Prosper free for everyone. Thank you.") {
                    Text(supporters.names.joined(separator: " · "))
                        .font(Neon.font(12))
                        .foregroundStyle(Neon.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task { await supporters.loadOnce() }
    }
}

// MARK: - Neon progress bar

/// A slim neon-gradient progress bar. A known fraction fills left-to-right; a
/// nil fraction renders the full bar with a slow opacity pulse (indeterminate).
/// Used by the About pane while an update downloads/extracts, and by the Agent pane
/// while a model downloads.
struct NeonProgressBar: View {
    /// 0…1, or nil while the total size is unknown.
    let progress: Double?
    @State private var pulsing = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Neon.card)
                    .overlay(Capsule().strokeBorder(Neon.stroke, lineWidth: 1))
                Capsule()
                    .fill(LinearGradient(colors: [Neon.blue, Neon.blueBright],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(8, geo.size.width * (progress ?? 1)))
                    .opacity(progress == nil ? (pulsing ? 0.35 : 0.9) : 1)
                    .shadow(color: Neon.blue.opacity(0.5), radius: sz(4))
                    .animation(.easeInOut(duration: 0.3), value: progress)
            }
        }
        .frame(height: sz(6))
        .onAppear {
            withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }
}

// MARK: - Shared dark text editor

/// A dark, neon-edged multiline editor used for instruction fields. The default
/// `TextEditor` paints an opaque light backdrop that clashes with the console
/// theme, so we hide it and repaint a deep card surface.
struct NeonTextEditor: View {
    @Binding var text: String
    var minHeight: CGFloat = 120

    var body: some View {
        TextEditor(text: $text)
            .font(Neon.font(.body, design: .monospaced))
            .foregroundStyle(Neon.textPrimary)
            .scrollContentBackground(.hidden)
            .padding(sz(8))
            .frame(minHeight: minHeight)
            .background(
                RoundedRectangle(cornerRadius: sz(8), style: .continuous)
                    .fill(Neon.bgBottom))
            .overlay(
                RoundedRectangle(cornerRadius: sz(8), style: .continuous)
                    .strokeBorder(Neon.stroke, lineWidth: 1))
    }
}

/// A neon-edged WYSIWYG rich-text editor whose binding is an RTF document string.
/// Used for rich snippets so authors edit formatting visually instead of raw RTF.
struct NeonRichTextEditor: View {
    @Binding var rtf: String
    var minHeight: CGFloat = 120

    var body: some View {
        RichTextEditorRepresentable(rtf: $rtf)
            .frame(minHeight: minHeight)
            .background(
                RoundedRectangle(cornerRadius: sz(8), style: .continuous).fill(Neon.bgBottom))
            .overlay(
                RoundedRectangle(cornerRadius: sz(8), style: .continuous)
                    .strokeBorder(Neon.stroke, lineWidth: 1))
    }
}

/// `NSTextView`-backed rich editor. Reads its binding as an RTF document (falls
/// back to seeding plain text when the string isn't valid RTF yet) and writes
/// edits back as an RTF string, without clobbering the caret on echo updates.
private struct RichTextEditorRepresentable: NSViewRepresentable {
    @Binding var rtf: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = true
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 13 * ThemeRuntime.scale)
        textView.textColor = NSColor(Neon.textPrimary)
        textView.insertionPointColor = NSColor(Neon.blue)
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        context.coordinator.textView = textView
        context.coordinator.apply(rtf)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        // Track the latest binding (SwiftUI recreates the struct on updates).
        context.coordinator.parent = self
        // Skip echo of our own edit (keeps the caret); only re-apply external changes.
        guard rtf != context.coordinator.lastWritten else { return }
        context.coordinator.apply(rtf)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RichTextEditorRepresentable
        weak var textView: NSTextView?
        var lastWritten: String?

        init(_ parent: RichTextEditorRepresentable) { self.parent = parent }

        func apply(_ rtf: String) {
            guard let tv = textView else { return }
            lastWritten = rtf
            if let data = rtf.data(using: .utf8),
               let attr = try? NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil) {
                tv.textStorage?.setAttributedString(attr)
            } else {
                tv.string = rtf   // not valid RTF yet → seed as plain text
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let storage = textView?.textStorage else { return }
            let range = NSRange(location: 0, length: storage.length)
            guard let data = try? storage.rtf(
                from: range,
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]),
                let s = String(data: data, encoding: .utf8) else { return }
            lastWritten = s
            parent.rtf = s
        }
    }
}

// MARK: - Sidebar group ordering

// MARK: - Window Management

private struct WindowManagementPane: View {
    @ObservedObject var model: SettingsModel
    @AppStorage("settingsSelectedPane", store: Preferences.defaults) private var selection = "general"
    @State private var hasAccessibility = PermissionsManager.isAccessibilityTrusted()
    @State private var newIgnored = ""
    @State private var showLayoutEditor = false

    // Rendered as the footer of the window extension's settings pane (inside its
    // NeonScroll), so no own scroll/title — the page header already names it.
    var body: some View {
        VStack(alignment: .leading, spacing: sz(16)) {
            ShortcutsElsewhereLink(query: "window")
            NeonSection("Drag to Snap",
                        footer: "Drag a window so the pointer reaches a screen edge or corner; a live preview shows where it will land, and it snaps there when you let go. Left/right/bottom edges give halves, the top edge maximizes, and corners give quarters.") {
                Toggle("Enable drag-to-snap", isOn: Binding(
                    get: { model.dragSnapEnabled },
                    set: { model.setDragSnap($0) }))
                if model.dragSnapEnabled && !hasAccessibility {
                    NeonDivider()
                    PermissionWarningRow(
                        title: "Accessibility permission needed",
                        message: "Snapping can't move windows until you grant it. Open Context to fix.") {
                            selection = "context"
                        }
                }
            }

            NeonSection("Trigger",
                        footer: "Require a modifier key to be held while dragging, to avoid accidental snaps. With no modifier, any drag to an edge snaps.") {
                Picker("Snap when dragging", selection: $model.dragSnapModifier) {
                    ForEach(DragSnapModifier.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            .disabled(!model.dragSnapEnabled)

            NeonSection("Preview",
                        footer: "Vibrancy (the default) blurs the snap area and tints it with your accent color. Turn it off for a simple flat translucent fill (flat is forced while Reduce Transparency is on).") {
                Toggle("Use vibrancy preview", isOn: $model.dragSnapStyleVibrancy)
            }
            .disabled(!model.dragSnapEnabled)

            NeonSection("Zones",
                        footer: "Edge sensitivity is how close to a screen edge the pointer must reach to trigger a snap; corner size is how large the quarter-snap corner squares are.") {
                NeonRow("Edge sensitivity", subtitle: "\(Int(model.dragSnapEdgeMargin)) px") {
                    Slider(value: $model.dragSnapEdgeMargin,
                           in: Preferences.dragSnapEdgeMarginRange, step: 1)
                        .frame(width: sz(200))
                }
                NeonDivider()
                NeonRow("Corner size", subtitle: "\(Int(model.dragSnapCornerSize)) px") {
                    Slider(value: $model.dragSnapCornerSize,
                           in: Preferences.dragSnapCornerSizeRange, step: 5)
                        .frame(width: sz(200))
                }
            }
            .disabled(!model.dragSnapEnabled)

            NeonSection("Layouts",
                        footer: "“Edges & corners” gives the classic half/quarter snaps. “Layout zones” shows your active custom layout’s tiles on screen while dragging, and drops the window into whichever tile the pointer is over. “Layout palette” shows all your layouts as small templates near the top of the screen — drag onto a cell to send the window to that spot.") {
                Picker("Snap into", selection: $model.snapMode) {
                    ForEach(SnapMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if model.snapMode != .edges {
                    if model.snapMode == .layouts {
                        NeonDivider()
                        Picker("Active layout", selection: Binding(
                            get: { model.layoutStore.activeLayout?.id },
                            set: { model.layoutStore.activeLayoutId = $0 })) {
                            ForEach(model.layoutStore.allLayouts) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                    NeonDivider()
                    NeonRow("Gap", subtitle: "\(Int(model.layoutGap)) px") {
                        Slider(value: $model.layoutGap, in: Preferences.layoutGapRange, step: 1)
                            .frame(width: sz(200))
                    }
                    NeonDivider()
                    Button("Edit Layouts…") { showLayoutEditor = true }.buttonStyle(.neon)
                }
            }
            .disabled(!model.dragSnapEnabled)

            NeonSection("Excluded apps",
                        footer: "Windows of these apps never snap (use for apps that manage their own layout). Fixed-size dialogs are skipped automatically.") {
                if model.dragSnapIgnoredBundleIds.isEmpty {
                    Text("None").foregroundStyle(Neon.textSecondary).font(Neon.font(.caption))
                } else {
                    ForEach(Array(model.dragSnapIgnoredBundleIds.enumerated()), id: \.element) { idx, id in
                        if idx > 0 { NeonDivider() }
                        HStack {
                            Text(id).font(Neon.font(.body, design: .monospaced))
                                .foregroundStyle(Neon.textPrimary)
                            Spacer()
                            Button(role: .destructive) { model.removeDragSnapIgnored(id) } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(Neon.magenta)
                            }.buttonStyle(.borderless)
                        }
                    }
                }
                NeonDivider()
                HStack {
                    TextField("com.example.app", text: $newIgnored)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addManual)
                    Button("Add", action: addManual).buttonStyle(.neon)
                        .disabled(newIgnored.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Choose App…", action: pickApp).buttonStyle(.neon)
                }
            }
            .disabled(!model.dragSnapEnabled)
        }
        .onAppear { hasAccessibility = PermissionsManager.isAccessibilityTrusted() }
        .sheet(isPresented: $showLayoutEditor) {
            LayoutEditorView(store: $model.layoutStore)
        }
    }

    private func addManual() {
        let id = newIgnored.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { return }
        model.addDragSnapIgnored(id)
        newIgnored = ""
    }

    /// Pick a .app and resolve its bundle id — friendlier than typing a reverse-DNS id.
    private func pickApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url,
              let id = Bundle(url: url)?.bundleIdentifier else { return }
        model.addDragSnapIgnored(id)
    }
}

// MARK: - Menu Bar Management

/// Footer pane for the menubar extension's settings section (renders inside its
/// NeonScroll, below the declarative shortcut header). Spacing slider, auto-rehide,
/// chevron style, and the data-loss-safe "relaunch to apply spacing". #132: no ordering
/// engine and no live preview — macOS owns icon order (⌘-drag), and the preview flashed
/// both hidden bands open to screenshot them every time this pane appeared. Nothing here
/// enumerates or captures the bar on appear.
private struct MenuBarPane: View {
    @State private var store = Preferences.menuBarStore
    @State private var skipped: [String] = []
    @State private var spacingNote: String? = nil
    @State private var relaunching = false

    var body: some View {
        VStack(alignment: .leading, spacing: sz(16)) {
            ShortcutsElsewhereLink(query: "menu bar")
            NeonSection("Icon spacing",
                        footer: "Spacing (in points) between every menu-bar icon. macOS default is 16. New value applies as apps next launch — use “Apply now” to relaunch running menu-bar apps.") {
                NeonRow("Spacing", subtitle: "\(store.clampedSpacing) px") {
                    Slider(value: Binding(get: { Double(store.clampedSpacing) },
                                          set: { setSpacing(Int($0.rounded())) }),
                           in: Double(MenuBarSpacing.minSpacing)...Double(MenuBarSpacing.maxSpacing), step: 1)
                        .frame(width: sz(200))
                }
                NeonDivider()
                Button(relaunching ? "Relaunching…" : "Apply now (relaunch menu-bar apps)") { applyNow() }
                    .buttonStyle(.neon)
                    .disabled(relaunching)
                if !skipped.isEmpty {
                    Text("Skipped (unsaved work / declined to quit): \(skipped.joined(separator: ", ")). Quit and reopen them yourself to apply.")
                        .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                }
                if let spacingNote {
                    Text(spacingNote)
                        .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                }
            }

            NeonSection("Hiding",
                        footer: "A chevron sits in your menu bar. Hold ⌘ and drag any icon to its LEFT to hide it; click the chevron (or the reveal shortcut) to show the hidden icons. They auto-rehide after a few seconds.") {
                Toggle("Auto-rehide", isOn: Binding(
                    get: { store.autoRehideEnabled },
                    set: { v in mutate { $0.autoRehideEnabled = v }
                           MenuBarManager.shared.refreshRevealBehavior() }))
                if store.autoRehideEnabled {
                    NeonRow("After", subtitle: "\(store.clampedAutoRehide) s") {
                        Slider(value: Binding(get: { Double(store.clampedAutoRehide) },
                                              set: { v in mutate { $0.autoRehideSeconds = Int(v.rounded()) } }),
                               in: 1...30, step: 1)
                            .frame(width: sz(200))
                    }
                } else {
                    Text("Hidden icons stay revealed until you click the chevron again.")
                        .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                }
                NeonDivider()
                NeonRow("Chevron", subtitle: "Divider glyph") {
                    Picker("", selection: Binding(
                        get: { store.chevronStyle },
                        set: { v in mutate { $0.chevronStyle = v }; MenuBarManager.shared.refreshChevronStyle() })) {
                        ForEach(ChevronStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: sz(160))
                }
            }

            NeonSection("Arranging icons",
                        footer: "macOS owns the left-to-right order of the menu bar, and it remembers what you set. Prosper doesn’t override it.") {
                Label("Hold ⌘ and drag an icon in the real menu bar to move it.",
                      systemImage: "hand.draw")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                NeonDivider()
                Label("⌘-drag an icon to the LEFT of Prosper’s chevron to hide it, or back to the right to show it again.",
                      systemImage: "eye.slash")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            }
        }
        .onAppear { store = Preferences.menuBarStore }
    }

    // MARK: - Actions

    private func mutate(_ change: (inout MenuBarStore) -> Void) {
        var s = store
        change(&s)
        store = s
        Preferences.menuBarStore = s
    }

    private func setSpacing(_ value: Int) {
        mutate { $0.spacing = value }
        MenuBarManager.shared.setSpacing(value)
    }

    private func applyNow() {
        let apps = MenuBarSpacing.owningApps()
        guard !apps.isEmpty else {
            // Tahoe: item owners aren't identifiable (every item reports Control
            // Center), so there's nothing we can target a relaunch at. The spacing is
            // already saved — be honest about how to make it take effect now.
            spacingNote = "The new spacing is saved, but this version of macOS hides which apps own each menu-bar icon, so Prosper can’t relaunch them for you. Log out and back in (or quit and reopen your menu-bar apps) to apply it now."
            return
        }
        // macOS 27+ hosts Apple's own icons itself and lays them out at the system
        // spacing regardless of the override; only third-party icons follow it.
        spacingNote = MenuBarHost.isHosted
            ? "Third-party icons pick up the new spacing as their apps relaunch. Apple’s own icons keep the system spacing on this version of macOS."
            : nil
        relaunching = true
        skipped = []
        MenuBarSpacing.relaunchOwners(apps) { skippedNames in
            skipped = skippedNames
            relaunching = false
        }
    }
}

/// #918 S5: a kit's Settings tab id ("kit" is the pane's own section id, not a settings_sections lookup).
func settingsKitTabID(_ extID: String) -> String { "ext:\(extID)|kit" }

/// #1438: a kit's tab and search title: the pane's own rule (OutsideText.shown, KitManifest.maxTitle); nothing visible
/// left falls back to the extension id as the Extensions list does.
func settingsKitTitle(_ title: String, id: String) -> String {
    let s = OutsideText.shown(title, max: KitManifest.maxTitle)
    return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ExtensionRowText.title("", id: id) : s
}

/// #918 S5: the enabled kit record a selection names, or nil (not a kit tab, or the kit is gone or disabled).
@MainActor
func settingsKitRecord(registry: ExtensionRegistry, selection: String) -> ExtensionRecord? {
    registry.kitRecords.first { settingsKitTabID($0.id) == selection }
}

/// The selection, or General when the sidebar no longer shows it (a vanished ext section or kit, a hidden category).
func settingsHealedSelection(_ selection: String, groups: [(String, [SettingsTab])]) -> String {
    let selection = settingsPaneAlias(selection)
    return groups.contains(where: { $0.1.contains { $0.id == selection } }) ? selection : "general"
}

/// #2012: a renamed pane's old sidebar id opens its new pane (a stored selection, a link or an opener built before).
// shortcut: one entry per renamed pane; drop the ccpool one when nothing older than #2012 is supported.
func settingsPaneAlias(_ selection: String) -> String {
    selection == "ext:com.prosper.ccpool|ccpool" ? AgentPlanLimits.settingsPane : selection
}

/// #918 S5: the kit pane in its Settings tab; one model per shown tab, over the app's KitRuntimes.
struct KitPaneMount: View {
    @StateObject private var model: KitPaneModel

    init(owner: KitRuntimes, extID: String) {
        _model = StateObject(wrappedValue: KitPaneModel(extID: extID, owner: owner))
    }

    var body: some View {
        NeonScroll {
            KitPaneView(model: model, opener: KitPaneOpener(reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
                                                            open: { NSWorkspace.shared.open($0) }))
        }
        .onAppear { model.load() }
    }
}

/// The Settings sidebar's grouped navigation, derived from the live registry.
/// Extracted from the view so launch-time verification can assert ordering
/// without opening a window. "Extension Settings" sits above "More" so user
/// extensions read before the catch-all tail (Analytics / About).
@MainActor
func settingsSidebarGroups(registry: ExtensionRegistry?) -> [(String, [SettingsTab])] {
    // Everything under "Inline Autocomplete" only affects the typing-completion
    // feature and is inert when it's off; the runner/general tabs are separate.
    // Snippets is no longer hardcoded here — the snippets extension contributes
    // its own dynamic "Snippets" tab via [[contributes.settings_sections]].
    var general: [SettingsTab] = [
        SettingsTab(id: "general", title: "General", icon: "gearshape.fill"),
        SettingsTab(id: "shortcuts", title: "Shortcuts", icon: "command"),
        // Window Management is no longer a static tab — it merged into the single
        // window extension's settings section (drag-snap config rides in as that
        // pane's header). Disabling the extension hides the whole section AND, via
        // DragSnapController.windowExtLive, disables the drag-snap feature too.
        SettingsTab(id: "appearance", title: "Appearance", icon: "paintpalette.fill"),
    ]
    if registry != nil {
        general.append(SettingsTab(id: "extensions", title: "Extensions", icon: "puzzlepiece.extension.fill"))
    }
    let autocomplete: [SettingsTab] = [
        SettingsTab(id: "completions", title: "Completions", icon: "text.cursor"),
        SettingsTab(id: "context", title: "Context", icon: "camera.viewfinder"),
        SettingsTab(id: "apps", title: "Apps", icon: "square.grid.2x2.fill"),
        SettingsTab(id: "personalization", title: "Personalization", icon: "person.crop.circle.fill"),
        SettingsTab(id: "statistics", title: "Statistics", icon: "chart.bar.fill"),
    ]
    let agent: [SettingsTab] = [
        SettingsTab(id: "agent", title: "Model", icon: "wand.and.stars"),
        SettingsTab(id: "agent-mcp", title: "MCP Servers", icon: "server.rack"),
        SettingsTab(id: "agent-plugins", title: "Plugins & Hooks", icon: "puzzlepiece.fill"),
        SettingsTab(id: "agent-commands", title: "Commands", icon: "terminal.fill"),
        SettingsTab(id: "agent-personas", title: "Personas", icon: "person.2.fill"),
        SettingsTab(id: "agent-permissions", title: "Permissions", icon: "lock.shield.fill"),
    ]
    let more: [SettingsTab] = [
        SettingsTab(id: "account", title: "Account", icon: "person.badge.key.fill"),
        SettingsTab(id: "sync", title: "Sync", icon: "arrow.triangle.2.circlepath"),
        SettingsTab(id: "analytics", title: "Analytics", icon: "antenna.radiowaves.left.and.right"),
        SettingsTab(id: "about", title: "About", icon: "info.circle.fill"),
    ]
    // Extensions that declare a sidebar-placed settings section each get their
    // own rail entry (id "ext:<extID>|<sectionID>"). See EXTENSION_SETTINGS_SPEC.md.
    var extensionSections: [SettingsTab] = []
    if let registry {
        for (record, section) in registry.settingsSections(placement: "sidebar") {
            extensionSections.append(SettingsTab(
                id: "ext:\(record.id)|\(section.id)",
                title: section.title,
                icon: section.icon ?? record.manifest.extension.icon ?? "puzzlepiece.extension.fill",
                accent: section.accent))
        }
        for record in registry.kitRecords { // #918 S5: one tab per enabled kit, trusted or not
            let meta = record.manifest.extension
            extensionSections.append(SettingsTab(id: settingsKitTabID(record.id), title: settingsKitTitle(meta.title, id: record.id),
                                                 icon: meta.icon ?? "shippingbox.fill"))
        }
    }
    var result: [(String, [SettingsTab])] = [("General", general)]
    // System Stats is its own top-level group (native menu-bar monitors); the
    // pane's master switch gates the whole feature, so it shows regardless.
    result.append(("System Stats", [SettingsTab(id: "system-stats", title: "System Stats", icon: "speedometer", accent: "Stats")]))
    // Volume Mixer is its own top-level group for the same reason: the pane's
    // master switch gates the menu-bar item, so it must show even while off.
    result.append(("Volume Mixer", [SettingsTab(id: "audio-mixer", title: "Volume Mixer", icon: "slider.horizontal.3", accent: "Mixer")]))
    if !extensionSections.isEmpty { result.append(("Extension Settings", extensionSections)) }
    // AI Models sits right AFTER Extension Settings: it manages BOTH the inline and
    // agent models (download/load/RAM/custom), so it must show regardless of which
    // feature master-switch is on, but it's a power-user group — the extensions the
    // user installed read first.
    result.append(("AI Models", [SettingsTab(id: "ai-models", title: "AI Models", icon: "cpu")]))
    // The two feature categories are shown only while their master switch (in
    // General) is on — their tabs are inert otherwise. The switches themselves
    // live in General, so a hidden category is always re-enableable.
    if Preferences.autocompleteEnabled { result.append(("Inline Autocomplete", autocomplete)) }
    if Preferences.agentEnabled { result.append(("Coding Agent", agent)) }
    result.append(("More", more))
    return result
}

// MARK: - Launch-time verification (PROSPER_VERIFY=1)

/// Exercises the real settings code paths headlessly (no window needed), so the
/// sidebar ordering and the bookmarks Full-Disk-Access gate can be verified on a
/// locked / headless display where AppKit windows won't render. Prints to stdout;
/// only reached when PROSPER_VERIFY is set, and AppDelegate exits right after.
@MainActor
enum ProsperVerify {
    static func run(registry passedRegistry: ExtensionRegistry) async {
        print("=== PROSPER_VERIFY ===")

        // When PROSPER_VERIFY_EXT_DIR points at the source `extensions/` tree, load
        // a FRESH registry from it into a throwaway temp userDir (hostVersion 0.0.0
        // forces a clean dev-overwrite). This verifies the edited source, not the
        // stale ~/.config/prosper/extensions a prior real launch seeded — and never
        // mutates the user's real extension store.
        let registry: ExtensionRegistry
        if let src = ProcessInfo.processInfo.environment["PROSPER_VERIFY_EXT_DIR"] {
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("prosper-verify-ext-\(getpid())", isDirectory: true)
            registry = ExtensionRegistry(systemDir: URL(fileURLWithPath: src),
                                         userDir: tmp, hostVersion: "0.0.0",
                                         services: LiveExtensionHostServices.shared, callTimeout: 60)   // #2733
            registry.discover()
            print("verify-source: \(src)")
        } else {
            registry = passedRegistry
        }

        // Bug 2: sidebar group order — "Extension Settings" before "More".
        let order = settingsSidebarGroups(registry: registry).map(\.0)
        print("group-order: \(order.joined(separator: " | "))")
        if let e = order.firstIndex(of: "Extension Settings"), let m = order.firstIndex(of: "More") {
            print("bug2 ext-before-more: \(e < m)")
        } else {
            print("bug2 ext-before-more: MISSING (ext or more absent)")
        }

        // Bug 1a: bookmarks Full Disk Access row gated on the source.safari toggle.
        guard let (_, section) = registry.settingsSection(
            extensionID: "com.prosper.bookmarks", sectionID: "bookmarks") else {
            print("bug1 bookmarks-section: NOT FOUND")
            print("=== END PROSPER_VERIFY ==="); return
        }
        func permNames(safariOn: Bool?) -> [String] {
            let ui = SettingsUI.fromManifest(section) { key in
                guard key == "source.safari", let on = safariOn else { return nil }
                return on ? "true" : "false"
            }
            return ui.sections.flatMap(\.rows).filter { $0.kind == "permission" }
                .map { $0.name ?? $0.title ?? "?" }
        }
        print("bug1a safari-default perms: \(permNames(safariOn: nil))")   // unset → default true
        print("bug1a safari-on      perms: \(permNames(safariOn: true))")
        print("bug1a safari-off     perms: \(permNames(safariOn: false))")

        // Bug 1b: permission control renders via the "permission" row kind (the
        // PermissionRow with the neon label + Open/Re-check buttons).
        let kinds = SettingsUI.fromManifest(section) { _ in nil }
            .sections.flatMap { $0.rows.map(\.kind) }
        print("bug1b row-kinds: \(kinds.joined(separator: ","))")

        // Bug 3: each ext section produces distinct content. The old bug only
        // swapped the title (stale @State `ui` reused across section switches);
        // `pane.id(selection)` now rebuilds the pane per selection so the body
        // below is what the user actually sees after switching.
        for (rec, sec) in registry.settingsSections(placement: "sidebar") {
            let ui = SettingsUI.fromManifest(sec) { key in registry.prefValue(extensionID: rec.id, key: key) }
            let fp = ui.sections.flatMap { $0.rows.map { "\($0.kind)/\($0.key ?? $0.name ?? "-")" } }
            print("bug3 ext:\(rec.id)|\(sec.id) title=\(sec.title) rows=[\(fp.joined(separator: ","))]")
        }

        // ── Part 1: "AI Models" sits immediately after "Extension Settings". ──
        if let e = order.firstIndex(of: "Extension Settings") {
            let after = order.indices.contains(e + 1) ? order[e + 1] : "<none>"
            print("part1 after-ext-settings: \(after)  (expect: AI Models)")
        } else {
            print("part1 after-ext-settings: EXTENSION SETTINGS MISSING")
        }

        // ── Part 2: translate migrated to a Tier-A section (target/source keys),
        // the old [[contributes.settings]] mechanism removed entirely. ──
        if let (_, t) = registry.settingsSection(
            extensionID: "com.prosper.translate", sectionID: "translate") {
            let keys = t.allControls.compactMap { $0.key }
            print("part2 translate: dynamic=\(t.isDynamic) keys=\(keys)  (expect: false, [target, source])")
        } else {
            print("part2 translate: SECTION NOT FOUND")
        }

        // ── Part 3: QuickLinks / QuickDirs are now dynamic (Tier-B) sidebar
        // sections with neon accents, rendering a `records` control via Lua —
        // 1:1 with the retired native panes. Render is read-only (no store writes). ──
        for (ext, secID) in [("com.prosper.quicklinks", "quicklinks"),
                             ("com.prosper.quickdirs", "quickdirs")] {
            guard let (_, sec) = registry.settingsSection(extensionID: ext, sectionID: secID) else {
                print("part3 \(secID): SECTION NOT FOUND"); continue
            }
            print("part3 \(secID): dynamic=\(sec.isDynamic) accent=\(sec.accent ?? "-") placement=\(sec.placement ?? "sidebar")")
            guard let ui = await registry.renderSettingsAsync(extensionID: ext, sectionID: secID) else {
                print("part3 \(secID): Lua render FAILED"); continue
            }
            let inner = ui.sections.first
            let rec = ui.sections.flatMap(\.rows).first { $0.kind == "records" }
            print("part3 \(secID): inner title=\(inner?.title ?? "-") accent=\(inner?.accent ?? "-")")
            if let r = rec {
                print("part3 \(secID): records id=\(r.id) addLabel=\(r.addLabel ?? "-") revealLabel=\(r.revealLabel ?? "-") fieldsTemplate=\(r.fields?.compactMap(\.id) ?? []) recordCount=\(r.records?.count ?? 0)")
            } else {
                print("part3 \(secID): NO records control in rendered tree")
            }
        }

        // ── Part 3b: snippets + bookmarks are now dynamic (Tier-B) too — snippets
        // migrated off the native pane (toggles + records library/collections/ignored
        // + import), bookmarks gained per-browser count badges. Render read-only and
        // dump the row kinds / badges so the host bridge is exercised end-to-end. ──
        for (ext, secID) in [("com.prosper.snippets", "snippets"),
                             ("com.prosper.bookmarks", "bookmarks")] {
            guard registry.settingsSection(extensionID: ext, sectionID: secID) != nil else {
                print("part3b \(secID): SECTION NOT FOUND"); continue
            }
            guard let ui = await registry.renderSettingsAsync(extensionID: ext, sectionID: secID) else {
                print("part3b \(secID): Lua render FAILED"); continue
            }
            for row in ui.sections.flatMap(\.rows) {
                let badge = row.badge.map { " badge=\($0)" } ?? ""
                let recs = row.kind == "records" ? " recordCount=\(row.records?.count ?? 0)" : ""
                print("part3b \(secID): row id=\(row.id) kind=\(row.kind)\(badge)\(recs)")
            }
        }

        // ── Part 5: custom-shortcut targets are de-duplicated (item 2) and the
        // translate fixed shortcut is gated on its extension (item 3). allTargets
        // dedups by commandID; isAvailable(.translate) tracks the ext enabled flag. ──
        let targets = ActivationTarget.allTargets(registry: registry)
        let labels = targets.map(\.label)
        let dupLabels = Dictionary(grouping: labels, by: { $0 }).filter { $0.value.count > 1 }.keys
        print("part5 target-count: \(labels.count)  dup-labels: \(Array(dupLabels))  (expect: [])")
        print("part5 translate-available (ext on): \(ShortcutAction.translate.isAvailable(registry: registry))  (expect: true)")
        try? registry.setEnabled(false, id: "com.prosper.translate")
        print("part5 translate-available (ext off): \(ShortcutAction.translate.isAvailable(registry: registry))  (expect: false)")
        try? registry.setEnabled(true, id: "com.prosper.translate")

        // ── Part 4: disabling an extension dynamically unloads its sidebar
        // section; re-enabling reloads it. settingsSidebarGroups filters on
        // record.enabled, so the rail entry must come and go with the toggle. ──
        func hasTab(_ id: String) -> Bool {
            settingsSidebarGroups(registry: registry).contains { $0.1.contains { $0.id == id } }
        }
        let qlTab = "ext:com.prosper.quicklinks|quicklinks"
        print("part4 quicklinks-tab before: \(hasTab(qlTab))  (expect: true)")
        try? registry.setEnabled(false, id: "com.prosper.quicklinks")
        print("part4 quicklinks-tab disabled: \(hasTab(qlTab))  (expect: false)")
        try? registry.setEnabled(true, id: "com.prosper.quicklinks")
        print("part4 quicklinks-tab re-enabled: \(hasTab(qlTab))  (expect: true)")

        // ── Part 6: drag-snap geometry is pure + screen-relative. SnapZone.at
        // classifies cursor → zone; WindowManager.targetFrame turns zone → frame.
        // Both must be exact since the footprint preview and the final placement
        // share this code (a mismatch = preview lies). AX top-left coords. ──
        let scr = CGRect(x: 0, y: 0, width: 1440, height: 900)      // full frame
        let vis = CGRect(x: 0, y: 25, width: 1440, height: 875)     // minus menu bar
        let m: CGFloat = 8, c: CGFloat = 70
        func zone(_ x: CGFloat, _ y: CGFloat) -> SnapZone? {
            SnapZone.at(cursorAX: CGPoint(x: x, y: y), screenAX: scr, edgeMargin: m, cornerSize: c)
        }
        let z1 = zone(4, 450), z2 = zone(720, 4), z3 = zone(4, 4), z4 = zone(720, 450)
        print("part6 zones: left=\(z1.map { "\($0)" } ?? "nil") top=\(z2.map { "\($0)" } ?? "nil") tl=\(z3.map { "\($0)" } ?? "nil") center=\(z4.map { "\($0)" } ?? "nil")")
        let okZones = z1 == .left && z2 == .top && z3 == .topLeft && z4 == nil
        print("part6 zones-ok: \(okZones)  (expect: true)")
        assert(okZones, "SnapZone.at classification regressed")

        let cur = CGRect(x: 300, y: 300, width: 400, height: 300)   // arbitrary window
        let leftHalf = WindowManager.targetFrame(for: .leftHalf, visible: vis, current: cur)
        let tlQuarter = WindowManager.targetFrame(for: .topLeftQuarter, visible: vis, current: cur)
        let maxF = WindowManager.targetFrame(for: .maximize, visible: vis, current: cur)
        let okFrames = leftHalf == CGRect(x: 0, y: 25, width: 720, height: 875)
            && tlQuarter == CGRect(x: 0, y: 25, width: 720, height: 438)
            && maxF == vis
        print("part6 frames: leftHalf=\(leftHalf) tlQuarter=\(tlQuarter) max=\(maxF)")
        print("part6 frames-ok: \(okFrames)  (expect: true)")
        assert(okFrames, "WindowManager.targetFrame geometry regressed")

        // ── Part 7: Menu Bar Management section contributes with the "Menu Bar"
        // accent and a rebindable reveal shortcut; the section math is unit-tested
        // (MenuBarTests) — here we only assert the declarative section wires up.
        if let (_, sec) = registry.settingsSection(extensionID: "com.prosper.menubar", sectionID: "menubar") {
            print("part7 menubar: accent=\(sec.accent ?? "-")  (expect: Menu Bar)")
            if let ui = await registry.renderSettingsAsync(extensionID: "com.prosper.menubar", sectionID: "menubar") {
                let hasShortcut = ui.sections.flatMap(\.rows).contains {
                    $0.kind == "shortcut" && $0.name == "menuBarToggleHidden"
                }
                print("part7 menubar: reveal-shortcut=\(hasShortcut)  (expect: true)")
            } else {
                print("part7 menubar: Lua render FAILED")
            }
        } else {
            print("part7 menubar: SECTION NOT FOUND")
        }
        // Pure menu-bar math sanity (no AX).
        let mbOK = MenuBarLogic.spacingDefaultsValue(forSpacing: MenuBarSpacing.defaultSpacing) == nil
        print("part7 menubar-math-ok: \(mbOK)  (expect: true)")
        assert(mbOK, "MenuBarLogic spacing math regressed")

        // ── Part 8: settings search index is populated. A zero here means the
        // generated table or the manifest scan produced nothing and the sidebar
        // search field silently finds nothing — invisible in a screenshot. ──
        let extIndex = extensionSettingsIndex(registry: registry)
        print("part8 search-index: native=\(nativeSettingsIndex.count) ext=\(extIndex.count)  (expect: both > 0)")
        print("part8 search 'mixer': \(SettingsSearch.results("mixer", index: nativeSettingsIndex).map(\.paneID))")

        print("=== END PROSPER_VERIFY ===")
    }
}

private extension View {
    /// Keeps the view's size and place; hides it from the eye and from accessibility when `off`.
    @ViewBuilder func hidden(_ off: Bool) -> some View { if off { hidden() } else { self } }
}
