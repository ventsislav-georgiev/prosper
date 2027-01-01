import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3497: the ways. Rows are made for what is on screen, and the model reads only those.
struct ProcessLabPathsTable: NSViewRepresentable {
    let model: ProcessLabPaths
    let turn: Int, count: Int, columns: [ProcessLabPaths.Column]
    /// ThemeStore.generation
    let generation: Int

    func makeNSView(context: Context) -> ProcessLabPathsPane { ProcessLabPathsPane(model) }
    func updateNSView(_ view: ProcessLabPathsPane, context: Context) {
        view.look(at: generation)
        view.show(turn, count, columns)
    }
}

final class ProcessLabPathsPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    typealias Column = ProcessLabPaths.Column

    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var model: ProcessLabPaths?
    private var look = ProcessTableLook(generation: -1), columns: [Column] = [], shown: (turn: Int, count: Int)?
    /// For the test: rows that were made.
    private(set) var made = 0

    override var isFlipped: Bool { true }

    init(_ model: ProcessLabPaths) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.cornerView = nil
        table.setAccessibilityLabel("Ways to the address")
        (table.dataSource, table.delegate) = (self, self)
        (table.target, table.doubleAction) = (self, #selector(doubleClicked))
        table.onCopy = { [weak self] in if let self { self.model?.copy(table.selectedRowIndexes) } }
        table.onOpen = { [weak self] _ in self?.keepChosen() ?? false }
        table.onMenu = { [weak self] row, _ in self?.menu(row: row) }
        model.focusRows = { [weak table] in table.map { _ = $0.window?.makeFirstResponder($0) } }
        model.onRows = { [weak self] in self?.write($0) }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(tell), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        addSubview(scroll)
        applyLook()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        tell()
    }

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessTableLook(generation: generation)
        applyLook()
        writeAll()
    }
    private func applyLook() {
        table.rowHeight = look.rowHeight
        (table.backgroundColor, scroll.backgroundColor) = (look.background, look.background)
        table.headerView?.frame.size.height = look.headerHeight
        for (column, one) in zip(columns, table.tableColumns) { one.minWidth = sz(Self.width(column).least) }
        scroll.tile()
        table.headerView?.needsDisplay = true
    }

    static func title(_ column: Column) -> String {
        switch column {
        case .start: "Start"
        case .step(let step): "Step \(step)"
        case .leads: "Leads To"
        case .value: "Value"
        }
    }
    private static func hint(_ column: Column) -> String {
        switch column {
        case .start: "The library and how far from its start the first pointer lies"
        case .step(let step): "What is added to the pointer number \(step)"
        case .leads: "Where this way leads now"
        case .value: "What stands there now"
        }
    }
    /// Places and offsets of the usual size are shown whole.
    static func width(_ column: Column) -> (least: Double, usual: Double) {
        switch column {
        case .start: (170, 240)
        case .step: (58, 66)
        case .leads: (134, 140)
        case .value: (104, 120)
        }
    }

    func show(_ turn: Int, _ count: Int, _ new: [Column]) {
        guard shown?.turn != turn || shown?.count != count || columns != new else { return }
        let isSameList = shown?.count == count && columns == new
        if columns != new {
            for old in table.tableColumns { table.removeTableColumn(old) }
            columns = new
            for column in new {
                let one = NSTableColumn(identifier: .init(Self.title(column))), width = Self.width(column)
                one.headerCell = ProcessHeaderCell(textCell: Self.title(column))
                one.headerToolTip = Self.hint(column)
                one.resizingMask = column == .start ? [.autoresizingMask, .userResizingMask] : .userResizingMask
                (one.minWidth, one.width) = (sz(width.least), sz(width.usual))
                table.addTableColumn(one)
            }
        }
        shown = (turn, count)
        // Another type: the same rows, with other values.
        if isSameList { writeAll() } else {
            table.reloadData()
            table.deselectAll(nil)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentView.contentInsets.top))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        // The view is being updated: the model is told a moment later.
        DispatchQueue.main.async { [weak self] in
            self?.tellChosen()
            self?.tell()
        }
    }

    /// The rows on screen are what is read.
    @objc private func tell() {
        guard shown != nil else { return }
        let seen = table.rows(in: table.visibleRect)
        model?.look(at: seen.length > 0 ? seen.location..<seen.location + seen.length : 0..<0)
    }

    private func write(_ rows: IndexSet) {
        table.enumerateAvailableRowViews { view, row in if rows.contains(row) { self.write(view, row) } }
    }
    private func writeAll() { table.enumerateAvailableRowViews { view, row in self.write(view, row) } }
    private func write(_ view: NSTableRowView, _ row: Int) {
        (view as? ProcessRowView)?.show(spoken(row), look)
        for (n, column) in columns.enumerated() where n < view.numberOfColumns { (view.view(atColumn: n) as? ProcessLabHitCell).map { write($0, row, column) } }
    }
    private func write(_ cell: ProcessLabHitCell, _ row: Int, _ column: Column) {
        guard let model, let path = model.row(row) else { return cell.show(.init(text: ""), look) }
        let text = model.text(path, column)
        cell.show(.init(text: text, isDim: text == ProcessLabPaths.nowhere || text == ProcessLabPaths.unreadable, cut: column == .start ? .byTruncatingMiddle : .byTruncatingTail), look)
        cell.label.toolTip = model.tip(path, column)
    }
    private func spoken(_ row: Int) -> String { model.flatMap { model in model.row(row).map(model.spoken) } ?? "" }

    func numberOfRows(in tableView: NSTableView) -> Int { shown?.count ?? 0 }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        made += 1
        let view = ProcessRowView()
        view.show(spoken(row), look)
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let at = tableColumn.flatMap({ table.tableColumns.firstIndex(of: $0) }), columns.indices.contains(at) else { return nil }
        let cell = table.makeView(withIdentifier: ProcessLabHitCell.name, owner: nil) as? ProcessLabHitCell ?? ProcessLabHitCell()
        write(cell, row, columns[at])
        return cell
    }
    /// Also told while the view is being updated.
    func tableViewSelectionDidChange(_ notification: Notification) { DispatchQueue.main.async { [weak self] in self?.tellChosen() } }
    /// Also after a refusal: the list is the one before, and so are the rows chosen in it.
    private func tellChosen() {
        let new = table.selectedRowIndexes
        if let model, model.chosen != new { model.chosen = new }
    }

    @objc private func doubleClicked() { if table.clickedRow >= 0 { _ = keepChosen() } }
    private func keepChosen() -> Bool {
        guard !table.selectedRowIndexes.isEmpty else { return false }
        model?.keep(table.selectedRowIndexes)
        return true
    }

    /// The items hold the rows they were opened for.
    func menu(row: Int) -> NSMenu {
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu(), rows = table.selectedRowIndexes
        menu.autoenablesItems = false
        for (title, hint, run) in [("Keep", "Puts rows into the kept list that follow these ways (Return)", { [weak self] in _ = self?.model?.keep(rows) }),
                                   ("Copy", "Copies the selected rows as text", { [weak self] in _ = self?.model?.copy(rows) })] as [(String, String, () -> Void)] {
            let item = ProcessMenuItem(title: title, run: run)
            (item.isEnabled, item.toolTip) = (!rows.isEmpty && model?.stand == .open, hint)
            menu.addItem(item)
        }
        return menu
    }
}
