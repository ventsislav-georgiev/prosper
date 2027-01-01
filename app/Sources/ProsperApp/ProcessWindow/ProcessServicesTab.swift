import AppKit
import Combine
import ProsperEngineKernel
import ServiceManagement
import StatsCore
import SwiftUI

// #3148: the tab Services: the background jobs of launchd. Nothing here starts, stops or changes one: ProcessServiceActions does.

/// The raw value is what is stored.
enum ServiceColumn: String, CaseIterable, Sendable {
    case name, pid, display, type, status, start, program, command, exit, user, date, plist, wakes, signer

    static let all: [PlainListColumn] = allCases.map(\.column)
    static let usual = PlainListLayout.Sort(column: name.rawValue, ascending: true)

    private var column: PlainListColumn {
        switch self {
        case .name: PlainListColumn(id: rawValue, title: "Name", hint: "The label of the job, by which launchd knows it.", width: 180, isWide: true, isCutInMiddle: true)
        case .pid: PlainListColumn(id: rawValue, title: "PID", hint: "The number of its process, while it runs.", width: 60, isRight: true)
        case .display: PlainListColumn(id: rawValue, title: "Display name", hint: "The app it belongs to, or the name of its program.", width: 110, isWide: true)
        case .type: PlainListColumn(id: rawValue, title: "Type", hint: "An agent runs for a person who is logged in, a daemon for the whole Mac. Login items belong to apps.", width: 158)
        case .status: PlainListColumn(id: rawValue, title: "Status", hint: "Whether it runs now.", width: 86)
        case .start: PlainListColumn(id: rawValue, title: "Start type", hint: "When macOS starts it; of a login item, whether it is on.", width: 142)
        case .program: PlainListColumn(id: rawValue, title: "Program", hint: "The file that runs.", width: 260, isUsual: false, isCutInMiddle: true)
        case .command: PlainListColumn(id: rawValue, title: "Command line", hint: "The program with its arguments. What may be a secret is hidden.", width: 260, isUsual: false)
        case .exit: PlainListColumn(id: rawValue, title: "Last exit", hint: "How its last run ended. 0 means without an error.", width: 130, isUsual: false)
        case .user: PlainListColumn(id: rawValue, title: "User", hint: "Whose rights it runs with.", width: 110, isUsual: false)
        case .date: PlainListColumn(id: rawValue, title: "Plist date", hint: "When its property list was last changed.", width: 150, isUsual: false)
        case .plist: PlainListColumn(id: rawValue, title: "Plist", hint: "The property list that describes it.", width: 260, isUsual: false, isCutInMiddle: true)
        case .wakes: PlainListColumn(id: rawValue, title: "Wakes on", hint: "What makes macOS start it.", width: 150, isUsual: false)
        case .signer: PlainListColumn(id: rawValue, title: "Signed by", hint: "Whose signature is on the file of its program. A red row: the program is not there, not signed, or its signature is not valid.", width: 170)
        }
    }
}

/// The raw value is what is stored.
enum ServiceOption: String, CaseIterable, Sendable {
    case hideApple, hideSecrets, hideItems

    static let all: [PlainListOption] = [
        PlainListOption(id: hideApple.rawValue, title: "Hide Apple's Services", hint: "Leaves out the services that are part of macOS.", isUsual: true),
        PlainListOption(id: hideItems.rawValue, title: "Hide Login Items of Apps", hint: "Leaves out the login items and background items that are no service of launchd."),
        PlainListOption(id: hideSecrets.rawValue, title: "Hide Arguments That May Be Secret", hint: "Shows \"Hidden\" in the column Command line for passwords, keys and tokens, as far as their names say so.", isUsual: true),
    ]
}

/// #3370: how the list is grouped. The raw value of a grouping is the column that it goes by; its words are the groups.
enum ServiceGrouping: String, CaseIterable, Sendable {
    case none, start, type

    var column: String? { self == .none ? nil : rawValue }
    var title: String {
        switch self {
        case .none: "None"
        case .start: "Start Type"
        case .type: "Type"
        }
    }
    var hint: String {
        switch self {
        case .none: "One list of all services"
        case .start: "Services that macOS starts in the same way stand together. A click on a column sorts inside each group"
        case .type: "Services of the same type stand together, agents apart from daemons. A click on a column sorts inside each group"
        }
    }
}

/// A command line on one line, with the rule of the Environment page for what may be a secret. It hides rather too much.
struct ServiceCommand: Equatable {
    var text = "", maySecret = false
    static let hidden = "Hidden"

    init(_ arguments: [String], hides: Bool) {
        var before = "", parts: [String] = []
        for (n, argument) in arguments.enumerated() {
            let shown = ProcessGeneralContent.line(argument)
            defer { before = argument }
            guard n > 0 ? Self.isSecret(argument, after: before) : ProcessSecret.hasPassword(argument) else { parts.append(shown); continue }
            maySecret = true
            guard hides else { parts.append(shown); continue }
            // "--token=..." and "--token:..." still say what is hidden.
            let name = argument.firstIndex { $0 == "=" || $0 == ":" }.map { argument[...$0] } ?? ""
            parts.append((name.hasPrefix("-") && !name.contains(where: \.isWhitespace) ? ProcessGeneralContent.line(String(name)) : "") + Self.hidden)
        }
        text = parts.joined(separator: " ")
    }

