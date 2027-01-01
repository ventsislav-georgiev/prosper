import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3573: makes, changes and deletes the value types of one's own. On the left all of them, on the right the chosen one.
struct ProcessLabTypesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var form: ProcessLabTypesForm
    /// Within the smallest window of Process Lab, its title bar too.
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 700 * scale, height: 460 * scale) }
    /// Sentences about numbers that do not come back; the others are counted.
    private static let mostDoubts = 4

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            HStack(alignment: .top, spacing: sz(12)) {
                ProcessLabTypesTable(form: form, rows: form.drafts.map { .init($0) }, chosen: form.chosen, generation: liveTheme.generation)
                    .frame(width: sz(190)).clipShape(RoundedRectangle(cornerRadius: sz(4))).overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
                if let draft = form.draft { fields(draft, form.look(draft)) } else {
                    text(ProcessLabTypesWords.none).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            if let words = form.farewell { text(words) }
            if form.kept.isTooLong { ProcessLabWrong(text: ProcessLabTypesWords.tooLong) }
            if form.kept.leftCount > 0 {
                text(ProcessLabTypesWords.left(form.kept.leftCount, locale: form.locale))
                    .help(form.kept.types.left.prefix(12).map { OwnTypeWords.left($0, locale: form.locale) }.joined(separator: "\n"))
            }
            if let refusal = form.refusal { ProcessLabWrong(text: refusal) }
            HStack(spacing: sz(8)) {
                ProcessButton(title: "Add", isOn: form.mayAdd) { [weak form] in form?.add() }.help(form.mayAdd ? "Makes a new type" : OwnTypeWords.fault(.tooMany(limit: OwnTypes.limit), locale: form.locale))
                ProcessButton(title: "Delete", isOn: form.draft != nil) { [weak form] in form?.delete() }.help("Takes this type away; rows that use it keep it")
                Spacer()
                ProcessButton(title: "Cancel") { [weak form] in form?.onClose() }.help("Changes nothing (Escape)")
                ProcessButton(title: "Save") { [weak form] in form?.save() }.help("Saves all types; rows that use a changed one follow it (Return)")
            }
        }
        .padding(sz(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    private func fields(_ draft: ProcessLabTypesForm.Draft, _ look: ProcessLabTypesForm.Look) -> some View {
        let faults = form.faults(draft, look)
        return VStack(alignment: .leading, spacing: sz(7)) {
            ProcessLabLabelled("Name") { field("Name", draft.name, .name) { [weak form] in form?.set(\.name, $0) } }
            fault("Name", faults[.name])
            ProcessLabLabelled("In Memory") {
                Picker("", selection: Binding(get: { draft.type }, set: { [weak form] in form?.set(\.type, $0) })) {
                    ForEach(ValueType.allCases, id: \.self) { Text(KeptWords.kind($0)).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading).accessibilityLabel("Kind of the number in memory")
                Toggle(isOn: Binding(get: { draft.isTurned }, set: { [weak form] in form?.set(\.isTurned, $0) })) {
                    Text("Bytes Turned").font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                }
                .toggleStyle(.checkbox).help("The bytes lie in memory the other way round than this Mac keeps them")
            }
            ProcessLabLabelled("Shown") { field("Formula for the shown number", draft.formula, .formula, prompt: "for example value / 8") { [weak form] in form?.set(\.formula, $0) } }
            fault("Formula", faults[.formula])
            if let type = look.type, type.isBackWorkedOut {
                ProcessLabLabelled("Way Back") {
                    Text(verbatim: "\(type.back ?? "") (worked out from the formula)").font(Neon.font(12)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, minHeight: sz(21), alignment: .leading).help(type.back ?? "")
                        .accessibilityLabel("Way back, worked out from the formula: \(type.back ?? "")")
                }
            } else {
                ProcessLabLabelled("Way Back") { field("Formula back to the number in memory", draft.back, .back, prompt: "none, for example value * 8") { [weak form] in form?.set(\.back, $0) } }
                fault("Way back", faults[.back])
                if let type = look.type, !type.canBeWritten { beside(text(OwnTypeWords.noWayBack)) }
            }
            if let type = look.type { check(type) }
            others(draft)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: the check

    @ViewBuilder private func check(_ type: OwnType) -> some View {
        Rectangle().fill(Neon.stroke).frame(height: 1).padding(.vertical, sz(2))
        let check = form.check(type)
        ProcessLabLabelled("Try") {
            ProcessLabField(prompt: "", voice: "A number in memory to try", text: form.number, set: { [weak form] in form?.number = $0 }, enter: { [weak form] in form?.save() },
                            escape: { [weak form] in form?.onClose() }).frame(width: sz(130))
            if case .success(let check) = check {
                Text(verbatim: Self.words(check)).font(Neon.font(12)).monospacedDigit().foregroundStyle(Neon.textPrimary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else { Spacer(minLength: 0) }
        }
        if case .failure(let miss) = check { fault("Number to try", KeptWords.miss(miss)) }
        let doubts = type.doubts(locale: form.locale)
        if !doubts.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: sz(3)) {
                    ForEach(doubts.prefix(Self.mostDoubts).map(OwnTypeWords.doubt), id: \.self) { text($0) }
                    if doubts.count > Self.mostDoubts { text(ProcessLabTypesWords.more(doubts.count - Self.mostDoubts, locale: form.locale)) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: sz(30), maxHeight: sz(84)).padding(.leading, sz(ProcessLabPanelView.labels) + sz(8))
            .accessibilityLabel("Numbers that do not come back as they were")
        }
    }

    /// "is shown as 12, and back 96".
    static func words(_ check: OwnTypeCheck) -> String {
        let shown: String
        switch check.shown {
        case .success(let text): shown = text
        case .failure(let miss): return OwnTypeWords.miss(miss)
        }
        return switch check.back {
        case .success(let back)?: "is shown as \(shown), and back: \(back)" + (check.isHome ? "" : ", another number")
        case .failure(.noWayBack)?, nil: "is shown as \(shown)"
        case .failure(let miss)?: "is shown as \(shown). Back: \(OwnTypeWords.miss(miss))"
        }
    }

    @ViewBuilder private func others(_ draft: ProcessLabTypesForm.Draft) -> some View {
        let count = form.others(draft)
        if count > 0 {
            beside(HStack(spacing: sz(8)) {
                text(ProcessLabTypesWords.others(count, isEdited: draft.isEdited, locale: form.locale))
                if !draft.isEdited { ProcessButton(title: "Use Mine in the List") { [weak form] in form?.useMine() }.help("These rows take the type as it stands here; the list can undo it") }
            })
        }
    }

    // MARK: parts

    private func text(_ words: String) -> some View { Text(verbatim: words).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true) }
    private func beside(_ view: some View) -> some View { view.padding(.leading, sz(ProcessLabPanelView.labels) + sz(8)) }
    @ViewBuilder private func fault(_ field: String, _ words: String?) -> some View {
        if let words { beside(ProcessLabWrong(text: words).accessibilityElement(children: .ignore).accessibilityLabel("\(field): \(words)")) }
    }
    private func field(_ voice: String, _ text: String, _ field: ProcessLabTypesForm.Field, prompt: String = "", set: @escaping (String) -> Void) -> some View {
        ProcessLabField(prompt: prompt, voice: voice, text: text, set: set, enter: { [weak form] in form?.save() }, escape: { [weak form] in form?.onClose() },
                        made: { [weak form] in form?.made($0, field) })
    }
}

/// The names on the left. Up and Down choose, Return saves, Escape leaves.
struct ProcessLabTypesTable: NSViewRepresentable {
    struct Row: Equatable {
        let id: UUID, name: String, formula: String
        init(_ draft: ProcessLabTypesForm.Draft) {
            (id, formula) = (draft.id, KeptTableWords.clean(draft.formula))
            name = OwnName.isBlank(draft.name) ? ProcessLabTypesWords.noName : KeptTableWords.clean(draft.name)
        }
    }
    let form: ProcessLabTypesForm, rows: [Row], chosen: UUID?, generation: Int

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var form: ProcessLabTypesForm?
        var rows: [Row] = [], look = ProcessTableLook(generation: -1), isShowing = false

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isShowing, let table = notification.object as? NSTableView, rows.indices.contains(table.selectedRow) else { return }
            form?.chosen = rows[table.selectedRow].id
        }
        func tableView(_ tableView: NSTableView, rowViewForRow at: Int) -> NSTableRowView? {
            let view = ProcessRowView()
            if rows.indices.contains(at) { view.show("\(rows[at].name), \(rows[at].formula)", look) }
            return view
        }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row at: Int) -> NSView? {
            guard rows.indices.contains(at) else { return nil }
            let cell = NSStackView(), row = rows[at]
            (cell.orientation, cell.alignment, cell.spacing) = (.vertical, .leading, 0)
            cell.edgeInsets = NSEdgeInsets(top: 0, left: sz(6), bottom: 0, right: sz(4))
            for (words, color) in [(row.name, look.text), (row.formula, look.dim)] {
                let label = NSTextField(labelWithString: words)
                (label.font, label.textColor, label.lineBreakMode) = (look.font, color, .byTruncatingTail)
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                cell.addArrangedSubview(label)
            }
            return cell
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(), table = ProcessLabForeignTable(), held = context.coordinator
        held.form = form
        table.addTableColumn(NSTableColumn(identifier: .init("type")))
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.setAccessibilityLabel("Own types")
        (table.onReturn, table.onEscape) = ({ [weak form] in form?.save() }, { [weak form] in form?.onClose() })
        (table.dataSource, table.delegate) = (held, held)
        scroll.documentView = table
        (scroll.hasVerticalScroller, scroll.autohidesScrollers) = (true, true)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let held = context.coordinator, isNewLook = held.look.generation != generation
        // What it chooses here the person did not choose.
        held.isShowing = true
        defer { held.isShowing = false }
        if isNewLook {
            held.look = ProcessTableLook(generation: generation)
            table.rowHeight = held.look.rowHeight * 2
            (table.backgroundColor, scroll.backgroundColor) = (held.look.background, held.look.background)
        }
        if isNewLook || held.rows != rows {
            held.rows = rows
            table.reloadData()
        }
        let at = rows.firstIndex { $0.id == chosen } ?? -1
        guard table.selectedRow != at else { return }
        if at < 0 { table.deselectAll(nil) } else {
            table.selectRowIndexes([at], byExtendingSelection: false)
            table.scrollRowToVisible(at)
        }
    }
}

/// The sheet, over the window of Process Lab.
final class ProcessLabTypesWindow: NSWindow {
    nonisolated static let item = "Own Types\u{2026}"
    let form: ProcessLabTypesForm

    init(_ form: ProcessLabTypesForm) {
        self.form = form
        let size = ProcessLabTypesView.size(scale: ThemeRuntime.scale)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        title = "Own Types"
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabTypesView(form: form) })
        hosting.sizingOptions = []
        contentViewController = hosting
        setContentSize(size)
        form.onClose = { [weak self] in self?.leave() }
    }

    override func cancelOperation(_ sender: Any?) { leave() }
    /// What nobody in the window took: from the menu of the kinds, the tick or a button.
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty, !event.isARepeat else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 36, 76: form.save()
        case 53: leave()
        default: super.keyDown(with: event)
        }
    }
    private func leave() {
        if let sheetParent { sheetParent.endSheet(self) }
        orderOut(nil)
    }
}
