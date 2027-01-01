import Combine
import Foundation
import ProcessMemoryCore
import ProsperClipboard

/// #3453: the window of structures: some addresses side by side, and what lies there by the fields of one structure.
/// It reads only while its window can be seen, one question at a time. Structures stay as long as the window of Process Lab is
/// open, addresses and values as long as the program: nothing is written anywhere.
@MainActor
final class ProcessLabStructures: ObservableObject {
    enum Stand: Equatable { case none, open, ended, closed }
    enum Mark { case none, within, between }
    struct Group: Equatable { let id: Int; var name: String }
    /// The row behind the fields.
    enum Tail: Equatable { case none, more, limit(all: Int) }
    struct Cell: Equatable {
        var text: String, kind = "", mark = Mark.none, isChanged = false, isDim = false, hint = ""
    }
    struct View { let root: StructureID?; let objects: [ProcessLabObject]; let opened: StructureOpened }

    static let showTitle = "Show Structure", addTitle = "Add to Structures"
    /// Bytes that are guessed at once.
    static let length = 256
    static let mostRows = 5_000
    static let front = 0.25, behind = 1.0
    /// Of the readings in front, so many bring one of all rows while only differences are shown.
    private static let wholeEvery = 4

    let session: ProcessLabSession, locale: Locale
    private let clock: ProcessLabClock
    @Published var list = StructureList()
    @Published var root: StructureID?
    @Published var objects: [ProcessLabObject] = []
    @Published var groups = [Group(id: 0, name: "Group 1")]
    var opened = StructureOpened()
    var past: [View] = []
    @Published private(set) var stand = Stand.none
    @Published private(set) var isWatching = false
    @Published private(set) var onlyDifferences = false
    @Published private(set) var isGuessing = false
    /// Why the last act did not happen, or what became of it.
    @Published var note: String?
    @Published var form: ProcessLabStructureForm? { didSet { if form != nil { belowForm = nil } } }
    /// #3540: what to look for below an object, while it is typed. There is one line to type in at a time.
    @Published var belowForm: ProcessLabBelowForm? { didSet { if belowForm != nil { form = nil } } }
    /// Of the undo: how many steps of the core one act of the person is.
    var undoSizes: [Int] = [], redoSizes: [Int] = []
    /// What such an act is called when it is more than one step; by the number of acts before it.
    var actNames: [Int: String] = [:]
    /// #3472: the search along pointers, and the row of its list that is chosen.
    @Published var ways = ProcessLabWays.none
    @Published var chosenWay: Int?
    var waysWork = ProcessLabWaysWork()

    /// #3567: what lies behind the pointers in view, and where the loaded files come from.
    var kinds = ProcessLabKinds()
    var kindFiles: @MainActor (ProcessLabStructures) async -> ProcessLabKinds.Files? = { await $0.loadedFiles() }

    /// The rows or the addresses differ.
    var onRows: () -> Void = {}
    /// Only values or marks differ.
    var onValues: () -> Void = {}
    /// This row of the table is to be seen.
    var onReveal: (Int) -> Void = { _ in }
    var libraries: () -> PlaceLibraries? = { nil }
    /// Into the kept list. false: it was not taken.
    var keep: ([KeptContent]) -> Bool = { _ in false }

    private var watches: Set<AnyCancellable> = []
    private var lastObject = 0
    private(set) var watch = StructureWatch()
    private(set) var cells: [StructureRowID: ProcessLabStructureCells] = [:]
    private(set) var leads: [ProcessLabStructureReads.Way: UInt64?] = [:]
    /// Pointers behind which nothing on screen can be read.
    private(set) var nowhere = Set<ProcessLabStructureReads.Way>()
    /// Rows of the page that differ; nil: all are shown.
    private(set) var filtered: [Int]?
    private var known: [Int: StructureRow] = [:]
    /// Rows of the structure with all that is open.
    private(set) var all = 0
    /// Goes up with the program and the window: an answer from before does not count.
    private(set) var turn = 0
    /// Goes up with the rows and the addresses.
    private(set) var edition = 0
    private var ticker: AnyObject?, isAsking = false, isDue = false, needsWhole = false, rounds = 0
    private var onScreen = 0..<0

