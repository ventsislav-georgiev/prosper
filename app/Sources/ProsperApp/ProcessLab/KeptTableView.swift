import AppKit
import ProcessMemoryCore
import ProsperEngineKernel
import SwiftUI

/// #3377: the table for a window in SwiftUI.
struct KeptTableView: NSViewRepresentable {
    let model: KeptTableModel
    /// ThemeStore.generation
    let generation: Int
    /// #3444: gives the list its menu.
    var saved: ProcessLabSaved?

    func makeNSView(context: Context) -> KeptTablePane {
        let pane = KeptTablePane(model: model)
        pane.files = saved.map { saved in NSHostingView(rootView: AnyView(Themed(keepsViews: true) { ProcessLabSavedMenu(saved: saved) })) }
        return pane
    }
    func updateNSView(_ view: KeptTablePane, context: Context) { view.look(at: generation) }
}

/// The filter, a line for what has to be said, and the table. It alone knows whether anything of it is on screen.
/// #3434: with how many values are held, and what lets all of them go.
final class KeptTablePane: NSView, NSSearchFieldDelegate {
    let model: KeptTableModel
    let controller: KeptTableController
    let field = NSSearchField(), message = NSTextField(labelWithString: "")
    let held = NSTextField(labelWithString: ""), letAllGo = NSButton(title: "Let All Go", target: nil, action: nil)
    let anyway = NSButton(title: "Put Back Anyway", target: nil, action: nil)
    /// #3444: the menu for saving and opening, beside the filter.
    var files: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let files { addSubview(files) }
            needsLayout = true
        }
    }
    /// Whether the person can see something of the window.
    var isSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) } { didSet { checkScreen() } }

    override var isFlipped: Bool { true }

    init(model: KeptTableModel) {
        self.model = model
        controller = KeptTableController(model: model)
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        field.placeholderString = "Filter"
        field.setAccessibilityLabel("Filter by name, address or type")
        field.toolTip = "Shows the rows with this text in their name, address or type"
        field.delegate = self
        field.focusRingType = .none
        message.lineBreakMode = .byTruncatingTail
        message.isHidden = true
        for (button, action, hint) in [(letAllGo, #selector(letGo), "The program may change all held values again"),
                                       (anyway, #selector(putBack), "Writes the values from before over those that are there now")] {
            (button.target, button.action, button.toolTip, button.bezelStyle, button.isHidden) = (self, action, hint, .rounded, true)
        }
        held.isHidden = true
        for view in [field, message, held, letAllGo, anyway, controller.scroll] { addSubview(view) }
        controller.outline.onFind = { [weak self] in self.map { _ = $0.window?.makeFirstResponder($0.field) } }
        controller.onSay = { [weak self] in self?.say() }
        model.undoManager = { [weak self] in self?.window?.undoManager }
        applyLook()
        say()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func look(at generation: Int) {
        guard controller.look(at: generation) else { return }
        applyLook()
        say()
    }

    private func applyLook() {
        field.font = .systemFont(ofSize: sz(12))
        for text in [message, held] { text.font = .systemFont(ofSize: sz(12)) }
        for button in [letAllGo, anyway] { button.font = .systemFont(ofSize: sz(12)) }
        needsLayout = true
    }

    @objc private func letGo() { model.hand?.letAllGo() }
    @objc private func putBack() { model.hand?.putBackAnyway() }

    /// Also while rows are going: the button is for them too.
    private func count() {
        let number = model.hand?.held ?? 0, text = number == 0 ? "" : "\(number.formatted(.number.locale(model.locale))) held"
        held.textColor = NSColor(Neon.textPrimary)
        let canPutBack = model.hand?.left?.box === model
        guard held.stringValue != text || anyway.isHidden == canPutBack else { return }
        held.stringValue = text
        (held.isHidden, letAllGo.isHidden, anyway.isHidden) = (number == 0, number == 0, !canPutBack)
        needsLayout = true
    }

    /// The end of the program first: it lasts.
    private func say() {
        count()
        let text = model.isGone ? [KeptTableWords.gone + " The rows stay.", model.problem].compactMap { $0 }.joined(separator: " ") : model.problem ?? ""
        message.textColor = NSColor(Neon.textPrimary)
        guard message.stringValue != text else { return }
        message.stringValue = text
        message.toolTip = text.isEmpty ? nil : text
        message.isHidden = text.isEmpty
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let gap = sz(6), high = max(sz(24), 22), width = max(bounds.width - 2 * gap, 0)
        // From the right: the button, then the number before it.
        var right = bounds.width - gap
        if !letAllGo.isHidden {
            let button = ceil(letAllGo.intrinsicContentSize.width) + 1, text = ceil(held.intrinsicContentSize.width) + 2, tall = ceil(held.intrinsicContentSize.height)
            letAllGo.frame = NSRect(x: right - button, y: gap, width: button, height: high)
            held.frame = NSRect(x: letAllGo.frame.minX - gap - text, y: gap + ((high - tall) / 2).rounded(), width: text, height: tall)
            right = held.frame.minX - gap
        }
        var left = gap
        if let files {
            let size = files.fittingSize, wide = ceil(size.width) + 1, tall = min(ceil(size.height), high)
            files.frame = NSRect(x: left, y: gap + ((high - tall) / 2).rounded(), width: wide, height: tall)
            left = files.frame.maxX + gap
        }
        field.frame = NSRect(x: left, y: gap, width: max(min(right - left, sz(260)), 0), height: high)
        var top = field.frame.maxY + gap
        if !message.stringValue.isEmpty {
            let button = anyway.isHidden ? 0 : ceil(anyway.intrinsicContentSize.width) + 1, line = anyway.isHidden ? sz(18) : high
            message.frame = NSRect(x: gap, y: top + ((line - sz(18)) / 2).rounded(), width: max(width - (button == 0 ? 0 : button + gap), 0), height: sz(18))
            anyway.frame = NSRect(x: bounds.width - gap - button, y: top, width: button, height: high)
            top += line + gap
        }
        controller.scroll.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(bounds.height - top, 0))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(Neon.card).setFill()
        bounds.intersection(dirtyRect).fill()      // macOS may ask for more than the view
    }

    func controlTextDidChange(_ notification: Notification) { model.setFilter(field.stringValue) }

    /// Down and Return go into the table.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(moveDown(_:)) || selector == #selector(insertNewline(_:)) else { return false }
        window?.makeFirstResponder(controller.outline)
        return true
    }

    // MARK: on screen

    override func viewWillMove(toWindow new: NSWindow?) {
        super.viewWillMove(toWindow: new)
        if let window { NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(checkScreen), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        checkScreen()
    }

    override func viewDidHide() {
        super.viewDidHide()
        checkScreen()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        checkScreen()
    }

    @objc private func checkScreen() { model.setOnScreen(window.map { !isHiddenOrHasHiddenAncestor && isSeen($0) } ?? false) }
}

// MARK: - The table

final class KeptTableNode: NSObject {
    let id: KeptID
    init(_ id: KeptID) { self.id = id }
}

final class KeptOutlineView: NSOutlineView {
    var onMenu: ((_ row: Int) -> NSMenu?)?
    var onCopy: (() -> Void)?, onPaste: (() -> Void)?, onDelete: (() -> Void)?, onRename: (() -> Void)?, onFind: (() -> Void)?, onHold: (() -> Void)?, onKeys: (() -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? { onMenu?(row(at: convert(event.locationInWindow, from: nil))) }

    @objc func copy(_ sender: Any?) { onCopy?() }
    @objc func paste(_ sender: Any?) { onPaste?() }

    /// As in the Process Inspector: Command-F from anywhere in the window, the others only while the table has the keys.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ProcessNSTableView.isCommand("f", event), let onFind {
            onFind()
            return true
        }
        if window?.firstResponder === self {
            for (letter, run) in [("c", onCopy), ("v", onPaste)] where ProcessNSTableView.isCommand(letter, event) {
                if !event.isARepeat { run?() }
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 36 where held.isEmpty, 76 where held.isEmpty: if !event.isARepeat { onRename?() }
        case 51 where held.isEmpty, 117 where held.isEmpty: if !event.isARepeat { onDelete?() }
        case 49 where held.isEmpty: if !event.isARepeat { onHold?() }
        case _ where held == .control && event.charactersIgnoringModifiers?.lowercased() == "h": if !event.isARepeat { onKeys?() }      // #3450
        default: super.keyDown(with: event)
        }
    }
}

@MainActor
final class KeptTableController: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    static let dragged = NSPasteboard.PasteboardType("com.prosper.processlab.rows")

    let scroll = NSScrollView(), outline = KeptOutlineView()
    let model: KeptTableModel
    var onSay: (() -> Void)?
    /// Shows the window for the names of values; a test takes it instead.
    var present: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.beginSheet($0) }
    /// Cells that were given another content, for the test that no other is touched.
    private(set) var changedCells = 0
    private var look = ProcessTableLook(generation: -1)
    private var nodes: [KeptID: KeptTableNode] = [:]
    private var isArranging = false
    /// The rows that take the name or the value being typed, and that text as it was.
    private var renaming: (ids: Set<KeptID>, name: String, field: NSTextField, isValue: Bool)?
    private var carried: Set<KeptID> = []

    init(model: KeptTableModel) {
        self.model = model
        super.init()
        for column in KeptColumn.allCases {
            let c = NSTableColumn(identifier: Self.id(column))
            c.headerCell = ProcessHeaderCell(textCell: KeptTableWords.title(column))
            c.minWidth = sz(Self.width(column).least)
            c.width = sz(Self.width(column).usual)
            outline.addTableColumn(c)
        }
        let hold = NSTableColumn(identifier: Self.hold)
        hold.headerCell = ProcessHeaderCell(textCell: "Hold")
        hold.headerToolTip = "Writes a value back as soon as the program changes it"
        (hold.minWidth, hold.width) = (sz(Self.holdWidth), sz(Self.holdWidth))
        outline.addTableColumn(hold)
        outline.outlineTableColumn = outline.tableColumns.first
        (outline.target, outline.doubleAction) = (self, #selector(doubleClicked))
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.allowsColumnReordering = false
        outline.allowsMultipleSelection = true
        outline.allowsEmptySelection = true
        outline.style = .plain
        outline.intercellSpacing = .zero
        outline.focusRingType = .none
        outline.cornerView = nil
        outline.setAccessibilityLabel("Kept values")
        outline.dataSource = self
        outline.delegate = self
        outline.registerForDraggedTypes([Self.dragged, .fileURL])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        outline.onMenu = { [weak self] in self?.menu(at: $0) }
        outline.onCopy = { [weak self] in self.map { $0.model.copy($0.selected) } }
        outline.onPaste = { [weak self] in self?.paste() }
        outline.onDelete = { [weak self] in self.map { if !$0.selected.isEmpty { $0.model.delete($0.selected) } } }
        outline.onRename = { [weak self] in self.map { $0.beginRename($0.selected) } }
        outline.onHold = { [weak self] in self.map { if !$0.selected.isEmpty { $0.model.switchHold($0.selected) } } }
        outline.onKeys = { [weak self] in self.map { $0.editKeys($0.selected) } }
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        model.onScreen = { [weak self] in self?.onScreen ?? [] }
        model.onRows = { [weak self] in self?.reload() }
        model.showRow = { [weak self] id in
            guard let self, !rows([id]).isEmpty else { return false }
            choose([id])
            return true
        }
        model.onValues = { [weak self] in self?.fillCells() }
        model.onOpen = { [weak self] in self?.openAgain($0) }
        model.onTyping = { [weak self] in self.flatMap { table in table.renaming.flatMap { table.id(at: table.outline.row(for: $0.field)) } } }
        applyLook()
        reload()
    }

    static let hold = NSUserInterfaceItemIdentifier("hold"), holdWidth: CGFloat = 60
    private static func id(_ column: KeptColumn) -> NSUserInterfaceItemIdentifier { .init("\(column)") }
    private static func column(_ c: NSTableColumn?) -> KeptColumn? { KeptColumn.allCases.first { id($0) == c?.identifier } }
    /// With the boxes for holding they fit into the smallest window (860, less a scroll bar).
    private static func width(_ column: KeptColumn) -> (least: CGFloat, usual: CGFloat) {
        switch column {
        case .name: (140, 200)
        case .address: (100, 140)
        case .kind: (90, 170)
        case .value: (100, 150)
        }
    }

    // MARK: look

    /// true: the look is another one.
    func look(at generation: Int) -> Bool {
        guard generation != look.generation else { return false }
        look = ProcessTableLook(generation: generation)
        applyLook()
        reload()
        return true
    }

    private func applyLook() {
        outline.rowHeight = look.rowHeight
        outline.indentationPerLevel = look.indent
        outline.backgroundColor = look.background
        scroll.backgroundColor = look.background
        outline.headerView?.frame.size.height = look.headerHeight
        for c in outline.tableColumns {
            if c.identifier == Self.hold { (c.minWidth, c.width) = (sz(Self.holdWidth), max(c.width, sz(Self.holdWidth))) }
            guard let column = Self.column(c) else { continue }
            c.minWidth = sz(Self.width(column).least)
            c.width = max(c.width, c.minWidth)
        }
        scroll.tile()
        markHeader()
    }

    private func markHeader() {
        for c in outline.tableColumns {
            guard let column = Self.column(c) else { continue }
            let title = KeptTableWords.title(column), sort = model.sort.flatMap { $0.column == column ? $0 : nil }
            c.headerCell.stringValue = title + (sort.map { $0.isDescending ? " \u{2193}" : " \u{2191}" } ?? "")
            c.headerCell.state = sort == nil ? .off : .on
            c.headerCell.setAccessibilityLabel("\(title), " + (sort.map { $0.isDescending ? "sorted descending" : "sorted ascending" } ?? "not sorted"))
            c.headerToolTip = column == .value ? "Sorts by the values known now. Rows that were not on screen yet come last." : nil
        }
        outline.headerView?.needsDisplay = true
    }

    func outlineView(_ outlineView: NSOutlineView, didClick tableColumn: NSTableColumn) {
        if let column = Self.column(tableColumn) { model.click(column) }
    }

    // MARK: rows

    private func node(_ id: KeptID) -> KeptTableNode {
        if let node = nodes[id] { return node }
        let node = KeptTableNode(id)
        nodes[id] = node
        return node
    }

    private func id(at row: Int) -> KeptID? { row < 0 || row >= outline.numberOfRows ? nil : (outline.item(atRow: row) as? KeptTableNode)?.id }
    private func rows(_ ids: Set<KeptID>) -> IndexSet { IndexSet((0..<outline.numberOfRows).filter { row in id(at: row).map(ids.contains) ?? false }) }
    var selected: Set<KeptID> { Set(outline.selectedRowIndexes.compactMap(id(at:))) }
    var shown: [KeptID] { (0..<outline.numberOfRows).compactMap(id(at:)) }

    private var onScreen: [KeptID] {
        let range = outline.rows(in: outline.visibleRect)
        return (range.location..<range.location + range.length).compactMap(id(at:))
    }

    /// Selection and scroll place stay. #3527: a name that is being typed goes on in its row, and is given up when that is not shown any more;
    /// a value is given up, since only Return writes one.
    private func reload() {
        let typing = renaming.map { (now: $0, text: $0.field.currentEditor()?.string ?? $0.field.stringValue, place: $0.field.currentEditor()?.selectedRange) }
        renaming = nil
        // #3625: it was said of a value that is given up here.
        if typing?.now.isValue == true, let roomSaid, model.problem == roomSaid { model.say(nil) }
        let chosen = selected, place = scroll.contentView.bounds.origin
        isArranging = true
        nodes = nodes.filter { model.list[$0.key] != nil }
        markHeader()
        outline.reloadData()
        open(below: nil)
        outline.selectRowIndexes(rows(chosen), byExtendingSelection: false)
        isArranging = false
        if let typing {
            if !typing.now.isValue { beginRename(typing.now.ids) }
            if let field = renaming?.field {
                if let editor = field.currentEditor() {
                    editor.string = typing.text
                    if let place = typing.place { editor.selectedRange = place }
                } else { field.stringValue = typing.text }
            } else { model.typingEnded() }
        }
        let clip = scroll.contentView, back = clip.constrainBoundsRect(NSRect(origin: place, size: clip.bounds.size)).origin
        if back != clip.bounds.origin {
            clip.scroll(to: back)
            scroll.reflectScrolledClipView(clip)
        }
        onSay?()
    }

    private func open(below parent: KeptID?) {
        for id in model.children[parent] ?? [] where model.children[id] != nil {
            // The outline itself keeps what a filter opened.
            guard model.isFiltering || model.list.isOpen(id) else {
                outline.collapseItem(node(id))
                continue
            }
            outline.expandItem(node(id))
            open(below: id)
        }
    }

    /// #3508: as the list has it now. Below a closed row it comes when that one is opened.
    private func openAgain(_ id: KeptID) {
        guard !model.isFiltering, model.children[id] != nil, outline.row(forItem: node(id)) >= 0 else { return }
        let was = isArranging
        isArranging = true
        defer { isArranging = was }
        guard model.list.isOpen(id) else { return outline.collapseItem(node(id)) }
        outline.expandItem(node(id))
        open(below: id)
    }

    private func fillCells() {
        outline.enumerateAvailableRowViews { view, row in
            guard let id = self.id(at: row) else { return }
            self.fill(view as? ProcessRowView, id)
            for (n, column) in KeptColumn.allCases.enumerated() where n < view.numberOfColumns {
                if let cell = view.view(atColumn: n) as? KeptCell, self.fill(cell, id, column) { self.changedCells += 1 }
            }
            let last = KeptColumn.allCases.count
            if last < view.numberOfColumns { (view.view(atColumn: last) as? KeptHoldCell)?.show(self.model.holdContent(id), self.look, self.look.paint(self.model.paint(id))) }
        }
        onSay?()
    }

    private func fill(_ view: ProcessRowView?, _ id: KeptID) { view?.show(model.spoken(id), look, model.paint(id)) }

    private func fill(_ cell: KeptCell, _ id: KeptID, _ column: KeptColumn) -> Bool {
        guard renaming?.field !== cell.label else { return false }
        return cell.show(model.content(id, column), look.paint(model.paint(id)), look, choiceObstacle: model.choiceObstacle)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { model.children[(item as? KeptTableNode)?.id]?.count ?? 0 }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? KeptTableNode).map { model.children[$0.id] != nil } ?? false }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let rows = model.children[(item as? KeptTableNode)?.id] ?? []
        return rows.indices.contains(index) ? node(rows[index]) : NSNull()
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        guard let node = item as? KeptTableNode else { return nil }
        let view = ProcessRowView()
        fill(view, node.id)
        return view
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? KeptTableNode else { return nil }
        if tableColumn?.identifier == Self.hold {
            let cell = KeptHoldCell()
            cell.onSwitch = { [weak self] in self?.model.switchHold([node.id]) }
            cell.onWays = { [weak self, weak cell] in
                guard let self, let cell else { return }
                holdMenu([node.id]).popUp(positioning: nil, at: NSPoint(x: 0, y: cell.bounds.maxY), in: cell)
            }
            cell.show(model.holdContent(node.id), look, look.paint(model.paint(node.id)))
            return cell
        }
        guard let column = Self.column(tableColumn) else { return nil }
        let cell = KeptCell()
        cell.onChoices = { [weak self, weak cell] in
            guard let self, let cell, let menu = choiceMenu([node.id]) else { return }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: cell.bounds.maxY), in: cell)
        }
        _ = fill(cell, node.id, column)
        return cell
    }

    func outlineViewItemDidExpand(_ notification: Notification) { keepOpen(notification, true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { keepOpen(notification, false) }

    /// While a filter opens all rows, opening and closing is not kept.
    private func keepOpen(_ notification: Notification, _ isOpen: Bool) {
        guard !isArranging, !model.isFiltering, let node = notification.userInfo?["NSObject"] as? KeptTableNode else { return }
        model.setOpen(node.id, isOpen)
        if isOpen { openAgain(node.id) }
    }

    // MARK: name

    /// In the first of these rows; the name goes to all of them.
    func beginRename(_ ids: Set<KeptID>) {
        endOther()
        guard let row = rows(ids).first, let id = id(at: row), let content = model.list[id] else { return }
        outline.scrollRowToVisible(row)
        guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? KeptCell else { return }
        let name = KeptTableWords.clean(content.name)
        cell.label.stringValue = name
        cell.label.placeholderString = KeptWords.name(KeptContent(data: content.data))
        cell.label.isEditable = true
        cell.label.delegate = self
        renaming = (ids, name, cell.label, false)
        outline.window?.makeFirstResponder(cell.label)
    }

    @objc private func doubleClicked() {
        guard let id = id(at: outline.clickedRow), outline.clickedColumn >= 0 else { return }
        if Self.column(outline.tableColumns[outline.clickedColumn]) == .value { beginChange([id]) }
    }

    /// #3434: one row in its place, more of them in a sheet. Only Return writes. #3527: the sheet says how many, so it is also for one row
    /// whose value goes to others, which may be closed or not fit the filter.
    func beginChange(_ ids: Set<KeptID>) {
        endOther()
        if let why = model.choiceObstacle { return model.say(why) }
        let own = ids.filter { model.list[$0]?.data != nil }, takers = model.takers(ids), below = takers.count - own.count
        guard own.count < 2, below == 0 else {
            guard let window = outline.window else { return }
            // #3508: a group can hand a value on that it has not itself.
            let ids = own.union(ids.filter { model.list[$0]?.below.contains(.changes) == true })
            let kinds = Set(takers.compactMap { model.list[$0]?.data?.kind })
            return present(KeptValueWindow(count: takers.count, below: below, kinds: kinds, locale: model.locale) { [weak model] in model?.change(ids, to: $0) }, window)
        }
        guard let row = rows(own).first, let id = id(at: row), let value = model.typedValue(id), let column = KeptColumn.allCases.firstIndex(of: .value) else { return }
        outline.scrollRowToVisible(row)
        outline.scrollColumnToVisible(column)
        guard let cell = outline.view(atColumn: column, row: row, makeIfNecessary: true) as? KeptCell else { return }
        cell.label.stringValue = value
        cell.label.isEditable = true
        cell.label.delegate = self
        renaming = (own, value, cell.label, true)
        sayRoom(value)
        outline.window?.makeFirstResponder(cell.label)
    }

    /// #3590: what will not fit its row, or not fill it, is said while it is typed.
    func controlTextDidChange(_ notification: Notification) {
        if let renaming, renaming.isValue { sayRoom(renaming.field.currentEditor()?.string ?? renaming.field.stringValue) }
    }

    /// #3625: what was said last of what is typed.
    private var roomSaid: String?
    private func sayRoom(_ typed: String) {
        guard let kind = renaming?.ids.first.flatMap({ model.list[$0]?.data?.kind }), kind.hasRoom else { return }
        let text = KeptWords.room(typed, kind, locale: model.locale)
        roomSaid = text
        if text != model.problem { model.say(text) }
    }

    /// By Return the keys go back to the table; by a click they go where the person clicked.
    func controlTextDidEndEditing(_ notification: Notification) {
        let isReturn = notification.userInfo?["NSTextMovement"] as? Int == NSTextMovement.return.rawValue
        endRename(keeps: isReturn || renaming?.isValue != true, takesKeys: isReturn)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard renaming != nil, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        endRename(keeps: false, takesKeys: true)
        return true
    }

    /// #3527: what is being typed elsewhere ends as by a click there.
    private func endOther() { if let renaming { endRename(keeps: !renaming.isValue, takesKeys: true) } }

    private func endRename(keeps: Bool, takesKeys: Bool) {
        guard let now = renaming else { return }
        renaming = nil
        let typed = now.field.stringValue
        if takesKeys { outline.window?.makeFirstResponder(outline) }
        (now.field.isEditable, now.field.isSelectable) = (false, false)
        now.field.placeholderString = nil
        // One untouched name does not go to the other rows by a stray Return.
        if now.isValue {
            // #3590: said of what was being typed.
            if let kind = now.ids.first.flatMap({ model.list[$0]?.data?.kind }), kind.hasRoom { model.say(nil) }
            // The old value first: the new one stands there when the tool has written it.
            reload()
            if keeps, typed != now.name { model.change(now.ids, to: typed) }
        } else if keeps, typed != now.name { model.rename(now.ids, to: typed) } else { reload() }
        // #3527: a group may have waited with closing.
        model.typingEnded()
    }

    func newGroup() {
        guard let group = model.newGroup(selected) else { return }
        // It can stand in a closed row, or not fit the filter.
        choose([group])
        beginRename([group])
    }

    private func paste() {
        let new = model.paste(after: selected)
        if !new.isEmpty { choose(Set(new)) }
    }

    private func choose(_ ids: Set<KeptID>) {
        let rows = rows(ids)
        outline.selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first { outline.scrollRowToVisible(first) }
    }

    // MARK: menu

    /// A row that is not selected is selected first, as Finder does.
    func menu(at row: Int) -> NSMenu {
        if id(at: row) == nil { outline.deselectAll(nil) }
        else if !outline.selectedRowIndexes.contains(row) { outline.selectRowIndexes([row], byExtendingSelection: false) }
        let ids = selected, rows = ids.compactMap { model.list[$0] }, data = rows.compactMap(\.data), menu = Self.menu()
        func add(_ title: String, to menu: NSMenu, isOn: Bool = false, isEnabled: Bool = true, run: @escaping (KeptTableController) -> Void) {
            let item = ProcessMenuItem(title: title) { [weak self] in if let self { run(self) } }
            item.state = isOn ? .on : .off
            item.isEnabled = isEnabled
            menu.addItem(item)
        }
        func addMenu(_ title: String, _ below: NSMenu?) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = below
            item.isEnabled = below != nil
            menu.addItem(item)
        }
        add("Rename\u{2026}", to: menu, isEnabled: !ids.isEmpty) { $0.beginRename(ids) }
        add(ids.isEmpty ? "New Group" : "New Group from Selection", to: menu) { $0.newGroup() }
        menu.addItem(.separator())

        let colors = Self.menu()
        add("None", to: colors, isOn: rows.allSatisfy { $0.color == nil }) { $0.model.setColor(ids, nil) }
        for color in KeptColor.allCases {
            add(color.rawValue.capitalized, to: colors, isOn: rows.allSatisfy { $0.color == color }) { $0.model.setColor(ids, color) }
        }
        addMenu("Color", ids.isEmpty ? nil : colors)
        let kinds = Self.menu()
        for kind in ValueType.allCases {
            add(KeptWords.kind(kind), to: kinds, isOn: data.allSatisfy { $0.kind == .number(kind) }) { $0.model.setKind(ids, kind) }
        }
        add(KeptBitsWindow.item, to: kinds, isOn: data.allSatisfy { if case .bits = $0.kind { true } else { false } }) { $0.editBits(ids) }
        kinds.items.last?.toolTip = "Only some bits of the bytes at the address"
        // #3590
        add(KeptTextWindow.What.text.item, to: kinds, isOn: data.allSatisfy { if case .text = $0.kind { true } else { false } }) { $0.editText(ids, .text) }
        kinds.items.last?.toolTip = "So many bytes at the address, read as letters"
        add(KeptTextWindow.What.bytes.item, to: kinds, isOn: data.allSatisfy { if case .bytes = $0.kind { true } else { false } }) { $0.editText(ids, .bytes) }
        kinds.items.last?.toolTip = "So many bytes at the address, as they are"
        // #3568: those that rows of this list have; #3573: and those of the settings.
        let own = model.offeredTypes
        if !own.isEmpty { kinds.addItem(.separator()) }
        for (type, title) in own {
            add(title, to: kinds, isOn: data.allSatisfy { $0.kind == .ownType(type) }) { $0.model.setKind(ids, .ownType(type)) }
            kinds.items.last?.toolTip = KeptTableWords.clean(type.formula)
        }
        if model.types != nil {
            kinds.addItem(.separator())
            add(ProcessLabTypesWindow.item, to: kinds) { $0.editTypes() }
            kinds.items.last?.toolTip = "Makes, changes and deletes value types of your own"
        }
        addMenu("Type", data.isEmpty ? nil : kinds)
        if data.isEmpty { menu.items.last?.toolTip = KeptWords.refusal(ids.isEmpty ? .nothingChosen : .groupsOnly, locale: model.locale) }
        let shows = Self.menu()
        for show in KeptShow.allCases {
            add(KeptWords.show(show), to: shows, isOn: data.allSatisfy { $0.show == show }, isEnabled: data.allSatisfy { show.fits($0.kind) }) {
                $0.model.setShow(ids, show)
            }
            if shows.items.last?.isEnabled == false, data.contains(where: { $0.kind.asOwnType != nil }) { shows.items.last?.toolTip = KeptTableWords.oneLook }
        }
        addMenu("Show Value", data.isEmpty ? nil : shows)
        addMenu("Set Value", choiceMenu(ids))
        if let why = model.choiceObstacle { menu.items.last?.toolTip = why }
        // #3527: each of these acts says how many more rows it reaches.
        let takers = model.takers(ids)
        add("Change Value" + KeptTableWords.also(takers.count - data.count, locale: model.locale) + "\u{2026}", to: menu, isEnabled: !takers.isEmpty && model.choiceObstacle == nil) { $0.beginChange(ids) }
        add(KeptAddressWindow.item, to: menu, isEnabled: ids.count == 1 && !data.isEmpty) { $0.editAddress(ids) }      // #3488
        // #3508: of the row that was pressed, also among more chosen ones.
        let pressed = id(at: row), canMove = pressed.map(model.list.isFixed) ?? false
        add(KeptMoveWindow.item, to: menu, isEnabled: canMove) { if let pressed { $0.moveRows(pressed, chosen: ids) } }
        menu.items.last?.toolTip = canMove ? "Moves this row, and others with it, by the distance to its new address" : KeptMoveWindow.notFixed
        addMenu("Hold", data.isEmpty || model.choiceObstacle != nil ? nil : holdMenu(ids))
        addMenu(KeptTableWords.below, belowMenu(ids))      // #3508
        if menu.items.last?.isEnabled == false { menu.items.last?.toolTip = KeptTableWords.nothingBelow }
        add("Names for Values\u{2026}", to: menu, isEnabled: !data.isEmpty) { $0.editChoices(ids) }
        // #3445: the address as it was last worked out.
        let address: UInt64? = if ids.count == 1, let id = ids.first, case .at(let at)? = model.list.address(of: id) { at } else { nil }
        add("Show Bytes", to: menu, isEnabled: address != nil && model.onShowBytes != nil && !model.isGone) { if let address { $0.model.onShowBytes?(address) } }
        add(ProcessLabCodeWindow.showTitle, to: menu, isEnabled: address != nil && model.onShowCode != nil && !model.isGone) { if let address { $0.model.onShowCode?(address) } }      // #3481
        if data.count == 1, ids.count == 1, let id = ids.first, data.first?.path != nil { addMenu("Show Bytes of a Pointer", pointerMenu(id)) }        // #3488
        add("Hotkeys\u{2026}", to: menu, isEnabled: ids.count == 1 && !data.isEmpty && model.hotkeys != nil) { $0.editKeys(ids) }
        menu.items.last?.toolTip = "Keys that change or hold this value while the program is open (\u{2303}H)"
        if let show = model.onStructure {        // #3453
            let all = outline.selectedRowIndexes.compactMap(id(at:)).compactMap { id -> UInt64? in if case .at(let address)? = model.list.address(of: id) { address } else { nil } }
            for (title, adds) in [(ProcessLabStructures.showTitle, false), (ProcessLabStructures.addTitle, true)] {
                add(title, to: menu, isEnabled: !all.isEmpty && !model.isGone) { _ in show(all, adds) }
            }
        }
        // #3468
        let inPanel = model.panelRows(ids), isInPanel = !inPanel.isEmpty && inPanel.allSatisfy { model.list[$0]?.isInPanel == true }
        add(ProcessLabSmallPanel.tick, to: menu, isOn: isInPanel, isEnabled: !inPanel.isEmpty) { $0.model.setInPanel(inPanel, !isInPanel) }
        menu.items.last?.toolTip = "The small panel floats above other windows and shows only the rows ticked for it"
        // #3497, #3443
        menu.addItem(processLabWaysItem(address, isOn: model.onWays != nil && !model.isGone) { [weak self] in self?.model.onWays?($0) })
        menu.addItem(processLabNameItem(address, isOn: model.nameSheet != nil) { [weak self] in
            if let self, let window = outline.window, let sheet = model.nameSheet?($0, rows.first?.name ?? "") { present(sheet, window) }
        })
        menu.addItem(processLabUsesItem(model.isGone ? nil : address, .users, model.uses) { [weak self] in if let self, let window = outline.window { present($0, window) } })      // #3485
        menu.addItem(.separator())
        add("Copy", to: menu, isEnabled: !ids.isEmpty) { $0.model.copy(ids) }
        add("Paste", to: menu) { $0.paste() }
        add("Delete", to: menu, isEnabled: !ids.isEmpty) { $0.model.delete(ids) }
        return menu
    }

    private static func menu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        return menu
    }

    /// #3434
    func holdMenu(_ ids: Set<KeptID>) -> NSMenu {
        let menu = Self.menu(), rows = ids.filter { model.list[$0]?.data != nil }, now = Set(rows.map { model.hand?.holds[$0]?.way })
        func also(_ option: KeptBelow) -> String { KeptTableWords.also(model.list.rowsBelow(rows, passing: option).count, locale: model.locale) }
        let held = also(.holds)
        for way in KeptHoldWay.allCases {
            let item = ProcessMenuItem(title: way.title + held) { [weak model] in model?.hold(rows, way) }
            item.state = now == [way] ? .on : .off
            item.isEnabled = rows.allSatisfy { model.list[$0]?.data.flatMap { way.way($0.kind) } != nil }
            if !item.isEnabled { item.toolTip = ProcessLabHand.whyNot(rows.compactMap { model.list[$0]?.data?.kind }) }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let off = ProcessMenuItem(title: "Let Go" + also(.letsGo)) { [weak model] in model?.hold(rows, nil) }
        off.isEnabled = now != [nil]
        menu.addItem(off)
        return menu
    }

    /// #3508: what a row does to those below it. Nil: none of these has any.
    func belowMenu(_ ids: Set<KeptID>) -> NSMenu? {
        let rows = ids.filter { !model.list.children(of: $0).isEmpty }
        guard !rows.isEmpty else { return nil }
        let menu = Self.menu()
        for option in KeptBelow.all {
            let isOn = rows.allSatisfy { model.list[$0]?.below.contains(option) == true }
            let item = ProcessMenuItem(title: KeptTableWords.title(option)) { [weak model] in model?.setBelow(rows, option, !isOn) }
            item.state = isOn ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    /// The names of values; nil when there are none or nothing takes them.
    func choiceMenu(_ ids: Set<KeptID>) -> NSMenu? {
        let choices = model.choices(of: ids)
        guard model.choiceObstacle == nil, !choices.isEmpty else { return nil }
        let menu = Self.menu(), now = Set(ids.map { model.list.choice(of: $0) })
        let also = KeptTableWords.also(model.takers(ids).count - ids.count { model.list[$0]?.data != nil }, locale: model.locale)
        for choice in choices {
            let item = ProcessMenuItem(title: KeptTableWords.clean("\(choice.name) (\(choice.value))") + also) { [weak model] in model?.choose(choice, for: ids) }
            item.state = now == [choice] ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    /// #3450: of one row.
    func editKeys(_ ids: Set<KeptID>) {
        guard ids.count == 1, let id = ids.first, model.list[id]?.data != nil, let window = outline.window, let hotkeys = model.hotkeys else { return }
        present(hotkeys.sheet(for: .row(id)), window)
    }

    func editChoices(_ ids: Set<KeptID>) {
        guard let window = outline.window else { return }
        let text = Set(ids.compactMap { model.list[$0]?.data?.choicesText })
        let sheet = KeptChoicesWindow(text: text.count == 1 ? text.first ?? "" : "") { [weak model] in model?.setChoices(ids, $0) }
        present(sheet, window)
    }

    // MARK: drag

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        let mark = NSPasteboardItem()
        mark.setString("", forType: Self.dragged)       // which rows they are is kept here: nothing of them leaves the window
        return mark
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
        carry(Set(draggedItems.compactMap { ($0 as? KeptTableNode)?.id }))
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { carry([]) }

    func carry(_ ids: Set<KeptID>) { carried = ids }

    func spot(_ item: Any?, _ index: Int) -> KeptSpot? {
        model.spot(for: carried, below: (item as? KeptTableNode)?.id, at: index == NSOutlineViewDropOnItemIndex ? nil : index)
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        if info.draggingSource as? NSOutlineView !== outline, model.onFile != nil, Self.file(info.draggingPasteboard) != nil {
            outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
            return .copy
        }
        return info.draggingSource as? NSOutlineView === outline && spot(item, index) != nil ? .move : []
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard info.draggingSource as? NSOutlineView === outline else {
            guard let file = Self.file(info.draggingPasteboard), let onFile = model.onFile else { return false }
            onFile(file)
            return true
        }
        return drop(on: item, index)
    }

    /// #3444: one file and no more, on this Mac.
    static func file(_ board: NSPasteboard) -> URL? {
        let all = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return all.count == 1 ? all.first : nil
    }

    func drop(on item: Any?, _ index: Int) -> Bool {
        guard let spot = spot(item, index) else { return false }
        model.move(carried, to: spot)
        return true
    }
}

// MARK: - A cell

final class KeptCell: NSView {
    let label = NSTextField(labelWithString: "")
    /// Opens the names of the value.
    let button = NSButton(title: "\u{25BE}", target: nil, action: nil)
    var onChoices: (() -> Void)?
    private(set) var content: KeptCellContent?
    private var generation: Int?, fill: NSColor?, ink: NSColor?, mark: NSColor?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        label.drawsBackground = false
        label.isBordered = false
        label.focusRingType = .none
        button.isBordered = false
        button.isHidden = true
        button.target = self
        button.action = #selector(openChoices)
        button.setAccessibilityLabel("Choose a value")
        addSubview(label)
        addSubview(button)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func openChoices() { onChoices?() }

    /// false: it shows this already.
    func show(_ new: KeptCellContent, _ paint: ProcessRowPaint?, _ look: ProcessTableLook, choiceObstacle: String?) -> Bool {
        button.isEnabled = choiceObstacle == nil
        button.toolTip = choiceObstacle ?? "Choose a value"
        let mark = new.isChanged ? look.paint(.changed) : nil, on = mark ?? paint
        let ink = new.isDim ? on?.dim ?? look.dim : on?.text ?? look.text
        guard content != new || generation != look.generation || self.ink != ink || self.mark != mark?.fill else { return false }
        (content, generation, self.ink, self.mark) = (new, look.generation, ink, mark?.fill)
        label.stringValue = new.text
        label.font = look.digits
        label.textColor = ink
        button.isHidden = !new.hasChoices
        button.contentTintColor = ink
        button.font = look.font
        toolTip = new.hint.isEmpty ? nil : new.hint
        needsLayout = true
        needsDisplay = true
        return true
    }

    override func layout() {
        super.layout()
        let wide = button.isHidden ? 0 : sz(18), high = min(ceil(label.intrinsicContentSize.height), bounds.height)
        label.frame = NSRect(x: sz(4), y: ((bounds.height - high) / 2).rounded(), width: max(bounds.width - sz(8) - wide, 0), height: high)
        button.frame = NSRect(x: bounds.width - wide - sz(2), y: 0, width: wide, height: bounds.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let mark else { return }
        mark.setFill()
        bounds.fill()
    }
}

// MARK: - The names for values

/// A sheet with one "value = name" a line. It stays open and says what is wrong until all of it can be taken.
final class KeptChoicesWindow: NSWindow {
    let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 180)), fault = NSTextField(wrappingLabelWithString: "")
    private let save: (String) -> String?

    init(text now: String, save: @escaping (String) -> String?) {
        self.save = save
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 320), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        title = "Names for Values"
        let hint = NSTextField(wrappingLabelWithString: "One value and its name a line, as in 1 = On.")
        let scroll = NSScrollView()
        text.string = now
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.isRichText = false
        text.allowsUndo = true
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.autoresizingMask = [.width]
        text.setAccessibilityLabel("Names for values")
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        fault.textColor = .systemRed
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(close(_:))), ok = NSButton(title: "Save", target: self, action: #selector(take))
        cancel.keyEquivalent = "\u{1B}"
        let content = NSView()
        for (view, frame) in [(hint, NSRect(x: 20, y: 286, width: 360, height: 18)), (scroll, NSRect(x: 20, y: 96, width: 360, height: 182)),
                              (fault, NSRect(x: 20, y: 54, width: 360, height: 36)), (cancel, NSRect(x: 200, y: 14, width: 90, height: 30)),
                              (ok, NSRect(x: 292, y: 14, width: 90, height: 30))] as [(NSView, NSRect)] {
            view.frame = frame
            content.addSubview(view)
        }
        contentView = content
        initialFirstResponder = text
    }

    @objc func take() {
        guard let why = save(text.string) else { return close(nil) }
        fault.stringValue = why
    }

    @objc private func close(_ sender: Any?) { if let sheetParent { sheetParent.endSheet(self) } else { orderOut(nil) } }
}
