import AppKit
import Combine
import StatsCore

/// #3441: the small window of the menu bar item. It reads for the section that is shown, from `start` to `stop`, and only
/// while the window can be seen. While the main window reads the list, that reading is used and no other is made.
@MainActor
final class ProcessSmallModel: ObservableObject {
    struct Content: Equatable {
        var section = ProcessSmallSection.graphs
        var rows: [ProcessSmallGroup] = []
        var notice: String?, total = ""
        /// nothing: no reading yet. late: no program has its number yet.
        var isRead = false, isLate = false, isKnown = true
    }
    /// A rate needs two readings: the second comes this soon.
    static let soon = Duration.seconds(1)

    @Published private(set) var layout: ProcessSmallLayout { didSet { if layout != oldValue { keep(layout) } } }
    @Published private(set) var content = Content()
    @Published private(set) var graphs: SystemReading
    /// The chosen row: a program by its number and its start time.
    @Published private(set) var chosen: ProcessIdentity?

    let actions: ProcessActions, icons: ProcessIcons
    var section: ProcessSmallSection { layout.section }

    // The window sets these.
    /// The main window reads the list by itself now.
    var isFed: () -> Bool = { false }, askMain: () -> Void = {}
    /// Opens the main window with these chosen, or says why not.
    var goTo: ([ProcessIdentity]) -> String? = { _ in "the Process Inspector is off" }
    /// The person went to the main window: a window that is not pinned goes.
    var onGone: () -> Void = {}
    var onPin: () -> Void = {}

    private let source: ProcessSmallSource, history: MacHistory?, machine: SystemMachine
    private let interval: () -> Duration, pause: ProcessInspectorModel.Pause, keep: (ProcessSmallLayout) -> Void
    private var all: [ProcessSmallGroup] = []
    private var task: Task<Void, Never>?, feeding: Task<Void, Never>?, token: MacHistory.Token?, asking: AnyCancellable?
    private var isStarted = false, isStopped = false

