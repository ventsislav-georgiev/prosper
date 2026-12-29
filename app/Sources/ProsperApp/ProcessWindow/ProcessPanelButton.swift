import AppKit
import SwiftUI

/// #3151: a button of a panel over the list. Tab reaches it whatever the person set for Keyboard navigation; Space and
/// Return press it, Escape closes the panel.
struct ProcessPanelButton: View {
    let keys: ProcessChooserKeys
    let place: Int
    let title: String
    var isOn = true
    var hint = ""
    /// #3170: one of several, of which one is on. nil: a button that does something.
    var isMarked: Bool?
    let cancel: () -> Void
    let action: () -> Void

    var body: some View {
        // Over the button and not around it: the look, the mouse and the dimming stay those of ProcessButton.
        ProcessButton(title: (isMarked.map { $0 ? "\u{25CF} " : "\u{25CB} " } ?? "") + title, isOn: isOn, action: action).accessibilityHidden(true)
            .overlay { Host(button: self, generation: ThemeStore.shared.generation).allowsHitTesting(false) }
            .help(hint)
    }

    private struct Host: NSViewRepresentable {
        let button: ProcessPanelButton
        let generation: Int
        func makeNSView(context: Context) -> ProcessPanelButtonView {
            let view = ProcessPanelButtonView()
            button.keys.add(view, at: button.place)
            return view
        }
        func updateNSView(_ view: ProcessPanelButtonView, context: Context) { view.show(button) }
    }
}

final class ProcessPanelButtonView: NSView {
    private var button: ProcessPanelButton?

    func show(_ new: ProcessPanelButton) {
        button = new
        setAccessibilityElement(true)
        setAccessibilityRole(new.isMarked == nil ? .button : .radioButton)
        setAccessibilityValue(new.isMarked.map { NSNumber(value: $0) })
        setAccessibilityLabel(new.title)
        setAccessibilityEnabled(new.isOn)
        setAccessibilityHelp(new.hint.isEmpty ? nil : new.hint)
        needsDisplay = true
    }

    /// Off: Tab passes over it. One that goes off by its own press keeps the keys, and Tab goes on from there.
    override var acceptsFirstResponder: Bool { button?.isOn == true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func accessibilityPerformPress() -> Bool { press() }

    @discardableResult
    private func press() -> Bool {
        guard let button, button.isOn else { return false }
        button.action()
        return true
    }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 48 where held.isEmpty || held == .shift: _ = button?.keys.turn(from: self, back: held == .shift)
        case 53: button?.cancel()
        case 36, 49, 76: if held.isEmpty, !event.isARepeat { press() }
        default: super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard window?.firstResponder === self else { return }
        NSColor(Neon.textPrimary).setStroke()
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: sz(6), yRadius: sz(6))
        ring.lineWidth = 2
        ring.stroke()
    }
}
