import AppKit
import ProsperEngineKernel
import StatsCore
import SwiftUI

/// #3022: the Process Inspector's table. AppKit's, because a SwiftUI Table takes 23 to 381 ms for a refresh (#2996).
struct ProcessTableView: NSViewRepresentable {
    let model: ProcessInspectorModel
    /// ThemeStore.generation: a new theme, size or contrast changes the look in place, so selection and scroll stay.
    let generation: Int

    func makeCoordinator() -> ProcessTableController { ProcessTableController(model: model) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }
    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.look(at: generation) }
}

/// Colours, fonts and sizes, resolved once per theme and not per cell. All text stands on the solid card colours,
/// where every theme's text is readable (ThemeContrastTests) and Increase Contrast checks its own.
@MainActor
struct ProcessTableLook {
    let generation: Int
    let text = NSColor(Neon.textPrimary), dim = NSColor(Neon.textSecondary)
    /// #3091: the fill of a row and what stands on it.
    let paints = ProcessRowPaint.all()
    let background = NSColor(Neon.card), raised = NSColor(Neon.cardHi), line = NSColor(Neon.stroke)
    let mark = NSColor(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue)
    let font = NSFont.systemFont(ofSize: sz(12)), digits = NSFont.monospacedDigitSystemFont(ofSize: sz(12), weight: .regular)
    /// #3543
    let bold = NSFont.systemFont(ofSize: sz(12), weight: .bold), boldDigits = NSFont.monospacedDigitSystemFont(ofSize: sz(12), weight: .bold)
    /// #3024: the second sign of a parent that does not fit a search: under Increase Contrast `dim` is `text`.
    let slanted = Self.slanted(.systemFont(ofSize: sz(12)))
    let slantedDigits = Self.slanted(.monospacedDigitSystemFont(ofSize: sz(12), weight: .regular))
    let rowHeight = sz(18), headerHeight = sz(24), totalHeight = sz(14), gap = sz(6), indent = sz(14), icon = sz(16)
    /// #3092: the colours of the graphs, on each ground a row can have.
    let inks: ProcessGraphInks

    init(generation: Int) {
        self.generation = generation
        inks = ProcessGraphInks(paints)
    }

    func paint(_ kind: ProcessRowKind?) -> ProcessRowPaint? { kind.flatMap { paints[$0] } }

    /// #3091: a row with a colour, and the ground of its held name: the fill and, selected, a mark at the left and an edge.
    fileprivate func fill(_ paint: ProcessRowPaint, isSelected: Bool, in bounds: NSRect) {
        paint.fill.setFill()
        bounds.fill()
        guard isSelected else { return }
        let edge = max(sz(1.5), 1)
        paint.text.setFill()
        for part in [NSRect(x: 0, y: 0, width: sz(5), height: bounds.height), NSRect(x: 0, y: 0, width: bounds.width, height: edge),
                     NSRect(x: 0, y: bounds.height - edge, width: bounds.width, height: edge)] { part.fill() }
    }

    private static func slanted(_ font: NSFont) -> NSFont {
        NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: font.pointSize) ?? font
    }
}

/// What one cell shows; a cell is touched only when this differs.
struct ProcessCellContent: Equatable {
    enum Branch { case none, open, closed }
    var text: String
    var hint: String?                       // why there is no number, or why it is not sure (#3198)
    var note: String?                       // #3089: what counts in the number that is there
    var depth = 0
    var branch = Branch.none
    var isDim = false                       // a parent that does not fit the search itself
    var icon: NSImage?                      // #3088: the name column only, set by the controller
    var kind: ProcessRowKind?               // #3091: the colour of its row, set by the controller
    var isBold = false                      // #3543: likewise

    static let dash = "\u{2013}"
    static let ownUser = geteuid()

    init(_ item: FlatRow, _ column: ProcessColumn, ownUser: uid_t = Self.ownUser, _ numbers: ProcessDigits = .plain) {
        let row = item.row, spec = column.spec
        isDim = !item.fits
        if let value = item.shown(column, numbers) {
            text = value
            hint = spec.unsure?(row)
            if hint == nil { note = item.note(column) }
            if column == .arguments, value.count > ProcessArgumentWords.inCell {       // #3233: the whole line is in the tip
                (text, note) = (String(value.prefix(ProcessArgumentWords.inCell)), value)
            }
        } else {
            text = spec.none
            if !text.isEmpty {
                hint = spec.missing(row, isOwn: row.userID == ownUser)
                if spec.number != nil { hint = hint.map(numbers.dress) }
            }
        }
        if column == .name {
            depth = item.depth
            branch = item.hasChildren ? (item.isOpen ? .open : .closed) : .none
        }
    }

    /// What VoiceOver says for the whole row.
    static func spoken(_ item: FlatRow, _ kind: ProcessRowKind? = nil, _ numbers: ProcessDigits = .plain) -> String {
        let row = item.row
        return "\(row.listedName), PID \(row.id.pid), CPU \(item.shown(.cpuOfMac, numbers) ?? "not known")" + (item.withHidden.map { ", \($0)" } ?? "")
            + (kind.flatMap { $0 == .notResponding ? nil : ", \($0.word)" } ?? "") + (item.isRuled ? ", hidden by the View menu, shown for a program below it" : item.fits ? "" : ", does not fit the search")
    }
}

// MARK: - The controller

