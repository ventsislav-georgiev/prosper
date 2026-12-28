import AppKit
import ProsperClipboard
import SwiftUI

// #3129: a flat list for the pages of one program's window: columns to sort, move, widen and hide, a filter over it, and Copy.
// It knows nothing of what its rows are: a page gives the columns once and the rows at each reading.

struct PlainListColumn: Identifiable, Sendable {
    /// Stored, never shown.
    let id: String
    let title: String, hint: String
    /// At the usual text size.
    let width: Double
    var isRight = false
    var isUsual = true
    /// Has the width that the others leave, until the person changes it.
    var isWide = false
    /// The first click begins with A; else with the largest.
    var isText: Bool { !isRight }
}

struct PlainListCell: Equatable, Sendable {
    enum Order: Equatable, Sendable { case unknown, number(Double), text(String) }
    let text: String, order: Order
    var hint: String?, isDim = false

    /// With what it is sorted by; by its text when there is no number.
    init(_ text: String, _ number: Double? = nil, hint: String? = nil, isDim: Bool = false) {
        (self.text, self.hint, self.isDim) = (text, hint, isDim)
        order = number.map { $0.isNaN ? .unknown : .number($0) } ?? .text(RowMatcher.Form.folded.of(text))
    }
    /// Not known: a dash that says why.
    init(unknown why: String) { (text, order, hint, isDim) = (ProcessCellContent.dash, .unknown, why, true) }
}

struct PlainListRow: Identifiable, Equatable, Sendable {
    let id: String
    /// One for each column of the page, shown or not.
    let cells: [PlainListCell]
    /// What VoiceOver says for the row.
    let spoken: String
    var kind: ProcessRowKind?
    /// All its known texts, for the filter.
    let words: String

    init(id: String, cells: [PlainListCell], spoken: String, kind: ProcessRowKind? = nil) {
        (self.id, self.cells, self.spoken, self.kind) = (id, cells, spoken, kind)
        words = RowMatcher.Form.folded.of(cells.lazy.filter { $0.order != .unknown }.map(\.text).joined(separator: "\n"))
    }
}

/// What is kept of a list, by the names of its columns.
struct PlainListLayout: Equatable {
    struct Sort: Equatable { let column: String, ascending: Bool }
    static let widest = 2_000.0

    /// Shown, from left to right. Empty: the usual ones.
    var shown: [String] = []
    var widths: [String: Double] = [:]
    var sort: Sort?

    init() {}
    init(stored: Any?) {
        guard let all = stored as? [String: Any] else { return }
        shown = (all["shown"] as? [Any] ?? []).compactMap { $0 as? String }
        for case let (name, width as Double) in all["widths"] as? [String: Any] ?? [:] where width >= 1 && width <= Self.widest { widths[name] = width }
        sort = (all["sort"] as? String).map { Sort(column: $0, ascending: all["ascending"] as? Bool ?? false) }
    }
    var kept: [String: Any] {
        var all: [String: Any] = ["shown": shown, "widths": widths]
        if let sort { (all["sort"], all["ascending"]) = (sort.column, sort.ascending) }
        return all
    }

    /// A name that the page does not have is passed over.
    func columns(of all: [PlainListColumn]) -> [PlainListColumn] {
        var seen = Set<String>()
        let known = shown.compactMap { name in seen.insert(name).inserted ? all.first { $0.id == name } : nil }
        return known.isEmpty ? all.filter(\.isUsual) : known
    }
}

/// One list, for as long as its window is open: its page can go and come back.
@MainActor
final class PlainList: ObservableObject {
    typealias Sort = PlainListLayout.Sort
    let name: String, columns: [PlainListColumn]
    /// The order without a click; nil: as the rows come.
    let usual: Sort?
    let places: [String: Int]
    private let keep: (PlainListLayout) -> Void

    @Published private(set) var visible: [PlainListRow] = []
    @Published private(set) var layout: PlainListLayout
    @Published var filter = "" { didSet { if filter != oldValue { arrange() } } }
    private(set) var rows: [PlainListRow] = []
    /// By identity, also those the filter hides now.
    var selection: Set<String> = []
    var focusField: (() -> Void)?, focusTable: (() -> Void)?

