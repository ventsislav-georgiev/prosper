import AppKit
import StatsCore
import SwiftUI

/// #3171: how high the panel under the list is, at the usual text size. It is kept among the widths of the list's columns.
@MainActor
final class ProcessNotePanelHeight {
    static let name = "panel", usual = 150.0, least = 96.0
    /// More that the panel needs while the editor says something (three lines), and while the arguments are shown.
    static let message = 44.0, arguments = 60.0
    /// The filter, the header, three rows, a permanent bar and the status line.
    static let leastList = 142.0
    var value: Double

    init(_ kept: Double?) { value = Self.fitting(kept ?? Self.usual) }

    func put(in layout: PlainListLayout) -> PlainListLayout {
        var layout = layout
        layout.widths[Self.name] = value
        return layout
    }

    static func fitting(_ height: Double) -> Double { height.isFinite ? min(max(height, least), PlainListLayout.widest) : usual }

    /// In a window that is too low the list goes first to its three rows, then the panel to its least; the kept height stays.
    static func shown(_ height: Double, in all: Double, hasMessage: Bool, hasArguments: Bool) -> Double {
        let needs = least + (hasMessage ? message : 0) + (hasArguments ? arguments : 0)
        return max(min(max(height, needs), all - leastList), min(needs, max(all, 0)))
    }
}

/// The list, a border to move, and the panel.
struct ProcessNoteSplit: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessNoteList
    /// The height when the drag began.
    @State private var from: Double?
    /// #3183: from this width on, the colour's name has room beside the two ticks and Revert.
    private static let roomy = 600.0

    var body: some View {
        GeometryReader { space in
            let scale = Double(ThemeRuntime.scale), all = Double(space.size.height) / scale - 1
            let high = ProcessNotePanelHeight.shown(model.panel, in: all, hasMessage: model.hasMessage, hasArguments: model.showsArguments)
            VStack(spacing: 0) {
                PlainListView(list: model.list, instead: model.status.isEmpty ? ProcessNoteList.none : nil, status: model.status)
                    .frame(maxHeight: .infinity)
                Rectangle().fill(Neon.stroke).frame(height: 1)
                    .overlay { handle(high, scale) }
                    .zIndex(1)
                ProcessNotePanel(model: model, isNarrow: Double(space.size.width) / scale < Self.roomy).frame(height: (high * scale).rounded())
            }
        }
    }

    private func handle(_ now: Double, _ scale: Double) -> some View {
        Color.clear.frame(height: sz(7)).contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.resizeUpDown.set() } else if from == nil { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = from ?? now
                    from = start
                    model.move(panel: start - Double(drag.translation.height) / scale, isDone: false)
                }
                .onEnded { _ in
                    from = nil
                    model.move(panel: model.panel, isDone: true)
                    NSCursor.arrow.set()
                })
            .accessibilityElement()
            .accessibilityLabel("Border between the list and the chosen entry")
            .accessibilityAdjustableAction { way in model.move(panel: now + (way == .increment ? 20 : -20), isDone: true) }
    }
}

