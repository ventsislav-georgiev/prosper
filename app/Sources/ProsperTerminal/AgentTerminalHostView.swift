import AppKit
import GhosttyKit   // #2482: ghostty_surface_read_text for the one-read viewport (readViewport)
import GhosttyTerminal
import ProsperDCH
import UniformTypeIdentifiers

// #2697 (docs/prosper-as-library.md section 3 step 6, phase 6c): the libghostty screen, the host view and the slot moved
// here from the app (AgentWindow/AgentTerminal.swift). What the view needs of its host reaches it through the owner,
// overlay and row-drop protocols and the instance hooks below, each inert by default; Prosper fills them in the app's
// AgentTerminalHostView.make.

// MARK: - The renderer

/// libghostty's host-managed backend. Its parser runs on its own queue; past 4 MiB unparsed it
/// reports a backlog and the controller stops draining until it falls to 1 MiB.
@MainActor
package final class AgentGhosttyScreen: AgentTerminalScreen {
    package let session: InMemoryTerminalSession
    /// #1615: the surfaces this screen went into. A second is a fresh, empty grid on a session the first one parsed.
    package var mounts = 0

    package init(_ events: AgentTerminalScreenEvents) {
        session = InMemoryTerminalSession(write: events.write,
                                          resize: { events.resize(Int($0.columns), Int($0.rows)) })
        session.setOutputBacklogHandler(highWater: 4 << 20, lowWater: 1 << 20, events.backlog)
    }

    package func feed(_ bytes: [UInt8]) { session.receive(Data(bytes)) }
}

// MARK: - What the view asks of its host

/// The pane's controller as the view calls it (Prosper: AgentTerminalController). The view holds it weakly; none: every
/// call is skipped, as for a kept surface whose owner was taken away.
@MainActor package protocol AgentTerminalHostOwner: AnyObject {
    var key: AgentSessionKey? { get }
    var remoteHost: String? { get }
    /// A focus asked for before the view was in a window or the client was live.
    var focusPending: Bool { get }
    /// The pane is its window's focused pane.
    var paneFocused: () -> Bool { get }
    /// Every focus the wrapper hands libghostty for this surface (rows record it).
    var focusSent: ((Bool) -> Void)? { get }
    /// A font binding action for the surface ("set_font_size:<n>").
    var fontAction: @MainActor (AgentTerminalHostView?, String) -> Void { get }
    func followFocus()
    func focus()
    func focusIn()
    func remount(_ s: AgentTerminalScreen)
    func liveResizeStarted()
    func liveResizeEnded()
    func gridChanged(cols: Int, rows: Int, generation: Int?)
    func commandK()
    func open(_ link: String)
    func input(_ bytes: [UInt8])
    func clipboardWriteAllowed() -> Bool
    func searchTotal(_ n: Int?)
    func searchSelected(_ n: Int?)
    /// #3173: an image pasted or dropped into a session of another Mac (`remoteHost`).
    func sendImage(_ image: RemoteImage.Source)
    /// #3309: any other file, or several, dropped or pasted there.
    func sendFiles(_ files: RemoteFiles.Source)
    /// Escape: true when an image or files were on its way there and is stopped.
    func stopImage() -> Bool
}
extension AgentTerminalHostOwner {
    package func sendImage(_ image: RemoteImage.Source) {}
    package func sendFiles(_ files: RemoteFiles.Source) {}
    package func stopImage() -> Bool { false }
}

/// An overlay over the whole grid (Prosper: the X-ray ref marks, XrayGridMarksView): hit testing passes through it and it
/// never sizes the view or the pty. The view tells it what it needs to follow the grid and the keys.
@MainActor package protocol AgentTerminalHostOverlay: NSView {
    /// The view it lies over (once, at the view's init).
    func attach(to host: AgentTerminalHostView)
    /// New bytes drawn, or (`resized`) new cells.
    func output(resized: Bool)
    /// A scroll moved the rows under it.
    func hideCommand()
    /// A plain Esc: true when it took it (a card closed), so the key goes no further.
    func escape() -> Bool
    /// A Command-down at a top-left point: true when it took the click (a card pinned), so the click goes no further.
    func pin(at p: CGPoint) -> Bool
    /// Command pressed or released over the focused pane.
    func command(_ down: Bool)
}

/// A row dragged from the host's own list onto the terminal (Prosper: AgentWindowModel's pane drop). Each answer is in
/// the view's top-left space and size.
@MainActor package protocol AgentTerminalRowDrop: AnyObject {
    func dropOver(_ pane: UUID, at p: CGPoint, in size: CGSize, token: String?) -> Bool
    func dropExit(_ pane: UUID)
    func drop(_ token: String, into pane: UUID, at p: CGPoint, in size: CGSize) -> Bool
}

/// #1724: a link-shaped token on a viewport line: its text and its cells (a wide character takes two).
package struct AgentTerminalLinkToken: Equatable, Sendable {
    package let text: String
    package let col: Int
    package let cells: Int

    package init(text: String, col: Int, cells: Int) {
        self.text = text
        self.col = col
        self.cells = cells
    }
}

// MARK: - The view

/// libghostty's clipboard confirmation (its init is internal), as the host view uses it.
@MainActor package protocol AgentClipboardRequest {
    var kind: TerminalClipboardRequestKind { get }
    var contents: String { get }
    func respond(allow: Bool)
}
extension TerminalClipboardConfirmationRequest: AgentClipboardRequest {}

