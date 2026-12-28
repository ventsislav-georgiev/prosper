import AppKit
import StatsCore

/// #3092: the graphs inside the Process Inspector's table: which samples a cell shows, and how high.
extension ProcessGraphKind {
    /// Under it, a part of all: the system, or what was read. The colours are those of the page Performance.
    var lower: ProcessGraphColor? {
        switch self {
        case .cpu: .cpuSystem
        case .memory, .gpu: nil
        case .disk: .read
        }
    }
    var upper: ProcessGraphColor {
        switch self {
        case .cpu: .cpuUser
        case .memory: .memory
        case .disk: .write
        case .gpu: .graphics
        }
    }

    /// The value at the full height. A small program stays small beside the Mac, and a large one is never cut.
    func full(highest: Double, _ mac: ProcessTotals) -> Double {
        switch self {
        case .cpu, .gpu: 1
        case .memory: max(highest, (mac.memory ?? 0) / 4)
        case .disk: max(highest, (mac.diskRead ?? 0) + (mac.diskWritten ?? 0))
        }
    }

    /// "CPU now 4.2% of this Mac, highest 31.0% in the last 40 s". `now` as the column would write it, nil: not known.
    func words(now: String?, _ samples: [ProcessSample]) -> String {
        let name = switch self {
        case .cpu: "CPU"
        case .memory: "Memory"
        case .disk: "Disk"
        case .gpu: "GPU"
        }
        var said = now.map { "\(name) now \($0)" + (self == .cpu ? " of this Mac" : "") } ?? "\(name) now not known"
        let all = samples.compactMap { sample -> Double? in
            switch self {
            case .cpu: sample.cpu.map { $0 / ProcessFormat.cores }
            case .memory: sample.memory
            case .disk: sample.disk
            case .gpu: sample.gpu
            }
        }
        guard all.count > 1, let highest = all.max(), let first = samples.first, let last = samples.last else { return said }
        let text = switch self {
        case .cpu: ProcessFormat.percent(highest) ?? ""
        case .memory: StatsFormat.bytes(highest)
        case .disk: StatsFormat.rateMenu(highest)
        case .gpu: ProcessFormat.share(highest) ?? ""
        }
        said += ", highest \(text)"
        return said + (ProcessFormat.span(last.time.timeIntervalSince(first.time).rounded()).map { " in the last \($0)" } ?? "")
    }
}

extension ProcessColumn {
    /// nil: the column is text.
    var graph: ProcessGraphKind? {
        switch self {
        case .cpuHistory: .cpu
        case .memoryHistory: .memory
        case .diskHistory: .disk
        case .gpuHistory: .gpu
        default: nil
        }
    }
}

/// Readings beside each other that look the same, in points from `x` to `end`: `height` above the ground, of which `lower` is
/// the first series. Plain loops and numbers here: about 50 cells of 48 readings are made at each reading of the list.
struct ProcessGraphBar: Equatable {
    /// Of one reading.
    static let width: CGFloat = 2
    /// Less of the full height than this is not shown; from here on it is at least one point high.
    static let least = 0.0005

    let x: CGFloat
    var end: CGFloat
    let lower: CGFloat, height: CGFloat

    /// How many fit, a half visible one too.
    static func most(_ width: CGFloat) -> Int {
        width > 0 ? Int(min((width / Self.width).rounded(.up), CGFloat(ProcessHistory.length))) : 0
    }

    /// The newest at the right edge; a gap has none, a 0 has one without height. Heights are whole pixels.
    static func bars(_ points: [ProcessPoint], _ kind: ProcessGraphKind, _ mac: ProcessTotals, size: CGSize, scale: CGFloat = 1,
                     cores: Double = ProcessFormat.cores) -> [ProcessGraphBar] {
        var bars: [ProcessGraphBar] = []
        guard size.height > 0, scale > 0 else { return bars }
        let count = points.count, first = max(count - most(size.width), 0)
        let unit = kind == .cpu ? cores : 1         // CPU is a share of the whole Mac
        var highest = 0.0, place = first
        if kind != .cpu {
            while place < count {
                let all = points[place].all
                if all > highest { highest = all }
                place += 1
            }
        }
        let full = kind.full(highest: highest, mac), high = Double(size.height), pixel = Double(scale)
        bars.reserveCapacity(count - first)
        var isOpen = false, last = ProcessGraphBar(x: 0, end: 0, lower: 0, height: 0)
        place = first
        while place < count {
            let point = points[place], all = point.all / unit
            place += 1
            guard all >= 0 else {                   // NaN: a gap
                if isOpen { bars.append(last) }
                isOpen = false
                continue
            }
            var height = 0.0, lower = 0.0
            let share = full > 0 ? all / full : 0
            if share > least {
                height = (high * (share < 1 ? share : 1) * pixel).rounded() / pixel
                if height < 1 { height = 1 }
                if height > high { height = high }
                let part = point.part / unit
                lower = part > 0 ? (height * (part < all ? part / all : 1) * pixel).rounded() / pixel : 0
            }
            let end = size.width - width * CGFloat(count - place)
            if isOpen, last.height == height, last.lower == lower {
                last.end = end
            } else {
                if isOpen { bars.append(last) }
                last = ProcessGraphBar(x: end - width, end: end, lower: lower, height: height)
                isOpen = true
            }
        }
        if isOpen { bars.append(last) }
        return bars
    }

