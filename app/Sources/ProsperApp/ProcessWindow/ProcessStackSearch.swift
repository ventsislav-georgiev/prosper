import AppKit
import StatsCore

// #3235: "Search Stacks": one text, searched in the stacks of all threads of the programs that the person chose. The looks are
// those of Why Is It Stuck (ProcessStuckSampler), one program after the other. The reports live here while the window is open,
// and go to no log, setting, ctl or agent.

/// What is kept of one look; not the bytes that `sample` wrote.
struct ProcessStackReport: Sendable {
    let report: SampleReport, keys: [String], order: [Int], titles: [String]
    init(_ result: ProcessStuckResult) {
        (report, keys, order) = (result.report, result.keys, result.order)
        titles = result.report.threads.indices.map(result.title)
    }
}

/// One chosen program. `last` stays while it is looked at again, and when that fails.
struct ProcessStackProgram: Sendable {
    enum Step: Equatable, Sendable { case waiting, looking, done, not(text: String, detail: String), stopped }
    let row: ProcessRow
    var step = Step.waiting, last: ProcessStackReport?
    var key: String { "\(row.id.pid).\(row.id.startSeconds).\(row.id.startMicroseconds)" }
}

/// The columns, and the rows of one text: program, thread, function.
struct ProcessStackRows: Sendable {
    /// Of functions, in all programs together: a single letter is in nearly every one.
    static let most = 5_000
    static let columns = [
        PlainListColumn(id: "name", title: "Program, thread, function", hint: "What was found, below its thread and its program.", width: 270, isWide: true),
        PlainListColumn(id: "number", title: "PID or TID", hint: "The number of the program or of the thread.", width: 88, isRight: true),
        PlainListColumn(id: "library", title: "Library", hint: "The file that the function belongs to.", width: 136),
        PlainListColumn(id: "offset", title: "Offset", hint: "How far into the function.", width: 72, isRight: true),
        PlainListColumn(id: "result", title: "Result", hint: "How many were found; of a function, in how many of the looks it was there.", width: 190),
        PlainListColumn(id: "address", title: "Address", hint: "Where it stands in the memory of the program.", width: 98, isRight: true, isUsual: false),
        PlainListColumn(id: "program", title: "Program", hint: "The program of each row, for a copy of single rows.", width: 120, isUsual: false),
        PlainListColumn(id: "thread", title: "Thread", hint: "The thread of each row, for a copy of single rows.", width: 120, isUsual: false),
    ]

    struct How: Equatable, Sendable { var text = "", hidesMacOS = false, hidesOwn = false, highlights = false }
    /// Where Go to Process and Go to Thread lead.
    struct Place: Equatable, Sendable { let program: Int, thread: UInt64? }

    private(set) var rows: [PlainListRow] = [], places: [String: Place] = [:]
    /// `threads` and `programs`: those with something found.
    private(set) var functions = 0, names = 0, threads = 0, programs = 0, hidden = 0, isCut = false
    var count: Int { functions + names }

    init(_ all: [ProcessStackProgram], _ how: How, most: Int = Self.most, locale: Locale = .current) {
        let isSearch = !how.text.allSatisfy(\.isWhitespace)
        for (number, program) in all.enumerated() {
            let name = program.row.shownName, before = count, start = rows.count
            var left = Left()
            if isSearch, let last = program.last { left = find(how, in: last, number, program.key, program.row, most, locale) }
            let found = count - before
            if found > 0 { programs += 1 }
            var cell = PlainListCell(name)
            cell.isBold = true
            let result = Self.result(program, isSearch ? found : nil, left, most)
            var row = PlainListRow(id: program.key, cells: [
                cell, PlainListCell(String(program.row.id.pid), Double(program.row.id.pid)), Self.none, Self.none, result, Self.none, PlainListCell(name), Self.none,
            ], spoken: "\(name), \(result.text)")
            row.program = program.row.path
            rows.insert(row, at: start)
            places[program.key] = Place(program: number, thread: nil)
        }
    }

    private static let none = PlainListCell(none: "Only the rows below it have one.")

