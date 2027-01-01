import AppKit
import Combine
import StatsCore
import SwiftUI

// #3661: the tab Disk: which program reads and writes which file, how fast, and how long the disk takes. Its source runs while the
// tab can be seen, and only then.

/// What the status bar says of the rows.
struct DiskTotals: Equatable, Sendable {
    var rows = 0, programs = 0

    /// `length` 0 is the longest.
    func text(length: Int = 0) -> String {
        let all = "\(rows.formatted()) \(rows == 1 ? "file or disk" : "files and disks")"
        return length > 1 ? all : "\(all), \(programs.formatted()) \(programs == 1 ? "program" : "programs")"
    }
}

/// What was read and written, while the tab can be seen. It belongs to the window's frame; without a source it does nothing.
@MainActor
final class ProcessDiskLive: ObservableObject, ProcessTabField {
    typealias Feed = (source: any DiskTraceSource, threads: DiskThreads.Read)
    enum State: Equatable { case late, paused, given, over(DiskTraceEnd) }
    static let name = "Disk"
    /// Its line under the list, when something could not be done.
    static let noteID = "disk"
    static let missed = "Some activity was missed, so these sums are too small."

    /// #3676: where the tab explains itself. No number says how much macOS left out.
    static let about = "macOS leaves out some activity when there is a lot of it and does not say how much, so no sum here is complete. While this tab is in front, macOS pauses its own background recording of such activity."

    /// THE ONE PLACE that decides whether the app has this tab. nil: no source, so it is in no window and no menu.
    static let feedOfApp: (@MainActor () -> Feed)? = { (DiskTraceOfHelper(ProcessInspectorWindow.shared.details.allFacts.client), DiskThreads.live) }

