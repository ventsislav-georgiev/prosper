import AppKit
import ProsperClipboard
import ProsperCore
import SwiftUI

// #3129: a flat list for the pages of one program's window: columns to sort, move, widen and hide, a filter over it, and Copy.
// It knows nothing of what its rows are: a page gives the columns once and the rows at each reading.

struct PlainListColumn: Identifiable, Sendable {
    /// Stored, never shown.
    let id: String
    let title: String, hint: String
    /// At the usual text size.
    let width: Double
    var isRight = false
    var isUsual = true
    /// Has the width that the others leave, until the person changes it.
    var isWide = false
    /// A text that is too long loses its middle: of a path the file's name counts.
    var isCutInMiddle = false
    /// The first click begins with A; else with the largest.
    var isText: Bool { !isRight }
}

struct PlainListCell: Equatable, Sendable {
    enum Order: Equatable, Sendable { case unknown, number(Double), text(String) }
    let text: String, order: Order
    var hint: String?, isDim = false, isBold = false
    /// #3132: when `text` is only its beginning: what the filter looks in and Copy takes.
    var whole: String?

    /// With what it is sorted by; by its text when there is no number.
    init(_ text: String, _ number: Double? = nil, hint: String? = nil, isDim: Bool = false) {
        (self.text, self.hint, self.isDim) = (text, hint, isDim)
        order = number.map { $0.isNaN ? .unknown : .number($0) } ?? .text(RowMatcher.Form.folded.of(text))
    }
    /// #3135: sorted by another text than the one it shows.
    init(_ text: String, sortedBy key: String, hint: String? = nil) { (self.text, order, self.hint) = (text, .text(key), hint) }
    /// Not known: a dash that says why.
    init(unknown why: String) { self.init(ProcessCellContent.dash, unknown: why) }
    /// #3132: a word in its place; the filter does not find it, and the order does not tell it.
    init(_ word: String, unknown why: String) { (text, order, hint, isDim) = (word, .unknown, why, true) }
    /// There is none, and an empty place says it.
    init(none why: String) { (text, order, hint, isDim) = ("", .unknown, why, true) }
}

struct PlainListRow: Identifiable, Equatable, Sendable {
    let id: String
    /// One for each column of the page, shown or not.
    private let made: PlainListCells
    var cells: [PlainListCell] { made.all }
    /// nil: the page has no such column.
    func cell(_ place: Int) -> PlainListCell? { made.cell(place) }
    var makesCells: Bool { made.make != nil }
    /// What VoiceOver says for the row.
    let spoken: String
    var kind: ProcessRowKind?
    /// All its known texts, for the filter.
    let words: String
    /// #3130: `new` or `ended` for a second, over its own kind.
    var mark: ProcessRowKind?
    var isUnnamed = false
    /// #3131: the option of the page that hides this row while it is on.
    var option: String?
    /// #3237: more of them, each of which hides it too.
    var otherOptions: Set<String> = []
    /// Of what it stands for: to copy as it is, never shown.
    var path: String?
    /// The page's first menu entry, Return and a double click are for it.
    var canOpen = false
    /// #3661: false: a sum of what has no row, about which nothing can be done.
    var hasMenu = true
    /// #3428: a title over the rows below it in a list with a `treeColumn`: Copy passes it over.
    var isCaption = false
    /// #3145: its value may be a secret, shown now or not; and the column that shows one now.
    var holdsSecret = false, secretColumn: String?
    /// #3148: the program whose icon stands before the text in the list's `iconColumn`.
    var program: String?
    /// #3140: the addresses it stands for: a whole one in the filter finds it.
    var span: Range<UInt64>?
    /// #3235: in a list with a `treeColumn`: the row it stands below. The list works out the other two; nil: nothing is below it.
    var parent: String?
    fileprivate(set) var depth = 0, isOpen: Bool?
    /// #3370: the header of a group: its first two cells are its name and its count.
    fileprivate(set) var isHead = false
    var shownKind: ProcessRowKind? { mark ?? kind }
    var saidNow: String { isHead ? "\(spoken), \(isOpen == true ? "open" : "closed")" : [spoken, mark?.word, isOpen.map { $0 ? "branch open" : "branch closed" }].compactMap { $0 }.joined(separator: ", ") }

    /// `words`: what the filter looks in, when that is not the texts of the cells.
    init(id: String, cells: [PlainListCell], spoken: String, kind: ProcessRowKind? = nil, words: String? = nil) {
        (self.id, self.made, self.spoken, self.kind) = (id, PlainListCells(cells: cells), spoken, kind)
        self.words = RowMatcher.Form.folded.of(words ?? cells.lazy.filter { $0.order != .unknown }.map { $0.whole ?? $0.text }.joined(separator: "\n"))
    }
    /// #3160: `make` gives the cell at a place each time one is asked for: for a page with very many rows.
    init(id: String, count: Int, spoken: String, kind: ProcessRowKind?, make: @escaping @Sendable (Int) -> PlainListCell) {
        self.init(id: id, cells: (0..<count).map(make), spoken: spoken, kind: kind, made: PlainListCells(count: count, make: make))
    }
    private init(id: String, cells: [PlainListCell], spoken: String, kind: ProcessRowKind?, made: PlainListCells) {
        let words = PlainListRow(id: id, cells: cells, spoken: spoken).words
        (self.id, self.made, self.spoken, self.kind, self.words) = (id, made, spoken, kind, words)
    }
}

/// #3160: the cells of a row, kept or made when asked for. Kept, the eleven of a memory region take 1 KB.
struct PlainListCells: Equatable, Sendable {
    var cells: [PlainListCell] = [], count = 0
    var make: (@Sendable (Int) -> PlainListCell)?
    var all: [PlainListCell] { make.map { (0..<count).map($0) } ?? cells }
    func cell(_ place: Int) -> PlainListCell? {
        guard let make else { return cells.indices.contains(place) ? cells[place] : nil }
        return (0..<count).contains(place) ? make(place) : nil
    }
    static func == (one: Self, other: Self) -> Bool { one.all == other.all }
}

/// #3131: a choice of a page in the menu over its list: it hides the rows that name it, or the page does something with it.
struct PlainListOption: Sendable {
    /// Stored, never shown.
    let id: String
    let title: String, hint: String
    var isUsual = false
}

/// What is kept of a list, by the names of its columns.
struct PlainListLayout: Equatable {
    struct Sort: Equatable, Sendable { let column: String, ascending: Bool }
    static let widest = 2_000.0

    /// Shown, from left to right. Empty: the usual ones.
    var shown: [String] = []
    var widths: [String: Double] = [:]
    var sort: Sort?
    /// #3130: only for a page that hides them.
    var showsUnnamed = false
    /// #3131: the options that are not as they usually are.
    var turned: Set<String> = []
    /// #3370: the column whose texts the rows are grouped by.
    var group: String?

    init() {}
    init(stored: Any?) {
        guard let all = stored as? [String: Any] else { return }
        shown = (all["shown"] as? [Any] ?? []).compactMap { $0 as? String }
        for case let (name, width as Double) in all["widths"] as? [String: Any] ?? [:] where width >= 1 && width <= Self.widest { widths[name] = width }
        sort = (all["sort"] as? String).map { Sort(column: $0, ascending: all["ascending"] as? Bool ?? false) }
        showsUnnamed = all["showsUnnamed"] as? Bool ?? false
        turned = Set((all["turned"] as? [Any] ?? []).compactMap { $0 as? String })
        group = all["group"] as? String
    }
    var kept: [String: Any] {
        var all: [String: Any] = ["shown": shown, "widths": widths]
        if let sort { (all["sort"], all["ascending"]) = (sort.column, sort.ascending) }
        if showsUnnamed { all["showsUnnamed"] = true }
        if !turned.isEmpty { all["turned"] = turned.sorted() }
        if let group { all["group"] = group }
        return all
    }

    /// A name that the page does not have is passed over.
    func columns(of all: [PlainListColumn]) -> [PlainListColumn] {
        var seen = Set<String>()
        let known = shown.compactMap { name in seen.insert(name).inserted ? all.first { $0.id == name } : nil }
        return known.isEmpty ? all.filter(\.isUsual) : known
    }
}

/// #3130: the rows that have just come and the ones that have just gone, as ProcessRowMarks. A round is one reading.
struct PlainListMarks: Sendable {
    struct Ended: Sendable { let row: PlainListRow, round: Int }
    private(set) var new: [String: Int] = [:], ended: [String: Ended] = [:]
    var count: Int { new.count + ended.count }
    func has(round: Int) -> Bool { new.values.contains(round) || ended.values.contains { $0.round == round } }

    mutating func take(_ rows: [PlainListRow], after last: [PlainListRow], round: Int, off: Set<ProcessRowKind>) {
        let there = Set(rows.map(\.id)), before = Set(last.map(\.id))
        // One that macOS left out of a single list is not new.
        if !off.contains(.new) { for id in there where !before.contains(id) && ended[id] == nil { new[id] = round } }
        new = off.contains(.new) ? [:] : new.filter { there.contains($0.key) }
        ended = off.contains(.ended) ? [:] : ended.filter { !there.contains($0.key) }
        if !off.contains(.ended) { for row in last where !there.contains(row.id) { ended[row.id] = Ended(row: row, round: round) } }
    }

    mutating func expire(through round: Int) {
        guard count > 0 else { return }
        new = new.filter { $0.value > round }
        ended = ended.filter { $0.value.round > round }
    }

    func put(on row: PlainListRow) -> PlainListRow {
        var row = row
        row.mark = ended[row.id] != nil ? .ended : new[row.id] != nil ? .new : nil
        return row
    }
}

