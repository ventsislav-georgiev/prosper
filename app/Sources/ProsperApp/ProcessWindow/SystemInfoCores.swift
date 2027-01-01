import AppKit
import StatsCore
import SwiftUI

/// #3138: one core of the processor: where it stands in the reader's list, and what it is called.
struct SystemCore: Equatable, Sendable {
    let place: Int
    let kind: CPUCoreKind?
    /// From 1, among those of its kind.
    let number: Int

    /// "P1", "E1"; "Core 1" where no kinds are known.
    var short: String {
        switch kind {
        case .performance: "P\(number)"
        case .efficiency: "E\(number)"
        case nil: "Core \(number)"
        }
    }
    /// "Core 3, performance"
    var name: String {
        switch kind {
        case .performance: "Core \(number), performance"
        case .efficiency: "Core \(number), efficiency"
        case nil: "Core \(number)"
        }
    }

    /// The fast ones first, then the ones that save power, then those of no kind; each from its lowest place.
    static func all(count: Int, kinds: [CPUCoreKind?]) -> [SystemCore] {
        guard count > 0 else { return [] }
        let known = kinds.count == count
        return ([.performance, .efficiency, nil] as [CPUCoreKind?]).flatMap { kind in
            (0..<count).filter { (known ? kinds[$0] : nil) == kind }.enumerated().map { SystemCore(place: $1, kind: kind, number: $0 + 1) }
        }
    }
}

/// #3141: the parts of the processor's use, the same on the large graph and on that of a core.
extension ProcessGraphData.Series {
    static let system = Self(name: "System", color: .cpuSystem)
    static let user = Self(name: "User", color: .cpuUser)
}

extension SystemReading {
    var canBePerCore: Bool { machine.logical > 1 }
    var showsCores: Bool { isPerCore && canBePerCore }

    /// How many the last reading that worked had.
    private var coreCount: Int { samples.last { $0.cores != nil }?.cores?.count ?? machine.logical }
    var cores: [SystemCore] { SystemCore.all(count: coreCount, kinds: latest.coreKinds) }

    /// `last`: only so many samples, the newest. A reading with another number of cores is a gap: its places are other cores.
    /// #3141: system and user as on the large graph. If one of the samples has the use of the core but not the system's part,
    /// all of them show the use in one colour: no part is shown as a 0 nobody read.
    func graph(of core: SystemCore, among count: Int, last: Int) -> ProcessGraphData {
        let shown = samples.suffix(last).map { sample in
            let cores = sample.cores.flatMap { $0.count == count ? $0 : nil }
            return (time: sample.time, use: cores?[core.place], system: cores?.system(core.place))
        }
        let isSplit = shown.allSatisfy { $0.use == nil || $0.system != nil }
        return ProcessGraphData(title: "CPU", first: isSplit ? .system : .init(name: "Use", color: .cpuUser), second: isSplit ? .user : nil,
                                unit: .percent, scale: .fixed(1), samples: shown.map { one in
            ProcessGraphSample(time: one.time, first: isSplit ? one.system : one.use,
                               second: isSplit ? one.use.flatMap { use in one.system.map { max(0, use - $0) } } : nil, note: core.name)
        }, newest: taken)
    }
}

/// #3138: the speeds beside the use of the processor.
struct SystemSpeed: Equatable, Identifiable {
    /// "P", "Performance" and "Performance cores"; the first two are empty where there is one line for all cores.
    let short: String, long: String, name: String
    let value: String
    var id: String { name }

    static func all(_ reading: SystemReading) -> [SystemSpeed] {
        let speed = reading.detail.speed ?? CPUSpeed()
        guard reading.machine.performance > 0, reading.machine.efficiency > 0 else {
            return [SystemSpeed(short: "", long: "", name: "All cores", value: text(speed.performance == CPUSpeed.Part() ? speed.efficiency : speed.performance))]
        }
        return [SystemSpeed(short: "P", long: "Performance", name: "Performance cores", value: text(speed.performance)),
                SystemSpeed(short: "E", long: "Efficiency", name: "Efficiency cores", value: text(speed.efficiency))]
    }

    /// "3.92 / 4.51 GHz"
    static func text(_ part: CPUSpeed.Part) -> String {
        let now = part.now.map { String(format: "%.2f", $0) }, top = part.top.map { String(format: "%.2f", $0) }
        if now == nil, top == nil { return ProcessCellContent.dash }
        return "\([now ?? ProcessCellContent.dash, top].compactMap { $0 }.joined(separator: " / ")) GHz"
    }
}

