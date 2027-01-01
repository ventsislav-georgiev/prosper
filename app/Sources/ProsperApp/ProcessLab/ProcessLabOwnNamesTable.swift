import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3443: which own names the table shows and in which order. Filter and order are worked out beside the main thread; the last ones
/// asked for count.
@MainActor
final class ProcessLabOwnNamesList: ObservableObject {
    enum Column: String, CaseIterable, Sendable {
        case name = "Name", address = "Address", note = "Note", mark = "Mark", state = "State"
        var width: (least: CGFloat, usual: CGFloat) {
            switch self {
            case .name: (120, 200)
            case .address: (150, 280)
            case .note: (90, 200)
            case .mark: (104, 110)
            case .state: (104, 110)
            }
        }
        var hint: String {
            switch self {
            case .name: "How it can be typed in an address."
            case .address: "As it was typed, and where that is now."
            case .note: "What you wrote about it."
            case .mark: "A fixed place holds in each run of the program. This run only: the name goes when the program starts anew. Worked out: found again and again from its text."
            case .state: "Whether it can be used now, and why not."
            }
        }
        var canBeTyped: Bool { self == .name || self == .address || self == .note }
    }
    struct Sort: Equatable, Sendable { var column: Column, isDescending = false }
    static let mostCopied = 10_000

    let own: ProcessLabOwnNames
    @Published private(set) var shown: [OwnNameID] = []
    @Published var filter = "" { didSet { if filter != oldValue { arrange() } } }
    @Published private(set) var sort: Sort?
    @Published var selection: Set<OwnNameID> = [] { didSet { if selection != oldValue { problem = nil } } }
    /// Why the last act did not happen, or what became of a copy.
    @Published private(set) var problem: String?
    var clipboard = KeptTableClipboard.general
    /// The address is shown in another window.
    var onWent: () -> Void = {}
    var filterField: ProcessLabModel.Field?, focusTable: (() -> Void)?
    private let run: ProcessLabFiles.Run
    private var turn = 0

