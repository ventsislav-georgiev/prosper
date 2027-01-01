import AppKit
import ProsperClipboard
import ProsperEngineKernel
import StatsCore
import SwiftUI

// #3155: what is known of one service, as texts; the last reading of all of them, for the windows of single services, the page
// Services and the menu of a process; and the model of one service's window. The views are in ProcessServiceWindow.

/// The texts of one service's window. What its file does not say has no line; what could not be read says why.
struct ServiceContent: Equatable {
    enum Act: Equatable { case program, file }
    struct Line: Equatable {
        let title: String, text: String
        var hint: String?, act: Act?
        /// The arguments: in a box of their own, and nowhere else. `text` is only how many there are.
        var isArguments = false
    }
    struct Group: Equatable {
        let title: String
        var lines: [Line]
    }
    let name: String, sentence: String
    let groups: [Group]
    /// Shown in the window only: they can hold passwords.
    let arguments: [String]
    /// The files that Finder can be asked for.
    let program: String?, file: String?

    /// #3651
    init(name: String, sentence: String, groups: [Group], arguments: [String], program: String?, file: String?) {
        (self.name, self.sentence, self.groups, self.arguments, self.program, self.file) = (name, sentence, groups, arguments, program, file)
    }

    /// `login`: what the list of login items says of it.
    init(_ job: LaunchJob, gone: Date? = nil, login: Line? = nil) {
        name = job.shownLabel
        sentence = Self.sentence(job, gone)
        let plist = job.plist, isRead = plist.map { $0.problem == nil || $0.problem == .noLabel } ?? false
        file = plist?.path
        let written = job.program, found = Self.found(job)
        program = plist?.isProgramMissing == true && found == nil ? nil : found ?? written.flatMap { $0.hasPrefix("/") ? $0 : nil }
        // The first one is the program's own name, mostly.
        let all = job.arguments, isFirstProgram = all.first != nil && all.first == written
        arguments = (isFirstProgram ? Array(all.dropFirst()) : all).map(ProcessGeneralContent.line)

        var about: [Line] = []
        func add(_ title: String, _ text: String, hint: String? = nil, _ act: Act? = nil) { about.append(Line(title: title, text: Self.short(text), hint: hint, act: act)) }
        func add(_ title: String, _ cell: PlainListCell) {
            // An empty place: there is nothing to say. A dash: its hint says why.
            guard !cell.text.isEmpty else { return }
            if cell.order == .unknown { add(title, cell.hint ?? cell.text) } else { add(title, cell.text, hint: cell.hint == cell.text ? nil : cell.hint) }
        }
        add("Kind", job.type.text, hint: job.type.hint)
        if let written, let app = ProcessBundle.app(around: found ?? written) { add("Belongs to", ((app as NSString).lastPathComponent as NSString).deletingPathExtension) }
        add("Starts", job.startCell)
        if let login { about.append(login) }
        if let written {
            let words = plist?.isInBundle == true ? "\(written) (inside its app)" : written
            add("Program", words, .program)
            if let found { add("Found at", found) } else if plist?.isProgramMissing == true { add("Found at", "Nowhere: this file is not there") }
            else if !written.hasPrefix("/") { add("Found at", "Not told: the file gives no whole path, and macOS does not say where it is") }
        } else {
            add("Program", "Not told")
        }
        if !arguments.isEmpty {
            let left = (plist?.argumentCount ?? 0) - all.count
            about.append(Line(title: "Arguments", text: arguments.count == 1 ? "1 argument" : "\(arguments.count.formatted()) arguments" + (left > 0 ? ", and \(left.formatted()) more that are not shown" : ""), isArguments: true))
        }
        let none = ServiceCommand([], hides: true)
        add("Account", ServiceColumn.user.cell(job, none))
        if let plist {
            add("File", plist.path, .file)
            add("Changed", ServiceColumn.date.cell(job, none))
        } else {
            add("File", "None in the usual folders: an app or macOS has registered it")
        }
        add("Last exit", ServiceColumn.exit.cell(job, none))
        if let names = plist?.variables, !names.isEmpty { add("Environment", "\(names.joined(separator: ", ")); values are not shown" + Self.cutWords(names)) }
        for note in job.notes { add("Note", note) }

        var groups = [Group(title: "Service", lines: about)]
        if isRead, let plist {
            groups.append(Group(title: "What Wakes It", lines: Self.wakes(plist, job.domain)))
            groups.append(Group(title: "Keeps Running", lines: Self.keeps(plist)))
        }
        self.groups = groups.filter { !$0.lines.isEmpty }
    }

