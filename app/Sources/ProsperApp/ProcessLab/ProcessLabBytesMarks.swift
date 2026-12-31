import AppKit
import ProcessMemoryCore

/// #3490: what has bookmarks: the window of the bytes of a program, and that of a file.
@MainActor
protocol ProcessLabBytesPlaces: AnyObject {
    var view: ByteViewModel? { get }
    func addBookmark()
    func go(to mark: ProcessLabBytesMarks.Mark)
}

/// #3445: the bookmarks of the window of the bytes: in memory only, and gone with the window.
@MainActor
final class ProcessLabBytesMarks: ObservableObject {
    struct Mark: Identifiable, Equatable, PointerMapPrivate { let id: Int, place: KeptPlace; var name: String }
    static let most = 1_000, mostUndo = 100, mostName = 200

    @Published private(set) var all: [Mark] = []
    /// The one whose name is being typed.
    @Published private(set) var naming: Mark.ID?
    @Published var name = ""
    private var next = 0
    /// #3461: each act is a step of the undo of the window too. A step lives as long as its place here.
    private final class Step { let marks: [Mark]; init(_ marks: [Mark]) { self.marks = marks } }
    private var before: [Step] = []
    var manager: () -> UndoManager? = { nil }
    var canUndo: Bool { !before.isEmpty }

    private func change(_ new: [Mark]) {
        guard new != all else { return }
        let step = Step(all), steps = before + [step]
        for old in steps.dropLast(Self.mostUndo) { manager()?.removeAllActions(withTarget: old) }
        before = steps.suffix(Self.mostUndo)
        if let manager = manager() {
            manager.registerUndo(withTarget: step) { [weak self] step in MainActor.assumeIsolated { if self?.before.last === step { self?.undo() } } }
            manager.setActionName("Bookmark")
        }
        all = new
    }
    func add(_ name: String, _ place: KeptPlace) {
        guard all.count < Self.most else { return }
        next += 1
        change(all + [Mark(id: next, place: place, name: name)])
        rename(next)
    }
    func rename(_ id: Mark.ID) {
        guard let mark = all.first(where: { $0.id == id }) else { return }
        (naming, name) = (id, mark.name)
    }
    /// An empty name leaves the old one.
    func endNaming(_ takes: Bool) {
        let new = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.mostName))
        if takes, !new.isEmpty { change(all.map { var one = $0; if one.id == naming { one.name = new }; return one }) }
        (naming, name) = (nil, "")
    }
    func delete(_ id: Mark.ID) {
        if naming == id { endNaming(false) }
        change(all.filter { $0.id != id })
    }
    func undo() {
        guard let step = before.popLast() else { return }
        manager()?.removeAllActions(withTarget: step)
        all = step.marks
        if let naming, !all.contains(where: { $0.id == naming }) { endNaming(false) }
    }
    func forget() {
        for step in before { manager()?.removeAllActions(withTarget: step) }
        (all, before, naming, name) = ([], [], nil, "")
    }

    func menu(_ model: any ProcessLabBytesPlaces) -> NSMenu {
        let menu = Self.empty()
        func add(_ title: String, to menu: NSMenu, _ isOn: Bool = true, _ run: @escaping () -> Void) {
            let item = ProcessMenuItem(title: title, run: run)
            item.isEnabled = isOn
            menu.addItem(item)
        }
        add("Add Bookmark", to: menu, model.view != nil && all.count < Self.most) { [weak model] in model?.addBookmark() }
        add("Undo", to: menu, canUndo) { [weak self] in self?.undo() }
        guard !all.isEmpty else { return menu }
        menu.addItem(.separator())
        for mark in all { add(ProcessText.shown(mark.name), to: menu, model.view != nil) { [weak model] in model?.go(to: mark) } }
        menu.addItem(.separator())
        for (title, run) in [("Rename", rename), ("Delete", delete)] as [(String, (Mark.ID) -> Void)] {
            let below = Self.empty(), item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            for mark in all { add(ProcessText.shown(mark.name), to: below) { run(mark.id) } }
            item.submenu = below
            menu.addItem(item)
        }
        return menu
    }
    private static func empty() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        return menu
    }
}
