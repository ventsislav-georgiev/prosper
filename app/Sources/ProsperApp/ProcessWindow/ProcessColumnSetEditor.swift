import AppKit
import Combine
import SwiftUI

/// #3238: the sets of columns of one list, the same for every window that shows the list.
@MainActor
final class ProcessSetBook: ObservableObject {
    @Published private(set) var sets: [ProcessColumnSet]
    private let keep: ([ProcessColumnSet]) -> Void

    init(_ sets: [ProcessColumnSet] = [], keep: @escaping ([ProcessColumnSet]) -> Void = { _ in }) { (self.sets, self.keep) = (sets, keep) }

    private struct Open { weak var book: ProcessSetBook? }
    private static var open: [String: Open] = [:]
    /// The kept sets of the list with this name; one book for as long as a window has it.
    static func live(_ list: String) -> ProcessSetBook {
        if let book = open[list]?.book { return book }
        let book = ProcessSetBook(Preferences.processInspectorSets(of: list)) { Preferences.keepProcessInspectorSets(of: list, $0) }
        open[list] = Open(book: book)
        return book
    }

    func place(of name: String) -> Int? { sets.firstIndex { $0.isNamed(name) } }
    func change(_ new: [ProcessColumnSet]) {
        guard new != sets else { return }
        sets = new
        keep(new)
    }
}

/// #3238: the two panels for the sets of one list: "Save as Set…" (#3090) and "Edit Sets…". The list of the processes has one in
/// `ProcessColumnChoice`, and every `PlainList` has its own.
@MainActor
final class ProcessSetEditor: ObservableObject {
    enum Panel { case naming, sets }

    @Published private(set) var panel: Panel?
    /// Typed for a new set.
    @Published private(set) var name = ""
    /// Why the set was not saved or renamed, or what the next press will do.
    @Published private(set) var note: String?
    @Published private(set) var isReplacing = false
    /// The set that the buttons are about, and the one whose name is being changed, by their names.
    @Published private(set) var picked: String?
    @Published private(set) var renamed: String?
    private(set) var book: ProcessSetBook { didSet { watch() } }

    /// What the list shows now, as a set without a name. nil: the list is gone.
    var now: () -> ProcessColumnSet? = { nil }
    var announce: (String) -> Void = { _ in }
    /// Whoever shows the panel. false: not now. And after it was closed here.
    var onOpen: (Panel) -> Bool = { _ in true }
    var onClose: () -> Void = {}

    private var isStopped = false, watching: AnyCancellable?
    /// The sets before the first change that Undo takes back, and after the last one.
    private var before: [ProcessColumnSet] = [], after: [ProcessColumnSet] = []

    init(_ book: ProcessSetBook = ProcessSetBook()) {
        self.book = book
        watch()
    }
    func use(_ new: ProcessSetBook) { book = new }
    /// Another window can change them too.
    private func watch() { watching = book.objectWillChange.sink { [weak self] in self?.objectWillChange.send() } }

    var sets: [ProcessColumnSet] { book.sets }

    func stop() {
        isStopped = true
        end()
    }

    func open(_ new: Panel) {
        guard panel == nil, !isStopped, onOpen(new) else { return }
        (name, note, isReplacing, renamed) = ("", nil, false, nil)
        (before, after) = (sets, sets)
        picked = new == .sets ? sets.first?.name : nil
        panel = new
    }
    func close() {
        guard panel != nil else { return }
        end()
        onClose()
    }
    /// The panel is gone already.
    func end() { if panel != nil { (panel, renamed) = (nil, nil) } }

    private func say(_ text: String) {
        note = text
        announce(text)
    }

    // MARK: a new set

    func type(_ text: String) {
        guard text != name else { return }
        (name, note, isReplacing) = (text, nil, false)
    }

    /// Why this cannot be the name of a set.
    static func refusal(_ clean: String) -> String? {
        if clean.isEmpty { return "A set needs a name." }
        return clean.count > ProcessColumnSet.longestName ? "A name has at most \(ProcessColumnSet.longestName) characters." : nil
    }
    private static func taken(_ set: ProcessColumnSet) -> String { "There is a set \u{201C}\(set.name)\u{201D} already." }

    /// The same name takes a second press, and typing in between takes the first one back.
    func save() {
        guard panel == .naming, let now = now() else { return }
        let clean = ProcessColumnSet.clean(name)
        if let why = Self.refusal(clean) { return say(why) }
        let same = book.place(of: clean)
        if let same, !isReplacing {
            isReplacing = true
            return say(Self.taken(sets[same]) + " Replace it?")
        }
        guard same != nil || sets.count < ProcessColumnSet.most else {
            return say("There are \(ProcessColumnSet.most) sets already. Remove one first.")
        }
        let set = ProcessColumnSet(name: clean, stored: now.stored, look: now.look)
        var new = sets
        if let same { new[same] = set } else { new.append(set) }
        book.change(new)
        close()
        announce("Set saved")
    }

