import AppKit
import Combine
import ProcessMemoryCore
import ProsperCore

/// #3497: one way of the list, as the tool last gave it. Its texts are made for the rows in sight only.
struct ProcessLabPath: Equatable, Sendable {
    let library: MemoryPathsLibrary, distance: UInt64, offsets: [Int64], now: MemoryPath.Now

    init?(_ row: MemoryPath, _ libraries: [MemoryPathsLibrary]) {
        guard libraries.indices.contains(row.library) else { return nil }
        (library, distance, offsets, now) = (libraries[row.library], row.distance, row.offsets, row.now)
    }

    /// Where the first pointer lies. nil: the distance is none.
    var place: KeptPlace? { PlaceDistance(exactly: Int128(distance)).map { .library(library.isProgram ? .program : .named(library.name), $0) } }

    /// A row of the kept list that follows the way.
    func kept(_ type: ValueType) -> KeptContent? {
        guard let place, let path = KeptPath(offsets.map { PlaceDistance($0) }) else { return nil }
        return KeptContent(data: KeptData(place: place, kind: .number(type), show: .usual, path: path))
    }
}
// Places and values of another program.
extension ProcessLabPath: SizesOnly { var sizes: String { "\(offsets.count) steps" } }

/// #3497: the ways to an address: makes the map of pointers when there is none, searches it, and shows what was found. The map and the
/// ways lie in the tool; here are the rows in sight and those near them. Addresses go to the window and the clipboard only.
@MainActor
final class ProcessLabPaths: ObservableObject {
    enum Stand: Equatable { case none, opening, open, over }
    enum Column: Hashable { case start, step(Int), leads, value }
    enum Work: Equatable {
        case none
        case map(MemoryMapProgress?), search(MemoryPathsProgress?)
        case asks(MemoryPathsAsk)
    }

    static let nowhere = "Leads nowhere now", unreadable = "Cannot be read"
    static let foot = "Libraries are taken as they lay when the search ended."
    static let stillRuns = "A search still runs, so its address stays. Cancel it to search for another one."
    /// Rows that stay when they are out of sight, on either side; rows one copy takes, and rows the table has at most.
    static let near = 500, mostCopied = 10_000, mostRows = 10_000_000

    let locale: Locale, goTo: ProcessLabGoTo
    /// #3617: they stay when the program goes.
    let starts: ProcessLabStarts
    @Published private(set) var stand = Stand.none
    /// Cleaned.
    @Published private(set) var program = ""
    @Published var form = ProcessLabPathsForm() { didSet { if form != oldValue { formChanged(oldValue) } } }
    @Published private(set) var work = Work.none
    @Published private(set) var made: (map: MemoryMapMade, at: Date?)?
    /// What was found; nil: there is no list.
    @Published private(set) var found: MemoryPathsFound?
    /// #3628: the search that found them was stopped and can go on: how much of it is done, in thousandths.
    @Published private(set) var restAt: UInt16?
    /// Steps of the search the list is of.
    @Published private(set) var depth = PointerSearchSettings().depth
    /// Goes up with each other list and each other type: what was asked before does not count.
    @Published private(set) var listTurn = 0
    @Published private(set) var note: String?
    /// Why there is nothing, from the session.
    @Published private(set) var trouble: String?
    @Published var chosen = IndexSet()

    /// Puts rows into the kept list and says how many it took.
    var keep: ([KeptContent]) -> Int = { _ in 0 }
    /// Rows the kept list still takes, and the most it can have.
    var room: () -> (left: Int, most: Int) = { (0, 0) }
    var onRows: ((IndexSet) -> Void)?, focusRows: (() -> Void)?

