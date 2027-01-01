import AppKit
import ProcessMemoryCore
import ProsperEngineKernel

/// #3566: where a text lies, and how long it was when it was found. Never the text.
struct ProcessTextsPlace: Equatable, Sendable {
    let address: UInt64, length: UInt32, form: TextForm
    init(_ text: MemoryText) { (address, length, form) = (text.address, text.length, text.form) }

    var spot: MemorySpot { MemorySpot(address: address, count: MemoryTextFinder.wanted(length)) }
    /// With what lies there now, as the tool itself says it of a text. nil: it could not be read.
    func text(_ bytes: [UInt8]?) -> MemoryText {
        let now: MemoryText.Now = if let bytes {
            MemoryTextFinder.shown(bytes, form, isAll: bytes.count == Int(length)).map { .text($0) } ?? .noText
        } else { .unreadable }
        return MemoryText(address: address, length: length, form: form, now: now)
    }
}

/// #3566: the texts that a filter goes through.
struct ProcessTextsSource {
    let all: Int
    /// The look whose texts they are; nil: a list of its own, by address.
    let look: UInt32?
    /// Some from here on, as they are now; none is the end.
    let page: @MainActor (_ from: Int, _ isWanted: @escaping @MainActor () -> Bool) async -> Result<[MemoryText], MemoryNo>
}

/// #3566: what is asked for before a filter begins. It goes with the line it is typed in, and is never stored.
struct ProcessTextsQuestion: Equatable {
    static let wrong = "This is not a valid expression.", longest = 1_000
    static func tooLong(_ locale: Locale) -> String { "A filter takes \(longest.formatted(.number.locale(locale))) characters at most." }
    var typed = "", isExpression = false, matchesCase = false

    var matcher: RowMatcher {
        var search = RowSearch(text: typed)
        if isExpression { search.toggle(.regex) }
        if matchesCase { search.toggle(.matchCase) }
        return RowMatcher(search, ofPrograms: false)
    }
    private var isTooLong: Bool { typed.utf16.count > Self.longest }
    func whyNot(_ locale: Locale) -> String? { isTooLong ? Self.tooLong(locale) : matcher.problem == nil ? nil : Self.wrong }
    /// Nothing typed is no filter.
    var mayBegin: Bool { !isTooLong && matcher.hides }
}

/// #3565, #3566: what both kinds of windows with texts share: how the access stands, the rows on screen and some around them, read once
/// when they come there, their menu and Copy. After the end of the access the rows stay, as old.
@MainActor
class ProcessTextsRows: ObservableObject, ProcessLabRowsSource {
    enum Phase: Equatable { case asking, open, over(String) }
    /// Rows that are read above and below those on screen.
    static let around = 50
    static let mostCopied = 10_000, mostBytesCopied = 1 << 20
    /// Of one question for texts by their addresses, so that others come between.
    static let mostBytesAsked = 256 << 10
    static let asks = ProcessBytesModel.asks, lost = "The texts could not be read. Look for them again."
    static let notRead = "Not read", noText = "No longer there", unreadable = "Cannot be read", unseen = "Only signs that cannot be seen"

    let program: ProcessLabChoice, line: ProcessBytesLine, locale: Locale, now: () -> Date

    @Published private(set) var phase = Phase.asking
    /// What became of the last press.
    @Published var note: String?
    /// Of the rows that are shown, or of the look that found them.
    @Published var readAt: Date?
    /// The line for a filter is open.
    @Published var question: ProcessTextsQuestion?

    /// Whose rows and answers count. nil: nothing can be read now.
    var number: UInt32?
    private var seen = 0..<0, from = 0, rows: [MemoryText] = []
    private var isAsking = false, isBehind = false
    /// What is held is to be read once more.
    private var isStale = false
    private var copying: Task<Void, Never>?
    var rowsTurn = 0

