import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3472: the line under the bar: the button of the search, and what it is doing.
struct ProcessLabWaysBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabStructures

    var body: some View {
        let why = model.whyNoWays, whyNoBelow = model.whyNoBelow
        HStack(spacing: sz(8)) {
            if case .running(let words) = model.ways {
                Text(words).font(Neon.font(12)).monospacedDigit().foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.tail)
                ProcessButton(title: "Cancel") { [weak model] in model?.endWays() }.help("Ends the search and keeps nothing of it")
            }
            Spacer(minLength: 0)
            ProcessButton(title: ProcessLabStructures.belowTitle, isOn: whyNoBelow == nil) { [weak model] in model?.askBelow() }
                .help(whyNoBelow ?? "Follows the pointers from one address, and lists where a text, a number or an address lies")
            ProcessButton(title: ProcessLabStructures.waysTitle, isOn: why == nil) { [weak model] in model?.ask(.ways) }
                .help(why ?? "Follows the pointers in each address, and lists what is alike within each group and not the same between the groups")
        }
        .padding(.horizontal, sz(10)).padding(.bottom, sz(6)).background(Neon.card)
    }
}

/// #3540: what the list shows, of either search.
enum ProcessLabWaysFound: Equatable {
    case ways([StructureWay], words: String), below([StructureBelowFind], words: String)

    /// Nil: there is no list.
    @MainActor init?(_ model: ProcessLabStructures) {
        if let search = model.foundWays { self = .ways(search.found, words: StructureWayWords.result(search, locale: model.locale)) }
        else if let search = model.foundBelow { self = .below(search.found, words: StructureBelowWords.result(search, locale: model.locale)) } else { return nil }
    }
    var count: Int { switch self { case .ways(let found, _): found.count; case .below(let found, _): found.count } }
    var words: String { switch self { case .ways(_, let words), .below(_, let words): words } }
}
extension ProcessLabWaysFound: SizesOnly { var sizes: String { "\(count) found" } }

/// #3472: the list of what was found, below the tree.
struct ProcessLabWaysList: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabStructures
    let search: ProcessLabWaysFound

    var body: some View {
        let words = search.words, title = model.foundTitle
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                Text(verbatim: title).font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(2).truncationMode(.middle).frame(maxWidth: sz(200), alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true).help(Text(verbatim: title)).accessibilityAddTraits(.isHeader)
                Text(words).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(2).truncationMode(.tail).help(words)
                Spacer(minLength: 0)
                ProcessButton(title: "Keep", isOn: model.chosenWay != nil) { [weak model] in if let model, let way = model.chosenWay { model.keepWay(way) } }
                    .help(model.chosenWay == nil ? "Choose a way first" : model.foundBelow == nil ? "Puts this way into the kept list, one row for each address that follows the pointers" : "Puts this place into the kept list, as a row that follows the pointers")
                ProcessButton(title: "Close") { [weak model] in model?.endWays() }.help("Closes this list. The structure stays")
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(4)).background(Neon.card)
            if search.count > 0 {
                ProcessLabWaysTable(model: model, search: search, generation: liveTheme.generation)
                    .frame(minHeight: sz(60), maxHeight: sz(24) + sz(18) * CGFloat(min(max(search.count, 3), 8)) + sz(16))     // the tree has at least as much
            }
        }
    }
}

struct ProcessLabWaysTable: NSViewRepresentable {
    let model: ProcessLabStructures, search: ProcessLabWaysFound
    /// ThemeStore.generation
    let generation: Int

    func makeNSView(context: Context) -> ProcessLabWaysPane { ProcessLabWaysPane(model) }
    func updateNSView(_ view: ProcessLabWaysPane, context: Context) { view.show(search, generation) }
}

