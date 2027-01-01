import Combine
import Foundation
import ProcessMemoryCore
import StatsCore

/// When the session does something by itself. Each lasts until what it gave back is dropped.
@MainActor
struct ProcessLabClock {
    var every: @MainActor (_ seconds: Double, _ body: @escaping @MainActor () -> Void) -> AnyObject
    var once: @MainActor (_ seconds: Double, _ body: @escaping @MainActor () -> Void) -> AnyObject

    static let live = ProcessLabClock(every: { Beat($0, repeats: true, $1) }, once: { Beat($0, repeats: false, $1) })

    private final class Beat {
        private let source = DispatchSource.makeTimerSource(queue: .main)
        init(_ seconds: Double, repeats: Bool, _ body: @escaping @MainActor () -> Void) {
            source.schedule(deadline: .now() + seconds, repeating: repeats ? seconds : .infinity, leeway: .milliseconds(50))
            source.setEventHandler { MainActor.assumeIsolated { body() } }
            source.resume()
        }
        deinit { source.cancel() }
    }
}

/// One hit as it is shown. All texts are cleaned.
struct ProcessLabHit: Identifiable, Equatable, Sendable {
    /// Its place in the list, from 0.
    let id: Int
    let at: UInt64
    let address: String
    /// At the search.
    let old: String
    let now: String
    let canBeRead: Bool
    /// Another value than at the search.
    let hasChanged: Bool
    /// #3447
    let more: ProcessLabMore

    static let unreadable = "cannot be read"

    init(_ id: Int, _ row: MemoryRow, _ subject: ScanSubject, sought: ScanSought? = nil, hex: Bool, locale: Locale) {
        var made = ProcessLabMore(row, sought, hex: hex, locale: locale)
        made.found = KeptKind(found: row, subject)
        let more = made
        func text(_ bytes: [UInt8]?, isOld: Bool = false) -> String? {
            bytes.flatMap { more.text($0, isOld: isOld, sought) ?? row.text($0, subject, hex: hex, locale: locale) }.map { ProcessText.shown($0) }
        }
        self.more = more
        let now = text(row.now)
        (self.id, at) = (id, row.address)
        address = "0x" + PlaceText.hex(row.address)
        old = text(row.old, isOld: true) ?? Self.unreadable
        self.now = now ?? Self.unreadable
        canBeRead = now != nil
        hasChanged = now != nil && more.hasChanged(row.old, row.now ?? [], sought)
    }
}

/// #3396: what joins the search panel (ScanPanel) and the memory tool (MemoryTool): one program, one tool, one panel, and the
/// hits that are on screen. The window draws it and sends it events. What is searched for and what is found goes to the
/// tool and to the window, and nowhere else (sec-1, K3).
@MainActor
final class ProcessLabSession: ObservableObject {
    enum State: Equatable {
        case none, opening, open
        /// The program ended or was not opened. `program` still says which it was.
        case over
    }
    /// #3418: whether the open program may be changed too, as the tool last said.
    enum Changing: Equatable {
        case no
        /// The question stands.
        case asking
        case yes
        /// The yes is being taken back.
        case stopping
    }
    /// #3467: the map of pointers. It lies in the tool and goes with it.
    enum PointersMap: Equatable {
        case none
        /// nil: the tool has said nothing yet.
        case running(MemoryMapProgress?)
        case there(MemoryMapMade)
        /// In words for a person.
        case failed(String)
    }
    /// #3478: the search for paths on that map, and what it found. As the map it lies in the tool; `paths` gives a page of it.
    enum PointerPaths: Equatable {
        case none
        /// nil: the tool has said nothing yet, or nothing since the person said to go on.
        case running(MemoryPathsProgress?)
        /// It stands at a limit until `answerPaths` or `cancelPaths`.
        case asks(MemoryPathsAsk)
        case there(MemoryPathsFound)
        /// In words for a person.
        case failed(String)
    }
    typealias Maker = @MainActor (ProcessLabChoice, _ news: @escaping @Sendable (MemoryNews) -> Void) -> (any MemoryTool)?

    /// How long New Search can be taken back.
    static let takeBack = 60.0
    /// Between two questions for the values of now.
    static let beat = 0.5

    /// No tool was made (sec-1, W1).
    static let notTheChosen = "This is no longer the program you chose: it has ended, or another one has taken its place. Choose it again."
    /// #3425: from Stop Changing until the person does something else: macOS' question can stand longer than the stop takes.
    static let stillAsks = "If macOS still asks for your password, press Cancel."
    static let searchRuns = "A search is running. Wait until it ends, or cancel it."
    static let noMap = "The map could not be made."
    static let noPaths = "The search for paths could not be started."
    static let onlyReading = "You did not allow Prosper to change this program. It stays open for reading."

    /// #3601: in the order they were made, never none.
    @Published private(set) var tabs: [ProcessLabTab]
    /// The one on screen. What asks for the panel, the hits or the words of this session means its.
    @Published private(set) var shown: ProcessLabTab { didSet { follow() } }
    /// #3602: the tab that was closed last. It is none of `tabs` any more, but has its results and its news for a while: `reopen`.
    struct Closed { let tab: ProcessLabTab, place: Int, timer: AnyObject }
    @Published private(set) var closed: Closed?
    /// Those the tool may still hold something for. What is said to all is said to these.
    private var held: [ProcessLabTab] { tabs + (closed.map { [$0.tab] } ?? []) }
    /// #3603: the search of a tab that is not on screen has ended by itself.
    var onHiddenEnd: (ProcessLabTab) -> Void = { _ in }
    /// Of every number and decimal mark, in each tab.
    let locale: Locale
    @Published private(set) var state = State.none
    @Published private(set) var program: ProcessLabChoice?
    /// Forgotten with the program.
    @Published private(set) var changing = Changing.no {
        didSet {
            if changing == .no {
                pause.rightEnded()
                changes.letGo(nil, at: now())       // the tool has let go of all before it says so
            }
            standStill()
            if changing == .yes, oldValue != .yes { lookFirst() }
        }
    }
    @Published private(set) var pointersMap = PointersMap.none
    @Published private(set) var pointerPaths = PointerPaths.none
    /// #3497: why the last press for a map or for paths did nothing while what was there before stays; and when the map was made.
    @Published private(set) var pointersNo: String?
    private(set) var mapMadeAt: Date?
    /// #3617: the last map was not made for want of free space.
    private(set) var mapWasFull = false
    /// #3617: the way of the files of saved starts to the tool and back: ProcessLabSessionStarts.
    let startsDoor = ProcessLabStartsDoor()
    /// The tool for them, and its turn. nil: no program is open, or this tool has no way for such files.
    var startsTool: (tool: any MemoryStartsTool, turn: Int)? { state == .open ? (tool as? any MemoryStartsTool).map { ($0, turn) } : nil }
    func isStill(_ turn: Int) -> Bool { self.turn == turn }
    /// #3618: the tool was asked for something that a cancel without a name would end, and that is not of the paths. What still waits here for its
    /// turn is none: the tool hears of it after the cancel. No map begins beside a check, so the end of one need not tell `othersEnded`.
    var runsBesidePaths: Bool { running != nil || isLookingForTexts || isMapping }
    /// The tool has another list of paths now than the last search found; nil: none.
    func hasOtherPaths(_ found: MemoryPathsFound?) {
        pathsTurn += 1
        (pointersNo, pointerPaths) = (nil, found.map(PointerPaths.there) ?? .none)
    }
    /// Goes up with each search for paths: a page of those before it does not count.
    private var pathsTurn = 0
    /// #3451
    let pause: ProcessLabPause
    /// #3503: what the person changed in the open program.
    let changes = ProcessLabChanges()
    /// What is awaited or went wrong with the program, the map, the paths or the pause.
    @Published private var ofWindow: String?
    /// The same and what is said of the search on screen: the last of them counts.
    private(set) var words: String? {
        get { ofWindow ?? shown.words }
        set {
            if ofWindow != newValue { ofWindow = newValue }
            if shown.words != nil { shown.words = nil }
        }
    }
    /// The same program, started again. Only a press opens it.
    @Published private(set) var openAgain: ProcessLabChoice?