/// #3370: the rows stand in groups, by the text they show in one column.
struct PlainListGrouping: Equatable, Sendable {
    static let unknown = "Not known"
    let column: String
    /// What the rows are, for VoiceOver.
    let one: String, many: String
    /// By `id`, also those of the other columns.
    var closed: Set<String> = []

    /// Of the header. No row of a page begins so.
    func id(_ name: String) -> String { "\u{1}\(column)\u{1}\(name)" }
    func name(_ cell: PlainListCell?) -> String { cell.map { $0.order == .unknown ? Self.unknown : $0.text } ?? Self.unknown }

    /// The rows keep their order inside each group. The groups stand as their column is sorted by itself, equal ones by name
    /// and the one that is not known last. `whole`: all that no filter has looked at, for "3 of 41".
    func arranged(_ rows: [PlainListRow], of whole: [PlainListRow], _ place: Int) -> [PlainListRow] {
        var all: [String: Int] = [:], groups: [String: (order: Double, rows: [PlainListRow])] = [:]
        for row in whole { all[name(row.cell(place)), default: 0] += 1 }
        for row in rows {
            let cell = row.cell(place)
            let order: Double = switch cell?.order { case .number(let number): number; case .text: 0; case .unknown, nil: .infinity }
            groups[name(cell), default: (order, [])].rows.append(row)
        }
        var made: [PlainListRow] = []
        made.reserveCapacity(rows.count + groups.count)
        for (name, group) in groups.sorted(by: { ($0.value.order, $0.key) < ($1.value.order, $1.key) }) {
            let head = head(name, group.rows.count { $0.mark != .ended }, of: all[name] ?? 0)
            made.append(head)
            if head.isOpen == true { made += group.rows }
        }
        return made
    }

    private func head(_ name: String, _ count: Int, of whole: Int) -> PlainListRow {
        let text = count < whole ? "\(count.formatted()) of \(whole.formatted())" : count.formatted()
        var row = PlainListRow(id: id(name), cells: [PlainListCell(name), PlainListCell(text)], spoken: "\(name), group, \(text) \(max(count, whole) == 1 ? one : many)")
        (row.isHead, row.isOpen) = (true, !closed.contains(row.id))
        return row
    }
}

/// How many rows there are, without the ones that have just gone.
struct PlainListCounts: Equatable, Sendable {
    /// All but the ones that an option hides, those that fit the filter too, and the hidden ones.
    var whole = 0, fits = 0, unnamed = 0
}

/// #3130: what a new reading is put in order with. A value, so that it is done beside the main thread.
struct PlainListPast: Sendable {
    typealias Sort = PlainListLayout.Sort
    struct How: Equatable, Sendable {
        let wanted: [String], hidesUnnamed: Bool, hides: Set<String>
        /// One after the other; the last one counts most.
        let sorts: [Sort]
        /// #3235: nil: a flat list. Else the closed branches of the tree.
        var closed: Set<String>?
        /// #3370
        var group: PlainListGrouping?
        /// By an option, whatever the filter says.
        func isHidden(_ row: PlainListRow) -> Bool {
            hidesUnnamed && row.isUnnamed || row.option.map(hides.contains) ?? false || !row.otherOptions.isDisjoint(with: hides)
        }
    }
    let how: How, places: [String: Int], isMarking: Bool
    let rows: [PlainListRow], visible: [PlainListRow], marks: PlainListMarks
    /// Of the reading before; nil after a gap.
    let time: Double?
    let round: Int, era: Int, edition: Int

    /// `longest`: a reading that comes later than this marks nothing. `off`: the row colours that are switched off.
    func made(_ given: [PlainListRow], at now: Double, longest: Double, off: Set<ProcessRowKind>) -> PlainListMade {
        let old = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // The same row is the same memory: nothing of it is freed on the main thread.
        let new = given.map { row in old[row.id].flatMap { $0 == row ? $0 : nil } ?? row }
        var marks = PlainListMarks()
        if isMarking, let time, now >= time, now - time <= longest {
            marks = self.marks
            marks.take(new, after: rows, round: round, off: off)
        }
        let (all, counts) = Self.arranged(new, marks, how, places)
        return PlainListMade(rows: new, ids: Set(new.map(\.id)), visible: all, counts: counts, marks: marks, time: now, isSame: all == visible, from: self)
    }

    /// #3140: "0x104df1234"; without 0x from 8 digits, so that a size or a year is none. nil: no address, or too long for one.
    static func address(_ word: String) -> UInt64? {
        let hasMark = word.lowercased().hasPrefix("0x"), digits = hasMark ? word.dropFirst(2) : word[...]
        guard digits.count >= (hasMark ? 1 : 8), digits.allSatisfy(\.isHexDigit) else { return nil }
        return UInt64(digits, radix: 16)
    }

    static func arranged(_ rows: [PlainListRow], _ marks: PlainListMarks, _ how: How, _ places: [String: Int]) -> ([PlainListRow], PlainListCounts) {
        func fit(_ rows: [PlainListRow]) -> [PlainListRow] {
            let wanted = how.wanted.map { (text: $0, address: PlainListPast.address($0)) }
            return wanted.isEmpty ? rows : rows.filter { row in
                wanted.allSatisfy { one in
                    if let span = row.span, let address = one.address, span.contains(address) { return true }
                    return row.words.range(of: one.text, options: .literal) != nil
                }
            }
        }
        func named(_ rows: [PlainListRow]) -> [PlainListRow] {
            how.hidesUnnamed || !how.hides.isEmpty ? rows.filter { !how.isHidden($0) } : rows
        }
        let whole = named(rows)
        var all = fit(whole)
        let counts = PlainListCounts(whole: whole.count, fits: all.count, unnamed: rows.count - whole.count)
        if marks.count > 0 { all = (all + fit(named(marks.ended.values.map(\.row).sorted { $0.id < $1.id }))).map(marks.put) }
        for sort in how.sorts { all = ordered(all, by: sort, places) }
        if let closed = how.closed { all = nested(all, closed) }
        if let group = how.group, let place = places[group.column] { all = group.arranged(all, of: whole, place) }
        return (all, counts)
    }

    /// #3235: each row above the ones of its branch, which keep their order among each other; what is below a closed one is
    /// left out, and so is a row whose parent is not there.
    static func nested(_ rows: [PlainListRow], _ closed: Set<String>) -> [PlainListRow] {
        let below = Dictionary(grouping: rows, by: \.parent)
        var all: [PlainListRow] = [], left = (below[nil] ?? []).reversed().map { (row: $0, depth: 0) }
        all.reserveCapacity(rows.count)
        while let (one, depth) = left.popLast() {
            var row = one
            let inside = below[row.id] ?? []
            (row.depth, row.isOpen) = (depth, inside.isEmpty ? nil : !closed.contains(row.id))
            all.append(row)
            if row.isOpen == true { left += inside.reversed().map { (row: $0, depth: depth + 1) } }
        }
        return all
    }

    /// What is not known is last both ways; equal ones stay as they were.
    private static func ordered(_ rows: [PlainListRow], by sort: Sort, _ places: [String: Int]) -> [PlainListRow] {
        guard let place = places[sort.column] else { return rows }
        let keys = rows.map { $0.cell(place)?.order ?? .unknown }
        return keys.indices.sorted { a, b in
            switch (keys[a], keys[b]) {
            case (.unknown, .unknown): return a < b
            case (.unknown, _): return false
            case (_, .unknown): return true
            case let (.number(x), .number(y)) where x != y: return (x < y) == sort.ascending
            case let (.text(x), .text(y)) where x != y: return (x < y) == sort.ascending
            case (.number, .text): return true
            case (.text, .number): return false
            default: return a < b
            }
        }.map { rows[$0] }
    }
}

struct PlainListMade: Sendable {
    let rows: [PlainListRow], ids: Set<String>, visible: [PlainListRow], counts: PlainListCounts, marks: PlainListMarks, time: Double
    /// Nothing in sight differs.
    let isSame: Bool
    let from: PlainListPast
}

