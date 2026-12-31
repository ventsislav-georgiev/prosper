import Foundation
import ProcessMemoryCore

// #3455: a list of another program while the person looks at it: its rows with their ticks, and its scripts and keys as text.
// Nothing here runs or looks up anything of it, and nothing of it is kept once the sheet is gone.

/// The file is a stranger's. Signs without a picture and those that turn a text around are written out, as in the summary, and a
/// letter keeps three marks at most.
enum ProcessLabForeignText {
    static let longest = 300, longestLine = 10_000

    /// One line. No more of a long text is looked at than is shown.
    static func line(_ text: String, max: Int = longest) -> String { clean(text, max: max, isScript: false, lineMax: .max) }
    /// Line breaks and tabs stay.
    ///
    /// - Parameter lineMax: a longer line goes on in the next one: macOS lays out a line as a whole.
    static func script(_ text: String, lineMax: Int = .max) -> String { clean(text, max: .max, isScript: true, lineMax: lineMax) }

    private static func clean(_ text: String, max: Int, isScript: Bool, lineMax: Int) -> String {
        var out = String.UnicodeScalarView(), last: Unicode.Scalar?, marks = 0, count = 0, inLine = 0
        for scalar in text.unicodeScalars {
            defer { last = scalar }
            if isScript, scalar == "\n" || scalar == "\r" {
                if scalar != "\n" || last != "\r" { out.append("\n") }
                (marks, inLine) = (0, 0)
                continue
            }
            guard count < max else {
                out.append("\u{2026}")
                break
            }
            count += 1
            inLine += 1
            if inLine > lineMax {
                out.append("\n")
                inLine = 1
            }
            if 0x20..<0x7F ~= scalar.value || (isScript && scalar == "\t") {
                marks = 0
                out.append(scalar)
            } else if isHidden(scalar, after: last) {
                marks = 0
                out.append(contentsOf: "\\u{\(String(scalar.value, radix: 16, uppercase: true))}".unicodeScalars)
            } else {
                let category = scalar.properties.generalCategory
                marks = category == .nonspacingMark || category == .enclosingMark ? marks + 1 : 0
                if marks <= 3 { out.append(scalar) }
            }
        }
        return String(out)
    }

    private static func isHidden(_ scalar: Unicode.Scalar, after last: Unicode.Scalar?) -> Bool {
        // What joins the parts of an emoji stays there, and only there.
        if scalar.value == 0x200D || scalar.value == 0xFE0F, let last, last.value > 0x7F, last.properties.isEmoji || last.value == 0xFE0F { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{2800}"
        }
    }
}

/// The list and what is worked out of it once, off the main thread.
struct ProcessLabForeignRows: Sendable {
    let list: ForeignList
    /// As our own list would hold them.
    let lines: [KeptLine]
    /// For each row: the one behind the last that lies inside it, and the one it lies in (-1: none).
    let ends: [Int], parents: [Int]
    /// #3475: the notes as they are shown, so that no hidden sign is taken with them.
    let notes: String
    private let names: [String]
    /// Of each script with its title, in the notes.
    private let sizes: [Int]

    init(_ list: ForeignList) {
        self.list = list
        notes = ProcessLabForeignText.script(list.notes)
        lines = list.file().lines
        var ends = [Int](repeating: list.rows.count, count: list.rows.count), parents = [Int](repeating: -1, count: list.rows.count), open: [Int] = []
        for at in list.rows.indices {
            while let last = open.last, list.rows[last].depth >= list.rows[at].depth {
                ends[last] = at
                open.removeLast()
            }
            parents[at] = open.last ?? -1
            open.append(at)
        }
        (self.ends, self.parents) = (ends, parents)
        names = list.rows.map { Self.folded(ProcessLabForeignText.line($0.name)) }
        sizes = list.scripts.map { Self.piece($0, list).utf8.count }
    }

