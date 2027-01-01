import AppKit
import ProsperClipboard
import StatsCore
import SwiftUI

/// #3128: every counter of one program in one list with groups that fold.
struct ProcessStatisticsPage: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var live: ProcessDetailLive
    let layout: ProcessStatisticsLayout
    let keep: (ProcessStatisticsLayout) -> Void

    var body: some View { Host(lines: live.lines, generation: liveTheme.generation, layout: layout, keep: keep) }

    private struct Host: NSViewRepresentable {
        let lines: [ProcessStatisticLine], generation: Int
        let layout: ProcessStatisticsLayout
        let keep: (ProcessStatisticsLayout) -> Void

        func makeCoordinator() -> ProcessStatisticsController { ProcessStatisticsController(layout: layout, keep: keep) }
        func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }
        func updateNSView(_ view: NSScrollView, context: Context) {
            context.coordinator.look(at: generation)
            context.coordinator.show(lines)
        }
    }
}

@MainActor
struct ProcessStatisticsLook {
    let generation: Int
    let text = NSColor(Neon.textPrimary), dim = NSColor(Neon.textSecondary)
    let background = NSColor(Neon.card), raised = NSColor(Neon.cardHi), line = NSColor(Neon.stroke)
    let mark = NSColor(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue)
    let above = Self.readable(Neon.magenta), below = Self.readable(Neon.terminal)
    let font = NSFont.systemFont(ofSize: sz(11)), bold = NSFont.systemFont(ofSize: sz(11), weight: .semibold)
    let digits = NSFont.monospacedDigitSystemFont(ofSize: sz(11), weight: .regular)
    let rowHeight = sz(17), headerHeight = sz(22), gap = sz(5), indent = sz(10)

    /// The theme's red and green. One that reads under 4.5:1 on a row or a selected row is mixed with the text colour.
    static func readable(_ wanted: Color) -> NSColor {
        let base = NSColor(wanted), text = NSColor(Neon.textPrimary)
        for part in [0, 0.2, 0.4, 0.6, 0.8] {
            guard let mixed = base.blended(withFraction: part, of: text) else { break }
            if [Neon.card, Neon.cardHi].allSatisfy({ ThemeRuntime.contrastRatio(Color(nsColor: mixed), $0) >= 4.5 }) { return mixed }
        }
        return text
    }
}

/// What one cell shows; it is touched only when this differs.
struct ProcessStatisticCellContent: Equatable {
    enum Tone { case plain, bold, dim, above, below }
    let text: String, tone: Tone
    var hint: String?, spoken: String?

    init(_ group: ProcessStatistic.Group, _ column: ProcessStatisticColumn) {
        (text, tone) = (column == .property ? group.title : "", .bold)
    }

    init(_ line: ProcessStatisticLine, _ column: ProcessStatisticColumn) {
        guard let shown = column.text(line) else {
            (text, tone) = (ProcessCellContent.dash, .dim)
            hint = line.why ?? "No reading had it since this window opened."
            spoken = "not known"
            return
        }
        switch column {
        case .property: (text, tone, hint) = (shown, .plain, line.id.words.hint)
        case .value:
            switch line.side {
            case .above: (text, tone, spoken) = ("\u{25B2} \(shown)", .above, "\(shown), above its average")
            case .below: (text, tone, spoken) = ("\u{25BC} \(shown)", .below, "\(shown), below its average")
            case nil: (text, tone) = (shown, .plain)
            }
            hint = line.note
        default: (text, tone) = (shown, .dim)
        }
    }
}