struct SystemSpeedLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let speeds: [SystemSpeed]
    /// For a narrow window: a letter in place of the word, and a smaller font.
    let isShort: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(isShort ? 8 : 12)) {
            Text("Speed:").accessibilityHidden(true)
            ForEach(speeds) { speed in
                HStack(spacing: sz(isShort ? 4 : 6)) {
                    if !speed.short.isEmpty { Text(isShort ? speed.short : speed.long).foregroundStyle(Neon.textSecondary) }
                    Text(speed.value).monospacedDigit()
                }
                .contentShape(Rectangle())
                .help("\(speed.name): how fast they run now, and the highest speed they have")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Speed, \(speed.name.lowercased())")
                .accessibilityValue(speed.value)
            }
        }
        .font(Neon.font(isShort ? 13 : 15)).foregroundStyle(Neon.textPrimary)
        .fixedSize()
    }
}

// MARK: - The switch

private struct TurnCoresKey: EnvironmentKey { static var defaultValue: () -> Void { {} } }
extension EnvironmentValues {
    /// #3138: what the switch does.
    var turnCores: () -> Void {
        get { self[TurnCoresKey.self] }
        set { self[TurnCoresKey.self] = newValue }
    }
}

/// AppKit's, for the window's own Tab goes only through views it can see.
final class SystemSwitchView: NSButton {
    static let name = "Show one graph per core"
    var turn: () -> Void = {}
    private var shown: (generation: Int, isEnabled: Bool)?

    init() {
        super.init(frame: .zero)
        setButtonType(.switch)
        (target, action) = (self, #selector(press))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(isOn: Bool, isEnabled: Bool, _ generation: Int) {
        let state: NSControl.StateValue = isOn ? .on : .off
        if self.state != state { self.state = state }
        guard shown?.generation != generation || shown?.isEnabled != isEnabled else { return }
        shown = (generation, isEnabled)
        self.isEnabled = isEnabled
        attributedTitle = NSAttributedString(string: Self.name, attributes: [
            .font: NSFont.systemFont(ofSize: sz(12)), .foregroundColor: NSColor(isEnabled ? Neon.textPrimary : Neon.textSecondary),
        ])
        toolTip = isEnabled ? "A graph for each core in place of the one for all of them (S)" : "This Mac has only one core"
        setAccessibilityHelp(toolTip)
    }

    override var acceptsFirstResponder: Bool { isEnabled }
    @objc private func press() { turn() }
    /// AppKit's own presses it, but answers false.
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }
}

struct SystemCoreSwitch: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    /// SwiftUI sets a control's own `isEnabled` after each update, so it has to be told too.
    let isOn: Bool, isEnabled: Bool

    var body: some View { Host(isOn: isOn, isEnabled: isEnabled, generation: liveTheme.generation).disabled(!isEnabled).fixedSize() }

    private struct Host: NSViewRepresentable {
        let isOn: Bool, isEnabled: Bool, generation: Int
        func makeNSView(context: Context) -> SystemSwitchView { SystemSwitchView() }
        func updateNSView(_ view: SystemSwitchView, context: Context) {
            view.turn = context.environment.turnCores
            view.show(isOn: isOn, isEnabled: isEnabled, generation)
        }
    }
}

// MARK: - The grid

/// How much text a cell has room for: the same in every cell, and never one that is cut.
enum SystemCoreText: CaseIterable {
    /// "P1  12.3%"; under each other; without the name; "12%"; nothing.
    case line, stack, use, whole, none

    @MainActor static var font: NSFont { .monospacedDigitSystemFont(ofSize: sz(11), weight: .semibold) }
    /// To the edge of the cell, and from the plate to its text.
    static let margin: CGFloat = 2, inset: CGFloat = 2

    func lines(_ core: SystemCore, _ use: Double?) -> [String] {
        let text = SystemText.text(use, .percent)
        return switch self {
        case .line: ["\(core.short)  \(text)"]
        case .stack: [core.short, text]
        case .use: [text]
        case .whole: [use.map { String(format: "%.0f%%", $0 * 100) } ?? text]
        case .none: []
        }
    }
    /// #3575: the same without the value: no name where there is no room for one.
    func name(_ core: SystemCore) -> [String] {
        switch self {
        case .line, .stack: [core.short]
        case .use, .whole, .none: []
        }
    }

