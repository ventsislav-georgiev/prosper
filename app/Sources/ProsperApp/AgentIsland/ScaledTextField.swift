import AppKit
import SwiftUI

/// #1250: a one-line settings text field hosted as our own NSTextField. A plain SwiftUI TextField in a NEW pane built
/// right after a UI scale change could keep the PREVIOUS scale's height in the platform field's own frame (a process-wide
/// stale placement, not the AX tree), while its font and intrinsic size were this scale's. Here SwiftUI's size comes from
/// sizeThatFits, measured from the field's cell at the font it holds now (set on every update, the size invalidated on a change).
/// It matches the stock field it replaced (#1250 step f: AgentIslandDefaultModelTests' parity row): an NSTextField(string:)
/// already has the stock's bezel, background, colours, focus ring, alignment, control size, no wrap and scrolling; the one
/// line and no action on the end of editing are set below.
struct ScaledTextField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var onSubmit: () -> Void = {}
    /// #1450: nil is the monospaced body (the settings fields); else Neon.font(fontSize, weight:) as an NSFont.
    var fontSize: CGFloat?
    var weight: NSFont.Weight = .regular
    /// #1450: textFieldStyle(.plain): no bezel, border or background, Neon.textPrimary text (the Layouts and Find fields).
    var plain = false
    /// #3151: what the field stands on. With it the placeholder can be read there, and ends with an ellipsis where it has no
    /// room; without it the placeholder is that of the system, which is too faint on the light themes.
    var ground: Color?
    /// #1450: takes the keyboard focus once it is in a window (SwiftUI's focused + onAppear); Escape and the focus leaving.
    var focusOnAppear = false
    var onCancel: (() -> Void)?
    var onEndEditing: (() -> Void)?
    /// #2062 r3: focusOnAppear took the keys; given who had them before (the caller hands them back on its close).
    var onFocus: ((NSResponder?) -> Void)?
    /// #3023: the down arrow in the field, and the field itself once it is made (Command-F gives it the focus).
    var onDown: (() -> Void)?
    /// #3094: Tab or Shift-Tab in the field; false: AppKit goes on to its own next view.
    var onTab: ((_ back: Bool) -> Bool)?
    /// #3496: what VoiceOver calls the field, where that changes while it is shown. Nil: whatever `onMake` gives it.
    var voice: String?
    var onMake: ((NSTextField) -> Void)?

    /// Neon.font(.body, design: .monospaced) as an NSFont: the 13 pt body times the UI scale.
    static var monospacedBody: NSFont { .monospacedSystemFont(ofSize: 13 * ThemeRuntime.scale, weight: .regular) }

    private var font: NSFont {
        fontSize.map { NSFont.systemFont(ofSize: $0 * ThemeRuntime.scale, weight: weight) } ?? Self.monospacedBody
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = ground == nil ? NSTextField(string: text) : ScaledHintField(string: text)
        field.placeholderString = placeholder
        field.usesSingleLineMode = true
        field.cell?.sendsActionOnEndEditing = false
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit)
        if plain {
            field.isBezeled = false
            field.isBordered = false
            field.drawsBackground = false
        }
        if focusOnAppear {
            let c = context.coordinator
            DispatchQueue.main.async {
                let prior = field.window?.firstResponder
                if field.window?.makeFirstResponder(field) == true { c.parent.onFocus?(prior) }
            }
        }
        update(field)
        onMake?(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        update(field)
    }

    private func update(_ field: NSTextField) {
        if plain { field.textColor = NSColor(Neon.textPrimary) }
        if let voice, field.accessibilityLabel() != voice { field.setAccessibilityLabel(voice) }
        let font = self.font
        if field.font != font {
            field.font = font
            field.invalidateIntrinsicContentSize()   // tells SwiftUI to measure again (sizeThatFits) in a live field
        }
        if let ground, let field = field as? ScaledHintField { field.hint = Self.placeholder(placeholder, font: font, on: ground) }
    }

    /// In the quiet text of the theme, or in its usual one where a theme of the person has too faint a quiet one.
    static func placeholder(_ text: String, font: NSFont, on ground: Color) -> NSAttributedString {
        let ink = ThemeRuntime.contrastRatio(Neon.textSecondary, ground) >= 4.5 ? Neon.textSecondary : Neon.textPrimary
        return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor(ink)])
    }

    /// The proposed width (the pane pins it), the stock field's one-line height at the field's current font.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: NSTextField, context: Context) -> CGSize? {
        Self.size(of: field, width: proposal.width)
    }

    static func size(of field: NSTextField, width: CGFloat?) -> CGSize {
        let cell = field.cell?.cellSize ?? field.intrinsicContentSize
        // The stock field is the font's default line height plus the cell's insets around its text; the cell's own size
        // rounds the line up from the ascender and descender instead: 1 pt taller at 0.85 and 1.15 (22 vs 21, 26 vs 25).
        let text = field.cell?.titleRect(forBounds: CGRect(origin: .zero, size: cell)).height ?? cell.height
        let line = field.font.map { NSLayoutManager().defaultLineHeight(for: $0) } ?? text
        return CGSize(width: width ?? ceil(cell.width), height: ceil(cell.height - text + line))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ScaledTextField
        init(_ parent: ScaledTextField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        /// Return in the field (an NSTextField sends its action on Return only), as SwiftUI's onSubmit.
        @objc func submit() { parent.onSubmit() }

        /// Escape, where the field has an onCancel (SwiftUI's onExitCommand).
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.moveDown(_:)), let down = parent.onDown {
                down()
                return true
            }
            if let tab = parent.onTab {
                if selector == #selector(NSResponder.insertTab(_:)) { return tab(false) }
                if selector == #selector(NSResponder.insertBacktab(_:)) { return tab(true) }
            }
            guard selector == #selector(NSResponder.cancelOperation(_:)), let cancel = parent.onCancel else { return false }
            cancel()
            return true
        }

        /// The focus leaving. Return ends the editing too and then sends the action: that is a submit, not a leave.
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let end = parent.onEndEditing,
                  (notification.userInfo?["NSTextMovement"] as? Int) != NSTextMovement.return.rawValue else { return }
            end()
        }
    }
}

/// #3151: AppKit cuts the placeholder of a one-line field that scrolls, whatever its paragraph style says. This one ends with an
/// ellipsis where it has no room.
final class ScaledHintField: NSTextField {
    var hint = NSAttributedString() {
        didSet {
            guard hint != oldValue else { return }
            setAccessibilityPlaceholderValue(hint.string)
            fit()
        }
    }
    override func layout() {
        super.layout()
        fit()
    }

    /// The field's text has 2 points on each side.
    var room: CGFloat { (cell?.drawingRect(forBounds: bounds).width ?? bounds.width) - 4 }

    private func fit() {
        var shown = hint, count = hint.length
        while bounds.width > 0, count > 0, ceil(shown.size().width) > room {
            count -= 1
            let short = NSMutableAttributedString(attributedString: hint.attributedSubstring(from: NSRange(location: 0, length: count)))
            short.append(NSAttributedString(string: "\u{2026}", attributes: hint.attributes(at: 0, effectiveRange: nil)))
            shown = short
        }
        if placeholderAttributedString != shown { placeholderAttributedString = shown }
    }
}
