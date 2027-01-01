import AppKit
import InstructionLines

/// #3481: colours of macOS for the parts of a line, each moved towards the colour of the text until it can be read on the card.
@MainActor
struct ProcessLabCodeLook {
    let generation: Int
    let text = NSColor(Neon.textPrimary), dim = NSColor(Neon.textSecondary), line = NSColor(Neon.stroke)
    let background = NSColor(Neon.card), raised = NSColor(Neon.cardHi), mark = NSColor(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue)
    let font = NSFont.monospacedSystemFont(ofSize: sz(12), weight: .regular), strong = NSFont.monospacedSystemFont(ofSize: sz(12), weight: .semibold)
    let rowHeight = sz(18), pad = sz(6), lane = sz(6), head = sz(7)
    private(set) var parts: [CodePart.Meaning: NSColor] = [:], arrows: [CodeArrow.Kind: NSColor] = [:]
    static let kinds: [CodeArrow.Kind] = [.always, .conditional, .call]

    init(generation: Int) {
        self.generation = generation
        let (text, grounds) = (text, [background, raised])
        var parts: [CodePart.Meaning: NSColor] = [:], arrows: [CodeArrow.Kind: NSColor] = [:]
        // The theme decides whether it is light or dark, not the window.
        NSAppearance(named: ThemeStore.shared.appearance.nsAppearanceName)?.performAsCurrentDrawingAppearance {
            func ink(_ color: NSColor) -> NSColor { Self.readable(color, on: grounds, towards: text) }
            parts = [.instruction: text, .register: ink(.systemTeal), .constant: ink(.systemOrange), .address: ink(.systemBlue), .name: ink(.systemPurple), .word: ink(.systemGray), .sign: text]
            arrows = [.always: ink(.systemBlue), .conditional: ink(.systemOrange), .call: ink(.systemGreen)]
        }
        (self.parts, self.arrows) = (parts, arrows)
    }

    nonisolated static func readable(_ color: NSColor, on grounds: [NSColor], towards text: NSColor) -> NSColor {
        guard let start = color.usingColorSpace(.sRGB), let end = text.usingColorSpace(.sRGB) else { return text }
        for step in 0..<10 {
            if let mixed = start.blended(withFraction: CGFloat(step) / 10, of: end), grounds.allSatisfy({ ProcessRowPaint.contrast(mixed, $0) >= 4.5 }) { return mixed }
        }
        return text
    }
}

/// #3481: draws the rows that are on screen and nothing else. A program's code is no list with a length, so it scrolls by lines and has
/// a scroll bar of its own.
final class ProcessLabCodePane: NSView {
    enum Column: String, CaseIterable {
        case address = "Address", bytes = "Bytes", code = "Instruction", hint = "Hint", note = "Note"
        var least: Double { self == .address ? 90 : 60 }
        var usual: Double { switch self { case .address: 170; case .bytes: 100; case .code: 230; case .hint: 0; case .note: 180 } }
    }
    /// The path of a jump line, and its head.
    struct Shape: Equatable { let arrow: CodeArrow, line: [NSPoint], head: [NSPoint] }

    let model: ProcessLabCode
    let bar = ByteViewBar(frame: NSRect(x: 0, y: 0, width: 16, height: 100))
    private(set) var look = ProcessLabCodeLook(generation: -1)
    /// The notes whose whole text a tip has, by the tag of the tip.
    private(set) var tips: [NSView.ToolTipTag: UInt64] = [:]
    private var rest: CGFloat = 0, drag: (column: Column, x: CGFloat, width: Double)?