    private let session: ProcessLabSession, own: ProcessLabOwnNames, clock: ProcessLabClock, memory: ProcessLabPathsMemory
    private var watches: Set<AnyCancellable> = []
    /// What was used last for this program.
    private var used = ProcessLabPathsForm()
    /// To search for as soon as the map is there.
    private var pending: (target: UInt64, settings: PointerSearchSettings)?
    /// #3617: who waits for the new map; told once whether there is one.
    private var afterMap: (@MainActor (Bool) -> Void)?
    /// Steps of the search that runs, and whether the map that is there has the data of macOS' libraries.
    private var running = 0, hasApple = false, wantsApple = false
    /// The end of my search has not been told yet.
    private var isFinding = false
    /// Goes up with each press and each program: an address that is worked out for one before does not count.
    private var pressTurn = 0
    private var rows: [Int: ProcessLabPath] = [:], sight = 0..<0, round = 0..<0, isAsking = false, ticker: AnyObject?, filesTurn: UInt64?
    private var keeping: Task<Void, Never>?, copying: Task<Void, Never>?

    init(session: ProcessLabSession, own: ProcessLabOwnNames, clock: ProcessLabClock = .live, memory: ProcessLabPathsMemory = ProcessLabPathsMemory()) {
        (self.session, self.own, self.clock, self.memory) = (session, own, clock, memory)
        (locale, goTo, starts) = (session.locale, ProcessLabGoTo(own, stays: true), ProcessLabStarts(session))
        own.goToOfPaths = goTo
        starts.attach(self)
        goTo.$text.removeDuplicates().sink { [weak self] in self?.asks($0) }.store(in: &watches)
        // All are told a moment before they stand there.
        for one in [session.$pointersMap.map { _ in () }.eraseToAnyPublisher(), session.$pointerPaths.map { _ in () }.eraseToAnyPublisher(), session.$state.map { _ in () }.eraseToAnyPublisher()] {
            one.sink { [weak self] in DispatchQueue.main.async { [weak self] in self?.follow() } }.store(in: &watches)
        }
    }

    // MARK: the program

    private var openProgram: ProcessLabChoice?

    private func follow() {
        guard session.state == .open else { return leave() }
        if stand != .open || openProgram != session.program { begin() }
        followMap()
        followPaths()
        keepTime()
    }

    private func begin() {
        forget()
        (openProgram, stand, trouble, note) = (session.program, .open, nil, nil)
        let name = ProcessLabForeignText.line(ProcessText.shown(session.program?.name ?? ""))
        program = name.isEmpty ? "Without a name" : name
        used = session.program.flatMap(memory.form) ?? ProcessLabPathsForm()
        form = used
        starts.programBegan()
    }

    /// Nothing of a program stays when it is gone, but why it is.
    private func leave() {
        let new: Stand = switch session.state { case .opening: .opening; case .over: .over; case .none, .open: .none }
        if stand == .open || openProgram != nil { forget() }
        if new != .over { program = "" }
        trouble = session.words
        if stand != new { stand = new }
    }

    private func forget() {
        pressTurn += 1
        keeping?.cancel()
        copying?.cancel()
        (pending, afterMap, openProgram, made, hasApple, isFinding, note, keeping, copying) = (nil, nil, nil, nil, false, false, nil, nil, nil)
        starts.programGone()
        if work != .none { work = .none }
        if restAt != nil { restAt = nil }
        dropList()
        goTo.leave()
        form = form.kept
        keepTime()
    }

    private func dropList() {
        found = nil
        relist()
        if !chosen.isEmpty { chosen = [] }
    }
    private func relist() {
        listTurn += 1
        (rows, sight, round, isAsking) = ([:], 0..<0, 0..<0, false)
    }

    /// With the window of Process Lab.
    func close() {
        isVisible = false
        watches = []
        starts.close()
        forget()
        stand = .none
    }

    /// Something of the window can be seen. Hidden, no row is read and no timer runs; a search that was begun goes on in the tool.
    var isVisible = false { didSet { if isVisible != oldValue {
        asks(goTo.text)
        keepTime()
        if isVisible { again() }
        starts.look()
    } } }
    private func asks(_ text: String) { own.set(.paths, isVisible: isVisible && !text.allSatisfy(\.isWhitespace)) }

