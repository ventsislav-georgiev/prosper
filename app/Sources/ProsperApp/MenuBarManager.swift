import AppKit
import ApplicationServices

/// Ice/Bartender-style menu-bar manager. Owns one divider `NSStatusItem` that
/// acts as the section delimiter. Hiding works by expanding the
/// hidden divider's `length` so every item the user has ⌘-dragged to its LEFT is
/// pushed off the screen edge; revealing collapses it back. This is the only
/// mechanism macOS exposes — there is no API to hide a *chosen* foreign item in
/// place, so section membership is positional (the user assigns it by dragging).
///
/// Hot-path discipline:
///  - show/hide is a single `NSStatusItem.length` assignment (≤ 1 ms, instant).
///  - no enumeration on the hide path: the CGS/AX item list is read only by the
///    spacing relaunch (`MenuBarSpacing.owningApps`), on an explicit button press.
///  - passive `NSEvent` monitors (mouse-leave / outside-click) arm ONLY while the
///    hidden section is revealed, so the idle cost is zero.
@MainActor
final class MenuBarManager: NSObject {
    static let shared = MenuBarManager()

    /// Divider button widths. `expanded` is large enough to push all left-of-it
    /// items past the screen's left edge on any display.
    private enum Lengths {
        static let standard = NSStatusItem.variableLength
    }

    /// Expanded divider width. Windows model (≤ macOS 26): wide enough to push everything
    /// left of it past the screen's left edge, derived from the live primary-display
    /// width (not a fixed 10 000) so it stays correct on ultrawide / Retina-scaled
    /// displays. Hosted model (macOS 27+): just under the room the host lays items out
    /// in, which makes it drop the divider and everything left of it (`MenuBarLogic.dropLength`).
    /// The screen is `NSScreen.main` rather than the divider's `button.window.screen`:
    /// on macOS 27 the button window is a scene token with no reliable screen, and
    /// `main` is the display whose bar shows the frontmost app's menus — the same one
    /// `appMenuRight` measures and `MenuBarAX.layout` reads.
    private func expandedLength(room: CGFloat?) -> CGFloat {
        if MenuBarHost.isHosted {
            return MenuBarLogic.dropLength(room: room ?? MenuBarAX.roomWidth(on: NSScreen.main))
        }
        return (NSScreen.main?.frame.width ?? 2000) + 200
    }
    /// Hosted room the expanded divider was last sized for (#198).
    private var appliedRoom: CGFloat?

