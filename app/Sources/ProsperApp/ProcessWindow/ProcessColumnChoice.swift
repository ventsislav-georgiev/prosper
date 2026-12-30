import Foundation

/// #3090: the panel in which the columns are chosen, the one that asks a set's name, and the sets. One per model, which has
/// the columns; it publishes nothing at a refresh.
@MainActor
final class ProcessColumnChoice: ObservableObject {
    enum Panel { case chooser, naming, colours, toolbar, address, helper }

    @Published private(set) var panel: Panel?
    @Published private(set) var sets: [ProcessColumnSet]
    @Published var filter = ""
    /// The one that Up and Down move.
    @Published private(set) var picked: ProcessColumn?
    @Published private(set) var name = ""
    /// Why the set was not saved, or what the next press will do.
    @Published private(set) var note: String?
    @Published private(set) var isReplacing = false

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
    private let keep: ([ProcessColumnSet]) -> Void

    init(sets: [ProcessColumnSet], keep: @escaping ([ProcessColumnSet]) -> Void) {
        self.sets = sets
        self.keep = keep
        address.choice = self
    }

    var columns: [ProcessColumn] { model?.columns ?? [.name] }

    func stop() {
        isStopped = true
        address.forget()
        panel = nil
        quietField = nil
    }

    private func open(_ new: Panel) {
        guard let model, !isStopped, !model.isAsking else { return }
        (filter, picked, name, note, isReplacing) = ("", nil, "", nil, false)
        (before, widthsBefore) = (model.columns, model.widths)
        panel = new
        quietField?(true)
    }

    func openChooser() { open(.chooser) }
    func askName() { open(.naming) }
    /// #3091: the legend of the row colours.
    func openColours() { open(.colours) }
    /// #3170
    func openToolbar() {
        toolbar.open()
        open(.toolbar)
    }

    /// #3202
    func openHelper() { open(.helper) }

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

    func type(_ text: String) {
        guard text != name else { return }
        (name, note, isReplacing) = (text, nil, false)
    }

    /// The same name takes a second press, and typing in between takes the first one back.
    func save() {
        guard panel == .naming else { return }
        let clean = ProcessColumnSet.clean(name)
        guard !clean.isEmpty else { return say("A set needs a name.") }
        guard clean.count <= ProcessColumnSet.longestName else {
            return say("A name has at most \(ProcessColumnSet.longestName) characters.")
        }
        let same = sets.firstIndex { $0.isNamed(clean) }
        if let same, !isReplacing {
            isReplacing = true
            return say("There is a set \u{201C}\(sets[same].name)\u{201D} already. Replace it?")
        }
        guard same != nil || sets.count < ProcessColumnSet.most else {
            return say("There are \(ProcessColumnSet.most) sets already. Remove one first.")
        }
        let new = ProcessColumnSet(name: clean, stored: columns.map(\.rawValue), look: model.map { ProcessColumnSetLook($0) })
        if let same { sets[same] = new } else { sets.append(new) }
        keep(sets)
        close()
        model?.announce("Set saved")
    }

    func remove(_ set: ProcessColumnSet) {
        guard !isStopped, let place = sets.firstIndex(where: { $0.isNamed(set.name) }) else { return }
        sets.remove(at: place)
        keep(sets)
        model?.announce("Set removed")
    }

    private func say(_ text: String) {
        note = text
        model?.announce(text)
    }
}
