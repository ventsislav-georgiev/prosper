import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3502: from top to bottom: the program and the address, what a dot is and how many a row has, the picture with the strip of the
/// regions beside it, the line about the dot under the pointer.
struct ProcessLabPictureView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabPicture
    @ObservedObject var goTo: ProcessLabGoTo
    @State private var place = ProcessMenuPlace()
    static let goVoice = "Address where the picture starts", rowVoice = "Dots in a row", lowVoice = "Decimal that is black", highVoice = "Decimal that is white"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 980 * scale, height: 680 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 800 * scale, height: 400 * scale) }
    static let stripWidth = 168.0

    init(model: ProcessLabPicture) { (self.model, goTo) = (model, model.goTo) }

    private var isOn: Bool { model.stand == .open && model.instead == nil }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(6)) {
                ways.zIndex(1)
                controls
                if let words = model.words { note(words.text, isWrong: words.isWrong) }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card).zIndex(1)
            line
            if let instead = model.instead {
                Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    Dots(model: model, generation: liveTheme.generation)
                    Rectangle().fill(Neon.stroke).frame(width: 1)
                    Strip(model: model, generation: liveTheme.generation).frame(width: sz(Self.stripWidth))
                }
                line
                Text(verbatim: model.foot.isEmpty ? " " : model.foot).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(22), alignment: .leading).background(Neon.card)
            }
        }
        .background(SettingsBackground())
    }

    private var line: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }

    private var ways: some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: model.program.isEmpty ? ProcessLabView.none : model.program).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: sz(170), alignment: .leading).fixedSize(horizontal: true, vertical: false).help(Text(verbatim: model.program))
            ProcessLabGoToField(goTo: goTo, voice: Self.goVoice, hint: "Your names, functions, files and numbers, as in [health+8]+10 (\u{2318}L). Down chooses a name, Return goes there.") { [weak model] in model?.goToTyped() }
                .opacity(isOn ? 1 : 0.55)
                .overlay(alignment: .topLeading) { if isOn, !goTo.rows.isEmpty { ProcessLabGoToList(goTo: goTo).frame(minWidth: sz(340)).fixedSize(horizontal: false, vertical: true).offset(y: sz(23)) } }
                .zIndex(1)
            ProcessButton(title: "Save Picture\u{2026}", isOn: isOn && !model.isSaving) { [weak model] in model?.save() }.help("Saves what is seen now as a PNG (\u{2318}S)")
        }
    }

    private var controls: some View {
        HStack(spacing: sz(8)) {
            label("Row")
            Slider(value: Binding(get: { log2(Double(model.row)) }, set: { [weak model] in model?.set(row: Int(exp2($0).rounded())) }), in: 2...12)
                .controlSize(.small).frame(minWidth: sz(90)).accessibilityLabel(Self.rowVoice).accessibilityValue("\(model.row)").help("Dots in a row (Left and Right in the picture, with Shift by 16)")
            ProcessLabField(prompt: "Dots", voice: Self.rowVoice, text: model.rowText, set: { [weak model] in model?.rowText = $0 }, enter: { [weak model] in model?.endRow() },
                            escape: { [weak model] in if let model { model.rowText = String(model.row) } })
                .frame(width: sz(58)).help("Dots in a row, from 4 to 4,096")
            ProcessButton(title: model.look.kind.title) { [weak model] in if let model, let view = place.view { model.popUp(Self.kinds(model), view) } }
                .background(ProcessMenuAnchor(place: place)).help("What one dot is").accessibilityLabel("What one dot is: \(model.look.kind.title)")
            if model.look.kind == .decimal {
                label("from")
                end(model.ends.low, Self.lowVoice) { [weak model] in model?.type(low: $0) }
                label("to")
                end(model.ends.high, Self.highVoice) { [weak model] in model?.type(high: $0) }
            } else if model.look.kind.hasAlpha {
                Toggle(isOn: Binding(get: { model.look.ignoresAlpha }, set: { [weak model] in model?.ignoreAlpha($0) })) { label("Ignore Transparency") }
                    .toggleStyle(.checkbox).help("Shows the colours as if no dot were see-through")
            }
            ProcessButton(title: "\u{2212}", isOn: model.zoom > 1) { [weak model] in model?.zoom(by: -1) }.help("Smaller dots (\u{2212})").accessibilityLabel("Smaller dots")
            Text(verbatim: "\(model.zoom)\u{D7}").monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).frame(width: sz(28)).accessibilityLabel("Zoom \(model.zoom)")
            ProcessButton(title: "+", isOn: model.zoom < ProcessLabPictureLayout.zooms.last ?? 1) { [weak model] in model?.zoom(by: 1) }.help("Larger dots (+)").accessibilityLabel("Larger dots")
        }
    }
    private func label(_ text: String) -> some View { Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize() }
    private func end(_ text: String, _ voice: String, _ set: @escaping (String) -> Void) -> some View {
        ProcessLabField(prompt: "Number", voice: voice, text: text, set: set, enter: { [weak model] in model?.takeKeys() }).frame(width: sz(64)).help(voice)
    }

    @ViewBuilder private func note(_ text: String, isWrong: Bool) -> some View {
        if isWrong { ProcessLabWrong(text: text) } else {
            Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: text))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func kinds(_ model: ProcessLabPicture) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for kind in ProcessLabPictureKind.allCases {
            let item = ProcessMenuItem(title: kind.title) { [weak model] in model?.set(kind: kind) }
            item.state = kind == model.look.kind ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private struct Dots: NSViewRepresentable {
        let model: ProcessLabPicture, generation: Int
        func makeNSView(context: Context) -> ProcessLabPicturePane { ProcessLabPicturePane(model) }
        func updateNSView(_ view: ProcessLabPicturePane, context: Context) { view.look(at: generation) }
    }
    private struct Strip: NSViewRepresentable {
        let model: ProcessLabPicture, generation: Int
        func makeNSView(context: Context) -> ProcessLabPictureStripPane { ProcessLabPictureStripPane(model) }
        func updateNSView(_ view: ProcessLabPictureStripPane, context: Context) { view.look(at: generation) }
    }
}