    static func seconds(_ number: Int) -> String { number == 1 ? "1 second" : "\(number.formatted()) seconds" }
    private static func short(_ text: String) -> String { ProcessEnvironmentLine.cut(ProcessText.shown(text), ProcessEnvironmentLine.mostInHint) }
    private static func cutWords(_ names: [String]) -> String { names.count < LaunchPlist.mostWakes ? "" : ". The file may have more" }

    /// Where launchd says the program is, when the file does not give the whole path.
    private static func found(_ job: LaunchJob) -> String? {
        guard let path = job.loaded?.program, path.hasPrefix("/"), path != job.program else { return nil }
        return path
    }

    static func goneWords(_ gone: Date) -> String { "No longer there, seen at \(gone.formatted(date: .omitted, time: .standard)). This is what was known last." }

    static func sentence(_ job: LaunchJob, _ gone: Date?) -> String {
        if let gone { return goneWords(gone) }
        let isOff = job.isDisabled == true
        switch job.state {
        case .running(let pid): return isOff ? "Running as \(pid). Disabled: macOS does not start it again." : "Running as \(pid)"
        case .notTold: return job.status.hint ?? "Not told"
        case .stopped, .notLoaded:
            let words = job.status.hint ?? ""
            if isOff { return "Disabled. macOS does not start it." }
            // #3149: the button Stop is grey then, and says it too.
            return (job.state == .stopped ? "Stopped. " : "Not loaded. ") + words + (job.isKept && job.state == .stopped ? " macOS may start it again by itself; only Disable keeps it away." : "")
        }
    }

    // MARK: what wakes it, and what keeps it running

    private static func wakes(_ plist: LaunchPlist, _ domain: LaunchDomain) -> [Line] {
        var lines: [Line] = []
        func add(_ title: String, _ texts: [String], hint: String? = nil) {
            for text in texts { lines.append(Line(title: title, text: short(text), hint: hint)) }
            if texts.count >= LaunchPlist.mostWakes { lines.append(Line(title: title, text: "The file may have more of them")) }
        }
        if plist.runsAtLoad { add(domain == .user ? "At login" : "At start", ["As soon as macOS loads it"]) }
        if let interval = plist.interval { add("Interval", ["Every \(seconds(interval))"]) }
        add("Time", plist.calendar.map(time))
        add("Folder", plist.watched.map { "A change of \($0)" } + plist.queues.map { "Something in \($0)" })
        if plist.startsOnMount { add("Disk", ["Each time a disk is mounted"]) }
        add("Socket", plist.sockets, hint: "A connection to this socket")
        add("Mach name", plist.machNames, hint: "A message to this name")
        if plist.hasEvents { add("Event", ["An event of macOS, such as a device that is plugged in"]) }
        return lines
    }

