import AppKit
import StatsCore

/// #3578: when a program ran, within the time since this Mac started. Seconds since 1970.
struct ProcessTimeline: Equatable {
    /// This Mac's own start; the program's start; its end, or now while it runs; now.
    let boot: Double, start: Double, end: Double, now: Double
    var isEnded = false
    static let least: CGFloat = 2

    /// `clock` is asked only for a program that has ended: one that runs was there at the reading, and nothing later is known.
    /// nil: a time is not known.
    init?(_ row: ProcessRow, boot: Double?, isEnded: Bool, clock: () -> Double) {
        guard let boot, row.id.startSeconds > 0, let age = row.age, age.isFinite, age >= 0 else { return nil }
        let start = row.id.started.timeIntervalSince1970, end = start + age, now = isEnded ? max(clock(), end) : end
        guard now > boot, end >= boot else { return nil }
        (self.boot, self.start, self.end, self.now, self.isEnded) = (boot, start, end, now, isEnded)
    }

    /// 0...1 of the time this Mac runs.
    var share: Double { min(max((end - max(start, boot)) / (now - boot), 0), 1) }

    /// From the left edge of `width`, in whole pixels and never thinner than `least`.
    func bar(_ width: CGFloat, scale: CGFloat) -> ClosedRange<CGFloat>? {
        guard width >= Self.least, scale > 0 else { return nil }
        func place(_ time: Double) -> CGFloat {
            (CGFloat(min(max((time - boot) / (now - boot), 0), 1)) * width * scale).rounded() / scale
        }
        let last = min(max(place(end), Self.least), width)
        return min(place(start), last - Self.least)...last
    }

    /// "Started 2 h 5 min ago, 14% of the time this Mac runs"
    var words: String {
        let part = share < 0.01 ? "less than 1%" : String(format: "%.0f%%", share * 100)
        func span(_ seconds: Double) -> String { ProcessFormat.span(max(seconds, 0)) ?? "" }
        return isEnded ? "Ran for \(span(end - start)), \(part) of the time this Mac runs. It has ended."
            : "Started \(span(now - start)) ago, \(part) of the time this Mac runs"
    }

    /// As macOS says it now: it moves when the clock is set.
    @Sendable static func boot() -> Double? {
        var time = timeval(), size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
    }
}

/// #3578: one thin bar on the row's own ground. It is drawn again only when the bar moves by a pixel, or for another colour,
/// size or theme.
final class ProcessTimelineCell: NSView, NSViewToolTipOwner {
    private(set) var id: ProcessIdentity?
    private weak var table: ProcessTableController?
    private var time: ProcessTimeline?, paint: ProcessRowKind?, isDim = false
    private var look: ProcessTableLook?
    private(set) var bar: ClosedRange<CGFloat>?
    /// How often it was drawn, for the tests.
    private(set) var drawings = 0

    private var scale: CGFloat { window?.backingScaleFactor ?? 1 }
    private var place: CGRect {
        let high = min(max((bounds.height / 3).rounded(), 3), bounds.height)
        return CGRect(x: 4, y: ((bounds.height - high) / 2).rounded(), width: max(bounds.width - 8, 0), height: high)
    }

    init(_ table: ProcessTableController) {
        self.table = table
        super.init(frame: .zero)
        identifier = .init(ProcessColumn.timeline.rawValue)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// true: it is drawn again.
    func show(_ id: ProcessIdentity, _ time: ProcessTimeline?, _ paint: ProcessRowKind?, isDim: Bool, _ look: ProcessTableLook) -> Bool {
        let isOther = self.look == nil || paint != self.paint || isDim != self.isDim || look.generation != self.look?.generation
        (self.id, self.time, self.paint, self.isDim, self.look) = (id, time, paint, isDim, look)
        guard measure() || isOther else { return false }
        needsDisplay = true
        return true
    }

    /// true: the bar stands elsewhere.
    private func measure() -> Bool {
        let old = bar
        bar = time?.bar(place.width, scale: scale)
        return bar != old
    }

    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(size)
        guard size != old else { return }
        removeAllToolTips()
        addToolTip(bounds, owner: self, userData: nil)      // asked for its text only when it comes up
        _ = measure()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        _ = measure()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        drawings += 1
        guard let bar, let look, let context = NSGraphicsContext.current?.cgContext else { return }
        let ink = look.inks.color(.cpuUser, on: paint), place = place
        context.saveGState()
        if isDim { context.setAlpha(0.5) }
        context.setFillColor(ink.withAlphaComponent(0.2).cgColor)
        context.fill(place)
        context.setFillColor(ink.withAlphaComponent(1).cgColor)
        context.fill(CGRect(x: place.minX + bar.lowerBound, y: place.minY, width: bar.upperBound - bar.lowerBound, height: place.height))
        context.restoreGState()
    }

    // MARK: in words

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        table?.words(self) ?? ""
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { table?.words(self) }
}