@MainActor
final class ProcessTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = ProcessScrollView()
    let table = ProcessNSTableView()
    private(set) var shown: [FlatRow] = []
    /// Cells given another content by a refresh, for the test that no other cell is touched.
    private(set) var changedCells = 0
    /// #3117: how often a refresh had the header drawn again.
    private(set) var changedHeaders = 0
    /// How far the name column stands from its own place, so that it stays at the left edge while the table scrolls sideways.
    private var held: CGFloat = 0

    private let model: ProcessInspectorModel
    private let icons: ProcessIcons
    /// Selected processes that a search hides now; the selection has them again when they are shown.
    private var away: Set<ProcessIdentity> = []
    /// #3151: `init` is over; the place of the table before this one, until this one is in the window; it is where it belongs.
    private var isMade = false, coming: ProcessListPlace<ProcessIdentity>?, isPlaced = false
    private var isRefreshing = false
    private var look = ProcessTableLook(generation: -1)
    /// As the table has them now, left to right; during a drag it is ahead of the model.
    private var columns: [ProcessColumn] { table.tableColumns.compactMap { ProcessColumn(rawValue: $0.identifier.rawValue) } }
    private var isArranging = false
    /// #3124: fingers on the trackpad or the mouse on the scroll bar; a menu of the app is open.
    private var isScrolling = false, isInMenu = false
    /// #3231: where a choice with Shift began and how far it goes now: the programs, so a refresh moves neither. nil: by the choice.
    private var began: ProcessIdentity?, reached: ProcessIdentity?
    /// #3491: the rows chosen last, those side by side in one run.
    private var runs: [[ProcessIdentity]] = []
    private var isByKey = false

    init(model: ProcessInspectorModel, icons: ProcessIcons = ProcessIcons()) {
        self.model = model
        self.icons = icons
        super.init()
        let header = ProcessHeaderView(frame: table.headerView?.frame ?? .zero)
        header.onMenu = { [weak self] in self?.columnMenu(at: $0) }
        header.onHeldName = { [weak model] in model?.click(.name) }
        table.headerView = header
        arrangeColumns()
        table.columnAutoresizingStyle = .noColumnAutoresizing      // #3230: `shareName` gives the name what is left
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        header.onHeldWidth = { [weak self] in self?.table.tableColumn(withIdentifier: .init(ProcessColumn.name.rawValue))?.width = $0 }
        header.onHeldEnd = { [weak self] in self?.edgeLetGo() }
        header.onHeldFit = { [weak self] in self?.fitName() }
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.gridStyleMask = .solidVerticalGridLineMask
        table.cornerView = nil
        table.setAccessibilityLabel("Processes")
        table.dataSource = self
        table.delegate = self
        table.onBranchKey = { [weak self] open in self?.branchKey(open: open) ?? false }
        table.onRowKey = { [weak self] in self?.rowKey($0, extends: $1) ?? false }
        table.isQuiet = { [weak model] in model?.isAsking ?? false }
        table.onFind = { [weak model] in model?.find() }
        table.onRefresh = { [weak model] in if model?.isAsking == false { model?.refreshNow() } }
        table.onTab = { [weak model] in model?.tab(from: .table, back: $0) ?? false }
        table.onPause = { [weak model] in model?.togglePause() }
        table.onEndKey = { [weak model] force in
            guard let actions = model?.actions, !actions.selected.isEmpty else { return false }
            actions.ask(force: force, actions.selected)
            return true
        }
        table.onMenu = { [weak self] in self?.menu(at: $0, column: self?.column(at: $1) ?? -1) }
        table.onCopy = { [weak self] in self?.copySelected() }
        table.onFinder = { [weak model] in model.map { $0.actions.showInFinder($0.actions.selected) } ?? false }
        table.onOpen = { [weak model] in model.map { $0.actions.openProperties($0.actions.selected) } }     // #3122
        table.target = self
        table.doubleAction = #selector(openClicked)
        model.actions.giveKeys = { [weak self] in self?.takeKeys(pick: false) }
        model.actions.pick = { [weak self] in self?.pick($0) }
        model.actions.pickAll = { [weak self] in self?.pickAll($0) }        // #3441
        model.focusTable = { [weak self] in self?.takeKeys(pick: $0) }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(holdName), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(roomChanged), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        applyLook()
        icons.onCome = { [weak self] in self?.fillIcons() }
        model.onScreen = { [weak self] in self?.onScreen() ?? [] }
        model.onChange = { [weak self] in self?.refresh() }
        model.onNew = { [weak self] in self?.goTo(new: $0) }
        table.onTouch = { [weak model] in model?.touch() }
        for (name, body) in [(NSScrollView.willStartLiveScrollNotification, #selector(scrollBegins)), (NSScrollView.didLiveScrollNotification, #selector(scrollGoesOn)),
                             (NSScrollView.didEndLiveScrollNotification, #selector(scrollEnds))] {
            NotificationCenter.default.addObserver(self, selector: body, name: name, object: scroll)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(menuOpens), name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(menuCloses), name: NSMenu.didEndTrackingNotification, object: nil)
        model.onColours = { [weak self] in self?.fillCells() }
        model.onColumns = { [weak self] in
            if self?.arrangeColumns() == true { self?.sizeColumns() }
        }
        model.onWidths = { [weak self] in self?.sizeColumns() }
        away = Set(model.actions.selected)          // #3149: this table is made anew at each change of tab
        coming = model.listPlace
        refresh()
        isMade = true
        table.onCome = { [weak self] in
            guard let self else { return }
            let id = self.model.takeWanted(), place = self.coming
            self.coming = nil
            self.isPlaced = true
            guard id != nil || place != nil else { return }
            table.window?.contentView?.layoutSubtreeIfNeeded()          // it has its height, so the row can be scrolled to
            // #3151: where the list was before the other tab, unless the person asked for another row meanwhile.
            if let place { table.scroll(to: place, rows: Dictionary(self.shown.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })) }
            if let id { pick(id) }
            if let all = self.model.takeWantedAll() { pickAll(all) }        // #3441
        }
    }

    // MARK: columns (#3087)

    /// Takes away, adds and moves what differs from the model; the other columns, the rows and their cells stay.
    /// true: a column came or went.
    @discardableResult
    private func arrangeColumns() -> Bool {
        isArranging = true
        defer { isArranging = false }
        let wanted = model.columns, before = Set(columns)
        for c in table.tableColumns where !wanted.contains(where: { $0.rawValue == c.identifier.rawValue }) { table.removeTableColumn(c) }
        for (place, column) in wanted.enumerated() {
            let id = NSUserInterfaceItemIdentifier(column.rawValue), spec = column.spec
            let now = table.column(withIdentifier: id)
            guard now < 0 else {
                if now != place { table.moveColumn(now, toColumn: place) }
                continue
            }
            let c = NSTableColumn(identifier: id)
            c.headerCell = ProcessHeaderCell(textCell: spec.title)
            c.headerCell.alignment = spec.isText ? .left : .right
            c.resizingMask = .userResizingMask
            table.addTableColumn(c)
            if table.numberOfColumns - 1 != place { table.moveColumn(table.numberOfColumns - 1, toColumn: place) }
        }
        return before != Set(wanted)
    }

    /// #3090: AppKit asks with -1 whether the drag may begin. The name stays the first.
    func tableView(_ tableView: NSTableView, shouldReorderColumn columnIndex: Int, toColumn newColumnIndex: Int) -> Bool {
        columnIndex > 0 && newColumnIndex != 0
    }

    /// The person dragged a header. Where the model has other columns by now, or the name would not be the first, the model wins.
    func tableViewColumnDidMove(_ notification: Notification) {
        guard !isArranging else { return }
        let dragged = columns
        if dragged.first == .name, Set(dragged) == Set(model.columns) { model.show(dragged) }
        if columns != model.columns, arrangeColumns() { sizeColumns() }
    }

    /// The right click on the header; `place`: the column under the pointer, none past the last one. #3090: every column
    /// stands once, under its group.
    func columnMenu(at place: Int) -> NSMenu? {
        guard !model.isAsking else { return nil }
        let menu = Self.menu(), shown = columns
        func add(_ title: String, to menu: NSMenu, isOn: Bool = false, isEnabled: Bool = true,
                 run: @escaping (ProcessInspectorModel) -> Void) {
            let item = ProcessMenuItem(title: title) { [weak model] in
                if let model { run(model) }
            }
            item.state = isOn ? .on : .off
            item.isEnabled = isEnabled
            menu.addItem(item)
        }
        func addMenu(_ title: String, to menu: NSMenu) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), below = Self.menu()
            item.submenu = below
            menu.addItem(item)
            return below
        }
        if shown.indices.contains(place) {
            let column = shown[place]
            add("Hide \(column.spec.name)", to: menu, isEnabled: column != .name) { $0.setShown(column, false) }
            menu.addItem(.separator())
        }
        for group in ProcessColumnGroup.allCases {
            let below = addMenu(group.rawValue, to: menu)
            for column in group.columns {
                let isShown = shown.contains(column)
                add(column.spec.name, to: below, isOn: isShown, isEnabled: column != .name) { $0.setShown(column, !isShown) }
            }
        }
        menu.addItem(.separator())
        add("Choose Columns\u{2026}", to: menu) { $0.choice.openChooser() }
        menu.addItem(model.choice.ownSets.menu(isOn: { $0.columns == shown }) { [weak model] in model?.show($0) })
        add("Usual Columns", to: menu, isEnabled: shown != ProcessColumn.usual) { $0.show(ProcessColumn.usual) }
        menu.addItem(.separator())
        add("Row Colours\u{2026}", to: menu) { $0.choice.openColours() }
        return menu
    }

    private static func menu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        return menu
    }

    // MARK: look

    func look(at generation: Int) {
        guard generation != look.generation else { return }
        look = ProcessTableLook(generation: generation)
        applyLook()
        fillCells()
    }

    private func applyLook() {
        icons.use(points: look.icon)
        table.rowHeight = look.rowHeight
        table.backgroundColor = look.background
        table.gridColor = look.line
        scroll.backgroundColor = look.background
        sizeColumns()
        drawHeader()
    }

    /// #3569: nil: it has none, or they are switched off.
    private func total(of column: ProcessColumn) -> (@Sendable (ProcessTotals) -> String?)? {
        model.frame.settings.hasHeaderTotals ? column.spec.total : nil
    }

    /// The header is one line higher while a column with a total is shown; the rows under it stay where they were.
    private func sizeColumns() {
        let was = isArranging
        isArranging = true
        defer { isArranging = was }
        let clip = scroll.contentView, top = clip.bounds.minY + clip.contentInsets.top
        let height = look.headerHeight + (columns.contains { total(of: $0) != nil } ? look.totalHeight : 0)
        let isOther = table.headerView.map { $0.frame.height != height } ?? false
        if isOther { table.headerView?.frame.size.height = height }
        for (c, column) in zip(table.tableColumns, columns) {
            c.minWidth = sz(column.leastWidth)
            c.maxWidth = sz(PlainListLayout.widest)
            if let kept = model.widths[column.rawValue] { c.width = sz(kept).rounded() } else if column != .name { c.width = sz(column.spec.width) }
        }
        shareName()
        scroll.tile()
        if isOther {
            var bounds = clip.bounds
            bounds.origin.y = top - clip.contentInsets.top
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        }
        markHeader()
        holdName()
    }

    /// The header shows and says how the rows are sorted and, #3117, the number of the whole Mac. It is drawn again only
    /// when one of them changed.
    private func markHeader() {
        var isChanged = false
        for (c, column) in zip(table.tableColumns, columns) {
            let spec = column.spec, cell = c.headerCell
            let sort = model.tree.sort.flatMap { $0.column == column ? $0 : nil }
            let title = spec.title + (sort.map { $0.ascending ? " \u{2191}" : " \u{2193}" } ?? "")
            let number = self.total(of: column), total = number.map { $0(model.totals).map(model.numbers.dress) ?? ProcessCellContent.dash }
            if cell.stringValue != title || cell.representedObject as? String != total {
                cell.state = sort == nil ? .off : .on
                cell.stringValue = title
                cell.representedObject = total
                isChanged = true
            }
            let state = sort.map { $0.ascending ? "sorted ascending" : "sorted descending" } ?? "not sorted"
            let all = number.map { ", all programs together \($0(model.totals).map(model.numbers.dress) ?? "not known")" } ?? "", said = "\(spec.name)\(all), \(state)"
            if cell.accessibilityLabel() != said { cell.setAccessibilityLabel(said) }
            let named = all.isEmpty && spec.name == spec.title ? nil : spec.name + all
            let about = model.about(column), tip = about.map { [named, $0].compactMap { $0 }.joined(separator: "\n") } ?? named
            if cell.accessibilityHelp() != about { cell.setAccessibilityHelp(about) }
            if c.headerToolTip != tip { c.headerToolTip = tip }
        }
        guard isChanged else { return }
        changedHeaders += 1
        drawHeader()
    }

    private func drawHeader() {
        table.headerView?.needsDisplay = true
        (table.headerView as? ProcessHeaderView)?.name.needsDisplay = true
    }

    // MARK: the name stays (#3117)

    /// Moves the name cells and the header of the name to the left edge of what is seen. Nothing is made, filled or read.
    @objc private func holdName() {
        keepPlace()
        let clip = scroll.contentView, n = table.column(withIdentifier: .init(ProcessColumn.name.rawValue))
        guard n >= 0 else { return }
        // The header has a clip view of its own; a scroll by code does not always take it along.
        if let above = table.headerView?.superview as? NSClipView, above.bounds.minX != clip.bounds.minX {
            above.scroll(to: NSPoint(x: clip.bounds.minX, y: above.bounds.minY))
        }
        let width = table.rect(ofColumn: n).width, header = table.headerView as? ProcessHeaderView
        // #3381: a name that would cover all others moves with them. Not while the mouse has its edge: it would run away from it.
        let isHeld = width <= clip.bounds.width - clip.contentInsets.left - clip.contentInsets.right - sz(Self.leastBesideName) || header?.name.isGripped == true
        let now = isHeld ? min(max(clip.bounds.minX + clip.contentInsets.left, 0), max(table.bounds.width - width, 0)) : 0
        header?.hold(table.tableColumns[n].headerCell, at: now, width: width)
        guard now != held else { return }
        held = now
        table.enumerateAvailableRowViews { view, _ in (view.view(atColumn: n) as? ProcessCell)?.held = now }
    }

    /// What a held name leaves of the others at least.
    static let leastBesideName: CGFloat = 100

    // MARK: widths (#3230)

    /// The person has the edge of a column. AppKit posts this for each step of the mouse; the cells follow by their frames.
    func tableViewColumnDidResize(_ notification: Notification) {
        holdName()
        guard !isArranging, let c = notification.userInfo?["NSTableColumn"] as? NSTableColumn, let column = ProcessColumn(rawValue: c.identifier.rawValue) else { return }
        model.widen(column, to: Double(c.width / ThemeRuntime.scale))
        guard isDragged() else { return edgeLetGo() }
        guard !isWaiting else { return }
        isWaiting = true
        // The default mode of the run loop comes back when the edge is let go. #3381: with the edge of the held name it never
        // went away; `edgeLetGo` saves that one.
        RunLoop.main.perform(inModes: [.default]) { [weak self, model] in
            MainActor.assumeIsolated {
                self?.isWaiting = false
                guard self?.isDragged() != true else { return }
                model.saveWidths()
                self?.shareName()
            }
        }
    }
    private var isWaiting = false
    lazy var isDragged: () -> Bool = { [weak table] in
        guard let header = table?.headerView as? ProcessHeaderView else { return false }
        return header.resizedColumn >= 0 || header.name.isGripped
    }

    private func edgeLetGo() {
        model.saveWidths()
        shareName()
        holdName()          // it may be too wide for that now
    }

    /// The name has what the others leave, until the person gives it a width. Not under the mouse: an edge would run away from it.
    private func shareName() {
        guard model.widths[ProcessColumn.name.rawValue] == nil, !isDragged(),
              let name = table.tableColumn(withIdentifier: .init(ProcessColumn.name.rawValue)) else { return }
        let was = isArranging
        isArranging = true
        defer { isArranging = was }
        room.share([name]) {
            let others = table.tableColumns.reduce(0) { $1 === name ? $0 : $0 + $1.width }
            let width = max(scroll.contentView.bounds.width.rounded(.down) - others, sz(ProcessColumn.leastNameLeft))
            if name.width != width { name.width = width }
        }
    }
    private lazy var room = ProcessColumnRoom(scroll.contentView)

    /// A name that gets wider than the window brings a scroll bar, and AppKit tells of that before it tells of the column
    /// (`tableViewColumnDidResize`): a width that is not ours is left alone, or the person's would be gone before it is kept.
    @objc private func roomChanged() {
        if let name = table.tableColumn(withIdentifier: .init(ProcessColumn.name.rawValue)), room.isKnown([name]) { shareName() }
        holdName()
    }

    /// A double click on an edge: the widest text of the header and of the rows in view, which have their cells.
    func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn n: Int) -> CGFloat {
        guard let column = columns.indices.contains(n) ? columns[n] : nil else { return sz(ProcessColumn.name.spec.width) }
        // With the arrow of a sorted column, which a click can bring at any time.
        var widest = ProcessHeaderCell.text(column.spec.title + " \u{2193}", isOn: true).size().width
        if let total = table.tableColumns[n].headerCell.representedObject as? String { widest = max(widest, ProcessHeaderCell.text(total, isOn: true, isTotal: true).size().width) }
        widest = widest.rounded(.up) + 2 * look.gap + 1
        if column.graph != nil || column == .timeline { widest = max(widest, sz(column.spec.width)) }
        let rows = table.rows(in: table.visibleRect)
        for row in rows.location..<rows.location + rows.length {
            if let cell = table.view(atColumn: n, row: row, makeIfNecessary: false) as? ProcessCell { widest = max(widest, cell.fitting) }
        }
        return min(max(widest, sz(column.leastWidth)), sz(ProcessColumnWidths.widestFit)).rounded(.up)
    }

    private func fitName() {
        guard let n = columns.firstIndex(of: .name) else { return }
        table.tableColumns[n].width = tableView(table, sizeToFitWidthOfColumn: n)
        edgeLetGo()
    }

    // MARK: refresh

    /// Rows that ended are removed and new ones inserted; then the cells on screen whose content differs are changed
    /// in place, which also covers rows that only moved. Selection and scroll place follow the processes.
    /// Those a search hides are selected again after it.
    private func refresh() {
        let update = Perf.begin("process.table")
        defer { Perf.end("process.table", update) }
        isRefreshing = true
        defer { isRefreshing = false }
        markHeader()
        let old = shown, new = model.rows
        var places = [ProcessIdentity: Int](minimumCapacity: new.count)
        for (place, item) in new.enumerated() { places[item.id] = place }
        guard !old.isEmpty else {
            shown = new
            table.reloadData()
            table.showColumnLines(!new.isEmpty)
            select(Array(away), places)
            // #3151: SwiftUI makes this table in the middle of an update, where nothing may be told.
            if isMade { tellSelection() } else { DispatchQueue.main.async { [weak self] in self?.tellSelection() } }
            return
        }
        let selected = table.selectedRowIndexes.compactMap { old.indices.contains($0) ? old[$0].id : nil }
        let anchor = scrollAnchor(old, places)

        let before = Set(old.map(\.id))
        let gone = IndexSet(old.indices.filter { places[old[$0].id] == nil })
        let came = IndexSet(new.indices.filter { !before.contains(new[$0].id) })
        shown = new
        table.showColumnLines(!new.isEmpty)
        if !gone.isEmpty || !came.isEmpty {
            table.beginUpdates()
            table.removeRows(at: gone, withAnimation: [])
            table.insertRows(at: came, withAnimation: [])
            table.endUpdates()
            if !came.isEmpty { table.renewColumnLines() }
        }
        select(selected + away, places)
        if let anchor, let place = places[anchor.id] { scrollBack(place, to: anchor.offset) }
        fillCells()
        tellSelection()
        keepPlace()
    }

    /// #3151: where the list is, for the table that is made when this tab comes back. By the ids: rows can go meanwhile.
    private func keepPlace() {
        guard isPlaced, table.window != nil, scroll.contentView.bounds.height > look.headerHeight else { return }
        model.listPlace = table.listPlace { shown.indices.contains($0) ? shown[$0].id : nil }
    }

    private func select(_ ids: [ProcessIdentity], _ places: [ProcessIdentity: Int]) {
        away = model.isSearching ? Set(ids.filter { places[$0] == nil }) : []
        if !away.isEmpty { away = away.filter { !model.isRuledOut($0) } }      // #3124: a rule takes it out of the choice
        let still = IndexSet(ids.compactMap { places[$0] })
        if still != table.selectedRowIndexes { table.selectRowIndexes(still, byExtendingSelection: false) }
    }

    /// The person chose other rows during a search: that choice stays, the one before it is given up.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isRefreshing else { return }
        away = []
        if !isByKey { noteChoice() }
        tellSelection()
    }

    private func tellSelection() {
        model.actions.select(selectedIDs)
        if !isRefreshing { model.tellList() }
    }
    /// #3091: without the ones that have ended: what is done with a selection is not done with them.
    private var selectedIDs: [ProcessIdentity] {
        table.selectedRowIndexes.compactMap { shown.indices.contains($0) && !isEnded($0) ? shown[$0].id : nil }
    }
    private func isEnded(_ place: Int) -> Bool { shown.indices.contains(place) && model.isEnded(shown[place].id) }

    /// An ended row that is selected stays so for its second; by mouse, keys or Select All none is selected anew.
    func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
        let now = tableView.selectedRowIndexes, allowed = proposed.filteredIndexSet { !isEnded($0) || now.contains($0) }
        return allowed.isEmpty && !proposed.isEmpty ? now : allowed
    }

    /// The parent named on the card.
    private func pick(_ id: ProcessIdentity) {
        guard let place = shown.firstIndex(where: { $0.id == id }), !isEnded(place) else { return }
        takeKeys(pick: false)
        table.selectRowIndexes([place], byExtendingSelection: false)
        table.scrollRowToVisible(place)
    }

    /// #3441: an app with its helpers.
    private func pickAll(_ ids: [ProcessIdentity]) {
        let wanted = Set(ids), places = IndexSet(shown.indices.filter { wanted.contains(shown[$0].id) && !isEnded($0) })
        guard let first = places.first else { return }
        takeKeys(pick: false)
        table.selectRowIndexes(places, byExtendingSelection: false)
        table.scrollRowToVisible(ids.first.flatMap { id in shown.firstIndex { $0.id == id } } ?? first)
    }

    // MARK: new programs (#3124)

    @objc private func scrollBegins() { isScrolling = true; model.touch() }
    @objc private func scrollGoesOn() { model.touch() }
    @objc private func scrollEnds() { isScrolling = false; model.touch() }
    @objc private func menuOpens() { isInMenu = true }
    @objc private func menuCloses() { isInMenu = false }

    /// Shows its row and selects nothing.
    private func goTo(new id: ProcessIdentity) {
        guard !isScrolling, !isInMenu, model.isCalm, let place = shown.firstIndex(where: { $0.id == id }) else { return }
        table.scrollRowToVisible(place)
    }

    // MARK: the right-click menu (#3024)

    /// A row that is not selected is selected first, as Finder does. The menu keeps its programs: a refresh while it is
    /// open moves rows, not what it is about.
    func menu(at place: Int, column: Int = -1) -> NSMenu? {
        guard shown.indices.contains(place), !isEnded(place), !model.isAsking else { return nil }
        if !table.selectedRowIndexes.contains(place) { table.selectRowIndexes([place], byExtendingSelection: false) }
        let menu = Self.rowMenu(selectedIDs, model.actions), ids = highlighted, under = columns.indices.contains(column) ? columns[column] : nil
        menu.addItem(.separator())
        PlainListController.copyItems(under?.spec.title, canCopy: !ids.isEmpty, canCopyAll: true, copy: { [weak self] in self?.copy(ids) },
                                      copyColumn: { [weak self] in if let under { self?.copy(ids, [under]) } },
                                      copyAll: { [weak self] in self?.copyAll() }).forEach(menu.addItem)
        return menu
    }

    // MARK: Copy (#3229)

    /// The column under the pointer; -1: none. The name stands over others while the table is scrolled sideways.
    func column(at point: NSPoint) -> Int {
        if held > 0, let name = columns.firstIndex(of: .name), (held..<held + table.rect(ofColumn: name).width).contains(point.x) { return name }
        return table.column(at: point)
    }

    /// Every selected row, also one that has ended and is shown for its second.
    private var highlighted: Set<ProcessIdentity> { Set(table.selectedRowIndexes.compactMap { shown.indices.contains($0) ? shown[$0].id : nil }) }
    private func copySelected() { if !model.isAsking { copy(highlighted) } }

    /// The text of now, in the order of the list. A program that has left it is left out; with none left the clipboard stays.
    private func copy(_ ids: Set<ProcessIdentity>, _ only: [ProcessColumn]? = nil) {
        let columns = only ?? columns
        PlainListController.put(shown.filter { ids.contains($0.id) }.map { Self.line($0, columns) }, isSecret: columns.contains(.arguments))      // #3233
    }
    private func copyAll() {
        guard !shown.isEmpty else { return }
        let columns = columns
        PlainListController.put([PlainListController.line(columns.map(\.spec.title))] + shown.map { Self.line($0, columns) }, isSecret: columns.contains(.arguments))
    }
    /// As in the cells, without the indent. A graph is its value of now; without one its place is empty.
    private static func line(_ item: FlatRow, _ columns: [ProcessColumn]) -> String {
        PlainListController.line(columns.map { item.text($0) ?? ($0.graph == nil ? $0.spec.none : "") })
    }

    /// #3122: a double click on a row; `clickedRow` is -1 for the header and below the last row.
    @objc private func openClicked() { open(at: table.clickedRow) }

    func open(at place: Int) {
        guard shown.indices.contains(place), !model.isAsking else { return }
        model.actions.openProperties([shown[place].id])
    }

    /// #3093: the entries that end, stop or go on, in the original's order; Force End is an entry of its own.
    static let rowActions: [(action: ProcessAction, tree: Bool)] = [
        (.end, false), (.end, true), (.suspend, false), (.suspend, true), (.resume, false), (.resume, true),
        (.restart, false), (.forceEnd, false), (.forceEnd, true),
    ]

    /// #3122: the menu of the row, and of Options in the program's own window, where only End and Force End stand.
    static func rowMenu(_ ids: [ProcessIdentity], _ actions: ProcessActions, inOwnWindow: Bool = false, isEnded: Bool = false, hasDetails: Bool = true) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if inOwnWindow {
            let refusal = isEnded ? "it has ended" : actions.refusal(ids)
            for force in [false, true] {
                let title = force ? "Force End" : "End"
                let item = ProcessMenuItem(title: refusal.map { "\(title) (\($0))" } ?? title + "\u{2026}") { [weak actions] in
                    actions?.ask(force: force, ids)
                }
                item.isEnabled = refusal == nil
                menu.addItem(item)
            }
            if let item = actions.stuckItem(ids, isEnded: isEnded) { menu.addItem(item) }
            return menu
        }
        let properties = ProcessMenuItem(title: "Properties\u{2026}") { [weak actions] in actions?.openProperties(ids) }
        properties.isEnabled = ids.count == 1
        menu.addItem(properties)
        findItems(ids, actions).forEach(menu.addItem)
        if let item = actions.stuckItem(ids) { menu.addItem(item) }
        if let item = actions.stacksItem(ids) { menu.addItem(item) }        // #3235
        if ids.count == 1, let row = actions.known(ids).first, let item = actions.lab?(row) { menu.addItem(item) }     // #3210
        if ids.count == 1, let row = actions.known(ids).first, let item = actions.service?(row) { menu.addItem(item) }     // #3155
        if let item = actions.windowItem(ids) { menu.addItem(item) }        // #3150
        menu.addItem(.separator())
        for (action, tree) in rowActions {
            menu.addItem(actionItem(action, tree: tree, ids, actions) { [weak actions] in actions?.ask($0, tree: tree, ids) })
        }
        menu.addItem(.separator())
        menu.addItem(priorityItem(ids, actions) { [weak actions] in actions?.ask($0, ids) })
        menu.addItem(backgroundItem(ids, actions))
        if let items = actions.noteItems?(ids) { items.forEach(menu.addItem) }      // #3095
        guard hasDetails else { return menu }       // #3441: that window has no card
        menu.addItem(.separator())
        menu.addItem(ProcessMenuItem(title: actions.isCardOpen ? "Hide Details" : "Show Details") { [weak actions] in
            actions?.toggleCard()
        })
        return menu
    }

    /// #3229: where the program is, and what others say of it. No file is read for them.
    private static func findItems(_ ids: [ProcessIdentity], _ actions: ProcessActions) -> [NSMenuItem] {
        let row = actions.known(ids).first, engine = actions.engine()
        let finder = ProcessMenuItem(title: "Show in Finder") { [weak actions] in if let row { actions?.showInFinder(row) } }
        let noFile = actions.finderObstacle(ids)
        finder.isEnabled = noFile == nil
        finder.toolTip = noFile.map { "Show in Finder is not possible: \($0)" } ?? "Selects the program's file in the Finder (\u{2318}Return)"
        let search = ProcessMenuItem(title: "Search Online") { [weak actions] in if let row { actions?.searchOnline(row, with: engine) } }
        let noName = actions.searchObstacle(ids)
        search.isEnabled = noName == nil
        search.toolTip = noName.map { "Search Online is not possible: \($0)" } ?? "Sends the program's name to \(engine.title), in your browser"
        return [finder, search]
    }

    static let restartTip = "Asks the app to quit and opens it again. The arguments and the environment it was started with are not kept."

    /// `ask`: here the list itself; the menu of the item in the menu bar (#3440) asks in the window of the program.
    static func actionItem(_ action: ProcessAction, tree: Bool = false, _ ids: [ProcessIdentity], _ actions: ProcessActions,
                           ask: @escaping (ProcessAction) -> Void) -> NSMenuItem {
        let title = action.verb + (tree ? " Tree" : ""), why = actions.obstacle(action, tree: tree, ids)
        let item = ProcessMenuItem(title: action == .resume || !actions.isAsked(action, tree: tree, ids) ? title : title + "\u{2026}") { ask(action) }
        item.isEnabled = why == nil
        item.toolTip = why.map { "\(title) is not possible: \($0)" } ?? (action == .restart ? restartTip : nil)
        return item
    }

    /// #3136: the levels, and a nice value between them as a line of its own.
    static func priorityItem(_ ids: [ProcessIdentity], _ actions: ProcessActions, ask: @escaping (ProcessAction) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: "Priority", action: nil, keyEquivalent: "")
        if let why = actions.priorityObstacle(ids) {
            item.isEnabled = false
            item.toolTip = "Priority is not possible: \(why)"
            return item
        }
        let now = actions.commonNice(ids), menu = NSMenu()
        menu.autoenablesItems = false
        var levels = ProcessLevel.all
        if let now, !levels.contains(where: { $0.nice == now }) {
            levels.append(ProcessLevel(name: "Now: \(now)", nice: now))
            levels.sort { $0.nice < $1.nice }
        }
        for level in levels {
            let entry = ProcessMenuItem(title: level.name) { ask(.lower(level.nice)) }
            let why = actions.obstacle(.lower(level.nice), ids)
            entry.isEnabled = why == nil
            entry.toolTip = why.map { "\(level.name) is not possible: \($0)" }
            entry.state = level.nice == now ? .on : .off
            menu.addItem(entry)
        }
        item.submenu = menu
        return item
    }

    private static func backgroundItem(_ ids: [ProcessIdentity], _ actions: ProcessActions) -> NSMenuItem {
        let look = actions.background(ids)
        let item = ProcessMenuItem(title: look.isAsked ? "Background\u{2026}" : "Background") { [weak actions] in actions?.toggleBackground(ids) }
        item.isEnabled = look.why == nil
        item.toolTip = look.why.map { "Background is not possible: \($0)" } ?? "Slower, so that other programs go first. Choose it again to undo it."
        item.state = look.isOn.map { $0 ? .on : .off } ?? .mixed
        return item
    }

    /// From the search field into the table; `pick`: with nothing selected, select the first row that fits.
    private func takeKeys(pick: Bool) {
        table.window?.makeFirstResponder(table)
        guard pick, table.selectedRow < 0, let first = shown.indices.first(where: { shown[$0].fits && !isEnded($0) }) else { return }
        table.selectRowIndexes([first], byExtendingSelection: false)
        table.scrollRowToVisible(first)
    }

    /// The first process on screen that is still there, and how far below the top edge it stands. nil at the very
    /// top: there the list stays at its top.
    private func scrollAnchor(_ old: [FlatRow], _ places: [ProcessIdentity: Int]) -> (id: ProcessIdentity, offset: CGFloat)? {
        let clip = scroll.contentView, top = clip.bounds.minY + clip.contentInsets.top
        guard top > 0 else { return nil }
        let first = max(table.row(at: NSPoint(x: 1, y: top)), 0)
        guard let place = old.indices.dropFirst(first).first(where: { places[old[$0].id] != nil }) else { return nil }
        return (old[place].id, table.rect(ofRow: place).minY - clip.bounds.minY)
    }

    private func scrollBack(_ place: Int, to offset: CGFloat) {
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin.y = table.rect(ofRow: place).minY - offset
        let origin = clip.constrainBoundsRect(bounds).origin
        guard origin != clip.bounds.origin else { return }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
    }

    private func fillCells() {
        let columns = columns
        table.enumerateAvailableRowViews { view, place in
            guard self.shown.indices.contains(place) else { return }
            let item = self.shown[place]
            self.fill(view as? ProcessRowView, item)
            for (n, column) in columns.enumerated() {
                let cell = view.view(atColumn: n)
                if let graph = cell as? ProcessGraphCell {
                    if self.show(item, in: graph) { self.changedCells += 1 }
                } else if let line = cell as? ProcessTimelineCell {
                    if self.show(item, in: line) { self.changedCells += 1 }
                } else if let cell = cell as? ProcessCell, cell.show(self.content(item, column), self.look) {
                    self.changedCells += 1
                }
            }
        }
    }

    // MARK: graphs (#3092)

    /// Each time the history is asked, and for how many samples: for the test that only cells which are drawn ask.
    var onAsk: ((ProcessIdentity, Int) -> Void)?

    /// A cell asks the history when it is drawn, which AppKit does for the ones on screen only; here only one that was drawn
    /// and stood still.
    private func show(_ item: FlatRow, in graph: ProcessGraphCell) -> Bool {
        graph.show(item.id, reading: model.history?.readings ?? 0, item.fits ? model.kind(of: item.id) : nil, isDim: !item.fits, look)
    }

    func samples(_ id: ProcessIdentity, _ most: Int) -> [ProcessSample] {
        guard let history = model.history, most > 0 else { return [] }
        onAsk?(id, most)
        return history.newestListed(id, most)
    }
    func points(_ id: ProcessIdentity, _ most: Int, _ kind: ProcessGraphKind) -> [ProcessPoint] {
        guard let history = model.history, most > 0 else { return [] }
        onAsk?(id, most)
        return history.points(id, most, kind)
    }
    var totals: ProcessTotals { model.totals }

    /// The tooltip and what VoiceOver says, made when somebody asks.
    func words(_ graph: ProcessGraphCell) -> String {
        let place = table.row(for: graph)
        guard shown.indices.contains(place), shown[place].id == graph.id else { return "" }
        let row = shown[place].row, spec = graph.column.spec, now = shown[place].shown(graph.column, .plain)
        let said = graph.kind.words(now: now, samples(shown[place].id, graph.most))
        let more = now == nil ? spec.missing(row, isOwn: row.userID == ProcessCellContent.ownUser) : spec.note?(row)
        return model.numbers.dress(said + (more.map { "\n" + $0 } ?? ""))
    }

    // MARK: the timeline (#3578)

    /// When this Mac started, and now. Asked only for the cells of that column.
    var bootTime: () -> Double? = ProcessTimeline.boot, clock: () -> Double = { Date().timeIntervalSince1970 }

    private func timeline(_ item: FlatRow) -> ProcessTimeline? {
        ProcessTimeline(item.row, boot: bootTime(), isEnded: model.isEnded(item.id), clock: clock)
    }
    private func show(_ item: FlatRow, in line: ProcessTimelineCell) -> Bool {
        line.show(item.id, timeline(item), item.fits ? model.kind(of: item.id) : nil, isDim: !item.fits, look)
    }
    func words(_ line: ProcessTimelineCell) -> String {
        let place = table.row(for: line)
        guard shown.indices.contains(place), shown[place].id == line.id else { return "" }
        let row = shown[place].row
        if let time = timeline(shown[place]) { return model.numbers.dress(time.words) }
        return row.id.startSeconds > 0 && bootTime() == nil ? "macOS does not tell when this Mac started." : ProcessColumn.timeline.spec.missing(row, isOwn: row.userID == ProcessCellContent.ownUser)
    }

    private func content(_ item: FlatRow, _ column: ProcessColumn) -> ProcessCellContent {
        var content = ProcessCellContent(item, column, model.numbers)
        let kind = model.kind(of: item.id)
        if item.fits { (content.kind, content.isBold) = (kind, model.isBold(item.id)) }     // a parent that does not fit the search stays grey
        if column == .name {
            content.icon = icons.image(for: item.row.path)
            content.note = ProcessNameTip.text(item.row, kind, service: model.services()?.service(of: item.row).label)
        } else if column == .session, let tip = item.row.session?.tip(in: model.numbers) {
            if content.hint != nil { content.hint = tip } else { content.note = tip }
        }
        return content
    }

    // #3233: the arguments in the tip: asked for when the pointer comes to the name, so that they are there when the tip is.
    private func row(under cell: NSView?) -> ProcessRow? {
        let place = cell.map(table.row(for:)) ?? -1
        return shown.indices.contains(place) ? shown[place].row : nil
    }
    private func point(_ cell: NSView?, _ isOn: Bool) { model.point(at: isOn ? row(under: cell) : nil) }
    private func argumentTip(_ cell: NSView?) -> String? { row(under: cell).flatMap(model.argumentTip) }

    private func fill(_ view: ProcessRowView?, _ item: FlatRow) {
        let kind = model.kind(of: item.id)
        view?.show(ProcessCellContent.spoken(item, kind, model.numbers), look, item.fits ? kind : nil)
    }

    /// #3088: an icon has come: only the name cells are looked at, and only those with another icon are touched.
    private func fillIcons() {
        guard let n = columns.firstIndex(of: .name) else { return }
        table.enumerateAvailableRowViews { view, place in
            guard self.shown.indices.contains(place), let cell = view.view(atColumn: n) as? ProcessCell else { return }
            cell.show(self.icons.image(for: self.shown[place].row.path))
        }
    }

    private func onScreen() -> Set<ProcessIdentity> {
        let range = table.rows(in: table.visibleRect)
        return Set((range.location..<range.location + range.length).compactMap { shown.indices.contains($0) ? shown[$0].id : nil })
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, let column = ProcessColumn(rawValue: id.rawValue),
              shown.indices.contains(row) else { return nil }
        if let kind = column.graph {
            let graph = tableView.makeView(withIdentifier: id, owner: nil) as? ProcessGraphCell ?? ProcessGraphCell(column, kind, self)
            _ = show(shown[row], in: graph)
            return graph
        }
        if column == .timeline {
            let line = tableView.makeView(withIdentifier: id, owner: nil) as? ProcessTimelineCell ?? ProcessTimelineCell(self)
            _ = show(shown[row], in: line)
            return line
        }
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? ProcessCell ?? ProcessCell(column) { [weak self] cell in
            self?.triangle(cell)
        }
        if column == .name, cell.label.onPoint == nil {        // #3233
            cell.label.onPoint = { [weak self, weak cell] isOn in self?.point(cell, isOn) }
            cell.label.more = { [weak self, weak cell] in self?.argumentTip(cell) }
        }
        _ = cell.show(content(shown[row], column), look)
        if column == .name { cell.held = held }
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard shown.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("row")
        let view = tableView.makeView(withIdentifier: id, owner: nil) as? ProcessRowView ?? ProcessRowView()
        view.identifier = id
        fill(view, shown[row])
        return view
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        if let column = ProcessColumn(rawValue: tableColumn.identifier.rawValue) { model.click(column) }
    }

    /// Letters typed find a row by its name; the system collects them, for every script.
    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        guard tableColumn?.identifier.rawValue == ProcessColumn.name.rawValue, shown.indices.contains(row), !isEnded(row) else { return nil }
        return shown[row].row.shownName
    }

    // MARK: branches

    private func triangle(_ cell: NSView) {
        let place = table.row(for: cell)
        guard shown.indices.contains(place), shown[place].hasChildren else { return }
        model.setOpen(shown[place].id, !shown[place].isOpen)
    }

    /// Right opens the branch or, #3196, goes to the first child of an open one. Left closes it, or goes to the parent when
    /// there is nothing to close. false: neither applies, and the key is the system's.
    private func branchKey(open: Bool) -> Bool {
        let place = table.selectedRow
        guard shown.indices.contains(place) else { return false }
        let item = shown[place]
        guard !isEnded(place) else { return false }
        if open {
            guard item.hasChildren else { return false }
            if item.isOpen { return go(to: place + 1) }
            model.setOpen(item.id, true)
        } else if item.isOpen {
            model.setOpen(item.id, false)
        } else {
            guard let parent = shown[..<place].lastIndex(where: { $0.depth < item.depth }) else { return false }
            return go(to: parent)
        }
        return true
    }

    // MARK: rows by keys (#3231)

    private func place(of id: ProcessIdentity?) -> Int? { id.flatMap { id in shown.firstIndex { $0.id == id } } }

    /// The person chose otherwise, by mouse or with the keys of macOS: one row is a new start, a longer run keeps its own.
    /// #3491: as in a plain table of macOS, Shift goes on from the run of the row that was added last (with Command), else
    /// from the lowest one, and the others stay chosen.
    private func noteChoice() {
        let old = Set(runs.joined()), places = noteRuns()
        guard let lowest = places.last else { return (began, reached) = (nil, nil) }
        let came = places.joined().filter { !old.contains(shown[$0].id) }, added = came.count == 1 ? came.first : nil
        let run = added.flatMap { added in places.first { $0.contains(added) } } ?? lowest, start = place(of: began)
        guard let first = run.first, let last = run.last else { return }
        let goesUp = first != last && (start == last || start != first && added == first)
        (began, reached) = goesUp ? (shown[last].id, shown[first].id) : (shown[first].id, shown[last].id)
    }

    /// One that has ended and is still shown for its second parts no run.
    @discardableResult private func noteRuns() -> [[Int]] {
        var places: [[Int]] = []
        for place in table.selectedRowIndexes where shown.indices.contains(place) {
            if let before = places.last?.last, !hasGap(before, place) { places[places.count - 1].append(place) } else { places.append([place]) }
        }
        runs = places.map { $0.map { shown[$0].id } }
        return places
    }

    /// Between the two is a row that is not chosen.
    private func hasGap(_ a: Int, _ b: Int) -> Bool {
        let chosen = table.selectedRowIndexes
        return (min(a, b)...max(a, b)).contains { !chosen.contains($0) && !isEnded($0) }
    }

    /// #3491: a refresh has moved rows apart that were chosen side by side.
    private var areApart: Bool {
        var places: [ProcessIdentity: Int] = [:]
        for place in table.selectedRowIndexes where shown.indices.contains(place) { places[shown[place].id] = place }
        return runs.contains { run in
            let now = run.compactMap { places[$0] }
            guard let first = now.min(), let last = now.max() else { return false }
            return hasGap(first, last)
        }
    }

    private func rowKey(_ key: ProcessRowKey, extends: Bool) -> Bool {
        let there = shown.indices.filter { !isEnded($0) }, chosen = table.selectedRowIndexes
        guard let first = there.first, let last = there.last else { return false }
        // Where the start or the end has gone, the other end of what is chosen takes its place.
        func farther(from place: Int?) -> Int? {
            guard let top = chosen.first, let bottom = chosen.last else { return place }
            return place.map { abs($0 - top) > abs($0 - bottom) ? top : bottom } ?? bottom
        }
        let begun = place(of: began), now = place(of: reached) ?? farther(from: begun), start = begun ?? (reached == nil ? chosen.first : farther(from: now)) ?? now
        let inSight = table.rows(in: table.visibleRect), top = max(inSight.location, first)
        if key == .toggle {
            guard let place = now ?? there.first(where: { $0 >= top }), !isEnded(place) else { return true }
            choose(chosen.symmetricDifference([place]), from: place, to: place)
            return true
        }
        let height = table.rect(ofRow: first).height, clip = scroll.contentView
        let page = height > 0 ? max(Int((clip.bounds.height - clip.contentInsets.top) / height) - 1, 1) : 1
        let wanted = switch key {
        case .first: first
        case .last: last
        case .up: now.map { $0 - 1 } ?? last
        case .down: now.map { $0 + 1 } ?? first
        case .pageUp: (now ?? top) - page
        case .pageDown, .toggle: (now ?? top) + page
        }
        // Past one that has ended and is still shown.
        let target = key.goesUp ? there.last { $0 <= max(wanted, first) } ?? first : there.first { $0 >= min(wanted, last) } ?? last
        guard extends else {
            choose([target], from: target, to: target)
            return true
        }
        var from = start ?? target, new = chosen
        let old = now ?? from
        if areApart {
            (from, new) = (old, [])             // #3491: anew, from the row reached last
        } else if hasGap(from, old) {
            from = old                          // its start has gone, and this is another run
        }
        new.subtract(IndexSet(min(from, old)...max(from, old)))
        // As in a plain table, chosen rows that it comes to are part of the run from then on.
        let step = target < from ? -1 : 1
        var end = target
        while target != from, shown.indices.contains(end + step), new.contains(end + step) { end += step }
        new.formUnion(IndexSet((min(from, target)...max(from, target)).filter { !isEnded($0) || chosen.contains($0) }))
        choose(new, from: from, to: end)
        return true
    }

    private func choose(_ rows: IndexSet, from start: Int, to place: Int) {
        isByKey = true
        table.selectRowIndexes(rows, byExtendingSelection: false)
        isByKey = false
        noteRuns()
        (began, reached) = (shown[start].id, shown[place].id)
        table.scrollRowToVisible(place)
    }

    private func go(to place: Int) -> Bool {
        guard shown.indices.contains(place), !isEnded(place) else { return false }
        table.selectRowIndexes([place], byExtendingSelection: false)
        table.scrollRowToVisible(place)
        return true
    }
}

