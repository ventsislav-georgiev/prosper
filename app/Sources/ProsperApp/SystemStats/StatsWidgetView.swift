// What each menu bar item of System Stats shows: a small label above the value, a filled line, both, two network rates or a
// battery, coloured by the module's threshold ramp. Mirrors exelban/Stats. Monospaced digits and a reserved width keep the
// item from resizing (and shoving its neighbours) as the reading changes. Below it, the rings of the popup.

import CoreText
import StatsCore
import SwiftUI

@MainActor
private var thickness: CGFloat { NSStatusBar.system.thickness }

/// One small filled line chart, as drawn: two equal ones look the same.
struct StatsLine: Equatable {
    /// Each height in 255ths, about a tenth of a pixel in the menu bar.
    let levels: [UInt8]

    /// `normalizeToMax` rescales to the window's own max (for unbounded metrics like power); otherwise 0…1. NaN draws as 0.
    init(_ values: [Double], normalizeToMax: Bool) {
        let top = normalizeToMax ? Swift.max(values.filter { !$0.isNaN }.max() ?? 1, 0.0001) : 1.0
        levels = values.map { StatsItemFace.part($0 / top) }.map { UInt8(($0 * 255).rounded()) }
    }
}

/// Everything one item draws, as a value: an equal face is neither measured nor drawn again (#3153).
struct StatsItemFace: Equatable {
    enum Content: Equatable {
        case reading(line: StatsLine?, label: String?, value: String?, sample: String, tone: RGBAColor)
        case rates(up: String, down: String, upTone: RGBAColor, downTone: RGBAColor)
        case battery(charge: Double, charging: Bool, tone: RGBAColor)
    }
    let content: Content
    let alignment: StatsWidgetAlignment
    /// Of the menu bar.
    let height: CGFloat
    /// The theme's size, which `sz` reads.
    let scale: CGFloat

    @MainActor
    init(_ module: StatsModule, _ snap: StatsSnapshot, style: StatsWidgetStyle) {
        let cfg = style.config(module), tone = cfg.rampTone(module.rampValue(snap) ?? 0)
        alignment = style.alignment
        height = thickness
        scale = ThemeRuntime.scale
        switch module {
        case .network:
            content = .rates(up: StatsFormat.rateMenu(snap.network?.uploadBytesPerSec ?? 0),
                             down: StatsFormat.rateMenu(snap.network?.downloadBytesPerSec ?? 0), upTone: cfg.up, downTone: cfg.down)
        case .battery:
            content = .battery(charge: Self.part(snap.battery?.charge ?? 0), charging: snap.battery?.isCharging ?? false, tone: tone)
        default:
            let key = cfg.mode == .textOnly ? nil : module.historyKey, text = cfg.mode != .graph
            content = .reading(line: key.map { StatsLine(snap.histories[$0] ?? [], normalizeToMax: $0 == "power") },
                               label: text && cfg.showLabel ? module.shortLabel : nil,
                               value: text ? module.primaryText(snap, showUnit: cfg.showUnit) : nil,
                               sample: module.primaryWidthSample(), tone: tone)
        }
    }

    /// 0…1, NaN as 0.
    static func part(_ value: Double) -> Double { value.isNaN ? 0 : min(1, max(0, value)) }
}

