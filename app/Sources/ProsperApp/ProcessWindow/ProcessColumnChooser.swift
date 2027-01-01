import AppKit
import SwiftUI

/// #3090: the columns' panels over the whole window, as the question for ending a program is.
struct ProcessColumnLayer: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var choice: ProcessColumnChoice

    var body: some View {
        switch choice.panel {
        case .chooser: ProcessColumnChooser(choice: choice)
        case .naming, .sets: ProcessSetLayer(editor: choice.editor)
        case .colours: ProcessColourLegend(choice: choice)
        case .toolbar: if let model = choice.model { ProcessToolbarEditorView(editor: choice.toolbar, frame: model.frame, close: { choice.close() }) }
        case .address: ProcessAddressCard(question: choice.address)
        case .helper: if let model = choice.model { ProcessHelperCard(helper: model.frame.helper, choice: choice) }
        case .memory: if let model = choice.model { ProcessMemoryPanel(desk: model.frame.memory, choice: choice) }
        case nil: EmptyView()
        }
    }
}

/// The buttons and fields behind an open panel are off. The table is not here: it keeps its look and refuses the keys itself.
struct ProcessBehindPanel: ViewModifier {
    @ObservedObject var choice: ProcessColumnChoice
    func body(content: Content) -> some View { content.disabled(choice.panel != nil) }
}