    /// The filled parts, and the line over them, which also joins two heights beside each other.
    struct Parts {
        var lower: [CGRect] = [], upper: [CGRect] = [], lowerLine: [CGRect] = [], upperLine: [CGRect] = []

        /// `isCovering`: the line hides what is under it, so a bar that is only line needs no filled part.
        init(_ bars: [ProcessGraphBar], isCovering: Bool = false) {
            let count = bars.count
            var place = 0
            upper.reserveCapacity(count)
            upperLine.reserveCapacity(3 * count)
            while place < count {
                let bar = bars[place]
                place += 1
                guard bar.height > 0 else { continue }
                let wide = bar.end - bar.x, top = bar.height - 1, isUpper = bar.height > bar.lower
                if !isCovering || bar.height != 1 {
                    if bar.lower > 0 { lower.append(CGRect(x: bar.x, y: 0, width: wide, height: bar.lower)) }
                    if isUpper { upper.append(CGRect(x: bar.x, y: bar.lower, width: wide, height: bar.height - bar.lower)) }
                }
                line(CGRect(x: bar.x, y: top, width: wide, height: 1), isUpper)
                if place > 1 {
                    let other = bars[place - 2]
                    if other.end == bar.x, other.height < top {
                        line(CGRect(x: bar.x, y: other.height, width: ProcessGraphBar.width / 2, height: top - other.height), isUpper)
                    }
                }
                if place < count {
                    let other = bars[place]
                    if other.x == bar.end, other.height < top {
                        line(CGRect(x: bar.end - ProcessGraphBar.width / 2, y: other.height, width: ProcessGraphBar.width / 2, height: top - other.height), isUpper)
                    }
                }
            }
        }

        private mutating func line(_ part: CGRect, _ isUpper: Bool) {
            if isUpper { upperLine.append(part) } else { lowerLine.append(part) }
        }
    }

    /// A picture that one more reading of the same kind leaves as it is.
    struct Still: Equatable {
        let lower: CGFloat, height: CGFloat

        /// nil: the next reading moves it. No ink at all, or one height from edge to edge.
        init?(_ bars: [ProcessGraphBar], width: CGFloat) {
            if bars.allSatisfy({ $0.height == 0 }) {
                (lower, height) = (0, 0)
            } else if bars.count == 1, let bar = bars.first, bar.x <= 0, bar.end >= width {
                (lower, height) = (bar.lower, bar.height)
            } else {
                return nil
            }
        }
    }
}

/// The colours of the graphs on the ground of a row: those of the page Performance, moved towards the row's text where they
/// would not be seen on its fill.
@MainActor
struct ProcessGraphInks {
    static let leastContrast = 3.0
    private let plain: [ProcessGraphColor: NSColor]
    private let onPaint: [ProcessRowKind: [ProcessGraphColor: NSColor]]

    init(_ paints: [ProcessRowKind: ProcessRowPaint]) {
        let plain = Dictionary(uniqueKeysWithValues: ProcessGraphColor.allCases.map { ($0, $0.color) })
        self.plain = plain
        onPaint = paints.mapValues { paint in plain.mapValues { Self.readable($0, on: paint) } }
    }

    func color(_ color: ProcessGraphColor, on kind: ProcessRowKind?) -> NSColor {
        kind.flatMap { onPaint[$0]?[color] } ?? plain[color] ?? .labelColor
    }

    private static func readable(_ color: NSColor, on paint: ProcessRowPaint) -> NSColor {
        for part in [0, 0.2, 0.4, 0.6, 0.8] {
            if let mixed = color.blended(withFraction: part, of: paint.text), ProcessRowPaint.contrast(mixed, paint.fill) >= leastContrast { return mixed }
        }
        return paint.text
    }
}

