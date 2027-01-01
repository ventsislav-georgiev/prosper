import AppKit
import StatsCore

/// #3234: every window of the Mac, for the window "Windows". It reads only while that one can be seen.
@MainActor
final class ProcessWindowList: ObservableObject {
    nonisolated static let columns = [
        PlainListColumn(id: "app", title: "App", hint: "The app that the window belongs to.", width: 150),
        PlainListColumn(id: "title", title: "Title", hint: "The title of the window, as its app gave it to macOS.", width: 230, isWide: true),
        PlainListColumn(id: "pid", title: "PID", hint: "The number of the process that the window belongs to.", width: 72, isRight: true),
        PlainListColumn(id: "size", title: "Size", hint: "Width and height in points. Sorted by the area.", width: 118, isRight: true),
        PlainListColumn(id: "screen", title: "Screen", hint: "The screen that has most of the window.", width: 150),
        PlainListColumn(id: "shown", title: "On Screen", hint: "Whether macOS draws the window now. One that is minimized, hidden or in another space is not drawn.", width: 90),
    ]
    static let noTitles = "Titles are not shown: macOS gives them only to an app that has the Screen Recording permission."
    nonisolated static let needsPermission = "Prosper has no Screen Recording permission, so macOS does not give the title"
    nonisolated static let privateTitles = "The titles of windows can hold private text, such as the names of documents and web pages."
    static let failed = "macOS did not give the list of the windows."
    nonisolated static let away = "away", every = Duration.seconds(2)

    let list: PlainList
    @Published private(set) var status = PlainListRefresh.reading
    /// true: the titles are missing for want of the permission.
    @Published private(set) var lacksTitles = false
    /// How the last thing went, when it is worth a line.
    @Published private(set) var said: String?

    // Seams: a row reads no real window, opens no System Settings, moves no window and speaks nothing.
    var goToProcess: (Int32, @escaping (String) -> Void) -> String? = { _, _ in "the main window is not there" }
    var openPermission: () -> Void = {}
    var access = ProcessWindowAccess()
    var announce: (String) -> Void = { _ in }
    /// #3369: one for all windows of the Process Inspector, or its own.
    private let book: ProcessWindowBook
    private let pause: @Sendable () async throws -> Void

    private var windows: [String: MacWindow] = [:]
    private var loop: Task<Void, Never>?
    private(set) var isReading = false
    private var isStopped = false

