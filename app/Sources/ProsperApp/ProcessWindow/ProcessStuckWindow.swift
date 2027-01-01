import AppKit
import ProsperClipboard
import StatsCore
import SwiftUI

// #3103: "Why Is It Stuck": one look at a program, one sentence, and the stacks of its threads. It looks when it is opened and
// when it is asked to, never by itself.

/// One program's window. The report lives here, while the window is open, and nowhere else.
@MainActor
final class ProcessStuckModel: ObservableObject {
    static let lengths = [1, 3, 10]
    enum Phase: Equatable { case still, waiting, looking(seconds: Int) }
    struct Problem: Equatable {
        let text: String
        /// The last words of `sample`.
        var detail = ""
    }

    let id: ProcessIdentity, name: String
    let threads: PlainList, calls: PlainList
    @Published private(set) var phase = Phase.still
    /// The last good one: it stays while the next look runs, and when that one fails.
    @Published private(set) var result: ProcessStuckResult?
    @Published private(set) var problem: Problem?
    /// About the thread or the hit that is shown.
    @Published private(set) var notice: String?
    @Published private(set) var chosen: String?
    @Published var seconds = 1
    @Published var search = "" { didSet { if search != oldValue { find(goes: true) } } }
    @Published private(set) var hits: [SampleReport.Hit] = []
    /// The hit that was gone to last.
    @Published private(set) var at: Int?
    /// The width of the threads, at the usual text size.
    @Published private(set) var border: Double
    var save: (_ name: String, _ bytes: Data, _ failed: @escaping (String) -> Void) -> Void = { _, _, _ in }
    var announce: (String) -> Void = { _ in }
    /// #3235: of the program itself, and the way to the Finder.
    var path: String?, reveal: (URL) -> Void = { _ in }
    private var isRevealing = false

    private let sampler: ProcessStuckSampler, line: ProcessStuckLine, keepBorder: (Double) -> Void
    private var task: Task<Void, Never>?, isStopped = false
    /// The thread that the page Threads asked for.
    private var wanted: String?
    private var round = 0

    init(id: ProcessIdentity, name: String, sampler: ProcessStuckSampler, line: ProcessStuckLine,
         list: (_ page: String) -> PlainListLayout = { _ in PlainListLayout() }, keepList: @escaping (_ page: String, PlainListLayout) -> Void = { _, _ in }) {
        (self.id, self.name, self.sampler, self.line) = (id, name, sampler, line)
        // The border is kept beside the columns, as the width of one of its own name.
        let window = "stuck", threadsName = "stuck.threads", callsName = "stuck.stack"
        border = list(window).widths["border"] ?? ProcessStuckLists.usual
        keepBorder = { width in
            var layout = PlainListLayout()
            layout.widths["border"] = width
            keepList(window, layout)
        }
        threads = PlainList(name: "threads", columns: ProcessStuckList.threads, layout: list(threadsName), keep: { keepList(threadsName, $0) })
        calls = PlainList(name: "stack", columns: ProcessStuckList.calls, options: ProcessStuckList.options, layout: list(callsName), keep: { keepList(callsName, $0) })
        calls.hiddenWords = ProcessStuckList.hidden(calls)
        calls.onOption = { [weak self] in self?.optionTurned() }
        calls.entries = { [weak self] rows in [ProcessStackLibrary.entry(rows) { self?.showLibrary($0) }] }
        (threads.program, calls.program) = (name, name)         // #3167
        threads.onSelect = { [weak self] in
            guard let self, threads.selection.count == 1, let one = threads.selection.first else { return }
            pick(one)
        }
    }

    deinit { task?.cancel() }

    var title: String { "Why Is It Stuck: \(name) (\(id.pid))" }

    // MARK: looking

    /// One at a time: asked again while it runs, that one will do. `thread`: its number, to be chosen when the report is there.
    func look(thread: UInt64? = nil) {
        guard !isStopped else { return }
        if let thread { wanted = String(thread) }
        guard phase == .still else { return }
        phase = .waiting
        let token = UUID(), line = line
        line.enter(token) { [weak self] in
            if let self, !isStopped { begin(token) } else { line.leave(token) }
        }
    }

    private func begin(_ token: UUID) {
        let id = id, seconds = seconds, sampler = sampler, line = line
        phase = .looking(seconds: seconds)
        task = Task { [weak self] in
            let answer = await sampler.take(id, seconds: seconds)
            line.leave(token)               // also when the window is gone by now
            self?.take(answer)
        }
    }