    var count: Int { list.rows.count }
    func hasInside(_ at: Int) -> Bool { ends[at] > at + 1 }
    func name(_ at: Int) -> String {
        let row = list.rows[at]
        return row.name.isEmpty ? (row.kind == .group ? "Group" : "No name") : ProcessLabForeignText.line(row.name)
    }

    // MARK: finding

    private static func folded(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }

    /// The rows with this text in their name, and those above them.
    func found(_ text: String) -> [Bool] {
        let text = Self.folded(text)
        var found = [Bool](repeating: false, count: count), needed = 0
        for at in names.indices.reversed() where list.rows[at].depth < needed || names[at].contains(text) {
            needed = list.rows[at].depth
            found[at] = true
        }
        return found
    }

    /// In their order, without those inside a closed one.
    func shown(_ found: [Bool]?, closed: Set<Int>) -> [Int] {
        var shown: [Int] = [], at = 0
        shown.reserveCapacity(count)
        while at < count {
            if found?[at] != false { shown.append(at) }
            at = !closed.isEmpty && closed.contains(at) ? ends[at] : at + 1
        }
        return shown
    }

    // MARK: scripts for the notes

    static let heading = "Scripts, not run"

    private static func piece(_ script: ForeignText, _ list: ForeignList) -> String {
        let title = ProcessLabForeignWords.title(script), owner = script.row.map { ProcessLabForeignText.line(list.rows[$0].name) } ?? ""
        return "\n\n" + title + (owner.isEmpty || owner == title ? "" : " (\(owner))") + "\n" + ProcessLabForeignText.script(script.text)
    }

    /// How many belong to the whole list and to no row. With a part of the rows they stay behind, as the notes do.
    var scriptsOfList: Int { list.scripts.count { $0.row == nil } }

    /// Those of the chosen rows, and with all rows those of the list too.
    func scripts(of chosen: [Bool], isPart: Bool) -> [Int] { list.scripts.indices.filter { at in list.scripts[at].row.map { chosen[$0] } ?? !isPart } }

    /// Whole ones only, in their order.
    func fitting(_ scripts: [Int], in room: Int) -> [Int] {
        var room = room - Self.heading.utf8.count
        return scripts.filter { at in
            guard sizes[at] <= room else { return false }
            room -= sizes[at]
            return true
        }
    }

    func text(of scripts: [Int]) -> String { scripts.isEmpty ? "" : Self.heading + scripts.map { Self.piece(list.scripts[$0], list) }.joined() }
}

/// Which rows are to be taken. A row above a chosen one always comes too, so it is chosen with it.
struct ProcessLabForeignTicks: Sendable {
    enum State { case none, part, all }

    /// Row by row.
    private(set) var chosen: [Bool]
    /// How many are chosen of a row and those inside it.
    private var inside: [Int]
    private(set) var count = 0

    init(_ rows: ProcessLabForeignRows) {
        (chosen, inside) = ([Bool](repeating: false, count: rows.count), [Int](repeating: 0, count: rows.count))
        setAll(true, rows)
    }

    mutating func setAll(_ isOn: Bool, _ rows: ProcessLabForeignRows) {
        for at in chosen.indices { (chosen[at], inside[at]) = (isOn, isOn ? rows.ends[at] - at : 0) }
        count = isOn ? chosen.count : 0
    }

    func state(_ at: Int, _ rows: ProcessLabForeignRows) -> State { inside[at] == 0 ? .none : inside[at] == rows.ends[at] - at ? .all : .part }

    /// The row with all that lies inside it.
    mutating func set(_ at: Int, _ isOn: Bool, _ rows: ProcessLabForeignRows) {
        let old = inside[at]
        for one in at..<rows.ends[at] { (chosen[one], inside[one]) = (isOn, isOn ? rows.ends[one] - one : 0) }
        var change = inside[at] - old, above = rows.parents[at]
        while above >= 0 {
            inside[above] += change
            // A group is there for what lies in it: with nothing left it goes too. A value has a tick of its own.
            let isEmpty = inside[above] == 1 && rows.list.rows[above].kind == .group
            if isOn ? !chosen[above] : chosen[above] && isEmpty {
                chosen[above] = isOn
                inside[above] += isOn ? 1 : -1
                change += isOn ? 1 : -1
            }
            above = rows.parents[above]
        }
        count += change
    }
}