    private static func isSecret(_ argument: String, after before: String) -> Bool {
        if ProcessSecret.isValue(argument, after: before) || ProcessSecret.hasSwitch(argument) { return true }
        guard argument.contains(where: { $0 == "=" || $0 == ":" || $0.isWhitespace }) else { return false }
        return ProcessSecret(argument, argument) != nil
    }
}

extension LaunchJob {
    var shownLabel: String { ProcessEnvironmentLine.cut(ProcessText.shown(label), ProcessEnvironmentLine.mostInCell) }

    var displayName: String? {
        program.map { program in
            let app = ProcessBundle.app(around: program).map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            return ProcessText.shown(app ?? (program as NSString).lastPathComponent)
        }
    }

    var type: (text: String, hint: String) {
        switch (plist?.place, domain) {
        case (.own, _): ("Agent (user)", "It runs only for you, while you are logged in.")
        case (.agents, _), (.appleAgents, _): ("Agent (all)", "It runs for each person who is logged in.")
        case (.daemons, _), (.appleDaemons, _): ("Daemon (all)", "It runs for the whole Mac, also when nobody is logged in.")
        case (nil, .user): ("Agent", "It runs for you. It has no property list in the usual folders: an app or macOS has registered it.")
        case (nil, .system): ("Daemon", "It runs for the whole Mac. It has no property list in the usual folders: an app or macOS has registered it.")
        }
    }

    private static let notTold = "macOS did not tell whether it runs."

    var status: PlainListCell {
        switch state {
        case .running(let pid): return PlainListCell("Running", 0, hint: "It runs now, as process \(pid).")
        case .stopped:
            let last: String? = switch exit {
            case .code(let code) where code != 0: "Its last run ended with the exit code \(code)."
            case .signal(let signal): "Its last run was ended by the signal \(signal)."
            default: nil
            }
            return PlainListCell("Stopped", 1, hint: ["macOS knows it, and it does not run now.", last].compactMap { $0 }.joined(separator: " "))
        case .notLoaded: return PlainListCell("Not loaded", 2, hint: domain == .user ? "macOS has not loaded it for you: it is disabled, or for another kind of session." : "macOS has not loaded it: it is disabled, or not for this Mac.")
        case .notTold: return PlainListCell(unknown: Self.notTold)
        }
    }

    var startCell: PlainListCell {
        let atStart = domain == .user ? "At login" : "At start"
        // Said by hand it counts more than the property list, so the list alone is not the whole truth.
        let doubt = isDisabled == nil ? " Whether it is disabled was not told." : disabledRead.map { " Whether it is disabled was last told at \($0.formatted(date: .omitted, time: .standard))." } ?? ""
        switch start {
        case .always: return PlainListCell("Always kept running", 0, hint: "macOS starts it again whenever it ends." + doubt)
        case .atStart:
            let again = if case .sometimes = plist?.keepAlive { " Under some conditions it is started again." } else { "" }
            return PlainListCell(atStart, 1, hint: (domain == .user ? "It starts when you log in." : "It starts with the Mac.") + again + doubt)
        case .schedule: return PlainListCell("On a schedule", 2, hint: (wakeWords.first?.detail ?? "") + doubt)
        case .onDemand: return PlainListCell("On demand", 3, hint: "macOS starts it when something needs it. The column Wakes on says what." + doubt)
        case .disabled: return PlainListCell("Disabled", 4, hint: "macOS does not start it." + doubt)
        case .notTold: return PlainListCell(unknown: "It is not told when it starts.")
        }
    }

    var wakeWords: [(word: String, detail: String)] {
        guard let plist else { return [] }
        func list(_ names: [String]) -> String {
            let shown = names.prefix(5).map { ProcessEnvironmentLine.cut(ProcessText.shown($0), 200) }.joined(separator: ", ")
            return names.count > 5 ? shown + " and \((names.count - 5).formatted()) more" : shown
        }
        var all: [(String, String)] = []
        if let interval = plist.interval { all.append(("Time", "Every \(ServiceContent.seconds(interval)).")) }
        if plist.times > 0 {
            let times = plist.times == 1 ? "At a time of the calendar." : "At \(plist.times.formatted()) times of the calendar."
            if plist.interval == nil { all.append(("Time", times)) } else { all[0].1 += " " + times }
        }
        if !(plist.watched + plist.queues).isEmpty { all.append(("Folder", "A change in: \(list(plist.watched + plist.queues)).")) }
        if !plist.sockets.isEmpty { all.append(("Socket", "A connection to: \(list(plist.sockets)).")) }
        if !plist.machNames.isEmpty { all.append(("Mach name", "A message to: \(list(plist.machNames)).")) }
        if plist.hasEvents { all.append(("Event", "An event of macOS, such as a device that is plugged in.")) }
        return all
    }

