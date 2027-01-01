import AppKit
import SwiftUI

/// #3546: what the chosen script printed, one row for each line; only those on screen are made, and cleaned then.
final class ProcessLabScriptsOutputPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    static let voice = "Output of the script"
    let scroll = NSScrollView(), table = ProcessLabScriptsOutputTable()
    private weak var scripts: ProcessLabScripts?
    private weak var item: ProcessLabScriptsItem?
    private var lines: [String] = [], fault: String?, gone = 0, size = 0.0, isMoving = false
    private var colours = ProcessLabScriptsColours.dark
    /// How many rows were made, for the rows of the tests.
    private(set) var made = 0

    init(_ scripts: ProcessLabScripts) {
        self.scripts = scripts
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: .init("line"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        (table.allowsMultipleSelection, table.allowsEmptySelection, table.style, table.intercellSpacing) = (true, true, .plain, .zero)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        (table.dataSource, table.delegate, table.target, table.action) = (self, self, self, #selector(click))
        table.setAccessibilityLabel(Self.voice)
        table.onCopy = { [weak self] in if let self { self.scripts?.copyOutput(table.selectedRowIndexes) } }
        table.onReturn = { [weak self] in self?.pressed(self?.table.selectedRow ?? -1) }
        (scroll.documentView, scroll.hasVerticalScroller, scroll.drawsBackground) = (table, true, true)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        addSubview(scroll)
        scripts.onOutput = { [weak self] in self?.take() }
        look()
        take()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        isMoving = true
        scroll.frame = bounds
        scroll.tile()
        isMoving = false
        place()
    }

    func look() {
        guard let scripts else { return }
        let size = scripts.kept.size * Double(ThemeRuntime.scale), colours = ProcessLabScriptsColours.now
        guard size != self.size || colours.ground != self.colours.ground else { return }
        (self.size, self.colours) = (size, colours)
        (scroll.backgroundColor, table.backgroundColor) = (colours.ground, colours.ground)
        isMoving = true
        table.rowHeight = (size * 1.45).rounded(.up)
        table.reloadData()
        isMoving = false
        place()
    }

    /// The lines as they are now: those chosen and those on screen stay, unless it follows the end.
    private func take() {
        let new = scripts?.chosen, output = new?.runner.output, isOther = new !== item
        let left = isOther || (output?.gone ?? 0) < gone ? 0 : (output?.gone ?? 0) - gone
        let isCleared = !isOther && (output?.gone ?? 0) < gone
        let chosen = isOther || isCleared ? IndexSet() : IndexSet(table.selectedRowIndexes.compactMap { $0 >= left ? $0 - left : nil })
        item = new
        if !isOther, let item { item.outputTop = max(0, item.outputTop - left) }
        (lines, fault, gone) = (output.map { Array($0.lines) } ?? [], new?.faultLine, output?.gone ?? 0)
        isMoving = true
        table.reloadData()
        table.selectRowIndexes(chosen.filteredIndexSet { $0 < numberOfRows(in: table) }, byExtendingSelection: false)
        isMoving = false
        place()
    }

    private func place() {
        guard let item, numberOfRows(in: table) > 0 else { return }
        isMoving = true
        defer { isMoving = false }
        if item.outputFollows { return table.scrollRowToVisible(numberOfRows(in: table) - 1) }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(item.outputTop) * table.rowHeight))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// By the person: at the end it follows again.
    @objc private func moved() {
        guard !isMoving, let item else { return }
        let seen = scroll.contentView.bounds
        item.outputFollows = seen.maxY >= table.frame.maxY - table.rowHeight / 2
        item.outputTop = max(0, Int((seen.minY / max(1, table.rowHeight)).rounded()))
    }

    @objc private func click() { pressed(table.clickedRow) }
    func pressed(_ row: Int) { if fault != nil, row == lines.count { scripts?.goToFault() } }

    func numberOfRows(in tableView: NSTableView) -> Int { lines.count + (fault == nil ? 0 : 1) }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let isFault = row == lines.count
        guard let line = isFault ? fault : lines.indices.contains(row) ? lines[row] : nil else { return nil }
        made += 1
        let name = NSUserInterfaceItemIdentifier("line"), cell = table.makeView(withIdentifier: name, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
        let text = ProcessLabScripts.shown(line)
        cell.identifier = name
        cell.stringValue = text
        cell.font = .monospacedSystemFont(ofSize: size, weight: isFault ? .semibold : .regular)
        cell.lineBreakMode = .byTruncatingTail
        cell.textColor = colours.text
        (cell.drawsBackground, cell.backgroundColor) = (isFault, colours.mark)
        cell.toolTip = text.count > 60 ? text : nil
        cell.setAccessibilityLabel(isFault ? "Error. \(text)" : text)
        return cell
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = ProcessLabScriptsOutputRow()
        view.colours = colours
        return view
    }
}

/// A chosen line: a ground of its own and a mark at the left, so its text keeps its colour.
final class ProcessLabScriptsOutputRow: NSTableRowView {
    var colours = ProcessLabScriptsColours.dark

    override func drawSelection(in dirtyRect: NSRect) {
        colours.chosen.setFill()
        bounds.fill()
        colours.text.setFill()
        NSRect(x: 0, y: 0, width: sz(3), height: bounds.height).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

final class ProcessLabScriptsOutputTable: NSTableView {
    var onCopy: () -> Void = {}, onReturn: () -> Void = {}

    @objc func copy(_ sender: Any?) { onCopy() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, !event.isARepeat { onReturn() } else { super.keyDown(with: event) }
    }
}

struct ProcessLabScriptsOutputView: NSViewRepresentable {
    let scripts: ProcessLabScripts
    let generation: Int, size: Double

    func makeNSView(context: Context) -> ProcessLabScriptsOutputPane { ProcessLabScriptsOutputPane(scripts) }
    func updateNSView(_ pane: ProcessLabScriptsOutputPane, context: Context) { pane.look() }
}
