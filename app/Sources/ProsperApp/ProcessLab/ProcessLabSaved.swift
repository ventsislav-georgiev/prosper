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
}

@MainActor
final class ProcessLabSaved: ObservableObject {
    enum Work: Equatable { case opening(String), saving(String) }
    struct Adding { let plan: KeptMerge, name: String, names: OwnNamesPart }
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
    /// #3443: the own names as their window has them, and where those of a file go.
    var namesToSave: () -> OwnNamesPart? = { nil }, namesOpened: (OwnNamesPart, _ isAdded: Bool) -> Void = { _, _ in }
    /// The text of the notes as it is typed.
    var typedNotes: () -> String? = { nil }

    /// Documents that the list's undo and redo bring back, the next one last.
    private var before: [ProcessLabDocument] = [], after: [ProcessLabDocument] = []
    private var lastID = 0, turn = 0, isOpening = false, isAsking = false, isOver = false, wasOffered = false
    private var afterSaving: (() -> Void)?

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
    private func now(_ values: KeptFileValues = .none, _ program: KeptFileProgram? = nil) -> KeptFile {
        var file = KeptFile(kept.list, program: program, values: values)
        if let names = namesToSave() { file.take(names) }
        return file
    }

    /// Also for the window of the own names, after each change of theirs.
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
            if act.kind == .open { before.append(document) }
        case true? where act.kind == .open:
            after.append(document)
            document = before.popLast() ?? newDocument(nil, nil, KeptFile(KeptList()))
        case false? where act.kind == .open:
            before.append(document)
            document = after.popLast() ?? newDocument(nil, nil, KeptFile(KeptList()))
        default: break
        }
        changed()
    }

    private func newDocument(_ url: URL?, _ stamp: ProcessLabSavedStamp?, _ clean: KeptFile) -> ProcessLabDocument {
        lastID += 1
        return ProcessLabDocument(id: lastID, url: url, stamp: stamp, clean: clean)
    }

    private func say(_ text: String) {
        kept.say(text)
        hands.announce(text)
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
        case .saving?:
            afterSaving = { [weak self] in if self?.mayClose() == true { self?.closeWindow() } }
            return false
        case .opening?: cancel()
        case nil: break
        }
        guard isEdited else { return true }
        asked(.closing) { [weak self] in self?.closeWindow() }
        return false
    }

    private func throwAway() {
        document = newDocument(document.url, document.stamp, now())
        changed()
    }

    // MARK: saving

    /// `then`: only when it is saved.
    func save(isAs: Bool = false, then: (() -> Void)? = nil) {
        guard work == nil, !isAsking, !isOver else { return }
        if let url = document.url, !isAs { return write(url, .none, over: document.stamp, isSure: false, then) }
        let name = document.url?.deletingPathExtension().lastPathComponent ?? program()?.name ?? kept.list.frame.program?.name ?? "List"
        isAsking = true
        hands.askWhere(window(), Self.fileName(name)) { [weak self] answer in
            guard let self, isAsking else { return }
            isAsking = false
            guard !isOver, let answer else { return }
            // macOS has asked already whether a file that is there may go.
            write(answer.url, answer.values, over: nil, isSure: true, then)
        }
    }

    /// Of a program's name, which can hold anything.
    static func fileName(_ name: String) -> String {
        let shown = ProcessText.shown(name).replacing("/", with: "-").replacing(":", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        let part = String(shown.drop { $0 == "." }.prefix(80))
        return (part.isEmpty ? "List" : part) + "." + SavedListFile.ending
    }

    private func write(_ url: URL, _ values: KeptFileValues, over stamp: ProcessLabSavedStamp?, isSure: Bool, _ then: (() -> Void)?) {
        let file = now(values, program()), clean = now(), id = document.id, name = Self.name(url), put = hands.write
        work = .saving(name)
        Task { [weak self] in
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
                settle(id) { (document: inout ProcessLabDocument) in (document.url, document.stamp, document.clean) = (url, new, clean) }
                remember(url)
                changed()
                say("Saved \u{201C}\(name)\u{201D}.")
                then?()
            case .failed(let fault): say("\u{201C}\(name)\u{201D} was not saved. " + KeptWords.file(fault, locale: kept.locale))
            case .other(let isGone):
                ask(.otherFile(name: name, isGone: isGone)) { [weak self] answer in
                    switch answer {
                    case .save: self?.write(url, values, over: nil, isSure: true, then)
                    case .saveAs: self?.save(isAs: true, then: then)
                    default: break
                    }
                }
            }
            let next = afterSaving
            afterSaving = nil
            next?()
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
        choose(url, isAdding: true)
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

    private func read(_ url: URL, _ isAdding: Bool) {
        guard work == nil else { return }
        turn += 1
        let mine = turn, name = Self.name(url), locale = kept.locale
        work = .opening(name)
        Task { [weak self] in
            // Taken first: what comes while it is read makes the next saving ask.
            let (stamp, found) = await ProcessDetailWork.files { (ProcessLabSavedStamp(url), ProcessLabSavedRead(url, locale)) }
            guard let self, turn == mine, !isOver else { return }
            work = nil
            switch found {
            case .refused(let why, let isGone):
                if isGone { forget(url) }
                say("\u{201C}\(name)\u{201D} was not opened. " + why)
            case .ours(let file):
                if isAdding { plan(file, name, url) } else { open(file, name, url, stamp) }
            case .foreign(let rows, let lines, let problem):
                show(.foreign(ProcessLabForeign(rows, lines: lines, problem: problem, name: name, url: url, isAdding: isAdding,
                                                mine: isAdding ? kept.list.frame.notes.utf8.count : 0, locale: locale)))
            }
        }
    }

    /// The answer that is still to come is passed over. Saving is not cancelled: it ends whole or not at all.
    func cancel() {
        guard case .opening? = work else { return }
        turn += 1
        work = nil
        if case .foreign(let foreign)? = sheet { foreign.take(false) }
    }

    /// `url` nil: the next saving asks where.
    @discardableResult
    private func open(_ file: KeptFile, _ name: String, _ url: URL?, _ stamp: ProcessLabSavedStamp?, isLeft: Bool = false) -> Bool {
        isOpening = true
        let isDone = kept.open(file)
        isOpening = false
        guard isDone else { return false }
        namesOpened(file.frame.names, false)
        document = newDocument(url, stamp, isLeft ? KeptFile(KeptList()) : now())
        if let url { remember(url) }
        changed()
        say("Opened \u{201C}\(name)\u{201D}: " + ProcessLabSavedWords.came(file, locale: kept.locale))
        return true
    }

    private func plan(_ file: KeptFile, _ name: String, _ url: URL?) {
        do throws(KeptRefusal) {
            let plan = try kept.list.merged(with: file)
            if let url { remember(url) }
            show(.adding(Adding(plan: plan, name: name, names: file.frame.names)))
        } catch { say("\u{201C}\(name)\u{201D} was not added. " + KeptWords.refusal(error, locale: kept.locale)) }
    }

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

    func take(_ adding: Adding, _ choice: KeptMerge.Choice) {
        closeSheet()
        guard kept.merge(adding.plan, choice) else { return }
        namesOpened(adding.names, true)
        changed()
        say("Added \u{201C}\(adding.name)\u{201D}: " + ProcessLabSavedWords.plan(adding.plan, locale: kept.locale).joined(separator: ", ") + ".")
    }

    /// Tried off the main thread first. When it cannot be, the sheet stays and says why, and nothing has changed.
    func take(_ foreign: ProcessLabForeign) {
        guard case .foreign(let now)? = sheet, now === foreign, foreign.canTake, work == nil, !isOver else { return }
        turn += 1
        let mine = turn, order = foreign.order(foreign.isAdding ? kept.list : nil)
        work = .opening(foreign.name)
        foreign.take(true)
        Task { [weak self] in
            let made = await ProcessDetailWork.files { order.file() }
            guard let self, turn == mine, !isOver else { return }
            work = nil
            switch made {
            case .failure(let refusal): foreign.take(false, problem: KeptWords.refusal(refusal, locale: kept.locale))
            case .success(let file):
                closeSheet()
                // Never saved over: it is a file of another kind.
                if foreign.isAdding { plan(file, foreign.name, foreign.url) } else if open(file, foreign.name, nil, nil) { remember(foreign.url) }
            }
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
        place.keep(file)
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
        Task { [weak self] in
            guard await place.isThere(), let self, copy == nil else { return }
            ask(.left) { [weak self] answer in
                switch answer {
                case .open: self?.openCopy(place)
                case .delete: place.drop()
                default: break
                }
            }
        }
    }

    private func openCopy(_ place: ProcessLabSavedCopy) {
        turn += 1
        let mine = turn, name = "List that was not saved", locale = kept.locale
        work = .opening(name)
        Task { [weak self] in
            let found = await place.read()
            guard let self, turn == mine, !isOver else { return }
            work = nil
            switch found {
            case .success(let file):
                copy = file
                if !open(file, name, nil, nil, isLeft: true) { copy = nil }
            case .failure(let fault): say("The list was not opened. " + KeptWords.file(fault, locale: locale))
            }
        }
    }

    /// The window is gone, or Prosper quits: a list that nobody was asked about is offered the next time.
    func leave() {
        guard !isOver else { return }
        turn += 1
        keepNow()
        isOver = true
        (work, sheet) = (nil, nil)
        hands.copy?.finish()
    }
}
