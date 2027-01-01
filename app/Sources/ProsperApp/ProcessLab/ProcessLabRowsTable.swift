import AppKit
import SwiftUI

/// #3485: a table of many rows that are made only for what is on screen: the texts of a library, and who uses what.
struct ProcessLabRowsColumn {
    let id: String, title: String, hint: String, least: CGFloat, usual: CGFloat
    var isWide = false, isSortable = false
}

@MainActor
protocol ProcessLabRowsSource: AnyObject {
    var rowColumns: [ProcessLabRowsColumn] { get }
    var rowsVoice: String { get }
    var rowCount: Int { get }
    /// Another number whenever the rows are others.
    var rowsTurn: Int { get }
    var rowSort: (column: String, isUp: Bool)? { get }
    func rowText(_ row: Int, _ column: String) -> ProcessLabHitCell.Text
    func rowSpoken(_ row: Int) -> String
    func clickRowColumn(_ column: String)
    /// false: nothing can be done with it.
    func openRow(_ row: Int) -> Bool
    func copyRows(_ rows: IndexSet)
    /// `present` shows a sheet over the window of the table.
    func rowMenu(_ rows: IndexSet, present: @escaping (NSWindow) -> Void) -> [NSMenuItem]
    /// #3530: which rows are on screen, whenever that changes.
    func rowsSeen(_ rows: Range<Int>)
}
extension ProcessLabRowsSource { func rowsSeen(_ rows: Range<Int>) {} }

struct ProcessLabRowsView: NSViewRepresentable {
    let source: any ProcessLabRowsSource
    let turn: Int
    /// ThemeStore.generation
    let generation: Int
    /// #3525: another number when rows came behind the others, or cells have other texts. What is chosen and the place stay.
    var more = 0
    var made: (ProcessLabRowsPane) -> Void = { _ in }

    func makeNSView(context: Context) -> ProcessLabRowsPane {
        let pane = ProcessLabRowsPane(source)
        made(pane)
        return pane
    }
    func updateNSView(_ view: ProcessLabRowsPane, context: Context) {
        view.look(at: generation)
        view.show(turn, more: more)
    }
}