/// GhosttyTerminal's AppKit view with the host's seams: copy, paste and OSC 52 through the
/// pasteboard seam (libghostty's own clipboard paths are turned off in `TerminalLook.configuration`), links
/// through the owner's open, find, focus and live resize to the owner.
package final class AgentTerminalHostView: AppTerminalView, TerminalSurfaceLifecycleDelegate,
    TerminalSurfaceClipboardConfirmationDelegate, TerminalSurfaceOpenURLDelegate, TerminalSurfaceSearchDelegate,
    TerminalSurfaceGridResizeDelegate, TerminalSurfaceFocusDelegate, TerminalSurfaceTitleDelegate {
    /// The pane's controller (the app reads and sets it as `owner`).
    package weak var hostOwner: (any AgentTerminalHostOwner)?
    /// Public only through the lifecycle delegate.
    package private(set) var surface: TerminalSurface?
    /// #2482: the screen `surface` draws (the one installed when it attached); readViewport reads only that one.
    private weak var surfaceScreen: AgentGhosttyScreen?
    /// #2482: the one-read attempts readViewport made (each one take of the surface's renderer lock), and those that fell
    /// back to the per-row read (rows count them).
    package private(set) var viewportReads = 0
    package private(set) var viewportFallbacks = 0
    /// Where copy, paste and an allowed OSC 52 write go. Default: a private pasteboard of this process, never the
    /// general one (the host hands in its own).
    package var pasteboard: () -> NSPasteboard = { AgentTerminalHostView.privatePasteboard }
    package static let privatePasteboard = NSPasteboard.withUniqueName()
    /// The ghostty app; tests hand in their own and drop it (its config file goes with it). Default: one made on the
    /// default look.
    package var look: () -> TerminalController = { AgentTerminalHostView.plainController }
    package static let plainController = TerminalLook.make(TerminalLook())
    /// The look a show or a retheme applies (Prosper: its theme and Settings, AgentTerminalLook.current).
    package var currentLook: @MainActor () -> TerminalLook = { TerminalLook() }
    /// The font size a new surface is shown with and a retheme moves to (Prosper: Settings or 12 x the UI scale).
    package var fontPoints: @MainActor () -> Double = { 12 }
    private weak var installed: AgentGhosttyScreen?
    private var wanted: AgentGhosttyScreen?

    /// `overlay` lies over the whole grid (nil: none).
    package init(frame: NSRect, overlay: (any AgentTerminalHostOverlay)?) {
        self.overlay = overlay
        super.init(frame: frame)
        delegate = self
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Terminal")
        if let overlay {
            overlay.frame = bounds   // #1559: over the whole grid, hitTest nil; it never sizes the view or the pty
            overlay.attach(to: self)
            addSubview(overlay)
        }
    }

    /// #1559 (X-T a): the overlay over the grid (Prosper: the ref marks, XrayGridMarks.swift).
    package let overlay: (any AgentTerminalHostOverlay)?

    /// #2326 (QA v1099 INFO-3): while the host covers its window (Prosper: Stats) the terminal leaves the accessibility
    /// tree outright (no element, no children, hidden), not by SwiftUI's opacity 0 alone; it comes back as the cover goes.
    package var coveredBy: @MainActor (NSWindow?) -> Bool = { _ in false }
    package var statsHidden: Bool { coveredBy(window) }
    package override func isAccessibilityElement() -> Bool { !statsHidden && super.isAccessibilityElement() }
    package override func isAccessibilityHidden() -> Bool { statsHidden || super.isAccessibilityHidden() }
    package override func accessibilityChildren() -> [Any]? { statsHidden ? [] : super.accessibilityChildren() }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows `screen` (a new attach rebuilds the surface: a fresh grid). Waits for a window, so a view
    /// rendered without one (an offscreen hosting view) never starts libghostty.
    package func show(_ screen: AgentGhosttyScreen?) {
        wanted = screen
        guard let window, let screen, screen !== installed else { return }
        TerminalLook.backing = window.backingScaleFactor   // #2065: the 1x thickening of the screen it opens on
        TerminalLook.refresh(look(), currentLook())
        installed = screen
        screen.mounts += 1
        viewportText = { [weak self, weak screen] in MainActor.assumeIsolated { screen.flatMap { self?.readViewport($0) } } }
        // The backend first: a controller set while the options still name `.exec` (the default)
        // would build a surface that runs a login shell.
        let size = fontPoints()
        fontShown = size
        configuration = TerminalSurfaceOptions(backend: .inMemory(screen.session), fontSize: Float(size), context: .window)
        if controller !== look() { controller = look() }
        if screen.mounts > 1 { hostOwner?.remount(screen) }
    }

    /// #891: the theme generation and the font size this view last took (nil before its first update).
    private var themed: Int?
    package private(set) var fontShown: Double?

    /// #891: a theme, accent, appearance or UI-size change on the open window (Prosper: from updateNSView, with its
    /// ThemeStore generation). The surface stays (no new configuration, no attach, no detach): an installed one re-takes
    /// the look's colours (the reconfigure show runs), and a changed font size (12 x scale unless the user zoomed) goes as
    /// one "set_font_size", the action Command-plus sends, so libghostty resizes the grid through its normal resize path,
    /// once. The first call only records; nothing installed: no colours (the next show reads them).
    package func retheme(_ generation: Int) {
        defer { themed = generation }
        if fontShown == nil { fontShown = fontPoints() }
        guard let last = themed, last != generation else { return }
        if installed != nil { TerminalLook.refresh(look(), currentLook()) }
        let size = fontPoints()
        guard size != fontShown else { return }
        fontShown = size
        hostOwner?.fontAction(self, "set_font_size:\(Float(size))")
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // #1559: the focused pane's follow starts with its terminal in a window, so refs are there before the first
        // Cmd-click (it replaces #1357's ref cache read, which needed the session's transcript)
        hostOwner?.followFocus()
        show(wanted)
        if hostOwner?.focusPending == true { hostOwner?.focus() }
        // #2058: back in the window it left with the keys, in the same pass, while nothing else took them: they stay here.
        // #2272: or moved by a slot's hold holding them, however many turns its new slot took to reach the window.
        // #2272 r2: the root hosting view holding them is nobody either: SwiftUI parks its focus there (the X-ray drawer's
        // .focusable(), or none) when the start's form field leaves a key window. A field editor or another view keeps them.
        if let w = window, keysLeft == ObjectIdentifier(w) || keysCarried,
           w.firstResponder === w || w.firstResponder === w.contentView, !keysElsewhere(w) {
            takeKeys(self)
        }
        keysLeft = nil
        keysCarried = false
    }

    /// The window's own keys are elsewhere on purpose (Prosper: its sidebar has them): a returning view takes none.
    package var keysElsewhere: @MainActor (NSWindow) -> Bool = { _ in false }
    /// The keys into this view within its window, never ordering it front or making it key (Prosper: AgentsNSWindow.focus).
    package var takeKeys: @MainActor (NSView) -> Void = { _ = $0.window?.makeFirstResponder($0) }

    /// #2272: a slot's hold moved this view, holding the keys, into a slot not yet in a window (SwiftUI builds the row's
    /// slot before it inserts it): the keys come back when it lands, unless something took them meanwhile. No turn limit.
    package var keysCarried = false

    /// #2058: the window this view left as its first responder: a SwiftUI branch flip (a started session's pane to its
    /// landed row's) re-parents it into a new slot, which drops the keys. Kept for that one pass only. An identity, not a
    /// weak ref: a closing window's views leave it while it deallocates, and a weak ref to it then aborts.
    private var keysLeft: ObjectIdentifier?

    package override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow !== window, let w = window, w.firstResponder === self else { return }
        keysLeft = ObjectIdentifier(w)
        DispatchQueue.main.async { [weak self] in self?.keysLeft = nil }   // a form shown meanwhile never gets them back later
    }

    /// #2065: a move to a screen of another scale (Retina to a 1x display and back). The wrapper re-applies the content
    /// scale and the pixel grid itself (AppTerminalView+Lifecycle viewDidChangeBackingProperties); this follows the 1x
    /// thickening, one reconfigure of the shared app when it flips (the other panes see it flipped already).
    package override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let b = window?.backingScaleFactor else { return }
        let flips = TerminalLook.thicken(b) != TerminalLook.thicken(TerminalLook.backing)
        TerminalLook.backing = b
        if flips { TerminalLook.refresh(look(), currentLook()) }
    }

    package override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()   // the wrapper hands libghostty focus true here, key window or not
        if ok, window?.isKeyWindow == true { hostOwner?.focusIn() }
        if !libghosttyFocus(responder: ok) { unfocusSurface() }   // #1656: a window that is not key, or not the focused pane
        return ok
    }

    /// #1656 (operator 2026-11-19): libghostty focus (a solid blinking cursor; without it Ghostty's hollow, steady box)
    /// exactly while the window is key, this is its focused pane and this view is the first responder. The wrapper sends
    /// it on first responder in and out and on the window's key change (AppTerminalView+Lifecycle.swift); this view adds
    /// the two it misses: a first responder in a window that is not key, and a new surface (libghostty starts focused).
    private func libghosttyFocus(responder: Bool) -> Bool {
        responder && window?.isKeyWindow == true && hostOwner?.paneFocused() != false
    }

    /// #1656: focus false through the wrapper's own call (its resign hook runs core.setFocus(false); NSView's answers yes
    /// and changes nothing): the responder chain, the grid and the pty stay as they are.
    /// Hosted through the wrapper's TerminalViewRepresentable instead, this would also flip its FocusState (QA R1656 n3).
    /// #1813: through the wrapper's window-key handler (core.setFocus(false) only), as refocusSurface since #1805: the
    /// NSView resign on a view that stays first responder in a key window is beta.43's typing bug. The handler ignores
    /// the window, so a view with none goes the same way. Handler missing (a wrapper update): the old resign, so the pane
    /// still loses its solid caret; the #1813 row then goes red.
    private func unfocusSurface() {
        guard responds(to: Self.resignKey) else {
            surfaceResigns += 1
            _ = super.resignFirstResponder()
            return
        }
        _ = perform(Self.resignKey, with: Notification(name: NSWindow.didResignKeyNotification, object: window))
    }
    /// #1805: NSView resigns run by unfocusSurface (rows: a refocus runs none; #1813: nor an unfocus).
    package private(set) var surfaceResigns = 0

    /// #1803: a focus false then true, so libghostty writes the program its focus-out then focus-in itself; only while the
    /// surface holds libghostty focus (#1656). The responder chain stays.
    /// #1805: through the wrapper's window-key handlers (core.setFocus only), the pair an app switch sends. beta.43 ran the
    /// NSView resign and become on the first responder itself, outside makeFirstResponder; typing then stopped reaching
    /// every session until an app switch. Handlers missing (a wrapper update): no re-send rather than the old pair.
    package func refocusSurface() {
        guard libghosttyFocus(responder: window?.firstResponder === self), let window,
              responds(to: Self.resignKey), responds(to: Self.becomeKey) else { return }
        _ = perform(Self.resignKey, with: Notification(name: NSWindow.didResignKeyNotification, object: window))
        _ = perform(Self.becomeKey, with: Notification(name: NSWindow.didBecomeKeyNotification, object: window))
    }
    /// AppTerminalView+Lifecycle.swift's @objc observers (internal to GhosttyTerminal, so by name).
    package static let resignKey = Selector(("windowDidResignKey:")), becomeKey = Selector(("windowDidBecomeKey:"))

    package func terminalDidChangeFocus(_ focused: Bool) { hostOwner?.focusSent?(focused) }

    package override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        hostOwner?.liveResizeStarted()
    }

    package override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        hostOwner?.liveResizeEnded()
    }

    /// #1477: the mouse path a pane's wheel takes (libghostty's `sendMouseScroll`); rows record it.
    package var mouseWheel: ((NSEvent) -> Void)?

    /// #1644 (operator 2026-11-19): the wheel scrolls the pane under the pointer, focused or not, and never moves focus
    /// (was #1477 7.6: an unfocused pane's became scroll_page_lines, which left a program's own scrolling still). Its
    /// point goes to libghostty first: an unfocused pane's moves never reach it (mouseMoved below), so after a focus
    /// switch the wheel went to a stale point and did nothing until the mouse moved. In ?1002/?1003 that move also
    /// writes one motion report at the wheel point (the operator's rule: the wheel reports to that program).
    package override func scrollWheel(with event: NSEvent) {
        overlay?.hideCommand()   // #1952: a scroll moves the rows under the command pill
        super.mouseMoved(with: event)
        if let mouseWheel { mouseWheel(event) } else { super.scrollWheel(with: event) }
    }

    /// R1477b-m1 (7.6): an unfocused pane's buttons, motion and exit never reach libghostty: GhosttyTerminal's
    /// AppTerminalView+Input.swift sends a mouse report (?1000-?1003) and its right and other downs make the view first
    /// responder. The window's first-click rule (AgentsNSWindow.sendEvent) already swallows a focusing down; this is the
    /// second guard. No owner, or the focused pane: libghostty as before.
    private var unfocused: Bool { hostOwner?.paneFocused() == false }
    package override func rightMouseDown(with event: NSEvent) { if !unfocused { super.rightMouseDown(with: event) } }
    package override func rightMouseUp(with event: NSEvent) { if !unfocused { super.rightMouseUp(with: event) } }
    package override func rightMouseDragged(with event: NSEvent) { if !unfocused { super.rightMouseDragged(with: event) } }
    package override func otherMouseDown(with event: NSEvent) { if !unfocused { super.otherMouseDown(with: event) } }
    package override func otherMouseUp(with event: NSEvent) { if !unfocused { super.otherMouseUp(with: event) } }
    package override func otherMouseDragged(with event: NSEvent) { if !unfocused { super.otherMouseDragged(with: event) } }
    package override func mouseMoved(with event: NSEvent) { if !unfocused { super.mouseMoved(with: event) } }
    package override func mouseDragged(with event: NSEvent) { if !unfocused, !pinnedDown { super.mouseDragged(with: event) } }
    package override func mouseExited(with event: NSEvent) { if !unfocused { super.mouseExited(with: event) } }

    /// The letter a Command chord types (Prosper: AgentsNSWindow.chordLetter, which knows the Dvorak - QWERTY Command
    /// layout). Default: the key's characters without modifiers.
    package var chordLetter: @MainActor (NSEvent) -> String? = { $0.charactersIgnoringModifiers?.lowercased() }

    /// #1566 (spec 5.7): Command-K in the focused pane (the window's first responder: a key equivalent visits every
    /// view) is the owner's clear; every other key equivalent goes to libghostty as before.
    package override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, window?.firstResponder === self, let owner = hostOwner,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command],
           chordLetter(event) == "k" {
            owner.commandK()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Every keystroke into the terminal, before anything else (Prosper: #1625/#1630, it ends the X-ray recap strip).
    package var keyTyped: @MainActor () -> Void = {}

    /// #1568: a plain Esc while a card is up closes it (the overlay's escape) and goes no further; with no card it
    /// goes on to libghostty and the pty as before.
    package override func keyDown(with event: NSEvent) {
        if stopsImage(event) { keyTyped(); return }
        keyTyped()   // an Esc that closes a card too
        if event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           overlay?.escape() == true {
            return
        }
        passedKey?(event)
        super.keyDown(with: event)
    }

    /// #3173: Esc stops an image on its way to another Mac and goes no further, nor do its repeats and its release.
    private func stopsImage(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53 else { return false }
        if event.isARepeat, imageEscape { return true }
        imageEscape = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            && hostOwner?.stopImage() == true
        return imageEscape
    }

    /// The Esc held down stopped an image.
    private var imageEscape = false
    package override func keyUp(with event: NSEvent) {
        if event.keyCode == 53, imageEscape { imageEscape = false; return }
        super.keyUp(with: event)
    }

    /// Tests: each key handed on to libghostty (keyDown); nil in the product.
    package var passedKey: ((NSEvent) -> Void)?

    // MARK: #1357 (P9): a Cmd-click on a ref on the grid

    /// The grid as libghostty last laid it out (terminalDidResize): a click's cell.
    package var gridMetrics: TerminalGridMetrics?
    /// The viewport's text, one line per row (rows hand in their own).
    package var viewportText: () -> String? = { nil }
    /// Refs are drawn and clickable at all (Prosper: X-ray's gate B, XrayRefLink.decorate). Default: no.
    package var refsShown: @MainActor () -> Bool = { false }
    /// The card for the ref at a cell (window, session, the cell's line, its column); true when one opened. Rows record
    /// it. Default: none.
    package var openRef: @MainActor (NSWindow?, AgentSessionKey, String, Int) -> Bool = { _, _, _, _ in false }
    /// The link-shaped token at a column of a viewport line (Prosper: AgentTerminalFileLink.token). Default: none.
    package var linkToken: @MainActor (Int, String) -> AgentTerminalLinkToken? = { _, _ in nil }
    /// The padding the pane's config applies (window-padding-x and -y, points; padding balance off): the grid's top-left
    /// when the surface cannot say (no surface yet, and the marks' underlines).
    package static let gridOrigin = CGPoint(x: TerminalLook.paddingX, y: TerminalLook.paddingY)
    /// Tests: the cell under a top-left point instead of the surface's; nil in the product (#1682).
    package var cellAt: ((CGPoint) -> (col: Int, row: Int)?)?

    /// #1682: the cell under a top-left point as libghostty's surface maps it (its own padding, whatever the config
    /// said); nil before the surface has a first frame. viewportCell flips y itself (surface top-left from view y).
    package func surfaceCell(at p: CGPoint) -> (col: Int, row: Int)? {
        guard p.x.isFinite, p.y.isFinite, bounds.height.isFinite,
              let c = viewportCell(at: NSPoint(x: p.x, y: bounds.height - p.y)) else { return nil }
        return (c.column, c.row)
    }

    /// The cell (column, row) under a top-left point, nil off the grid. Every value is checked before Int() (an event's).
    package static func cell(at p: CGPoint, _ g: TerminalGridMetrics, scale: CGFloat,
                             origin: CGPoint = gridOrigin) -> (col: Int, row: Int)? {
        guard scale > 0, g.cellWidthPixels > 0, g.cellHeightPixels > 0 else { return nil }
        let x = (p.x - origin.x) / (CGFloat(g.cellWidthPixels) / scale)
        let y = (p.y - origin.y) / (CGFloat(g.cellHeightPixels) / scale)
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < CGFloat(g.columns), y < CGFloat(g.rows) else { return nil }
        return (Int(x), Int(y))
    }

    /// A Cmd-click on the focused pane: the ref under it opens its card. The click still goes on to libghostty and the
    /// program (operator 2026-11-10, spec X-T mutant 10: Prosper takes no click); an unfocused pane's down never gets here.
    /// #1701 (operator 2026-11-20: "when i use cmd, you know it is intentional, so clicking will keep the xray window
    /// open, instead of opening me a link"): a Cmd-down on a mark pins its card and goes no further, nor does its up or
    /// drag, so libghostty opens no link (it opens on the up) and the program gets no click. Elsewhere as before.
    /// #1724 (operator 2026-11-20): while the program reports the mouse (Claude Code) libghostty gives a Cmd click to the
    /// program and links only with Shift; a Cmd-down (no Shift) on a link Prosper sees (capturedLink) opens it here and
    /// goes no further, the same as a pin. Every other click goes on as before.
    /// #1901 (operator 2026-11-23): Cmd+Shift on a mark that is a link opens the link: with Shift held Prosper takes no part
    /// (no pin, no refClick, no link read): the down and its up go to libghostty, which takes the click from a program that
    /// reports the mouse (Shift) and opens an OSC 8 or URL link on the up through open_url (terminalDidRequestOpenURL, open).
    package override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), !event.modifierFlags.contains(.shift), !unfocused {
            let p = convert(event.locationInWindow, from: nil)
            let q = CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
            if overlay?.pin(at: q) == true {
                pinnedDown = true
                return
            }
            if let link = capturedLink(at: q) {
                pinnedDown = true
                hostOwner?.open(link.text)
                return
            }
            refClick(at: q)
        }
        passedClick?(event)
        super.mouseDown(with: event)
    }

    package override func mouseUp(with event: NSEvent) {
        if pinnedDown { pinnedDown = false; return }
        passedClick?(event)
        super.mouseUp(with: event)
    }

    /// #1701: the down pinned a card (#1724: or opened a link); its up and drags stop here.
    package private(set) var pinnedDown = false
    /// Tests: each left down and up handed on to libghostty; nil in the product.
    package var passedClick: ((NSEvent) -> Void)?

    /// Command pressed or released over the focused pane (the first responder gets flagsChanged): #1724's link underline
    /// follows it (#1926: no card hover). Then libghostty as before.
    package override func flagsChanged(with event: NSEvent) {
        overlay?.command(event.modifierFlags.contains(.command))
        super.flagsChanged(with: event)
    }

    /// #1724: the program has mouse reporting on (libghostty's surface); rows hand in their own.
    package lazy var mouseCaptured: @MainActor () -> Bool = { [weak self] in self?.surface?.isMouseCaptured ?? false }
    /// #1724: viewport reads for a link (counted by rows: one per cell the Command pointer enters, never one per move).
    package private(set) var linkReads = 0

    /// #1724: the link-shaped token under a top-left point while the program reports the mouse; nil otherwise (no
    /// capture, the unfocused pane, no grid, or no link there), so libghostty's own links stay as they are. By shape only:
    /// a path is checked on disk only when clicked (open, off main). A remote session's path is never a link here.
    package func capturedLink(at p: CGPoint) -> AgentTerminalLinkToken? {
        guard !unfocused, mouseCaptured(), let c = gridCell(at: p) else { return nil }
        linkReads += 1
        let lines = (viewportText() ?? "").components(separatedBy: "\n")
        guard c.row < lines.count, let t = linkToken(c.col, lines[c.row]) else { return nil }
        let web = ["http://", "https://", "mailto:"].contains { t.text.lowercased().hasPrefix($0) }
        return web || hostOwner?.remoteHost == nil ? t : nil
    }

    /// The grid cell under a top-left point: the rows' seam, else libghostty's surface (#1682), else the config padding.
    package func gridCell(at p: CGPoint) -> (col: Int, row: Int)? {
        guard let g = gridMetrics else { return nil }
        if let cellAt { return cellAt(p) }
        return surfaceCell(at: p) ?? Self.cell(at: p, g, scale: window?.backingScaleFactor ?? 2)
    }

    /// The ref under top-left point `p` of the session's grid opens its card (#1568: a remote row's too). False: refs
    /// off (gate B), no owner or session, no grid yet, off the grid, or no ref there.
    @discardableResult
    package func refClick(at p: CGPoint) -> Bool {
        guard refsShown(), let owner = hostOwner, let key = owner.key, let c = gridCell(at: p) else { return false }
        let lines = (viewportText() ?? "").components(separatedBy: "\n")
        guard c.row < lines.count else { return false }
        return openRef(window, key, lines[c.row], c.col)
    }

    // MARK: #1492 (QA m1): a sidebar row dragged over the terminal

    /// The host's model and pane this terminal is drawn in (Prosper: AgentPaneArea's environment); nil outside a pane.
    package weak var dropTarget: (any AgentTerminalRowDrop)?
    package var dropPane: UUID?
    /// The pasteboard type of the host's own rows (Prosper: .agentRow); nil: no row drop, libghostty's drop only.
    package private(set) var rowType: NSPasteboard.PasteboardType?
    /// Tests: each drop handed on to libghostty's own drop (it pastes); nil in the product.
    package var pastedDrop: ((any NSDraggingInfo) -> Void)?

    /// Takes the host's rows of `type` as drops besides libghostty's own types.
    package func acceptRows(_ type: NSPasteboard.PasteboardType) {
        rowType = type
        // #1492: libghostty's own types and a row's; #3309: and a promised file, which gets a line in a session of another Mac.
        registerForDraggedTypes(registeredDraggedTypes + [type] + RemoteFiles.promised.map { .init($0) })
    }

    /// A row's drag over a terminal in a pane: the model, the pane and the point in the terminal's top-left space. Nil
    /// (any other drag, or no pane): libghostty's drop as before (files, links, text and images paste).
    private func rowDrop(_ s: any NSDraggingInfo) -> (any AgentTerminalRowDrop, UUID, CGPoint)? {
        guard let m = dropTarget, let pane = dropPane, let rowType,
              s.draggingPasteboard.availableType(from: [rowType]) != nil
        else { return nil }
        let p = convert(s.draggingLocation, from: nil)
        return (m, pane, CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y))
    }

    /// The row's token on the drag's pasteboard ("" none).
    private func rowToken(_ s: any NSDraggingInfo) -> String {
        guard let rowType else { return "" }
        return s.draggingPasteboard.data(forType: rowType).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// #3309: a file over a session of another Mac, a promised one too.
    private func farFiles(_ s: any NSDraggingInfo) -> Bool {
        hostOwner?.remoteHost != nil && RemoteFiles.isIn(s.draggingPasteboard)
    }

    /// #2275: a zone whose drop changes nothing is refused ([]): no indicator, no drop cursor.
    package override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard case let (m, pane, p)? = rowDrop(sender) else { return farFiles(sender) ? .copy : super.draggingEntered(sender) }
        return m.dropOver(pane, at: p, in: bounds.size, token: rowToken(sender)) ? .copy : []
    }

    package override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard case let (m, pane, p)? = rowDrop(sender) else { return farFiles(sender) ? .copy : super.draggingUpdated(sender) }
        return m.dropOver(pane, at: p, in: bounds.size, token: rowToken(sender)) ? .copy : []
    }

    /// Only this pane's indicator goes. No super: libghostty keeps no drag state and NSView need not implement it.
    package override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if let dropPane { dropTarget?.dropExit(dropPane) }
    }

    package override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if case let (m, pane, p)? = rowDrop(sender) {
            return m.drop(rowToken(sender), into: pane, at: p, in: bounds.size)
        }
        // #3173: one image on a session of another Mac: a path of this Mac means nothing there.
        if hostOwner?.remoteHost != nil, let image = RemoteImage.source(sender.draggingPasteboard, dropped: true) {
            hostOwner?.sendImage(image)
            return true
        }
        // #3309: before libghostty, which types the path of any other file. A promised one and a link slide back.
        if hostOwner?.remoteHost != nil, let files = RemoteFiles.source(sender.draggingPasteboard) {
            hostOwner?.sendFiles(files)
            return files != .promised && files != .link
        }
        // Nor may libghostty save several pictures here and type where: links and texts only.
        acceptsFileDrops = hostOwner?.remoteHost == nil
        defer { acceptsFileDrops = true }
        pastedDrop?(sender)
        return super.performDragOperation(sender)
    }

    /// #3309: the paths of sent files, as a local drop types them (libghostty's own call for it): one paste, bracketed when
    /// the program asked. False: the surface does not draw `screen` (none yet, or a switch before the new one attached).
    package func pastePaths(_ text: String, on screen: (any AgentTerminalScreen)?) -> Bool {
        guard let installed, screen === installed, surfaceScreen === installed, let surface else { return false }
        return surface.pasteWithProtection(text: text)
    }

    // MARK: Pasteboard (⌘C/⌘V/⌘A arrive through the Edit menu)

    @IBAction package override func copy(_ sender: Any?) {
        guard let text = surface?.readSelection(), !text.isEmpty else { return }
        let pb = pasteboard()
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Text goes in sanitized (bracketed when the program asked); an image with no text sends ^V,
    /// so a local Claude Code reads the Mac clipboard itself, as it does under Ghostty. #3173: in a session of another Mac
    /// an image (a copied file too) goes onto that Mac's clipboard first; the owner sends the ^V. #3309: other files go there too.
    /// QA #681 INFO-6 (decided: left as is): no multi-line paste confirm. Ghostty asks before a paste with a
    /// new line into a program without bracketed paste; Prosper's terminal hosts Claude Code and login
    /// shells, which set 2004, so `surface.paste(text:)` sends without libghostty's paste protection.
    @IBAction package override func paste(_ sender: Any?) {
        let pb = pasteboard()
        if hostOwner?.remoteHost != nil, let image = RemoteImage.source(pb) {
            hostOwner?.sendImage(image)
        } else if hostOwner?.remoteHost != nil, let files = RemoteFiles.source(pb) {   // #3309
            hostOwner?.sendFiles(files)
        } else if let text = pb.string(forType: .string) {
            let clean = Self.pasteText(text)
            if !clean.isEmpty { surface?.paste(text: clean) }
        } else if pb.canReadItem(withDataConformingToTypes: [UTType.image.identifier]) {
            hostOwner?.input([0x16])
        }
    }

    /// Paste text with the phone's rules (TerminalMath.pasteBytes): TAB, LF, CR and printable text
    /// only. Every ESC goes, so a copied ESC[201~ cannot end a bracketed paste early; other C0 and
    /// the C1 controls go too. DEL goes as well (the phone keeps it): a program reads it as Backspace.
    /// libghostty adds the bracketed-paste marks when the program set 2004.
    package nonisolated static func pasteText(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter {
            ($0.value >= 0x20 && $0.value != 0x7f && !(0x80...0x9f).contains($0.value)) || $0 == "\t" || $0 == "\n" || $0 == "\r"
        }))
    }

    // MARK: Delegates

    package func terminalDidAttachSurface(_ surface: TerminalSurface) {
        self.surface = surface
        surfaceScreen = installed
        surfaceStarted()
    }

    /// #1656: a new surface starts focused (beta.31's never-focused split pane drew the solid cursor): off unless the rule
    /// holds. Window rows on fake clients get no surface, so they call this where the wrapper's attach would.
    package func surfaceStarted() {
        if !libghosttyFocus(responder: window?.firstResponder === self) { unfocusSurface() }
    }
    package func terminalDidDetachSurface() { surface = nil; surfaceScreen = nil }

    /// The grid as laid out, on main right after the surface took its pixel size: the only size the pty
    /// gets. The in-memory session's own report (IO thread) trails it on every new surface (720x420 pt
    /// on 2x: 46x16, then 101x26 ~25 ms later); the client starts once that report reaches this grid.
    package func terminalDidResize(_ size: TerminalGridMetrics) {
        gridMetrics = size
        overlay?.output(resized: true)   // #1559: new cells: the marks go and settle again
        hostOwner?.gridChanged(cols: Int(size.columns), rows: Int(size.rows), generation: nil)
    }

    /// clipboard-write = ask routes every OSC 52 write here: it lands on the pasteboard seam and the
    /// library is told no, so it never writes the system pasteboard itself. Reads are denied, and so is
    /// a paste-protection request (`.paste`; the view's own paste never asks, see paste(_:)).
    /// OQ-66: a write lands only while the owner says the session is being viewed.
    package func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        confirmClipboard(request)
    }

    /// The answer to every clipboard request, behind a protocol so a test can hand in a recorder.
    package func confirmClipboard(_ request: some AgentClipboardRequest) {
        if request.kind == .osc52Write, !request.contents.isEmpty, hostOwner?.clipboardWriteAllowed() == true {
            let pb = pasteboard()
            pb.clearContents()
            pb.setString(request.contents, forType: .string)
        }
        request.respond(allow: false)
    }

    package func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) { hostOwner?.open(url) }

    /// #2705: the program set the window title (OSC 0/2; libghostty's set_title). Default: nothing (Prosper shows the
    /// session's own name); TerminalView hands it to its host's onTitle.
    package var titleChanged: @MainActor (String) -> Void = { _ in }
    package func terminalDidChangeTitle(_ title: String) { titleChanged(title) }

    package func terminalDidStartSearch(needle: String?) {}
    package func terminalDidEndSearch() {}
    package func terminalDidUpdateSearchTotal(_ total: Int?) { hostOwner?.searchTotal(total) }
    package func terminalDidUpdateSearchSelected(_ selected: Int?) { hostOwner?.searchSelected(selected) }

    // MARK: VoiceOver (parity row 26: the visible screen as the value)

    package override func accessibilityValue() -> Any? { installed?.session.readViewportText() }

    // MARK: #2482: the viewport in one read

    /// The viewport as `InMemoryTerminalSession.readViewportText` gives it (one line per viewport row, a soft-wrapped
    /// row still its own line, joined with "\n"), in ONE ghostty_surface_read_text when it can. readViewportText reads
    /// row by row, each read a take of the surface's renderer lock, so a drain's marks pass (XrayGridMarksView.output)
    /// waited behind the renderer and the parser once per row (term.drain.marks p95 41 ms). One read over the viewport
    /// (bytes captured in testTheViewportIsOneReadAndMatchesTheRowByRowRead) ends each row with "\n" but a soft-wrapped
    /// row, which it joins to the next: so exactly `rows` lines means no row was joined and line i is row i; any other
    /// count (a soft wrap on screen) takes the per-row read. Main only: TerminalSurface frees its handle on main.
    /// The per-row read also answers when the surface is not `screen`'s (a switch before the new surface attached) or
    /// its handle is gone.
    package func readViewport(_ screen: AgentGhosttyScreen) -> String? {
        guard screen === installed, screen === surfaceScreen, let surface, let s = Self.handle(surface) else {
            return screen.session.readViewportText()
        }
        let size = ghostty_surface_size(s)
        guard size.columns > 0, size.rows > 0 else { return "" }
        let rows = Int(size.rows)
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT,
                                          x: UInt32(size.columns) - 1, y: UInt32(size.rows) - 1),
            rectangle: true)
        var out = ghostty_text_s()
        viewportReads += 1
        guard ghostty_surface_read_text(s, sel, &out) else { viewportFallbacks += 1; return screen.session.readViewportText() }   // never nil: no text would drop every mark
        defer { ghostty_surface_free_text(s, &out) }
        let count = Int(exactly: out.text_len) ?? 0
        let text = out.text.map { String(decoding: UnsafeRawBufferPointer(start: $0, count: count), as: UTF8.self) } ?? ""
        var lines = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") { lines.removeLast() }   // the last row's own newline (none when it soft-wraps below)
        guard lines.count == rows else {   // a soft-wrapped row joined its neighbour: not one line per row
            viewportFallbacks += 1
            return screen.session.readViewportText()
        }
        return lines.joined(separator: "\n")
    }

    /// The surface's ghostty handle, nil once freed. GhosttyTerminal keeps it internal (TerminalSurface.rawValue), so its
    /// stored `surface` is read by reflection. shortcut: reflection on the pinned package's private field; upgrade to a
    /// one-read readViewportText in the libghostty-spm fork at its next bump (a renamed field turns
    /// AgentTerminalTests.testTheViewportIsOneReadAndMatchesTheRowByRowRead red; the per-row read still answers).
    package static func handle(_ surface: TerminalSurface) -> ghostty_surface_t? {
        Mirror(reflecting: surface).children.first { $0.label == "surface" }?.value as? ghostty_surface_t
    }
}