    init(session: ProcessLabSession, locale: Locale? = nil, clock: ProcessLabClock = .live) {
        (self.session, self.locale, self.clock) = (session, locale ?? session.panel.locale, clock)
        session.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }.store(in: &watches)
    }

    // MARK: the program and the window

    /// Nothing is read while the window is covered.
    var isVisible = false {
        didSet {
            guard isVisible != oldValue else { return }
            arm()
            if isVisible { wakeWays() } else { kinds.wanted?.end() }
        }
    }
    /// The window that the person works in is read more often.
    var isFront = false { didSet { if isFront != oldValue { arm() } } }

    private func follow(_ state: ProcessLabSession.State) {
        guard stand != .closed else { return }
        switch state {
        case .open: stand = .open
        case .over:
            stand = stand == .none ? .none : .ended
            if let words = leaveWays(isClosed: false) { note = words }
        case .opening, .none:
            stand = .none
            let words = leaveWays(isClosed: true)
            forget()
            note = words
        }
        turn += 1
        (isAsking, isGuessing, kinds.isBusy) = (false, false, false)
        kinds.wanted?.end()
        arm()
        onValues()
    }

    /// Addresses and values mean nothing in another program. The structures stay.
    private func forget() {
        (objects, past, cells, leads, nowhere, form, note) = ([], [], [:], [:], [], nil, nil)
        (isWatching, onlyDifferences, filtered) = (false, false, nil)
        (belowForm, waysWork.below) = (nil, nil)
        kinds.wanted?.end()
        kinds = ProcessLabKinds()
        watch.forget()
        changed()
    }

    func close() {
        guard stand != .closed else { return }
        endWays()
        forget()
        stand = .closed
        turn += 1
        ticker = nil
        watches = []
        (list, root) = (StructureList(), nil)
    }

    // MARK: rows

    /// Of the table, with the last one that is no field.
    var rowCount: Int { fieldRows + (tail == .none ? 0 : 1) }
    var fieldRows: Int { filtered?.count ?? min(all, Self.mostRows) }
    var tail: Tail {
        guard root != nil, !objects.isEmpty else { return .none }
        return all > Self.mostRows ? .limit(all: all) : .more
    }
    var tailText: String {
        switch tail {
        case .none: ""
        case .more: isGuessing ? "Looking\u{2026}" : "More: the next \(Self.length) bytes"
        case .limit(let all): "Only the first \(number(Self.mostRows)) of \(number(all)) rows are here. Close a pointer to see others."
        }
    }
    func number(_ value: Int) -> String { value.formatted(.number.locale(locale)) }

    /// Of a row in the table its number in the page of the core.
    private func place(_ row: Int) -> Int? {
        guard row >= 0, row < fieldRows else { return nil }
        return filtered.map { $0[row] } ?? row
    }

    func row(_ row: Int) -> StructureRow? {
        guard let root, let place = place(row) else { return nil }
        if let row = known[place] { return row }
        let first = place / 100 * 100
        for (at, row) in list.page(of: root, open: opened, rows: first..<first + 100).rows.enumerated() { known[first + at] = row }
        return known[place]
    }

    /// After every change of the fields, of what is open, and of the addresses.
    func changed() {
        edition += 1
        known = [:]
        checkWays()
        if let now = root, list.name(of: now) == nil { (root, opened) = (list.shared.last, StructureOpened()) }
        all = root.map { list.page(of: $0, open: opened, rows: 0..<0).count } ?? 0
        if onlyDifferences, objects.count < 2 { (onlyDifferences, filtered) = (false, nil) }
        if let old = filtered { filtered = old.filter { $0 < min(all, Self.mostRows) } }
        if isWatching { askForAll() }
        if isWatching || onlyDifferences { needsWhole = true }
        onRows()
        isDue = true
        arm()
    }

    func newObject(_ address: UInt64, name: String = "", group: Int = 0) -> ProcessLabObject {
        lastObject += 1
        return ProcessLabObject(id: lastObject, address: address, name: name, group: group)
    }

    // MARK: reading

    /// These rows of the table are on screen.
    func show(_ rows: Range<Int>) {
        guard rows != onScreen else { return }
        onScreen = rows
        isDue = true
        arm()
    }

    private var isUp: Bool { isVisible && stand == .open && root != nil && !objects.isEmpty }
    /// With nothing on screen because nothing differed, all rows are still looked at.
    private var isLive: Bool { isUp && (!onScreen.clamped(to: 0..<fieldRows).isEmpty || onlyDifferences && all > 0) }

    private var beat = 0.0
    private func arm() {
        guard isLive else { return (ticker, beat) = (nil, 0) }
        let wanted = isFront ? Self.front : Self.behind
        if ticker == nil || beat != wanted {
            beat = wanted
            ticker = clock.every(wanted) { [weak self] in self?.tick() }
        }
        if isDue { read() }
    }
    private func tick() {
        rounds += 1
        if onlyDifferences, !isFront || rounds % Self.wholeEvery == 0 { needsWhole = true }
        read()
    }

    private func pages() -> [StructurePage] {
        guard let root else { return [] }
        if needsWhole { return [list.page(of: root, open: opened, rows: 0..<min(all, Self.mostRows))] }
        return pages(onScreen.clamped(to: 0..<fieldRows).compactMap(place), root)
    }
    private func pages(_ places: [Int], _ root: StructureID) -> [StructurePage] {
        IndexSet(places).rangeView.map { list.page(of: root, open: opened, rows: $0) }
    }

    private func read() {
        guard isLive, !isAsking else { return }
        let pages = pages(), isWhole = needsWhole, mine = turn, of = edition
        guard !pages.isEmpty else { return }
        (isAsking, isDue, needsWhole) = (true, false, false)
        let reads = ProcessLabStructureReads(pages: pages, objects: objects, leads: leads)
        Task { [weak self] in
            let done = await self?.run(reads, mine, isWatched: true)
            guard let self, mine == turn else { return }
            isAsking = false
            if isWhole, done == nil || of != edition { needsWhole = true }
            if let done, of == edition, isVisible { take(done, isWhole: isWhole) }
            // Something changed meanwhile, or other rows are on screen.
            if isDue { arm() }
        }
    }

    /// Nil: the program is gone, or `isWatched` and nobody can see the window any more.
    func run(_ reads: ProcessLabStructureReads, _ mine: Int, isWatched: Bool = false) async -> ProcessLabStructureReads? {
        var reads = reads
        while true {
            let spots = reads.question()
            if spots.isEmpty { return reads }
            guard mine == turn, !isWatched || isVisible, let values = await values(spots), mine == turn else { return nil }
            reads.take(values)
        }
    }

    /// The session cuts a long list by its number; here it is cut by its bytes too.
    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? {
        var all: [[UInt8]?] = [], from = 0
        while from < spots.count {
            var to = from, room = MemorySearch.mostBytes
            while to < spots.count, to - from < MemorySearch.most, to == from || spots[to].count <= room {
                room -= spots[to].count
                to += 1
            }
            guard let part = await session.values(Array(spots[from..<to])) else { return nil }
            all += part
            from = to
        }
        return all
    }

    private func take(_ reads: ProcessLabStructureReads, isWhole: Bool) {
        var new: [StructureRowID: ProcessLabStructureCells] = [:], parts: [StructureCells] = [], isShown = false
        for number in reads.pages.indices {
            let page = reads.pages[number], columns = reads.columns(of: number)
            guard let part = try? StructureCells(page: page, columns: columns), let compared = StructureCompared(part) else { continue }
            parts.append(part)
            for at in page.rows.indices {
                var one = ProcessLabStructureCells()
                for column in columns { if let bytes = page.bytes(of: at, in: column.pieces) { one.bytes[column.id] = bytes } }
                for group in compared.groups { one.answers[group] = compared.answer(row: at, group: group) }
                new[page.rows[at].id] = one
            }
            if isWhole, onlyDifferences {
                let rows = Self.different(page, compared) { row in columns.allSatisfy { page.bytes(of: row, in: $0.pieces) != nil } }
                if rows != filtered {
                    filtered = rows
                    onRows()
                }
                isShown = true
            }
        }
        watch.see(parts)
        if watch.shortage != nil { note = watch.shortage.map { StructureCompareWords.refusal($0, locale: locale) } }
        if reads.isTooMuch { note = "Some fields are not read: these rows are too long to read all of them at once." }
        (cells, leads) = (new, reads.leads)
        findNowhere(reads)
        onValues()
        if isShown { showWanted() }
        findKinds(onScreen.clamped(to: 0..<fieldRows), again: !isFront || rounds % Self.wholeEvery == 0)
    }

    /// A pointer leads nowhere too when nothing that is shown behind it can be read.
    private func findNowhere(_ reads: ProcessLabStructureReads) {
        var all: [[Int128]: [StructureRow]] = [:]
        for page in reads.pages { for row in page.rows where row.size > 0 && !row.path.pointers.isEmpty { all[row.path.pointers, default: []].append(row) } }
        nowhere = []
        for (pointers, rows) in all {
            for object in objects where rows.allSatisfy({ cells[$0.id]?.bytes[object.id] == nil }) { nowhere.insert(.init(object: object.id, pointers: pointers)) }
        }
    }

    /// Rows that differ, those that could not be read in every object, and the open ones above them. Nobody knows whether a row
    /// that could not be read is equal.
    static func different(_ page: StructurePage, _ compared: StructureCompared, isRead: (Int) -> Bool) -> [Int] {
        let differ = Set(compared.rows(.betweenGroups) + compared.rows(.withinGroup))
        var kept = Set<Int>(), above: [Int] = []
        for (at, row) in page.rows.enumerated() {
            above = Array(above.prefix(row.depth - 1))
            above.append(at)
            let isUnknown = row.size == 0 ? !row.isOpen : !isRead(at)
            if differ.contains(at) || isUnknown { kept.formUnion(above) }
        }
        return kept.sorted()
    }

    // MARK: the two switches

    func switchDifferences() {
        guard objects.count > 1 else { return }
        onlyDifferences.toggle()
        filtered = nil
        changed()
    }

    /// On: the values of now are kept, and from then on each cell says what it was before.
    func switchWatch() {
        guard !objects.isEmpty, root != nil else { return }
        isWatching.toggle()
        watch.forget()
        changed()
        onValues()
    }
    private func askForAll() {
        guard let root else { return }
        watch.stopAsking(for: watch.asked)
        try? watch.ask(for: list.page(of: root, open: opened, rows: 0..<min(all, Self.mostRows)).rows.map(\.id))
    }

    // MARK: what a row says

    func cell(_ row: StructureRow, _ object: ProcessLabObject) -> Cell {
        guard row.size > 0 else { return Cell(text: "") }
        let isOld = stand != .open
        guard let found = cells[row.id] else { return Cell(text: KeptTableWords.unknown, isDim: true, hint: "Not read yet") }
        guard let bytes = found.bytes[object.id] else { return Cell(text: KeptTableWords.unread, isDim: true, hint: "Cannot be read") }
        let type = row.field.type, show = row.field.show
        var cell = Cell(text: ProcessLabStructureText.value(bytes, type, show, locale), isDim: isOld)
        if case .pointer = type, row.isOpen, ProcessLabStructureReads.pointer(bytes) != nil,
           nowhere.contains(.init(object: object.id, pointers: row.path.pointers + [row.path.offset])) { cell.text += ", \(ProcessLabStructureText.nowhere)" }
        if let change = watch.change(row.id, column: object.id), isWatching || watch.round - change.round < 2 {
            cell.isChanged = true
            if isWatching {
                cell.text = ProcessLabStructureText.value(change.before, type, show, locale) + " \u{21E2} " + cell.text
                cell.hint = StructureCompareWords.change(change, locale: locale)
            }
        }
        if let kind = kind(row, bytes) {
            cell.kind = ProcessLabKindWords.text(kind)
            cell.hint = [cell.hint, ProcessLabKindWords.tip(kind, locale)].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let answer = found.answers[object.group] ?? .nothing
        switch answer {
        case .unlike: cell.mark = .within
        case .groupsDiffer: cell.mark = .between
        case .nothing, .alike, .groupsAlike: break
        }
        if cell.mark != .none { cell.hint = [cell.hint, StructureCompareWords.answer(answer)].filter { !$0.isEmpty }.joined(separator: "\n") }
        return cell
    }

    static func title(_ row: StructureRow, locale: Locale) -> (offset: String, name: String, type: String) {
        (StructureWords.offset(row.field.offset), ProcessText.shown(StructureWords.name(row.field)), StructureWords.type(row.field.type, locale: locale))
    }
    func title(_ object: ProcessLabObject) -> String {
        let name = ProcessText.shown(object.name), address = PlaceText.hex(object.address)
        return name.isEmpty ? address : "\(name) (\(address))"
    }
    func groupName(_ id: Int) -> String { ProcessText.shown(groups.first { $0.id == id }?.name ?? "") }
    /// In their order: by group, then as they came.
    var ordered: [ProcessLabObject] { groups.flatMap { group in objects.filter { $0.group == group.id } } }

    func spoken(_ number: Int) -> String {
        guard let row = row(number) else { return tailText }
        let title = Self.title(row, locale: locale)
        let state = row.isOpen ? ", open" : canOpen(row) ? ", closed" : ""
        let values: [String] = row.size == 0 ? [] : ordered.map { object -> String in
            let cell = cell(row, object), said = cell.text == KeptTableWords.unread ? "cannot be read" : cell.text
            let mark = switch cell.mark { case .none: ""; case .within: ", differs in its group"; case .between: ", the groups differ" }
            return "\(self.title(object)): \(said)\(cell.kind.isEmpty ? "" : ", " + cell.kind)\(cell.isChanged ? ", changed" : "")\(mark)"
        }
        return (["\(title.offset), \(title.name), \(title.type)\(state)"] + values).joined(separator: "; ")
    }
    func canOpen(_ row: StructureRow) -> Bool { if case .pointer = row.field.type { true } else { row.canOpen } }

    // MARK: copy

    /// The values are read anew: rows that are not on screen have none. The kinds are not copied: only those on screen are known.
    @discardableResult
    func copy(_ rows: IndexSet) -> Task<Void, Never>? {
        let chosen = rows.filter { $0 < fieldRows }
        guard let root, !chosen.isEmpty else { return nil }
        let reads = ProcessLabStructureReads(pages: pages(chosen.compactMap(place), root), objects: ordered), mine = turn, of = edition, before = Pasteboard.general.changeCount
        let isOpen = stand == .open
        return Task { [weak self] in
            let done = isOpen ? await self?.run(reads, mine) : nil
            // Something else was copied meanwhile: that stays.
            guard let self, mine == turn, of == edition, Pasteboard.general.changeCount == before else { return }
            var lines: [String] = []
            for number in reads.pages.indices {
                let page = reads.pages[number], columns = done?.columns(of: number)
                for (at, row) in page.rows.enumerated() {
                    let title = Self.title(row, locale: locale), indent = String(repeating: "  ", count: row.depth - 1)
                    let values = reads.objects.map { object -> String in
                        guard row.size > 0 else { return "" }
                        let bytes: [UInt8]? = if let columns { columns.first { $0.id == object.id }.flatMap { page.bytes(of: at, in: $0.pieces) } } else { cells[row.id]?.bytes[object.id] }
                        return bytes.map { ProcessLabStructureText.value($0, row.field.type, row.field.show, locale) } ?? KeptTableWords.unread
                    }
                    lines.append(([indent + title.offset, title.name, title.type] + values).joined(separator: "\t"))
                }
            }
            // Values of a program can be a password, so the clipboard says that nobody should keep them.
            PlainListController.put(lines, isSecret: true)
        }
    }

    // MARK: guessing

    private(set) var lastGuess = 0
    func startGuessing() -> (turn: Int, edition: Int, number: Int) {
        isGuessing = true
        lastGuess += 1
        return (turn, edition, lastGuess)
    }
    /// A newer one goes on.
    func endGuessing(_ start: (turn: Int, edition: Int, number: Int)) { if start.number == lastGuess { isGuessing = false } }

    /// What may lie `length` bytes far from `start` on in these objects. Nil: the program is gone.
    func guess(at addresses: [UInt64], from start: Int64 = 0, length: Int = ProcessLabStructures.length, taken: [Range<Int64>] = []) async -> [StructureGuess]? {
        let step = 8, mine = turn
        var spots: [MemorySpot] = [], places: [(object: Int, at: Int, count: Int)] = []
        for (object, address) in addresses.enumerated() {
            for at in stride(from: 0, to: length, by: step) {
                guard let first = ProcessLabStructureReads.address(address, Int128(start) + Int128(at)), first <= UInt64.max - UInt64(step) else { continue }
                places.append((object, at, min(step, length - at)))
                spots.append(MemorySpot(address: first, count: min(step, length - at)))
            }
        }
        guard mine == turn, let values = await values(spots), mine == turn else { return nil }
        var bytes = addresses.map { _ in [UInt8](repeating: 0, count: length) }, missing = addresses.map { _ in IndexSet(integersIn: 0..<length) }
        for (place, value) in zip(places, values) {
            guard let value, value.count == place.count else { continue }
            bytes[place.object].replaceSubrange(place.at..<place.at + place.count, with: value)
            missing[place.object].remove(integersIn: place.at..<place.at + place.count)
        }
        let samples = addresses.indices.map { StructureSample(address: addresses[$0], bytes: bytes[$0], missing: Array(missing[$0].rangeView)) }
        // The core asks which numbers lead somewhere while it guesses. So it is asked twice: what it wants to know, and with that.
        var numbers: [UInt64] = []
        let first = try? StructureGuess.guess(from: start, length: length, in: samples, taken: taken) { numbers = $0; return nil }
        guard !numbers.isEmpty else { return first ?? [] }
        guard let there = await self.values(numbers.map { MemorySpot(address: $0, count: 1) }), mine == turn else { return nil }
        let readable = Set(zip(numbers, there).compactMap { $1 == nil ? nil : $0 })
        return (try? StructureGuess.guess(from: start, length: length, in: samples, taken: taken) { _ in readable }) ?? []
    }

    /// One row read by itself, for a pointer and for a place.
    func look(at row: StructureRow, number: Int) async -> ProcessLabStructureReads? {
        guard let root, let place = place(number) else { return nil }
        let page = list.page(of: root, open: opened, rows: place..<place + 1)
        guard page.rows.first?.id == row.id else { return nil }
        return await run(ProcessLabStructureReads(pages: [page], objects: objects), turn)
    }
}
