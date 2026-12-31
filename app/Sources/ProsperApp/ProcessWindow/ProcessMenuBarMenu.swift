import AppKit
import StatsCore

/// #3440: the line of the tip.
struct ProcessMenuBarBusiest: Equatable {
    let text: String
    init(_ rows: [ProcessRow]) {
        guard let first = ProcessLeaders.of(rows).cpu else {
            text = "Busiest program: none"
            return
        }
        text = "Busiest program: \(ProcessText.shown(first.name)), \(SystemText.text(first.value, .percent))"
    }
}

/// What the item needs of the programs and of the windows. Nothing here runs before the tip or the menu is asked for.
@MainActor
final class ProcessMenuBarPrograms {
    static let most = 15

    /// The rows of the main window while that one reads; nil: it does not.
    var fed: () -> [ProcessRow]? = {
        let window = ProcessInspectorWindow.shared
        guard let model = window.model, window.details.isFed(), !model.last.isEmpty else { return nil }
        return model.last
    }
    /// A share of the processor needs two looks. nil: the list could not be read.
    var read: @Sendable () async -> [ProcessRow]? = {
        await Task.detached(priority: .userInitiated) {
            var table = ProcessTable()
            guard table.read() != nil else { return nil }
            try? await Task.sleep(for: .milliseconds(500))
            return table.read()
        }.value
    }
    var makeActions: () -> ProcessActions = { ProcessActions(signals: ProcessSignals(apps: .live), pause: { try await Task.sleep(for: $0) }) }
    var icons = ProcessIcons()
    var isShown: () -> Bool = {
        let window = ProcessInspectorWindow.shared
        return window.window.map { !window.isCovered($0) } ?? false
    }
    var show: () -> Void = { ProcessInspectorWindow.shared.show() }
    var hide: () -> Void = { ProcessInspectorWindow.shared.window?.close() }
    var openSystem: () -> Void = { ProcessInspectorWindow.shared.system.open() }
    var openSettings: () -> Void = {
        LiveExtensionHostServices.shared.openSettings(extensionID: "com.prosper.processinspector", sectionID: "processinspector", anchor: nil)
    }
    /// Opens the program's own window, which has the questions and the lines about what was done. The answer: why not, or nil.
    var open: (ProcessRow) -> String? = { ProcessInspectorWindow.shared.open(ProcessLeader(id: $0.id, name: $0.name, value: 0)) }
    var actions: (ProcessIdentity) -> ProcessActions? = { ProcessInspectorWindow.shared.details.model($0)?.actions }
    /// A line in the main window, for a program without a window of its own.
    var tell: (EndNote) -> Void = { note in
        let window = ProcessInspectorWindow.shared
        if window.show() { window.model?.actions.say([note]) }
    }

    private var reading: Task<[ProcessRow]?, Never>?

    /// The tip and the menu that ask at the same time get one reading.
    func list() async -> [ProcessRow]? {
        if let rows = fed() { return rows }
        if let reading { return await reading.value }
        let read = read, mine = Task { await read() }
        reading = mine
        let rows = await mine.value
        reading = nil
        return rows
    }

    /// The busiest, then by name, so that they do not jump. Of many, those that rest and those of other users go first.
    static func busiest(_ rows: [ProcessRow], user: UInt32 = getuid()) -> [ProcessRow] {
        func cpu(_ row: ProcessRow) -> Double { (row.rates?.cpu).flatMap { $0.isFinite ? $0 : nil } ?? 0 }
        var left = rows.filter { $0.id.pid > 0 && $0.state != .zombie }
        if left.count > most { left = left.filter { cpu($0) > 0 && $0.userID == user } }
        return left.sorted { (cpu($0), $1.id.pid) > (cpu($1), $0.id.pid) }.prefix(most).sorted {
            let order = $0.shownName.localizedStandardCompare($1.shownName)
            return order == .orderedSame ? $0.id.pid < $1.id.pid : order == .orderedAscending
        }
    }

    /// `action` nil: only its window. The program is the one of the list, by number and start time, or none.
    func run(_ action: ProcessAction?, _ row: ProcessRow, _ known: ProcessActions) {
        let target = EndTarget(id: row.id, name: row.shownName)
        guard known.isThere(target) else { return tell(.refused(target, "it has ended")) }
        if let why = open(row) { return tell(EndNote(id: row.id, text: why)) }
        if let action { actions(row.id)?.ask(action, [row.id]) }
    }