    /// What is odd about it, a line for each.
    var notes: [String] {
        var all: [String] = []
        switch plist?.problem {
        case .unreadable: all.append("Its property list cannot be read.")
        case .notDictionary: all.append("Its property list is not a description of a job.")
        case .tooLarge: all.append("Its property list is larger than 1 MB, so it was not read.")
        case .link: all.append("Its property list is a link, which Prosper does not follow.")
        case .noLabel: all.append("Its property list has no label; this is the name of the file.")
        case nil: if let plist, plist.label != plist.file { all.append("Its file has another name: \(ProcessText.shown(plist.file)).plist") }
        }
        if let twin { all.append("Another file has the same label, and macOS loads only one of them: \(ProcessText.shown(twin))") }
        if plist?.isProgramMissing == true { all.append("Its program is not there: \(ProcessText.shown(program ?? ""))") }
        return all
    }
}

extension ServiceColumn {
    func cell(_ job: LaunchJob, _ command: ServiceCommand, _ signer: LaunchSigner? = nil) -> PlainListCell {
        func long(_ text: String, hint: String? = nil) -> PlainListCell {
            let text = ProcessText.shown(text), short = ProcessEnvironmentLine.cut(text, ProcessEnvironmentLine.mostInCell)
            var cell = PlainListCell(short, hint: hint ?? ProcessEnvironmentLine.cut(text, ProcessEnvironmentLine.mostInHint))
            if short != text { cell.whole = text }
            return cell
        }
        let noPlist = "It has no property list in the usual folders."
        // An unreadable list says nothing of these.
        let unread = job.plist?.problem != nil && job.plist?.problem != .noLabel
        switch self {
        case .name:
            // #3236: why the row is red; of a program that is not there the notes can say it already, with its path.
            let fault = job.plist?.isProgramMissing == true ? nil : signer?.fault?.line
            return long(job.label, hint: ([ProcessEnvironmentLine.cut(ProcessText.shown(job.label), ProcessEnvironmentLine.mostInHint)] + job.notes + [fault].compactMap { $0 }).joined(separator: "\n"))
        case .pid:
            guard case .running(let pid) = job.state else { return job.state == .notTold ? job.status : PlainListCell(none: "It does not run.") }
            return PlainListCell(String(pid), Double(pid))
        case .display: return job.displayName.map { long($0) } ?? PlainListCell(unknown: "Its program is not told.")
        case .type: return PlainListCell(job.type.text, hint: job.type.hint)
        case .status: return job.status
        case .start: return job.startCell
        case .program: return job.program.map { long($0, hint: job.plist?.isProgramMissing == true ? "This file is not there." : nil) } ?? PlainListCell(unknown: "Its program is not told.")
        case .command:
            let text = command.text.isEmpty ? job.program.map { ServiceCommand([$0], hides: false).text } ?? "" : command.text
            return text.isEmpty ? PlainListCell(unknown: "Its command line is not told.") : long(text)
        case .exit:
            switch job.exit {
            case .code(let code): return PlainListCell(String(code), Double(code), hint: code == 0 ? "It ended without an error, or has not run yet." : "Its last run ended with this exit code.")
            case .signal(let signal): return PlainListCell("Signal \(signal)", 1_000 + Double(signal), hint: signal == 9 ? "Its last run was ended by force, often by macOS to free memory." : "Its last run was ended by this signal.")
            case nil: return job.state == .notLoaded ? PlainListCell(none: "macOS has not loaded it.") : PlainListCell(unknown: "macOS did not tell it.")
            }
        case .user:
            if let user = job.plist?.user { return long(user) }
            guard job.plist != nil, !unread else { return PlainListCell(unknown: "It is not told whose rights it has.") }
            return job.domain == .user ? PlainListCell(ProcessText.shown(NSUserName()), hint: "An agent runs as the person who is logged in.") : PlainListCell("root", hint: "A daemon that names no user runs as root.")
        case .date: return job.plist?.date.map { PlainListCell($0.formatted(date: .abbreviated, time: .shortened), $0.timeIntervalSince1970) } ?? PlainListCell(unknown: job.plist == nil ? noPlist : "The date is not told.")
        case .plist: return job.plist.map { long($0.path) } ?? PlainListCell(unknown: noPlist)
        case .wakes:
            guard job.plist != nil, !unread else { return PlainListCell(unknown: job.plist == nil ? noPlist : "Its property list was not read.") }
            let words = job.wakeWords
            return words.isEmpty ? PlainListCell(none: "Its property list names nothing.") : PlainListCell(words.map(\.word).joined(separator: ", "), hint: words.map(\.detail).joined(separator: "\n"))
        case .signer: return job.signerCell(signer)
        }
    }
}

/// What the status bar says of the services.
struct ServiceTotals: Equatable, Sendable {
    var others = 0, othersRunning = 0, apples = 0, applesRunning = 0
    /// #3651: login items with a row of their own; they are no services.
    var items = 0
    var isRunningTold = true
    var hint = ""