    // MARK: the search

    var isBusy: Bool { work != .none }
    var read: ProcessLabPathsForm.Read { form.read(locale) }
    /// Why Search is grey; nil: it is not.
    var whyNotSearch: String? {
        if stand != .open { return "Open a program first" }
        if isBusy || starts.isBusy { return "A search runs already" }
        if goTo.text.allSatisfy(\.isWhitespace) { return "Type the address first" }
        if goTo.isWrong { return goTo.said }
        return read.wrong.isEmpty ? nil : "Something in the options is wrong"
    }

    /// From the menus of the other windows. A search that runs is not replaced.
    func show(_ address: UInt64) {
        // #3625: a new window hears of the program a moment later, and would empty the field then.
        if session.state == .open, stand != .open || openProgram != session.program { follow() }
        guard !isBusy else { return note = Self.stillRuns }
        note = nil
        goTo.type("0x" + PlaceText.hex(address))
    }

    /// The one press: the address is worked out anew, the map is made when there is none, and then it is searched.
    func search() {
        guard whyNotSearch == nil else { return }
        pressTurn += 1
        let mine = pressTurn
        goTo.onGo = { [weak self] address in if let self, pressTurn == mine { start(address) } }
        Task { [goTo] in await goTo.enter() }
    }

    private func start(_ address: UInt64) {
        let read = read
        guard stand == .open, !isBusy, read.wrong.isEmpty else { return }
        remember(form)
        (note, trouble) = (nil, nil)
        let isMade = if case .there = session.pointersMap { true } else { false }
        guard isMade, hasApple || !read.settings.startsInAppleLibraries else {
            pending = (address, read.settings)
            return makeMap()
        }
        find(address, read.settings)
    }

    /// Without a search: the list stays until the next one.
    func newMap() {
        guard stand == .open, !isBusy, !starts.isBusy else { return }
        (pending, note, trouble) = (nil, nil, nil)
        makeMap()
    }

    /// #3617: where the field leads now; nil: nowhere, and the field says why. Not told when another press or program came meanwhile.
    func workOut(_ then: @escaping @MainActor (UInt64?) -> Void) {
        pressTurn += 1
        let mine = pressTurn
        var found: UInt64?
        goTo.onGo = { found = $0 }
        Task { [weak self, goTo] in
            await goTo.enter()
            if let self, pressTurn == mine { then(found) }
        }
    }
    /// #3617: a new map, with the data of macOS' libraries or without.
    func makeMap(inApple: Bool, then: @escaping @MainActor (Bool) -> Void) {
        guard stand == .open, !isBusy else { return then(false) }
        (pending, note, trouble, afterMap) = (nil, nil, nil, then)
        makeMap(inApple)
    }
    /// #3617: whether the tool has a map that can be searched.
    func hasMap(inApple: Bool) -> Bool { if case .there = session.pointersMap { hasApple || !inApple } else { false } }
    private func mapEnded(_ isThere: Bool) {
        let then = afterMap
        afterMap = nil
        then?(isThere)
    }

    private func makeMap(_ inApple: Bool? = nil) {
        wantsApple = inApple ?? form.inApple
        session.makeMap(MemoryMapWish(systemLibraries: wantsApple))
        followMap()
    }

    /// #3617: `starts`: the numbers of those the tool took.
    func find(_ address: UInt64, _ settings: PointerSearchSettings, starts: [Int] = []) {
        (running, isFinding) = (settings.depth, true)
        dropList()
        session.findPaths(to: address, settings, starts: starts)
        followPaths()
    }

