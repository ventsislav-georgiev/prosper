import AppKit
import StatsCore
import SwiftUI

/// #3372: the picker: the search over the list, and under it "Start a Program…" and Open.
struct ProcessLabPickerView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var picker: ProcessLabPicker
    static let startTitle = "Start a Program\u{2026}", onlyMineTitle = "Only my programs"
    /// #3511
    static let offerTitle = "Offer It When It Starts", offerHint = "While the window of Process Lab can be seen and no program is open in it, it asks whether to open this one. It never opens it by itself."
    static let offerHintNoDock = offerHint + " This program has no Dock icon: it is found only while this list is open."
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 620 * scale, height: 480 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 420 * scale, height: 260 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                field
                Toggle(isOn: Binding(get: { picker.isOnlyMine }, set: { picker.show(onlyMine: $0) })) {
                    Text(Self.onlyMineTitle).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                }
                .toggleStyle(.checkbox).help("Leaves out macOS\u{2019}s own services and the programs of other people, which cannot be opened")
            }
            .padding(.horizontal, sz(8)).padding(.vertical, sz(5))
            Host(picker: picker, generation: liveTheme.generation)
                .overlay { if let instead { Text(instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false) } }
                .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
            if let why = picker.watchProblem { line(why) }
            if let why = picker.startProblem { line(why) }
            HStack(spacing: sz(8)) {
                ProcessButton(title: Self.startTitle, isOn: !picker.isStarting) { [weak picker] in Task { await picker?.start() } }
                    .help("Choose a program, start it and select it here")
                Text(status).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).help(status)
                Spacer(minLength: 0)
                ProcessButton(title: "Open", isOn: picker.whyNot == nil) { [weak picker] in picker?.open() }
                    .help(picker.whyNot ?? "Open this program in Process Lab (Return)")
                    .accessibilityLabel("Open").accessibilityHint(picker.whyNot ?? "Opens this program in Process Lab")
            }
            .padding(.horizontal, sz(8)).padding(.vertical, sz(6))
            .background(Neon.card)
            .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
        .background(SettingsBackground())
    }

    private var field: some View {
        HStack(spacing: sz(5)) {
            Image(systemName: "magnifyingglass").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).accessibilityHidden(true)
            ScaledTextField(placeholder: "Search name, path or pid", text: Binding(get: { picker.search }, set: { picker.search = $0 }),
                            onSubmit: { [weak picker] in picker?.submit() }, fontSize: 12, plain: true, ground: Neon.cardHi,
                            onCancel: { [weak picker] in picker?.escape() }, onDown: { [weak picker] in picker?.focusTable?() },
                            onMake: { [weak picker] field in
                                field.setAccessibilityLabel("Search programs")
                                picker?.focusField = { [weak field] in field.map { _ = $0.window?.makeFirstResponder($0) } }
                            })
                .frame(maxWidth: .infinity)
                .help("Finds a part of the name, the bundle id or the path, or the beginning of a pid (\u{2318}F). Escape empties it.")
            if !picker.search.isEmpty {
                Button { picker.search = "" } label: { Image(systemName: "xmark.circle.fill").font(Neon.font(11)) }
                    .buttonStyle(.plain).foregroundStyle(Neon.textSecondary)
                    .help("Clear Search (Escape)").accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, sz(6)).frame(height: sz(21))
        .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
        .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
    }

    private var instead: String? {
        switch picker.state {
        case .reading: "Reading\u{2026}"
        case .failed: "The list of programs could not be read."
        case .there where picker.rows.isEmpty && !picker.search.isEmpty:
            "No program fits this search." + (picker.isOnlyMine ? " Only your own programs are looked at." : "") + " Escape empties it."
        case .there: nil
        }
    }
    private var status: String {
        guard picker.state == .there else { return "" }
        let all = picker.count == 1 ? "1 program" : "\(picker.count.formatted()) programs"
        return picker.search.isEmpty ? all : "\(picker.rows.count.formatted()) of \(all)"
    }

    private func line(_ text: String) -> some View {
        HStack(spacing: sz(5)) {
            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
            Text(verbatim: text).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(text)
            Spacer(minLength: 0)
        }
        .font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
        .padding(.horizontal, sz(8)).padding(.vertical, sz(4)).background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }

    private struct Host: NSViewRepresentable {
        @ObservedObject var picker: ProcessLabPicker
        let generation: Int
        func makeCoordinator() -> ProcessLabTable { ProcessLabTable(picker) }
        func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }
        func updateNSView(_ view: NSScrollView, context: Context) {
            context.coordinator.look(at: generation)
            context.coordinator.update()
        }
    }
}