    /// The line of text of the window.
    var status: String? { words ?? shown.panel.status }

    // #3601: of the tab on screen.
    var panel: ScanPanel { shown.panel }
    var hits: [ProcessLabHit] { shown.hits }
    var count: Int { shown.count }
    var isOld: Bool { shown.isOld }
    var subject: ScanSubject { shown.subject }
    var sought: ScanSought? { shown.sought }
    var listTurn: Int { shown.listTurn }

    private let make: Maker, clock: ProcessLabClock, now: @MainActor () -> Date
    private var tool: (any MemoryTool)?
    /// Goes up with each tool: what an older one still says does not count.
    private var turn = 0
    /// Told to stop, and held until they have: dropped earlier, one that hangs would not be ended.
    private var leaving: [Int: any MemoryTool] = [:]

    private struct Running {
        /// Who wanted it.
        enum Owner { case tab(ProcessLabTab), script(ProcessLabScriptSeat) }
        let owner: Owner, set: Int, number: Int, subject: ScanSubject, isFirst: Bool, sought: ScanSought?
        /// The tool said so. News before it belong to no search.
        var hasStarted = false
        /// #3458: of a repeated one, at least one run is over: the hits are those of the last.
        var hasRun = false

        /// Tabs count their searches from 1, each for itself: a number alone names none.
        @MainActor func isOf(_ tab: ProcessLabTab, _ number: Int? = nil) -> Bool {
            guard case .tab(let one) = owner else { return false }
            return one === tab && (number == nil || number == self.number)
        }
    }
    /// #3600: the highest number of a set that this tool was sent.
    private var lastSet = 0
    private var lastTurn = 0, lastName = 1
    /// The tool does one search at a time, whoever wants it. Of a tab that went away it stays until the tool has ended it.
    private var running: Running? { didSet {
        if running == nil, oldValue != nil {
            pause.searchEnded()
            startsDoor.othersEnded()
        }
        tellBusy()
    } }

    /// One question for rows or values at a time, over all tabs.
    private var isAsking = false, isDue = false
    /// #3602: nobody can see the table, so nothing is read for any tab.
    private var isCovered = true
    private var ticker: AnyObject?, watch: AnyCancellable?
    private var known: [ProcessLabChoice] = [], mayOpenAgain = false

    /// Ends whoever waits for the tool, also when the session is dropped without a word.
    private final class Named {
        let source: ProgramToolSource, names: ProgramNames
        init(_ source: ProgramToolSource, _ names: ProgramNames) { (self.source, self.names) = (source, names) }
        deinit { source.end() }
    }
    private var named: Named?
    /// #3445: the way of the window of the bytes to the tool. Its own, so that a find waits for no table of names.
    private final class ByteWayIn { let source: ProgramToolSource; init(_ source: ProgramToolSource) { self.source = source }; deinit { source.end() } }
    private var byteWayIn: ByteWayIn?
    /// Goes up whenever `names` has something new.
    @Published private(set) var namesTurn = 0

    init(locale: Locale = .current, clock: ProcessLabClock = .live, front: ProcessLabFront = .live, now: @escaping @MainActor () -> Date = { Date() },
         make: @escaping Maker) {
        let first = ProcessLabTab(1, locale: locale, listTurn: 0)
        (self.locale, tabs, shown, self.clock, self.now, self.make) = (locale, [first], first, clock, now, make)
        pause = ProcessLabPause(clock: clock, front: front)
        pause.onChange = { [weak self] in self?.objectWillChange.send() }
        pause.onStill = { [weak self] in self?.standStill() }
        pause.ask = { [weak self] question, answer in self?.ask(question) { answer($1) } }
        pause.say = { [weak self] in self?.words = $0 }
        pause.disagree = { [weak self] in self?.disagree() }
        pause.mayPause = { [weak self] in self?.state == .open && self?.changing == .yes }
        pause.pid = { [weak self] in self?.program?.id.pid }
        startsDoor.session = self
        follow()
    }

    // MARK: #3601: the tabs

    /// Whoever draws this session draws the tab on screen, and hears of no other.
    private func follow() { watch = shown.objectWillChange.sink { [weak self] in self?.objectWillChange.send() } }

    /// Whether the tool searches or is about to, for any tab: only one job reads the whole memory at a time. To ask whether the search on
    /// screen runs, look at its panel.
    var isSearching: Bool { running != nil || waitingScript != nil || tabs.contains { $0.isSearching } }

    private func has(_ tab: ProcessLabTab) -> Bool { tabs.contains { $0 === tab } }

    private func nextTurn() -> Int {
        lastTurn += 1
        return lastTurn
    }

    /// An empty one behind the others, not on screen.
    @discardableResult
    func newTab() -> ProcessLabTab {
        lastName += 1
        let tab = ProcessLabTab(lastName, locale: locale, listTurn: nextTurn())
        tab.panel.still = shown.panel.still
        tabs.append(tab)
        handle(.ownTypes(shown.panel.ownTypes), tab)
        switch shown.panel.phase {
        case .noProgram: break
        case .programRefused: handle(.program(.refused), tab)
        case .programEnded: handle(.program(.ended), tab)
        case .before, .searching, .between: handle(.program(.opened), tab)
        }
        return tab
    }

    static let mostTabs = 8
    static let noMoreTabs = "Eight tabs are the most. Close one first."
    static let noRoomForClosed = "Eight tabs are the most, so the closed one cannot come back."
    static let noClosedTab = "There is no closed tab to bring back."

    /// #3602: why there can be no other tab; nil: there can.
    var whyNotAddTab: String? { tabs.count < Self.mostTabs ? nil : Self.noMoreTabs }
    var whyNotReopen: String? { closed == nil ? Self.noClosedTab : tabs.count < Self.mostTabs ? nil : Self.noRoomForClosed }

    /// The press on New Tab: one with the usual fields, on screen. nil: there are too many, which it says.
    @discardableResult
    func addTab() -> ProcessLabTab? {
        if let why = whyNotAddTab {
            shown.desk.note = why
            return nil
        }
        let tab = newTab()
        show(tab: tab)
        return tab
    }

    /// The press on Close: as `end`, but for `takeBack` seconds it can come back. Its search is cancelled.
    func close(tab: ProcessLabTab) {
        guard tabs.count > 1, has(tab) else { return }
        dropClosed()
        if tab.isSearching { handle(.cancel, tab) }
        guard let place = takeOut(tab) else { return }
        closed = Closed(tab: tab, place: place, timer: clock.once(Self.takeBack) { [weak self, weak tab] in
            if let self, let tab, closed?.tab === tab { dropClosed() }
        })
        tellBusy()
    }

    /// The closed tab at its old place, on screen. false: it cannot, and why is said.
    @discardableResult
    func reopen() -> Bool {
        guard let closed, whyNotReopen == nil else {
            shown.desk.note = whyNotReopen
            return false
        }
        self.closed = nil
        tabs.insert(closed.tab, at: min(closed.place, tabs.count))
        show(tab: closed.tab)
        tellBusy()
        return true
    }

    /// Nobody can bring it back any more.
    private func dropClosed() {
        guard let tab = closed?.tab else { return }
        closed = nil
        drop(tab)
    }

    func rename(_ tab: ProcessLabTab, to typed: String) {
        guard has(tab) else { return }
        tab.rename(typed)
        tellBusy()
    }

    /// Of any tab, also of one that is not on screen.
    func cancelSearch(of tab: ProcessLabTab) { if has(tab) { handle(.cancel, tab) } }

    /// #3589: the types of one's own, whenever the settings have others.
    func setOwnTypes(_ types: [OwnType]) {
        for tab in held where tab.panel.ownTypes != types { if tab === shown { send(.ownTypes(types)) } else { handle(.ownTypes(types), tab) } }
    }

