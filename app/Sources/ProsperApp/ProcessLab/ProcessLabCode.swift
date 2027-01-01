import AppKit
import Combine
import InstructionCore
import InstructionLines
import ProcessMemoryCore

/// #3481: the window of the code: which lines of the opened program it shows, and the ways to others. It only reads. What it reads goes
/// to the window and, by Copy, to the clipboard with the mark that nobody should keep it; nowhere else.
@MainActor
final class ProcessLabCode: ObservableObject {
    enum Stand: Equatable { case none, opening, open, over }
    enum Row: Equatable {
        /// The name of the function that begins below it.
        case title(String)
        /// #3504: a line of a note that has several, at the start of a function.
        case note(String)
        /// Its number in `lines`.
        case line(Int)
        case waiting
        /// In words: no line can be made here.
        case untold(String)
    }
    enum Addresses: CaseIterable {
        case names, modules, numbers
        var title: String { switch self { case .names: "As Names"; case .modules: "As File and Offset"; case .numbers: "As Numbers" } }
    }
    struct Selection: Equatable {
        /// Each is a line, or an address that is not read yet.
        var anchor: ClosedRange<UInt64>, head: ClosedRange<UInt64>
        var range: ClosedRange<UInt64> { min(anchor.lowerBound, head.lowerBound)...max(anchor.upperBound, head.upperBound) }
    }
    struct Place: Equatable { let top: UInt64, selection: Selection? }

    static let beat = 0.5, mostPlaces = 100
    static let ended = "The program has ended. These are its lines as they were last read."
    static let untold = "It is not known for which processor the code here is, so no lines are shown."
    static let nowhere = "This line leads to no address that is known."

    let locale: Locale, goTo: ProcessLabGoTo
    @Published private(set) var stand = Stand.none
    @Published private(set) var program = ""
    /// Instead of the lines. nil: there are some, or they are on their way.
    @Published private(set) var instead: String? = ProcessLabView.none
    @Published private(set) var message: String?
    @Published private(set) var info = ""
    @Published private(set) var back: [Place] = []
    @Published private(set) var forward: [Place] = []
    @Published var addresses = Addresses.names { didSet { if addresses != oldValue { arrange(); onChange(); find?.renew() } } }

    // What is drawn. Not published: it changes while the window is laid out.
    private(set) var rows: [Row] = [], lines: [CodeLine] = [], arrows: [CodeArrow] = [], selection: Selection?
    /// The addresses of the lines on screen, as they are shown.
    private(set) var labels: [String] = []
    /// #3504: of the same lines, the first line of the note. Empty while the column is hidden.
    private(set) var notes: [String?] = []
    /// Of `lines`, those in `rows`.
    private(set) var shownLines = 0
    private(set) var top: UInt64?
    private(set) var pages = CodePages(), names = ProcessLabCodeNames(view: nil, own: OwnNames())
    /// A screen before the first line.
    private var above: [CodeLine] = []
    private var room = 0
    /// The last line of the screen is to be the one that holds this address.
    private var ending: UInt64?
    /// The lines are as they were last read.
    var isOld: Bool { stand == .over }
    /// The line below the lines.
    var foot: String { isOld ? Self.ended : info }

    var onChange: () -> Void = {}
    var showBytes: ((UInt64) -> Void)?, nameSheet: ((UInt64) -> Void)?, noteSheet: ((UInt64) -> Void)?
    /// Puts an address into the kept list and says what became of it.
    var keep: ((UInt64) -> String)?
    /// Another window reads the names of the program too.
    var isReadElsewhere: () -> Bool = { false }

