import AppKit
import Combine
import StatsCore

/// #3169: every comment and highlight, for the window "Comments and Highlights". It follows the store and knows which programs run.
/// An entry's arguments stand nowhere here: a row has a number, and says only whether the entry is for some arguments.
@MainActor
final class ProcessNoteList: ObservableObject {
    static let columns = [
        PlainListColumn(id: "program", title: "Program", hint: "The name of the program's file.", width: 130, isCutInMiddle: true),
        PlainListColumn(id: "highlight", title: "Highlight", hint: "The colour of the program's rows in the list of the processes.", width: 86),
        PlainListColumn(id: "comment", title: "Comment", hint: "What you wrote about the program.", width: 180, isWide: true),
        PlainListColumn(id: "collapsed", title: "Collapsed", hint: "Whether the programs it started are folded away when it appears.", width: 80),
        PlainListColumn(id: "background", title: "Background", hint: "Whether it is put in the background each time it starts, as long as Prosper runs.", width: 92),
        PlainListColumn(id: "arguments", title: "Arguments", hint: "Whether the entry is for the program with any arguments, or only with these.", width: 90),
        PlainListColumn(id: "path", title: "Path", hint: "Where the program's file is.", width: 165, isWide: true, isCutInMiddle: true),
    ]
    static let none = "No program has a comment, a highlight or a rule yet. To give it one, open the menu of its row in the Process Inspector and choose Highlight or Always in Background, "
        + "or open its own window and write a comment on the page General."

    let store: ProcessNoteStore, list: PlainList
    /// How the last thing went, when it is worth a line.
    @Published private(set) var said: String?
    /// #3183: why Always in Background does not work now.
    @Published private(set) var trouble: String?
    private var troubleWatch: AnyCancellable?
    /// What was taken away, the newest last, as it was. Only while the window is open.
    @Published private(set) var removed: [[ProcessNote]] = []
    @Published private(set) var status = ""

    /// #3171: the text of the one chosen entry, for the panel; it can outlive its row while it is not saved.
    @Published private(set) var editor: ProcessNoteEditor?
    private(set) var editing: ProcessNote.Key?
    /// #3171: how many rows are chosen, for the panel without an entry.
    @Published private(set) var chosenCount = 0
    /// #3171: the editor has something to say, so the panel needs more room.
    @Published private(set) var hasMessage = false
    /// #3171: only after Show, and only for this entry.
    @Published private(set) var showsArguments = false
    /// #3171: the height of the panel at the usual text size.
    @Published private(set) var panel: Double

    // Seams: a row reads no real process, opens no Finder and speaks nothing.
    var goToProgram: (Int32, @escaping (String) -> Void) -> String? = { _, _ in "the main window is not there" }
    var reveal: (URL) -> Void = { _ in }
    var announce: (String) -> Void = { _ in }
    private let read: @Sendable () async -> [ProcessRow]?
    private let readArguments: @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments>

    private var look = ProcessNoteLook()
    /// The programs of the newest reading that have a file; nil: none has come yet.
    private var programs: [ProcessRow]?
    /// Those that each entry is for, the oldest first.
    private var running: [ProcessNote.Key: [ProcessIdentity]] = [:]
    /// The name of an entry's row. One that comes back has its old one.
    private var numbers: [ProcessNote.Key: String] = [:], keys: [String: ProcessNote.Key] = [:]
    /// The rows as they are, by their names: folding a thousand long comments again for one that differs takes long.
    private var made: [String: (note: ProcessNote, isRunning: Bool, row: PlainListRow)] = [:]
    private var readings = 0, isReading = false, isRevealing = false, isStopped = false
    private var watch: AnyCancellable?
    private var marks: (generation: Int, all: [ProcessHighlight: NSImage])?
    /// #3171: the filter with which the row of the panel was last there.
    private var filterBefore = "", isFollowing = false
    private var messageWatch: AnyCancellable?, rowsWatch: AnyCancellable?
    private let quitting: NotificationCenter, keepPanel: (Double) -> Void

