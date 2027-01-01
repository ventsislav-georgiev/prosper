import AppKit
import StatsCore

/// #3169: None and the six colours, for the list of the processes and the list of all entries.
@MainActor
enum ProcessHighlightMenu {
    static func state(_ count: Int, of all: Int) -> NSControl.StateValue { count == 0 ? .off : count == all ? .on : .mixed }

    /// `stored`: what the chosen ones have now.
    static func menu(_ stored: [String?], run: @escaping (ProcessHighlight?) -> Void) -> NSMenu {
        let menu = NSMenu(), paints = ProcessRowPaint.all()
        menu.autoenablesItems = false
        for one in [nil] + ProcessHighlight.allCases.map(Optional.some) {
            let item = ProcessMenuItem(title: one?.title ?? "None") { run(one) }
            item.state = state(stored.count { $0 == one?.rawValue }, of: stored.count)
            if let paint = one.flatMap({ paints[$0.kind] }) { item.image = mark(paint.fill) }
            menu.addItem(item)
        }
        return menu
    }

    static func mark(_ fill: NSColor, side: CGFloat = 12) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: false) { box in
            let circle = NSBezierPath(ovalIn: box.insetBy(dx: 1, dy: 1))
            fill.setFill()
            circle.fill()
            NSColor.secondaryLabelColor.setStroke()
            circle.stroke()
            return true
        }
    }
}

/// #3183: the words of "Always in Background", for the two menus and the panel.
enum ProcessAlwaysWords {
    static let title = "Always in Background"
    static let tip = "Each time this program starts, as long as Prosper runs. What it starts is slower too."
    static func not(_ why: String) -> String { "\(title) is not possible: \(why)" }
    static func done(_ isOn: Bool) -> String { "Always in the background, \(isOn ? "on" : "off")" }
}

/// #3183: Always in Background in the list of the processes.
extension ProcessInspectorModel {
    /// `key`: the entry that a new rule goes to; nil: no path, or the arguments are still being read.
    struct BackgroundTarget { let row: ProcessRow, key: ProcessNote.Key? }

    /// The entries whose rule holds for it. A comment on the exact one does not switch the general rule off, so that can be the other one.
    private func holding(_ one: BackgroundTarget) -> Set<ProcessNote.Key> {
        guard let key = one.key else { return [] }
        return Set([key, .init(path: key.path)]).filter { notes?.notes.note($0)?.isAlwaysInBackground == true }
    }

    private func whyNotAlways(_ one: BackgroundTarget) -> String? {
        if actions.signals.start(one.row.id.pid) != one.row.id.startedMicroseconds { return "it has ended" }
        return backgroundRefusal(one.row) ?? (one.key == nil ? "its arguments are still being read" : nil)
    }

    /// About those that can be changed, as Background is. A rule that is there can always be taken away.
    func alwaysItem(_ ids: [ProcessIdentity]) -> NSMenuItem {
        let found = backgroundTargets(ids), on = found.count { !holding($0).isEmpty }
        let free = on + found.count { holding($0).isEmpty && whyNotAlways($0) == nil }
        let item = ProcessMenuItem(title: ProcessAlwaysWords.title) { [weak self] in self?.toggleAlways(found) }
        item.isEnabled = free > 0
        item.state = ProcessHighlightMenu.state(on, of: free)
        item.toolTip = free > 0 ? ProcessAlwaysWords.tip : ProcessAlwaysWords.not(found.first.flatMap(whyNotAlways) ?? "it has ended")
        return item
    }