final class ProcessLabWaysPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    static let wayWidth: CGFloat = 230, typeWidth: CGFloat = 170, valueWidth: CGFloat = 150
    let scroll = ProcessScrollView(), table = PlainListTable()
    private weak var model: ProcessLabStructures?
    private var look = ProcessTableLook(generation: -1), found: ProcessLabWaysFound?, names: [String] = []

    override var isFlipped: Bool { true }

    init(_ model: ProcessLabStructures) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 700, height: 120))
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsMultipleSelection = false
        table.allowsColumnReordering = false
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.cornerView = nil
        (table.dataSource, table.delegate, table.target, table.action) = (self, self, self, #selector(clicked))
        table.onOpen = { [weak self] _ in self?.open() ?? false }
        table.onCopy = { [weak self] in if let self, table.selectedRow >= 0 { self.model?.copyWay(table.selectedRow) } }
        table.onMenu = { [weak self] row, _ in self?.menu(row) }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        addSubview(scroll)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scroll.frame = bounds
    }

    func show(_ search: ProcessLabWaysFound, _ generation: Int) {
        guard let model else { return }
        let isBelow = if case .below = search { true } else { false }
        let isNew = search != found, isOther = generation != look.generation, names = ["Way", "Type"] + (isBelow ? ["Value", "Address"] : model.groups.map { model.groupName($0.id) })
        guard isNew || isOther || names != self.names else { return }
        if isOther { look = ProcessTableLook(generation: generation) }
        if names.count != self.names.count {
            for column in table.tableColumns { table.removeTableColumn(column) }
            for number in names.indices {
                let column = NSTableColumn(identifier: .init("way \(number)"))
                column.headerCell = ProcessHeaderCell(textCell: "")
                (column.minWidth, column.width) = (sz(60), sz(number == 0 ? Self.wayWidth : number == 1 ? Self.typeWidth : Self.valueWidth))
                table.addTableColumn(column)
            }
        }
        for (column, name) in zip(table.tableColumns, names) { (column.headerCell.stringValue, column.headerToolTip) = (name, name) }
        (found, self.names) = (search, names)
        table.setAccessibilityLabel(isBelow ? "Places below the object" : "Ways that tell the groups apart")
        table.rowHeight = look.rowHeight
        (table.backgroundColor, scroll.backgroundColor) = (look.background, look.background)
        table.headerView?.frame.size.height = look.headerHeight
        scroll.tile()
        table.headerView?.needsDisplay = true
        let chosen = table.selectedRowIndexes
        table.reloadData()
        if !isNew { table.selectRowIndexes(chosen, byExtendingSelection: false) }
    }

    func content(_ row: Int, _ column: Int) -> ProcessLabStructureCell.Content {
        guard let model, row >= 0 else { return .init() }
        if case .below(let all, _) = found, all.indices.contains(row) {
            let texts = [StructureWords.path(all[row].path)] + model.belowTexts(all[row])
            return texts.indices.contains(column) ? .init(text: texts[column]) : .init()
        }
        guard case .ways(let all, _) = found, all.indices.contains(row) else { return .init() }
        let way = all[row]
        switch column {
        case 0: return .init(text: StructureWords.path(way.path))
        case 1: return .init(text: StructureWords.type(.value(way.type), locale: model.locale), hint: StructureWords.reason(way.reason))
        default:
            let texts = model.wayTexts(way)
            return texts.indices.contains(column - 2) ? .init(text: texts[column - 2], hint: "In the first address of the group") : .init()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { found?.count ?? 0 }
    private func spoken(_ row: Int) -> String {
        switch found {
        case .ways(let all, _) where all.indices.contains(row): model?.spokenWay(all[row]) ?? ""
        case .below(let all, _) where all.indices.contains(row): model?.spokenBelow(all[row]) ?? ""
        default: ""
        }
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = ProcessRowView()
        view.show(spoken(row), look)
        return view
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn.flatMap({ table.tableColumns.firstIndex(of: $0) }) else { return nil }
        let cell = table.makeView(withIdentifier: ProcessLabStructureCell.name, owner: nil) as? ProcessLabStructureCell ?? ProcessLabStructureCell()
        cell.show(content(row, column), look)
        return cell
    }

    /// With the arrow keys too: Keep is about this row. Return or a click opens it.
    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        // Not while SwiftUI draws: the model publishes.
        DispatchQueue.main.async { [weak self] in
            guard let self, let model, table.selectedRow == row, (0..<(found?.count ?? 0)).contains(row), model.chosenWay != row else { return }
            model.chosenWay = row
        }
    }
    @discardableResult
    private func open() -> Bool {
        guard let model, table.selectedRow >= 0 else { return false }
        model.showWay(table.selectedRow)
        return true
    }
    @objc private func clicked() { if table.clickedRow >= 0 { open() } }

    func menu(_ row: Int) -> NSMenu? {
        guard (0..<(found?.count ?? 0)).contains(row) else { return nil }
        table.selectRowIndexes([row], byExtendingSelection: false)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.items = [ProcessMenuItem(title: "Show in Structure") { [weak self] in self?.model?.showWay(row) }, ProcessMenuItem(title: "Keep") { [weak self] in self?.model?.keepWay(row) },
                      ProcessMenuItem(title: "Copy") { [weak self] in self?.model?.copyWay(row) }]
        return menu
    }
}