    static func size(_ lines: [String], _ font: NSFont) -> CGSize {
        let sizes = lines.map { ($0 as NSString).size(withAttributes: [.font: font]) }
        return CGSize(width: (sizes.map(\.width).max() ?? 0).rounded(.up) + 2 * inset, height: sizes.reduce(0) { $0 + $1.height.rounded(.up) } + 2)
    }

    /// Asked with the widest texts there are, so that it does not change with the numbers.
    @MainActor static func most(in cell: CGSize, _ cores: [SystemCore]) -> SystemCoreText {
        guard let widest = cores.max(by: { $0.number < $1.number }) else { return .none }
        let font = Self.font
        return allCases.first {
            let text = size($0.lines(widest, 1), font)
            return text.width + 2 * margin <= cell.width && text.height + 2 * margin <= cell.height
        } ?? SystemCoreText.none
    }
}

/// The graph of one core. Its hover text is shown by the grid, for a cell is too small for it.
class SystemCoreView: ProcessGraphView {
    private(set) var core = SystemCore(place: 0, kind: nil, number: 1), text = SystemCoreText.none
    var whenMarked: () -> Void = {}, whenFocused: () -> Void = {}

    init(_ data: ProcessGraphData) { super.init(data, style: .tool) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ data: ProcessGraphData, _ core: SystemCore, _ text: SystemCoreText) {
        if core != self.core || text != self.text { needsDisplay = true }
        (self.core, self.text) = (core, text)
        show(data)
    }

    /// System and user together, of the newest sample.
    var use: Double? { data.samples.last.flatMap { ProcessGraphPlot.value($0, isStacked: data.second != nil)?.total } }
    var lines: [String] { text.lines(core, use) }
    /// nil: nothing is marked. Where there is no sample yet, only the name.
    var hover: (lines: [ProcessGraphData.Line], at: CGPoint)? {
        guard let mark else { return nil }
        guard let marked, let x = plot.x(of: marked) else {
            guard case .pointer(let x) = mark else { return nil }
            return ([.init(text: core.name)], CGPoint(x: x, y: bounds.midY))
        }
        return (data.lines(marked), CGPoint(x: x, y: plot.point(marked)?.total ?? bounds.midY))
    }

    override var hasGrid: Bool { true }
    override func markShown() { whenMarked() }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        whenFocused()
        return super.becomeFirstResponder()
    }
    override func accessibilityLabel() -> String? { core.name }
    override func accessibilityHelp() -> String? {
        "Left and right arrow read single samples. Up and down arrow go to the other cores. Tab leaves the cores."
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        look.line.setFill()
        bounds.frame(withWidth: 1, using: .sourceOver)
        let lines = ProcessGraphStyle.shown.hasText ? lines : text.name(core)       // #3569, #3575: which core it is stays
        guard !lines.isEmpty else { return }
        let font = SystemCoreText.font, plate = CGRect(origin: CGPoint(x: SystemCoreText.margin, y: SystemCoreText.margin), size: SystemCoreText.size(lines, font))
        look.background.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: plate, xRadius: 3, yRadius: 3).fill()
        var y = plate.minY + 1
        for line in lines {
            let text = NSAttributedString(string: line, attributes: [.font: font, .foregroundColor: look.text])
            text.draw(at: CGPoint(x: plate.minX + SystemCoreText.inset, y: y))
            y += text.size().height.rounded(.up)
        }
    }
}

/// The hover text over the cells. It takes no click.
final class SystemCorePlate: NSView {
    private(set) var lines: [ProcessGraphData.Line] = []
    private var look = ProcessGraphLook(generation: 0)

    func show(_ lines: [ProcessGraphData.Line], in frame: CGRect, _ look: ProcessGraphLook) {
        (self.lines, self.look) = (lines, look)
        self.frame = frame.insetBy(dx: -1, dy: -1)      // the line around it
        isHidden = lines.isEmpty
        needsDisplay = true
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        if !lines.isEmpty { ProcessGraphPlate.draw(lines, in: bounds.insetBy(dx: 1, dy: 1), look) }
    }
}