    static let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    /// 0 and 7 are Sunday.
    static let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]

    static func time(_ time: LaunchTime) -> String {
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        func fits(_ number: Int?, _ range: ClosedRange<Int>) -> Bool { number.map(range.contains) ?? true }
        guard fits(time.minute, 0...59), fits(time.hour, 0...23), fits(time.day, 1...31), fits(time.weekday, 0...7), fits(time.month, 1...12) else {
            let parts = [("month", time.month), ("day", time.day), ("weekday", time.weekday), ("hour", time.hour), ("minute", time.minute)]
            return "A time that no calendar has: " + parts.compactMap { name, number in number.map { "\(name) \($0)" } }.joined(separator: ", ")
        }
        let clock = switch (time.hour, time.minute) {
        case let (hour?, minute?): "At \(two(hour)):\(two(minute))"
        case let (hour?, nil): "Each minute from \(two(hour)):00 to \(two(hour)):59"
        case let (nil, minute?): "Each hour at minute \(minute)"
        case (nil, nil): "Each minute"
        }
        // launchd.plist(5): with both, either one is enough.
        let days = [time.weekday.map { "on each \(Self.days[$0])" }, time.day.map { "on day \($0) of the month" }].compactMap { $0 }
        let parts: [String?] = [clock, days.isEmpty ? nil : days.joined(separator: " and "), time.month.map { "in \(months[$0 - 1])" }]
        return parts.compactMap { $0 }.joined(separator: ", ")
    }

    private static func keeps(_ plist: LaunchPlist) -> [Line] {
        var lines: [Line] = []
        func add(_ title: String, _ text: String) { lines.append(Line(title: title, text: short(text))) }
        if plist.keepAlive == .always { add("Kept alive", "Always: macOS starts it again whenever it ends") }
        if case .sometimes = plist.keepAlive, plist.rules.isEmpty { add("Kept alive", "Under conditions, and the file names none") }
        for rule in plist.rules {
            let text = switch rule {
            case .successfulExit(let yes): yes ? "Again after it ended without an error" : "Again after it ended with an error"
            case .crashed(let yes): yes ? "Again after a crash" : "Again after it ended without a crash"
            case .network(let yes): "While the network is \(yes ? "there" : "away"). macOS no longer heeds this condition"
            case .path(let path, let yes): "While this file is \(yes ? "" : "not ")there: \(path)"
            case .otherJob(let label, let yes): "While this service is \(yes ? "" : "not ")loaded: \(label)"
            case .afterFirstNeed(let yes): yes ? "Only once something has needed it" : "From the beginning, also before something needs it"
            case .other(let key): "A condition that Prosper does not know: \(key)"
            }
            add("Kept alive", text)
        }
        if let throttle = plist.throttle { add("Throttle", "At least \(seconds(throttle)) between two starts") }
        return lines
    }

    /// For Copy All. The arguments stay in the window: a clipboard is read by others.
    var text: String {
        var all = [name, sentence]
        for group in groups {
            all += ["", group.title]
            all += group.lines.map { "\($0.title): \($0.text)" + ($0.isArguments ? " (not copied: they can hold passwords)" : "") }
        }
        return all.joined(separator: "\n")
    }
}

/// #3232: the labels of the services that run, by their programs.
struct ProcessServiceLook: Sendable {
    let labels: [Int32: String], began: Date, at: ContinuousClock.Instant, isWhole: Bool

    @MainActor init(_ reading: ServiceBook.Reading) {
        labels = Dictionary(reading.jobs.compactMap { job in job.pid.map { ($0, job.label) } }, uniquingKeysWith: { first, _ in first })
        (began, at, isWhole) = (reading.began, reading.at, reading.untold.isEmpty)
    }

    /// The number of a program that started later was somebody else's when the services were read.
    func service(of row: ProcessRow) -> ProcessRowService {
        guard row.id.started <= began else { return row.parentPID == 1 ? .newer : .notListed }       // launchd starts its own
        return labels[row.id.pid].map { .label($0) } ?? (isWhole ? .notListed : .untold)
    }

    func fill(_ rows: inout [ProcessRow]) {
        for place in rows.indices { rows[place].service = service(of: rows[place]) }
    }
}

// MARK: - The last reading

/// The last reading of all services, whoever made it, and the readings that are made while the tab Services does not read.
/// One per app. Without `make` it reads nothing.
@MainActor
final class ServiceBook {
    struct Reading {
        let jobs: [LaunchJob], untold: Set<LaunchDomain>, unread: [String], isRefused: Bool
        /// Before launchd was asked: a program that started later is none of these, whatever its number is.
        let began: Date, at: ContinuousClock.Instant
    }
    /// A page asks at each of its turns; what runs is not read more often than the tab does.
    static let least = ProcessServicesLive.least

