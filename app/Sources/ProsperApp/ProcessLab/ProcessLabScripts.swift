import AppKit
import Combine
import ProcessMemoryCore
import ProsperClipboard
import ProsperEngineKernel

/// #3546: one script of the list: its text, its file, and its own runner with its output. It lives as long as the window.
@MainActor
final class ProcessLabScriptsItem: Identifiable {
    let id = UUID()
    fileprivate(set) var name: String
    let text: ProcessLabScriptsText
    let runner: ProcessLabScriptRunner
    /// As it was read or saved last. nil: it has no file yet.
    fileprivate(set) var stamp: ProcessLabSavedStamp?
    /// It was read, or is new. What could not be read is never saved.
    fileprivate(set) var isRead = false
    fileprivate(set) var isEdited = false { didSet { onEdited() } }
    fileprivate var onEdited: () -> Void = {}
    /// Why it was not read or not saved.
    fileprivate(set) var problem: ProcessLabScriptsFault?
    /// Why the last press of Run did nothing.
    fileprivate(set) var whyNot: String?
    /// #3592: what became of the last press that took back what it wrote; and one that is under way.
    fileprivate(set) var backWords: String?
    fileprivate(set) var isTakingBack = false
    /// How many places its newest run wrote that can be taken back.
    var written: Int { runner.way?.count ?? 0 }
    /// Something was printed, or it ended, while nobody looked at it.
    fileprivate(set) var hasNews = false
    fileprivate var ranVersion = -1
    fileprivate var seen: (state: ProcessLabScriptState, isSearching: Bool, bytes: Int, gone: Int) = (.off, false, 0, 0)
    fileprivate var pending: (() -> Void)?
    fileprivate var hearing: AnyCancellable?
    fileprivate var isTold = false
    fileprivate var toldMark: Int?
    /// Signs of its text that cannot be seen, as it was when it was looked at last: that text is `lookedAt`.
    fileprivate(set) var unseen: ProcessLabScriptsUnseen?
    fileprivate var lookedAt = -1
    /// For the views: where each was left.
    var selection = NSRange(location: 0, length: 0), top = 0.0
    var outputFollows = true, outputTop = 0

    fileprivate init(name: String, runner: ProcessLabScriptRunner) {
        (self.name, self.runner) = (name, runner)
        text = ProcessLabScriptsText(calls: runner.calls)
    }

    /// The save that waits does not come.
    fileprivate func breakOff() {
        pending?()
        pending = nil
    }

    var state: ProcessLabScriptState { runner.state }
    /// #3611: it stands at a search.
    var isSearching: Bool { (state == .running || state == .waiting) && runner.isSearching }
    /// What it does, in words.
    var doing: String { isSearching ? "Searching" : ProcessLabScripts.words(state) }
    /// The state in words. An error stands in the line that has the mark; one whose line was changed stands in none.
    var words: String {
        fault.map { ProcessLabScripts.words(.failed(ProcessLabScriptFault(line: faultAt, sentence: $0.sentence))) } ?? doing
    }
    /// The run goes on with the text it began with.
    var isOfTextBefore: Bool { state.isActive && text.version != ranVersion }
    /// Changed outside of this window, or gone: the person has to choose.
    var outside: Bool? { if case .other(let isGone) = problem { isGone } else { nil } }

    /// The line of the error, when the text is still the one that ran.
    var fault: ProcessLabScriptFault? { if case .failed(let fault) = state { fault } else { nil } }
    /// Where that line is now; nil once it was changed. The state, the output and its copy all say this one.
    private var faultAt: Int? { text.marked.map { $0 + 1 } }
    /// What stands below the last line: it can hold text of the script and of the program, so it is cleaned as the lines are.
    var faultLine: String? {
        fault.map { fault in ProcessLabScripts.shown((faultAt.map { "Line \($0): " } ?? "") + fault.sentence, keepsSpaces: false) }
    }
}

/// A printed form has no text of a script and nothing of its output.
extension ProcessLabScriptsItem: CustomStringConvertible, CustomReflectable {
    nonisolated var description: String { "a script" }
    nonisolated var customMirror: Mirror { Mirror(self, children: []) }
}

