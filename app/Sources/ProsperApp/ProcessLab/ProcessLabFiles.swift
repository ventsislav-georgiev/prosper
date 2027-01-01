import AppKit
import Combine
import ProcessMemoryCore
import ProsperCore
import StatsCore

/// #3428: the files the opened program has loaded, and the names in the chosen one. It reads only while its window can be seen, and
/// keeps what was read when the program has gone. All texts of the program are a stranger's: they are cleaned here, and go to
/// the window and the clipboard only.
@MainActor
final class ProcessLabFiles: ObservableObject {
    typealias Run = (@escaping @Sendable () -> Void) -> Void
    enum Stand: Equatable { case none, open, ended, closed }
    /// #3485: what is shown of the chosen file.
    enum Page: String, CaseIterable { case names = "Names", texts = "Texts", fixed = "Data", head = "Head" }

    /// The kinds of names as a person switches them.
    enum Switch: String, CaseIterable {
        case functions = "Functions", data = "Data", imports = "Imports", nameless = "Nameless"
        var kinds: Set<ProgramNameKind> {
            switch self {
            case .functions: [.function]
            case .data: [.data]
            case .imports: [.imported, .elsewhere]
            case .nameless: [.nameless]
            }
        }
        var hint: String {
            switch self {
            case .functions: "Shows functions that have a name"
            case .data: "Shows variables and other data"
            case .imports: "Shows names that come from other libraries"
            case .nameless: "Shows functions of which only the start is known"
            }
        }
    }