    init(_ own: ProcessLabOwnNames, run: @escaping ProcessLabFiles.Run = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) }) { (self.own, self.run) = (own, run) }

    // MARK: rows

    func click(_ column: Column) {
        switch sort {
        case let now? where now.column == column: sort = now.isDescending ? nil : Sort(column: column, isDescending: true)
        default: sort = Sort(column: column)
        }
        arrange()
    }

    func arrange() {
        turn += 1
        let mine = turn, names = own.names, words = filter.split(whereSeparator: \.isWhitespace).map(String.init), sort = sort, locale = own.locale
        run { [weak self] in
            let ids = Self.arranged(names, words, sort, locale)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }
                    self.shown = ids
                    let left = self.selection.filter { names[$0] != nil }
                    if left != self.selection { self.selection = left }
                }
            }
        }
    }

    nonisolated static func arranged(_ names: OwnNames, _ words: [String], _ sort: Sort?, _ locale: Locale) -> [OwnNameID] {
        var ids = names.ids
        if !words.isEmpty {
            ids = ids.filter { id in
                guard let name = names[id] else { return false }
                let texts = Column.allCases.map { text(name, names.state(of: id), $0) }
                return words.allSatisfy { word in texts.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil } }
            }
        }
        guard let sort else { return ids }
        if sort.column == .address {
            // By where they are now; those that are nowhere come last both ways.
            let keys = ids.map { (id: $0, at: names.state(of: $0)?.writable) }
            return keys.sorted { a, b in
                switch (a.at, b.at) {
                case let (x?, y?) where x != y: (x < y) != sort.isDescending
                case (_?, nil): true
                case (nil, _?): false
                default: a.id < b.id
                }
            }.map(\.id)
        }
        let keys = ids.map { id in (id: id, text: names[id].map { text($0, names.state(of: id), sort.column) } ?? "") }
        return keys.sorted { a, b in
            switch a.text.compare(b.text, options: [.caseInsensitive, .numeric], locale: locale) {
            case .orderedSame: a.id < b.id
            case let way: (way == .orderedAscending) != sort.isDescending
            }
        }.map(\.id)
    }

    // MARK: what a row says

    /// The address as it is typed.
    nonisolated static func typed(_ place: OwnNamePlace, whole: Bool = false) -> String {
        switch place {
        case .fixed(let library, _, let offset): whole ? PlaceText.whole(.library(library, offset)) : PlaceText.short(.library(library, offset))
        case .workedOut(let text, _, _): text
        case .thisRun(let address, _): PlaceText.hex(address)
        }
    }

    nonisolated static func word(_ state: OwnNameState?) -> String {
        switch state {
        case .here: "Here"
        case .noProgram, nil: "No program"
        case .notLoaded: "Not loaded"
        case .otherVersion: "Other version"
        case .otherRun: "Earlier run"
        case .loading: "Loading\u{2026}"
        case .nowhere: "Nowhere"
        }
    }

    nonisolated static func text(_ name: OwnName, _ state: OwnNameState?, _ column: Column) -> String {
        switch column {
        case .name: return ImageReadable.shown(name.name)
        case .address:
            let typed = ImageReadable.shown(typed(name.place))
            guard case .here(let address)? = state else { return typed }
            let now = PlaceText.hex(address)
            return typed == now ? typed : "\(typed) = \(now)"
        case .note: return OwnNamesWords.note(name.note).replacing("\n", with: " ")
        case .mark: return OwnNamesWords.mark(name.place.mark)
        case .state: return word(state)
        }
    }

    func content(_ id: OwnNameID, _ column: Column) -> KeptCellContent {
        guard let name = own.names[id] else { return KeptCellContent(text: "", hint: "") }
        let state = own.names.state(of: id), why = state.flatMap(own.words), clean = KeptTableWords.clean
        var hint = switch column {
        case .address: clean(ImageReadable.shown(Self.typed(name.place, whole: true))) + (state?.writable.map { "\nNow at \(PlaceText.hex($0))" } ?? "")
        case .note: String(OwnNamesWords.note(name.note).prefix(1_000))
        case .mark: column.hint
        default: clean(Self.text(name, state, column))
        }
        if let why { hint += "\n" + clean(why) }
        return KeptCellContent(text: clean(Self.text(name, state, column)), hint: hint, isDim: state?.writable == nil)
    }

    func spoken(_ id: OwnNameID) -> String {
        guard let name = own.names[id] else { return "" }
        let state = own.names.state(of: id)
        // #3504: a note that stands alone is told by its words.
        let first = name.name.isEmpty ? "Note: " + Self.text(name, state, .note) : Self.text(name, state, .name)
        return ([first] + [.address, .mark].map { Self.text(name, state, $0) }).map(KeptTableWords.clean).joined(separator: ", ") + ", " + (state.flatMap(own.words).map(KeptTableWords.clean) ?? "here")
            + (name.color.map { ", \($0.rawValue)" } ?? "")
    }

    func paint(_ id: OwnNameID) -> ProcessRowKind? { own.names[id]?.color?.paint }

    /// To be typed over.
    func typedText(_ id: OwnNameID, _ column: Column) -> String? {
        guard let name = own.names[id] else { return nil }
        return switch column {
        case .name: name.name
        case .address: Self.typed(name.place, whole: true)
        case .note: name.note
        case .mark, .state: nil
        }
    }

    // MARK: acts

    enum Help: Equatable { case useItHere, newAddress }
    /// Why the chosen names are greyed, and what can be done.
    var why: (text: String, help: Help?)? {
        let states = selection.sorted().compactMap { own.names.state(of: $0) }.filter { $0.writable == nil }
        if states.contains(where: { if case .otherVersion = $0 { true } else { false } }) {
            let first = states.first { if case .otherVersion = $0 { true } else { false } }
            return (first.flatMap(own.words) ?? "", .useItHere)
        }
        guard let first = states.first, let text = own.words(first) else { return nil }
        guard selection.count == 1 else { return (text, nil) }
        switch first {
        case .otherRun, .nowhere: return (text, .newAddress)
        default: return (text, nil)
        }
    }

    private func take(_ why: OwnNameRefusal?) { problem = why.map { OwnNamesWords.refusal($0, locale: own.locale) } }
    func say(_ text: String?) { problem = text }

    func change(_ id: OwnNameID, _ column: Column, to text: String) async {
        switch column {
        case .name: take(await own.rename(id, to: text))
        case .address: take(await own.setPlace(id, to: text))
        case .note: take(await own.setNote([id], text))
        case .mark, .state: break
        }
    }
    func color(_ color: KeptColor?) async { take(await own.setColor(selection, color)) }
    func confirm() async { take(await own.confirm(selection)) }
    func delete() async { take(await own.delete(selection)) }
    func deleteAll() async { take(await own.deleteAll()) }
    func go(_ id: OwnNameID) async {
        problem = await own.go(id)
        if problem == nil { onWent() }
    }

    func copy() {
        let all = shown.filter(selection.contains), some = all.prefix(Self.mostCopied)
        guard !some.isEmpty else { return }
        clipboard.write(some.compactMap { id in
            guard let name = own.names[id] else { return nil }
            let now = own.names.state(of: id)?.writable.map(PlaceText.hex) ?? ""
            return [ImageReadable.shown(name.name), ImageReadable.shown(Self.typed(name.place, whole: true)), now, Self.text(name, nil, .note)].joined(separator: "\t")
        }.joined(separator: "\n"))
        func number(_ number: Int) -> String { number.formatted(.number.locale(own.locale)) }
        problem = some.count < all.count ? "Copied \(number(some.count)) of \(number(all.count))." : nil
    }

    var undoTitle: String? { own.names.undoAct.map { "Undo " + OwnNamesWords.act($0, locale: own.locale) } }
    var redoTitle: String? { own.names.redoAct.map { "Redo " + OwnNamesWords.act($0, locale: own.locale) } }
    var count: String {
        func number(_ number: Int) -> String { number.formatted(.number.locale(own.locale)) }
        let all = own.names.count, names = all == 1 ? "1 name" : "\(number(all)) names"
        return filter.allSatisfy(\.isWhitespace) ? names : "\(number(shown.count)) of \(names)"
    }
    var instead: String? {
        if own.names.count == 0 { return "No address has a name of yours.\nChoose \u{201C}Name This Address\u{2026}\u{201D} in the menu of a result, or press New." }
        return shown.isEmpty && !filter.allSatisfy(\.isWhitespace) ? "No name fits this filter." : nil
    }
}

