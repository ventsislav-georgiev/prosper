import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3446: the regions. Rows are made for what is on screen, and at a new reading only those are written again that say something else.
struct ProcessLabRegionsTable: NSViewRepresentable {
    let model: ProcessLabRegions
    let shown: ProcessLabRegionsShown?, sort: ProcessLabRegionsShown.Sort
    /// ThemeStore.generation
    let generation: Int

    func makeNSView(context: Context) -> ProcessLabRegionsPane { ProcessLabRegionsPane(model) }
    func updateNSView(_ view: ProcessLabRegionsPane, context: Context) {
        view.look(at: generation)
        view.mark(sort)
        view.show(shown)
    }
}

final class ProcessLabRegionsPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    typealias Column = ProcessLabRegionColumn

    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var model: ProcessLabRegions?
    private let words: ProcessLabRegionWords
    private var look = ProcessTableLook(generation: -1)
    private var shown: ProcessLabRegionsShown?, sort: ProcessLabRegionsShown.Sort?
    /// For the test: rows that were made, and rows on screen that were written again.
    private(set) var made = 0, written = 0

    override var isFlipped: Bool { true }

    init(_ model: ProcessLabRegions) {
        (self.model, words) = (model, model.words)
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        for column in Column.allCases {
            let one = NSTableColumn(identifier: .init(column.rawValue))
            one.headerCell = ProcessHeaderCell(textCell: column.rawValue)
            one.headerToolTip = column.hint
            one.resizingMask = column == .file ? [.autoresizingMask, .userResizingMask] : .userResizingMask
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
        table.setAccessibilityLabel("Memory regions")
        (table.dataSource, table.delegate) = (self, self)
        table.onCopy = { [weak self] in self.map { $0.model?.copy($0.chosen, of: $0.table.selectedRowIndexes.count) } }
        table.onMenu = { [weak self] row, _ in self?.menu(row: row) }
        model.focusRows = { [weak table] in table.map { _ = $0.window?.makeFirstResponder($0) } }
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
        table.enumerateAvailableRowViews { view, row in self.write(view, row) }
    }
    private func applyLook() {
        table.rowHeight = look.rowHeight
        (table.backgroundColor, scroll.backgroundColor) = (look.background, look.background)
        table.headerView?.frame.size.height = look.headerHeight
        for column in table.tableColumns { column.minWidth = sz(Column(rawValue: column.identifier.rawValue)?.width.least ?? 0) }
        scroll.tile()
        table.headerView?.needsDisplay = true
    }

    func mark(_ new: ProcessLabRegionsShown.Sort) {
        guard new != sort else { return }
        sort = new
        for one in table.tableColumns {
            let title = one.identifier.rawValue, isOn = title == new.column.rawValue
            one.headerCell.stringValue = title + (isOn ? new.isDescending ? " \u{2193}" : " \u{2191}" : "")
            one.headerCell.state = isOn ? .on : .off
            one.headerCell.setAccessibilityLabel("\(title), " + (isOn ? new.isDescending ? "sorted descending" : "sorted ascending" : "not sorted"))
        }
        table.headerView?.needsDisplay = true
    }
    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        if let column = Column(rawValue: tableColumn.identifier.rawValue) { model?.click(column) }
    }

    /// The chosen regions stay chosen and the first row on screen stays where it is, also when others came before them.
    func show(_ new: ProcessLabRegionsShown?) {
        guard new?.turn != shown?.turn else { return }
        let old = shown, clip = scroll.contentView, header = clip.contentInsets.top
        let first = table.row(at: NSPoint(x: 1, y: max(clip.bounds.minY + header, 0))), isTop = clip.bounds.minY + header <= 0.5
        let isSame = old?.sort == new?.sort && old?.query == new?.query
        let anchor = isSame && !isTop ? old.flatMap { $0.rows.indices.contains(first) ? $0.rows[first].start : nil } : nil
        let offset = first >= 0 ? table.rect(ofRow: first).minY - clip.bounds.minY : 0
        let before = table.selectedRowIndexes, chosen = before.compactMap { place in old.flatMap { $0.rows.indices.contains(place) ? $0.rows[place].start : nil } }
        shown = new
        if old?.rows.count != new?.rows.count {
            // Not noteNumberOfRowsChanged: rows that come by it are left see-through while the window is not drawn.
            let count = old?.rows.count ?? 0, now = new?.rows.count ?? 0
            if count == 0 || abs(now - count) > 1_000 {
                table.reloadData()
            } else if now > count {
                table.insertRows(at: IndexSet(count..<now), withAnimation: [])
            } else {
                table.removeRows(at: IndexSet(now..<count), withAnimation: [])
            }
            table.tile()
        }
        let after = Self.set(chosen.compactMap { new?.places[$0] })
        if after != table.selectedRowIndexes { table.selectRowIndexes(after, byExtendingSelection: false) }
        // Those made just now say it already.
        table.enumerateAvailableRowViews { view, row in
            guard let region = self.region(row), let old, old.rows.indices.contains(row), old.rows[row] != region else { return }
            self.written += 1
            self.write(view, row)
        }
        guard !isTop else { return }
        let place = anchor.flatMap { new?.places[$0] }.map { table.rect(ofRow: $0).minY - offset } ?? (isSame ? clip.bounds.minY : -header)
        guard abs(place - clip.bounds.minY) > 0.5 else { return }
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: place), size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }

    /// Stretch by stretch: place by place it takes many times as long when all of a long list is chosen.
    private static func set(_ places: [Int]) -> IndexSet {
        var all = IndexSet(), from: Int?, last = 0
        for place in places.sorted() {
            if let from, place > last + 1 { all.insert(integersIn: from...last) }
            if from == nil || place > last + 1 { from = place }
            last = place
        }
        if let from { all.insert(integersIn: from...last) }
        return all
    }

    private func region(_ row: Int) -> ProcessLabRegion? { shown.flatMap { $0.rows.indices.contains(row) ? $0.rows[row] : nil } }

    /// As many as one copy takes.
    private var chosen: [ProcessLabRegion] { table.selectedRowIndexes.prefix(ProcessLabRegions.mostCopied).compactMap(region) }

    private func write(_ view: NSTableRowView, _ row: Int) {
        guard let region = region(row) else { return }
        (view as? ProcessRowView)?.show(words.spoken(region), look)
        for (n, column) in Column.allCases.enumerated() where n < view.numberOfColumns { (view.view(atColumn: n) as? ProcessLabHitCell).map { write($0, region, column) } }
    }
    private func write(_ cell: ProcessLabHitCell, _ region: ProcessLabRegion, _ column: Column) {
        let text = words.text(region, column)
        cell.show(.init(text: text, isDim: text == ProcessLabRegionWords.unknown), look)
        cell.label.toolTip = words.tip(region, column)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown?.rows.count ?? 0 }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        made += 1
        let view = ProcessRowView()
        if let region = region(row) { view.show(words.spoken(region), look) }
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn.flatMap({ Column(rawValue: $0.identifier.rawValue) }), let region = region(row) else { return nil }
        let cell = table.makeView(withIdentifier: ProcessLabHitCell.name, owner: nil) as? ProcessLabHitCell ?? ProcessLabHitCell()
        write(cell, region, column)
        return cell
    }

    /// The items hold the regions they were opened for: a new reading changes nothing in an open menu.
    func menu(row: Int) -> NSMenu {
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu(), places = table.selectedRowIndexes, one = places.count == 1 ? places.first.flatMap(region) : nil
        menu.autoenablesItems = false
        func add(_ title: String, _ isOn: Bool, _ hint: String, _ run: @escaping () -> Void) {
            let item = ProcessMenuItem(title: title, run: run)
            (item.isEnabled, item.toolTip) = (isOn, hint)
            menu.addItem(item)
        }
        let regions = chosen, all = places.count
        add("Copy", !places.isEmpty, "Copies the selected rows as text") { [weak self] in self?.model?.copy(regions, of: all) }
        menu.addItem(.separator())
        let why = model?.whyNotSearch(), needsOne = "Select one region"
        add("Search Only Here", one != nil && why == nil && model?.search != nil, one == nil ? needsOne : why ?? "Puts the addresses of this region into the search panel") { [weak self] in
            if let one { self?.model?.searchOnly(one) }
        }
        if let showBytes = model?.showBytes {
            add("Show Bytes", one != nil, one == nil ? needsOne : "Shows the bytes from the first address on") { if let one { showBytes(one.start) } }
        }
        // #3481
        if let showCode = model?.showCode {
            let canRun = one?.canRun == true
            add(ProcessLabCodeWindow.showTitle, canRun, one == nil ? needsOne : canRun ? "Shows the code from the first address on" : "Nothing in this region can run as code") { if let one { showCode(one.start) } }
        }
        // #3502
        if let showPicture = model?.showPicture {
            add(ProcessLabPictureWindow.showTitle, one != nil, one == nil ? needsOne : "Shows the bytes as dots, from the first address on") { if let one { showPicture(one.start) } }
        }
        // #3531
        if let saveMemory = model?.saveMemory {
            add(ProcessLabSaveMemory.title, !regions.isEmpty, regions.isEmpty ? "Select the regions to save" : "Saves the bytes of the selected regions to a file") { saveMemory(regions.map { $0.start...$0.last }) }
        }
        // #3532
        let whyNot = model?.whyNotWrite
        if let loadMemory = model?.loadMemory { add(ProcessLabLoadMemory.title, whyNot == nil, whyNot ?? ProcessLabLoadMemory.hint, loadMemory) }
        if let fillMemory = model?.fillMemory {
            let canWrite = one?.canWrite == true
            add(ProcessLabFill.title, whyNot == nil && canWrite, whyNot ?? (one == nil ? needsOne : canWrite ? ProcessLabFill.hint : "This region cannot be written")) { if let one { fillMemory(one.start...one.last) } }
        }
        let path = one?.file?.raw, isThere = path.map { $0.hasPrefix("/") && model?.isOnDisk($0) == true } ?? false
        add("Show in Finder", isThere, one == nil ? needsOne : one?.file == nil ? "No file lies in this region" : isThere ? "Shows this file in Finder" : "No file stands at this path") { [weak self] in
            if let path { self?.model?.reveal(URL(fileURLWithPath: path)) }
        }
        return menu
    }
}