/// The dots. They are drawn from one bitmap, each a whole number of points, so they stay sharp.
final class ProcessLabPicturePane: NSView {
    struct Inks { let ground: NSColor, hole: NSColor, line: NSColor }

    let model: ProcessLabPicture
    private var inks = Inks(ground: .clear, hole: .clear, line: .clear), generation = -1
    /// Parts of a dot that were scrolled, and of a zoom step that were pinched.
    private var rest = CGSize.zero, pinched: CGFloat = 0
    /// Where the picture stood when it was last drawn with its own layout.
    private var last = (top: 0, left: 0)

    init(_ model: ProcessLabPicture) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(ProcessLabPictureWindow.title)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        model.onChange = { [weak self] in self?.needsDisplay = true }
        model.takeKeys = { [weak self] in if let self { window?.makeFirstResponder(self) } }
        model.snapshot = { [weak self] in self?.png() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func accessibilityValue() -> Any? { model.foot }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window, window.initialFirstResponder == nil { window.initialFirstResponder = self }
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        model.fit(newSize)
    }
    func look(at new: Int) {
        guard new != generation else { return }
        (generation, inks) = (new, Inks(ground: NSColor(Neon.card), hole: NSColor(Neon.cardHi), line: NSColor(Neon.textSecondary).withAlphaComponent(0.35)))
        model.fit(bounds.size)
        needsDisplay = true
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) { if let context = NSGraphicsContext.current?.cgContext { paint(context) } }