    init(name: String, columns: [PlainListColumn], usual: Sort? = nil, layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }) {
        (self.name, self.columns, self.usual, self.layout, self.keep) = (name, columns, usual, layout, keep)
        places = Dictionary(uniqueKeysWithValues: columns.enumerated().map { ($1.id, $0) })
        if let sort = layout.sort, places[sort.column] == nil { self.layout.sort = nil }
    }

    var shownColumns: [PlainListColumn] { layout.columns(of: columns) }
    /// The one that the rows stand in now.
    var sort: Sort? { layout.sort ?? usual }
    var isFiltered: Bool { !filter.allSatisfy(\.isWhitespace) }
    var count: String? { isFiltered ? "\(visible.count.formatted()) of \(rows.count.formatted())" : nil }

    func show(_ new: [PlainListRow]) {
        rows = new
        if !selection.isEmpty { selection.formIntersection(new.map(\.id)) }
        arrange()
    }

    /// Escape. false: there was nothing to empty.
    func clearFilter() -> Bool {
        guard !filter.isEmpty else { return false }
        filter = ""
        return true
    }

    private func arrange() {
        let wanted = filter.split(whereSeparator: \.isWhitespace).map { RowMatcher.Form.folded.of(String($0)) }
        var all = wanted.isEmpty ? rows : rows.filter { row in wanted.allSatisfy { row.words.range(of: $0, options: .literal) != nil } }
        if let usual { all = ordered(all, by: usual) }
        if let sort = layout.sort { all = ordered(all, by: sort) }
        visible = all
    }

    /// What is not known is last both ways; equal ones stay as they were.
    private func ordered(_ rows: [PlainListRow], by sort: Sort) -> [PlainListRow] {
        guard let place = places[sort.column] else { return rows }
        let keys = rows.map { $0.cells.indices.contains(place) ? $0.cells[place].order : .unknown }
        return keys.indices.sorted { a, b in
            switch (keys[a], keys[b]) {
            case (.unknown, .unknown): return a < b
            case (.unknown, _): return false
            case (_, .unknown): return true
            case let (.number(x), .number(y)) where x != y: return (x < y) == sort.ascending
            case let (.text(x), .text(y)) where x != y: return (x < y) == sort.ascending
            case (.number, .text): return true
            case (.text, .number): return false
            default: return a < b
            }
        }.map { rows[$0] }
    }

    // MARK: the person's choices

    /// The third click is the usual order. The column that has it already is turned by the first one.
    func click(_ column: String) {
        guard let place = places[column] else { return }
        let first = columns[place].isText
        guard let now = sort, now.column == column else { return set(sort: Sort(column: column, ascending: first)) }
        let turned = Sort(column: column, ascending: !now.ascending)
        if layout.sort == nil { return set(sort: turned) }
        set(sort: now.ascending == first && turned != usual ? turned : nil)
    }

    func set(sort: Sort?) {
        guard sort != layout.sort else { return }
        change { $0.sort = sort }
        arrange()
    }

    /// The last one stays: without it there is no header to bring the others back.
    func toggle(_ column: String) {
        var now = shownColumns.map(\.id)
        if let at = now.firstIndex(of: column) {
            guard now.count > 1 else { return }
            now.remove(at: at)
        } else if let place = places[column] {
            // Beside the one before it in the page's own order.
            let before = columns[..<place].last { now.contains($0.id) }
            now.insert(column, at: before.flatMap { now.firstIndex(of: $0.id) }.map { $0 + 1 } ?? 0)
        }
        change { $0.shown = now }
        if !now.contains(column), layout.sort?.column == column { set(sort: nil) }
    }

    func usualColumns() {
        change { ($0.shown, $0.widths) = ([], [:]) }
        if let sort = layout.sort, !shownColumns.contains(where: { $0.id == sort.column }) { set(sort: nil) }
    }
    func move(to order: [String]) { change { $0.shown = order } }
    func widen(_ column: String, to width: Double) { change { $0.widths[column] = min(max(width, 1), PlainListLayout.widest) } }

    private func change(_ edit: (inout PlainListLayout) -> Void) {
        var new = layout
        edit(&new)
        guard new != layout else { return }
        layout = new
        keep(new)
    }
}

// MARK: - The view

