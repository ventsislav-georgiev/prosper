import AppKit
import ProcessMemoryCore
import ProsperClipboard

/// #3376: what the byte view shows, what is chosen in it and what it has to read. It reads what comes on screen and is not
/// there yet, one piece at a time. #3445: with a clock what is on screen is read again with each beat; without one there is
/// no timer.
@MainActor
final class ByteViewModel: ObservableObject {
    /// Rows a view can ask for, whatever its height.
    static let mostRows = 1_000
    /// Bytes on each side that a character over the edge of the screen needs.
    private static let margin: UInt64 = 4
    /// #3445: seconds between two readings, bytes of one, and how long a changed byte is marked.
    static let beat = 0.1, mostLive: UInt64 = 64 << 10, markTime = 2.0
    /// #3445: enough to come back to a place.
    struct Place: Equatable { let top: UInt64, selection: ByteSelection? }

    /// #3490: that of a file moves with its end.
    private(set) var span: ClosedRange<UInt64>
    let locale: Locale
    let source: any ByteViewSource

    @Published var way: ByteWay { didSet { if way != oldValue { arrange(); selection = selection?.fitted(to: layout); changed() } } }
    @Published var code = ByteCode.ascii { didSet { if code != oldValue { changed() } } }
    /// Bytes of a row; nil: as many as fit.
    @Published var length: Int? { didSet { if length != oldValue { arrange(); changed() } } }
    /// #3387: bytes between two wider gaps, for single bytes in hex.
    @Published var group = 8 { didSet { if group != oldValue { arrange(); changed() } } }
    /// #3387: the rows count from this address. Nil: they say their own.
    @Published var start: UInt64? { didSet { if start != oldValue { arrange(); changed() } } }
    @Published private(set) var selection: ByteSelection?
    @Published private(set) var isGone = false
    /// Why the last copy, or the last key, did nothing.
    @Published var problem: String?

    /// #3461: typed and not written yet, on its way to the program, and waiting for a yes to go past the selection.
    @Published var typed: ByteTyped?
    @Published var going: [ByteTyped] = []
    @Published var question: ByteTooMany?
    /// #3461: keys are letters for the text column, or digits.
    @Published var isText = false { didSet { if isText != oldValue { onChange() } } }
    /// #3461: what lies there now is read for a long paste.
    var putting: Task<Void, Never>?
    /// #3461: its holder has let it go: nothing is read any more.
    private(set) var isEnded = false
    /// #3461: bytes of one reading at most: beside another view it is half.
    var most = ByteViewModel.mostLive
    /// #3461: bytes on screen that are others in the view beside it.
    var differences: Set<UInt64> = [] { didSet { if differences != oldValue { onChange() } } }

    /// Not published: they change while the view is laid out.
    private(set) var layout: ByteLayout
    private(set) var top: UInt64 = 0
    /// Whole rows on screen.
    private(set) var rows = 0
    private(set) var seen: SeenBytes
    private var columns = 0
    /// Where the person scrolled to; another row length begins with the row of this address and does not drift.
    private var topAddress: UInt64
    /// #3562: what is on screen is read once more, though it is there.
    private var isDue = false
    private var reading: Task<Void, Never>?, copying: Task<Void, Never>?
    /// The chosen number was not read yet when it was said.
    private var owesValue = false

    private let clock: ProcessLabClock?, now: () -> Double
    private var ticker: AnyObject?
    /// #3445: when a byte on screen was seen to change.
    private var marks: [UInt64: Double] = [:]