    /// #3381: what one program has and the rows do not: too many in all, or hidden.
    private struct Left { var isCut = false, hidden = 0 }

    private static func result(_ program: ProcessStackProgram, _ found: Int?, _ left: Left, _ most: Int) -> PlainListCell {
        func number(_ last: ProcessStackReport) -> PlainListCell {
            let threads = last.report.threads.count
            if let found, left.isCut {
                let why = "No more than \(most.formatted()) functions are listed, in all programs together. Search for a longer text."
                return PlainListCell(found == 0 ? "Not counted: over the limit" : "\(found.formatted())+ found", Double(found), hint: why)
            }
            let none = left.hidden == 0 ? "Not found" : "\(left.hidden.formatted()) hidden"
            let text = found.map { $0 == 0 ? none : "\($0.formatted()) found" } ?? (threads == 1 ? "1 thread" : "\(threads.formatted()) threads")
            return last.report.isCut ? PlainListCell(text + ", not complete", Double(found ?? threads), hint: "The report about this program is not complete.") : PlainListCell(text, Double(found ?? threads))
        }
        switch program.step {
        case .waiting: return PlainListCell("Waits for its turn")
        case .looking: return PlainListCell("Looking\u{2026}")
        case .stopped: return program.last.map(number) ?? PlainListCell("Not looked at", hint: "Stop came first. Look Again looks at all of them.")
        case .not(let text, let detail):
            return PlainListCell(text, hint: detail.isEmpty ? text : "\(text) \(detail)")
        case .done: return program.last.map(number) ?? PlainListCell("Not looked at")
        }
    }

    private mutating func find(_ how: How, in last: ProcessStackReport, _ number: Int, _ parent: String, _ row: ProcessRow, _ most: Int, _ locale: Locale) -> Left {
        var left = Left()
        defer { (hidden, isCut) = (hidden + left.hidden, isCut || left.isCut) }
        let program = row.shownName, file = row.path
        let report = last.report, owner = report.owner, hits = Dictionary(grouping: report.hits(how.text), by: \.thread)
        for place in last.order {
            guard let hits = hits[place] else { continue }
            let thread = report.threads[place], title = last.titles[place], name = title.isEmpty ? "Thread \(thread.number)" : title
            let id = "\(parent)/\(last.keys[place])", isNamed = hits.contains { $0.call == nil }
            var below: [PlainListRow] = []
            for case let at? in hits.map(\.call) {
                let call = thread.calls[at], isOwn = owner.isOwn(call), isOfMacOS = !isOwn && call.library != nil
                if isOwn && how.hidesOwn || isOfMacOS && how.hidesMacOS { left.hidden += 1; continue }
                guard functions < most else { left.isCut = true; break }
                functions += 1
                let isDim = isOfMacOS && !how.highlights
                func quiet(_ text: String?, _ number: Double?, _ why: String) -> PlainListCell { text.map { PlainListCell($0, number, isDim: isDim) } ?? PlainListCell(none: why) }
                var function = PlainListCell(call.function, isDim: isDim)
                function.isBold = isOwn
                if let caller = call.caller { function.hint = "Called by \(thread.calls[caller].function)" }
                let share = Double(call.samples) / Double(max(thread.samples, 1))
                var row = PlainListRow(id: "\(id)/\(at)", cells: [
                    function, Self.ofThread,
                    quiet(call.library, nil, "This code belongs to no file."), quiet(call.offsets.first.map { "+ \($0)" }, call.offsets.first.map(Double.init), "The report does not say it."),
                    PlainListCell("In " + share.formatted(.percent.precision(.fractionLength(0)).locale(locale)) + " of the looks", share, isDim: isDim),
                    quiet(call.addresses.first.map { "0x" + String($0, radix: 16) }, call.addresses.first.map(Double.init), "The report does not say it."),
                    PlainListCell(program), PlainListCell(name),
                ], spoken: "\(call.function), \(call.library ?? "no library"), \(name) of \(program)" + (how.highlights && isOfMacOS ? ", \(ProcessRowKind.system.word)" : ""),
                   kind: how.highlights && isOfMacOS ? .system : nil)
                row.parent = id
                row.path = ProcessStackLibrary.path(of: call, in: report, program: file)
                row.canOpen = true
                places[row.id] = Place(program: number, thread: thread.number)
                below.append(row)
            }
            // Nothing of it is left: its functions are hidden.
            guard isNamed || !below.isEmpty else { continue }
            threads += 1
            if isNamed { names += 1 }
            let found = below.count + (isNamed ? 1 : 0)
            var row = PlainListRow(id: id, cells: [
                PlainListCell(name, hint: thread.queue.flatMap { $0.name.isEmpty ? nil : "Queue: \($0.name)" }), PlainListCell(String(thread.number), Double(thread.number)), Self.none, Self.none,
                PlainListCell("\(found.formatted()) found", Double(found), hint: isNamed ? "The name of the thread has it too." : nil), Self.none, PlainListCell(program), PlainListCell(name),
            ], spoken: "\(name) of \(program), \(found.formatted()) found")
            (row.parent, row.canOpen) = (parent, true)
            places[id] = Place(program: number, thread: thread.number)
            rows.append(row)
            rows += below
        }
        return left
    }
    private static let ofThread = PlainListCell(none: "The thread above it has one.")
}