/// One list, for as long as its window is open: its page can go and come back.
@MainActor
final class PlainList: ObservableObject {
    typealias Sort = PlainListLayout.Sort
    let name: String, columns: [PlainListColumn]
    /// The order without a click; nil: as the rows come. `then`: among equal ones.
    let usual: Sort?, then: Sort?
    let places: [String: Int]
    /// #3130: the choices of a page: rows without a name can be hidden, and new and gone rows show in colour for a moment.
    let canHideUnnamed: Bool, isMarking: Bool
    /// #3131: more choices, what their hidden rows are called, and what the page does after one.
    let options: [PlainListOption]
    var hiddenWords = "without a name"
    /// #3374: while this option is on, the rows with the same text in these columns stay together; the last column counts most.
    var together: (option: String, columns: [String])?
    var onOption: (() -> Void)?
    /// #3160: other columns are shown, or in another order.
    var onColumns: (() -> Void)?
    /// What the first entry of a row's menu, Return and a double click do with a row that `canOpen`; nil: nothing.
    var opening: (title: String, hint: String, run: (PlainListRow) -> Void)?
    /// #3132: the entry is not there, instead of grey, for other rows.
    var isOpeningOnlyWhereItCan = false
    /// What else the menu copies, a line for each chosen row that has it.
    var copying: [(one: String, many: String, text: (PlainListRow) -> String?)] = []
    /// #3145: the entries of `copying` that take the value itself, also of a row that hides it.
    var secretCopies: Set<String> = []
    /// #3148: a tab of the main window: it looks like the table of the processes, and its search, keys and menus are the window's.
    struct Main {
        let iconColumn: String, icons: ProcessIcons
        var acts: [(title: String, hint: String, can: (PlainListRow) -> Bool, run: (PlainListRow) -> Void)] = []
        var onRefresh: () -> Void = {}, onPause: () -> Void = {}, onTab: (_ back: Bool) -> Bool = { _ in false }
        /// #3149: an entry about all chosen rows; before `acts`, whose entries are about one row. nil: a line.
        struct Entry { let title: String, hint: String, isEnabled: Bool, run: () -> Void }
        var entries: (_ rows: [PlainListRow]) -> [Entry?] = { _ in [] }
        /// #3149: Escape. false: there was nothing to end.
        var onEscape: () -> Bool = { false }
        /// Has the way to give the keys to the list; `pick`: with nothing selected, select a row.
        var onTable: (_ focus: @escaping (_ pick: Bool) -> Void) -> Void = { _ in }
    }
    var main: Main?
    /// #3155: as `Main.entries`, for a page of another window.
    var entries: ((_ rows: [PlainListRow]) -> [Main.Entry?])?
    /// #3169: after `entries`: those with a tick or a menu of their own.
    var items: ((_ rows: [PlainListRow]) -> [NSMenuItem])?
    /// #3562: Command-Return. false: it is not for this list.
    var onCommandReturn: ((_ rows: [PlainListRow]) -> Bool)?
    /// #3169: the tooltip of the first entry for these rows, above all why it is grey. nil: the one of `opening`.
    var openingHint: ((_ rows: [PlainListRow]) -> String?)?
    /// #3169: the Delete key while the list has the keys.
    var onDelete: (() -> Void)?
    /// #3169: a picture before the text, outside the main window; the rows are as high as there. nil: this column has none.
    struct Pictures { let icons: ProcessIcons, image: (_ row: PlainListRow, _ column: String) -> NSImage? }
    var pictures: Pictures?
    /// #3167: the program in the suggested name of a saved file; and what the panel says while a column is shown.
    var program: String?, warning: (column: String, text: String)?
    var saver = ProcessListSaver.shared
    /// #3167: why the last file was not saved, for a line under the list. #3181: or why no window was opened.
    @Published var notSaved: String?
    /// #3430: rows come at the end, and the table stays there until the person scrolls up; back at the end it follows again.
    var followsEnd = false
    /// #3169: where the filter looks.
    var searched = "in any column"
    private let keep: (PlainListLayout) -> Void
    private let highlighting: ProcessInspectorModel.Pause

    @Published private(set) var visible: [PlainListRow] = []
    /// #3370: `visible` with the headers of its groups, as the table shows it. Everything else asks `visible`: a header is no row.
    private(set) var lines: [PlainListRow] = []
    @Published private(set) var layout: PlainListLayout
    @Published private(set) var counts = PlainListCounts()
    @Published var filter = "" { didSet { if filter != oldValue { arrange() } } }
    private(set) var rows: [PlainListRow] = []
    /// By identity, also those the filter hides now.
    var selection: Set<String> = [] { didSet { if selection != oldValue { onSelect?() } } }
    /// #3103: another list follows the selected row.
    var onSelect: (() -> Void)?
    /// #3103: a row that the page selects, not the person: the table goes to it when it is drawn next.
    fileprivate(set) var sought: String?
    func select(_ id: String) {
        objectWillChange.send()
        (selection, sought) = ([id], id)
    }
    /// #3151: where the table was when its tab was left.
    var place: ProcessListPlace<String>?
    var focusField: (() -> Void)?, focusTable: (() -> Void)?

    private(set) var marks = PlainListMarks()
    private var time: Double?
    /// `era` goes up at a gap, `edition` when other rows are shown.
    private var round = 0, expired = 0, era = 0, edition = 0
    private var waits: [Int: Task<Void, Never>] = [:]
    /// #3543: rounds whose time is over while an older one still waits.
    private var over: Set<Int> = []
    /// #3140: above this many rows a filter, an order and an option are worked out beside the main thread, one at a time.
    static let mostAtOnce = 2_000
    private(set) var isArranging = false
    private var isArrangeWanted = false

    /// #3238: the sets of its columns; the window gives it the kept ones.
    let sets = ProcessSetEditor()

