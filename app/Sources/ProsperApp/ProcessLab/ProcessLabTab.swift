import Foundation
import ProcessMemoryCore

/// #3601: one search of Process Lab with its results: the panel as it was filled in, and the rows that are held. The session has them all and is
/// the only one that changes them; it asks the tool for each and brings each its own news and answers. All else is of the window.
@MainActor
final class ProcessLabTab: ObservableObject {
    /// "Search 2". None is given twice.
    let number: Int
    @Published var panel: ScanPanel
    /// Why a search did not begin, or what went wrong with it, where the panel has no words for it.
    @Published var words: String?
    /// Those that are on screen and read. While others are read, some that are not on screen any more.
    @Published private(set) var hits: [ProcessLabHit] = []
    /// Of all hits, also of a program that ended.
    @Published private(set) var count = 0
    /// The hits are as they were last seen: the program ended.
    @Published var isOld = false
    /// Another number with each other list, and never that of a list of another tab: rows and values asked for before do not count.
    @Published private(set) var listTurn: Int

    /// #3602: the name that the person gave it. It is here and nowhere else: in no log, file or setting, and the tool does not hear of it.
    @Published private(set) var given: String?
    /// Its search ended while another tab was on screen, and nobody has seen it since.
    @Published var isUnseen = false

    /// #3602: what the window shows for this search and not for another; it comes back with the tab.
    struct Desk {
        /// Beside the buttons of the hits: what became of the last press.
        var note: String?
        /// Of the hits, by their places in the list.
        var chosen = IndexSet()
        var libraryText = "" { didSet { if libraryText != oldValue { libraryFault = nil } } }
        var libraryFault: LibraryRangeFault?
        /// From and To as the library filled them in.
        var libraryRange: (start: String, end: String)?
    }
    @Published var desk = Desk()
    /// Of the table: which results show their values, and how far it was scrolled, in points and in rows.
    var opened = ProcessLabOpened(), top = (x: 0.0, row: 0.0)

    /// #3600: the number of its results in the tool; nil: it has sent none, or the tool made none for it. `hasSet`: the tool has made them.
    var set: Int?, hasSet = false
    var newSearch: (number: Int, timer: AnyObject)?

    /// Which hits these are: another edition after each search and each step back.
    private struct Listed: Equatable { let edition: Int, count: Int, base: Int }
    private var edition = 0, listed: Listed?
    /// What the hits are.
    private(set) var subject = ScanSubject.number(.int32)
    /// #3447: of bits and several values: what was searched for last, and one step back.
    private(set) var sought: ScanSought?
    private var soughtBefore: ScanSought?
    /// #3458: of the search whose old values are shown.
    var shownSought: ScanSought? { panel.base == .last ? sought : panel.baseSought }

    /// The rows held, those around the place looked at. They begin at `wanted.lowerBound`.
    struct Page {
        var wanted = 0..<0, rows: [MemoryRow] = []
        /// There are no more, whatever the count says.
        var isWhole = false
        var held: Range<Int> { wanted.lowerBound..<wanted.lowerBound + rows.count }
    }
    var page = Page()
    /// The places that are on screen. None while another tab is shown.
    var seen = 0..<0
    /// #3602: the last of them, for when it is shown again.
    var lastSeen = 0..<0

    init(_ number: Int, locale: Locale, listTurn: Int) { (self.number, panel, self.listTurn) = (number, ScanPanel(locale: locale), listTurn) }

    /// #3602: with nothing in it the tab has its own name again.
    func rename(_ typed: String) {
        let new = LabText.clean(typed, most: Self.longestName)
        given = new.isEmpty ? nil : new
    }
    static let longestName = 40

    /// Whether the tool keeps something for it: these hits, or those that Undo brings back.
    var holdsResults: Bool { (panel.found ?? 0) > 0 || panel.newSearch != nil }

    /// From the press until its end is told.
    var isSearching: Bool { if case .searching = panel.phase { true } else { false } }

    /// Those of the rows on screen that exist, as many as one page has.
    var onScreen: Range<Int> {
        let there = seen.clamped(to: 0..<count)
        return there.lowerBound..<there.lowerBound + min(there.count, MemorySearch.most)
    }

    /// A search is over, or a run of one.
    func searched() { edition += 1 }

    /// Other hits than before.
    func land(_ new: ScanSubject, _ searched: ScanSought?, isFirst: Bool) {
        subject = new
        soughtBefore = sought
        // Changed and Not changed say nothing new of them.
        if let searched { sought = searched } else if isFirst { sought = nil }
    }

    func wentBack() {
        edition += 1
        sought = soughtBefore
    }

    /// Whether these are still the hits that were listed. Those of a program that ended stay.
    func list(_ nextTurn: () -> Int) {
        guard !isOld else { return }
        let new = panel.found.map { Listed(edition: edition, count: max(0, $0), base: panel.baseNumber) }
        guard new != listed else { return }
        listed = new
        listTurn = nextTurn()
        page = Page()
        // What was said, chosen and looked at was of the hits before.
        if desk.note != nil { desk.note = nil }
        if !desk.chosen.isEmpty { desk.chosen = [] }
        (opened, top, lastSeen) = (ProcessLabOpened(), (0, 0), 0..<lastSeen.count)
        if !hits.isEmpty { hits = [] }
        if count != new?.count ?? 0 { count = new?.count ?? 0 }
    }

    func publish() {
        let rows = onScreen.clamped(to: page.held)
        let isHex = panel.fields.isHex
        // Until other rows are read, those from before stay. Each says by itself which it is.
        if rows.isEmpty, !onScreen.isEmpty, !page.isWhole { return }
        let new = rows.map { ProcessLabHit($0, page.rows[$0 - page.wanted.lowerBound], subject, sought: shownSought, hex: isHex, locale: panel.locale) }
        if new != hits { hits = new }
    }

    /// The tool has just written these values.
    func wrote(_ values: [UInt64: [UInt8]]) {
        for place in page.rows.indices {
            if let new = values[page.rows[place].address], new.count == page.rows[place].old.count { page.rows[place].now = new }
        }
        publish()
    }
}