    // Seams.
    var put: (String) -> Void = { PlainListController.put([$0], isSecret: true) }
    var clipboardTurn: () -> Int = { Pasteboard.general.changeCount }
    var popUp: (NSMenu, NSView) -> Void = { menu, view in menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view) }
    var speak: (String) -> Void = {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
    /// The widths of the columns, by their names.
    private(set) var widths: [String: Double]
    private let keepWidths: ([String: Double]) -> Void

    private let session: ProcessLabSession, own: ProcessLabOwnNames, clock: ProcessLabClock, run: ProcessLabFiles.Run
    private let sourceOf: (ProcessLabSession) -> (any ProcessLabBytesMemory)?, namesOf: (ProcessLabSession) -> ProgramNames?
    private var watches: Set<AnyCancellable> = []
    private var source: (any ProcessLabBytesMemory)?, loaded: ProgramNames?, memory = ProcessLabCodeMemory()
    private var ticker: AnyObject?, reading: Task<Void, Never>?, copying: Task<Void, Never>?, isLooking = false, beats = 0
    /// Pieces that are read again, those of the last beat.
    private var due: [UInt64] = []
    /// Goes up with each program; what an older one still finds does not count.
    private var turn = 0, goTurn = 0
    /// Where it goes once the regions are known.
    private var wanted: (address: UInt64, isByHand: Bool)?
    private var wantsRegions = true, areFresh = false

    init(session: ProcessLabSession, own: ProcessLabOwnNames, clock: ProcessLabClock = .live, widths: [String: Double] = [:], keepWidths: @escaping ([String: Double]) -> Void = { _ in },
         run: @escaping ProcessLabFiles.Run = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) },
         source: @escaping (ProcessLabSession) -> (any ProcessLabBytesMemory)? = { $0.byteSource.map(ProcessLabBytesSource.init) },
         names: @escaping (ProcessLabSession) -> ProgramNames? = { $0.names }) {
        (self.session, self.own, self.clock, self.widths, self.keepWidths, self.run) = (session, own, clock, widths, keepWidths, run)
        (sourceOf, namesOf, locale, goTo) = (source, names, session.panel.locale, ProcessLabGoTo(own, stays: true))
        own.goToOfCode = goTo
        goTo.$text.removeDuplicates().sink { [weak self] text in
            self?.asks(text)
            self?.say(nil)
        }.store(in: &watches)
        // Both are told a moment before they stand there.
        session.$namesTurn.dropFirst().sink { [weak self] _ in DispatchQueue.main.async { self?.namesCame() } }.store(in: &watches)
        own.$names.dropFirst().sink { [weak self] _ in DispatchQueue.main.async {
            self?.compute()
            self?.find?.renew()
        } }.store(in: &watches)
        session.$state.removeDuplicates().sink { [weak self] state in
            self?.follow(state)
            DispatchQueue.main.async { [weak self] in self?.settle() }
        }.store(in: &watches)
    }

    // MARK: the program

    private func follow(_ state: ProcessLabSession.State) {
        switch state {
        case .open: stand = .open
        case .over: end()
        case .opening, .none:
            leave()
            stand = state == .opening ? .opening : .none
        }
    }

    private func settle() {
        switch stand {
        case .open: begin()
        case .opening: instead = session.words ?? "Prosper is opening the program."
        case .over: instead = lines.isEmpty ? session.words ?? "The program has ended." : nil
        case .none: instead = session.words ?? ProcessLabView.none
        }
        onChange()
    }

    private func begin() {
        guard session.state == .open, source == nil, let new = sourceOf(session) else { return }
        let name = ProcessText.shown(session.program?.name ?? ""), asked = wanted
        leave()
        (source, loaded, wanted, stand, instead) = (new, namesOf(session), asked, .open, nil)
        program = name.isEmpty ? "Without a name" : name
        rows = [.waiting]
        keepTime()
        look()
        pump()
    }

    /// Nothing is read any more. The lines stay.
    private func end() {
        turn += 1
        goTurn += 1
        reading?.cancel()
        copying?.cancel()
        (reading, copying, ticker, source, due, wanted, ending) = (nil, nil, nil, nil, [], nil, nil)
        goTo.leave()
        stand = .over
        compute()
        find?.over()
    }

    /// The lines go too.
    private func leave() {
        end()
        (memory, pages, loaded, names) = (ProcessLabCodeMemory(), CodePages(), nil, ProcessLabCodeNames(view: nil, own: OwnNames()))
        notes = []
        (rows, lines, above, arrows, labels, shownLines, selection, top, program) = ([], [], [], [], [], 0, nil, nil, "")
        (back, forward, info, wantsRegions, areFresh, isLooking, beats) = ([], [], "", true, false, false, 0)
        say(nil)
        find?.clear()
    }

    /// Without a word of the session yet: it says the reason a moment later.
    private func gone() {
        guard source != nil else { return }
        end()
        instead = lines.isEmpty ? "The program has ended." : nil
        onChange()
    }

    /// The window is closed.
    func close() {
        isVisible = false
        watches = []
        leave()
        stand = .none
    }

    /// Something of the window can be seen. Hidden, nothing is read and no timer runs.
    var isVisible = false { didSet { if isVisible != oldValue {
        asks(goTo.text)
        keepTime()
        if isVisible {
            look()
            compute()
            pump()
        } else if !isReadElsewhere() { loaded?.leave() }
        find?.look()
    } } }
    private func asks(_ text: String) { own.set(.code, isVisible: isVisible && !text.allSatisfy(\.isWhitespace)) }

    // MARK: reading

    private func keepTime() {
        guard isVisible, source != nil else { return ticker = nil }
        if ticker == nil { ticker = clock.every(Self.beat) { [weak self] in self?.again() } }
    }

    private func again() {
        keepTime()
        guard ticker != nil else { return }
        beats += 1
        if beats % 2 == 0 { look() }
        if due.isEmpty { due = memory.used.sorted() }
        pump()
    }

    /// One question at a time: first the regions, then what is not here yet, then what is on screen again.
    private func pump() {
        guard isVisible, let source, reading == nil, copying == nil else { return }
        let mine = turn
        if wantsRegions {
            wantsRegions = false
            reading = Task { [weak self] in
                let found = await ByteViewModel.away { await source.regions() }
                guard let self, turn == mine else { return }
                reading = nil
                guard let found else { return gone() }
                (memory.regions, areFresh) = (found, true)
                start()
                pump()
            }
            return
        }
        guard room > 0 else { return }
        let most = min(MemorySearch.most, ProgramToolSource.mostBytes / ProcessLabCodeMemory.piece)
        let isLate = !memory.missing.isEmpty, numbers = Array((isLate ? memory.missing.sorted() : due).prefix(most))
        guard !numbers.isEmpty else { return }
        if !isLate { due.removeFirst(numbers.count) }
        reading = Task { [weak self] in
            let values = await Self.values(numbers, source)
            guard let self, turn == mine else { return }
            reading = nil
            guard let values else { return gone() }
            if memory.take(numbers, values) || isLate { compute() }
            pump()
        }
    }

    private static func values(_ numbers: [UInt64], _ source: any ProcessLabBytesMemory) async -> [[UInt8]?]? {
        let spots = numbers.map(ProcessLabCodeMemory.spot)
        return await ByteViewModel.away { await source.values(spots) }
    }

    /// Whether the program has loaded other files. Beside the main thread, one at a time.
    private func look() {
        guard isVisible, source != nil, let loaded, !isLooking else { return }
        isLooking = true
        let mine = turn, run = run
        Task { [weak self] in
            await withCheckedContinuation { done in run { loaded.look(); done.resume() } }
            guard let self, turn == mine else { return }
            isLooking = false
            namesCame()
        }
    }

    /// Other files, or more of their names.
    func namesCame() {
        guard source != nil, let loaded else { return }
        let modules = loaded.modules, isUnreadable = modules == nil && [.unreadable, .gone].contains(loaded.listState)
        if modules?.number != memory.kinds.modules?.number || isUnreadable != memory.kinds.isUnreadable { memory.kinds = ProcessLabCodeKinds(modules, isUnreadable: isUnreadable) }
        start()
        compute()
        find?.renew()
        pump()
    }

    /// The names of the files that lines on screen speak of. What somebody reads already is not asked for again.
    private func wantNames() {
        guard isVisible, source != nil, let loaded, let modules = memory.kinds.modules else { return }
        var seen: Set<ProgramModule.ID> = []
        let places = [top].compactMap { $0 } + lines.prefix(shownLines).flatMap { [$0.target, $0.hint?.address].compactMap { $0 } }
        let open = places.compactMap { modules.module(at: $0)?.id }.filter { id in
            guard seen.insert(id).inserted else { return false }
            return switch loaded.state(of: id) {
            case .notLoaded, .names(_, isAll: false, _): true
            default: false
            }
        }
        if !open.isEmpty { loaded.ask(for: open) }
    }

    // MARK: the lines

    /// The room of the view, in rows.
    func fit(_ rows: Int) {
        let new = min(max(rows, 1), CodeLimits.linesPerPage / 2)
        guard new != room else { return }
        room = new
        // It comes while the views are laid out, when nothing that they show may change.
        DispatchQueue.main.async { [weak self] in
            self?.compute()
            self?.pump()
        }
    }

    /// The lines on screen and a screen each way, of what is here.
    private func compute() {
        guard let first = top, room > 0, memory.regions != nil else { return }
        names = ProcessLabCodeNames(view: loaded?.view, own: own.names)
        let before = (lines, rows, arrows, labels, notes)
        memory.begin()
        var from = first
        if let ending, ending < .max {
            // A row is left for a name.
            let last = pages.page(before: ending + 1, count: max(room - 1, 1), memory: memory, names: names)
            // #3504: notes above a line take rows too.
            var left = room, fitting = last.lines.reversed().prefix { line in
                left -= over(line).count + 1
                return left >= 0
            }.last?.address
            if fitting == nil { fitting = last.first }
            if memory.missing.isEmpty, let new = fitting { (from, self.ending) = (new, nil) }
        }
        lines = pages.page(from: from, count: room * 2, memory: memory, names: names).lines
        above = pages.page(before: from, count: room, memory: memory, names: names).lines
        top = lines.first?.address ?? from
        if !isOld { memory.dropUnused() }
        arrange()
        look(at: selection?.head.lowerBound ?? top)
        wantNames()
        if before != (lines, rows, arrows, labels, notes) { onChange() }
    }

    private func arrange() {
        guard top != nil else { return }
        (rows, shownLines) = ([], 0)
        for (number, line) in lines.enumerated() where rows.count < room {
            rows += over(line).prefix(room - rows.count)
            guard rows.count < room else { break }
            rows.append(.line(number))
            shownLines = number + 1
        }
        if rows.count < room, let next = lines.last.map({ $0.last == .max ? nil : $0.last + 1 }) ?? top {
            rows.append(memory.isUntold(next) ? .untold(Self.untold) : .waiting)
        }
        arrows = CodeArrow.arrows(Array(lines.prefix(shownLines)))
        labels = lines.prefix(shownLines).map { text(of: $0.address) }
        notes = showsNotes ? lines.prefix(shownLines).map { names.note(at: $0.address).flatMap(Self.firstLine) } : []
    }

    /// What stands above a line: at the start of a function its name, and a note of several lines.
    private func over(_ line: CodeLine) -> [Row] {
        guard names.function(at: line.address)?.lowerBound == line.address else { return [] }
        var all = names.title(at: line.address).map { [Row.title($0)] } ?? []
        guard showsNotes, let note = names.note(at: line.address) else { return all }
        let some = note.split(separator: "\n").filter { !OwnName.isBlank(String($0)) }
        guard some.count > 1 else { return all }
        for (number, one) in some.prefix(Self.mostNoteRows).enumerated() {
            all.append(.note(Self.cut(one, to: Self.mostOfANote) + (number == Self.mostNoteRows - 1 && some.count > Self.mostNoteRows ? " \u{2026}" : "")))
        }
        return all
    }

    // MARK: notes (#3504)

    static let mostNoteRows = 3, mostOfANote = 500, mostInTip = 2_000, hidesNotes = "Note is hidden"
    static let noLine = "Select one line first."
    /// Kept with the widths of the columns.
    var showsNotes: Bool {
        get { widths[Self.hidesNotes] == nil }
        set {
            guard newValue != showsNotes else { return }
            widths[Self.hidesNotes] = newValue ? nil : 1
            keepWidths(widths)
            arrange()
            onChange()
        }
    }
    /// By scalars: one character can hold any number of them.
    private static func cut(_ text: some StringProtocol, to most: Int) -> String {
        guard text.unicodeScalars.count > most else { return String(text) }
        var short = String.UnicodeScalarView()
        short.append(contentsOf: text.unicodeScalars.prefix(most))
        return String(short) + "\u{2026}"
    }
    private static func firstLine(_ note: String) -> String? { note.split(separator: "\n").first { !OwnName.isBlank(String($0)) }.map { cut($0, to: mostOfANote) } }
    /// All of the note, for the tip.
    func wholeNote(at address: UInt64) -> String? { names.note(at: address).map { Self.cut($0, to: Self.mostInTip) } }
    private func spoken(_ line: CodeLine) -> String {
        guard showsNotes, let note = names.note(at: line.address) else { return line.spoken }
        return line.spoken + ", note: " + Self.cut(ProcessLabCodeNames.inOneLine(note), to: Self.mostOfANote)
    }
    func hasNote(at address: UInt64) -> Bool { names.note(at: address) != nil }
    func writeNote() {
        guard !isOld else { return say(Self.ended) }
        guard let chosen else { return say(Self.noLine) }
        noteSheet?(chosen.address)
    }

    func line(_ row: Int) -> CodeLine? {
        guard rows.indices.contains(row), case .line(let number) = rows[row], lines.indices.contains(number) else { return nil }
        return lines[number]
    }
    func isSelected(_ line: CodeLine) -> Bool { selection.map { $0.range.overlaps(line.address...line.last) } ?? false }

    func text(of address: UInt64) -> String {
        let number = "0x" + String(address, radix: 16)
        switch addresses {
        case .numbers: return number
        case .modules: return memory.kinds.modules.map { PlaceText.short($0.place(of: address)) } ?? number
        case .names:
            if let name = names.name(near: address) {
                let shown = ImageReadable.shown(ImageReadable.text(name.name))
                return name.offset == 0 ? shown : "\(shown)+0x\(String(name.offset, radix: 16))"
            }
            return memory.kinds.modules.map { PlaceText.short($0.place(of: address)) } ?? number
        }
    }

    /// What VoiceOver reads.
    func spoken(_ row: Int) -> String {
        guard rows.indices.contains(row) else { return "" }
        switch rows[row] {
        case .title(let name): return "Function \(name)"
        case .note(let text): return "Note: \(text)"
        case .line: return line(row).map(spoken) ?? ""
        case .waiting: return isOld ? "Not read before the program ended" : "Not read yet"
        case .untold(let words): return words
        }
    }

    private func look(at address: UInt64?) {
        var parts: [String] = []
        if let address, let region = memory.regions?.region(at: address) {
            let rights = [(1, "read"), (2, "write"), (4, "run")].filter { region.protection & $0.0 != 0 }.map(\.1).joined(separator: ", ")
            parts = ["Region \(PlaceText.hex(region.memory.start)) to \(PlaceText.hex(region.memory.start + (region.memory.size - 1)))", rights]
            if let module = memory.kinds.modules?.module(at: address) { parts.append(PlaceText.short(memory.kinds.modules?.place(of: address) ?? .address(address)) + (module.isMain ? ", the program" : "")) }
            if case .known(let processor)? = memory.region(at: address).map({ memory.kinds.kind(at: address, in: $0) }) { parts.append(processor == .x86_64 ? "Intel code" : "ARM code") }
        }
        let new = parts.joined(separator: " \u{B7} ")
        if new != info { info = new }
    }

    // MARK: go to

    func say(_ text: String?) { if message != text { message = text } }
    /// The last of these: what became of a press, or what the typed text means.
    var words: (text: String, isWrong: Bool)? {
        message.map { ($0, false) } ?? (goTo.text.allSatisfy(\.isWhitespace) ? nil : (goTo.said, goTo.isWrong))
    }

    /// From the other windows, and by hand. Before the program is there it waits for it.
    func show(_ address: UInt64) { seek(address, isByHand: true) }

    private func seek(_ address: UInt64, isByHand: Bool) {
        guard stand != .over else { return say(Self.ended) }
        (wanted, areFresh) = ((address, isByHand), false)
        start()
        pump()
    }

    /// Return in the field. Only the last one asked for counts.
    func goToTyped() {
        guard stand == .open else { return }
        goTurn += 1
        let mine = goTurn
        goTo.onGo = { [weak self] address in if let self, goTurn == mine { show(address) } }
        Task { [goTo] in await goTo.enter() }
    }

    /// Where it was asked to go; at first without a wish the start of the program's own code. The regions are read again before it says no.
    private func start() {
        guard source != nil, let regions = memory.regions else { return }
        if let (address, isByHand) = wanted {
            if regions.region(at: address) != nil {
                wanted = nil
                return arrive(address, isByHand: isByHand)
            }
            guard areFresh else { return wantsRegions = true }
            wanted = nil
            say(regions.isWhole ? "\(ProcessLabBytes.nothing) \(PlaceText.hex(address)). The view stays where it was."
                : "\(ProcessLabBytes.unsure) \(PlaceText.hex(address)): the list of regions is not whole. The view stays where it was.")
        }
        guard top == nil, memory.kinds.modules != nil || memory.kinds.isUnreadable else { return }
        let own = memory.kinds.modules?.main?.segments.flatMap(\.sections).filter { $0.isCode && $0.size > 0 }.map(\.address).min()
        let first = own.flatMap { regions.region(at: $0) == nil ? nil : $0 } ?? regions.all.first { $0.protection & 4 != 0 }?.memory.start
        guard let first else { return instead = "This program has no memory that can run code." }
        top = first
        compute()
    }

    private func arrive(_ address: UInt64, isByHand: Bool, remembers: Bool = true) {
        if let place, remembers { remember(place) }
        ending = nil
        instead = nil
        if !lines.prefix(shownLines).contains(where: { $0.address == address }) {
            // On Intel a line then begins exactly there.
            if isByHand { pages.forget() }
            top = address
        }
        selection = Selection(anchor: address...address, head: address...address)
        say(nil)
        changed()
    }

    private func changed() {
        compute()
        onChange()
        pump()
    }

    // MARK: back and forward

    private var place: Place? { top.map { Place(top: $0, selection: selection) } }
    private func remember(_ place: Place) {
        if back.last != place { back = (back + [place]).suffix(Self.mostPlaces) }
        if !forward.isEmpty { forward = [] }
    }
    func goBack() {
        guard !isOld, let now = place, let old = back.popLast() else { return }
        forward.append(now)
        step(old)
    }
    func goForward() {
        guard !isOld, let now = place, let next = forward.popLast() else { return }
        back.append(now)
        step(next)
    }
    private func step(_ place: Place) {
        goTurn += 1
        (wanted, ending, top, selection) = (nil, nil, place.top, place.selection)
        say(nil)
        changed()
    }

    // MARK: moving

    func scroll(by count: Int) {
        guard count != 0, !lines.isEmpty else { return }
        ending = nil
        if count > 0 { top = lines[min(count, lines.count - 1)].address } else {
            guard !above.isEmpty else { return }
            top = above[max(above.count + count, 0)].address
        }
        changed()
    }

    /// Up or down by lines, or by a screen.
    func move(by count: Int, extending: Bool = false) {
        let all = above + lines
        guard !all.isEmpty else { return }
        let now = selection.flatMap { chosen in all.firstIndex { $0.address <= chosen.head.lowerBound && chosen.head.lowerBound <= $0.last } }
        guard let now else {
            // Nothing is chosen, or it is far away: the first line on screen.
            return lines.first.map { select($0, extending: extending) } ?? ()
        }
        let new = min(max(now + count, 0), all.count - 1)
        select(all[new], extending: extending)
        if new < above.count { scroll(by: new - above.count) } else {
            // One by one: a name above a line takes a row too.
            let goal = all[new].address
            for _ in 0..<room where !lines.prefix(shownLines).contains(where: { $0.address == goal }) && lines.contains(where: { $0.address == goal }) { scroll(by: 1) }
        }
    }
    func page(_ way: Int, extending: Bool = false) {
        let step = max(shownLines - 1, 1) * way, row = lines.prefix(shownLines).firstIndex { isSelected($0) } ?? 0
        scroll(by: step)
        if lines.indices.contains(row) { select(lines[row], extending: extending) }
    }

    func select(_ line: CodeLine, extending: Bool = false) {
        let new = line.address...line.last
        selection = Selection(anchor: extending ? selection?.anchor ?? new : new, head: new)
        look(at: line.address)
        onChange()
        speak(spoken(line))
    }

    private var here: UInt64? { selection?.head.lowerBound ?? top }
    private func function(_ found: (UInt64) -> UInt64?, _ otherwise: String) {
        guard !isOld else { return say(Self.ended) }
        guard let here else { return }
        guard let new = found(here) else { return say(loaded?.progress == nil ? otherwise : otherwise + " Names are still loading.") }
        arrive(new, isByHand: false, remembers: false)
    }
    func functionStart() { function({ CodeFunctions.function(at: $0, names: names)?.lowerBound }, "No function is known here.") }
    func nextFunction() { function({ CodeFunctions.next(after: $0, names: names) }, "No function is known behind this one.") }
    func previousFunction() { function({ CodeFunctions.previous(before: $0, names: names) }, "No function is known before this one.") }
    func functionEnd() {
        guard !isOld else { return say(Self.ended) }
        guard let here else { return }
        guard let own = CodeFunctions.function(at: here, names: names) else { return function({ _ in nil }, "No function is known here.") }
        selection = Selection(anchor: own.upperBound...own.upperBound, head: own.upperBound...own.upperBound)
        ending = own.upperBound
        say(nil)
        changed()
    }

    // MARK: the scroll bar

    /// What the bar goes over: the file the lines lie in, or their region. Segments that lie far apart, as those of a system library, count alone.
    var span: ClosedRange<UInt64>? {
        guard let top else { return nil }
        if let modules = memory.kinds.modules, let spot = modules.spot(of: top) {
            let all = modules.all[spot.module].segments, own = all[spot.spot.segment]
            let some = all.filter { $0.name != "__PAGEZERO" && $0.size > 0 }
            func last(_ one: ImageSegment) -> UInt64 { one.address &+ (one.size - 1) }
            if own.size > 0, last(own) >= own.address {
                let low = some.map(\.address).min() ?? own.address, high = some.map(last).max() ?? last(own)
                let sum = some.reduce(UInt64(0)) { $0.addingReportingOverflow($1.size).partialValue }
                return low <= own.address && high >= last(own) && high - low <= sum.multipliedReportingOverflow(by: 2).partialValue ? low...high : own.address...last(own)
            }
        }
        return memory.regions?.region(at: top).map { $0.memory.start...$0.memory.start + ($0.memory.size - 1) }
    }
    var fraction: Double {
        guard let span, let top, top > span.lowerBound, span.upperBound > span.lowerBound else { return 0 }
        return min(Double(top - span.lowerBound) / Double(span.upperBound - span.lowerBound), 1)
    }
    func scroll(to fraction: Double) {
        guard fraction.isFinite, let span else { return }
        let wide = span.upperBound - span.lowerBound, share = Double(wide) * min(max(fraction, 0), 1)
        var new = span.lowerBound + (share >= Double(wide) ? wide : UInt64(share))
        // On Intel only the start of a function is surely the start of a line.
        if case .readable(_, .x86_64) = memory.area(at: new), let start = names.function(at: new)?.lowerBound, new - start < 4_096 { new = start } else { new -= new % 4 }
        ending = nil
        top = max(new, span.lowerBound)
        changed()
    }

    func setWidth(_ width: Double, of column: String, isDone: Bool) {
        widths[column] = width
        if isDone { keepWidths(widths) }
        onChange()
    }

    // MARK: acts on a line

    /// The line that has the keys.
    var chosen: CodeLine? {
        guard let head = selection?.head.lowerBound else { return nil }
        return (lines + above).first { $0.address <= head && head <= $0.last }
    }
    static func goal(of line: CodeLine) -> UInt64? { line.target ?? line.hint?.address ?? line.instruction?.dataAddress }
    /// Where a value lies that the line speaks of.
    static func value(of line: CodeLine) -> UInt64? { line.hint?.kind == .value ? line.hint?.address : line.instruction?.dataAddress }

    func follow() {
        guard let chosen else { return }
        guard let goal = Self.goal(of: chosen) else { return say(Self.nowhere) }
        seek(goal, isByHand: false)
    }
    func keepValue() { if let at = chosen.flatMap(Self.value), let keep { say(keep(at)) } }

    func copy(_ form: CodeCopy.Form) {
        guard let range = selection?.range else { return }
        copying?.cancel()
        let more = ProcessLabCodeMemory(memory), before = clipboardTurn(), names = names, pages = pages, source = source, last = reading, showsNotes = showsNotes
        copying = Task { [weak self] in
            await last?.value
            var why: String?
            while !Task.isCancelled {
                more.begin()
                do throws(CodeCopyRefusal) {
                    let text = try CodeCopy.text(range, as: form, of: pages, memory: more, names: names) { at in showsNotes ? names.note(at: at).map(ProcessLabCodeNames.inOneLine) : nil }
                    // Something else was copied meanwhile: that stays.
                    if let self, clipboardTurn() == before { put(text) }
                    break
                } catch {
                    let numbers = Array(more.missing.sorted().prefix(MemorySearch.most))
                    guard error == .stillLoading, !numbers.isEmpty, let source, let values = await Self.values(numbers, source) else {
                        why = CodeWords.refusal(error, locale: self?.locale ?? .current)
                        break
                    }
                    _ = more.take(numbers, values)
                }
            }
            guard !Task.isCancelled, let self else { return }
            copying = nil
            say(why)
            pump()
        }
    }

    // MARK: find (#3525)

    /// While its window is open.
    private(set) var find: ProcessLabCodeFind?
    var showFind: () -> Void = {}, raise: () -> Void = {}
    var makeFind: (ProcessLabCode) -> ProcessLabCodeFind = { ProcessLabCodeFind($0) }
    func openFind() -> ProcessLabCodeFind {
        if let find { return find }
        let new = makeFind(self)
        find = new
        return new
    }
    func closeFind() {
        find?.clear()
        find = nil
    }
    /// What it looks through. nil: there is nothing yet, or no more.
    var ground: (source: any ProcessLabBytesMemory, top: UInt64, kinds: ProcessLabCodeKinds, names: ProcessLabCodeNames)? {
        guard stand == .open, let source, let top else { return nil }
        return (source, top, memory.kinds, names)
    }
    /// What this window reads goes first.
    func calm() async { while !Task.isCancelled, let last = reading ?? copying { await last.value } }
    /// Of the function an address lies in, or the nearest name before it.
    func functionName(at address: UInt64) -> String? {
        let start = names.function(at: address)?.lowerBound ?? address
        return names.name(near: start).flatMap { $0.name.isEmpty ? nil : ImageReadable.shown(ImageReadable.text($0.name)) }
    }

    /// For the rows: nothing is on its way.
    var isIdle: Bool { reading == nil && copying == nil && !isLooking }

    // MARK: keys

    /// Wherever the keys are in the window.
    func key(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return false }
        switch event.typedWithoutOption ?? event.charactersIgnoringModifiers?.lowercased() {
        case "[": goBack()
        case "]": goForward()
        case "g", "l": if !event.isARepeat { typeAddress() }
        case ";": if !event.isARepeat { writeNote() }
        case "f": if !event.isARepeat { showFind() }
        default: return false
        }
        return true
    }
    func typeAddress() {
        guard let field = goTo.field?.view else { return }
        field.window?.makeFirstResponder(field)
    }
}