/// What is taken, for the work off the main thread.
struct ProcessLabForeignOrder: Sendable {
    let rows: ProcessLabForeignRows
    /// Nil: all rows, and the notes.
    let chosen: [Bool]?
    let scripts: [Int]
    /// The list that is there, when the rows are added to it.
    let mine: KeptList?

    /// Tried before anything of the present list changes.
    func file() -> Result<KeptFile, KeptRefusal> {
        let file = rows.list.file(taking: chosen.map { chosen in Set(chosen.indices.filter { chosen[$0] }) }, notes: rows.notes, scripts: rows.text(of: scripts))
        var trial = KeptList()
        do throws(KeptRefusal) {
            try trial.open(file)
            if let mine { _ = try mine.merged(with: file) }
        } catch { return .failure(error) }
        return .success(file)
    }
}

/// What the sheet shows, and what the person has chosen in it.
@MainActor
final class ProcessLabForeign: ObservableObject {
    enum Part: String, CaseIterable { case rows = "Rows", texts = "Texts", summary = "Summary" }
    typealias Search = @Sendable (@escaping @Sendable () -> [Bool]) async -> [Bool]

    let rows: ProcessLabForeignRows, lines: [String], name: String, url: URL, isAdding: Bool, locale: Locale
    /// Bytes of the notes that are there already, when the rows are added to them.
    private let mine: Int

    @Published var part = Part.rows
    @Published private(set) var ticks: ProcessLabForeignTicks
    @Published var keepsScripts = false { didSet { if keepsScripts != oldValue { settle() } } }
    /// Why the chosen rows cannot be taken.
    @Published private(set) var problem: String?
    @Published private(set) var isTaking = false
    /// How many of the scripts for the notes are too long for them. Those that stay behind with a part are not among them.
    @Published private(set) var left = 0
    private var fitting: [Int] = []

    /// Numbers of the rows in the table, from the top.
    private(set) var shown: [Int] = []
    private(set) var finding = ""
    var selected: Int?
    private var found: [Bool]?, closed: Set<Int> = [], closedFound: Set<Int> = [], turn = 0
    /// For the table: other rows, or other ticks.
    var onRows: () -> Void = {}, onTicks: () -> Void = {}
    /// Seam: a row lets the answers come in another order.
    var search: Search = { await ProcessDetailWork.files($0) }

    /// - Parameter problem: of all rows, as they are chosen first.
    init(_ rows: ProcessLabForeignRows, lines: [String], problem: String?, name: String, url: URL, isAdding: Bool, mine: Int, locale: Locale) {
        (self.rows, self.lines, self.problem, self.name, self.url) = (rows, lines, problem, name, url)
        (self.isAdding, self.mine, self.locale) = (isAdding, mine, locale)
        ticks = ProcessLabForeignTicks(rows)
        shown = rows.shown(nil, closed: [])
    }

    var parts: [Part] { hasTexts ? Part.allCases : [.rows, .summary] }
    var isPart: Bool { ticks.count < rows.count }
    /// A list without rows can still have notes.
    var canTake: Bool { !isTaking && problem == nil && (ticks.count > 0 || rows.count == 0) }

    // MARK: rows

    func isOpen(_ at: Int) -> Bool { !(found == nil ? closed : closedFound).contains(at) }
    /// While a text is looked for, all is open first, and what is closed then is not kept.
    func setOpen(_ at: Int, _ isOpen: Bool) {
        guard rows.hasInside(at), self.isOpen(at) != isOpen else { return }
        if found == nil { if isOpen { closed.remove(at) } else { closed.insert(at) } } else if isOpen { closedFound.remove(at) } else { closedFound.insert(at) }
        arrange()
    }

