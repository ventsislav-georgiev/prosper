import AppKit
import SwiftUI

// #3147: the sections are moved up and down: by dragging, with Command-Option-Up and -Down, from the menu and by VoiceOver.

/// The order as names, for the names are what is kept.
enum SystemOrder {
    /// Every usual name once: those of `kept` as they stand there, any other behind the one it usually follows.
    static func names(_ kept: [String], usual: [String]) -> [String] {
        var seen: Set<String> = []
        var order = kept.filter { usual.contains($0) && seen.insert($0).inserted }
        for (before, name) in zip([nil] + usual.map(Optional.some), usual) where !seen.contains(name) {
            order.insert(name, at: before.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
        }
        return order
    }

    /// `name` at `place` of those `shown`; what this Mac does not have keeps its place in `all`. nil: nothing changes.
    static func moved(_ name: String, to place: Int, shown: [String], all: [String]) -> [String]? {
        guard let from = shown.firstIndex(of: name), shown.indices.contains(place), place != from else { return nil }
        var order = all.filter { $0 != name }
        guard let next = order.firstIndex(of: shown[place]) else { return nil }
        order.insert(name, at: place > from ? next + 1 : next)
        return order
    }

    /// Where a section comes to stand that is let go at `point`. `others`: the rest, from top to bottom; all in the window's
    /// points, which go up. nil: outside.
    static func place(of point: NSPoint, home: CGRect, others: [CGRect]) -> Int? {
        let area = others.reduce(home) { $0.union($1) }.insetBy(dx: -sz(24), dy: -home.height / 2)
        return area.contains(point) ? others.filter { $0.midY > point.y }.count : nil
    }
}

/// What is being dragged. Of its own, so that a step of the pointer draws no graph again.
@MainActor
final class SystemDrag: ObservableObject {
    struct Now: Equatable {
        let name: String, from: Int
        /// How far down from its place it is; where it would stand, nil: where it was.
        var down: CGFloat = 0, place: Int?
    }
    @Published var now: Now?
}

/// The dragged section goes with the pointer, and a line over everything shows where it would stand. Nothing slides: the
/// others change their places when it is let go.
struct SystemMoving: ViewModifier {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var drag: SystemDrag
    let name: String, gap: CGFloat