struct ProcessLabOwnNamesTableView: NSViewRepresentable {
    @ObservedObject var list: ProcessLabOwnNamesList
    /// So that a change of a name draws its row.
    @ObservedObject var own: ProcessLabOwnNames
    /// ThemeStore.generation
    let generation: Int

    func makeNSView(context: Context) -> ProcessLabOwnNamesPane { ProcessLabOwnNamesPane(list) }
    func updateNSView(_ view: ProcessLabOwnNamesPane, context: Context) {
        view.look(at: generation)
        view.show(list.shown)
    }
}

/// Rows are made for what is on screen: there can be 100,000 names.
final class ProcessLabOwnNamesPane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    typealias Column = ProcessLabOwnNamesList.Column
    let scroll = ProcessScrollView(), table = PlainListTable()
    /// Shows a sheet; a test takes it instead.
    var present: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.beginSheet($0) }
    private weak var list: ProcessLabOwnNamesList?
    private var look = ProcessTableLook(generation: -1)
    private var ids: [OwnNameID] = [], isArranging = false
    private var typing: (id: OwnNameID, column: Column, was: String, field: NSTextField)?

    override var isFlipped: Bool { true }

    init(_ list: ProcessLabOwnNamesList) {
        self.list = list
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
        for column in Column.allCases {
            let one = NSTableColumn(identifier: .init(column.rawValue))
            one.headerCell = ProcessHeaderCell(textCell: column.rawValue)
            one.headerToolTip = column.hint
            one.resizingMask = column == .note ? [.autoresizingMask, .userResizingMask] : .userResizingMask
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
        table.setAccessibilityLabel("Your names for addresses")
        (table.dataSource, table.delegate, table.target) = (self, self, self)
        table.doubleAction = #selector(doubleClicked)
        table.onCopy = { [weak self] in self?.list?.copy() }
        table.onDelete = { [weak self] in if let list = self?.list, !list.selection.isEmpty { Task { await list.delete() } } }
        table.onOpen = { [weak self] _ in
            guard let self, let id = self.list?.selection.first, self.list?.selection.count == 1 else { return false }
            begin(id, .name)
            return true
        }
        table.onMenu = { [weak self] row, _ in self?.menu(at: row) }
        list.focusTable = { [weak table] in table.map { _ = $0.window?.makeFirstResponder($0) } }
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
        markHeader()
    }
    private func markHeader() {
        for one in table.tableColumns {
            guard let column = Column(rawValue: one.identifier.rawValue) else { continue }
            let sort = list?.sort.flatMap { $0.column == column ? $0 : nil }
            one.headerCell.stringValue = column.rawValue + (sort.map { $0.isDescending ? " \u{2193}" : " \u{2191}" } ?? "")
            one.headerCell.setAccessibilityLabel("\(column.rawValue), " + (sort.map { $0.isDescending ? "sorted descending" : "sorted ascending" } ?? "not sorted"))
        }
        table.headerView?.needsDisplay = true
    }

    /// Selection and place stay. A text being typed stays too, as long as its row does.
    func show(_ new: [OwnNameID]) {
        markHeader()
        if new != ids {
            typing = nil
            let place = scroll.contentView.bounds.origin
            isArranging = true
            ids = new
            table.reloadData()
            select()
            isArranging = false
            let clip = scroll.contentView
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: place, size: clip.bounds.size)).origin)
            scroll.reflectScrolledClipView(clip)
        } else {
            select()
            fill()
        }
    }
    private func select() {
        guard let list else { return }
        let rows = list.selection.isEmpty ? IndexSet() : IndexSet(ids.indices.filter { list.selection.contains(ids[$0]) })
        guard rows != table.selectedRowIndexes else { return }
        isArranging = true
        table.selectRowIndexes(rows, byExtendingSelection: false)
        isArranging = false
        // A new name, or one named from another window.
        if rows.count == 1, let row = rows.first { table.scrollRowToVisible(row) }
    }

    private func fill() {
        table.enumerateAvailableRowViews { view, row in
            guard let list = self.list, self.ids.indices.contains(row) else { return }
            let id = self.ids[row], paint = list.paint(id)
            (view as? ProcessRowView)?.show(list.spoken(id), self.look, paint)
            for (n, column) in Column.allCases.enumerated() where n < view.numberOfColumns {
                if let cell = view.view(atColumn: n) as? KeptCell, cell.label !== self.typing?.field { _ = cell.show(list.content(id, column), self.look.paint(paint), self.look, choiceObstacle: nil) }
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { ids.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard let list, ids.indices.contains(row) else { return nil }
        let view = ProcessRowView()
        view.show(list.spoken(ids[row]), look, list.paint(ids[row]))
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let list, ids.indices.contains(row), let column = tableColumn.flatMap({ Column(rawValue: $0.identifier.rawValue) }) else { return nil }
        let cell = KeptCell()
        _ = cell.show(list.content(ids[row], column), look.paint(list.paint(ids[row])), look, choiceObstacle: nil)
        return cell
    }
    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        if let column = Column(rawValue: tableColumn.identifier.rawValue) { list?.click(column) }
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isArranging else { return }
        // Those that the filter hides are not chosen any more: an act is for what one sees.
        list?.selection = Set(table.selectedRowIndexes.compactMap { ids.indices.contains($0) ? ids[$0] : nil })
    }

    @objc private func doubleClicked() {
        guard let list, ids.indices.contains(table.clickedRow) else { return }
        let id = ids[table.clickedRow]
        Task { await list.go(id) }
    }

    // MARK: typing in a row

    func begin(_ id: OwnNameID, _ column: Column) {
        guard let list, let row = ids.firstIndex(of: id), let at = Column.allCases.firstIndex(of: column), let text = list.typedText(id, column) else { return }
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(at)
        guard let cell = table.view(atColumn: at, row: row, makeIfNecessary: true) as? KeptCell else { return }
        cell.label.stringValue = text
        cell.label.isEditable = true
        cell.label.delegate = self
        typing = (id, column, text, cell.label)
        window?.makeFirstResponder(cell.label)
    }

    /// Only Return keeps.
    func controlTextDidEndEditing(_ notification: Notification) {
        end(keeps: notification.userInfo?["NSTextMovement"] as? Int == NSTextMovement.return.rawValue)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard typing != nil, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        end(keeps: false, takesKeys: true)
        return true
    }
    private func end(keeps: Bool, takesKeys: Bool = false) {
        guard let now = typing, let list else { return }
        typing = nil
        let typed = now.field.stringValue
        if keeps || takesKeys { window?.makeFirstResponder(table) }
        (now.field.isEditable, now.field.isSelectable) = (false, false)
        // Made anew: the cell does not know that another text stood in it.
        if let row = ids.firstIndex(of: now.id) { table.reloadData(forRowIndexes: [row], columnIndexes: IndexSet(Column.allCases.indices)) }
        if keeps, typed != now.was { Task { await list.change(now.id, now.column, to: typed) } }
    }

    // MARK: menu

    /// A row that is not selected is selected first, as Finder does.
    func menu(at row: Int) -> NSMenu {
        if ids.indices.contains(row), !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu(), chosen = list?.selection ?? [], only = chosen.count == 1 ? chosen.first : nil
        menu.autoenablesItems = false
        func add(_ title: String, to menu: NSMenu, isOn: Bool = true, hint: String? = nil, _ run: @escaping (ProcessLabOwnNamesList) async -> Void) {
            let item = ProcessMenuItem(title: title) { [weak self] in if let list = self?.list { Task { await run(list) } } }
            (item.isEnabled, item.toolTip) = (isOn, hint)
            menu.addItem(item)
        }
        add("Go To", to: menu, isOn: only.map { list?.own.names.state(of: $0)?.writable != nil } ?? false, hint: only.flatMap { list?.own.names.state(of: $0) }.flatMap { list?.own.words($0) }) {
            if let only { await $0.go(only) }
        }
        if list?.why?.help == .useItHere { add("Use It Here", to: menu, hint: list?.why?.text) { await $0.confirm() } }
        menu.addItem(.separator())
        for column in Column.allCases where column.canBeTyped {
            add("Change \(column.rawValue)\u{2026}", to: menu, isOn: only != nil) { [weak self] _ in if let only { self?.begin(only, column) } }
        }
        let colors = NSMenu(), item = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        colors.autoenablesItems = false
        add("None", to: colors) { await $0.color(nil) }
        for color in KeptColor.allCases { add(color.rawValue.capitalized, to: colors) { await $0.color(color) } }
        (item.submenu, item.isEnabled) = (colors, !chosen.isEmpty)
        menu.addItem(item)
        menu.addItem(.separator())
        add("Copy", to: menu, isOn: !chosen.isEmpty) { $0.copy() }
        add("Delete", to: menu, isOn: !chosen.isEmpty) { await $0.delete() }
        return menu
    }
}
