import AppKit
import ProsperShortcuts

/// #3150: from a window on the screen to its program. Pressed on the toolbar's button and dragged onto a window, or chosen
/// from the menu and then clicked. One per window of the Process Inspector; without `live` it sees and shows nothing.

/// A window of the window server's list. Bounds and points here are macOS's global ones: from the upper left corner of
/// the first screen.
struct FoundWindow: Equatable {
    let number: UInt32, pid: Int32, bounds: CGRect, owner: String

    var label: String { "\(owner.isEmpty ? "A program" : owner) (\(pid))" }

    /// The hit test is WindowManager's, which knows windows of the usual level only. Windows that stand on top (Keep on Top,
    /// a palette) are told to it as usual ones, so that not the window behind them is taken; the Dock, the menu bar and
    /// what stands above them are none.
    @MainActor static func under(_ point: CGPoint, in infos: [[String: Any]]) -> FoundWindow? {
        let windows = infos.compactMap { info -> [String: Any]? in
            guard let layer = info[kCGWindowLayer as String] as? Int, (0...Int(CGWindowLevelForKey(.modalPanelWindow))).contains(layer),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            var usual = info
            usual[kCGWindowLayer as String] = 0
            return usual
        }
        guard let hit = WindowManager.pickWindow(infos: windows, cursor: point) else { return nil }
        let owner = windows.first { $0[kCGWindowNumber as String] as? UInt32 == hit.windowID }?[kCGWindowOwnerName as String] as? String
        return FoundWindow(number: hit.windowID, pid: hit.pid, bounds: hit.bounds, owner: String(ProcessText.shown(owner ?? "").prefix(60)))
    }
}

/// Where a window stands among those of its level, by its neighbours there.
struct WindowPlace: Equatable {
    var above: UInt32?, below: UInt32?

    init(of number: UInt32, in infos: [[String: Any]]) {
        guard let own = infos.first(where: { Self.number($0) == number }) else { return }
        let level = infos.filter { Self.layer($0) == Self.layer(own) }.compactMap(Self.number)
        guard let place = level.firstIndex(of: number) else { return }
        above = level[..<place].last
        below = level[(place + 1)...].first
    }

    /// How it goes back there. A neighbour that has gone meanwhile is of no use; with none left it goes to the front of its level.
    func step(in infos: [[String: Any]]) -> (mode: NSWindow.OrderingMode, neighbour: Int) {
        let there = Set(infos.compactMap(Self.number))
        if let above, there.contains(above) { return (.below, Int(above)) }
        if above != nil, let below, there.contains(below) { return (.above, Int(below)) }
        return (.above, 0)
    }

    private static func number(_ info: [String: Any]) -> UInt32? { info[kCGWindowNumber as String] as? UInt32 }
    private static func layer(_ info: [String: Any]) -> Int? { info[kCGWindowLayer as String] as? Int }
}

/// The frame around the window under the pointer, and its line. In AppKit's coordinates.
struct FindMark: Equatable {
    /// The window, and the screen the pointer is on.
    let window: CGRect, screen: CGRect
    let text: String

    static let line: CGFloat = 3, edge: CGFloat = 1, gap: CGFloat = 4

    /// The line stands above the window's upper left corner; where the screen ends there, inside the window.
    func place(label: CGSize) -> CGRect {
        let highest = screen.maxY - label.height
        let top = window.maxY + Self.gap <= highest ? window.maxY + Self.gap
            : min(window.maxY - Self.line - Self.gap - label.height, highest - Self.gap)
        return CGRect(x: max(min(window.minX, screen.maxX - label.width), screen.minX), y: max(top, screen.minY), width: label.width, height: label.height)
    }
    var frame: CGRect { window.insetBy(dx: -Self.edge, dy: -Self.edge) }
}

@MainActor
final class ProcessWindowFinder {
    enum Event { case move, choose, cancel }
    enum Cross { case begins, stays, ends }
    enum Order: Equatable {
        case back
        /// At its level again, and next to this window.
        case place(onTop: Bool, NSWindow.OrderingMode, Int)
    }

    /// Everything here that reaches the screen, the pointer or a window. As they stand, nothing does.
    struct Seams {
        var list: () -> [[String: Any]] = { [] }
        var pointer: () -> CGPoint = { .zero }
        /// AppKit's, the one with the menu bar first.
        var screens: () -> [CGRect] = { [] }
        var ownPID: Int32 = getpid()
        var cursor: (Cross) -> Void = { _ in }
        var mark: (FindMark?) -> Void = { _ in }
        var order: (NSWindow, Order) -> Void = { _, _ in }
        /// Hears the mouse and Escape until the answer is called. `isHeld`: the button is down; else the next click is kept
        /// from the window under it.
        var listen: (_ isHeld: Bool, _ hear: @escaping @MainActor (Event) -> Void) -> () -> Void = { _, _ in {} }
    }