    /// The window is closed. Its `sample` is ended; its place in the line is free when that is over, or when its turn comes.
    func stop() {
        isStopped = true
        task?.cancel()
        round += 1
        (result, hits, at, problem, notice, chosen, wanted) = (nil, [], nil, nil, nil, nil, nil)
        threads.empty()
        calls.empty()
    }

    private func take(_ answer: ProcessStuckAnswer) {
        guard !isStopped else { return }
        task = nil
        phase = .still
        if case .found(let new) = answer { return show(new) }
        let new = Self.problem(answer, name)
        problem = new
        announce(new.text)
    }

    /// Why there is no report. #3235: for the search in several programs too.
    static func problem(_ answer: ProcessStuckAnswer, _ name: String) -> Problem {
        switch answer {
        case .ended: Problem(text: "The program ended while it was looked at.")
        case .late(let longest): Problem(text: "It took longer than \(longest) seconds to look at \(name). Prosper ended its look; the program goes on.")
        case .unsure: Problem(text: "macOS does not tell whether \(name) is still the same program.")
        case .refused(let words):            // a full disk ends here too
            Problem(text: words.contains("cannot examine") ? "macOS does not let Prosper look at \(name)." : "Prosper could not look at \(name).", detail: words)
        case .notStarted: Problem(text: "The program that looks at others, \(ProcessStuckSampler.tool), could not be started.")
        case .noReport, .found: Problem(text: "The report about \(name) cannot be read.")
        case .stopped: Problem(text: "The look at \(name) was stopped.")
        }
    }

    private func show(_ new: ProcessStuckResult) {
        let before = chosen, asked = wanted
        (result, problem, notice, wanted, chosen) = (new, nil, nil, nil, nil)
        threads.show(new.threadRows())
        let first = new.order.first.map { new.keys[$0] }
        if let key = asked ?? before, new.place(of: key) != nil {
            threads.select(key)
            pick(key)
        } else if let first {
            threads.select(first)
            pick(first)
            if let gone = asked ?? before { notice = "Thread \(gone) is no longer there" }
        } else {
            calls.show([])
        }
        find(goes: false)
        announce(new.found.sentence)
    }

    /// The stack beside the threads is of this one.
    private func pick(_ key: String) {
        guard let result, let place = result.place(of: key) else { return }
        notice = nil
        guard key != chosen else { return }
        chosen = key
        calls.selection = []
        showCalls(result, place)
    }

    private func showCalls(_ result: ProcessStuckResult, _ place: Int) {
        calls.show(result.callRows(place, highlights: calls.isOn(ProcessStuckList.highlight), program: path))
    }
    private func optionTurned() {
        calls.hiddenWords = ProcessStuckList.hidden(calls)
        if let result, let place = chosen.flatMap(result.place(of:)) { showCalls(result, place) }
    }

    /// #3235: one at a time: its disk may not answer.
    func showLibrary(_ path: String) {
        guard !isStopped, !isRevealing else { return }
        isRevealing = true
        Task { [weak self] in
            let file = await ProcessDetailWork.files { ProcessStackLibrary.find(path) }
            guard let self else { return }
            isRevealing = false
            guard !isStopped else { return }
            if let file { reveal(file) } else { notice = ProcessStackLibrary.gone(path) }
        }
    }

    // MARK: search

    private func find(goes: Bool) {
        round += 1
        (hits, at) = ([], nil)
        let round = round, text = search
        guard let result, !text.allSatisfy(\.isWhitespace) else { return }
        Task { [weak self] in
            // In the order the threads stand in.
            let found = await ProcessDetailWork.kernel { () -> [SampleReport.Hit] in
                let groups = Dictionary(grouping: result.report.hits(text), by: \.thread)
                return result.order.flatMap { groups[$0] ?? [] }
            }
            guard let self, round == self.round, !isStopped else { return }
            hits = found
            if goes { step(1) }
        }
    }

