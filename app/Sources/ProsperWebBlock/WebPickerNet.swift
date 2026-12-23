import AppKit

/// #2844: the window a web view names from the start of an agent's click or key until a page can open nothing with it any
/// more. A page can answer such a click with `showPicker()` or `click()` on a field, and no check before the click sees that.
/// WebKit then puts its picker on `view.window` (macOS 27.2, WebKit's and AppKit's own code):
/// - date and datetime-local, and the suggestions of a datalist: `addChildWindow` of the picker's window, and nothing else
///   orders it in. This window takes no child.
/// - color: a color well goes into `contentView`, and a popover is shown at the well. NSPopover gives up without a word when
///   the window of that view is not visible, or the view shows nothing. Here the well lands in a window that is never shown,
///   in a hidden view.
/// Every other question gets the real window's answer. Never shown.
class WebPickerNet: NSWindow {
    private final weak var real: NSWindow?
    private final var shelf: WebPickerShelf?
    /// Told the kind of each picker that ended here. `final`: without it Swift 6 does not link a subclass in another file.
    private final var caught: (@MainActor (String) -> Void)?

    convenience init(over real: NSWindow, caught: @escaping @MainActor (String) -> Void) {
        self.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        shelf = WebPickerShelf(caught)
        (self.real, self.caught) = (real, caught)
    }

    /// The view moves to another window.
    func follow(_ window: NSWindow) { real = window }

    // MARK: what is stopped

    override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) { caught?("window") }
    override var contentView: NSView? {
        get { shelf?.contentView ?? super.contentView }
        set { super.contentView = newValue }
    }

    // MARK: the real window's answers

    /// WebKit ends a picker the person had opened before.
    override func removeChildWindow(_ childWin: NSWindow) {
        if let real, childWin.parent === real { real.removeChildWindow(childWin) }
    }
    override var firstResponder: NSResponder? { real?.firstResponder }
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool { real?.makeFirstResponder(responder) ?? false }
    override func selectKeyView(following view: NSView) { real?.selectKeyView(following: view) }
    override func selectKeyView(preceding view: NSView) { real?.selectKeyView(preceding: view) }
    override var isKeyWindow: Bool { real.map { $0.isKeyWindow || $0.attachedSheet?.isKeyWindow == true } ?? false }
    override var isMainWindow: Bool { real?.isMainWindow ?? false }
    /// WebKit compares the window that became or stopped being key with `window` and with its sheet: this way it goes on
    /// hearing of the real one.
    override var attachedSheet: NSWindow? { real }
    override var isVisible: Bool { real?.isVisible ?? false }
    override var occlusionState: NSWindow.OcclusionState { real?.occlusionState ?? [] }
    override var screen: NSScreen? { real?.screen }
    override var backingScaleFactor: CGFloat { real?.backingScaleFactor ?? super.backingScaleFactor }
    override var colorSpace: NSColorSpace? {
        get { real?.colorSpace ?? super.colorSpace }
        set { super.colorSpace = newValue }
    }
    override var styleMask: NSWindow.StyleMask {
        get { real?.styleMask ?? super.styleMask }
        set { super.styleMask = newValue }
    }
    override var titlebarAppearsTransparent: Bool {
        get { real?.titlebarAppearsTransparent ?? super.titlebarAppearsTransparent }
        set { super.titlebarAppearsTransparent = newValue }
    }
    override var contentLayoutRect: NSRect { real?.contentLayoutRect ?? super.contentLayoutRect }
    override var frame: NSRect { real?.frame ?? super.frame }
    override var mouseLocationOutsideOfEventStream: NSPoint { real?.mouseLocationOutsideOfEventStream ?? .zero }
    override func convertToScreen(_ rect: NSRect) -> NSRect { real?.convertToScreen(rect) ?? rect }
    override func convertFromScreen(_ rect: NSRect) -> NSRect { real?.convertFromScreen(rect) ?? rect }
    override func convertPoint(toScreen point: NSPoint) -> NSPoint { real?.convertPoint(toScreen: point) ?? point }
    override func convertPoint(fromScreen point: NSPoint) -> NSPoint { real?.convertPoint(fromScreen: point) ?? point }
}

/// Where a color well ends: a window that is never shown and takes no child either.
private final class WebPickerShelf: NSWindow {
    convenience init(_ caught: @escaping @MainActor (String) -> Void) {
        self.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        let view = WebPickerShelfView()
        view.caught = caught
        view.isHidden = true
        contentView = view
    }
    override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {}
}

private final class WebPickerShelfView: NSView {
    var caught: (@MainActor (String) -> Void)?

    /// The well is its popover's delegate. WebKit waits for the end of the popover, or the field would open nothing any more,
    /// for the person neither; so it hears of the end once its own call is over.
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        caught?("color")
        Task { [weak subview] in
            (subview as? any NSPopoverDelegate)?.popoverDidClose?(Notification(name: NSPopover.didCloseNotification))
        }
    }
}
