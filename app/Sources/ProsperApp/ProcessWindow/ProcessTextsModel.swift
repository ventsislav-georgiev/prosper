import AppKit
import ProcessMemoryCore
import ProsperEngineKernel

/// #3565: which texts are looked for. Never stored.
struct ProcessTextsChoices: Equatable {
    var forms = TextForms.all, memory = MemoryKinds.own, least = MemoryTextsWish.usualLeast, typed = ""

    static let noForm = "Choose a kind of text: UTF-8 and ASCII, or UTF-16."
    static let noMemory = "Choose whose memory to look through."
    static let systemLeftOut = "The system's own libraries were left out."
    static func tooLong(_ locale: Locale) -> String { "\u{201C}Contains\u{201D} takes \(MemoryTextsWish.longestTyped.formatted(.number.locale(locale))) characters at most." }

    var contains: String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Why there can be no look with these.
    func whyNot(_ locale: Locale) -> String? {
        if forms.isEmpty { return Self.noForm }
        if memory.isEmpty { return Self.noMemory }
        return contains.unicodeScalars.count > MemoryTextsWish.longestTyped ? Self.tooLong(locale) : nil
    }
    /// The system's libraries are one copy for all programs, some gigabytes of it, and never looked through here.
    func wish(_ number: UInt32) -> MemoryTextsWish {
        var filter = RegionFilter.all
        filter.sharedCache = false
        return MemoryTextsWish(number: number, forms: forms, memory: memory, filter: filter, least: least, typed: contains)
    }
    /// What was not looked through.
    var leftOut: String? {
        let all = [memory.leftOut, memory.contains(.libraries) ? Self.systemLeftOut : nil].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }
}

/// #3565: what the window with the texts of one program shows. A look begins only when the person says so, and the tool keeps where the
/// texts lie. Here are the rows on screen and some around them, read once when they come there. After the end of the access they stay, as
/// old. What they say and what was typed goes to the window and the clipboard only.
@MainActor
final class ProcessTextsModel: ObservableObject, ProcessLabRowsSource {
    enum Phase: Equatable { case asking, open, over(String) }
    enum Look: Equatable {
        case none
        case looking(MemoryTextsProgress?)
        case found(MemoryTextsFound)
        case stopped(MemoryTextsStop)
        case refused(String)
        /// The access ended before it was done.
        case cutOff
    }
    /// Rows that are read above and below those on screen.
    static let around = 50
    static let mostCopied = 10_000, mostBytesCopied = 1 << 20
    static let first = "Choose what to look for, and press Find Texts.", looking = "Looking for texts\u{2026}"
    static let isCutOff = "The access ended before the look was done."
    static let asks = ProcessBytesModel.asks, lost = "The texts could not be read. Look for them again."
    static let notRead = "Not read", noText = "No longer there", unreadable = "Cannot be read", unseen = "Only signs that cannot be seen"
    static let isOld = "Prosper does not read this program any more. Ask again, and look for the texts again."

    let program: ProcessLabChoice, locale: Locale
    private let line: ProcessBytesLine, takeNumber: () -> UInt32, now: () -> Date

    @Published private(set) var phase = Phase.asking
    @Published var choices = ProcessTextsChoices()
    @Published private(set) var look = Look.none
    /// What became of the last press.
    @Published private(set) var note: String?
    /// Of the rows that are shown, or of the look that found them.
    @Published private(set) var readAt: Date?

    /// The look whose news and rows count. nil: none, or the tool that had it is gone.
    private var number: UInt32?
    /// Of `look`, for its words.
    private var wished = ProcessTextsChoices()
    /// Not drawn while nothing of the window is on screen.
    private var progress: MemoryTextsProgress?
    private var isStopping = false
    private var seen = 0..<0, from = 0, rows: [MemoryText] = []
    private var isAsking = false, isBehind = false
    private var copying: Task<Void, Never>?
    private(set) var rowsTurn = 0

