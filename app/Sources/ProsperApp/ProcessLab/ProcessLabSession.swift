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

    @Published private(set) var panel: ScanPanel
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
    /// Goes up with each search for paths: a page of those before it does not count.
    private var pathsTurn = 0
    /// #3451
    let pause: ProcessLabPause
    /// #3503: what the person changed in the open program.
    let changes = ProcessLabChanges()
    /// What is awaited or went wrong, where the panel has no words for it.
    @Published private(set) var words: String?
    /// Those that are on screen and read. While others are read, some that are not on screen any more.
    @Published private(set) var hits: [ProcessLabHit] = []
    /// Of all hits, also of a program that ended.
    @Published private(set) var count = 0
    /// The hits are as they were last seen: the program ended.
    @Published private(set) var isOld = false
    /// The same program, started again. Only a press opens it.
    @Published private(set) var openAgain: ProcessLabChoice?

    /// The line of text of the window.
    var status: String? { words ?? panel.status }

    private let make: Maker, clock: ProcessLabClock, now: @MainActor () -> Date
    private var tool: (any MemoryTool)?
    /// Goes up with each tool: what an older one still says does not count.
    private var turn = 0
    /// Told to stop, and held until they have: dropped earlier, one that hangs would not be ended.
    private var leaving: [Int: any MemoryTool] = [:]

    private struct Running {
        let number: Int, subject: ScanSubject, isFirst: Bool, sought: ScanSought?
        /// The tool said so. News before it belong to no search.
        var hasStarted = false
        /// #3458: of a repeated one, at least one run is over: the hits are those of the last.
        var hasRun = false
    }
    /// #3600: whose results the tool holds for us, and whether it made that set.
    private var set = (number: 1, isThere: false)
    /// There is one set: whatever the tool says of a search is said of this one.
    private var running: Running? { didSet { if running == nil, oldValue != nil { pause.searchEnded() } } }

    /// Which hits these are: another edition after each search and each step back.
    private struct Listed: Equatable { let edition: Int, count: Int, base: Int }
    private var edition = 0
    /// What the hits are.
    private(set) var subject = ScanSubject.number(.int32)
    /// #3447: of bits and several values: what was searched for last, and one step back.
    private(set) var sought: ScanSought?
    private var soughtBefore: ScanSought?
    /// #3458: of the search whose old values are shown.
    private var shownSought: ScanSought? { panel.base == .last ? sought : panel.baseSought }
    private var listed: Listed?
    /// Goes up with each other list: rows and values asked for before do not count.
    @Published private(set) var listTurn = 0

    /// The rows held, those around the place looked at. They begin at `wanted.lowerBound`.
    private struct Page {
        var wanted = 0..<0, rows: [MemoryRow] = []
        /// There are no more, whatever the count says.
        var isWhole = false
        var held: Range<Int> { wanted.lowerBound..<wanted.lowerBound + rows.count }
    }
    private var page = Page()
    private var seen = 0..<0
    private var isAsking = false, isDue = false
    private var ticker: AnyObject?, newSearch: (number: Int, timer: AnyObject)?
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
        (panel, self.clock, self.now, self.make) = (ScanPanel(locale: locale), clock, now, make)
        pause = ProcessLabPause(clock: clock, front: front)
        pause.onChange = { [weak self] in self?.objectWillChange.send() }
        pause.onStill = { [weak self] in self?.standStill() }
        pause.ask = { [weak self] question, answer in self?.ask(question) { answer($1) } }
        pause.say = { [weak self] in self?.words = $0 }
        pause.disagree = { [weak self] in self?.disagree() }
        pause.mayPause = { [weak self] in self?.state == .open && self?.changing == .yes }
        pause.pid = { [weak self] in self?.program?.id.pid }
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
        set = (1, false)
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
        (isOld, mayOpenAgain) = (false, false)
        offer()
        handle(.program(.closed))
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
        pause.forget()
        (named, byteWayIn) = (nil, nil)
        if let tool {
            leaving[turn] = tool
            tool.stop()
        }
        tool = nil
        turn += 1
        (running, isAsking, isDue) = (nil, false, false)
        if changing != .no { changing = .no }
        if pointersMap != .none { pointersMap = .none }
        if pointerPaths != .none { pointerPaths = .none }
        changes.forget()
        (afterTexts, textsNumber) = (nil, nil)
        (firstLook, atFirstLook) = (nil, [])
    }

    private func end(_ over: MemoryOver) {
        let wasOpen = state == .open, hadChanges = !changes.acts.isEmpty
        dropTool()
        state = .over
        words = hadChanges ? over.words + (changes.goneWords(panel.locale).map { " " + $0 } ?? "") : over.words
        switch over.kind {
        case .ended, .lost where wasOpen:
            isOld = count > 0
            mayOpenAgain = true
            handle(.program(.ended))
        case .cancelled, .stopped:
            state = .none
            program = nil
            handle(.program(.closed))
        case .refused, .broken, .lost:
            handle(.program(wasOpen ? .ended : .refused))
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
    private var textsNumber: UInt32?, lastTexts: UInt32 = 0
    /// #3530: the search of the person that begins when this look has ended, which it was told to.
    private var afterTexts: (number: Int, begin: @MainActor () -> Void)?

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
        for place in page.rows.indices {
            if let new = values[page.rows[place].address], new.count == page.rows[place].old.count { page.rows[place].now = new }
        }
        publish()
    }

    /// #3450: what a hotkey did not do, until the next act in the panel.
    func say(_ text: String) { words = text }

    // MARK: the panel

    /// #3458: a program that stands still gives a repeated search nothing: one that runs ends, and the tick is grey.
    private func standStill() {
        let still: ScanStill? = pause.isPaused ? .paused : pause.whileSearching && changing == .yes ? .whileSearching : nil
        guard still != panel.still else { return }
        panel.still = still
        if still != nil, panel.isRepeating { handle(.cancel) }
    }

    /// What the person does in the panel.
    func send(_ event: ScanEvent) {
        if state == .open, words != nil { words = nil }
        handle(event)
    }

    private func handle(_ event: ScanEvent) {
        var next = panel
        switch event {
        case .finished, .repeated: next.moment = now()
        default: break
        }
        let order = next.handle(event)
        if next != panel { panel = next }
        if let order { carryOut(order) }
        timeNewSearch()
        list()
        publish()
        pump()
    }

    private func carryOut(_ order: ScanOrder) {
        switch order {
        case .first(let number, let rule, let step, let area):
            search(number, isFirst: true, .first(MemorySearch(rule, step: step, area: area, fields: panel.fields, locale: panel.locale), set: set.number), rule)
        case .next(let number, let rule, let step, let area, let base, let repeats):
            var next = MemorySearch(rule, step: step, area: area, fields: panel.fields, locale: panel.locale)
            (next.base, next.repeats) = (base, repeats)
            search(number, isFirst: false, .next(next, set: set.number), rule)
        case .cancel(let number):
            if afterTexts?.number == number {
                afterTexts = nil
                handle(.finished(number, .stopped(.cancelled)))
            } else if pause.cancelWaiting() { handle(.finished(number, .stopped(.cancelled))) }      // it had not begun
            else if running?.number == number { tool?.cancel(set: set.number) }
        case .undo:
            edition += 1
            sought = soughtBefore
            let want = panel.found
            ask(.undo(set: set.number)) { session, answer in
                if case .success(.undone(let found)) = answer, found == want { return }
                if answer != .failure(.over) { session.disagree() }
            }
        case .forget:
            // The panel orders it only while no search runs, and calls are done in their order, so it cannot meet the hits of a
            // later search. Of a tool that was dropped nobody asks it: that one ends. After a no the tool still holds hits that
            // nobody sees, until the next first search is done.
            ask(.forget(set: set.number)) { session, answer in
                switch answer {
                case .success(.forgotten), .failure: break
                case .success: session.disagree()
                }
            }
        }
    }

    /// #3451: with the tick, once the program stands still.
    private func search(_ number: Int, isFirst: Bool, _ question: MemoryAsk, _ rule: ScanRule) {
        if isMapping || isFinding {
            words = (isMapping ? MemoryNo.mapRuns : .pathsRun).words
            return handle(.refused(number, .badRule))
        }
        // #3530: the tool takes no search before the look is over, and says so in its news.
        if isLookingForTexts {
            afterTexts = (number, { [weak self] in self?.search(number, isFirst: isFirst, question, rule) })
            onTexts(.gaveWay)
            return stopTexts(keeps: true)
        }
        pause.search(begin: { [weak self] in self?.begin(number, isFirst: isFirst, question, rule) }, refuse: { [weak self] no in
            self?.words = no.words
            self?.handle(.refused(number, .badRule))
        })
    }

    private func begin(_ number: Int, isFirst: Bool, _ question: MemoryAsk, _ rule: ScanRule) {
        running = Running(number: number, subject: rule.subject, isFirst: isFirst, sought: ScanSought(rule))
        ask(question) { session, answer in
            guard session.running?.number == number else { return }
            switch answer {
            case .success(.started):
                session.running?.hasStarted = true
                session.set.isThere = true
            case .success: session.disagree()
            case .failure(.over): break   // the news of it come next
            case .failure(let no):
                session.running = nil
                if !session.set.isThere { session.set.number += 1 }   // the number was sent and made no set: it is used
                session.words = no.words
                if case .scan(let why) = no { session.handle(.refused(number, why)) } else { session.handle(.refused(number, .badRule)) }
            }
        }
    }

    // MARK: the map of pointers

    private var isMapping: Bool { if case .running = pointersMap { true } else { false } }

    /// #3467: has the tool make the map; the one before it goes. Not while a search runs, and one at a time: then a map that is there stays.
    func makeMap(_ wish: MemoryMapWish = MemoryMapWish()) {
        guard state == .open, !isMapping else { return }
        if case .searching = panel.phase { return refuseMap(Self.searchRuns, pointersMap) }
        if isFinding { return refuseMap(MemoryNo.pathsRun.words ?? Self.noMap, pointersMap) }
        if isLookingForTexts { return refuseMap(MemoryNo.textsRun.words ?? Self.noMap, pointersMap) }
        let before = pointersMap
        pointersMap = .running(nil)
        ask(.makeMap(wish)) { session, answer in
            switch answer {
            case .success(.started), .failure(.over): break
            case .success: session.disagree()
            case .failure(.scan(.alreadyScanning)): session.refuseMap(Self.searchRuns, before)
            case .failure(let no): session.refuseMap(no.words ?? Self.noMap, before)
            }
        }
    }

    /// The tool has done nothing.
    private func refuseMap(_ text: String, _ before: PointersMap) {
        if case .there = before { (pointersMap, words) = (before, text) } else { pointersMap = .failed(text) }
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
    func findPaths(to target: UInt64, _ settings: PointerSearchSettings = PointerSearchSettings()) {
        guard state == .open, !isFinding else { return }
        let before = pointerPaths, wish = MemoryPathsWish(target: target, settings: settings)
        if isMapping { return refusePaths(MemoryNo.mapRuns.words, before) }
        if isLookingForTexts { return refusePaths(MemoryNo.textsRun.words, before) }
        if case .searching = panel.phase { return refusePaths(Self.searchRuns, before) }
        guard case .there = pointersMap else { return refusePaths(MemoryNo.noMap.words, before) }
        if let fault = settings.faults.first { return refusePaths(PointerSearchWords.fault(fault), before) }
        // Now, not with the answer: a short search may be done before that comes.
        pathsTurn += 1
        pointerPaths = .running(nil)
        ask(.findPaths(wish)) { session, answer in
            switch answer {
            case .success(.started), .failure(.over): break
            case .success: session.disagree()
            case .failure(.scan(.alreadyScanning)): session.refusePaths(Self.searchRuns, before)
            case .failure(let no): session.refusePaths(no.words, before)
            }
        }
    }

    private func refusePaths(_ text: String?, _ before: PointerPaths) {
        let text = text ?? Self.noPaths
        if case .there = before { (pointerPaths, words) = (before, text) } else { pointerPaths = .failed(text) }
    }

    /// At a limit: go on with twice as much, or what there is is enough. The end comes as news.
    func answerPaths(goOn: Bool) {
        guard case .asks(let question) = pointerPaths else { return }
        pointerPaths = .running(nil)
        ask(.answerPaths(number: question.number, goOn: goOn)) { session, answer in
            switch answer {
            // Without such a question the search has ended or was cancelled, and says so itself.
            case .success(.heard), .failure(.noLimit), .failure(.over): break
            case .success: session.disagree()
            case .failure(let no):
                // The tool did not hear it and still waits.
                guard case .running(nil) = session.pointerPaths else { return }
                (session.pointerPaths, session.words) = (.asks(question), no.words)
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
        if case .searching = panel.phase {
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
    private func disagree() { end(MemoryOver(.broken, "Prosper lost track of this search, so the program was closed. Open it again to go on.")) }

    private func hear(_ news: MemoryNews, _ from: Int) {
        if case .over = news { leaving[from] = nil }
        guard from == turn else { return }
        switch news {
        case .opened:
            guard state == .opening else { return }
            state = .open
            words = nil
            handle(.program(.opened))
        case .progress(let done, let all, _):
            guard let running, running.hasStarted else { return }
            handle(.progress(running.number, .at(done, of: all)))
        case .done(let found, _):
            guard let running, running.hasStarted else { return }
            self.running = nil
            if !running.hasRun { land(running) }
            edition += 1
            handle(.finished(running.number, .done(found: found)))
        case .repeated(let found, _):
            guard let running, running.hasStarted else { return }
            if !running.hasRun { land(running) }
            self.running?.hasRun = true
            edition += 1
            handle(.repeated(running.number, found: found))
        case .forgot(let numbers, _): handle(.forgot(numbers))
        case .stopped(let why, let own, _):
            guard let running, running.hasStarted else { return }
            self.running = nil
            words = own
            handle(.finished(running.number, .stopped(why)))
        case .mayChange(let how): hear(how)
        case .letGo(let id, let why):
            changes.letGo([id], at: now())
            onLetGo(id, why)
        case .mapProgress(let now): if isMapping { pointersMap = .running(now) }
        case .mapMade(let made): if isMapping { pointersMap = .there(made) }
        case .mapStopped(let why): if isMapping { pointersMap = why.map(PointersMap.failed) ?? .none }
        case .pathsProgress(let now): if case .running = pointerPaths { pointerPaths = .running(now) }
        case .pathsAsk(let question): if isFinding { pointerPaths = .asks(question) }
        case .pathsFound(let found): if isFinding { pointerPaths = .there(found) }
        case .pathsStopped(let why): if isFinding { pointerPaths = .failed(why) }
        case .textsProgress, .textsFound, .textsStopped: hearTexts(news)
        case .over(let over):
            tool = nil   // it has ended by itself
            end(over)
        }
    }

    /// Other hits than before.
    private func land(_ running: Running) {
        subject = running.subject
        soughtBefore = sought
        // Changed and Not changed say nothing new of them.
        if let new = running.sought { sought = new } else if running.isFirst { sought = nil }
    }

    private func timeNewSearch() {
        guard newSearch?.number != panel.newSearch else { return }
        newSearch = panel.newSearch.map { number in
            (number, clock.once(Self.takeBack) { [weak self] in self?.handle(.newSearchIsFinal(number)) })
        }
    }

    // MARK: the hits

    /// The rows that are on screen now, by their places in the list; nil: none, or the window is hidden.
    func show(_ rows: Range<Int>?) {
        let new = rows ?? 0..<0
        guard new != seen else { return }
        seen = new
        publish()
        pump()
    }

    /// Those of the rows on screen that exist, as many as one page has.
    private var onScreen: Range<Int> {
        let there = seen.clamped(to: 0..<count)
        return there.lowerBound..<there.lowerBound + min(there.count, MemorySearch.most)
    }

    /// Whether these are still the hits that were listed. Those of a program that ended stay.
    private func list() {
        guard !isOld else { return }
        let new = panel.found.map { Listed(edition: edition, count: max(0, $0), base: panel.baseNumber) }
        guard new != listed else { return }
        listed = new
        listTurn += 1
        page = Page()
        if !hits.isEmpty { hits = [] }
        if count != new?.count ?? 0 { count = new?.count ?? 0 }
    }

    private func publish() {
        let rows = onScreen.clamped(to: page.held)
        let isHex = panel.fields.isHex
        // Until other rows are read, those from before stay. Each says by itself which it is.
        if rows.isEmpty, !onScreen.isEmpty, !page.isWhole { return }
        let new = rows.map { ProcessLabHit($0, page.rows[$0 - page.wanted.lowerBound], subject, sought: shownSought, hex: isHex, locale: panel.locale) }
        if new != hits { hits = new }
    }

    /// Asks the next question, if there is one: first for rows, then for their values. One at a time.
    private func pump() {
        let isLive = state == .open && !onScreen.isEmpty
        if !isLive { (ticker, isDue) = (nil, false) } else if ticker == nil {
            ticker = clock.every(Self.beat) { [weak self] in
                self?.isDue = true
                self?.pump()
            }
        }
        guard isLive, !isAsking else { return }
        // During a search the tool may already hold the next hits, before it says so. Between two runs of a repeated one (#3458)
        // that is so for a moment, and the news of it lists them anew.
        if running == nil || running?.hasRun == true, askRows() { return }
        if isDue {
            isDue = false
            askValues()
        }
    }

    private func askRows() -> Bool {
        let look = onScreen
        var wanted = page.wanted, from = page.held.upperBound
        if look.lowerBound < wanted.lowerBound || look.upperBound > wanted.upperBound {
            let start = max(0, look.lowerBound + look.count / 2 - MemorySearch.most / 2)
            wanted = start..<start + min(count - start, MemorySearch.most)
            from = start
        } else if page.isWhole || from >= look.upperBound {
            return false
        }
        isAsking = true
        let list = listTurn
        ask(.rows(from: from, count: wanted.upperBound - from, base: panel.baseNumber, set: set.number)) { session, answer in
            session.isAsking = false
            guard session.listTurn == list else { return session.pump() }
            if from == wanted.lowerBound { session.page = Page(wanted: wanted) }
            switch answer {
            case .success(.rows(let rows)):
                session.page.rows += rows
                session.page.isWhole = rows.isEmpty
            case .success: session.page.isWhole = true
            case .failure(let no):
                // Not asked again until other rows are looked at.
                session.page.isWhole = true
                if no != .over { session.words = no.words }
            }
            session.publish()
            session.pump()
        }
        return true
    }

    // MARK: for the kept list and the clipboard

    /// Why no hits can be taken now; nil: they can.
    var whyNotTake: String? { count == 0 ? "There are no results." : running != nil ? "Wait until the search ends, or cancel it." : nil }

    /// The hits at these places with their values of now, in their order. Fewer when the tool has no more, and only those held
    /// when the program has ended. nil: the hits are others by now.
    func take(_ places: IndexSet) async -> [ProcessLabHit]? {
        guard whyNotTake == nil else { return nil }
        let list = listTurn, subject = subject, sought = shownSought, base = panel.baseNumber, isHex = panel.fields.isHex
        func hit(_ place: Int, _ row: MemoryRow) -> ProcessLabHit { ProcessLabHit(place, row, subject, sought: sought, hex: isHex, locale: panel.locale) }
        guard state == .open else { return places.intersection(IndexSet(integersIn: page.held)).map { hit($0, page.rows[$0 - page.wanted.lowerBound]) } }
        var taken: [ProcessLabHit] = [], next = places.first
        while let from = next, from < count {
            let last = places.integerLessThanOrEqualTo(from + min(count - from, MemorySearch.most) - 1) ?? from
            guard case .success(.rows(let rows))? = await reply(.rows(from: from, count: last - from + 1, base: base, set: set.number)), !rows.isEmpty else { break }
            guard list == listTurn, running == nil else { return nil }   // #3483: a search that began meanwhile finds others
            for (index, row) in rows.prefix(last - from + 1).enumerated() where places.contains(from + index) { taken.append(hit(from + index, row)) }
            next = places.integerGreaterThan(from + rows.count - 1)
        }
        return list == listTurn && running == nil ? taken : nil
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
    private func reply(_ question: MemoryAsk) async -> Result<MemoryAnswer, MemoryNo>? {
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

    private func askValues() {
        let first = page.wanted.lowerBound
        var places: [Int] = [], spots: [MemorySpot] = [], room = MemorySearch.mostBytes
        for place in onScreen.clamped(to: page.held) {
            let row = page.rows[place - first]
            guard !row.old.isEmpty else { continue }
            room -= row.old.count
            guard room >= 0 else { break }
            places.append(place - first)
            spots.append(MemorySpot(address: row.address, count: row.old.count))
        }
        guard !spots.isEmpty else { return }
        isAsking = true
        let list = listTurn
        ask(.values(spots)) { session, answer in
            session.isAsking = false
            guard session.listTurn == list else { return session.pump() }
            // Nothing else changes the page while this is asked. A no leaves the values as they are until the next beat.
            if case .success(.values(let values)) = answer, values.count == places.count {
                for (place, value) in zip(places, values) { session.page.rows[place].now = value }
                session.publish()
            }
            session.pump()
        }
    }
}

// #3410: a hit shows values of another program.
extension ProcessLabHit: SizesOnly { var sizes: String { "\(old.count) characters, now \(now.count)" } }
