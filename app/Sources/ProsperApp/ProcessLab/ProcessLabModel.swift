import AppKit
import Combine
import ProcessMemoryCore
import StatsCore

/// #3400: what the window of Process Lab is made of: the session, the kept list, the picker and the libraries. Nothing here is written
/// anywhere but the height of the kept list.
@MainActor
final class ProcessLabModel: ObservableObject {
    enum Sheet { case picker, add, saved, practice }
    typealias Libraries = @Sendable (ProcessLabChoice, _ number: UInt64) async -> PlaceLibraries?
    struct Field {
        weak var view: NSTextField?
        init(_ view: NSTextField) { self.view = view }
    }

    let session: ProcessLabSession, kept: KeptTableModel, picker: ProcessLabPicker, icons: ProcessIcons
    /// #3434
    let hand: ProcessLabHand
    /// #3444: the kept list as a file.
    let saved: ProcessLabSaved
    /// #3443
    let own: ProcessLabOwnNames
    /// #3485: who uses what in the loaded files.
    let uses: ProcessLabUses
    /// #3447
    let amount: ProcessLabAmount
    @Published private(set) var libraries: PlaceLibraries?
    // #3602: of the tab on screen. What a press does later goes to the tab that it was made in, not through these.
    var libraryText: String { get { session.shown.desk.libraryText } set { session.shown.desk.libraryText = newValue } }
    private(set) var libraryFault: LibraryRangeFault? { get { session.shown.desk.libraryFault } set { session.shown.desk.libraryFault = newValue } }
    private var libraryRange: (start: String, end: String)? { get { session.shown.desk.libraryRange } set { session.shown.desk.libraryRange = newValue } }
    private(set) var note: String? { get { session.shown.desk.note } set { session.shown.desk.note = newValue } }
    var chosen: IndexSet { get { session.shown.desk.chosen } set { session.shown.desk.chosen = newValue } }
    @Published private(set) var keptHeight: Double
    @Published private(set) var sheet: Sheet?
    /// #3603: the tab that is given a name now, and what VoiceOver is told of the searches that are not on screen.
    @Published var naming: ProcessLabTabNaming?
    var announceTab: (String) -> Void = { _ in }
    /// The fields of the panel, for the keys after a search.
    var fields: [ScanControl: Field] = [:]
    /// Set by the window.
    var showSheet: (Sheet) -> Void = { _ in }, hideSheet: () -> Void = {}
    /// #3428: opens the window of the loaded files.
    var showFiles: () -> Void = {}
    /// #3443: opens the window of the own names.
    var showNames: () -> Void = {}
    /// #3446: opens the window of the memory regions.
    var showRegions: () -> Void = {}
    /// #3445: opens the window of the bytes, at this address if there is one.
    var showBytes: (UInt64?) -> Void = { _ in }
    /// #3502: the picture from this address on; nil: where it was.
    var showPicture: (UInt64?) -> Void = { _ in }
    /// #3545: the same in the open window only, which stays where it is on screen. nil: it goes there, else why not.
    var showInOpenBytes: (UInt64) -> String? = { _ in ProcessLabScriptWords.noBytes }
    /// #3545: what the scripts of this window share.
    let scripts = ProcessLabScriptDesk()
    /// #3481: opens the window of the code, at this address if there is one.
    var showCode: (UInt64?) -> Void = { _ in }
    /// #3497: opens the window of the ways, for this address if there is one.
    var showWays: (UInt64?) -> Void = { _ in }
    /// #3450: those of the rows and of the search, and the sheet for the latter.
    let hotkeys: ProcessLabHotkeys
    var showHotkeys: () -> Void = {}
    /// #3503: opens the window of the own changes.
    var showChanges: () -> Void = {}
    /// #3546: opens the window for scripts.
    var showScripts: () -> Void = {}
    /// #3573: the own types of the settings, and their sheet.
    let types: ProcessLabOwnTypes
    var showTypes: () -> Void = {}
    /// #3530: the window of the texts in the memory.
    var showTexts: () -> Void = {}
    /// #3531
    let toldOfMemory = ProcessLabSaveMemoryTold()
    /// #3468: opens the small panel.
    var showSmallPanel: () -> Void = {}
    /// #3490: asks for a file and shows its bytes in a window of its own.
    var openFile: () -> Void = {}
    /// #3453: opens the window of structures, at these addresses or with them added.
    var showStructures: (_ addresses: [UInt64], _ adds: Bool) -> Void = { _, _ in }

