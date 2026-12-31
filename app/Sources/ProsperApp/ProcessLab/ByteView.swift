import AppKit
import ProcessMemoryCore

/// Colours, font and sizes, resolved once per theme. All text stands on the solid card colours, as in our tables.
@MainActor
struct ByteViewLook {
    let generation: Int
    let text = NSColor(Neon.textPrimary), dim = NSColor(Neon.textSecondary), line = NSColor(Neon.stroke)
    let background = NSColor(Neon.card), raised = NSColor(Neon.cardHi)
    let mark = NSColor(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue)
    /// #3445: the ground of a changed byte, by how strong its mark still is.
    func ground(_ strength: Double) -> NSColor { background.blended(withFraction: 0.45 * strength, of: mark) ?? raised }
    let font = NSFont.monospacedSystemFont(ofSize: sz(12), weight: .regular)
    let rowHeight = sz(18), pad = sz(8)
    /// Of every character.
    let advance: CGFloat
    init(generation: Int) {
        self.generation = generation
        advance = max(("0" as NSString).size(withAttributes: [.font: font]).width, 1)
    }
}

/// #3387: a scroll bar that draws itself. The one of macOS left no pixel in a picture of the view; this one is the same in
/// both looks for scroll bars, and in the colours of the theme.
final class ByteViewBar: NSScroller {
    var ground = NSColor.clear, knob = NSColor.clear

    override var wantsUpdateLayer: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        ground.setFill()
        bounds.fill()
        // Nothing to scroll: no knob.
        guard isEnabled else { return }
        let rect = rect(for: .knob).insetBy(dx: 3, dy: 3), round = min(rect.width, rect.height) / 2
        knob.setFill()
        NSBezierPath(roundedRect: rect, xRadius: round, yRadius: round).fill()
    }
}

