import AppKit
import ProcessMemoryCore

// #3444: the kept list as a file: saving, opening, adding, notes, and the copy for a fault.

/// What the list on screen has to do with a file.
struct ProcessLabDocument {
    /// The undo of the list can bring one back, so an answer about one finds it by this.
    let id: Int
    /// nil: not saved yet, or it came from a list of another program.
    var url: URL?
    var stamp: ProcessLabSavedStamp?
    /// As it was saved or opened. No value is in it.
    var clean: KeptFile
    /// #3454: the file has values in it, which the next plain saving leaves out.
    var hasValues = false
    /// #3454: the own names while another list is in the window, with their own undo. Nil: those in the window are its own.
    var names: ProcessLabOwnNames.Book?
}

@MainActor
final class ProcessLabSaved: ObservableObject {
    /// One at a time. `names`: an act on the own names has to end first.
    enum Work: Equatable { case opening(String), saving(String), adding(String), names }
    struct Adding {
        let plan: KeptMerge, name: String, names: OwnNamesPart
        /// Nil: nobody here has own names. `isOther`: see `KeptFile.hasOtherNames`.
        var own: OwnNamesMerge?, isOther = false
    }
    enum Sheet { case notes, adding(Adding), foreign(ProcessLabForeign) }

    @Published private(set) var work: Work?
    @Published private(set) var isEdited = false
    @Published private(set) var recents: [String]
    /// The sheet that is on, or that waits for another one to go.
    @Published private(set) var sheet: Sheet?
    @Published var areNotesFull = false
    private(set) var document = ProcessLabDocument(id: 0, clean: KeptFile(KeptList()))

    let kept: KeptTableModel
    private let hands: ProcessLabSavedHands
    /// Set by the model and the window.
    var program: () -> KeptFileProgram? = { nil }, window: () -> NSWindow? = { nil }
    var showSheet: () -> Void = {}, hideSheet: () -> Void = {}, onTitle: () -> Void = {}, closeWindow: () -> Void = {}
    /// #3454: the own names. Nil: the list keeps those of its file.
    var own: ProcessLabOwnNames?
    /// The text of the notes as it is typed.
    var typedNotes: () -> String? = { nil }

    /// Documents that the list's undo and redo bring back, the next one last.
    private var before: [ProcessLabDocument] = [], after: [ProcessLabDocument] = []
    private var lastID = 0, turn = 0, isOpening = false, isAsking = false, isOver = false, wasOffered = false, wasFull = false
    /// What waits for the end of `work`.
    private var afterWork: (() -> Void)?

    init(_ kept: KeptTableModel, _ hands: ProcessLabSavedHands = ProcessLabSavedHands()) {
        (self.kept, self.hands) = (kept, hands)
        recents = Array(hands.loadRecents().prefix(ProcessLabSavedHands.mostRecents))
        kept.onStep = { [weak self] in self?.stepped($0, back: $1) }
        kept.onFile = { [weak self] in self?.open($0) }
    }

    // MARK: what is on screen

    var name: String? { document.url.map(Self.name) }
    static func name(_ url: URL) -> String { ProcessText.shown(String(url.lastPathComponent.prefix(200))) }
    /// Of the window, which is called `plain` without a file.
    func title(_ plain: String) -> String { name.map { "\($0) \u{2013} \(plain)" } ?? plain }

    /// The list as a file would hold it now.
    private func now() -> KeptFile {
        var file = KeptFile(kept.list)
        own?.put(into: &file)
        return file
    }

    /// Also after each act on the own names.
    func changed() {
        guard !isOpening, !isOver else { return }
        let isNew = now() != document.clean
        if isNew != isEdited { isEdited = isNew }
        if isNew { keepLater() } else { dropCopy() }
        onTitle()
    }