/// The filter, the list, and a line under it.
struct PlainListView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var list: PlainList
    /// In place of rows.
    let instead: String?
    let status: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                field
                if let count = list.count {
                    Text(count).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
                        .accessibilityLabel("\(count) fit the filter")
                }
            }
            .padding(.horizontal, sz(6)).padding(.vertical, sz(4))
            Host(list: list, generation: liveTheme.generation)
                .overlay {
                    if let text = instead ?? hidden {
                        Text(text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center)
                            .padding(sz(20)).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
            Text(status).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(20), alignment: .leading)
                .background(Neon.card)
                .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
    }

    private var hidden: String? {
        list.isFiltered && list.visible.isEmpty && !list.rows.isEmpty ? "Nothing fits this filter. Press Escape to see all \(list.rows.count.formatted())." : nil
    }

    private var field: some View {
        HStack(spacing: sz(5)) {
            Image(systemName: "magnifyingglass").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).accessibilityHidden(true)
            ScaledTextField(placeholder: "Filter \(list.name)", text: Binding(get: { list.filter }, set: { list.filter = $0 }), fontSize: 11, plain: true,
                            onDown: { list.focusTable?() },
                            onMake: { [weak list] field in
                                field.setAccessibilityLabel("Filter \(list?.name ?? "")")
                                list?.focusField = { [weak field] in field.map { _ = $0.window?.makeFirstResponder($0) } }
                            })
                .frame(maxWidth: .infinity)
                .help("Shows the rows that have all these words, in any column (\u{2318}F). Escape empties it.")
            if !list.filter.isEmpty {
                Button { _ = list.clearFilter() } label: { Image(systemName: "xmark.circle.fill").font(Neon.font(11)) }
                    .buttonStyle(.plain).foregroundStyle(Neon.textSecondary)
                    .help("Empty the filter (Escape)").accessibilityLabel("Empty the filter")
            }
        }
        .padding(.horizontal, sz(6)).frame(height: sz(20))
        .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
        .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
    }

    private struct Host: NSViewRepresentable {
        @ObservedObject var list: PlainList
        let generation: Int
        func makeCoordinator() -> PlainListController { PlainListController(list) }
        func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }
        func updateNSView(_ view: NSScrollView, context: Context) {
            context.coordinator.look(at: generation)
            context.coordinator.update()
        }
    }
}

@MainActor
struct PlainListLook {
    let small = ProcessStatisticsLook(generation: 0)
    /// The fills of coloured rows.
    let table: ProcessTableLook
    let gap = sz(6)                     // as in ProcessHeaderCell
    init(generation: Int) { table = ProcessTableLook(generation: generation) }
}