    /// `length` 0 is the longest.
    func text(hidesApple: Bool, length: Int = 0) -> String {
        let count = hidesApple ? others : others + apples, running = hidesApple ? othersRunning : othersRunning + applesRunning
        var parts = ["\(count.formatted()) \(count == 1 ? "service" : "services")"]
        if length < 2 { parts.append(isRunningTold ? "\(running.formatted()) running" : "running not told") }
        if length < 1, hidesApple, apples > 0 { parts.append("\(apples.formatted()) of Apple hidden") }
        return parts.joined(separator: ", ")
    }
}

/// One reading as rows; made off the main thread.
struct ServiceRows: Sendable {
    struct Files: Sendable { let plist: String?, program: String? }
    var rows: [PlainListRow] = [], files: [String: Files] = [:], totals = ServiceTotals()
    /// #3149: what the menu is about.
    var jobs: [String: LaunchJob] = [:]
    /// #3651: by the row: those with a row of their own, and those that are a job.
    var items: [String: LoginItem] = [:]

    /// `work`: the job that an action is at work on, and the word for it. `signers`: what is known by now, by the file.
    init(_ reading: LaunchReading, hidesSecrets: Bool, work: (id: String, word: String)? = nil, signers: [String: LaunchSigner] = [:], items found: LoginItemReading? = nil) {
        for job in reading.jobs {
            let command = ServiceCommand(job.arguments, hides: hidesSecrets)
            let signer = job.signer(in: signers), fault = signer?.fault
            var cells = ServiceColumn.allCases.map { $0.cell(job, command, signer) }
            let isRunning = if case .running = job.state { true } else { false }
            // As in the original: grey is what is disabled or does not run.
            let isGrey = job.state == .stopped || job.state == .notLoaded || job.isDisabled == true
            if isGrey { for n in cells.indices { cells[n].isDim = true } }
            var status = job.status
            if let work, work.id == job.id, let place = ServiceColumn.allCases.firstIndex(of: .status) {
                status = PlainListCell(work.word, -1, hint: "Prosper waits for what macOS says of it.")
                cells[place] = status
            }
            let start = job.startCell, isMissing = signer == .missing
            let spoken = [job.shownLabel, status.order == .unknown ? "status not told" : status.text, start.order == .unknown ? "start type not told" : start.text]
                + (fault.map { [$0.spoken] } ?? [])
            // "running" finds what runs, and not what is "Always kept running".
            let words = zip(ServiceColumn.allCases, cells).compactMap { column, cell in
                cell.order == .unknown ? nil : column == .start && job.start == .always ? "always kept" : cell.whole ?? cell.text
            }.joined(separator: "\n")
            var row = PlainListRow(id: job.id, cells: cells, spoken: spoken.joined(separator: ", "), kind: signer?.isBad == true ? .unsigned : nil, words: words)
            if job.isApple { row.option = ServiceOption.hideApple.rawValue }
            row.canOpen = true          // #3155: its Properties
            (row.program, row.holdsSecret) = (job.program, command.maySecret)
            if command.maySecret, !hidesSecrets { row.secretColumn = ServiceColumn.command.rawValue }
            rows.append(row)
            jobs[job.id] = job
            files[job.id] = Files(plist: job.plist?.path, program: isMissing ? nil : job.program.flatMap { $0.hasPrefix("/") ? $0 : nil })
            if job.isApple {
                totals.apples += 1
                if isRunning { totals.applesRunning += 1 }
            } else {
                totals.others += 1
                if isRunning { totals.othersRunning += 1 }
            }
        }
        let split = found?.joined(reading.jobs)
        items = split?.ofJobs ?? [:]
        for item in split?.others ?? [] {
            rows.append(item.row)
            items[item.rowID] = item
            files[item.rowID] = Files(plist: item.plist, program: item.program)
        }
        totals.items = split?.others.count ?? 0
        totals.isRunningTold = reading.untold.isEmpty
        totals.hint = (["All services in the list, also those a search hides."]
            + (totals.apples > 0 ? ["\(totals.apples.formatted()) are part of macOS; the View menu shows or hides them."] : [])
            + (reading.apps > 0 ? ["\(reading.apps.formatted()) open \(reading.apps == 1 ? "app stands" : "apps stand") only in Processes."] : [])
            + (reading.untold.isEmpty ? [] : ["macOS did not tell which \(reading.untold.count == 2 ? "services" : reading.untold.contains(.user) ? "agents" : "daemons") run."])
            + (totals.items > 0 ? ["\(totals.items.formatted()) login items and background items of apps are in the list too."] : [])
            + (found?.problem.map { [$0.line] } ?? [])
            + reading.unread.map { "This folder cannot be read: \(ProcessText.shown($0))" }).joined(separator: "\n")
    }
}

/// The services, read while their tab can be seen. It belongs to the window's frame; without `goLive` it has no reader.
@MainActor
final class ProcessServicesLive: ObservableObject, ProcessTabField {
    enum State: Equatable { case late, paused, given, refused }
    static let name = "Services"
    /// What runs is not asked more often.
    static let least = Duration.seconds(2)