    /// Told to work that is no longer wanted, on whatever thread it is.
    final class Wanted: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        var isOn: Bool { lock.withLock { value } }
        func end() { lock.withLock { value = false } }
    }

    static let beat = 1.0
    /// Names that one copy takes.
    static let mostCopied = 10_000

    let list: PlainList, locale: Locale
    @Published private(set) var stand = Stand.none { didSet { if stand != oldValue { head.ask() } } }
    /// Cleaned. Empty: no program was opened.
    @Published private(set) var program = ""
    /// Beside the program: what is done, or that it has ended.
    @Published private(set) var status = ""
    @Published private(set) var counts = (fits: 0, all: 0)
    /// In the names and paths of the files.
    @Published var filter = "" { didSet { if filter != oldValue { filterFiles(was: oldValue) } } }
    @Published private(set) var chosen: ProgramModule? { didSet { texts.follow(chosen, names); head.follow(chosen) } }
    @Published var page = Page.names { didSet { if page != oldValue { head.see(page == .head); seeFixed() } } }
    /// #3485: the texts of the chosen file, and who uses what.
    let texts: ProcessLabTextList
    /// #3623: the places in its data that its code uses.
    let fixed: ProcessLabFixedList
    private func seeFixed() { fixed.see(isVisible && page == .fixed) }
    /// #3505: what the head of the chosen file says.
    let head: ProcessLabHeadList
    @Published private(set) var chosenState = ProgramNamesState.notLoaded
    @Published var typed = "" { didSet { if typed != oldValue { askNames() } } }
    @Published private(set) var off: Set<Switch> = []
    @Published private(set) var found: ProcessLabNames?
    @Published private(set) var isAsking = false
    /// What became of the last copy.
    @Published private(set) var note: String?
    /// #3428: set by the window that can go to an address; nil: a double click does nothing.
    var onGo: ((UInt64) -> Void)?
    /// #3445: shows the bytes at an address; nil: nobody can. #3454: apart from `onGo`, which took its place.
    var onShowBytes: ((UInt64) -> Void)? { didSet { head.ask() } }
    /// #3505: shows the code at an address; nil: nobody can.
    var onShowCode: ((UInt64) -> Void)?
    /// #3443: the sheet that gives an address a name.
    var nameSheet: ((UInt64, _ wish: String) -> NSWindow?)?
    // Seams: no row asks for a real file or starts Finder.
    var isOnDisk: (String) -> Bool = { _ in false }, reveal: (URL) -> Void = { _ in }

    private let session: ProcessLabSession, clock: ProcessLabClock, now: () -> Double, run: Run
    private let namesOf: (ProcessLabSession) -> ProgramNames?
    private var watches: Set<AnyCancellable> = []
    private(set) var names: ProgramNames?
    /// Goes up with each program: what is still under way for the one before does not count.
    private var turn = 0
    private var ticker: AnyObject?, lastLook = -Double.infinity, looking: Wanted?
    private var isComing = false

    private var modules: ProgramModules?, keys: [String: ProgramModule] = [:], states: [String: ProgramNamesState] = [:]
    private var made: [String: PlainListRow] = [:], folded: [String: String] = [:]
    /// The groups that were closed before a filter opened all.
    private var shut: Set<String> = [ProcessLabFiles.key(.system)]
    private var seen: [String] = [], followed: [ProgramModule.ID]?

    private struct Question: Equatable { let module: ProgramModule.ID, text: String, kinds: Set<ProgramNameKind>, step: Int }
    private var asked: Question?, asking: Wanted?, askTurn = 0
    private var copying: Task<Void, Never>?

    init(session: ProcessLabSession, locale: Locale? = nil, clock: ProcessLabClock = .live, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         run: @escaping Run = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) },
         names: @escaping (ProcessLabSession) -> ProgramNames? = { $0.names }) {
        (self.session, self.locale, self.clock, self.now, self.run, namesOf) = (session, locale ?? session.locale, clock, now, run, names)
        list = PlainList(name: "loaded files", columns: Self.columns)
        texts = ProcessLabTextList(ProcessLabUses(session: session, locale: locale, run: run, names: names))
        fixed = ProcessLabFixedList(texts, clock: clock)
        head = ProcessLabHeadList(locale: self.locale, run: run)
        list.isPrivate = true
        list.treeColumn = Column.name.rawValue
        list.copying = [
            (one: "Copy Name", many: "Copy Names", text: { [weak self] in self?.copied($0, .name) }),
            (one: "Copy Address", many: "Copy Addresses", text: { [weak self] in self?.copied($0, .start) }),
            (one: "Copy Path", many: "Copy Paths", text: { [weak self] row in self?.keys[row.id].map { Self.path($0) } }),
        ]
        list.entries = { [weak self] in self?.entries($0) ?? [] }
        list.onSelect = { [weak self] in self?.choose() }
        list.onTurn = { [weak self] _, _ in self?.show() }
        list.onSeen = { [weak self] in self?.see($0) }
        list.set(closed: shut)
        list.focusField = { [weak self] in self?.filesField?.view.map { _ = $0.window?.makeFirstResponder($0) } }
        head.files = self
        // Both are told a moment before they stand there.
        session.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }.store(in: &watches)
        session.$namesTurn.dropFirst().sink { [weak self] _ in self?.comeSoon() }.store(in: &watches)
    }

    // MARK: the program

    private func follow(_ state: ProcessLabSession.State) {
        switch state {
        case .opening:
            forget()
        case .open:
            DispatchQueue.main.async { [weak self] in self?.begin() }
        case .over:
            leave(.ended)
        case .none:
            leave(.closed)
        }
    }

    private func begin() {
        guard session.state == .open, stand != .open, let names = namesOf(session) else { return }
        forget()
        let name = ProcessText.shown(session.program?.name ?? "")
        (self.names, stand, program) = (names, .open, name.isEmpty ? "Without a name" : name)
        come()
        wake()
    }

    /// What was read stays.
    private func leave(_ why: Stand) {
        guard stand == .open else { return }
        stand = why
        wake()
        come()
    }

    private func forget() {
        turn += 1
        names?.leave()
        looking?.end()
        asking?.end()
        askTurn += 1
        copying?.cancel()
        (names, ticker, looking, asked, asking, followed, modules, chosen, found) = (nil, nil, nil, nil, nil, nil, nil, nil, nil)
        (keys, states, made, folded, seen) = ([:], [:], [:], [:], [])
        (stand, program, status, counts, chosenState, isAsking, note, lastLook) = (.none, "", "", (0, 0), .notLoaded, false, nil, -.infinity)
        if !filter.isEmpty { filter = "" }
        if !typed.isEmpty { typed = "" }
        shut = [Self.key(.system)]
        list.set(closed: shut)
        list.empty()
    }

    /// The window is closed.
    func close() {
        isVisible = false
        watches = []
        forget()
        texts.close()
    }

    // MARK: when it reads

    /// Something of the window can be seen. Covered, nothing is read and no timer runs.
    var isVisible = false { didSet { if isVisible != oldValue { wake(); texts.see(isVisible); seeFixed() } } }

    private func wake() {
        guard isVisible, stand == .open, let names, names.listState != .gone else {
            ticker = nil
            looking?.end()
            names?.leave()
            followed = nil
            return
        }
        followFiles()
        guard ticker == nil else { return }
        ticker = clock.every(Self.beat) { [weak self] in self?.look() }
        if now() - lastLook >= Self.beat { look() }
    }

    private func look() {
        guard looking == nil, let names else { return }
        let wanted = Wanted(), mine = turn
        (looking, lastLook) = (wanted, now())
        run { [weak self] in
            names.look(isWanted: { wanted.isOn })
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }
                    self.looking = nil
                    self.come()
                }
            }
        }
    }

    /// The files on screen, the chosen one first.
    private func followFiles() {
        guard isVisible, stand == .open, let names else { return }
        var all = chosen.map { [$0.id] } ?? []
        for key in seen { if let id = keys[key]?.id, id != chosen?.id { all.append(id) } }
        guard all != followed else { return }
        followed = all
        names.follow(inView: all)
    }

    private func see(_ rows: [String]) {
        guard rows != seen else { return }
        seen = rows
        followFiles()
        comeSoon()          // the table is just being drawn
    }

    // MARK: what came

    /// Many layers can come at once.
    func comeSoon() {
        guard !isComing else { return }
        isComing = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isComing = false
            come()
        }
    }

    private func come() {
        guard let names else { return }
        let new = names.modules
        if let new, new.number != modules?.number {
            take(new, names)
        } else {
            // Only of those the person sees or that were being read: there can be many hundreds.
            let some = Set(seen).union(chosen.map { [Self.key($0.id)] } ?? []).union(states.filter { if case .loading = $0.value { true } else { false } }.keys)
            var isOther = false
            for key in some { if let module = keys[key], renew(key, module, names) { isOther = true } }
            if isOther { show() }
        }
        followFiles()
        say(names)
        if names.listState == .gone, ticker != nil { wake() }
        askNames()
    }

    private func take(_ new: ProgramModules, _ names: ProgramNames) {
        let before = keys
        modules = new
        keys = Dictionary(new.all.map { (Self.key($0.id), $0) }, uniquingKeysWith: { first, _ in first })
        states = states.filter { keys[$0.key] != nil }
        // Another file may stand at the same place without a build id.
        made = made.filter { keys[$0.key] == before[$0.key] }
        folded = folded.filter { keys[$0.key] != nil }
        for (key, module) in keys { _ = renew(key, module, names) }
        let fresh = keys.keys.filter { before[$0] == nil }
        if !fresh.isEmpty { list.set(closed: list.closed.union(fresh)) }
        if chosen.flatMap({ new.module($0.id) }) == nil { chosen = new.main ?? new.ordered.first } else { chosen = chosen.flatMap { new.module($0.id) } }
        show()
    }

    /// true: the row says something else.
    private func renew(_ key: String, _ module: ProgramModule, _ names: ProgramNames) -> Bool {
        let state = names.state(of: module.id)
        guard states[key] != state || made[key] == nil else { return false }
        states[key] = state
        made[key] = row(key, module, state)
        return true
    }

    private func say(_ names: ProgramNames) {
        let new: String
        switch stand {
        case .none: new = ""
        case .ended: new = "The program has ended. This is what was read before."
        case .closed: new = "The program was closed. This is what was read before."
        case .open:
            let progress = names.progress.flatMap { $0.done < $0.of ? ProgramNamesWords.progress($0, locale: locale) : nil }
            new = ProgramNamesWords.list(names.listState) ?? progress ?? ""
        }
        if new != status { status = new }
        let state = chosen.map { names.state(of: $0.id) } ?? .notLoaded
        if state != chosenState { chosenState = state }
    }

    // MARK: the files

    enum Column: String { case name, start, size, names, processor, path, build }
    private static let columns = [
        PlainListColumn(id: Column.name.rawValue, title: "Name", hint: "The file, and in an open row its segments and sections.", width: 230, isCutInMiddle: true),
        PlainListColumn(id: Column.start.rawValue, title: "Start", hint: "Where its first byte lies in the program.", width: 118),
        PlainListColumn(id: Column.size.rawValue, title: "Code Size", hint: "The size of its sections with code. Of a segment or section, its own size.", width: 84, isRight: true),
        PlainListColumn(id: Column.names.rawValue, title: "Names", hint: "How many names were read. Of a segment, what the program may do with it.", width: 128, isRight: true),
        PlainListColumn(id: Column.processor.rawValue, title: "Processor", hint: "What its code was made for.", width: 82),
        PlainListColumn(id: Column.path.rawValue, title: "Path", hint: "Where the file is.", width: 260, isWide: true, isCutInMiddle: true),
        PlainListColumn(id: Column.build.rawValue, title: "Build ID", hint: "Tells one build of a file from another.", width: 280, isUsual: false),
    ]

    static func key(_ group: ProgramGroup) -> String { "\u{2}\(group)" }
    static func key(_ id: ProgramModule.ID) -> String { "\u{3}\(id.path)\u{0}\(id.header)\u{0}\(id.buildID?.uuidString ?? "")" }
    static func path(_ module: ProgramModule) -> String { ImageReadable.shown(module.path) }
    nonisolated static func hex(_ number: UInt64) -> String { "0x" + PlaceText.hex(number) }
    /// A text can be as long as a stranger likes; no line on a screen shows more than this.
    nonisolated static func cut(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: 1_000, limitedBy: scalars.endIndex), end != scalars.endIndex else { return text }
        return String(scalars[..<end]) + "\u{2026}"
    }

    private func number(_ number: Int) -> String { number.formatted(.number.locale(locale)) }
    private func size(_ bytes: UInt64) -> PlainListCell {
        let text = Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale))
        return PlainListCell(text, Double(bytes), hint: "\(bytes.formatted(.number.locale(locale))) bytes")
    }
    private func cell(_ whole: String) -> PlainListCell {
        let text = Self.cut(whole)
        var cell = PlainListCell(text, hint: text)
        if text != whole { cell.whole = whole }
        return cell
    }

    private func row(_ key: String, _ module: ProgramModule, _ state: ProgramNamesState) -> PlainListRow {
        let name = ProgramNamesWords.name(module), words = ProgramNamesWords.state(state, locale: locale)
        let why = module.fault.map(ImageWords.fault) ?? "Not known."
        let count: PlainListCell = if case .names(let count, let isAll, let damage) = state {
            PlainListCell(isAll && damage.isEmpty ? number(count) : words, Double(count), hint: words)
        } else { PlainListCell(words, .nan, hint: words, isDim: true) }
        let isRead = module.head != nil
        let row = PlainListRow(id: key, cells: [
            cell(name), PlainListCell(Self.hex(module.header), Double(module.header)), isRead ? size(module.codeSize) : PlainListCell(unknown: why), count,
            module.processor.map { PlainListCell(Self.words($0)) } ?? PlainListCell(unknown: why), cell(Self.path(module)),
            module.buildID.map { PlainListCell($0.uuidString) } ?? PlainListCell(unknown: "The file has none."),
        ], spoken: "\(Self.cut(name)), at \(Self.hex(module.header)), \(words)")
        return row
    }

    nonisolated static func words(_ processor: ImageProcessor) -> String {
        switch processor {
        case .arm64: "arm64"
        case .arm64e: "arm64e"
        case .x86_64: "x86_64"
        case .other: "Another one"
        }
    }
    private static func words(_ access: PointerMapAccess) -> String {
        let all = [(PointerMapAccess.read, "read"), (.write, "write"), (.run, "run")].filter { access.contains($0.0) }.map(\.1)
        return all.isEmpty ? "no access" : all.joined(separator: ", ")
    }

    /// The segments, each with its sections below. Of a closed row only the first, which gives it its triangle.
    private func parts(_ key: String, _ module: ProgramModule) -> [PlainListRow] {
        func part(_ id: String, _ parent: String, _ name: String, _ start: UInt64, _ size: UInt64, _ segment: ImageSegment) -> PlainListRow {
            let name = ImageReadable.shown(name), access = Self.words(segment.access)
            let none = PlainListCell("", .nan)
            var row = PlainListRow(id: id, cells: [
                PlainListCell(name.isEmpty ? "Without a name" : name, .nan), PlainListCell(Self.hex(start), .nan),
                { var cell = self.size(size); cell = PlainListCell(cell.text, .nan, hint: cell.hint); return cell }(),
                PlainListCell(access, .nan, hint: "Now: \(access). At most: \(Self.words(segment.mostAccess))."), none, none, none,
            ], spoken: "\(name), at \(Self.hex(start)), \(access)")
            row.parent = parent
            return row
        }
        let isOpen = !list.closed.contains(key)
        return module.segments.prefix(isOpen ? .max : 1).enumerated().flatMap { place, segment -> [PlainListRow] in
            let id = "\(key)\u{0}\(place)"
            return [part(id, key, segment.name, segment.address, segment.size, segment)] + (!isOpen ? [] : segment.sections.enumerated().map {
                part("\(id)\u{0}\($0)", id, $1.name, $1.address, $1.size, segment)
            })
        }
    }

    private var wantedWords: [String] { filter.split(whereSeparator: \.isWhitespace).map { RowMatcher.Form.folded.of(String($0)) } }

    private func show() {
        guard let modules else { return }
        let wanted = wantedWords
        var rows: [PlainListRow] = [], fits = 0
        for group in ProgramGroup.allCases {
            let all = modules.modules(in: group).map { (key: Self.key($0.id), module: $0) }
            let some = wanted.isEmpty ? all : all.filter { one in
                let text = folded[one.key] ?? RowMatcher.Form.folded.of(ProgramNamesWords.name(one.module) + "\n" + Self.path(one.module))
                folded[one.key] = text
                return wanted.allSatisfy { text.range(of: $0, options: .literal) != nil }
            }
            guard !some.isEmpty else { continue }
            fits += some.count
            let title = ProgramNamesWords.group(group), count = some.count < all.count ? "\(number(some.count)) of \(number(all.count))" : number(all.count)
            var name = PlainListCell("\(title) (\(count))", .nan)
            name.isBold = true
            var head = PlainListRow(id: Self.key(group), cells: [name], spoken: "\(title), group, \(count) \(all.count == 1 ? "file" : "files")")
            head.isCaption = true
            rows.append(head)
            for (key, module) in some {
                guard var row = made[key] else { continue }
                row.parent = head.id
                rows.append(row)
                rows += parts(key, module)
            }
        }
        if counts != (fits, modules.all.count) { counts = (fits, modules.all.count) }
        if list.selection.isEmpty, let chosen { list.selection = [Self.key(chosen.id)] }
        list.show(rows)
    }

    /// A filter opens the groups, so that what fits can be seen; they are closed again with it.
    private func filterFiles(was: String) {
        let groups = Set(ProgramGroup.allCases.map(Self.key)), wasEmpty = was.allSatisfy(\.isWhitespace), isEmpty = wantedWords.isEmpty
        if wasEmpty, !isEmpty {
            shut = list.closed.intersection(groups)
            list.set(closed: list.closed.subtracting(groups))
        } else if !wasEmpty, isEmpty {
            list.set(closed: list.closed.subtracting(groups).union(shut))
        }
        show()
    }

    /// The one whose names are shown: the first of the chosen rows. Without one it stays.
    private func choose() {
        guard modules != nil, !list.selection.isEmpty, !(chosen.map { list.selection.contains(Self.key($0.id)) } ?? false) else { return }
        let first = list.visible.first { list.selection.contains($0.id) && !$0.isCaption }
        guard let first, let module = keys[first.id] ?? keys.first(where: { first.id.hasPrefix($0.key + "\u{0}") })?.value, module.id != chosen?.id else { return }
        chosen = module
        comeSoon()
    }

    private func copied(_ row: PlainListRow, _ column: Column) -> String? {
        guard !row.isCaption, let place = list.places[column.rawValue], let cell = row.cell(place) else { return nil }
        return cell.whole ?? cell.text
    }

    private func entries(_ rows: [PlainListRow]) -> [PlainList.Main.Entry?] {
        let paths = rows.compactMap { keys[$0.id]?.path }, path = paths.count == 1 && rows.count == 1 ? paths[0] : nil
        let isThere = path.map { $0.hasPrefix("/") && isOnDisk($0) } ?? false
        let hint = path == nil ? "Select one file" : isThere ? "Shows this file in Finder" : "No file stands at this path. Most libraries of macOS are in one file together."
        let start = rows.count == 1 && stand == .open && onShowBytes != nil ? keys[rows[0].id]?.header : nil
        return [nil, .init(title: "Show Bytes", hint: start == nil ? "Select one file of the open program" : "Shows the first bytes of this file in the program", isEnabled: start != nil) { [weak self] in
            if let start { self?.onShowBytes?(start) }
        }, .init(title: "Show in Finder", hint: hint, isEnabled: isThere) { [weak self] in if let path { self?.reveal(URL(fileURLWithPath: path)) } }]
    }

    // MARK: the names

    /// The two filter fields, and the way to give the keys to the names.
    var filesField: ProcessLabModel.Field?, namesField: ProcessLabModel.Field?, focusNames: (() -> Void)?

    /// Command-F: the filter of the table that has the keys, else that of the files.
    func find(from responder: NSResponder?) {
        if let find = (responder as? PlainListTable)?.onFind { return find() }       // #3505: the files, or the page "Head"
        var view = responder as? NSView
        while let one = view, !(one is ProcessLabNamesPane || one is ProcessLabRowsPane) { view = one.superview }
        guard let field = (view == nil ? filesField : view is ProcessLabRowsPane ? page == .fixed ? fixed.field : texts.field : namesField)?.view else { return }
        field.window?.makeFirstResponder(field)
    }

    var kinds: Set<ProgramNameKind> { Switch.allCases.filter { !off.contains($0) }.reduce(into: []) { $0.formUnion($1.kinds) } }

    func turn(_ kind: Switch) {
        off.formSymmetricDifference([kind])
        askNames()
    }

    /// Beside the main thread; only the answer to the newest question counts, and an older one is given up.
    private func askNames() {
        guard let names, let chosen else {
            if found != nil { found = nil }
            return
        }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = Question(module: chosen.id, text: text, kinds: kinds, step: names.step(of: chosen.id))
        guard question != asked else { return }
        if asked?.module != question.module, found != nil { found = nil }
        asked = question
        asking?.end()
        askTurn += 1
        let mine = askTurn, wanted = Wanted(), view = names.view, locale = locale
        asking = wanted
        if !isAsking { isAsking = true }
        let filter = ProgramNameFilter(text, kinds: question.kinds, module: chosen.id)
        run { [weak self] in
            guard let answer = view.names(filter, isWanted: { wanted.isOn }) else { return }
            let new = ProcessLabNames(turn: mine, filter: filter, hits: answer.value, view: view, locale: locale)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.askTurn == mine else { return }
                    (self.found, self.isAsking, self.asking) = (new, false, nil)
                }
            }
        }
    }

    var countWords: String {
        guard let found else { return "" }
        return (found.count == 1 ? "1 name" : "\(number(found.count)) names") + (isAsking ? "\u{2026}" : "")
    }
    var stateWords: String { chosen == nil ? "" : ProgramNamesWords.state(chosenState, locale: locale) }

    /// In place of names.
    var insteadOfNames: String? {
        guard stand != .none else { return nil }
        guard chosen != nil else { return "Select a file to see its names." }
        guard let found else { return stateWords }
        guard found.count == 0 else { return nil }
        guard case .names(let count, _, _) = chosenState else { return stateWords }
        return count > 0 ? "No name fits this filter." : "This file has no names."
    }
    var insteadOfFiles: String? {
        if stand == .none { return "No program is open." }
        guard modules != nil else { return status.isEmpty ? "Reading\u{2026}" : status }
        return counts.fits == 0 ? "No file fits this filter." : nil
    }

    func go(_ place: Int) {
        guard let onGo, let address = found?.rows(place..<place + 1).first?.address else { return }
        onGo(address)
    }

    @discardableResult
    func copy(_ places: IndexSet, _ what: ProcessLabNames.Part = .line) -> Task<Void, Never>? {
        guard let found, !places.isEmpty else { return nil }
        let part = IndexSet(places.prefix(Self.mostCopied)), before = Pasteboard.general.changeCount
        copying?.cancel()       // the later copy of two is the one wanted
        note = nil
        let task = Task {
            let lines = await Task.detached(priority: .userInitiated) { found.lines(part, what) }.value
            // Something else was copied meanwhile: that stays.
            guard !Task.isCancelled, !lines.isEmpty, Pasteboard.general.changeCount == before else { return }
            PlainListController.put(lines, isSecret: true)
            if part.count < places.count { note = "Copied \(number(part.count)) of \(number(places.count))." }
        }
        copying = task
        return task
    }
}

