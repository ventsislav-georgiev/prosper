import AppKit
import Combine
import ProcessMemoryCore

/// #3530: the texts in the memory of the opened program. Where they lie stays in the tool; here are only the rows on screen and a few
/// around them, as they are now, read again each second while the window can be seen. What they say, and what is typed in the filter,
/// goes to the window and the clipboard only.
@MainActor
final class ProcessLabMemoryTexts: ObservableObject, ProcessLabRowsSource {
    typealias Stand = ProcessLabRegions.Stand
    enum Look: Equatable {
        case none
        case looking(MemoryTextsProgress?)
        case found(MemoryTextsFound)
        case stopped(MemoryTextsStop)
        case refused(String)
    }
    /// Of the rows that were read last: no text any more, and not readable.
    struct Read: Equatable { var rows = 0, gone = 0, unreadable = 0 }

    /// Seconds between two readings, and from the last letter in the filter until a look begins.
    static let beat = ProcessLabRegions.beat, rest = 0.3
    /// Rows that are read above and below those on screen.
    static let around = 50
    static let leasts = [3, 4, 5, 6, 8, 10, 12, 16, 20, 24, 32, 48, 64]

    let lab: ProcessLabModel, locale: Locale
    @Published private(set) var stand = Stand.none
    /// Cleaned. Empty: no program was opened.
    @Published private(set) var program = ""
    @Published private(set) var look = Look.none
    /// A search of the person ended the look.
    @Published private(set) var gaveWay = false
    @Published private(set) var read = Read()
    /// What became of the last press.
    @Published private(set) var note: String?
    @Published var typed = "" { didSet { if typed != oldValue { begin(after: Self.rest) } } }
    @Published var readOnlyToo = false { didSet { if readOnlyToo != oldValue { begin(after: nil) } } }
    @Published var least = MemoryTextsWish.usualLeast { didSet { if least != oldValue { begin(after: nil) } } }
    var field: ProcessLabModel.Field?
    weak var pane: ProcessLabRowsPane?

    private let clock: ProcessLabClock
    private var session: ProcessLabSession { lab.session }
    private var watch: AnyCancellable?
    /// The look whose news and rows count; nil: none.
    private var number: UInt32?
    /// A look is wanted as soon as the window can be seen.
    private var isDue = false
    private var typing: AnyObject?, ticker: AnyObject?
    private var seen = 0..<0, from = 0, rows: [MemoryText] = []
    private var isAsking = false, isBehind = false
    private var copying: Task<Void, Never>?
    private(set) var rowsTurn = 0

    private var words: ProcessLabMemoryTextsWords { ProcessLabMemoryTextsWords(locale: locale) }

    init(_ lab: ProcessLabModel, clock: ProcessLabClock = .live) {
        (self.lab, self.clock, locale) = (lab, clock, lab.session.panel.locale)
        session.onTexts = { [weak self] in self?.hear($0) }
        // Told a moment before it stands there.
        watch = session.$state.removeDuplicates().sink { [weak self] in self?.follow($0) }
    }

    // MARK: the program

    private func follow(_ state: ProcessLabSession.State) {
        switch state {
        case .opening: forget(.none)
        case .open: DispatchQueue.main.async { [weak self] in self?.opened() }
        case .over: forget(stand == .open ? .ended : .refused)
        case .none: if stand != .none { forget(.closed) }
        }
    }

    private func opened() {
        guard watch != nil, session.state == .open, stand != .open else { return }
        forget(.open)
        let name = ProcessText.shown(session.program?.name ?? "")
        (program, isDue) = (name.isEmpty ? "Without a name" : name, true)
        wake()
    }

    /// Nothing of a program stays when it is gone.
    private func forget(_ new: Stand) {
        stand = .none       // what changes below begins no look
        copying?.cancel()
        drop()
        (typing, isDue, look, gaveWay, note) = (nil, false, .none, false, nil)
        if new == .none { program = "" }
        if new == .none || new == .open { (typed, readOnlyToo, least) = ("", false, MemoryTextsWish.usualLeast) }
        stand = new
    }

