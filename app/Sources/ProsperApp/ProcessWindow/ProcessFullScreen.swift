import AppKit

/// #3538: full screen of the Process Inspector's main window and of System Information: the keys, Escape, the level of Keep
/// on Top and the frame that is kept. Both windows also say themselves that they can fill the screen (`collectionBehavior`).
@MainActor
final class ProcessFullScreen: NSObject, NSWindowDelegate {
    /// The window's autosave, as seams: a row writes no frame to the defaults.
    @MainActor struct FrameName {
        var now: (NSWindow) -> String = { $0.frameAutosaveName }
        var set: (NSWindow, String) -> Void = { $0.setFrameAutosaveName($1) }
        var save: (NSWindow, String) -> Void = { $0.saveFrame(usingName: $1) }
    }

    // Seams: a row fills no screen and opens no sheet.
    var toggle: (NSWindow) -> Void = { $0.toggleFullScreen(nil) }
    var asksFull: (NSWindow) -> Bool = { $0.styleMask.contains(.fullScreen) }
    var hasSheet: (NSWindow) -> Bool = { $0.attachedSheet != nil }
    var frameName = FrameName()

    private weak var window: NSWindow?
    /// From the first step into full screen to the last one out of it; `isTurning`: on the way in or out.
    private var isFilling = false, isTurning = false
    /// The press of Escape that left full screen is still held down.
    private var isSpent = false
    /// The autosave name, taken from the window while it fills the screen.
    private var name: String?
    var isOnTop = false { didSet { setLevel() } }

    var isFull: Bool { window.map(asksFull) ?? false }

    func watch(_ window: NSWindow) {
        self.window = window
        window.delegate = self          // only a delegate hears that full screen failed
        let centre = NotificationCenter.default
        centre.addObserver(self, selector: #selector(entering), name: NSWindow.willEnterFullScreenNotification, object: window)
        centre.addObserver(self, selector: #selector(entered), name: NSWindow.didEnterFullScreenNotification, object: window)
        centre.addObserver(self, selector: #selector(leaving), name: NSWindow.willExitFullScreenNotification, object: window)
        centre.addObserver(self, selector: #selector(left), name: NSWindow.didExitFullScreenNotification, object: window)
        centre.addObserver(self, selector: #selector(closed), name: NSWindow.willCloseNotification, object: window)
    }

    /// Nothing while the window is still on its way in or out.
    func turn() {
        guard let window, !isTurning else { return }
        toggle(window)
    }

    // MARK: the way in and out

    /// The one place for the level. macOS treats a window above the usual level as one that floats over the spaces
    /// (NSWindow.h: transient is the default behaviour there), so it fills the screen at the usual level.
    private func setLevel() { window?.level = isOnTop && !isFilling ? .floating : .normal }

    @objc private func entering() {
        guard let window, !isFilling else { return }
        (isFilling, isTurning) = (true, true)
        setLevel()
        let now = frameName.now(window)
        guard !now.isEmpty else { return }
        frameName.save(window, now)
        frameName.set(window, "")
        name = now
    }
    @objc private func entered() { isTurning = false }
    @objc private func leaving() { isTurning = true }
    @objc private func left() {
        guard let window, isFilling else { return }
        (isFilling, isTurning) = (false, false)
        setLevel()
        if let name { frameName.set(window, name) }
        name = nil
        window.clampToContentMinSize()      // the size of the interface may have grown meanwhile
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { left() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { isTurning = false }

    /// A word that comes after the end finds no window: the name may belong to the next one by then.
    @objc private func closed() {
        NotificationCenter.default.removeObserver(self)
        (window, name) = (nil, nil)
    }

    // MARK: keys

    private static func held(_ event: NSEvent) -> NSEvent.ModifierFlags { event.modifierFlags.intersection([.command, .option, .control, .shift]) }

    /// Control-Command-F, by its letter; by its key where the keyboard writes no Latin letters.
    static func isCommand(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, held(event) == [.command, .control] else { return false }
        let plain = event.charactersIgnoringModifiers?.lowercased() ?? ""
        return plain == "f" || event.typedWithoutOption == "f" || event.keyCode == 3 && !plain.allSatisfy(\.isASCII)
    }

    /// Both keys; held down each counts once. true: the press is used.
    func takes(_ event: NSEvent) -> Bool {
        guard window != nil, Self.isCommand(event) || event.type == .keyDown && event.keyCode == 103 && Self.held(event).isEmpty else { return false }
        if !event.isARepeat { turn() }
        return true
    }

    /// Escape leaves full screen before it does anything else in the window, and as long as it is held it does only that. A
    /// sheet, a question (`isAsking`) and an input method that is still composing have it first.
    func takesEscape(_ event: NSEvent, isAsking: Bool) -> Bool {
        guard let window, event.type == .keyDown, event.keyCode == 53, Self.held(event).isEmpty, !isAsking, !hasSheet(window),
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        if event.isARepeat { return isSpent }
        isSpent = isFilling || asksFull(window)
        if isSpent { turn() }
        return isSpent
    }
}

/// #3538: a window that can fill the screen.
class ProcessFullScreenWindow: MarketplaceClosableWindow {
    let full = ProcessFullScreen()

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        full.takes(event) || super.performKeyEquivalent(with: event)
    }

    /// F11 comes here without going through the key equivalents first.
    override func sendEvent(_ event: NSEvent) {
        if full.takes(event) { return }
        super.sendEvent(event)
    }
}
