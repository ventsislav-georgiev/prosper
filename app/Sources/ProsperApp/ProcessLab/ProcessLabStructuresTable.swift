import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3453: the tree: a column for the fields and one for each address. Rows are made when they are seen; their values come from
/// the model, which is told which they are.
struct ProcessLabStructuresTable: NSViewRepresentable {
    let model: ProcessLabStructures
    /// ThemeStore.generation
    let generation: Int

    func makeNSView(context: Context) -> ProcessLabStructuresPane { ProcessLabStructuresPane(model) }
    func updateNSView(_ view: ProcessLabStructuresPane, context: Context) { view.look(at: generation) }
}

final class ProcessLabStructuresPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    static let fields = NSUserInterfaceItemIdentifier("fields")
    static let fieldsWidth: (least: CGFloat, usual: CGFloat) = (200, 310), valueWidth: (least: CGFloat, usual: CGFloat) = (110, 230)

    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var model: ProcessLabStructures?
    private var look = ProcessTableLook(generation: -1)
    private var shown: [ProcessLabObject] = []
    /// For the test: rows that were made.
    private(set) var made = 0

    override var isFlipped: Bool { true }

    init(_ model: ProcessLabStructures) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        let first = NSTableColumn(identifier: Self.fields)
        first.headerCell = ProcessHeaderCell(textCell: "Field")
        (first.minWidth, first.width) = (sz(Self.fieldsWidth.least), sz(Self.fieldsWidth.usual))
        table.addTableColumn(first)
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.cornerView = nil
        table.setAccessibilityLabel("Fields")
        (table.dataSource, table.delegate, table.target) = (self, self, self)
        (table.action, table.doubleAction) = (#selector(clicked), #selector(doubleClicked))
        table.onCopy = { [weak self] in self.map { _ = $0.model?.copy($0.table.selectedRowIndexes) } }
        table.onOpen = { [weak self] _ in self?.press() ?? false }
        table.onBranchKey = { [weak self] in self?.branch(open: $0) ?? false }
        table.onDelete = { [weak self] in
            guard let self, let model = self.model else { return }
            let ids = model.ids(table.selectedRowIndexes)
            if !ids.isEmpty { model.delete(ids) }
        }
        table.onMenu = { [weak self] row, column in self?.menu(row, column) }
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
        model.onRows = { [weak self] in self?.reload() }
        model.onValues = { [weak self] in self?.fill() }
        model.onReveal = { [weak self] in self?.reveal($0) }
        applyLook()
        reload()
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
        head()
        fill()
    }
    private func applyLook() {
        table.rowHeight = look.rowHeight
        (table.backgroundColor, scroll.backgroundColor) = (look.background, look.background)
        table.headerView?.frame.size.height = look.headerHeight
        for column in table.tableColumns {
            column.minWidth = sz(column.identifier == Self.fields ? Self.fieldsWidth.least : Self.valueWidth.least)
            column.width = max(column.width, column.minWidth)
        }
        scroll.tile()
        table.headerView?.needsDisplay = true
    }

    // MARK: rows and columns

    private static func id(_ object: ProcessLabObject) -> NSUserInterfaceItemIdentifier { .init("object \(object.id)") }

    private func reload() {
        guard let model else { return }
        let chosen = model.ids(table.selectedRowIndexes), new = model.ordered
        if new.map(\.id) != shown.map(\.id) {
            let widths = Dictionary(table.tableColumns.map { ($0.identifier, $0.width) }, uniquingKeysWith: { first, _ in first })
            for column in table.tableColumns.dropFirst() { table.removeTableColumn(column) }
            for object in new {
                let column = NSTableColumn(identifier: Self.id(object))
                column.headerCell = ProcessHeaderCell(textCell: "")
                (column.minWidth, column.width) = (sz(Self.valueWidth.least), widths[column.identifier] ?? sz(Self.valueWidth.usual))
                table.addTableColumn(column)
            }
        }
        shown = new
        head()
        table.reloadData()
        // A field can stand in many rows, and rows come and go above it.
        if !chosen.isEmpty { table.selectRowIndexes(IndexSet((0..<model.fieldRows).filter { model.row($0)?.id.fields.last.map(chosen.contains) == true }), byExtendingSelection: false) }
        // Not while SwiftUI draws: the model publishes.
        DispatchQueue.main.async { [weak self] in self?.tell() }
    }

    /// #3472: the row of a found way.
    private func reveal(_ row: Int) {
        guard row >= 0, row < table.numberOfRows else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    /// The names of the addresses, with their group when there are several.
    private func head() {
        guard let model else { return }
        for (object, column) in zip(shown, table.tableColumns.dropFirst()) {
            let group = model.groups.count > 1 ? model.groupName(object.group) + ": " : ""
            column.headerCell.stringValue = group + model.title(object)
            column.headerToolTip = column.headerCell.stringValue
        }
        table.headerView?.needsDisplay = true
    }

    private func fill() {
        guard let model else { return }
        table.enumerateAvailableRowViews { view, row in
            (view as? ProcessRowView)?.show(model.spoken(row), self.look)
            for n in 0..<min(view.numberOfColumns, self.shown.count + 1) { (view.view(atColumn: n) as? ProcessLabStructureCell)?.show(self.content(row, n), self.look) }
        }
    }

    func content(_ number: Int, _ column: Int) -> ProcessLabStructureCell.Content {
        guard let model else { return .init() }
        guard let row = model.row(number) else { return column == 0 ? .init(text: model.tailText) : .init() }
        guard column > 0 else {
            let title = ProcessLabStructures.title(row, locale: model.locale), triangle = !model.canOpen(row) ? "" : row.isOpen ? ProcessLabStructureCell.open : ProcessLabStructureCell.closed
            return .init(text: "\(title.offset)  \(title.name)  ", tail: title.type, triangle: triangle, depth: row.depth - 1)
        }
        guard shown.indices.contains(column - 1) else { return .init() }
        let cell = model.cell(row, shown[column - 1])
        return .init(text: cell.text, kind: cell.kind, mark: cell.mark, isChanged: cell.isChanged, isDim: cell.isDim, hint: cell.hint)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { model?.rowCount ?? 0 }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        made += 1
        let view = ProcessRowView()
        view.show(model?.spoken(row) ?? "", look)
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn.flatMap({ table.tableColumns.firstIndex(of: $0) }) else { return nil }
        let cell = table.makeView(withIdentifier: ProcessLabStructureCell.name, owner: nil) as? ProcessLabStructureCell ?? ProcessLabStructureCell()
        cell.show(content(row, column), look)
        return cell
    }

    // MARK: keys and clicks

    /// Return on one row: opens a pointer, or takes the next bytes on the last row.
    private func press() -> Bool {
        guard let model, table.selectedRowIndexes.count == 1 else { return false }
        return open(table.selectedRow, model)
    }
    @discardableResult
    private func open(_ row: Int, _ model: ProcessLabStructures) -> Bool {
        if row >= model.fieldRows, model.tail == .more { return model.more() != nil }
        guard let one = model.row(row), model.canOpen(one) else { return false }
        model.toggle(row)
        return true
    }
    private func branch(open: Bool) -> Bool {
        guard let model, table.selectedRowIndexes.count == 1, let row = model.row(table.selectedRow), model.canOpen(row), row.isOpen != open else { return false }
        model.toggle(table.selectedRow)
        return true
    }
    @objc private func clicked() {
        guard let model, table.clickedRow >= 0, let event = NSApp.currentEvent else { return }
        if table.clickedRow >= model.fieldRows { open(table.clickedRow, model) } else if table.clickedColumn == 0, let row = model.row(table.clickedRow) {
            let x = table.convert(event.locationInWindow, from: nil).x
            if ProcessLabStructureCell.triangleArea(depth: row.depth - 1, look).contains(x) { open(table.clickedRow, model) }
        }
    }
    /// Beside the triangle, which a double click has pressed twice.
    @objc private func doubleClicked() {
        guard let model, let row = model.row(table.clickedRow), let event = NSApp.currentEvent else { return }
        let x = table.convert(event.locationInWindow, from: nil).x
        if table.clickedColumn == 0, ProcessLabStructureCell.triangleArea(depth: row.depth - 1, look).contains(x) { return }
        if model.canOpen(row) { open(table.clickedRow, model) } else if table.clickedColumn == 0 { model.ask(.fields(model.ids([table.clickedRow]))) }
    }

    func menu(_ row: Int, _ column: Int) -> NSMenu? {
        guard let model else { return nil }
        if row >= 0, row < model.fieldRows, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let rows = row >= 0 && row < model.fieldRows ? table.selectedRowIndexes : []
        return model.rowMenu(rows, column > 0 && column <= shown.count ? shown[column - 1].id : nil)
    }

    // MARK: on screen

    @objc private func tell() {
        guard let model, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        let seen = table.rows(in: table.visibleRect)
        model.show(seen.length > 0 ? seen.location..<seen.location + seen.length : 0..<0)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tell()
    }
}