/// The list itself, out of the parts of Process Inspector's tables. A row is two of their rows high.
@MainActor
final class ProcessLabTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = ProcessScrollView(), table = PlainListTable()
    private let picker: ProcessLabPicker
    private let column = NSTableColumn(identifier: .init("program"))
    private var shown: [ProcessLabRow] = [], look = ProcessTableLook(generation: -1)
    /// The table is changed by code, not by the person.
    private var isArranging = false

    init(_ picker: ProcessLabPicker) {
        self.picker = picker
        super.init()
        table.headerView = nil
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.setAccessibilityLabel("Programs")
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.onCopy = { [weak picker] in picker?.copy() }
        table.onFind = { [weak picker] in picker?.focusField?() }
        table.onOpen = { [weak picker] _ in picker?.open(); return true }
        table.onEscape = { [weak picker] in picker?.escape(); return true }
        table.onMenu = { [weak self] row, _ in self?.menu(row: row) }
        picker.focusTable = { [weak self] in self?.takeKeys() }
        picker.icons.onCome = { [weak self] in self?.fill() }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(widen), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        applyLook()
    }

    @objc private func widen() {
        let width = scroll.contentView.bounds.width
        if width > 0, column.width != width { column.width = width }
    }

    /// From the search field; with nothing selected the first row.
    private func takeKeys() {
        guard !shown.isEmpty else { return }
        table.window?.makeFirstResponder(table)
        if table.selectedRow < 0 { table.selectRowIndexes([0], byExtendingSelection: false) }
        table.scrollRowToVisible(table.selectedRow)
    }

    func update() {
        isArranging = true
        defer { isArranging = false }
        if shown != picker.rows {
            // What is on screen stays under the eye when rows come and go above it.
            let place = table.listPlace { shown.indices.contains($0) ? shown[$0].id : nil }, count = shown.count
            shown = picker.rows
            if shown.count == count { fill() } else { table.reloadData() }
            if let place { table.scroll(to: place, rows: Dictionary(shown.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })) }
        }
        let chosen = IndexSet(shown.indices.filter { shown[$0].id == picker.selected }.prefix(1))
        if chosen != table.selectedRowIndexes { table.selectRowIndexes(chosen, byExtendingSelection: false) }
        if let sought = picker.sought, let row = shown.firstIndex(where: { $0.id == sought }) {
            picker.sought = nil
            table.scrollRowToVisible(row)
        }
    }

    private func fill() {
        table.enumerateAvailableRowViews { view, place in
            guard shown.indices.contains(place) else { return }
            (view.view(atColumn: 0) as? ProcessLabCell)?.show(shown[place], look, picker.icons.image(for: shown[place].found.seen.path))
            (view as? ProcessRowView)?.show(shown[place].spoken, look)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard shown.indices.contains(row) else { return nil }
        let cell = table.makeView(withIdentifier: ProcessLabCell.name, owner: nil) as? ProcessLabCell ?? ProcessLabCell()
        cell.show(shown[row], look, picker.icons.image(for: shown[row].found.seen.path))
        return cell
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = ProcessRowView()
        if shown.indices.contains(row) { view.show(shown[row].spoken, look) }
        return view
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isArranging else { return }
        picker.select(shown.indices.contains(table.selectedRow) ? shown[table.selectedRow].id : nil)
    }

    @objc private func openClicked() { if shown.indices.contains(table.clickedRow) { picker.open(shown[table.clickedRow].id) } }

    func menu(row: Int) -> NSMenu? {
        guard shown.indices.contains(row) else { return nil }
        table.selectRowIndexes([row], byExtendingSelection: false)
        let menu = NSMenu(), one = shown[row]
        menu.autoenablesItems = false
        let open = ProcessMenuItem(title: "Open") { [weak picker] in picker?.open(one.id) }
        open.isEnabled = one.refusal == nil
        open.toolTip = one.refusal?.words
        menu.items = [open]
        if let isOn = picker.isOffered(one) {
            let offer = ProcessMenuItem(title: ProcessLabPickerView.offerTitle) { [weak picker] in picker?.offer(one, !isOn) }
            offer.state = isOn ? .on : .off
            offer.toolTip = one.isApp ? ProcessLabPickerView.offerHint : ProcessLabPickerView.offerHintNoDock
            menu.addItem(offer)
        }
        menu.items += [.separator(), ProcessMenuItem(title: "Copy") { [weak picker] in picker?.copy() }]
        return menu
    }

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessTableLook(generation: generation)
        applyLook()
        fill()
    }
    private func applyLook() {
        picker.icons.use(points: ProcessLabCell.side)
        table.rowHeight = 2 * look.rowHeight
        table.backgroundColor = look.background
        scroll.backgroundColor = look.background
    }
}