    @Published private(set) var state = State.late
    @Published private(set) var totals = ServiceTotals()
    private(set) var list = ProcessServicesLive.list()
    var reader: LaunchJobReader?
    var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) }
    var reveal: (URL) -> Void = { _ in }
    /// #3651: nil: login items are not read.
    var itemReader: LoginItemReader?
    var openSettings: () -> Void = {}
    var openItem: (LoginItem) -> String? = { _ in nil }
    private(set) var items: [String: LoginItem] = [:]
    private var itemReading: LoginItemReading?
    /// #3149: without `goLive` it has nobody who could do anything.
    let actions = ServiceActions()
    /// #3149: an action changed something that no reading in the list has shown yet: how many times.
    private var owed = 0
    /// #3155: each answer of the reader, with the time before it was asked. The window sets these three.
    var onAnswer: ((LaunchReading, Date, ContinuousClock.Instant) -> Void)?
    var openProperties: (LaunchJob) -> String? = { _ in nil }
    /// An action is at work or over, and this tab is not seen.
    var onUnseen: () -> Void = {}
    /// #3155: a service by its id as it was read last, also when this tab has read nothing.
    var known: (String) -> LaunchJob? = { _ in nil }
    /// #3236: without `goLive` it checks nothing.
    let signers = ServiceSigners()
    private var inSight: AnyCancellable?, wasSeen = false
    /// The last answer of the reader, for the rows that are made again when signers come; and some came while rows were made.
    private var answered: LaunchReading?, isNewOwed = false
    /// #3155: the row to choose when the next reading is there.
    private var wanted: LaunchJob?

    private weak var model: ProcessInspectorModel?
    private var watch: AnyCancellable?
    private var refresh = ProcessRefreshState(), files: [String: ServiceRows.Files] = [:]
    /// #3149
    private(set) var jobs: [String: LaunchJob] = [:]
    private var reading: Task<Void, Never>?, waiting: Task<Void, Never>?
    /// On screen and not paused at the last look; and the open tab, seen or not.
    private var wasOn = false, wasChosen = false, isStarted = false
    /// Asked for while a reading runs: one more follows it.
    private var isAsked = false, isFullAsked = false
    /// The rows on screen are not those of the reader's last answer.
    private var isOwed = true

    private static func list(_ layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }) -> PlainList {
        let list = PlainList(name: "services", columns: ServiceColumn.all, usual: ServiceColumn.usual, isMarking: true, options: ServiceOption.all, layout: layout, keep: keep)
        list.hiddenWords = "of Apple"
        (list.groupColumns, list.rowWords) = (ServiceGrouping.allCases.compactMap(\.column), ("service", "services"))
        list.warning = (ServiceColumn.command.rawValue, "This file will hold the arguments of the programs, which can contain passwords.")
        return list
    }

    /// This Mac, the kept columns, and Finder.
    func goLive() {
        list = Self.list(Preferences.processInspectorList("services")) { Preferences.keepProcessInspectorList("services", $0) }
        list.sets.use(.live("services"))        // #3238
        dress()
        reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        itemReader = Self.loginItems()
        openSettings = { SMAppService.openSystemSettingsLoginItems() }
        let (reader, doer) = Self.live()
        self.reader = reader
        actions.doer = doer
        signers.store = .live
    }

    private static weak var liveReader: LaunchJobReader?
    private static weak var liveDoer: LaunchDoer?
    /// #3155: the one doer of this app, and its reader, for as long as somebody has them: two actions at once never reach launchd.
    static func live() -> (reader: LaunchJobReader, doer: LaunchDoer) {
        if let liveReader, let liveDoer { return (liveReader, liveDoer) }
        let reader = newReader(), doer = LaunchDoer.live(reader)
        (liveReader, liveDoer) = (reader, doer)
        return (reader, doer)
    }

    /// #3658: the one reader of login items of this app, for the windows and for agents: the list is never read twice at once.
    /// Making it reads nothing. It goes when the extension goes off.
    static func loginItems() -> LoginItemReader {
        if let liveItems { return liveItems }
        let reader = LoginItemReader(.live)
        liveItems = reader
        return reader
    }
    static var liveItems: LoginItemReader?

    static func newReader() -> LaunchJobReader {
        let user = getuid()
        // Reading only: it prints what was enabled and disabled by hand, which no call of macOS tells.
        return LaunchJobReader(.live(home: NSHomeDirectory()) { domain in
            let answer = await ProcessRun.run(argv: ["/bin/launchctl", "print-disabled", domain == .user ? "gui/\(user)" : "system"], cwd: URL(fileURLWithPath: "/"), timeout: 3, maxBytes: 1 << 18)
            return answer.ok && !answer.truncated ? answer.stdout : nil
        })
    }

    /// Before the window has its views: the list looks at `main` when its view is made.
    func join(_ model: ProcessInspectorModel) {
        self.model = model
        dress()
    }

    private func dress() {
        actions.announce = { [weak model] in model?.announce($0) }
        actions.giveKeys = { [weak model] in model?.focusTable?(false) }
        actions.goTo = { [weak model] pid in
            guard let model else { return "the window is closed" }
            return model.goToProgram(pid)       // #3231: nil is an answer: it is shown
        }
        actions.onChange = { [weak self] in self?.redraw() }
        list.onOption = { [weak self] in
            self?.isOwed = true
            self?.ask(isFull: false)
        }
        list.focusField = { [weak model] in model?.find() }
        var main = PlainList.Main(iconColumn: ServiceColumn.name.rawValue, icons: ProcessIcons())
        main.onRefresh = { [weak self, weak model] in if model?.isAsking == false { self?.ask(isFull: true) } }
        main.onPause = { [weak model] in if model?.isAsking == false { model?.togglePause() } }
        main.onTab = { [weak model] in model?.tab(from: .table, back: $0) ?? false }
        main.onTable = { [weak model] focus in model?.focusTable = focus }
        main.entries = { [weak self] rows in self.map { live in [nil] + live.entries(rows) } ?? [] }
        list.opening = (ServiceMenu.properties, ServiceMenu.propertiesHint, { [weak self, weak model] row in
            guard let self, model?.isAsking == false, let why = jobs[row.id].map(openProperties) ?? items[row.id].map(openItem), let why else { return }
            actions.tell(row.id, why)
        })
        main.onEscape = { [weak self] in self?.actions.cancel() ?? false }
        main.acts = [("Show Plist in Finder", "The property list that describes the service", { [weak self] in self?.files[$0.id]?.plist != nil }, { [weak self] in self?.show($0, \.plist) }),
                     ("Show Program in Finder", "The file that runs", { [weak self] in self?.files[$0.id]?.program != nil }, { [weak self] in self?.show($0, \.program) })]
        list.main = main
        model?.choice.host(list.sets)       // #3238
    }

    func start() {
        isStarted = true
        signers.isSeen = { [weak self] in self?.isSeen == true }
        signers.paths = { [weak self] in
            guard let self else { return [] }
            // #3489: a search can be for a signer, and nobody has read those in closed groups yet.
            let rows = list.visible + (list.isFiltered ? list.inClosedGroups : [])
            return rows.compactMap { self.jobs[$0.id] }.filter { $0.plist?.isProgramMissing != true }.compactMap(\.signedPath)
        }
        signers.onNew = { [weak self] in self?.remake() }
        inSight = list.$visible.sink { [weak self] _ in self?.signers.check() }
        watch = model?.$refresh.sink { [weak self] in
            self?.refresh = $0          // the model has it only after this
            self?.look()
        }
    }

    /// #3651: nothing can be done to a login item here, so its menu has only the way to System Settings.
    private func entries(_ rows: [PlainListRow]) -> [PlainList.Main.Entry?] {
        let chosen = rows.compactMap { jobs[$0.id] }, hasItem = rows.contains { items[$0.id] != nil }
        let settings = PlainList.Main.Entry(title: LoginItemWords.settings, hint: LoginItemWords.settingsHint, isEnabled: true) { [weak self] in self?.openSettings() }
        return (chosen.isEmpty && hasItem ? [] : actions.entries(chosen)) + (hasItem ? [settings] : [])
    }

    private func show(_ row: PlainListRow, _ file: KeyPath<ServiceRows.Files, String?>) {
        if let path = files[row.id]?[keyPath: file] { reveal(URL(fileURLWithPath: path)) }
    }

    /// #3149: the word of an action came or went, or it is over. Also while paused; a tab that is not seen has it when it is.
    private func redraw() {
        isOwed = true
        owed += 1
        if isSeen { ask(isFull: true) } else { onUnseen() }
    }

    /// #3155: from a process to its service: this tab with its row chosen. A search or an option that hides it stays, and is
    /// named. nil: it is shown, or will be with the next reading.
    func goTo(_ job: LaunchJob) -> String? {
        guard isStarted, let model, !model.isAsking else { return "Go to Service is not possible while a question is open" }
        if list.rows.contains(where: { $0.id == job.id }) { return choose(job) }
        wanted = job
        model.frame.change { $0.tab = Self.name }
        ask(isFull: true)
        return nil
    }

    private func choose(_ job: LaunchJob) -> String? {
        guard let row = list.rows.first(where: { $0.id == job.id }) else { return "this service is not in the list any more" }
        if row.option.map(list.isOn) == true { return "the View menu hides Apple's services in the tab Services" }
        list.openGroups(of: [job.id])
        guard list.visible.contains(where: { $0.id == job.id }) else { return "the search in the tab Services hides it" }
        list.place = nil                // where the list was when its tab was left
        list.select(job.id)
        model?.frame.change { $0.tab = Self.name }
        // The table of the tab is made and laid out a moment later.
        let id = job.id
        DispatchQueue.main.async { [weak list] in if let list, list.selection == [id] { list.select(id) } }
        model?.announce("\(job.shownLabel), in the tab Services")
        return nil
    }

    func stop() {
        actions.stop()
        signers.stop()
        (inSight, answered, wasSeen, isNewOwed) = (nil, nil, false, false)
        for running in [reading, waiting] { running?.cancel() }
        (reading, waiting, watch, model, reader) = (nil, nil, nil, nil, nil)
        (itemReader, itemReading, items, openSettings, openItem) = (nil, nil, [:], {}, { _ in nil })     // #3651
        (list.main, list.focusField, list.focusTable, list.onOption, list.opening) = (nil, nil, nil, nil, nil)
        list.sets.stop()
        (onAnswer, openProperties, onUnseen, known, wanted) = (nil, { _ in nil }, {}, { _ in nil }, nil)
        list.empty()
        (files, jobs, reveal, wasOn, wasChosen, isStarted, owed) = ([:], [:], { _ in }, false, false, false, 0)
    }

    /// The tab is chosen and its window can be seen.
    var isSeen: Bool { isStarted && model.map { $0.frame.isOnServices && !$0.isCovered } == true }
    var isReading: Bool { reading != nil }

    /// The tab, the cover, the pause or the interval changed.
    func look() {
        let isOn = isSeen && !refresh.isPaused, isChosen = model?.frame.isOnServices ?? false, isOpened = isChosen && !wasChosen
        defer { (wasOn, wasChosen) = (isOn, isChosen) }
        if isSeen != wasSeen {
            wasSeen.toggle()
            if wasSeen { signers.check() } else { signers.rest() }
        }
        guard isOn else {
            waiting?.cancel()
            waiting = nil
            if wasOn { list.rest() }
            if isSeen, state == .late, reading == nil { state = .paused }
            // Also while one from before is on its way: the next comes after it.
            if isSeen, owed > 0, state != .paused { ask(isFull: true) }
            return
        }
        if !wasOn { ask(isFull: isOpened) } else if waiting != nil { wait() }
    }

    /// One reading, also while paused, and never two at once.
    func ask(isFull: Bool) {
        guard isSeen, let reader else { return }
        let isFull = isFull || owed > 0, owes = owed, itemReader = itemReader
        guard reading == nil else {
            (isAsked, isFullAsked) = (true, isFullAsked || isFull)
            return
        }
        waiting?.cancel()
        waiting = nil
        if state == .paused { state = .late }
        reading = Task { [weak self] in
            let began = Date(), at = ContinuousClock.now, answer = await reader.read(isFull: isFull), found = await itemReader?.read()
            if Task.isCancelled { return }
            self?.take(found)
            self?.onAnswer?(answer.reading, began, at)
            if self?.begin(answer) == true { await self?.make(answer.reading, owes) }
            if Task.isCancelled { return }
            if isFull {                 // the files are looked at again, also when nothing else is new
                self?.signers.renew()
                self?.signers.check()
            }
            self?.end()
        }
    }

    private func take(_ found: LoginItemReading?) {
        guard found != itemReading else { return }
        (itemReading, isOwed) = (found, true)
    }

    /// The rows of this reading with all that is known now, beside the main thread.
    private func make(_ reading: LaunchReading, _ owes: Int?) async {
        isNewOwed = false
        let hides = list.isOn(ServiceOption.hideSecrets.rawValue), off = model?.coloursOff ?? [], past = list.past()
        let work = actions.work.map { (id: $0.job.id, word: $0.action.now) }, known = signers.known, found = itemReading
        let (rows, new) = await ProcessDetailWork.kernel { () -> (ServiceRows, PlainListMade) in
            let rows = ServiceRows(reading, hidesSecrets: hides, work: work, signers: known, items: found)
            return (rows, past.made(rows.rows, at: 0, longest: .infinity, off: off))
        }
        guard isStarted, !Task.isCancelled else { return }
        take(rows, new, isRefused: reading.isRefused, owes)
    }

    /// #3236: signers came: the same reading once more, without a word to launchd. In the line of the readings, so that older
    /// rows never come last; the time of the next reading stays.
    private func remake() {
        guard isSeen, let answered else { return }
        guard reading == nil else { return isNewOwed = true }
        reading = Task { [weak self] in
            await self?.make(answered, nil)
            if !Task.isCancelled { self?.end() }
        }
    }

    /// false: the tab is not seen any more, and the answer is dropped; or there is nothing new in it.
    private func begin(_ answer: (reading: LaunchReading, isSame: Bool)) -> Bool {
        guard isSeen, isOwed || !answer.isSame else {
            isOwed = isOwed || !answer.isSame
            return false
        }
        isOwed = false                  // an action or an option that is turned from here on owes the next reading
        answered = answer.reading
        return true
    }

    /// `owes` nil: no new reading.
    private func take(_ rows: ServiceRows, _ made: PlainListMade, isRefused: Bool, _ owes: Int?) {
        guard isSeen else { return isOwed = true }
        if owes == owed { owed = 0 }
        signers.keep(Set(rows.jobs.values.compactMap(\.signedPath)))
        jobs = rows.jobs
        items = rows.items
        files = rows.files
        list.take(made)
        if totals != rows.totals { totals = rows.totals }
        let now = isRefused ? State.refused : .given
        if state != now { state = now }
        guard let job = wanted else { return }
        wanted = nil
        if let why = choose(job) { actions.tell(job.id, "\(job.shownLabel): \(why)") }
    }

    private func end() {
        reading = nil
        let again = (isAsked, isFullAsked)
        (isAsked, isFullAsked) = (false, false)
        if again.0 { ask(isFull: again.1) }
        if reading == nil, isSeen, !refresh.isPaused, waiting == nil { wait() }
        if reading == nil, isNewOwed { remake() }
    }

    private func wait() {
        waiting?.cancel()
        let time = max(refresh.interval.time, Self.least), pause = pause
        waiting = Task { [weak self] in
            do { try await pause(time) } catch { return }
            guard !Task.isCancelled, let self else { return }
            waiting = nil
            ask(isFull: false)
        }
    }

    // MARK: words

    var hidesApple: Bool { list.isOn(ServiceOption.hideApple.rawValue) }
    /// In place of the rows.
    var instead: String? {
        switch state {
        case .late: PlainListRefresh.reading
        case .paused: "Paused. Refresh (\u{2318}R) reads the services once."
        case .refused: "macOS did not tell the services. Refresh (\u{2318}R) tries again."
        case .given: totals.others + totals.apples + totals.items == 0 ? "There are no services to display." : nil
        }
    }
    func field(length: Int) -> ProcessStatusBar.Field {
        guard state == .given else { return .init(id: "services", text: "Services: \(ProcessCellContent.dash)", tip: instead ?? "") }
        return .init(id: "services", text: totals.text(hidesApple: hidesApple, length: length), tip: totals.hint)
    }
}