    /// The entries of one program, made when its menu opens.
    func fill(_ menu: NSMenu, _ row: ProcessRow, _ known: ProcessActions) {
        let ask: (ProcessAction) -> Void = { [weak self] in self?.run($0, row, known) }
        let turn: ProcessAction = known.obstacle(.resume, [row.id]) == nil ? .resume : .suspend
        let restart: [ProcessAction] = known.obstacle(.restart, [row.id]) == nil ? [.restart] : []
        for action in [.end, .forceEnd, turn] + restart {
            menu.addItem(ProcessTableController.actionItem(action, [row.id], known, ask: ask))
        }
        menu.addItem(ProcessTableController.priorityItem([row.id], known, ask: ask))
        menu.addItem(.separator())
        menu.addItem(ProcessMenuItem(title: "Properties\u{2026}") { [weak self] in self?.run(nil, row, known) })
    }

    /// Fills the entry "Processes" when the list is there.
    func fill(_ menu: NSMenu) -> Task<Void, Never> {
        menu.autoenablesItems = false
        menu.addItem(Self.grey("Reading\u{2026}"))
        return Task { [weak self] in
            guard let self else { return }
            let rows = await list()
            guard !Task.isCancelled else { return }
            menu.removeAllItems()
            guard let rows else { return menu.addItem(Self.grey("The programs could not be read")) }
            let known = makeActions(), shown = Self.busiest(rows)
            known.take(rows, [])
            icons.use(points: 16)
            for row in shown {
                let item = NSMenuItem(title: "\(row.shownName) (\(row.id.pid))", action: nil, keyEquivalent: "")
                item.image = icons.image(for: row.path)
                item.submenu = ProcessMenuBarProgramMenu { [weak self] in self?.fill($0, row, known) }
                menu.addItem(item)
            }
            icons.onCome = { [weak self, weak menu] in
                guard let self, let menu, menu.items.count == shown.count else { return }
                for (item, row) in zip(menu.items, shown) { item.image = icons.image(for: row.path) }
            }
        }
    }

    static func grey(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}

/// Its entries ask macOS about the program, so they are made when it opens, not for all 15.
final class ProcessMenuBarProgramMenu: NSMenu, NSMenuDelegate {
    private let make: (NSMenu) -> Void
    init(_ make: @escaping (NSMenu) -> Void) {
        self.make = make
        super.init(title: "")
        autoenablesItems = false
        delegate = self
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        make(menu)
    }
}

extension ProcessMenuBar {
    /// The menu of the right click. Whether the window shows is looked up now.
    func menu() -> NSMenu {
        let menu = NSMenu(), programs = programs
        menu.autoenablesItems = false
        let isShown = programs.isShown()
        menu.addItem(ProcessMenuItem(title: "\(isShown ? "Hide" : "Show") \(Self.title)") { isShown ? programs.hide() : programs.show() })
        menu.addItem(ProcessMenuItem(title: "System Information") { programs.openSystem() })
        menu.addItem(.separator())
        let list = NSMenuItem(title: "Processes", action: nil, keyEquivalent: ""), below = NSMenu()
        list.submenu = below
        menu.addItem(list)
        _ = programs.fill(below)
        let meters = NSMenuItem(title: "Meters", action: nil, keyEquivalent: "")
        meters.submenu = metersMenu()
        menu.addItem(meters)
        menu.addItem(.separator())
        menu.addItem(ProcessMenuItem(title: "\(Self.title) Settings\u{2026}") { programs.openSettings() })
        return menu
    }

    private func metersMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for meter in ProcessMenuBarMeter.all {
            if meter.form == .graph, meter.kind != .cpu { menu.addItem(.separator()) }
            let item = ProcessMenuItem(title: meter.title) { [weak self] in self?.change { $0.toggle(meter) } }
            item.state = choice.meters.contains(meter) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let icon = ProcessMenuItem(title: "Only an Icon") { [weak self] in self?.change { $0.meters = [] } }
        icon.state = choice.meters.isEmpty ? .on : .off
        menu.addItem(icon)
        return menu
    }
}