    /// #3558
    let practice: ProcessLabPracticeStart

    private let readLibraries: Libraries, keepHeight: (Double) -> Void
    private var watches: Set<AnyCancellable> = [], reading: Task<Void, Never>?, copying: Task<Void, Never>?, libraryNumber: UInt64 = 0
    private var last = ProcessLabSession.State.none

    init(session: ProcessLabSession, picker: ProcessLabPicker, kept: KeptTableModel? = nil, icons: ProcessIcons = ProcessIcons(),
         libraries: @escaping Libraries = ProcessLabLibraries.live, keptHeight: Double? = nil, keepHeight: @escaping (Double) -> Void = { _ in },
         saved: ProcessLabSavedHands = ProcessLabSavedHands(), own: ProcessLabOwnNames? = nil,
         keys: ProcessLabKeyHands = .none, types: ProcessLabOwnTypes? = nil, practice: ProcessLabPracticeStart? = nil) {
        self.practice = practice ?? ProcessLabPracticeStart()
        (self.session, self.picker, self.icons, readLibraries, self.keepHeight) = (session, picker, icons, libraries, keepHeight)
        self.kept = kept ?? KeptTableModel(locale: session.locale)
        hand = ProcessLabHand(session, self.kept)
        hotkeys = ProcessLabHotkeys(session, self.kept, hand, keys)
        self.saved = ProcessLabSaved(self.kept, saved)
        self.own = own ?? ProcessLabOwnNames(session: session)
        amount = ProcessLabAmount(session)
        self.types = types ?? ProcessLabOwnTypes()
        uses = ProcessLabUses(session: session)
        self.keptHeight = keptHeight ?? ProcessLabSplit.usual
        (self.kept.hand, self.kept.hotkeys, self.kept.uses) = (hand, hotkeys, uses)
        self.types.join(self.kept)      // #3573
        self.kept.onTypes = { [weak self] in self?.readOwnTypes() }
        readOwnTypes()
        self.kept.onStructure = { [weak self] in self?.showStructures($0, $1) }
        hand.onResults = { [weak self] in self?.objectWillChange.send() }
        hand.sayOfResults = { [weak self] in self?.note = $0 }
        self.saved.program = { [weak session] in session?.program.map { KeptFileProgram(name: $0.name, bundleID: $0.bundleID) } }
        (self.saved.showSheet, self.saved.hideSheet) = ({ [weak self] in self?.open(.saved) }, { [weak self] in self?.close(.saved) })
        picker.onPick = { [weak self] in self?.pick($0) }
        picker.onLeave = { [weak self] in self?.close(.picker) }
        icons.onCome = { [weak self] in self?.objectWillChange.send() }
        session.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }.store(in: &watches)
        picker.$rows.sink { [weak self] in self?.session.programs($0.compactMap(\.choice)) }.store(in: &watches)
        session.$shown.map(\.$desk).switchToLatest().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &watches)
        Self.ends(session).sink { [weak self] _ in self?.giveKeysSoon() }.store(in: &watches)
        joinPractice()      // #3558
        session.onHiddenEnd = { [weak self] in self?.tellEnd(of: $0) }     // #3603
        session.$shown.dropFirst().sink { [weak self] in self?.fillFields(of: $0) }.store(in: &watches)
        beginOwnNames()
        self.saved.own = self.own       // #3454
        self.own.onEdit = { [weak saved = self.saved] in saved?.changed() }
    }

    /// #3601: the end of a search in the tab on screen. That of another one takes the keys from nobody.
    static func ends(_ session: ProcessLabSession) -> some Publisher<Int, Never> {
        session.$shown.map { $0.$panel.map(\.focusTurn).removeDuplicates().dropFirst() }.switchToLatest()
    }

    // MARK: the program

    /// The window can be seen. Hidden, nothing is read.
    var isVisible = false { didSet { if isVisible != oldValue {
        saved.isVisible = isVisible
        watchPrograms()
        own.set(.lab, isVisible: isVisible)
        amount.isSeen = isVisible
        session.pause.isVisible = isVisible     // #3451
        if isVisible { readOwnTypes() }     // another Prosper may have saved meanwhile
    } } }

    /// #3618: the saved starts in the window of the ways wait for the program, and can be seen. `last`: the session tells of a state before it has it.
    var waysWait = false { didSet { if waysWait != oldValue { watchPrograms(last) } } }

    /// The list is read while a person picks, and while the same program may start again.
    private func watchPrograms(_ state: ProcessLabSession.State? = nil) {
        picker.isSeen = waysWait || isVisible && (sheet == .picker || (state ?? session.state) == .over)
        picker.isListOpen = isVisible && sheet == .picker
        // #3511
        picker.offers.isSeen = isVisible && [.none, .over].contains(state ?? session.state)
    }

    /// #3511: nil too while the line above the button offers that same start.
    var openAgain: ProcessLabChoice? { session.openAgain.flatMap { $0.id == picker.offers.offer?.id ? nil : $0 } }

    private func pick(_ choice: ProcessLabChoice) {
        close(.picker)
        guard let old = session.program, old.path != choice.path else { return session.open(choice) }
        saved.asked(.program) { [weak session] in session?.open(choice) }
    }

    private func follow(_ state: ProcessLabSession.State) {
        let before = last
        last = state
        watchPrograms(state)
        if state == .opening || state == .none { forgetLibraries() }
        if state != .open {
            hand.forget()
            kept.onChoose = nil
        }
        hotkeys.follow(state)
        switch state {
        case .open:
            kept.setTarget(ProcessLabKeptSource(session))
            kept.onChoose = { [weak hand] in hand?.change($0, to: $1.value, locale: Locale(identifier: MemorySearch.locale)) }
            // `state` is told a moment before it stands there.
            DispatchQueue.main.async { [weak self] in self?.lookForLibraries() }
        case .over: if before == .open { kept.programEnded() } else { kept.setTarget(nil) }
        case .opening, .none: kept.setTarget(nil)
        }
    }

    /// The window is closed, or Prosper quits: then what the person changed stays as it is, and nothing waits.
    func close(isQuitting: Bool = false) {
        saved.leave()
        practice.stop()
        if let sheet { close(sheet) }
        own.close()
        uses.close()
        isVisible = false
        hotkeys.close { [session] in if isQuitting { session.close() } else { session.closeAfterWrites() } }
        picker.stop()
        reading?.cancel()
        kept.setTarget(nil)
    }

    // MARK: sheets

    func open(_ new: Sheet) {
        guard sheet == nil else { return }
        sheet = new
        if new == .picker { picker.search = "" }
        watchPrograms()
        showSheet(new)
    }
    func close(_ old: Sheet) {
        guard sheet == old else { return }
        sheet = nil
        if old == .picker { picker.search = "" }        // the programs for "Open Again" are those of its rows
        hideSheet()
        watchPrograms()
        // One that came while this was on.
        if old != .saved, saved.sheet != nil { open(.saved) }
    }

    // MARK: libraries

    private func forgetLibraries() {
        reading?.cancel()
        reading = nil
        if libraries != nil { libraries = nil }
        for tab in session.tabs { (tab.desk.libraryText, tab.desk.libraryFault, tab.desk.libraryRange) = ("", nil, nil) }
    }

    /// Once when the program is opened. A library that comes later is not known.
    private func lookForLibraries() {
        guard session.state == .open, let program = session.program else { return }
        libraryNumber += 1
        let number = libraryNumber, read = readLibraries
        reading = Task { [weak self] in
            let found = await read(program, number)
            guard !Task.isCancelled, let self, let found, session.program == program else { return }
            libraries = found
            kept.setLibraries(found)
        }
    }

    /// Each as it has to be typed, the program first.
    var libraryNames: [String] {
        guard let libraries else { return [] }
        let names = libraries.entries.compactMap { one -> String? in
            if one.isProgram { return one.name }
            guard case .library(.named(let name)) = libraries.place(of: one.start).base else { return nil }
            return name
        }
        let typed = libraryText.trimmingCharacters(in: .whitespacesAndNewlines), fitting = names.filter { $0.localizedCaseInsensitiveContains(typed) }
        return typed.isEmpty || names.contains(typed) ? names : fitting
    }

    func takeLibrary(_ name: String? = nil) {
        if let name { libraryText = name }
        guard session.panel.look(.start).isOn else { return }
        do throws(LibraryRangeFault) {
            let range = try ScanRange(library: libraryText, in: libraries ?? PlaceLibraries([], number: 0))
            let texts = (start: PlaceText.hex(range.start), end: PlaceText.hex(range.end))
            session.send(.start(texts.start))
            session.send(.end(texts.end))
            (libraryFault, libraryRange) = (nil, texts)
        } catch { libraryFault = error }
    }

    /// The range is still that of the library, and the pages leave its code out.
    var findsOnlyData: Bool {
        let fields = session.panel.fields
        return libraryRange.map { $0.start == fields.start && $0.end == fields.end } == true && fields.pages.writable == .must
    }

    func address(_ hit: ProcessLabHit) -> String { address(hit.at) }
    func address(_ at: UInt64) -> String {
        guard let place = libraries?.place(of: at), case .library = place.base else { return "0x" + PlaceText.hex(at) }
        return PlaceText.short(place)
    }

    // MARK: the hits

    // #3602: each of these takes the tab at the press: its hits, and its note when it is done. nil: the one on screen.

    /// Rows that one copy takes.
    static let mostCopied = 10_000

    /// Why the hits cannot go into the kept list; nil: they can.
    var whyNotKeep: String? {
        if let why = session.whyNotTake { return why }
        return chosen.isEmpty ? "Select results first." : nil
    }

    /// #3589: the types of one's own that the settings have, each time they may be others.
    private func readOwnTypes() { setOwnTypes(types.kept.types.all) }
    func setOwnTypes(_ types: [OwnType]) { session.setOwnTypes(types) }

    private func count(_ number: Int) -> String { number.formatted(.number.locale(session.locale)) }

    @discardableResult
    func copy(_ places: IndexSet, in tab: ProcessLabTab? = nil) -> Task<Void, Never>? {
        let tab = tab ?? session.shown
        guard !places.isEmpty, session.whyNotTake(tab) == nil else { return nil }
        let part = IndexSet(places.prefix(Self.mostCopied)), before = Pasteboard.general.changeCount
        copying?.cancel()       // the later copy of two is the one wanted
        let task = Task {
            guard let hits = await session.take(part, in: tab), !hits.isEmpty, !Task.isCancelled else { return }
            // Something else was copied meanwhile: that stays.
            guard Pasteboard.general.changeCount == before else { return }
            // Values of a program can be a password, so the clipboard says that nobody should keep them.
            PlainListController.put(hits.map { hit in
                let place = libraries?.place(of: hit.at)
                let address = place.map { if case .library = $0.base { true } else { false } } == true ? place.map { ProcessText.shown(PlaceText.whole($0)) } : nil
                return "\(address ?? hit.address)\t\(hit.now)"
            }, isSecret: true)
            tab.desk.note = hits.count < places.count ? "Copied \(count(hits.count)) of \(count(places.count))." : nil
        }
        copying = task
        return task
    }

    /// Into the kept list, with kind and form, as many as it still takes.
    @discardableResult
    func keep(_ places: IndexSet, as type: ValueType? = nil, in tab: ProcessLabTab? = nil) -> Task<Void, Never>? {
        guard !places.isEmpty else { return nil }
        let tab = tab ?? session.shown, whyNot = session.whyNotTake(tab)
        guard whyNot == nil else {
            tab.desk.note = whyNot
            return nil
        }
        let room = (kept.list.limits.rows - kept.list.count) / rowsOfOne(tab), isHex = tab.panel.fields.isHex
        guard room > 0 else {
            tab.desk.note = "The kept list is full: \(count(kept.list.limits.rows)) rows is the most."
            return nil
        }
        let part = IndexSet(places.prefix(room))
        return Task {
            guard let hits = await session.take(part, in: tab), !hits.isEmpty else { return }
            let lines = hits.compactMap { lines($0, as: type, isHex: isHex, in: tab) }
            guard !lines.isEmpty else { return tab.desk.note = whyNone(tab) }
            let rows = kept.add(lines.flatMap { $0 })
            guard !rows.isEmpty else { return }       // the kept list says why
            tab.desk.note = rows.count < places.count ? "Kept \(count(rows.count)) of \(count(places.count))." + (part.count < places.count ? " The kept list is full." : "") : "Kept \(count(rows.count))."
        }
    }

    // MARK: structures (#3453)

    /// The window takes no more addresses than it can compare.
    @discardableResult
    func structure(_ places: IndexSet, adds: Bool, in tab: ProcessLabTab? = nil) -> Task<Void, Never>? {
        let tab = tab ?? session.shown
        guard session.state == .open, session.whyNotTake(tab) == nil, !places.isEmpty else { return nil }
        let part = IndexSet(places.prefix(StructureCells.mostColumns))
        return Task {
            guard let hits = await session.take(part, in: tab), !hits.isEmpty else { return }
            showStructures(hits.map(\.at), adds)
        }
    }

    // MARK: changing them

    /// Why no value of a result can be typed over; nil: it can.
    var whyNotChange: String? { whyNotChange(session.shown) }
    private func whyNotChange(_ tab: ProcessLabTab) -> String? {
        guard session.state == .open else { return KeptTableWords.gone }
        if let why = session.whyNotTake(tab) { return why }
        switch tab.subject {
        case .number: if let own = tab.sought?.own, !own.canBeWritten { return OwnTypeWords.noWayBack }
        case .allNumbers, .together, .bits, .text, .bytes: return "Keep it first: its value can be changed in the list below."
        }
        return nil
    }

    /// Of one result that is on screen.
    func change(_ hit: ProcessLabHit, to text: String, in tab: ProcessLabTab? = nil) { change([hit], to: text, tab ?? session.shown) }

    private static let areOthers = "The results are others by now, so nothing was changed."
    /// All of these places get the text, or what it makes of their own values. #3529: `list`: the results that were on screen when a
    /// sheet was opened. Those of another program or search can be as many.
    @discardableResult
    func change(_ places: IndexSet, of list: Int? = nil, to text: String, in tab: ProcessLabTab? = nil) -> Task<Void, Never>? {
        guard !places.isEmpty else { return nil }
        let tab = tab ?? session.shown, whyNot = whyNotChange(tab)
        guard whyNot == nil else {
            tab.desk.note = whyNot
            return nil
        }
        let most = kept.list.limits.rows
        guard list.map({ $0 == tab.listTurn }) ?? true else {
            tab.desk.note = Self.areOthers
            return nil
        }
        guard places.count <= most else {
            tab.desk.note = "Select fewer results: \(count(most)) can be changed at once."
            return nil
        }
        return Task {
            guard let hits = await session.take(places, in: tab), hits.count == places.count else { return tab.desk.note = Self.areOthers }
            change(hits, to: text, tab)
        }
    }

    private func change(_ hits: [ProcessLabHit], to text: String, _ tab: ProcessLabTab) {
        let whyNot = whyNotChange(tab)
        guard whyNot == nil, case .number(let kind) = tab.subject else { return tab.desk.note = whyNot }
        hand.change(results: hits.map(\.at), kind, as: tab.sought?.own, isHex: tab.panel.fields.isHex, to: text) { [weak tab] in tab?.desk.note = $0 }
    }

    // MARK: the border, and the keys

    func move(kept height: Double, isDone: Bool) {
        if height != keptHeight { keptHeight = height }
        if isDone { keepHeight(height) }
    }

    /// After a search: into the field that the panel names, its text selected. Otherwise Return still searches (`key`).
    func giveKeysSoon() { DispatchQueue.main.async { [weak self] in self?.giveKeys() } }      // the panel is drawn first
    private func giveKeys() {
        guard let field = fields[session.panel.focus]?.view, let window = field.window else { return }
        window.makeFirstResponder(field)
    }

    /// false: there was nothing to cancel.
    func escape() -> Bool {
        if session.state == .opening {
            session.cancelOpening()
            return true
        }
        guard session.panel.look(.cancel).isOn else { return false }
        session.send(.cancel)
        return true
    }

    /// Those of the panel that work wherever the keys are. By its letter, not its key.
    func key(_ event: NSEvent) -> Bool {
        if saved.key(event) { return true }
        if keyOfOwnNames(event) || keyOfTabs(event) { return true }
        guard event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option] else { return false }
        let letter = event.typedWithoutOption ?? event.charactersIgnoringModifiers?.lowercased()
        if letter == "l", session.state == .open {
            if !event.isARepeat { showFiles() }
            return true
        }
        if letter == "r", session.state == .open {      // #3446
            if !event.isARepeat { showRegions() }
            return true
        }
        if letter == "b", session.state == .open {     // #3445
            if !event.isARepeat { showBytes(nil) }
            return true
        }
        if letter == "p", session.state == .open {      // #3451
            if !event.isARepeat { session.pressPause() }
            return true
        }
        let control: ScanControl
        switch letter {
        case "z": control = .undo
        case "n" where session.panel.look(.search).key == .optionCommandN: control = .search
        default: return false
        }
        if !event.isARepeat { session.send(control == .undo ? .undo : .search) }
        return true
    }
}

