import AppKit
import SwiftUI

/// #3546: the text of the chosen script, with the numbers of its lines. The view is the plain editor of the text viewer.
@MainActor
final class ProcessLabScriptsPane: NSView, NSTextViewDelegate, NSLayoutManagerDelegate {
    static let voice = "Text of the script"
    let scroll: NSScrollView, view: TextViewerTextView
    private let numbers: ProcessLabScriptsNumbers
    private weak var scripts: ProcessLabScripts?
    private(set) weak var item: ProcessLabScriptsItem?
    private var colours = ProcessLabScriptsColours.dark, size = 0.0

    init(_ scripts: ProcessLabScripts) {
        (scroll, view) = TextViewerEditor.makeEditor("")
        numbers = ProcessLabScriptsNumbers(scroll, view)
        self.scripts = scripts
        super.init(frame: .zero)
        view.fullWidth = true
        view.isGrammarCheckingEnabled = false
        view.inlinePredictionType = .no
        view.delegate = self
        view.layoutManager?.delegate = self
        view.setAccessibilityLabel(Self.voice)
        scroll.verticalRulerView = numbers
        (scroll.hasVerticalRuler, scroll.rulersVisible, scroll.drawsBackground) = (true, true, true)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        addSubview(scroll)
        scripts.onShowText = { [weak self] in self?.show($0) }
        scripts.insert = { [weak self] in self?.insert($0) }
        scripts.goTo = { [weak self] in self?.go(toLine: $0) }
        scripts.focusText = { [weak self] in if let self { window?.makeFirstResponder(view) } }
        look()
        show(scripts.chosen)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        fit()
    }

    @objc private func moved() { numbers.needsDisplay = true }

    /// The theme, the size of everything and that of the text, each time the window is drawn anew.
    func look() {
        guard let scripts else { return }
        let size = scripts.kept.size * Double(ThemeRuntime.scale), colours = ProcessLabScriptsColours.now
        guard size != self.size || colours.ground != self.colours.ground else { return }
        (self.size, self.colours) = (size, colours)
        scroll.backgroundColor = colours.ground
        view.insertionPointColor = colours.text
        numbers.look(colours, size)
        dress()
        mark()
    }

