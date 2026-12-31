import AppKit
import ProcessMemoryCore
import ProsperClipboard

/// #3376: what the byte view shows, what is chosen in it and what it has to read. No timer: it reads what comes on screen
/// and is not there yet, once, one piece at a time.
@MainActor
final class ByteViewModel: ObservableObject {
    /// Rows a view can ask for, whatever its height.
    static let mostRows = 1_000
    /// Bytes on each side that a character over the edge of the screen needs.
    private static let margin: UInt64 = 4

    let span: ClosedRange<UInt64>, locale: Locale
    private let source: any ByteViewSource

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
    /// Why the last copy was none.
    @Published private(set) var problem: String?

    /// Not published: they change while the view is laid out.
    private(set) var layout: ByteLayout
    private(set) var top: UInt64 = 0
    /// Whole rows on screen.
    private(set) var rows = 0
    private(set) var seen: SeenBytes
    private var columns = 0
    /// Where the person scrolled to; another row length begins with the row of this address and does not drift.
    private var topAddress: UInt64
    private var reading: Task<Void, Never>?, copying: Task<Void, Never>?
    /// The chosen number was not read yet when it was said.
    private var owesValue = false

    /// The view draws again.
    var onChange: () -> Void = {}
    var isOnScreen: () -> Bool = { false }
    var popUp: (NSMenu, NSView) -> Void = { menu, view in menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view) }
    var say: (String) -> Void = {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    init(span: ClosedRange<UInt64>, source: any ByteViewSource, way: ByteWay = .hex1, locale: Locale = .current) {
        (self.span, self.source, self.locale) = (span, source, locale)
        _way = Published(initialValue: way)
        layout = ByteLayout(span: span, way: way)
        topAddress = span.lowerBound
        seen = SeenBytes(start: span.lowerBound, bytes: [])
    }

    deinit {
        reading?.cancel()
        copying?.cancel()
    }

    // MARK: Place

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

    func scroll(to row: UInt64) {
        let new = min(row, lastTop)
        guard new != top else { return }
        top = new
        topAddress = layout.row(new).range.lowerBound
        changed()
    }
    func scroll(by rows: Int) { scroll(to: ByteLayout.moved(top, by: rows, last: lastTop)) }

    private func changed() {
        onChange()
        ask()
    }

    // MARK: Reading

    /// Reads what is on screen, with a screen before and behind it, if a byte of it is not there yet.
    func ask() {
        guard reading == nil, !isGone, rows > 0, isOnScreen() else { return }
        let last = ByteLayout.moved(top, by: rows, last: layout.lastRow)
        guard !seen.covers(range(top, last)) else { return }
        let wanted = range(ByteLayout.moved(top, by: -rows, last: layout.lastRow), ByteLayout.moved(last, by: rows, last: layout.lastRow))
        let source = source
        reading = Task { [weak self] in
            let answer = await Self.away { await source.read(wanted) }
            guard let self, !Task.isCancelled else { return }
            reading = nil
            if let answer { seen = answer.over(wanted) } else { isGone = true }
            // Moved on meanwhile: then it asks again.
            changed()
            sayLate()
        }
    }

    /// Not on the main thread, and ended with the task that waits for it.
    private nonisolated static func away<T: Sendable>(_ work: @escaping @Sendable () async -> T) async -> T {
        let task = Task.detached { await work() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func range(_ first: UInt64, _ last: UInt64) -> ClosedRange<UInt64> {
        let low = layout.row(first).range.lowerBound, high = layout.row(last).range.upperBound
        return low - min(Self.margin, low - span.lowerBound)...high + min(Self.margin, span.upperBound - high)
    }

    /// For tests: nothing is on its way.
    var isIdle: Bool { reading == nil && copying == nil }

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

    private func choose(_ new: ByteSelection, isSeen: Bool = true) {
        if isSeen {
            let row = layout.row(of: new.head.lowerBound)
            if row < top { scroll(to: row) } else if row - top >= UInt64(max(rows, 1)) { scroll(to: row - UInt64(max(rows, 1) - 1)) }
        }
        if problem != nil { problem = nil }
        guard new != selection else { return }
        selection = new
        changed()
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
        say(isGone ? status : spoken)
    }

    /// The text of the one chosen number, empty while it is not read. Nil: more than one, or none.
    private var value: String? {
        guard let selection, selection.anchor == selection.head else { return nil }
        let row = layout.row(layout.row(of: selection.head.lowerBound))
        return layout.text(layout.place(of: selection.head.lowerBound) / way.size, of: row, in: seen, locale: locale)
    }

    /// The line below the bytes.
    var status: String {
        let parts = [isGone ? "The program has ended." : nil, problem, selected].compactMap { $0 }
        return parts.joined(separator: " ")
    }
    private var selected: String? {
        guard let selection else { return isGone ? nil : "Nothing is selected." }
        let range = selection.range, count = selection.count.map { $0 == 1 ? "1 byte" : "\($0.formatted(.number.locale(locale))) bytes" } ?? "every address"
        if range.lowerBound == range.upperBound { return "\(layout.text(address: range.lowerBound)), \(count)" }
        return "\(layout.text(address: range.lowerBound)) to \(layout.text(address: range.upperBound)), \(count)"
    }
    /// One number with its value, more with their number only.
    private var spoken: String { "Selected: \(value.map { Self.word($0) + ", " } ?? "")\(selected ?? "")" }
    static func word(_ text: String) -> String { text == "??" ? "cannot be read" : text.isEmpty ? "not read yet" : text }

    /// What VoiceOver reads for a row.
    func spoken(row number: UInt64) -> String {
        let row = layout.row(number)
        let numbers = (0..<layout.numbers).filter { ($0 + 1) * way.size > row.lead && $0 * way.size < row.lead + row.count }
            .map { Self.word(layout.text($0, of: row, in: seen, locale: locale)) }
        let text = (0..<row.count).map { code.sign(at: row.range.lowerBound + UInt64($0), in: seen).shown }.joined()
        let far = layout.distance(to: row.range.lowerBound).map { ", \($0)" } ?? ""
        return "Address \(layout.text(address: row.range.lowerBound))\(far). \(way == .hex1 ? "Bytes" : "Numbers") \(numbers.joined(separator: ", ")). Text \(text)"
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
        let has = seen.covers(range) ? seen : nil
        if let has, range.upperBound - range.lowerBound < 4_096 {
            return PlainListController.put([ByteCopy.text(range, as: form, code: code, layout: layout, seen: has, locale: locale)], isSecret: true)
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
                return found.map { ByteCopy.text(range, as: form, code: code, layout: layout, seen: $0, locale: locale) }
            }
            guard let self, !Task.isCancelled else { return }
            copying = nil
            guard let text else { return isGone = true }
            // Something else was copied meanwhile: that stays.
            if Pasteboard.general.changeCount == before { PlainListController.put([text], isSecret: true) }
        }
    }
}