final class ProcessLabRowsPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var source: (any ProcessLabRowsSource)?
    private let columns: [ProcessLabRowsColumn]
    private var look = ProcessTableLook(generation: -1), turn: Int?, more = 0
    /// Shows a sheet; a test takes it instead.
    var present: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.beginSheet($0) }

    override var isFlipped: Bool { true }

    init(_ source: any ProcessLabRowsSource) {
        self.source = source
        columns = source.rowColumns
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 200))
        for column in columns {
            let one = NSTableColumn(identifier: .init(column.id))
            one.headerCell = ProcessHeaderCell(textCell: column.title)
            one.headerToolTip = column.hint
            one.resizingMask = column.isWide ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            (one.minWidth, one.width) = (sz(column.least), sz(column.usual))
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
        table.setAccessibilityLabel(source.rowsVoice)
        (table.dataSource, table.delegate, table.target) = (self, self, self)
        table.doubleAction = #selector(doubleClicked)
        table.onCopy = { [weak self] in self.map { $0.source?.copyRows($0.table.selectedRowIndexes) } }
        table.onMenu = { [weak self] row, _ in self?.menu(row: row) }
        table.onOpen = { [weak self] _ in
            guard let self, table.selectedRowIndexes.count == 1 else { return false }
            return self.source?.openRow(table.selectedRow) ?? false
        }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(tellSeen), name: name, object: scroll.contentView)
        }
        applyLook()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scroll.frame = bounds
    }

    @objc private func tellSeen() {
        let part = table.rows(in: table.visibleRect)
        source?.rowsSeen(part.length > 0 ? part.location..<part.location + part.length : 0..<0)
    }

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessTableLook(generation: generation)
        applyLook()
        renew()
    }
    /// The rows are the same, and what they say may be new. A cell that says the same is not touched.
    func renew() {
        table.enumerateAvailableRowViews { view, row in
            (view as? ProcessRowView)?.show(source?.rowSpoken(row) ?? "", look)
            for (n, column) in columns.enumerated() where n < view.numberOfColumns {
                if let source { (view.view(atColumn: n) as? ProcessLabHitCell)?.show(source.rowText(row, column.id), look) }
            }
        }
    }
    private func applyLook() {
        table.rowHeight = look.rowHeight
        (table.backgroundColor, scroll.backgroundColor) = (look.background, look.background)
        table.headerView?.frame.size.height = look.headerHeight
        for (own, column) in zip(table.tableColumns, columns) { own.minWidth = sz(column.least) }
        scroll.tile()
        table.headerView?.needsDisplay = true
    }

    func show(_ new: Int, more: Int = 0) {
        let hasMore = more != self.more
        self.more = more
        guard new != turn else {
            if hasMore {
                // At once: new rows would come in slowly, again with each piece.
                NSAnimationContext.runAnimationGroup { context in
                    (context.duration, context.allowsImplicitAnimation) = (0, false)
                    table.noteNumberOfRowsChanged()
                }
                renew()
            }
            return
        }
        turn = new
        let sort = source?.rowSort
        for (own, column) in zip(table.tableColumns, columns) {
            let isIt = sort?.column == column.id
            own.headerCell.stringValue = column.title + (isIt ? sort?.isUp == true ? " \u{25B2}" : " \u{25BC}" : "")
            own.headerCell.state = isIt ? .on : .off
        }
        table.headerView?.needsDisplay = true
        table.deselectAll(nil)
        table.reloadData()
        table.tile()
        if table.numberOfRows > 0 { table.scrollRowToVisible(0) }
        // Not while SwiftUI draws: who hears it may publish.
        DispatchQueue.main.async { [weak self] in self?.tellSeen() }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { source?.rowCount ?? 0 }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = ProcessRowView()
        view.show(source?.rowSpoken(row) ?? "", look)
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let source, let column = tableColumn?.identifier.rawValue else { return nil }
        let cell = table.makeView(withIdentifier: ProcessLabHitCell.name, owner: nil) as? ProcessLabHitCell ?? ProcessLabHitCell()
        cell.show(source.rowText(row, column), look)
        return cell
    }
    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        let id = tableColumn.identifier.rawValue
        if columns.contains(where: { $0.id == id && $0.isSortable }) { source?.clickRowColumn(id) }
    }

    @objc private func doubleClicked() { if table.clickedRow >= 0 { _ = source?.openRow(table.clickedRow) } }

    func menu(row: Int) -> NSMenu {
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.items = source?.rowMenu(table.selectedRowIndexes, present: { [weak self] sheet in
            if let self, let window { present(sheet, window) }
        }) ?? []
        return menu
    }
}

/// In place of the rows while a library was not looked through: what there is to do, how far it is, or why there is nothing.
struct ProcessLabUsesOffer: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let state: ProcessLabUses.State, size: String, isOver: Bool
    let begin: () -> Void, stop: () -> Void

    static func words(_ state: ProcessLabUses.State, isOver: Bool) -> String {
        switch state {
        case .reading(let progress): progress.words
        case .failed(let words): words
        case .stopped: isOver ? "It was stopped, and the program is no longer open." : "Stopped. Nothing of it was kept."
        case .never, .there: isOver ? "This file was not looked through while the program was open." : "This file was not looked through yet. Its texts, and who uses them, are found in one go."
        }
    }

    var body: some View {
        VStack(spacing: sz(10)) {
            Text(verbatim: Self.words(state, isOver: isOver)).monospacedDigit().font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center)
            if case .reading = state {
                ProcessButton(title: "Stop", action: stop).help("Ends the reading and keeps nothing of it")
            } else if !isOver {
                ProcessButton(title: "Look Through (\(size))", action: begin).help("Reads the code and data of this file once. Nothing is written to the disk.")
            }
        }
        .padding(sz(20)).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
