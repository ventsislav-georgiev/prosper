import AppKit

/// Borderless, non-activating, click-through panel that draws the suggestion in a
/// compact bubble anchored ABOVE the focused text field — the fallback affordance
/// for apps that expose a field rect but no usable caret rect.
///
/// The inline `SuggestionWindow` pins the ghost to the exact caret position; that
/// only works when an app reports caret geometry. In surfaces that hide the caret
/// from Accessibility (some Electron/web fields), the caret resolves to nil and the
/// only thing we know is the field's bounding rect. Rather than fall back to the
/// bare `AccessoryButton`, this window mirrors the suggestion text into a small
/// labelled bubble floated just above the field, so the user still sees the
/// completion (the "text mirroring" technique the reference app uses). It is OPT-IN per app
/// (`AppOverrideResolver.textMirroring == true`).
///
/// Construction mirrors `SuggestionWindow`: a `.statusBar`-level, clear,
/// shadowless, click-through `NSPanel` that joins all spaces and never activates.
/// Unlike the ghost it carries a faint rounded background so the bubble reads as a
/// distinct floating hint rather than inline continuation, and it adapts its text
/// color to a sampled background luminance the same way the ghost does.
@MainActor
final class MirrorOverlayWindow {

    private let panel: NSPanel
    private let label: NSTextField
    private let backgroundView: NSView

    /// Horizontal text inset inside the bubble, and the gap floated above the field.
    private static let hInset: CGFloat = 8
    private static let vInset: CGFloat = 4
    private static let fieldGap: CGFloat = 4

    init() {
        let initialFrame = NSRect(x: 0, y: 0, width: 1, height: 1)
        panel = NSPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isExcludedFromWindowsMenu = true   // #1738: a helper, not a user window
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false

        backgroundView = NSView(frame: initialFrame)
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerRadius = 6
        backgroundView.layer?.backgroundColor = NSColor.windowBackgroundColor
            .withAlphaComponent(0.92).cgColor

        label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.textColor = NSColor.labelColor
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false
        label.drawsBackground = false
        label.lineBreakMode = .byTruncatingTail

        backgroundView.addSubview(label)
        panel.contentView = backgroundView
    }

    /// #2902: the bubble's frame for a field, pure (AppKit coordinates, y up). Centred on the field, just above its top
    /// edge; with no room there, just below the field; with neither (a field about as high as the screen) at the
    /// screen's bottom edge: the caret is not known here, and a text starts at the top. Inside the visible frame of the
    /// screen that holds most of the field; a bubble larger than that keeps its top left corner in it. For a field on no
    /// screen the bubble stays beside the field.
    static func frame(size: CGSize, field: CGRect, screens: [AgentsWindow.ScreenFrames]) -> CGRect {
        var r = CGRect(x: field.midX - size.width / 2, y: field.maxY + fieldGap, width: size.width, height: size.height)
        guard let i = AgentsWindow.screenIndex(of: field, in: screens) else { return r }
        let v = screens[i].visible
        r.origin.x = max(v.minX, min(max(r.minX, v.minX + 1), v.maxX - size.width - 1))
        let above = max(r.minY, v.minY), below = min(field.minY - fieldGap, v.maxY) - size.height
        if above + size.height <= v.maxY {
            r.origin.y = above
        } else if below >= v.minY {
            r.origin.y = below
        } else {
            r.origin.y = min(v.minY, v.maxY - size.height)
        }
        return r
    }

    /// Shows the suggestion bubble centered horizontally on, and floated just above,
    /// the focused field's rect (AppKit screen coords). The bubble width is clamped
    /// to the field width (text truncates with an ellipsis), and the whole bubble is
    /// kept on the field's screen so it can't drift off-display (`frame`).
    func show(text: String, fieldRect: CGRect) {
        guard !text.isEmpty, fieldRect.width > 1, fieldRect.height > 1 else {
            hide()
            return
        }
        label.stringValue = text
        label.sizeToFit()

        let textSize = label.frame.size
        let bubbleHeight = textSize.height + Self.vInset * 2
        // Clamp the bubble to the field width so it reads as belonging to the field.
        let maxWidth = max(0, fieldRect.width)
        let bubbleWidth = min(textSize.width + Self.hInset * 2, maxWidth)
        guard bubbleWidth > Self.hInset * 2 else { hide(); return } // no room to render

        let frame = Self.frame(size: CGSize(width: bubbleWidth, height: bubbleHeight), field: fieldRect,
                               screens: NSScreen.screens.map { .init(frame: $0.frame, visible: $0.visibleFrame) })
        panel.setFrame(frame, display: true)
        backgroundView.frame = NSRect(origin: .zero, size: frame.size)
        label.frame = NSRect(
            x: Self.hInset, y: Self.vInset,
            width: bubbleWidth - Self.hInset * 2, height: textSize.height
        )
        panel.orderFrontRegardless()
    }

    /// Adapts the bubble text color to a sampled background luminance so it stays
    /// legible on dark or light surfaces (mirrors `SuggestionWindow.adaptColor`).
    func adaptColor(toBackground bg: NSColor) {
        let rgb = bg.usingColorSpace(.deviceRGB) ?? bg
        let luminance = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        label.textColor = luminance < 0.5 ? .white : .black
    }

    func hide() {
        panel.orderOut(nil)
    }

    var isVisible: Bool {
        panel.isVisible
    }
}