    static let nothing = "No window of another app there"
    static let howTo = "Keep the button pressed, drag onto a window and let go"
    /// Let go nearer than this to the press, it was a click: what stood behind this window was not pointed at.
    static let least: CGFloat = 4
    static let noteID = "find window"
    static let tip = "Find a window: press, drag onto a window and let go. With Option held at the press it also asks to end the program"
    static let menuTip = "Then click a window of another app: its program is shown in the list. Escape cancels"

    private struct Pick {
        weak var model: ProcessInspectorModel?
        let ends: Bool, place: WindowPlace?
        /// Where the held button went down; nil: from the menu.
        let start: CGPoint?
        var deafen: () -> Void = {}
        var mark: FindMark?
    }

    var seams = Seams()
    /// The Process Inspector's own window: behind the others while a window is looked for.
    weak var window: NSWindow?
    private var pick: Pick?, isStopped = false
    var isActive: Bool { pick != nil }

    /// `ends`: the program is asked about as by End. While one is looked for, this gives up.
    func begin(in model: ProcessInspectorModel, isHeld: Bool, ends: Bool = false) {
        guard pick == nil else { return cancel() }
        guard !isStopped, !model.isAsking else { return }
        model.frame.services.actions.forget(Self.noteID)
        pick = Pick(model: model, ends: ends, place: window.map { WindowPlace(of: UInt32(clamping: $0.windowNumber), in: seams.list()) }, start: isHeld ? seams.pointer() : nil)
        if let window { seams.order(window, .back) }
        seams.cursor(.begins)
        pick?.deafen = seams.listen(isHeld) { [weak self] in self?.hear($0) }
        look()
    }

    private func hear(_ event: Event) {
        guard pick != nil else { return }
        switch event {
        case .move: look()
        case .choose: choose()
        case .cancel: cancel()
        }
    }

    func cancel() { finish(isClosing: false) }
    /// The window closes or the extension went off: it is not ordered in again.
    func stop() {
        finish(isClosing: true)
        (window, seams, isStopped) = (nil, Seams(), true)
    }

    /// Every way out comes by here.
    private func finish(isClosing: Bool) {
        guard let old = pick else { return }
        pick = nil
        old.deafen()
        seams.mark(nil)
        seams.cursor(.ends)
        guard !isClosing, let window else { return }
        let step: (mode: NSWindow.OrderingMode, neighbour: Int) = old.place.map { $0.step(in: seams.list()) } ?? (.above, 0)
        seams.order(window, .place(onTop: old.model?.frame.settings.isOnTop ?? false, step.mode, step.neighbour))
    }

    private func look() {
        seams.cursor(.stays)
        let new = mark()
        guard pick?.mark != new else { return }
        pick?.mark = new
        seams.mark(new)
    }

    private func mark() -> FindMark? {
        let screens = seams.screens(), point = seams.pointer()
        guard let height = screens.first?.height, let found = FoundWindow.under(point, in: seams.list()), found.pid != seams.ownPID else { return nil }
        // The turn between the two kinds of coordinates is the same both ways.
        let screen = screens.first { WindowManager.toAX($0, primaryHeight: height).contains(point) } ?? screens[0]
        return FindMark(window: WindowManager.toAX(found.bounds, primaryHeight: height), screen: screen, text: found.label)
    }

    /// By what is under the pointer now, not by the last frame.
    private func choose() {
        guard let old = pick else { return }
        let point = seams.pointer(), found = FoundWindow.under(point, in: seams.list())
        finish(isClosing: false)
        guard let model = old.model, !model.isAsking else { return }        // a question came meanwhile: it stays the only thing
        if let start = old.start, hypot(point.x - start.x, point.y - start.y) < Self.least {
            return model.frame.services.actions.tell(Self.noteID, Self.howTo)
        }
        guard let found, found.pid != seams.ownPID else { return model.frame.services.actions.tell(Self.noteID, Self.nothing) }
        if let why = model.goToProgram(found.pid) {
            model.frame.change { $0.tab = ProcessTab.processes.name }
            return model.frame.services.actions.tell(Self.noteID, "\(found.label): \(why)")
        }
        // #3231: a hidden one is not chosen yet: the others that are must not be asked about.
        if old.ends, model.actions.selected.map(\.pid) == [found.pid] { model.actions.ask(force: false, model.actions.selected) }
    }
}

// MARK: - The screen

