import AppKit
import SwiftUI

/// #3094: one thing in a row of the window: a menu, a button or a tab.
struct ProcessStripItem: Equatable {
    let id: String
    var title: String
    var tip: String
    var symbol: String?
    var showsText = true
    var isEnabled = true
    /// nil: not a thing that is on or off.
    var isOn: Bool?
    var opensMenu = false
    /// #3150: it begins at the press and goes on while the button is held.
    var isDragged = false
    /// A separator stands before it.
    var line = false
}

/// The row of menus, the toolbar and the row of tabs. AppKit's, because Tab must reach it also while macOS's "Keyboard
/// navigation" is off, and a SwiftUI button is no stop then. The row is one stop; the arrows go along it.
struct ProcessStrip: NSViewRepresentable {
    let kind: ProcessStripView.Kind
    let items: [ProcessStripItem]
    /// #3133: the small graphs at the right end.
    var graphs: [ProcessStripItem] = []
    let generation: Int             // ThemeStore's: a new theme or size changes the look in place
    let model: ProcessInspectorModel
    let press: (_ id: String, _ view: NSView) -> Void

    func makeNSView(context: Context) -> ProcessStripView {
        let view = ProcessStripView(kind)
        view.popUp = { [weak model] in model?.frame.popUp($0, $1) }
        view.isAsking = { [weak model] in model?.isAsking ?? false }
        view.say = { [weak model] in model?.announce($0) }
        view.onDrag = { [weak model] in if let model { model.frame.finder.begin(in: model, isHeld: true, ends: $0) } }
        if kind == .tools {
            view.system = { [weak model] in model?.frame.system() }
            view.menuOf = { [weak model] in model.map { ProcessMenu.menu(ProcessMenu.ofToolbar, in: $0) } }
            view.hover = model.frame.hover
            view.onGraphs = { [weak model] in model?.graphsChanged($0) }
            model.frame.onSample = { [weak view] in view?.renewGraphs() }
        }
        view.onTab = { [weak model] back in
            guard let model else { return false }
            guard kind == .menus, !back, model.frame.settings.showsToolbar, !model.frame.systemHasTab(), !model.frame.toolsAreIdle() else {
                return model.tab(from: .bar, back: back)
            }
            model.frame.focusTools?()
            return true
        }
        view.onLeave = { [weak model] key in
            guard let model else { return }
            switch (key, kind) {
            case (.escape, _): model.focusTable?(false)
            case (.up, .tools): model.frame.focusMenus?()
            default: break
            }
        }
        let take: () -> Void = { [weak view] in view.map { _ = $0.window?.makeFirstResponder($0) } }
        switch kind {
        case .menus: model.frame.focusMenus = take
        case .tools:
            model.frame.focusTools = take
            model.frame.toolsAreIdle = { [weak view] in view?.isIdle ?? true }
        case .tabs: Self.connectTabs(view, model)       // #3543
        }
        return view
    }

    func updateNSView(_ view: ProcessStripView, context: Context) {
        view.press = press
        view.isQuiet = !context.environment.isEnabled
        view.show(items, generation, graphs: graphs)
    }

    /// All of it where there is room; else what there is, and the rest goes under >>.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ProcessStripView, context: Context) -> CGSize? {
        nsView.show(items, generation, graphs: graphs)
        if !graphs.isEmpty || items.isEmpty, let width = proposal.width, width.isFinite { return CGSize(width: width, height: nsView.look.height(kind)) }
        return CGSize(width: min(proposal.width ?? nsView.fullWidth, nsView.fullWidth), height: nsView.look.height(kind))
    }
}

