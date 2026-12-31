import AppKit
import StatsCore

/// The texts of an entry, for the log, a saved file and the window of an ended program. Names and paths are a stranger's.
enum ProcessLogWords {
    static func kind(_ kind: ProcessLogEntry.Kind) -> String {
        switch kind {
        case .started: "Started"
        case .replaced: "Replaced Itself"
        case .ended: "Ended"
        }
    }
    static func ending(_ ending: ProcessEnding) -> String {
        switch ending {
        case .code(let code): "code \(code)"
        case .signal(let signal): "signal \(signal)"
        }
    }
    static func whole(_ ending: ProcessEnding) -> String {
        switch ending {
        case .code(0): "By itself, with exit code 0"
        case .code(let code): "By itself, with exit code \(code)"
        case .signal(let signal): "By signal \(signal)" + (name(signal).map { " (\($0))" } ?? "")
        }
    }
    private static func name(_ signal: Int32) -> String? {
        [SIGHUP: "hang up", SIGINT: "interrupt", SIGQUIT: "quit", SIGILL: "illegal instruction", SIGTRAP: "trap", SIGABRT: "abort", SIGBUS: "bus error", SIGFPE: "arithmetic error",
         SIGKILL: "kill", SIGSEGV: "memory error", SIGPIPE: "broken pipe", SIGALRM: "alarm", SIGTERM: "terminate"][signal]
    }
    static func text(_ text: String) -> String { ProcessText.shown(text) }
    static func parent(_ parent: ProcessLogEntry.Parent) -> String { parent.name.map { "\(text($0)) (\(parent.pid))" } ?? "\(parent.pid)" }

