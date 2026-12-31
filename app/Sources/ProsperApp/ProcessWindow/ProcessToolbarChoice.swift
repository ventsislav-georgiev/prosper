import AppKit

/// #3170: a button that the toolbar can have, kept by its name.
enum ProcessTool: String, CaseIterable {
    case refresh, options, systemInformation = "system-information", findWindow = "find-window"
    case end, forceEnd = "force-end", details, pause
    case onTop = "keep-on-top", stuck = "why-is-it-stuck", notes = "comments-and-highlights", columns, colours = "row-colours"
    case save, collapse = "collapse-all", expand = "expand-all", findFiles = "find-open-files", find

    var command: ProcessCommand {
        switch self {
        case .refresh: .refresh
        case .options: .options
        case .systemInformation: .systemInfo(nil)
        case .findWindow: .findWindow
        case .end: .end
        case .forceEnd: .forceEnd
        case .details: .details
        case .pause: .pause
        case .onTop: .onTop
        case .stuck: .stuck
        case .notes: .notes
        case .columns: .columns
        case .colours: .colours
        case .save: .save
        case .collapse: .collapse
        case .expand: .expand
        case .findFiles: .findFiles
        case .find: .find
        }
    }

    /// In the editor. The button's own title may change with what it does next.
    var title: String {
        switch self {
        case .refresh: "Refresh"
        case .options: "Options"
        case .systemInformation: "System Information"
        case .findWindow: "Find Window"
        case .end: "End"
        case .forceEnd: "Force End"
        case .details: "Details"
        case .pause: "Pause"
        case .onTop: "Keep on Top"
        case .stuck: "Why Is It Stuck"
        case .notes: "Comments and Highlights"
        case .columns: "Columns"
        case .colours: "Row Colours"
        case .save: "Save"
        case .collapse: "Collapse All"
        case .expand: "Expand All"
        case .findFiles: "Find Open Files"
        case .find: "Find"
        }
    }

    /// With Selected Text it has its text.
    var isNamed: Bool { [.refresh, .options, .systemInformation].contains(self) }
}

enum ProcessToolLabels: String, CaseIterable {
    case none, selected, all
    var title: String {
        switch self {
        case .none: "No Text"
        case .selected: "Selected Text"
        case .all: "All Text"
        }
    }
}

/// The toolbar as a list of names, with separators. A name that this Prosper does not know is not shown and stays in it.
enum ProcessToolList {
    static let line = "separator"
    static let usual = [ProcessTool.refresh, .options, .systemInformation, .findWindow].map(\.rawValue) + [line]
        + [ProcessTool.end, .forceEnd, .details].map(\.rawValue) + [line, ProcessTool.pause.rawValue]
    /// Kept with a list that the person left without a button: any other one without is a damaged value.
    private static let emptied = "emptied"

    private static func hasButton(_ names: [String]) -> Bool { names.contains { ProcessTool(rawValue: $0) != nil } }

    /// Each button once. What is damaged or empty is the usual list; names of another version are kept beside it.
    static func names(stored: Any?) -> [String] {
        guard let stored = stored as? [String] else { return usual }
        var seen: Set<String> = []
        let names = stored.filter { $0 != emptied && ($0 == line || seen.insert($0).inserted) }
        return stored.contains(emptied) || hasButton(names) ? names : usual + names.filter { $0 != line }
    }
    /// nil: the usual list, which is not written down.
    static func kept(_ names: [String]) -> [String]? {
        names == usual ? nil : hasButton(names) ? names : [emptied] + names
    }

    /// The buttons, and whether a separator stands before each: none at an end, never two in a row.
    static func shown(_ names: [String]) -> [(tool: ProcessTool, line: Bool)] {
        var shown: [(tool: ProcessTool, line: Bool)] = [], isAfterLine = false
        for name in names {
            if name == line { isAfterLine = !shown.isEmpty; continue }
            guard let tool = ProcessTool(rawValue: name) else { continue }
            shown.append((tool, isAfterLine))
            isAfterLine = false
        }
        return shown
    }

    /// Where in `names` the rows of the editor stand: every button and every separator.
    static func places(_ names: [String]) -> [Int] {
        names.indices.filter { names[$0] == line || ProcessTool(rawValue: names[$0]) != nil }
    }
    static func title(_ name: String) -> String { ProcessTool(rawValue: name)?.title ?? "Separator" }
}

/// #3170: what buttons of the toolbar must know of the list of programs, which itself publishes nothing at a refresh.
@MainActor
final class ProcessToolState: ObservableObject {
    struct Now: Equatable { var hasRows = false, isTree = true }
    @Published private(set) var now = Now()
    func take(_ new: Now) { if new != now { now = new } }
}

/// The panel Customize Toolbar. Each press changes the toolbar itself, and that is kept at once.
@MainActor
final class ProcessToolEditor: ObservableObject {
    weak var model: ProcessInspectorModel?
    /// The row picked in Shown, by its place there.
    @Published private(set) var picked: Int?
    /// The name picked in Available.
    @Published private(set) var offered: String?