    /// Return and Shift-Return. It goes round.
    func step(_ steps: Int) {
        guard let result, !hits.isEmpty else { return }
        let next = at.map { (($0 + steps) % hits.count + hits.count) % hits.count } ?? (steps > 0 ? 0 : hits.count - 1), hit = hits[next]
        at = next
        let key = result.keys[hit.thread]
        if !threads.visible.contains(where: { $0.id == key }) { _ = threads.clearFilter() }
        threads.select(key)
        pick(key)
        guard hit.call != nil else { return }
        guard let row = hit.row.map(String.init) else { return notice = "\u{201C}\(search)\u{201D} is on another branch of this thread" }
        if calls.isFiltered { _ = calls.clearFilter() }
        guard calls.visible.contains(where: { $0.id == row }) else { return notice = "\u{201C}\(search)\u{201D} is in a function \(ProcessStuckList.hidden(calls)), and those are hidden" }
        calls.select(row)
    }

    var count: String? {
        guard result != nil, !search.allSatisfy(\.isWhitespace) else { return nil }
        guard let at else { return hits.isEmpty ? "Not found" : "\(hits.count.formatted()) found" }
        return "\((at + 1).formatted()) of \(hits.count.formatted())"
    }

    /// Escape. false: there was nothing to empty.
    func escape() -> Bool {
        guard search.isEmpty else { search = ""; return true }
        return threads.clearFilter() || calls.clearFilter()
    }

    // MARK: words

    var said: String {
        switch phase {
        case .waiting: "Waiting: Prosper looks at two other programs now\u{2026}"
        case .looking(let seconds): "Looking at \(name) for \(Self.words(seconds))\u{2026}"
        case .still: result.map { "Looked at \($0.at.formatted(date: .omitted, time: .standard)) for \(Self.words($0.seconds))" } ?? ""
        }
    }
    static func words(_ seconds: Int) -> String { seconds == 1 ? "1 second" : "\(seconds) seconds" }

    var threadsStatus: String {
        guard let count = result?.report.threads.count else { return "" }
        return count == 1 ? "1 thread" : "\(count.formatted()) threads"
    }
    var callsStatus: String {
        if let notice { return notice }
        guard let result, let place = chosen.flatMap(result.place(of:)) else { return "" }
        let title = result.title(place), count = result.found.threads[place].path.count
        return "\(title.isEmpty ? "Thread \(result.report.threads[place].number)" : title), \(count == 1 ? "1 function" : "\(count.formatted()) functions")"
    }

    // MARK: the person's clicks

    func move(border new: Double, isDone: Bool) {
        if new != border { border = new }
        if isDone { keepBorder(border) }
    }

    func copyAll() {
        guard let result else { return }
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(result.found.text(result.report), forType: .string)
    }

    func saveReport() {
        guard let result else { return }
        save(Self.fileName(name, result.at), result.bytes) { [weak self] why in
            if let self, !isStopped { problem = Problem(text: "The report could not be saved.", detail: ProcessText.shown(why)) }
        }
    }

    static func fileName(_ name: String, _ date: Date, _ zone: TimeZone = .current) -> String {
        let form = DateFormatter()
        (form.locale, form.timeZone, form.dateFormat) = (Locale(identifier: "en_US_POSIX"), zone, "yyyy-MM-dd HH.mm.ss")
        let plain = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").drop { $0 == "." }.prefix(80)
        return "\(plain.isEmpty ? "Program" : plain) \(form.string(from: date)) sample.txt"
    }

    static let lookTip = "Look at the program again now (\u{2318}R); this stops it for tiny moments."

    func viewMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let look = ProcessMenuItem(title: "Look Again") { [weak self] in self?.look() }
        (look.isEnabled, look.toolTip) = (phase == .still, Self.lookTip)
        menu.addItem(look)
        menu.addItem(.separator())
        ProcessStuckList.items(calls).forEach(menu.addItem)
        return menu
    }

    func lengthMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for length in Self.lengths {
            let item = ProcessMenuItem(title: "For \(Self.words(length))") { [weak self] in self?.seconds = length }
            item.state = seconds == length ? .on : .off
            menu.addItem(item)
        }
        return menu
    }
}

// MARK: - The windows

