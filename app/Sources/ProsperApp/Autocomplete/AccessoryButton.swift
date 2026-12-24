import AppKit

/// Small floating accessory button shown near the active text field, giving
/// quick access to Prosper (opens the command runner). Off by default; enabled
/// via Settings → General. Non-activating so it never steals focus.
@MainActor
final class AccessoryButton {

    /// Visual state of the indicator — the user-facing signal of what Prosper is
    /// doing in the focused field (reference-parity: the per-field icon is the
    /// "am I active here, and is anything happening?" affordance).
    enum State {
        /// Field supported, nothing in flight and no ghost on screen (fresh
        /// focus, suggestion accepted/dismissed, Esc-suppressed). Normal glyph.
        case idle
        /// A completion request is in flight (loading). Glyph pulses gently.
        case thinking
        /// Success: ghost text is ready and visible at the caret. Green glyph.
        case ready
        /// Something went wrong — the model produced nothing even after the
        /// retry/reprompt ladder, so no ghost text should be expected for this
        /// keystroke. Orange exclamation glyph.
        case error
        /// Completions impossible here (macOS Secure Input engaged, e.g. a
        /// password field or a password manager holding the input). Lock glyph.
        case blocked
        /// Inline model intentionally unavailable: the coding agent owns the GPU,
        /// so the autocomplete model is unloaded and no ghost is coming until the
        /// agent finishes. Distinct from `.error` (a genuine empty result). Quiet
        /// dimmed glyph — nothing is wrong, just paused.
        case paused
    }

    private let panel: NSPanel
    private let button: NSButton
    private var pulseTimer: Timer?
    private(set) var state: State = .idle

    /// Invoked when the button is clicked.
    var onClick: (() -> Void)?

    /// Whether the indicator panel is on screen. Used by the engine's mouse-down
    /// dismissal to exempt clicks landing on the button itself.
    var isVisible: Bool { panel.isVisible }

    /// The indicator's current frame in AppKit screen coords (matches
    /// `NSEvent.mouseLocation`).
    var screenFrame: CGRect { panel.frame }

    /// The card's edge: the separator colour, the full label colour under Increase Contrast (#1307).
    static func borderColor(increaseContrast: Bool = ThemeRuntime.increaseContrast) -> NSColor {
        increaseContrast ? .labelColor : .separatorColor
    }

    init() {
        let frame = NSRect(x: 0, y: 0, width: 20, height: 20)
        panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isExcludedFromWindowsMenu = true   // #1738: a helper, not a user window
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false

        button = NSButton(frame: frame)
        button.bezelStyle = .regularSquare
        button.isBordered = false
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        button.image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "Prosper")?
            .withSymbolConfiguration(config)
        button.image?.isTemplate = true
        button.imagePosition = .imageOnly
        button.alphaValue = 1.0

        // Opaque rounded backing: a bare translucent glyph over busy app chrome
        // was hard to read (live report 2026-07-03) — give it a solid card.
        let container = NSView(frame: frame)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        container.layer?.cornerRadius = 5
        container.layer?.borderWidth = 0.5
        container.layer?.borderColor = Self.borderColor().cgColor
        button.autoresizingMask = [.width, .height]
        container.addSubview(button)
        panel.contentView = container