/// The icon, the name with its marks, and the grey line under it.
final class ProcessLabCell: NSView {
    static let name = NSUserInterfaceItemIdentifier("process-lab.program")
    static var side: CGFloat { sz(24) }
    let title = NSTextField(labelWithString: ""), line = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private(set) var marks: [ProcessLabMark] = []
    private var row: ProcessLabRow?, look: ProcessTableLook?

    init() {
        super.init(frame: .zero)
        identifier = Self.name
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)         // the row says it
        title.lineBreakMode = .byTruncatingTail
        line.lineBreakMode = .byTruncatingMiddle    // of a path the file's name counts
        for part in [icon, title, line] { addSubview(part) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ new: ProcessLabRow, _ look: ProcessTableLook, _ image: NSImage) {
        if icon.image !== image { icon.image = image }
        let isRestyled = self.look?.generation != look.generation
        guard new != row || isRestyled else { return }
        if isRestyled {
            (title.font, title.textColor) = (look.font, look.text)
            (line.font, line.textColor) = (.monospacedDigitSystemFont(ofSize: sz(11), weight: .regular), look.dim)
            icon.contentTintColor = look.dim        // the general picture; an app keeps its colours
        }
        if isRestyled || new.marks != row?.marks {
            for mark in marks { mark.removeFromSuperview() }
            marks = new.marks.map { ProcessLabMark($0, look, hint: $0 == "New" ? "Started while this list is open" : ProcessLabRow.intelHint) }
            for mark in marks { addSubview(mark) }
        }
        (row, self.look, needsLayout) = (new, look, true)
        (title.stringValue, line.stringValue) = (new.name, new.line)
        for part in [title, line] { part.toolTip = new.hint }
        line.setAccessibilityHelp(new.refusal?.words)
    }

    override func layout() {
        super.layout()
        let gap = sz(6), half = (bounds.height / 2).rounded(), side = Self.side, left = 2 * gap + side
        icon.frame = NSRect(x: gap, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
        // The marks stand after the name and never go for it.
        let taken = marks.reduce(0) { $0 + $1.wanted.width + gap }
        let width = min(title.intrinsicContentSize.width.rounded(.up) + 1, max(bounds.width - left - gap - taken, 0)), top = title.intrinsicContentSize.height
        title.frame = NSRect(x: left, y: half + ((half - top) / 2).rounded() - sz(1), width: width, height: top)
        var x = left + width + gap
        for mark in marks {
            mark.frame = NSRect(x: x, y: half + ((half - mark.wanted.height) / 2).rounded() - sz(1), width: mark.wanted.width, height: mark.wanted.height)
            x += mark.wanted.width + gap
        }
        let low = line.intrinsicContentSize.height
        line.frame = NSRect(x: left, y: ((half - low) / 2).rounded() + sz(1), width: max(bounds.width - left - gap, 0), height: low)
    }
}

/// A word in a thin frame, as the modes of the search field have one.
final class ProcessLabMark: NSView {
    let word: String, wanted: NSSize
    private let text: NSAttributedString, size: NSSize, edge: NSColor

    init(_ word: String, _ look: ProcessTableLook, hint: String) {
        self.word = word
        text = NSAttributedString(string: word, attributes: [.font: NSFont.systemFont(ofSize: sz(10), weight: .semibold), .foregroundColor: look.text])
        let size = text.size()
        self.size = size
        wanted = NSSize(width: size.width.rounded(.up) + 1 + 2 * sz(4), height: size.height.rounded(.up) + sz(1))
        edge = look.line
        super.init(frame: .zero)
        toolTip = hint
        setAccessibilityElement(false)              // the row says it
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        edge.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: sz(4), yRadius: sz(4)).stroke()
        text.draw(at: NSPoint(x: ((bounds.width - size.width) / 2), y: ((bounds.height - size.height) / 2)))
    }
}