    /// Nothing is read for the one before any more; a search of it goes on. The rows that this one holds are there at once, and their values
    /// are asked for now.
    func show(tab: ProcessLabTab) {
        guard tab !== shown, has(tab) else { return }
        shown.seen = 0..<0
        shown.publish()
        if tab.isUnseen { tab.isUnseen = false }
        tab.seen = isCovered ? 0..<0 : tab.lastSeen
        tab.publish()
        shown = tab
        isDue = !tab.page.rows.isEmpty
        pump()
    }

    /// Another one comes on screen in its place. nil: it is the last one, which stays.
    private func takeOut(_ tab: ProcessLabTab) -> Int? {
        guard tabs.count > 1, let place = tabs.firstIndex(where: { $0 === tab }) else { return nil }
        if tab === shown { show(tab: tabs[place == 0 ? 1 : place - 1]) }
        tabs.remove(at: place)
        return place
    }

    /// It goes for good, with its results and its search. The last one stays.
    func end(tab: ProcessLabTab) { if takeOut(tab) != nil { drop(tab) } }

    private func drop(_ tab: ProcessLabTab) {
        tab.newSearch = nil
        if afterTexts?.tab === tab { afterTexts = nil } else if tab.isSearching, running == nil { _ = pause.cancelWaiting() }
        if let set = tab.set { drop(set: set, asksAgain: false) }
        (tab.set, tab.hasSet) = (nil, false)
        tellBusy()
    }

    static func isBusy(_ name: String) -> String { "\u{201C}\(name)\u{201D} is searching. Wait until it ends, or cancel it there." }
    static func isStopping(_ name: String) -> String { "\u{201C}\(name)\u{201D} is being stopped. Try again in a moment." }

    /// What each tab has to know of the others: why it cannot search now, and whether one of them holds results.
    private func tellBusy() {
        var one = tabs.first { $0.isSearching }
        if one == nil, case .tab(let tab)? = running?.owner { one = tab }
        let words = searchingScript != nil ? Self.scriptSearches : one.map { has($0) ? Self.isBusy($0.name) : Self.isStopping($0.name) }, holding = tabs.filter(\.holdsResults)
        for tab in tabs {
            let busy = tab === one ? nil : words, othersHold = holding.contains { $0 !== tab }
            if tab.panel.busy != busy { tab.panel.busy = busy }
            if tab.panel.othersHold != othersHold { tab.panel.othersHold = othersHold }
        }
    }

    /// Said of this search. On screen it takes the place of what was said of the program.
    private func say(_ text: String?, of tab: ProcessLabTab) {
        if tab === shown, ofWindow != nil { ofWindow = nil }
        if tab.words != text { tab.words = text }
    }

    // MARK: the program