    init(source: ProcessSmallSource, history: MacHistory? = nil, machine: SystemMachine = SystemMachine(),
         layout: ProcessSmallLayout = ProcessSmallLayout(), keep: @escaping (ProcessSmallLayout) -> Void = { _ in },
         signals: ProcessSignals = ProcessSignals(apps: .live), icons: ProcessIcons = ProcessIcons(),
         interval: @escaping () -> Duration = { ProcessInterval.usual.time },
         pause: @escaping ProcessInspectorModel.Pause = { try await Task.sleep(for: $0, tolerance: $0 / 10) },
         ending: @escaping ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }) {
        (self.source, self.history, self.machine, self.layout, self.keep) = (source, history, machine, layout, keep)
        (self.icons, self.interval, self.pause) = (icons, interval, pause)
        graphs = SystemReading(machine: machine)
        actions = ProcessActions(signals: signals, pause: ending)
        content.section = layout.section
        actions.readsBelow = true
        actions.asks = { Preferences.processInspectorFrame.asksToEnd }      // #3543
        actions.onWaited = { [weak self] in self?.refresh() }
        icons.onCome = { [weak self] in self?.objectWillChange.send() }
        // It is told before the question has changed.
        asking = actions.$question.map { $0 != nil }.removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.settle() }
        }
    }

    deinit {
        task?.cancel()
        feeding?.cancel()
        source.close()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        look(isAsked: true)
    }

    func stop() {
        isStopped = true
        rest()
        token?.release()
        (token, asking) = (nil, nil)
        (isFed, askMain, goTo, onGone, onPin) = ({ false }, {}, { _ in nil }, {}, {})
        icons.onCome = nil
        actions.stop()
        (all, content, chosen) = ([], Content(), nil)
        source.close()
    }

    // MARK: when it reads

    private var isLive: Bool { isStarted && !isStopped && !isCovered }
    /// Nothing of the window can be seen.
    var isCovered = false { didSet { if isCovered != oldValue { look(isAsked: false) } } }

    /// What the main window's readings have to have for the section that is shown.
    var wanted: ProcessReads { isLive && layout.isAutomatic ? section.reads ?? [] : [] }

    private func rest() {
        task?.cancel()
        feeding?.cancel()
        (task, feeding) = (nil, nil)
        if !(isLive && section == .network) { source.leave() }
    }

    /// The section, the cover or the option changed.
    private func look(isAsked: Bool) {
        rest()
        let isGraph = isLive && section == .graphs
        if !isGraph {
            token?.release()
            token = nil
        } else if token == nil {
            token = history?.hold([.network, .gpu]) { [weak self] in self?.takeGraphs() }
            takeGraphs()
        }
        if isAsked || layout.isAutomatic { run(isAsked: isAsked) }
    }

    private func takeGraphs() {
        guard isLive, section == .graphs, let history else { return }
        graphs.take(history.samples(), nil)
    }

    /// Refresh: one reading now, also while they do not come by themselves.
    func refresh() { if isLive { run(isAsked: true) } }

    private func run(isAsked: Bool) {
        rest()
        let section = section, source = source, pause = pause, memory = machine.memory
        guard isLive, section != .graphs else { return }
        task = Task { [weak self] in
            var isAsked = isAsked, isSecond = false
            while let self, isLive {
                // The option is off: the main window is not asked to read for this one.
                if section.reads != nil, layout.isAutomatic, isFed() {
                    if isAsked { askMain() }
                } else {
                    let reading = await source.read(section, true)
                    guard !Task.isCancelled else { return dropped() }
                    if let reading {
                        let made = await ProcessSmallMade.make(section, reading, memory: memory)
                        guard !Task.isCancelled else { return dropped() }
                        take(made, reading.rows)
                    }
                }
                isAsked = false
                let isDue = section.isRate && !isSecond && (content.isLate || !layout.isAutomatic)
                guard isDue || layout.isAutomatic else { return dropped(isOver: true) }
                isSecond = true
                let time = isDue ? min(interval(), Self.soon) : interval()
                do { try await pause(time) } catch { return }
                if Task.isCancelled { return }
            }
        }
    }

    /// A reading that came too late, or the last one for now: it may have opened something of macOS after `rest` closed it.
    private func dropped(isOver: Bool = false) { if isOver || !(isLive && section == .network) { source.leave() } }

    /// A reading of the main window: all processes. For the network the connections are read to it.
    func take(_ rows: [ProcessRow], _ totals: ProcessTotals) {
        guard isLive, layout.isAutomatic, section.reads != nil, feeding == nil,
              rows.contains(where: { $0.facts.responsible != .notAsked }) else { return }       // else it began before this window asked
        let section = section, source = source, memory = machine.memory
        feeding = Task { [weak self] in
            var reading = ProcessSmallReading(rows: rows, totals: totals)
            if section == .network { reading.net = await source.read(section, false)?.net }
            guard !Task.isCancelled else { self?.dropped(); return }
            let made = await ProcessSmallMade.make(section, reading, memory: memory)
            guard !Task.isCancelled, let self else { return }
            feeding = nil
            take(made, rows)
        }
    }

    private func take(_ made: ProcessSmallMade, _ rows: [ProcessRow]?) {
        guard isLive, made.section == section else { return }
        if let rows { actions.take(rows, []) }
        all = made.all
        let isStill = isHeld && content.section == made.section && content.isRead && !content.isLate && !content.rows.isEmpty
        show(Content(section: made.section, rows: isStill ? ProcessSmallGroups.still(content.rows, all) : ProcessSmallGroups.top(all),
                     notice: made.notice, total: made.total, isRead: true, isLate: made.isLate, isKnown: made.isKnown))
    }

    private func show(_ new: Content) {
        if new != content { content = new }
        if let chosen, !new.rows.contains(where: { $0.id == chosen }) { choose(nil) }
    }

    // MARK: the list stands still

    var isPointerIn = false { didSet { if isPointerIn != oldValue { settle() } } }
    var isInMenu = false { didSet { if isInMenu != oldValue { settle() } } }
    private var isHeld: Bool { isPointerIn || isInMenu || actions.question != nil }

    /// Nothing holds the list any more: it is put in order.
    private func settle() {
        guard !isHeld, !isStopped, content.isRead, content.section.reads != nil else { return }
        var new = content
        new.rows = ProcessSmallGroups.top(all)
        show(new)
    }

    // MARK: what the person does

    func turn(to new: ProcessSmallSection) {
        guard new != section, !isStopped, actions.question == nil else { return }
        rest()
        layout.section = new
        (isPointerIn, all) = (false, [])
        choose(nil)
        content = Content(section: new)
        look(isAsked: true)
    }

    func setAutomatic(_ on: Bool) {
        guard on != layout.isAutomatic, !isStopped else { return }
        layout.isAutomatic = on
        look(isAsked: on)
    }

    func setPinned(_ on: Bool) { if on != layout.isPinned { layout.isPinned = on } }
    func keep(size: CGSize, place: CGPoint?) {
        var new = layout
        new.size = size
        if let place { new.place = place }
        layout = new
    }

    func choose(_ id: ProcessIdentity?) {
        guard id != chosen else { return }
        chosen = id
        actions.select(id.map { [$0] } ?? [])
    }

    /// The arrow keys. With nothing chosen: the first row, or the last.
    func move(by step: Int) {
        let rows = content.rows
        guard !rows.isEmpty else { return }
        let at = rows.firstIndex { $0.id == chosen }
        let next = at.map { min(max($0 + step, 0), rows.count - 1) } ?? (step > 0 ? 0 : rows.count - 1)
        choose(rows[next].id)
    }

    private func group(_ id: ProcessIdentity?) -> ProcessSmallGroup? { content.rows.first { $0.id == id } }

    func goToProcess(_ id: ProcessIdentity? = nil) {
        guard actions.question == nil, let group = group(id ?? chosen) else { return }
        if let why = goTo(group.members) { return actions.tell(group.id, "Go to Process: \(why)") }
        onGone()
    }

    /// Command-Delete, and with Option Force End, as in the list.
    func end(force: Bool) {
        guard let chosen, group(chosen)?.isEnded == false, actions.refusal([chosen]) == nil else { return }
        actions.ask(force: force, [chosen])
    }

    func showInFinder() { if let chosen { _ = actions.showInFinder([chosen]) } }

    /// The menu of the list, for the group's main program, below the entry that goes there.
    func menu(_ id: ProcessIdentity) -> NSMenu? {
        guard actions.question == nil, let group = group(id), !group.isEnded else { return nil }
        choose(id)
        let menu = ProcessTableController.rowMenu([id], actions, hasDetails: false)
        let go = ProcessMenuItem(title: group.members.count == 1 ? "Go to Process" : "Go to Processes") { [weak self] in self?.goToProcess(id) }
        go.toolTip = "Selects \(group.members.count == 1 ? "it" : "them") in the Process Inspector (Return)"
        menu.insertItem(go, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }
}
