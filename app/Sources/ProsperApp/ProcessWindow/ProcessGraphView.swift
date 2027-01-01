import AppKit
import StatsCore
import SwiftUI

/// #3123: what a line stands for; the theme gives the colour.
enum ProcessGraphColor: CaseIterable, Sendable {
    case cpuSystem, cpuUser, memory, swap, read, write, gpu
    /// #3142: the GPU and the neural engine beside the processor, and the charge of the battery.
    case graphics, neural, charge
    /// #3146: the line around all others.
    case whole
    /// #3180: a ping without an answer.
    case lost

    /// Of the theme. One that reads under 3:1 on a card is mixed with the text colour until it does not.
    @MainActor var color: NSColor {
        let wanted: Color = switch self {
        case .cpuSystem, .swap, .neural: Neon.magenta
        case .cpuUser, .gpu: Neon.blue
        case .memory, .write: Neon.indigo
        case .read, .graphics, .charge: Neon.terminal
        case .whole: Neon.textSecondary
        case .lost: Color(red: 0.86, green: 0.2, blue: 0.18)
        }
        let classic = ProcessGraphStyle.isClassic ? ProcessGraphStyle.classic(self).map { ProcessGraphStyle.color($0) } : nil
        let base = classic ?? NSColor(wanted), text = NSColor(Neon.textPrimary), ground = Color(nsColor: ProcessGraphStyle.ground)
        for part in [0, 0.25, 0.5, 0.75] {
            guard let mixed = base.blended(withFraction: part, of: text) else { break }
            let color = Color(nsColor: mixed)
            if [Neon.card, Neon.cardHi, ground].allSatisfy({ ThemeRuntime.contrastRatio(color, $0) >= 3 }) { return mixed }
        }
        return text
    }
}

enum ProcessGraphUnit: Sendable {
    /// Of 0...1.
    case percent
    case bytes, bytesPerSecond
    /// #3142; `charge`: of 0...1, in whole percent, as a battery gives it.
    case watts, charge
    /// #3143
    case celsius, rpm
    /// #3180
    case milliseconds

    func text(_ value: Double) -> String {
        switch self {
        case .percent: String(format: "%.1f%%", value * 100)
        case .bytes: StatsFormat.bytes(value)
        case .bytesPerSecond: StatsFormat.rateMenu(value)
        case .watts: String(format: "%.1f W", value)
        case .charge: String(format: "%.0f%%", value * 100)
        case .celsius: StatsFormat.tempWhole(value)
        case .rpm: String(format: "%.0f RPM", value)
        case .milliseconds: String(format: "%.2f ms", value)
        }
    }
}

/// #3123: everything a graph shows. The same data twice draws once.
struct ProcessGraphData: Equatable {
    struct Series: Equatable {
        let name: String, color: ProcessGraphColor
    }
    /// "CPU": the name for VoiceOver, and for the sum of two series.
    var title: String
    var first: Series
    /// Stacked on the first.
    var second: Series?
    /// #3142: stacked on the second.
    var third: Series?
    /// #3146: stacked on the third.
    var fourth: Series?
    /// #3146: a line of its own around the stack, with a quiet fill; and the name of the room between the two.
    var whole: Series?, rest = ""
    /// #3143: `whole` and `first` are two lines that may cross, no line around a stack. There is no other series then.
    var areLines = false
    /// #3142: the name of the sum in the hover text, where it is not the title.
    var sum = ""
    var unit = ProcessGraphUnit.percent, scale = ProcessGraphScale.fixed(1)
    /// Oldest first.
    var samples: [ProcessGraphSample] = []
    /// The number of the last sample, counted from the first ever taken: the grid and the keyboard's mark move by it.
    var newest = 0
    /// At the upper left of a large graph.
    var corner = ""
    /// #3575: the corner says why no new value comes, and is none itself: it stays where the text is switched off.
    var cornerSaysWhy = false
    /// #3100: how far from its left edge a large graph fades into the background, for a text of the caller. 0: not at all.
    var fade: CGFloat = 0
    /// #3429: a large graph says at its lower left how much time is on screen: its samples are not always a second apart.
    var showsSpan = false
    /// #3180: samples with `lost` are marks of this colour over the full height; nil: they are gaps like any other.
    var lost: ProcessGraphColor?
    /// #3569: the whole that a fixed scale goes to, where `scale` does not go there by itself; nil: there is none.
    var most: Double?