/// #3376: draws the rows that are on screen and nothing else. The number of rows can be 2^61, more than a scroll view
/// can hold, so it scrolls by row numbers and has scroll bars of its own.
final class ByteView: NSView {
    private(set) var model: ByteViewModel
    let upright = ByteViewBar(frame: NSRect(x: 0, y: 0, width: 16, height: 100)), level = ByteViewBar(frame: NSRect(x: 0, y: 0, width: 100, height: 16))
    /// For a hidden window in tests.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    /// #3445: a changed byte then has a line below it too.
    var differentiates: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor }
    private(set) var look = ByteViewLook(generation: -1)
    /// Rows drawn since it was made, for the test that no other row is.
    private(set) var drawnRows = 0
    /// How far it is scrolled to the right, in points.
    private(set) var left: CGFloat = 0
    /// What a wheel or a finger has moved short of a whole row.
    private var rest: CGFloat = 0
    private var elements: [NSAccessibilityElement] = []

    init(model: ByteViewModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        clipsToBounds = true
        for bar in [upright, level] {
            bar.scrollerStyle = .legacy
            bar.target = self
            bar.setAccessibilityElement(false)
            addSubview(bar)
        }
        upright.action = #selector(uprightMoved)
        level.action = #selector(levelMoved)
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Bytes")
        take()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// #3387: another program in the same place. The view keeps the keys, so Command-C is the new one's at once.
    func show(_ new: ByteViewModel) {
        guard new !== model else { return }
        model.endCopy()
        model.dropTyped()          // #3461: another program or place never gets it
        model = new
        (left, rest) = (0, 0)
        take()
    }
    /// A model that was shown here before reaches nothing any more.
    private func take() {
        let model = model
        model.isOnScreen = { [weak self, weak model] in self.map { $0.model === model && $0.isOnScreen } ?? false }
        model.takeKeys = { [weak self] in _ = self?.window?.makeFirstResponder(self) }
        model.watchKeys = { [weak self] in self?.watchKeys() ?? { false } }
        model.onChange = { [weak self, weak model] in if let self, self.model === model { renew() } }
        place()
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    // MARK: On screen

    private var isOnScreen: Bool { window.map { !isHiddenOrHasHiddenAncestor && !isCovered($0) } ?? false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window { center.addObserver(self, selector: #selector(seenAgain), name: NSWindow.didChangeOcclusionStateNotification, object: window) } else {
            model.endCopy()
            model.dropTyped()
        }
        model.ask()
    }
    override func viewDidUnhide() {
        super.viewDidUnhide()
        model.ask()
    }
    override func viewDidHide() {
        super.viewDidHide()
        model.ask()         // #3445: its timer ends
    }
    @objc private func seenAgain() { model.ask() }

    // MARK: Sizes

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ByteViewLook(generation: generation)
        place()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }

    /// Where the rows are: under the header, beside the bar.
    var room: NSRect {
        let thick = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        let width = max(bounds.width - thick, 0), low = isWide(in: width) ? thick : 0
        return NSRect(x: 0, y: look.rowHeight, width: width, height: max(bounds.height - look.rowHeight - low, 0))
    }
    private var wide: CGFloat { CGFloat(model.layout.columns) * look.advance + 2 * look.pad }
    private func isWide(in width: CGFloat) -> Bool { wide > width }

    /// Tells the model its room, and puts the bars where they belong.
    private func place() {
        let thick = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        // First the characters, since they settle the row length, and with it whether there is a bar below.
        let columns = Int(max(bounds.width - thick - 2 * look.pad, 0) / look.advance)
        for _ in 0..<2 { model.fit(columns: columns, rows: Int(min(room.height / look.rowHeight, CGFloat(ByteViewModel.mostRows)))) }
        renew()
    }

    /// The model has something new to show.
    private func renew() {
        let room = room, thick = bounds.width - room.width
        left = min(left, max(wide - room.width, 0))
        upright.frame = NSRect(x: room.maxX, y: 0, width: thick, height: room.maxY)
        level.frame = NSRect(x: 0, y: room.maxY, width: room.width, height: thick)
        level.isHidden = !isWide(in: room.width)
        // Fractions for the eye only.
        let last = model.lastTop
        upright.isEnabled = last > 0
        upright.doubleValue = Double(ByteLayout.step(top: model.top, last: last)) / Double(ByteLayout.steps)
        upright.knobProportion = CGFloat(model.rows) / (CGFloat(last) + CGFloat(max(model.rows, 1)))
        level.isEnabled = !level.isHidden
        level.doubleValue = wide > room.width ? Double(left / (wide - room.width)) : 0
        level.knobProportion = room.width / max(wide, 1)
        for bar in [upright, level] {
            (bar.ground, bar.knob) = (look.raised, look.dim)
            bar.needsDisplay = true
        }
        if !elements.isEmpty { fillElements() }
        needsDisplay = true
    }

    // MARK: Scrolling

    @objc private func uprightMoved() {
        switch upright.hitPart {
        case .decrementPage: model.scroll(by: -max(model.rows - 1, 1))
        case .incrementPage: model.scroll(by: max(model.rows - 1, 1))
        default: scroll(toFraction: upright.doubleValue)
        }
    }
    func scroll(toFraction fraction: Double) {
        guard fraction.isFinite else { return }
        model.scroll(to: ByteLayout.top(step: UInt64((min(max(fraction, 0), 1) * Double(ByteLayout.steps)).rounded()), last: model.lastTop))
    }

    @objc private func levelMoved() {
        let most = max(wide - room.width, 0)
        switch level.hitPart {
        case .decrementPage: scroll(right: -room.width)
        case .incrementPage: scroll(right: room.width)
        default: left = most * min(max(level.doubleValue, 0), 1); renew()
        }
    }
    func scroll(right points: CGFloat) {
        let new = min(max(left + points, 0), max(wide - room.width, 0))
        guard new != left else { return }
        left = new
        renew()
    }

    override func scrollWheel(with event: NSEvent) {
        let unit = event.hasPreciseScrollingDeltas ? 1 : look.rowHeight
        scroll(points: event.scrollingDeltaY * unit)
        scroll(right: -event.scrollingDeltaX * unit)
    }
    /// Up is above zero, as an event has it.
    func scroll(points: CGFloat) {
        rest -= points
        let rows = (rest / look.rowHeight).rounded(.towardZero)
        guard abs(rows) < 1e9 else { return rest = 0 }
        rest -= rows * look.rowHeight
        model.scroll(by: Int(rows))
    }

    // MARK: Mouse and keys

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; model.onKeys(); return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }

    /// #3477: who has the keys. All fields of a window share one editor, so it is the field that counts.
    private var keyHolder: NSResponder? {
        let first = window?.firstResponder
        if let editor = first as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSResponder { return field }
        return first
    }
    /// #3477: whether the keys are still where they are now. A field that went meanwhile, as that of Fill does, leaves them to the window.
    private func watchKeys() -> @MainActor () -> Bool {
        let isField = keyHolder is NSTextField
        return { [weak self, weak before = keyHolder] in
            guard let self, let window, let now = keyHolder else { return false }
            if isField, (before as? NSView)?.window !== window { return now === window }
            return now === before
        }
    }

    private func column(at point: NSPoint) -> Int { Int(min(max((point.x + left - look.pad) / look.advance, 0), 10_000)) }
    /// The byte under a point, the nearest one beside the rows.
    func address(at point: NSPoint) -> UInt64 {
        let room = room, y = min(max(point.y - room.minY, 0), max(room.height - 1, 0))
        let row = ByteLayout.moved(model.top, by: Int(y / look.rowHeight), last: model.layout.lastRow), column = column(at: point)
        return model.layout.address(row: row, place: model.layout.place(atColumn: column))
    }

    /// #3477: a click with Control is one for the menu, and that leaves what is typed alone.
    private func isForMenu(_ event: NSEvent) -> Bool { model.typed != nil && event.modifierFlags.contains(.control) }

    override func mouseDown(with event: NSEvent) {
        if isForMenu(event) { return }
        window?.makeFirstResponder(self)
        if event.modifierFlags.contains(.command), model.onFollow != nil { return follow(convert(event.locationInWindow, from: nil)) }
        press(convert(event.locationInWindow, from: nil), extending: event.modifierFlags.contains(.shift))
    }
    /// #3445
    func follow(_ point: NSPoint) { model.onFollow?(address(at: point)) }
    func press(_ point: NSPoint, extending: Bool) {
        model.select(address(at: point), extending: extending)
        if !extending { model.isText = column(at: point) >= model.layout.column(text: 0) }
    }

    override func mouseDragged(with event: NSEvent) {
        if isForMenu(event) { return }
        drag(to: convert(event.locationInWindow, from: nil))
    }
    /// Beyond the rows each move of the mouse goes one row on.
    func drag(to point: NSPoint) {
        if point.y < room.minY { model.scroll(by: -1) } else if point.y >= room.maxY { model.scroll(by: 1) }
        let end = room.minY + CGFloat(max(model.rows, 1)) * look.rowHeight - 1
        press(NSPoint(x: point.x, y: min(point.y, end)), extending: true)
    }

    override func menu(for event: NSEvent) -> NSMenu? { menu(at: convert(event.locationInWindow, from: nil)) }
    /// A right click beside the selection chooses what is under it. #3477: not while something is typed, since that would write it: then
    /// the menu is of the place of the caret.
    func menu(at point: NSPoint) -> NSMenu {
        let address = address(at: point)
        if model.typed == nil, model.selection?.range.contains(address) != true { model.select(address) }
        return ByteViewMenu.menu(model)
    }

    @objc func copy(_ sender: Any?) { model.copy(.numbers) }
    @objc func paste(_ sender: Any?) { model.paste() }
    override func selectAll(_ sender: Any?) { model.selectAll() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Held down it is ours too, and does nothing more: passed on, the Edit menu would copy each time.
        if window?.firstResponder === self {
            if ProcessNSTableView.isCommand("c", event) { if !event.isARepeat { copy(nil) }; return true }
            if model.mayType != nil, ProcessNSTableView.isCommand("v", event) { if !event.isARepeat { paste(nil) }; return true }
            if ProcessNSTableView.isCommand("a", event) { if !event.isARepeat { selectAll(nil) }; return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control])
        if held.isEmpty || held == .option && model.isText, takes(event.keyCode, event.characters ?? "", held) { return }
        guard let move = move(event.keyCode, command: held == .command), held.isEmpty || held == .command else { return super.keyDown(with: event) }
        model.move(move, extending: event.modifierFlags.contains(.shift))
    }
    /// #3461: false: it is not for what is typed.
    private func takes(_ key: UInt16, _ text: String, _ held: NSEvent.ModifierFlags) -> Bool {
        switch key {
        case 36, 76:
            guard held.isEmpty, model.typed != nil else { return false }
            model.writeTyped(stays: true)
            return true
        case 53: return held.isEmpty && model.dropTyped()
        case 51: return held.isEmpty && model.deleteTyped()
        default: return model.typeIn(text)
        }
    }
    private func move(_ key: UInt16, command: Bool) -> ByteMove? {
        switch (key, command) {
        case (123, false): .left
        case (124, false): .right
        case (125, false): .rows(1)
        case (126, false): .rows(-1)
        case (123, true): .rowStart
        case (124, true): .rowEnd
        case (115, false), (126, true): .first
        case (119, false), (125, true): .last
        case (116, false): .rows(-max(model.rows - 1, 1))
        case (121, false): .rows(max(model.rows - 1, 1))
        default: nil
        }
    }

    // MARK: Drawing

    /// A text at a column, `width` characters wide.
    private struct Piece { let column: Int, width: Int, text: String, isDim: Bool }

    override func draw(_ dirtyRect: NSRect) {
        look.background.setFill()
        dirtyRect.fill()
        let shown = model.shownBytes
        let layout = model.layout, room = room
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: 0, width: room.width, height: room.maxY).clip()
        // One more than fits, cut at the bottom.
        for index in 0...model.rows {
            let rect = NSRect(x: 0, y: room.minY + CGFloat(index) * look.rowHeight, width: room.width, height: look.rowHeight)
            guard rect.intersects(dirtyRect), rect.minY < room.maxY, UInt64(index) <= layout.lastRow - model.top else { continue }
            drawnRows += 1
            let row = layout.row(model.top + UInt64(index))
            drawSelection(row, layout, y: rect.minY)
            drawMarks(row, layout, y: rect.minY)
            drawSigns(row, layout, y: rect.minY)
            draw(pieces(row, layout, shown), y: rect.minY)
        }
        look.raised.setFill()
        NSRect(x: 0, y: 0, width: room.width, height: look.rowHeight).fill()
        draw(header(layout), y: 0)
        NSGraphicsContext.restoreGraphicsState()
        look.line.setFill()
        NSRect(x: 0, y: look.rowHeight - 1, width: room.width, height: 1).fill()
    }

    private func header(_ layout: ByteLayout) -> [Piece] {
        [Piece(column: 0, width: layout.labelWidth, text: layout.start == nil ? "Address" : "Distance", isDim: false), Piece(column: layout.column(text: 0), width: layout.length, text: "Text", isDim: false)]
            + (0..<layout.numbers).map {
                let place = String($0 * layout.way.size, radix: 16, uppercase: true)
                return right(place.count < 2 ? "0" + place : place, layout.column(number: $0), layout.way.width, isDim: false)
            }
    }

    private func right(_ text: String, _ column: Int, _ width: Int, isDim: Bool) -> Piece {
        let free = max(width - text.count, 0)
        return Piece(column: column + free, width: width - free, text: text, isDim: isDim)
    }

    private func pieces(_ row: ByteRow, _ layout: ByteLayout, _ seen: SeenBytes) -> [Piece] {
        var all = [Piece(column: 0, width: layout.labelWidth, text: layout.label(address: row.range.lowerBound), isDim: true)]
        for index in 0..<layout.numbers {
            let text = layout.text(index, of: row, in: seen, locale: model.locale)
            if !text.isEmpty { all.append(right(text, layout.column(number: index), layout.way.width, isDim: text == "??")) }
        }
        for place in 0..<row.count {
            let sign = model.code.sign(at: row.range.lowerBound + UInt64(place), in: seen), text = sign.shown
            guard !text.isEmpty else { continue }
            var width = 1, isDim = true
            if case .text(_, let length) = sign { (width, isDim) = (length, false) }
            all.append(Piece(column: layout.column(text: row.lead + place), width: width, text: text, isDim: isDim))
        }
        return all
    }

    /// Plain characters go into one line, which is quick; the others are drawn on their own, since another font may give
    /// them another width.
    private func draw(_ pieces: [Piece], y: CGFloat) {
        let high = look.font.ascender - look.font.descender, up = y + ((look.rowHeight - high) / 2).rounded()
        var signs: [UInt8] = [], dim: [Range<Int>] = [], others: [Piece] = []
        for piece in pieces.sorted(by: { $0.column < $1.column }) {
            guard piece.text.utf8.allSatisfy({ $0 < 0x80 }), piece.column >= signs.count else { others.append(piece); continue }
            signs += [UInt8](repeating: 0x20, count: piece.column - signs.count) + Array(piece.text.utf8)
            if piece.isDim { dim.append(piece.column..<signs.count) }
        }
        let line = NSMutableAttributedString(string: String(decoding: signs, as: UTF8.self), attributes: [.font: look.font, .foregroundColor: look.text])
        for part in dim { line.addAttribute(.foregroundColor, value: look.dim, range: NSRange(part)) }
        line.draw(at: NSPoint(x: look.pad - left, y: up))
        for piece in others {
            NSGraphicsContext.saveGraphicsState()
            NSRect(x: x(piece.column), y: y, width: CGFloat(piece.width) * look.advance, height: look.rowHeight).clip()
            (piece.text as NSString).draw(at: NSPoint(x: x(piece.column), y: up), withAttributes: [.font: look.font, .foregroundColor: piece.isDim ? look.dim : look.text])
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func x(_ column: Int) -> CGFloat { look.pad + CGFloat(column) * look.advance - left }

    /// The chosen part of a row in both columns: a raised ground with an edge, blue while the view has the keys.
    private func drawSelection(_ row: ByteRow, _ layout: ByteLayout, y: CGFloat) {
        guard let range = model.selection?.range, range.overlaps(row.range) else { return }
        let from = max(range.lowerBound, row.range.lowerBound), to = min(range.upperBound, row.range.upperBound)
        let first = layout.place(of: from), last = layout.place(of: to), edge = max(sz(1.5), 1)
        for (start, end) in [(layout.column(number: first / layout.way.size), layout.column(number: last / layout.way.size) + layout.way.width),
                             (layout.column(text: first), layout.column(text: last) + 1)] {
            let rect = NSRect(x: x(start) - edge, y: y, width: CGFloat(end - start) * look.advance + 2 * edge, height: look.rowHeight)
            look.raised.setFill()
            rect.fill()
            (window?.firstResponder === self ? look.mark : look.dim).setFill()
            var edges = [NSRect(x: rect.minX, y: y, width: edge, height: rect.height), NSRect(x: rect.maxX - edge, y: y, width: edge, height: rect.height)]
            if from == range.lowerBound { edges.append(NSRect(x: rect.minX, y: y, width: rect.width, height: edge)) }
            if to == range.upperBound { edges.append(NSRect(x: rect.minX, y: rect.maxY - edge, width: rect.width, height: edge)) }
            for part in edges { part.fill() }
        }
    }

    /// #3445: a changed byte in both columns. A number of several bytes is marked as its last changed one.
    private func drawMarks(_ row: ByteRow, _ layout: ByteLayout, y: CGFloat) {
        let size = layout.way.size, signs = differentiates()
        var numbers: [Int: Double] = [:]
        func fill(_ column: Int, _ width: Int, _ strength: Double) {
            let rect = NSRect(x: x(column), y: y + 1, width: CGFloat(width) * look.advance, height: look.rowHeight - 2)
            look.ground(strength).setFill()
            rect.fill()
            guard signs else { return }
            let line = max(sz(1.5), 1)
            look.text.setFill()
            NSRect(x: rect.minX, y: rect.maxY - line, width: rect.width, height: line).fill()
        }
        for place in 0..<row.count {
            guard let strength = model.mark(at: row.range.lowerBound + UInt64(place)) else { continue }
            let column = row.lead + place
            numbers[column / size] = max(numbers[column / size] ?? 0, strength)
            fill(layout.column(text: column), 1, strength)
        }
        for (number, strength) in numbers { fill(layout.column(number: number), layout.way.width, strength) }
    }

    /// #3461: a byte that is typed and not written has a frame, one that differs from the other view a corner, in both columns.
    private func drawSigns(_ row: ByteRow, _ layout: ByteLayout, y: CGFloat) {
        let isTyping = model.typed != nil || !model.going.isEmpty, line = max(sz(1), 1)
        guard isTyping || !model.differences.isEmpty else { return }
        for place in 0..<row.count {
            let address = row.range.lowerBound + UInt64(place), column = row.lead + place
            let isTyped = isTyping && model.isTyped(address), isOther = model.differences.contains(address)
            guard isTyped || isOther else { continue }
            for (start, width) in [(layout.column(number: column / layout.way.size), layout.way.width), (layout.column(text: column), 1)] {
                let rect = NSRect(x: x(start), y: y + 1, width: CGFloat(width) * look.advance, height: look.rowHeight - 2)
                look.text.setFill()
                if isTyped { rect.insetBy(dx: -line, dy: 0).frame(withWidth: line) }
                guard isOther else { continue }
                let corner = NSBezierPath(), size = look.advance * 0.7
                corner.move(to: NSPoint(x: rect.minX - line, y: y))
                corner.line(to: NSPoint(x: rect.minX - line + size, y: y))
                corner.line(to: NSPoint(x: rect.minX - line, y: y + size))
                corner.close()
                corner.fill()
            }
        }
    }

    // MARK: VoiceOver

    override func accessibilityValue() -> Any? { model.status }
    override func accessibilityChildren() -> [Any]? {
        fillElements()
        return elements
    }

    /// The same elements for the same places, so that VoiceOver keeps its own.
    private func fillElements() {
        let layout = model.layout, room = room, count = Int(min(UInt64(model.rows), layout.lastRow - model.top + 1))
        while elements.count < count {
            let element = NSAccessibilityElement()
            element.setAccessibilityRole(.staticText)
            element.setAccessibilityParent(self)
            elements.append(element)
        }
        if elements.count > count { elements.removeLast(elements.count - count) }
        for (index, element) in elements.enumerated() {
            let number = model.top + UInt64(index), rect = NSRect(x: 0, y: room.minY + CGFloat(index) * look.rowHeight, width: room.width, height: look.rowHeight)
            element.setAccessibilityValue(model.spoken(row: number))
            element.setAccessibilitySelected(model.selection?.range.overlaps(layout.row(number).range) ?? false)
            if let window { element.setAccessibilityFrame(window.convertToScreen(convert(rect, to: nil))) }
        }
    }
}