/// One for each program. They exist only while the Process Inspector's extension is on.
// #3241: a report and no core file: tried on macOS 27.3.1, /usr/bin/gcore answers "insufficient privilege" without root, even
// for a plain program of the same user.
@MainActor
final class ProcessStuckWindows {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processStuckWindow")
    static let most = 20
    static let full = "\(most) windows show why a program is stuck. Close one first."
    static let own = "Prosper cannot look at itself."
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 620 * scale, height: 360 * scale) }
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 1_080 * scale, height: 560 * scale) }

    private struct Entry {
        let window: ProcessStuckNSWindow, model: ProcessStuckModel
        var observers: [NSObjectProtocol] = []
    }

    var extLive = false { didSet { if !extLive { for entry in Array(entries.values) { entry.window.close() } } } }
    private var entries: [ProcessIdentity: Entry] = [:]
    private weak var newest: NSWindow?
    let line = ProcessStuckLine()
    var count: Int { entries.count }
    func window(_ id: ProcessIdentity) -> ProcessStuckNSWindow? { entries[id]?.window }
    func model(_ id: ProcessIdentity) -> ProcessStuckModel? { entries[id]?.model }

    // Seams: a row orders no window front, touches no saved frame, opens no panel and looks at no program of the person.
    lazy var sampler = ProcessStuckSampler.live()
    lazy var makeModel: (ProcessRow) -> ProcessStuckModel = { [unowned self] row in
        let model = ProcessStuckModel(id: row.id, name: row.shownName, sampler: sampler, line: line, list: Preferences.processInspectorList, keepList: Preferences.keepProcessInspectorList)
        model.threads.sets.use(.live("stuck.threads"))      // #3238
        model.calls.sets.use(.live("stuck.stack"))
        return model
    }
    var ownPID = getpid()
    /// #3235: shows a library in the Finder; the app sets it.
    var reveal: (URL) -> Void = { _ in }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (_ window: NSWindow, _ beside: NSWindow?) -> Void = { window, beside in
        if !window.setFrameUsingName(ProcessStuckWindows.frameName) { window.centerOnScreen() }
        guard let beside else { return }
        window.cascadeTopLeft(from: window.cascadeTopLeft(from: NSPoint(x: beside.frame.minX, y: beside.frame.maxY)))
    }
    var keepFrame: (NSWindow) -> Void = { $0.saveFrame(usingName: ProcessStuckWindows.frameName) }
    private static let frameName = "ProsperProcessStuckWindow"
    /// Asks where to put the report, on the window itself.
    var save: (_ window: NSWindow, _ name: String, _ bytes: Data, _ failed: @escaping (String) -> Void) -> Void = { window, name, bytes, failed in
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let file = panel.url else { return }
            do { try bytes.write(to: file, options: .atomic) } catch { failed(error.localizedDescription) }
        }
    }

    /// Opens the window of this program, or brings the open one to the front, and looks. The answer: why not, or nil.
    @discardableResult
    func open(_ row: ProcessRow, thread: UInt64? = nil) -> String? {
        guard extLive else { return "The Process Inspector is off." }
        guard row.id.pid != ownPID else { return Self.own }
        if let entry = entries[row.id] {
            present(entry.window)
            entry.model.look(thread: thread)
            return nil
        }
        guard entries.count < Self.most else { return Self.full }
        let id = row.id, model = makeModel(row), window = Self.build(model)
        model.save = { [weak self, weak window] name, bytes, failed in if let self, let window { save(window, name, bytes, failed) } }
        model.path = row.path
        model.reveal = { [weak self] in self?.reveal($0) }
        model.announce = { text in
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
        }
        rememberFrame(window, newest)
        window.clampToContentMinSize()
        window.keep(onTop: isOnTop())
        newest = window
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor (NSWindow) -> Void) -> NSObjectProtocol {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { run(window) } }
            }
        }
        entries[id] = Entry(window: window, model: model, observers: [
            watch(NSWindow.didEndLiveResizeNotification) { [weak self] in self?.keepFrame($0) },
            watch(NSWindow.willCloseNotification) { [weak self] in self?.closed(id, $0) },
        ])
        present(window)
        window.makeFirstResponder(nil)
        model.look(thread: thread)
        return nil
    }

    /// #3166: Keep on Top was turned on or off in the main window.
    func follow(onTop: Bool) { for entry in entries.values { entry.window.keep(onTop: onTop) } }

    private func closed(_ id: ProcessIdentity, _ window: NSWindow) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        for observer in entry.observers { NotificationCenter.default.removeObserver(observer) }
        keepFrame(window)
        entry.model.stop()
        DockPolicy.windowDidHide(window)
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ProcessStuckModel) -> ProcessStuckNSWindow {
        let place = ProcessStuckField()
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessStuckView(model: model, field: place) })
        hosting.sizingOptions = []
        let window = ProcessStuckNSWindow(contentViewController: hosting)
        window.field = place
        window.onRefresh = { [weak model] in model?.look() }
        window.isAsking = { [weak model] in model.map { $0.threads.sets.panel != nil || $0.calls.sets.panel != nil } ?? false }       // #3238
        window.onEscape = { [weak model] in model?.escape() ?? false }
        window.onStep = { [weak model] in model?.step($0) }
        window.title = model.title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(usualSize(scale: s))
        window.contentMinSize = contentMinSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        return window
    }
}