    init(name: String, columns: [PlainListColumn], usual: Sort? = nil, then: Sort? = nil, canHideUnnamed: Bool = false, isMarking: Bool = false,
         options: [PlainListOption] = [], layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in },
         highlighting: @escaping ProcessInspectorModel.Pause = { try await Task.sleep(for: $0) }) {
        (self.name, self.columns, self.usual, self.then, self.layout, self.keep) = (name, columns, usual, then, layout, keep)
        (self.canHideUnnamed, self.isMarking, self.highlighting, self.options) = (canHideUnnamed, isMarking, highlighting, options)
        places = Dictionary(uniqueKeysWithValues: columns.enumerated().map { ($1.id, $0) })
        if let sort = layout.sort, places[sort.column] == nil { self.layout.sort = nil }
        sets.now = { [weak self] in self?.setNow }
        sets.onClose = { [weak self] in self?.focusTable?() }
        sets.announce = {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.low.rawValue])
        }
    }

    deinit { for wait in waits.values { wait.cancel() } }

    var shownColumns: [PlainListColumn] { layout.columns(of: columns) }
    /// The one that the rows stand in now.
    var sort: Sort? { layout.sort ?? usual }
    /// #3235: the column with the triangles; its rows say what they stand below. Such a list is shown bare: the search is the page's.
    var treeColumn: String?
    /// #3428: what the list shows is a stranger's: every copy has the mark that clipboard histories pass over, and nothing is written to a file.
    var isPrivate = false
    /// #3428: a branch was opened or closed; and the rows on screen, told while the table is drawn.
    var onTurn: ((_ id: String, _ isOpen: Bool) -> Void)?, onSeen: ((_ ids: [String]) -> Void)?
    func set(closed new: Set<String>) {
        guard new != closed else { return }
        closed = new
        arrange()
    }
    private(set) var closed: Set<String> = []
    func setOpen(_ id: String, _ isOpen: Bool) {
        guard closed.contains(id) == isOpen else { return }
        if isOpen { closed.remove(id) } else { closed.insert(id) }
        defer { onTurn?(id, isOpen) }
        arrange()
    }
    func setAllOpen(_ isOpen: Bool) {
        let all = isOpen ? [] : Set(rows.compactMap(\.parent))
        guard all != closed else { return }
        closed = all
        arrange()
    }
    /// #3370: the columns a person can group by, and what the rows are called. Not together with `treeColumn`.
    var groupColumns: [String] = [], rowWords = (one: "row", many: "rows")
    /// nil: no groups.
    var group: String? { treeColumn == nil ? layout.group.flatMap { groupColumns.contains($0) ? $0 : nil } : nil }
    private var inGroups: PlainListGrouping? { group.map { PlainListGrouping(column: $0, one: rowWords.one, many: rowWords.many, closed: closed) } }
    func set(group: String?) {
        guard group != self.group else { return }
        change { $0.group = group }
        arrange()
    }
    /// Opens the groups that hold these rows. false: all were open.
    @discardableResult
    func openGroups(of ids: Set<String>) -> Bool {
        guard let inGroups, let place = places[inGroups.column] else { return false }
        let shut = closed.intersection(rows.lazy.filter { ids.contains($0.id) }.map { inGroups.id(inGroups.name($0.cell(place))) })
        guard !shut.isEmpty else { return false }
        closed.subtract(shut)
        arrange()
        return true
    }
    /// #3489: what stands in the closed groups, also what the filter does not find; without what an option hides.
    var inClosedGroups: [PlainListRow] {
        guard let inGroups, !closed.isEmpty, let place = places[inGroups.column] else { return [] }
        let how = how
        return rows.filter { closed.contains(inGroups.id(inGroups.name($0.cell(place)))) && !how.isHidden($0) }
    }
    var isFiltered: Bool { !filter.allSatisfy(\.isWhitespace) }
    var count: String? { isFiltered ? "\(counts.fits.formatted()) of \(counts.whole.formatted())" : nil }
    var hidesUnnamed: Bool { canHideUnnamed && !layout.showsUnnamed }
    func isOn(_ option: String) -> Bool { options.contains { $0.id == option && $0.isUsual != layout.turned.contains(option) } }

    // MARK: readings

    /// For the next reading; its `made` runs beside the main thread, and `take` shows it.
    func past() -> PlainListPast {
        round += 1
        return PlainListPast(how: how, places: places, isMarking: isMarking, rows: rows, visible: lines, marks: marks, time: time, round: round, era: era, edition: edition)
    }

    /// What happened meanwhile wins: another order, a filter, marks whose second is over, a gap.
    func take(_ made: PlainListMade) {
        let isOneEra = made.from.era == era
        (rows, time, marks) = (made.rows, made.time, isOneEra ? made.marks : PlainListMarks())
        if !selection.isEmpty { selection = selection.filter(made.ids.contains) }
        if isArranging { isArrangeWanted = true }           // it works on the rows before these
        let count = marks.count
        marks.expire(through: expired)
        if isOneEra, marks.count == count, made.from.how == how {
            if !made.isSame || made.from.edition != edition { show(visible: made.visible) }
            if counts != made.counts { counts = made.counts }
        } else {
            arrange()
        }
        if count > 0, marks.has(round: made.from.round) { wait(made.from.round) }
    }

    func show(_ new: [PlainListRow], at now: Double = 0, longest: Double = .infinity, off: Set<ProcessRowKind> = []) {
        take(past().made(new, at: now, longest: longest, off: off))
    }

    /// The list is not looked at for a while: the marks go now, and the next reading makes none.
    func rest() {
        era += 1
        time = nil
        for wait in waits.values { wait.cancel() }
        (waits, over) = ([:], [])
        guard marks.count > 0 else { return }
        marks = PlainListMarks()
        unmark()
    }

    /// There are no rows to show.
    func empty() {
        rest()
        (rows, selection) = ([], [])
        arrange()
    }

    private func wait(_ round: Int) {
        let highlighting = highlighting, time = ProcessMarkTime.now
        waits[round] = Task { [weak self] in
            do { try await highlighting(time) } catch { return }
            if !Task.isCancelled { self?.expire(round) }
        }
    }

    private func expire(_ round: Int) {
        waits[round] = nil
        // #3543: with another time meanwhile a later round can be over first; it waits for the older ones, which keep theirs.
        over.insert(round)
        let oldest = waits.keys.min() ?? .max
        guard let last = over.filter({ $0 < oldest }).max() else { return }
        over = over.filter { $0 > last }
        expired = max(expired, last)
        let count = marks.count
        marks.expire(through: expired)
        if marks.count != count { unmark() }
    }

    /// Takes away the marks that are no longer in `marks`; the order of the others stays.
    private func unmark() {
        // #3370: a group can end with its last row, and one that is closed says nothing of its rows.
        if group != nil {
            arrange()
            if !selection.isEmpty { selection.formIntersection(rows.map(\.id)) }
            return
        }
        var gone: [String] = []
        show(visible: visible.compactMap { row in
            guard let was = row.mark else { return row }
            let now = marks.put(on: row)
            guard was == .ended, now.mark == nil else { return now }
            gone.append(row.id)
            return nil
        })
        if !selection.isEmpty { selection.subtract(gone) }
    }

    private func show(visible new: [PlainListRow]) {
        edition += 1
        lines = new
        visible = new.first?.isHead == true ? new.filter { !$0.isHead } : new
    }

    /// Escape. false: there was nothing to empty.
    func clearFilter() -> Bool {
        guard !filter.isEmpty else { return false }
        filter = ""
        return true
    }

    /// The person's order goes on inside each group, and turns the groups when it is about one of their columns.
    private var groups: [Sort] {
        guard let together, isOn(together.option) else { return [] }
        return together.columns.map { column in sort.flatMap { $0.column == column ? $0 : nil } ?? Sort(column: column, ascending: true) }
    }

    private var how: PlainListPast.How {
        PlainListPast.How(wanted: filter.split(whereSeparator: \.isWhitespace).map { RowMatcher.Form.folded.of(String($0)) }, hidesUnnamed: hidesUnnamed, hides: Set(options.map(\.id).filter(isOn)),
                          sorts: [then, usual, layout.sort].compactMap { $0 } + groups, closed: treeColumn == nil ? nil : closed, group: inGroups)
    }

    private func arrange() {
        // One that is under way sees the new `edition`, and is done again.
        guard rows.count > Self.mostAtOnce else { return put(PlainListPast.arranged(rows, marks, how, places)) }
        guard !isArranging else { return isArrangeWanted = true }
        isArranging = true
        let rows = rows, marks = marks, how = how, places = places, edition = edition
        Task { [weak self] in
            let new = await ProcessDetailWork.kernel { PlainListPast.arranged(rows, marks, how, places) }
            guard let self else { return }
            isArranging = false
            let isOld = isArrangeWanted || self.edition != edition
            isArrangeWanted = false
            if isOld { arrange() } else { put(new) }
        }
    }

    private func put(_ new: (rows: [PlainListRow], counts: PlainListCounts)) {
        show(visible: new.rows)
        if new.counts != counts { counts = new.counts }
    }

    // MARK: the person's choices

    /// The third click is the usual order. The column that has it already is turned by the first one.
    func click(_ column: String) {
        guard let place = places[column] else { return }
        let first = columns[place].isText
        guard let now = sort, now.column == column else { return set(sort: Sort(column: column, ascending: first)) }
        let turned = Sort(column: column, ascending: !now.ascending)
        if layout.sort == nil { return set(sort: turned) }
        set(sort: now.ascending == first && turned != usual ? turned : nil)
    }

    func set(sort: Sort?) {
        guard sort != layout.sort else { return }
        change { $0.sort = sort }
        arrange()
    }

    func turnUnnamed() {
        guard canHideUnnamed else { return }
        change { $0.showsUnnamed.toggle() }
        arrange()
    }

    func turn(_ option: String) {
        guard options.contains(where: { $0.id == option }) else { return }
        change { $0.turned.formSymmetricDifference([option]) }
        arrange()
        onOption?()
    }

    /// The last one stays: without it there is no header to bring the others back.
    func toggle(_ column: String) {
        var now = shownColumns.map(\.id)
        if let at = now.firstIndex(of: column) {
            guard now.count > 1 else { return }
            now.remove(at: at)
        } else if let place = places[column] {
            // Beside the one before it in the page's own order.
            let before = columns[..<place].last { now.contains($0.id) }
            now.insert(column, at: before.flatMap { now.firstIndex(of: $0.id) }.map { $0 + 1 } ?? 0)
        }
        change { $0.shown = now }
        if !now.contains(column), layout.sort?.column == column { set(sort: nil) }
    }

    func usualColumns() {
        change { ($0.shown, $0.widths) = ([], [:]) }
        if let sort = layout.sort, !shownColumns.contains(where: { $0.id == sort.column }) { set(sort: nil) }
    }

    // #3238: the columns with their widths and the order of the rows, as a set of the main list has them.
    private var setNow: ProcessColumnSet {
        let shown = shownColumns.map(\.id)
        var look = ProcessColumnSetLook()
        look.widths = layout.widths.filter { shown.contains($0.key) }
        if let sort = layout.sort { (look.sort, look.ascending) = (sort.column, sort.ascending) }
        return ProcessColumnSet(name: "", stored: shown, look: look)
    }
    /// What is left of it here: a column that this list does not have is passed over, and without any the usual ones are shown.
    private func columns(of set: ProcessColumnSet) -> [String] {
        var layout = PlainListLayout()
        layout.shown = set.stored
        return layout.columns(of: columns).map(\.id)
    }
    func isShown(_ set: ProcessColumnSet) -> Bool { columns(of: set) == shownColumns.map(\.id) }
    func show(_ set: ProcessColumnSet) {
        let ids = columns(of: set)
        change {
            $0.shown = set.stored
            if let look = set.look {
                for id in ids { $0.widths[id] = look.widths[id] }
                $0.sort = look.sort.flatMap { ids.contains($0) ? Sort(column: $0, ascending: look.ascending) : nil }
            } else if let sort = $0.sort, !ids.contains(sort.column) { $0.sort = nil }
        }
        arrange()
    }

    func move(to order: [String]) { change { $0.shown = order } }
    func widen(_ column: String, to width: Double) { change { $0.widths[column] = min(max(width, 1), PlainListLayout.widest) } }

    private func change(_ edit: (inout PlainListLayout) -> Void) {
        var new = layout
        edit(&new)
        guard new != layout else { return }
        let isOther = new.shown != layout.shown
        layout = new
        keep(new)
        if isOther { onColumns?() }
    }
}

// MARK: - The view

/// #3140: the button beside Options.
struct PlainListRefresh {
    static let reading = "Reading\u{2026}"
    let isReading: Bool, isOn: Bool, hint: String, run: () -> Void
}

