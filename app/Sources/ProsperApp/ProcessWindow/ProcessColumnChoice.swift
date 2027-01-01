import Foundation

/// #3090: the panel in which the columns are chosen, the one that asks a set's name, and the sets. One per model, which has
/// the columns; it publishes nothing at a refresh.
@MainActor
final class ProcessColumnChoice: ObservableObject {
    enum Panel { case chooser, naming, sets, colours, toolbar, address, helper, memory }

    @Published private(set) var panel: Panel?
    @Published var filter = ""
    /// The one that Up and Down move.
    @Published private(set) var picked: ProcessColumn?
    /// #3238: the sets of the list of the processes, and those that the open panel is about: also of the list of another tab.
    let ownSets: ProcessSetEditor
    private(set) var editor: ProcessSetEditor

    weak var model: ProcessInspectorModel? { didSet { toolbar.model = model } }
    /// #3180
    let address = ProcessAddressQuestion()
    /// #3170
    let toolbar = ProcessToolEditor()
    /// The search field takes no keys while a panel is open; its view sets this.
    var quietField: ((Bool) -> Void)?
    /// What was shown when the chooser was opened.
    private var before: [ProcessColumn] = [], widthsBefore: [String: Double] = [:]
    private var isStopped = false

    init(sets: [ProcessColumnSet], keep: @escaping ([ProcessColumnSet]) -> Void) {
        ownSets = ProcessSetEditor(ProcessSetBook(sets, keep: keep))
        editor = ownSets
        address.choice = self
        ownSets.now = { [weak self] in
            self?.model.map { ProcessColumnSet(name: "", stored: $0.columns.map(\.rawValue), look: ProcessColumnSetLook($0)) }
        }
        ownSets.announce = { [weak self] in self?.model?.announce($0) }
        host(ownSets)
    }

    /// #3238: the panels of this list are shown over the whole window.
    func host(_ sets: ProcessSetEditor) {
        sets.onOpen = { [weak self, weak sets] in
            guard let self, let sets else { return false }
            open($0 == .naming ? .naming : .sets)
            guard panel == .naming || panel == .sets else { return false }
            editor = sets
            return true
        }
        sets.onClose = { [weak self] in self?.close() }
    }

    var columns: [ProcessColumn] { model?.columns ?? [.name] }

    func stop() {
        isStopped = true
        address.forget()
        ownSets.stop()
        editor.end()
        panel = nil
        quietField = nil
    }

    private func open(_ new: Panel) {
        guard let model, !isStopped, !model.isAsking else { return }
        (filter, picked) = ("", nil)
        (before, widthsBefore) = (model.columns, model.widths)
        panel = new
        quietField?(true)
    }

    func openChooser() { open(.chooser) }
    func askName() { ownSets.open(.naming) }
    /// #3238: from the chooser, whose place it takes.
    func editSets() {
        if panel == .chooser { close() }
        ownSets.open(.sets)
    }
    /// #3091: the legend of the row colours.
    func openColours() { open(.colours) }
    /// #3170
    func openToolbar() {
        toolbar.open()
        open(.toolbar)
    }

    /// #3202
    func openHelper() { open(.helper) }
    /// #3561
    func openMemory() { open(.memory) }

    /// #3180
    func openAddress(_ tool: ProcessNetTool) {
        guard panel == nil else { return }
        address.tool = tool
        open(.address)
    }

    func close() {
        guard panel != nil else { return }
        address.forget()
        if panel == .helper { model?.frame.helper.forgetTrouble() }
        panel = nil
        editor.end()
        quietField?(false)
        model?.focusTable?(false)
    }

    /// The model's columns are others now.
    func columnsChanged() { if panel == .chooser { objectWillChange.send() } }

    func coloursChanged() { if panel == .colours { objectWillChange.send() } }

    // MARK: the chooser

    func tick(_ column: ProcessColumn) {
        guard let model else { return }
        let isShown = !model.columns.contains(column)
        model.setShown(column, isShown)
        guard model.columns.contains(column) == isShown else { return }
        model.announce(isShown ? spoken(column) : "\(column.spec.name) hidden")
    }

    func pick(_ column: ProcessColumn?) { if picked != column { picked = column } }

    func move(_ column: ProcessColumn, to place: Int) {
        guard let model, model.move(column, to: place) else { return }
        pick(column)
        model.announce(spoken(column))
    }

    /// Where the picked column would go. nil: it stays.
    func step(_ by: Int) -> Int? {
        guard let picked, picked != .name, let place = columns.firstIndex(of: picked) else { return nil }
        return (1..<columns.count).contains(place + by) ? place + by : nil
    }

    func move(by: Int) { if let picked, let place = step(by) { move(picked, to: place) } }

    /// #3369: why a column has nothing to show on this Mac.
    func whyEmpty(_ column: ProcessColumn) -> String? { model?.whyEmpty(column) }

    /// "CPU, 3 of 6"
    func spoken(_ column: ProcessColumn) -> String {
        columns.firstIndex(of: column).map { "\(column.spec.name), \($0 + 1) of \(columns.count)" } ?? column.spec.name
    }

    var canUndo: Bool { columns != before || model.map { $0.widths != widthsBefore } ?? false }
    func undo() {
        model?.change(widths: widthsBefore)
        model?.show(before)
    }
    /// #3230
    var canResetWidths: Bool { model.map { !$0.widths.isEmpty } ?? false }

    // MARK: sets

    var sets: [ProcessColumnSet] { ownSets.sets }
    var name: String { ownSets.name }
    var note: String? { ownSets.note }
    var isReplacing: Bool { ownSets.isReplacing }
    func type(_ text: String) { ownSets.type(text) }
    func save() { ownSets.save() }
    func remove(_ set: ProcessColumnSet) { ownSets.remove(set) }
}