    /// By the person: asks again. The answer: why not.
    var onAsk: () -> String? = { nil }
    var onCancel: () -> Void = {}
    /// Opens the window with the bytes at a text.
    var onBytes: (ClosedRange<UInt64>) -> Void = { _ in }
    /// Opens a window with those that fit. The answer: why not.
    var onFilter: (ProcessTextsSource, RowMatcher) -> String? = { _, _ in nil }
    weak var pane: ProcessLabRowsPane?
    weak var questionField: NSTextField?
    var say: (String) -> Void = {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    init(_ program: ProcessLabChoice, line: ProcessBytesLine, now: @escaping () -> Date, locale: Locale) {
        (self.program, self.line, self.now, self.locale) = (program, line, now, locale)
    }
    deinit { copying?.cancel() }

    /// In the window, never in its title.
    var name: String {
        let name = ProcessText.shown(program.name)
        return name.isEmpty ? "Without a name" : name
    }

    // MARK: what each kind says for itself

    /// Some of these rows, from the first on.
    func part(_ mine: UInt32, _ wanted: Range<Int>, _ isWanted: @escaping @MainActor () -> Bool) async -> Result<[MemoryText], MemoryNo> { .success([]) }
    func opened() {}
    /// The access has ended while something ran.
    func cutOff() {}
    /// Rows could not be read, and it is not for now.
    func failed(_ why: String) { tell(why) }
    /// Something of the window can be seen again.
    func appeared() {}
    /// nil: there is nothing to filter now.
    var source: ProcessTextsSource? { nil }
    var whyNoFilter: String? { phase == .open && number != nil ? nil : oldWords }
    var oldWords: String { "Prosper does not read this program any more. Ask again first." }
    var countWords: String { " " }
    /// From 0 to 1, while something runs. nil: not known yet.
    var done: Double? { nil }
    var isRunning: Bool { false }
    /// Why these are not all.
    var under: String? { nil }
    /// In place of rows.
    var instead: String? { nil }

    // MARK: the states

    func take(_ state: ProcessMemoryDesk.State) {
        switch state {
        case .asking: phase = .asking
        case .open:
            guard phase != .open else { return }
            (phase, note) = (.open, nil)
            opened()
        case .over(let reason): end(reason.sentence)
        case .closed: if phase == .asking || phase == .open { end("Access to this program has ended.") }
        }
    }

    /// The rows stay, and nothing more is asked for.
    private func end(_ why: String) {
        phase = .over(why)
        cutOff()
        letGo()
        pane?.renew()
    }
    func letGo() {
        copying?.cancel()
        (number, isAsking, isBehind, isStale) = (nil, false, false, false)
        if question != nil { question = nil }
    }
    /// The window is closed.
    func stop() { letGo() }

    func askAgain() {
        guard case .over = phase else { return }
        note = onAsk()
    }

    /// Why there is no access, and how old the rows are.
    var access: String? {
        let old = number == nil && rowCount > 0 ? readAt.map { "Old texts, read on \($0.formatted(Date.FormatStyle(locale: locale).day().month().hour().minute().second()))." } : nil
        let why: String? = switch phase {
        case .asking: Self.asks
        case .open: nil
        case .over(let why): why
        }
        let all = [old, why].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }

    /// Something of the window can be seen. Covered, it asks for no row; what the person began goes on.
    var isVisible = false {
        didSet {
            guard isVisible, !oldValue else { return }
            appeared()
            if !isHeld { ask() }
        }
    }

    /// The rows, and all that is still under way for them.
    func drop() {
        letGo()
        (from, rows, seen, readAt) = (0, [], 0..<0, nil)
        rowsTurn += 1
    }
    func tell(_ words: String) {
        note = words
        say(words)
    }

    // MARK: the rows

    func rowsSeen(_ new: Range<Int>) {
        guard new != seen else { return }
        seen = new
        if !isHeld { ask() }
    }
    private var held: Range<Int> { from..<from + rows.count }
    private var onScreen: Range<Int> { seen.clamped(to: 0..<rowCount) }
    private var isHeld: Bool { !isStale && onScreen.clamped(to: held) == onScreen }

    /// What is on screen once more; covered, when it is seen again.
    func readAgain() {
        isStale = true
        if isVisible { ask() }
    }

    /// For the rows on screen and some around them. One question at a time; what was scrolled past meanwhile is not asked for.
    private func ask() {
        let look = onScreen
        guard let number, !look.isEmpty else { return }
        guard !isAsking else { return isBehind = true }
        let isAgain = isStale
        (isAsking, isBehind, isStale) = (true, false, false)
        let first = max(0, look.lowerBound - Self.around), wanted = first..<min(rowCount, look.upperBound + Self.around, first + MemoryTextsPage.most)
        Task { [weak self] in await self?.ask(number, wanted, isAgain) }
    }

    private func ask(_ mine: UInt32, _ wanted: Range<Int>, _ isAgain: Bool) async {
        // Covered, nothing is asked, nor gone on with.
        let answer = await page(mine, wanted) { [weak self] in self?.isVisible == true }
        // Of another look, or of an access that has ended: nothing of it is shown.
        guard mine == number else { return }
        isAsking = false
        switch answer {
        case .success(let new):
            (rows, from, readAt) = (new, wanted.lowerBound, now())
            pane?.renew()
            if isAgain { say("Read again") }
        case .failure(.over): if isAgain { isStale = true }         // covered meanwhile, or the desk says it
        case .failure(.busy): tell(MemoryNo.busy.words ?? Self.lost)
        case .failure(let no): failed(no.words ?? Self.lost)
        }
        if isBehind, !isHeld { ask() }
    }

    /// An answer may have fewer rows than were asked for: it goes on behind them. `.over`: not wanted any more.
    private func page(_ mine: UInt32, _ wanted: Range<Int>, isWanted: @escaping @MainActor () -> Bool) async -> Result<[MemoryText], MemoryNo> {
        var all: [MemoryText] = []
        while all.count < wanted.count {
            let from = wanted.lowerBound + all.count, count = min(wanted.count - all.count, MemoryTextsPage.most)
            switch await part(mine, from..<from + count, { [weak self] in self?.number == mine && isWanted() }) {
            case .success(let some):
                guard !some.isEmpty else { return .success(all) }
                all += some
            case .failure(let no): return .failure(no)
            }
        }
        return .success(all)
    }

    /// Texts of a look, by their places in its list.
    static func texts(_ line: ProcessBytesLine, _ program: ProcessLabChoice, _ number: UInt32, _ wanted: Range<Int>,
                      _ isWanted: @escaping @MainActor () -> Bool) async -> Result<[MemoryText], MemoryNo> {
        let from = wanted.lowerBound, count = wanted.count
        switch await line.ask(of: program, isWanted: isWanted, { $0.texts(number: number, from: from, count: count, $1) }) {
        case .success(.texts(let page)) where page.fits(number: number, from: from, count: count): return .success(page.rows)
        case .success: return .failure(.textsGone)
        case .failure(let no): return .failure(no)
        }
    }

    /// Texts by their addresses, whatever became of the look that found them: as many of the first ones as one question takes.
    static func texts(_ line: ProcessBytesLine, _ program: ProcessLabChoice, _ places: ArraySlice<ProcessTextsPlace>,
                      _ isWanted: @escaping @MainActor () -> Bool) async -> Result<[MemoryText], MemoryNo> {
        var room = mostBytesAsked
        let some = Array(places.prefix(MemorySearch.most).prefix {
            room -= $0.spot.count
            return room >= 0
        }), spots = some.map(\.spot)
        guard !some.isEmpty else { return .success([]) }
        switch await line.ask(of: program, isWanted: isWanted, { $0.values(spots, $1) }) {
        case .success(.values(let values)) where values.count == some.count:
            return .success(await ByteViewModel.away { zip(some, values).map { $0.text($1) } })
        case .success: return .failure(.unreadable)
        case .failure(let no): return .failure(no)
        }
    }

    func row(_ place: Int) -> MemoryText? { held.contains(place) ? rows[place - from] : nil }

    /// For the window, VoiceOver and the clipboard alike: on one line, without what cannot be seen, three accents on a letter at most. A
    /// line end or a tab parts two words, so a space stands for it. nil: there is none now.
    static func shown(_ row: MemoryText) -> String? {
        guard let text = row.text, case .text(let bytes) = row.now else { return nil }
        var spaced = String.UnicodeScalarView(), work = OutsideText.Work()
        for sign in text.unicodeScalars { spaced.append(sign.properties.isWhitespace ? " " : sign) }
        return OutsideText.clean(String(spaced), newlines: false, work: &work) + (bytes.count < Int(row.length) ? "\u{2026}" : "")
    }
    static func missing(_ row: MemoryText) -> String { row.now == .unreadable ? unreadable : noText }

    // MARK: words

    func number(_ number: Int) -> String { number.formatted(.number.locale(locale)) }
    func texts(_ count: Int) -> String { count == 1 ? "1 text" : "\(number(count)) texts" }

    // MARK: ProcessLabRowsSource

    static let address = ProcessLabRowsColumn(id: "address", title: "Address", hint: "Where the text begins", least: 120, usual: 190)
    static let text = ProcessLabRowsColumn(id: "text", title: "Text", hint: "What stood there when the row came on screen, on one line and without signs that cannot be seen", least: 200, usual: 500, isWide: true)
    var rowsVoice: String { "Texts" }
    var rowColumns: [ProcessLabRowsColumn] { [Self.address, Self.text] }
    var rowCount: Int { 0 }
    var rowSort: (column: String, isUp: Bool)? { nil }
    func clickRowColumn(_ column: String) {}

    private func words(_ one: MemoryText, _ column: String) -> String {
        switch column {
        case "address": ProcessLabFiles.hex(one.address)
        case "length": number(Int(one.length))
        case "kind": ScanWords.name(one.form)
        default: Self.shown(one) ?? Self.missing(one)
        }
    }
    func rowText(_ row: Int, _ column: String) -> ProcessLabHitCell.Text {
        guard let one = self.row(row) else { return .init(text: column == "text" ? Self.notRead : KeptTableWords.unknown, isDim: true) }
        let words = words(one, column)
        guard column == "text" else { return .init(text: words) }
        return words.isEmpty ? .init(text: Self.unseen, isDim: true) : .init(text: words, isDim: Self.shown(one) == nil)
    }
    func rowSpoken(_ row: Int) -> String {
        guard let one = self.row(row) else { return Self.notRead }
        let text = Self.shown(one).map { $0.isEmpty ? Self.unseen : $0 } ?? Self.missing(one)
        return "\(text), \(ScanWords.name(one.form)), \(one.length == 1 ? "1 byte" : "\(number(Int(one.length))) bytes"), at \(ProcessLabFiles.hex(one.address))"
    }

    /// Return and a double click: its bytes.
    func openRow(_ row: Int) -> Bool {
        guard let one = self.row(row) else { return false }
        guard number != nil else {
            tell(oldWords)
            return true
        }
        note = nil
        // The tool says no address whose end is none; a check all the same.
        let end = one.address.addingReportingOverflow(UInt64(max(one.length, 1)) - 1)
        onBytes(one.address...(end.overflow ? .max : end.partialValue))
        return true
    }

    func rowMenu(_ rows: IndexSet, present: @escaping (NSWindow) -> Void) -> [NSMenuItem] {
        func item(_ title: String, _ key: String = "", isOn: Bool = true, _ run: @escaping () -> Void) -> NSMenuItem {
            let item = ProcessMenuItem(title: title, run: run)
            (item.keyEquivalent, item.isEnabled) = (key, isOn && !rows.isEmpty)
            return item
        }
        let one = rows.count == 1 ? rows.first.flatMap { self.row($0) == nil ? nil : $0 } : nil
        let bytes = item("Show Bytes", "\r", isOn: one != nil && number != nil) { [weak self] in if let one { _ = self?.openRow(one) } }
        bytes.keyEquivalentModifierMask = []
        bytes.toolTip = number == nil ? oldWords : rows.count > 1 ? "Select one text." : "Shows the memory around this text"
        return [
            bytes, .separator(),
            item("Copy Text") { [weak self] in self?.copy(rows, .text) },
            item("Copy Address") { [weak self] in self?.copy(rows, .address) },
            item("Copy", "c") { [weak self] in self?.copy(rows, .all) },
        ]
    }

    // MARK: Copy

    enum Copied { case text, address, all }
    func copyRows(_ rows: IndexSet) { copy(rows, .all) }

    /// With the rows as they are held; others are read for it while there is access. The later one of two copies is the one wanted.
    func copy(_ places: IndexSet, _ what: Copied) {
        copying?.cancel()
        note = nil
        let part = IndexSet(places.prefix(Self.mostCopied)), held = part.compactMap(row), before = Pasteboard.general.changeCount
        guard !part.isEmpty else { return }
        guard held.count < part.count, let number else { return put(held, of: places.count, what, before) }
        copying = Task { [weak self] in
            var all: [MemoryText] = []
            for range in part.rangeView {
                let answer = await self?.page(number, range) { !Task.isCancelled }
                guard !Task.isCancelled else { return }
                switch answer {
                case .success(let some)?: all += some
                case .failure(let no)? where no != .over: return self?.tell(no.words ?? Self.lost) ?? ()
                default: return
                }
            }
            self?.put(all, of: places.count, what, before)
        }
    }

    private func put(_ rows: [MemoryText], of all: Int, _ what: Copied, _ before: Int) {
        // Something else was copied meanwhile: that stays.
        guard Pasteboard.general.changeCount == before else { return }
        var lines: [String] = [], room = Self.mostBytesCopied
        for row in rows {
            let line: String? = switch what {
            case .text: Self.shown(row)
            case .address: words(row, "address")
            case .all: rowColumns.map { words(row, $0.id) }.joined(separator: "\t")
            }
            guard let line else { continue }
            room -= line.utf8.count + 1
            if room < 0 { break }
            lines.append(line)
        }
        guard !lines.isEmpty else { return tell("Nothing was copied: there is no text.") }
        // A text of a program can be a password, so the clipboard says that nobody should keep it.
        PlainListController.put(lines, isSecret: true)
        if lines.count < all { tell("Copied \(number(lines.count)) of \(number(all)).") }
    }

    // MARK: the question for a filter

    func askFilter() {
        guard whyNoFilter == nil else { return }
        if question == nil { question = ProcessTextsQuestion() } else { focusQuestion() }
    }
    /// Its field is made, and comes into the window only after that.
    func made(_ field: NSTextField) {
        questionField = field
        DispatchQueue.main.async { [weak self] in self?.focusQuestion() }
    }
    private func focusQuestion() { if let field = questionField { field.window?.makeFirstResponder(field) } }

    /// The button and Return.
    func beginFilter() {
        guard let question, let source else { return }
        if let why = question.whyNot(locale) { return say(why) }
        guard question.mayBegin else { return }
        if let why = onFilter(source, question.matcher) { return tell(why) }
        (self.question, note) = (nil, nil)
    }
    /// The button and Escape. What was typed is gone.
    func leaveFilter() {
        question = nil
        focusRows()
    }
    func focusRows() { if let pane { pane.window?.makeFirstResponder(pane.table) } }

    // MARK: keys

    /// false: it is for somebody else.
    func key(_ event: NSEvent) -> Bool { false }
    func takes(_ letter: String, _ event: NSEvent, _ run: () -> Void) -> Bool {
        guard ProcessNSTableView.isCommand(letter, event) else { return false }
        if !event.isARepeat { run() }
        return true
    }
}