/// The filter, the list, and a line under it.
struct PlainListView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var list: PlainList
    /// In place of rows.
    let instead: String?
    let status: String
    /// Its tooltip.
    var statusHint = ""
    /// #3140: for a list that is read only when it is asked for.
    var refresh: PlainListRefresh?
    /// #3148: the list alone, where the window has the search and the status.
    var isBare = false
    /// #3103: the bar is as high as one with buttons, for a list beside such a list.
    var isLevel = false
    @State private var place = ProcessMenuPlace()

    var body: some View {
        VStack(spacing: 0) {
            if !isBare { HStack(spacing: sz(8)) {
                if list.canHideUnnamed || !list.options.isEmpty {
                    ProcessButton(title: "Options") { if let view = place.view { Self.options(list).popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.maxY), in: view) } }
                        .background(ProcessMenuAnchor(place: place))
                        .help(list.canHideUnnamed ? "What this list leaves out" : "What this list leaves out, and what stands out in it")
                        .accessibilityLabel("Options of this list")
                }
                if let refresh {
                    // As wide as the longer of its two words.
                    ZStack(alignment: .leading) {
                        ProcessButton(title: PlainListRefresh.reading) {}.hidden()
                        ProcessButton(title: refresh.isReading ? PlainListRefresh.reading : "Refresh", isOn: refresh.isOn, action: refresh.run)
                    }
                    .help(refresh.hint)
                }
                ZStack {
                    if isLevel { ProcessButton(title: "Options") {}.hidden().frame(width: 0) }
                    field
                }
                if let count = list.count {
                    Text(count).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize()
                        .accessibilityLabel("\(count) fit the filter")
                }
            }
            .padding(.horizontal, sz(6)).padding(.vertical, sz(4)) }
            Host(list: list, generation: liveTheme.generation)
                .overlay {
                    if let text = instead ?? hidden {
                        Text(text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center)
                            .padding(sz(20)).allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .top) { if !isBare { Rectangle().fill(Neon.stroke).frame(height: 1) } }
            if let problem = list.notSaved { notSaved(problem) }
            if !isBare { Text(status + (left.isEmpty || status.isEmpty ? "" : (status.hasSuffix(".") ? " " : ". ") + left)).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                .padding(.horizontal, sz(8)).frame(maxWidth: .infinity, minHeight: sz(20), alignment: .leading)
                .help(statusHint)
                .background(Neon.card)
                .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) } }
        }
    }

    private func notSaved(_ text: String) -> some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            ProcessSmallButton(title: "OK", hint: "Takes this line away", isOn: true) { [weak list] in list?.notSaved = nil }
        }
        .padding(.horizontal, sz(8)).padding(.vertical, sz(3)).frame(maxWidth: .infinity, minHeight: sz(24), alignment: .leading)
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }

    /// #3130: how many the list hides by itself.
    private var left: String { list.counts.unnamed == 0 ? "" : "\(list.counts.unnamed.formatted()) \(list.hiddenWords) \(list.counts.unnamed == 1 ? "is" : "are") hidden" }

    private var hidden: String? {
        guard list.lines.isEmpty else { return nil }
        if list.isFiltered, list.counts.whole > 0 { return "Nothing fits this \(isBare ? "search" : "filter"). Press Escape \(isBare ? "in the search field " : "")to see all \(list.counts.whole.formatted())." }
        return left.isEmpty ? nil : "\(left). \(isBare ? "The View menu" : "Options over the list") shows \(list.counts.unnamed == 1 ? "it" : "them")."
    }

    static func options(_ list: PlainList) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ hint: String, isOn: Bool, _ run: @escaping () -> Void) {
            let item = ProcessMenuItem(title: title, run: run)
            item.state = isOn ? .on : .off
            item.toolTip = hint
            menu.addItem(item)
        }
        if list.canHideUnnamed {
            add("Hide Those Without a Name", "Most of them are pipes and queues inside the program.", isOn: list.hidesUnnamed) { [weak list] in list?.turnUnnamed() }
        }
        for one in list.options { add(one.title, one.hint, isOn: list.isOn(one.id)) { [weak list] in list?.turn(one.id) } }
        return menu
    }

    private var field: some View {
        HStack(spacing: sz(5)) {
            Image(systemName: "magnifyingglass").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).accessibilityHidden(true)
            ScaledTextField(placeholder: "Filter \(list.name)", text: Binding(get: { list.filter }, set: { list.filter = $0 }), fontSize: 11, plain: true, ground: Neon.cardHi,
                            onDown: { list.focusTable?() },
                            onMake: { [weak list] field in
                                field.setAccessibilityLabel("Filter \(list?.name ?? "")")
                                list?.focusField = { [weak field] in field.map { _ = $0.window?.makeFirstResponder($0) } }
                            })
                .frame(maxWidth: .infinity)
                .help("Shows the rows that have all these words, \(list.searched) (\u{2318}F). Escape empties it.")
            if !list.filter.isEmpty {
                Button { _ = list.clearFilter() } label: { Image(systemName: "xmark.circle.fill").font(Neon.font(11)) }
                    .buttonStyle(.plain).foregroundStyle(Neon.textSecondary)
                    .help("Empty the filter (Escape)").accessibilityLabel("Empty the filter")
            }
        }
        .padding(.horizontal, sz(6)).frame(height: sz(20))
        .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
        .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
    }

    private struct Host: NSViewRepresentable {
        @ObservedObject var list: PlainList
        let generation: Int
        func makeCoordinator() -> PlainListController { PlainListController(list) }
        func makeNSView(context: Context) -> NSScrollView { context.coordinator.scroll }
        func updateNSView(_ view: NSScrollView, context: Context) {
            context.coordinator.look(at: generation)
            context.coordinator.update()
        }
    }
}

@MainActor
struct PlainListLook {
    let small = ProcessStatisticsLook(generation: 0)
    /// The fills of coloured rows.
    let table: ProcessTableLook
    let gap = sz(6)                     // as in ProcessHeaderCell
    /// #3148: a tab of the main window has the measures of the table of the processes.
    let isMain: Bool
    init(generation: Int, isMain: Bool = false) { (table, self.isMain) = (ProcessTableLook(generation: generation), isMain) }
    var rowHeight: CGFloat { isMain ? table.rowHeight : small.rowHeight }
    var headerHeight: CGFloat { isMain ? table.headerHeight : small.headerHeight }
    var digits: NSFont { isMain ? table.digits : small.digits }
    var bold: NSFont { isMain ? .monospacedDigitSystemFont(ofSize: table.digits.pointSize, weight: .semibold) : small.bold }
}