// MARK: - Views

/// #3231: the keys that choose rows and are not left to macOS.
enum ProcessRowKey: Equatable {
    case first, last, pageUp, pageDown, up, down, toggle

    /// Without Shift the arrows stay the system's.
    init?(_ event: NSEvent, _ held: NSEvent.ModifierFlags) {
        if held == .control, event.keyCode == 49 { self = .toggle; return }
        guard held.isEmpty || held == .shift else { return nil }
        switch event.specialKey {
        case .home?: self = .first
        case .end?: self = .last
        case .pageUp?: self = .pageUp
        case .pageDown?: self = .pageDown
        case .upArrow? where held == .shift: self = .up
        case .downArrow? where held == .shift: self = .down
        default: return nil
        }
    }
    var goesUp: Bool { self == .first || self == .pageUp || self == .up }
}

final class ProcessNSTableView: NSTableView {
    var onBranchKey: ((_ open: Bool) -> Bool)?
    /// #3231: macOS only scrolls with these, or does nothing. false: there is no row.
    var onRowKey: ((_ key: ProcessRowKey, _ extends: Bool) -> Bool)?
    var onFind: (() -> Void)?, onRefresh: (() -> Void)?, onPause: (() -> Void)?
    var onEndKey: ((_ force: Bool) -> Bool)?, onOpen: (() -> Void)?
    var onTab: ((_ back: Bool) -> Bool)?
    var onMenu: ((_ row: Int, _ point: NSPoint) -> NSMenu?)?
    /// #3229: Command-C and Command-Return. false: there is no one program with a file.
    var onCopy: (() -> Void)?, onFinder: (() -> Bool)?
    /// #3090: a panel or a question is open: the table does nothing and Tab passes it by.
    var isQuiet: () -> Bool = { false }
    /// #3124: a key or the wheel.
    var onTouch: (() -> Void)?
    /// #3149: it stands in a window, and the views around it too.
    var onCome: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onTouch?()
        super.scrollWheel(with: event)
    }

    override var acceptsFirstResponder: Bool { !isQuiet() && super.acceptsFirstResponder }

    /// #3117: with it macOS moves the picture of the table before the name column can follow.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }

    override func menu(for event: NSEvent) -> NSMenu? {
        let place = convert(event.locationInWindow, from: nil)
        return onMenu?(row(at: place), place)
    }

    /// #3229: Copy of the Edit menu.
    @objc func copy(_ sender: Any?) { onCopy?() }

    /// Command-F from anywhere in the window: the window asks each of its views. With Command held a Cyrillic layout
    /// gives the Latin letter in `characters`.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.characters?.lowercased() == "f" || event.charactersIgnoringModifiers?.lowercased() == "f", let onFind {
            onFind()
            return true
        }
        // #3025: Command-R as Command-F from anywhere, Command-P only while the table has the keys. A held key counts once.
        if Self.isCommand("r", event), let onRefresh {
            if !event.isARepeat { onRefresh() }
            return true
        }
        if Self.isCommand("p", event), window?.firstResponder === self, !isQuiet(), let onPause {
            if !event.isARepeat { onPause() }
            return true
        }
        // #3229: likewise: in the search field Command-C copies the field's own text.
        if Self.isCommand("c", event), window?.firstResponder === self, !isQuiet(), let onCopy {
            if !event.isARepeat { onCopy() }
            return true
        }
        // Only while the table has the keys: in the search field Command-Delete deletes the text before the cursor.
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.type == .keyDown, event.keyCode == 51, !event.isARepeat, held == .command || held == [.command, .option],
           window?.firstResponder === self, !isQuiet(), onEndKey?(held.contains(.option)) == true { return true }
        if event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76, held == .command, window?.firstResponder === self, !isQuiet(),
           event.isARepeat || onFinder?() == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    static func isCommand(_ letter: String, _ event: NSEvent) -> Bool {
        event.type == .keyDown && event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
            && (event.typedWithoutOption ?? event.charactersIgnoringModifiers?.lowercased()) == letter
    }

    override func keyDown(with event: NSEvent) {
        guard !isQuiet() else { return }
        onTouch?()
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if held.isEmpty, event.specialKey == .rightArrow || event.specialKey == .leftArrow,
           onBranchKey?(event.specialKey == .rightArrow) == true { return }
        if let key = ProcessRowKey(event, held), onRowKey?(key, held == .shift) == true { return }
        if event.keyCode == 48, held.isEmpty || held == .shift, onTab?(held == .shift) == true { return }
        if held.isEmpty, event.keyCode == 36 || event.keyCode == 76, let onOpen {      // #3122: Return, once however long it is held
            if !event.isARepeat { onOpen() }
            return
        }
        super.keyDown(with: event)
    }

    /// The keys work from the moment the window opens.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window, window.firstResponder === window { window.makeFirstResponder(self) }
        if window != nil { DispatchQueue.main.async { [weak self] in self?.onCome?() } }
    }
}