    /// #3628: the search that was stopped goes on: to the address it was begun for and with its options, whatever stands in the window now.
    var canGoOn: Bool { stand == .open && restAt != nil && !isBusy && !starts.isBusy && starts.canGoOn }
    var goOnHint: String { "Searches on from where it stopped, for the same address and with the same options. About \(percent(Double(restAt ?? 0) / 1000)) is done." }
    func goOn() {
        guard canGoOn else { return }
        pressTurn += 1
        (note, trouble) = (nil, nil)
        if starts.restRuns.isEmpty { findMore() } else { starts.goOn() }
    }
    func findMore(starts: [Int] = []) {
        (running, isFinding) = (depth, true)
        dropList()
        session.goOnPaths(starts: starts)
        followPaths()
    }

    private func followMap() {
        switch session.pointersMap {
        case .running(let now):
            made = nil
            if work != .map(now) { work = .map(now) }
            return
        case .there(let map):
            let wasRefused = session.pointersNo != nil
            if made == nil, !wasRefused { hasApple = wantsApple }
            if made?.map != map || made?.at != session.mapMadeAt { made = (map, session.mapMadeAt) }
            if case .map = work { work = .none }
            mapEnded(!wasRefused)
            guard let next = pending else { break }
            pending = nil
            // The old map stands there again: the refusal is what the press came to.
            if !wasRefused { return find(next.target, next.settings) }
        case .failed(let why):
            (made, pending) = (nil, nil)
            defer { mapEnded(false) }
            if case .map = work { work = .none }
            trouble = why
        case .none:
            (made, pending) = (nil, nil)
            defer { mapEnded(false) }
            if case .map = work { work = .none }
        }
        if let no = session.pointersNo { note = no }
    }

    private func followPaths() {
        let no = session.pointersNo     // now: the starts may put the list away that stands again after a refusal, and the words with it
        let isMapping = if case .map = work { true } else { false }
        func set(_ new: Work) { if work != new, new != .none || !isMapping { work = new } }
        let rest: UInt16? = if case .there(let found) = session.pointerPaths { found.restAt } else { nil }
        if restAt != rest { restAt = rest }
        switch session.pointerPaths {
        case .none: set(.none)
        case .running(let now): set(.search(now))
        case .asks(let question): set(.asks(question))
        case .failed(let why):
            set(.none)
            let wasFinding = isFinding
            if isFinding { trouble = why }
            isFinding = false
            if wasFinding { starts.searchEnded(session.pathsWereRefused ? .refused : .failed) }
        case .there(let new):
            set(.none)
            let wasFinding = isFinding, wasRefused = session.pointersNo != nil
            isFinding = false
            guard found == nil else { break }
            if session.pointersNo == nil { depth = running }
            relist()
            found = new
            if wasFinding { starts.searchEnded(wasRefused ? .refused : .found(new)) }
        }
        if let no { note = no }
    }

    /// #3617: the tool has another list: one of an earlier start, or what a check left of it.
    func showOther(_ new: MemoryPathsFound, depth: Int) {
        running = depth
        dropList()
        followPaths()
    }
    func dropShown() { dropList() }

    func cancel() { if starts.isBusy { starts.cancel() } else { cancelWork() } }
    func cancelWork() {
        switch work {
        case .none: break
        case .map:
            pending = nil
            session.cancelMap()
        case .search, .asks: session.cancelPaths()
        }
    }
    func answer(goOn: Bool) {
        guard case .asks = work else { return }
        note = nil
        session.answerPaths(goOn: goOn)
        followPaths()
    }

    // MARK: what is remembered

    private func formChanged(_ old: ProcessLabPathsForm) {
        if form.type != old.type { relist() }
        guard form.showsMore != old.showsMore, stand == .open, used.showsMore != form.showsMore else { return }
        used.showsMore = form.showsMore
        remember(used)
    }
    private func remember(_ new: ProcessLabPathsForm) {
        used = new.kept
        if let openProgram { memory.keep(used, openProgram) }
    }

    // MARK: the rows

    var count: Int { found.map { Int(clamping: $0.count) } ?? 0 }
    var shownRows: Int { min(count, Self.mostRows) }
    func row(_ place: Int) -> ProcessLabPath? { rows[place] }
    private var bytes: Int { form.valueType.size }

