import AppKit
import StatsCore
import UniformTypeIdentifiers

/// The apps in the Dock, by pid and with their names.
@MainActor
struct ProcessLabApps {
    var names: @MainActor () -> [Int32: String]
    /// Tells when there may be another one, until the answer is dropped.
    var watch: @MainActor (_ changed: @escaping @MainActor () -> Void) -> AnyObject?
    /// #3511: tells once that the program with this pid has ended, also if it had before, until the answer is dropped.
    var ends: @MainActor (_ pid: Int32, _ ended: @escaping @MainActor () -> Void) -> AnyObject

    static let live = ProcessLabApps(
        names: {
            Dictionary(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
                .map { ($0.processIdentifier, $0.localizedName ?? "") }, uniquingKeysWith: { first, _ in first })
        },
        watch: { changed in
            final class Observer {
                let token: any NSObjectProtocol
                init(_ token: any NSObjectProtocol) { self.token = token }
                deinit { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            }
            return Observer(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { changed() }
            })
        },
        ends: { pid, ended in
            final class Exit {
                let source: any DispatchSourceProcess
                init(_ source: any DispatchSourceProcess) { self.source = source }
                deinit { source.cancel() }
            }
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { ended() } }
            source.resume()
            return Exit(source)
        })
}

/// "Start a Program…": asks which one, and starts it as the Finder does.
@MainActor
struct ProcessLabStarter {
    /// nil: the person chose none.
    var choose: @MainActor () async -> URL?
    /// Its pid.
    var launch: @MainActor (URL) async throws -> Int32

    static let live = ProcessLabStarter(
        choose: {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.application]
            panel.allowsMultipleSelection = false
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.message = "Process Lab starts this program and selects it in the list."
            panel.prompt = "Start"
            return await withCheckedContinuation { waiting in
                panel.begin { answer in waiting.resume(returning: answer == .OK ? panel.url : nil) }
            }
        },
        launch: { url in
            let how = NSWorkspace.OpenConfiguration()
            how.activates = false
            return try await withCheckedThrowingContinuation { waiting in
                // Not called on the main thread.
                NSWorkspace.shared.openApplication(at: url, configuration: how) { @Sendable app, error in
                    if let app { waiting.resume(returning: app.processIdentifier) } else { waiting.resume(throwing: error ?? CocoaError(.executableLoad)) }
                }
            }
        })
}

/// #3372: the list from which the person picks the program that Process Lab opens. It opens nothing itself: `onPick` gets
/// the program. It reads only while `isSeen`.
@MainActor
final class ProcessLabPicker: ObservableObject {
    /// Those that fit the search, in their order.
    @Published private(set) var rows: [ProcessLabRow] = []
    @Published var search = "" { didSet { if search != oldValue { arrange() } } }
    @Published private(set) var isOnlyMine = true
    /// It stays when its row is hidden by the search, and goes with the program.
    @Published private(set) var selected: ProcessIdentity?
    /// Beside the button: why the program was not started.
    @Published private(set) var startProblem: String?
    @Published private(set) var isStarting = false
    /// Why the list does not change by itself.
    @Published private(set) var watchProblem: String?
    enum State { case reading, failed, there }
    @Published private(set) var state = State.reading
    /// All that the choice "Only my programs" lets in.
    @Published private(set) var count = 0

    var onPick: (ProcessLabChoice) -> Void = { _ in }
    /// Escape without a search.
    var onLeave: () -> Void = {}
    var put: ([String]) -> Void = { PlainListController.put($0) }
    let icons: ProcessIcons
    /// Set by the view.
    var focusField: (() -> Void)?, focusTable: (() -> Void)?
    /// To be scrolled to, once.
    var sought: ProcessIdentity?

    private let calls: () -> ProcessLabCalls, apps: ProcessLabApps, starter: ProcessLabStarter, recentStore: ProcessLabRecents
    private let now: () -> Date
    private(set) var recents: [ProcessLabRecent] { didSet { tellOffers() } }
    /// #3511
    let offers: ProcessLabOffers
    /// #3511: a person looks at the list; it is not only read for "Open Again".
    var isListOpen = false { didSet { tellOffers() } }
    private var reader: ProcessLabReader?, appWatch: AnyObject?
    /// Goes up with each reader: what an older one still says does not count.
    private var generation = 0
    private var openedAt: Date?, isOver = false
    private var living: [ProcessLabRow] = [], ended: [ProcessLabRow] = []
    /// Of this reader; nil: it has said nothing yet.
    private var found: [ProcessLabFound]?
    private var turn = 0, awaited: (pid: Int32, turn: Int)?

    init(calls: @escaping () -> ProcessLabCalls = ProcessLabCalls.live, apps: ProcessLabApps = .live, starter: ProcessLabStarter = .live,
         recents: ProcessLabRecents, icons: ProcessIcons = ProcessIcons(), now: @escaping () -> Date = { Date() },
         declined: ProcessLabDeclined = ProcessLabDeclined()) {
        (self.calls, self.apps, self.starter, recentStore, self.icons, self.now) = (calls, apps, starter, recents, icons, now)
        self.recents = recents.load()
        offers = ProcessLabOffers(calls: calls, apps: apps, declined: declined)
        offers.onOpen = { [weak self] in self?.hand($0) }
        tellOffers()
    }

    // MARK: the list

    /// The window can be seen. Hidden, nothing is read; the rows stay.
    var isSeen = false {
        didSet {
            guard isSeen != oldValue, !isOver else { return }
            if isSeen { begin() } else { end() }
        }
    }