    init(_ model: ProcessLabCode) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
        clipsToBounds = true
        bar.scrollerStyle = .legacy
        (bar.target, bar.action) = (self, #selector(barMoved))
        bar.setAccessibilityElement(false)
        addSubview(bar)
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Lines of code")
        model.onChange = { [weak self] in self?.renew() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    // MARK: sizes

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessLabCodeLook(generation: generation)
        place()
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }
    /// Where the rows are: under the header, beside the bar.
    var room: NSRect {
        let thick = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        return NSRect(x: 0, y: look.rowHeight, width: max(bounds.width - thick, 0), height: max(bounds.height - look.rowHeight, 0))
    }
    private func place() {
        let rows = room.height / look.rowHeight
        if rows >= 1 { model.fit(Int(min(rows, 1_000))) }
        renew()
    }
    private func renew() {
        bar.frame = NSRect(x: room.maxX, y: 0, width: bounds.width - room.maxX, height: bounds.height)
        bar.isEnabled = model.span != nil && !model.isOld
        bar.doubleValue = model.fraction
        bar.knobProportion = 0.05
        (bar.ground, bar.knob) = (look.raised, look.dim)
        bar.needsDisplay = true
        elements = nil
        tell()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    /// The jump lines stand between the bytes and the instructions.
    var gutter: NSRect { NSRect(x: frame(of: .bytes).maxX, y: room.minY, width: CGFloat(CodeLimits.lanes) * look.lane + look.head + look.pad, height: room.height) }
    func width(of column: Column) -> CGFloat {
        let own = model.widths[column.rawValue].flatMap { $0.isFinite ? $0 : nil } ?? column.usual
        return sz(min(max(own, column.least), 2_000))
    }
    func frame(of column: Column) -> NSRect {
        func rect(_ x: CGFloat, _ width: CGFloat) -> NSRect { NSRect(x: x, y: 0, width: max(width, 0), height: bounds.height) }
        let address = width(of: .address), bytes = width(of: .bytes)
        switch column {
        case .address: return rect(0, address)
        case .bytes: return rect(address, bytes)
        case .code: return rect(gutter.maxX, width(of: .code))
        case .hint: return rect(gutter.maxX + width(of: .code), behind - noteWidth)
        case .note: return rect(room.width - noteWidth, noteWidth)
        }
    }
    /// The room behind the instructions, for the hint and the note.
    private var behind: CGFloat { max(room.width - gutter.maxX - width(of: .code), 0) }
    /// #3504: the hint keeps its least width, and the note too while there is room for both.
    private var noteWidth: CGFloat {
        guard model.showsNotes else { return 0 }
        return min(width(of: .note), max(behind - sz(Column.hint.least), min(sz(Column.note.least), behind)))
    }
    /// Those that are seen.
    private var columns: [Column] { Column.allCases.filter { $0 != .note || noteWidth > 0 } }
    /// Where a column is made wider: at its right, the last one at its left.
    private var edges: [(column: Column, x: CGFloat)] {
        [Column.address, .bytes, .code].map { ($0, frame(of: $0).maxX) } + (noteWidth > 0 ? [(.note, frame(of: .note).minX)] : [])
    }
    private func y(_ row: Int) -> CGFloat { room.minY + CGFloat(row) * look.rowHeight }

    // MARK: jump lines

    /// From the line, out to its lane, along it, and back to where it goes. One that leaves the page ends at its edge.
    var shapes: [Shape] {
        var rows: [Int: Int] = [:]
        for (row, what) in model.rows.enumerated() { if case .line(let number) = what { rows[number] = row } }
        let edge = gutter.maxX - look.pad / 2, half = look.head / 2
        return model.arrows.compactMap { arrow in
            guard let from = rows[arrow.from] else { return nil }
            let x = edge - look.head - CGFloat(arrow.lane) * look.lane, start = y(from) + look.rowHeight / 2
            func leaves(_ end: CGFloat, _ way: CGFloat) -> Shape {
                Shape(arrow: arrow, line: [NSPoint(x: edge, y: start), NSPoint(x: x, y: start), NSPoint(x: x, y: end)],
                      head: [NSPoint(x: x - half, y: end + way * half), NSPoint(x: x, y: end), NSPoint(x: x + half, y: end + way * half)])
            }
            switch arrow.to {
            case .above: return leaves(room.minY, 1)
            case .below: return leaves(y(model.rows.count), -1)
            case .line(let to):
                guard let to = rows[to] else { return nil }
                // Two pixels lower, so that it does not lie on a line that starts there.
                let end = y(to) + look.rowHeight / 2 + (to == from ? look.rowHeight / 4 : 0)
                return Shape(arrow: arrow, line: [NSPoint(x: edge, y: start), NSPoint(x: x, y: start), NSPoint(x: x, y: end), NSPoint(x: edge, y: end)],
                             head: [NSPoint(x: edge - half, y: end - half), NSPoint(x: edge, y: end), NSPoint(x: edge - half, y: end + half)])
            }
        }
    }

    /// Always: a whole line and a full head. Conditional: dashes. Call: dots and an open head.
    private func draw(_ shape: Shape) {
        let line = NSBezierPath(), head = NSBezierPath(), isChosen = model.lines.indices.contains(shape.arrow.from) && model.isSelected(model.lines[shape.arrow.from])
        for (number, point) in shape.line.enumerated() { number == 0 ? line.move(to: point) : line.line(to: point) }
        for (number, point) in shape.head.enumerated() { number == 0 ? head.move(to: point) : head.line(to: point) }
        line.lineWidth = isChosen ? sz(2.5) : sz(1)
        head.lineWidth = isChosen ? sz(2) : sz(1.2)
        switch shape.arrow.kind {
        case .always: break
        case .conditional: line.setLineDash([sz(4), sz(3)], count: 2, phase: 0)
        case .call: line.setLineDash([sz(1.5), sz(2.5)], count: 2, phase: 0)
        }
        let ink = model.isOld ? look.dim : isChosen ? look.text : look.arrows[shape.arrow.kind] ?? look.text
        ink.setStroke()
        ink.setFill()
        line.stroke()
        if shape.arrow.kind != .call { head.close(); head.fill() }
        head.stroke()
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        look.background.setFill()
        bounds.fill()
        for (row, what) in model.rows.enumerated() {
            let rect = NSRect(x: 0, y: y(row), width: room.width, height: look.rowHeight)
            if rect.intersects(dirtyRect) { draw(what, in: rect) }
        }
        NSGraphicsContext.saveGraphicsState()
        gutter.clip()
        for shape in shapes { draw(shape) }
        NSGraphicsContext.restoreGraphicsState()
        header()
    }

    private func header() {
        let rect = NSRect(x: 0, y: 0, width: room.width, height: look.rowHeight)
        look.raised.setFill()
        rect.fill()
        look.line.setFill()
        NSRect(x: 0, y: rect.maxY - 1, width: rect.width, height: 1).fill()
        for column in columns {
            let own = frame(of: column)
            put(ProcessHeaderCell.text(column.rawValue, isOn: false), in: NSRect(x: own.minX, y: 0, width: own.width, height: rect.height))
            look.line.setFill()
            if column != columns.last { NSRect(x: own.maxX - 1, y: 0, width: 1, height: rect.height).fill() }
        }
    }

    private func put(_ text: NSAttributedString, in rect: NSRect) {
        let text = NSMutableAttributedString(attributedString: text), style = NSMutableParagraphStyle(), height = text.size().height
        style.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        text.draw(in: NSRect(x: rect.minX + look.pad, y: rect.midY - height / 2, width: max(rect.width - 2 * look.pad, 0), height: height))
    }
    private func plain(_ text: String, _ color: NSColor, isStrong: Bool = false) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: isStrong ? look.strong : look.font, .foregroundColor: model.isOld ? look.dim : color])
    }
    private func parts(_ parts: [CodePart]) -> NSAttributedString {
        let all = NSMutableAttributedString()
        for part in parts { all.append(plain(part.text, look.parts[part.meaning] ?? look.text, isStrong: part.meaning == .instruction)) }
        return all
    }

    private func draw(_ what: ProcessLabCode.Row, in rect: NSRect) {
        func cell(_ column: Column) -> NSRect { NSRect(x: frame(of: column).minX, y: rect.minY, width: frame(of: column).width, height: rect.height) }
        switch what {
        case .title(let name): put(plain(name + ":", look.text, isStrong: true), in: rect)
        // Beside the jump lines, not over them.
        case .note(let text): within(NSRect(x: gutter.maxX, y: rect.minY, width: max(rect.maxX - gutter.maxX, 0), height: rect.height)) { put(plain("; " + text, look.dim), in: $0) }
        case .waiting: put(plain(model.isOld ? "Not read before the program ended" : "Reading\u{2026}", look.dim), in: rect)
        case .untold(let words): put(plain(words, look.text), in: rect)
        case .line(let number):
            guard model.lines.indices.contains(number) else { return }
            let line = model.lines[number]
            if model.isSelected(line) {
                look.raised.setFill()
                rect.fill()
                look.mark.setFill()
                NSRect(x: 0, y: rect.minY, width: sz(3), height: rect.height).fill()
            }
            put(plain(model.labels.indices.contains(number) ? model.labels[number] : "", look.dim), in: cell(.address))
            put(plain(line.bytesText, look.dim), in: cell(.bytes))
            put(parts(line.parts), in: cell(.code))
            if let hint = line.hint { put(parts(hint.parts), in: cell(.hint)) }
            if model.notes.indices.contains(number), let note = model.notes[number], noteWidth > 0 { within(cell(.note)) { put(plain(note, look.text), in: $0) } }
        }
    }
    /// A note can come from a file of somebody else, with marks piled up far above its line: none is drawn outside.
    private func within(_ rect: NSRect, _ draw: (NSRect) -> Void) {
        NSGraphicsContext.saveGraphicsState()
        rect.clip()
        draw(rect)
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: tips (#3504)

    /// One for each note on screen: its whole text.
    private func tell() {
        for tag in tips.keys { removeToolTip(tag) }
        tips = [:]
        guard noteWidth > 0 else { return }
        for (row, what) in model.rows.enumerated() {
            guard case .line(let number) = what, model.notes.indices.contains(number), model.notes[number] != nil, let line = model.line(row) else { continue }
            tips[addToolTip(NSRect(x: frame(of: .note).minX, y: y(row), width: noteWidth, height: look.rowHeight), owner: self, userData: nil)] = line.address
        }
    }
    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        tips[tag].flatMap(model.wholeNote) ?? ""
    }

    // MARK: mouse and scroll bar

    @objc private func barMoved() {
        switch bar.hitPart {
        case .decrementPage: model.page(-1)
        case .incrementPage: model.page(1)
        default: model.scroll(to: bar.doubleValue)
        }
    }
    override func scrollWheel(with event: NSEvent) { scroll(points: event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : look.rowHeight)) }
    /// Up is above zero, as an event has it.
    func scroll(points: CGFloat) {
        rest -= points
        let rows = (rest / look.rowHeight).rounded(.towardZero)
        guard abs(rows) < 1e6 else { return rest = 0 }
        rest -= rows * look.rowHeight
        model.scroll(by: Int(rows))
    }

    /// The edge of a column in the header.
    private func edge(at point: NSPoint) -> Column? {
        guard point.y >= 0, point.y < look.rowHeight else { return nil }
        return edges.first { abs($0.x - point.x) <= sz(4) }?.column
    }
    override func resetCursorRects() {
        for edge in edges {
            addCursorRect(NSRect(x: edge.x - sz(4), y: 0, width: sz(8), height: look.rowHeight), cursor: .resizeLeftRight)
        }
    }

    func line(at point: NSPoint) -> CodeLine? {
        guard point.y >= room.minY, point.x < room.maxX else { return nil }
        return model.line(Int((point.y - room.minY) / look.rowHeight))
    }
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        press(convert(event.locationInWindow, from: nil), extending: event.modifierFlags.contains(.shift), clicks: event.clickCount)
    }
    func press(_ point: NSPoint, extending: Bool = false, clicks: Int = 1) {
        if let column = edge(at: point) { return drag = (column, point.x, Double((column == .note ? noteWidth : width(of: column)) / max(sz(1), 0.01))) }
        guard let line = line(at: point) else { return }
        model.select(line, extending: extending)
        guard clicks == 2 else { return }
        if noteWidth > 0, point.x >= frame(of: .note).minX { model.writeNote() } else { model.follow() }
    }
    override func mouseDragged(with event: NSEvent) { pull(to: convert(event.locationInWindow, from: nil)) }
    func pull(to point: NSPoint) {
        if let drag {
            let way = Double((point.x - drag.x) / max(sz(1), 0.01)), isNote = drag.column == .note
            // No wider than it can be drawn, so that the way back begins at once.
            let most = isNote ? max(Double(behind / max(sz(1), 0.01)) - Column.hint.least, drag.column.least) : .greatestFiniteMagnitude
            return model.setWidth(min(max(drag.width + (isNote ? -way : way), drag.column.least), most), of: drag.column.rawValue, isDone: false)
        }
        if point.y < room.minY { return model.move(by: -1, extending: true) }
        if point.y >= room.maxY { return model.move(by: 1, extending: true) }
        if let line = line(at: point) { model.select(line, extending: true) }
    }
    override func mouseUp(with event: NSEvent) { letGo() }
    func letGo() {
        guard let drag else { return }
        self.drag = nil
        model.setWidth(model.widths[drag.column.rawValue] ?? drag.width, of: drag.column.rawValue, isDone: true)
    }

    override func menu(for event: NSEvent) -> NSMenu? { menu(at: convert(event.locationInWindow, from: nil)) }
    /// A right click beside the selection chooses what is under it.
    func menu(at point: NSPoint) -> NSMenu {
        if point.y < room.minY { return ProcessLabCodeMenu.columns(model) }
        if let line = line(at: point), !model.isSelected(line) { model.select(line) }
        return ProcessLabCodeMenu.menu(model)
    }

    // MARK: keys

    @objc func copy(_ sender: Any?) { model.copy(.bytesAndInstructions) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, ProcessNSTableView.isCommand("c", event) {
            if !event.isARepeat { copy(nil) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control]), extending = event.modifierFlags.contains(.shift)
        switch (event.keyCode, held) {
        case (126, []): model.move(by: -1, extending: extending)
        case (125, []): model.move(by: 1, extending: extending)
        case (116, []): model.page(-1, extending: extending)
        case (121, []): model.page(1, extending: extending)
        case (115, []): model.functionStart()
        case (119, []): model.functionEnd()
        case (126, .command): model.previousFunction()
        case (125, .command): model.nextFunction()
        case (49, []): if !event.isARepeat { model.follow() }
        default: super.keyDown(with: event)
        }
    }

    // MARK: VoiceOver

    private var elements: [NSAccessibilityElement]?
    override func accessibilityChildren() -> [Any]? {
        if let elements { return elements }
        let new = model.rows.indices.map { row in
            let one = NSAccessibilityElement()
            one.setAccessibilityRole(.staticText)
            one.setAccessibilityLabel(model.spoken(row))
            one.setAccessibilityParent(self)
            one.setAccessibilityFrameInParentSpace(NSRect(x: 0, y: bounds.height - y(row) - look.rowHeight, width: room.width, height: look.rowHeight))
            return one
        }
        elements = new
        return new
    }
}