@MainActor
final class ProcessStackSearch: ObservableObject {
    /// One look takes a second, and for a large program up to 20 more; they run one after the other so that the Mac is not
    /// slowed down, and each report is kept in memory. 20 are done in about half a minute.
    static let most = 20
    static let tooMany = "Search Stacks looks at \(most) programs at most, one after the other. Choose fewer"
    static let own = "Prosper cannot look at itself."

    let list: PlainList
    @Published private(set) var programs: [ProcessStackProgram] = []
    /// Until each has had its turn, or Stop.
    @Published private(set) var isLooking = false
    /// Two looks of other windows run now.
    @Published private(set) var isInLine = false
    @Published private(set) var found = ProcessStackRows([], .init())
    @Published private(set) var notice: String?
    @Published var search = "" {
        didSet {
            guard search != oldValue else { return }
            list.setAllOpen(true)               // of another text nothing is closed
            refresh()
        }
    }
    /// Nobody sees the window: no further look begins. The one that runs ends by itself.
    @Published var isCovered = false { didSet { if oldValue, !isCovered { next() } } }

    var announce: (String) -> Void = { _ in }, reveal: (URL) -> Void = { _ in }
    var goToProgram: (Int32, @escaping (String) -> Void) -> String? = { _, _ in nil }
    var goToThread: (ProcessRow, UInt64) -> String? = { _, _ in nil }

    private let sampler: ProcessStuckSampler, line: ProcessStuckLine, ownPID: Int32
    /// The look that counts; an older one that comes back later says nothing.
    private var turn: UUID?, task: Task<Void, Never>?
    private var isClosed = false, isFinding = false, isFindWanted = false, isBusy = false