/// The names that fit, given out for the rows on screen. It never changes and any thread may ask.
struct ProcessLabNames: Sendable, PointerMapPrivate {
    enum Part: Sendable { case line, name, address }
    struct Row: Equatable, Sendable, PointerMapPrivate {
        let address: UInt64?, name: String, kind: String, size: String
        var addressText: String { address.map(ProcessLabFiles.hex) ?? "\u{2013}" }
        var sizeText: String { size.isEmpty ? "\u{2013}" : size }
    }
    let turn: Int, filter: ProgramNameFilter
    let hits: ProgramNameHits, view: ProgramNamesView, locale: Locale
    var count: Int { hits.count }

    func rows(_ places: Range<Int>) -> [Row] {
        hits.page(places).map { one in
            var size = ""
            if one.kind == .function || one.kind == .nameless, let address = one.name.address, let function = view.function(at: address).value, function.start == address {
                size = function.upTo.formatted(.number.locale(locale))
            }
            return Row(address: one.name.address, name: one.shown, kind: Self.word(one.kind), size: size)
        }
    }

    static func word(_ kind: ProgramNameKind) -> String {
        switch kind {
        case .function: "Function"
        case .data: "Data"
        case .imported: "Import"
        case .nameless: "Nameless"
        case .elsewhere: "Passed on"
        }
    }

    func lines(_ places: IndexSet, _ what: Part) -> [String] {
        places.rangeView.flatMap { rows($0) }.compactMap { row in
            switch what {
            case .line: [row.address == nil ? "" : row.addressText, row.name, row.kind, row.size].joined(separator: "\t")
            case .name: row.name
            case .address: row.address == nil ? nil : row.addressText
            }
        }
    }

    /// The same name in another answer, else the place where its address would be. nil: it has no address. They stand by address,
    /// those without one last.
    func place(of row: Row) -> (place: Int, isSame: Bool)? {
        guard let address = row.address else { return nil }
        var low = 0, high = count
        while low < high {
            let middle = low + (high - low) / 2
            if (hits.page(middle..<middle + 1).first?.name.address ?? .max) < address { low = middle + 1 } else { high = middle }
        }
        for (step, one) in rows(low..<min(low + 64, count)).enumerated() {
            guard one.address == address else { break }
            if one.name == row.name { return (low + step, true) }
        }
        return low < count ? (low, false) : nil
    }
}
