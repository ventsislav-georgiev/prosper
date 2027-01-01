import AppKit
import StatsCore
import SwiftUI

/// #3100: the summary, or the left column, a thin line and the open page.
struct SystemInfoView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: SystemInfoModel

    var body: some View {
        Group {
            if let section = model.section {
                HStack(spacing: 0) {
                    SystemColumn(model: model).frame(width: SystemRowView.width).padding(sz(3))
                    Rectangle().fill(Neon.stroke).frame(width: 2)
                    section.page(model.reading).environment(\.openLeader, model.openLeader).environment(\.openAdapter, model.openAdapter).environment(\.systemCaches, model.caches).environment(\.turnCores, { [weak model] in model?.turnCores() })
                        .padding(sz(7)).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                // #3143: two lines of text beside each graph also fit with nine in the smallest window.
                let gap = sz(model.shown.count > 8 ? 2 : 4)
                VStack(spacing: gap) {
                    ForEach(Array(model.shown.enumerated()), id: \.element.name) { place, section in
                        SystemGraph(data: section.series(model.reading), lines: section.values(model.reading), key: place + 1,
                                    generation: liveTheme.generation, model: model, open: model.opens(section.name))
                            .modifier(SystemMoving(drag: model.drag, name: section.name, gap: gap))
                    }
                }
                .padding(sz(7))
            }
        }
        .background(SettingsBackground())
    }
}

/// The sections as small graphs, and Back as the last row.
struct SystemColumn: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: SystemInfoModel

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(model.shown.enumerated()), id: \.element.name) { place, section in
                SystemRow(name: section.name, data: section.series(model.reading), lines: section.values(model.reading),
                          tip: SystemMoveMenu.tip(section.name, place + 1), isChosen: section.name == model.page,
                          generation: liveTheme.generation, model: model, open: model.opens(section.name))
                    .frame(maxHeight: SystemRowView.height)
                    .modifier(SystemMoving(drag: model.drag, name: section.name, gap: 0))
            }
            SystemRow(name: SystemRowView.back, tip: "Back to all graphs (\u{2318}[ or Backspace)", generation: liveTheme.generation,
                      open: model.opens(nil))
                .frame(maxHeight: sz(model.shown.count > 8 ? 26 : 36))      // #3143: the rows need the room
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sections")
    }
}

// MARK: - AppKit's part: what the keys and the pointer can open

/// A name and the values under it. What has no room is left out, the last line first.
@MainActor
enum SystemLabel {
    static var title: NSFont { .systemFont(ofSize: sz(15), weight: .semibold) }
    static var value: NSFont { .monospacedDigitSystemFont(ofSize: sz(11.5), weight: .regular) }

    static func height(_ lines: Int) -> CGFloat { line(title) + CGFloat(lines) * line(value) }
    private static func line(_ font: NSFont) -> CGFloat { ("Ag" as NSString).size(withAttributes: [.font: font]).height.rounded(.up) }

    static func draw(_ name: String, _ lines: [String], in frame: CGRect, _ look: ProcessGraphLook, isCentred: Bool = false) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = isCentred ? .center : .natural
        var y = frame.minY
        for (text, font) in [(name, title)] + lines.map({ ($0, value) }) {
            let height = line(font)
            guard y == frame.minY || y + height <= frame.maxY + 0.5 else { return }
            (text as NSString).draw(with: CGRect(x: frame.minX, y: y, width: frame.width, height: height), options: .usesLineFragmentOrigin,
                                    attributes: [.font: font, .foregroundColor: look.text, .paragraphStyle: style])
            y += height
        }
    }

    static func isOpening(_ event: NSEvent) -> Bool {
        [36, 76, 49].contains(event.keyCode) && event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
    }

    static func outline(_ bounds: CGRect) {
        NSColor(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue).setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}

