import AppKit
import StatsCore
import SwiftUI

// #3155: from a program to its services: the page Services in its window, and the menu "Service" of its row in the table.

enum ServicePageColumn: String, CaseIterable, Sendable {
    case name, status, start, type

    static let usual = PlainListLayout.Sort(column: name.rawValue, ascending: true)
    static let all: [PlainListColumn] = allCases.map { column in
        switch column {
        case .name: PlainListColumn(id: column.rawValue, title: "Name", hint: "The label of the service, by which launchd knows it.", width: 230, isWide: true, isCutInMiddle: true)
        case .status: PlainListColumn(id: column.rawValue, title: "State", hint: "Whether it runs now.", width: 86)
        case .start: PlainListColumn(id: column.rawValue, title: "When it starts", hint: "When macOS starts it.", width: 142)
        case .type: PlainListColumn(id: column.rawValue, title: "Kind", hint: "An agent runs for a person who is logged in, a daemon for the whole Mac.", width: 96)
        }
    }
    var ofTab: ServiceColumn {
        switch self {
        case .name: .name
        case .status: .status
        case .start: .start
        case .type: .type
        }
    }
}

/// The list of the page. It reads only while the page is on screen.
@MainActor
final class ServicePage: ObservableObject {
    static let name = "program.services"
    static let none = "No service runs or starts this program."
    enum State: Equatable { case late, given, refused }

    let list: PlainList
    let actions = ServiceActions()
    @Published private(set) var state = State.late
    @Published private(set) var count = 0
    /// The next reading reads the files too.
    var isDue = false
    private(set) var jobs: [String: LaunchJob] = [:]
    private var book: ServiceBook?, row: ProcessRow?, isOn = false

    init(layout: PlainListLayout, keep: @escaping (PlainListLayout) -> Void) {
        list = PlainList(name: "services", columns: ServicePageColumn.all, usual: ServicePageColumn.usual, layout: layout, keep: keep)
        list.entries = { [weak self] rows in self.map { page in page.actions.entries(rows.compactMap { page.jobs[$0.id] }) } ?? [] }
        actions.giveKeys = { [weak list] in list?.focusTable?() }
    }

    func join(_ book: ServiceBook, open: @escaping (LaunchJob) -> String?) {
        self.book = book
        list.opening = (ServiceMenu.properties, ServiceMenu.propertiesHint, { [weak self] row in
            guard let self, let job = jobs[row.id], let why = open(job) else { return }
            actions.tell(row.id, why)
        })
    }

    /// At each turn of the page. What is known already is shown at once.
    func ask(_ row: ProcessRow) {
        guard let book else { return }
        self.row = row
        if !isOn {
            isOn = true
            book.dress(actions) { ServiceBook.say($0) }
            actions.onChange = { [weak book] in book?.changed() }
            book.follow(self) { [weak self] in
                self?.take($0)
                self?.standStill()
            }
        }
        if let last = book.last { take(last) }
        book.read(isFull: isDue)
        isDue = false
        standStill()
    }

    /// #3381: the window is paused. It is asked once all the same: by Command-R, for a page that is turned to, or before the pause.
    var isPaused: () -> Bool = { false }
    /// With the last answer to that the page follows the readings of the others no longer.
    private func standStill() { if isPaused(), book?.isComing != true { rest() } }

    /// Another page, covered, or the program ended: the rows stay. An action that is at work goes on, and tells its outcome.
    func rest() {
        guard isOn else { return }
        isOn = false
        book?.leave(self)
    }

    func stop() {
        rest()
        actions.stop()
        (book, row, jobs, list.opening, list.entries) = (nil, nil, [:], nil, nil)
        list.empty()
    }

    private func take(_ reading: ServiceBook.Reading) {
        guard isOn, let row else { return }
        let found = ServiceBook.services(of: row, in: reading), none = ServiceCommand([], hides: true)
        jobs = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        list.show(found.map { job in
            let cells = ServicePageColumn.allCases.map { $0.ofTab.cell(job, none) }
            var row = PlainListRow(id: job.id, cells: cells, spoken: [job.shownLabel, cells[1].text, cells[2].text].joined(separator: ", "))
            row.canOpen = true
            return row
        })
        if count != found.count { count = found.count }
        let now = reading.isRefused ? State.refused : .given
        if state != now { state = now }
    }

    var instead: String? {
        switch state {
        case .late: PlainListRefresh.reading
        case .refused: "macOS did not tell the services. \u{2318}R tries again."
        case .given: count == 0 ? Self.none : nil
        }
    }
    var status: String { state != .given ? "" : count == 1 ? "1 service" : "\(count.formatted()) services" }
}

struct ProcessServicesPage: View {
    @ObservedObject var page: ServicePage

    var body: some View { PlainListView(list: page.list, instead: page.instead, status: page.status) }
}

// MARK: - The menu of a process

@MainActor
enum ServiceMenu {
    static let properties = "Properties\u{2026}", propertiesHint = "What macOS knows of this service, in a window of its own (Return)"

    /// What can be done from the table; the window gives them.
    struct Ways {
        let actions: ServiceActions
        /// The answer: why not, or nil.
        let goTo: (LaunchJob) -> String?, open: (LaunchJob) -> String?
        let tell: (String) -> Void
    }

    static func item(_ job: LaunchJob, _ ways: Ways) -> NSMenuItem {
        let item = NSMenuItem(title: "Service", action: nil, keyEquivalent: "")
        item.submenu = menu(job, ways)
        item.toolTip = job.shownLabel
        return item
    }

    private static func say(_ why: String?, _ ways: Ways) { if let why { ways.tell(why) } }

    private static func menu(_ job: LaunchJob, _ ways: Ways) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let goTo = ProcessMenuItem(title: "Go to Service") { say(ways.goTo(job), ways) }
        goTo.toolTip = "Show it in the tab Services"
        menu.addItem(goTo)
        let open = ProcessMenuItem(title: properties) { say(ways.open(job), ways) }
        open.toolTip = "What macOS knows of this service, in a window of its own"
        menu.addItem(open)
        menu.addItem(.separator())
        // Start, Stop, Restart: the first of the tab's own entries, up to its first line.
        for case let entry? in ways.actions.entries([job]).prefix(while: { $0 != nil }) {
            let item = ProcessMenuItem(title: entry.title, run: entry.run)
            (item.isEnabled, item.toolTip) = (entry.isEnabled, entry.hint)
            menu.addItem(item)
        }
        return menu
    }
}