/// The one chosen entry, or a line that says why there is none.
struct ProcessNotePanel: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessNoteList
    var isNarrow = false

    static func instead(_ count: Int) -> String { count > 1 ? "\(count.formatted()) entries chosen" : "Choose one entry to change it" }

    var body: some View {
        Group {
            if let editor = model.editor, let key = model.editing {
                // A field of its own for each entry: what can be undone in one is never the text of another.
                ProcessNoteEntryView(model: model, editor: editor, isNarrow: isNarrow, key: key).id(ObjectIdentifier(editor))
            } else {
                // Over an empty list stands how an entry is made.
                Text(model.status.isEmpty ? "" : Self.instead(model.chosenCount)).font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ProcessNoteEntryView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessNoteList
    @ObservedObject var editor: ProcessNoteEditor
    let isNarrow: Bool, key: ProcessNote.Key
    @State private var keys = ProcessNoteKeys()

    var body: some View {
        let path = ProcessText.shown(key.path), entry = model.entry
        VStack(spacing: sz(4)) {
            HStack(spacing: sz(8)) {
                Text(verbatim: ProcessNoteList.name(key.path)).font(Neon.font(12).weight(.semibold)).foregroundStyle(Neon.textPrimary)
                    .lineLimit(1).truncationMode(.middle).help(Text(verbatim: path)).layoutPriority(1)
                Text(verbatim: path).font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1).truncationMode(.middle)
                    .frame(minWidth: sz(80), maxWidth: .infinity, alignment: .leading).help(Text(verbatim: path))
                if let arguments = key.arguments {
                    Text(verbatim: Self.only(arguments.count)).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                        .help("The entry is not for the program with other arguments")
                    ProcessSmallButton(title: model.showsArguments ? "Hide" : "Show",
                                       hint: model.showsArguments ? "Take the arguments off the screen" : "Shows the arguments, one on each line. They can hold passwords.",
                                       isOn: true) { model.show(arguments: !model.showsArguments) }
                }
            }
            .frame(height: sz(20))
            ProcessNoteBox(editor: editor, height: nil, keys: keys) { [weak model, weak editor] in if let editor { model?.saveText(of: editor) } }
            if model.showsArguments, let arguments = key.arguments { shown(arguments) }
            if let message = editor.message {
                Text(verbatim: message).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).help(Text(verbatim: message))
            }
            HStack(spacing: sz(8)) {
                ProcessNoteColours(stored: entry?.highlight, generation: liveTheme.generation, keys: keys, onOn: { [weak model] in model?.list.focusTable?() }) { [weak model] in model?.highlightEntry($0) }
                    .fixedSize()
                // The ring says it too, and a mark's tooltip.
                if !isNarrow {
                    Text(verbatim: Self.colour(entry?.highlight)).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                        .frame(width: sz(56), alignment: .leading).accessibilityHidden(true)
                }
                Toggle(isOn: Binding(get: { entry?.isCollapsed == true }, set: { [weak model] in model?.collapseEntry($0) })) {
                    Text("Collapse by default").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                }
                .toggleStyle(.checkbox)
                .help("The programs that it started are folded away when it appears. What you open stays open.")
                // #3183
                let isAlways = entry?.isAlwaysInBackground == true, why = isAlways ? nil : ProcessBackgroundKeeper.refusal(path: key.path)
                Toggle(isOn: Binding(get: { isAlways }, set: { [weak model] in model?.backgroundEntry($0) })) {
                    Text("Always in background").font(Neon.font(11)).foregroundStyle(why == nil ? Neon.textPrimary : Neon.textSecondary).lineLimit(1).fixedSize()
                }
                .toggleStyle(.checkbox).disabled(why != nil)
                .help(Text(verbatim: why.map(ProcessAlwaysWords.not) ?? ProcessAlwaysWords.tip))
                Spacer(minLength: 0)
                if editor.isDirty {
                    ProcessSmallButton(title: "Revert", hint: "Back to the comment as it was saved", isOn: true) { [weak model] in model?.revertText() }
                }
            }
            .frame(height: sz(20))
        }
        .padding(.horizontal, sz(8)).padding(.vertical, sz(5))
    }

    private static func only(_ count: Int) -> String {
        count == 0 ? "Only without arguments" : "Only with \(count.formatted()) \(count == 1 ? "argument" : "arguments")"
    }
    private static func colour(_ stored: String?) -> String {
        stored.map { ProcessHighlight(rawValue: $0)?.title ?? ProcessText.shown($0) } ?? "None"
    }

    /// Plain texts: nothing of them can be selected, and no tooltip has them. A sign without a picture is written out.
    private func shown(_ arguments: [String]) -> some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(arguments.indices, id: \.self) { place in
                    Text(verbatim: ProcessGeneralContent.line(arguments[place])).font(.system(size: sz(11), design: .monospaced)).foregroundStyle(Neon.textPrimary)
                        .textSelection(.disabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, sz(5)).padding(.vertical, sz(3))
        }
        .frame(height: sz(ProcessNotePanelHeight.arguments - 4))
        .overlay(Rectangle().strokeBorder(Neon.stroke, lineWidth: 1))
    }
}

/// None and the six colours as round marks. One stop for Tab; the arrow keys go from mark to mark, Space and Return press.
struct ProcessNoteColours: NSViewRepresentable {
    let stored: String?
    let generation: Int
    let keys: ProcessNoteKeys
    /// Tab, when the window knows of nothing after the marks.
    let onOn: () -> Void
    let onPick: (ProcessHighlight?) -> Void

    func makeNSView(context: Context) -> ProcessNoteColourView {
        let view = ProcessNoteColourView()
        keys.marks = view
        view.onBack = { [weak keys] in keys?.go(to: keys?.field) ?? false }
        view.onOn = onOn
        return view
    }
    func updateNSView(_ view: ProcessNoteColourView, context: Context) {
        view.onPick = onPick
        view.show(stored, generation: generation)
    }
    func sizeThatFits(_ size: ProposedViewSize, nsView view: ProcessNoteColourView, context: Context) -> CGSize? { view.intrinsicContentSize }
}

final class ProcessNoteColourView: NSView, NSViewToolTipOwner {
    static let all: [ProcessHighlight?] = [nil] + ProcessHighlight.allCases.map(Optional.some)
    static func title(_ color: ProcessHighlight?) -> String { color?.title ?? "None" }

    var onPick: (ProcessHighlight?) -> Void = { _ in }, onOn: () -> Void = {}, onBack: () -> Bool = { false }
    /// The mark that the keys are at.
    private(set) var place = 0
    private var stored: String?, generation: Int?, fills: [NSColor?] = [], ink = NSColor.labelColor, line = NSColor.secondaryLabelColor
    private var pressed: Int?
    private lazy var marks = Self.all.indices.map { Mark(self, $0) }

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("Highlight")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// nil: a colour that only a newer version has.
    private var chosen: Int? { stored == nil ? 0 : Self.all.firstIndex { $0 != nil && $0?.rawValue == stored } }