/// A graph of the summary. A press opens its section; left and right read single samples, as on every large graph.
final class SystemGraphView: ProcessGraphView, SystemMovable {
    /// The text's room, and how far the graph fades under it.
    static var room: CGFloat { sz(120) }
    static var fade: CGFloat { room + sz(50) }

    var name: String { data.title }
    var open: () -> Void = {}
    private(set) var lines: [String] = []
    private var isUnder = false { didSet { if isUnder != oldValue { needsDisplay = true } } }

    func show(_ data: ProcessGraphData, _ lines: [String]) {
        if lines != self.lines { needsDisplay = true }
        self.lines = lines
        show(data)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // #3143: in a low graph the text stands in the middle, so that its last line is not left out.
        let lines = ProcessGraphStyle.shown.hasText ? lines : []        // #3569: the name stays: it says what the graph is of
        let above = max(0, min(sz(6), (bounds.height - SystemLabel.height(lines.count)) / 2))
        SystemLabel.draw(name, lines, in: CGRect(x: sz(8), y: above, width: Self.room, height: bounds.height - above), look)
        if isUnder { SystemLabel.outline(bounds) }
    }

    // #3147
    weak var model: SystemInfoModel? { didSet { if model !== oldValue { setAccessibilityCustomActions(model == nil ? nil : SystemMoveMenu.actions(self)) } } }
    private let pointer = SystemPress()
    override func mouseDown(with event: NSEvent) { pointer.down(event) }
    override func mouseDragged(with event: NSEvent) { pointer.moved(event, self) }
    override func mouseUp(with event: NSEvent) { if pointer.up(event, self) { open() } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { pointer.end(self) }
    }
    override func menu(for event: NSEvent) -> NSMenu? { model.map { SystemMoveMenu.menu(name, $0, data) } ?? super.menu(for: event) }
    override func mouseEntered(with event: NSEvent) {
        isUnder = true
        super.mouseEntered(with: event)
    }
    override func mouseExited(with event: NSEvent) {
        isUnder = false
        super.mouseExited(with: event)
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func keyDown(with event: NSEvent) {
        guard SystemLabel.isOpening(event) else { return super.keyDown(with: event) }
        if !event.isARepeat { press() }
    }
    private func press() {
        if let window = window as? SystemInfoNSWindow { window.turn(to: name) } else { open() }
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityHelp() -> String? { "Opens \(name). Left and right arrow read single samples." }
    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }
}

/// A row of the left column: the small graph, the name and the values. Without a graph it is Back.
final class SystemRowView: NSView, SystemMovable {
    static let back = "Back"
    static var width: CGFloat { sz(168) }
    static var graphSide: CGFloat { sz(48) }
    static var height: CGFloat { max(graphSide, SystemLabel.height(2)) + sz(10) }
    static var textWidth: CGFloat { width - graphSide - sz(3 + 5 + 3) }

    let name: String, graph: ProcessGraphView?
    var open: () -> Void = {}
    private(set) var lines: [String] = [], isChosen = false
    private var look = ProcessGraphLook(generation: 0)
    private var isUnder = false { didSet { if isUnder != oldValue { needsDisplay = true } } }