/// Takes no focus and no key and is in no list of windows. With `takesClicks` it keeps the click from what is under it.
final class ProcessFindPanel: NSPanel {
    init(_ rect: NSRect, takesClicks: Bool) {
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isExcludedFromWindowsMenu = true
        isReleasedWhenClosed = false
        (isOpaque, hasShadow, hidesOnDeactivate) = (false, false, false)
        backgroundColor = .clear
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        level = takesClicks ? .screenSaver : NSWindow.Level(NSWindow.Level.screenSaver.rawValue + 1)
        ignoresMouseEvents = !takesClicks       // said outright: a clear window would else let the click through
        setAccessibilityElement(false)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// The frame and its line. Its colours do not follow light and dark: what is under it is another app's.
final class FindMarkView: NSView {
    private let mark: FindMark, accent: NSColor, text: NSAttributedString
    private let origin: CGPoint
    /// Where the panel stands.
    let area: CGRect

    static func text(_ mark: FindMark) -> NSAttributedString {
        NSAttributedString(string: mark.text, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white])
    }
    static func size(_ text: NSAttributedString) -> CGSize {
        let size = text.size()
        return CGSize(width: size.width.rounded(.up) + 17, height: size.height.rounded(.up) + 6)
    }

    init(_ mark: FindMark, accent: NSColor) {
        let text = Self.text(mark)
        (self.mark, self.accent, self.text) = (mark, accent, text)
        area = mark.frame.union(mark.place(label: Self.size(text)))
        origin = area.origin
        super.init(frame: CGRect(origin: .zero, size: area.size))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let frame = mark.frame.offsetBy(dx: -origin.x, dy: -origin.y), half = FindMark.edge + FindMark.line / 2
        NSColor.black.setStroke()
        let dark = NSBezierPath(rect: frame.insetBy(dx: FindMark.edge / 2, dy: FindMark.edge / 2))
        dark.lineWidth = FindMark.edge
        dark.stroke()
        accent.setStroke()
        let line = NSBezierPath(rect: frame.insetBy(dx: half, dy: half))
        line.lineWidth = FindMark.line
        line.stroke()
        let label = mark.place(label: Self.size(text)).offsetBy(dx: -origin.x, dy: -origin.y)
        let shape = NSBezierPath(roundedRect: label.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        NSColor.black.setFill()
        shape.fill()
        shape.lineWidth = 1
        shape.stroke()
        text.draw(at: CGPoint(x: label.minX + 8, y: label.minY + 3))
    }
}

/// Over a whole screen, for the click that chooses.
final class FindShieldView: NSView {
    var hear: @MainActor (ProcessWindowFinder.Event) -> Void = { _ in }
    private var isPressed = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.01).setFill()
        bounds.fill()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseMoved(with event: NSEvent) { hear(.move) }
    override func mouseDragged(with event: NSEvent) { hear(.move) }
    override func mouseDown(with event: NSEvent) { isPressed = true }
    /// The end of the click that chose the menu's entry is not one of its own.
    override func mouseUp(with event: NSEvent) { if isPressed { hear(.choose) } }
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) { hear(.cancel) }
    override func scrollWheel(with event: NSEvent) {}
}

extension ProcessWindowFinder.Seams {
    /// The names and bounds of windows come without the permission to record the screen. No event tap and no global monitor:
    /// Prosper is the active app while a window is looked for, and when it is not any more, that ends.
    @MainActor static func live() -> Self {
        var seams = Self()
        seams.list = { CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [] }
        seams.pointer = { CGEvent(source: nil)?.location ?? .zero }
        seams.screens = { NSScreen.screens.map(\.frame) }
        seams.cursor = { cross in
            switch cross {
            case .begins: NSCursor.crosshair.push()
            case .stays: NSCursor.crosshair.set()
            case .ends: NSCursor.pop()
            }
        }
        var panel: ProcessFindPanel?
        seams.mark = { mark in
            guard let mark else {
                panel?.orderOut(nil)
                panel = nil
                return
            }
            let view = FindMarkView(mark, accent: NSColor(Neon.blue)), shown = panel ?? ProcessFindPanel(view.area, takesClicks: false)
            shown.setFrame(view.area, display: false)
            shown.contentView = view
            shown.orderFrontRegardless()
            panel = shown
        }
        seams.order = { window, order in
            switch order {
            case .back:
                window.keep(onTop: false)
                window.orderBack(nil)           // it keeps the keys
            case .place(let onTop, let mode, let neighbour):
                window.keep(onTop: onTop)
                if window.isVisible { window.order(mode, relativeTo: neighbour) }
            }
        }
        seams.listen = { listen($0, $1) }
        return seams
    }

    @MainActor private static func listen(_ isHeld: Bool, _ hear: @escaping @MainActor (ProcessWindowFinder.Event) -> Void) -> () -> Void {
        // Every key is kept: the window that has them is behind the others.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: isHeld ? [.keyDown, .leftMouseDragged, .leftMouseUp] : .keyDown) { event in
            switch event.type {
            case .leftMouseDragged: hear(.move)
            case .leftMouseUp: hear(.choose)
            default: if event.keyCode == 53 { hear(.cancel) }
            }
            return nil
        }
        let ends = [NSApplication.didResignActiveNotification, NSApplication.didChangeScreenParametersNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { _ in MainActor.assumeIsolated { hear(.cancel) } }
        }
        let shields: [ProcessFindPanel] = isHeld ? [] : NSScreen.screens.map { screen in
            let shield = ProcessFindPanel(screen.frame, takesClicks: true), view = FindShieldView()
            view.hear = hear
            shield.contentView = view
            shield.orderFrontRegardless()
            return shield
        }
        return {
            if let monitor { NSEvent.removeMonitor(monitor) }
            for end in ends { NotificationCenter.default.removeObserver(end) }
            for shield in shields { shield.orderOut(nil) }
        }
    }
}