    func body(content: Content) -> some View {
        let now = drag.now.flatMap { $0.name == name ? $0 : nil }
        content
            .background { if now != nil { RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi) } }
            .overlay { if now != nil { RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1).allowsHitTesting(false) } }
            .opacity(now == nil ? 1 : 0.92)
            .offset(y: now?.down ?? 0)
            .overlay {
                if let now, let place = now.place, place != now.from {
                    GeometryReader { room in
                        Rectangle().fill(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue).frame(height: sz(3))
                            .offset(y: Self.line(from: now.from, to: place, height: room.size.height, gap: gap) - sz(1.5))
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .zIndex(now == nil ? 0 : 1)
    }

    /// How far under the top of the dragged one's own place the line is: all sections are equally high.
    static func line(from: Int, to place: Int, height: CGFloat, gap: CGFloat) -> CGFloat {
        CGFloat(place - from) * (height + gap) + (place > from ? height + gap / 2 : -gap / 2)
    }
}

/// A section that can be moved.
@MainActor
protocol SystemMovable: SystemStop {
    var model: SystemInfoModel? { get }
}

/// One press on a section: let go where it began it is a click, else a drag.
@MainActor
final class SystemPress {
    private enum State { case none, pressed(NSPoint), dragged(NSPoint, home: CGRect), over }
    static let slack: CGFloat = 4
    private var state = State.none

    func down(_ event: NSEvent) { state = .pressed(event.locationInWindow) }

    func moved(_ event: NSEvent, _ view: any SystemMovable) {
        let point = event.locationInWindow
        if case .pressed(let start) = state, Self.isFar(point, start), let model = view.model, model.begin(view.name) {
            state = .dragged(start, home: view.convert(view.bounds, to: nil))
        }
        guard case .dragged(let start, let home) = state else { return }
        guard let model = view.model, model.drag.now?.name == view.name else { return state = .over }     // Escape, or another page
        model.drag(down: start.y - point.y, to: SystemOrder.place(of: point, home: home, others: Self.others(view, model)))
    }

    /// true: it was a click.
    func up(_ event: NSEvent, _ view: any SystemMovable) -> Bool {
        moved(event, view)
        defer { state = .none }
        switch state {
        case .pressed(let start): return !Self.isFar(event.locationInWindow, start) || view.bounds.contains(view.convert(event.locationInWindow, from: nil))
        case .dragged: view.model?.drop()
        case .none, .over: break
        }
        return false
    }

    /// The view is gone.
    func end(_ view: any SystemMovable) {
        if case .dragged = state { view.model?.cancelDrag() }
        state = .none
    }

    private static func isFar(_ one: NSPoint, _ other: NSPoint) -> Bool { hypot(one.x - other.x, one.y - other.y) > sz(slack) }

    private static func others(_ view: any SystemMovable, _ model: SystemInfoModel) -> [CGRect] {
        func all(_ from: NSView) -> [any SystemMovable] { (from as? any SystemMovable).map { [$0] } ?? from.subviews.flatMap(all) }
        let names = Set(model.shown.map(\.name)).subtracting([view.name])
        return (view.window?.contentView).map(all)?.filter { names.contains($0.name) }.map { $0.convert($0.bounds, to: nil) } ?? []
    }
}

/// The three lines of a section's menu.
@MainActor
enum SystemMoveMenu {
    struct Line {
        let title: String, key: String, isEnabled: Bool, run: () -> Void
    }

    static func lines(_ name: String, _ model: SystemInfoModel) -> [Line] {
        let place = model.shown.firstIndex { $0.name == name }
        return [
            Line(title: "Move Up", key: "\u{F700}", isEnabled: place.map { $0 > 0 } ?? false) { [weak model] in model?.move(name, by: -1) },
            Line(title: "Move Down", key: "\u{F701}", isEnabled: place.map { $0 < model.shown.count - 1 } ?? false) { [weak model] in model?.move(name, by: 1) },
            Line(title: "Usual Order", key: "", isEnabled: !model.isUsualOrder) { [weak model] in model?.takeUsualOrder() },
        ]
    }

    static func menu(_ name: String, _ model: SystemInfoModel, _ data: ProcessGraphData?) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        defer { if let data { ProcessGraphSwitch.add(to: menu, data) } }      // #3569
        for (place, line) in lines(name, model).enumerated() {
            if place == 2 { menu.addItem(.separator()) }
            menu.addItem(Item(line))
        }
        return menu
    }

    private final class Item: NSMenuItem {
        private let run: () -> Void
        init(_ line: Line) {
            run = line.run
            super.init(title: line.title, action: #selector(press), keyEquivalent: line.key)
            if !line.key.isEmpty { keyEquivalentModifierMask = [.command, .option] }
            (target, isEnabled) = (self, line.isEnabled)
        }
        @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
        @objc private func press() { run() }
    }

    static func actions(_ view: any SystemMovable) -> [NSAccessibilityCustomAction] {
        [("Move Up", -1), ("Move Down", 1)].map { title, step in
            NSAccessibilityCustomAction(name: title) { [weak view] in
                guard let view else { return false }
                return view.model?.move(view.name, by: step) ?? false
            }
        }
    }

    static func tip(_ name: String, _ key: Int) -> String {
        "Open \(name) (\(key))\nTo move it, drag it or press \u{2325}\u{2318}\u{2191} or \u{2325}\u{2318}\u{2193}"
    }
}

extension SystemInfoModel {
    @discardableResult
    func move(_ name: String, by step: Int) -> Bool {
        guard let place = shown.firstIndex(where: { $0.name == name }) else { return false }
        return move(name, to: place + step)
    }

    // MARK: a drag

    /// false: it is no section, or the only one.
    func begin(_ name: String) -> Bool {
        guard shown.count > 1, let from = shown.firstIndex(where: { $0.name == name }) else { return false }
        drag.now = SystemDrag.Now(name: name, from: from)
        return true
    }
    func drag(down: CGFloat, to place: Int?) {
        guard var now = drag.now else { return }
        (now.down, now.place) = (down, place)
        if now != drag.now { drag.now = now }
    }
    func drop() {
        guard let now = drag.now else { return }
        drag.now = nil
        if let place = now.place { move(now.name, to: place) }
    }
    func cancelDrag() { if drag.now != nil { drag.now = nil } }
}