final class ProcessMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(press), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    @objc func press() { run() }
}

final class ProcessHeaderView: NSTableHeaderView {
    var onMenu: ((_ column: Int) -> NSMenu?)?

    /// #3230: the edge of the held name: each step of the mouse, its end, and a double click.
    var onHeldWidth: ((CGFloat) -> Void)?, onHeldEnd: (() -> Void)?, onHeldFit: (() -> Void)?
    /// A click on the name while it is held.
    var onHeldName: (() -> Void)?
    /// #3117: the header of the name, over the others while the table is scrolled sideways.
    let name = ProcessHeldHeader()

    override func menu(for event: NSEvent) -> NSMenu? { onMenu?(column(at: convert(event.locationInWindow, from: nil))) }

    func hold(_ cell: NSTableHeaderCell, at x: CGFloat, width: CGFloat) {
        let place = NSRect(x: x, y: 0, width: width, height: bounds.height)
        if name.superview == nil { addSubview(name) }
        if name.cell !== cell || name.frame.size != place.size { name.needsDisplay = true }
        name.cell = cell
        if name.frame != place { name.frame = place }
        if name.isHidden != (x <= 0) { name.isHidden = x <= 0 }
    }
}

final class ProcessHeldHeader: NSView {
    fileprivate(set) var cell: NSTableHeaderCell?
    private var header: ProcessHeaderView? { superview as? ProcessHeaderView }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        cell?.draw(withFrame: bounds, in: self)
        NSColor(Neon.stroke).setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    /// #3230: the edge at the right, held by the mouse: where it was taken, and how wide the name was.
    private var grip: (x: CGFloat, width: CGFloat)?
    var isGripped: Bool { grip != nil }
    private var isOnEdge = false
    private var edge: NSRect { NSRect(x: bounds.maxX - sz(5), y: 0, width: sz(5), height: bounds.height) }