// MARK: - Views

extension ProcessInspectorModel {
    /// A tab went, and the keys were in its list or its search field: the list of the other one is there a moment later.
    func keysToTheOpenTab() {
        DispatchQueue.main.async { [weak self] in if self?.isAsking == false { self?.focusTable?(false) } }
    }
}

struct ProcessServicesTab: View {
    @ObservedObject var live: ProcessServicesLive
    let model: ProcessInspectorModel

    var body: some View {
        PlainListView(list: live.list, instead: live.instead, status: "", isBare: true)
            .onDisappear { [weak model] in model?.keysToTheOpenTab() }
    }
}

/// The search field while Services is shown. It is the list's filter, so the search of Processes keeps its text.
struct ServiceSearchField: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: ProcessInspectorModel
    @ObservedObject var list: PlainList
    var words = Words.services
    nonisolated static let placeholder = "Search name, program, status or pid"

    /// #3374: what it says on each tab.
    struct Words {
        let placeholder: String, spoken: String, hint: String
        static let services = Words(placeholder: ServiceSearchField.placeholder, spoken: "Search services",
                                    hint: "Shows the services that have all these words, in any column (\u{2318}F). \"running\", \"stopped\" and \"disabled\" work too.")
        static let network = Words(placeholder: "Search name, address, port or pid", spoken: "Search connections",
                                   hint: "Shows the connections that have all these words, in any column (\u{2318}F).")
        /// #3661
        static let disk = Words(placeholder: "Search name, path or pid", spoken: "Search disk activity",
                                hint: "Shows the rows that have all these words in the name, the PID or the path (\u{2318}F).")
    }

    var body: some View {
        HStack(spacing: sz(5)) {
            Image(systemName: "magnifyingglass").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).accessibilityHidden(true)
            ScaledTextField(placeholder: words.placeholder, text: Binding(get: { list.filter }, set: { list.filter = $0 }), fontSize: 12, plain: true, ground: Neon.cardHi,
                            onCancel: { if !list.clearFilter() { model.leaveSearch() } }, onDown: { model.focusTable?(true) },
                            onTab: { model.tab(from: .search, back: $0) },
                            onMake: { [weak model = model] field in
                                field.setAccessibilityLabel(words.spoken)
                                model?.choice.quietField = { [weak field] in field?.refusesFirstResponder = $0 }
                                model?.focusField = { [weak field] in field.map { _ = $0.window?.makeFirstResponder($0) } }
                            })
                .frame(minWidth: sz(40), maxWidth: .infinity)
                .help(words.hint)
            if !list.filter.isEmpty {
                Button { _ = list.clearFilter() } label: { Image(systemName: "xmark.circle.fill").font(Neon.font(11)) }
                    .buttonStyle(.plain).foregroundStyle(Neon.textSecondary)
                    .help("Clear Search (Esc)").accessibilityLabel("Clear search")
            }
            Button {} label: { Image(systemName: "line.3.horizontal.decrease.circle").font(Neon.font(12)) }
                .buttonStyle(.plain).foregroundStyle(Neon.textSecondary).disabled(true)
                .help("The search options are for the tab Processes").accessibilityLabel("Search options")
        }
        .padding(.horizontal, sz(6)).frame(height: sz(21))
        .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
        .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
    }
}

struct ServiceSearchStatus: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var list: PlainList

    var body: some View {
        HStack(spacing: 0) {                    // always one view, for ProcessBarLayout
            if let count = list.count { Text("\(count) shown").monospacedDigit().fixedSize() }
        }
        .font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
    }
}