    var names: [String] { model?.frame.settings.tools ?? [] }
    var labels: ProcessToolLabels { model?.frame.settings.toolLabels ?? .selected }
    /// The rows of Shown.
    var shown: [String] { let names = names; return ProcessToolList.places(names).map { names[$0] } }
    /// The rows of Available: a separator always.
    var available: [String] {
        let names = Set(names)
        return [ProcessToolList.line] + ProcessTool.allCases.map(\.rawValue).filter { !names.contains($0) }
    }

    func open() {
        picked = nil
        offered = available.dropFirst().first ?? available.first
    }

    func pick(_ place: Int?) { if picked != place { picked = place } }
    func offer(_ name: String?) { if offered != name { offered = name } }

    /// false: the panel is not open any more.
    private func change(_ edit: (inout ProcessFrame.Settings) -> Void) -> Bool {
        guard let model, model.choice.panel == .toolbar else { return false }
        model.frame.change(edit)
        return true
    }

    /// After the picked one of Shown; without one, at the end.
    func add() { if let offered { add(offered) } }
    func add(_ name: String) {
        guard let from = available.firstIndex(of: name) else { return }
        let places = ProcessToolList.places(names), after = picked.flatMap { places.indices.contains($0) ? $0 : nil }
        guard change({ $0.tools.insert(name, at: after.map { places[$0] + 1 } ?? $0.tools.count) }) else { return }
        picked = after.map { $0 + 1 } ?? places.count
        let left = available
        offered = name == ProcessToolList.line ? name : left[min(from, left.count - 1)]
        model?.announce("\(ProcessToolList.title(name)) added. \(picked.map(spoken) ?? "")")
    }

    var canRemove: Bool { picked.map(shown.indices.contains) ?? false }
    func remove() { if let picked { remove(at: picked) } }
    func remove(at place: Int) {
        let places = ProcessToolList.places(names)
        guard places.indices.contains(place) else { return }
        let name = names[places[place]]
        guard change({ $0.tools.remove(at: places[place]) }) else { return }
        picked = places.count > 1 ? min(place, places.count - 2) : nil
        offered = name
        model?.announce("\(ProcessToolList.title(name)) removed")
    }

    func move(from: Int, to: Int) {
        let places = ProcessToolList.places(names)
        guard from != to, places.indices.contains(from), places.indices.contains(to) else { return }
        // Without the moved one the place after the other row has this number when it goes down, and that before it when it goes up.
        let name = names[places[from]]
        guard change({
            $0.tools.remove(at: places[from])
            $0.tools.insert(name, at: places[to])
        }) else { return }
        picked = to
        model?.announce(spoken(to))
    }
    /// Where the picked one would go. nil: it stays.
    func step(_ by: Int) -> Int? {
        guard let picked, shown.indices.contains(picked), shown.indices.contains(picked + by) else { return nil }
        return picked + by
    }
    func move(by: Int) { if let picked, let place = step(by) { move(from: picked, to: place) } }

    func choose(_ labels: ProcessToolLabels) {
        guard labels != self.labels, change({ $0.toolLabels = labels }) else { return }
        model?.announce(labels.title)
    }

    var canReset: Bool { names != ProcessToolList.usual || labels != .selected }
    func reset() {
        guard canReset, change({ ($0.tools, $0.toolLabels) = (ProcessToolList.usual, .selected) }) else { return }
        open()
        model?.announce("The usual toolbar")
    }

    /// "End, 5 of 8": among the buttons. A separator says where it stands, and a button that one follows says so: else a move
    /// over it would sound like none.
    func spoken(_ place: Int) -> String {
        let shown = shown
        guard shown.indices.contains(place) else { return "" }
        let isLine = { (name: String) in name == ProcessToolList.line }
        if isLine(shown[place]) {
            let before = shown[..<place].last { !isLine($0) }
            return before.map { "Separator, after \(ProcessToolList.title($0))" } ?? "Separator, at the beginning"
        }
        let number = shown[...place].filter { !isLine($0) }.count, all = shown.filter { !isLine($0) }.count
        let isBeforeLine = shown.indices.contains(place + 1) && isLine(shown[place + 1])
        return "\(ProcessToolList.title(shown[place])), \(number) of \(all)" + (isBeforeLine ? ", before a separator" : "")
    }
}

/// #3170: Tools, Open Activity Monitor. Only the app's own window gets here (`ProcessFrame.goLive`).
enum ProcessActivityMonitor {
    static let noteID = "activity-monitor"

    /// The answer: why it was not opened, or nil.
    @MainActor
    static func open(_ told: @escaping @MainActor @Sendable (String?) -> Void) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else {
            return told("macOS does not find it")
        }
        // macOS answers on a thread of its own.
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { @Sendable _, error in
            let why = error?.localizedDescription
            Task { @MainActor in told(why) }
        }
    }
}