/// What is kept of the window, besides its place. Of a script only the name of its file.
struct ProcessLabScriptsKept: Equatable {
    static let shares = 0.2...0.85, sizes = 9.0...28.0
    var share = 0.65, isHelpOpen = true, size = 12.0, chosen = ""

    init() {}
    /// From the settings of this Mac, where anything may stand.
    init(_ stored: [String: Any]) {
        func number(_ key: String, _ range: ClosedRange<Double>) -> Double? {
            (stored[key] as? Double).flatMap { $0.isFinite ? min(max($0, range.lowerBound), range.upperBound) : nil }
        }
        share = number("share", Self.shares) ?? share
        size = number("size", Self.sizes) ?? size
        isHelpOpen = stored["help"] as? Bool ?? isHelpOpen
        chosen = stored["chosen"] as? String ?? chosen
    }
    var stored: [String: Any] { ["share": share, "size": size, "help": isHelpOpen, "chosen": chosen] }
}

/// The scripts of the person and what the window shows of them. Nothing here starts one but `run`, which only a press calls.
@MainActor
final class ProcessLabScripts: ObservableObject {
    /// Seconds after the last letter.
    static let pause = 1.0

    private(set) var items: [ProcessLabScriptsItem] = []
    private(set) var chosen: ProcessLabScriptsItem?
    /// Goes up when a row of the list, the state or the output looks different.
    @Published private(set) var turn = 0
    @Published var isRenaming = false
    @Published var help = ""
    @Published private(set) var kept: ProcessLabScriptsKept
    /// Why the folder was not read, or an act of the list was not done.
    @Published private(set) var problem: String?
    /// Brings a deleted script back; its steps end with the window.
    let undo = UndoManager()
    /// The last one deleted that is not back.
    @Published private(set) var deleted: [ProcessLabScriptsItem] = []
    let calls: [ProcessLabScriptCall]
    /// On screen: nothing is drawn and no file is looked at while it is false.
    var isVisible = false { didSet { if isVisible != oldValue { look() } } }
    /// It has the keys: what is printed now is seen.
    var isInFront = false { didSet { if isInFront != oldValue { look() } } }

    // Set by the views.
    var onShowText: (ProcessLabScriptsItem?) -> Void = { _ in }
    var onOutput: () -> Void = {}
    var insert: (String) -> Void = { _ in }, goTo: (Int) -> Void = { _ in }, focusText: () -> Void = {}

    private let folder: ProcessLabScriptsFolder?
    private let makeRunner: ([ProcessLabScriptCall]) -> ProcessLabScriptRunner
    private let later: (Double, @escaping @MainActor () -> Void) -> () -> Void
    private let onKeep: (ProcessLabScriptsKept) -> Void
    private let copyText: (String) -> Void
    private var wasOpen = false
    private static let closeOnce = "This script is not saved. Close once more to lose what you typed."
    /// The sentence stands there: the next press closes.
    private var isWarned: Bool { problem == Self.closeOnce }

    init(folder: ProcessLabScriptsFolder?, calls: [ProcessLabScriptCall] = ProcessLabScriptCall.basic, kept: ProcessLabScriptsKept = .init(),
         keep: @escaping (ProcessLabScriptsKept) -> Void = { _ in },
         makeRunner: @escaping ([ProcessLabScriptCall]) -> ProcessLabScriptRunner = { ProcessLabScriptRunner(calls: $0) },
         later: @escaping (Double, @escaping @MainActor () -> Void) -> () -> Void = ProcessLabSavedHands().later,
         copyText: @escaping (String) -> Void) {
        (self.folder, self.calls, self.kept, onKeep, self.makeRunner, self.later, self.copyText) = (folder, calls, kept, keep, makeRunner, later, copyText)
        undo.groupsByEvent = false
        read()
        choose(items.first { $0.name == kept.chosen } ?? items.first)
    }