    /// Ends the tool before it, with all it found, and starts a new one, which asks the person. #3571: a large write is put back first.
    func open(_ choice: ProcessLabChoice) {
        guard !writes.isEmpty else { return openNow(choice) }
        words = Self.putsBackFirst
        afterWrites { [weak self] in self?.openNow(choice) }
    }
    private func openNow(_ choice: ProcessLabChoice) {
        close()
        program = choice
        state = .opening
        words = "Prosper asks you whether it may read \u{201C}\(ProcessText.shown(choice.name))\u{201D}. After your yes, macOS may ask too."
        let mine = turn
        tool = make(choice) { [weak self] news in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.hear(news, mine) } }
        }
        guard let tool else { return end(MemoryOver(.ended, Self.notTheChosen)) }
        tool.start()
    }

    /// Only while it is opened: the question goes away.
    func cancelOpening() { if state == .opening { tool?.cancel() } }

    // MARK: #3571: a large write, all or nothing

    /// Seconds without an answer of the tool. Then it is closed all the same.
    static let patience = 10.0
    static let putsBackFirst = "Prosper puts back what it was writing, and then opens the other program."
    /// What ends each that runs: it puts back what it has written.
    private var writes: [ObjectIdentifier: @MainActor () -> Void] = [:]
    /// What is done after them. The last one asked for counts.
    private var ending: (then: @MainActor () -> Void, timer: AnyObject)?
    /// No other large write begins.
    var isEnding: Bool { ending != nil }

    func writeBegins(_ write: AnyObject, cancel: @escaping @MainActor () -> Void) { writes[ObjectIdentifier(write)] = cancel }
    func writeEnded(_ write: AnyObject) {
        // One that the program was taken from does not count any more.
        guard writes.removeValue(forKey: ObjectIdentifier(write)) != nil, writes.isEmpty else { return }
        endNow()
    }
    /// As `close`, after what runs was put back. This lives until then, also without the window.
    func closeAfterWrites() { afterWrites { [self] in close() } }

    private func afterWrites(_ then: @escaping @MainActor () -> Void) {
        guard !writes.isEmpty else { return then() }
        ending = (then, alarm())
        for cancel in writes.values { cancel() }
    }
    private func alarm() -> AnyObject { afterPatience { [weak self] in self?.endNow() } }
    /// Once, and never when what comes back is dropped before.
    func afterPatience(_ then: @escaping @MainActor () -> Void) -> AnyObject { clock.once(Self.patience, then) }
    private func endNow() {
        let now = ending
        ending = nil
        now?.then()
    }

    /// The program is closed here, or the window is. At once: a large write that runs is not put back (#3571: `closeAfterWrites`).
    func close() {
        dropTool()
        (writes, ending) = ([:], nil)
        (state, program, words) = (.none, nil, nil)
        mayOpenAgain = false
        for tab in tabs { (tab.isOld, tab.words) = (false, nil) }
        offer()
        tellAll(.program(.closed))
    }

    /// The press on "Open again". The person is asked anew.
    func openItAgain() { if let openAgain { open(openAgain) } }

    /// The programs of the picker's list, whenever it changes.
    func programs(_ list: [ProcessLabChoice]) {
        known = list
        offer()
    }

    private func offer() {
        var found: ProcessLabChoice?
        if mayOpenAgain, let program {
            found = known.filter { $0.path == program.path && $0.bundleID == program.bundleID && $0.id.pid != program.id.pid }.max { $0.id.started < $1.id.started }
        }
        if found != openAgain { openAgain = found }
    }

    /// #3422: the loaded files of the opened program and their names, made at the first question; nil: no program is open. It
    /// reads nothing by itself: `look`, off the main thread, and `follow` do, while something of it is on screen. Whoever keeps it
    /// after the program was closed has what was read; it reads no more.
    var names: ProgramNames? {
        guard state == .open, let tool else { return nil }
        if let named { return named.names }
        let source = ProgramToolSource(tool), mine = turn
        let names = ProgramNames(modules: source, memory: source, own: .ours(), onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }
                    self.namesTurn += 1
                }
            }
        })
        named = Named(source, names)
        return names
    }

    /// #3445: for reading only; nil: no program is open. It is over with the program, and then says so.
    var byteSource: ProgramToolSource? {
        guard state == .open, let tool else { return nil }
        if byteWayIn == nil { byteWayIn = ByteWayIn(ProgramToolSource(tool)) }
        return byteWayIn?.source
    }

    private func dropTool() {
        let script = searchingScript
        pause.forget()
        (named, byteWayIn) = (nil, nil)
        if let tool {
            leaving[turn] = tool
            tool.stop()
        }
        tool = nil
        turn += 1
        (running, isAsking, isDue, lastSet) = (nil, false, false, 0)
        for tab in held { (tab.set, tab.hasSet) = (nil, false) }
        if closed != nil { closed = nil }       // #3602: its results went with the tool
        if changing != .no { changing = .no }
        if pointersMap != .none { pointersMap = .none }
        (pointersNo, mapMadeAt) = (nil, nil)
        if pointerPaths != .none { pointerPaths = .none }
        startsDoor.drop()
        changes.forget()
        (afterTexts, textsNumber) = (nil, nil)
        (firstLook, atFirstLook) = (nil, [])
        forgetScripts(script)
    }

    private func end(_ over: MemoryOver) {
        let wasOpen = state == .open, hadChanges = !changes.acts.isEmpty
        dropTool()
        state = .over
        for tab in tabs { tab.words = nil }
        words = hadChanges ? over.words + (changes.goneWords(locale).map { " " + $0 } ?? "") : over.words
        switch over.kind {
        case .ended, .lost where wasOpen:
            for tab in tabs { tab.isOld = tab.count > 0 }
            mayOpenAgain = true
            tellAll(.program(.ended))
        case .cancelled, .stopped:
            state = .none
            program = nil
            tellAll(.program(.closed))
        case .refused, .broken, .lost:
            tellAll(.program(wasOpen ? .ended : .refused))
        }
        offer()
    }

    // MARK: whether it may be changed

    /// The one press there is for it: asks the person, or takes the yes back. Nothing else asks.
    func pressChanging() {
        guard state == .open else { return }
        switch changing {
        case .no: askToChange()
        case .yes: stopChanging()
        case .asking, .stopping: break
        }
    }

    /// The answer of the person comes as news.
    private func askToChange() {
        (changing, words) = (.asking, nil)
        ask(.askToChange) { session, answer in
            switch answer {
            case .success(.asking), .failure(.alreadyAsking), .failure(.over): break
            case .failure(.mayChangeAlready): session.changing = .yes
            case .failure(let no): (session.changing, session.words) = (.no, no.words)
            case .success: session.disagree()
            }
        }
    }

    private func stopChanging() {
        (changing, words) = (.stopping, Self.stillAsks)
        ask(.takeBack) { session, answer in
            switch answer {
            case .success(.takenBack), .failure(.over): break
            case .failure(.noQuestion): (session.changing, session.words) = (.no, nil)      // there is no yes any more
            case .failure(let no): (session.changing, session.words) = (.yes, no.words)
            case .success: session.disagree()
            }
        }
    }

    private func hear(_ how: MemoryMayChange) {
        guard state == .open else { return }
        switch how {
        case .yes: changing = .yes
        case .no: (changing, words) = (.no, Self.onlyReading)
        case .takenBack: changing = .no
        }
    }

    // MARK: changing and holding

    /// #3434: a held value was let go by the tool.
    var onLetGo: (_ number: UInt32, _ why: MemoryObstacle) -> Void = { _, _ in }
    /// #3514: for the window of the texts, which is the only one that asks for them.
    var onTexts: (TextsNews) -> Void = { _ in }
    /// The look that runs; each has another number, also those of another program.
    private var textsNumber: UInt32? { didSet { if textsNumber == nil, oldValue != nil { startsDoor.othersEnded() } } }
    private var lastTexts: UInt32 = 0
    /// #3530: the search of the person that begins when this look has ended, which it was told to.
    private var afterTexts: (tab: ProcessLabTab, number: Int, begin: @MainActor () -> Void)?

    /// Nothing is asked of the tool without the yes of the person, nor once it is being taken back. nil: the program is gone.
    /// #3503: nothing else in the app has the tool write, so each write is in `changes`.
    /// #3535: `known` hears once what was loaded when it was written: before the answer, or when the first look is done.
    func change(_ list: [ProcessLabWrite], _ act: ProcessLabAct, known: @escaping @MainActor (@escaping ProcessLabGround.Map) -> Void = { _ in }) async -> Result<[MemoryChanged], MemoryNo>? {
        guard changing == .yes else { return .failure(.onlyReading) }
        let answer = await reply(.change(list.map(\.change)))
        if let ending { self.ending = (ending.then, alarm()) }
        switch answer {
        case .success(.changed(let all))? where all.count == list.count:
            let time = now(), mine = changes.program
            if firstLook != nil {
                // #3535: nobody waits for it. Its list counts only when it stayed the same from its first question to its last, so it is that of this moment.
                let ids = changes.wrote(list, all, act, at: time, on: { _ in .unknown })
                atFirstLook.append { [weak self] ground in
                    self?.changes.knows(ids, on: ground)
                    known(ground)
                }
                return .success(all)
            }
            // #3526: asked after the write, so that nothing comes between it and the look at where it goes.
            let ground = await ground()
            guard mine == changes.program else { return nil }
            changes.wrote(list, all, act, at: time, on: ground)
            known(ground)
            return .success(all)
        case .failure(let no)? where no != .over: return .failure(no)
        case .success?:
            disagree()
            return nil
        default: return nil
        }
    }

    /// #3526: what is loaded where, asked of the program. Set by the window of the lab; nil: nothing is asked, and no address is in a library.
    var groundOf: (@MainActor (ProcessLabSession) async -> ProcessLabGround.Map)?
    func ground() async -> ProcessLabGround.Map {
        guard let groundOf else { return { _ in .none } }
        // #3535: two at once would read the whole list twice.
        await firstLook?.value
        return await groundOf(self)
    }
    /// #3547: for a value that is going to be held, which waits for no first look and is told when that is done.
    func groundThen() async -> ProcessLabGroundThen {
        let then = ProcessLabGroundThen()
        if firstLook == nil { then.map = await ground() } else { atFirstLook.append { then.map = $0 } }
        return then
    }

    /// #3535: the look that begins with the yes. The list is read whole once, and each look after it is one short question while it stays
    /// the same. Writes that come before it is done are told by `atFirstLook`.
    private var firstLook: Task<Void, Never>?, atFirstLook: [@MainActor (@escaping ProcessLabGround.Map) -> Void] = []
    private func lookFirst() {
        guard let groundOf, firstLook == nil else { return }
        let mine = turn
        firstLook = Task { [weak self] in
            guard let self else { return }
            let ground = await groundOf(self)
            guard turn == mine else { return }
            let all = atFirstLook
            (firstLook, atFirstLook) = (nil, [])
            for tell in all { tell(ground) }
        }
    }

    /// All of them, or none.
    func hold(_ rows: [ProcessLabHeld], _ act: ProcessLabAct) async -> Result<Void, MemoryNo>? {
        guard changing == .yes else { return .failure(.onlyReading) }
        switch await reply(.hold(rows.map(\.hold))) {
        case .success(.holding)?:
            changes.holds(rows, act, at: now())
            if changing == .no { changes.letGo(nil, at: now()) }        // the yes went before this answer came here
            return .success(())
        case .failure(let no)? where no != .over: return .failure(no)
        case .success?:
            disagree()
            return nil
        default: return nil
        }
    }

    /// Always allowed.
    func letGo(_ numbers: [UInt32]) async {
        let mine = turn
        var answer = await reply(.letGo(numbers))
        // #3547: with too many questions open the tool has not heard it, and goes on writing.
        while case .failure(.busy)? = answer, turn == mine {
            try? await Task.sleep(for: .milliseconds(20))
            answer = turn == mine ? await reply(.letGo(numbers)) : nil
        }
        if answer != nil { changes.letGo(numbers, at: now()) }
    }

    /// Results whose values the tool has just written: shown without waiting for the next beat.
    func wrote(_ values: [UInt64: [UInt8]]) {
        for tab in held { tab.wrote(values) }
    }

    /// #3450: what a hotkey did not do, until the next act in the panel.
    func say(_ text: String) { words = text }

    // MARK: the panel

    /// #3458: a program that stands still gives a repeated search nothing: one that runs ends, and the tick is grey.
    private func standStill() {
        let still: ScanStill? = pause.isPaused ? .paused : pause.whileSearching && changing == .yes ? .whileSearching : nil
        for tab in held where tab.panel.still != still {
            tab.panel.still = still
            if still != nil, tab.panel.isRepeating { handle(.cancel, tab) }
        }
    }

    /// What the person does in the panel of the tab on screen.
    func send(_ event: ScanEvent) {
        if state == .open, words != nil { words = nil }
        handle(event, shown)
    }

    private func tellAll(_ event: ScanEvent) { for tab in tabs { handle(event, tab) } }

    private func handle(_ event: ScanEvent, _ tab: ProcessLabTab) {
        var next = tab.panel
        let wasSearching = tab.isSearching
        switch event {
        case .finished, .repeated: next.moment = now()
        default: break
        }
        let order = next.handle(event)
        if next != tab.panel { tab.panel = next }
        if let order { carryOut(order, tab) }
        if tab !== shown { noteUnseen(event, tab) }
        tellBusy()
        timeNewSearch(tab)
        tab.list(nextTurn)
        tab.publish()
        pump()
        if wasSearching, !tab.isSearching, tab.isUnseen, has(tab) { onHiddenEnd(tab) }
    }

    /// #3602: a search that ended by itself is news, one that was cancelled is none. With the results the news of them goes.
    private func noteUnseen(_ event: ScanEvent, _ tab: ProcessLabTab) {
        switch event {
        case .finished(_, .stopped(.cancelled)): break
        case .finished, .refused: tab.isUnseen = true
        case .program: if !tab.isOld, tab.isUnseen { tab.isUnseen = false }
        default: break
        }
    }

    private func carryOut(_ order: ScanOrder, _ tab: ProcessLabTab) {
        switch order {
        case .first(let number, let rule, let step, let area):
            let first = MemorySearch(rule, step: step, area: area, fields: tab.panel.fields, locale: locale)
            search(number, tab, isFirst: true, rule) { .first(first, set: $0) }
        case .next(let number, let rule, let step, let area, let base, let repeats):
            var next = MemorySearch(rule, step: step, area: area, fields: tab.panel.fields, locale: locale)
            (next.base, next.repeats) = (base, repeats)
            search(number, tab, isFirst: false, rule) { [next] in .next(next, set: $0) }
        case .cancel(let number):
            if let running {
                if running.isOf(tab, number) { tool?.cancel(set: running.set) }
            } else if let waits = afterTexts, waits.tab === tab, waits.number == number {
                afterTexts = nil
                handle(.finished(number, .stopped(.cancelled)), tab)
            } else if pause.cancelWaiting() { handle(.finished(number, .stopped(.cancelled)), tab) }      // it had not begun
        case .undo:
            tab.wentBack()
            guard let set = tab.set else { return }
            let want = tab.panel.found
            ask(.undo(set: set)) { session, answer in
                if case .success(.undone(let found)) = answer, found == want { return }
                if answer != .failure(.over) { session.disagree() }
            }
        case .forget:
            // The panel orders it only while no search runs, and calls are done in their order, so it cannot meet the hits of a
            // later search. Of a tool that was dropped nobody asks it: that one ends. After a no the tool still holds hits that
            // nobody sees, until the next first search is done.
            guard let set = tab.set else { return }
            ask(.forget(set: set)) { session, answer in
                switch answer {
                case .success(.forgotten), .failure: break
                case .success: session.disagree()
                }
            }
        }
    }

    /// #3451: with the tick, once the program stands still.
    private func search(_ number: Int, _ tab: ProcessLabTab, isFirst: Bool, _ rule: ScanRule, _ question: @escaping @MainActor (_ set: Int) -> MemoryAsk) {
        if isMapping || isFinding {
            say((isMapping ? MemoryNo.mapRuns : .pathsRun).words, of: tab)
            return handle(.refused(number, .badRule), tab)
        }
        // #3530: the tool takes no search before the look is over, and says so in its news.
        if isLookingForTexts {
            afterTexts = (tab, number, { [weak self] in self?.search(number, tab, isFirst: isFirst, rule, question) })
            onTexts(.gaveWay)
            return stopTexts(keeps: true)
        }
        pause.search(begin: { [weak self] in self?.begin(number, tab, isFirst: isFirst, rule, question) }, refuse: { [weak self] no in
            self?.say(no.words, of: tab)
            self?.handle(.refused(number, .badRule), tab)
        })
    }

    private func begin(_ number: Int, _ tab: ProcessLabTab, isFirst: Bool, _ rule: ScanRule, _ question: @MainActor (_ set: Int) -> MemoryAsk) {
        dropClosed()        // #3602: before it, so that a closed tab never takes room from a search
        if tab.set == nil { lastSet += 1 }
        let set = tab.set ?? lastSet
        tab.set = set
        running = Running(owner: .tab(tab), set: set, number: number, subject: rule.subject, isFirst: isFirst, sought: ScanSought(rule))
        ask(question(set)) { session, answer in
            guard session.running?.isOf(tab, number) == true else { return }
            switch answer {
            case .success(.started):
                session.running?.hasStarted = true
                tab.hasSet = true
            case .success: session.disagree()
            case .failure(.over): break   // the news of it come next
            case .failure(let no):
                session.running = nil
                guard session.held.contains(where: { $0 === tab }) else { return }
                if !tab.hasSet { tab.set = nil }   // the number was sent and made no set: it is used, and the next search takes another
                session.say(no.words, of: tab)
                if case .scan(let why) = no { session.handle(.refused(number, why), tab) } else { session.handle(.refused(number, .badRule), tab) }
            }
        }
    }

    // MARK: #3611: a script beside the tabs

    static let scriptSearches = "A script is searching: Stop is in the window Scripts."
    /// What the tool holds for the runs of scripts. The numbers stay here; the run is held, so that no other one is ever taken for it.
    private var scriptSets: [ObjectIdentifier: (script: ProcessLabScriptSeat, set: Int)] = [:]
    /// Its search begins once the program stands still; from then on it is in `running`.
    private var waitingScript: ProcessLabScriptSeat? { didSet { if waitingScript !== oldValue { tellBusy() } } }
    private var searchingScript: ProcessLabScriptSeat? { if case .script(let script)? = running?.owner { script } else { waitingScript } }
    /// Who waits for rows or a step back. With the tool they are let go, whatever it still answers (sec-1, S1).
    private var scriptWaits: [Int: CheckedContinuation<Result<MemoryAnswer, MemoryNo>?, Never>] = [:], lastScriptWait = 0

    /// `script.end` is called once for each call of this. One that cannot begin now is refused and never waits for another: a repeated search of
    /// the person might never end.
    func search(_ search: MemorySearch, isFirst: Bool, for script: ProcessLabScriptSeat) {
        guard state == .open, tool != nil else { return script.end(.gone) }
        let work: ProcessLabScriptSearchNot.Work? = isMapping ? .map : isFinding ? .paths : isSearching ? .search : isLookingForTexts ? .texts : nil
        if let work { return script.end(.not(.busy(work))) }
        guard isFirst || scriptSets[ObjectIdentifier(script)] != nil else { return script.end(.not(.refused)) }
        waitingScript = script
        pause.search(begin: { [weak self] in self?.begin(search, isFirst: isFirst, for: script) }, refuse: { [weak self] no in
            self?.waitingScript = nil
            script.end(no == .busy ? .not(.crowded) : .not(.cannotPause))
        })
    }

    private func begin(_ search: MemorySearch, isFirst: Bool, for script: ProcessLabScriptSeat) {
        dropClosed()
        let id = ObjectIdentifier(script), isNew = scriptSets[id] == nil
        if isNew { lastSet += 1 }
        let set = scriptSets[id]?.set ?? lastSet
        scriptSets[id] = (script, set)
        // Before `waitingScript`: between the two nobody may take the tool for free.
        running = Running(owner: .script(script), set: set, number: 0, subject: search.rule.subject, isFirst: isFirst, sought: nil)
        waitingScript = nil
        ask(isFirst ? .first(search, set: set, isSmall: true) : .next(search, set: set)) { session, answer in
            guard let running = session.running, running.set == set, !running.hasStarted else { return }
            switch answer {
            case .success(.started): session.running?.hasStarted = true
            case .success: session.disagree()
            case .failure(.over): break   // the news of it come next
            case .failure(let no):
                session.running = nil
                if isNew { session.scriptSets[id] = nil }   // as for a tab: the number is used
                script.end(ProcessLabScriptSought(no).ofNoBeginning)
            }
        }
    }

    private func end(_ script: ProcessLabScriptSeat, _ why: ScanStop, isFirst: Bool) {
        let end = ProcessLabScriptSought<Int>(why)
        // The run takes it for one that never began, so it would not drop what the tool has made.
        if isFirst, case .not(.refused) = end { drop(of: script) }
        script.end(end)
    }

    func cancelSearch(of script: ProcessLabScriptSeat) {
        if waitingScript === script {
            _ = pause.cancelWaiting()
            waitingScript = nil
            script.end(.not(.cancelled))
        } else if let one = running, searchingScript === script { tool?.cancel(set: one.set) }
    }

    /// What it found goes. A search that still runs ends as it would.
    func drop(of script: ProcessLabScriptSeat) {
        if let gone = scriptSets.removeValue(forKey: ObjectIdentifier(script)) { drop(set: gone.set, asksAgain: true) }
    }

    /// sec-1, C1: of a set that nobody dropped the results would stay as long as the tool. The client keeps the question until there is a place
    /// for it, so any no means that the two count differently. `asksAgain`: of a script, also after `busy`, until it was heard or the tool is gone.
    private func drop(set: Int, asksAgain: Bool) {
        let mine = turn
        ask(.drop(set: set)) { session, answer in
            switch answer {
            case .success(.forgotten), .failure(.over): break
            case .failure(.busy) where asksAgain:
                Task { [weak session] in
                    try? await Task.sleep(for: .milliseconds(20))
                    if let session, session.turn == mine { session.drop(set: set, asksAgain: true) }
                }
            default: session.disagree()
            }
        }
    }

    /// `MemorySearch.most` at most, with their values of now. nil: the tool is gone, or there are none.
    func rows(of script: ProcessLabScriptSeat, from: Int, count: Int) async -> Result<[MemoryRow], MemoryNo>? {
        switch await ask(about: script, { .rows(from: from, count: count, set: $0) }) {
        case .success(.rows(let rows))?: return .success(rows)
        case .failure(let no)?: return .failure(no)
        case .success?: disagree()
        case nil: break
        }
        return nil
    }

    func stepBack(of script: ProcessLabScriptSeat) async -> Result<Int, MemoryNo>? {
        switch await ask(about: script, { .undo(set: $0) }) {
        case .success(.undone(let found))?: return .success(found)
        case .failure(let no)?: return .failure(no)
        case .success?: disagree()
        case nil: break
        }
        return nil
    }

    private func ask(about script: ProcessLabScriptSeat, _ question: (_ set: Int) -> MemoryAsk) async -> Result<MemoryAnswer, MemoryNo>? {
        guard tool != nil, let set = scriptSets[ObjectIdentifier(script)]?.set else { return nil }
        lastScriptWait += 1
        let mine = turn, number = lastScriptWait, question = question(set)
        let answer = await withCheckedContinuation { waiting in
            scriptWaits[number] = waiting
            ask(question) { session, answer in session.scriptWaits.removeValue(forKey: number)?.resume(returning: answer) }
        }
        return mine == turn ? answer : nil
    }

    /// The tool is gone. `script`: the one that was searching.
    private func forgetScripts(_ script: ProcessLabScriptSeat?) {
        let waits = scriptWaits.values
        (scriptSets, scriptWaits) = ([:], [:])
        waitingScript = nil
        for one in waits { one.resume(returning: nil) }
        script?.end(.gone)
    }

    // MARK: the map of pointers

    private var isMapping: Bool { if case .running = pointersMap { true } else { false } }

    /// #3467: has the tool make the map; the one before it goes. Not while a search runs, and one at a time: then a map that is there stays.
    func makeMap(_ wish: MemoryMapWish = MemoryMapWish()) {
        guard state == .open, !isMapping else { return }
        (pointersNo, mapWasFull) = (nil, false)     // also of the refusals below
        if isSearching { return refuseMap(Self.searchRuns, pointersMap) }
        if isFinding { return refuseMap(MemoryNo.pathsRun.words ?? Self.noMap, pointersMap) }
        if isLookingForTexts { return refuseMap(MemoryNo.textsRun.words ?? Self.noMap, pointersMap) }
        let before = pointersMap
        pointersMap = .running(nil)
        ask(.makeMap(wish)) { session, answer in
            switch answer {
            case .success(.started):
                // #3628: what was left of a search went with its map.
                if case .there(let found) = session.pointerPaths, found.restAt != nil { session.pointerPaths = .there(found.withoutRest) }
            case .failure(.over): break
            case .success: session.disagree()
            case .failure(.scan(.alreadyScanning)): session.refuseMap(Self.searchRuns, before)
            case .failure(let no): session.refuseMap(no.words ?? Self.noMap, before)
            }
        }
    }

    /// The tool has done nothing.
    private func refuseMap(_ text: String, _ before: PointersMap) {
        if case .there = before { (pointersNo, pointersMap, words) = (text, before, text) } else { pointersMap = .failed(text) }
    }

    /// No search runs beside a map, so this ends no search.
    func cancelMap() { if isMapping { tool?.cancel() } }

    // MARK: the paths in it

    private var isFinding: Bool {
        switch pointerPaths {
        case .running, .asks: true
        case .none, .there, .failed: false
        }
    }

    /// #3478: has the tool search the map that is there for the ways to this address; the paths before go. One long job at a time: after a
    /// refusal those that are there stay.
    /// #3617: `starts`: the numbers of those the tool took before.
    func findPaths(to target: UInt64, _ settings: PointerSearchSettings = PointerSearchSettings(), starts: [Int] = []) {
        guard state == .open, !isFinding else { return }
        let fault = settings.faults.first.map(PointerSearchWords.fault)
        searchPaths(.findPaths(MemoryPathsWish(target: target, settings: settings), starts: starts), fault)
    }

    /// #3628: the search that was stopped goes on, and what it found stays in the list. As `findPaths`, but when it comes to nothing the list and
    /// what is left are as they were.
    func goOnPaths(starts: [Int] = []) {
        guard state == .open, case .there(let found) = pointerPaths, found.restAt != nil else { return }
        searchPaths(.goOnPaths(starts: starts), isMore: true)
    }

    /// What stands again when the search that goes on comes to nothing.
    private var goesOnFrom: PointerPaths?
    /// The last press for paths did nothing in the tool, which has what it had.
    private(set) var pathsWereRefused = false

    private func searchPaths(_ wish: MemoryAsk, _ fault: String? = nil, isMore: Bool = false) {
        (pointersNo, pathsWereRefused, goesOnFrom) = (nil, false, isMore ? pointerPaths : nil)
        let before = pointerPaths
        if isMapping { return refusePaths(MemoryNo.mapRuns.words, before) }
        if isLookingForTexts { return refusePaths(MemoryNo.textsRun.words, before) }
        if isSearching { return refusePaths(Self.searchRuns, before) }
        guard case .there = pointersMap else { return refusePaths(MemoryNo.noMap.words, before) }
        if let fault { return refusePaths(fault, before) }
        // Now, not with the answer: a short search may be done before that comes.
        pathsTurn += 1
        pointerPaths = .running(nil)
        ask(wish) { session, answer in
            switch answer {
            case .success(.started), .failure(.over): break
            case .success: session.disagree()
            case .failure(.restGone):
                if case .there(let found) = before { session.refusePaths(MemoryNo.restGone.words, .there(found.withoutRest)) } else { session.refusePaths(MemoryNo.restGone.words, before) }
            case .failure(.scan(.alreadyScanning)): session.refusePaths(Self.searchRuns, before)
            case .failure(let no): session.refusePaths(no.words, before)
            }
        }
    }

    private func refusePaths(_ text: String?, _ before: PointerPaths) {
        let text = text ?? Self.noPaths
        pathsWereRefused = true
        if case .there = before { (pointersNo, pointerPaths, words) = (text, before, text) } else { pointerPaths = .failed(text) }
    }

    /// At a limit: go on with twice as much, or what there is is enough. The end comes as news.
    func answerPaths(goOn: Bool) {
        guard case .asks(let question) = pointerPaths else { return }
        pointersNo = nil
        pointerPaths = .running(nil)
        ask(.answerPaths(number: question.number, goOn: goOn)) { session, answer in
            switch answer {
            // Without such a question the search has ended or was cancelled, and says so itself.
            case .success(.heard), .failure(.noLimit), .failure(.over): break
            case .success: session.disagree()
            case .failure(let no):
                // The tool did not hear it and still waits.
                guard case .running(nil) = session.pointerPaths else { return }
                (session.pointersNo, session.pointerPaths, session.words) = (no.words, .asks(question), no.words)
            }
        }
    }

    /// What was found stays.
    func cancelPaths() { if isFinding { tool?.cancel() } }

    /// `count` paths from this place in their order on, `MemoryPathsPage.most` at most, with `bytes` from where each leads now. nil: there
    /// are none, or the program or the search is another one by now.
    func paths(from: Int, count: Int, bytes: Int) async -> Result<MemoryPathsPage, MemoryNo>? {
        guard case .there = pointerPaths else { return nil }
        let mine = pathsTurn, answer = await reply(.paths(from: from, count: count, bytes: bytes))
        guard case .there = pointerPaths, mine == pathsTurn else { return nil }
        switch answer {
        case .success(.paths(let page))?: return .success(page)
        case .failure(let no)? where no != .over: return .failure(no)
        case .success?:
            disagree()
            return nil
        default: return nil
        }
    }

    // MARK: the texts in the memory

    /// #3514: how the look for texts with a number goes on. Only what belongs to the newest one is told.
    /// `gaveWay`: #3530: a search of the person ends it; what was found until then comes as `found`.
    enum TextsNews: Equatable { case progress(MemoryTextsProgress), found(MemoryTextsFound), stopped(MemoryTextsStop), refused(String), gaveWay }

    private var isLookingForTexts: Bool { textsNumber != nil }

    /// Has the tool look for the texts; what it looked for before ends, and its places go. The hits of a search stay. `onTexts` hears of it
    /// until the end. nil: nothing began, and `onTexts` has heard why.
    @discardableResult
    func findTexts(readOnlyToo: Bool, least: Int, typed: String) -> UInt32? {
        guard state == .open else { return nil }
        if isMapping || isFinding {
            onTexts(.refused((isMapping ? MemoryNo.mapRuns : .pathsRun).words ?? Self.searchRuns))
            return nil
        }
        if isSearching {
            onTexts(.refused(Self.searchRuns))
            return nil
        }
        lastTexts &+= 1
        if lastTexts == 0 { lastTexts = 1 }
        let number = lastTexts
        textsNumber = number
        ask(.findTexts(MemoryTextsWish(number: number, forms: .all, memory: .all, filter: MemoryTextsWish.pages(readOnlyToo: readOnlyToo), least: least, typed: typed))) { session, answer in
            switch answer {
            case .success(.started), .failure(.over): break
            case .success: session.disagree()
            case .failure(let no):
                guard session.textsNumber == number else { return }
                session.textsEnded()
                session.onTexts(.refused(no == .scan(.alreadyScanning) ? Self.searchRuns : no.words ?? MemoryNo.badTexts.words ?? ""))
            }
        }
        return number
    }

    /// Ends this work and no other. `keeps`: the texts found until then stay, and `onTexts` hears of them; else nobody wants them any more.
    func stopTexts(keeps: Bool) {
        guard state == .open else { return }
        if keeps, !isLookingForTexts { return }
        ask(.stopTexts(keeps: keeps)) { session, answer in
            switch answer {
            case .success(.heard), .failure: break
            case .success: session.disagree()
            }
        }
        // Behind that question: then the tool has given the look up, and takes a search.
        if !keeps { textsEnded() }
    }

    private func textsEnded() {
        let next = afterTexts
        (textsNumber, afterTexts) = (nil, nil)
        next?.begin()
    }

    private func hearTexts(_ news: MemoryNews) {
        switch news {
        case .textsProgress(let now): if now.number == textsNumber { onTexts(.progress(now)) }
        case .textsFound(let found):
            guard found.number == textsNumber else { return }
            textsEnded()
            onTexts(.found(found))
        case .textsStopped(let number, let why):
            guard number == textsNumber else { return }
            textsEnded()
            onTexts(.stopped(why))
        default: break
        }
    }

    /// `count` texts of the look with this number from this place on, `MemoryTextsPage.most` at most, each read now. nil: the program is
    /// another one by now, or a newer look has begun.
    func texts(_ number: UInt32, from: Int, count: Int) async -> Result<MemoryTextsPage, MemoryNo>? {
        guard state == .open, number == lastTexts else { return nil }
        let answer = await reply(.texts(number: number, from: from, count: count))
        guard number == lastTexts else { return nil }
        switch answer {
        case .success(.texts(let page))?: return .success(page)
        case .failure(let no)? where no != .over: return .failure(no)
        case .success?:
            disagree()
            return nil
        default: return nil
        }
    }

    /// The answer comes back here, unless the tool is another one by then.
    private func ask(_ question: MemoryAsk, _ answer: @escaping @MainActor (ProcessLabSession, Result<MemoryAnswer, MemoryNo>) -> Void) {
        let mine = turn
        tool?.ask(question) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }
                    answer(self, result)
                }
            }
        }
    }

    /// The panel shows other hits than the tool holds. Nothing can be said of either any more.
    func disagree() { end(MemoryOver(.broken, "Prosper lost track of this search, so the program was closed. Open it again to go on.")) }

    private func hear(_ news: MemoryNews, _ from: Int) {
        if case .over = news { leaving[from] = nil }
        guard from == turn else { return }
        switch news {
        case .opened:
            guard state == .opening else { return }
            state = .open
            words = nil
            tellAll(.program(.opened))
        case .progress(let done, let all, let set):
            guard let tab = tab(of: set), let running = started(set) else { return }
            handle(.progress(running.number, .at(done, of: all)), tab)
        case .done(let found, let set):
            let tab = tab(of: set)
            guard let running = started(set) else { return }
            self.running = nil      // also of a tab that is gone: now the others can search
            if case .script(let script) = running.owner { return script.end(.done(found)) }
            guard let tab else { return }
            if !running.hasRun { tab.land(running.subject, running.sought, isFirst: running.isFirst) }
            tab.searched()
            handle(.finished(running.number, .done(found: found)), tab)
        case .repeated(let found, let set):
            guard let tab = tab(of: set), let running = started(set) else { return }
            if !running.hasRun { tab.land(running.subject, running.sought, isFirst: running.isFirst) }
            self.running?.hasRun = true
            tab.searched()
            handle(.repeated(running.number, found: found), tab)
        case .forgot(let numbers, let set): if let tab = tab(of: set) { handle(.forgot(numbers), tab) }
        case .stopped(let why, let own, let set):
            let tab = tab(of: set)
            guard let running = started(set) else { return }
            self.running = nil
            if case .script(let script) = running.owner { return end(script, why, isFirst: running.isFirst) }
            guard let tab else { return }
            say(own, of: tab)
            handle(.finished(running.number, .stopped(why)), tab)
        case .mayChange(let how): hear(how)
        case .letGo(let id, let why):
            changes.letGo([id], at: now())
            onLetGo(id, why)
        case .mapProgress(let now): if isMapping { pointersMap = .running(now) }
        case .mapMade(let made): if isMapping { (mapMadeAt, pointersMap) = (now(), .there(made)) }
        case .mapStopped(let why, let isFull): if isMapping { (mapWasFull, pointersMap) = (isFull, why.map(PointersMap.failed) ?? .none) }
        case .pathsProgress(let now): if case .running = pointerPaths { pointerPaths = .running(now) }
        case .pathsAsk(let question): if isFinding { pointerPaths = .asks(question) }
        case .pathsFound(let found): if isFinding { pointerPaths = .there(found) }
        case .pathsStopped(let why, _):
            guard isFinding else { break }
            if let goesOnFrom { refusePaths(why, goesOnFrom) } else { pointerPaths = .failed(why) }
        case .checkProgress, .pathsChecked, .checkStopped: startsDoor.hear(news)
        case .textsProgress, .textsFound, .textsStopped: hearTexts(news)
        case .over(let over):
            tool = nil   // it has ended by itself
            end(over)
        }
    }

    /// Whose results news are about. nil: of a tab that is gone, whose last news come after it. sec-1, C6: a number that was never sent is
    /// of no tab that was, and then the tool cannot be trusted.
    private func tab(of set: Int) -> ProcessLabTab? {
        if set > lastSet { disagree() }
        return held.first { $0.set == set }
    }
    /// The search in this set, once the tool has said that it began.
    private func started(_ set: Int) -> Running? { running.flatMap { $0.set == set && $0.hasStarted ? $0 : nil } }

    private func timeNewSearch(_ tab: ProcessLabTab) {
        guard tab.newSearch?.number != tab.panel.newSearch else { return }
        tab.newSearch = tab.panel.newSearch.map { number in
            (number, clock.once(Self.takeBack) { [weak self, weak tab] in if let tab { self?.handle(.newSearchIsFinal(number), tab) } })
        }
    }

    // MARK: the hits

    /// The rows that are on screen now, by their places in the list; nil: the window is hidden.
    func show(_ rows: Range<Int>?) {
        isCovered = rows == nil
        let new = rows ?? 0..<0
        guard new != shown.seen else { return }
        shown.seen = new
        if !new.isEmpty { shown.lastSeen = new }
        shown.publish()
        pump()
    }

    /// Asks the next question for the tab on screen, if there is one: first for rows, then for their values. One at a time.
    private func pump() {
        let isLive = state == .open && !shown.onScreen.isEmpty
        if !isLive { (ticker, isDue) = (nil, false) } else if ticker == nil {
            ticker = clock.every(Self.beat) { [weak self] in
                self?.isDue = true
                self?.pump()
            }
        }
        guard isLive, !isAsking else { return }
        // During a search the tool may already hold the next hits, before it says so. Between two runs of a repeated one (#3458)
        // that is so for a moment, and the news of it lists them anew.
        let mine = running.flatMap { $0.isOf(shown) ? $0 : nil }
        if mine == nil || mine?.hasRun == true, askRows(shown) { return }
        if isDue {
            isDue = false
            askValues(shown)
        }
    }

    private func askRows(_ tab: ProcessLabTab) -> Bool {
        guard let set = tab.set else { return false }
        let look = tab.onScreen, page = tab.page
        var wanted = page.wanted, from = page.held.upperBound
        if look.lowerBound < wanted.lowerBound || look.upperBound > wanted.upperBound {
            let start = max(0, look.lowerBound + look.count / 2 - MemorySearch.most / 2)
            wanted = start..<start + min(tab.count - start, MemorySearch.most)
            from = start
        } else if page.isWhole || from >= look.upperBound {
            return false
        }
        isAsking = true
        let list = tab.listTurn
        ask(.rows(from: from, count: wanted.upperBound - from, base: tab.panel.baseNumber, set: set)) { session, answer in
            session.isAsking = false
            guard tab.listTurn == list else { return session.pump() }
            if from == wanted.lowerBound { tab.page = ProcessLabTab.Page(wanted: wanted) }
            switch answer {
            case .success(.rows(let rows)):
                tab.page.rows += rows
                tab.page.isWhole = rows.isEmpty
            case .success: tab.page.isWhole = true
            case .failure(let no):
                // Not asked again until other rows are looked at.
                tab.page.isWhole = true
                if no != .over { session.say(no.words, of: tab) }
            }
            tab.publish()
            session.pump()
        }
        return true
    }

    // MARK: for the kept list and the clipboard

    /// Why no hits can be taken now; nil: they can.
    var whyNotTake: String? { whyNotTake(shown) }
    func whyNotTake(_ tab: ProcessLabTab) -> String? { tab.count == 0 ? "There are no results." : running?.isOf(tab) == true ? "Wait until the search ends, or cancel it." : nil }

    /// The hits at these places with their values of now, in their order. Fewer when the tool has no more, and only those held
    /// when the program has ended. nil: the hits are others by now. #3602: whoever asks names the tab, as it was at the press: when this begins
    /// another one can be on screen.
    func take(_ places: IndexSet, in tab: ProcessLabTab) async -> [ProcessLabHit]? {
        guard whyNotTake(tab) == nil else { return nil }
        let list = tab.listTurn, subject = tab.subject, sought = tab.shownSought, base = tab.panel.baseNumber, isHex = tab.panel.fields.isHex, page = tab.page
        func hit(_ place: Int, _ row: MemoryRow) -> ProcessLabHit { ProcessLabHit(place, row, subject, sought: sought, hex: isHex, locale: locale) }
        guard state == .open else { return places.intersection(IndexSet(integersIn: page.held)).map { hit($0, page.rows[$0 - page.wanted.lowerBound]) } }
        var taken: [ProcessLabHit] = [], next = places.first
        while let from = next, from < tab.count, let set = tab.set {
            let last = places.integerLessThanOrEqualTo(from + min(tab.count - from, MemorySearch.most) - 1) ?? from
            guard case .success(.rows(let rows))? = await reply(.rows(from: from, count: last - from + 1, base: base, set: set)), !rows.isEmpty else { break }
            guard list == tab.listTurn, running?.isOf(tab) != true else { return nil }   // #3483: a search that began meanwhile finds others
            for (index, row) in rows.prefix(last - from + 1).enumerated() where places.contains(from + index) { taken.append(hit(from + index, row)) }
            next = places.integerGreaterThan(from + rows.count - 1)
        }
        return list == tab.listTurn && running?.isOf(tab) != true ? taken : nil
    }

    /// The bytes that stand there now, one answer for each; nil: no program is open.
    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? {
        guard state == .open else { return nil }
        var all: [[UInt8]?] = []
        for start in stride(from: 0, to: spots.count, by: MemorySearch.most) {
            let part = Array(spots[start..<min(start + MemorySearch.most, spots.count)])
            switch await reply(.values(part)) {
            case .success(.values(let values))? where values.count == part.count: all += values
            case nil, .failure(.over)?: return nil
            default: all += part.map { _ in nil }
            }
        }
        return all
    }

    /// #3545: one question, `MemorySearch.most` spots and its `mostBytes` at most, with the reason of a no. nil: the program is gone.
    func read(_ spots: [MemorySpot]) async -> Result<[[UInt8]?], MemoryNo>? {
        guard state == .open else { return nil }
        return switch await reply(.values(spots)) {
        case .success(.values(let values))?: .success(values)
        case .success?: .failure(.unreadable)
        case .failure(let no)?: .failure(no)
        case nil: nil
        }
    }

    /// Unlike `ask` this always comes back: whoever waits is let go with the tool, which answers every question before it ends.
    func reply(_ question: MemoryAsk) async -> Result<MemoryAnswer, MemoryNo>? {
        guard let tool else { return nil }
        let mine = turn, answer = await withCheckedContinuation { waiting in tool.ask(question) { waiting.resume(returning: $0) } }
        return mine == turn ? answer : nil
    }

    /// #3446, #3447: the regions of these pages from this place in the list on, in the pages the tool gives. 0 looks anew. nil: the program is gone.
    func regions(_ filter: RegionFilter, from: Int) async -> Result<(map: MachMap, bytes: UInt64, count: Int), MemoryNo>? {
        guard state == .open else { return nil }
        return switch await reply(.regions(filter, from: from)) {
        case .success(.regions(let map, let bytes, let count))?: .success((map, bytes, count))
        case .success?: .failure(.unreadable)
        case .failure(let no)?: .failure(no)
        case nil: nil
        }
    }

    private func askValues(_ tab: ProcessLabTab) {
        let page = tab.page, first = page.wanted.lowerBound
        var places: [Int] = [], spots: [MemorySpot] = [], room = MemorySearch.mostBytes
        for place in tab.onScreen.clamped(to: page.held) {
            let row = page.rows[place - first]
            guard !row.old.isEmpty else { continue }
            room -= row.old.count
            guard room >= 0 else { break }
            places.append(place - first)
            spots.append(MemorySpot(address: row.address, count: row.old.count))
        }
        guard !spots.isEmpty else { return }
        isAsking = true
        let list = tab.listTurn
        ask(.values(spots)) { session, answer in
            session.isAsking = false
            guard tab.listTurn == list else { return session.pump() }
            // Nothing else changes the page while this is asked. A no leaves the values as they are until the next beat.
            if case .success(.values(let values)) = answer, values.count == places.count {
                for (place, value) in zip(places, values) { tab.page.rows[place].now = value }
                tab.publish()
            }
            session.pump()
        }
    }
}

// #3410: a hit shows values of another program.
extension ProcessLabHit: SizesOnly { var sizes: String { "\(old.count) characters, now \(now.count)" } }
