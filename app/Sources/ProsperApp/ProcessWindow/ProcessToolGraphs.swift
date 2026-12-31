import AppKit
import StatsCore
import SwiftUI

/// #3133: the small graphs in the toolbar: their names, which are those of System Information's sections, and their room.
enum ProcessToolGraph {
    /// Left to right. In a narrow window the last one goes first.
    static let names = ["CPU", "Memory", "Disk"]
    /// #3429: those that are off until somebody switches them on; they stand right of the others.
    static let swap = "Swap", gpu = "GPU"
    static let extras = [swap, gpu]
    static let all = names + extras
    /// #3160: those that say which program led.
    static let led: Set<String> = ["CPU", "Disk"]
    /// One graph is between these wide.
    static var least: CGFloat { sz(60) }
    static var most: CGFloat { sz(90) }
    /// Left of each graph.
    static var gap: CGFloat { sz(6) }
    /// Graphs stand in the toolbar only while the search field is at least as wide as this: they give way before a name in it.
    static var field: CGFloat { sz(280) }
    /// More samples than the widest one shows.
    static let samples = 128

    /// The names that are switched off, as they were stored. A name that is not known is ignored.
    static func off(stored: Any?) -> Set<String> { Set(stored as? [String] ?? []).intersection(names) }

    /// #3429: the extras that are switched on, as they were stored.
    static func on(stored: Any?) -> Set<String> { Set(stored as? [String] ?? []).intersection(extras) }
    static func isOn(_ name: String, _ settings: ProcessFrame.Settings) -> Bool {
        extras.contains(name) ? settings.graphsOn.contains(name) : !settings.graphsOff.contains(name)
    }
    static func turn(_ name: String, _ settings: inout ProcessFrame.Settings) {
        if extras.contains(name) { settings.graphsOn.formSymmetricDifference([name]) } else { settings.graphsOff.formSymmetricDifference([name]) }
    }
    /// #3429: what it shows. Swap is no section of its own: a press opens the page that has its graph.
    @MainActor static func section(_ name: String) -> SystemSection? { name == swap ? .swap : SystemSection.all.first { $0.name == name } }
    @MainActor static func page(_ name: String) -> String { name == swap ? SystemSection.memory.name : name }

    /// How many whole ones have room.
    static func fitting(_ count: Int, room: CGFloat) -> Int {
        var fits = 0
        while fits < count, CGFloat(fits + 1) * (least + gap) <= room + 0.5 { fits += 1 }
        return fits
    }
    static func width(_ count: Int, room: CGFloat) -> CGFloat {
        count > 0 ? max(least, min(most, room / CGFloat(count) - gap)).rounded(.down) : 0
    }
}

/// #3133: a graph of the toolbar. A press opens System Information at its page. It is a stop of the row, as a button is,
/// and takes no keys itself. Its hover text stands under it, at once: the row is not high enough for it.
final class ProcessToolGraphView: ProcessGraphView, ProcessStripStop {
    let item: ProcessStripItem
    private let section: SystemSection?
    private(set) var values: [String] = []
    var press: () -> Void = {}
    /// A question or a panel is open.
    var isQuiet: () -> Bool = { false }
    weak var hover: ProcessHover?
    var hasRing = false { didSet { if hasRing != oldValue { needsDisplay = true } } }
    private var isUnder = false { didSet { if isUnder != oldValue { needsDisplay = true } } }

    init(_ item: ProcessStripItem) {
        self.item = item
        section = ProcessToolGraph.section(item.title)
        super.init(section?.series(SystemReading()) ?? ProcessGraphData(title: item.title, first: .init(name: item.title, color: .memory)), style: .tool)
        isHidden = true                 // until it has its place
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ reading: SystemReading) {
        guard let section else { return }
        values = reading.samples.isEmpty ? [] : section.values(reading)
        show(section.series(reading))
    }

    // MARK: the hover text

    override func mouseMoved(with event: NSEvent) {
        if isQuiet() { set(nil) } else { super.mouseMoved(with: event) }
    }
    override func mouseEntered(with event: NSEvent) {
        isUnder = !isQuiet()
        super.mouseEntered(with: event)
    }
    override func mouseExited(with event: NSEvent) { leave() }
    override func viewDidHide() {
        super.viewDidHide()
        letGo()
    }
    override func viewWillMove(toWindow new: NSWindow?) {
        super.viewWillMove(toWindow: new)
        if new == nil { letGo() }
    }
    /// #3151: as `leave`, where SwiftUI may be in the middle of an update: its text goes a moment later.
    func letGo() {
        isLate = true
        leave()
        isLate = false
    }
    private var isLate = false
    /// The pointer went, or the graph did.
    func leave() {
        isUnder = false
        set(nil)
    }