    /// On for all, unless all have it. `asked`: as they were when the menu opened: one can have ended since, or run another program.
    private func toggleAlways(_ asked: [BackgroundTarget]) {
        guard actions.noteItems != nil else { return }          // the window is closed
        func file(_ one: BackgroundTarget) -> ProcessNote.Key? { one.row.path.map { .init(path: $0) } }
        let now = backgroundTargets(asked.map(\.row.id))
        let all = asked.map { one in now.first { $0.row.id == one.row.id && file($0) == file(one) } ?? one }
        let off = all.filter { holding($0).isEmpty }, new = off.filter { whyNotAlways($0) == nil }
        let isOn = !new.isEmpty || off.count == all.count
        let keys = isOn ? Set(new.compactMap(\.key)) : all.reduce(into: Set()) { $0.formUnion(holding($1)) }
        let why = notes?.change { notes in
            for key in keys {
                var note = notes.note(key) ?? ProcessNote(key)
                note.isAlwaysInBackground = isOn
                notes.set(note)
            }
            return nil
        }
        for one in all { actions.untell(one.row.id) }
        if let why, let first = all.first { return actions.tell(first.row.id, why) }
        let refused = !isOn ? [] : off.compactMap { one in
            whyNotAlways(one).map { EndNote.refused(EndTarget(id: one.row.id, name: one.row.shownName), $0) }
        }
        actions.say(refused, .background(true), first: keys.isEmpty ? nil : ProcessAlwaysWords.done(isOn), isFinal: true)
    }
}

/// #3095: the comments and highlights in the list of the processes.
extension ProcessInspectorModel {
    /// The entry that a new colour of this row goes to.
    struct NoteTarget {
        let id: ProcessIdentity, key: ProcessNote.Key, note: ProcessNote?
    }

    /// They stand under Background.
    func noteItems(_ ids: [ProcessIdentity]) -> [NSMenuItem] { [alwaysItem(ids)] + colourItems(ids) }

    private func colourItems(_ ids: [ProcessIdentity]) -> [NSMenuItem] {
        let found = noteTargets(ids)
        let highlight = NSMenuItem(title: "Highlight", action: nil, keyEquivalent: "")
        let collapse = ProcessMenuItem(title: "Collapse by Default") { [weak self] in self?.toggleCollapsed(ids) }
        guard !found.isEmpty else {
            for item in [highlight, collapse] {
                item.isEnabled = false
                item.toolTip = "\(item.title) is not possible: macOS does not tell the program's file, or its arguments are still being read"
            }
            return [highlight, collapse]
        }
        highlight.submenu = ProcessHighlightMenu.menu(found.map { $0.note?.highlight }) { [weak self] in self?.highlight($0, ids) }

        let parents = found.filter { hasChildren($0.id) }
        collapse.isEnabled = !parents.isEmpty
        collapse.state = ProcessHighlightMenu.state(parents.count { $0.note?.isCollapsed == true }, of: parents.count)
        collapse.toolTip = parents.isEmpty ? "Collapse by Default is not possible: the program has not started another one"
            : "The branch of this program is closed when the program appears. What you open stays open."
        return [highlight, collapse]
    }

    /// `color` nil: none. All of them with one write.
    func highlight(_ color: ProcessHighlight?, _ ids: [ProcessIdentity]) {
        keep(noteTargets(ids), "\(color.map { "Highlighted \($0.rawValue)" } ?? "Not highlighted")") { $0.highlight = color?.rawValue }
    }

    /// On for all, or off where all have it.
    func toggleCollapsed(_ ids: [ProcessIdentity]) {
        let found = noteTargets(ids).filter { hasChildren($0.id) }, isOn = !found.allSatisfy { $0.note?.isCollapsed == true }
        keep(found, "Collapse by Default, \(isOn ? "on" : "off")") { $0.isCollapsed = isOn }
    }

    private func keep(_ found: [NoteTarget], _ done: String, _ body: (inout ProcessNote) -> Void) {
        guard let first = found.first else { return }
        let why = notes?.change { notes in
            for key in Set(found.map(\.key)) {
                var note = notes.note(key) ?? ProcessNote(key)
                body(&note)
                notes.set(note)
            }
            return nil
        }
        if let why { actions.tell(first.id, why) } else { announce(done) }
    }
}