/// The search field, once it is made.
final class ProcessStuckField { weak var view: NSTextField? }

/// Command-F searches all stacks, also while a list has the keys; Return and Shift-Return in the field go from hit to hit.
final class ProcessStuckNSWindow: ProcessDetailNSWindow {
    var field = ProcessStuckField()
    var onStep: ((_ steps: Int) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76, held.isEmpty || held == .shift, let onStep,
           let editor = field.view?.currentEditor() as? NSTextView, editor === firstResponder, !editor.hasMarkedText() {
            return onStep(held == .shift ? -1 : 1)
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ProcessNSTableView.isCommand("f", event), let view = field.view {
            makeFirstResponder(view)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - The ways in

extension ProcessActions {
    /// One program at a time, as `openProperties`.
    func openStuck(_ ids: [ProcessIdentity]) {
        guard !isStopped, ids.count == 1, let row = known(ids).first, let why = stuck?(row) else { return }
        tell(row.id, why)
    }

    /// In the menu of a row and of the program's own window. nil: there is no such window here.
    func stuckItem(_ ids: [ProcessIdentity], isEnded: Bool = false) -> NSMenuItem? {
        guard stuck != nil else { return nil }
        let item = ProcessMenuItem(title: ProcessStuckWindows.menuTitle) { [weak self] in self?.openStuck(ids) }
        item.isEnabled = ids.count == 1 && !isEnded
        item.toolTip = "Looks at the program for a second and says what it waits for"
        return item
    }
}

extension ProcessStuckWindows {
    static let menuTitle = "Why Is It Stuck\u{2026}"

    /// Of the page Threads: a double click, Return and the first entry of a row's menu.
    func serve(_ model: ProcessDetailModel) {
        model.actions.stuck = { [weak self] in self?.open($0) }
        model.threads.opening = ("Stack\u{2026}", "Shows where this thread stands, and what it waits for (Return)", { [weak self, weak model] thread in
            guard let self, let model, let number = UInt64(thread.id), let why = open(model.state.row, thread: number) else { return }
            model.actions.tell(model.id, why)
        })
    }
}

// MARK: - The view

struct ProcessStuckView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessStuckModel
    let field: ProcessStuckField

    var body: some View {
        VStack(spacing: 0) {
            head
            searchLine
            if model.result != nil { ProcessStuckLists(model: model) } else { Spacer(minLength: 0) }
            ProcessStuckBar(model: model)
        }
        .overlay { ProcessSetLayers(lists: [model.threads, model.calls]) }
        .background(SettingsBackground())
    }

    /// Verbatim everywhere: the names are data, not markup.
    private func words(_ text: String, _ size: CGFloat, isStrong: Bool = false, lines: Int = 1) -> some View {
        Text(verbatim: text).font(Neon.font(size, weight: isStrong ? .semibold : .regular))
            .foregroundStyle(isStrong ? Neon.textPrimary : Neon.textSecondary)
            .lineLimit(lines).truncationMode(.tail).help(Text(verbatim: text))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var head: some View {
        if model.result != nil || model.problem != nil {
            VStack(alignment: .leading, spacing: sz(4)) {
                if let problem = model.problem {
                    words(problem.text, model.result == nil ? 16 : 12, isStrong: true, lines: 3)
                    if !problem.detail.isEmpty { words(problem.detail, 11, lines: 3) }
                }
                if let result = model.result {
                    words(result.found.sentence, 16, isStrong: true, lines: 3)
                    if let place = result.found.place { words("In its function: \(place.function)", 12) }
                    if result.report.isCut { words("The report is not complete.", 12) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, sz(10)).padding(.vertical, sz(8))
            .textSelection(.enabled)
        }
    }

    private var searchLine: some View {
        HStack(spacing: sz(6)) {
            if model.phase != .still { ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: sz(14), height: sz(14)).accessibilityHidden(true) }
            words(model.said, 11)
            if let count = model.count {
                Text(verbatim: count).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                    .accessibilityLabel(Text(verbatim: "\(count) in all stacks"))
            }
            HStack(spacing: sz(5)) {
                Image(systemName: "magnifyingglass").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).accessibilityHidden(true)
                ScaledTextField(placeholder: "Search all stacks", text: $model.search, fontSize: 11, plain: true, ground: Neon.cardHi,
                                onMake: { [field] view in
                                    view.setAccessibilityLabel("Search all stacks")
                                    field.view = view
                                })
                    .help("Functions, libraries and names of threads, in all threads (\u{2318}F). Return goes to the next, \u{21E7}Return to the one before.")
            }
            .padding(.horizontal, sz(6)).frame(width: sz(200), height: sz(20))
            .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
            .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
        }
        .padding(.leading, sz(10)).padding(.trailing, sz(6)).padding(.vertical, sz(4))
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}

/// The threads, a border to move, and the stack of the chosen one.
struct ProcessStuckLists: View {
    static let least: (threads: Double, calls: Double) = (240, 280)
    /// All columns of both lists fit beside permanent bars in a window of the usual width.
    static let usual = 442.0
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessStuckModel
    /// The border when the drag began.
    @State private var from: Double?

    /// At the usual text size. The person's own width stays kept when the window is too narrow for it.
    static func width(_ border: Double, in all: Double) -> Double { max(min(border, all - least.calls), least.threads) }

    var body: some View {
        GeometryReader { space in
            let scale = Double(ThemeRuntime.scale), all = Double(space.size.width) / scale, left = Self.width(model.border, in: all)
            HStack(spacing: 0) {
                PlainListView(list: model.threads, instead: model.result?.report.threads.isEmpty == true ? "The report shows no threads." : nil, status: model.threadsStatus, isLevel: true)
                    .frame(width: (left * scale).rounded())
                Rectangle().fill(Neon.stroke).frame(width: 1)
                    .overlay { handle(left, all, scale) }
                    .zIndex(1)
                PlainListView(list: model.calls, instead: nil, status: model.callsStatus, statusHint: model.callsStatus)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func handle(_ left: Double, _ all: Double, _ scale: Double) -> some View {
        Color.clear.frame(width: sz(7)).contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.resizeLeftRight.set() } else if from == nil { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = from ?? left
                    from = start
                    model.move(border: Self.width(start + Double(drag.translation.width) / scale, in: all), isDone: false)
                }
                .onEnded { _ in
                    from = nil
                    model.move(border: model.border, isDone: true)
                    NSCursor.arrow.set()
                })
            .accessibilityElement()
            .accessibilityLabel("Border between the threads and the stack")
            .accessibilityAdjustableAction { way in
                model.move(border: Self.width(left + (way == .increment ? 20 : -20), in: all), isDone: true)
            }
    }
}

struct ProcessStuckBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessStuckModel
    @State private var view = ProcessMenuPlace()
    @State private var length = ProcessMenuPlace()

    private func popUp(_ menu: NSMenu, _ place: ProcessMenuPlace) {
        if let view = place.view { menu.popUp(positioning: menu.items.last, at: NSPoint(x: 0, y: view.bounds.maxY), in: view) }
    }

    var body: some View {
        HStack(spacing: sz(8)) {
            ProcessButton(title: "View") { popUp(model.viewMenu(), view) }
                .background(ProcessMenuAnchor(place: view)).help("What this window shows")
            ProcessButton(title: "Copy All", isOn: model.result != nil) { model.copyAll() }
                .help("Copy the sentence and the stacks of all threads")
            ProcessButton(title: "Save Report\u{2026}", isOn: model.result != nil) { model.saveReport() }
                .help("Save the whole report, as macOS wrote it")
            Spacer(minLength: 0)
            ProcessButton(title: "For \(ProcessStuckModel.words(model.seconds))") { popUp(model.lengthMenu(), length) }
                .background(ProcessMenuAnchor(place: length)).help("How long the next look takes")
            ProcessButton(title: "Look Again", isOn: model.phase == .still) { model.look() }
                .help(ProcessStuckModel.lookTip)
            ProcessButton(title: "Close") { view.view?.window?.performClose(nil) }.help("Close this window (Escape)")
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