    @Published private(set) var state = State.late
    @Published private(set) var totals = DiskTotals()
    @Published private(set) var hasMissed = false
    private(set) var list = ProcessDiskLive.list()
    var feed: Feed?
    /// Seconds that never go back.
    var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var pause: ProcessInspectorModel.Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) }
    var reveal: (URL) -> Void = { _ in }
    /// Where the facts of all programs are turned on; nil: the panel of this window.
    var allow: (() -> Void)?
    /// Locked, asleep, or another user is in front.
    var isScreenHidden = false { didSet { if isScreenHidden != oldValue { look() } } }

    private weak var model: ProcessInspectorModel?
    private var watch: AnyCancellable?, watchFacts: AnyCancellable?, refresh = ProcessRefreshState(), screen: DiskScreenWatch?
    private var desk = DiskDesk(), inbox: DiskInbox?, began: Double?
    private var reading: Task<Void, Never>?, waiting: Task<Void, Never>?
    private var programs: [String: ProcessIdentity] = [:]
    private var isStarted = false, wasOn = false, isRunning = false, isRevealing = false
    /// Asked for while a batch is read: one more follows it.
    private var isAsked = false
    /// Said once, not again each time the tab is shown and finds the same.
    private var said: DiskTraceEnd?

    private static func list(_ layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }) -> PlainList {
        let list = PlainList(name: "disk", columns: DiskColumn.all, usual: DiskColumn.usual, then: DiskColumn.then, layout: layout, keep: keep)
        list.isPrivate = true           // what the programs of this Mac read and write goes into no file, and into no clipboard history
        return list
    }

    /// Before its views are made.
    func use(_ layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }) {
        list = Self.list(layout, keep: keep)
        dress()
    }

    /// This Mac, and the kept columns. Without a source nothing is read and nobody watches.
    func goLive() {
        guard let make = Self.feedOfApp else { return }
        use(Preferences.processInspectorList("disk"), keep: { Preferences.keepProcessInspectorList("disk", $0) })
        feed = make()
        reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        screen = DiskScreenWatch { [weak self] in self?.isScreenHidden = $0 }
    }

    /// Before the window has its views: the list looks at `main` when its view is made.
    func join(_ model: ProcessInspectorModel) {
        self.model = model
        dress()
    }

    private func dress() {
        list.focusField = { [weak model] in model?.find() }
        list.copying = [("Copy Path", "Copy Paths", { $0.path })]
        list.opening = ("Go to Process", "Selects the program in the tab Processes (Return)", { [weak self] in self?.goToProcess($0) })
        list.openingHint = { [weak self] in self?.whyNot($0) }
        var main = PlainList.Main(iconColumn: DiskColumn.name.rawValue, icons: ProcessIcons())
        main.onRefresh = { [weak self, weak model] in if model?.isAsking == false { self?.renew() } }
        main.onPause = { [weak model] in if model?.isAsking == false { model?.togglePause() } }
        main.onTab = { [weak model] in model?.tab(from: .table, back: $0) ?? false }
        main.onTable = { [weak model] focus in model?.focusTable = focus }
        main.entries = { [weak self] rows in
            let one = rows.count == 1 ? rows.first : nil
            let hint = one == nil ? "Show in Finder: select one row" : one?.path == nil ? "Show in Finder is not possible: macOS did not say the whole path" : "Selects the file or folder in the Finder"
            return [.init(title: "Show in Finder", hint: hint, isEnabled: one?.path != nil) { [weak self] in if let one { self?.showInFinder(one) } }]
        }
        list.main = main
    }

    func start() {
        isStarted = true
        watch = model?.$refresh.sink { [weak self] in
            self?.refresh = $0          // the model has it only after this
            self?.look()
        }
        // #3666: allowed now, so what was refused is tried again. The state has changed only after this.
        watchFacts = model?.frame.helper.$state.dropFirst().filter { $0 == .on(nil) }.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in if let self, state == .over(.notAllowed) { renew() } }
        }
    }

    func stop() {
        isStarted = false
        close()
        reading?.cancel()
        (reading, watch, watchFacts, model, feed, screen, allow) = (nil, nil, nil, nil, nil, nil, nil)
        (list.main, list.focusField, list.focusTable, list.opening, list.openingHint) = (nil, nil, nil, nil, nil)
        list.copying = []
        list.empty()
        (desk, programs, reveal) = (DiskDesk(), [:], { _ in })
        (wasOn, isAsked, said, began) = (false, false, nil, nil)
    }

    // MARK: when the source runs

    /// The tab is chosen, and its window and the screen can be seen.
    var isSeen: Bool { isStarted && !isScreenHidden && model.map { $0.frame.isOnDisk && !$0.isCovered } == true }
    var isReading: Bool { reading != nil }

    /// The tab, the cover, the screen, the pause or the interval changed.
    func look() {
        let isOn = isSeen && !refresh.isPaused && feed != nil
        defer { wasOn = isOn }
        guard isOn else {
            if wasOn { close() }
            if isSeen, refresh.isPaused { state = .paused }
            return
        }
        if !wasOn { open() } else if waiting != nil { wait() }
    }

    /// A new run. What an older one still says goes to an inbox that nobody reads.
    private func open() {
        guard let feed, !isRunning else { return }
        let inbox = DiskInbox { [weak self] in DispatchQueue.main.async { self?.hasEnded() } }
        (self.inbox, began, isRunning) = (inbox, clock(), true)
        if state != .given { state = .late }
        feed.source.start { inbox.tell($0) }
        wait()
    }

    private func close() {
        halt()
        inbox?.close()
        inbox = nil
    }

    private func halt() {
        waiting?.cancel()
        waiting = nil
        guard isRunning else { return }
        isRunning = false
        feed?.source.stop()
    }

    /// The source says that nothing more comes: what it sent is read, and then no timer runs.
    private func hasEnded() {
        guard isRunning, inbox?.end != nil else { return }
        halt()
        ask()
    }

    /// One batch, and never two at once.
    private func ask() {
        guard let inbox, let (source, threads) = feed else { return }
        guard reading == nil else { return isAsked = true }
        waiting?.cancel()
        waiting = nil
        let desk = desk, began = began, now = clock(), end = isRunning ? nil : inbox.end
        self.began = nil
        reading = Task { [weak self] in
            let batch = await ProcessDetailWork.kernel { desk.read(inbox, began: began, threads) }
            let told: OtherThreads? = if let batch, !batch.strangers.isEmpty { await source.others() } else { nil }
            let past = self?.list.past(), all = self?.model?.last ?? [], off = self?.model?.coloursOff ?? []
            let made = await ProcessDetailWork.kernel { () -> (rows: DiskRows, list: PlainListMade)? in
                guard let batch, let past else { return nil }
                let rows = desk.rows(batch, at: now, isLast: end != nil, told: told, list: all)
                return (rows, past.made(rows.rows, at: 0, longest: .infinity, off: off))
            }
            guard let self, !Task.isCancelled else { return }
            if let made, self.inbox === inbox { take(made.rows, made.list, end) }
            self.reading = nil
            let again = isAsked
            isAsked = false
            if again { ask() }
            if reading == nil, waiting == nil, isRunning { wait() }
        }
    }

    private func take(_ rows: DiskRows, _ made: PlainListMade, _ end: DiskTraceEnd?) {
        list.take(made)
        programs = rows.programs
        let new = DiskTotals(rows: rows.rows.count, programs: rows.programCount)
        if totals != new { totals = new }
        if hasMissed != rows.hasMissed { hasMissed = rows.hasMissed }
        let now = end.map { State.over($0) } ?? .given
        if state != now { state = now }
        if let end, said != end { model?.announce(Self.sentence(end)) }
        said = end
    }

    private func wait() {
        waiting?.cancel()
        let time = refresh.interval.time, pause = pause
        waiting = Task { [weak self] in
            do { try await pause(time) } catch { return }
            guard !Task.isCancelled, let self else { return }
            waiting = nil
            ask()
        }
    }

    // MARK: what the person does

    /// Refresh: the next batch now, or a new run when the last one has ended.
    func renew() {
        guard wasOn else { return }
        if isRunning { return ask() }
        guard reading == nil else { return }
        close()
        said = nil
        open()
    }

    private func turnOnFacts() {
        guard let model, !model.isAsking else { return }
        if let allow { allow() } else { model.choice.openHelper() }         // as in the menu Tools
    }

    /// nil: it can go there.
    private func whyNot(_ rows: [PlainListRow]) -> String? {
        guard let row = rows.first, rows.count == 1 else { return "Go to Process: select one row" }
        guard !row.canOpen else { return nil }
        return programs[row.id] == nil ? "Go to Process is not possible: it could not be told which program this is" : "Go to Process is not possible: the program has ended"
    }
    /// By the identity of the thread table alone: a name in the text can be anybody's.
    private func goToProcess(_ row: PlainListRow) {
        guard let model, !model.isAsking, row.canOpen, let id = programs[row.id] else { return }
        tell(model.goToProgram(id.pid, id).map { "Go to Process: \($0)" })
    }
    private func showInFinder(_ row: PlainListRow) {
        guard !isRevealing, let path = row.path else { return }
        isRevealing = true
        Task { [weak self] in
            // The link itself; nil: nothing is there.
            let isFolder = await ProcessDetailWork.files { () -> Bool? in
                var info = stat()
                return lstat(path, &info) == 0 ? info.st_mode & S_IFMT == S_IFDIR : nil
            }
            guard let self else { return }
            isRevealing = false
            guard isStarted else { return }
            if let isFolder { reveal(URL(fileURLWithPath: path, isDirectory: isFolder)) }
            tell(isFolder == nil ? "Show in Finder: it is no longer there" : nil)
        }
    }
    private func tell(_ why: String?) {
        model?.frame.services.actions.forget(Self.noteID)
        if let why { model?.frame.services.actions.tell(Self.noteID, why) }
    }

    // MARK: words

    static func sentence(_ end: DiskTraceEnd) -> String {
        switch end {
        case .busy: "Another program uses the disk trace of macOS. Only one can at a time."
        case .notAllowed: "This needs the facts of all programs, and they are off."
        case .ended: "The disk trace of macOS has ended."
        }
    }
    /// In place of the rows; above the missed line when there are rows and the source has ended.
    var instead: String? {
        switch state {
        case .late: totals.rows == 0 ? "Reading what the disks do\u{2026}" : nil
        case .paused: totals.rows == 0 ? "Paused. Nothing is read from the disk trace." : nil
        case .given: totals.rows == 0 ? "macOS has told of nothing read or written yet." : nil
        case .over(let end): Self.sentence(end)
        }
    }
    /// At most one.
    var button: (title: String, hint: String, run: () -> Void)? {
        switch state {
        case .late, .paused, .given: nil
        case .over(.notAllowed): ("Allow\u{2026}", "Says what it is for and turns it on", { [weak self] in self?.turnOnFacts() })
        case .over(.busy), .over(.ended): ("Try Again", "Starts the disk trace once more (\u{2318}R)", { [weak self] in self?.renew() })
        }
    }
    func field(length: Int) -> ProcessStatusBar.Field {
        guard totals.rows > 0 else { return .init(id: "disk", text: "Disk: \(ProcessCellContent.dash)", tip: [instead, Self.about].compactMap { $0 }.joined(separator: " ")) }
        return .init(id: "disk", text: totals.text(length: length), tip: "All rows of the list, also those that a search hides. They are counted only while this tab is shown. \(Self.about)")
    }
}

struct ProcessDiskTab: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var live: ProcessDiskLive
    let model: ProcessInspectorModel

    var body: some View {
        let isEmpty = live.totals.rows == 0
        VStack(spacing: 0) {
            PlainListView(list: live.list, instead: nil, status: "", isBare: true)
                .overlay {
                    if isEmpty, let text = live.instead {
                        VStack(spacing: sz(10)) {
                            Text(text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                            button
                        }
                        .padding(sz(20))
                    }
                }
            if !isEmpty, let text = live.instead { line(text) { button } }
            if live.hasMissed { line(ProcessDiskLive.missed) { EmptyView() } }
        }
        .onDisappear { [weak model] in model?.keysToTheOpenTab() }
    }

    @ViewBuilder private var button: some View {
        if let one = live.button { ProcessSmallButton(title: one.title, hint: one.hint, isOn: true, action: one.run) }
    }

    private func line(_ text: String, @ViewBuilder _ more: () -> some View) -> some View {
        HStack(spacing: sz(8)) {
            Text(text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            more()
        }
        .padding(.horizontal, sz(8)).padding(.vertical, sz(3)).frame(maxWidth: .infinity, minHeight: sz(22), alignment: .leading)
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