    private func stepped(_ act: KeptAct, back: Bool?) {
        switch back {
        case nil:
            after = []
            // No more of them than the list has steps for.
            if act.kind == .open { before = (before + [leaving()]).suffix(max(1, kept.list.limits.steps)) }
        case true? where act.kind == .open:
            after.append(leaving())
            comes(before.popLast())
        case false? where act.kind == .open:
            before.append(leaving())
            comes(after.popLast())
        default: break
        }
        changed()
    }

    /// With its own names, whole.
    private func leaving() -> ProcessLabDocument {
        var old = document
        old.names = own?.book
        return old
    }
    private func comes(_ new: ProcessLabDocument?) {
        document = new ?? newDocument(nil, nil, KeptFile(KeptList()))
        if let names = document.names { own?.take(names) }
        document.names = nil
    }

    private func newDocument(_ url: URL?, _ stamp: ProcessLabSavedStamp?, _ clean: KeptFile) -> ProcessLabDocument {
        lastID += 1
        return ProcessLabDocument(id: lastID, url: url, stamp: stamp, clean: clean)
    }

    private func say(_ text: String) {
        kept.say(text)
        hands.announce(text)
    }

    // MARK: one after the other

    /// Once no act on the own names is under way: a file never gets half of them, and what they change is asked about.
    private func afterNames(_ then: @escaping () -> Void) {
        guard let own, own.isActing, work == nil else { return then() }
        turn += 1
        let mine = turn
        work = .names
        Task { [weak self] in
            await own.acted()
            guard let self, turn == mine, !isOver else { return }
            work = nil
            then()
            ended()
        }
    }
    private func ended() {
        guard work == nil, let next = afterWork else { return }
        afterWork = nil
        next()
    }

    // MARK: asking

    private func ask(_ question: ProcessLabSavedQuestion, _ then: @escaping (ProcessLabSavedQuestion.Answer) -> Void) {
        guard !isAsking, !isOver else { return }
        isAsking = true
        hands.ask(window(), question) { [weak self] answer in
            guard let self, isAsking else { return }
            isAsking = false
            if !isOver { then(answer) }
        }
    }

    /// Goes on at once when nothing would be lost.
    func asked(_ why: ProcessLabSavedQuestion.Why, _ then: @escaping () -> Void) {
        afterNames { [weak self] in self?.askedNow(why, then) }
    }
    private func askedNow(_ why: ProcessLabSavedQuestion.Why, _ then: @escaping () -> Void) {
        guard isEdited else { return then() }
        ask(.changes(why)) { [weak self] answer in
            switch answer {
            case .save: self?.save { self?.asked(why, then) }     // asks again when it was changed meanwhile
            case .dontSave:
                if why == .closing { self?.throwAway() }
                then()
            default: break
            }
        }
    }

    /// false: the window stays, and goes by itself once the person or the disk has answered.
    func mayClose() -> Bool {
        switch work {
        case .saving?, .names?:
            afterWork = { [weak self] in self?.close() }
            return false
        // Nothing of it is in the list yet.
        case .opening?, .adding?: cancel()
        case nil: break
        }
        if own?.isActing == true {
            afterNames { [weak self] in self?.close() }
            return false
        }
        guard isEdited else { return true }
        asked(.closing) { [weak self] in self?.closeWindow() }
        return false
    }

    private func close() {
        afterWork = nil
        if mayClose() { closeWindow() }
    }

    private func throwAway() {
        document = newDocument(document.url, document.stamp, now())
        changed()
    }

    // MARK: saving

    /// `then`: only when it is saved.
    func save(isAs: Bool = false, then: (() -> Void)? = nil) {
        guard work == nil, !isAsking, !isOver else { return }
        namesIn { [weak self] in self?.saveNow(isAs, then) }
    }

    /// The names are in, and the person knows what of them a save would drop. #3454: a no writes nothing.
    private func namesIn(_ then: @escaping () -> Void) {
        afterNames { [weak self] in
            guard let self else { return }
            guard let own, case .sayFirst(let words) = own.forFile else { return then() }
            let lines = own.unreadLines(4)
            ask(.unread(words, Array(lines.prefix(3)), isMore: lines.count > 3)) { answer in
                guard answer == .save else { return }
                own.unreadWasSeen()
                then()
            }
        }
    }

