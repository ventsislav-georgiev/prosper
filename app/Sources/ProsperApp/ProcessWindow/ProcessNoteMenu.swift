import AppKit
import StatsCore

/// #3095: the comments and highlights in the list of the processes.
extension ProcessInspectorModel {
    /// The entry that a new colour of this row goes to.
    struct NoteTarget {
        let id: ProcessIdentity, key: ProcessNote.Key, note: ProcessNote?
    }

    func noteItems(_ ids: [ProcessIdentity]) -> [NSMenuItem] {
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
        func state(_ count: Int, of all: Int) -> NSControl.StateValue { count == 0 ? .off : count == all ? .on : .mixed }
        let menu = NSMenu(), paints = ProcessRowPaint.all()
        menu.autoenablesItems = false
        for one in [nil] + ProcessHighlight.allCases.map(Optional.some) {
            let item = ProcessMenuItem(title: one?.title ?? "None") { [weak self] in self?.highlight(one, ids) }
            item.state = state(found.count { $0.note?.highlight == one?.rawValue }, of: found.count)
            if let paint = one.flatMap({ paints[$0.kind] }) { item.image = Self.mark(paint.fill) }
            menu.addItem(item)
        }
        highlight.submenu = menu

        let parents = found.filter { hasChildren($0.id) }
        collapse.isEnabled = !parents.isEmpty
        collapse.state = state(parents.count { $0.note?.isCollapsed == true }, of: parents.count)
        collapse.toolTip = parents.isEmpty ? "Collapse by Default is not possible: the program has not started another one"
            : "The branch of this program is closed when the program appears. What you open stays open."
        return [highlight, collapse]
    }

    private static func mark(_ fill: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { box in
            let circle = NSBezierPath(ovalIn: box.insetBy(dx: 1, dy: 1))
            fill.setFill()
            circle.fill()
            NSColor.secondaryLabelColor.setStroke()
            circle.stroke()
            return true
        }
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