    struct Line: Equatable {
        let text: String
        var color: ProcessGraphColor?
    }

    mutating func say(why: String) { (corner, cornerSaysWhy) = (why, true) }

    /// A third series stands only on a second.
    var isTriple: Bool { second != nil && third != nil }
    var isFourfold: Bool { isTriple && fourth != nil }
    func value(_ sample: ProcessGraphSample) -> ProcessGraphPlot.Value? {
        ProcessGraphPlot.value(sample, isStacked: second != nil, hasThird: isTriple, hasFourth: isFourfold)
    }
    /// #3569: `isFixed`: the choice of the person. What goes over a fixed scale is drawn at the upper edge.
    func scale(isFixed: Bool) -> ProcessGraphScale {
        guard isFixed, let most, most.isFinite, most > 0 else { return scale }
        return .fixed(most)
    }
    func plot(_ size: CGSize, hasGrid: Bool = true, isFixed: Bool = false) -> ProcessGraphPlot {
        ProcessGraphPlot(samples: samples, isStacked: second != nil, hasThird: isTriple, hasFourth: isFourfold, hasWhole: whole != nil, areLines: areLines, scale: scale(isFixed: isFixed),
                         newest: newest, size: size, hasGrid: hasGrid)
    }

    /// #3142: whose line the highest one is at a point: a series of 0 has its line on the one below. y runs down.
    func upper(at point: ProcessGraphPlot.Point) -> Series {
        if let whole { return areLines && !(samples.indices.contains(point.index) && ProcessGraphPlot.whole(samples[point.index]) == point.value) ? first : whole }
        if let fourth, isFourfold, point.total < point.third { return fourth }
        if let third, isTriple, point.third < point.second { return third }
        if let second, point.second < point.first { return second }
        return first
    }

    /// #3429: "4 min 10 s", from the first sample on screen to the last, gaps and all. nil: less than two.
    func span(_ visible: Range<Int>) -> String? {
        guard visible.count > 1, samples.indices.contains(visible.lowerBound), samples.indices.contains(visible.upperBound - 1) else { return nil }
        return ProcessFormat.span(samples[visible.upperBound - 1].time.timeIntervalSince(samples[visible.lowerBound].time).rounded())
    }

    /// #3133: the program that led at a sample. A gap has none.
    func leader(_ index: Int) -> ProcessLeader? {
        guard samples.indices.contains(index), value(samples[index]) != nil else { return nil }
        return samples[index].leader
    }

    /// The hover text of a sample: the sum, the series from the top of the stack down, the program that led (#3133), the
    /// time, the caller's line.
    @MainActor func lines(_ index: Int) -> [Line] {
        guard samples.indices.contains(index) else { return [] }
        let sample = samples[index]
        var lines: [Line] = []
        if areLines, let whole {
            lines = [(whole, ProcessGraphPlot.whole(sample)), (first, value(sample)?.first)].compactMap { series, value in
                value.map { Line(text: "\(series.name) \(unit.text($0))", color: series.color) }
            }
            if lines.isEmpty { lines = [Line(text: "No reading")] }
        } else if let whole {
            if let all = ProcessGraphPlot.whole(sample) {
                lines = [Line(text: "\(whole.name) \(unit.text(all))", color: whole.color)]
                if let value = value(sample) {
                    // Under a twentieth it would read 0.0.
                    if all - value.total >= 0.05 { lines.append(Line(text: "\(rest) \(unit.text(all - value.total))")) }
                    lines += parts(value)
                }
            } else {
                lines = [Line(text: "No reading")]
            }
        } else if let lost, let what = sample.lost {
            lines = [Line(text: what, color: lost)]
        } else if let value = value(sample) {
            if second != nil {
                lines = [Line(text: "\(sum.isEmpty ? title : sum) \(unit.text(value.total))")] + parts(value)
            } else {
                lines = parts(value)
            }
        } else {
            lines = [Line(text: "No reading")]
        }
        // #3133: on the graphs of the disk the same program stands for reading and writing, with both together.
        if let leader = leader(index) {
            lines.append(Line(text: "\(ProcessText.shown(leader.name)) (\(leader.id.pid))\(leader.more): \(unit.text(leader.value))"))
        }
        lines.append(Line(text: Self.clock.string(from: sample.time)))
        if let note = sample.note, !note.isEmpty { lines.append(Line(text: note)) }
        return lines
    }