    func show(_ stored: String?, generation: Int) {
        guard stored != self.stored || generation != self.generation else { return }
        if generation != self.generation {
            let paints = ProcessRowPaint.all()
            fills = Self.all.map { one in one.flatMap { paints[$0.kind]?.fill } }
            (ink, line) = (NSColor(Neon.textPrimary), NSColor(Neon.textSecondary))
            invalidateIntrinsicContentSize()
        }
        (self.stored, self.generation) = (stored, generation)
        if let chosen { place = chosen }
        tell()
        removeAllToolTips()
        for n in Self.all.indices { addToolTip(box(n), owner: self, userData: nil) }
        needsDisplay = true
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        Self.all.indices.first { box($0).contains(point) }.map { Self.title(Self.all[$0]) } ?? ""
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: sz(18) * CGFloat(Self.all.count), height: sz(18)) }
    func box(_ n: Int) -> NSRect { NSRect(x: sz(18) * CGFloat(n), y: 0, width: sz(18), height: sz(18)) }

    override func draw(_ dirty: NSRect) {
        for (n, fill) in fills.enumerated() {
            let ring = NSBezierPath(ovalIn: box(n).insetBy(dx: sz(4), dy: sz(4)))
            fill?.setFill()
            if fill != nil { ring.fill() }
            line.setStroke()
            ring.stroke()
            if fill == nil {            // None: struck through
                let a = box(n).insetBy(dx: sz(5.5), dy: sz(5.5)), stroke = NSBezierPath()
                stroke.move(to: NSPoint(x: a.minX, y: a.maxY))
                stroke.line(to: NSPoint(x: a.maxX, y: a.minY))
                stroke.stroke()
            }
            if n == chosen {
                let around = NSBezierPath(ovalIn: box(n).insetBy(dx: sz(1.5), dy: sz(1.5)))
                around.lineWidth = sz(1.5)
                ink.setStroke()
                around.stroke()
            }
            if n == place, window?.firstResponder === self {
                let keys = NSBezierPath(roundedRect: box(n).insetBy(dx: 1, dy: 1), xRadius: sz(3), yRadius: sz(3))
                keys.lineWidth = 2
                NSColor.keyboardFocusIndicatorColor.setStroke()
                keys.stroke()
            }
        }
    }

    func press(_ n: Int) {
        guard Self.all.indices.contains(n) else { return }
        place = n
        needsDisplay = true
        onPick(Self.all[n])
    }

    // MARK: the mouse: a press counts when it ends on its mark. The comment keeps the keys.

    private func mark(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        return Self.all.indices.first { box($0).contains(point) }
    }
    override func mouseDown(with event: NSEvent) { pressed = mark(at: event) }
    override func mouseUp(with event: NSEvent) {
        if let pressed, mark(at: event) == pressed { press(pressed) }
        pressed = nil
    }

    // MARK: the keys

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { !isHiddenOrHasHiddenAncestor }
    override var needsPanelToBecomeKey: Bool { true }
    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }
    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 123 where held.isEmpty, 126 where held.isEmpty: go(-1)
        case 124 where held.isEmpty, 125 where held.isEmpty: go(1)
        case 36 where held.isEmpty, 49 where held.isEmpty, 76 where held.isEmpty: if !event.isARepeat { press(place) }
        case 48 where held.isEmpty:
            window?.selectNextKeyView(self)
            if window?.firstResponder === self { onOn() }
        case 48 where held == .shift: if !onBack() { window?.selectPreviousKeyView(self) }
        default: super.keyDown(with: event)
        }
    }

    private func go(_ steps: Int) {
        let next = place + steps
        guard Self.all.indices.contains(next) else { return }
        place = next
        needsDisplay = true
        NSAccessibility.post(element: marks[next], notification: .focusedUIElementChanged)
    }

    // MARK: VoiceOver

    override func accessibilityChildren() -> [Any]? { marks }

    private func tell() {
        for (n, mark) in marks.enumerated() {
            mark.setAccessibilityValue(NSNumber(value: n == chosen))
            mark.setAccessibilityFrameInParentSpace(box(n))
        }
    }

    private final class Mark: NSAccessibilityElement {
        private let press: @MainActor @Sendable () -> Void
        @MainActor init(_ view: ProcessNoteColourView, _ n: Int) {
            press = { [weak view] in view?.press(n) }
            super.init()
            setAccessibilityElement(true)
            setAccessibilityEnabled(true)
            setAccessibilityRole(.radioButton)
            setAccessibilityLabel(ProcessNoteColourView.title(ProcessNoteColourView.all[n]))
            setAccessibilityParent(view)
        }
        override func accessibilityPerformPress() -> Bool {
            let press = press
            MainActor.assumeIsolated { press() }
            return true
        }
    }
}