struct ProcessPanel<Content: View>: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    /// #3466: before the title, in its colour.
    var symbol: String?
    let title: String
    let size: CGSize
    let close: () -> Void
    /// Where Tab goes from the shade, which has the keys after a click beside the card.
    let first: () -> NSView?
    @ViewBuilder let content: Content

    var body: some View {
        ZStack {
            QuestionKeys(spoken: title, cancel: close, turn: { if let view = first() { view.window?.makeFirstResponder(view) } }, press: {})
            VStack(alignment: .leading, spacing: sz(10)) {
                HStack(spacing: sz(6)) {
                    if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                    Text(title).accessibilityAddTraits(.isHeader)
                }
                .font(Neon.font(14, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                content
            }
            .padding(sz(16))
            .frame(maxWidth: size.width, maxHeight: size.height > 0 ? size.height : nil)
            .background(RoundedRectangle(cornerRadius: sz(10)).fill(Neon.card))
            .overlay(RoundedRectangle(cornerRadius: sz(10)).stroke(Neon.stroke, lineWidth: 1))
            .padding(sz(12))
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
    }
}

extension View {
    func processField() -> some View {
        padding(.horizontal, sz(8)).padding(.vertical, sz(4))
            .background(RoundedRectangle(cornerRadius: sz(7)).fill(Neon.cardHi))
            .overlay(RoundedRectangle(cornerRadius: sz(7)).stroke(Neon.stroke, lineWidth: 1))
    }
}

/// "Choose Columns…": all columns by group on the left, the shown ones in their order on the right.
struct ProcessColumnChooser: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var choice: ProcessColumnChoice
    @State private var keys = ProcessChooserKeys()

    var body: some View {
        ProcessPanel(title: "Choose Columns", size: CGSize(width: sz(620), height: sz(480)), close: { choice.close() },
                     first: { [keys] in keys.field }) {
            HStack(alignment: .top, spacing: sz(12)) {
                VStack(spacing: sz(8)) {
                    ScaledTextField(placeholder: "Find a column", text: $choice.filter, fontSize: 12.5, plain: true, focusOnAppear: true,
                                    onCancel: { choice.close() }, onDown: { [keys] in keys.go(to: keys.all) },
                                    onTab: { [keys] in keys.turn(from: keys.field, back: $0) },
                                    onMake: { [keys] in
                                        $0.setAccessibilityLabel("Find a column")
                                        keys.add($0, at: 0)
                                        keys.field = $0
                                    })
                        .processField()
                    ProcessPickList(label: "All columns", rows: ProcessPickRow.all(choice.columns, filter: choice.filter, about: { choice.whyEmpty($0) }),
                                    generation: liveTheme.generation, onToggle: { ProcessColumn(rawValue: $0).map(choice.tick) }, onCancel: { choice.close() },
                                    onMake: { [keys] in
                                        keys.all = $0
                                        keys.add($0, at: 1)
                                    }, onTab: { [keys] in keys.turn(from: $0, back: $1) })
                }
                VStack(alignment: .leading, spacing: sz(8)) {
                    Text("Shown, in this order").font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                        .padding(.vertical, sz(4))
                    ProcessPickList(label: "Shown columns in their order", rows: ProcessPickRow.order(choice), picked: choice.picked?.rawValue,
                                    generation: liveTheme.generation, onPick: { choice.pick($0.flatMap(ProcessColumn.init)) },
                                    onMove: { if let column = ProcessColumn(rawValue: $0) { choice.move(column, to: $1) } },
                                    onStep: { choice.move(by: $0) }, onCancel: { choice.close() },
                                    onMake: { [keys] in keys.add($0, at: 2) }, onTab: { [keys] in keys.turn(from: $0, back: $1) })
                    HStack(spacing: sz(8)) {
                        ProcessPanelButton(keys: keys, place: 3, title: "Up", isOn: choice.step(-1) != nil,
                                           hint: "Move the column to the left (\u{2318}\u{2191})", cancel: { choice.close() }) { choice.move(by: -1) }
                        ProcessPanelButton(keys: keys, place: 4, title: "Down", isOn: choice.step(1) != nil,
                                           hint: "Move the column to the right (\u{2318}\u{2193})", cancel: { choice.close() }) { choice.move(by: 1) }
                    }
                }
            }
            if choice.columns.contains(.windowTitle), let why = choice.whyEmpty(.windowTitle) {       // #3369
                Text(verbatim: why).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: sz(8)) {
                ProcessPanelButton(keys: keys, place: 5, title: "Undo", isOn: choice.canUndo,
                                   hint: "Show the columns that were there when this was opened", cancel: { choice.close() }) { choice.undo() }
                ProcessPanelButton(keys: keys, place: 6, title: "Usual Columns", isOn: choice.columns != ProcessColumn.usual,
                                   cancel: { choice.close() }) { choice.model?.show(ProcessColumn.usual) }
                ProcessPanelButton(keys: keys, place: 7, title: "Reset Widths", isOn: choice.canResetWidths,
                                   hint: "Give every column its usual width", cancel: { choice.close() }) { choice.model?.resetWidths() }
                Spacer(minLength: 0)
                ProcessPanelButton(keys: keys, place: 8, title: "Sets\u{2026}", isOn: !choice.sets.isEmpty,
                                   hint: "Rename the sets of columns and change their order", cancel: { choice.close() }) { choice.editSets() }
                ProcessPanelButton(keys: keys, place: 9, title: "Done", cancel: { choice.close() }) { choice.close() }
            }
        }
    }
}

/// The down arrow goes from the filter to the list of all columns. #3151: and Tab goes through the stops of the panel in their
/// order and round. AppKit does not know the buttons of SwiftUI, and passes over its own unless the person has switched
/// Keyboard navigation on.
@MainActor
final class ProcessChooserKeys {
    private final class Stop {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }
    private var stops: [Int: Stop] = [:]
    func add(_ view: NSView, at place: Int) { stops[place] = Stop(view) }

    func stop(at place: Int) -> NSView? { stops[place]?.view }

    /// false: the view is no stop, or there is no other one.
    func turn(from view: NSView?, back: Bool) -> Bool {
        let places = stops.keys.sorted()
        guard let view, let window = view.window, let here = places.firstIndex(where: { stops[$0]?.view === view }) else { return false }
        for step in 1..<max(places.count, 1) {
            let place = places[(here + (back ? places.count - step : step)) % places.count]
            guard let next = stops[place]?.view, next.window === window, next.acceptsFirstResponder else { continue }
            return window.makeFirstResponder(next)
        }
        return false
    }

    weak var all: NSView?
    /// #3091: the first field of the panel.
    weak var field: NSView?

    func go(to view: NSView?) { view.map { _ = $0.window?.makeFirstResponder($0) } }
}

// MARK: - The two lists

struct ProcessPickRow: Equatable {
    /// nil: a heading. #3170: of a column its name.
    var id: String?
    var text: String
    /// nil: no tick.
    var isShown: Bool?
    /// It has no choice and stays the first one.
    var isFixed = false
    var spoken: String
    /// #3369: more for the tooltip.
    var hint: String?

    /// By group; the filter looks at the full name, the header's title and the group. A group without a hit has no heading.
    @MainActor static func all(_ shown: [ProcessColumn], filter: String, about: (ProcessColumn) -> String? = { _ in nil }) -> [ProcessPickRow] {
        let wanted = ProcessFormat.folded(filter.trimmingCharacters(in: .whitespaces))
        let rows = ProcessColumnGroup.allCases.flatMap { group -> [ProcessPickRow] in
            let fitting = group.columns.filter { column in
                wanted.isEmpty || [column.spec.name, column.spec.title, group.rawValue].contains { ProcessFormat.folded($0).contains(wanted) }
            }
            guard !fitting.isEmpty else { return [] }
            return [ProcessPickRow(text: group.rawValue, spoken: group.rawValue)] + fitting.map {
                let isShown = shown.contains($0), why = about($0) ?? ($0 == .arguments ? ProcessArgumentWords.secret : nil)      // #3233
                return ProcessPickRow(id: $0.rawValue, text: $0.spec.name, isShown: isShown, isFixed: $0 == .name,
                                      spoken: "\($0.spec.name), \(isShown ? "shown" : "hidden")" + (why.map { ". \($0)" } ?? ""), hint: why)
            }
        }
        return rows.isEmpty ? [ProcessPickRow(text: "No column fits", spoken: "No column fits")] : rows
    }

    @MainActor static func order(_ choice: ProcessColumnChoice) -> [ProcessPickRow] {
        choice.columns.map { ProcessPickRow(id: $0.rawValue, text: $0.spec.name, isFixed: $0 == .name, spoken: choice.spoken($0)) }
    }
}

struct ProcessPickList: NSViewRepresentable {
    let label: String
    let rows: [ProcessPickRow]
    var picked: String?
    let generation: Int
    /// #3170: it takes the keys when the panel opens.
    var focusOnAppear = false
    var onPick: ((_ id: String?) -> Void)?
    var onToggle: ((_ id: String) -> Void)?
    /// With it rows can be dragged; the place is the one after the move.
    var onMove: ((_ id: String, _ place: Int) -> Void)?
    var onStep: ((Int) -> Void)?
    var onCancel: () -> Void = {}
    var onMake: (NSView) -> Void = { _ in }
    var onTab: ((_ from: NSView, _ back: Bool) -> Bool)?
    /// #3238: the row whose text is being changed; Return or a double click asks for it, and nil ends it. `onRename` false: refused.
    var edited: String?
    var onEdit: ((_ id: String?) -> Void)?
    var onRename: ((_ id: String, _ text: String) -> Bool)?

    func makeCoordinator() -> ProcessPickController { ProcessPickController(self) }
    func makeNSView(context: Context) -> NSScrollView {
        onMake(context.coordinator.table)
        return context.coordinator.scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.show(self) }
}

@MainActor
final class ProcessPickController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    static let dragged = NSPasteboard.PasteboardType("com.prosper.processinspector.column")
    let scroll = ProcessScrollView()
    let table = ProcessPickTable()
    private var list: ProcessPickList
    private var rows: [ProcessPickRow] = []
    private var look = ProcessTableLook(generation: -1)
    private var isShowing = false

    init(_ list: ProcessPickList) {
        self.list = list
        super.init()
        let column = NSTableColumn(identifier: .init("column"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.usesAutomaticRowHeights = false
        table.allowsMultipleSelection = false
        table.setAccessibilityLabel(list.label)
        table.takesKeys = list.focusOnAppear
        table.dataSource = self
        table.delegate = self
        if list.onMove != nil {
            table.registerForDraggedTypes([Self.dragged])
            table.setDraggingSourceOperationMask(.move, forLocal: true)
            table.setDraggingSourceOperationMask([], forLocal: false)
        }
        table.onTab = { [weak self] back in self.flatMap { $0.list.onTab?($0.table, back) } ?? false }
        table.onKey = { [weak self] in self?.key($0) ?? false }
        table.onStep = list.onStep == nil ? nil : { [weak self] in if self?.field == nil { self?.list.onStep?($0) } }
        if list.onEdit != nil {
            table.target = self
            table.doubleAction = #selector(editClicked)
        }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        show(list)
    }

    /// Rows that only have another tick are changed in place: the one under VoiceOver's cursor stays.
    func show(_ new: ProcessPickList) {
        let old = rows, restyled = look.generation != new.generation
        (list, rows) = (new, new.rows)
        isShowing = true
        defer { isShowing = false }
        if restyled {
            look = ProcessTableLook(generation: new.generation)
            table.rowHeight = look.rowHeight
            table.backgroundColor = look.background
            scroll.backgroundColor = look.background
        }
        let typed = field?.stringValue, wasEdited = editedID
        let chosen = new.onPick == nil ? id(at: table.selectedRow, in: old) : new.picked
        if restyled || old.map(\.text) != rows.map(\.text) {
            endEditing()
            table.reloadData()
        } else {
            for (n, row) in rows.enumerated() where old[n] != row {
                (table.view(atColumn: 0, row: n, makeIfNecessary: false) as? ProcessPickCell)?.show(row, look)
                (table.rowView(atRow: n, makeIfNecessary: false) as? ProcessRowView)?.show(row.spoken, look)
            }
        }
        let place = chosen.flatMap { chosen in rows.firstIndex { $0.id == chosen } }
        if table.selectedRow != place ?? -1 {
            table.selectRowIndexes(place.map { [$0] } ?? [], byExtendingSelection: false)
            if let place { table.scrollRowToVisible(place) }
        }
        guard new.edited != editedID else { return }
        endEditing()
        if let id = new.edited { edit(id, typed: id == wasEdited ? typed : nil) }
    }

    // MARK: a name changed in its row (#3238)

    private var field: NSTextField?, editedID: String?

    private func edit(_ id: String, typed: String?) {
        guard let row = rows.firstIndex(where: { $0.id == id }) else { return }
        table.scrollRowToVisible(row)
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ProcessPickCell else { return }
        (field, editedID) = (cell.label, id)
        cell.isEdited = true
        cell.label.delegate = self
        if let typed { cell.label.stringValue = typed }
        table.window?.makeFirstResponder(cell.label)
    }
    /// The row has its own text again, and the list the keys if the field had them.
    private func endEditing() {
        guard let field else { return }
        let hadKeys = (field.window?.firstResponder as? NSTextView)?.delegate === field
        (self.field, editedID) = (nil, nil)
        field.delegate = nil
        if hadKeys { table.window?.makeFirstResponder(table) }
        (field.superview as? ProcessPickCell)?.isEdited = false
    }
    @objc private func editClicked() { if let id = id(at: table.clickedRow, in: rows) { list.onEdit?(id) } }

    /// Return keeps the name, and stays in the field when it is refused; Escape leaves it as it was.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard let id = editedID, control === field else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): if list.onRename?(id, textView.string) == false { return true }
        case #selector(NSResponder.cancelOperation(_:)): break
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)): _ = list.onRename?(id, textView.string)
        default: return false
        }
        endEditing()
        list.onEdit?(nil)
        return true
    }
    /// The keys went elsewhere: a good name is kept, and another one is not.
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field, let id = editedID, notification.object as? NSTextField === field else { return }
        let text = field.stringValue
        endEditing()
        _ = list.onRename?(id, text)
        list.onEdit?(nil)
    }

    private func id(at place: Int, in rows: [ProcessPickRow]) -> String? {
        rows.indices.contains(place) ? rows[place].id : nil
    }

    /// Up and Down pass over the headings. false: the key is the system's.
    private func key(_ code: UInt16) -> Bool {
        switch code {
        case 53: list.onCancel()
        case 49:
            guard let id = id(at: table.selectedRow, in: rows) else { return false }
            list.onToggle?(id)
        case 36, 76:
            guard let onEdit = list.onEdit, let id = id(at: table.selectedRow, in: rows) else { return false }
            onEdit(id)
        case 125, 126:
            let now = table.selectedRow
            let next = code == 125 ? rows.indices.first { $0 > now && rows[$0].id != nil }
                : rows.indices.last { $0 < now && rows[$0].id != nil }
            guard let next else { return true }
            table.selectRowIndexes([next], byExtendingSelection: false)
            table.scrollRowToVisible(next)
        default: return false
        }
        return true
    }

    // MARK: NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell = ProcessPickCell { [weak self] in self?.list.onToggle?($0) }
        cell.show(rows[row], look)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        guard rows.indices.contains(row) else { return nil }
        let view = ProcessRowView()
        view.show(rows[row].spoken, look)
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { id(at: row, in: rows) != nil }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !isShowing { list.onPick?(id(at: table.selectedRow, in: rows)) }
    }

    // MARK: dragging

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard list.onMove != nil, let id = id(at: row, in: rows), !rows[row].isFixed else { return nil }
        let item = NSPasteboardItem()
        item.setString(id, forType: Self.dragged)
        return item
    }

    /// Between two rows, below one that stays the first.
    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        info.draggingSource as? NSTableView === table && operation == .above && row > (rows.first?.isFixed == true ? 0 : -1) ? .move : []
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard let id = info.draggingPasteboard.string(forType: Self.dragged),
              let from = rows.firstIndex(where: { $0.id == id }) else { return false }
        list.onMove?(id, row > from ? row - 1 : row)
        return true
    }
}