    /// The window is closed, for good.
    func stop() {
        isOver = true
        awaited = nil
        offers.isSeen = false
        end()
    }

    private func begin() {
        if openedAt == nil { openedAt = now() }
        generation += 1
        (found, turn) = (nil, 0)
        if awaited != nil { awaited?.turn = 0 }
        let mine = generation
        let reader = ProcessLabReader(calls(), all: !isOnlyMine) { [weak self] reading in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.take(reading, mine) } }
        }
        self.reader = reader
        watchProblem = reader.start().map { "The list does not change by itself: \(ProcessText.shown($0))" }
        appWatch = apps.watch { [weak self] in self?.build() }
    }

    private func end() {
        generation += 1
        reader?.stop()
        (reader, appWatch) = (nil, nil)
    }

    func show(onlyMine: Bool) {
        guard onlyMine != isOnlyMine else { return }
        isOnlyMine = onlyMine
        guard isSeen, !isOver else { return }
        end()
        begin()
    }

    private func take(_ reading: ProcessLabReading, _ from: Int) {
        guard from == generation else { return }
        guard let new = reading.programs else {
            if living.isEmpty { state = .failed }
            return
        }
        // Not after a gap: what ended while nobody looked, or is not asked for any more, is only not there.
        if let old = found {
            let there = Set(new.map(\.seen.id))
            if there != Set(old.map(\.seen.id)) {
                ended = living.filter { !there.contains($0.id) }
                for place in ended.indices { ended[place].hasEnded = true }
            }
        } else {
            ended = []
        }
        found = new
        state = .there
        build()
        settle(reading.turn)
    }

    private func build() {
        guard let found else { return }
        let names = apps.names(), old = Dictionary(living.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        living = found.map { one in
            let isNew = openedAt.map { one.seen.id.started >= $0 } ?? false, isApp = names[one.seen.id.pid] != nil
            // Its texts are cleaned and folded once.
            if let row = old[one.seen.id], row.found == one, row.isApp == isApp { return row }
            return ProcessLabRow(one, appName: names[one.seen.id.pid], isNew: isNew)
        }
        if let selected, !(living + ended).contains(where: { $0.id == selected }) { self.selected = nil }
        if count != living.count { count = living.count }
        arrange()
        tellOffers()
    }

    private func tellOffers() {
        offers.ticked = recents.filter(\.isOffered)
        if isListOpen { offers.listed = Set(living.filter { row in offers.ticked.contains { $0.isOf(row.found) } }.map(\.id)) }
    }

    private func arrange() {
        let new = ProcessLabRow.arranged(living + ended, search: ProcessLabSearch(search), recents: recents)
        if new != rows { rows = new }
    }

    // MARK: the chosen one

    /// nil: none, or the search hides it.
    var chosen: ProcessLabRow? { selected.flatMap { id in rows.first { $0.id == id } } }
    /// Why Open is off; nil: it is on.
    var whyNot: String? { chosen.map { $0.refusal?.words } ?? "Select a program first" }

    func select(_ id: ProcessIdentity?) { if id != selected { selected = id } }

    func open(_ id: ProcessIdentity? = nil) {
        guard let row = id.map({ id in rows.first { $0.id == id } }) ?? chosen, let choice = row.choice else { return }
        hand(choice)
    }

    /// #3558: the practice program comes here too, which was not chosen in the list.
    func hand(_ choice: ProcessLabChoice) {
        recents = ProcessLabRecent.adding(choice, to: recents)
        recentStore.save(recents)
        arrange()
        onPick(choice)
    }

    /// #3511: nil: it was not opened here before.
    func isOffered(_ row: ProcessLabRow) -> Bool? { recents.first { $0.isOf(row.found) }?.isOffered }

    func offer(_ row: ProcessLabRow, _ isOn: Bool) {
        guard let place = recents.firstIndex(where: { $0.isOf(row.found) }) else { return }
        recents[place].isOffered = isOn
        recentStore.save(recents)
    }

    /// Return in the search field: opens the chosen one, or first chooses the topmost.
    func submit() {
        if chosen != nil { return open() }
        select(rows.first?.id)
        sought = selected
    }

    func escape() { if search.isEmpty { onLeave() } else { search = "" } }

    func copy() { if let chosen { put([PlainListController.line(chosen.copied)]) } }

    // MARK: Start a Program…

    func start() async {
        guard !isStarting, !isOver else { return }
        isStarting = true
        defer { isStarting = false }
        startProblem = nil
        guard let url = await starter.choose(), !isOver else { return }
        do {
            let pid = try await starter.launch(url)
            guard !isOver else { return }
            guard pid > 0 else { return startProblem = Self.endedAtOnce }
            turn += 1
            awaited = (pid, turn)
            reader?.read(turn: turn)
        } catch {
            guard !isOver else { return }
            startProblem = "Not started: \(ProcessText.shown(error.localizedDescription))"
        }
    }
    static let endedAtOnce = "The program ended right after its start."

    /// The started program is in the list, or a list taken after its start does not have it.
    private func settle(_ turn: Int) {
        guard let awaited else { return }
        if let row = living.first(where: { $0.id.pid == awaited.pid }) {
            self.awaited = nil
            if !row.fits(ProcessLabSearch(search)) { search = "" }
            sought = row.id
            select(row.id)
        } else if turn >= awaited.turn {
            self.awaited = nil
            startProblem = Self.endedAtOnce
        }
    }
}