    override func resetCursorRects() { addCursorRect(edge, cursor: .resizeLeftRight) }

    /// The name is never moved, so a press beside the edge can only be a click.
    override func mouseDown(with event: NSEvent) {
        isOnEdge = edge.contains(convert(event.locationInWindow, from: nil))
        guard isOnEdge else { return }
        if event.clickCount == 2 { header?.onHeldFit?() } else { grip = (event.locationInWindow.x, bounds.width) }
    }
    override func mouseDragged(with event: NSEvent) {
        if let grip { header?.onHeldWidth?(grip.width + event.locationInWindow.x - grip.x) }
    }
    override func mouseUp(with event: NSEvent) {
        guard !isOnEdge else {
            guard grip != nil else { return }
            grip = nil
            header?.onHeldEnd?()
            return
        }
        if bounds.contains(convert(event.locationInWindow, from: nil)) { header?.onHeldName?() }
    }
    override func menu(for event: NSEvent) -> NSMenu? { header?.onMenu?(0) }
}

/// No stored properties: AppKit copies header cells bit by bit. #3117: the number of the whole Mac is the
/// `representedObject`, which a copy has only when it is given to it.
final class ProcessHeaderCell: NSTableHeaderCell {
    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        (copy as? NSCell)?.representedObject = representedObject
        return copy
    }

    static func text(_ text: String, isOn: Bool, isTotal: Bool = false) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: isTotal ? NSFont.monospacedDigitSystemFont(ofSize: sz(11), weight: .regular) : NSFont.systemFont(ofSize: sz(11), weight: .semibold),
            .foregroundColor: NSColor(isOn ? Neon.textPrimary : Neon.textSecondary),
        ])
    }

    override func draw(withFrame frame: NSRect, in view: NSView) {
        NSColor(Neon.cardHi).setFill()
        frame.fill()
        NSColor(Neon.stroke).setFill()
        NSRect(x: frame.minX, y: view.isFlipped ? frame.maxY - 1 : frame.minY, width: frame.width, height: 1).fill()
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        /// `middle`: how far under the top edge.
        func put(_ text: NSAttributedString, middle: CGFloat) {
            let text = NSMutableAttributedString(attributedString: text), height = text.size().height
            text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
            let y = view.isFlipped ? frame.minY + middle : frame.maxY - middle
            text.draw(in: NSRect(x: frame.minX + sz(6), y: y - height / 2, width: max(frame.width - sz(12), 0), height: height))
        }
        // All titles stand on one line, also of the columns without a total.
        put(Self.text(stringValue, isOn: state == .on), middle: min(frame.height, sz(24)) / 2)
        if let total = representedObject as? String {
            put(Self.text(total, isOn: total != ProcessCellContent.dash, isTotal: true), middle: frame.height - sz(10))
        }
    }
}