    /// Each series, from the top of the stack down.
    private func parts(_ value: ProcessGraphPlot.Value) -> [Line] {
        func line(_ series: Series, _ part: Double) -> Line { Line(text: "\(series.name) \(unit.text(part))", color: series.color) }
        guard let second else { return [line(first, value.first)] }
        var lines: [Line] = []
        if let fourth, isFourfold { lines.append(line(fourth, value.total - value.third)) }
        if let third { lines.append(line(third, value.third - value.second)) }
        return lines + [line(second, value.second - value.first), line(first, value.first)]
    }

    @MainActor static let clock: DateFormatter = {
        let format = DateFormatter()
        format.dateStyle = .none
        format.timeStyle = .medium
        return format
    }()
}

/// The colours and fonts of one theme generation.
@MainActor struct ProcessGraphLook {
    let generation: Int
    let background = ProcessGraphStyle.ground, plate = NSColor(Neon.cardHi), line = ProcessGraphStyle.line, fill = ProcessGraphStyle.fill
    let text = NSColor(Neon.textPrimary), dim = NSColor(Neon.textSecondary)
    let font = NSFont.monospacedDigitSystemFont(ofSize: sz(11), weight: .regular)
    let strong = NSFont.monospacedDigitSystemFont(ofSize: sz(11), weight: .semibold)
    let series = Dictionary(uniqueKeysWithValues: ProcessGraphColor.allCases.map { ($0, $0.color) })

    func color(_ of: ProcessGraphColor) -> NSColor { series[of] ?? text }
}

/// #3123: a filled line with the newest value at the right edge, one series or two stacked. It draws again on a new
/// sample, a new size or a new theme; the mark under the pointer is a view of its own, so moving it draws no graph.
class ProcessGraphView: NSView, NSViewToolTipOwner {
    enum Style {
        /// For a cell or the toolbar: no grid, no labels, no keyboard focus; its hover text is a normal tooltip.
        case small
        /// #3133: as small, but its owner shows the hover text.
        case tool
        case large
    }
    enum Mark: Equatable {
        /// Stays where the pointer is while the samples move.
        case pointer(CGFloat)
        /// Set by the keyboard: moves with its sample.
        case sample(Int)
    }

    let style: Style
    private(set) var data: ProcessGraphData
    private(set) var look = ProcessGraphLook(generation: 0)
    private(set) var mark: Mark?
    let markView = ProcessGraphMarkView()
    private var kept: ProcessGraphPlot?
    /// #3133: opens the window of the program that led; the answer is a word why not, or nil. nil: nothing can be opened.
    var openLeader: ProcessLeaderOpen?
    /// #3133: in place of the hover text, until the mark goes on; `x`: where the pointer was.
    private(set) var word: (text: String, x: CGFloat?)?
    /// Lines behind the graph, on the background of a card.
    var hasGrid: Bool { style == .large }

    var plot: ProcessGraphPlot {
        if let kept { return kept }
        let plot = data.plot(bounds.size, hasGrid: hasGrid, isFixed: ProcessGraphStyle.shown.isFixed)
        kept = plot
        return plot
    }