@MainActor
final class ProcessStatisticsController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    /// One for each row, for as long as the page is there: the outline knows its rows by these.
    final class Node: NSObject {
        let group: ProcessStatistic.Group, statistic: ProcessStatistic?
        var children: [Node] = []
        init(_ group: ProcessStatistic.Group, _ statistic: ProcessStatistic? = nil) { (self.group, self.statistic) = (group, statistic) }
    }

    let scroll = NSScrollView()
    let table = ProcessStatisticsTable()
    private(set) var layout: ProcessStatisticsLayout
    private let keep: (ProcessStatisticsLayout) -> Void
    private let groups = ProcessStatistic.Group.allCases.map { Node($0) }
    private let nodes: [ProcessStatistic: Node]
    private var lines: [ProcessStatistic: ProcessStatisticLine] = [:]
    private var look = ProcessStatisticsLook(generation: -1)
    /// The table is changed by code, not by the person.
    private var isArranging = false

    init(layout: ProcessStatisticsLayout, keep: @escaping (ProcessStatisticsLayout) -> Void) {
        self.layout = layout
        self.keep = keep
        nodes = Dictionary(uniqueKeysWithValues: ProcessStatistic.allCases.map { ($0, Node($0.group, $0)) })
        super.init()
        for group in groups { group.children = group.group.rows.compactMap { nodes[$0] } }
        for column in ProcessStatisticColumn.allCases {
            let c = NSTableColumn(identifier: .init(column.rawValue))
            c.headerCell = ProcessHeaderCell(textCell: column.title)
            c.headerCell.alignment = column == .property ? .left : .right
            c.headerToolTip = column.hint + ". Click to sort."
            c.resizingMask = .userResizingMask
            table.addTableColumn(c)
        }
        table.headerView = ProcessHeaderView(frame: table.headerView?.frame ?? .zero)
        table.outlineTableColumn = table.tableColumns.first
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.autoresizesOutlineColumn = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.gridStyleMask = .solidVerticalGridLineMask
        table.cornerView = nil
        table.setAccessibilityLabel("Statistics")
        table.dataSource = self
        table.delegate = self
        table.onCopy = { [weak self] in self?.copy(self?.selected() ?? []) }
        table.onMenu = { [weak self] in self?.menu(row: $0, column: $1) }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(roomChanged), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        applyLook()
        order(isFirst: true)
        markHeader()
    }

    // MARK: rows

    func show(_ new: [ProcessStatisticLine]) {
        let changed = Dictionary(uniqueKeysWithValues: new.map { ($0.id, $0) })
        guard changed != lines else { return }
        lines = changed
        if layout.sort != nil { order() }
        fill()
    }

    /// Puts the rows of each group in order. Only when a place differs is the table told; the selection goes with its rows.
    private func order(isFirst: Bool = false) {
        var isOther = isFirst
        for group in groups {
            let known = group.group.rows.map { lines[$0] ?? ProcessStatisticLine(id: $0) }
            let new = layout.ordered(known).compactMap { nodes[$0.id] }
            if new != group.children { (group.children, isOther) = (new, true) }
        }
        guard isOther else { return }
        isArranging = true
        defer { isArranging = false }
        let chosen = table.selectedRowIndexes.compactMap { table.item(atRow: $0) as? Node }
        table.reloadData()
        for group in groups {
            if layout.folded.contains(group.group) { table.collapseItem(group) } else { table.expandItem(group) }
        }
        table.selectRowIndexes(IndexSet(chosen.map { table.row(forItem: $0) }.filter { $0 >= 0 }), byExtendingSelection: false)
    }

    private func fill() {
        table.enumerateAvailableRowViews { view, place in
            guard let node = table.item(atRow: place) as? Node else { return }
            for (n, column) in ProcessStatisticColumn.allCases.enumerated() {
                (view.view(atColumn: n) as? ProcessStatisticCell)?.show(content(node, column), look)
            }
            (view as? ProcessStatisticRowView)?.show(spoken(node), look, isGroup: node.statistic == nil)
        }
    }

    private func line(_ node: Node) -> ProcessStatisticLine? { node.statistic.map { lines[$0] ?? ProcessStatisticLine(id: $0) } }
    private func content(_ node: Node, _ column: ProcessStatisticColumn) -> ProcessStatisticCellContent {
        line(node).map { ProcessStatisticCellContent($0, column) } ?? ProcessStatisticCellContent(node.group, column)
    }
    private func spoken(_ node: Node) -> String {
        guard let line = line(node) else { return "\(node.group.title), group" }
        let value = ProcessStatisticCellContent(line, .value)
        return "\(line.id.words.title), \(value.spoken ?? value.text)"
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? Node)?.children.count ?? groups.count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? Node)?.children ?? groups)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.statistic == nil }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node, let tableColumn, let column = ProcessStatisticColumn(rawValue: tableColumn.identifier.rawValue) else { return nil }
        let cell = table.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? ProcessStatisticCell ?? ProcessStatisticCell(column)
        cell.show(content(node, column), look)
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let view = ProcessStatisticRowView()
        if let node = item as? Node { view.show(spoken(node), look, isGroup: node.statistic == nil) }
        return view
    }

    func outlineViewItemDidExpand(_ notification: Notification) { folded(notification, false) }
    func outlineViewItemDidCollapse(_ notification: Notification) { folded(notification, true) }
    private func folded(_ notification: Notification, _ isFolded: Bool) {
        guard !isArranging, let node = notification.userInfo?["NSObject"] as? Node else { return }
        if isFolded { layout.folded.insert(node.group) } else { layout.folded.remove(node.group) }
        keep(layout)
    }

    // MARK: sort

    func outlineView(_ outlineView: NSOutlineView, didClick tableColumn: NSTableColumn) {
        if let column = ProcessStatisticColumn(rawValue: tableColumn.identifier.rawValue) { sort(.after(layout.sort, click: column)) }
    }

    func sort(_ new: ProcessStatisticsLayout.Sort?) {
        guard new != layout.sort else { return }
        layout.sort = new
        keep(layout)
        order()
        markHeader()
    }

    private func markHeader() {
        for (c, column) in zip(table.tableColumns, ProcessStatisticColumn.allCases) {
            let sort = layout.sort.flatMap { $0.column == column ? $0 : nil }
            c.headerCell.state = sort == nil ? .off : .on
            c.headerCell.stringValue = column.title + (sort.map { $0.ascending ? " \u{2191}" : " \u{2193}" } ?? "")
            c.headerCell.setAccessibilityLabel(column.title + ", " + (sort.map { $0.ascending ? "sorted ascending" : "sorted descending" } ?? "not sorted"))
        }
        table.headerView?.needsDisplay = true
    }

    // MARK: look and widths

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessStatisticsLook(generation: generation)
        applyLook()
        fill()
    }

    private func applyLook() {
        table.rowHeight = look.rowHeight
        table.indentationPerLevel = look.indent
        table.backgroundColor = look.background
        table.gridColor = look.line
        scroll.backgroundColor = look.background
        if table.headerView?.frame.height != look.headerHeight {
            table.headerView?.frame.size.height = look.headerHeight
            scroll.tile()
        }
        table.headerView?.needsDisplay = true
        share()
    }

    /// The longest name; a rate with its mark; a count of nine digits.
    /// In whole points, as `widths` rounds down. Measured at the smallest text size, where letters are widest for their size.
    static func leastWidth(_ column: ProcessStatisticColumn) -> CGFloat {
        let least: CGFloat = switch column {
        case .property: 159   // on a screen with one pixel per point a text is up to a point wider
        case .value: 87
        default: 83
        }
        return sz(least).rounded(.up)
    }

    /// The columns share the width of the window.
    private func share() {
        let was = isArranging
        isArranging = true
        defer { isArranging = was }
        room.share(table.tableColumns) { giveWidths() }
    }
    private lazy var room = ProcessColumnRoom(scroll.contentView)
    /// #3395: as in `PlainListController`.
    @objc private func roomChanged() {
        if !isDragged(), room.isKnown(table.tableColumns) { share() }
    }
    lazy var isDragged: () -> Bool = { [weak table] in (table?.headerView?.resizedColumn ?? -1) >= 0 }

    /// What the shares are parts of. Columns wider than the window are parts of all of it: a scroll bar that comes or goes moves none.
    private func whole(isWide: Bool) -> CGFloat { isWide ? scroll.frame.width : scroll.contentView.bounds.width }

    private func giveWidths() {
        let least = ProcessStatisticColumn.allCases.map(Self.leastWidth)
        let widths = ProcessStatisticsLayout.widths(layout.shares, in: whole(isWide: layout.isWide), least: least, isWide: layout.isWide)
        for (c, (width, least)) in zip(table.tableColumns, zip(widths, least)) {
            if c.minWidth != least { c.minWidth = least }
            if c.width != width { c.width = width }
        }
    }

    func outlineViewColumnDidResize(_ notification: Notification) {
        guard !isArranging else { return }
        room.keep(table.tableColumns)
        let isWide = table.tableColumns.reduce(0) { $0 + $1.width } > scroll.contentView.bounds.width, width = whole(isWide: isWide)
        guard width > 0 else { return }
        (layout.shares, layout.wasWide) = (table.tableColumns.map { min(Double($0.width / width), 4) }, isWide)
        keep(layout)
    }

    // MARK: copy

    private func selected() -> [Node] { table.selectedRowIndexes.compactMap { table.item(atRow: $0) as? Node } }

    private func text(_ node: Node) -> String {
        guard let line = line(node) else { return node.group.title }
        return ProcessStatisticColumn.allCases.map { $0.text(line) ?? ProcessCellContent.dash }.joined(separator: "\t")
    }

    private func copy(_ rows: [Node]) { put(rows.map(text)) }
    private func copyAll() {
        put([ProcessStatisticColumn.allCases.map(\.title).joined(separator: "\t")] + groups.flatMap { [$0] + $0.children }.map(text))
    }
    private func put(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    /// `row` and `column` under the pointer; -1: none.
    func menu(row: Int, column: Int) -> NSMenu {
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu(), rows = selected()
        menu.autoenablesItems = false
        func add(_ title: String, to menu: NSMenu, isOn: Bool = false, isEnabled: Bool = true, _ run: @escaping () -> Void) {
            let item = ProcessMenuItem(title: title, run: run)
            item.state = isOn ? .on : .off
            item.isEnabled = isEnabled
            menu.addItem(item)
        }
        add("Copy", to: menu, isEnabled: !rows.isEmpty) { [weak self] in self?.copy(rows) }
        if ProcessStatisticColumn.allCases.indices.contains(column) {
            let column = ProcessStatisticColumn.allCases[column]
            add("Copy \"\(column.title)\"", to: menu, isEnabled: !rows.isEmpty) { [weak self] in
                self?.put(rows.compactMap { node in
                    guard let self, let line = self.line(node) else { return nil }
                    return column.text(line) ?? ProcessCellContent.dash
                })
            }
        }
        add("Copy All", to: menu) { [weak self] in self?.copyAll() }
        menu.addItem(.separator())
        let item = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: ""), below = NSMenu()
        below.autoenablesItems = false
        add("Usual Order", to: below, isOn: layout.sort == nil) { [weak self] in self?.sort(nil) }
        for column in ProcessStatisticColumn.allCases {
            add(column.title, to: below, isOn: layout.sort?.column == column) { [weak self] in
                self?.sort(.init(column: column, ascending: column == .property))
            }
        }
        item.submenu = below
        menu.addItem(item)
        return menu
    }
}