    private func arrange() {
        shown = rows.shown(found, closed: found == nil ? closed : closedFound)
        onRows()
    }

    /// Off the main thread; an older answer is passed over.
    func find(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != finding else { return }
        finding = text
        turn += 1
        guard !text.isEmpty else {
            found = nil
            return arrange()
        }
        let mine = turn, rows = rows, search = search
        Task { [weak self] in
            let answer = await search { rows.found(text) }
            guard let self, turn == mine else { return }
            (found, closedFound) = (answer, [])
            arrange()
        }
    }

    // MARK: ticks

    func state(_ at: Int) -> ProcessLabForeignTicks.State { ticks.state(at, rows) }

    /// A half tick becomes a whole one.
    func turn(_ at: Int) {
        guard !isTaking, rows.list.rows.indices.contains(at) else { return }
        ticks.set(at, state(at) != .all, rows)
        changed()
    }
    /// Of the whole list, also those that were not found.
    func turnAll(_ isOn: Bool) {
        guard !isTaking else { return }
        ticks.setAll(isOn, rows)
        changed()
    }
    private func changed() {
        if problem != nil { problem = nil }
        settle()
        onTicks()
    }

    // MARK: scripts for the notes

    /// Rows with scripts are chosen, or all are and the list has some.
    var canKeepScripts: Bool { !rows.list.scripts.isEmpty && (!isPart || rows.list.scripts.contains { $0.row.map { ticks.chosen[$0] } ?? false }) }

    private func settle() {
        guard keepsScripts, canKeepScripts else {
            fitting = []
            if left != 0 { left = 0 }
            return
        }
        let all = rows.scripts(of: ticks.chosen, isPart: isPart), theirs = isPart ? 0 : rows.notes.utf8.count
        // Two for the empty line between one part of the notes and the next.
        fitting = rows.fitting(all, in: KeptFrame.notesLimit - (theirs > 0 ? theirs + 2 : 0) - (mine > 0 ? mine + 2 : 0))
        if left != all.count - fitting.count { left = all.count - fitting.count }
    }

    /// What a part leaves behind, whether scripts are kept or not.
    var staysWords: String { ProcessLabForeignWords.stays(rows.scriptsOfList, locale) }
    var leftWords: String { ProcessLabForeignWords.left(left, ofRows: isPart && rows.scriptsOfList > 0, locale) }

    // MARK: taking

    func order(_ mine: KeptList?) -> ProcessLabForeignOrder {
        ProcessLabForeignOrder(rows: rows, chosen: isPart ? ticks.chosen : nil, scripts: fitting, mine: mine)
    }
    func take(_ isOn: Bool, problem new: String? = nil) {
        if isTaking != isOn { isTaking = isOn }
        if let new { problem = new }
    }

    // MARK: texts

    var hasTexts: Bool { textCount > 0 }
    /// The notes first, then the scripts and the keys.
    var textCount: Int { (rows.list.notes.isEmpty ? 0 : 1) + rows.list.scripts.count + rows.list.keys.count }

    func textTitle(_ at: Int) -> (title: String, owner: String) {
        switch ProcessLabForeignWords.entry(at, rows.list) {
        case .notes: ("Notes", "Of the whole list")
        case .script(let script): (ProcessLabForeignWords.title(script), script.row.map(rows.name) ?? "Of the whole list")
        case .keys(let keys): ("Keys: " + ProcessLabForeignWords.keys(keys), rows.name(keys.row))
        }
    }

    private var textTurn = 0
    /// Cleaned off the main thread. It answers only for the last one that was asked for.
    func text(_ at: Int, _ then: @escaping @MainActor (String) -> Void) {
        textTurn += 1
        let mine = textTurn, list = rows.list
        Task { [weak self] in
            let text = await ProcessDetailWork.files { ProcessLabForeignWords.text(at, list) }
            if self?.textTurn == mine { then(text) }
        }
    }
}

