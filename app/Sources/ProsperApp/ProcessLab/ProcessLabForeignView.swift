import AppKit
import ProcessMemoryCore
import SwiftUI

// #3455: the sheet for a list of another program: its rows, its texts and the summary.

struct ProcessLabForeignView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let saved: ProcessLabSaved
    @ObservedObject var foreign: ProcessLabForeign

    var body: some View {
        ProcessLabSavedSheet.title("\u{201C}\(foreign.name)\u{201D} is a list of another program")
        Text("Rows, names and notes come. Scripts are never run, and keys do nothing here.")
            .font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
            .background(ProcessLabForeignRoom(scale: ThemeRuntime.scale))
        Picker("Shown part of the list", selection: $foreign.part) {
            ForEach(foreign.parts, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityLabel("Shown part of the list")
        Group {
            switch foreign.part {
            case .rows: ProcessLabForeignRowsView(foreign: foreign, generation: liveTheme.generation, onTake: take, onCancel: cancel)
            case .texts: ProcessLabForeignTextsView(foreign: foreign, generation: liveTheme.generation, onTake: take, onCancel: cancel)
            case .summary: summary
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        if foreign.isPart, foreign.ticks.count > 0 { line(foreign.staysWords) }
        if foreign.canKeepScripts {
            Toggle(isOn: $foreign.keepsScripts) {
                Text("Keep the scripts as text in the notes").font(Neon.font(12)).foregroundStyle(Neon.textPrimary)
            }
            .toggleStyle(.checkbox).disabled(foreign.isTaking)
            if foreign.left > 0 { ProcessLabWrong(text: foreign.leftWords) }
        }
        if let problem = foreign.problem { ProcessLabWrong(text: problem + " Choose fewer rows, or cancel.") }
        HStack(spacing: sz(8)) {
            Spacer()
            ProcessButton(title: "Cancel", action: cancel).keyboardShortcut(.cancelAction).help("Changes nothing (Escape)")
            ProcessButton(title: "Take", isOn: foreign.canTake, action: take).keyboardShortcut(.defaultAction).help("Takes the chosen rows (Return)")
        }
    }

    private func take() { saved.take(foreign) }
    private func cancel() { saved.closeSheet() }

    private func line(_ text: String) -> some View {
        Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
    }

    private var summary: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: sz(3)) {
                ForEach(Array(foreign.lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(sz(8))
        }
        .background(Neon.card)
    }
}

/// Lets the person change the size of the sheet, within the screen.
struct ProcessLabForeignRoom: NSViewRepresentable {
    let scale: CGFloat

    nonisolated static func usual(scale: CGFloat) -> NSSize { NSSize(width: 760 * scale, height: 500 * scale) }
    /// - Parameter room: what the screen has below the top of the sheet.
    nonisolated static func sizes(room: NSSize, scale: CGFloat) -> (least: NSSize, most: NSSize) {
        let least = NSSize(width: min(580 * scale, room.width), height: min(380 * scale, room.height))
        return (least, NSSize(width: max(room.width, least.width), height: max(room.height, least.height)))
    }

    @MainActor final class Finder: NSView {
        var scale: CGFloat = 1 { didSet { if scale != oldValue { later() } } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(fit), name: NSWindow.willStartLiveResizeNotification, object: window)
            later()
        }

        /// The window of the lab sets the style of the sheet only after its content is there.
        private func later() { DispatchQueue.main.async { [weak self] in self?.fit() } }

        @objc func fit() {
            guard let window else { return }
            if !window.styleMask.contains(.resizable) { window.styleMask.insert(.resizable) }
            guard let screen = (window.sheetParent ?? window).screen?.visibleFrame else { return }
            let top = min(window.sheetParent?.frame.maxY ?? screen.maxY, screen.maxY), edge = window.frame.height - window.contentLayoutRect.height
            // A parent far down leaves little: macOS moves a sheet up then.
            let room = NSSize(width: screen.width - 20, height: max(top - screen.minY, screen.height / 2) - edge - 20)
            let (least, most) = ProcessLabForeignRoom.sizes(room: room, scale: scale), now = window.contentLayoutRect.size
            (window.contentMinSize, window.contentMaxSize) = (least, most)
            let size = NSSize(width: min(max(now.width, least.width), most.width), height: min(max(now.height, least.height), most.height))
            if size != now { window.setContentSize(size) }
        }
    }
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) { view.scale = scale }
}

// MARK: - Rows

struct ProcessLabForeignRowsView: NSViewRepresentable {
    let foreign: ProcessLabForeign, generation: Int, onTake: () -> Void, onCancel: () -> Void

    func makeNSView(context: Context) -> ProcessLabForeignRowsPane {
        let pane = ProcessLabForeignRowsPane(foreign)
        (pane.table.onReturn, pane.table.onEscape) = (onTake, onCancel)
        DispatchQueue.main.async { [weak pane] in pane.map { _ = $0.window?.makeFirstResponder($0.table) } }
        return pane
    }
    func updateNSView(_ pane: ProcessLabForeignRowsPane, context: Context) { pane.look(at: generation) }
}

/// Arrows move and, to the left and right, close and open; Space ticks, Return takes and Escape cancels.
final class ProcessLabForeignTable: NSTableView {
    var onSpace: (() -> Void)?, onAll: (() -> Void)?, onReturn: (() -> Void)?, onEscape: (() -> Void)?, onFind: (() -> Void)?
    var onSide: ((_ opens: Bool) -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? { nil }
    /// Command-A of the menu bar comes here too.
    override func selectAll(_ sender: Any?) { onAll?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ProcessNSTableView.isCommand("f", event), let onFind {
            onFind()
            return true
        }
        if window?.firstResponder === self, ProcessNSTableView.isCommand("a", event), let onAll {
            if !event.isARepeat { onAll() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return super.keyDown(with: event) }
        let run: (() -> Void)?
        switch event.keyCode {
        case 49: run = onSpace
        case 36, 76: run = onReturn
        case 53: run = onEscape
        case 123, 124:
            guard let onSide else { return super.keyDown(with: event) }
            run = { onSide(event.keyCode == 124) }
        default: return super.keyDown(with: event)
        }
        if !event.isARepeat { run?() }
    }
}

final class ProcessLabForeignRowsPane: NSView, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    enum Column: String, CaseIterable {
        case name = "Name", kind = "Type", address = "Address", why = "Why No Value"
        var width: (least: CGFloat, usual: CGFloat) {
            switch self {
            case .name: (170, 250)
            case .kind: (110, 140)
            case .address: (100, 125)
            case .why: (120, 195)
            }
        }
    }

    let foreign: ProcessLabForeign
    let field = NSSearchField(), all = NSButton(title: "All", target: nil, action: nil), none = NSButton(title: "None", target: nil, action: nil)
    let count = NSTextField(labelWithString: ""), scroll = NSScrollView(), table = ProcessLabForeignTable()
    private var look = ProcessTableLook(generation: -1), isArranging = false
    /// How many cells were made, for the row that only those in sight are.
    private(set) var made = 0

    override var isFlipped: Bool { true }

    init(_ foreign: ProcessLabForeign) {
        self.foreign = foreign
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        clipsToBounds = true        // macOS asks to draw more than the bounds, and that would lie over the heading
        field.placeholderString = "Find by name"
        field.setAccessibilityLabel("Find rows by name")
        field.stringValue = foreign.finding
        field.delegate = self
        field.focusRingType = .none
        for (button, action, hint) in [(all, #selector(tickAll), "Chooses all rows of the list, also those that are not shown (Command-A)"),
                                       (none, #selector(tickNone), "Chooses no row of the list")] {
            (button.target, button.action, button.toolTip, button.bezelStyle) = (self, action, hint, .rounded)
            button.setAccessibilityLabel(button === all ? "Choose all rows" : "Choose no row")
        }
        for column in Column.allCases {
            let c = NSTableColumn(identifier: .init(column.rawValue))
            c.headerCell = ProcessHeaderCell(textCell: column.rawValue)
            (c.minWidth, c.width) = (sz(column.width.least), sz(column.width.usual))
            table.addTableColumn(c)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.cornerView = nil
        table.setAccessibilityLabel("Rows of the list")
        (table.dataSource, table.delegate) = (self, self)
        table.onSpace = { [weak self] in self.map { pane in pane.foreign.selected.map(pane.foreign.turn) } }
        table.onAll = { [weak foreign] in foreign?.turnAll(true) }
        table.onFind = { [weak self] in self.map { _ = $0.window?.makeFirstResponder($0.field) } }
        table.onSide = { [weak foreign] opens in foreign?.selected.map { foreign?.setOpen($0, opens) } }
        scroll.documentView = table
        (scroll.hasVerticalScroller, scroll.hasHorizontalScroller, scroll.autohidesScrollers) = (true, true, true)
        for view in [field, all, none, count, scroll] { addSubview(view) }
        foreign.onRows = { [weak self] in self?.reload() }
        foreign.onTicks = { [weak self] in self?.fill() }
        applyLook()
        if foreign.selected == nil { foreign.selected = foreign.shown.first }
        reload()
        if let at = foreign.selected.flatMap(place) { table.scrollRowToVisible(at) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessTableLook(generation: generation)
        applyLook()
        reload()
    }

    private func applyLook() {
        for control in [field, all, none, count] as [NSControl] { control.font = .systemFont(ofSize: sz(12)) }
        count.textColor = look.text
        table.rowHeight = look.rowHeight
        (table.backgroundColor, scroll.backgroundColor) = (look.background, look.background)
        table.headerView?.frame.size.height = look.headerHeight
        for (c, column) in zip(table.tableColumns, Column.allCases) {
            c.minWidth = sz(column.width.least)
            c.width = max(c.width, c.minWidth)
        }
        scroll.tile()
        needsLayout = true
        needsDisplay = true
    }

    @objc private func tickAll() { foreign.turnAll(true) }
    @objc private func tickNone() { foreign.turnAll(false) }

    override func layout() {
        super.layout()
        let gap = sz(6), high = max(sz(24), 22)
        var right = bounds.width - gap
        for button in [none, all] {
            let wide = ceil(button.intrinsicContentSize.width) + 1
            button.frame = NSRect(x: right - wide, y: gap, width: wide, height: high)
            right = button.frame.minX - gap
        }
        let text = ceil(count.intrinsicContentSize.width) + 2, tall = ceil(count.intrinsicContentSize.height)
        count.frame = NSRect(x: right - text, y: gap + ((high - tall) / 2).rounded(), width: text, height: tall)
        right = count.frame.minX - gap
        field.frame = NSRect(x: gap, y: gap, width: max(min(right - gap, sz(260)), 0), height: high)
        let top = gap + high + gap
        scroll.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 0))
    }

    override func draw(_ dirtyRect: NSRect) {
        look.background.setFill()
        dirtyRect.fill()
    }

    func controlTextDidChange(_ notification: Notification) { foreign.find(field.stringValue) }
    /// Down and Return go into the table: a Return for a text that is being looked for takes nothing.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(moveDown(_:)), #selector(insertNewline(_:)): window?.makeFirstResponder(table)
        case #selector(cancelOperation(_:)) where field.stringValue.isEmpty: table.onEscape?()
        default: return false
        }
        return true
    }

    // MARK: rows

    /// Where a row stands now; `shown` goes up.
    private func place(_ row: Int) -> Int? {
        var low = 0, high = foreign.shown.count
        while low < high {
            let middle = (low + high) / 2
            if foreign.shown[middle] < row { low = middle + 1 } else { high = middle }
        }
        return low < foreign.shown.count && foreign.shown[low] == row ? low : nil
    }
    private func row(_ at: Int) -> Int? { foreign.shown.indices.contains(at) ? foreign.shown[at] : nil }

    private func reload() {
        isArranging = true
        table.reloadData()
        if let at = foreign.selected.flatMap(place) { table.selectRowIndexes([at], byExtendingSelection: false) } else { table.deselectAll(nil) }
        isArranging = false
        say()
    }

    private func say() {
        count.stringValue = ProcessLabForeignWords.chosen(foreign.ticks.count, of: foreign.rows.count, foreign.locale)
        needsLayout = true
    }

    /// Only those in sight.
    private func fill() {
        table.enumerateAvailableRowViews { view, at in
            guard let row = self.row(at) else { return }
            self.fill(view as? ProcessRowView, row)
            if view.numberOfColumns > 0 { (view.view(atColumn: 0) as? ProcessLabForeignNameCell)?.show(self.foreign, row, self.look) }
        }
        say()
    }

    private func fill(_ view: ProcessRowView?, _ row: Int) {
        guard let view else { return }
        let depth = foreign.rows.list.rows[row].depth
        view.show("\(foreign.rows.name(row)), \(ProcessLabForeignWords.state(foreign.state(row))), level \(depth + 1)", look)
        view.setAccessibilityDisclosureLevel(depth)
        view.setAccessibilityDisclosed(foreign.rows.hasInside(row) && foreign.isOpen(row))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { foreign.shown.count }

    func tableView(_ tableView: NSTableView, rowViewForRow at: Int) -> NSTableRowView? {
        let view = ProcessRowView()
        if let row = row(at) { fill(view, row) }
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row at: Int) -> NSView? {
        guard let row = row(at), let column = tableColumn.flatMap({ Column(rawValue: $0.identifier.rawValue) }) else { return nil }
        made += 1
        if column == .name {
            let cell = ProcessLabForeignNameCell()
            cell.onTick = { [weak foreign] in foreign?.turn(row) }
            cell.onOpen = { [weak foreign] in foreign.map { $0.setOpen(row, !$0.isOpen(row)) } }
            cell.show(foreign, row, look)
            return cell
        }
        let cell = KeptCell()
        _ = cell.show(content(row, column), nil, look, choiceObstacle: nil)
        return cell
    }

    func content(_ row: Int, _ column: Column) -> KeptCellContent {
        let one = foreign.rows.list.rows[row]
        switch column {
        case .name: return KeptCellContent(text: foreign.rows.name(row), hint: foreign.rows.name(row))
        case .kind:
            let text = ProcessLabForeignWords.kind(one, foreign.rows.lines[row].content.data?.kind, locale: foreign.locale)
            return KeptCellContent(text: text, hint: text)
        case .address:
            let address = ProcessLabForeignWords.address(one)
            return KeptCellContent(text: address.text, hint: address.hint)
        case .why:
            let text = ProcessLabForeignWords.why(one)
            return KeptCellContent(text: text, hint: text)
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !isArranging { foreign.selected = row(table.selectedRow) }
    }
}

/// The tick, what opens and closes, and the name, set in by the depth.
final class ProcessLabForeignNameCell: NSView {
    let branch = NSButton(title: "", target: nil, action: nil), tick = NSButton(checkboxWithTitle: "", target: nil, action: nil), label = NSTextField(labelWithString: "")
    var onTick: (() -> Void)?, onOpen: (() -> Void)?
    private var depth = 0

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        branch.isBordered = false
        (branch.target, branch.action) = (self, #selector(open))
        tick.allowsMixedState = true
        tick.controlSize = .small
        (tick.target, tick.action) = (self, #selector(ticked))
        for button in [branch, tick] { button.refusesFirstResponder = true }
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        for view in [branch, tick, label] { addSubview(view) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ foreign: ProcessLabForeign, _ row: Int, _ look: ProcessTableLook) {
        let name = foreign.rows.name(row), hasInside = foreign.rows.hasInside(row), isOpen = foreign.isOpen(row), state = foreign.state(row)
        depth = foreign.rows.list.rows[row].depth
        (label.stringValue, label.font, label.textColor, toolTip) = (name, look.digits, look.text, name)
        (branch.isHidden, branch.title, branch.font, branch.contentTintColor) = (!hasInside, isOpen ? "\u{25BE}" : "\u{25B8}", look.font, look.text)
        branch.setAccessibilityLabel((isOpen ? "Close " : "Open ") + name)
        tick.state = switch state {
        case .none: .off
        case .part: .mixed
        case .all: .on
        }
        tick.setAccessibilityLabel("\(name), \(ProcessLabForeignWords.state(state))")
        needsLayout = true
    }

    @objc private func open() { onOpen?() }
    /// The button turns itself before it says so; the list knows better.
    @objc private func ticked() { onTick?() }

    override func layout() {
        super.layout()
        // Deep rows keep room for their name.
        let left = sz(2) + min(CGFloat(depth) * sz(14), bounds.width / 2), side = sz(16)
        branch.frame = NSRect(x: left, y: 0, width: side, height: bounds.height)
        tick.frame = NSRect(x: branch.frame.maxX, y: 0, width: sz(18), height: bounds.height)
        let high = min(ceil(label.intrinsicContentSize.height), bounds.height), x = tick.frame.maxX + sz(2)
        label.frame = NSRect(x: x, y: ((bounds.height - high) / 2).rounded(), width: max(bounds.width - x - sz(4), 0), height: high)
    }
}

// MARK: - Texts

struct ProcessLabForeignTextsView: NSViewRepresentable {
    let foreign: ProcessLabForeign, generation: Int, onTake: () -> Void, onCancel: () -> Void

    func makeNSView(context: Context) -> ProcessLabForeignTextsPane {
        let pane = ProcessLabForeignTextsPane(foreign)
        (pane.table.onReturn, pane.table.onEscape) = (onTake, onCancel)
        return pane
    }
    func updateNSView(_ pane: ProcessLabForeignTextsPane, context: Context) { pane.look(at: generation) }
}

/// A stranger's text. It can be read, selected and copied; macOS is not asked about it, not even by a menu.
final class ProcessLabForeignTextView: NSTextView {
    static func make() -> ProcessLabForeignTextView {
        // Only what is in sight is laid out, which needs lines that do not wrap.
        let storage = NSTextStorage(), manager = NSLayoutManager(), endless = CGFloat.greatestFiniteMagnitude
        let container = NSTextContainer(size: NSSize(width: endless, height: endless))
        manager.allowsNonContiguousLayout = true
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let view = ProcessLabForeignTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100), textContainer: container)
        container.widthTracksTextView = false
        (view.isHorizontallyResizable, view.isVerticallyResizable) = (true, true)
        view.maxSize = NSSize(width: endless, height: endless)
        ProcessLabNotesText.plain(view)
        (view.isEditable, view.isSelectable, view.allowsUndo) = (false, true, false)
        view.isContinuousSpellCheckingEnabled = false
        view.writingToolsBehavior = .none
        view.setAccessibilityLabel("Text, only to look at")
        return view
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.allowsContextMenuPlugIns = false
        for (title, action) in [("Copy", #selector(copy(_:))), ("Select All", #selector(selectAll(_:)))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        return menu
    }
    /// The menu bar too, with what macOS adds to it: sharing, speech, translation, Writing Tools.
    private static func isOffered(_ action: Selector?) -> Bool { action == #selector(copy(_:)) || action == #selector(selectAll(_:)) }
    override func validateMenuItem(_ item: NSMenuItem) -> Bool { Self.isOffered(item.action) && super.validateMenuItem(item) }
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool { Self.isOffered(item.action) && super.validateUserInterfaceItem(item) }
    override func quickLook(with event: NSEvent) {}
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? { nil }
}

final class ProcessLabForeignTextsPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let foreign: ProcessLabForeign, table = ProcessLabForeignTable(), text = ProcessLabForeignTextView.make()
    private let list = NSScrollView(), scroll = NSScrollView()
    private var look = ProcessTableLook(generation: -1)

    override var isFlipped: Bool { true }

    init(_ foreign: ProcessLabForeign) {
        self.foreign = foreign
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        table.addTableColumn(NSTableColumn(identifier: .init("text")))
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.setAccessibilityLabel("Notes, scripts and keys")
        (table.dataSource, table.delegate) = (self, self)
        list.documentView = table
        scroll.documentView = text
        (list.hasVerticalScroller, list.autohidesScrollers) = (true, true)
        (scroll.hasVerticalScroller, scroll.hasHorizontalScroller, scroll.autohidesScrollers) = (true, true, true)
        for view in [list, scroll] { addSubview(view) }
        applyLook()
        table.reloadData()
        if foreign.textCount > 0 { table.selectRowIndexes([0], byExtendingSelection: false) }
        showText()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessTableLook(generation: generation)
        applyLook()
        let at = table.selectedRow
        table.reloadData()
        if at >= 0 { table.selectRowIndexes([at], byExtendingSelection: false) }
    }

    private func applyLook() {
        table.rowHeight = look.rowHeight * 2
        for view in [list, scroll] { view.backgroundColor = look.background }
        (table.backgroundColor, text.backgroundColor, text.textColor) = (look.background, look.background, look.text)
        text.font = .monospacedSystemFont(ofSize: sz(12), weight: .regular)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let gap = sz(6), left = min(max((bounds.width * 0.34).rounded(), sz(170)), bounds.width)
        list.frame = NSRect(x: 0, y: 0, width: left, height: bounds.height)
        scroll.frame = NSRect(x: left + gap, y: 0, width: max(bounds.width - left - gap, 0), height: bounds.height)
        table.sizeLastColumnToFit()
        text.minSize = scroll.contentSize
    }

    private func showText() {
        guard table.selectedRow >= 0 else { return }
        foreign.text(table.selectedRow) { [weak self] new in
            guard let self else { return }
            text.string = new
            text.scroll(.zero)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { foreign.textCount }
    func tableViewSelectionDidChange(_ notification: Notification) { showText() }

    func tableView(_ tableView: NSTableView, rowViewForRow at: Int) -> NSTableRowView? {
        let view = ProcessRowView(), (title, owner) = foreign.textTitle(at)
        view.show("\(title), \(owner)", look)
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row at: Int) -> NSView? {
        let cell = NSStackView(), (title, owner) = foreign.textTitle(at)
        (cell.orientation, cell.alignment, cell.spacing) = (.vertical, .leading, 0)
        cell.edgeInsets = NSEdgeInsets(top: 0, left: sz(6), bottom: 0, right: sz(4))
        for (words, color) in [(title, look.text), (owner, look.dim)] {
            let label = NSTextField(labelWithString: words)
            (label.font, label.textColor, label.lineBreakMode) = (look.font, color, .byTruncatingTail)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addArrangedSubview(label)
        }
        cell.toolTip = "\(title)\n\(owner)"
        return cell
    }
}