final class ProcessStatisticsTable: NSOutlineView {
    var onCopy: (() -> Void)?, onMenu: ((_ row: Int, _ column: Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let place = convert(event.locationInWindow, from: nil)
        return onMenu?(row(at: place), column(at: place))
    }

    @objc func copy(_ sender: Any?) { onCopy?() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, !event.isARepeat {
            if ProcessNSTableView.isCommand("c", event) { onCopy?(); return true }
            if ProcessNSTableView.isCommand("a", event) { selectAll(nil); return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func makeView(withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        let view = super.makeView(withIdentifier: identifier, owner: owner)
        if identifier == NSOutlineView.disclosureButtonIdentifier { view?.toolTip = "Fold or open this group (Left and Right arrow)" }
        return view
    }
}

final class ProcessStatisticRowView: NSTableRowView {
    private var look: ProcessStatisticsLook?, isGroup = false, spoken = ""

    func show(_ spoken: String, _ look: ProcessStatisticsLook, isGroup: Bool) {
        if self.look?.generation != look.generation || self.isGroup != isGroup {
            (self.look, self.isGroup) = (look, isGroup)
            needsDisplay = true
        }
        guard spoken != self.spoken else { return }
        self.spoken = spoken
        setAccessibilityLabel(spoken)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard let look else { return }
        (isGroup ? look.raised : look.background).setFill()
        bounds.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard let look else { return }
        look.raised.setFill()
        bounds.fill()
        look.mark.setFill()
        NSRect(x: 0, y: 0, width: sz(3), height: bounds.height).fill()
    }

    /// The texts keep the theme's colours on a selected row.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

final class ProcessStatisticCell: NSView {
    let label = NSTextField(labelWithString: "")
    private(set) var content: ProcessStatisticCellContent?
    private let column: ProcessStatisticColumn
    private var look: ProcessStatisticsLook?

    init(_ column: ProcessStatisticColumn) {
        self.column = column
        super.init(frame: .zero)
        identifier = .init(column.rawValue)
        label.alignment = column == .property ? .left : .right
        label.lineBreakMode = .byTruncatingTail
        label.allowsExpansionToolTips = true
        addSubview(label)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ new: ProcessStatisticCellContent, _ look: ProcessStatisticsLook) {
        let old = content, isRestyled = self.look?.generation != look.generation
        guard new != old || isRestyled else { return }
        content = new
        self.look = look
        if isRestyled || new.tone != old?.tone {
            label.font = new.tone == .bold ? look.bold : column == .property ? look.font : look.digits
            label.textColor = switch new.tone {
            case .plain, .bold: look.text
            case .dim: look.dim
            case .above: look.above
            case .below: look.below
            }
            needsLayout = true
        }
        if label.stringValue != new.text { label.stringValue = new.text }
        if label.toolTip != new.hint { label.toolTip = new.hint }
        label.setAccessibilityLabel(new.spoken)
        if old?.hint != new.hint { label.setAccessibilityHelp(new.hint) }
    }

    override func layout() {
        super.layout()
        guard let look else { return }
        let height = label.intrinsicContentSize.height, left = column == .property ? 0 : look.gap
        label.frame = NSRect(x: left, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - left - look.gap, 0), height: height)
    }
}
