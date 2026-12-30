import AppKit

/// #3352: where the views of pages live that a session uses and no person sees. It is never ordered in, so it is on no screen and
/// in no Space, and with `defer: true` it has no window number, so the window server has no window for it either (tg2916a). It
/// tells WebKit that it is visible: a page in a hidden window gets no frames, one timer a second and loads nothing that waits
/// for a scroll.
///
/// So nothing may ask this window whether the person sees a page: `WebBlockView.isHeld` says that they do not.
///
/// A panel, for AppKit asks too: a click on the Dock icon brings a minimised window back only when no window is visible, and it
/// counts every window that says so except panels (measured on macOS 27.3.1).
package final class WebHolderWindow: NSPanel {
    private var scale: CGFloat?, space: NSColorSpace?

    package convenience init() {
        self.init(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        isRestorable = false
        animationBehavior = .none
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
        ignoresMouseEvents = true
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        box.autoresizesSubviews = false   // each page keeps its own size
        contentView = box
        setAccessibilityElement(false)
    }

    // MARK: the pages

    package var pages: [NSView] { contentView?.subviews ?? [] }

    /// `from`: the window the page was drawn in, whose look it keeps, also when that changes meanwhile.
    package func take(_ view: NSView, size: NSSize, from: NSWindow?) {
        guard let box = contentView else { return }
        if let from {
            (scale, space) = (from.backingScaleFactor, from.colorSpace)
            appearanceSource = from
        }
        let room = NSSize(width: max(size.width, frame.width), height: max(size.height, frame.height))
        if room != frame.size { setContentSize(room) }
        box.addSubview(view)
        let place = NSRect(origin: .zero, size: size)
        if view.frame != place { view.frame = place }
        if view.isHidden { view.isHidden = false }   // it was behind another tab
    }

    // MARK: what WebKit is told

    package override var isVisible: Bool { true }
    package override var occlusionState: NSWindow.OcclusionState { .visible }
    package override var backingScaleFactor: CGFloat { scale ?? super.backingScaleFactor }
    package override var colorSpace: NSColorSpace? {
        get { space ?? super.colorSpace }
        set { super.colorSpace = newValue }
    }

    // MARK: what it never does

    package override var canBecomeKey: Bool { false }
    package override var canBecomeMain: Bool { false }
    /// Nothing in it gets the keyboard, so none of its pages can look like one the person types in.
    package override func makeFirstResponder(_ responder: NSResponder?) -> Bool { responder == nil || responder === self ? super.makeFirstResponder(nil) : false }
    package override func makeKey() {}
    package override func makeMain() {}
    package override func makeKeyAndOrderFront(_ sender: Any?) {}
    package override func orderFront(_ sender: Any?) {}
    package override func orderBack(_ sender: Any?) {}
    package override func orderFrontRegardless() {}
    package override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {}
    package override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {}
    package override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) { handler?(.abort) }
    package override func noResponder(for eventSelector: Selector) {}   // no beep
    package override func accessibilityChildren() -> [Any]? { [] }
}

extension WebBlockView {
    /// Nobody sees the page, whatever its window says.
    package var isHeld: Bool { realWindow is WebHolderWindow }
}