    init(store: ProcessNoteStore, layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }, icons: ProcessIcons = ProcessIcons(),
         quitting: NotificationCenter = .default,
         read: @escaping @Sendable () async -> [ProcessRow]? = { nil },
         arguments: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments> = { _ in .not(.refused) }) {
        (self.store, self.read, self.quitting, readArguments) = (store, read, quitting, arguments)
        // Among the widths of the columns: the layout keeps a name that is no column.
        let height = ProcessNotePanelHeight(layout.widths[ProcessNotePanelHeight.name])
        panel = height.value
        list = PlainList(name: "comments and highlights", columns: Self.columns, usual: .init(column: "program", ascending: true), then: .init(column: "path", ascending: true),
                         layout: layout, keep: { keep(height.put(in: $0)) })
        keepPanel = { [weak list] in
            height.value = $0
            if let list { keep(height.put(in: list.layout)) }
        }
        list.searched = "in the program, the path, the comment and the column Background"
        list.pictures = .init(icons: icons) { [weak self] row, column in
            switch column {
            case "program": icons.image(for: row.program)
            case "highlight": self?.mark(of: row)
            default: nil
            }
        }
        list.opening = ("Go to Program", "Selects the program in the main window (Return). Choose one entry first", { [weak self] in self?.go($0) })
        list.openingHint = { [weak self] rows in rows.count == 1 ? rows.first.flatMap { self?.goHint($0) } : nil }
        list.copying = [("Copy Path", "Copy Paths", { $0.path })]
        list.items = { [weak self] in self?.items($0) ?? [] }
        list.onDelete = { [weak self] in if let self { remove(chosen) } }
        watch = store.changes.sink { [weak self] in MainActor.assumeIsolated { self?.changed() } }
        changed()
        list.onSelect = { [weak self] in self?.followSoon() }
        rowsWatch = list.$visible.dropFirst().sink { [weak self] _ in MainActor.assumeIsolated { self?.followSoon() } }
    }

    func stop() {
        editor?.stop()          // saves what fits
        (editor, editing, messageWatch, rowsWatch, showsArguments) = (nil, nil, nil, nil, false)
        (isStopped, troubleWatch) = (true, nil)
        (watch, programs, running, made, removed, said) = (nil, nil, [:], [:], [], nil)
        look = ProcessNoteLook()
    }

    /// #3183: the keeper's line, as long as the window is open.
    func follow(trouble new: AnyPublisher<String?, Never>) {
        troubleWatch = new.removeDuplicates().sink { [weak self] text in MainActor.assumeIsolated { self?.trouble = text } }
    }

    // MARK: what is there

    private func changed() {
        look.notes = store.notes
        ask()
        _ = match()
        show()
    }

    private func show() {
        let all = store.notes.all, count = all.count { running[$0.key] != nil }
        let rows = all.map(row)
        if made.count > rows.count {
            let there = Set(rows.map(\.id))
            made = made.filter { there.contains($0.key) }
        }
        list.show(rows)
        status = all.isEmpty ? "" : "\(all.count.formatted()) \(all.count == 1 ? "entry" : "entries")" + (programs == nil ? "" : ", \(count.formatted()) running")
    }

    private func number(_ key: ProcessNote.Key) -> String {
        if let old = numbers[key] { return old }
        let new = String(numbers.count)
        (numbers[key], keys[new]) = (new, key)
        return new
    }

    static func name(_ path: String) -> String {
        let name = ProcessText.shown((path as NSString).lastPathComponent)
        return name.isEmpty ? ProcessCellContent.dash : name
    }

    private func row(_ note: ProcessNote) -> PlainListRow {
        let id = number(note.key), isRunning = running[note.key] != nil
        if let old = made[id], old.isRunning == isRunning, old.note == note { return old.row }
        let path = ProcessText.shown(note.key.path), name = Self.name(note.key.path), comment = ProcessText.shown(note.comment)
        // Its lines stay lines; no other control character comes along.
        let lines = note.comment.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { ProcessText.shown(String($0)) }.joined(separator: "\n")
        let color: PlainListCell, isExact = note.key.arguments != nil
        if let stored = note.highlight {
            let known = ProcessHighlight(rawValue: stored)
            color = known.map { one in PlainListCell(one.title, Double(ProcessHighlight.allCases.firstIndex(of: one) ?? 0)) }
                ?? PlainListCell(ProcessText.shown(stored), hint: "This version of Prosper does not have this colour", isDim: true)
        } else {
            color = PlainListCell(none: "No highlight")
        }
        let cells = [
            PlainListCell(name, hint: path), color,
            comment.isEmpty ? PlainListCell(none: "No comment") : PlainListCell(comment, hint: lines),
            note.isCollapsed ? PlainListCell("Yes") : PlainListCell(none: "Not collapsed"),
            note.isAlwaysInBackground ? PlainListCell(Self.always, hint: "Each time the program starts, as long as Prosper runs") : PlainListCell(none: "Not always in the background"),
            isExact ? PlainListCell("Only these", hint: "Only for the program with the arguments that it had when the entry was made")
                : PlainListCell("Any", hint: "For the program, whatever its arguments are"),
            PlainListCell(path, hint: path),
        ]
        let spoken = [name, note.highlight == nil ? nil : "Highlight \(color.text)", comment.isEmpty ? nil : comment, note.isCollapsed ? "collapsed" : nil,
                      note.isAlwaysInBackground ? "always in background" : nil, isExact ? "only with these arguments" : nil, isRunning ? "running" : nil].compactMap { $0 }.joined(separator: ", ")
        var row = PlainListRow(id: id, cells: cells, spoken: spoken, words: ([name, path, comment] + (note.isAlwaysInBackground ? [Self.always] : [])).joined(separator: "\n"))
        (row.path, row.program, row.canOpen) = (note.key.path, note.key.path, isRunning)
        made[id] = (note, isRunning, row)
        return row
    }

    private func mark(of row: PlainListRow) -> NSImage? {
        let generation = ThemeStore.shared.generation
        if marks?.generation != generation {
            let paints = ProcessRowPaint.all()
            marks = (generation, Dictionary(uniqueKeysWithValues: ProcessHighlight.allCases.map { ($0, ProcessHighlightMenu.mark(paints[$0.kind]?.fill ?? .clear, side: sz(12))) }))
        }
        let stored = keys[row.id].flatMap(store.notes.note)?.highlight
        // A cell that is used again would keep the mark it had.
        return stored.flatMap(ProcessHighlight.init(rawValue:)).flatMap { marks?.all[$0] } ?? Self.noMark
    }
    private static let noMark = NSImage(), always = "Always"

    // MARK: which of them run

    /// At opening and when the window gets the keys: the main window can be closed.
    func readPrograms() {
        guard !isReading, !isStopped else { return }
        isReading = true
        let before = readings, read = read
        Task { [weak self] in
            let rows = await read()
            guard let self else { return }
            isReading = false
            if let rows, before == readings { take(rows) }          // else the main window's reading is newer
        }
    }

    /// A reading of the main window, or an own one.
    func take(_ rows: [ProcessRow]) {
        guard !isStopped else { return }
        readings += 1
        let isFirst = programs == nil
        programs = rows.filter { $0.path != nil && $0.state != .zombie }
        ask()
        if match() || isFirst { show() }
    }

    /// Only of programs that have an entry with arguments, once each, as in the list of the processes.
    private func ask() {
        guard let programs else { return }
        let paths = Dictionary(programs.lazy.map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a })
        look.programs = look.programs.filter { paths[$0.key] == .some($0.value.path) }
        let wanted = programs.compactMap { row -> ProcessIdentity? in
            guard let path = row.path, look.notes.needsArguments(path), look.programs[row.id] == nil else { return nil }
            look.programs[row.id] = .init(path: path)
            return row.id
        }
        guard !wanted.isEmpty else { return }
        let read = readArguments
        Task { [weak self] in
            let told = await ProcessDetailWork.files { wanted.map { ($0, read($0)) } }
            guard let self, !isStopped else { return }
            for (id, answer) in told {
                look.programs[id]?.isLate = false
                if let found = answer.value, !found.isCut { look.programs[id]?.arguments = found.list }
            }
            if match() { show() }
        }
    }

    /// true: something differs.
    private func match() -> Bool {
        var found: [ProcessNote.Key: [ProcessIdentity]] = [:]
        if !look.notes.all.isEmpty { for row in programs ?? [] { if let key = look.note(of: row)?.key { found[key, default: []].append(row.id) } } }
        found = found.mapValues { $0.sorted { ($0.startSeconds, $0.startMicroseconds, $0.pid) < ($1.startSeconds, $1.startMicroseconds, $1.pid) } }
        guard found != running else { return false }
        running = found
        return true
    }

    private func goHint(_ row: PlainListRow) -> String? {
        guard let key = keys[row.id] else { return nil }
        if let count = running[key]?.count {
            return count == 1 ? "Selects the program in the main window (Return)" : "\(count.formatted()) are running. Selects the oldest in the main window (Return)"
        }
        let no = "Go to Program is not possible: "
        guard let programs else { return no + "it is still being read which programs run" }
        let file = ProcessNote.Key(path: key.path), same = programs.filter { row in row.path.map { ProcessNote.Key(path: $0) } == file }
        if same.isEmpty { return no + "the program does not run now" }
        if same.contains(where: look.isLate) { return no + "the arguments of the running program are still being read" }
        return no + (key.arguments == nil ? "each one that runs has an entry of its own, for its arguments" : "the program runs, but not with these arguments, or macOS does not tell them")
    }

    // MARK: what the person does

    private var chosen: [PlainListRow] { list.visible.filter { list.selection.contains($0.id) } }
    private func notes(_ rows: [PlainListRow]) -> [ProcessNote] { rows.compactMap { keys[$0.id] }.compactMap(store.notes.note) }
    private static func entries(_ count: Int) -> String { "\(count.formatted()) \(count == 1 ? "entry" : "entries")" }

    /// The line that offers the way back; nil: there is nothing to take back.
    var undoLine: String? { removed.last.map { "\(Self.entries($0.count)) removed." } }

    private func say(_ text: String) {
        guard !isStopped else { return }
        said = text
        announce(text)
    }

    func go(_ row: PlainListRow) {
        guard let key = keys[row.id], let all = running[key], let first = all.first else { return }
        said = nil
        if let why = goToProgram(first.pid, { [weak self] in self?.say($0) }) { return say("Go to Program: \(why)") }
        if all.count > 1 { say("\(Self.name(key.path)), \(1.formatted()) of \(all.count.formatted()), the oldest") }
    }

    /// One at a time: its disk may not answer.
    func showInFinder(_ row: PlainListRow) {
        guard !isRevealing, let path = row.path else { return }
        (isRevealing, said) = (true, nil)
        Task { [weak self] in
            let isThere = await ProcessDetailWork.files { var look = stat(); return lstat(path, &look) == 0 }
            guard let self else { return }
            isRevealing = false
            guard !isStopped else { return }
            if isThere { reveal(URL(fileURLWithPath: path)) } else { say("The file of \(Self.name(path)) is no longer there") }
        }
    }

    func highlight(_ color: ProcessHighlight?, _ rows: [PlainListRow]) {
        change(rows, color.map { "Highlighted \($0.rawValue)" } ?? "Not highlighted") { $0.highlight = color?.rawValue }
    }

    /// On for all, or off where all have it.
    func toggleCollapsed(_ rows: [PlainListRow]) {
        let isOn = !notes(rows).allSatisfy(\.isCollapsed)
        change(rows, "Collapse by Default, \(isOn ? "on" : "off")") { $0.isCollapsed = isOn }
    }

    /// #3183: on for all that may have it, or off where all of these have it. Those that may not are named.
    func toggleBackground(_ rows: [PlainListRow]) {
        func why(_ note: ProcessNote) -> String? { note.isAlwaysInBackground ? nil : ProcessBackgroundKeeper.refusal(path: note.key.path) }
        let found = notes(rows), free = found.filter { why($0) == nil }, isOn = !free.allSatisfy(\.isAlwaysInBackground)
        guard !free.isEmpty else { return }
        let refused = isOn ? found.compactMap { note in why(note).map { "\(Self.name(note.key.path)) was left alone: \($0)" } } : []
        let left = refused.isEmpty ? nil : refused.count <= 3 ? refused.joined(separator: ". ") : "\(Self.entries(refused.count)) were left alone"
        change(rows, ProcessAlwaysWords.done(isOn), left: left) { if why($0) == nil { $0.isAlwaysInBackground = isOn } }
    }

    func remove(_ rows: [PlainListRow]) { change(rows, nil) { $0 = ProcessNote($0.key) } }

    /// With one write. An entry in which nothing is left goes, and can be taken back.
    private func change(_ rows: [PlainListRow], _ done: String?, left: String? = nil, _ body: (inout ProcessNote) -> Void) {
        let old = notes(rows)
        guard !old.isEmpty, !isStopped else { return }
        let new = old.map { note in
            var note = note
            body(&note)
            return note
        }
        let place = list.visible.firstIndex { list.selection.contains($0.id) }
        if let why = store.change({ $0.set(new); return nil }) { return say(why) }
        said = left
        let gone = zip(old, new).filter { $1.isEmpty }.map(\.0)
        guard !gone.isEmpty else { return announce([done, left].compactMap { $0 }.joined(separator: ". ")) }
        removed.append(gone)
        // The keys go on at the row that has moved up.
        // #3171: but not while a text of an entry that has just gone is not saved.
        let isTyped = editor?.isDirty == true && gone.contains { $0.key == editing }
        if !isTyped, list.selection.isEmpty, let place, !list.visible.isEmpty { list.selection = [list.visible[min(place, list.visible.count - 1)].id] }
        announce([done, undoLine].compactMap { $0 }.joined(separator: ". "))
    }

    // MARK: the panel (#3171)

    /// A moment later: the list tells of its rows and of the choice while it still changes them.
    private func followSoon() {
        guard !isFollowing, !isStopped else { return }
        isFollowing = true
        DispatchQueue.main.async { [weak self] in self?.follow() }
    }

    /// The panel goes to the one chosen entry. The text before it is saved first; when that fails its row is chosen again.
    private func follow() {
        isFollowing = false
        guard !isStopped else { return }
        let there = chosen, one = there.count == 1 ? there.first.flatMap { keys[$0.id] } : nil
        if chosenCount != there.count { chosenCount = there.count }
        if let editor, let editing {
            if one == editing { return filterBefore = list.filter }
            if there.isEmpty {
                let isThere = store.notes.note(editing) != nil
                if !isThere, editor.isDirty { return }          // removed while its text is typed
                // What was saved no longer fits the filter: the field does not go from under the person.
                if isThere, list.filter == filterBefore, list.selection == [number(editing)] { return }
            }
            guard saveText() else { return goBack(to: editing) }
        }
        guard one != nil || editor != nil else { return }
        editor?.stop()
        (editing, showsArguments, hasMessage) = (one, false, false)
        filterBefore = list.filter
        editor = one.map { ProcessNoteEditor(store: store, entry: $0, quitting: quitting) }
        messageWatch = editor?.$message.map { $0 != nil }.removeDuplicates().sink { [weak self] has in
            MainActor.assumeIsolated { if let self, self.hasMessage != has { self.hasMessage = has } }
        }
    }

    private func goBack(to key: ProcessNote.Key) {
        let id = number(key)
        func isShown() -> Bool { list.visible.contains { $0.id == id } }
        if store.notes.note(key) == nil {
            list.objectWillChange.send()
            list.selection = []
        } else {
            if !isShown() { list.filter = filterBefore }
            if !isShown() { list.filter = "" }
            list.select(id)
        }
        announce(editor?.message ?? "")
    }

    /// Also when the field is left and on Command-S. false: not saved; the text stays, and the editor says why.
    /// `left`: the one whose field it was; it can have gone meanwhile.
    @discardableResult
    func saveText(of left: ProcessNoteEditor? = nil) -> Bool {
        guard let editor, let editing, left == nil || left === editor, !isStopped else { return true }
        let old = store.notes.note(editing)
        guard editor.save() else { return false }
        settled(old)
        return true
    }

    /// After the entry of the panel was written: one in which nothing is left can be taken back, as after Remove.
    private func settled(_ old: ProcessNote?, _ done: String? = nil) {
        guard let editing else { return }
        let new = store.notes.note(editing)
        if let old, new == nil {
            removed.append([old])
            announce([done, undoLine].compactMap { $0 }.joined(separator: ". "))
        } else {
            if old == nil, new != nil, list.selection.isEmpty { list.select(number(editing)) }       // made anew
            if let done { announce(done) }
        }
        followSoon()
    }

    func revertText() {
        editor?.revert()
        followSoon()
    }

    func highlightEntry(_ color: ProcessHighlight?) {
        write(color.map { "Highlighted \($0.rawValue)" } ?? "Not highlighted") { $0.highlight = color?.rawValue }
    }
    func collapseEntry(_ isOn: Bool) { write("Collapse by Default, \(isOn ? "on" : "off")") { $0.isCollapsed = isOn } }

    /// #3183
    func backgroundEntry(_ isOn: Bool) {
        if isOn, let path = editing?.path, let why = ProcessBackgroundKeeper.refusal(path: path) { return say(ProcessAlwaysWords.not(why)) }
        write(ProcessAlwaysWords.done(isOn)) { $0.isAlwaysInBackground = isOn }
    }

    /// At once, and what is typed goes along: else an entry whose text is not saved yet could go for having no colour.
    private func write(_ done: String, _ body: (inout ProcessNote) -> Void) {
        guard let editor, let editing, !isStopped else { return }
        editor.settle?()
        let old = store.notes.note(editing), text = editor.fits
        var new = old ?? ProcessNote(editing)
        body(&new)
        if let text { new.comment = text }
        if let why = store.change({ $0.set(new); return nil }) { return say(why) }
        said = nil
        if text != nil { editor.save() }            // it is in the store: the editor takes note of it
        settled(old, done)
    }

    /// The entry of the panel as it is kept; nil: it was removed.
    var entry: ProcessNote? { editing.flatMap(store.notes.note) }

    func show(arguments isOn: Bool) {
        let isOn = isOn && editing?.arguments != nil
        if showsArguments != isOn { showsArguments = isOn }
    }

    func move(panel height: Double, isDone: Bool) {
        panel = ProcessNotePanelHeight.fitting(height)
        if isDone { keepPanel(panel) }
    }

    /// Before the window closes: a text that cannot be saved keeps it open once.
    func mayClose() -> Bool { editor?.mayClose() ?? true }

    /// false: there is nothing to take back.
    @discardableResult
    func undo() -> Bool {
        guard let last = removed.last, !isStopped else { return false }
        let newer = last.filter { store.notes.note($0.key) != nil }.count
        let gone = last.filter { store.notes.note($0.key) == nil }, room = max(ProcessNoteStore.most - store.notes.all.count, 0)
        let back = Array(gone.prefix(room)), left = Array(gone.dropFirst(room))
        if !back.isEmpty, let why = store.change({ $0.set(back); return nil }) {
            say(why)
            return true
        }
        removed.removeLast()
        if !left.isEmpty { removed.append(left) }
        if !back.isEmpty { list.selection = Set(back.map { number($0.key) }) }
        say([
            back.isEmpty ? nil : "\(Self.entries(back.count)) \(back.count == 1 ? "is" : "are") back.",
            newer == 0 ? nil : "\(Self.entries(newer)) \(newer == 1 ? "was" : "were") made anew meanwhile, and the new \(newer == 1 ? "one stays" : "ones stay").",
            left.isEmpty ? nil : "\(Self.entries(left.count)) could not come back: \(ProcessNoteStore.full) Then undo again.",
        ].compactMap { $0 }.joined(separator: " "))
        return true
    }

    // MARK: the menu

    private func items(_ rows: [PlainListRow]) -> [NSMenuItem] {
        let found = notes(rows), first = rows.first
        func item(_ title: String, _ hint: String, isOn: Bool, _ run: @escaping () -> Void) -> NSMenuItem {
            let item = ProcessMenuItem(title: title, run: run)
            (item.toolTip, item.isEnabled) = (hint, isOn)
            return item
        }
        let finder = item("Show in Finder", rows.count == 1 ? "Selects the program's file in the Finder" : "Show in Finder: choose one entry first", isOn: rows.count == 1) { [weak self] in
            if let first { self?.showInFinder(first) }
        }
        let highlight = NSMenuItem(title: "Highlight", action: nil, keyEquivalent: "")
        if found.isEmpty { highlight.isEnabled = false } else { highlight.submenu = ProcessHighlightMenu.menu(found.map(\.highlight)) { [weak self] in self?.highlight($0, rows) } }
        let collapse = item("Collapse by Default", "The programs that it started are folded away when it appears. What you open stays open.", isOn: !found.isEmpty) { [weak self] in self?.toggleCollapsed(rows) }
        collapse.state = ProcessHighlightMenu.state(found.count(where: \.isCollapsed), of: found.count)
        // #3183
        let free = found.filter { $0.isAlwaysInBackground || ProcessBackgroundKeeper.refusal(path: $0.key.path) == nil }
        let always = item(ProcessAlwaysWords.title, free.isEmpty ? ProcessAlwaysWords.not(found.first.flatMap { ProcessBackgroundKeeper.refusal(path: $0.key.path) } ?? "the entry is gone")
            : ProcessAlwaysWords.tip, isOn: !free.isEmpty) { [weak self] in self?.toggleBackground(rows) }
        always.state = ProcessHighlightMenu.state(free.count(where: \.isAlwaysInBackground), of: free.count)
        let remove = item(found.count > 1 ? "Remove \(Self.entries(found.count))" : "Remove", "Takes the comment, the highlight and Always in Background away (Delete). Command-Z brings them back while this window is open.",
                          isOn: !found.isEmpty) { [weak self] in self?.remove(rows) }
        return [finder, .separator(), always, highlight, collapse, .separator(), remove]
    }
}