    private(set) var last: Reading?
    /// A reader of its own, so that no call of the tab or of an action is in its way; the doer is the one of the tab.
    var make: () -> (reader: LaunchJobReader, doer: LaunchDoer)? = { nil }
    /// #3651: likewise for the login items; nil: they are not read.
    var makeItems: () -> LoginItemReader? = { nil }
    var openSettings: () -> Void = {}
    private var ownItems: LoginItemReader?
    func loginItems() async -> LoginItemReading? {
        if ownItems == nil { ownItems = makeItems() }
        return await ownItems?.read()
    }
    var rules = ServiceGuard.live
    var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }
    var reveal: (URL) -> Void = { _ in }
    /// The open main window's tab; nil: that window is closed.
    var tab: () -> ProcessServicesLive? = { nil }
    /// Chooses this process in the main window. The answer: why not; one that comes later goes to `tell`.
    var goToProgram: (_ pid: Int32, _ tell: @escaping (String) -> Void) -> String? = { _, _ in "the main window is not there" }

    private var own: (reader: LaunchJobReader, doer: LaunchDoer)?
    private var followers: [ObjectIdentifier: (Reading) -> Void] = [:]
    private var isReading = false, isWanted = false
    /// #3381: whoever follows hears of one more reading.
    var isComing: Bool { isReading || isWanted }
    /// The main window has just opened, and nobody has read the services for it yet.
    var isDue = false { didSet { if isDue { opened = .now } } }
    private var opened = ContinuousClock.now
    /// Goes up when nobody is left: the answer to a reading of before is dropped, also for who comes next.
    private var turn = 0, asked = 0
    /// One look at a time: the reader gives a second one no answer.
    private var line: Task<Void, Never>?

    private func ready() -> (reader: LaunchJobReader, doer: LaunchDoer)? {
        if own == nil { own = make() }
        return own
    }

    /// Who hears of each reading. The last one that leaves takes the reader with it.
    func follow(_ who: AnyObject, _ run: @escaping (Reading) -> Void) { followers[ObjectIdentifier(who)] = run }
    func leave(_ who: AnyObject) {
        followers[ObjectIdentifier(who)] = nil
        rest()
    }
    /// Nothing is kept for nobody.
    func rest() {
        guard followers.isEmpty else { return }
        (own, ownItems) = (nil, nil)
        if tab() == nil { (last, made, turn, isDue) = (nil, nil, turn + 1, false) }
    }

    /// Once for each opening of the main window, after its first reading of the programs: so the menu of a process has its
    /// services before anybody opens their tab. An open tab that reads, or has read, is enough.
    func readFirst() {
        guard isDue, let tab = tab() else { return }
        isDue = false
        if !tab.isReading, last.map({ $0.at < opened }) ?? true { read(isFull: true, .utility) }
    }

    func take(_ reading: LaunchReading, began: Date, at: ContinuousClock.Instant) {
        guard !followers.isEmpty || tab() != nil, last.map({ $0.at <= at }) ?? true else { return }
        let new = Reading(jobs: reading.jobs, untold: reading.untold, unread: reading.unread, isRefused: reading.isRefused, began: began, at: at)
        last = new
        for run in Array(followers.values) { run(new) }
    }

    /// All services, for whoever follows. Asked for during a reading, one more comes after it when it was a full one.
    func read(isFull: Bool, _ priority: TaskPriority? = nil) {
        if !isFull, let last, ContinuousClock.now - last.at < Self.least { return }
        guard !isReading else { return isWanted = isWanted || isFull || asked != turn }
        guard let reader = ready()?.reader else { return }
        isReading = true
        asked = turn
        let began = Date(), at = ContinuousClock.now
        Task(priority: priority) { [weak self] in
            let reading = await reader.read(isFull: isFull).reading
            guard let self else { return }
            isReading = false
            if asked == turn { take(reading, began: began, at: at) }
            guard isWanted else { return rest() }
            isWanted = false
            if !followers.isEmpty || tab() != nil { read(isFull: true) } else { rest() }
        }
    }

    /// An action changed something.
    /// A service window alone looks at its own one by itself.
    func changed(by who: AnyObject? = nil) {
        if tab() == nil, let who, followers.keys.allSatisfy({ $0 == ObjectIdentifier(who) }) { return }
        if let tab = tab(), tab.isSeen { tab.ask(isFull: true) } else { read(isFull: true) }
    }

    func look(_ job: LaunchJob) async -> (look: LaunchLook, at: ContinuousClock.Instant) {
        guard let reader = ready()?.reader else { return (.notTold, .now) }
        let before = line
        let mine = Task { () -> (look: LaunchLook, at: ContinuousClock.Instant) in
            await before?.value
            let at = ContinuousClock.now
            return (await reader.look(at: job), at)
        }
        line = Task { _ = await mine.value }
        return await mine.value
    }

    /// The one way to act is the tab's: the same questions, refusals and lines.
    func dress(_ actions: ServiceActions, announce: @escaping (String) -> Void) {
        (actions.rules, actions.pause, actions.doer, actions.announce) = (rules, pause, ready()?.doer, announce)
        actions.goTo = { [weak self, weak actions] pid in
            guard let self else { return nil }
            return goToProgram(pid) { [weak actions] why in actions?.tell("program", why) }
        }
    }
    static func say(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
    }

    // MARK: from a program to its services

    /// First those that it runs for, then those that would start this very file.
    func services(of row: ProcessRow) -> [LaunchJob] { last.map { Self.services(of: row, in: $0) } ?? [] }

    /// The one that this very process is. Another that would only start the same file is not its own: a shell runs for many.
    func service(of row: ProcessRow) -> LaunchJob? {
        guard let last, row.id.started <= last.began else { return nil }
        return last.jobs.first { $0.pid == row.id.pid }
    }

    /// #3232: the same for every program at once, made once for each reading.
    var programs: ProcessServiceLook? {
        guard let last else {
            made = nil
            return nil
        }
        if made?.at != last.at { made = ProcessServiceLook(last) }
        return made
    }
    private(set) var made: ProcessServiceLook?

    /// #3232: after each reading of the programs. While the column is shown the table hears of each reading of the services, and
    /// they are read again, but no more often than `least`, when launchd has started a program since.
    func serve(_ model: ProcessInspectorModel, _ rows: [ProcessRow]) {
        guard model.wantsServices else {
            if followers[ObjectIdentifier(model)] != nil { leave(model) }
            return
        }
        follow(model) { [weak model] _ in model?.sessionsChanged() }
        guard !model.isCovered, !isReading, tab()?.isReading != true else { return }
        let now = Date()        // one from after now, by a clock that was set back, would be newer than every reading
        if last.map({ last in rows.contains { $0.parentPID == 1 && $0.id.started > last.began && $0.id.started <= now } }) ?? true {
            read(isFull: false, .utility)
        }
    }

    static func services(of row: ProcessRow, in reading: Reading) -> [LaunchJob] {
        var running: [LaunchJob] = [], others: [LaunchJob] = []
        let wasThere = row.id.started <= reading.began          // else its number was somebody else's then
        for job in reading.jobs {
            if wasThere, job.pid == row.id.pid { running.append(job) } else if let path = row.path, job.program == path { others.append(job) }
        }
        return running + others
    }
}