    init(_ name: String, _ data: ProcessGraphData?) {
        self.name = name
        graph = data.map { ProcessGraphView($0, style: .small) }
        super.init(frame: .zero)
        focusRingType = .exterior
        if let graph {
            graph.setAccessibilityElement(false)        // the row says it
            addSubview(graph)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(name)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ data: ProcessGraphData?, _ lines: [String], isChosen: Bool, tip: String, _ generation: Int) {
        if let data { graph?.show(data) }
        graph?.look(at: generation)
        if generation != look.generation {
            look = ProcessGraphLook(generation: generation)
            (needsDisplay, needsLayout) = (true, true)
        }
        if lines != self.lines || isChosen != self.isChosen { needsDisplay = true }
        (self.lines, self.isChosen) = (lines, isChosen)
        if toolTip != tip { toolTip = tip }
        setAccessibilityValue(lines.joined(separator: ", "))
        setAccessibilitySelected(isChosen)
    }

    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        let side = min(Self.graphSide, max(0, bounds.height - sz(4)))
        graph?.frame = CGRect(x: sz(3), y: ((bounds.height - side) / 2).rounded(), width: Self.graphSide, height: side)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isChosen || isUnder {
            look.plate.withAlphaComponent(isChosen ? 1 : 0.5).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: sz(4), yRadius: sz(4)).fill()
        }
        guard let graph else {
            let height = SystemLabel.height(0)
            return SystemLabel.draw(name, [], in: CGRect(x: 0, y: ((bounds.height - height) / 2).rounded(), width: bounds.width, height: height), look,
                                    isCentred: true)
        }
        look.background.setFill()
        graph.frame.fill()
        let height = min(SystemLabel.height(lines.count), bounds.height)
        SystemLabel.draw(name, lines, in: CGRect(x: graph.frame.maxX + sz(5), y: ((bounds.height - height) / 2).rounded(), width: Self.textWidth, height: height), look)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    // #3147
    weak var model: SystemInfoModel? { didSet { if model !== oldValue { setAccessibilityCustomActions(model == nil ? nil : SystemMoveMenu.actions(self)) } } }
    private let pointer = SystemPress()
    override func mouseDown(with event: NSEvent) { pointer.down(event) }
    override func mouseDragged(with event: NSEvent) { pointer.moved(event, self) }
    override func mouseUp(with event: NSEvent) { if pointer.up(event, self) { open() } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { pointer.end(self) }
    }
    override func menu(for event: NSEvent) -> NSMenu? { model.map { SystemMoveMenu.menu(name, $0, graph?.data) } ?? super.menu(for: event) }
    override func mouseEntered(with event: NSEvent) { isUnder = true }
    override func mouseExited(with event: NSEvent) { isUnder = false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }
    override func keyDown(with event: NSEvent) {
        guard SystemLabel.isOpening(event) else { return super.keyDown(with: event) }
        if !event.isARepeat { press() }
    }
    private func press() {
        if let window = window as? SystemInfoNSWindow { window.turn(to: graph == nil ? nil : name) } else { open() }
    }
    override func accessibilityPerformPress() -> Bool {
        press()
        return true
    }
}

struct SystemGraph: NSViewRepresentable {
    let data: ProcessGraphData, lines: [String], key: Int, generation: Int
    let model: SystemInfoModel?
    let open: () -> Void

    func makeNSView(context: Context) -> SystemGraphView { SystemGraphView(faded, style: .large) }
    func updateNSView(_ view: SystemGraphView, context: Context) {
        (view.open, view.model) = (open, model)
        view.look(at: generation)
        view.show(faded, lines)
        view.toolTip = SystemMoveMenu.tip(data.title, key)
    }
    private var faded: ProcessGraphData {
        var data = data
        data.fade = SystemGraphView.fade
        return data
    }
}

struct SystemRow: NSViewRepresentable {
    let name: String
    var data: ProcessGraphData?, lines: [String] = []
    let tip: String
    var isChosen = false
    let generation: Int
    /// nil: it cannot be moved.
    var model: SystemInfoModel?
    let open: () -> Void

    func makeNSView(context: Context) -> SystemRowView { SystemRowView(name, data) }
    func updateNSView(_ view: SystemRowView, context: Context) {
        (view.open, view.model) = (open, model)
        view.show(data, lines, isChosen: isChosen, tip: tip, generation)
    }
}

// MARK: - The pages

/// The title with the part's name at the right, the graphs, which take all growth, and the numbers at the bottom.
struct SystemPage<Graphs: View, Numbers: View>: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let title: String, side: String
    @ViewBuilder let graphs: () -> Graphs
    @ViewBuilder let numbers: () -> Numbers

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            HStack(alignment: .firstTextBaseline, spacing: sz(12)) {
                Text(title).font(Neon.font(19, weight: .semibold)).fixedSize()
                Spacer(minLength: 0)
                Text(side).font(Neon.font(15)).truncationMode(.tail).help(side)
            }
            .lineLimit(1)
            graphs()
            VStack(alignment: .leading, spacing: sz(6)) { numbers() }.fixedSize(horizontal: false, vertical: true).layoutPriority(1)
        }
        .foregroundStyle(Neon.textPrimary)
    }
}