    init(_ data: ProcessGraphData, style: Style) {
        self.data = data
        self.style = style
        super.init(frame: .zero)
        focusRingType = .exterior
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        markView.autoresizingMask = [.width, .height]
        addSubview(markView)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: what is shown

    func show(_ data: ProcessGraphData) {
        guard data != self.data else { return }
        self.data = data
        renew()
    }

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessGraphLook(generation: generation)
        renew()
    }

    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(size)
        guard size != old else { return }
        if style == .small {
            removeAllToolTips()
            addToolTip(bounds, owner: self, userData: nil)
        }
        renew()
    }

    private func renew() {
        kept = nil
        needsDisplay = true
        showMark()
    }

    // MARK: the mark

    /// The marked sample; nil without a mark, or when it left the graph.
    var marked: Int? {
        switch mark {
        case .pointer(let x): plot.index(at: x)
        case .sample(let number):
            // `newest` and `number` both count samples taken, so the difference is small.
            plot.visible.contains(data.samples.count - 1 - (data.newest - number)) ? data.samples.count - 1 - (data.newest - number) : nil
        case nil: nil
        }
    }

    func set(_ mark: Mark?) {
        guard mark != self.mark else { return }
        self.mark = mark
        // A hand is never quite still after a double click.
        if case .pointer(let x) = mark, let at = word?.x, abs(x - at) <= 4 {} else { word = nil }
        showMark()
    }

    /// The mark or what stands under it has changed.
    func markShown() {}

    private func showMark() {
        defer { markShown() }
        guard mark != nil, let index = marked, let x = plot.x(of: index) else { return markView.show(nil) }
        markView.show(.init(x: x, point: plot.point(index), isStacked: data.second != nil, first: look.color(data.first.color),
                            second: look.color(data.second?.color ?? data.first.color), third: data.isTriple ? data.third.map { look.color($0.color) } : nil,
                            fourth: data.isFourfold ? data.fourth.map { look.color($0.color) } : nil, outline: plot.outline(index),
                            whole: data.whole.map { look.color($0.color) }, look: look,
                            lines: style == .large ? word.map { [.init(text: $0.text)] } ?? data.lines(index) : []))
    }

    // MARK: the program that led (#3133)

    /// false: there is none at the mark.
    private func openMarked() -> Bool {
        guard let openLeader, let marked, let leader = data.leader(marked) else { return false }
        word = nil
        guard let text = openLeader(leader) else { return true }
        if case .pointer(let x) = mark { word = (text, x) } else { word = (text, nil) }
        showMark()
        NSAccessibility.post(element: self, notification: .valueChanged)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2, openLeader != nil else { return super.mouseDown(with: event) }
        set(.pointer(convert(event.locationInWindow, from: nil).x))
        _ = openMarked()
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) { set(.pointer(convert(event.locationInWindow, from: nil).x)) }
    override func mouseExited(with event: NSEvent) {
        if case .pointer = mark { set(nil) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        plot.index(at: point.x).map { data.lines($0).map(\.text).joined(separator: "\n") } ?? ""
    }

    /// #3569: the switches of all graphs, on a large one and on every one of System Information.
    override func menu(for event: NSEvent) -> NSMenu? {
        style == .large || window is SystemInfoNSWindow ? ProcessGraphSwitch.menu(data) : super.menu(for: event)
    }

    // MARK: keyboard

    override var acceptsFirstResponder: Bool { style == .large }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }
    override func resignFirstResponder() -> Bool {
        if case .sample = mark { set(nil) }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .leftArrow: move(by: -1)
        case .rightArrow: move(by: 1)
        case .home: go(to: plot.visible.lowerBound)
        case .end: go(to: plot.visible.upperBound - 1)
        default:
            if [36, 76].contains(event.keyCode), event.isARepeat || openMarked() { return }     // Return
            guard event.keyCode == 53, mark != nil else { return super.keyDown(with: event) }   // Escape
            set(nil)
        }
    }

    /// From the mark, or first to the newest sample.
    private func move(by step: Int) { go(to: marked.map { $0 + step } ?? plot.visible.upperBound - 1) }

    private func go(to index: Int) {
        let visible = plot.visible
        guard !visible.isEmpty else { return }
        let index = min(max(index, visible.lowerBound), visible.upperBound - 1)
        set(.sample(data.newest - (data.samples.count - 1 - index)))
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    // MARK: VoiceOver

    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityRoleDescription() -> String? { "graph" }
    override func accessibilityLabel() -> String? { data.title }
    override func accessibilityHelp() -> String? {
        guard style == .large else { return nil }
        let opens = openLeader != nil && data.samples.contains { $0.leader != nil }
        return "Left and right arrow read single samples." + (opens ? " Return opens the program that led." : "")
    }
    /// The marked sample, else the last one and the range of what is visible.
    override func accessibilityValue() -> Any? {
        if marked != nil, let word { return word.text }
        if let marked { return data.lines(marked).map(\.text).joined(separator: ", ") }
        let plot = self.plot
        guard let last = plot.visible.last else { return "No reading yet" }
        var parts = data.lines(last).map(\.text)
        if let low = plot.lowest, let high = plot.highest, let first = plot.visible.first {
            parts.append("lowest \(data.unit.text(low.value)), highest \(data.unit.text(high.value)) since \(ProcessGraphData.clock.string(from: data.samples[first].time))"
                         + (data.showsSpan ? data.span(plot.visible).map { ", \($0) shown" } ?? "" : ""))
        }
        return parts.joined(separator: ", ")
    }

    // MARK: drawing

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let plot = self.plot, isLarge = style == .large
        context.saveGState()
        defer { context.restoreGState() }
        // A line that begins left of the graph stays out of what is beside it; the peak's ring may stand over the right edge.
        context.clip(to: CGRect(x: 0, y: 0, width: bounds.width + 8, height: bounds.height))
        if hasGrid {
            look.background.setFill()
            bounds.fill()
            look.line.setFill()
            for x in plot.columns { CGRect(x: x.rounded(.down), y: 0, width: 1, height: bounds.height).fill(using: .sourceOver) }
            for y in plot.rows { CGRect(x: 0, y: y.rounded(.down), width: bounds.width, height: 1).fill(using: .sourceOver) }
        }
        let first = look.color(data.first.color)
        if let whole = data.whole.map({ look.color($0.color) }), let outline = plot.outline {
            fill(outline, whole, upper: \.total, lower: nil, strength: 0.4, in: context)
            stroke(outline, whole, \.total, in: context)
        }
        fill(plot.runs, first, upper: \.first, lower: nil, strength: data.areLines ? 0.4 : 1, in: context)
        if data.isFourfold, let fourth = data.fourth.map({ look.color($0.color) }) {
            fill(plot.runs, fourth, upper: \.total, lower: \.third, in: context)
            stroke(plot.runs, fourth, \.total, in: context)
        }
        if data.isTriple, let third = data.third.map({ look.color($0.color) }) {
            fill(plot.runs, third, upper: \.third, lower: \.second, in: context)
            stroke(plot.runs, third, \.third, in: context)
        }
        if let second = data.second {
            let color = look.color(second.color)
            fill(plot.runs, color, upper: \.second, lower: \.first, in: context)
            stroke(plot.runs, color, \.second, in: context)
        }
        stroke(plot.runs, first, \.first, in: context)
        // Over the lines: the ends of the ones beside it would cover the foot of a mark.
        if let lost = data.lost {
            look.color(lost).setFill()
            for index in plot.visible where data.samples[index].lost != nil {
                if let x = plot.x(of: index) { CGRect(x: x - 1, y: 0, width: ProcessGraphPlot.step, height: bounds.height).fill() }
            }
        }
        guard isLarge else { return }
        drawFade(in: context)
        look.line.setFill()
        bounds.frame(withWidth: 1, using: .sourceOver)
        // #3569: where nothing is drawn the text stays: it says why.
        let hasText = ProcessGraphStyle.shown.hasText || plot.highest == nil
        if hasText { drawSpan(plot) }
        let corner = hasText || data.cornerSaysWhy ? drawCorner() : .null       // #3575
        if ProcessGraphStyle.shown.hasPeak { drawPeak(plot, under: corner) }
    }

    /// Each sample is as wide as its two points, so a single one is seen too and the newest reaches the edge.
    private func trace(_ run: [ProcessGraphPlot.Point], _ y: KeyPath<ProcessGraphPlot.Point, CGFloat>) -> [CGPoint] {
        guard let first = run.first, let last = run.last else { return [] }
        return [CGPoint(x: first.x - 1, y: first[keyPath: y])] + run.map { CGPoint(x: $0.x, y: $0[keyPath: y]) }
            + [CGPoint(x: last.x + 1, y: last[keyPath: y])]
    }

    private func fill(_ runs: [[ProcessGraphPlot.Point]], _ color: NSColor, upper: KeyPath<ProcessGraphPlot.Point, CGFloat>,
                      lower: KeyPath<ProcessGraphPlot.Point, CGFloat>?, strength: CGFloat = 1, in context: CGContext) {
        let ends = look.fill.map { color.withAlphaComponent($0 * strength).cgColor }
        guard !runs.isEmpty, let fade = CGGradient(colorsSpace: nil, colors: ends as CFArray, locations: nil) else { return }
        let path = CGMutablePath()
        for run in runs {
            let above = trace(run, upper)
            guard let start = above.first, let end = above.last else { continue }
            path.addLines(between: above)
            if let lower {
                for point in trace(run, lower).reversed() { path.addLine(to: point) }
            } else {
                path.addLine(to: CGPoint(x: end.x, y: bounds.height))
                path.addLine(to: CGPoint(x: start.x, y: bounds.height))
            }
            path.closeSubpath()
        }
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.drawLinearGradient(fade, start: .zero, end: CGPoint(x: 0, y: bounds.height), options: [])
        context.restoreGState()
    }

    private func stroke(_ runs: [[ProcessGraphPlot.Point]], _ color: NSColor, _ y: KeyPath<ProcessGraphPlot.Point, CGFloat>, in context: CGContext) {
        let path = CGMutablePath()
        for run in runs { path.addLines(between: trace(run, y)) }
        context.addPath(path)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(style == .large ? 1.5 : 1)
        context.setLineJoin(.round)
        context.strokePath()
    }

    /// All of the background at the edge, none of it at the end; at the part p of the way 1 - p * p.
    private func drawFade(in context: CGContext) {
        guard data.fade > 0 else { return }
        let parts = (0...10).map { CGFloat($0) / 10 }
        guard let cover = CGGradient(colorsSpace: nil, colors: parts.map { look.background.withAlphaComponent(1 - $0 * $0).cgColor } as CFArray,
                                     locations: parts) else { return }
        context.saveGState()
        context.clip(to: bounds)
        context.drawLinearGradient(cover, start: .zero, end: CGPoint(x: data.fade, y: 0), options: [])
        context.restoreGState()
    }

    private func drawSpan(_ plot: ProcessGraphPlot) {
        guard data.showsSpan, bounds.height >= sz(54), let span = data.span(plot.visible) else { return }
        let text = NSAttributedString(string: span, attributes: [.font: look.font, .foregroundColor: look.text])
        let size = text.size(), height = size.height.rounded(.up) + 2
        let frame = CGRect(x: 5, y: bounds.height - height - 4, width: size.width.rounded(.up) + 10, height: height)
        look.background.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()
        text.draw(at: CGPoint(x: frame.minX + 5, y: frame.minY + 1))
    }

    private func drawCorner() -> CGRect {
        guard !data.corner.isEmpty else { return .null }
        let text = NSAttributedString(string: data.corner, attributes: [.font: look.strong, .foregroundColor: look.text])
        let size = text.size(), frame = CGRect(x: 5, y: 5, width: size.width.rounded(.up) + 10, height: size.height.rounded(.up) + 4)
        look.background.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4).fill()
        text.draw(at: CGPoint(x: frame.minX + 5, y: frame.minY + 2))
        return frame
    }

    private func drawPeak(_ plot: ProcessGraphPlot, under corner: CGRect) {
        guard let peak = data.fade > 0 ? plot.highest(from: data.fade) : plot.highest, peak.value > 0 else { return }
        let at = CGPoint(x: peak.x, y: peak.total)
        let text = NSAttributedString(string: data.unit.text(peak.value), attributes: [.font: look.font, .foregroundColor: look.text])
        let size = text.size()
        var frame = ProcessGraphPlot.label(CGSize(width: size.width.rounded(.up) + 10, height: size.height.rounded(.up) + 2), at: at,
                                           in: bounds.size, under: corner)
        if frame.minX < data.fade { frame.origin.x = at.x + 5 }     // off the caller's text
        look.plate.withAlphaComponent(0.88).setFill()
        NSBezierPath(roundedRect: frame, xRadius: frame.height / 2, yRadius: frame.height / 2).fill()
        text.draw(at: CGPoint(x: frame.minX + 5, y: frame.minY + 1))
        ProcessGraphMarkView.dot(at, look.color(data.upper(at: peak).color), look)
    }
}