    init(reader: MacWindowReader = MacWindowReader(), book: ProcessWindowBook? = nil, layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }, icons: ProcessIcons = ProcessIcons(),
         pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: ProcessWindowList.every) }) {
        (self.book, self.pause) = (book ?? ProcessWindowBook(reader: reader, least: .zero), pause)
        list = PlainList(name: "windows", columns: Self.columns, usual: .init(column: "app", ascending: true), then: .init(column: "title", ascending: true),
                         options: [PlainListOption(id: Self.away, title: "Hide Those Not on Screen", hint: "Minimized and hidden windows, those in another space, and the ones that apps keep ready and never show.")],
                         layout: layout, keep: keep)
        list.hiddenWords = "not on screen"
        list.warning = ("title", Self.privateTitles)
        list.pictures = .init(icons: icons) { row, column in column == "app" ? icons.image(for: row.program) : nil }
        list.opening = ("Go to Process", "Selects the process in the main window (Return). Choose one window first", { [weak self] in self?.go($0) })
        list.entries = { [weak self] in self?.entries($0) ?? [] }
        self.book.follow(self, wantsTitles: true)
    }

    // MARK: reading

    /// The window can be seen. Else nothing is read and nothing waits.
    var isSeen = false {
        didSet {
            guard isSeen != oldValue, !isStopped || !isSeen else { return }
            loop?.cancel()
            loop = nil
            guard isSeen else { return }
            loop = Task { [weak self, pause] in
                while !Task.isCancelled {
                    await self?.readNow(isAsked: false)
                    do { try await pause() } catch { return }
                }
            }
        }
    }

    func stop() {
        isSeen = false
        (isStopped, windows, said) = (true, [:], nil)
        list.empty()
        book.leave(self)
    }

    /// Command-R and the button.
    func refresh() { Task { [weak self] in await self?.readNow() } }

    /// One at a time: a second one while it runs is the same reading.
    func readNow(isAsked: Bool = true) async {
        guard !isReading, !isStopped else { return }
        isReading = true
        // #3668: covered while it waited for another reading, it reads nothing.
        let wasSeen = isSeen, isWanted: @MainActor () -> Bool = { [weak self] in !wasSeen || self?.isSeen == true }
        let reading = await book.windows(isAsked: isAsked, isWanted: isWanted), screens = book.reader.screens(), past = list.past()
        let made = await ProcessDetailWork.kernel {
            reading.windows.map { past.made(Self.rows($0, reading, screens), at: 0, longest: .infinity, off: []) }
        }
        isReading = false
        guard !isStopped, reading.windows != nil || isWanted() else { return }      // macOS was perhaps not asked
        guard let made, let all = reading.windows else {
            // What was read before stays, and the line says that it is old.
            let old = list.rows.isEmpty ? Self.failed : "\(Self.failed) This one is older."
            if status != old { status = old }
            return
        }
        windows = Dictionary(all.map { (String($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        let count = windows.count, shown = windows.values.count(where: \.isOnScreen)
        let new = "\(count.formatted()) \(count == 1 ? "window" : "windows"), \(shown.formatted()) on screen"
        if status != new { status = new }
        if lacksTitles == reading.mayHaveTitles { lacksTitles = !reading.mayHaveTitles }
        list.take(made)
    }

    nonisolated static func rows(_ windows: [MacWindow], _ reading: MacWindowReading, _ screens: [MacScreen]) -> [PlainListRow] {
        var seen = Set<UInt32>()
        return windows.filter { seen.insert($0.id).inserted }.map { window in
            let isHung = reading.hung.contains(window.pid), name = window.app + (isHung ? ProcessRow.hungMark : "")      // #3369
            let app = window.app.isEmpty ? PlainListCell(unknown: "macOS does not tell the name") : PlainListCell(name, hint: reading.programs[window.pid] ?? window.app)
            let title: PlainListCell = if let text = window.title, !text.isEmpty {
                PlainListCell(text, hint: text)
            } else if window.title == nil, !reading.mayHaveTitles {
                PlainListCell(unknown: needsPermission)
            } else {
                PlainListCell(none: "The window has no title")
            }
            let size = window.bounds.map { bounds in
                func points(_ side: CGFloat) -> String { Double(side).formatted(.number.precision(.fractionLength(0))) }
                return PlainListCell("\(points(bounds.width)) \u{D7} \(points(bounds.height))", Double(bounds.width * bounds.height))
            } ?? PlainListCell(unknown: "macOS does not tell the size")
            let on = window.bounds.flatMap { MacScreen.of($0, in: screens) }
            let screen = on.map { PlainListCell($0.name, hint: $0.name) } ?? PlainListCell(unknown: "The window lies outside every screen, or has no size")
            let shown = window.isOnScreen ? PlainListCell("Yes") : PlainListCell(none: "Not drawn now: minimized, hidden, in another space, or kept ready by its app")
            let spoken = [window.app.isEmpty ? "A program" : name, window.title.flatMap { $0.isEmpty ? nil : $0 }, "process \(window.pid)", window.bounds == nil ? nil : size.text,
                          on?.name, window.isOnScreen ? "on screen" : "not on screen"].compactMap { $0 }.joined(separator: ", ")
            var row = PlainListRow(id: String(window.id), cells: [app, title, PlainListCell(String(window.pid), Double(window.pid)), size, screen, shown], spoken: spoken)
            (row.program, row.canOpen, row.option) = (reading.programs[window.pid], true, window.isOnScreen ? nil : away)
            return row
        }
    }

    // MARK: what the person does

    private func say(_ text: String) {
        guard !isStopped else { return }
        said = text
        announce(text)
    }

    func go(_ row: PlainListRow) {
        guard let window = windows[row.id] else { return }
        said = nil
        if let why = goToProcess(window.pid, { [weak self] in self?.say($0) }) { say("Go to Process: \(why)") }
    }

    /// #3150's act. nil: it can be done.
    private func whyNotFront(_ rows: [PlainListRow]) -> String? {
        guard rows.count == 1, let window = rows.first.flatMap({ windows[$0.id] }) else { return "choose one window first" }
        if window.pid == access.ownPID { return "this is Prosper's own window" }
        if !access.isApp(window.pid) { return "its program is no app" }
        return access.isTrusted() ? nil : ProcessActions.whyNoAccess
    }

    private func entries(_ rows: [PlainListRow]) -> [PlainList.Main.Entry?] {
        let act = ProcessWindowAct.front, why = whyNotFront(rows)
        return [.init(title: act.title, hint: why.map { "\(act.title) is not possible: \($0)" } ?? "Shows the window before all others", isEnabled: why == nil) { [weak self] in
            if let row = rows.first { self?.bringToFront(row) }
        }]
    }

    func bringToFront(_ row: PlainListRow) {
        guard whyNotFront([row]) == nil, let window = windows[row.id] else { return }
        said = nil
        let act = access.act, app = window.app.isEmpty ? "The app" : window.app
        Task { [weak self] in
            switch await act(.front, window.pid, window.id) {
            case .done: break
            case .gone: self?.say("\(app): the window is gone")
            case .silent: self?.say("\(app) does not answer for this window")
            case .refused: self?.say("\(app): \(ProcessWindowAct.front.title) is not possible for this window")
            }
        }
    }
}