    /// The rows, and all that is still under way for them.
    private func drop() {
        (number, ticker, from, rows, seen) = (nil, nil, 0, [], 0..<0)
        (isAsking, isBehind) = (false, false)
        rowsTurn += 1
        if read != Read() { read = Read() }
    }

    /// The window is closed: the tool keeps no places for it.
    func close() {
        isVisible = false
        watch = nil
        session.stopTexts(keeps: false)
        session.onTexts = { _ in }
        forget(.none)
    }

    // MARK: the look

    /// Something of the window can be seen. Covered, nothing is asked and no timer runs; a look that has begun goes on in the tool.
    var isVisible = false { didSet { if isVisible != oldValue { wake() } } }

    private func wake() {
        guard isVisible, stand == .open else {
            if typing != nil { isDue = true }
            (typing, ticker) = (nil, nil)
            return
        }
        if isDue { return start() }
        guard rowCount > 0, ticker == nil else { return }
        ticker = clock.every(Self.beat) { [weak self] in self?.ask() }
        ask()
    }

    /// Something of the wish has changed. `seconds`: until nothing more was typed for so long.
    private func begin(after seconds: Double?) {
        guard stand == .open else { return }
        typing = nil
        guard isVisible else { return isDue = true }
        guard let seconds else { return start() }
        typing = clock.once(seconds) { [weak self] in self?.start() }
    }

    func lookAgain() { begin(after: nil) }

    private func start() {
        (typing, isDue) = (nil, false)
        drop()
        (gaveWay, note, look) = (false, nil, .looking(nil))
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed.unicodeScalars.count <= MemoryTextsWish.longestTyped else {
            session.stopTexts(keeps: false)
            return look = .refused(words.tooLong)
        }
        // Why nothing began was heard by then.
        number = session.findTexts(readOnlyToo: readOnlyToo, least: least, typed: typed)
        if number == nil, case .looking = look { look = .none }
    }

    /// What was found until then stays.
    func stop() { session.stopTexts(keeps: true) }

    private func hear(_ news: ProcessLabSession.TextsNews) {
        guard stand == .open, case .looking = look else { return }
        switch news {
        case .progress(let now): look = .looking(now)
        case .found(let found):
            guard found.number == number else { return }
            look = .found(found)
            rowsTurn += 1
            wake()
        case .stopped(let why): look = .stopped(why)
        case .refused(let why): look = .refused(why)
        case .gaveWay: gaveWay = true
        }
    }

    // MARK: the rows

    func rowsSeen(_ new: Range<Int>) {
        guard new != seen else { return }
        seen = new
        if !isHeld { ask() }
    }
    private var held: Range<Int> { from..<from + rows.count }
    private var isHeld: Bool { seen.clamped(to: 0..<rowCount).clamped(to: held) == seen.clamped(to: 0..<rowCount) }

    /// For the rows on screen and some around them, as they are now. One question at a time.
    private func ask() {
        let look = seen.clamped(to: 0..<rowCount)
        guard stand == .open, let number, !look.isEmpty else { return }
        guard !isAsking else { return isBehind = true }
        (isAsking, isBehind) = (true, false)
        let first = max(0, look.lowerBound - Self.around), wanted = first..<min(rowCount, look.upperBound + Self.around, first + MemoryTextsPage.most)
        Task { [weak self] in await self?.ask(number, wanted) }
    }

    private func ask(_ mine: UInt32, _ wanted: Range<Int>) async {
        // Covered, nothing is asked, nor gone on with.
        let answer = await page(mine, wanted) { $0.isVisible }
        // Of another look, or of none: nothing of it is shown.
        guard mine == number else { return }
        isAsking = false
        switch answer {
        case .success(let new)?: take(new, wanted.lowerBound)
        // Too many questions wait: the next beat asks again. An end is told by the session.
        case .failure(let no)? where no != .busy && no != .over:
            drop()
            look = .refused(no.words ?? words.lost)
        default: break
        }
        if isBehind, !isHeld { ask() }
    }