final class ProcessRowView: NSTableRowView {
    private var raised = NSColor.clear, mark = NSColor.clear
    /// #3091
    private(set) var kind: ProcessRowKind?
    private var look: ProcessTableLook?
    /// How often it was asked to be drawn again, for the test that no other row is.
    private(set) var changes = 0
    private var generation: Int?
    private var spoken = ""

    func show(_ spoken: String, _ look: ProcessTableLook, _ kind: ProcessRowKind? = nil) {
        if generation != look.generation || self.kind != kind {
            generation = look.generation
            (raised, mark) = (look.raised, look.mark)
            (self.kind, self.look) = (kind, look)
            changes += 1
            needsDisplay = true
            name?.ground?.needsDisplay = true
        }
        if self.spoken != spoken {
            self.spoken = spoken
            setAccessibilityLabel(spoken)
        }
    }

    /// true: the row has a colour, and that is drawn.
    fileprivate func fillRow(isSelected: Bool, in bounds: NSRect) -> Bool {
        guard let look, let paint = look.paint(kind) else { return false }
        look.fill(paint, isSelected: isSelected, in: bounds)
        return true
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if !fillRow(isSelected: false, in: bounds) { super.drawBackground(in: dirtyRect) }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard !fillRow(isSelected: true, in: bounds) else { return }
        raised.setFill()
        bounds.fill()
        mark.setFill()
        NSRect(x: 0, y: 0, width: sz(3), height: bounds.height).fill()
    }