extension LaunchJob {
    /// The same service in another reading: its file may have come or gone meanwhile. Two files with one label are two.
    func isSame(_ other: LaunchJob) -> Bool {
        id == other.id || domain == other.domain && label == other.label && (plist == nil || other.plist == nil)
    }
}

// MARK: - One service's window

@MainActor
final class ServiceWindowModel: ObservableObject {
    private(set) var job: LaunchJob
    /// #3651: what this window is about when it is no job of launchd; `job` only has its id then.
    private(set) var item: LoginItem?
    @Published private var items: LoginItemReading?
    private var isAskingItems = false, isItemsWanted = false
    let actions = ServiceActions()
    @Published private(set) var content: ServiceContent
    /// When it was seen that there is no such service any more.
    @Published private(set) var gone: Date?
    /// The last look got no answer.
    @Published private(set) var isLate = false
    var onTitle: ((String) -> Void)?
    var copy: (String) -> Void = { text in
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(text, forType: .string)
    }

    private let book: ServiceBook
    private var isStopped = false, isLooking = false, isWanted = false, isRevealing = false
    /// When what is shown was asked for: an older answer that comes late is dropped.
    private var seen: ContinuousClock.Instant?

    init(_ job: LaunchJob, item: LoginItem? = nil, book: ServiceBook) {
        (self.job, self.item, self.book) = (job, item, book)
        content = item.map { ServiceContent($0) } ?? ServiceContent(job)
        book.dress(actions) { ServiceBook.say($0) }
        actions.onChange = { [weak self] in
            guard let self else { return }
            refresh()
            book.changed(by: self)
        }
    }

    var title: String { "\(item == nil ? "Service" : "Login Item"): \(content.name)" + (gone == nil ? "" : ", No Longer There") }

    func start() {
        book.follow(self) { [weak self] in self?.take($0) }
        refresh()
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        onTitle = nil
        actions.stop()
        book.leave(self)
    }

