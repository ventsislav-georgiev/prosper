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
        /// #3447: what fits at its place, its bit or how many values it has. Only where there is one.
        case more
        var title: String {
            switch self {
            case .address: "Address"
            case .now: "Value now"
            case .old: "Value at the search"
            case .more: "Fits as"
            }
        }
        var width: (least: CGFloat, usual: CGFloat) { self == .address ? (110, 170) : self == .more ? (84, 120) : (90, 130) }
        static func more(_ subject: ScanSubject) -> String? {
            switch subject {
            case .allNumbers: "Fits as"
            case .bits: "Bit"
            case .together: "Type"
            case .number, .text, .bytes: nil
            }
        }
    }
    static let most = 10_000_000
    private static let mostAsked = 1_000

    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var model: ProcessLabModel?
    private var look = ProcessTableLook(generation: -1)
    private var listed: (turn: Int, count: Int) = (-1, 0), hits: [Int: ProcessLabHit] = [:]
    /// #3434: the result whose value is typed over, and the value as it was.
    /// #3447: the results that show their values.
    private(set) var opened = ProcessLabOpened()
    /// #3602: the tab whose results stand here. What the person does here is for it, also in the moment before those of another one are drawn.
    private weak var drawn: ProcessLabTab?
    /// The table is given another list: what it says meanwhile is not what the person did.
    private var isFilling = false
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
            one.isHidden = column == .more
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
        table.onCopy = { [weak self] in self.map { $0.model?.copy($0.chosen, in: $0.drawn) } }
        table.onOpen = { [weak self] _ in
            guard let self, !table.selectedRowIndexes.isEmpty else { return false }
            model.keep(chosen, in: drawn)
            return true
        }
        table.onBranchKey = { [weak self] isOpen in self?.branch(isOpen) ?? false }
        table.action = #selector(clicked)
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
            let isOther = new.turn != listed.turn, tab = session.shown, each = session.subject == .together ? session.sought?.count ?? 0 : 0
            (drawn, isFilling) = (tab, true)
            defer { isFilling = false }
            opened = isOther && tab.opened.each == each ? tab.opened : ProcessLabOpened(each: each)
            tab.opened = opened
            showMore(session.count > 0 ? Column.more(session.subject) : nil)
            dropTyping()
            listed = new
            table.reloadData()
            if isOther { stand(tab) }
            // Not while SwiftUI draws: the session publishes.
            DispatchQueue.main.async { [weak self] in self?.tell() }
        } else { fill() }
    }

    /// The selection and the place as this tab had them last; of a new list none, and its first row.
    private func stand(_ tab: ProcessLabTab) {
        if tab.desk.chosen.isEmpty { table.deselectAll(nil) } else {
            table.selectRowIndexes(opened.hits.isEmpty ? tab.desk.chosen : IndexSet(tab.desk.chosen.map(opened.row)), byExtendingSelection: false)
        }
        // Below the header, which lies over the clip view.
        let clip = scroll.contentView, first = -clip.contentInsets.top
        var place = NSPoint(x: 0, y: first)
        if tab.top != (0, 0) {
            table.tile()        // as high as its rows, now
            let last = CGFloat(numberOfRows(in: table)) * table.rowHeight + clip.contentInsets.bottom - clip.bounds.height
            place = NSPoint(x: max(0, min(tab.top.x, table.frame.width - clip.bounds.width)), y: max(first, min(tab.top.row * table.rowHeight + first, last)))
        }
        clip.scroll(to: place)
        scroll.reflectScrolledClipView(clip)
    }

    private var chosen: IndexSet { opened.results(table.selectedRowIndexes) }

    private func showMore(_ title: String?) {
        guard let column = table.tableColumn(withIdentifier: .init(Column.more.rawValue)), column.isHidden != (title == nil) || title.map({ $0 != column.title }) == true else { return }
        if let title { column.title = title }
        column.isHidden = title == nil
        table.sizeToFit()
        table.headerView?.needsDisplay = true
    }

    /// Its values below it, or none.
    func open(_ hit: Int, _ isOpen: Bool) {
        let selected = chosen
        guard opened.set(hit, isOpen) else { return }
        drawn?.opened = opened
        dropTyping()
        table.reloadData()
        table.selectRowIndexes(IndexSet(selected.map(opened.row)), byExtendingSelection: false)
        DispatchQueue.main.async { [weak self] in self?.tell() }
    }

    /// The arrow keys, as in every tree.
    private func branch(_ isOpen: Bool) -> Bool {
        guard opened.each > 0, chosen.count == 1, let hit = chosen.first else { return false }
        open(hit, isOpen)
        return true
    }

    @objc private func clicked() {
        guard opened.each > 0, table.clickedColumn == 0, table.clickedRow >= 0, let event = NSApp.currentEvent, event.window === window else { return }
        let spot = opened.spot(table.clickedRow)
        guard spot.part == nil, table.convert(event.locationInWindow, from: nil).x < sz(22) else { return }
        open(spot.hit, !opened.hits.contains(spot.hit))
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
        let spot = opened.spot(row)
        guard let hit = hits[spot.hit], let model else { return .init(text: KeptTableWords.unknown, isDim: true) }
        let isOld = model.session.isOld
        if let index = spot.part { return value(hit, index, column, model) }
        switch column {
        case .more: return .init(text: hit.more.words, isDim: isOld)
        case .address:
            // #3443: an own name stands in its place.
            let name = model.own.shown(at: hit.at), arrow = opened.each > 0 ? (opened.hits.contains(spot.hit) ? Self.down : Self.right) : ""
            return .init(text: arrow + (name ?? model.address(hit)), isDim: isOld, hint: name.map { "\($0)\n\(model.address(hit))\n\(PlaceText.hex(hit.at))" })
        case .now where model.hand.addresses.contains(hit.at): return .init(text: hit.now + KeptTableWords.going, isDim: true)
        case .now: return .init(text: hit.now, isDim: isOld || !hit.canBeRead || hit.more.own?.whyNotNow != nil, isChanged: hit.hasChanged, hint: hit.more.own?.whyNotNow)
        case .old: return .init(text: hit.old, isDim: isOld || hit.more.own?.whyNotOld != nil, hint: hit.more.own?.whyNotOld)
        }
    }

    static let right = "\u{25B8} ", down = "\u{25BE} "

    private func value(_ hit: ProcessLabHit, _ index: Int, _ column: Column, _ model: ProcessLabModel) -> ProcessLabHitCell.Text {
        let isOld = model.session.isOld
        guard hit.more.parts.indices.contains(index) else { return .init(text: KeptTableWords.unknown, isDim: true) }
        let part = hit.more.parts[index]
        return switch column {
        case .address: .init(text: "      " + (model.own.shown(at: part.at) ?? model.address(part.at)), isDim: isOld)
        case .now: .init(text: part.now, isDim: isOld || !part.canBeRead, isChanged: part.hasChanged)
        case .old: .init(text: part.old, isDim: isOld)
        case .more: .init(text: part.kind.map(ScanWords.short) ?? "", isDim: isOld)
        }
    }

    func spoken(_ row: Int) -> String {
        let spot = opened.spot(row)
        guard let hit = hits[spot.hit], let model else { return "" }
        if let index = spot.part {
            guard hit.more.parts.indices.contains(index) else { return "" }
            let part = hit.more.parts[index]
            return "Value \(index + 1), \(model.own.shown(at: part.at) ?? model.address(part.at)), \(part.now)" + (part.hasChanged ? ", changed" : "") + ", at the search \(part.old)"
        }
        let own = hit.more.own, now = own?.whyNotNow.map(Self.inARow) ?? hit.now, old = own?.whyNotOld.map(Self.inARow) ?? hit.old
        return "\(model.own.shown(at: hit.at) ?? model.address(hit)), " + (hit.more.words.isEmpty ? "" : hit.more.words + ", ") + now + (hit.hasChanged ? ", changed" : "") + ", at the search \(old)"
    }
    /// A sentence amid others has no full stop.
    private static func inARow(_ sentence: String) -> String { sentence.hasSuffix(".") ? String(sentence.dropLast()) : sentence }

    func numberOfRows(in tableView: NSTableView) -> Int { listed.count + opened.more }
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
    func tableViewSelectionDidChange(_ notification: Notification) {
        if !isFilling, let drawn, listed.turn == drawn.listTurn { drawn.desk.chosen = chosen }
    }

    @objc private func doubleClicked() {
        guard table.clickedRow >= 0 else { return }
        if table.clickedColumn == Column.allCases.firstIndex(of: .now), model?.whyNotChange == nil { return beginChange([table.clickedRow]) }
        model?.keep(chosen, in: drawn)
    }

    // MARK: a value typed over (#3434)

    func menu(at row: Int) -> NSMenu? {
        guard row >= 0, let model else { return nil }
        if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let rows = chosen, tab = drawn, menu = NSMenu(), why = model.whyNotChange
        menu.autoenablesItems = false
        let change = ProcessMenuItem(title: "Change Value\u{2026}") { [weak self] in self?.beginChange(rows) }
        (change.isEnabled, change.toolTip) = (why == nil, why)
        let keep = ProcessMenuItem(title: "Keep") { [weak model] in model?.keep(rows, in: tab) }
        keep.isEnabled = model.whyNotKeep == nil
        let address = rows.count == 1 ? rows.first.flatMap { hits[$0]?.at } : nil
        // #3445
        let bytes = ProcessMenuItem(title: "Show Bytes") { [weak model] in if let address { model?.showBytes(address) } }
        bytes.isEnabled = model.session.state == .open && address != nil
        let structures = [(ProcessLabStructures.showTitle, false), (ProcessLabStructures.addTitle, true)].map { title, adds in        // #3453
            let item = ProcessMenuItem(title: title) { [weak model] in model?.structure(rows, adds: adds, in: tab) }
            item.isEnabled = model.session.state == .open && model.session.whyNotTake == nil
            return item
        }
        // #3481
        let code = ProcessMenuItem(title: ProcessLabCodeWindow.showTitle) { [weak model] in if let address { model?.showCode(address) } }
        code.isEnabled = bytes.isEnabled
        menu.items = [change, keep, bytes, code] + structures
        // All that fit at all of these places, as far as they are on screen.
        for type in ProcessLabModel.types(rows.prefix(Self.mostAsked).compactMap { hits[$0] }) where keep.isEnabled {
            menu.addItem(ProcessMenuItem(title: "Keep as \(ScanWords.name(type))") { [weak model] in model?.keep(rows, as: type, in: tab) })
        }
        if opened.each > 0, rows.count == 1, let hit = rows.first {
            let isOpen = opened.hits.contains(hit)
            menu.addItem(ProcessMenuItem(title: isOpen ? "Hide Values" : "Show Values") { [weak self] in self?.open(hit, !isOpen) })
        }
        menu.addItem(processLabWaysItem(address, isOn: model.session.state == .open) { [weak model] in model?.showWays($0) })     // #3497
        menu.addItem(processLabNameItem(address) { [weak self] in
            if let self, let window, let model = self.model { present(model.own.sheet(for: $0, ""), window) }
        })
        menu.addItem(processLabUsesItem(address, .users, model.uses) { [weak self] in if let self, let window { present($0, window) } })      // #3485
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
            return present(KeptValueWindow(count: rows.count, locale: model.session.locale) { [weak model, tab = drawn, list = listed.turn] in model?.change(rows, of: list, to: $0, in: tab) }, window)
        }
        guard let hit = hits[row], let column = Column.allCases.firstIndex(of: .now) else { return }
        table.scrollRowToVisible(row)
        guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? ProcessLabHitCell else { return }
        let value = hit.canBeRead && hit.more.own?.whyNotNow == nil ? hit.now : ""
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
    /// #3603: other rows come, as when another tab is shown. What was typed without Return goes, as by Escape; its cell takes no more keys: in the
    /// row that gets it next they would be lost.
    private func dropTyping() {
        guard let now = typing else { return }
        typing = nil
        if now.cell.label.currentEditor() != nil { window?.makeFirstResponder(table) }
        (now.cell.label.isEditable, now.cell.label.isSelectable) = (false, false)
        now.cell.forget()
    }
    private func endChange(writes: Bool, takesKeys: Bool = false) {
        guard let now = typing else { return }
        typing = nil
        let typed = now.cell.label.stringValue
        if writes || takesKeys { window?.makeFirstResponder(table) }
        (now.cell.label.isEditable, now.cell.label.isSelectable) = (false, false)
        now.cell.forget()
        fill()
        if writes, typed != now.was { model?.change(now.hit, to: typed, in: drawn) }
    }

    // MARK: on screen

    /// The session reads only these, and nothing while nobody can see them.
    @objc private func tell() {
        guard let session = model?.session else { return }
        guard let window, !isHiddenOrHasHiddenAncestor, isSeen(window) else { return session.show(nil) }
        // #3602: those of another tab, or of none yet; the one that comes tells by itself.
        guard !isFilling, let drawn, drawn === session.shown else { return }
        if listed.turn == drawn.listTurn {
            drawn.top = (scroll.contentView.bounds.minX, table.rowHeight > 0 ? (scroll.contentView.bounds.minY + scroll.contentView.contentInsets.top) / table.rowHeight : 0)
        }
        let seen = table.rows(in: table.visibleRect)
        session.show(seen.length > 0 ? opened.spot(seen.location).hit..<opened.spot(seen.location + seen.length - 1).hit + 1 : 0..<0)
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
    struct Text: Equatable { var text: String, isDim = false, isChanged = false, hint: String? = nil, cut = NSLineBreakMode.byTruncatingTail }
    static let name = NSUserInterfaceItemIdentifier("process-lab.hit"), mark = "\u{25CF} "
    let label = NSTextField(labelWithString: "")
    private var shown: Text?, generation: Int?

    init() {
        super.init(frame: .zero)
        identifier = Self.name
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)        // the row says it
        clipsToBounds = true                        // #3565: the accents of a text reach into no other row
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
        style.lineBreakMode = new.cut
        let text = NSMutableAttributedString(string: new.isChanged ? Self.mark : "", attributes: [.font: font, .foregroundColor: look.mark, .paragraphStyle: style])
        text.append(NSAttributedString(string: new.text, attributes: [.font: font, .foregroundColor: new.isDim ? look.dim : look.text, .paragraphStyle: style]))
        label.attributedStringValue = text
        label.toolTip = (new.hint ?? new.text) + (new.isChanged ? "\nChanged since the search" : "")
    }

    override func layout() {
        super.layout()
        let high = label.intrinsicContentSize.height, gap = sz(6)
        label.frame = NSRect(x: gap, y: ((bounds.height - high) / 2).rounded(), width: max(bounds.width - 2 * gap, 0), height: high)
    }
}
