import AppKit
import StatsCore

/// #3375: who has this file open: the search of the window "Find Open Files". The words and what was found live here, while
/// that window is open, and nowhere else: neither kept nor logged.
@MainActor
final class ProcessFileFinder: ObservableObject {
    typealias Program = ProcessFileSearchSource.Program
    /// More rows than anybody reads; the rest is only counted.
    nonisolated static let mostRows = 20_000
    nonisolated static let mostAtOnce = 4
    static let modes: [RowSearch.Mode] = [.matchCase, .regex]
    static let idle = "Type a part of a path or a name and press Return, or drop files or folders here."
    static let nothing = "Nothing was found in the programs that were searched."
    static let noList = "macOS did not give the list of the programs."
    static let notYet = "Nothing was searched yet."

    let list: PlainList
    @Published private(set) var search = RowSearch()
    /// The paths that were dropped, until the words are changed.
    @Published private(set) var places: [String] = []
    @Published private(set) var problem: RowSearchProblem?
    @Published private(set) var isRunning = false
    @Published private(set) var status = ""
    /// In place of the rows.
    @Published private(set) var instead: String? = idle
    /// How the last thing went, when it is worth a line.
    @Published private(set) var said: String?
    private(set) var count = ProcessFileSearchCount()

    // Seams: a row reads no real program, opens no window and no Finder, and speaks nothing.
    var goToProcess: (Int32, @escaping (String) -> Void) -> String? = { _, _ in "the main window is not there" }
    var openProperties: (Program) -> String? = { _ in "the main window is not there" }
    var reveal: (URL) -> Void = { _ in }
    var announce: (String) -> Void = { _ in }
    /// How long one program may take, and how long the list stands still between two changes.
    var patience: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    var gap: @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(100)) }
    /// Follows the links of a dropped path; its disk may not answer.
    var real: @Sendable (String) -> String? = { CleanupFinder.realPath($0) }
    private let source: ProcessFileSearchSource

    /// What was asked of one program: how long it may take, and whether its answer is still wanted.
    private struct Call { let clock: Task<Void, Never>, visit: ProcessWanted }
    /// The links of the dropped paths are being followed.
    private var following: Call?
    private var run = 0, query = ProcessFileQuery(RowSearch())
    private var waiting: [Program] = [], asked: [ProcessIdentity: Call] = [:], total = 0
    private var rows: [PlainListRow] = [], found = 0, owners: [String: Program] = [:]
    /// The list of the programs is there.
    private var hasBegun = false
    private var isShowing = false, isShowWanted = false, isStopped = false, isRevealing = false

    init(source: ProcessFileSearchSource, layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }, icons: ProcessIcons = ProcessIcons()) {
        self.source = source
        list = PlainList(name: "open files", columns: ProcessFileSearchColumn.allCases.map(\.column), usual: .init(column: "program", ascending: true), then: .init(column: "name", ascending: true), layout: layout, keep: keep)
        list.warning = ("name", "The names of files can be private.")
        list.pictures = .init(icons: icons) { row, column in column == "program" ? icons.image(for: row.program) : nil }
        list.opening = ("Go to Process", "Selects the process in the main window (Return). Choose one line first", { [weak self] in self?.go($0) })
        list.copying = [("Copy Path", "Copy Paths", { $0.path })]
        list.entries = { [weak self] in self?.entries($0) ?? [] }
    }

    // MARK: what is looked for

    func type(_ text: String) {
        guard text != search.text else { return }
        (search.text, places) = (text, [])
        problem = ProcessFileQuery(search).matcher.problem
    }

    func toggle(_ mode: RowSearch.Mode) {
        search.toggle(mode)
        // #3489: the places that were dropped are no words: the mode is for the next ones.
        if places.isEmpty { problem = ProcessFileQuery(search).matcher.problem }
    }

    /// Of files and folders that were dropped: their places are looked for, not their names. false: none is a file.
    @discardableResult
    func drop(_ urls: [URL]) -> Bool {
        let paths = urls.filter(\.isFileURL).map { url in
            let path = url.standardizedFileURL.path(percentEncoded: false)
            return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        guard !isStopped, !paths.isEmpty else { return false }
        search.text = paths.joined(separator: ", ")
        (places, problem) = (paths, nil)
        start()
        return true
    }

    var canStart: Bool { !places.isEmpty || search.isOn && problem == nil }

    // MARK: the search

    /// The window can be seen. Else no other program is asked; the search goes on when it can be seen again.
    var isSeen = true { didSet { if isSeen { pump() } } }

    /// Return, Find and Command-R.
    func start() {
        guard canStart, !isStopped else { return }
        endCalls()
        run += 1
        (count, total, found) = (ProcessFileSearchCount(), 0, 0)
        (rows, owners, said, hasBegun) = ([], [:], nil, false)
        list.empty()
        (isRunning, instead, status) = (true, PlainListRefresh.searching, PlainListRefresh.searching)
        if places.isEmpty { ask(run, ProcessFileQuery(search)) } else { follow(places, run) }
    }

    /// #3489: a dropped path can lie on a disk that does not answer: after `patience` it is looked for as it was dropped.
    private func follow(_ paths: [String], _ run: Int) {
        let visit = ProcessWanted(), patience = patience, real = real
        let clock = Task { [weak self] in
            do { try await patience() } catch { return }
            self?.followed(run, ProcessFileQuery(places: paths, real: { _ in nil }))
        }
        following = Call(clock: clock, visit: visit)
        Task { [weak self] in
            let query = await ProcessFileSearch.links.run(isWanted: { visit.isOn }) { ProcessFileQuery(places: paths, real: { visit.isOn ? real($0) : nil }) }
            if let query { self?.followed(run, query) }
        }
    }

    /// The first answer counts: where the links lead, or that it took too long.
    private func followed(_ run: Int, _ query: ProcessFileQuery) {
        guard isOn(run), let call = following else { return }
        following = nil
        leave([call])
        ask(run, query)
    }

    private func ask(_ run: Int, _ query: ProcessFileQuery) {
        let programs = source.programs
        Task { [weak self] in
            let all = await ProcessDetailWork.kernel { programs() }
            self?.begin(run, query, all)
        }
    }

    private func isOn(_ run: Int) -> Bool { isRunning && self.run == run }

    private func begin(_ run: Int, _ query: ProcessFileQuery, _ all: [Program]?) {
        guard isOn(run) else { return }
        guard let all else {
            (isRunning, instead, status) = (false, Self.noList, Self.noList)
            return
        }
        (self.query, hasBegun) = (query, true)
        waiting = all.filter(\.isOwn).reversed()
        (total, count.others) = (waiting.count, all.count - waiting.count)
        tell()
        pump()
    }

    /// Asks the next programs, a few at a time.
    private func pump() {
        while isRunning, isSeen, asked.count < Self.mostAtOnce, let program = waiting.popLast() {
            let run = run, visit = ProcessWanted(), query = query, source = source, patience = patience
            let clock = Task { [weak self] in
                do { try await patience() } catch { return }
                self?.take(program, ProcessFileFound(end: .silent), run)
            }
            asked[program.id] = Call(clock: clock, visit: visit)
            Task { [weak self] in
                if let found = await ProcessFileSearch.look(program, query, source, visit) { self?.take(program, found, run) }
            }
        }
        if hasBegun, isRunning, waiting.isEmpty, asked.isEmpty { end() }
    }

    /// The first answer for a program counts: its own, or that it took too long.
    private func take(_ program: Program, _ one: ProcessFileFound, _ run: Int) {
        guard isOn(run), let call = asked.removeValue(forKey: program.id) else { return }
        leave([call])       // #3386: nothing of a read that took too long goes on beside the next ones
        count.take(one.end)
        if !one.rows.isEmpty {
            found += one.rows.count
            let new = one.rows.prefix(max(Self.mostRows - rows.count, 0)).map { one.end == .ended ? ProcessFileSearch.ended($0) : $0 }
            for row in new { owners[row.id] = program }
            rows += new
            show()
        }
        if one.end == .tooSlow {
            waiting.append(program)
            problem = .slow
            return end(isWhole: false)
        }
        tell()
        pump()
    }

    /// Stop, and Escape while it runs.
    func halt() { if isRunning { end(isWhole: false) } }

    private func endCalls() {
        leave(Array(asked.values) + (following.map { [$0] } ?? []))
        (asked, waiting, following) = ([:], [], nil)
    }

    private func leave(_ calls: [Call]) {
        for call in calls {
            call.clock.cancel()
            call.visit.stop()
        }
        ProcessFileSearch.sweep()
    }

    private func end(isWhole: Bool = true) {
        count.left = isWhole ? 0 : waiting.count + asked.count
        isRunning = false
        endCalls()
        guard hasBegun else {
            (instead, status) = (Self.notYet, "Stopped. \(Self.notYet)")
            announce(status)
            return
        }
        instead = found == 0 ? Self.nothing : nil
        tell(isWhole ? "" : "Stopped. ")
        announce(status)
        show()
        if isWhole { lookForEnded() }
    }

    private func tell(_ before: String = "") {
        let shown = found > rows.count ? "Showing \(rows.count.formatted()) of \(found.formatted()) found" : "\(found.formatted()) found"
        let new = isRunning ? "\(PlainListRefresh.searching) \(count.searched.formatted()) of \(ProcessFileSearchCount.programs(total)), \(shown)" : "\(before)\(shown). \(count.line)"
        if new != status { status = new }
    }

    /// Puts what was found in order beside the main thread; what comes meanwhile is shown together a moment later.
    private func show() {
        guard !isStopped else { return }
        guard !isShowing else { return isShowWanted = true }
        (isShowing, isShowWanted) = (true, false)
        let past = list.past(), rows = rows, run = run, gap = gap
        Task { [weak self] in
            let made = await ProcessDetailWork.kernel { past.made(rows, at: 0, longest: .infinity, off: []) }
            if let self, !isStopped, self.run == run { list.take(made) }
            if self?.isRunning == true { await gap() }
            guard let self else { return }
            isShowing = false
            if isShowWanted { show() }
        }
    }

    /// The window was closed.
    func stop() {
        isRunning = false
        endCalls()
        isStopped = true
        (search, places, problem, said, status) = (RowSearch(), [], nil, nil, "")
        (rows, owners) = ([], [:])
        list.empty()
    }

    // MARK: programs that have ended

    /// At the end of a search and when the window is used again. No file is asked for.
    func lookForEnded() {
        guard !owners.isEmpty, !isStopped else { return }
        let run = run, programs = source.programs
        Task { [weak self] in
            guard let all = await ProcessDetailWork.kernel({ programs() }) else { return }
            let there = Set(all.map(\.id))
            guard let self, self.run == run else { return }
            mark { !there.contains($0) }
        }
    }

    private func mark(_ hasEnded: (ProcessIdentity) -> Bool) {
        var isOther = false
        rows = rows.map { row in
            guard row.kind != .ended, let program = owners[row.id], hasEnded(program.id) else { return row }
            isOther = true
            return ProcessFileSearch.ended(row)
        }
        if isOther { show() }
    }

    // MARK: what the person does

    private func say(_ text: String) {
        guard !isStopped else { return }
        said = text
        announce(text)
    }

    /// Runs `act` if the program of this row is still there: its number may be another program's by now.
    private func ifThere(_ row: PlainListRow, _ act: @escaping (Program) -> Void) {
        guard let program = owners[row.id] else { return }
        said = nil
        let programs = source.programs
        Task { [weak self] in
            let all = await ProcessDetailWork.kernel { programs() }
            guard let self, !isStopped else { return }
            if let all, !all.contains(where: { $0.id == program.id }) {
                mark { $0 == program.id }
                return say("\(ProcessText.shown(program.name)) has ended")
            }
            act(program)
        }
    }

    func go(_ row: PlainListRow) {
        ifThere(row) { [weak self] program in
            if let why = self?.goToProcess(program.id.pid, { [weak self] in self?.say($0) }) { self?.say("Go to Process: \(why)") }
        }
    }

    func properties(_ row: PlainListRow) {
        ifThere(row) { [weak self] program in if let why = self?.openProperties(program) { self?.say("Properties: \(why)") } }
    }

    /// Also after the program has ended. One at a time: its disk may not answer.
    func showInFinder(_ row: PlainListRow) {
        guard !isRevealing, let path = row.path else { return }
        (isRevealing, said) = (true, nil)
        Task { [weak self] in
            let isFolder = await ProcessDetailWork.files { () -> Bool? in
                var info = stat()
                return lstat(path, &info) == 0 ? info.st_mode & S_IFMT == S_IFDIR : nil
            }
            guard let self else { return }
            isRevealing = false
            guard !isStopped else { return }
            if let isFolder { reveal(URL(fileURLWithPath: path, isDirectory: isFolder)) } else { say("Show in Finder: it is no longer there") }
        }
    }

    private func entries(_ rows: [PlainListRow]) -> [PlainList.Main.Entry?] {
        let one = rows.count == 1 ? rows.first : nil
        return [
            .init(title: "Properties", hint: one == nil ? "Properties: choose one line first" : "Opens the window of this program", isEnabled: one != nil) { [weak self] in if let one { self?.properties(one) } },
            .init(title: "Show in Finder", hint: one == nil ? "Show in Finder: choose one line first" : one?.path == nil ? "Show in Finder is not possible: this has no path" : "Selects the file or folder in the Finder",
                  isEnabled: one?.path != nil) { [weak self] in if let one { self?.showInFinder(one) } },
        ]
    }

    /// Escape: ends the search, then empties the words. false: there was nothing to do.
    func escape() -> Bool {
        if isRunning { halt(); return true }
        guard !search.text.isEmpty else { return false }
        type("")
        return true
    }
}

extension PlainListRefresh { static let searching = "Searching\u{2026}" }