    private func dress() {
        let looks: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: colours.text]
        item?.text.looks = looks
        view.typingAttributes = looks
        fit()
    }

    /// Where the text begins. The numbers lie over the clip view, so that is not 0.
    private var left: CGFloat { -scroll.contentView.contentInsets.left }
    /// Wider or narrower numbers: a text that stood at its beginning still does.
    private func fit() {
        let isAtLeft = scroll.contentView.bounds.minX <= left + 0.5
        numbers.fit()
        scroll.tile()
        if isAtLeft, scroll.contentView.bounds.minX != left { move(to: scroll.contentView.bounds.minY) }
    }
    private func move(to top: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: left, y: top))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Each script has its own text and its own steps; the view takes the one that is chosen.
    func show(_ new: ProcessLabScriptsItem?) {
        if let item, item !== new { (item.selection, item.top, item.text.onLook, item.text.onMark) = (view.selectedRange(), scroll.contentView.bounds.minY, { _ in }, {}) }
        item = new
        // The layout does not hold it.
        shown = new?.text.storage ?? NSTextStorage()
        view.layoutManager?.replaceTextStorage(shown)
        view.isEditable = new?.isRead ?? false
        numbers.text = new?.text
        dress()
        guard let new else { return }
        new.text.onLook = { [weak self] in self?.view.layoutManager?.invalidateDisplay(forCharacterRange: $0) }
        new.text.onMark = { [weak self] in self?.mark() }
        mark()
        let length = new.text.storage.length, at = min(new.selection.location, length)
        view.setSelectedRange(NSRange(location: at, length: min(new.selection.length, length - at)))
        move(to: new.top)
    }

    private var drawnMark: Int?, shown = NSTextStorage()
    private func mark() {
        numbers.needsDisplay = true
        fit()
        guard let text = item?.text, let layout = view.layoutManager, layout.textStorage === text.storage else { return }
        // The mark goes with its signs; only one that came or went is set anew. Not while the text is in the middle of a change.
        guard text.storage.editedMask.isEmpty else { return DispatchQueue.main.async { [weak self] in self?.mark() } }
        let all = NSRange(location: 0, length: text.storage.length)
        guard drawnMark != nil || text.marked != nil else { return }
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
        drawnMark = text.marked
        if let line = text.marked { layout.addTemporaryAttribute(.backgroundColor, value: colours.mark, forCharacterRange: text.range(ofLine: line)) }
    }

    func go(toLine line: Int) {
        guard let text = item?.text, line < text.lineCount else { return }
        let range = text.range(ofLine: line)
        view.setSelectedRange(NSRange(location: range.location, length: 0))
        view.scrollRangeToVisible(range)
        window?.makeFirstResponder(view)
    }

    /// At the cursor, as one step.
    func insert(_ example: String) {
        guard view.isEditable else { return }
        view.breakUndoCoalescing()
        view.insertText(example, replacementRange: view.selectedRange())
        view.breakUndoCoalescing()
        window?.makeFirstResponder(view)
    }

    // MARK: the view asks

    func undoManager(for view: NSTextView) -> UndoManager? { item?.text.undo }

    func textView(_ textView: NSTextView, doCommandBy act: Selector) -> Bool {
        switch act {
        case #selector(NSResponder.insertTab(_:)): indent(more: true)
        case #selector(NSResponder.insertBacktab(_:)): indent(more: false)
        case #selector(NSResponder.insertNewline(_:)):
            let at = view.selectedRange().location, text = view.string as NSString
            let line = text.lineRange(for: NSRange(location: at, length: 0))
            let front = text.substring(with: NSRange(location: line.location, length: at - line.location)).prefix { $0 == " " || $0 == "\t" }
            view.insertText("\n" + front, replacementRange: view.selectedRange())
        default: return false
        }
        return true
    }

    /// Two spaces at the cursor, or in front of each chosen line; back takes them away.
    private func indent(more: Bool) {
        let chosen = view.selectedRange(), text = view.string as NSString
        guard view.isEditable else { return }
        if more, chosen.length == 0 { return view.insertText("  ", replacementRange: chosen) }
        // The line behind a choice that ends with a break is not in it.
        let lines = text.lineRange(for: chosen.length > 0 && text.character(at: NSMaxRange(chosen) - 1) == 10 ? NSRange(location: chosen.location, length: chosen.length - 1) : chosen)
        var out = "", first = 0, isFirst = true
        text.substring(with: lines).enumerateSubstrings(in: nil) { line, end in
            let front = line.hasPrefix("\t") ? 1 : line.prefix(2).prefix { $0 == " " }.count
            let new = more ? (line.isEmpty ? line : "  " + line) : String(line.dropFirst(front))
            if isFirst { (first, isFirst) = (new.utf16.count - line.utf16.count, false) }
            out += new + end
        }
        guard out != text.substring(with: lines), view.shouldChangeText(in: lines, replacementString: out) else { return }
        view.textStorage?.replaceCharacters(in: lines, with: NSAttributedString(string: out, attributes: view.typingAttributes))
        view.didChangeText()
        let length = (out as NSString).length
        view.setSelectedRange(chosen.length > 0 ? NSRange(location: lines.location, length: length) : NSRange(location: max(lines.location, chosen.location + first), length: 0))
    }

    /// The colours are given when a line is drawn, and written nowhere.
    nonisolated func layoutManager(_ layout: NSLayoutManager, shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any] = [:], forDrawingToScreen toScreen: Bool,
                                   atCharacterIndex place: Int, effectiveRange range: NSRangePointer?) -> [NSAttributedString.Key: Any]? {
        let given = range?.pointee
        let look: (colour: NSColor, range: NSRange)? = MainActor.assumeIsolated {
            guard let text = item?.text, place < text.storage.length else { return nil }
            let found = text.look(at: place)
            return (colours[found.kind], found.range)
        }
        guard let look else { return attrs }
        if let given, given.length > 0 { range?.pointee = NSIntersectionRange(given, look.range) } else { range?.pointee = look.range }
        return attrs.merging([.foregroundColor: look.colour]) { _, new in new }
    }
}