    private func saveNow(_ isAs: Bool, _ then: (() -> Void)?) {
        if let url = document.url, !isAs { return write(url, .none, over: document.stamp, isSure: false, then) }
        let name = document.url?.deletingPathExtension().lastPathComponent ?? program()?.name ?? kept.list.frame.program?.name ?? "List"
        isAsking = true
        hands.askWhere(window(), Self.fileName(name)) { [weak self] answer in
            guard let self, isAsking else { return }
            isAsking = false
            guard !isOver, let answer else { return }
            // macOS has asked already whether a file that is there may go.
            // The window of the names was free meanwhile.
            namesIn { [weak self] in self?.write(answer.url, answer.values, over: nil, isSure: true, then) }
        }
    }

    /// Of a program's name, which can hold anything.
    static func fileName(_ name: String) -> String {
        let shown = ProcessText.shown(name).replacing("/", with: "-").replacing(":", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        let part = String(shown.drop { $0 == "." }.prefix(80))
        return (part.isEmpty ? "List" : part) + "." + SavedListFile.ending
    }

    private func write(_ url: URL, _ values: KeptFileValues, over stamp: ProcessLabSavedStamp?, isSure: Bool, _ then: (() -> Void)?) {
        guard work == nil else { return }
        var file = KeptFile(kept.list, program: program(), values: values), clean = KeptFile(kept.list)
        let names = own?.put(into: &file, isSaving: true)
        own?.put(into: &clean, isSaving: true)
        let id = document.id, name = Self.name(url), put = hands.write
        let hasValues = !file.values.isEmpty, losesValues = document.hasValues && !hasValues && url == document.url
        work = .saving(name)
        Task { [weak self, file, clean] in
            let end = await ProcessDetailWork.files { () -> ProcessLabSavedEnd in
                if !isSure {
                    let there = ProcessLabSavedStamp(url)
                    if there != stamp { return .other(isGone: there == nil) }
                }
                if let fault = put(file, url) { return .failed(fault) }
                return .done(ProcessLabSavedStamp(url))
            }
            guard let self, !isOver else { return }
            work = nil
            switch end {
            case .done(let new):
                if let names, document.id == id { own?.wasSaved(names) }
                settle(id) { (document: inout ProcessLabDocument) in
                    (document.url, document.stamp, document.clean, document.hasValues) = (url, new, clean, hasValues)
                    if let names { document.names?.file.wasSaved(names) }
                }
                remember(url)
                changed()
                say("Saved \u{201C}\(name)\u{201D}" + (losesValues ? ", without the values that were in it." : "."))
                then?()
            case .failed(let fault): say("\u{201C}\(name)\u{201D} was not saved. " + KeptWords.file(fault, locale: kept.locale))
            case .other(let isGone):
                ask(.otherFile(name: name, isGone: isGone)) { [weak self] answer in
                    switch answer {
                    case .save: self?.namesIn { self?.write(url, values, over: nil, isSure: true, then) }
                    case .saveAs: self?.save(isAs: true, then: then)
                    default: break
                    }
                }
            }
            ended()
        }
    }

    /// The undo can have brought another one to the front meanwhile.
    private func settle(_ id: Int, _ change: (inout ProcessLabDocument) -> Void) {
        if document.id == id { return change(&document) }
        for at in before.indices where before[at].id == id { change(&before[at]) }
        for at in after.indices where after[at].id == id { change(&after[at]) }
    }

    // MARK: opening and adding

    func open(_ url: URL? = nil) {
        guard work == nil, !isAsking, sheet == nil, !isOver else { return }
        asked(.opening) { [weak self] in self?.choose(url, isAdding: false) }
    }

    /// Changes nothing that is there without a question.
    func add(_ url: URL? = nil) {
        guard work == nil, !isAsking, sheet == nil, !isOver else { return }
        afterNames { [weak self] in self?.choose(url, isAdding: true) }
    }

    private func choose(_ url: URL?, isAdding: Bool) {
        if let url { return read(url, isAdding) }
        guard !isAsking else { return }
        isAsking = true
        hands.askWhich(window(), isAdding) { [weak self] url in
            guard let self, isAsking else { return }
            isAsking = false
            if !isOver, let url { read(url, isAdding) }
        }
    }

    /// The names are made with the list, beside the main thread: both come in the same moment.
    private func read(_ url: URL, _ isAdding: Bool) {
        guard work == nil, sheet == nil else { return }
        turn += 1
        let mine = turn, name = Self.name(url), locale = kept.locale, first = own?.reserve() ?? 0
        work = .opening(name)
        Task { [weak self] in
            // Taken first: what comes while it is read makes the next saving ask.
            let (stamp, found, book) = await ProcessDetailWork.files { () -> (ProcessLabSavedStamp?, ProcessLabSavedRead, ProcessLabOwnNames.Book?) in
                let stamp = ProcessLabSavedStamp(url), found = ProcessLabSavedRead(url, locale)
                guard !isAdding, case .ours(let file) = found else { return (stamp, found, nil) }
                return (stamp, found, ProcessLabOwnNames.Book(file, first: first))
            }
            guard let self, turn == mine, !isOver else { return }
            work = nil
            switch found {
            case .refused(let why, let isGone):
                if isGone { forget(url) }
                say("\u{201C}\(name)\u{201D} was not opened. " + why)
            case .ours(let file):
                if isAdding { plan(file, name, url) } else { open(file, book, name, url, stamp) }
            case .foreign(let rows, let lines, let problem):
                show(.foreign(ProcessLabForeign(rows, lines: lines, problem: problem, name: name, url: url, isAdding: isAdding,
                                                mine: isAdding ? kept.list.frame.notes.utf8.count : 0, locale: locale)))
            }
            ended()
        }
    }

    /// The answer that is still to come is passed over. Saving is not cancelled: it ends whole or not at all.
    func cancel() {
        guard work != nil else { return }
        if case .saving? = work { return }
        turn += 1
        (work, afterWork) = (nil, nil)
        if case .foreign(let foreign)? = sheet { foreign.take(false) }
    }

    /// `url` nil: the next saving asks where.
    @discardableResult
    private func open(_ file: KeptFile, _ book: ProcessLabOwnNames.Book?, _ name: String, _ url: URL?, _ stamp: ProcessLabSavedStamp?, isLeft: Bool = false) -> Bool {
        isOpening = true
        let isDone = kept.open(file)
        isOpening = false
        guard isDone else { return false }
        if let book { own?.take(book) }
        document = newDocument(url, stamp, isLeft ? KeptFile(KeptList()) : now())
        document.hasValues = !file.values.isEmpty
        if let url { remember(url) }
        changed()
        say("Opened \u{201C}\(name)\u{201D}: " + ProcessLabSavedWords.came(file, locale: kept.locale))
        return true
    }

    private func plan(_ file: KeptFile, _ name: String, _ url: URL?) {
        var adding: Adding
        do throws(KeptRefusal) { adding = Adding(plan: try kept.list.merged(with: file), name: name, names: file.frame.names, isOther: file.hasOtherNames) } catch {
            return notAdded(name, KeptWords.refusal(error, locale: kept.locale))
        }
        guard let own else {
            if let url { remember(url) }
            return show(.adding(adding))
        }
        turn += 1
        let mine = turn
        work = .adding(name)
        Task { [weak self] in
            let plan = await own.merged(with: file.frame.names)
            guard let self, turn == mine, !isOver else { return }
            work = nil
            switch plan {
            case .success(let plan):
                if let url { remember(url) }
                adding.own = plan
                show(.adding(adding))
            case .failure(let why): notAdded(name, OwnNamesWords.refusal(why, locale: kept.locale))
            }
            ended()
        }
    }
    private func notAdded(_ name: String, _ why: String) { say("\u{201C}\(name)\u{201D} was not added. " + why) }

    // MARK: sheets

    private func show(_ new: Sheet) {
        sheet = new
        showSheet()
    }
    /// Seam: a sheet by itself.
    func showForTest(_ new: Sheet) { sheet = new }
    func closeSheet() {
        guard sheet != nil else { return }
        if case .foreign? = sheet { cancel() }      // what was being taken
        sheet = nil
        areNotesFull = false
        hideSheet()
    }

    /// `names`: for all own names that are there with another place. The rows and the names come in the same moment, or neither.
    func take(_ adding: Adding, _ choice: KeptMerge.Choice, names: OwnNamesMerge.Choice = .mine) {
        guard work == nil, !isOver else { return }
        closeSheet()
        guard let own, let plan = adding.own else {
            if kept.merge(adding.plan, choice) { added(adding) }
            return
        }
        turn += 1
        let mine = turn
        work = .adding(adding.name)
        Task { [weak self] in
            var isIn: Bool?
            let why = await own.merge(plan, unread: adding.names.unread, isOther: adding.isOther, names) {
                guard let self, self.turn == mine, !self.isOver else { return false }
                self.isOpening = true
                defer { self.isOpening = false }
                let isDone = self.kept.merge(adding.plan, choice)
                isIn = isDone
                return isDone
            }
            guard let self, turn == mine, !isOver else { return }
            work = nil
            // The list says itself why it did not take it.
            if isIn == true { added(adding) } else if isIn == nil, let why { notAdded(adding.name, OwnNamesWords.refusal(why, locale: kept.locale)) }
            ended()
        }
    }
    private func added(_ adding: Adding) {
        changed()
        say("Added \u{201C}\(adding.name)\u{201D}: " + ProcessLabSavedWords.plan(adding.plan, locale: kept.locale).joined(separator: ", ") + ".")
    }

    /// Tried off the main thread first. When it cannot be, the sheet stays and says why, and nothing has changed.
    func take(_ foreign: ProcessLabForeign) {
        guard case .foreign(let now)? = sheet, now === foreign, foreign.canTake, work == nil, !isOver else { return }
        turn += 1
        let mine = turn, order = foreign.order(foreign.isAdding ? kept.list : nil), first = own?.reserve() ?? 0
        work = .opening(foreign.name)
        foreign.take(true)
        Task { [weak self] in
            let (made, book) = await ProcessDetailWork.files { () -> (Result<KeptFile, KeptRefusal>, ProcessLabOwnNames.Book?) in
                let made = order.file()
                return (made, (try? made.get()).map { ProcessLabOwnNames.Book($0, first: first) })
            }
            guard let self, turn == mine, !isOver else { return }
            work = nil
            switch made {
            case .failure(let refusal): foreign.take(false, problem: KeptWords.refusal(refusal, locale: kept.locale))
            case .success(let file):
                closeSheet()
                // Never saved over: it is a file of another kind.
                if foreign.isAdding { plan(file, foreign.name, foreign.url) } else if open(file, book, foreign.name, nil, nil) { remember(foreign.url) }
            }
            ended()
        }
    }

    func editNotes() {
        guard sheet == nil, !isAsking, !isOver else { return }
        show(.notes)
    }
    func takeNotes() {
        guard case .notes? = sheet else { return }
        let text = typedNotes()
        if let text, text != kept.list.frame.notes, !kept.setNotes(text) { return }
        closeSheet()
    }

    func clear() {
        guard sheet == nil, !isAsking, work == nil else { return }
        kept.clear()
    }

    // MARK: recent files

    private func remember(_ url: URL) {
        let path = url.standardizedFileURL.path
        keep(recents: [path] + recents.filter { $0 != path })
    }
    private func forget(_ url: URL) { keep(recents: recents.filter { $0 != url.standardizedFileURL.path }) }
    func forgetRecents() { keep(recents: []) }
    private func keep(recents new: [String]) {
        let new = Array(new.prefix(ProcessLabSavedHands.mostRecents))
        guard new != recents else { return }
        recents = new
        hands.saveRecents(new)
    }

    // MARK: the copy for a fault

    /// The window can be seen. Hidden, no clock runs.
    var isVisible = false {
        didSet {
            guard isVisible != oldValue, !isVisible, stopClock != nil else { return }
            keepNow()
        }
    }
    private var stopClock: (() -> Void)?
    /// What the copy holds. nil: there is none of this list.
    private var copy: KeptFile?

    private func keepLater() {
        guard hands.copy != nil, stopClock == nil else { return }
        guard isVisible else { return keepNow() }
        stopClock = hands.later(ProcessLabSavedHands.pause) { [weak self] in self?.keepNow() }
    }

    private func keepNow() {
        stopClock?()
        stopClock = nil
        let file = now()
        guard let place = hands.copy, isEdited, file != copy else { return }
        copy = file
        place.keep(file) { [weak self] kept in if kept != .done { Task { @MainActor in self?.notKept(kept) } } }
    }
    /// Said once for each window.
    private func notKept(_ why: ProcessLabSavedCopy.Kept) {
        guard !wasFull, !isOver else { return }
        wasFull = true
        guard why == .tooMany else { return say("No copy of this list could be kept in case of a fault. Save the list to be sure of it.") }
        say("No copy of this list is kept in case of a fault: too many lists that were not saved wait for an answer. Prosper asks about them when this window is opened again.")
    }

    /// Only one of this list: one that was not answered for stays.
    private func dropCopy() {
        stopClock?()
        stopClock = nil
        guard copy != nil else { return }
        copy = nil
        hands.copy?.drop()
    }

    /// Once for each window: a list that an earlier one could not save.
    func offer() {
        guard let place = hands.copy, !wasOffered else { return }
        wasOffered = true
        offer(place, [])
    }

    /// The oldest first, and the next one once that is deleted or cannot be read. One that gets no answer stays (#3454).
    private func offer(_ place: ProcessLabSavedCopy, _ asked: Set<UInt64>) {
        Task { [weak self] in
            let left = await place.left().first { !asked.contains($0.node) }
            guard let left, let self, copy == nil, work == nil, !isOver else { return }
            ask(.left) { [weak self] answer in
                switch answer {
                case .open: self?.openCopy(place, left, asked)
                case .delete:
                    place.drop(left)
                    self?.offer(place, asked.union([left.node]))
                default: break
                }
            }
        }
    }

    private func openCopy(_ place: ProcessLabSavedCopy, _ left: ProcessLabSavedCopy.Left, _ asked: Set<UInt64>) {
        // The window of the names was free while it was asked: what was done there stays, and so does the copy.
        guard work == nil, !isEdited, own?.isActing != true else { return say("The list was not opened, and its copy stays: something was changed here meanwhile.") }
        turn += 1
        let mine = turn, name = "List that was not saved", locale = kept.locale, first = own?.reserve() ?? 0
        work = .opening(name)
        Task { [weak self] in
            let found = await place.read(left) { ($0, ProcessLabOwnNames.Book($0, first: first)) }
            guard let self, turn == mine, !isOver else { return }
            work = nil
            switch found {
            case .success(let (file, book)):
                copy = file
                if open(file, book, name, nil, nil, isLeft: true) { place.take(left, file) } else { copy = nil }
            case .failure(let fault):
                say("The list was not opened, and its copy stays. " + KeptWords.file(fault, locale: locale))
                offer(place, asked.union([left.node]))
            }
            ended()
        }
    }

    /// The window is gone, or Prosper quits: a list that nobody was asked about is offered the next time.
    func leave() {
        guard !isOver else { return }
        turn += 1
        keepNow()
        isOver = true
        (work, sheet, afterWork) = (nil, nil, nil)
        hands.copy?.finish()
    }
}