    // #3117: the name cell is the last subview, so it lies over the others and has the clicks where it covers them.
    private var name: ProcessCell? { subviews.lazy.compactMap { $0 as? ProcessCell }.first { $0.ground != nil } }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let name else { return }
        if subviews.last !== name { subviews = subviews.filter { $0 !== name } + [name] }
        name.keepPlace()
    }

    override var isSelected: Bool { didSet { if isSelected != oldValue { name?.ground?.needsDisplay = true } } }

    /// VoiceOver goes from left to right: the name first, wherever it lies.
    override func accessibilityChildren() -> [Any]? {
        guard let all = super.accessibilityChildren(), let name else { return super.accessibilityChildren() }
        func isOfName(_ element: Any) -> Bool {
            ((element as? NSView) ?? (element as? NSCell)?.controlView)?.isDescendant(of: name) ?? false
        }
        return all.filter(isOfName) + all.filter { !isOfName($0) }
    }

    /// The texts keep the theme's colours on a selected row.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// #3117: what the name cell stands on while other columns lie under it: the look of its row, opaque, and a line at the edge.
final class ProcessNameGround: NSView {
    fileprivate var look: ProcessTableLook? { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let look else { return }
        let row = superview?.superview as? NSTableRowView, isSelected = row?.isSelected ?? false
        if (row as? ProcessRowView)?.fillRow(isSelected: isSelected, in: bounds) != true {
            (isSelected ? look.raised : look.background).withAlphaComponent(1).setFill()
            bounds.fill()
            if isSelected {
                look.mark.setFill()
                NSRect(x: 0, y: 0, width: sz(3), height: bounds.height).fill()
            }
        }
        look.line.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }
}