@MainActor
struct ProcessStripLook {
    let generation: Int
    let text = NSColor(Neon.textPrimary), dim = NSColor(Neon.textSecondary)
    let raised = NSColor(Neon.cardHi), line = NSColor(Neon.stroke)
    /// #3543: under a tab that is dragged: the raised colour lets what is below it through.
    let ground = NSColor(Neon.bgTop).withAlphaComponent(1)
    let mark = NSColor(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue)
    let font = NSFont.systemFont(ofSize: sz(12)), symbol = sz(12.5)
    let pad = sz(6), space = sz(4), icon = sz(16), gap = sz(9)

    func height(_ kind: ProcessStripView.Kind) -> CGFloat {
        switch kind {
        case .menus: sz(22)
        case .tools: sz(26)
        case .tabs: sz(23)
        }
    }
}

/// One stop of the arrows in a row: a button, or a small graph (#3133).
@MainActor
protocol ProcessStripStop: NSView {
    var item: ProcessStripItem { get }
    var hasRing: Bool { get set }
    var spoken: String { get }
}

final class ProcessStripView: NSView {
    enum Kind { case menus, tools, tabs }
    enum Key { case escape, up }
    static let moreID = "more"

    var press: (String, NSView) -> Void = { _, _ in }
    var popUp: (NSMenu, NSView) -> Void = { _, _ in }
    var say: (String) -> Void = { _ in }
    /// #3150: the button that finds a window is pressed, with Option or without.
    var onDrag: (_ option: Bool) -> Void = { _ in }
    var onTab: (_ back: Bool) -> Bool = { _ in false }
    var onLeave: (Key) -> Void = { _ in }
    var isAsking: () -> Bool = { false }
    var isQuiet = false { didSet { if isQuiet, !oldValue { for graph in graphs { graph.letGo() } }; if isQuiet { endDrag() } } }
    // #3133: the small graphs, at the right end; only as many as have room.
    private(set) var graphs: [ProcessToolGraphView] = []
    var system: () -> SystemReading? = { nil }
    /// #3160: others are on screen now, by name.
    var onGraphs: (Set<String>) -> Void = { _ in }
    private var shownGraphs: Set<String> = []
    var menuOf: () -> NSMenu? = { nil }
    weak var hover: ProcessHover?

    // #3543: the row of tabs: a tab is dragged to another place among those that are shown, or moved by its menu.
    var onMove: (_ id: String, _ place: Int) -> Void = { _, _ in }
    /// false: it stays.
    var onStep: ((_ id: String, _ move: ProcessTabMove) -> Bool)?
    var menuOfTab: (_ id: String) -> NSMenu? = { _ in nil }
    private(set) var drag: ProcessTabDrag?

    private(set) var look = ProcessStripLook(generation: -1)
    private(set) var items: [ProcessStripItem] = []
    private(set) var buttons: [ProcessStripButton] = []
    let more = ProcessStripButton()
    /// Those that did not fit, in their order.
    private(set) var hiddenItems: [ProcessStripItem] = []
    /// The one the arrows stand on.
    private(set) var current: String?
    private let kind: Kind