final class ProcessPickTable: NSTableView {
    var takesKeys = false
    /// After the shade has taken the keys.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard takesKeys, window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            if let self { window?.makeFirstResponder(self) }
        }
    }

    var onKey: ((_ code: UInt16) -> Bool)?
    var onTab: ((_ back: Bool) -> Bool)?
    /// Command-Up and Command-Down from anywhere in the panel.
    var onStep: ((Int) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.keyCode == 126 || event.keyCode == 125, let onStep,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
            onStep(event.keyCode == 126 ? -1 : 1)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 48, held.isEmpty || held == .shift {
            if onTab?(held == .shift) != true { super.keyDown(with: event) }
            return
        }
        if held.isEmpty, onKey?(event.keyCode) == true { return }
        super.keyDown(with: event)
    }
}

final class ProcessPickCell: NSView {
    let tick = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let label = NSTextField(labelWithString: "")
    private let onToggle: (String) -> Void
    private var row: ProcessPickRow?
    private var gap: CGFloat = 0

    init(onToggle: @escaping (String) -> Void) {
        self.onToggle = onToggle
        super.init(frame: .zero)
        tick.target = self
        tick.action = #selector(press)
        tick.refusesFirstResponder = true           // Space in the list ticks the row
        tick.lineBreakMode = .byTruncatingTail
        label.lineBreakMode = .byTruncatingTail
        addSubview(tick)
        addSubview(label)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// #3238
    var isEdited = false {
        didSet {
            guard isEdited != oldValue else { return }
            (label.isEditable, label.isSelectable, label.drawsBackground) = (isEdited, isEdited, isEdited)
            label.backgroundColor = NSColor(Neon.cardHi)
            label.lineBreakMode = isEdited ? .byClipping : .byTruncatingTail
            label.cell?.isScrollable = isEdited
            label.setAccessibilityLabel(isEdited ? "Name of the set" : nil)
            if !isEdited { label.stringValue = row?.text ?? "" }
        }
    }

    func show(_ new: ProcessPickRow, _ look: ProcessTableLook) {
        row = new
        guard !isEdited else { return }
        gap = look.gap
        tick.isHidden = new.isShown == nil
        label.isHidden = new.isShown != nil
        tick.state = new.isShown == true ? .on : .off
        tick.isEnabled = !new.isFixed
        tick.attributedTitle = NSAttributedString(string: new.text, attributes: [.font: look.font, .foregroundColor: look.text])
        label.stringValue = new.text
        label.font = new.id == nil ? .systemFont(ofSize: look.font.pointSize, weight: .semibold) : look.font
        label.textColor = look.text
        toolTip = new.hint.map { "\(new.text)\n\($0)" } ?? new.text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        for view in [tick, label] as [NSView] {
            let height = view.intrinsicContentSize.height
            view.frame = NSRect(x: gap, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - 2 * gap, 0), height: height)
        }
    }

    /// The tick is the model's: refused, it stands as it was.
    @objc private func press() {
        tick.state = row?.isShown == true ? .on : .off
        if let id = row?.id { onToggle(id) }
    }
}