    /// The view draws again.
    var onChange: () -> Void = {}
    /// #3445: another place is on screen or chosen, by a person or by `go`.
    var onPlace: () -> Void = {}
    /// #3445: the program has ended: whoever holds the view lets it go.
    var onGone: () -> Void = {}
    /// #3445: more for the right click, and what Command-click does at an address.
    var more: () -> [NSMenuItem] = { [] }, onFollow: ((UInt64) -> Void)?
    /// #3461: whether bytes may be typed now; nil: this view is for reading only. It says itself why not.
    var mayType: (() -> Bool)?
    var write: ((ByteTyped, @escaping @MainActor (ByteTyped.End) -> Void) -> Void)?, onFill: () -> Void = {}
    /// #3461: scrolled by a person; other bytes are known or on screen; the view got the keys; it has to get them.
    var onScroll: () -> Void = {}, onSeen: () -> Void = {}, onKeys: () -> Void = {}, takeKeys: () -> Void = {}
    /// #3477: asked at a press; what it gives says later whether the keys are still where they were then.
    var watchKeys: () -> @MainActor () -> Bool = { { false } }
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var isOnScreen: () -> Bool = { false }
    /// #3562: set by the Process Inspector, which shows a text and copies it as shown: these signs are a dot, as is a byte that cannot be
    /// read, and accents stay apart. Who holds such a view says itself why nothing is read any more. Nil: as the lab has it.
    var isUnseen: (@Sendable (Unicode.Scalar) -> Bool)?
    /// #3562: bytes came, from a reading and not from a write.
    var onRead: () -> Void = {}
    /// #3453: opens the window of structures at an address. Nil until a window shows this view: then the menu has it.
    var onStructure: ((UInt64) -> Void)?
    var popUp: (NSMenu, NSView) -> Void = { menu, view in menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view) }
    var say: (String) -> Void = {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    init(span: ClosedRange<UInt64>, source: any ByteViewSource, way: ByteWay = .hex1, locale: Locale = .current,
         clock: ProcessLabClock? = nil, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        (self.span, self.source, self.locale, self.clock, self.now) = (span, source, locale, clock, now)
        _way = Published(initialValue: way)
        layout = ByteLayout(span: span, way: way)
        topAddress = span.lowerBound
        seen = SeenBytes(start: span.lowerBound, bytes: [])
    }

    deinit {
        reading?.cancel()
        copying?.cancel()
        putting?.cancel()
    }

    // MARK: Place

    /// #3461: whoever still holds it sees no byte change; what was typed is dropped, not written.
    func end() {
        isEnded = true
        reading?.cancel()
        putting?.cancel()
        (reading, putting, typed, question, ticker, going) = (nil, nil, nil, nil, nil, [])
        endCopy()
    }

    var lastTop: UInt64 { layout.lastRow - min(layout.lastRow, UInt64(max(rows - 1, 0))) }

    /// The room the view has, in characters and whole rows.
    func fit(columns: Int, rows: Int) {
        let rows = min(max(rows, 1), Self.mostRows)
        guard columns != self.columns || rows != self.rows else { return ask() }
        (self.columns, self.rows) = (columns, rows)
        arrange()
        changed()
    }

    private func arrange() {
        layout = length.map { ByteLayout(span: span, way: way, length: $0, group: group, start: start) } ?? ByteLayout(span: span, way: way, columns: columns, group: group, start: start)
        top = min(layout.row(of: topAddress), lastTop)
    }

    /// #3490: the file got longer or shorter. What was chosen behind its end moves up with it.
    func resize(to new: ClosedRange<UInt64>) {
        guard new != span else { return }
        span = new
        arrange()
        topAddress = layout.inside(topAddress)
        selection = selection?.fitted(to: layout)
        changed()
        onPlace()
    }

    func scroll(to row: UInt64) {
        let new = min(row, lastTop)
        guard new != top else { return }
        top = new
        topAddress = layout.row(new).range.lowerBound
        defer { onScroll() }
        changed()
        onPlace()
    }
    /// #3461: goes along with the view beside it.
    func follow(to address: UInt64) {
        topAddress = layout.inside(address)
        let new = min(layout.row(of: topAddress), lastTop)
        guard new != top else { return }
        top = new
        changed()
    }
    func scroll(by rows: Int) { scroll(to: ByteLayout.moved(top, by: rows, last: lastTop)) }

    // MARK: Places (#3445)

    var place: Place { Place(top: topAddress, selection: selection) }

    /// Back at a place with what was chosen there.
    func go(to place: Place) {
        let lost = letTypedGo()
        topAddress = layout.inside(place.top)
        arrange()
        selection = place.selection?.fitted(to: layout)
        problem = lost
        changed()
        onPlace()
    }

    /// Chooses these bytes. Those not on screen yet come in its upper part, so that one sees what stands before them.
    func go(to range: ClosedRange<UInt64>, selecting: Bool = true) {
        let lost = selecting ? letTypedGo() : nil
        let row = layout.row(of: range.lowerBound)
        if row < top || row - top >= UInt64(max(rows, 1)) { scroll(to: ByteLayout.moved(row, by: -rows / 4, last: layout.lastRow)) }
        if selecting { choose(ByteSelection(at: range.lowerBound, in: layout).extended(to: range.upperBound, in: layout)) }
        if let lost { problem = lost }
    }

    /// How strong the mark of a changed byte is, from 1 down; nil: none. With Reduce Motion it does not fade, it ends.
    func mark(at address: UInt64) -> Double? {
        guard let age = marks[address].map({ now() - $0 }), age < Self.markTime else { return nil }
        return reduceMotion() ? 1 : min(1, 1 - age / Self.markTime)
    }

    /// For the rows.
    func marks(in range: ClosedRange<UInt64>) -> [UInt64] { marks.keys.filter(range.contains).sorted() }

    private func changed() {
        defer { onSeen() }
        onChange()
        ask()
    }

    // MARK: Reading

    /// #3562: nothing may be read any more. What is there stays, until `refresh`.
    func rest() {
        reading?.cancel()
        (reading, isDue) = (nil, false)
        endCopy()
        if !isGone { isGone = true }
        onChange()
    }

    /// #3562: reads what is on screen once more, and the rest when it is scrolled to. What is there stays until the answer comes. Covered,
    /// it waits until it is seen.
    func refresh() {
        reading?.cancel()
        (reading, isDue) = (nil, true)
        if isGone { isGone = false }
        ask()
    }

    /// A place of the text column as this view shows it.
    func sign(at address: UInt64, in seen: SeenBytes) -> ByteSign { Self.sign(code.sign(at: address, in: seen), isUnseen) }
    nonisolated private static func sign(_ sign: ByteSign, _ isUnseen: (@Sendable (Unicode.Scalar) -> Bool)?) -> ByteSign {
        guard let isUnseen else { return sign }
        if case .text(let text, let length) = sign, text.unicodeScalars.contains(where: isUnseen) { return .strange(length: length) }
        return sign == .hole ? .none : sign
    }

    /// Reads what is on screen, with a screen before and behind it, if a byte of it is not there yet.
    func ask() {
        keepTime()
        guard reading == nil, !isGone, !isEnded, rows > 0, isOnScreen() else { return }
        let last = ByteLayout.moved(top, by: rows, last: layout.lastRow)
        guard isDue || !seen.covers(shown) else { return }
        var wanted = range(ByteLayout.moved(top, by: -rows, last: layout.lastRow), ByteLayout.moved(last, by: rows, last: layout.lastRow))
        if wanted.upperBound - wanted.lowerBound >= most || isDue { wanted = shown }
        isDue = false
        read(wanted)
    }

    /// What is on screen, with the row that is cut at the bottom.
    private var shown: ClosedRange<UInt64> {
        let all = range(top, ByteLayout.moved(top, by: rows, last: layout.lastRow))
        return all.lowerBound...all.lowerBound + min(all.upperBound - all.lowerBound, most - 1)
    }

    /// #3461: the rows on screen, whether they are read or not.
    var onScreen: ClosedRange<UInt64> {
        let low = layout.row(top).range.lowerBound, high = layout.row(ByteLayout.moved(top, by: rows, last: layout.lastRow)).range.upperBound
        return low...low + min(high - low, most - 1)
    }

    /// The timer runs only while something of the view can be seen.
    private func keepTime() {
        guard let clock, !isGone, !isEnded, rows > 0, isOnScreen() else { return ticker = nil }
        if ticker == nil { ticker = clock.every(Self.beat) { [weak self] in self?.readAgain() } }
    }

    private func readAgain() {
        keepTime()
        guard ticker != nil else { return }
        if !marks.isEmpty {
            // Also those that end now are drawn once more.
            let shown = shown, now = now()
            marks = marks.filter { now - $0.value < Self.markTime && shown.contains($0.key) }
            onChange()
        }
        guard reading == nil else { return }
        if seen.covers(shown) { read(shown) } else { ask() }
    }

    /// An answer for a place that the view has left meanwhile is dropped.
    private func take(_ new: SeenBytes) {
        let shown = shown
        guard clock != nil else { return seen = new }
        guard let last = new.bytes.indices.last else { return }
        let low = max(shown.lowerBound, new.start), high = min(shown.upperBound, new.start + UInt64(last))
        if low > high { return }
        let before = seen, time = now()
        seen = seen.covers(new.start...new.start + UInt64(last)) ? seen.renewed(by: new) : new
        guard seen != before else { return }
        defer { onSeen() }
        for address in low...high {
            if case .value(let old) = before[address], case .value(let byte) = seen[address], old != byte { marks[address] = time }
        }
        onChange()
    }

    /// #3461: bytes that Prosper wrote itself: known without a reading, and no change of the program.
    func renew(_ new: SeenBytes) {
        seen = seen.renewed(by: new)
        onChange()
        onSeen()
    }

    private func read(_ wanted: ClosedRange<UInt64>) {
        let source = source
        reading = Task { [weak self] in
            let answer = await Self.away { await source.read(wanted) }
            guard let self, !Task.isCancelled else { return }
            reading = nil
            if let answer { take(answer.over(wanted)) } else { isGone = true }
            if answer != nil { onRead() }
            // Moved on meanwhile: then it asks again.
            if clock == nil || isGone { changed() } else { ask() }
            if isGone { onGone() }
            sayLate()
        }
    }

    /// Not on the main thread, and ended with the task that waits for it.
    nonisolated static func away<T: Sendable>(_ work: @escaping @Sendable () async -> T) async -> T {
        let task = Task.detached { await work() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func range(_ first: UInt64, _ last: UInt64) -> ClosedRange<UInt64> {
        let low = layout.row(first).range.lowerBound, high = layout.row(last).range.upperBound
        return low - min(Self.margin, low - span.lowerBound)...high + min(Self.margin, span.upperBound - high)
    }

    /// For tests: nothing is on its way.
    var isIdle: Bool { reading == nil && copying == nil && putting == nil }

    // MARK: Selection

    func select(_ address: UInt64, extending: Bool = false) {
        choose(extending ? selection?.extended(to: address, in: layout) ?? ByteSelection(at: address, in: layout) : ByteSelection(at: address, in: layout))
    }
    func selectAll() { choose(ByteSelection(all: layout), isSeen: false) }

    /// Without a selection an arrow chooses the first number on screen; the other keys go on from there.
    func move(_ move: ByteMove, extending: Bool) {
        let first = ByteSelection(at: layout.row(top).range.lowerBound, in: layout)
        switch move {
        case .left, .right, .rows(1), .rows(-1): choose(selection?.moved(move, extending: extending, in: layout) ?? first)
        default: choose((selection ?? first).moved(move, extending: extending && selection != nil, in: layout))
        }
    }

    private func bring(_ address: UInt64) {
        let row = layout.row(of: address)
        if row < top { scroll(to: row) } else if row - top >= UInt64(max(rows, 1)) { scroll(to: row - UInt64(max(rows, 1) - 1)) }
    }
    /// #3461: while bytes are typed. It is no leaving of them.
    func moveCaret(to address: UInt64) {
        bring(address)
        selection = ByteSelection(at: address, in: layout)
        changed()
        onPlace()
    }

    private func choose(_ new: ByteSelection, isSeen: Bool = true) {
        if new != selection {
            putting?.cancel()
            (putting, question) = (nil, nil)
            writeTyped()
        }
        if isSeen { bring(new.head.lowerBound) }
        if problem != nil { problem = nil }
        guard new != selection else { return }
        selection = new
        changed()
        onPlace()
        owesValue = value == ""
        say(spoken)
    }

    /// #3387: the value of the chosen number, once it has been read. Not when the person has scrolled away from it.
    private func sayLate() {
        guard owesValue, let selection else { return }
        let row = layout.row(of: selection.head.lowerBound)
        guard isOnScreen(), row >= top, row - top <= UInt64(rows) else { return owesValue = false }
        guard isGone || value != "" else { return }
        owesValue = false
        say(saysEnd ? status : spoken)
    }

    /// The text of the one chosen number, empty while it is not read. Nil: more than one, or none.
    private var value: String? {
        guard let selection, selection.anchor == selection.head else { return nil }
        let row = layout.row(layout.row(of: selection.head.lowerBound))
        return layout.text(layout.place(of: selection.head.lowerBound) / way.size, of: row, in: seen, locale: locale)
    }

    private var saysEnd: Bool { isGone && isUnseen == nil }
    /// The line below the bytes.
    var status: String {
        let parts = [saysEnd ? "The program has ended." : nil, problem, typedWords ?? selected].compactMap { $0 }
        return parts.joined(separator: " ")
    }
    private var selected: String? {
        guard let selection else { return saysEnd ? nil : "Nothing is selected." }
        let range = selection.range, count = selection.count.map { $0 == 1 ? "1 byte" : "\($0.formatted(.number.locale(locale))) bytes" } ?? "every address"
        if range.lowerBound == range.upperBound { return "\(layout.text(address: range.lowerBound)), \(count)" }
        return "\(layout.text(address: range.lowerBound)) to \(layout.text(address: range.upperBound)), \(count)"
    }
    /// One number with its value, more with their number only.
    private var spoken: String { "Selected: \(value.map { Self.word($0) + ", " } ?? "")\(selected ?? "")" }
    static func word(_ text: String) -> String { text == "??" ? "cannot be read" : text.isEmpty ? "not read yet" : text }

    /// What VoiceOver reads for a row.
    func spoken(row number: UInt64) -> String {
        let row = layout.row(number), seen = shownBytes
        let numbers = (0..<layout.numbers).filter { ($0 + 1) * way.size > row.lead && $0 * way.size < row.lead + row.count }
            .map { Self.word(layout.text($0, of: row, in: seen, locale: locale)) }
        let text = (0..<row.count).map { sign(at: row.range.lowerBound + UInt64($0), in: seen).shown }.joined()
        let far = layout.distance(to: row.range.lowerBound).map { ", \($0)" } ?? ""
        let new = marks.isEmpty ? 0 : (0..<row.count).count { mark(at: row.range.lowerBound + UInt64($0)) != nil }
        let typed = (0..<row.count).count { isTyped(row.range.lowerBound + UInt64($0)) }, others = differences.filter(row.range.contains).count
        let more = "\(typed == 0 ? "" : ", \(typed) typed, not written yet")\(others == 0 ? "" : ", \(others) different from the other view")"
        return "Address \(layout.text(address: row.range.lowerBound))\(far)\(new == 0 ? "" : ", \(new) changed")\(more). \(way == .hex1 ? "Bytes" : "Numbers") \(numbers.joined(separator: ", ")). Text \(text)"
    }

    // MARK: Copy

    /// #3387: a copy that still reads ends with the next one, with another program and with the view.
    func endCopy() {
        copying?.cancel()
        copying = nil
    }

    /// Bytes of a program can be a password, so the clipboard says that nobody should keep them. A selection that is not
    /// all on screen is read first.
    func copy(_ form: ByteCopy.Form) {
        guard let range = selection?.range else { return }
        endCopy()
        guard range.upperBound - range.lowerBound < UInt64(SeenBytes.limit) else {
            problem = "At most 1 MB can be copied at once."
            return
        }
        problem = nil
        let source = source, code = code, layout = layout, locale = locale, before = Pasteboard.general.changeCount
        var asShown: (@Sendable (ByteSign) -> String)?
        if let isUnseen { asShown = { Self.sign($0, isUnseen).shown } }
        let has = seen.covers(range) ? seen : nil, sign = asShown
        if let has, range.upperBound - range.lowerBound < 4_096 {
            return PlainListController.put([ByteCopy.text(range, as: form, code: code, layout: layout, seen: has, locale: locale, sign: sign)], isSecret: true)
        }
        guard has != nil || !isGone else {
            problem = "It cannot be read any more."
            return
        }
        copying = Task { [weak self] in
            let text = await Self.away { () -> String? in
                var found = has
                if found == nil { found = await source.read(range) }
                guard !Task.isCancelled else { return nil }
                return found.map { ByteCopy.text(range, as: form, code: code, layout: layout, seen: $0, locale: locale, sign: sign) }
            }
            guard let self, !Task.isCancelled else { return }
            copying = nil
            guard let text else { return isGone = true }
            // Something else was copied meanwhile: that stays.
            if Pasteboard.general.changeCount == before { PlainListController.put([text], isSecret: true) }
        }
    }
}