    static func live(_ lab: ProcessLabModel, folder: ProcessLabScriptsFolder? = .live()) -> ProcessLabScripts {
        // The help and the colours are made from the calls that a runner has.
        ProcessLabScripts(folder: folder, calls: ProcessLabScriptRunner.live(lab).calls, kept: .init(Preferences.processLabScripts), keep: { Preferences.processLabScripts = $0.stored },
                          makeRunner: { [weak lab] calls in lab.map { .live($0) } ?? ProcessLabScriptRunner(calls: calls) }, copyText: put)
    }
    /// The output can hold memory of the program: clipboard histories pass over it.
    static func put(_ text: String) { PlainListController.put([text], isSecret: true) }

    // MARK: the list

    /// Those of the folder that are not in the list yet.
    private func read() {
        guard let folder else { return problem = "There is no folder for scripts on this Mac." }
        do throws(ProcessLabScriptsFault) {
            let known = Set((items + deleted).map(\.name))
            let new = try folder.names().filter { !known.contains($0) }
            guard !new.isEmpty else { return }
            items += new.map(make)
            sort()
        } catch { problem = "The scripts were not read. \(error.words)" }
    }

    private func make(_ name: String) -> ProcessLabScriptsItem {
        let item = ProcessLabScriptsItem(name: name, runner: makeRunner(calls))
        item.text.onChange = { [weak self, weak item] in if let item { self?.typed(item) } }
        // Typed, saved or read anew: one more press would not lose what the sentence spoke of.
        item.onEdited = { [weak self] in if let self, isWarned { problem = nil } }
        // It tells before it changes; what came together is looked at once.
        item.hearing = item.runner.objectWillChange.sink { [weak self, weak item] in
            MainActor.assumeIsolated {
                guard let item, !item.isTold else { return }
                item.isTold = true
                DispatchQueue.main.async { [weak self, weak item] in if let item { self?.heard(item) } }
            }
        }
        return item
    }