    init(sampler: ProcessStuckSampler, line: ProcessStuckLine, ownPID: Int32, layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }) {
        (self.sampler, self.line, self.ownPID) = (sampler, line, ownPID)
        list = PlainList(name: "found functions", columns: ProcessStackRows.columns, options: ProcessStuckList.options, layout: layout, keep: keep)
        list.treeColumn = "name"
        list.program = "Search Stacks"
        list.onOption = { [weak self] in self?.refresh() }
        list.opening = ("Go to Thread", "Opens the window of the program at this thread (Return)", { [weak self] in self?.openThread($0) })
        list.entries = { [weak self] rows in
            let one = rows.count == 1 ? rows.first : nil
            return [.init(title: "Go to Process", hint: one == nil ? "Go to Process: choose one row first" : "Selects its program in the list of processes", isEnabled: one != nil) { if let one { self?.openProcess(one) } },
                    ProcessStackLibrary.entry(rows) { self?.showLibrary($0) }]
        }
    }

    deinit { task?.cancel() }

    // MARK: looking

    /// Other programs, or the same ones again: what was found in those stays until their next report.
    func begin(_ rows: [ProcessRow]) {
        guard !isClosed else { return }
        halt()
        let last = Dictionary(programs.map { ($0.row.id, $0.last) }, uniquingKeysWith: { first, _ in first })
        var once = Set<ProcessIdentity>()
        programs = rows.filter { once.insert($0.id).inserted }.prefix(Self.most).map { ProcessStackProgram(row: $0, last: last[$0.id] ?? nil) }
        (notice, isLooking) = (nil, !programs.isEmpty)
        refresh()
        next()
    }
    func again() { if !isLooking { begin(programs.map(\.row)) } }

    /// The button Stop: at once. What was found stays; the program that runs `sample` is ended behind it.
    func stop() {
        guard isLooking else { return }
        halt()
        for place in programs.indices where [.waiting, .looking].contains(programs[place].step) { programs[place].step = .stopped }
        refresh()
        announce(said)
    }

    /// The window is closed.
    func close() {
        isClosed = true
        halt()
        (programs, found, notice) = ([], ProcessStackRows([], .init()), nil)
        list.empty()
    }

    private func halt() {
        task?.cancel()
        (task, turn, isLooking, isInLine) = (nil, nil, false, false)
    }

    private func next() {
        guard isLooking, turn == nil, !isCovered else { return }
        while let place = programs.firstIndex(where: { $0.step == .waiting }) {
            guard programs[place].row.id.pid == ownPID else { return enter(place) }
            programs[place].step = .not(text: Self.own, detail: "")
        }
        isLooking = false
        refresh()
        announce(said)
    }

    private func enter(_ place: Int) {
        let token = UUID(), line = line
        (turn, isInLine) = (token, true)
        line.enter(token) { [weak self] in
            guard let self, turn == token else { return line.leave(token) }
            isInLine = false
            guard !isCovered else {             // hidden while it waited
                turn = nil
                return line.leave(token)
            }
            look(place, token)
        }
    }

    private func look(_ place: Int, _ token: UUID) {
        programs[place].step = .looking
        refresh()
        let id = programs[place].row.id, sampler = sampler, line = line
        task = Task { [weak self] in
            let answer = await sampler.take(id, seconds: 1)
            line.leave(token)               // also when it was stopped or the window is gone
            var report: ProcessStackReport?
            if case .found(let result) = answer { report = await ProcessDetailWork.kernel { ProcessStackReport(result) } }
            self?.take(answer, report, place, token)
        }
    }

    private func take(_ answer: ProcessStuckAnswer, _ report: ProcessStackReport?, _ place: Int, _ token: UUID) {
        guard turn == token, programs.indices.contains(place) else { return }
        (turn, task) = (nil, nil)
        if let report {
            (programs[place].last, programs[place].step) = (report, .done)
        } else {
            let why = ProcessStuckModel.problem(answer, programs[place].row.shownName)
            programs[place].step = .not(text: why.text, detail: why.detail)
        }
        refresh()
        next()
    }

    // MARK: rows

    /// Beside the main thread, one at a time: what changes meanwhile is taken by the next one.
    private func refresh() {
        guard !isClosed else { return }
        guard !isFinding else { return isFindWanted = true }
        isFinding = true
        let programs = programs, past = list.past()
        let how = ProcessStackRows.How(text: search, hidesMacOS: list.isOn(ProcessStuckList.hideMacOS), hidesOwn: list.isOn(ProcessStuckList.hideOwn), highlights: list.isOn(ProcessStuckList.highlight))
        Task { [weak self] in
            let (new, made) = await ProcessDetailWork.kernel { () -> (ProcessStackRows, PlainListMade) in
                let new = ProcessStackRows(programs, how)
                return (new, past.made(new.rows, at: 0, longest: .infinity, off: []))
            }
            guard let self else { return }
            isFinding = false
            guard !isClosed else { return }
            found = new
            list.take(made)
            if isFindWanted {
                isFindWanted = false
                refresh()
            }
        }
    }
    /// The rows are of the text and the reports of now.
    var isSettled: Bool { !isFinding }

    // MARK: the person's clicks

    /// A row's program; another one may have its pid by now.
    private func there(_ row: PlainListRow, _ go: @escaping (ProcessStackProgram, UInt64?) -> Void) {
        guard !isClosed, !isBusy, let place = found.places[row.id], programs.indices.contains(place.program) else { return }
        let program = programs[place.program], look = sampler.look
        isBusy = true
        Task { [weak self] in
            let now = await ProcessDetailWork.kernel { look(program.row.id) }
            guard let self else { return }
            isBusy = false
            guard !isClosed else { return }
            if case .there(let row, _) = now, row.id == program.row.id, row.state != .zombie { return go(program, place.thread) }
            if case .failed = now { return say("macOS does not tell whether \(program.row.shownName) is still the same program") }
            say("\(program.row.shownName) has ended")
        }
    }
    func openProcess(_ row: PlainListRow) {
        there(row) { [weak self] program, _ in
            guard let self else { return }
            say(goToProgram(program.row.id.pid) { [weak self] in self?.say($0) }.map { "Go to Process: \($0)" })
        }
    }
    func openThread(_ row: PlainListRow) {
        there(row) { [weak self] program, thread in
            if let self, let thread { say(goToThread(program.row, thread)) }
        }
    }
    func showLibrary(_ path: String) {
        guard !isClosed, !isBusy else { return }
        isBusy = true
        Task { [weak self] in
            let file = await ProcessDetailWork.files { ProcessStackLibrary.find(path) }
            guard let self else { return }
            isBusy = false
            guard !isClosed else { return }
            if let file { reveal(file) } else { say(ProcessStackLibrary.gone(path)) }
        }
    }
    private func say(_ why: String?) {
        guard !isClosed else { return }
        notice = why
        if let why { announce(why) }
    }

    /// Escape. false: there was nothing to empty.
    func escape() -> Bool {
        guard !search.isEmpty else { return false }
        search = ""
        return true
    }

    // MARK: words

    var said: String {
        let all = programs.count, done = programs.count { $0.step == .done }
        if isLooking {
            if isCovered { return "Goes on when this window can be seen" }
            if isInLine { return "Waiting: Prosper looks at two other programs now\u{2026}" }
            guard let at = programs.firstIndex(where: { $0.step == .looking }) else { return "" }
            return "Looking at \(programs[at].row.shownName), \(at + 1) of \(all)\u{2026}"
        }
        return all == 0 ? "" : "Looked at \(done) of \(all) \(all == 1 ? "program" : "programs")"
    }

    var count: String {
        let hidden = found.hidden == 0 ? "" : ", \(found.hidden.formatted()) hidden"
        if search.allSatisfy(\.isWhitespace) { return "Type what to look for" }
        if found.count == 0 { return "Not found\(hidden)" }
        func words(_ count: Int, _ one: String) -> String { "\(count.formatted()) \(one)\(count == 1 ? "" : "s")" }
        return (found.isCut ? "The first " : "") + "\(found.count.formatted()) found, \(words(found.threads, "thread")) of \(words(found.programs, "program"))\(hidden)"
    }

    static let lookTip = "Look at all of them again (\u{2318}R); this stops each for tiny moments."

    func viewMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ hint: String, isOn: Bool = true, _ run: @escaping () -> Void) {
            let item = ProcessMenuItem(title: title, run: run)
            (item.isEnabled, item.toolTip) = (isOn, hint)
            menu.addItem(item)
        }
        add("Look Again", Self.lookTip, isOn: !isLooking) { [weak self] in self?.again() }
        menu.addItem(.separator())
        add("Expand All", "Open every program and thread") { [weak self] in self?.list.setAllOpen(true) }
        add("Collapse All", "Show the programs alone") { [weak self] in self?.list.setAllOpen(false) }
        menu.addItem(.separator())
        ProcessStuckList.items(list).forEach(menu.addItem)
        return menu
    }
}