    // MARK: the sets there are

    /// Undo goes back to what was there when the panel was opened, or to what another window made since.
    private func change(_ new: [ProcessColumnSet]) {
        if sets != after { before = sets }
        book.change(new)
        after = sets
    }

    func remove(_ set: ProcessColumnSet) {
        guard !isStopped, let place = book.place(of: set.name) else { return }
        var new = sets
        new.remove(at: place)
        change(new)
        if panel == .sets { (picked, note, renamed) = (new.isEmpty ? nil : new[min(place, new.count - 1)].name, nil, nil) }
        announce("Set removed")
    }

    private var pickedPlace: Int? { picked.flatMap(book.place) }
    var canChange: Bool { panel == .sets && pickedPlace != nil }
    func pick(_ name: String?) { if picked != name { picked = name } }
    func removePicked() { if canChange, let place = pickedPlace { remove(sets[place]) } }

    /// nil: no name is changed any more.
    func startRename(_ name: String?) {
        guard panel == .sets, renamed != name else { return }
        if let name { (picked, note) = (name, nil) }
        renamed = name
    }

    /// false: refused, and `note` says why. The set keeps its place, its columns and its look.
    @discardableResult
    func rename(_ old: String, to text: String) -> Bool {
        guard panel == .sets, let place = book.place(of: old) else { return true }      // another window has taken it away
        let clean = ProcessColumnSet.clean(text)
        if let why = Self.refusal(clean) { say(why); return false }
        if let same = book.place(of: clean), same != place { say(Self.taken(sets[same])); return false }
        (note, renamed) = (nil, nil)
        guard clean != sets[place].name else { return true }
        var new = sets
        new[place] = ProcessColumnSet(name: clean, stored: sets[place].stored, look: sets[place].look)
        change(new)
        picked = clean
        announce("Renamed. \(spoken(place))")
        return true
    }

    /// `to` is the place it has afterwards.
    func move(_ name: String, to: Int) {
        guard panel == .sets, let from = book.place(of: name), sets.indices.contains(to), from != to else { return }
        var new = sets
        new.insert(new.remove(at: from), at: to)
        change(new)
        (picked, note) = (new[to].name, nil)
        announce(spoken(to))
    }
    /// Where the picked one would go. nil: it stays.
    func step(_ by: Int) -> Int? { canChange ? pickedPlace.map { $0 + by }.flatMap { sets.indices.contains($0) ? $0 : nil } : nil }
    func move(by: Int) { if let picked, let place = step(by) { move(picked, to: place) } }

    /// Off when another window has changed them after this one.
    var canUndo: Bool { panel == .sets && sets == after && before != after }
    func undo() {
        guard canUndo else { return }
        book.change(before)
        after = before
        (note, renamed) = (nil, nil)
        if pickedPlace == nil { picked = sets.first?.name }
        announce("Undone")
    }

    /// "Mine, 2 of 5"
    func spoken(_ place: Int) -> String { sets.indices.contains(place) ? "\(sets[place].name), \(place + 1) of \(sets.count)" : "" }

    // MARK: the menu "Column Sets" of a header

    /// Made anew each time it opens. `isOn`: the list shows just these columns.
    func menu(isOn: (ProcessColumnSet) -> Bool, show: @escaping (ProcessColumnSet) -> Void) -> NSMenuItem {
        let whole = NSMenuItem(title: "Column Sets", action: nil, keyEquivalent: ""), menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, to menu: NSMenu, _ run: @escaping () -> Void) { menu.addItem(ProcessMenuItem(title: title, run: run)) }
        for set in sets {
            add(set.name, to: menu) { show(set) }
            menu.items.last?.state = isOn(set) ? .on : .off
        }
        if !sets.isEmpty { menu.addItem(.separator()) }
        add("Save as Set\u{2026}", to: menu) { [weak self] in self?.open(.naming) }
        if !sets.isEmpty {
            add("Edit Sets\u{2026}", to: menu) { [weak self] in self?.open(.sets) }
            let gone = NSMenuItem(title: "Remove Set", action: nil, keyEquivalent: ""), below = NSMenu()
            below.autoenablesItems = false
            for set in sets { add(set.name, to: below) { [weak self] in self?.remove(set) } }
            gone.submenu = below
            menu.addItem(gone)
        }
        whole.submenu = menu
        return whole
    }
}

