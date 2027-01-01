import AppKit
import SwiftUI

/// #3503: the own changes. Rows are made for what is on screen, and the list is told which they are.
struct ProcessLabChangesTable: NSViewRepresentable {
    let list: ProcessLabChangesList
    let rowsTurn: Int, textTurn: Int
    /// ThemeStore.generation
    let generation: Int

    func makeNSView(context: Context) -> ProcessLabChangesPane { ProcessLabChangesPane(list) }
    func updateNSView(_ view: ProcessLabChangesPane, context: Context) {
        view.look(at: generation)
        view.show(rowsTurn, textTurn)
    }
}

final class ProcessLabChangesPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    typealias Column = ProcessLabChangesColumn

    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var list: ProcessLabChangesList?
    private var look = ProcessTableLook(generation: -1)
    private var turns: (rows: Int, texts: Int)?, ids: [ProcessLabChangesList.Row.ID] = [], isFilling = false

    override var isFlipped: Bool { true }

    init(_ list: ProcessLabChangesList) {
        self.list = list
        super.init(frame: NSRect(x: 0, y: 0, width: 860, height: 300))
        for column in Column.allCases {
            let one = NSTableColumn(identifier: .init(column.rawValue))
            one.headerCell = ProcessHeaderCell(textCell: column.rawValue)
            one.headerToolTip = column.hint
            one.resizingMask = column == .written ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            (one.minWidth, one.width) = (sz(column.width.least), sz(column.width.usual))
            table.addTableColumn(one)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.cornerView = nil
        table.setAccessibilityLabel("Your changes")
        (table.dataSource, table.delegate, table.target) = (self, self, self)
        table.doubleAction = #selector(doubleClicked)
        table.onCopy = { [weak self] in self.map { $0.list?.copy($0.table.selectedRowIndexes) } }
        table.onMenu = { [weak self] row, _ in self?.menu(row: row) }
        table.onOpen = { [weak self] _ in
            guard let self, table.selectedRowIndexes.count == 1 else { return false }
            return self.list?.open(table.selectedRow) ?? false
        }
        table.onBranchKey = { [weak self] isOpen in
            guard let self, table.selectedRowIndexes.count == 1 else { return false }
            return self.list?.open(table.selectedRow, isOpen) ?? false
        }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(tell), name: name, object: scroll.contentView)
        }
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
        fill()
    }
    private func applyLook() {
        table.rowHeight = look.rowHeight
        (table.backgroundColor, scroll.backgroundColor) = (look.background, look.background)
        table.headerView?.frame.size.height = look.headerHeight
        for column in table.tableColumns { column.minWidth = sz(Column(rawValue: column.identifier.rawValue)?.width.least ?? 0) }
        scroll.tile()
        table.headerView?.needsDisplay = true
    }

    /// The chosen rows stay chosen, and the first row on screen stays where it is when others come before it.
    func show(_ rows: Int, _ texts: Int) {
        guard let list, turns?.rows != rows || turns?.texts != texts else { return }
        let areOthers = turns?.rows != rows
        turns = (rows, texts)
        guard areOthers else { return fill() }
        let clip = scroll.contentView, header = clip.contentInsets.top, isTop = clip.bounds.minY + header <= 0.5
        let first = table.row(at: NSPoint(x: 1, y: max(clip.bounds.minY + header, 0))), anchor = !isTop && ids.indices.contains(first) ? ids[first] : nil
        let offset = first >= 0 ? table.rect(ofRow: first).minY - clip.bounds.minY : 0
        ids = list.rows.map(\.id)
        isFilling = true
        table.reloadData()
        table.tile()
        table.selectRowIndexes(IndexSet(ids.indices.filter { list.chosen.contains(ids[$0]) }), byExtendingSelection: false)
        isFilling = false
        if let place = anchor.flatMap(ids.firstIndex) {
            let y = table.rect(ofRow: place).minY - offset
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: y), size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
        }
        // Not while SwiftUI draws: the list publishes.
        DispatchQueue.main.async { [weak self] in self?.tell() }
    }

    private func fill() {
        table.enumerateAvailableRowViews { view, row in
            (view as? ProcessRowView)?.show(list?.spoken(row) ?? "", look)
            for (n, column) in Column.allCases.enumerated() where n < view.numberOfColumns {
                if let list { (view.view(atColumn: n) as? ProcessLabHitCell)?.show(list.text(row, column), look) }
            }
        }
    }

    @objc private func tell() {
        guard let list, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        let seen = table.rows(in: table.visibleRect)
        list.show(seen.length > 0 ? seen.location..<seen.location + seen.length : nil)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { list?.show(nil) } else { tell() }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { ids.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = ProcessRowView()
        view.show(list?.spoken(row) ?? "", look)
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let list, let column = tableColumn.flatMap({ Column(rawValue: $0.identifier.rawValue) }) else { return nil }
        let cell = table.makeView(withIdentifier: ProcessLabHitCell.name, owner: nil) as? ProcessLabHitCell ?? ProcessLabHitCell()
        cell.show(list.text(row, column), look)
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isFilling, let list else { return }
        let new = Set(table.selectedRowIndexes.compactMap { ids.indices.contains($0) ? ids[$0] : nil })
        if new != list.chosen { list.chosen = new }
    }

    @objc private func doubleClicked() { if table.clickedRow >= 0 { list?.open(table.clickedRow) } }

    func menu(row: Int) -> NSMenu {
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu(), rows = table.selectedRowIndexes, why = rows.isEmpty ? "Select a change" : list?.whyNotChosen
        menu.autoenablesItems = false
        let back = ProcessMenuItem(title: ProcessLabChangesView.putBack) { [weak self] in self?.list?.putBack() }
        (back.isEnabled, back.toolTip) = (why == nil, why ?? ProcessLabChangesView.putBackHint)
        let copy = ProcessMenuItem(title: "Copy") { [weak self] in self?.list?.copy(rows) }
        (copy.isEnabled, copy.toolTip) = (!rows.isEmpty, "Copies the selected rows as text")
        menu.items = [back, .separator(), copy]
        return menu
    }
}
