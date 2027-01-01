import AppKit

/// #3543: the order of the tabs of the Process Inspector, as a list of names. Empty is the usual order.
enum ProcessTabOrder {
    /// Each name once. What is no list of names is the usual order.
    static func names(stored: Any?) -> [String] {
        var seen: Set<String> = []
        return (stored as? [String] ?? []).filter { seen.insert($0).inserted }
    }

    /// All of `usual`, in the order that was kept. One that the kept list does not have stands behind the tab it usually follows;
    /// a name that is no tab is passed over.
    static func shown(_ usual: [String], _ kept: [String]) -> [String] {
        let known = Set(usual)
        var seen: Set<String> = [], shown = kept.filter { known.contains($0) && seen.insert($0).inserted }
        for (place, name) in usual.enumerated() where !seen.contains(name) {
            let before = place > 0 ? shown.firstIndex(of: usual[place - 1]) : nil
            shown.insert(name, at: before.map { $0 + 1 } ?? 0)
            seen.insert(name)
        }
        return shown
    }

    /// The list to keep when `name` goes to `place` among the shown ones; nil: nothing changes. Names of another version stay
    /// where they are in it.
    static func moved(_ name: String, to place: Int, _ usual: [String], _ kept: [String]) -> [String]? {
        var new = shown(usual, kept)
        guard let from = new.firstIndex(of: name), new.indices.contains(place), place != from else { return nil }
        new.insert(new.remove(at: from), at: place)
        let known = Set(usual)
        if new == usual, kept.allSatisfy(known.contains) { return [] }
        var left = new[...], all: [String] = []
        for old in kept { all.append(known.contains(old) ? left.popFirst() ?? old : old) }
        return all + left
    }
}

/// The three lines of a tab's menu, which VoiceOver has as actions of the tab too.
enum ProcessTabMove: CaseIterable {
    case left, right, usual

    var title: String {
        switch self {
        case .left: "Move Left"
        case .right: "Move Right"
        case .usual: "Usual Order"
        }
    }
}

extension ProcessFrame {
    var isUsualTabOrder: Bool { tabs.map(\.name) == usualTabs.map(\.name) }

    func canMove(_ name: String, _ move: ProcessTabMove) -> Bool {
        guard let place = tabs.firstIndex(where: { $0.name == name }) else { return false }
        return switch move {
        case .left: place > 0
        case .right: place < tabs.count - 1
        case .usual: !isUsualTabOrder
        }
    }

    /// false: it stays. The open tab stays open.
    @discardableResult
    func moveTab(_ name: String, to place: Int) -> Bool {
        guard let new = ProcessTabOrder.moved(name, to: place, usualTabs.map(\.name), settings.tabOrder) else { return false }
        change { $0.tabOrder = new }
        return true
    }

    @discardableResult
    func moveTab(_ name: String, _ move: ProcessTabMove) -> Bool {
        guard canMove(name, move), let place = tabs.firstIndex(where: { $0.name == name }) else { return false }
        switch move {
        case .left: return moveTab(name, to: place - 1)
        case .right: return moveTab(name, to: place + 1)
        case .usual: change { $0.tabOrder = [] }
        }
        return true
    }

    /// "Services, 1 of 3"
    func spokenPlace(_ name: String) -> String {
        tabs.firstIndex { $0.name == name }.map { "\(name), \($0 + 1) of \(tabs.count)" } ?? name
    }
}

/// A press on a tab: let go where it began it is a click, else a drag.
struct ProcessTabDrag: Equatable {
    static let slack: CGFloat = 4
    let id: String, start: CGFloat
    var by: CGFloat = 0
    var isMoving = false

    init(_ id: String, at start: CGFloat) { (self.id, self.start) = (id, start) }

    mutating func move(to x: CGFloat) {
        by = x - start
        if abs(by) > sz(Self.slack) { isMoving = true }
    }

    /// Where the tab at `from` stands when it has been moved by `by`: past each one whose middle its edge has passed.
    static func place(from: Int, by: CGFloat, widths: [CGFloat]) -> Int {
        guard widths.indices.contains(from) else { return from }
        let lefts = widths.indices.map { widths.prefix($0).reduce(0, +) }, left = lefts[from] + by, right = left + widths[from]
        if let last = widths.indices.last(where: { $0 > from && right > lefts[$0] + widths[$0] / 2 }) { return last }
        return widths.indices.first { $0 < from && left < lefts[$0] + widths[$0] / 2 } ?? from
    }

    /// The left edges of all tabs while the one at `from` is held: it follows the pointer and stays in the row, the others make room.
    static func lefts(from: Int, by: CGFloat, widths: [CGFloat]) -> [CGFloat] {
        var order = Array(widths.indices), lefts = widths.map { _ in CGFloat(0) }, left: CGFloat = 0
        guard widths.indices.contains(from) else { return lefts }
        let home = widths.prefix(from).reduce(0, +)
        order.insert(order.remove(at: from), at: place(from: from, by: by, widths: widths))
        for n in order {
            lefts[n] = left
            left += widths[n]
        }
        lefts[from] = min(max(home + by, 0), max(left - widths[from], 0))
        return lefts
    }
}

extension ProcessStrip {
    /// The row of tabs: what moves one of them. Each order is kept at once.
    static func connectTabs(_ view: ProcessStripView, _ model: ProcessInspectorModel) {
        view.onMove = { [weak model] name, place in
            guard let model, model.frame.moveTab(name, to: place) else { return }
            model.announce(model.frame.spokenPlace(name))
        }
        view.onStep = { [weak model] name, move in
            guard let model, !model.isAsking, model.frame.moveTab(name, move) else { return false }
            model.announce(move == .usual ? move.title : model.frame.spokenPlace(name))
            return true
        }
        view.menuOfTab = { [weak model, weak view] name in
            guard let model else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for move in ProcessTabMove.allCases {
                if move == .usual { menu.addItem(.separator()) }
                let item = ProcessMenuItem(title: move.title) { _ = view?.onStep?(name, move) }
                item.isEnabled = model.frame.canMove(name, move)
                menu.addItem(item)
            }
            return menu
        }
        model.frame.cancelTabDrag = { [weak view] in view?.cancelDrag() ?? false }
    }
}