    /// The rows that can be seen now.
    func look(at new: Range<Int>) {
        let new = new.clamped(to: 0..<shownRows)
        guard new != sight else { return }
        sight = new
        if rows.count > 2 * Self.near + new.count { rows = rows.filter { $0.key >= new.lowerBound - Self.near && $0.key < new.upperBound + Self.near } }
        round = new.first { rows[$0] == nil }.map { $0..<new.upperBound } ?? 0..<0
        keepTime()
        pump()
    }

    private var isLive: Bool { isVisible && stand == .open && found != nil && !sight.isEmpty }

    private func keepTime() {
        guard isLive else { return ticker = nil }
        if ticker == nil { ticker = clock.every(ProcessLabSession.beat) { [weak self] in self?.again() } }
    }
    /// The rows in sight anew.
    private func again() {
        guard isLive, !isAsking else { return }
        round = sight
        pump()
    }

    /// One question at a time.
    private func pump() {
        let part = round.clamped(to: sight)
        guard isLive, !isAsking, !part.isEmpty else { return }
        isAsking = true
        let mine = listTurn, size = bytes
        Task { [weak self, session] in
            let answer = await session.paths(from: part.lowerBound, count: min(part.count, MemoryPathsPage.most), bytes: size)
            self?.come(answer, from: part.lowerBound, mine)
        }
    }
    private func come(_ answer: Result<MemoryPathsPage, MemoryNo>?, from: Int, _ mine: Int) {
        guard mine == listTurn else { return }
        isAsking = false
        guard case .success(let page)? = answer else {
            round = 0..<0
            if case .failure(let no)? = answer, no != .busy { note = no.words ?? MemoryNo.unreadable.words }
            return
        }
        var new = IndexSet()
        for (index, one) in page.rows.enumerated() {
            guard let path = ProcessLabPath(one, page.libraries), rows[from + index] != path else { continue }
            rows[from + index] = path
            new.insert(from + index)
        }
        // With the files of the program come the segments.
        if own.knownModules?.number != filesTurn {
            filesTurn = own.knownModules?.number
            new.insert(integersIn: sight)
        }
        // Other rows may have come into sight meanwhile: then `round` is theirs. No rows are the end of the list.
        if round.lowerBound == from { round = page.rows.isEmpty ? 0..<0 : min(from + page.rows.count, round.upperBound)..<round.upperBound }
        if !new.isEmpty { onRows?(new) }
        pump()
    }

    // MARK: words

    var status: String { stand == .open ? note ?? "" : stand == .over ? trouble ?? "The program has ended." : "" }
    /// In place of rows.
    var instead: String? {
        switch stand {
        case .none: return trouble ?? ProcessLabView.none
        case .opening: return trouble ?? "Prosper is opening the program."
        case .over: return trouble ?? "The program has ended."
        case .open: break
        }
        if isBusy { return nil }
        if let found { return found.count > 0 ? nil : found.mayHaveMore ? "The search ended before it found a way." : "No way leads to this address with these options." }
        return trouble ?? "Type an address and press Search. Prosper looks for ways over pointers that lead there, also after the program starts again."
    }

    private func number(_ count: UInt64) -> String { Int(clamping: count).formatted(.number.locale(locale)) }

    var progress: String {
        switch work {
        case .none: return ""
        case .map(nil): return "Making the map of pointers\u{2026}"
        case .map(let now?):
            let pointers = "\(number(now.pointers)) pointers"
            return now.done == now.all && now.all > 0 ? "Putting the map together: \(pointers)" : "Making the map of pointers: \(percent(share)), \(pointers)"
        case .search(nil): return "Searching for ways\u{2026}"
        case .search(let now?): return "Searching for ways: about \(percent(share)), \(number(now.paths)) found"
        case .asks(let question): return question.words(locale: locale)
        }
    }
    var share: Double {
        switch work {
        case .map(let now?) where now.all > 0: min(1, Double(now.done) / Double(now.all))
        case .search(let now?): Double(now.share) / 1000
        default: 0
        }
    }
    private func percent(_ share: Double) -> String { "\(Int(share * 100))%" }