    /// An answer may have fewer rows than were asked for: it goes on behind them. nil: not wanted any more.
    private func page(_ mine: UInt32, _ wanted: Range<Int>, isWanted: (ProcessLabMemoryTexts) -> Bool) async -> Result<[MemoryText], MemoryNo>? {
        var all: [MemoryText] = []
        while all.count < wanted.count {
            guard mine == number, isWanted(self), let answer = await session.texts(mine, from: wanted.lowerBound + all.count, count: min(wanted.count - all.count, MemoryTextsPage.most)) else { return nil }
            switch answer {
            case .failure(let no): return .failure(no)
            case .success(let page):
                guard !page.rows.isEmpty else { return .success(all) }
                all += page.rows
            }
        }
        return .success(all)
    }

    private func take(_ new: [MemoryText], _ first: Int) {
        (rows, from) = (new, first)
        let now = Read(rows: new.count, gone: new.count { $0.now == .noText }, unreadable: new.count { $0.now == .unreadable })
        if now != read { read = now }
        pane?.renew()
    }

    private func row(_ place: Int) -> MemoryText? { held.contains(place) ? rows[place - from] : nil }

    /// Cleaned, for the window, VoiceOver and the clipboard alike. nil: there is none now.
    static func shown(_ row: MemoryText) -> String? {
        guard let text = row.text, case .text(let bytes) = row.now else { return nil }
        return ImageReadable.shown(text) + (bytes.count < Int(row.length) ? "\u{2026}" : "")
    }

    // MARK: words

    var isLooking: Bool { if case .looking = look { true } else { false } }
    var mayLookAgain: Bool { stand == .open && !isLooking }
    /// Beside the name of the program.
    var status: String {
        switch stand {
        case .none: ""
        case .open: note ?? ""
        case .ended: "The program has ended."
        case .closed: "The program was closed."
        case .refused: "The program was not opened."
        }
    }
    /// How many there are, and how far a look is.
    var countWords: String {
        switch look {
        case .looking(let now): words.progress(now)
        case .found(let found): words.count(found.count, read)
        case .none, .stopped, .refused: " "
        }
    }
    /// Why these are not all.
    var under: String? { if case .found(let found) = look, found.count > 0 { words.end(found, gaveWay: gaveWay) } else { nil } }
    /// In place of rows.
    var instead: String? {
        guard stand == .open else { return stand == .none ? "No program is open." : status }
        switch look {
        case .none: return nil
        case .looking: return words.looking
        case .found(let found): return found.count > 0 ? nil : words.nothing(found, gaveWay: gaveWay, isFiltered: !typed.allSatisfy(\.isWhitespace), least: least, readOnlyToo: readOnlyToo)
        case .stopped(let why): return why.words
        case .refused(let why): return why
        }
    }

    // MARK: ProcessLabRowsSource

    let rowsVoice = "Texts in the memory"
    let rowColumns = [
        ProcessLabRowsColumn(id: "address", title: "Address", hint: "Where the text begins: a loaded file and how far behind its start, or the address.", least: 120, usual: 190),
        ProcessLabRowsColumn(id: "text", title: "Text", hint: "What stands there now. Signs that cannot be seen are written out.", least: 200, usual: 460, isWide: true),
        ProcessLabRowsColumn(id: "length", title: "Length", hint: "In bytes, as it was found.", least: 84, usual: 90),
        ProcessLabRowsColumn(id: "kind", title: "Kind", hint: "How its letters lie in the memory.", least: 70, usual: 76),
    ]
    var rowCount: Int { if case .found(let found) = look { Int(clamping: found.count) } else { 0 } }
    var rowSort: (column: String, isUp: Bool)? { nil }
    func clickRowColumn(_ column: String) {}