/// The four colours of one graph on one ground.
@MainActor
struct ProcessGraphPens {
    private let lower: CGColor, upper: CGColor, lowerLine: CGColor, upperLine: CGColor

    init(_ inks: ProcessGraphInks, _ kind: ProcessGraphKind, on paint: ProcessRowKind?) {
        let above = inks.color(kind.upper, on: paint), below = inks.color(kind.lower ?? kind.upper, on: paint)
        lower = below.withAlphaComponent(0.75).cgColor
        upper = above.withAlphaComponent(0.45).cgColor
        lowerLine = below.withAlphaComponent(1).cgColor
        upperLine = above.withAlphaComponent(1).cgColor
    }

    func draw(_ bars: [ProcessGraphBar], in place: CGRect, isDim: Bool, _ context: CGContext) {
        let parts = ProcessGraphBar.Parts(bars, isCovering: !isDim)
        context.saveGState()
        context.clip(to: place)
        context.translateBy(x: place.minX, y: place.minY)
        if isDim { context.setAlpha(0.5) }
        fill(parts.lower, lower, context)
        fill(parts.upper, upper, context)
        fill(parts.lowerLine, lowerLine, context)       // the lines stand on the filled parts
        fill(parts.upperLine, upperLine, context)
        context.restoreGState()
    }

    private func fill(_ parts: [CGRect], _ color: CGColor, _ context: CGContext) {
        guard !parts.isEmpty else { return }
        context.setFillColor(color)
        context.fill(parts)
    }
}

/// A graph on the row's own ground. It keeps no samples: it asks for those that fit when it is drawn, and it is drawn again
/// only for another program, colour, size or theme, and for a new reading that changes the picture.
final class ProcessGraphCell: NSView, NSViewToolTipOwner {
    let column: ProcessColumn, kind: ProcessGraphKind
    private(set) var id: ProcessIdentity?
    private weak var table: ProcessTableController?
    private var reading = -1, paint: ProcessRowKind?, isDim = false
    private var look: ProcessTableLook?
    /// Of this look and this colour of the row.
    private var pens: ProcessGraphPens?
    /// What was drawn last, if it stood still.
    private var still: ProcessGraphBar.Still?
    /// How often it was drawn, for the tests.
    private(set) var drawings = 0

    /// The graph's own place: a point of the row stays free above and below it.
    private var place: CGRect { CGRect(x: 2, y: 1, width: max(bounds.width - 4, 0), height: max(bounds.height - 2, 0)) }
    var most: Int { ProcessGraphBar.most(place.width) }

    init(_ column: ProcessColumn, _ kind: ProcessGraphKind, _ table: ProcessTableController) {
        (self.column, self.kind, self.table) = (column, kind, table)
        super.init(frame: .zero)
        identifier = .init(column.rawValue)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// true: it is drawn again.
    func show(_ id: ProcessIdentity, reading: Int, _ paint: ProcessRowKind?, isDim: Bool, _ look: ProcessTableLook) -> Bool {
        let isRecoloured = paint != self.paint || look.generation != self.look?.generation
        let isOther = isRecoloured || id != self.id || isDim != self.isDim
        guard isOther || reading != self.reading else { return false }
        if isRecoloured { pens = nil }
        (self.id, self.reading, self.paint, self.isDim, self.look) = (id, reading, paint, isDim, look)
        // Most programs do nothing. A drawing that is still to come (a new size) stays asked for.
        if !isOther, let still, let table, still == ProcessGraphBar.Still(bars(id, table), width: place.width) { return false }
        needsDisplay = true
        return true
    }

    private func bars(_ id: ProcessIdentity, _ table: ProcessTableController) -> [ProcessGraphBar] {
        ProcessGraphBar.bars(table.points(id, most, kind), kind, table.totals, size: place.size, scale: window?.backingScaleFactor ?? 1)
    }

    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(size)
        guard size != old else { return }
        removeAllToolTips()
        addToolTip(bounds, owner: self, userData: nil)      // asked for its text only when it comes up
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let id, let look, let table, let context = NSGraphicsContext.current?.cgContext else { return }
        drawings += 1
        let bars = bars(id, table), place = place
        still = ProcessGraphBar.Still(bars, width: place.width)
        let pens = pens ?? ProcessGraphPens(look.inks, kind, on: paint)
        self.pens = pens
        pens.draw(bars, in: place, isDim: isDim, context)
    }

    // MARK: in words

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        table?.words(self) ?? ""
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { table?.words(self) }
}