/// One graph of a page, with its name above it.
struct SystemPageGraph: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let label: String, data: ProcessGraphData
    /// #3142: what the colours mean, at the right of the name.
    var legend: [ProcessGraphData.Series] = []
    /// #3429: at the bottom it says how much time it shows.
    private var spanned: ProcessGraphData {
        var data = data
        data.showsSpan = true
        return data
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(2)) {
            if !label.isEmpty {
                HStack(spacing: sz(12)) {
                    Text(label).fixedSize()
                    Spacer(minLength: 0)
                    ForEach(legend, id: \.name) { SystemLegendItem(series: $0) }
                }
                .font(Neon.font(12)).foregroundStyle(Neon.textPrimary).accessibilityHidden(true)
            }
            ProcessGraph(data: spanned).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// One number of a box, with its name.
struct SystemFigureLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let row: SystemFigures.Row

    var body: some View {
        HStack(spacing: sz(8)) {
            Text(row.name).fixedSize()
            Spacer(minLength: 0)
            Text(row.value).monospacedDigit().fixedSize()
        }
        .font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
        .contentShape(Rectangle())
        .help(row.tip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.name)
        .accessibilityValue(row.value)
    }
}

struct SystemFigureBoxes: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let groups: [SystemFigures]
    static var width: CGFloat { sz(210) }

    var body: some View {
        HStack(alignment: .top, spacing: sz(6)) {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: sz(2)) {
                    Text(group.title).font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary).fixedSize()
                    ForEach(group.rows) { SystemFigureLine(row: $0) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, sz(6)).padding(.vertical, sz(4))
                .frame(maxWidth: Self.width, maxHeight: .infinity, alignment: .topLeading)
                .background(Neon.card)
                .overlay(Rectangle().stroke(Neon.stroke, lineWidth: 1))
                .accessibilityElement(children: .contain)
                .accessibilityLabel(group.title)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct SystemCPUPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let reading: SystemReading

    var body: some View {
        SystemPage(title: "CPU", side: reading.machine.chip) {
            if reading.showsCores {
                SystemCoreGrid(reading: reading).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SystemPageGraph(label: "", data: SystemSection.cpu.series(reading))
            }
        } numbers: {
            HStack(alignment: .firstTextBaseline, spacing: sz(14)) {
                HStack(spacing: sz(6)) {
                    Text("Utilization:")
                    Text(SystemText.text(reading.cpu, .percent)).monospacedDigit()
                }
                .font(Neon.font(15)).foregroundStyle(Neon.textPrimary).fixedSize()
                .help("How much of all processor cores is in use")
                .accessibilityElement(children: .combine)
                ViewThatFits(in: .horizontal) {
                    SystemSpeedLine(speeds: SystemSpeed.all(reading), isShort: false)
                    SystemSpeedLine(speeds: SystemSpeed.all(reading), isShort: true)
                }
            }
            SystemFigureBoxes(groups: SystemFigures.cpu(reading))
            SystemCoreSwitch(isOn: reading.showsCores, isEnabled: reading.canBePerCore)
        }
    }
}