    init(_ kind: Kind) {
        self.kind = kind
        super.init(frame: .zero)
        setAccessibilityElement(true)
        switch kind {
        case .menus: setAccessibilityRole(.group); setAccessibilityLabel("Menus")
        case .tools: setAccessibilityRole(.toolbar); setAccessibilityLabel("Toolbar")
        case .tabs: setAccessibilityRole(.tabGroup); setAccessibilityLabel("Tabs")
        }
        more.show(ProcessStripItem(id: Self.moreID, title: "\u{00BB}", tip: "More: what does not fit here", opensMenu: true), kind, look)
        more.setAccessibilityLabel("More")
        connect(more)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private func connect(_ button: ProcessStripButton) {
        button.target = self
        button.action = #selector(pressed)
        button.onDrag = { [weak self] in if let self, !isQuiet, !isAsking() { onDrag($0) } }
        button.sendAction(on: button.item.opensMenu ? .leftMouseDown : .leftMouseUp)    // a menu opens at the press, as menus do
        addSubview(button)
        guard kind == .tabs, button !== more else { return }
        button.onTab = { [weak self, weak button] in if let self, let button { pressTab(button, $0, $1) } }
        button.setAccessibilityCustomActions(ProcessTabMove.allCases.map { move in
            NSAccessibilityCustomAction(name: move.title) { [weak self, weak button] in
                guard let self, let button else { return false }
                return onStep?(button.item.id, move) ?? false
            }
        })
    }

    // MARK: a drag (#3543)

    private func pressTab(_ button: ProcessStripButton, _ phase: ProcessStripButton.Phase, _ event: NSEvent) {
        let x = event.locationInWindow.x, id = button.item.id
        switch phase {
        case .down:
            guard !isQuiet, !isAsking() else { return }
            drag = ProcessTabDrag(id, at: x)
            button.isHighlighted = true
        case .moved:
            guard var now = drag, now.id == id else { return }      // Escape, or the row has other tabs
            guard !isAsking() else { return endDrag() }
            now.move(to: x)
            drag = now
            if now.isMoving, !button.isLifted { button.isLifted = true }
            if now.isMoving { needsLayout = true }
        case .up:
            pressTab(button, .moved, event)
            guard let now = drag, now.id == id else { return }
            let widths = widths, count = shownCount(widths), from = buttons.firstIndex { $0 === button }
            endDrag()
            if !now.isMoving {
                if button.bounds.contains(button.convert(event.locationInWindow, from: nil)) { act(button) }
            } else if let from, from < count {
                let place = ProcessTabDrag.place(from: from, by: now.by, widths: Array(widths.prefix(count)))
                if place != from { onMove(id, place) }
            }
        }
    }

    /// All tabs stand where they stood.
    private func endDrag() {
        guard drag != nil else { return }
        drag = nil
        for button in buttons { (button.isHighlighted, button.isLifted) = (false, false) }
        needsLayout = true
    }

    /// Escape. false: no tab is being dragged.
    func cancelDrag() -> Bool {
        guard drag?.isMoving == true else { return false }
        endDrag()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endDrag() }
    }

    func show(_ new: [ProcessStripItem], _ generation: Int, graphs wanted: [ProcessStripItem] = []) {
        let restyled = generation != look.generation
        let isOther = wanted != graphs.map(\.item)
        guard restyled || new != items || isOther else { return }
        if restyled { look = ProcessStripLook(generation: generation) }
        if new.map(\.id) != items.map(\.id) {
            endDrag()
            for button in buttons { button.removeFromSuperview() }
            buttons = new.map { _ in ProcessStripButton() }
            for (button, item) in zip(buttons, new) {
                button.show(item, kind, look)
                connect(button)
            }
        } else {
            for (button, item) in zip(buttons, new) where restyled || button.item != item { button.show(item, kind, look) }
        }
        if restyled { more.show(more.item, kind, look) }
        if isOther { show(graphs: wanted) }
        for graph in graphs { graph.look(at: generation) }
        items = new
        needsLayout = true
        needsDisplay = true
    }

    // MARK: the small graphs (#3133)

    /// One that stays keeps its view.
    private func show(graphs wanted: [ProcessStripItem]) {
        let old = graphs
        graphs = wanted.map { item in old.first { $0.item == item } ?? made(item) }
        for graph in old where !graphs.contains(where: { $0 === graph }) { graph.removeFromSuperview() }
    }

    private func made(_ item: ProcessStripItem) -> ProcessToolGraphView {
        let graph = ProcessToolGraphView(item)
        graph.press = { [weak self, weak graph] in if let graph { self?.act(graph) } }
        graph.isQuiet = { [weak self] in self.map { $0.isQuiet || $0.isAsking() } ?? true }
        graph.hover = hover
        addSubview(graph)
        return graph
    }

    /// Only those on screen; with none the history is not asked for.
    func renewGraphs() {
        let seen = graphs.filter { !$0.isHidden }
        guard !seen.isEmpty, let reading = system() else { return }
        for graph in seen { graph.show(reading) }
    }