    /// The same in every language and in every order of a file: 2026-12-31 14:05:09.
    static func stamp(_ time: Date) -> String {
        time.formatted(Date.VerbatimFormatStyle(format: "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                                                locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: Calendar(identifier: .gregorian)))
    }
    static func lived(_ seconds: Double) -> String { seconds < 9.95 ? String(format: "%.1f s", seconds) : ProcessFormat.span(seconds) ?? "" }
    /// Why the length of its life is not told; nil: it is.
    static func whyNoLife(_ entry: ProcessLogEntry) -> String? {
        guard entry.id != nil else { return "It ended before Prosper could read when it started" }
        if let since = entry.since, entry.time.timeIntervalSince(since) > ProcessLogBook.longest { return "It ended at some time after \(stamp(since)), when the list was read before" }
        if entry.lived == nil { return "The clock was set back while it ran" }
        return nil
    }
}

/// The model of the window "Process Log": rows of the entries, made once each and beside the main thread.
@MainActor
final class ProcessLogList: ObservableObject {
    nonisolated static let columns = [
        PlainListColumn(id: "time", title: "Time", hint: "When it was. A copied or saved line has the day too.", width: 92),
        PlainListColumn(id: "kind", title: "Kind", hint: "Started, ended, or replaced itself: the same process runs another program from then on.", width: 126),
        PlainListColumn(id: "name", title: "Name", hint: "The program.", width: 150),
        PlainListColumn(id: "pid", title: "PID", hint: "The number of the process. macOS gives it out again later.", width: 64, isRight: true),
        PlainListColumn(id: "path", title: "Path", hint: "The program's file.", width: 240, isWide: true, isCutInMiddle: true),
        PlainListColumn(id: "parent", title: "Parent", hint: "The program that started it, with its number.", width: 130),
        PlainListColumn(id: "user", title: "User", hint: "Whose program it is.", width: 90),
        PlainListColumn(id: "lived", title: "Lived", hint: "From its start to its end.", width: 92, isRight: true),
    ]
    nonisolated static let keep = "keep-when-closed"
    static let limits = "Programs that run only for a moment can be missed, above all those of other users: they are noticed when the main window reads its list."
    static let closedLimits = "Programs of other users are noticed only while the main window is open. Those that run only for a moment can be missed."
    nonisolated static let privatePaths = "Names and paths of programs can hold private text, such as the names of people and projects."

    let list: PlainList
    @Published private(set) var status = ""
    @Published private(set) var note = limits
    @Published private(set) var isEmpty = true
    @Published private(set) var instead: String?
    @Published private(set) var said: String?
    /// Nothing waits to be drawn, for tests.
    var isIdle: Bool { !isDrawing && (!isDue || !isSeen) }
    /// How often the table got new rows, for tests.
    private(set) var draws = 0

    // Seams: a row opens no window and speaks nothing.
    var open: (ProcessLogEntry) -> String? = { _ in "the main window is not there" }
    var announce: (String) -> Void = { _ in }
    private let book: ProcessLogBook
    private var rows: [PlainListRow] = [], first = 0
    private var isDrawing = false, isDue = true, isStopped = false

    init(_ book: ProcessLogBook, layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }, icons: ProcessIcons = ProcessIcons()) {
        self.book = book
        list = PlainList(name: "process log", columns: Self.columns,
                         options: [PlainListOption(id: Self.keep, title: "Keep the Log While the Window Is Closed",
                                                   hint: "Goes on when every window of the Process Inspector is closed, until you turn it off. On a busy Mac that takes about 1 to 2 seconds of processor time in an hour.")],
                         layout: layout, keep: keep)
        list.followsEnd = true
        list.warning = ("path", Self.privatePaths)
        list.pictures = .init(icons: icons) { row, column in column == "name" ? icons.image(for: row.program) : nil }
        list.opening = ("Properties\u{2026}", "The window of this program, or what is known of it when it has ended (Return). Choose one line first", { [weak self] in self?.go($0) })
        list.onOption = { [weak self] in
            guard let self else { return }
            self.book.isKept = list.isOn(Self.keep)
        }
        book.onChange = { [weak self] in self?.draw() }
    }

    /// The window can be seen. Else no row is made; the log goes on.
    var isSeen = false { didSet { if isSeen, !oldValue, isDue { draw() } } }

    func stop() {
        (isStopped, isSeen, rows) = (true, false, [])
        book.onChange = nil
        list.empty()
    }

    func clear() {
        said = nil
        book.clear()
    }

    /// One at a time; what comes meanwhile is one more after it.
    private func draw() {
        guard !isStopped else { return }
        guard isSeen, !isDrawing else { return isDue = true }
        (isDrawing, isDue) = (true, false)
        let entries = book.ring.entries, dropped = book.ring.dropped, old = rows, from = first, past = list.past()
        Task { [weak self] in
            let (rows, made) = await ProcessDetailWork.kernel {
                let rows = Self.rows(entries, old, from)
                return (rows, past.made(rows, at: 0, longest: .infinity, off: []))
            }
            guard let self, !isStopped else { return }
            (self.rows, first, isDrawing) = (rows, entries.first?.number ?? 0, false)
            draws += 1
            list.take(made)
            tell(entries.count, dropped)
            if isDue { draw() }
        }
    }

    private func tell(_ count: Int, _ dropped: Int) {
        var text = "\(count.formatted()) \(count == 1 ? "entry" : "entries")"
        if dropped > 0 { text += ". \(dropped.formatted()) older \(dropped == 1 ? "entry was" : "entries were") dropped" }
        if status != text { status = text }
        if isEmpty != (count == 0) { isEmpty = count == 0 }
        let empty = count > 0 ? nil : "Nothing has started or ended since the log \(dropped == 0 ? "began" : "was cleared")."
        if instead != empty { instead = empty }
        let limits = book.trouble.map { "macOS does not tell of starts and ends now (\($0)), so programs are noticed only when the main window reads its list." }
            ?? (book.isMainOpen ? Self.limits : Self.closedLimits)
        if note != limits { note = limits }
    }
    /// The main window was opened or closed.
    func mainChanged() { if isSeen { draw() } }

    func go(_ row: PlainListRow) {
        said = nil
        guard let entry = Int(row.id).flatMap(book.ring.entry) else { return say("This entry was dropped meanwhile") }
        if let why = open(entry) { say("Properties: \(why)") }
    }
    private func say(_ text: String) {
        said = text
        announce(text)
    }

    // MARK: rows

    /// `old`: the rows of the entries from number `first` on. Those that are still there stay as they are.
    nonisolated static func rows(_ entries: [ProcessLogEntry], _ old: [PlainListRow], _ first: Int) -> [PlainListRow] {
        guard let start = entries.first?.number else { return [] }
        let kept = start >= first && start - first < old.count ? Array(old[(start - first)...].prefix(entries.count)) : []
        return kept + entries.dropFirst(kept.count).map(row)
    }

    nonisolated static func row(_ entry: ProcessLogEntry) -> PlainListRow {
        let unread = "It ended before Prosper could ask macOS for this"
        func cell(_ text: String?, _ why: String) -> PlainListCell { text.map { PlainListCell($0, hint: $0) } ?? PlainListCell(unknown: why) }
        let stamp = ProcessLogWords.stamp(entry.time), name = entry.name.map(ProcessLogWords.text)
        var time = PlainListCell(entry.time.formatted(date: .omitted, time: .standard), entry.time.timeIntervalSince1970, hint: stamp)
        time.whole = stamp
        if let since = entry.since { time.hint = "It ended between \(ProcessLogWords.stamp(since)) and \(stamp): two readings of the list" }

        let isPlainEnd = entry.ending.map { $0 == .code(0) } ?? true
        var kind = PlainListCell(ProcessLogWords.kind(entry.kind) + (isPlainEnd ? "" : entry.ending.map { ", \(ProcessLogWords.ending($0))" } ?? ""))
        switch entry.kind {
        case .started: kind.hint = "Started"
        case .replaced: kind.hint = "The same process was \(entry.before.map(ProcessLogWords.text) ?? "another program") before"
        case .ended: kind.hint = entry.ending.map(ProcessLogWords.whole) ?? "macOS tells how a program ended only for your own"
        }
        var named = cell(name, unread)
        if entry.isNameOld { named.hint = "Just before its end it became another program, which Prosper did not see. This is the name before that" }
        if let before = entry.before { named.hint = "\(name ?? "") was \(ProcessLogWords.text(before)) before" }
        let path = cell(entry.path.map(ProcessLogWords.text), entry.id == nil ? unread : "macOS does not tell the path")
        let parent = cell(entry.parent.map(ProcessLogWords.parent), entry.id == nil ? unread : "It has none"), user = cell(entry.user.map(ProcessLogWords.text), unread)
        let lived: PlainListCell = if entry.kind != .ended {
            PlainListCell(none: "Only an end has this")
        } else if let why = ProcessLogWords.whyNoLife(entry) {
            PlainListCell(unknown: why)
        } else {
            PlainListCell(ProcessLogWords.lived(entry.lived ?? 0), entry.lived ?? 0)
        }
        let spoken = [name ?? "A program", kind.text, stamp, "process \(entry.pid)", lived.order == .unknown ? nil : "lived \(lived.text)"].compactMap { $0 }.joined(separator: ", ")
        var row = PlainListRow(id: String(entry.number), cells: [time, kind, named, PlainListCell(String(entry.pid), Double(entry.pid)), path, parent, user, lived], spoken: spoken)
        (row.program, row.path, row.canOpen) = (entry.path, entry.path, true)
        return row
    }
}