struct SystemMemoryPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @Environment(\.systemCaches) private var caches
    let reading: SystemReading

    static func graphs(_ reading: SystemReading) -> (used: ProcessGraphData, swap: ProcessGraphData) {
        var used = SystemSection.memory.series(reading)
        used.corner = "\(SystemText.used(reading))  \(SystemText.share(reading))"
        var swap = SystemSection.swap.series(reading)
        swap.title = "Swap used"
        swap.corner = SystemText.swap(reading)
        return (used, swap)
    }

    var body: some View {
        let graphs = Self.graphs(reading)
        SystemPage(title: "Memory", side: reading.machine.memory > 0 ? "\(SystemText.size(reading.machine.memory)) installed" : "") {
            SystemPageGraph(label: "Physical memory:", data: graphs.used)
            SystemPageGraph(label: "Swap used:", data: graphs.swap)
        } numbers: {
            SystemMemoryBar(parts: SystemMemoryBar.parts(reading.detail.memory))
            if let caches { SystemCachesRow(caches: caches) }
            SystemFigureBoxes(groups: SystemFigures.memory(reading))
            SystemGrid.paging(reading.latest.paging)
        }
    }
}

struct SystemDiskPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let reading: SystemReading

    static func graphs(_ reading: SystemReading) -> (read: ProcessGraphData, write: ProcessGraphData) {
        func graph(_ name: String, _ color: ProcessGraphColor, _ value: SystemReading.Value) -> ProcessGraphData {
            var data = reading.graph(name, .init(name: name, color: color), value, unit: .bytesPerSecond, scale: .peak(floor: 1_000_000), leader: \.disk)
            data.corner = SystemText.text(reading.newest?[keyPath: value], .bytesPerSecond)
            return data
        }
        return (graph("Read", .read, \.diskRead), graph("Write", .write, \.diskWrite))
    }

    var body: some View {
        let graphs = Self.graphs(reading)
        SystemPage(title: "Disk", side: "All disks") {
            SystemPageGraph(label: "Read:", data: graphs.read)
            SystemPageGraph(label: "Write:", data: graphs.write)
        } numbers: {
            SystemFigureBoxes(groups: SystemFigures.disk(reading))
            if !reading.latest.disks.isEmpty { SystemGrid.disks(reading.latest.disks) }
            SystemHealthBox(health: reading.health)
        }
    }
}

/// #3137: both ways over all adapters, and a table of the adapters.
struct SystemNetworkPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let reading: SystemReading

    static func graphs(_ reading: SystemReading) -> (send: ProcessGraphData, receive: ProcessGraphData) {
        func graph(_ name: String, _ color: ProcessGraphColor, _ value: SystemReading.Value) -> ProcessGraphData {
            var data = reading.graph(name, .init(name: name, color: color), value, unit: .bytesPerSecond, scale: .peak(floor: 4_000))
            data.corner = SystemText.text(reading.newest?[keyPath: value], .bytesPerSecond)
            return data
        }
        return (graph("Send", .write, \.netSent), graph("Receive", .read, \.netReceived))
    }

    var body: some View {
        let graphs = Self.graphs(reading)
        SystemPage(title: "Network", side: "All adapters") {
            SystemPageGraph(label: "Send:", data: graphs.send)
            SystemPageGraph(label: "Receive:", data: graphs.receive)
        } numbers: {
            SystemAdapterTable(rows: SystemAdapter.all(reading), isRead: reading.detail.links != nil && reading.latest.network != nil)
            SystemFigureBoxes(groups: SystemFigures.network(reading))
        }
    }
}