enum ProcessLabForeignWords {
    static func title(_ script: ForeignText) -> String { script.title.isEmpty ? "Script" : ProcessLabForeignText.line(script.title) }
    static func keys(_ keys: ForeignKeys) -> String { ProcessLabForeignText.line(keys.keys.joined(separator: " + ")) }

    enum Entry { case notes, script(ForeignText), keys(ForeignKeys) }
    /// - Parameter at: below `textCount`.
    static func entry(_ at: Int, _ list: ForeignList) -> Entry {
        let at = list.notes.isEmpty ? at : at - 1
        if at < 0 { return .notes }
        return list.scripts.indices.contains(at) ? .script(list.scripts[at]) : .keys(list.keys[at - list.scripts.count])
    }

    static func text(_ at: Int, _ list: ForeignList) -> String {
        switch entry(at, list) {
        case .notes: return ProcessLabForeignText.script(list.notes, lineMax: ProcessLabForeignText.longestLine)
        case .script(let script): return ProcessLabForeignText.script(script.text, lineMax: ProcessLabForeignText.longestLine)
        case .keys(let keys):
            let title = ProcessLabForeignText.line(keys.title)
            return self.keys(keys) + (title.isEmpty ? "" : "\n" + title) + "\n\nOnly to look at: these keys do nothing here."
        }
    }

    static func kind(_ row: ForeignRow, _ own: KeptKind?, locale: Locale) -> String {
        if let own { return KeptWords.kind(own, locale: locale) }
        return switch row.kind {
        case .group: "Group"
        case .number(let type): KeptWords.kind(type)
        case .text: "Text"
        case .bytes: "Row of bytes"
        case .bits: "Part of a byte"
        case .address: "Address"
        case .custom(let name): name.isEmpty ? "Own type" : "Own type: " + ProcessLabForeignText.line(name)
        case .every: "Any type"
        case .grouped: "Several values"
        case .script: "Script"
        case .unknown: "Not known"
        }
    }

    /// As our own list writes it; the hint has all of it. Empty: there is none.
    static func address(_ row: ForeignRow) -> (text: String, hint: String) {
        switch row.place {
        case .at(let place): (ProcessLabForeignText.line(PlaceText.short(place)), ProcessLabForeignText.line(PlaceText.whole(place)))
        case .pointer(let place, let steps):
            (ProcessLabForeignText.line(PlaceText.short(place)), ProcessLabForeignText.line(PlaceText.whole(place)) + (steps.count == 1 ? "\nThen 1 pointer" : "\nThen \(steps.count) pointers"))
        case .none, .missing, .holdsScript: ("", "")
        }
    }

    static func why(_ row: ForeignRow) -> String { row.marks.map(ForeignListWords.mark).joined(separator: " ") }

    static func state(_ state: ProcessLabForeignTicks.State) -> String {
        switch state {
        case .none: "not chosen"
        case .part: "partly chosen"
        case .all: "chosen"
        }
    }

    static func chosen(_ count: Int, of all: Int, _ locale: Locale) -> String {
        "\(count.formatted(.number.locale(locale))) of \(all.formatted(.number.locale(locale))) chosen"
    }
    /// - Parameter scripts: how many belong to the whole list.
    static func stays(_ scripts: Int, _ locale: Locale) -> String {
        let what = scripts == 0 ? "the notes of the list" : scripts == 1 ? "the notes and 1 script of the whole list"
            : "the notes and \(scripts.formatted(.number.locale(locale))) scripts of the whole list"
        return "Only a part is taken: \(what) stay behind."
    }
    /// - Parameter ofRows: others stay behind for another reason, so it says which ones are counted.
    static func left(_ count: Int, ofRows: Bool = false, _ locale: Locale) -> String {
        let whose = ofRows ? " of the chosen rows" : ""
        return count == 1 ? "1 script\(whose) does not fit into the notes and stays behind."
            : "\(count.formatted(.number.locale(locale))) scripts\(whose) do not fit into the notes and stay behind."
    }
}