private extension String {
    /// Each line, and its break apart.
    func enumerateSubstrings(in _: Void?, _ body: (_ line: String, _ end: String) -> Void) {
        var line = ""
        for sign in self {
            if sign.isNewline {
                body(line, String(sign))
                line = ""
            } else { line.append(sign) }
        }
        if !line.isEmpty { body(line, "") }
    }
}

/// The numbers beside the text. Only those on screen are drawn. The one with the error has the sign in front.
final class ProcessLabScriptsNumbers: NSRulerView {
    weak var text: ProcessLabScriptsText?
    private var colours = ProcessLabScriptsColours.dark
    private var font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    init(_ scroll: NSScrollView, _ view: NSTextView) {
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clientView = view
        clipsToBounds = true
        setAccessibilityElement(false)      // the state says the line
    }
    @available(*, unavailable) required init(coder: NSCoder) { super.init(coder: coder) }

    override var isFlipped: Bool { true }

    func look(_ colours: ProcessLabScriptsColours, _ size: Double) {
        (self.colours, font) = (colours, .monospacedDigitSystemFont(ofSize: max(8, size - 1), weight: .regular))
        fit()
        needsDisplay = true
    }

    /// As wide as the last number, and never narrower than three signs.
    func fit() {
        let signs = max(3, String(text?.lineCount ?? 1).count)
        let wide = (("8" as NSString).size(withAttributes: [.font: font]).width * CGFloat(signs)).rounded(.up) + font.pointSize.rounded(.up) + 12
        if ruleThickness != wide { ruleThickness = wide }
    }

    override func draw(_ dirtyRect: NSRect) {
        colours.ground.setFill()
        bounds.fill()
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let view = clientView as? NSTextView, let layout = view.layoutManager, let container = view.textContainer, let text else { return }
        let top = view.textContainerOrigin.y, seen = view.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: seen.offsetBy(dx: 0, dy: -top), in: container)
        let first = text.line(at: layout.characterIndexForGlyph(at: glyphs.location))
        for line in first..<text.lineCount {
            let range = text.range(ofLine: line), place: NSRect
            if range.location >= text.storage.length {
                // The empty line at the end.
                place = text.storage.length == 0 ? NSRect(x: 0, y: 0, width: 0, height: font.boundingRectForFont.height) : layout.extraLineFragmentRect
            } else {
                let glyph = layout.glyphIndexForCharacter(at: range.location)
                if glyph > NSMaxRange(glyphs) { break }
                place = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            }
            let y = convert(NSPoint(x: 0, y: place.minY + top), from: view).y
            if y > bounds.maxY { break }
            let isMarked = line == text.marked, words = "\(line + 1)" as NSString
            let looks: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: isMarked ? colours.text : colours[.note]]
            if isMarked {
                colours.mark.setFill()
                NSRect(x: 0, y: y, width: bounds.width, height: place.height).fill()
                ("!" as NSString).draw(at: NSPoint(x: 4, y: y), withAttributes: looks)
            }
            words.draw(at: NSPoint(x: bounds.width - 6 - words.size(withAttributes: looks).width, y: y), withAttributes: looks)
        }
    }
}

struct ProcessLabScriptsTextView: NSViewRepresentable {
    let scripts: ProcessLabScripts
    /// What it is drawn anew for.
    let generation: Int, size: Double

    func makeNSView(context: Context) -> ProcessLabScriptsPane { ProcessLabScriptsPane(scripts) }
    func updateNSView(_ pane: ProcessLabScriptsPane, context: Context) { pane.look() }
}