    /// By the person: asks again. The answer: why not.
    var onAsk: () -> String? = { nil }
    var onCancel: () -> Void = {}
    /// Opens the window with the bytes at a text.
    var onBytes: (ClosedRange<UInt64>) -> Void = { _ in }
    weak var field: NSTextField?
    weak var pane: ProcessLabRowsPane?
    var say: (String) -> Void = {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// `takeNumber`: another one for each look of all windows, so that late news of a closed window are nobody's.
    init(_ program: ProcessLabChoice, line: ProcessBytesLine, takeNumber: @escaping () -> UInt32, now: @escaping () -> Date = Date.init, locale: Locale = .current) {
        (self.program, self.line, self.takeNumber, self.now, self.locale) = (program, line, takeNumber, now, locale)
    }
    deinit { copying?.cancel() }

    /// In the window, never in its title.
    var name: String {
        let name = ProcessText.shown(program.name)
        return name.isEmpty ? "Without a name" : name
    }

    // MARK: the states

    func take(_ state: ProcessMemoryDesk.State) {
        switch state {
        case .asking: phase = .asking
        case .open:
            guard phase != .open else { return }
            (phase, note) = (.open, nil)
        case .over(let reason): end(reason.sentence)
        case .closed: if phase == .asking || phase == .open { end("Access to this program has ended.") }
        }
    }

    /// The rows stay, and nothing more is asked for.
    private func end(_ why: String) {
        phase = .over(why)
        if isLooking { look = .cutOff }
        letGo()
        pane?.renew()
    }
    private func letGo() {
        copying?.cancel()
        (number, progress, isStopping, isAsking, isBehind) = (nil, nil, false, false, false)
    }

    /// The window is closed: the tool keeps no places for it.
    func stop() {
        if number != nil { line.askNow(of: program, { $0.stopTexts(keeps: false, $1) }, { _ in }) }
        letGo()
    }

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

    // MARK: the look

    var isLooking: Bool { if case .looking = look { true } else { false } }
    var whyNot: String? { choices.whyNot(locale) }
    var mayFind: Bool { phase == .open && whyNot == nil }

    /// Something of the window can be seen. Covered, it asks for no row; a look that the person began goes on in the tool.
    var isVisible = false {
        didSet {
            guard isVisible, !oldValue else { return }
            if isLooking, look != .looking(progress) { look = .looking(progress) }
            if !isHeld { ask() }
        }
    }

    /// By the person only: the button, Return in "Contains", Command-R. One that runs ends. After the end of the access it asks the person again.
    func find() {
        if case .over = phase { return askAgain() }
        guard mayFind else { return }
        let mine = takeNumber(), wish = choices.wish(mine)
        drop()
        (number, wished, look, note) = (mine, choices, .looking(nil), nil)
        line.askNow(of: program, { $0.findTexts(wish, $1) }) { [weak self] answer in
            guard let self, number == mine, isLooking else { return }
            switch answer {
            case .success(.started), .failure(.over): break       // the desk says how it ended
            case .success: refuse(Self.lost)
            case .failure(let no):
                refuse(no.words ?? Self.lost)
                // An earlier one could go on for nobody.
                line.askNow(of: program, { $0.stopTexts(keeps: false, $1) }, { _ in })
            }
        }
    }

    /// What was found until then stays; it comes as the end of the look.
    func stopLooking() {
        guard isLooking, !isStopping, let mine = number else { return }
        isStopping = true
        line.askNow(of: program, { $0.stopTexts(keeps: true, $1) }) { [weak self] answer in
            guard let self, number == mine, isLooking, case .failure(let no) = answer, no != .over else { return }
            isStopping = false
            tell(no.words ?? Self.lost)
        }
    }

    /// The desk gives the news of its program. Those of an earlier look are dropped.
    func hear(_ news: MemoryNews) {
        guard isLooking, let number else { return }
        switch news {
        case .textsProgress(let new):
            guard new.number == number else { return }
            progress = new
            if isVisible { look = .looking(new) }
        case .textsFound(let found):
            guard found.number == number else { return }
            (look, readAt, isStopping) = (.found(found), now(), false)
            rowsTurn += 1
            say(instead ?? countWords)
        case .textsStopped(let its, let why):
            guard its == number else { return }
            drop()
            look = .stopped(why)
            say(why.words)
        default: break
        }
    }

    /// The rows, and all that is still under way for them.
    private func drop() {
        letGo()
        (from, rows, seen, readAt) = (0, [], 0..<0, nil)
        rowsTurn += 1
    }
    private func refuse(_ why: String) {
        drop()
        look = .refused(why)
        say(why)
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
    private var isHeld: Bool { onScreen.clamped(to: held) == onScreen }

    /// For the rows on screen and some around them. One question at a time; what was scrolled past meanwhile is not asked for.
    private func ask() {
        let look = onScreen
        guard let number, !look.isEmpty else { return }
        guard !isAsking else { return isBehind = true }
        (isAsking, isBehind) = (true, false)
        let first = max(0, look.lowerBound - Self.around), wanted = first..<min(rowCount, look.upperBound + Self.around, first + MemoryTextsPage.most)
        Task { [weak self] in await self?.ask(number, wanted) }
    }

    private func ask(_ mine: UInt32, _ wanted: Range<Int>) async {
        // Covered, nothing is asked, nor gone on with.
        let answer = await page(mine, wanted) { [weak self] in self?.isVisible == true }
        // Of another look, or of an access that has ended: nothing of it is shown.
        guard mine == number else { return }
        isAsking = false
        switch answer {
        case .success(let new):
            (rows, from, readAt) = (new, wanted.lowerBound, now())
            pane?.renew()
        case .failure(.over): break         // covered meanwhile, or the desk says it
        case .failure(.busy): tell(MemoryNo.busy.words ?? Self.lost)
        case .failure(let no): refuse(no.words ?? Self.lost)
        }
        if isBehind, !isHeld { ask() }
    }

    /// An answer may have fewer rows than were asked for: it goes on behind them. `.over`: not wanted any more.
    private func page(_ mine: UInt32, _ wanted: Range<Int>, isWanted: @escaping @MainActor () -> Bool) async -> Result<[MemoryText], MemoryNo> {
        var all: [MemoryText] = []
        while all.count < wanted.count {
            let from = wanted.lowerBound + all.count, count = min(wanted.count - all.count, MemoryTextsPage.most)
            let answer = await line.ask(of: program, isWanted: { [weak self] in self?.number == mine && isWanted() }) { $0.texts(number: mine, from: from, count: count, $1) }
            switch answer {
            case .success(.texts(let page)) where page.fits(number: mine, from: from, count: count):
                guard !page.rows.isEmpty else { return .success(all) }
                all += page.rows
            case .success: return .failure(.textsGone)
            case .failure(let no): return .failure(no)
            }
        }
        return .success(all)
    }

    private func row(_ place: Int) -> MemoryText? { held.contains(place) ? rows[place - from] : nil }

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

    private func number(_ number: Int) -> String { number.formatted(.number.locale(locale)) }
    private func bytes(_ count: UInt64) -> String { Int64(clamping: count).formatted(.byteCount(style: .memory).locale(locale)) }
    private func texts(_ count: UInt64) -> String { count == 1 ? "1 text" : "\(number(Int(clamping: count))) texts" }

    /// From 0 to 1. nil: not known yet.
    var done: Double? {
        guard case .looking(let now?) = look, now.all > 0 else { return nil }
        return min(1, Double(now.done) / Double(now.all))
    }
    var countWords: String {
        switch look {
        case .looking(let now): now.flatMap { $0.all > 0 ? "\(bytes($0.done)) of \(bytes($0.all)), \(texts($0.texts))" : nil } ?? Self.looking
        case .found(let found): texts(found.count)
        default: " "
        }
    }
    /// Why these are not all.
    var under: String? { if case .found(let found) = look, found.count > 0 { found.words(locale: locale) } else { nil } }
    /// In place of rows.
    var instead: String? {
        switch look {
        case .none: phase == .open ? Self.first : phase == .asking ? "Nothing is read before you say yes." : "No texts were looked for."
        case .looking: Self.looking
        case .found(let found): found.count > 0 ? nil : nothing(found)
        case .stopped(let why): why.words
        case .refused(let why): why
        case .cutOff: Self.isCutOff
        }
    }
    private func nothing(_ found: MemoryTextsFound) -> String {
        let what = "No text of \(number(wished.least)) or more characters"
        let none = found.end == .cancelled ? "Stopped. No text was found until then." : wished.contains.isEmpty ? "\(what) was found." : "\(what) with this in it was found."
        let gaps = MemoryTextsFound(number: found.number, count: 0, end: .done, notRead: found.notRead).words(locale: locale)
        return [none, wished.leftOut, gaps].compactMap { $0 }.joined(separator: " ")
    }

    // MARK: ProcessLabRowsSource

    let rowsVoice = "Texts in the memory"
    let rowColumns = [
        ProcessLabRowsColumn(id: "address", title: "Address", hint: "Where the text begins", least: 120, usual: 190),
        ProcessLabRowsColumn(id: "kind", title: "Kind", hint: "How its letters lie in the memory", least: 70, usual: 76),
        ProcessLabRowsColumn(id: "length", title: "Length", hint: "In bytes, as it was found", least: 84, usual: 90),
        ProcessLabRowsColumn(id: "text", title: "Text", hint: "What stood there when the row came on screen, on one line and without signs that cannot be seen", least: 200, usual: 500, isWide: true),
    ]
    var rowCount: Int { if case .found(let found) = look { Int(clamping: found.count) } else { 0 } }
    var rowSort: (column: String, isUp: Bool)? { nil }
    func clickRowColumn(_ column: String) {}

    func rowText(_ row: Int, _ column: String) -> ProcessLabHitCell.Text {
        guard let one = self.row(row) else { return .init(text: column == "text" ? Self.notRead : KeptTableWords.unknown, isDim: true) }
        switch column {
        case "address": return .init(text: ProcessLabFiles.hex(one.address))
        case "length": return .init(text: number(Int(one.length)))
        case "kind": return .init(text: ScanWords.name(one.form))
        default: return Self.shown(one).map { $0.isEmpty ? .init(text: Self.unseen, isDim: true) : .init(text: $0) } ?? .init(text: Self.missing(one), isDim: true)
        }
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
            tell(Self.isOld)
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
        bytes.toolTip = number == nil ? Self.isOld : rows.count > 1 ? "Select one text." : "Shows the memory around this text"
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
            let text = Self.shown(row), address = ProcessLabFiles.hex(row.address)
            let line: String? = switch what {
            case .text: text
            case .address: address
            case .all: [address, ScanWords.name(row.form), number(Int(row.length)), text ?? Self.missing(row)].joined(separator: "\t")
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

    // MARK: keys

    /// The first Escape empties the field, the next one leaves it.
    func escapeField() {
        if choices.typed.isEmpty { pane.map { _ = $0.window?.makeFirstResponder($0.table) } } else { choices.typed = "" }
    }

    /// false: it is for somebody else.
    func key(_ event: NSEvent) -> Bool {
        func takes(_ letter: String, _ run: () -> Void) -> Bool {
            guard ProcessNSTableView.isCommand(letter, event) else { return false }
            if !event.isARepeat { run() }
            return true
        }
        return takes("f") { if let field { field.window?.makeFirstResponder(field) } } || takes("r", find)
    }
}