/// #3137: up to `most` lines are seen at once; the rest is scrolled to, also with Page Up and Page Down.
struct SystemAdapterTable: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let rows: [SystemAdapter]
    /// false: nothing is said about adapters yet.
    let isRead: Bool
    @Environment(\.openAdapter) private var openAdapter

    static let most = 5
    static var line: CGFloat { sz(17) }
    static var font: NSFont { .monospacedDigitSystemFont(ofSize: sz(11), weight: .regular) }

    /// What a scroll bar that is always there takes from the lines; the heads stand over them.
    static func bar(_ lines: Int, most: Int = SystemAdapterTable.most) -> CGFloat {
        lines > most && NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    struct Column: Identifiable {
        let id: String, tip: String, width: CGFloat, value: (SystemAdapter) -> String
    }
    static let columns = [
        Column(id: "Link state", tip: "Up: connected. Down: not connected", width: 34, value: \.state),
        Column(id: "Link speed", tip: "How fast the connection can be, in bits per second", width: 72, value: \.speed),
        Column(id: "Receive", tip: "Received per second since the reading before, in bits", width: 67, value: \.receive),
        Column(id: "Send", tip: "Sent per second since the reading before, in bits", width: 67, value: \.send),
        Column(id: "Bytes received", tip: "Received while this window could be seen", width: 56, value: \.received),
        Column(id: "Bytes sent", tip: "Sent while this window could be seen", width: 56, value: \.sent),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: sz(4)) {
                Text("Adapter").frame(maxWidth: .infinity, alignment: .leading).help("The name in System Settings, or the one macOS uses itself")
                ForEach(Self.columns) { column in
                    Text(column.id).multilineTextAlignment(.trailing).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        .frame(width: sz(column.width), alignment: .trailing).help(column.tip)
                }
            }
            .font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textSecondary)
            .padding(.horizontal, sz(6)).padding(.vertical, sz(3))
            .padding(.trailing, Self.bar(rows.count))
            .accessibilityHidden(true)          // each line says it
            Rectangle().fill(Neon.stroke).frame(height: 1)
            if rows.isEmpty {
                Text(isRead ? "No adapter is in use." : "").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).frame(height: Self.line)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 0) { ForEach(rows) { row($0) } }
                        .overlay { SystemAdapterLines(rows: rows, generation: liveTheme.generation) }       // #3578
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: Self.line * CGFloat(min(rows.count, Self.most)))
            }
        }
        .background(Neon.card)
        .overlay(Rectangle().stroke(Neon.stroke, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Adapters")
    }

    private func row(_ row: SystemAdapter) -> some View {
        HStack(spacing: sz(4)) {
            Text(row.name).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Self.columns) { Text($0.value(row)).frame(width: sz($0.width), alignment: .trailing) }
        }
        .lineLimit(1)
        .font(Font(Self.font)).foregroundStyle(Neon.textPrimary)
        .padding(.horizontal, sz(6)).frame(height: Self.line)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)        // the tip is that of SystemAdapterLines, which lies over it
        .accessibilityLabel(row.name)
        .accessibilityValue(row.spoken)
        .accessibilityAction(named: "Details") { openAdapter?(row) }
    }
}

/// #3137
struct SystemGPUPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let reading: SystemReading
    static let none = "This Mac gives no numbers for its GPU."

    /// "Apple M3 Max, 40 cores"
    static func name(_ gpu: GPUSample?) -> String {
        guard let gpu else { return "" }
        return gpu.coreCount > 0 ? "\(gpu.name), \(gpu.coreCount) cores" : gpu.name
    }

    static func graphs(_ reading: SystemReading) -> (use: ProcessGraphData, memory: ProcessGraphData) {
        var use = SystemSection.gpu.series(reading)
        use.corner = SystemText.text(reading.newest?.gpu, .percent)
        var memory = reading.graph("GPU memory", .init(name: "GPU memory", color: .memory), \.gpuMemory, unit: .bytes,
                                   scale: reading.machine.memory > 0 ? .fixed(reading.machine.memory) : .peak(floor: 1_073_741_824))
        memory.corner = SystemText.used(reading, \.gpuMemory)
        return (use, memory)
    }

    var body: some View {
        if reading.hasGPU {
            let graphs = Self.graphs(reading)
            SystemPage(title: "GPU", side: Self.name(reading.latest.gpu)) {
                SystemPageGraph(label: "GPU:", data: graphs.use)
                SystemPageGraph(label: "Memory:", data: graphs.memory)
            } numbers: {
                SystemFigureBoxes(groups: SystemFigures.gpu(reading))
            }
        } else {
            SystemPage(title: "GPU", side: "") {
                Text(Self.none).font(Neon.font(13)).foregroundStyle(Neon.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } numbers: { EmptyView() }
        }
    }
}