/// One field, or one value with its mark: a sign and a ground of its own.
final class ProcessLabStructureCell: NSView {
    struct Content: Equatable {
        var text = "", kind = "", tail = "", triangle = "", depth = 0, mark = ProcessLabStructures.Mark.none, isChanged = false, isDim = false, hint = ""
    }
    static let name = NSUserInterfaceItemIdentifier("process-lab.structure")
    static let within = "\u{2260}", between = "\u{25C6}", changed = "\u{25CF}", open = "\u{25BE}", closed = "\u{25B8}"
    let label = NSTextField(labelWithString: "")
    private(set) var shown: Content?
    private(set) var fill: NSColor?
    private var generation: Int?, triangle = NSTextField(labelWithString: ""), left: CGFloat = 0

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        identifier = Self.name
        label.lineBreakMode = .byTruncatingTail
        for text in [label, triangle] {
            text.setAccessibilityElement(false)        // the row says it
            addSubview(text)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    static func paint(_ mark: ProcessLabStructures.Mark, _ look: ProcessTableLook) -> ProcessRowPaint? {
        switch mark {
        case .none: nil
        case .within: look.paint(.highlightYellow)
        case .between: look.paint(.highlightPurple)
        }
    }
    static func triangleArea(depth: Int, _ look: ProcessTableLook) -> Range<CGFloat> {
        let from = look.gap + CGFloat(depth) * look.indent
        return from - look.gap..<from + look.indent
    }

    func show(_ new: Content, _ look: ProcessTableLook) {
        guard new != shown || generation != look.generation else { return }
        (shown, generation, needsLayout, needsDisplay) = (new, look.generation, true, true)
        let paint = Self.paint(new.mark, look), ink = paint?.text ?? look.text, dim = paint?.dim ?? look.dim
        fill = paint?.fill
        let isStrong = new.isChanged || new.mark == .between
        let font = isStrong ? NSFont.monospacedDigitSystemFont(ofSize: look.digits.pointSize, weight: .semibold) : look.digits
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        func part(_ text: String, _ color: NSColor) -> NSAttributedString { NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]) }
        let text = NSMutableAttributedString()
        switch new.mark {
        case .none: break
        case .within: text.append(part(Self.within + " ", ink))
        case .between: text.append(part(Self.between + " ", ink))
        }
        if new.isChanged { text.append(part(Self.changed + " ", paint == nil ? look.mark : ink)) }
        text.append(part(new.text, new.isDim ? dim : ink))
        if !new.tail.isEmpty { text.append(part(new.tail, dim)) }
        // #3567: last, so that it is what is cut; the tip has it whole.
        if !new.kind.isEmpty { text.append(NSAttributedString(string: "  " + new.kind, attributes: [.font: look.digits, .foregroundColor: dim, .paragraphStyle: style])) }
        label.attributedStringValue = text
        (triangle.stringValue, triangle.font, triangle.textColor) = (new.triangle, look.digits, look.text)
        left = new.tail.isEmpty && new.triangle.isEmpty ? 0 : CGFloat(new.depth) * look.indent + look.indent
        toolTip = new.hint.isEmpty ? new.text + new.tail : new.text + "\n" + new.hint
    }

    override func layout() {
        super.layout()
        let high = min(ceil(label.intrinsicContentSize.height), bounds.height), gap = sz(6), y = ((bounds.height - high) / 2).rounded()
        triangle.frame = NSRect(x: gap + max(left - sz(14), 0), y: y, width: sz(14), height: high)
        label.frame = NSRect(x: gap + left, y: y, width: max(bounds.width - 2 * gap - left, 0), height: high)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let fill else { return }
        fill.setFill()
        bounds.insetBy(dx: 1, dy: 1).fill()
    }
}