        button.target = self
        button.action = #selector(clicked)
    }

    /// Panel/hit-box size. The glyph stays 12pt — the extra points are click
    /// padding (a 14pt target was too fiddly to hit).
    private static let size: CGFloat = 20

    private static var screens: [AgentsWindow.ScreenFrames] {
        NSScreen.screens.map { .init(frame: $0.frame, visible: $0.visibleFrame) }
    }

    /// #2902: the button at `origin`, kept a point inside the visible frame of the screen that holds most of `rect` (what
    /// it hangs on). With `rect` on no screen it stays beside it.
    private static func frame(at origin: CGPoint, on rect: CGRect, screens: [AgentsWindow.ScreenFrames]) -> CGRect {
        let box = CGSize(width: size, height: size)
        guard let i = AgentsWindow.screenIndex(of: rect, in: screens) else { return CGRect(origin: origin, size: box) }
        return CGRect(origin: PanelGeometry.clampedOrigin(origin, size: box, in: screens[i].visible, inset: 1), size: box)
    }

    /// Just left of the caret (pure, AppKit coordinates), or right of it when the left has no room (#2911). A caret is
    /// often 0 wide: it counts as a point, for its screen. The all-zero rect is an app's "no caret", not a place on the
    /// main screen.
    static func frame(atCaret c: CGRect, screens: [AgentsWindow.ScreenFrames]) -> CGRect {
        let mark = CGRect(x: c.minX, y: c.minY, width: max(1, c.width), height: max(1, c.height))
        let usable = AutocompleteEngine.hasUsableCaret(c) ? screens : []
        let x = c.minX - size - 6
        let left = frame(at: CGPoint(x: x, y: c.minY), on: mark, screens: usable)
        // pushed right by the screen's edge: it would lie over the caret
        guard left.minX > x else { return left }
        return frame(at: CGPoint(x: mark.maxX + 6, y: c.minY), on: mark, screens: usable)
    }

    /// Positions the button beside the caret rect (in AppKit screen coords).
    func show(at caretRect: CGRect) {
        panel.setFrame(Self.frame(atCaret: caretRect, screens: Self.screens), display: true)
        panel.contentView?.layer?.borderColor = Self.borderColor().cgColor
        panel.orderFrontRegardless()
    }

    /// reference-style indicator: a small icon pinned just outside the leading
    /// (left) edge of a focused text field, on the line the user is typing. Both
    /// rects are in AppKit screen coords (bottom-left origin). Signals "Prosper can
    /// complete here" even before the ghost text appears.
    ///
    /// The vertical position tracks the caret line when a caret rect is known —
    /// centering on `fieldRect.midY` is wrong for multi-line views (e.g. a TextEdit
    /// document), where the field's geometric center sits far below the caret and
    /// the icon would float in the middle of the page. Falls back to the field's
    /// top line when no caret rect is available.
    func showIndicator(atField fieldRect: CGRect, caretRect: CGRect? = nil) {
        panel.setFrame(Self.frame(atField: fieldRect, caret: caretRect, screens: Self.screens), display: true)
        panel.contentView?.layer?.borderColor = Self.borderColor().cgColor
        panel.orderFrontRegardless()
    }

    /// `showIndicator`'s frame (pure, AppKit coordinates).
    static func frame(atField fieldRect: CGRect, caret caretRect: CGRect?, screens: [AgentsWindow.ScreenFrames]) -> CGRect {
        // Sit just LEFT of the field, close but fully outside — riding the field's
        // padding clipped the first glyphs in tight composers (Slack). `frame(at:)`
        // keeps it on the screen when the field hugs the display edge.
        let x = fieldRect.minX - size - 2
        // Vertical line center. When a caret rect is known, align to the actual
        // glyph line: AppKit text views report a caret box ~half a line-height
        // above the rendered text, so the true line center is `minY - height/2`
        // (see SuggestionWindow.show). Without a caret rect, fall back to the
        // field's top line.
        let lineCenterY: CGFloat
        if let caretRect {
            // Toolkit-aware line center, validated against the field bounds —
            // same resolution the ghost overlay uses (see `ghostLineCenterY`).
            lineCenterY = AutocompleteEngine.ghostLineCenterY(caret: caretRect, field: fieldRect)
        } else {
            lineCenterY = fieldRect.maxY - size / 2
        }
        return frame(at: CGPoint(x: x, y: lineCenterY - size / 2), on: fieldRect, screens: screens)
    }

    func hide() {
        setState(.idle)
        panel.orderOut(nil)
    }

    /// Updates the indicator's visual state. Cheap and idempotent — callable on
    /// every request lifecycle event even when the panel is hidden.
    func setState(_ newState: State) {
        guard newState != state else { return }
        state = newState
        pulseTimer?.invalidate()
        pulseTimer = nil

        switch newState {
        case .idle:
            applySymbol("character.bubble")
            button.alphaValue = 0.8
        case .thinking:
            applySymbol("character.bubble")
            button.alphaValue = 0.8
            startPulse()
        case .ready:
            applySymbol("character.bubble", tint: .systemGreen)
            button.alphaValue = 1.0
        case .error:
            applySymbol("exclamationmark.bubble", tint: .systemOrange)
            button.alphaValue = 1.0
        case .blocked:
            applySymbol("lock.fill")
            button.alphaValue = 0.9
        case .paused:
            applySymbol("pause.circle")
            button.alphaValue = 0.7
        }
    }

    private func applySymbol(_ name: String, tint: NSColor? = nil) {
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: "Prosper")?
            .withSymbolConfiguration(config)
        button.image?.isTemplate = true
        // Template images take the button's content tint: nil restores the
        // system's neutral label color for the monochrome states.
        button.contentTintColor = tint
    }

    /// Gentle opacity pulse while a completion request is in flight. Timer-driven
    /// sine wave (no Core Animation: the borderless panel's content view is not
    /// layer-backed, and a 12 Hz alpha tick on one tiny view is negligible).
    private func startPulse() {
        var phase: Double = 0
        let timer = Timer(timeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .thinking else { return }
                phase += 0.18
                // Oscillate 0.6...1.0 around the idle 0.8.
                self.button.alphaValue = 0.8 + 0.2 * CGFloat(sin(phase))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pulseTimer = timer
    }

    @objc private func clicked() {
        onClick?()
    }
}