    /// Command-R, and when it opens: this one service, with its file.
    func refresh() {
        guard !isStopped else { return }
        askItems()
        guard item == nil else { return }
        guard !isLooking else { return isWanted = true }
        isLooking = true
        let asked = job, book = book
        Task { [weak self] in
            let (look, at) = await book.look(asked)
            guard let self else { return }
            isLooking = false
            guard !isStopped else { return }
            if isWanted {
                isWanted = false
                refresh()
            }
            guard seen.map({ $0 <= at }) ?? true else { return }
            switch look {
            case .there(let job): show(job, at)
            case .gone: vanish(at)
            case .notTold: if !isLate { isLate = true }
            }
        }
    }

    /// #3651: the list of login items, if it has changed. Asked for meanwhile, it is asked once more.
    private func askItems() {
        guard !isStopped else { return }
        guard !isAskingItems else { return isItemsWanted = true }
        isAskingItems = true
        let book = book
        Task { [weak self] in
            let found = await book.loginItems()
            guard let self else { return }
            isAskingItems = false
            guard !isStopped else { return }
            if isItemsWanted {
                isItemsWanted = false
                askItems()
            }
            guard let found, found != items else { return }
            items = found
            guard let item else { return draw(gone: gone) }
            if let new = found.items.first(where: { $0.id == item.id }) {
                self.item = new
                draw(gone: nil)
            } else if found.problem == nil {            // a list that was not read whole does not say that it is gone
                draw(gone: gone ?? Date())
            }
        }
    }

    func openSettings() { book.openSettings() }
    var hasItem: Bool { item != nil || items?.joined([job]).ofJobs[job.id] != nil }

    private func take(_ reading: ServiceBook.Reading) {
        askItems()
        guard item == nil else { return }
        guard !isStopped, seen.map({ $0 <= reading.at }) ?? true else { return }
        if let new = reading.jobs.first(where: { $0.id == job.id }) ?? reading.jobs.first(where: job.isSame) { return show(new, reading.at) }
        // Left out because something was not told is not gone.
        let folder = job.plist.map { ($0.path as NSString).deletingLastPathComponent }
        if !reading.untold.contains(job.domain), folder.map({ !reading.unread.contains($0) }) ?? true { vanish(reading.at) }
    }

    private func show(_ new: LaunchJob, _ at: ContinuousClock.Instant) {
        (job, seen) = (new, at)
        if isLate { isLate = false }
        draw(gone: nil)
    }

    private func vanish(_ at: ContinuousClock.Instant) {
        seen = at
        if isLate { isLate = false }
        guard gone == nil else { return draw(gone: gone) }
        draw(gone: Date())
        actions.announce("\(content.name) is no longer there")
    }

    private func draw(gone now: Date?) {
        let new = item.map { ServiceContent($0, gone: now) } ?? ServiceContent(job, gone: now, login: items.flatMap { $0.line($0.joined([job]).ofJobs[job.id]) }), wasGone = gone != nil, old = content.name
        if gone != now { gone = now }
        if new != content { content = new }
        if wasGone != (now != nil) || old != new.name { onTitle?(title) }
    }

    // MARK: the person's clicks

    /// nil: it can be done.
    func obstacle(_ action: LaunchAction) -> String? { item != nil ? "it is no service of launchd" : gone != nil ? "it is no longer there" : actions.obstacle(action, job) }
    func ask(_ action: LaunchAction) { if gone == nil, item == nil { actions.ask(action, [job]) } }
    func goToProgram() { if gone == nil { actions.go(job) } }
    func copyAll() { copy(content.text) }

    /// One at a time: its disk may not answer.
    func show(_ act: ServiceContent.Act) {
        guard !isStopped, !isRevealing, let path = act == .file ? content.file : content.program else { return }
        isRevealing = true
        Task { [weak self] in
            let isThere = await ProcessDetailWork.files { () -> Bool in
                var about = stat()
                return lstat(path, &about) == 0
            }
            guard let self else { return }
            isRevealing = false
            guard !isStopped else { return }
            if isThere { book.reveal(URL(fileURLWithPath: path)) } else { actions.tell(job.id, "\(ProcessText.shown((path as NSString).lastPathComponent)) is no longer there") }
        }
    }
}