/// #1782: the pane's place for its terminal: the controller's current host view, swapped in whole when a kept session
/// comes back (its surface, grid and scrollback with it). A view swapped out leaves the window, so libghostty stops its
/// display link; the keys follow the swap when the old view had them.
package final class AgentTerminalHostSlot: NSView {
    package func hold(_ v: AgentTerminalHostView) {
        guard v.superview !== self else { return }
        // #2272: the keys of the view shown here before, or of `v` itself moving in from another slot (a started pane's
        // terminal re-parented into its landed row's slot).
        let keys = subviews.contains { window?.firstResponder === $0 } || v.window.map { $0.firstResponder === v } == true
        v.keysCarried = false   // #2272 r2 (QA v1053 INFO 1): a carry whose slot never landed ends with the next hold
        subviews.forEach { $0.removeFromSuperview() }
        v.frame = bounds
        v.autoresizingMask = [.width, .height]
        addSubview(v)
        if keys { if let w = window { w.makeFirstResponder(v) } else { v.keysCarried = true } }
    }

    /// #2124 (QA n1): a kept pane's slot is AppKit-hidden: out of the key-view loop, first responder, hit testing and
    /// cursor rects (SwiftUI's opacity 0 only fades a wrapper). Hiding one that holds the keys hands them to `focused`
    /// (the focused pane's terminal) when it is shown in this window, else to none; a responder outside the slot keeps
    /// them. Shown again, nothing takes the keys by itself.
    package func keep(hidden: Bool, focused: NSView?) {
        guard hidden != isHidden else { return }
        if hidden, let w = window, let r = w.firstResponder as? NSView, r === self || r.isDescendant(of: self) {
            let next = focused.flatMap { $0.window === w && !$0.isDescendant(of: self) && !$0.isHiddenOrHasHiddenAncestor ? $0 : nil }
            w.makeFirstResponder(next)
        }
        isHidden = hidden
    }
}