@MainActor
final class PlainListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = NSScrollView(), table = PlainListTable()
    private let list: PlainList
    private var shown: [PlainListRow] = []
    private var look = PlainListLook(generation: -1)
    /// The table is changed by code, not by the person.
    private var isArranging = false
    /// Cells given another content, for the test that no other is touched.
    private(set) var changedCells = 0

    init(_ list: PlainList) {
        self.list = list
        super.init()
        let header = ProcessHeaderView(frame: table.headerView?.frame ?? .zero)
        header.onMenu = { [weak self] _ in self?.columnMenu() }
        table.headerView = header
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.gridStyleMask = .solidVerticalGridLineMask
        table.cornerView = nil
        table.setAccessibilityLabel(list.name.prefix(1).uppercased() + list.name.dropFirst())
        table.dataSource = self
        table.delegate = self
        table.onCopy = { [weak self] in self?.copySelected() }
        table.onFind = { [weak list] in list?.focusField?() }
        table.onMenu = { [weak self] in self?.menu(row: $0, column: $1) }
        list.focusTable = { [weak table] in table.map { _ = $0.window?.makeFirstResponder($0) } }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(share), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        applyLook()
        update()
    }

    // MARK: rows

    func update() {
        isArranging = true
        defer { isArranging = false }
        arrangeColumns()
        let count = shown.count
        shown = list.visible
        if shown.count != count { table.noteNumberOfRowsChanged() }
        fill()
        let chosen = list.selection.isEmpty ? IndexSet() : IndexSet(shown.indices.filter { list.selection.contains(shown[$0].id) })
        if chosen != table.selectedRowIndexes { table.selectRowIndexes(chosen, byExtendingSelection: false) }
    }

    private func fill() {
        let ids = table.tableColumns.map(\.identifier.rawValue)
        table.enumerateAvailableRowViews { view, place in
            guard shown.indices.contains(place) else { return }
            for (n, id) in ids.enumerated() { put(shown[place], id, in: view.view(atColumn: n) as? PlainListCellView) }
            (view as? ProcessRowView)?.show(shown[place].spoken, look.table, shown[place].kind)
        }
    }

    private func put(_ row: PlainListRow, _ column: String, in cell: PlainListCellView?) {
        guard let cell, let place = list.places[column], row.cells.indices.contains(place) else { return }
        if cell.show(row.cells[place], look, row.kind) { changedCells += 1 }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, shown.indices.contains(row), let place = list.places[tableColumn.identifier.rawValue] else { return nil }
        let cell = table.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? PlainListCellView ?? PlainListCellView(list.columns[place])
        put(shown[row], tableColumn.identifier.rawValue, in: cell)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = ProcessRowView()
        if shown.indices.contains(row) { view.show(shown[row].spoken, look.table, shown[row].kind) }
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !isArranging { list.selection = Set(selected().map(\.id)) }
    }

    // MARK: columns

    private func arrangeColumns() {
        let wanted = list.shownColumns
        if table.tableColumns.map(\.identifier.rawValue) != wanted.map(\.id) {
            for column in table.tableColumns { table.removeTableColumn(column) }
            for column in wanted {
                let c = NSTableColumn(identifier: .init(column.id))
                c.headerCell = ProcessHeaderCell(textCell: column.title)
                c.headerCell.alignment = column.isRight ? .right : .left
                c.headerToolTip = column.hint + " Click to sort."
                c.resizingMask = .userResizingMask
                table.addTableColumn(c)
            }
            table.reloadData()
            share()
        }
        for (c, column) in zip(table.tableColumns, wanted) {
            let sort = list.sort.flatMap { $0.column == column.id ? $0 : nil }
            let title = column.title + (sort.map { $0.ascending ? " \u{2191}" : " \u{2193}" } ?? "")
            guard c.headerCell.stringValue != title || (c.headerCell.state == .on) != (sort != nil) else { continue }
            c.headerCell.state = sort == nil ? .off : .on
            c.headerCell.stringValue = title
            c.headerCell.setAccessibilityLabel(column.title + ", " + (sort.map { $0.ascending ? "sorted ascending" : "sorted descending" } ?? "not sorted"))
            table.headerView?.needsDisplay = true
        }
    }

    /// Each has its own width; the wide one has what is left.
    @objc private func share() {
        let was = isArranging
        isArranging = true
        defer { isArranging = was }
        // By what the table has: the list can be a moment ahead of it.
        let columns = table.tableColumns.compactMap { list.places[$0.identifier.rawValue] }.map { list.columns[$0] }, scale = Double(ThemeRuntime.scale)
        var widths = columns.map { ((list.layout.widths[$0.id] ?? $0.width) * scale).rounded() }
        if let wide = columns.firstIndex(where: { $0.isWide && list.layout.widths[$0.id] == nil }) {
            widths[wide] += max(Double(scroll.contentView.bounds.width).rounded(.down) - widths.reduce(0, +), 0)
        }
        for (c, width) in zip(table.tableColumns, widths) {
            c.minWidth = sz(24)
            c.maxWidth = PlainListLayout.widest * scale
            if c.width != width { c.width = width }
        }
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) { list.click(tableColumn.identifier.rawValue) }
    func tableViewColumnDidMove(_ notification: Notification) {
        if !isArranging { list.move(to: table.tableColumns.map(\.identifier.rawValue)) }
    }
    func tableViewColumnDidResize(_ notification: Notification) {
        guard !isArranging, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn else { return }
        list.widen(column.identifier.rawValue, to: Double(column.width / ThemeRuntime.scale))
    }

    // MARK: look

    func look(at generation: Int) {
        guard generation != look.table.generation else { return }
        look = PlainListLook(generation: generation)
        applyLook()
        fill()
    }

    private func applyLook() {
        table.rowHeight = look.small.rowHeight
        table.backgroundColor = look.small.background
        table.gridColor = look.small.line
        scroll.backgroundColor = look.small.background
        if table.headerView?.frame.height != look.small.headerHeight {
            table.headerView?.frame.size.height = look.small.headerHeight
            scroll.tile()
        }
        table.headerView?.needsDisplay = true
        share()
    }

    // MARK: menus and copy

    private func selected() -> [PlainListRow] { table.selectedRowIndexes.compactMap { shown.indices.contains($0) ? shown[$0] : nil } }
    private func texts(_ row: PlainListRow, _ columns: [PlainListColumn]) -> String {
        columns.compactMap { list.places[$0.id] }.map { row.cells.indices.contains($0) ? row.cells[$0].text : "" }.joined(separator: "\t")
    }
    private func put(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }
    private func copySelected() { put(selected().map { texts($0, list.shownColumns) }) }

    private func add(_ title: String, to menu: NSMenu, isOn: Bool = false, isEnabled: Bool = true, _ run: @escaping () -> Void) {
        let item = ProcessMenuItem(title: title, run: run)
        item.state = isOn ? .on : .off
        item.isEnabled = isEnabled
        menu.addItem(item)
    }

    /// Which columns are shown: for the header.
    func columnMenu() -> NSMenu {
        let menu = NSMenu(), shown = Set(list.shownColumns.map(\.id))
        menu.autoenablesItems = false
        for column in list.columns {
            let isOn = shown.contains(column.id)
            add(column.title, to: menu, isOn: isOn, isEnabled: !isOn || shown.count > 1) { [weak list] in list?.toggle(column.id) }
            menu.items.last?.toolTip = column.hint
        }
        menu.addItem(.separator())
        add("Usual Columns", to: menu) { [weak self] in
            self?.list.usualColumns()
            self?.update()
            self?.share()           // when only the widths differ
        }
        return menu
    }

    /// `row` and `column` under the pointer; -1: none. What the header does by mouse is here too, for the keyboard.
    func menu(row: Int, column: Int) -> NSMenu {
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu(), rows = selected(), columns = list.shownColumns
        menu.autoenablesItems = false
        add("Copy", to: menu, isEnabled: !rows.isEmpty) { [weak self] in self?.copySelected() }
        if columns.indices.contains(column) {
            let column = columns[column]
            add("Copy \"\(column.title)\"", to: menu, isEnabled: !rows.isEmpty) { [weak self] in
                guard let self else { return }
                put(rows.map { self.texts($0, [column]) })
            }
        }
        add("Copy All", to: menu, isEnabled: !shown.isEmpty) { [weak self] in
            guard let self else { return }
            put([columns.map(\.title).joined(separator: "\t")] + shown.map { self.texts($0, columns) })
        }
        menu.addItem(.separator())
        let order = NSMenu()
        order.autoenablesItems = false
        add("Usual Order", to: order, isOn: list.layout.sort == nil) { [weak list] in list?.set(sort: nil) }
        for column in columns {
            add(column.title, to: order, isOn: list.layout.sort?.column == column.id) { [weak list] in list?.click(column.id) }
        }
        for (title, below) in [("Sort By", order), ("Columns", columnMenu())] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = below
            menu.addItem(item)
        }
        return menu
    }
}