/// The plate with a hover text, on a large graph and under one of the toolbar.
@MainActor
enum ProcessGraphPlate {
    private static let swatch: CGFloat = 12

    private static func texts(_ lines: [ProcessGraphData.Line], _ look: ProcessGraphLook) -> [NSAttributedString] {
        lines.enumerated().map { place, line in
            NSAttributedString(string: line.text, attributes: [.font: place == 0 ? look.strong : look.font, .foregroundColor: look.text])
        }
    }
    private static func height(_ texts: [NSAttributedString]) -> CGFloat { texts.map { $0.size().height.rounded(.up) }.max() ?? 0 }

    static func size(_ lines: [ProcessGraphData.Line], _ look: ProcessGraphLook) -> CGSize {
        let texts = texts(lines, look)
        return CGSize(width: (texts.map { $0.size().width }.max() ?? 0).rounded(.up) + swatch + 14, height: height(texts) * CGFloat(texts.count) + 8)
    }

    static func draw(_ lines: [ProcessGraphData.Line], in frame: CGRect, _ look: ProcessGraphLook) {
        let texts = texts(lines, look), height = height(texts)
        let plate = NSBezierPath(roundedRect: frame, xRadius: 5, yRadius: 5)
        look.plate.setFill()
        plate.fill()
        look.line.setStroke()
        plate.stroke()
        for (place, line) in lines.enumerated() {
            let y = frame.minY + 4 + height * CGFloat(place)
            if let color = line.color {
                look.color(color).setFill()
                NSBezierPath(roundedRect: CGRect(x: frame.minX + 7, y: y + height / 2 - 4, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
            }
            texts[place].draw(at: CGPoint(x: frame.minX + 7 + swatch, y: y))
        }
    }
}

/// #3133: what a graph asks to open the window of the program that led; on the main thread. `@MainActor` is not written:
/// Swift 6 leaves it out of the symbol in the file of `ProcessGraphView` but not in that of its subclass, and nothing links.
typealias ProcessLeaderOpen = (ProcessLeader) -> String?
private struct ProcessLeaderOpenKey: EnvironmentKey { static var defaultValue: ProcessLeaderOpen? { nil } }
extension EnvironmentValues {
    var openLeader: ProcessLeaderOpen? {
        get { self[ProcessLeaderOpenKey.self] }
        set { self[ProcessLeaderOpenKey.self] = newValue }
    }
}

/// The marked sample over the graph: a line, a dot on each series and, on a large graph, its text. It takes no click.
final class ProcessGraphMarkView: NSView {
    struct Shown {
        let x: CGFloat, point: ProcessGraphPlot.Point?, isStacked: Bool, first: NSColor, second: NSColor, third: NSColor?
        let fourth: NSColor?, outline: ProcessGraphPlot.Point?, whole: NSColor?, look: ProcessGraphLook
        let lines: [ProcessGraphData.Line]
    }
    private(set) var shown: Shown?

    func show(_ shown: Shown?) {
        guard shown != nil || self.shown != nil else { return }
        self.shown = shown
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func dot(_ at: CGPoint, _ color: NSColor, _ look: ProcessGraphLook) {
        let dot = NSBezierPath(ovalIn: CGRect(x: at.x - 2.5, y: at.y - 2.5, width: 5, height: 5))
        look.background.setFill()
        dot.fill()
        color.setStroke()
        dot.lineWidth = 1.5
        dot.stroke()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let shown else { return }
        let look = shown.look
        look.dim.setFill()
        CGRect(x: shown.x.rounded(.down), y: 0, width: 1, height: bounds.height).fill(using: .sourceOver)
        if let point = shown.outline, let whole = shown.whole { Self.dot(CGPoint(x: point.x, y: point.total), whole, look) }
        if let point = shown.point {
            if let fourth = shown.fourth { Self.dot(CGPoint(x: point.x, y: point.total), fourth, look) }
            if let third = shown.third { Self.dot(CGPoint(x: point.x, y: point.third), third, look) }
            if shown.isStacked { Self.dot(CGPoint(x: point.x, y: point.second), shown.second, look) }
            Self.dot(CGPoint(x: point.x, y: point.first), shown.first, look)
        }
        guard !shown.lines.isEmpty else { return }
        let size = ProcessGraphPlate.size(shown.lines, look)
        ProcessGraphPlate.draw(shown.lines, in: ProcessGraphPlot.plate(size, at: CGPoint(x: shown.x, y: (shown.outline ?? shown.point)?.total ?? bounds.midY), in: bounds.size), look)
    }
}

/// #3123: the same graph in SwiftUI. It takes the size it is given.
struct ProcessGraph: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let data: ProcessGraphData
    var style = ProcessGraphView.Style.large

    var body: some View { Host(data: data, style: style, generation: liveTheme.generation) }

    private struct Host: NSViewRepresentable {
        let data: ProcessGraphData, style: ProcessGraphView.Style, generation: Int
        func makeNSView(context: Context) -> ProcessGraphView { ProcessGraphView(data, style: style) }
        func updateNSView(_ view: ProcessGraphView, context: Context) {
            view.openLeader = context.environment.openLeader
            view.look(at: generation)
            view.show(data)
        }
    }
}
