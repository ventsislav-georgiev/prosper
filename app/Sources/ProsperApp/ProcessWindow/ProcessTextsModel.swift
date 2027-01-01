import AppKit
import ProcessMemoryCore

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
/// texts lie. What they say and what was typed goes to the window and the clipboard only.
@MainActor
final class ProcessTextsModel: ProcessTextsRows {
    enum Look: Equatable {
        case none
        case looking(MemoryTextsProgress?)
        case found(MemoryTextsFound)
        case stopped(MemoryTextsStop)
        case refused(String)
        /// The access ended before it was done.
        case cutOff
    }
    /// #3566: why the texts of a look are not there any more, for a filter that still goes through them.
    enum Gone: Equatable { case again, closed, lost }
    static let first = "Choose what to look for, and press Find Texts.", looking = "Looking for texts\u{2026}"
    static let isCutOff = "The access ended before the look was done."
    static let isOld = "Prosper does not read this program any more. Ask again, and look for the texts again."
    static let stillLooks = "Wait for the end of the look, or stop it.", noTexts = "Look for texts first."

    private let takeNumber: () -> UInt32

    @Published var choices = ProcessTextsChoices()
    @Published private(set) var look = Look.none

    /// Of `look`, for its words.
    private var wished = ProcessTextsChoices()
    /// Not drawn while nothing of the window is on screen.
    private var progress: MemoryTextsProgress?
    private var isStopping = false
    /// The texts of this look are not there any more.
    var onGone: (UInt32, Gone) -> Void = { _, _ in }
    weak var field: NSTextField?

    /// `takeNumber`: another one for each look of all windows, so that late news of a closed window are nobody's.
    init(_ program: ProcessLabChoice, line: ProcessBytesLine, takeNumber: @escaping () -> UInt32, now: @escaping () -> Date = Date.init, locale: Locale = .current) {
        self.takeNumber = takeNumber
        super.init(program, line: line, now: now, locale: locale)
    }

    // MARK: the states

    override func cutOff() {
        if isLooking { look = .cutOff }
    }
    override func letGo() {
        super.letGo()
        (progress, isStopping) = (nil, false)
    }
    private func tellGone(_ why: Gone) { if let number { onGone(number, why) } }

    /// The window is closed: the tool keeps no places for it.
    override func stop() {
        tellGone(.closed)
        if number != nil { line.askNow(of: program, { $0.stopTexts(keeps: false, $1) }, { _ in }) }
        super.stop()
    }

    // MARK: the look

    var isLooking: Bool { if case .looking = look { true } else { false } }
    override var isRunning: Bool { isLooking }
    var whyNot: String? { choices.whyNot(locale) }
    var mayFind: Bool { phase == .open && whyNot == nil }

    override func appeared() { if isLooking, look != .looking(progress) { look = .looking(progress) } }

    /// By the person only: the button, Return in "Contains", Command-R. One that runs ends. After the end of the access it asks the person again.
    func find() {
        if case .over = phase { return askAgain() }
        guard mayFind else { return }
        let mine = takeNumber(), wish = choices.wish(mine)
        tellGone(.again)
        drop()
        (number, wished, look, note) = (mine, choices, .looking(nil), nil)
        line.askNow(of: program, { $0.findTexts(wish, $1) }) { [weak self] answer in
            guard let self, number == mine, isLooking else { return }
            switch answer {
            case .success(.started), .failure(.over): break       // the desk says how it ended
            case .success: failed(Self.lost)
            case .failure(let no):
                failed(no.words ?? Self.lost)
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

    override func failed(_ why: String) {
        tellGone(.lost)
        drop()
        look = .refused(why)
        say(why)
    }

    override func part(_ mine: UInt32, _ wanted: Range<Int>, _ isWanted: @escaping @MainActor () -> Bool) async -> Result<[MemoryText], MemoryNo> {
        await Self.texts(line, program, mine, wanted, isWanted)
    }

    // MARK: a filter

    override var source: ProcessTextsSource? {
        guard whyNoFilter == nil, let number else { return nil }
        let line = line, program = program, all = rowCount
        return ProcessTextsSource(all: all, look: number) { from, isWanted in
            await Self.texts(line, program, number, from..<max(from, min(all, from + MemoryTextsPage.most)), isWanted)
        }
    }
    override var whyNoFilter: String? {
        guard phase == .open else { return super.whyNoFilter }
        return isLooking ? Self.stillLooks : rowCount == 0 ? Self.noTexts : super.whyNoFilter
    }
    override var oldWords: String { Self.isOld }

    // MARK: words

    private func bytes(_ count: UInt64) -> String { Int64(clamping: count).formatted(.byteCount(style: .memory).locale(locale)) }

    override var done: Double? {
        guard case .looking(let now?) = look, now.all > 0 else { return nil }
        return min(1, Double(now.done) / Double(now.all))
    }
    override var countWords: String {
        switch look {
        case .looking(let now): now.flatMap { $0.all > 0 ? "\(bytes($0.done)) of \(bytes($0.all)), \(texts(Int(clamping: $0.texts)))" : nil } ?? Self.looking
        case .found(let found): texts(Int(clamping: found.count))
        default: " "
        }
    }
    override var under: String? { if case .found(let found) = look, found.count > 0 { found.words(locale: locale) } else { nil } }
    override var instead: String? {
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

    // MARK: the rows

    override var rowsVoice: String { "Texts in the memory" }
    override var rowColumns: [ProcessLabRowsColumn] {
        [Self.address,
         ProcessLabRowsColumn(id: "kind", title: "Kind", hint: "How its letters lie in the memory", least: 70, usual: 76),
         ProcessLabRowsColumn(id: "length", title: "Length", hint: "In bytes, as it was found", least: 84, usual: 90),
         Self.text]
    }
    override var rowCount: Int { if case .found(let found) = look { Int(clamping: found.count) } else { 0 } }

    // MARK: keys

    /// The first Escape empties the field, the next one leaves it.
    func escapeField() {
        if choices.typed.isEmpty { focusRows() } else { choices.typed = "" }
    }
    override func key(_ event: NSEvent) -> Bool {
        takes("f", event) { if let field { field.window?.makeFirstResponder(field) } } || takes("r", event, find)
    }
}