/// One cell for each core, all of them in the room there is.
final class SystemCoreGridView: NSView {
    static let gap: CGFloat = 5
    private(set) var cells: [SystemCoreView] = []
    let plate = SystemCorePlate()
    private let make: (ProcessGraphData) -> SystemCoreView
    private var reading = SystemReading(), generation = 0, isPlacing = false
    /// #3141: the one the keys stood on last, which may be gone, and the one Tab goes to.
    private weak var stood: SystemCoreView?
    var tabCell: SystemCoreView? { cells.first { $0 === stood } ?? cells.first }

    init(make: @escaping (ProcessGraphData) -> SystemCoreView = { SystemCoreView($0) }) {
        self.make = make
        super.init(frame: .zero)
        plate.isHidden = true
        addSubview(plate)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Cores")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// As many rows as the largest divisor that is not above the square root; where that is 1, the root itself, and the last
    /// cells stay empty.
    static func shape(_ count: Int) -> (rows: Int, columns: Int) {
        guard count > 0 else { return (0, 0) }
        let root = max(1, Int(Double(count).squareRoot()))
        let rows = (1...root).last { count % $0 == 0 } ?? 1
        return rows > 1 ? (rows, count / rows) : (root, (count + root - 1) / root)
    }

    /// Line by line. The last row and column take what rounding leaves.
    static func frames(_ count: Int, in size: CGSize) -> [CGRect] {
        let (rows, columns) = shape(count)
        guard count > 0 else { return [] }
        func part(_ place: Int, of parts: Int, _ room: CGFloat) -> (CGFloat, CGFloat) {
            let one = max(0, ((room - gap * CGFloat(parts - 1)) / CGFloat(parts)).rounded(.down)), start = (one + gap) * CGFloat(place)
            return (start, place == parts - 1 ? max(0, room - start) : one)
        }
        return (0..<count).map {
            let (x, width) = part($0 % columns, of: columns, size.width), (y, height) = part($0 / columns, of: rows, size.height)
            return CGRect(x: x, y: y, width: width, height: height)
        }
    }

    func show(_ reading: SystemReading, _ generation: Int) {
        (self.reading, self.generation) = (reading, generation)
        place()
    }

    override var isFlipped: Bool { true }
    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(size)
        if size != old { needsLayout = true }
    }
    override func layout() {
        super.layout()
        place()
    }

    private func place() {
        isPlacing = true
        let cores = reading.cores, frames = Self.frames(cores.count, in: bounds.size)
        while cells.count > cores.count { cells.removeLast().removeFromSuperview() }
        let text = frames.first.map { SystemCoreText.most(in: $0.size, cores) } ?? SystemCoreText.none
        for (place, (core, frame)) in zip(cores, frames).enumerated() {
            // A cell never looks further back than it is wide: two points a sample.
            let last = Int(min(max(0, frame.width), 100_000) / ProcessGraphPlot.step) + 1
            let data = reading.graph(of: core, among: cores.count, last: last)
            if place == cells.count {
                let cell = make(data)
                cell.whenMarked = { [weak self] in self?.hover() }
                cell.whenFocused = { [weak self, weak cell] in self?.stood = cell }
                addSubview(cell, positioned: .below, relativeTo: plate)
                cells.append(cell)
            }
            let cell = cells[place]
            if cell.frame != frame { cell.frame = frame }
            cell.look(at: generation)
            cell.show(data, core, text)
        }
        isPlacing = false
        hover()
    }

    /// Of the cell under the pointer, else of the one the keys mark a sample in.
    private func hover() {
        guard !isPlacing else { return }
        func isUnder(_ cell: SystemCoreView) -> Bool { if case .pointer = cell.mark { true } else { false } }
        guard let cell = cells.first(where: isUnder) ?? cells.first(where: { $0.mark != nil }), let (lines, at) = cell.hover else {
            if !plate.isHidden { plate.show([], in: .zero, ProcessGraphLook(generation: generation)) }
            return
        }
        let point = CGPoint(x: cell.frame.minX + at.x, y: cell.frame.minY + at.y)
        plate.show(lines, in: ProcessGraphPlot.plate(ProcessGraphPlate.size(lines, cell.look), at: point, in: bounds.size), cell.look)
    }
}

struct SystemCoreGrid: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let reading: SystemReading

    var body: some View { Host(reading: reading, generation: liveTheme.generation) }

    private struct Host: NSViewRepresentable {
        let reading: SystemReading, generation: Int
        func makeNSView(context: Context) -> SystemCoreGridView { SystemCoreGridView() }
        func updateNSView(_ view: SystemCoreGridView, context: Context) { view.show(reading, generation) }
    }
}