    /// The first row is at the top of `context`.
    private func paint(_ context: CGContext) {
        context.setFillColor(inks.ground.cgColor)
        context.fill(bounds)
        guard let drawn = model.drawn, let layout = model.layout else { return }
        let plan = drawn.bytes.plan, isOwn = plan.layout == layout
        // Another row length: until its picture is there the old one stays as it was.
        guard isOwn || model.isRearranged else { return }
        if isOwn { last = (model.top, model.left) }
        let zoom = CGFloat(model.zoom), step = plan.step, seen = Int((bounds.height / zoom).rounded(.up))
        let first = max((last.top - plan.rows.lowerBound) / step, 0), end = min((last.top + seen - plan.rows.lowerBound + step - 1) / step, plan.lines)
        let columns = last.left..<min(last.left + Int((bounds.width / zoom).rounded(.up)), plan.layout.row)
        guard first < end, !columns.isEmpty, let part = drawn.image.cropping(to: CGRect(x: columns.lowerBound, y: first, width: columns.count, height: end - first)) else { return }
        func y(_ row: Int) -> CGFloat { CGFloat(row - last.top) * zoom }
        func x(_ column: Int) -> CGFloat { CGFloat(column - last.left) * zoom }
        let rows = plan.rows.lowerBound + first * step..<min(plan.rows.lowerBound + end * step, plan.rows.upperBound)
        context.saveGState()
        context.clip(to: CGRect(x: 0, y: y(rows.lowerBound), width: bounds.width, height: y(rows.upperBound) - y(rows.lowerBound)))
        let whole = CGRect(x: 0, y: y(rows.lowerBound), width: CGFloat(columns.count) * zoom, height: CGFloat((end - first) * step) * zoom)
        context.saveGState()
        context.clip(to: whole)
        hatch(context, whole)
        // Before the first and behind the last byte there is nothing, not something that cannot be read.
        context.setFillColor(inks.ground.cgColor)
        if rows.contains(0), plan.layout.lead > 0 { context.fill(CGRect(x: x(0), y: y(0), width: CGFloat(plan.layout.lead / plan.layout.size) * zoom, height: zoom * CGFloat(step))) }
        let lastRow = plan.layout.rows - 1, used = plan.layout.lead + plan.layout.count - lastRow * plan.layout.rowBytes, dots = (used + plan.layout.size - 1) / plan.layout.size
        if drawn.bytes.shown(row: lastRow) == lastRow, rows.contains(lastRow) { context.fill(CGRect(x: x(dots), y: y(lastRow), width: max(x(plan.layout.row) - x(dots), 0), height: zoom)) }
        context.restoreGState()
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        context.translateBy(x: 0, y: whole.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(part, in: CGRect(x: 0, y: 0, width: whole.width, height: whole.height))
        context.restoreGState()
    }
    /// What cannot be read: calm lines, which no memory looks like.
    private func hatch(_ context: CGContext, _ area: CGRect) {
        context.setFillColor(inks.hole.cgColor)
        context.fill(area)
        context.setStrokeColor(inks.line.cgColor)
        context.setLineWidth(1)
        for x in stride(from: -bounds.height, to: bounds.width, by: 8) {
            context.move(to: CGPoint(x: x, y: bounds.height))
            context.addLine(to: CGPoint(x: x + bounds.height, y: 0))
        }
        context.strokePath()
    }

    /// One pixel for each point: a dot is a whole number of them.
    func png() -> Data? {
        let width = Int(bounds.width), height = Int(bounds.height)
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        paint(context)
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }

    // MARK: the mouse

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    override func mouseMoved(with event: NSEvent) { model.point(at: point(event)) }
    override func mouseEntered(with event: NSEvent) { model.point(at: point(event)) }
    override func mouseExited(with event: NSEvent) { model.point(at: nil) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        model.point(at: point(event))
        if event.clickCount == 2 { model.openBytes() }
    }

    override func scrollWheel(with event: NSEvent) {
        let isFine = event.hasPreciseScrollingDeltas, zoom = CGFloat(model.zoom)
        scroll(x: event.scrollingDeltaX / (isFine ? zoom : 0.25), y: event.scrollingDeltaY / (isFine ? zoom : 0.25))
    }
    /// In dots.
    func scroll(x: CGFloat, y: CGFloat) {
        rest = CGSize(width: rest.width - x, height: rest.height - y)
        let columns = Int(max(min(rest.width, 1e9), -1e9)), rows = Int(max(min(rest.height, 1e9), -1e9))
        rest = CGSize(width: rest.width - CGFloat(columns), height: rest.height - CGFloat(rows))
        if rows != 0 || columns != 0 { model.scroll(rows: rows, columns: columns) }
    }
    override func magnify(with event: NSEvent) {
        if event.phase == .began { pinched = 0 }
        pinch(event.magnification)
    }
    func pinch(_ more: CGFloat) {
        pinched += more
        guard abs(pinched) >= 0.2 else { return }
        model.zoom(by: pinched > 0 ? 1 : -1)
        pinched = 0
    }

    // MARK: the keys

    @objc func copy(_ sender: Any?) { model.copy() }
    override func menu(for event: NSEvent) -> NSMenu? {
        model.point(at: point(event))
        return placeMenu()
    }
    /// The items hold the address they were opened for: the pointer leaves it on its way to them.
    func placeMenu() -> NSMenu {
        let menu = NSMenu(), at = model.spot
        menu.autoenablesItems = false
        for (title, run) in [("Show Bytes", { [weak model] in if let at { model?.showBytes?(at) } }), ("Copy Address", { [weak model] in if let at { model?.copy(at) } })] as [(String, () -> Void)] {
            let item = ProcessMenuItem(title: title, run: run)
            item.isEnabled = at != nil
            menu.addItem(item)
        }
        return menu
    }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control])
        guard held.isEmpty else { return super.keyDown(with: event) }
        let many = event.modifierFlags.contains(.shift) ? 16 : 1
        switch event.keyCode {
        case 123: model.set(row: model.row - many)
        case 124: model.set(row: model.row + many)
        case 125: model.scroll(rows: many)
        case 126: model.scroll(rows: -many)
        case 116: model.page(-1)
        case 121: model.page(1)
        case 115: model.toEdge(-1)
        case 119: model.toEdge(1)
        case 36, 76: if !event.isARepeat { model.openBytes() }
        default:
            switch event.characters {
            case "+", "=": model.zoom(by: 1)
            case "-", "\u{2212}": model.zoom(by: -1)
            default: super.keyDown(with: event)
            }
        }
    }
}