    func rowText(_ row: Int, _ column: String) -> ProcessLabHitCell.Text {
        guard let one = self.row(row) else { return .init(text: KeptTableWords.unknown, isDim: true) }
        switch column {
        case "address": return .init(text: address(one), hint: ProcessLabFiles.hex(one.address))
        case "length": return .init(text: words.number(Int(one.length)))
        case "kind": return .init(text: ScanWords.name(one.form))
        default: return Self.shown(one).map { .init(text: ProcessLabFiles.cut($0)) } ?? .init(text: words.missing(one), isDim: true)
        }
    }
    func rowSpoken(_ row: Int) -> String {
        guard let one = self.row(row) else { return "Not read yet" }
        return "\(Self.shown(one).map(ProcessLabFiles.cut) ?? words.missing(one)), \(ScanWords.name(one.form)), \(words.bytes(Int(one.length))), at \(address(one))"
    }
    private func address(_ row: MemoryText) -> String { ProcessText.shown(lab.address(row.address)) }

    func openRow(_ row: Int) -> Bool {
        guard stand == .open, let one = self.row(row) else { return false }
        lab.showBytes(one.address)
        return true
    }

    // MARK: what one can do

    func copyRows(_ rows: IndexSet) { copy(rows) { "\($1)\t\($0)" } }

    private func copy(_ places: IndexSet, _ line: @escaping (_ text: String, _ address: String) -> String) {
        let part = IndexSet(places.prefix(ProcessLabFiles.mostCopied)), before = Pasteboard.general.changeCount
        act(part) { model, rows in
            // Something else was copied meanwhile: that stays.
            guard Pasteboard.general.changeCount == before else { return }
            // A text of a program can be a password, so the clipboard says that nobody should keep it.
            PlainListController.put(rows.map { line(Self.shown($0) ?? "", ProcessLabFiles.hex($0.address)) }, isSecret: true)
            model.note = rows.count < places.count ? model.words.copied(rows.count, of: places.count) : nil
        }
    }

    private func keep(_ places: IndexSet) {
        act(IndexSet(places.prefix(max(lab.kept.list.limits.rows - lab.kept.list.count, 1)))) { model, rows in model.note = model.lab.keepTexts(rows, of: places.count) }
    }

    /// With these rows: as they are held, and the others are asked for. The later act of two is the one wanted.
    private func act(_ places: IndexSet, _ run: @escaping @MainActor (ProcessLabMemoryTexts, [MemoryText]) -> Void) {
        copying?.cancel()
        guard !places.isEmpty, let number else { return }
        note = nil
        let held = places.compactMap(row)
        if held.count == places.count { return run(self, held) }
        copying = Task { [weak self] in
            var all: [MemoryText] = []
            for range in places.rangeView {
                guard case .success(let some)? = await self?.page(number, range, isWanted: { _ in !Task.isCancelled }) else { return }
                all += some
            }
            guard let self, !Task.isCancelled, number == self.number, !all.isEmpty else { return }
            run(self, all)
        }
    }

    func rowMenu(_ rows: IndexSet, present: @escaping (NSWindow) -> Void) -> [NSMenuItem] {
        let at = stand == .open && rows.count == 1 ? rows.first.flatMap(row)?.address : nil
        func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
            let item = ProcessMenuItem(title: title, run: run)
            item.isEnabled = stand == .open && !rows.isEmpty
            return item
        }
        let add = item("Add to List") { [weak self] in self?.keep(rows) }
        add.toolTip = "Puts the text into the list of Process Lab, where its value can be watched"
        return [
            processLabShowBytesItem(at, lab.uses), add, processLabUsesItem(at, .users, lab.uses, present: present), .separator(),
            item("Copy Text") { [weak self] in self?.copy(rows) { text, _ in text } },
            item("Copy Address") { [weak self] in self?.copy(rows) { $1 } }, .separator(),
            processLabNameItem(at) { [weak self] in if let self { present(lab.own.sheet(for: $0, "")) } },
        ]
    }
}