    private func placeGraphs(top: CGFloat, height: CGFloat) {
        let room = bounds.width - fullWidth, count = ProcessToolGraph.fitting(graphs.count, room: room)
        let width = ProcessToolGraph.width(count, room: room), step = width + ProcessToolGraph.gap
        var isNew = false
        for (n, graph) in graphs.enumerated() {
            if n < count {
                graph.frame = NSRect(x: bounds.maxX - CGFloat(count - n) * step + ProcessToolGraph.gap, y: top, width: width, height: height)
                isNew = isNew || graph.isHidden
            }
            if graph.isHidden != (n >= count) { graph.isHidden = n >= count }
        }
        if isNew { renewGraphs() }
        let shown = Set(graphs.prefix(count).map(\.item.title))
        if shown != shownGraphs {
            shownGraphs = shown
            onGraphs(shown)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if isQuiet || isAsking() { return nil }
        let point = convert(event.locationInWindow, from: nil)
        if kind == .tabs, let tab = buttons.first(where: { !$0.isHidden && $0.frame.contains(point) }) { return menuOfTab(tab.item.id) }
        return menuOf() ?? super.menu(for: event)
    }

    // MARK: places

    private var widths: [CGFloat] { buttons.map { $0.fullWidth + ($0.item.line ? look.gap : 0) } }
    var fullWidth: CGFloat { widths.reduce(0, +).rounded(.up) }

    /// How many fit from the left. Where not all do, the >> has its place too.
    static func fitting(_ widths: [CGFloat], room: CGFloat, more: CGFloat) -> Int {
        guard widths.reduce(0, +) > room + 0.5 else { return widths.count }
        var used = more
        for (n, width) in widths.enumerated() {
            used += width
            if used > room { return n }
        }
        return widths.count
    }

    private func shownCount(_ widths: [CGFloat]) -> Int { Self.fitting(widths, room: bounds.width, more: more.fullWidth) }

    override func layout() {
        super.layout()
        let widths = widths, count = shownCount(widths)
        let top = kind == .tabs ? 0 : sz(2), height = max(bounds.height - 2 * top, 0)
        var left: CGFloat = 0
        for (n, button) in buttons.enumerated() {
            button.isHidden = n >= count
            guard n < count else { continue }
            button.frame = NSRect(x: left + widths[n] - button.fullWidth, y: top, width: button.fullWidth, height: height)
            left += widths[n]
        }
        // #3543: while a tab is dragged the others make room for it.
        if let drag, drag.isMoving, let from = buttons.firstIndex(where: { $0.item.id == drag.id }), from < count {
            for (button, left) in zip(buttons, ProcessTabDrag.lefts(from: from, by: drag.by, widths: Array(widths.prefix(count)))) {
                button.setFrameOrigin(NSPoint(x: left, y: top))
            }
        }
        hiddenItems = Array(items.dropFirst(count))
        more.isHidden = hiddenItems.isEmpty
        more.frame = NSRect(x: left, y: top, width: more.fullWidth, height: height)
        placeGraphs(top: top, height: height)
        if let current, !stops.contains(where: { $0.item.id == current }) { self.current = stops.first?.item.id }
        showCurrent()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        look.line.setFill()
        for button in buttons where button.item.line && !button.isHidden {
            NSRect(x: (button.frame.minX - look.gap / 2).rounded(), y: sz(5), width: 1, height: max(bounds.height - sz(10), 0)).fill()
        }
    }

    // MARK: what a press does

    @objc private func pressed(_ sender: ProcessStripButton) { act(sender) }

    private func act(_ button: any ProcessStripStop) {
        guard !isQuiet, !isAsking(), button.item.isEnabled else { return }
        if button === more { popUp(moreMenu(), more) } else { press(button.item.id, button) }
    }

    func moreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in hiddenItems {
            if item.line, menu.numberOfItems > 0 { menu.addItem(.separator()) }
            let entry = ProcessMenuItem(title: item.title) { [weak self] in
                guard let self, !isAsking() else { return }
                press(item.id, more)
            }
            entry.isEnabled = item.isEnabled
            entry.state = item.isOn == true ? .on : .off
            entry.toolTip = item.tip
            entry.image = item.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            menu.addItem(entry)
        }
        return menu
    }