/// The values of the kept list, through the one tool there is.
final class ProcessLabKeptSource: KeptTableSource {
    @MainActor private weak var session: ProcessLabSession?
    @MainActor init(_ session: ProcessLabSession) { self.session = session }

    func read(_ pieces: [KeptReads.Piece]) async -> KeptTableAnswer {
        let spots = pieces.map { MemorySpot(address: $0.address, count: $0.size) }
        return await ask(spots).map(KeptTableAnswer.values) ?? .gone
    }
    @MainActor private func ask(_ spots: [MemorySpot]) async -> [[UInt8]?]? { await session?.values(spots) }
}

/// The height of the kept list, in points of the usual text size.
enum ProcessLabSplit {
    static let usual = 180.0, least = 110.0, leastHits = 150.0
    static func shown(_ height: Double, in all: Double) -> Double { max(min(height, all - leastHits), least) }
}

/// #3400: a place that is typed in. Its texts stay here.
@MainActor
final class ProcessLabAdd: ObservableObject {
    @Published var address = "" { didSet { if address != oldValue { isPressed = false } } }
    @Published var name = ""
    @Published var kind = Kind.number(.int32)
    /// #3590: of a text or a row of bytes.
    @Published var length = "\(KeptTextWindow.usualText)"
    @Published private(set) var isPressed = false
    private let model: ProcessLabModel
    init(_ model: ProcessLabModel) { self.model = model }