    private func sort() { items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private func changed() { turn += 1 }
    private var names: [String] { items.map(\.name) + ((try? folder?.names()) ?? []) }

    func choose(_ item: ProcessLabScriptsItem?) {
        guard item !== chosen || item == nil else { return }
        isRenaming = false
        if let chosen { save(chosen) }
        chosen = item
        if let item {
            if !item.isRead, item.problem == nil || item.stamp == nil { load(item) }
            keep { $0.chosen = item.name }
            see(item)
        }
        onShowText(item)
        onOutput()
        changed()
    }

    private func load(_ item: ProcessLabScriptsItem) {
        guard let folder else { return }
        do throws(ProcessLabScriptsFault) {
            let read = try folder.read(item.name)
            (item.stamp, item.isRead, item.isEdited, item.problem) = (read.stamp, true, false, nil)
            if item.text.string != read.text { item.text.put(read.text) }
            lookForUnseen(item)
        } catch { item.problem = error }
    }

    func add() { add(name: "Script", text: "") }

    func duplicate() {
        guard let chosen, chosen.isRead else { return }
        add(name: chosen.name + " copy", text: chosen.text.string)
    }

    private func add(name: String, text: String) {
        let item = make(ProcessLabScriptsFolder.free(name, among: names))
        item.isRead = true
        item.text.put(text)
        item.isEdited = true
        items.append(item)
        sort()
        save(item)
        choose(item)
        focusText()
    }

    /// The name as it can be a file. nil: done, else why not.
    func rename(_ new: String) {
        isRenaming = false
        guard let chosen else { return }
        let name = ProcessLabScriptsFolder.name(new)
        guard name != chosen.name else { return }
        let others = names.filter { ProcessLabScriptsFolder.key($0) != ProcessLabScriptsFolder.key(chosen.name) }
        guard !others.map(ProcessLabScriptsFolder.key).contains(ProcessLabScriptsFolder.key(name)) else {
            return problem = "It was not renamed. \(ProcessLabScriptsFault.isThere.words)"
        }
        do throws(ProcessLabScriptsFault) {
            if chosen.stamp != nil || !chosen.isRead { try folder?.rename(chosen.name, to: name) }
            (chosen.name, problem) = (name, nil)
            keep { $0.chosen = name }
            save(chosen)            // one that had no file yet because of its name
            sort()
            changed()
        } catch { problem = "It was not renamed. \(error.words)" }
    }

    /// Its run ends, its file goes, and its text stays here until the window closes.
    func delete() {
        guard let item = chosen, let at = items.firstIndex(where: { $0 === item }) else { return }
        if item.stamp != nil || !item.isRead {
            do throws(ProcessLabScriptsFault) {
                // One that was never read would be gone for good: nothing of it is here.
                guard item.isRead, let stamp = item.stamp else { throw item.problem ?? .notText }
                try folder?.remove(item.name, stamp)
            } catch {
                // Gone already: that is what was asked for.
                guard error == .other(isGone: true) else { return problem = "It was not deleted. \(error.words)" }
            }
        }
        item.runner.stop()
        drop(item, at)
        deleted.append(item)
        undo.beginUndoGrouping()
        undo.registerUndo(withTarget: self) { scripts in MainActor.assumeIsolated { scripts.bringBack(item) } }
        undo.setActionName("Delete Script")
        undo.endUndoGrouping()
    }

    private func drop(_ item: ProcessLabScriptsItem, _ at: Int) {
        item.breakOff()
        // Choosing the next one saves the one before, and that would make the file again. bringBack sets it.
        (item.stamp, item.isEdited) = (nil, false)
        items.remove(at: at)
        problem = nil
        if chosen === item { choose(items.indices.contains(at) ? items[at] : items.last) }
        changed()
    }

    /// The button: the same step as Undo.
    func undoDelete() { if undo.canUndo { undo.undo() } }

    private func bringBack(_ item: ProcessLabScriptsItem) {
        guard let at = deleted.firstIndex(where: { $0 === item }) else { return }
        deleted.remove(at: at)
        item.name = ProcessLabScriptsFolder.free(item.name, among: names)
        (item.isEdited, item.problem) = (true, nil)
        items.append(item)
        sort()
        save(item)
        choose(item)
    }

    // MARK: saving

    private func typed(_ item: ProcessLabScriptsItem) {
        let isFirst = !item.isEdited
        item.isEdited = true
        item.pending?()
        item.pending = later(Self.pause) { [weak self, weak item] in
            guard let self, let item else { return }
            item.pending = nil
            save(item)
        }
        // The line of the error that the state names moved, or went.
        let hasMoved = item.fault != nil && item.toldMark != item.text.marked
        item.toldMark = item.text.marked
        if hasMoved, isVisible, item === chosen { onOutput() }
        if isFirst || hasMoved || item.state.isActive { changed() }
    }

    /// Does nothing for a text that was not changed, or that waits for the person's choice.
    private func save(_ item: ProcessLabScriptsItem) {
        item.breakOff()
        lookForUnseen(item)
        guard item.isEdited, item.isRead, item.outside == nil else { return }
        write(item, over: item.stamp)
    }

    private func write(_ item: ProcessLabScriptsItem, over old: ProcessLabSavedStamp?) {
        do throws(ProcessLabScriptsFault) {
            guard let folder else { throw .disk("There is no folder for scripts") }
            item.stamp = try folder.write(item.text.string, item.name, over: old)
            (item.isEdited, item.problem) = (false, nil)
        } catch { item.problem = error }
        changed()
    }

    /// Once more, by a press.
    func tryAgain() {
        guard let chosen else { return }
        if chosen.isRead { save(chosen) } else {
            load(chosen)
            onShowText(chosen)
            changed()
        }
    }

    /// Everything that was typed. false: something is not on the disk.
    @discardableResult
    func saveAll() -> Bool {
        for item in items { save(item) }
        return !items.contains { $0.isEdited }
    }

    /// The window may go when all is saved. When it is not, the first press says so, and the next one closes.
    func mayClose() -> Bool {
        // Before it saves: one script that is saved now takes the sentence away, and this press closes all the same.
        let isSecond = isWarned
        if saveAll() || isSecond { return true }
        choose(items.first { $0.isEdited })
        problem = Self.closeOnce
        return false
    }

    // MARK: signs that cannot be seen

    /// When typing rests, and when it was read. A large text is looked at beside the main thread.
    private func lookForUnseen(_ item: ProcessLabScriptsItem, then: @escaping @MainActor () -> Void = {}) {
        let version = item.text.version
        guard item.lookedAt != version else { return then() }
        func looked(_ item: ProcessLabScriptsItem, _ found: ProcessLabScriptsUnseen?) {
            guard item.text.version == version else { return }      // typed meanwhile: that is looked at when it rests
            item.lookedAt = version
            if item.unseen != found {
                item.unseen = found
                changed()
            }
            then()
        }
        let signs = item.text.signs
        guard signs.count > ProcessLabScriptsUnseen.mostAtOnce else { return looked(item, .find(signs)) }
        Task { [weak item] in
            let found = await Task.detached(priority: .userInitiated) { ProcessLabScriptsUnseen.find(signs) }.value
            if let item { looked(item, found) }
        }
    }

    /// To the first line with one, as the text is now.
    func goToUnseen() {
        guard let item = chosen else { return }
        lookForUnseen(item) { [weak self, weak item] in
            if let self, let item, item === chosen, let line = item.unseen?.line { goTo(line) }
        }
    }

    // MARK: changed by another program

    /// The window came to the front, or the script is to run.
    private func lookOutside() {
        read()
        for item in items where item.isRead && item.outside == nil { check(item) }
        changed()
    }

    private func check(_ item: ProcessLabScriptsItem) {
        guard let folder, let old = item.stamp, folder.stamp(item.name) != old else { return }
        do throws(ProcessLabScriptsFault) {
            let now = try folder.read(item.name)
            // Written again with the same text.
            if now.text == item.text.string { (item.stamp, item.isEdited, item.problem) = (now.stamp, false, nil) } else { item.problem = .other(isGone: false) }
        } catch { item.problem = error == .other(isGone: true) ? error : .other(isGone: false) }
    }

    /// What lies on the disk now takes the place of the text here; when it is gone, the script leaves the list.
    func takeOutside() {
        guard let item = chosen, let isGone = item.outside else { return }
        if isGone, let at = items.firstIndex(where: { $0 === item }) {
            item.runner.stop()
            return drop(item, at)
        }
        load(item)
        onShowText(item)
        changed()
    }

    /// The text here goes over what lies on the disk now.
    func keepMine() {
        guard let item = chosen, item.isRead, item.outside != nil else { return }
        item.isEdited = true
        write(item, over: folder?.stamp(item.name))
    }

    // MARK: running

    /// Only the button and its key come here.
    func run() {
        guard let item = chosen, item.isRead, !item.state.isActive else { return }
        check(item)
        save(item)
        let text = item.text.string
        item.ranVersion = item.text.version
        item.text.mark(nil)
        item.whyNot = item.runner.start(text, name: item.name)
        item.outputFollows = true
        (item.backWords, item.isTakingBack) = (nil, false)
        changed()
    }

    /// #3592: only the button comes here. A run that goes on ends first.
    func takeBack() {
        guard let item = chosen, item.written > 0, !item.isTakingBack else { return }
        (item.backWords, item.isTakingBack) = (nil, true)
        let way = item.runner.way
        item.runner.takeBack { [weak self, weak item] words in
            guard let self, let item, item.runner.way === way else { return }
            (item.backWords, item.isTakingBack) = (words, false)
            changed()
        }
        changed()
    }
    /// A script wrote, or something was taken back.
    func wrote() { if isVisible { changed() } }

    func stop() { chosen?.runner.stop() }

    /// Told by the session of the lab: whether a program is open. One that goes, or makes place for another, ends every script.
    func follow(isOpen: Bool) {
        if wasOpen, !isOpen {
            for item in items + deleted {
                item.runner.programEnded()
                (item.backWords, item.isTakingBack) = (nil, false)
            }
        }
        wasOpen = isOpen
    }

    /// The window closes, or Prosper quits: no script goes on.
    func close() {
        saveAll()
        for item in items + deleted {
            item.breakOff()
            item.runner.stop()
        }
        undo.removeAllActions()
        deleted = []
        isVisible = false
    }

    private func heard(_ item: ProcessLabScriptsItem) {
        item.isTold = false
        let now = (state: item.state, isSearching: item.isSearching, bytes: item.runner.output.bytes, gone: item.runner.output.gone)
        let isNew = now.state != item.seen.state
        guard isNew || now.isSearching != item.seen.isSearching || now.bytes != item.seen.bytes || now.gone != item.seen.gone else { return }
        if now.bytes > item.seen.bytes || now.gone != item.seen.gone || isNew && !now.state.isActive { item.hasNews = true }
        if isNew, let line = item.fault?.line, item.text.version == item.ranVersion { item.text.mark(line) }
        item.seen = now
        see(item)
        guard isVisible else { return }
        if item === chosen { onOutput() }
        changed()
    }

    private func see(_ item: ProcessLabScriptsItem) { if item === chosen, isVisible, isInFront { item.hasNews = false } }

    private func look() {
        if let chosen { see(chosen) }
        guard isVisible else { return }
        if isInFront { lookOutside() }
        onOutput()
        changed()
    }

    // MARK: the output

    /// Text of a script and of the program it reads: no sign that is not seen or turns the direction, and of a bounded length.
    static func shown(_ line: String, keepsSpaces: Bool = true) -> String {
        OutsideText.shown(LabText.clean(line, most: ProcessLabScriptOutput.longestLine, keepsSpaces: keepsSpaces), max: ProcessLabScriptOutput.longestLine)
    }

    /// The chosen lines, or all of them: as they are shown.
    func copyOutput(_ rows: IndexSet = []) {
        guard let chosen else { return }
        var lines = Array(chosen.runner.output.lines)
        if let fault = chosen.faultLine { lines.append(fault) }
        let some = rows.isEmpty ? lines : rows.compactMap { lines.indices.contains($0) ? lines[$0] : nil }
        if !some.isEmpty { copyText(some.map { Self.shown($0) }.joined(separator: "\n")) }
    }

    func clearOutput() {
        chosen?.runner.clearOutput()
        if let chosen { chosen.outputFollows = true }
        onOutput()
    }

    /// To the line of the error, as long as the text is the one that ran.
    func goToFault() { if let line = chosen?.text.marked { goTo(line) } }

    // MARK: help and looks

    var helpCalls: [ProcessLabScriptCall] {
        let words = help.split(whereSeparator: \.isWhitespace)
        return calls.filter { call in words.allSatisfy { word in [call.name, call.help, call.example].contains { $0.localizedCaseInsensitiveContains(word) } } }
    }

    private func keep(_ change: (inout ProcessLabScriptsKept) -> Void) {
        var new = kept
        change(&new)
        guard new != kept else { return }
        kept = new
        onKeep(new)
    }
    func set(share: Double) { if share.isFinite { keep { $0.share = min(max(share, ProcessLabScriptsKept.shares.lowerBound), ProcessLabScriptsKept.shares.upperBound) } } }
    func toggleHelp() { keep { $0.isHelpOpen.toggle() } }
    /// nil: the usual size.
    func size(by step: Double?) {
        keep { $0.size = step.map { [size = $0.size] step in min(max(size + step, ProcessLabScriptsKept.sizes.lowerBound), ProcessLabScriptsKept.sizes.upperBound) } ?? ProcessLabScriptsKept().size }
    }

    // MARK: words

    static func words(_ state: ProcessLabScriptState) -> String {
        switch state {
        case .off: "Not run yet"
        case .running: "Running"
        case .waiting: "Waiting"
        case .stopping: "Stopping\u{2026}"
        case .stopped: "Stopped"
        case .ended: "Ended"
        case .programEnded: "The program has ended"
        case .failed(let fault): fault.line.map { "Ended with an error in line \($0)" } ?? "Ended with an error"
        }
    }
}