    // MARK: keys

    private var stops: [any ProcessStripStop] { all.filter { !$0.isHidden && $0.item.isEnabled } }
    /// #3170
    var isIdle: Bool {
        layoutSubtreeIfNeeded()
        return stops.isEmpty
    }
    private var all: [any ProcessStripStop] { buttons as [any ProcessStripStop] + [more] + (graphs as [any ProcessStripStop]) }
    override var acceptsFirstResponder: Bool { !isQuiet && !isAsking() && kind != .tabs }
    /// #3170: a toolbar with nothing to stand on is no stop of the Mac's own keyboard navigation either.
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !(kind == .tools && stops.isEmpty) && super.canBecomeKeyView }

    override func becomeFirstResponder() -> Bool {
        layoutSubtreeIfNeeded()
        if !stops.contains(where: { $0.item.id == current }) { current = stops.first?.item.id }
        showCurrent(hasKeys: true)
        sayCurrent()
        return true
    }

    override func resignFirstResponder() -> Bool {
        showCurrent(hasKeys: false)
        return true
    }

    private func showCurrent(hasKeys: Bool? = nil) {
        let hasKeys = hasKeys ?? (window?.firstResponder === self)
        for button in all { button.hasRing = hasKeys && button.item.id == current }
    }

    private func sayCurrent() {
        if let button = stops.first(where: { $0.item.id == current }) { say(button.spoken) }
    }

    private func step(_ by: Int) {
        let stops = stops
        guard !stops.isEmpty else { return }
        let place = stops.firstIndex { $0.item.id == current } ?? 0
        current = stops[(place + by + stops.count) % stops.count].item.id
        showCurrent()
        sayCurrent()
    }

    override func keyDown(with event: NSEvent) {
        guard !isQuiet, !isAsking() else { return }
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 48, held.isEmpty || held == .shift {
            if !onTab(held == .shift) { held.isEmpty ? window?.selectKeyView(following: self) : window?.selectKeyView(preceding: self) }
            return
        }
        guard held.isEmpty else { return super.keyDown(with: event) }
        let button = stops.first { $0.item.id == current }
        switch event.keyCode {
        case 123: step(-1)
        case 124: step(1)
        case 36, 49, 76: if let button, !event.isARepeat { act(button) }
        case 53: onLeave(.escape)
        case 126: onLeave(.up)
        case 125: if let button, button.item.opensMenu, !event.isARepeat { act(button) }
        default: super.keyDown(with: event)
        }
    }
}

final class ProcessStripButton: NSButton, ProcessStripStop {
    var spoken: String { accessibilityLabel() ?? item.title }
    private(set) var item = ProcessStripItem(id: "", title: "", tip: "")
    private(set) var fullWidth: CGFloat = 0
    /// The arrows stand here, and the row has the keys.
    var hasRing = false { didSet { if hasRing != oldValue { needsDisplay = true } } }
    private var isUnderPointer = false { didSet { if isUnderPointer != oldValue { needsDisplay = true } } }
    private var look: ProcessStripLook?
    private var kind = ProcessStripView.Kind.tools