    /// Test seams (#980), set by tests only; each default is the expression it replaces. All three are called
    /// on the main actor only (applyDividerLengths, reapplyAfterActivation and scheduleActivationReapply run there).
    /// Hands the debounced work item to a queue (today: the main queue, 0.25 s later).
    var scheduleActivation: (DispatchWorkItem) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: $0) }
    /// The hosted room for a screen (today: the Accessibility-backed MenuBarAX.roomWidth).
    var readRoom: (NSScreen?) -> CGFloat = { MenuBarAX.roomWidth(on: $0) }
    /// The one place the divider length is written (today: the status item's own `length`).
    var setSeparatorLength: (NSStatusItem?, CGFloat) -> Void = { $0?.length = $1 }

    /// The always-visible control item (rightmost of ours). Clicking it toggles the
    /// hidden section. It NEVER expands —
    /// that's the whole fix: a single divider that did double duty as chevron AND
    /// expander rode itself (and Prosper's own icon) off-screen when it expanded, so
    /// nothing was clickable. Splitting the control from the expander (the Ice /
    /// Bartender model) keeps the chevron on screen at all times.
    private var chevron: NSStatusItem?
    /// Empty expanding separator. Sits to the LEFT of the chevron; growing its
    /// `length` pushes every item left of it (the hidden section) off the screen edge.
    private var hiddenSeparator: NSStatusItem?

    /// Transient: is the hidden section currently revealed (separator collapsed)?
    var revealed = false   // internal for tests only (#154)
    private var rehideTimer: Timer?

    /// Set by AppDelegate from the registry (boot + onEnabledChanged). Defaults
    /// true so a reconcile before the registry wires up doesn't suppress setup.
    var menubarExtLive = true

    var isActive: Bool { chevron != nil }

    // MARK: - Lifecycle

    /// Idempotent. Builds the dividers when the feature is live, tears them down
    /// otherwise. Hiding/spacing need NO Accessibility on a windowed menu bar
    /// (CGS only); a hosted bar (macOS 27+) is measured through AX, so `setup()`
    /// asks there.
    func reconcile() {
        ProtectionNotice.shared.reconcile(extensionLive: menubarExtLive)   // #3338: extension off = put back
        if menubarExtLive && MenuBarBridge.available {
            setup()
        } else {
            teardown()
            // Feature off: don't leave a global spacing override stranded system-wide
            // (it would persist with no owner to reset it). Restore the macOS default.
            MenuBarSpacing.apply(spacing: MenuBarSpacing.defaultSpacing)
        }
    }

    private func setup() {
        guard chevron == nil else { return }
        // Apply persisted spacing (no relaunch — takes effect as apps launch).
        MenuBarSpacing.apply(spacing: Preferences.menuBarStore.clampedSpacing)

        // Order matters: the FIRST-created status item is rightmost, later ones appear
        // to its left. We want screen order (left→right):
        //   [hidden items] [hiddenSeparator] [chevron] [visible items]
        // so the chevron (created first) stays right of the expander and is never
        // pushed off-screen when it grows.
        chevron = makeChevron()
        hiddenSeparator = makeSeparator(autosave: "ProsperMenuBarHiddenSeparator", id: "hidden")
        // Drops the removed ordering engine's blobs and the removed second divider's
        // position memory (#132, #398); a no-op from the second launch on.
        Preferences.migrateMenuBarOrderStore()
        for item in [chevron, hiddenSeparator].compactMap({ $0 }) {
            ProsperStatusItems.register(item)
        }

        // Start in the hidden state (separator expanded). A crash can't strand
        // third-party icons off-screen: our status items die with the process, so
        // the OS reflows the menu bar automatically — no persistent off-screen push.
        revealed = false
        // Hosted bars are measured through Accessibility (no CGS windows to read), so
        // hiding itself needs the grant there — ask once when the feature comes up.
        if MenuBarHost.isHosted { PermissionsManager.ensureAccessibilityTrust(prompt: true) }
        applyDividerLengths()
        observeTermination()
        observeScreenChanges()
        observeActivation()
    }

    private func teardown() {
        rehideTimer?.invalidate(); rehideTimer = nil
        for item in [chevron, hiddenSeparator].compactMap({ $0 }) {
            ProsperStatusItems.bar.removeStatusItem(item)
        }
        chevron = nil
        hiddenSeparator = nil
        revealed = false
        if let o = terminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o); terminationObserver = nil
        }
        if let o = screenObserver {
            NotificationCenter.default.removeObserver(o); screenObserver = nil
        }
        if let o = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o); activationObserver = nil
        }
        activationWork?.cancel(); activationWork = nil
        appliedRoom = nil
    }

    /// The always-visible clickable control. A click toggles the hidden section.
    private func makeChevron() -> NSStatusItem {
        let item = ProsperStatusItems.bar.statusItem(withLength: Lengths.standard)
        item.autosaveName = "ProsperMenuBarChevron"
        if let button = item.button {
            button.setAccessibilityIdentifier(MenuBarAX.identifierPrefix + "chevron")
            button.image = Self.chevronImage(Preferences.menuBarStore.chevronStyle.collapsedSymbol)
            button.target = self
            button.action = #selector(toggleHidden)
        }
        return item
    }

    /// Build the divider glyph at standard menu-bar icon metrics. A bare
    /// `NSImage(systemSymbolName:)` renders at the default text point size, so the
    /// `ellipsis`/chevron glyphs sit small and airy inside the item box and read as
    /// extra padding next to neighbouring icons. Pin the point size so the chevron
    /// matches the rest of the bar, then bake transparent padding onto BOTH edges:
    /// AppKit exposes no per-item margin, so without this the divider sits glued to its
    /// neighbour (the Prosper icon) with no breathing room. Padding is symmetric (not
    /// right-only) so the click highlight — which AppKit sizes to the button bounds —
    /// stays centered on the glyph instead of leaving an empty gap to the glyph's right.
    private static func chevronImage(_ symbol: String) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: "Menu Bar")?
            .withSymbolConfiguration(cfg) else { return nil }
        let pad: CGFloat = 6   // per-side
        let padded = NSImage(size: NSSize(width: glyph.size.width + pad * 2, height: glyph.size.height))
        padded.lockFocus()
        glyph.draw(at: NSPoint(x: pad, y: 0), from: .zero, operation: .sourceOver, fraction: 1)   // centered
        padded.unlockFocus()
        padded.isTemplate = true
        return padded
    }

    /// An empty, near-invisible expander. Shows a faint hairline boundary while
    /// REVEALED (so the user can see where to ⌘-drag icons), and rides off-screen
    /// when expanded to hide. It is never the click target — the chevron is.
    private func makeSeparator(autosave: String, id: String) -> NSStatusItem {
        let item = ProsperStatusItems.bar.statusItem(withLength: Lengths.standard)
        item.autosaveName = autosave
        if let button = item.button {
            button.setAccessibilityIdentifier(MenuBarAX.identifierPrefix + id)   // how the hosted fit finds it
            button.attributedTitle = NSAttributedString(
                string: "￨", attributes: [.foregroundColor: NSColor.tertiaryLabelColor])
            // Not interactive: clicks fall through to do nothing rather than toggle.
            button.target = nil
            button.action = nil
        }
        return item
    }

    // MARK: - Show / hide (the hot path)

    /// Collapse/expand the divider to match `revealed`. A single length assignment —
    /// visually instant, no enumeration. Every length change routes through here, so
    /// there are no inline `length =` pokes elsewhere.
    private func applyDividerLengths(room: CGFloat? = nil) {
        defer { updateChevron() }
        if MenuBarHost.isHosted { appliedRoom = room ?? readRoom(NSScreen.main) }
        setSeparatorLength(hiddenSeparator, dividerLengths(room: appliedRoom))
    }

    /// The length `applyDividerLengths` sets, from the live reveal state (#154: the
    /// test seam that pins `revealed` reaching the math).
    func dividerLengths(room: CGFloat?) -> CGFloat {
        MenuBarLogic.dividerLength(revealed: revealed,
                                   standard: Lengths.standard, expanded: expandedLength(room: room))
    }

    @objc func toggleHidden() {
        guard chevron != nil else { return }
        if isActiveSpaceFullscreen { return }   // menu bar is auto-hidden anyway
        setRevealed(!revealed)
    }

    func setRevealed(_ value: Bool) {
        revealed = value
        applyDividerLengths()
        if revealed {
            scheduleRehide()
        } else {
            rehideTimer?.invalidate(); rehideTimer = nil
        }
    }

    private func updateChevron() {
        let style = Preferences.menuBarStore.chevronStyle
        guard let button = chevron?.button else { return }
        let symbol = revealed ? style.revealedSymbol : style.collapsedSymbol
        button.image = Self.chevronImage(symbol)
    }

    /// Re-skin the chevron after a chevron-style change (cheap: one image swap,
    /// no teardown). Called from Settings.
    func refreshChevronStyle() { updateChevron() }

    /// Re-derive the rehide timer after the auto-rehide setting changes WHILE the
    /// section is revealed — turning it off must cancel the pending collapse
    /// (scheduleRehide self-gates on the store flag).
    func refreshRevealBehavior() {
        guard revealed else { return }
        scheduleRehide()
    }

    // MARK: - Auto-rehide

    private func scheduleRehide() {
        rehideTimer?.invalidate()
        // Auto-rehide off: the section stays revealed until the user collapses it
        // (chevron click / shortcut). No timer to arm.
        guard Preferences.menuBarStore.autoRehideEnabled else { rehideTimer = nil; return }
        let secs = TimeInterval(Preferences.menuBarStore.clampedAutoRehide)
        let t = Self.makeRehideTimer(secs) { [weak self] in self?.setRevealed(false) }
        RunLoop.main.add(t, forMode: .default)
        rehideTimer = t
    }

    /// #1637: the rehide timer, built but not scheduled (a row reads its tolerance). A rehide a few tenths late is
    /// not noticed, so 10 % slack lets macOS coalesce the wakeup.
    static func makeRehideTimer(_ secs: TimeInterval, _ fire: @escaping @MainActor @Sendable () -> Void) -> Timer {
        let t = Timer(timeInterval: secs, repeats: false) { _ in MainActor.assumeIsolated { fire() } }
        t.tolerance = secs / 10
        return t
    }

    // MARK: - Spacing

    /// Persist + apply a new spacing (no relaunch). Caller surfaces the relaunch
    /// UI separately.
    func setSpacing(_ spacing: Int) {
        var store = Preferences.menuBarStore
        store.spacing = spacing
        Preferences.menuBarStore = store
        MenuBarSpacing.apply(spacing: store.clampedSpacing)
    }

    // MARK: - Misc

    private var isActiveSpaceFullscreen: Bool {
        // The menu bar auto-hides in fullscreen; revealing the section is a no-op.
        // Cheap heuristic: the main screen's visibleFrame reaches the physical top.
        guard let screen = NSScreen.main else { return false }
        return screen.visibleFrame.height >= screen.frame.height - 1
    }

    private var terminationObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?

    /// Re-apply the divider width when the display layout changes (resolution change,
    /// display attach/detach, sleep/wake). `expandedLength` is display-relative, so
    /// a stale width could under-push items off-screen otherwise.
    private func observeScreenChanges() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                MenuBarManager.shared.applyDividerLengths()
            }
        }
    }

    private var activationObserver: NSObjectProtocol?
    private var activationWork: DispatchWorkItem?

    /// #198: on a notch-less hosted bar the room depends on the frontmost app's menu
    /// width, so re-size the expanded divider after an app switch. Debounced (⌘-Tab
    /// bursts, and the new app's menus need a beat to lay out); the decision is
    /// `MenuBarHost.shouldReapplyDivider`, so notched displays (fixed room) and
    /// windowed bars never get past it.
    private func observeActivation() {
        guard MenuBarHost.isHosted, activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MenuBarManager.shared.scheduleActivationReapply() }
        }
    }

    func scheduleActivationReapply() {
        activationWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.reapplyAfterActivation() }
        }
        activationWork = work
        scheduleActivation(work)
    }

    private func reapplyAfterActivation() {
        activationWork = nil
        guard chevron != nil else { return }
        // Prosper owns no menu bar only while it is an accessory; DockPolicy makes it
        // `.regular` (own menus, own room) while a window is open, so count that like
        // any other app (#198 QA F3).
        let ownFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
            && NSApp.activationPolicy() != .regular
        let anyExpanded = !revealed
        // One AX read of the frontmost app's menu bar per settled switch (none on a
        // notched display); it also keeps `roomWidth`'s last-measurement cache current.
        let room = readRoom(NSScreen.main)
        guard MenuBarHost.shouldReapplyDivider(hosted: MenuBarHost.isHosted, anyDividerExpanded: anyExpanded,
                                               activatedOwnApp: ownFront,
                                               lastRoom: appliedRoom, newRoom: room) else { return }
        applyDividerLengths(room: room)
    }

    private func observeTermination() {
        guard terminationObserver == nil else { return }
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { MenuBarBridge.appTerminated(pid: app.processIdentifier) }
        }
    }
}