/// What the memory is used for, as one bar, and what its colours mean. Empty until it is read.
struct SystemMemoryBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)

    struct Part: Equatable, Identifiable {
        let name: String, bytes: Double, color: ProcessGraphColor
        var id: String { name }
    }
    let parts: [Part]

    static func parts(_ memory: MemorySample?) -> [Part] {
        guard let memory else { return [] }
        return [Part(name: "App", bytes: Double(memory.app), color: .memory), Part(name: "Wired", bytes: Double(memory.wired), color: .cpuSystem),
                Part(name: "Compressed", bytes: Double(memory.compressed), color: .gpu), Part(name: "Free", bytes: Double(memory.free), color: .read)]
    }

    /// Each part as wide as its share; one that would be too thin to see gets `least`, taken from the wider ones.
    static func widths(_ parts: [Double], room: CGFloat, least: CGFloat = 6) -> [CGFloat] {
        let parts = parts.map { $0.isFinite && $0 > 0 ? $0 : 0 }, sum = parts.reduce(0, +)
        guard sum > 0, sum.isFinite, room > least * CGFloat(parts.count) else { return parts.map { _ in 0 } }
        let shares = parts.map { CGFloat($0 / sum) * room }
        let missing = shares.reduce(0) { $0 + ($1 > 0 && $1 < least ? least - $1 : 0) }
        let spare = shares.reduce(0) { $0 + max(0, $1 - least) }
        return shares.map { $0 == 0 ? 0 : $0 < least ? least : $0 - missing * ($0 - least) / max(spare, 1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            GeometryReader { place in
                let widths = Self.widths(parts.map(\.bytes), room: place.size.width)
                HStack(spacing: 0) {
                    ForEach(Array(zip(parts, widths)), id: \.0.id) { part, width in
                        let color = Color(nsColor: part.color.color)
                        LinearGradient(colors: [color.opacity(0.35), color.opacity(0.8)], startPoint: .leading, endPoint: .trailing)
                            .overlay(alignment: .trailing) { color.frame(width: min(1.5, width)) }
                            .frame(width: width)
                            .help(Self.text(part))
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: sz(32))
            .background(Neon.card)
            .overlay(Rectangle().stroke(Neon.stroke, lineWidth: 1))
            .accessibilityHidden(true)          // the legend and the numbers say it
            HStack(spacing: sz(14)) {
                ForEach(parts) { part in
                    HStack(spacing: sz(5)) {
                        RoundedRectangle(cornerRadius: 2).fill(Color(nsColor: part.color.color)).frame(width: sz(9), height: sz(9))
                        Text(part.name).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
                    }
                    .help(Self.text(part))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(part.name)
                    .accessibilityValue(SystemText.text(part.bytes, .bytes))
                }
            }
            .frame(minHeight: sz(14))
        }
    }

    private static func text(_ part: Part) -> String { "\(part.name): \(SystemText.text(part.bytes, .bytes))" }
}

// MARK: - In the main window

/// #3100: a field of the status bar. One that has a page opens it.
struct SystemField<Content: View>: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let field: ProcessStatusBar.Field, model: ProcessInspectorModel
    @ViewBuilder let content: () -> Content
    @State private var isUnder = false

    var page: String? {
        switch field.id {
        case "cpu": SystemSection.cpu.name
        case "used", "free": SystemSection.memory.name
        default: nil
        }
    }
    func press() { if let page { ProcessCommand.systemInfo(page).run(in: model) } }

    var body: some View {
        if let page {
            Button(action: press) {
                content().frame(maxHeight: .infinity).background(isUnder ? Neon.cardHi : .clear).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isUnder = $0 }
            .pointerStyle(.link)
            .help("\(field.tip). Click for the graphs.")
            .accessibilityHint("Opens System Information at \(page)")
        } else {
            content().help(field.tip)
        }
    }
}