@MainActor
final class PlainListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scroll = ProcessScrollView(), table = PlainListTable()
    private let list: PlainList
    private var shown: [PlainListRow] = []
    private var look = PlainListLook(generation: -1)
    /// The table is changed by code, not by the person.
    private var isArranging = false
    /// Cells given another content, for the test that no other is touched.
    private(set) var changedCells = 0

    init(_ list: PlainList) {
        self.list = list
        super.init()
        let header = ProcessHeaderView(frame: table.headerView?.frame ?? .zero)
        header.onMenu = { [weak self] _ in self?.columnMenu() }
        table.headerView = header
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = true
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.usesAutomaticRowHeights = false
        table.style = .plain
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.gridStyleMask = .solidVerticalGridLineMask
        table.cornerView = nil
        table.setAccessibilityLabel(list.name.prefix(1).uppercased() + list.name.dropFirst())
        table.dataSource = self
        table.delegate = self
        table.onCopy = { [weak self] in self?.copySelected() }
        table.onCommandReturn = { [weak self] in self.map { $0.list.onCommandReturn?($0.selected()) == true } ?? false }
        table.onFind = { [weak list] in if list?.sets.panel == nil { list?.focusField?() } }
        table.onMenu = { [weak self] in self?.hasNoMenu($0) == true ? nil : self?.menu(row: $0, column: $1) }
        table.onOpen = { [weak self] in self?.open(row: $0) ?? false }
        if list.treeColumn != nil { table.onBranchKey = { [weak self] in self?.branchKey(open: $0) ?? false } }
        if !list.groupColumns.isEmpty { table.onBranchKey = { [weak self] in self?.groupKey(open: $0) ?? false } }
        if let main = list.main {
            (table.onRefresh, table.onPause, table.onTab, table.takesKeys, table.onEscape) = (main.onRefresh, main.onPause, main.onTab, true, main.onEscape)
            main.icons.onCome = { [weak self] in self?.fill() }
            main.onTable { [weak self] in self?.takeKeys(pick: $0) }
        }
        if list.main == nil, !list.isPrivate { table.onSave = { [weak self] in self?.save() } }       // #3167: in the main window the window has the key
        table.onDelete = list.onDelete
        if let pictures = list.pictures {
            table.takesKeys = true
            pictures.icons.onCome = { [weak self] in self?.fill() }
        }
        table.target = self
        table.doubleAction = #selector(openClicked)
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(keepPlace), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        coming = list.place
        table.onCome = { [weak self] in
            guard let self else { return }
            self.isPlaced = true
            self.tellSeen()
            if self.isFollowing { return self.goToEnd() }
            guard let place = self.coming else { return }
            self.coming = nil
            table.window?.contentView?.layoutSubtreeIfNeeded()
            table.scroll(to: place, rows: Dictionary(self.shown.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first }))
        }
        list.focusTable = { [weak table] in table.map { _ = $0.window?.makeFirstResponder($0) } }
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(roomChanged), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        applyLook()
        update()
    }

    /// #3151: the place of the table before this one, until this one is in the window; it is where it belongs.
    private var coming: ProcessListPlace<String>?, isPlaced = false
    /// #3428
    private func tellSeen() {
        guard isPlaced, let onSeen = list.onSeen else { return }
        let seen = table.rows(in: table.visibleRect)
        onSeen((seen.location..<seen.location + seen.length).compactMap { shown.indices.contains($0) ? shown[$0].id : nil })
    }
    @objc private func keepPlace() {
        tellSeen()
        noteEnd()
        guard isPlaced, table.window != nil, scroll.contentView.bounds.height > look.headerHeight else { return }
        list.place = table.listPlace { shown.indices.contains($0) ? shown[$0].id : nil }
    }

    // MARK: the end (#3430)

    /// The person is at the end, or was never away from it.
    private var isAtEnd = true, endHeight: CGFloat = 0
    /// Sorted by a column, the newest row stands anywhere.
    var isFollowing: Bool { list.followsEnd && isAtEnd && list.layout.sort == nil }
    /// The list was moved, or has another height: only the first one is the person's wish.
    private func noteEnd() {
        guard list.followsEnd, !isArranging else { return }
        let clip = scroll.contentView, height = clip.bounds.height
        guard height == endHeight else {
            endHeight = height
            if isFollowing { goToEnd() }
            return
        }
        guard let last = shown.indices.last else { return isAtEnd = true }
        isAtEnd = table.rect(ofRow: last).maxY <= clip.bounds.maxY - clip.contentInsets.bottom + look.rowHeight / 2
    }
    private func goToEnd() {
        guard let last = shown.indices.last else { return }
        let was = isArranging
        isArranging = true
        defer { isArranging = was }
        table.tile()
        table.scrollRowToVisible(last)
    }

    private func takeKeys(pick: Bool) {
        table.window?.makeFirstResponder(table)
        guard pick, table.selectedRow < 0, let first = shown.firstIndex(where: { !$0.isHead }) else { return }
        table.selectRowIndexes([first], byExtendingSelection: false)
        table.scrollRowToVisible(0)
        if first > 0 { table.scrollRowToVisible(first) }
    }

    // MARK: rows

    /// #3370: the places of the headers in the table.
    private var heads: [Int] = []

    func update() {
        isArranging = true
        defer { isArranging = false }
        arrangeColumns()
        // #3430: the row that is read stays where it is, also when older ones fall out before it.
        let read = list.followsEnd && !isFollowing ? table.listPlace { shown.indices.contains($0) ? shown[$0].id : nil } : nil
        let count = shown.count
        shown = list.lines
        let heads = shown.first?.isHead == true ? shown.indices.filter { shown[$0].isHead } : [], areMoved = heads != self.heads
        self.heads = heads
        table.showColumnLines(!shown.isEmpty)
        // Not noteNumberOfRowsChanged: rows that come by it are left see-through while the window is not drawn.
        // #3140: nor thousands one by one.
        // #3370: the table asks only then for other row views.
        if areMoved || count == 0 && !shown.isEmpty || abs(shown.count - count) > 1_000 {
            table.reloadData()
        } else if shown.count > count {
            table.insertRows(at: IndexSet(count..<shown.count), withAnimation: [])
            table.renewColumnLines()
        } else if shown.count < count {
            table.removeRows(at: IndexSet(shown.count..<count), withAnimation: [])
        }
        fill()
        var chosen = IndexSet(), left = list.selection.count
        for place in shown.indices {
            if left == 0 { break }
            if list.selection.contains(shown[place].id) { chosen.insert(place); left -= 1 }
        }
        if chosen != table.selectedRowIndexes { table.selectRowIndexes(chosen, byExtendingSelection: false) }
        if let sought = list.sought, !shown.isEmpty {
            list.sought = nil
            if let row = shown.firstIndex(where: { $0.id == sought }) { table.scrollRowToVisible(row) }
        }
        if isFollowing { goToEnd() } else if let read { table.scroll(to: read, rows: Dictionary(shown.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })) }
        keepPlace()
    }

    private func fill() {
        let ids = table.tableColumns.map(\.identifier.rawValue)
        table.enumerateAvailableRowViews { view, place in
            guard shown.indices.contains(place) else { return }
            let head = view as? PlainListHeadRowView
            guard shown[place].isHead == (head != nil) else { return }
            if let head { return head.show(shown[place], look) }
            for (n, id) in ids.enumerated() { put(shown[place], id, in: view.view(atColumn: n) as? PlainListCellView) }
            (view as? ProcessRowView)?.show(shown[place].saidNow, look.table, shown[place].shownKind)
        }
    }

    private func put(_ row: PlainListRow, _ column: String, in cell: PlainListCellView?) {
        guard let cell, let place = list.places[column], let content = row.cell(place) else { return }
        let icon = list.pictures?.image(row, column) ?? list.main.flatMap { $0.iconColumn == column ? $0.icons.image(for: row.program) : nil }
        if cell.show(content, look, row.shownKind, icon: icon, depth: row.depth, isOpen: row.isOpen) { changedCells += 1 }
    }

    // MARK: branches (#3235), as in the list of processes

    private func triangle(_ cell: NSView) {
        let place = table.row(for: cell)
        guard shown.indices.contains(place), let isOpen = shown[place].isOpen else { return }
        list.setOpen(shown[place].id, !isOpen)
    }

    /// Right opens the branch or goes to the first row of an open one. Left closes it, or goes to the row above the branch.
    private func branchKey(open: Bool) -> Bool {
        let place = table.selectedRow
        guard shown.indices.contains(place) else { return false }
        let row = shown[place]
        if open {
            guard let isOpen = row.isOpen else { return false }
            if isOpen { return go(to: place + 1) }
            list.setOpen(row.id, true)
        } else if row.isOpen == true {
            list.setOpen(row.id, false)
        } else {
            guard let parent = shown[..<place].lastIndex(where: { $0.depth < row.depth }) else { return false }
            return go(to: parent)
        }
        return true
    }
    private func go(to place: Int) -> Bool {
        guard shown.indices.contains(place) else { return false }
        table.selectRowIndexes([place], byExtendingSelection: false)
        table.scrollRowToVisible(place)
        return true
    }

    // MARK: groups (#3370)

    private func isHead(_ place: Int) -> Bool { shown.indices.contains(place) && shown[place].isHead }
    private func hasNoMenu(_ place: Int) -> Bool { shown.indices.contains(place) && (shown[place].isHead || !shown[place].hasMenu) }

    /// The table of a list that has no groups is not even told that there could be some.
    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(tableView(_:shouldSelectRow:)) { return !list.groupColumns.isEmpty }
        return super.responds(to: selector)
    }
    // Not isGroupRow: such a row is 7 points higher than the others.
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { !isHead(row) }

    /// A header is never selected, so Left closes the group of the selected row. Right opens it again: the groups that hold
    /// rows which are chosen and not seen; with nothing selected in sight, the first closed one.
    private func groupKey(open: Bool) -> Bool {
        guard list.group != nil else { return false }
        guard open else {
            guard shown.indices.contains(table.selectedRow), let head = shown[..<table.selectedRow].last(where: \.isHead) else { return false }
            list.setOpen(head.id, false)
            return true
        }
        if list.openGroups(of: list.selection) { return true }
        guard table.selectedRow < 0, let head = shown.first(where: { $0.isHead && $0.isOpen == false }) else { return false }
        list.setOpen(head.id, true)
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if isHead(row) { return nil }           // its row view has the texts
        guard let tableColumn, shown.indices.contains(row), let place = list.places[tableColumn.identifier.rawValue] else { return nil }
        let cell = table.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? PlainListCellView
            ?? PlainListCellView(list.columns[place], onTriangle: tableColumn.identifier.rawValue == list.treeColumn ? { [weak self] in self?.triangle($0) } : nil)
        put(shown[row], tableColumn.identifier.rawValue, in: cell)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if isHead(row) {
            let view = PlainListHeadRowView { [weak self] in self?.triangle($0) }
            view.show(shown[row], look)
            return view
        }
        let view = ProcessRowView()
        if shown.indices.contains(row) { view.show(shown[row].saidNow, look.table, shown[row].shownKind) }
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !isArranging { list.selection = Set(selected().map(\.id)) }
    }

    // MARK: columns

    private func arrangeColumns() {
        let wanted = list.shownColumns
        if table.tableColumns.map(\.identifier.rawValue) != wanted.map(\.id) {
            for column in table.tableColumns { table.removeTableColumn(column) }
            for column in wanted {
                let c = NSTableColumn(identifier: .init(column.id))
                c.headerCell = ProcessHeaderCell(textCell: column.title)
                c.headerCell.alignment = column.isRight ? .right : .left
                c.headerToolTip = column.hint + " Click to sort."
                c.resizingMask = .userResizingMask
                table.addTableColumn(c)
            }
            table.reloadData()
            share()
        }
        for (c, column) in zip(table.tableColumns, wanted) {
            let sort = list.sort.flatMap { $0.column == column.id ? $0 : nil }
            let title = column.title + (sort.map { $0.ascending ? " \u{2191}" : " \u{2193}" } ?? "")
            guard c.headerCell.stringValue != title || (c.headerCell.state == .on) != (sort != nil) else { continue }
            c.headerCell.state = sort == nil ? .off : .on
            c.headerCell.stringValue = title
            c.headerCell.setAccessibilityLabel(column.title + ", " + (sort.map { $0.ascending ? "sorted ascending" : "sorted descending" } ?? "not sorted"))
            table.headerView?.needsDisplay = true
        }
    }

    /// Each has its own width; the wide ones share what is left.
    private func share() {
        let was = isArranging
        isArranging = true
        defer { isArranging = was }
        room.share(table.tableColumns) { giveWidths() }
    }
    private lazy var room = ProcessColumnRoom(scroll.contentView)
    /// #3395: the window, or a scroll bar that takes room. Not under the mouse, and not before the column that brought the bar is told of.
    @objc private func roomChanged() {
        tellSeen()
        noteEnd()
        if !isDragged(), room.isKnown(table.tableColumns) { share() }
    }
    private func giveWidths() {
        // By what the table has: the list can be a moment ahead of it.
        let columns = table.tableColumns.compactMap { list.places[$0.identifier.rawValue] }.map { list.columns[$0] }, scale = Double(ThemeRuntime.scale)
        var widths = columns.map { ((list.layout.widths[$0.id] ?? $0.width) * scale).rounded() }
        let wide = columns.indices.filter { columns[$0].isWide && list.layout.widths[columns[$0].id] == nil }
        var left = max(Double(scroll.contentView.bounds.width).rounded(.down) - widths.reduce(0, +), 0)
        for (n, place) in wide.enumerated() {
            let part = (left / Double(wide.count - n)).rounded(.down)
            widths[place] += part
            left -= part
        }
        for (c, width) in zip(table.tableColumns, widths) {
            c.minWidth = sz(24)
            c.maxWidth = PlainListLayout.widest * scale
            if c.width != width { c.width = width }
        }
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) { list.click(tableColumn.identifier.rawValue) }
    func tableViewColumnDidMove(_ notification: Notification) {
        if !isArranging { list.move(to: table.tableColumns.map(\.identifier.rawValue)) }
    }
    func tableViewColumnDidResize(_ notification: Notification) {
        guard !isArranging, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn else { return }
        list.widen(column.identifier.rawValue, to: Double(column.width / ThemeRuntime.scale))
        // #3151: the wide ones take the rest at once. Not under the mouse: the column would run away from the pointer.
        if isDragged() { RunLoop.main.perform(inModes: [.default]) { [weak self] in MainActor.assumeIsolated { self?.share() } } } else { share() }
    }
    /// The edge of a column is held by the mouse; the default mode of the run loop comes back when it is let go.
    lazy var isDragged: () -> Bool = { [weak table] in (table?.headerView?.resizedColumn ?? -1) >= 0 }

    // MARK: look

    func look(at generation: Int) {
        guard generation != look.table.generation else { return }
        look = PlainListLook(generation: generation, isMain: list.main != nil || list.pictures != nil)
        applyLook()
        fill()
    }

    private func applyLook() {
        (list.main?.icons ?? list.pictures?.icons)?.use(points: look.table.icon)
        table.rowHeight = look.rowHeight
        table.backgroundColor = look.small.background
        table.gridColor = look.small.line
        scroll.backgroundColor = look.small.background
        if table.headerView?.frame.height != look.headerHeight {
            table.headerView?.frame.size.height = look.headerHeight
            scroll.tile()
        }
        table.headerView?.needsDisplay = true
        share()
        if isFollowing { goToEnd() }
    }

    // MARK: menus and copy

    /// #3130. nil: the selected one, by Return. false: this page opens nothing.
    private func open(row: Int?) -> Bool {
        let rows = row.map { shown.indices.contains($0) ? [shown[$0]] : [] } ?? selected()
        guard let opening = list.opening else { return false }
        if rows.count == 1, let one = rows.first, one.canOpen { opening.run(one) }
        return true
    }
    @objc private func openClicked() { _ = open(row: table.clickedRow) }

    private func selected() -> [PlainListRow] { table.selectedRowIndexes.compactMap { shown.indices.contains($0) ? shown[$0] : nil } }
    private func texts(_ row: PlainListRow, _ columns: [PlainListColumn]) -> String {
        Self.line(columns.compactMap { list.places[$0.id] }.map(row.cell).map { $0?.whole ?? $0?.text ?? "" })
    }
    /// #3229: one row of what Copy takes, here and in the list of processes. A tab or a line end inside a value would make
    /// another column or row of it: every control character is a space, as in a saved file.
    static func line(_ cells: [String]) -> String { cells.map(ProcessText.shown).joined(separator: "\t") }
    /// #3229: the entries of a row's menu that copy, here and in the list of processes. `column`: the title of the one under the pointer.
    static func copyItems(_ column: String?, canCopy: Bool, canCopyAll: Bool,
                          copy: @escaping () -> Void, copyColumn: @escaping () -> Void, copyAll: @escaping () -> Void) -> [NSMenuItem] {
        let items = [ProcessMenuItem(title: "Copy", run: copy)] + (column.map { [ProcessMenuItem(title: "Copy \"\($0)\"", run: copyColumn)] } ?? [])
        for item in items { item.isEnabled = canCopy }
        let all = ProcessMenuItem(title: "Copy All", run: copyAll)
        all.isEnabled = canCopyAll
        return items + [all]
    }
    /// #3145: a secret has the mark that clipboard histories pass over, Prosper's own too. Text and mark come in one step: a
    /// history that looks in between would take the text.
    static func put(_ lines: [String], isSecret: Bool = false) {
        guard !lines.isEmpty else { return }
        let text = lines.joined(separator: "\n")
        Pasteboard.general.clearContents()
        guard isSecret else { return _ = Pasteboard.general.setString(text, forType: .string) }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker))
        Pasteboard.general.writeObjects([item])
    }
    private func showSecret(_ rows: [PlainListRow], _ columns: [PlainListColumn]) -> Bool {
        list.isPrivate || rows.contains { row in row.secretColumn != nil && columns.contains { $0.id == row.secretColumn } }
    }
    private func copySelected() {
        let rows = selected(), columns = list.shownColumns
        Self.put(rows.filter { !$0.isCaption }.map { texts($0, columns) }, isSecret: showSecret(rows, columns))
    }

    private func add(_ title: String, to menu: NSMenu, isOn: Bool = false, isEnabled: Bool = true, _ run: @escaping () -> Void) {
        let item = ProcessMenuItem(title: title, run: run)
        item.state = isOn ? .on : .off
        item.isEnabled = isEnabled
        menu.addItem(item)
    }

    /// #3167. A question in the window waits for its answer first.
    private func save() {
        guard list.saver.isFree(table.window) else { return }
        list.save(in: table.window)
    }

    /// Which columns are shown: for the header.
    func columnMenu() -> NSMenu {
        let menu = NSMenu(), shown = Set(list.shownColumns.map(\.id))
        menu.autoenablesItems = false
        for column in list.columns {
            let isOn = shown.contains(column.id)
            add(column.title, to: menu, isOn: isOn, isEnabled: !isOn || shown.count > 1) { [weak list] in list?.toggle(column.id) }
            menu.items.last?.toolTip = column.hint
        }
        menu.addItem(.separator())
        if !list.isPrivate { menu.addItem(list.sets.menu(isOn: list.isShown) { [weak self] in
            self?.list.show($0)
            self?.update()
            self?.share()
        })
        }
        add("Usual Columns", to: menu) { [weak self] in
            self?.list.usualColumns()
            self?.update()
            self?.share()           // when only the widths differ
        }
        return menu
    }

    /// `row` and `column` under the pointer; -1: none. What the header does by mouse is here too, for the keyboard.
    func menu(row: Int, column: Int) -> NSMenu {
        if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let menu = NSMenu(), rows = selected(), columns = list.shownColumns, hasRows = shown.contains { !$0.isHead }
        menu.autoenablesItems = false
        let canOpen = rows.count == 1 && rows.first?.canOpen == true
        if let opening = list.opening, canOpen || !list.isOpeningOnlyWhereItCan {
            add(opening.title, to: menu, isEnabled: canOpen) { rows.first.map(opening.run) }
            menu.items.last?.toolTip = list.openingHint?(rows) ?? opening.hint
        }
        for copying in list.copying {
            let lines = rows.compactMap(copying.text), isSecret = list.isPrivate || list.secretCopies.contains(copying.one) && rows.contains(where: \.holdsSecret)
            add(lines.count > 1 ? copying.many : copying.one, to: menu, isEnabled: !lines.isEmpty) { Self.put(lines, isSecret: isSecret) }
        }
        for entry in list.entries?(rows) ?? list.main?.entries(rows) ?? [] {
            guard let entry else { menu.addItem(.separator()); continue }
            add(entry.title, to: menu, isEnabled: entry.isEnabled, entry.run)
            menu.items.last?.toolTip = entry.hint
        }
        for item in list.items?(rows) ?? [] { menu.addItem(item) }
        for act in list.main?.acts ?? [] {
            add(act.title, to: menu, isEnabled: rows.count == 1 && rows.allSatisfy(act.can)) { rows.first.map(act.run) }
            menu.items.last?.toolTip = act.hint
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let under = columns.indices.contains(column) ? columns[column] : nil
        Self.copyItems(under?.title, canCopy: !rows.isEmpty, canCopyAll: hasRows, copy: { [weak self] in self?.copySelected() },
                       copyColumn: { [weak self] in
                           guard let self, let under else { return }
                           Self.put(rows.filter { !$0.isCaption }.map { self.texts($0, [under]) }, isSecret: showSecret(rows, [under]))
                       }, copyAll: { [weak self] in
                           guard let self else { return }
                           let all = shown.filter { !$0.isHead }
                           Self.put([Self.line(columns.map(\.title))] + all.filter { !$0.isCaption }.map { self.texts($0, columns) }, isSecret: showSecret(all, columns))
                       }).forEach(menu.addItem)
        menu.addItem(.separator())
        let order = NSMenu()
        order.autoenablesItems = false
        add("Usual Order", to: order, isOn: list.layout.sort == nil) { [weak list] in list?.set(sort: nil) }
        for column in columns {
            add(column.title, to: order, isOn: list.layout.sort?.column == column.id) { [weak list] in list?.click(column.id) }
        }
        for (title, below) in [("Sort By", order), ("Columns", columnMenu())] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = below
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if list.isPrivate { menu.items.last.map(menu.removeItem); return menu }
        add("Save\u{2026}", to: menu, isEnabled: hasRows) { [weak self] in self?.save() }
        menu.items.last?.toolTip = !hasRows ? ProcessListSaver.none : "Writes this list to a file, as it is shown"
        menu.items.last?.keyEquivalent = "s"
        return menu
    }
}