    init() {
        super.init(frame: .zero)
        isBordered = false
        refusesFirstResponder = true            // the row has the keys, not one button
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ item: ProcessStripItem, _ kind: ProcessStripView.Kind, _ look: ProcessStripLook) {
        (self.item, self.kind, self.look) = (item, kind, look)
        title = item.title
        toolTip = item.tip
        isEnabled = item.isEnabled
        setAccessibilityLabel(item.title)
        setAccessibilityHelp(item.tip)
        if let isOn = item.isOn {
            setAccessibilityRole(kind == .tabs ? .radioButton : .checkBox)
            setAccessibilityValue(isOn ? 1 : 0)
        } else if item.opensMenu {
            setAccessibilityRole(.menuButton)
        }
        var width = 2 * look.pad
        if item.symbol != nil { width += look.icon }
        if item.showsText { width += textWidth + (item.symbol == nil ? 0 : look.space) }
        if kind == .tabs { width += 2 * look.pad }
        fullWidth = width.rounded(.up)
        needsDisplay = true
    }

    private var textWidth: CGFloat { (item.title as NSString).size(withAttributes: [.font: look?.font ?? .systemFont(ofSize: 12)]).width }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { isUnderPointer = true }
    var onDrag: (_ option: Bool) -> Void = { _ in }
    /// #3543: of a tab alone. AppKit would keep the mouse to itself from the press to its end, and no drag could begin.
    enum Phase { case down, moved, up }
    var onTab: ((Phase, NSEvent) -> Void)?
    /// It is being dragged, and stands over the others.
    var isLifted = false {
        didSet {
            guard isLifted != oldValue else { return }
            wantsLayer = true
            layer?.zPosition = isLifted ? 1 : 0
            needsDisplay = true
        }
    }
    override func mouseDragged(with event: NSEvent) { if let onTab { onTab(.moved, event) } else { super.mouseDragged(with: event) } }
    override func mouseUp(with event: NSEvent) { if let onTab { onTab(.up, event) } else { super.mouseUp(with: event) } }
    /// #3150: nothing is tracked here: whoever hears of the press hears the mouse too.
    override func mouseDown(with event: NSEvent) {
        if let onTab {
            if event.modifierFlags.contains(.control) { superview?.rightMouseDown(with: event) } else { onTab(.down, event) }
            return
        }
        guard item.isDragged else { return super.mouseDown(with: event) }
        if isEnabled { onDrag(event.modifierFlags.contains(.option)) }
    }
    override func mouseExited(with event: NSEvent) { isUnderPointer = false }

    override func draw(_ dirtyRect: NSRect) {
        guard let look else { return }
        let isOn = item.isOn == true, isRaised = isOn || isLifted || (isEnabled && (isHighlighted || isUnderPointer))
        if kind == .tabs {
            if isLifted { look.ground.setFill(); bounds.fill() }
            if isRaised { look.raised.setFill(); bounds.fill() }
            look.line.setFill()
            NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
            if isLifted { NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill() }
            if isOn {
                look.mark.setFill()
                NSRect(x: 0, y: isFlipped ? 0 : bounds.maxY - sz(2), width: bounds.width - 1, height: sz(2)).fill()
            }
        } else if isRaised || hasRing {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: sz(4), yRadius: sz(4))
            if isRaised { look.raised.setFill(); shape.fill() }
            (hasRing || isOn ? look.mark : look.line).setStroke()
            shape.lineWidth = hasRing ? 2 : 1
            if hasRing || isOn || isHighlighted { shape.stroke() }
        }
        let full = kind == .tabs && !isOn ? look.dim : look.text
        let colour = isEnabled ? full : look.dim.withAlphaComponent(0.45)
        var left = look.pad * (kind == .tabs ? 2 : 1)
        if let name = item.symbol,
           let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
               .init(pointSize: look.symbol, weight: .regular).applying(.init(paletteColors: [colour]))) {
            let size = image.size
            image.draw(in: NSRect(x: left + (look.icon - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            left += look.icon + look.space
        }
        guard item.showsText else { return }
        let text = NSAttributedString(string: item.title, attributes: [.font: look.font, .foregroundColor: colour])
        text.draw(at: NSPoint(x: left, y: ((bounds.height - text.size().height) / 2).rounded()))
    }
}
