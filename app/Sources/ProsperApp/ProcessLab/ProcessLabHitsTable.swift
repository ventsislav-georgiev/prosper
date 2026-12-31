import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3400: the hits. Rows are made for what is on screen; their values come from the session, which is told which they are.
struct ProcessLabHitsView: NSViewRepresentable {
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession
    /// ThemeStore.generation
    let generation: Int

    func makeNSView(context: Context) -> ProcessLabHitsPane { ProcessLabHitsPane(model) }
    func updateNSView(_ view: ProcessLabHitsPane, context: Context) {
        view.look(at: generation)
        view.update()
    }
}

final class ProcessLabHitsPane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    enum Column: String, CaseIterable {
        case address, now, old
        var title: String {
            switch self {
            case .address: "Address"
            case .now: "Value now"
            case .old: "Value at the search"
            }
        }
        var width: (least: CGFloat, usual: CGFloat) { self == .address ? (110, 170) : (90, 130) }
    }
    static let most = 10_000_000

    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var model: ProcessLabModel?
    private var look = ProcessTableLook(generation: -1)
    private var listed: (turn: Int, count: Int) = (-1, 0), hits: [Int: ProcessLabHit] = [:]
    /// #3434: the result whose value is typed over, and the value as it was.
    private var typing: (hit: ProcessLabHit, was: String, cell: ProcessLabHitCell)?
    /// Shows the sheet for several values; a test takes it instead.
    var present: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.beginSheet($0) }
    /// For the test: rows that were made.
    private(set) var made = 0
    /// Whether the person can see something of the window.
    var isSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) } { didSet { tell() } }

    override var isFlipped: Bool { true }

    init(_ model: ProcessLabModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 200))
        for column in Column.allCases {
            let one = NSTableColumn(identifier: .init(column.rawValue))
            one.headerCell = ProcessHeaderCell(textCell: column.title)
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
        table.setAccessibilityLabel("Results")
        (table.dataSource, table.delegate, table.target) = (self, self, self)
        table.doubleAction = #selector(doubleClicked)
        table.onCopy = { [weak self] in self.map { $0.model?.copy($0.table.selectedRowIndexes) } }
        table.onOpen = { [weak self] _ in
            guard let self, !table.selectedRowIndexes.isEmpty else { return false }
            model.keep(table.selectedRowIndexes)
            return true
        }
        table.onMenu = { [weak self] row, _ in self?.menu(at: row) }
        table.onEscape = { [weak self] in self?.model?.escape() ?? false }
        model.own.showHit = { [weak self] in self?.choose($0) }       // #3443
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

    func update() {
        guard let session = model?.session else { return }
        hits = Dictionary(session.hits.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let new = (turn: session.listTurn, count: min(max(session.count, 0), Self.most))
        if new != listed {
            let isOther = new.turn != listed.turn
            typing = nil
            listed = new
            table.reloadData()
            if isOther {
                table.deselectAll(nil)
                // Below the header, which lies over the clip view.
                scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentView.contentInsets.top))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            // Not while SwiftUI draws: the session publishes.
            DispatchQueue.main.async { [weak self] in self?.tell() }
        } else { fill() }
    }

    private func fill() {
        table.enumerateAvailableRowViews { view, row in
            (view as? ProcessRowView)?.show(spoken(row), look)
            for (n, column) in Column.allCases.enumerated() where n < view.numberOfColumns {
                if let cell = view.view(atColumn: n) as? ProcessLabHitCell, cell !== self.typing?.cell { cell.show(self.text(row, column), self.look) }
            }
        }
    }

    // MARK: what a row says

    func text(_ row: Int, _ column: Column) -> ProcessLabHitCell.Text {
        guard let hit = hits[row], let model else { return .init(text: KeptTableWords.unknown, isDim: true) }
        let isOld = model.session.isOld
        switch column {
        case .address:
            // #3443: an own name stands in its place.
            let name = model.own.shown(at: hit.at)
            return .init(text: name ?? model.address(hit), isDim: isOld, hint: name.map { "\($0)\n\(model.address(hit))\n\(PlaceText.hex(hit.at))" })
        case .now where model.hand.addresses.contains(hit.at): return .init(text: hit.now + KeptTableWords.going, isDim: true)
        case .now: return .init(text: hit.now, isDim: isOld || !hit.canBeRead, isChanged: hit.hasChanged)
        case .old: return .init(text: hit.old, isDim: isOld)
        }
    }

    func spoken(_ row: Int) -> String {
        guard let hit = hits[row], let model else { return "" }
        return "\(model.own.shown(at: hit.at) ?? model.address(hit)), \(hit.now)" + (hit.hasChanged ? ", changed" : "") + ", at the search \(hit.old)"
    }

    func numberOfRows(in tableView: NSTableView) -> Int { listed.count }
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
    func tableViewSelectionDidChange(_ notification: Notification) { model?.chosen = table.selectedRowIndexes }

    @objc private func doubleClicked() {
        guard table.clickedRow >= 0 else { return }
        if table.clickedColumn == Column.allCases.firstIndex(of: .now), model?.whyNotChange == nil { return beginChange([table.clickedRow]) }
        model?.keep(table.selectedRowIndexes)
    }

    // MARK: a value typed over (#3434)

    func menu(at row: Int) -> NSMenu? {
        guard row >= 0, let model else { return nil }
        if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let rows = table.selectedRowIndexes, menu = NSMenu(), why = model.whyNotChange
        menu.autoenablesItems = false
        let change = ProcessMenuItem(title: "Change Value\u{2026}") { [weak self] in self?.beginChange(rows) }
        (change.isEnabled, change.toolTip) = (why == nil, why)
        let keep = ProcessMenuItem(title: "Keep") { [weak model] in model?.keep(rows) }
        keep.isEnabled = model.whyNotKeep == nil
        let address = rows.count == 1 ? rows.first.flatMap { hits[$0]?.at } : nil
        menu.items = [change, keep, processLabNameItem(address) { [weak self] in
            if let self, let window, let model = self.model { present(model.own.sheet(for: $0, ""), window) }
        }]
        return menu
    }

    /// #3443: where a person went.
    private func choose(_ row: Int) {
        guard row >= 0, row < table.numberOfRows else { return }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    /// One in its place, more of them in a sheet. Only Return writes.
    func beginChange(_ rows: IndexSet) {
        guard let model, model.whyNotChange == nil, let row = rows.first else { return }
        guard rows.count == 1 else {
            guard let window else { return }
            return present(KeptValueWindow(count: rows.count, locale: model.session.panel.locale) { [weak model] in model?.change(rows, to: $0) }, window)
        }
        guard let hit = hits[row], let column = Column.allCases.firstIndex(of: .now) else { return }
        table.scrollRowToVisible(row)
        guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? ProcessLabHitCell else { return }
        let value = hit.canBeRead ? hit.now : ""
        cell.type(value, look)
        cell.label.delegate = self
        typing = (hit, value, cell)
        window?.makeFirstResponder(cell.label)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        endChange(writes: notification.userInfo?["NSTextMovement"] as? Int == NSTextMovement.return.rawValue)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard typing != nil, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        endChange(writes: false, takesKeys: true)
        return true
    }
    private func endChange(writes: Bool, takesKeys: Bool = false) {
        guard let now = typing else { return }
        typing = nil
        let typed = now.cell.label.stringValue
        if writes || takesKeys { window?.makeFirstResponder(table) }
        (now.cell.label.isEditable, now.cell.label.isSelectable) = (false, false)
        now.cell.forget()
        fill()
        if writes, typed != now.was { model?.change(now.hit, to: typed) }
    }

    // MARK: on screen

    /// The session reads only these, and nothing while nobody can see them.
    @objc private func tell() {
        guard let session = model?.session else { return }
        guard let window, !isHiddenOrHasHiddenAncestor, isSeen(window) else { return session.show(nil) }
        let seen = table.rows(in: table.visibleRect)
        session.show(seen.length > 0 ? seen.location..<seen.location + seen.length : nil)
    }

    override func viewWillMove(toWindow new: NSWindow?) {
        super.viewWillMove(toWindow: new)
        if let window { NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: window) }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { NotificationCenter.default.addObserver(self, selector: #selector(tell), name: NSWindow.didChangeOcclusionStateNotification, object: window) }
        tell()
    }
    override func viewDidHide() { super.viewDidHide(); tell() }
    override func viewDidUnhide() { super.viewDidUnhide(); tell() }
}

/// One text. A changed one has a dot in the colour of marks before it, and is bold.
final class ProcessLabHitCell: NSView {
    struct Text: Equatable { var text: String, isDim = false, isChanged = false, hint: String? = nil }
    static let name = NSUserInterfaceItemIdentifier("process-lab.hit"), mark = "\u{25CF} "
    let label = NSTextField(labelWithString: "")
    private var shown: Text?, generation: Int?

    init() {
        super.init(frame: .zero)
        identifier = Self.name
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)        // the row says it
        addSubview(label)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// #3434: its value alone, to be typed over.
    func type(_ value: String, _ look: ProcessTableLook) {
        forget()
        (label.font, label.textColor, label.stringValue, label.isEditable) = (look.digits, look.text, value, true)
    }
    func forget() { shown = nil }

    func show(_ new: Text, _ look: ProcessTableLook) {
        guard new != shown || generation != look.generation else { return }
        (shown, generation, needsLayout) = (new, look.generation, true)
        let font = new.isChanged ? NSFont.monospacedDigitSystemFont(ofSize: look.digits.pointSize, weight: .semibold) : look.digits
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString(string: new.isChanged ? Self.mark : "", attributes: [.font: font, .foregroundColor: look.mark, .paragraphStyle: style])
        text.append(NSAttributedString(string: new.text, attributes: [.font: font, .foregroundColor: new.isDim ? look.dim : look.text, .paragraphStyle: style]))
        label.attributedStringValue = text
        label.toolTip = new.isChanged ? new.text + "\nChanged since the search" : new.hint ?? new.text
    }

    override func layout() {
        super.layout()
        let high = label.intrinsicContentSize.height, gap = sz(6)
        label.frame = NSRect(x: gap, y: ((bounds.height - high) / 2).rounded(), width: max(bounds.width - 2 * gap, 0), height: high)
    }
}