extension NSTableView {
    /// Rows that are inserted have no lines between the columns until the lines are asked for again (seen in a window that is not drawn).
    func renewColumnLines() {
        let lines = gridStyleMask
        gridStyleMask = []
        gridStyleMask = lines
    }
    /// #3151: none in an empty list, where they would run through its sentence.
    func showColumnLines(_ isOn: Bool) {
        let lines: NSTableView.GridLineStyle = isOn ? .solidVerticalGridLineMask : []
        if gridStyleMask != lines { gridStyleMask = lines }
    }
}

/// #3151: the rows on screen with their distance from the upper edge, and how far the list was moved to the side.
struct ProcessListPlace<ID: Hashable> {
    var rows: [(id: ID, offset: CGFloat)]
    /// It was not scrolled down: then it stays at the top, whatever row is there now.
    var isTop: Bool
    var x: CGFloat
}

/// #3151: SwiftUI makes its views without a size. A permanent scroll bar takes its width from it, and the parts would be
/// laid out with a negative one. It is laid out again as soon as it has a size.
final class ProcessScrollView: NSScrollView {
    override func tile() {
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        if frame.width > bar, frame.height > bar { super.tile() }
    }
}

extension NSTableView {
    func listPlace<ID: Hashable>(_ id: (Int) -> ID?) -> ProcessListPlace<ID>? {
        guard let clip = enclosingScrollView?.contentView, clip.bounds.height > 0 else { return nil }
        let top = clip.bounds.minY + clip.contentInsets.top
        guard top > 0.5 || clip.bounds.minX > 0.5 else { return nil }
        let seen = rows(in: NSRect(x: 0, y: max(top, 0), width: max(bounds.width, 1), height: clip.bounds.height))
        let ids = (seen.location..<seen.location + seen.length).compactMap { place in id(place).map { (id: $0, offset: rect(ofRow: place).minY - clip.bounds.minY) } }
        return ProcessListPlace(rows: ids, isTop: top <= 0.5, x: clip.bounds.minX)
    }

    /// The first of its rows that is still there comes back to its place.
    func scroll<ID>(to place: ProcessListPlace<ID>, rows: [ID: Int]) {
        guard let scroll = enclosingScrollView else { return }
        tile()              // it has the height of all its rows, which may have come a moment ago
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin.x = place.x
        if !place.isTop, let (row, offset) = place.rows.lazy.compactMap({ one in rows[one.id].map { ($0, one.offset) } }).first {
            bounds.origin.y = rect(ofRow: row).minY - offset
        }
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }
}