    /// #3590: a text typed by hand ends at a zero: how long it is there is not known.
    enum Kind: Hashable {
        case number(ValueType), text(TextForm), bytes, own(OwnType)
        var hasLength: Bool {
            switch self {
            case .text, .bytes: true
            case .number, .own: false
            }
        }
        @MainActor func title(_ locale: Locale) -> String {
            switch self {
            case .number(let type): ScanWords.name(type)
            case .text(let form): "Text, \(KeptTextWindow.name(form)), ends at a zero"
            case .bytes: "Row of bytes"
            case .own(let type): KeptTableWords.clean(KeptWords.kind(.ownType(type), locale: locale))
            }
        }
    }
    static let lengths: [Kind] = TextForm.allCases.map(Kind.text) + [.bytes]
    var own: [OwnType] { model.types.kept.types.all }
    var locale: Locale { model.kept.locale }
    private var keptKind: KeptKind? {
        switch kind {
        case .number(let type): .number(type)
        case .text(let form): KeptLength(typed: length).map { .text(form, $0, isEnded: true) }
        case .bytes: KeptLength(typed: length).map(KeptKind.bytes)
        case .own(let type): .ownType(type)
        }
    }
    /// What is wrong with the length; an empty field says nothing until Add was pressed.
    var lengthFault: String? { keptKind != nil || length.isEmpty && !isPressed ? nil : KeptWords.length(locale) }

    static let kinds = ValueShape.allCases.filter(\.isNumber).flatMap { shape in
        shape.type(withSign: true).isDecimal ? [shape.type(withSign: true)] : [shape.type(withSign: true), shape.type(withSign: false)]
    }
    private var read: Result<PlaceRead, PlaceRefusal> {
        do throws(PlaceRefusal) { return .success(try PlaceReader(libraries: model.libraries, hasParent: false).read(address)) } catch { return .failure(error) }
    }
    /// An empty field says nothing until Add was pressed.
    var refusal: PlaceRefusal? {
        guard case .failure(let refusal) = read, isPressed || refusal.reason != .empty else { return nil }
        return refusal
    }
    /// What was taken as a number is a library's name too.
    var quoted: String? { if case .success(let read) = read { read.quoted } else { nil } }

    func add() {
        isPressed = true
        guard case .success(let read) = read, let kind = keptKind else { return }
        _ = model.kept.add([KeptContent(name: name, data: KeptData(place: read.place, kind: kind))])
        model.close(.add)
    }
    func leave() { model.close(.add) }
}