/// #3230: the text of a cell. Where the cell has more to say, the tip begins with the text if that is cut. It is put together, and
/// the text measured, when somebody points at it.
final class ProcessCellLabel: NSTextField, NSViewToolTipOwner {
    private var tip: NSView.ToolTipTag?
    private var said: String?

    override var toolTip: String? {
        get { said }
        set {
            let had = said != nil
            said = newValue
            guard had != (newValue != nil) else { return }
            allowsExpansionToolTips = newValue == nil       // one tip, not two
            place()
        }
    }

    override func setFrameSize(_ size: NSSize) {
        let old = frame.size
        super.setFrameSize(size)
        if size != old, said != nil { place() }
    }

    private func place() {
        if let tip { removeToolTip(tip) }
        tip = said == nil ? nil : addToolTip(bounds, owner: self, userData: nil)
    }

    var isCut: Bool { intrinsicContentSize.width > bounds.width }

    /// #3233: the pointer comes and goes; and what stands under the tip, asked for when it is about to come.
    var onPoint: ((Bool) -> Void)? {
        didSet {
            guard onPoint != nil, trackingAreas.isEmpty else { return }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        }
    }
    var more: (() -> String?)?
    override func mouseEntered(with event: NSEvent) { onPoint?(true) }
    override func mouseExited(with event: NSEvent) { onPoint?(false) }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        guard let said else { return "" }
        let whole = String(stringValue.prefix(1_024))
        return (isCut && !said.hasPrefix(whole) ? whole + "\n" + said : said) + (more?().map { "\n" + $0 } ?? "")
    }
}

final class ProcessCell: NSView {
    private(set) var ground: ProcessNameGround?
    /// #3117: the name cell only: how far it stands to the right of its own place, which is the left edge of the row.
    var held: CGFloat = 0 {
        didSet {
            guard held != oldValue else { return }
            super.setFrameOrigin(NSPoint(x: held, y: frame.minY))
            ground?.isHidden = held <= 0
        }
    }
    override func setFrameOrigin(_ origin: NSPoint) { super.setFrameOrigin(NSPoint(x: held > 0 ? held : origin.x, y: origin.y)) }
    /// After AppKit has laid out the row.
    func keepPlace() { if held > 0, frame.minX != held { super.setFrameOrigin(NSPoint(x: held, y: frame.minY)) } }

    let label = ProcessCellLabel(labelWithString: "")
    private(set) var triangle: NSButton?
    private(set) var icon: NSImageView?
    private(set) var content: ProcessCellContent?
    private let column: ProcessColumn
    private let onTriangle: (NSView) -> Void
    private var look: ProcessTableLook?

    init(_ column: ProcessColumn, onTriangle: @escaping (NSView) -> Void) {
        self.column = column
        self.onTriangle = onTriangle
        super.init(frame: .zero)
        identifier = .init(column.rawValue)
        label.alignment = column.spec.isText ? .left : .right
        label.lineBreakMode = column == .path || column == .folder ? .byTruncatingMiddle : .byTruncatingTail
        label.allowsExpansionToolTips = true        // #3230: AppKit shows the whole text of a cell where it does not fit
        if column == .name {
            let ground = ProcessNameGround()
            ground.isHidden = true
            addSubview(ground)
            self.ground = ground
        }
        addSubview(label)
        guard column == .name else { return }
        let button = NSButton(title: "", target: self, action: #selector(pressTriangle))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.refusesFirstResponder = true
        button.sendAction(on: .leftMouseDown)       // before a refresh can put another process under the pointer
        addSubview(button)
        triangle = button
        let picture = NSImageView()
        picture.imageScaling = .scaleProportionallyDown
        picture.setAccessibilityElement(false)          // the row says its name
        addSubview(picture)
        icon = picture
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// true: the cell was touched; false: it already showed this.
    func show(_ new: ProcessCellContent, _ look: ProcessTableLook) -> Bool {
        let old = content, restyled = self.look?.generation != look.generation
        guard new != old || restyled else { return false }
        content = new
        self.look = look
        let recoloured = restyled || new.kind != old?.kind, paint = look.paint(new.kind)
        if recoloured {
            triangle?.contentTintColor = paint?.dim ?? look.dim
            icon?.contentTintColor = paint?.dim ?? look.dim     // the general picture; an app keeps its colours
        }
        if restyled { ground?.look = look }
        if let icon, icon.image !== new.icon { icon.image = new.icon }
        if restyled || new.isDim != old?.isDim || new.isBold != old?.isBold {
            label.font = switch (column.spec.isText, new.isDim) {
            case (true, false): new.isBold ? look.bold : look.font
            case (true, true): look.slanted
            case (false, false): new.isBold ? look.boldDigits : look.digits
            case (false, true): look.slantedDigits
            }
            needsLayout = true
        }
        if label.stringValue != new.text { label.stringValue = new.text }
        let isDim = new.isDim || new.hint != nil
        if recoloured || isDim != old.map({ $0.isDim || $0.hint != nil }) {
            label.textColor = isDim ? paint?.dim ?? look.dim : paint?.text ?? look.text
        }
        let help = new.hint ?? new.note
        if old.flatMap({ $0.hint ?? $0.note }) != help {
            label.toolTip = help
            if column != .name { label.setAccessibilityHelp(help) }     // the row says what of it matters
        }
        if let triangle, new.branch != old?.branch || new.text != old?.text || restyled {
            let open = new.branch == .open
            triangle.isHidden = new.branch == .none
            triangle.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: sz(9), weight: .semibold))
            triangle.setAccessibilityLabel(open ? "Close the branch of \(new.text)" : "Open the branch of \(new.text)")
        }
        if restyled || old?.depth != new.depth { needsLayout = true }
        return true
    }

    /// #3230: as wide as its text needs.
    var fitting: CGFloat {
        guard let look else { return 0 }
        return lead(look) + label.intrinsicContentSize.width.rounded(.up) + 1 + look.gap
    }
    /// Where the text begins.
    private func lead(_ look: ProcessTableLook) -> CGFloat {
        guard triangle != nil else { return look.gap }
        return look.gap + CGFloat(content?.depth ?? 0) * look.indent + look.indent + look.gap / 2 + look.icon + look.gap
    }

    /// Another icon and nothing else: its place is kept from the start, so no text moves.
    func show(_ new: NSImage) {
        guard let icon, content != nil, icon.image !== new else { return }
        content?.icon = new
        icon.image = new
    }

    override func layout() {
        super.layout()
        guard let look else { return }
        ground?.frame = bounds
        var left = look.gap
        if let triangle {
            left += CGFloat(content?.depth ?? 0) * look.indent
            triangle.frame = NSRect(x: left, y: 0, width: look.indent, height: bounds.height)
            left += look.indent + look.gap / 2
        }
        if let icon {
            icon.frame = NSRect(x: left, y: ((bounds.height - look.icon) / 2).rounded(), width: look.icon, height: look.icon)
        }
        let height = label.intrinsicContentSize.height
        left = lead(look)
        label.frame = NSRect(x: left, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - left - look.gap, 0), height: height)
    }

    @objc private func pressTriangle() { onTriangle(self) }
}