final class PlainListTable: NSTableView {
    var onCopy: (() -> Void)?, onFind: (() -> Void)?
    /// nil: the selected row. false: the key is for somebody else.
    var onOpen: ((_ row: Int?) -> Bool)?
    var onCommandReturn: (() -> Bool)?
    var onMenu: ((_ row: Int, _ column: Int) -> NSMenu?)?
    /// #3148: only in the main window, as in ProcessNSTableView.
    var onRefresh: (() -> Void)?, onPause: (() -> Void)?, onTab: ((_ back: Bool) -> Bool)?, takesKeys = false, onEscape: (() -> Bool)?
    /// #3151: it came into a window, a moment later.
    var onCome: (() -> Void)?
    /// #3169, #3167
    var onDelete: (() -> Void)?, onSave: (() -> Void)?
    /// #3235: only in a tree. false: the key is the system's.
    var onBranchKey: ((_ open: Bool) -> Bool)?

    /// The tab before this one had the keys, and its list goes only after this one has come.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.onCome?() } }
        guard takesKeys, window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            if let self, let window, window.firstResponder === window { window.makeFirstResponder(self) }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let place = convert(event.locationInWindow, from: nil)
        return onMenu?(row(at: place), column(at: place))
    }

    @objc func copy(_ sender: Any?) { onCopy?() }

    override func keyDown(with event: NSEvent) {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 36 || event.keyCode == 76, held.isEmpty, !event.isARepeat, onOpen?(nil) == true { return }
        if event.keyCode == 123 || event.keyCode == 124, held.isEmpty, onBranchKey?(event.keyCode == 124) == true { return }
        if event.keyCode == 48, held.isEmpty || held == .shift, onTab?(held == .shift) == true { return }
        if event.keyCode == 53, held.isEmpty, !event.isARepeat, onEscape?() == true { return }
        if event.keyCode == 51 || event.keyCode == 117, held.isEmpty, let onDelete {
            if !event.isARepeat { onDelete() }
            return
        }
        super.keyDown(with: event)
    }

    /// Command-F from anywhere in the window, the others while the list has the keys.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ProcessNSTableView.isCommand("f", event), let onFind { onFind(); return true }
        if let onRefresh, ProcessNSTableView.isCommand("r", event) {
            if !event.isARepeat { onRefresh() }
            return true
        }
        if let onPause, window?.firstResponder === self, ProcessNSTableView.isCommand("p", event) {
            if !event.isARepeat { onPause() }
            return true
        }
        if let onSave, window?.firstResponder === self, ProcessNSTableView.isCommand("s", event) {
            if !event.isARepeat { onSave() }
            return true
        }
        if window?.firstResponder === self, event.keyCode == 36 || event.keyCode == 76,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command, !event.isARepeat, onCommandReturn?() == true { return true }
        if window?.firstResponder === self, !event.isARepeat {
            if ProcessNSTableView.isCommand("c", event) { onCopy?(); return true }
            if ProcessNSTableView.isCommand("a", event) { selectAll(nil); return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// #3370: the header of a group, over all columns; it looks like the groups of the Statistics page. The row says its texts itself.
final class PlainListHeadRowView: NSTableRowView {
    let title = NSTextField(labelWithString: ""), count = NSTextField(labelWithString: ""), triangle = NSButton(title: "", target: nil, action: nil)
    private let onTriangle: (NSView) -> Void
    private var row: PlainListRow?, look: PlainListLook?

    init(onTriangle: @escaping (NSView) -> Void) {
        self.onTriangle = onTriangle
        super.init(frame: .zero)
        triangle.target = self
        triangle.action = #selector(press)
        triangle.isBordered = false
        triangle.imagePosition = .imageOnly
        triangle.refusesFirstResponder = true
        triangle.sendAction(on: .leftMouseDown)
        for label in [title, count] { label.setAccessibilityElement(false) }
        for view in [triangle, title, count] as [NSView] { addSubview(view) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    @objc private func press() { onTriangle(self) }

    func show(_ new: PlainListRow, _ look: PlainListLook) {
        guard new != row || look.table.generation != self.look?.table.generation else { return }
        (row, self.look, needsDisplay, needsLayout) = (new, look, true, true)
        let cells = new.cells, isOpen = new.isOpen == true
        (title.stringValue, count.stringValue) = (cells.first?.text ?? "", cells.last?.text ?? "")
        (title.font, title.textColor, count.font, count.textColor) = (look.bold, look.small.text, look.digits, look.small.text)
        triangle.image = NSImage(systemSymbolName: isOpen ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: sz(9), weight: .semibold))
        triangle.contentTintColor = look.small.text
        triangle.toolTip = (isOpen ? "Close" : "Open") + " this group (\(isOpen ? "Left" : "Right") Arrow)"
        triangle.setAccessibilityLabel((isOpen ? "Close" : "Open") + " the group \(title.stringValue)")
        setAccessibilityLabel(new.saidNow)
    }

    override func layout() {
        super.layout()
        guard let look else { return }
        var left = look.gap
        triangle.frame = NSRect(x: left, y: 0, width: look.table.indent, height: bounds.height)
        left += look.table.indent + look.gap / 2
        for label in [title, count] {
            let size = label.intrinsicContentSize, width = min(size.width.rounded(.up) + 1, max(bounds.width - left - look.gap, 0))
            label.frame = NSRect(x: left, y: ((bounds.height - size.height) / 2).rounded(), width: width, height: size.height)
            left += width + look.gap
        }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        look?.small.raised.setFill()
        bounds.fill()
    }
    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawSeparator(in dirtyRect: NSRect) {}
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

final class PlainListCellView: NSView {
    let label = NSTextField(labelWithString: "")
    private(set) var content: PlainListCell?
    /// #3148: only in the column that has one.
    private(set) var icon: NSImageView?
    private var kind: ProcessRowKind?, generation: Int?, gap: CGFloat = 0, side: CGFloat = 0
    /// #3235: only in the column of the tree.
    private(set) var triangle: NSButton?
    private let onTriangle: ((NSView) -> Void)?
    private var depth = 0, isOpen: Bool?, indent: CGFloat = 0

    init(_ column: PlainListColumn, onTriangle: ((NSView) -> Void)? = nil) {
        self.onTriangle = onTriangle
        super.init(frame: .zero)
        identifier = .init(column.id)
        label.alignment = column.isRight ? .right : .left
        label.lineBreakMode = column.isCutInMiddle ? .byTruncatingMiddle : .byTruncatingTail
        label.allowsExpansionToolTips = true
        addSubview(label)
        guard onTriangle != nil else { return }
        let button = NSButton(title: "", target: self, action: #selector(pressTriangle))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.refusesFirstResponder = true
        button.sendAction(on: .leftMouseDown)
        addSubview(button)
        triangle = button
    }
    @objc private func pressTriangle() { onTriangle?(self) }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// true: something differed.
    func show(_ new: PlainListCell, _ look: PlainListLook, _ kind: ProcessRowKind?, icon image: NSImage? = nil, depth: Int = 0, isOpen: Bool? = nil) -> Bool {
        if let image, icon?.image !== image { put(image) }
        let old = content, isRestyled = generation != look.table.generation
        let isMoved = triangle != nil && (depth != self.depth || isOpen != self.isOpen)
        guard new != old || isRestyled || kind != self.kind || isMoved else { return false }
        if let triangle, isMoved || isRestyled || new.text != old?.text || kind != self.kind {
            (self.depth, self.isOpen, indent, needsLayout) = (depth, isOpen, look.table.indent, true)
            triangle.isHidden = isOpen == nil
            triangle.image = NSImage(systemSymbolName: isOpen == true ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: sz(9), weight: .semibold))
            triangle.contentTintColor = look.table.paint(kind)?.dim ?? look.small.dim
            triangle.setAccessibilityLabel((isOpen == true ? "Close" : "Open") + " the branch of \(new.text)")
        }
        if isRestyled || new.isDim != old?.isDim || kind != self.kind {
            let paint = look.table.paint(kind)
            label.textColor = new.isDim ? paint?.dim ?? look.small.dim : paint?.text ?? look.small.text
            icon?.contentTintColor = paint?.dim ?? look.small.dim       // the general picture; an app keeps its colours
            if isRestyled { (gap, side, needsLayout) = (look.gap, look.table.icon, true) }
        }
        if isRestyled || new.isBold != old?.isBold { label.font = new.isBold ? look.bold : look.digits }
        (content, self.kind, generation) = (new, kind, look.table.generation)
        if label.stringValue != new.text { label.stringValue = new.text }
        if label.toolTip != new.hint {
            label.toolTip = new.hint
            label.setAccessibilityHelp(new.hint)
        }
        return true
    }

    private func put(_ image: NSImage) {
        if icon == nil {
            let view = NSImageView()
            view.imageScaling = .scaleProportionallyDown
            view.setAccessibilityElement(false)         // the row says its name
            addSubview(view)
            (icon, generation) = (view, nil)            // its colour and its place come with the next lines of `show`
        }
        icon?.image = image
    }

    override func layout() {
        super.layout()
        var left = icon == nil ? gap : 2 * gap + side
        if let triangle {
            left += CGFloat(depth) * indent
            triangle.frame = NSRect(x: left, y: 0, width: indent, height: bounds.height)
            left += indent + gap / 2
        }
        let height = label.intrinsicContentSize.height
        icon?.frame = NSRect(x: gap, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
        label.frame = NSRect(x: left, y: ((bounds.height - height) / 2).rounded(), width: max(bounds.width - left - gap, 0), height: height)
    }
}