    override func markShown() {
        guard case .pointer(let x) = mark, let page = window?.contentView else { hover?.show(nil, by: self, isLate: isLate); return }
        var place = convert(bounds, to: page)
        if !page.isFlipped { place.origin.y = page.bounds.height - place.maxY }
        let lines = marked.map { data.lines($0) } ?? [.init(text: item.title), .init(text: "No reading yet")]
        hover?.show(.init(lines: lines, x: place.minX + x, under: place), by: self)
    }

    // MARK: a press

    override func mouseDown(with event: NSEvent) {
        // With Control it is a right click: the row has the menu.
        if event.modifierFlags.contains(.control) { super.mouseDown(with: event) } else { press() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        (ProcessGraphStyle.isClassic ? look.background : look.plate).setFill()            // the search field's ground: the row itself has that of a large graph
        bounds.fill()
        super.draw(dirtyRect)
        look.line.setFill()
        bounds.frame(withWidth: 1, using: .sourceOver)
        if isUnder || hasRing { SystemLabel.outline(bounds) }
        if hasRing { SystemLabel.outline(bounds.insetBy(dx: 1, dy: 1)) }
    }

    // MARK: VoiceOver

    private var value: String { values.isEmpty ? "No reading yet" : values.joined(separator: ", ") }
    var spoken: String { "\(item.title), \(value). \(item.tip)" }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityValue() -> Any? { value }
    override func accessibilityHelp() -> String? { item.tip }
    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }
}

/// #3133: the hover text of the toolbar's graphs. The window has one, and only that is drawn again when it changes.
@MainActor
final class ProcessHover: ObservableObject {
    struct Shown: Equatable {
        let lines: [ProcessGraphData.Line]
        /// The pointer and the graph, from the upper left of the window's content.
        let x: CGFloat, under: CGRect
    }
    @Published private(set) var shown: Shown?
    private weak var owner: ProcessToolGraphView?

    /// nil takes away only what the same view had shown. There is one pointer: the graph it was on before lets go, also
    /// when AppKit did not say that it left; else that one would show its text again at the next second.
    func show(_ new: Shown?, by view: ProcessToolGraphView, isLate: Bool = false) {
        if new == nil, owner !== view { return }
        let before = owner
        owner = new == nil ? nil : view
        if isLate { return DispatchQueue.main.async { [weak self] in if let self, owner == nil { clear() } } }
        if before !== view { before?.leave() }
        if new != shown { shown = new }
    }
    func clear() {
        owner = nil
        if shown != nil { shown = nil }
    }
}

struct ProcessHoverLayer: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var hover: ProcessHover

    var body: some View {
        if let shown = hover.shown {
            // The layer is as large as the window's content, so both count from the same corner. SwiftUI's .global does not:
            // it begins above the title bar.
            Place(shown: shown) { Plate(lines: shown.lines, generation: liveTheme.generation) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)      // the graph says it
        }
    }

    /// Under the graph with its middle at the pointer, and inside the window.
    nonisolated static func frame(_ size: CGSize, _ shown: ProcessHover.Shown, in room: CGSize) -> CGRect {
        CGRect(origin: CGPoint(x: max(3, min(shown.x - size.width / 2, room.width - size.width - 3)), y: shown.under.maxY + 4), size: size)
    }

    private struct Place: Layout {
        let shown: ProcessHover.Shown
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            guard let plate = subviews.first else { return }
            let frame = ProcessHoverLayer.frame(plate.sizeThatFits(.unspecified), shown, in: bounds.size)
            plate.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }

    private struct Plate: NSViewRepresentable {
        let lines: [ProcessGraphData.Line], generation: Int
        func makeNSView(context: Context) -> ProcessHoverPlateView { ProcessHoverPlateView() }
        func updateNSView(_ view: ProcessHoverPlateView, context: Context) { view.show(lines, generation) }
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: ProcessHoverPlateView, context: Context) -> CGSize? {
            nsView.show(lines, generation)
            return ProcessGraphPlate.size(lines, nsView.look)
        }
    }
}

final class ProcessHoverPlateView: NSView {
    private(set) var lines: [ProcessGraphData.Line] = []
    private(set) var look = ProcessGraphLook(generation: 0)

    func show(_ lines: [ProcessGraphData.Line], _ generation: Int) {
        if generation != look.generation { look = ProcessGraphLook(generation: generation) } else if lines == self.lines { return }
        self.lines = lines
        needsDisplay = true
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { ProcessGraphPlate.draw(lines, in: bounds.insetBy(dx: 0.5, dy: 0.5), look) }
}
