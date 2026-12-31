import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3428: the names of one file. There can be hundreds of thousands: rows are made for what is on screen.
struct ProcessLabNamesView: NSViewRepresentable {
    let model: ProcessLabFiles
    let found: ProcessLabNames?
    /// ThemeStore.generation
    let generation: Int

    func makeNSView(context: Context) -> ProcessLabNamesPane { ProcessLabNamesPane(model) }
    func updateNSView(_ view: ProcessLabNamesPane, context: Context) {
        view.look(at: generation)
        view.show(found)
    }
}

final class ProcessLabNamesPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    enum Column: String, CaseIterable {
        case address = "Address", name = "Name", kind = "Kind", size = "Size"
        var width: (least: CGFloat, usual: CGFloat) {
            switch self {
            case .address: (100, 140)
            case .name: (160, 460)
            case .kind: (70, 90)
            case .size: (60, 90)
            }
        }
        var hint: String {
            switch self {
            case .address: "Where it lies in the program."
            case .name: "In its readable form, when it has one."
            case .kind: "What the file says it is."
            case .size: "In bytes, at most: the distance to the next function. No file tells the size of data."
            }
        }
    }
    /// So many chosen rows are looked for again when more names have come.
    static let mostSought = 100

    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var model: ProcessLabFiles?
    private var look = ProcessTableLook(generation: -1)
    private var found: ProcessLabNames?, rows: [Int: ProcessLabNames.Row] = [:]
    /// Shows a sheet (#3443); a test takes it instead.
    var present: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.beginSheet($0) }
    /// For the test: rows that were made.
    private(set) var made = 0

    override var isFlipped: Bool { true }

    init(_ model: ProcessLabFiles) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 200))
        for column in Column.allCases {
            let one = NSTableColumn(identifier: .init(column.rawValue))
            one.headerCell = ProcessHeaderCell(textCell: column.rawValue)
            one.headerToolTip = column.hint
            one.resizingMask = column == .name ? [.autoresizingMask, .userResizingMask] : .userResizingMask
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
        table.setAccessibilityLabel("Names")
        (table.dataSource, table.delegate, table.target) = (self, self, self)
        table.doubleAction = #selector(doubleClicked)
        table.onCopy = { [weak self] in self.map { $0.model?.copy($0.table.selectedRowIndexes) } }
        table.onMenu = { [weak self] row, _ in self?.menu(row: row) }
        table.onOpen = { [weak self] _ in
            guard let self, let files = self.model, files.onGo != nil, table.selectedRowIndexes.count == 1 else { return false }
            files.go(table.selectedRow)
            return true
        }
        model.focusNames = { [weak table] in table.map { _ = $0.window?.makeFirstResponder($0) } }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)
        applyLook()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scroll.frame = bounds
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

    func show(_ new: ProcessLabNames?) {
        guard new?.turn != found?.turn else { return }
        let old = found, isSame = old != nil && old?.filter == new?.filter
        // More names of the same file: the rows on screen and the chosen ones are looked for among them.
        let clip = scroll.contentView, header = clip.contentInsets.top, first = table.row(at: NSPoint(x: 1, y: max(clip.bounds.minY + header, 0)))
        let offset = first >= 0 ? table.rect(ofRow: first).minY - clip.bounds.minY : 0, isTop = clip.bounds.minY + header <= 0.5
        let top = isSame && !isTop && first >= 0 ? rows[first] ?? old?.rows(first..<first + 1).first : nil
        let chosen = isSame && table.selectedRowIndexes.count <= Self.mostSought ? table.selectedRowIndexes.compactMap { old?.rows($0..<$0 + 1).first } : []
        (found, rows) = (new, [:])
        table.reloadData()
        let again = IndexSet(chosen.compactMap { row in new?.place(of: row).flatMap { $0.isSame ? $0.place : nil } })
        table.selectRowIndexes(again, byExtendingSelection: false)
        table.tile()
        let place = top.flatMap { new?.place(of: $0)?.place }.map { table.rect(ofRow: $0).minY - offset } ?? -header
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: place), size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func fill() {
        table.enumerateAvailableRowViews { view, row in
            (view as? ProcessRowView)?.show(spoken(row), look)
            for (n, column) in Column.allCases.enumerated() where n < view.numberOfColumns { (view.view(atColumn: n) as? ProcessLabHitCell)?.show(text(row, column), look) }
        }
    }

    // MARK: what a row says

    private func row(_ place: Int) -> ProcessLabNames.Row? {
        if let row = rows[place] { return row }
        guard let row = found?.rows(place..<place + 1).first else { return nil }
        if rows.count > 1_000 { rows = [:] }
        rows[place] = row
        return row
    }

    func text(_ place: Int, _ column: Column) -> ProcessLabHitCell.Text {
        guard let row = row(place) else { return .init(text: KeptTableWords.unknown, isDim: true) }
        switch column {
        case .address: return .init(text: row.addressText, isDim: row.address == nil)
        case .name: return .init(text: ProcessLabFiles.cut(row.name))
        case .kind: return .init(text: row.kind)
        case .size: return .init(text: row.sizeText, isDim: row.size.isEmpty)
        }
    }

    func spoken(_ place: Int) -> String {
        guard let row = row(place) else { return "" }
        return "\(ProcessLabFiles.cut(row.name)), \(row.kind)" + (row.address == nil ? "" : ", at \(row.addressText)") + (row.size.isEmpty ? "" : ", up to \(row.size) bytes")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { found?.count ?? 0 }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        made += 1
        let view = ProcessRowView()
        view.show(spoken(row), look)
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn.flatMap({ Column(rawValue: $0.identifier.rawValue) }) else { return nil }
        let cell = table.makeView(withIdentifier: ProcessLabHitCell.name, owner: nil) as? ProcessLabHitCell ?? ProcessLabHitCell()
        cell.show(text(row, column), look)
        return cell
    }

    @objc private func doubleClicked() { if table.clickedRow >= 0 { model?.go(table.clickedRow) } }

    func menu(row: Int) -> NSMenu {
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu(), places = table.selectedRowIndexes, isMany = places.count > 1
        menu.autoenablesItems = false
        for (title, part) in [("Copy", ProcessLabNames.Part.line), (isMany ? "Copy Names" : "Copy Name", .name), (isMany ? "Copy Addresses" : "Copy Address", .address)] {
            let item = ProcessMenuItem(title: title) { [weak self] in self?.model?.copy(places, part) }
            item.isEnabled = !places.isEmpty
            menu.addItem(item)
        }
        let one = places.count == 1 ? places.first.flatMap { self.row($0) } : nil
        menu.addItem(processLabNameItem(one?.address, isOn: model?.nameSheet != nil) { [weak self] in
            if let self, let window, let sheet = model?.nameSheet?($0, one?.name ?? "") { present(sheet, window) }
        })
        // #3485
        let uses = model?.texts.uses, isFunction = one?.kind == ProcessLabNames.word(.function) || one?.kind == ProcessLabNames.word(.nameless)
        let show: (NSWindow) -> Void = { [weak self] in if let self, let window { present($0, window) } }
        menu.addItem(processLabUsesItem(one?.address, .users, uses, names: model?.names, present: show))
        menu.addItem(processLabUsesItem(isFunction ? one?.address : nil, .uses, uses, names: model?.names, present: show))
        return menu
    }
}