/// #3530: all that the window says of a look, each reason with a sentence of its own.
struct ProcessLabMemoryTextsWords {
    let locale: Locale
    func number(_ number: Int) -> String { number.formatted(.number.locale(locale)) }
    func bytes(_ count: Int) -> String { count == 1 ? "1 byte" : "\(number(count)) bytes" }
    private func texts(_ count: UInt64) -> String { count == 1 ? "1 text" : "\(number(Int(clamping: count))) texts" }

    let looking = "Looking for texts\u{2026}"
    let lost = "The texts could not be read. Look again."
    var tooLong: String { "The filter takes \(number(MemoryTextsWish.longestTyped)) characters at most." }

    func progress(_ now: MemoryTextsProgress?) -> String {
        guard let now, now.all > 0 else { return looking }
        return "\(looking) \((Double(now.done) / Double(now.all)).formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down).locale(locale))), \(texts(now.texts))"
    }

    /// Only the rows that were read can be known to be gone.
    func count(_ count: UInt64, _ read: ProcessLabMemoryTexts.Read) -> String {
        let gone = [read.gone > 0 ? "\(number(read.gone)) no longer there" : nil, read.unreadable > 0 ? "\(number(read.unreadable)) cannot be read" : nil].compactMap { $0 }
        return texts(count) + (gone.isEmpty ? "" : ". Of the \(number(read.rows)) read last: \(gone.joined(separator: ", "))")
    }

    /// Why the list is not all there is; nil: it is.
    func end(_ found: MemoryTextsFound, gaveWay: Bool) -> String? {
        guard gaveWay, found.end == .cancelled else { return found.words(locale: locale) }
        return join("Stopped, so that your search can run. These are the texts found until then.", gaps(found))
    }

    func nothing(_ found: MemoryTextsFound, gaveWay: Bool, isFiltered: Bool, least: Int, readOnlyToo: Bool) -> String {
        if found.end == .cancelled { return gaveWay ? "Stopped, so that your search can run. No text was found until then." : "Stopped. No text was found until then." }
        let none = isFiltered ? "No text of \(number(least)) or more characters fits this filter." : "No text of \(number(least)) or more characters was found."
        return join(none + (readOnlyToo ? "" : " Memory that can only be read was left out."), gaps(found))
    }

    private func gaps(_ found: MemoryTextsFound) -> String? { MemoryTextsFound(number: found.number, count: found.count, end: .done, notRead: found.notRead).words(locale: locale) }
    private func join(_ one: String, _ other: String?) -> String { [one, other].compactMap { $0 }.joined(separator: " ") }

    func missing(_ row: MemoryText) -> String { row.now == .unreadable ? "Cannot be read" : "No longer there" }
    func copied(_ count: Int, of all: Int) -> String { "Copied \(number(count)) of \(number(all))." }
    func kept(_ count: Int, of all: Int, isCut: Bool) -> String {
        (count < all ? "Added \(number(count)) of \(number(all)) texts to the list: it is full." : count == 1 ? "Added 1 text to the list." : "Added \(number(count)) texts to the list.")
            + (isCut ? " A row of the list has \(bytes(KeptLength.limit)) at most." : "")
    }
}

extension ProcessLabModel {
    /// #3530: into the kept list, each as a text of its length and reading; what became of it, in words.
    func keepTexts(_ rows: [MemoryText], of all: Int) -> String {
        let words = ProcessLabMemoryTextsWords(locale: session.panel.locale)
        let new = rows.compactMap { row in
            KeptLength(min(Int(row.length), KeptLength.limit)).map {
                KeptContent(data: KeptData(place: libraries?.place(of: row.address) ?? .address(row.address), kind: .text(row.form, $0, isEnded: false)))
            }
        }
        let made = kept.add(new)
        guard let first = made.first else { return kept.problem ?? "The list did not take it." }
        _ = kept.showRow?(first)
        return words.kept(made.count, of: all, isCut: rows.contains { Int($0.length) > KeptLength.limit })
    }
}