// MARK: - The panels

/// The panel that is open, over whatever the list stands in.
struct ProcessSetLayer: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var editor: ProcessSetEditor

    var body: some View {
        switch editor.panel {
        case .naming: ProcessSetNameCard(editor: editor)
        case .sets: ProcessSetsCard(editor: editor)
        case nil: EmptyView()
        }
    }
}

/// "Save as Set…"
struct ProcessSetNameCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var editor: ProcessSetEditor
    @State private var keys = ProcessChooserKeys()

    var body: some View {
        ProcessPanel(title: "Save the Columns as a Set", size: CGSize(width: sz(400), height: 0), close: { editor.close() },
                     first: { [keys] in keys.field }) {
            ScaledTextField(placeholder: "Name of the set", text: Binding(get: { editor.name }, set: { editor.type($0) }),
                            onSubmit: { editor.save() }, fontSize: 12.5, plain: true, focusOnAppear: true, onCancel: { editor.close() },
                            onTab: { [keys] in keys.turn(from: keys.field, back: $0) },
                            onMake: { [keys] in
                                $0.setAccessibilityLabel("Name of the set")
                                keys.add($0, at: 0)
                                keys.field = $0
                            })
                .processField()
            if let note = editor.note {
                Text(note).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: sz(8)) {
                Spacer(minLength: 0)
                ProcessPanelButton(keys: keys, place: 1, title: "Cancel", cancel: { editor.close() }) { editor.close() }
                ProcessPanelButton(keys: keys, place: 2, title: editor.isReplacing ? "Replace" : "Save", cancel: { editor.close() }) { editor.save() }
            }
        }
    }
}

/// "Edit Sets…": their names, changed in their rows, and their order, which is that of the menu.
struct ProcessSetsCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var editor: ProcessSetEditor
    @State private var keys = ProcessChooserKeys()
    static let label = "Column sets in their order"

    var body: some View {
        ProcessPanel(title: "Column Sets", size: CGSize(width: sz(420), height: sz(320)), close: { editor.close() }, first: { [keys] in keys.field }) {
            ProcessPickList(label: Self.label, rows: editor.sets.isEmpty ? [ProcessPickRow(text: "No sets", spoken: "No sets")] : editor.sets.enumerated().map {
                ProcessPickRow(id: $0.element.name, text: $0.element.name, spoken: editor.spoken($0.offset))
            }, picked: editor.picked, generation: liveTheme.generation, focusOnAppear: true, onPick: { editor.pick($0) },
            onMove: { editor.move($0, to: $1) }, onStep: { editor.move(by: $0) }, onCancel: { editor.close() }, onMake: { [keys] in
                keys.add($0, at: 0)
                keys.field = $0
            }, onTab: { [keys] in keys.turn(from: $0, back: $1) }, edited: editor.renamed, onEdit: { editor.startRename($0) },
            onRename: { editor.rename($0, to: $1) })
            if let note = editor.note {
                Text(note).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: sz(6)) {
                button(1, "Rename", isOn: editor.canChange, hint: "Change the name in its row (Return)") { editor.startRename(editor.picked) }
                button(2, "Move Up", isOn: editor.step(-1) != nil, hint: "Move it up in the menu (\u{2318}\u{2191})") { editor.move(by: -1) }
                button(3, "Move Down", isOn: editor.step(1) != nil, hint: "Move it down in the menu (\u{2318}\u{2193})") { editor.move(by: 1) }
                Spacer(minLength: 0)
                button(4, "Remove", isOn: editor.canChange) { editor.removePicked() }
            }
            HStack(spacing: sz(6)) {
                button(5, "Undo", isOn: editor.canUndo, hint: "The sets that were there when this was opened") { editor.undo() }
                Spacer(minLength: 0)
                button(6, "Done") { editor.close() }
            }
        }
    }

    private func button(_ place: Int, _ title: String, isOn: Bool = true, hint: String = "", action: @escaping () -> Void) -> ProcessPanelButton {
        ProcessPanelButton(keys: keys, place: place, title: title, isOn: isOn, hint: hint, cancel: { editor.close() }) { [keys] in
            if editor.renamed != nil { keys.go(to: keys.stop(at: 0)) }       // a click takes no keys: the name being typed is kept first
            action()
        }
    }
}

/// Over the whole window that has these lists: a list alone can be too narrow for a panel.
struct ProcessSetLayers: View {
    let lists: [PlainList]
    var body: some View { ForEach(lists.indices, id: \.self) { ProcessSetLayer(editor: lists[$0].sets) } }
}