    var mapWords: String {
        guard let made else { return "There is no map of pointers yet. Search makes one first." }
        let at = made.at.map { " at \($0.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)))" } ?? ""
        return "Map made\(at), \(number(made.map.pointers)) pointers." + (made.map.hasGaps ? " A part of the memory could not be read, so ways can be missing." : "")
            + (made.map.hasLoaded ? " The program loaded a file meanwhile." : "")
    }

    var countWords: String {
        guard let found else { return "Ways" }
        let all = (found.count == 1 ? "1 way" : "\(number(found.count)) ways") + (starts.heldWords.map { ", \($0)" } ?? "")
        let end = switch found.end {
        case .done: ""
        case .cancelled: ", cancelled: there may be more"
        case .paths, .size, .freeSpace: ", stopped at a limit: there may be more"
        }
        return all + end + (count > Self.mostRows ? ". The first \(number(UInt64(Self.mostRows))) are listed" : "")
    }

    var columns: [Column] { [.start] + (1...max(1, min(depth, PointerSearchSettings.depths.upperBound))).map { .step($0) } + [.leads, .value] }

    func text(_ path: ProcessLabPath, _ column: Column) -> String {
        switch column {
        case .start: return (path.place.map(PlaceText.short) ?? "") + (segment(path).map { " (\($0))" } ?? "")
        case .step(let step): return path.offsets.indices.contains(step - 1) ? Self.signed(path.offsets[step - 1]) : ""
        case .leads: if case .at(let address, _) = path.now { return "0x" + PlaceText.hex(address) } else { return Self.nowhere }
        case .value:
            guard case .at(_, let bytes) = path.now else { return "" }
            return bytes.flatMap { KeptValue.text($0, kind: .number(form.valueType), show: .usual, locale: locale) } ?? Self.unreadable
        }
    }
    /// The whole of what was cut, and why a way leads nowhere.
    func tip(_ path: ProcessLabPath, _ column: Column) -> String {
        switch column {
        case .start: return (path.place.map { Self.whole($0) } ?? "") + (segment(path).map { "\nSegment \($0)" } ?? "")
        case .leads:
            guard case .broken(let step) = path.now else { break }
            return step == 0 ? "Nobody can say where this way starts now" : "The pointer of step \(step) cannot be read, or it leads past the last address"
        default: break
        }
        return text(path, column)
    }
    func spoken(_ path: ProcessLabPath) -> String {
        columns.map { column in
            let text = text(path, column)
            if case .step(let step) = column, !text.isEmpty { return "step \(step) \(text)" }
            return text
        }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
    /// With room for the longest path the tool gives: the distance stands behind it.
    private static func whole(_ place: KeptPlace) -> String { ProcessLabForeignText.line(PlaceText.whole(place), max: 2 * MemoryPathsPage.longestName) }
    static func signed(_ offset: Int64) -> String { (offset < 0 ? "-" : "+") + PlaceText.hex(offset.magnitude) }

    /// Known only once the files of the program were read, for a name or in the window of the files. Two files of one name: not said.
    private func segment(_ path: ProcessLabPath) -> String? {
        guard let modules = own.knownModules else { return nil }
        let fitting = modules.all.filter { path.library.isProgram ? $0.isMain : !$0.isMain && $0.name == path.library.name }
        guard fitting.count == 1, let module = fitting.first else { return nil }
        let (address, over) = module.header.addingReportingOverflow(path.distance)
        guard !over, let segment = module.segments.first(where: { address >= $0.address && address - $0.address < $0.size }) else { return nil }
        return ProcessLabForeignText.line(segment.name)
    }

    // MARK: what one can do

    /// These rows with what stands there now, in their order. nil: the list is another one by now, or the tool said no.
    private func take(_ places: IndexSet, of mine: Int) async -> [ProcessLabPath]? {
        guard mine == listTurn, !Task.isCancelled else { return nil }
        let size = bytes, end = shownRows
        var taken: [ProcessLabPath] = [], next = places.first
        while let from = next, from < end {
            let last = places.integerLessThanOrEqualTo(from + min(end - from, MemoryPathsPage.most) - 1) ?? from
            guard case .success(let page)? = await session.paths(from: from, count: last - from + 1, bytes: size), mine == listTurn, !Task.isCancelled else { return nil }
            guard !page.rows.isEmpty else { break }
            for (index, row) in page.rows.enumerated() where places.contains(from + index) { if let path = ProcessLabPath(row, page.libraries) { taken.append(path) } }
            next = places.integerGreaterThan(from + page.rows.count - 1)
        }
        return taken
    }
    static let others = "The ways could not be read again. Try it once more."

    /// Rows that follow the way, with the chosen type, as many as the list still takes.
    @discardableResult
    func keep(_ places: IndexSet) -> Task<Void, Never>? {
        guard stand == .open, found != nil, !places.isEmpty else { return nil }
        let room = room(), type = form.valueType
        guard room.left > 0 else {
            note = "The kept list is full: \(number(UInt64(room.most))) rows is the most."
            return nil
        }
        let part = IndexSet(places.prefix(room.left)), list = listTurn
        note = nil
        let task = Task { [weak self, keeping] in
            // One after the other: none ends the one before it. All end with the program.
            await withTaskCancellationHandler { await keeping?.value } onCancel: { keeping?.cancel() }
            guard let self else { return }
            guard let paths = await take(part, of: list) else { return note = Task.isCancelled ? note : Self.others }
            let count = keep(paths.compactMap { $0.kept(type) })
            guard count > 0 else { return note = "The kept list did not take them." }
            note = count < places.count ? "Kept \(number(UInt64(count))) of \(number(UInt64(places.count)))." + (part.count < places.count ? " The kept list is full." : "") : "Kept \(number(UInt64(count)))."
        }
        keeping = task
        return task
    }

    /// It ends a Copy before it, never a Keep.
    @discardableResult
    func copy(_ places: IndexSet) -> Task<Void, Never>? {
        guard stand == .open, found != nil, !places.isEmpty else { return nil }
        let part = IndexSet(places.prefix(Self.mostCopied)), before = Pasteboard.general.changeCount, list = listTurn
        note = nil
        copying?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            guard let paths = await take(part, of: list) else { return note = Task.isCancelled ? note : Self.others }
            // Something else was copied meanwhile: that stays.
            guard Pasteboard.general.changeCount == before else { return }
            PlainListController.put(paths.map(line), isSecret: true)
            if paths.count < places.count { note = "Copied \(number(UInt64(paths.count))) of \(number(UInt64(places.count)))." }
        }
        copying = task
        return task
    }
    private func line(_ path: ProcessLabPath) -> String {
        let place = path.place.map(Self.whole) ?? ""
        return [([place] + path.offsets.map(Self.signed)).joined(separator: " \u{2192} "), text(path, .leads), text(path, .value)].joined(separator: "\t")
    }
}

/// The entry in the menus of the tables, before the one that names the address. `address` nil: not one row, or one without an address.
@MainActor
func processLabWaysItem(_ address: UInt64?, isOn: Bool = true, run: @escaping (UInt64) -> Void) -> NSMenuItem {
    let item = ProcessMenuItem(title: "Find Ways to This Address\u{2026}") { if let address { run(address) } }
    item.isEnabled = address != nil && isOn
    item.toolTip = item.isEnabled ? "Searches for pointers that lead to this address, also after the program starts again" : "Select one row with an address"
    return item
}