/// The regions around the seen one, one below the other, with what each is for.
final class ProcessLabPictureStripPane: NSView {
    let model: ProcessLabPicture
    private var generation = -1

    init(_ model: ProcessLabPicture) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 168, height: 400))
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.incrementor)
        setAccessibilityLabel("Regions around the picture")
        model.onStrip = { [weak self] in self?.needsDisplay = true }
        toolTip = "The regions of memory in their order. The bar marks what is seen; a click goes there."
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    private var scale: Double { Double(ThemeRuntime.scale) }
    private var current: Int? { model.layout.flatMap { model.regions?.index(at: $0.span.lowerBound) } }
    var strip: ProcessLabPictureStrip? {
        guard let regions = model.regions, let current else { return nil }
        return ProcessLabPictureStrip(regions, current: current, height: bounds.height, scale: scale)
    }

    func look(at new: Int) {
        guard new != generation else { return }
        generation = new
        needsDisplay = true
    }

    static func words(_ region: MachRegion, _ locale: Locale) -> (kind: String, size: String) {
        let one = ProcessLabRegionList.of([region], isWhole: true, nil).rows.first
        return (one?.kind ?? "", one.map { ProcessLabRegionWords(locale: locale).size($0.size) } ?? "")
    }
    override func accessibilityValue() -> Any? {
        guard let regions = model.regions, let current, regions.all.indices.contains(current) else { return "" }
        let words = Self.words(regions.all[current], model.locale)
        return "\(words.kind), \(words.size), region \(current + 1) of \(regions.all.count)"
    }
    override func accessibilityPerformIncrement() -> Bool { model.page(1); return true }
    override func accessibilityPerformDecrement() -> Bool { model.page(-1); return true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(Neon.card).setFill()
        bounds.fill()
        guard let regions = model.regions, let strip, let seen = model.seen else { return }
        let current = current, text = NSColor(Neon.textPrimary), pad = sz(12)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        for band in strip.bands where regions.all.indices.contains(band.index) {
            let region = regions.all[band.index], isCurrent = band.index == current, area = NSRect(x: 0, y: band.y, width: bounds.width, height: band.height)
            if isCurrent {
                NSColor(Neon.cardHi).setFill()
                area.fill()
            }
            NSColor(Neon.stroke).setFill()
            let isApart = band.index > 0 && regions.all[band.index - 1].memory.start + regions.all[band.index - 1].memory.size < region.memory.start
            // A thicker line: there is a gap between the two.
            NSRect(x: 0, y: band.y, width: bounds.width, height: isApart ? 3 : 1).fill()
            let words = Self.words(region, model.locale)
            for (number, one) in [words.kind, words.size].enumerated() {
                let font = NSFont.systemFont(ofSize: sz(11), weight: isCurrent && number == 0 ? .semibold : .regular)
                (one as NSString).draw(with: NSRect(x: pad, y: band.y + sz(3) + CGFloat(number) * sz(14), width: bounds.width - pad - sz(4), height: sz(14)),
                                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: [.font: font, .foregroundColor: text, .paragraphStyle: style])
            }
            if isCurrent, let mark = ProcessLabPictureStrip.mark(band, region.memory, seen, least: 4) {
                NSColor(ThemeRuntime.increaseContrast ? Neon.textPrimary : Neon.blue).setFill()
                NSRect(x: 0, y: mark.y, width: sz(5), height: mark.height).fill()
            }
        }
    }

    override func mouseDown(with event: NSEvent) { press(at: convert(event.locationInWindow, from: nil).y) }
    func press(at y: Double) {
        guard let regions = model.regions, let address = strip?.address(at: y, in: regions) else { return }
        model.show(address)
    }
}