/// A face laid out: its size and its pieces, origin at the top left. Colours are resolved while drawing, as AppKit draws the
/// item once for each appearance (light and dark menu bar, pressed).
@MainActor
struct StatsItemPlan {
    enum Ink: Equatable {
        case secondary, white
        case tone(RGBAColor, Double = 1)
        var color: NSColor {
            switch self {
            case .secondary: .secondaryLabelColor
            case .white: .white
            case .tone(let c, let part): NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a * part)
            }
        }
    }
    enum Shape {
        /// The box's top left is the frame's origin, `ascent` the way down to the base line.
        case text(CTLine, ascent: CGFloat)
        case fill(CGPath), stroke(CGPath, CGFloat)
        /// Filled, and cut at its frame as SwiftUI's canvas did.
        case cut(CGPath)
        case symbol(NSImage)
    }
    struct Piece {
        let shape: Shape
        let frame: CGRect
        let ink: Ink
    }

    private(set) var size = CGSize.zero
    private(set) var pieces: [Piece] = []
    /// Pixels per point: a text's box ends on whole pixels.
    private let pixels: CGFloat

    private static func font(_ size: CGFloat, digits: Bool) -> NSFont {
        let plain = NSFont.systemFont(ofSize: size, weight: .semibold)
        var d = plain.fontDescriptor.withDesign(.rounded) ?? plain.fontDescriptor
        if digits {
            d = d.addingAttributes([.featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                                        .selectorIdentifier: kMonospacedNumbersSelector]]])
        }
        return NSFont(descriptor: d, size: size) ?? plain
    }
    /// A font with the height of its line and the way down to the base line as SwiftUI had them (measured beside the SwiftUI
    /// item at one and two pixels per point, #3153).
    private struct Face {
        let font: NSFont
        let height: CGFloat, base: CGFloat
    }
    private static let labelFont = Face(font: font(8, digits: false), height: 10, base: 8)
    private static let valueFont = Face(font: font(11, digits: true), height: 14, base: 11)
    private static let rateFont = Face(font: font(9, digits: true), height: 11, base: 9)

    private struct Box {
        let line: CTLine
        let size: CGSize
        let ascent: CGFloat
    }

    private func box(_ text: String, _ face: Face) -> Box {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: face.font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]))
        let wide = CTLineGetTypographicBounds(line, nil, nil, nil)
        return Box(line: line, size: CGSize(width: up(wide), height: face.height), ascent: face.base)
    }
    private func up(_ v: CGFloat) -> CGFloat { ((v * pixels) - 0.001).rounded(.up) / pixels }
    private func snap(_ v: CGFloat) -> CGFloat { (v * pixels).rounded() / pixels }
    /// Its edges on whole pixels.
    private func snap(_ r: CGRect) -> CGRect {
        CGRect(x: snap(r.minX), y: snap(r.minY), width: snap(r.maxX) - snap(r.minX), height: snap(r.maxY) - snap(r.minY))
    }

    /// `mirrored`: right to left, the pieces in the other order as SwiftUI had them; a line keeps its direction.
    init(_ face: StatsItemFace, pixels: CGFloat, mirrored: Bool) {
        self.pixels = max(1, pixels)
        let high = face.height, pad = 3 * face.scale
        var x = pad
        switch face.content {
        case .reading(let line, let label, let value, let sample, let tone):
            if let line {
                let h = max(0, high - 10 * face.scale)
                let frame = CGRect(x: x, y: (high - h) / 2, width: 24 * face.scale, height: h)
                chart(line, frame, tone)
                x = frame.maxX
            }
            guard let value else { break }
            if line != nil { x += 4 * face.scale }
            let name = label.map { box($0, Self.labelFont) }, text = box(value, Self.valueFont)
            let reserved = max(box(sample, Self.valueFont).size.width, text.size.width), wide = max(reserved, name?.size.width ?? 0)
            /// Where a piece this wide stands in the column.
            func at(_ w: CGFloat, _ room: CGFloat) -> CGFloat {
                switch face.alignment { case .leading: 0; case .center: (room - w) / 2; case .trailing: room - w }
            }
            var y = (high - text.size.height - (name.map { $0.size.height - 2 } ?? 0)) / 2
            if let name {
                add(name, x + at(name.size.width, wide), y, .secondary)
                y += name.size.height - 2
            }
            add(text, x + at(reserved, wide) + at(text.size.width, reserved), y, .tone(tone))
            x += wide
        case .rates(let up, let down, let upTone, let downTone):
            // Room for a realistic worst case ("99.9 MB/s", about 800 Mbps); a rarer burst grows the item a hair.
            let rows = [(up, "↑", upTone), (down, "↓", downTone)].map { rate, arrow, tone in
                (rate: box(rate, Self.rateFont), arrow: box(arrow, Self.rateFont), room: box("99.9 MB/s" + arrow, Self.rateFont).size.width, tone: tone)
            }
            let gap = 2 * face.scale
            let wide = rows.map { max($0.room, $0.rate.size.width + gap + $0.arrow.size.width) }.max() ?? 0
            var y = (high - rows.map(\.rate.size.height).reduce(0, +) + 2) / 2
            for row in rows {
                let arrowX = x + wide - row.arrow.size.width
                add(row.arrow, arrowX, y, .tone(row.tone))
                add(row.rate, arrowX - gap - row.rate.size.width, y, .tone(row.tone))
                y += row.rate.size.height - 2
            }
            x += wide
        case .battery(let charge, let charging, let tone):
            let s = face.scale, h = max(11, high - 11 * s), w = h * 1.9, y = (high - h) / 2
            func round(_ r: CGRect, _ radius: CGFloat) -> CGPath { RoundedRectangle(cornerRadius: radius).path(in: r).cgPath }
            let shell = snap(CGRect(x: x, y: y, width: w, height: h))
            pieces.append(Piece(shape: .stroke(round(shell, 3 * s), 1.4 * s), frame: shell, ink: .secondary))
            let level = snap(CGRect(x: x + 2 * s, y: y + 2 * s, width: max(2 * s, (w - 4 * s) * charge), height: h - 4 * s))
            pieces.append(Piece(shape: .fill(round(level, 1.5 * s)), frame: level, ink: .tone(tone)))
            if charging, let bolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: h * 0.55, weight: .bold).applying(.init(paletteColors: [.white]))) {
                let r = bolt.size
                pieces.append(Piece(shape: .symbol(bolt), frame: CGRect(x: x + (w - r.width) / 2, y: y + (h - r.height) / 2, width: r.width, height: r.height), ink: .white))
            }
            let knob = snap(CGRect(x: x + w + 1, y: (high - h * 0.4) / 2, width: 2 * s, height: h * 0.4))
            pieces.append(Piece(shape: .fill(round(knob, 0.5)), frame: knob, ink: .secondary))
            x += w + 1 + 2 * s
        }
        size = CGSize(width: up(x + pad), height: high)
        if mirrored { mirror() }
    }

    private mutating func add(_ box: Box, _ x: CGFloat, _ y: CGFloat, _ ink: Ink) {
        pieces.append(Piece(shape: .text(box.line, ascent: box.ascent), frame: CGRect(origin: CGPoint(x: snap(x), y: (y * pixels).rounded(.down) / pixels), size: box.size), ink: ink))
    }

    private mutating func chart(_ line: StatsLine, _ r: CGRect, _ tone: RGBAColor) {
        guard line.levels.count > 1 else { return }
        let path = CGMutablePath()
        path.addLines(between: line.levels.enumerated().map { i, level in
            CGPoint(x: r.minX + r.width * CGFloat(i) / CGFloat(line.levels.count - 1), y: r.minY + r.height * (1 - CGFloat(level) / 255))
        })
        let under = CGMutablePath()
        under.addPath(path)
        under.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        under.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        under.closeSubpath()
        pieces.append(Piece(shape: .fill(under), frame: r, ink: .tone(tone, 0.22)))
        // The stroke of 120 points crosses itself again and again, which made it the dear part of each copy. Its outline is
        // worked out once per change and then only filled, in about a thirtieth of the time.
        let outline = path.copy(strokingWithWidth: 1.5, lineCap: .butt, lineJoin: .miter, miterLimit: 10).normalized(using: .winding)
        pieces.append(Piece(shape: .cut(outline), frame: r, ink: .tone(tone)))
    }

    private mutating func mirror() {
        pieces = pieces.map { p in
            let frame = CGRect(origin: CGPoint(x: size.width - p.frame.maxX, y: p.frame.minY), size: p.frame.size)
            var move = CGAffineTransform(translationX: frame.minX - p.frame.minX, y: 0)
            let shape: Shape = switch p.shape {
            case .fill(let path): .fill(path.copy(using: &move) ?? path)
            case .stroke(let path, let w): .stroke(path.copy(using: &move) ?? path, w)
            case .cut(let path): .cut(path.copy(using: &move) ?? path)
            case .text, .symbol: p.shape
            }
            return Piece(shape: shape, frame: frame, ink: p.ink)
        }
    }

    /// Into a context whose y goes down, with the current drawing appearance.
    func draw(in ctx: CGContext) {
        for p in pieces {
            switch p.shape {
            case .text(let line, let ascent):
                p.ink.color.setFill()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: p.frame.minX, y: snap(p.frame.minY + ascent))
                CTLineDraw(line, ctx)
            case .fill(let path):
                p.ink.color.setFill()
                ctx.addPath(path)
                ctx.fillPath()
            case .stroke(let path, let width):
                p.ink.color.setStroke()
                ctx.setLineWidth(width)
                ctx.addPath(path)
                ctx.strokePath()
            case .cut(let path):
                ctx.saveGState()
                ctx.clip(to: p.frame)
                p.ink.color.setFill()
                ctx.addPath(path)
                ctx.fillPath()
                ctx.restoreGState()
            case .symbol(let image):
                image.draw(in: p.frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
    }
}

/// The content of one menu bar item: ONE plain view that draws itself (#3153). After each change AppKit copies an item for the
/// menu bars and lays its view out anew twice for each copy; for a hosted SwiftUI view that was most of the cost of a tick.
@MainActor
class StatsItemView: NSView {
    let module: StatsModule
    private var snapshot = StatsSnapshot()
    private(set) var face: StatsItemFace?
    private var kept: (plan: StatsItemPlan, pixels: CGFloat, mirrored: Bool)?
    /// How often it was laid out and drawn, for the rows.
    private(set) var measured = 0, drawn = 0

    init(_ module: StatsModule) {
        self.module = module
        super.init(frame: .zero)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Takes a sample and says the item's new length, nil when it stays (`length` is the one it has). The change, the measuring
    /// and the width are one step in this order, so a width is never of the text before.
    func take(_ snap: StatsSnapshot, style: StatsWidgetStyle, length: CGFloat) -> CGFloat? {
        snapshot = snap
        let new = StatsItemFace(module, snap, style: style)
        guard new != face else { return nil }
        face = new
        kept = nil
        needsDisplay = true
        guard let wide = plan()?.size.width, abs(length - wide) > 0.5 else { return nil }
        return wide
    }

    /// Kept until the face, the pixels per point or the direction change.
    func plan() -> StatsItemPlan? {
        guard let face else { return nil }
        let pixels = window?.backingScaleFactor ?? 2, mirrored = userInterfaceLayoutDirection == .rightToLeft
        if let kept, kept.pixels == pixels, kept.mirrored == mirrored { return kept.plan }
        measured += 1
        let plan = StatsItemPlan(face, pixels: pixels, mirrored: mirrored)
        kept = (plan, pixels, mirrored)
        return plan
    }

    override var isFlipped: Bool { true }
    /// Clicks are the button's.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let plan = plan(), let ctx = NSGraphicsContext.current?.cgContext else { return }
        drawn += 1
        let pixels = window?.backingScaleFactor ?? 2
        ctx.translateBy(x: ((bounds.width - plan.size.width) / 2 * pixels).rounded(.down) / pixels,
                        y: ((bounds.height - plan.size.height) / 2 * pixels).rounded(.down) / pixels)
        plan.draw(in: ctx)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { StatsController.moduleName(module) }
    override func accessibilityValue() -> Any? {
        switch module {
        case .network:
            let n = snapshot.network
            return "Up \(StatsFormat.rateMenu(n?.uploadBytesPerSec ?? 0)), down \(StatsFormat.rateMenu(n?.downloadBytesPerSec ?? 0))"
        case .battery:
            return module.primaryText(snapshot, showUnit: true) + (snapshot.battery?.isCharging == true ? ", charging" : "")
        default:
            return module.primaryText(snapshot, showUnit: true)
        }
    }
}

/// A progress ring used in the popover. `value` 0…1.
struct StatsRing: View {
    let value: Double
    let color: Color
    var lineWidth: CGFloat = 8
    var label: String

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.18), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(min(1, max(0, value))))
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(label)
                .font(Neon.font(15, weight: .bold, design: .rounded))
                .foregroundStyle(Neon.textPrimary)
        }
    }
}

/// A ring split into sequential coloured arcs (e.g. CPU system + user) over a dim
/// track — exelban's multi-segment usage donut. Segment values are 0…1 fractions
/// of the full circle, drawn head-to-tail from 12 o'clock.
struct SegmentedRing: View {
    let segments: [(value: Double, color: Color)]
    var lineWidth: CGFloat = 8
    var label: String

    var body: some View {
        ZStack {
            Circle().stroke(Neon.textSecondary.opacity(0.18), lineWidth: lineWidth)
            ForEach(Array(cumulative.enumerated()), id: \.offset) { _, seg in
                Circle()
                    .trim(from: seg.start, to: seg.end)
                    .stroke(seg.color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }
            Text(label)
                .font(Neon.font(17, weight: .bold, design: .rounded))
                .foregroundStyle(Neon.textPrimary)
        }
    }

    private var cumulative: [(start: CGFloat, end: CGFloat, color: Color)] {
        var acc: CGFloat = 0
        var out: [(CGFloat, CGFloat, Color)] = []
        for s in segments {
            let v = CGFloat(min(1, max(0, s.value)))
            guard v > 0, acc < 1 else { continue }
            let end = min(1, acc + v)
            out.append((acc, end, s.color))
            acc = end
        }
        return out
    }
}
