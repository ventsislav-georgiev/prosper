import AppKit
import SwiftUI

/// #3091: "Row Colours…": each colour with its name, what it means and a switch.
struct ProcessColourLegend: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var choice: ProcessColumnChoice
    @State private var keys = ProcessChooserKeys()

    var body: some View {
        let off = choice.model?.coloursOff ?? []
        let bold = choice.model?.frame.settings.boldKinds ?? []
        ProcessPanel(title: "Row Colours", size: CGSize(width: sz(520), height: 0), close: { choice.close() }, first: { [keys] in keys.field }) {
            ProcessColourList(kinds: choice.model?.kinds ?? ProcessRowKind.allCases, off: off, bold: bold, generation: liveTheme.generation, onToggle: { choice.model?.toggleColour($0) }, onBold: { choice.model?.toggleBold($0) },
                              onSay: { choice.model?.announce($0) }, onCancel: { choice.close() }, onMake: { [keys] in
                                  keys.field = $0
                                  keys.add($0, at: 0)
                              }, onTab: { [keys] in _ = keys.turn(from: keys.field, back: $0) })
            ProcessHighlightLine()
            HStack(spacing: sz(8)) {
                ProcessPanelButton(keys: keys, place: 1, title: "Reset", isOn: !off.isEmpty || !bold.isEmpty, hint: "Switch all colours on, and no row is bold",
                                   cancel: { choice.close() }) {
                    choice.model?.setColoursOff([])
                    choice.model?.setBold([])
                }
                Spacer(minLength: 0)
                ProcessPanelButton(keys: keys, place: 2, title: "Done", cancel: { choice.close() }) { choice.close() }
            }
        }
    }
}

/// #3095: the colours of the row menu. There is nothing to switch.
struct ProcessHighlightLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)

    var body: some View {
        let paints = ProcessRowPaint.all()
        HStack(spacing: sz(4)) {
            ForEach(ProcessRowKind.highlights, id: \.self) { kind in
                Rectangle().fill(Color(nsColor: paints[kind]?.fill ?? .clear)).overlay(Rectangle().strokeBorder(Neon.stroke, lineWidth: 1))
                    .frame(width: sz(14), height: sz(16)).help(kind.name)
            }
            Text(ProcessRowKind.highlighted).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).padding(.leading, sz(6))
            Spacer(minLength: 0)
        }
        .padding(.leading, sz(28))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(ProcessRowKind.highlighted): \(ProcessRowKind.highlights.map(\.name).joined(separator: ", "))")
    }
}

struct ProcessColourList: NSViewRepresentable {
    let kinds: [ProcessRowKind]
    let off: Set<ProcessRowKind>
    /// #3543
    var bold: Set<ProcessRowKind> = []
    let generation: Int
    let onToggle: (ProcessRowKind) -> Void
    var onBold: (ProcessRowKind) -> Void = { _ in }
    let onSay: (String) -> Void
    let onCancel: () -> Void
    let onMake: (NSView) -> Void
    let onTab: (_ back: Bool) -> Void

    func makeNSView(context: Context) -> ProcessColourListView {
        let view = ProcessColourListView(kinds)
        onMake(view)
        return view
    }
    func updateNSView(_ view: ProcessColourListView, context: Context) { view.show(self) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ProcessColourListView, context: Context) -> CGSize? {
        CGSize(width: proposal.width.map { $0.isFinite ? $0 : sz(480) } ?? sz(480), height: nsView.wantedHeight)
    }
}

/// Up and Down pick a colour, Space switches it, B shows its rows in bold (#3543), Tab goes on, Escape closes the panel.
final class ProcessColourListView: NSView {
    private(set) var rows: [ProcessColourRow] = []
    private(set) var picked = 0
    private var list: ProcessColourList?
    private var generation: Int?
    /// #3369: ten are as high as nine were, so that the panel fits the smallest window.
    private var rowHeight: CGFloat { rows.count > 9 ? (sz(24) * 9 / CGFloat(rows.count)).rounded(.down) : sz(24) }
    var wantedHeight: CGFloat { rowHeight * CGFloat(rows.count) }