final class PlainListTable: NSTableView {
    var onCopy: (() -> Void)?, onFind: (() -> Void)?
    var onMenu: ((_ row: Int, _ column: Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let place = convert(event.locationInWindow, from: nil)
        return onMenu?(row(at: place), column(at: place))
    }

    @objc func copy(_ sender: Any?) { onCopy?() }

    /// Command-F from anywhere in the window, the others while the list has the keys.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ProcessNSTableView.isCommand("f", event), let onFind { onFind(); return true }
        if window?.firstResponder === self, !event.isARepeat {
            if ProcessNSTableView.isCommand("c", event) { onCopy?(); return true }
            if ProcessNSTableView.isCommand("a", event) { selectAll(nil); return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class PlainListCellView: NSView {
    let label = NSTextField(labelWithString: "")
    private(set) var content: PlainListCell?
    private var kind: ProcessRowKind?, generation: Int?, gap: CGFloat = 0

    init(_ column: PlainListColumn) {
        super.init(frame: .zero)
        identifier = .init(column.id)
        label.alignment = column.isRight ? .right : .left
        label.lineBreakMode = .byTruncatingTail
        label.allowsExpansionToolTips = true
        addSubview(label)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// true: something differed.
    func show(_ new: PlainListCell, _ look: PlainListLook, _ kind: ProcessRowKind?) -> Bool {
        let old = content, isRestyled = generation != look.table.generation
        guard new != old || isRestyled || kind != self.kind else { return false }
        if isRestyled || new.isDim != old?.isDim || kind != self.kind {
            let paint = look.table.paint(kind)
            label.textColor = new.isDim ? paint?.dim ?? look.small.dim : paint?.text ?? look.small.text
            if isRestyled { (label.font, gap, needsLayout) = (look.small.digits, look.gap, true) }
        }
        (content, self.kind, generation) = (new, kind, look.table.generation)
        if label.stringValue != new.text { label.stringValue = new.text }
        if label.toolTip != new.hint {
            label.toolTip = new.hint
            label.setAccessibilityHelp(new.hint)
        }
        return true
    }

    override func layout() {
        super.layout()
        let height = label.intrinsicContentSize.height
        label.frame = NSRect(x: gap, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - 2 * gap, 0), height: height)
    }
}