    init(_ kinds: [ProcessRowKind]) {
        super.init(frame: .zero)
        for kind in kinds {
            let row = ProcessColourRow(kind, onBold: { [weak self] in self?.list?.onBold(kind) }) { [weak self] in self?.list?.onToggle(kind) }
            rows.append(row)
            addSubview(row)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Row colours")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ new: ProcessColourList) {
        let restyled = generation != new.generation
        (list, generation) = (new, new.generation)
        let paints = restyled ? ProcessRowPaint.all() : nil
        for row in rows { row.show(isOn: !new.off.contains(row.kind), isBold: new.bold.contains(row.kind), paints?[row.kind]) }
        if restyled {
            needsLayout = true
            needsDisplay = true
        }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }

    /// After the shade has taken the keys.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            if let self { window?.makeFirstResponder(self) }
        }
    }

    override func layout() {
        super.layout()
        for (n, row) in rows.enumerated() { row.frame = NSRect(x: 0, y: CGFloat(n) * rowHeight, width: bounds.width, height: rowHeight) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard window?.firstResponder === self else { return }
        NSColor(Neon.textPrimary).setStroke()
        let ring = NSBezierPath(roundedRect: NSRect(x: 1, y: CGFloat(picked) * rowHeight + 1, width: bounds.width - 2, height: rowHeight - 2),
                                xRadius: sz(4), yRadius: sz(4))
        ring.lineWidth = 1.5
        ring.stroke()
    }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 48 where held.isEmpty: list?.onTab(false)
        case 48 where held == .shift: list?.onTab(true)
        case 53: list?.onCancel()
        case 49 where !event.isARepeat: if rows.indices.contains(picked) { list?.onToggle(rows[picked].kind) }
        case _ where held.isEmpty && event.charactersIgnoringModifiers?.lowercased() == "b" && !event.isARepeat:
            if rows.indices.contains(picked) { list?.onBold(rows[picked].kind) }
        case 125: pick(picked + 1)
        case 126: pick(picked - 1)
        default: break
        }
    }

    private func pick(_ place: Int) {
        guard rows.indices.contains(place) else { return }
        picked = place
        needsDisplay = true
        list?.onSay(rows[place].spoken)
    }
}

final class ProcessColourRow: NSView {
    let kind: ProcessRowKind
    let tick = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let meaning = NSTextField(labelWithString: "")
    private(set) var paint: ProcessRowPaint?
    private var isOn = true, isBold = false
    private let onToggle: () -> Void, onBold: () -> Void
    /// #3543: at the right end.
    let bold = NSButton(checkboxWithTitle: "B", target: nil, action: nil)

    init(_ kind: ProcessRowKind, onBold: @escaping () -> Void = {}, onToggle: @escaping () -> Void) {
        self.kind = kind
        self.onBold = onBold
        self.onToggle = onToggle
        super.init(frame: .zero)
        tick.target = self
        tick.action = #selector(press)
        tick.refusesFirstResponder = true           // Space in the list switches the row
        tick.setAccessibilityLabel("\(kind.name): \(kind.meaning)")
        meaning.stringValue = kind.meaning
        meaning.lineBreakMode = .byTruncatingTail
        meaning.setAccessibilityElement(false)      // the tick says it
        toolTip = kind.meaning
        bold.target = self
        bold.action = #selector(pressBold)
        bold.refusesFirstResponder = true           // B in the list switches it
        bold.toolTip = "Show these rows in bold (B)"
        bold.setAccessibilityLabel("\(kind.name) in bold")
        addSubview(bold)
        addSubview(tick)
        addSubview(meaning)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    var spoken: String { "\(kind.name), \(isOn ? "on" : "off")\(isBold ? ", bold" : "")" }

    func show(isOn: Bool, isBold: Bool = false, _ paint: ProcessRowPaint?) {
        (self.isOn, self.isBold) = (isOn, isBold)
        tick.state = isOn ? .on : .off
        bold.state = isBold ? .on : .off
        guard let paint else { return }
        self.paint = paint
        meaning.font = .systemFont(ofSize: sz(12))
        meaning.textColor = NSColor(Neon.textPrimary)
        bold.attributedTitle = NSAttributedString(string: "B", attributes: [.font: NSFont.systemFont(ofSize: sz(12), weight: .bold), .foregroundColor: NSColor(Neon.textPrimary)])
        needsLayout = true
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    private var swatch: NSRect { NSRect(x: sz(28), y: sz(2), width: sz(104), height: bounds.height - sz(4)) }

    override func layout() {
        super.layout()
        let box = tick.intrinsicContentSize, text = meaning.intrinsicContentSize.height, left = swatch.maxX + sz(10)
        tick.frame = NSRect(x: sz(6), y: ((bounds.height - box.height) / 2).rounded(), width: box.width, height: box.height)
        let size = bold.intrinsicContentSize, end = bounds.width - sz(6) - size.width
        bold.frame = NSRect(x: end, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
        meaning.frame = NSRect(x: left, y: ((bounds.height - text) / 2).rounded(), width: max(end - left - sz(6), 0), height: text)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let paint else { return }
        paint.fill.setFill()
        swatch.fill()
        NSColor(Neon.stroke).setFill()
        swatch.frame()
        let text = NSAttributedString(string: kind.name, attributes: [.font: NSFont.systemFont(ofSize: sz(12)), .foregroundColor: paint.text])
        text.draw(at: NSPoint(x: swatch.minX + sz(6), y: swatch.midY - text.size().height / 2))
    }

    /// The tick is the model's.
    @objc private func press() {
        tick.state = isOn ? .on : .off
        onToggle()
    }
    @objc private func pressBold() {
        bold.state = isBold ? .on : .off
        onBold()
    }
}
