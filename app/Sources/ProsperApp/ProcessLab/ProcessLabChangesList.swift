import AppKit
import Combine
import ProcessMemoryCore
import SwiftUI

enum ProcessLabChangesColumn: String, CaseIterable {
    case time = "Time", address = "Address", before = "Before", written = "Written", now = "Now", from = "From"
    var width: (least: CGFloat, usual: CGFloat) {
        switch self {
        case .time: (96, 100)
        case .address: (110, 150)
        case .before: (70, 110)
        case .written: (110, 250)
        case .now: (70, 110)
        case .from: (86, 90)
        }
    }
    var hint: String {
        switch self {
        case .time: "When it was written"
        case .address: "Where it was written, by your name if there is one"
        case .before: "What lay there before. Hold Option for hexadecimal."
        case .written: "What was written. Hold Option for hexadecimal."
        case .now: "What lies there now. Hold Option for hexadecimal."
        case .from: "What you wrote it with"
        }
    }
}

/// #3503: the window of the own changes. It shows what the session recorded, reads the values of the rows in sight while it is seen, and
/// has the hand of the lab put values back.
@MainActor
final class ProcessLabChangesList: ObservableObject {
    struct Row: Equatable {
        enum ID: Hashable { case act(Int), item(Int) }
        let id: ID
        /// Its places in `acts`. No item: an act of many, which opens.
        let act: Int, item: Int?
        let isInside: Bool
    }
    static let empty = "You changed nothing in this program yet."
    static let noMatch = "No change has these words."
    static let dropped = "Older changes are no longer listed."
    /// Of a long value only this much is shown.
    static let mostShown = 256

    /// As they were when the rows were made.
    private(set) var acts: [ProcessLabChanges.Act] = []
    private(set) var rows: [Row] = []
    /// Goes up when the rows are others.
    @Published private(set) var rowsTurn = 0
    /// Goes up when only their texts are.
    @Published private(set) var textTurn = 0
    @Published var filter = "" { didSet { if filter != oldValue { arrange() } } }
    @Published private(set) var note: String?
    @Published private(set) var isBusy = false
    /// Before all of them are put back: how many places that are.
    @Published private(set) var question: String?
    @Published var chosen: Set<Row.ID> = []
    /// Those that the last Put Back left alone.
    private(set) var left: [ProcessLabBack] = []
    /// Option is down.
    var isHex = false { didSet { if isHex != oldValue { textTurn += 1 } } }
    var isVisible = false { didSet { if isVisible != oldValue { follow() } } }
    var filterField: ProcessLabModel.Field?

    let session: ProcessLabSession, locale: Locale
    private weak var hand: ProcessLabHand?
    private let clock: ProcessLabClock, place: (UInt64) -> String, name: (UInt64) -> String?
    private var opened: Set<Int> = [], now: [Int: [UInt8]?] = [:], seen: Range<Int> = 0..<0
    private var ticker: AnyObject?, isReading = false, isDue = false, isStale = true, program: Int
    private var watches: Set<AnyCancellable> = []

    /// `place`: an address as the lab shows it. `name`: the own name of it, cleaned.
    init(_ session: ProcessLabSession, _ hand: ProcessLabHand, clock: ProcessLabClock = .live, place: @escaping (UInt64) -> String, name: @escaping (UInt64) -> String?) {
        (self.session, self.hand, self.clock, self.place, self.name) = (session, hand, clock, place, name)
        (locale, program) = (session.panel.locale, session.changes.program)
        session.changes.$turn.dropFirst().sink { [weak self] _ in self?.hear() }.store(in: &watches)
        // `state` is told a moment before it stands there.
        session.$state.removeDuplicates().dropFirst().sink { [weak self] _ in DispatchQueue.main.async { self?.follow() } }.store(in: &watches)
        arrange()
    }
    convenience init(_ lab: ProcessLabModel) {
        self.init(lab.session, lab.hand, place: { [weak lab] in KeptTableWords.clean(lab?.address($0) ?? "0x" + PlaceText.hex($0)) }, name: { [weak lab] in lab?.own.shown(at: $0) })
    }

    func close() {
        isVisible = false
        watches = []
    }

    // MARK: the rows

    private func hear() {
        if program != session.changes.program {
            program = session.changes.program
            (left, opened, now, note, question, isBusy, chosen) = ([], [], [:], nil, nil, false, [])
        }
        // Its number may be another one by now.
        if question != nil { question = nil }
        isStale = true
        if isVisible { arrange() }
    }

    private func follow() {
        if isVisible, isStale { arrange() }
        beat()
    }

    private func arrange() {
        isStale = false
        acts = session.changes.acts
        let words = filter.split(whereSeparator: \.isWhitespace).map(String.init)
        var new: [Row] = []
        for at in acts.indices.reversed() {
            let items = acts[at].items
            func fits(_ item: ProcessLabChanges.Item) -> Bool { words.isEmpty || has(item, words) }
            if items.count == 1, let item = items.first {
                if fits(item) { new.append(Row(id: .item(item.id), act: at, item: 0, isInside: false)) }
            } else if opened.contains(acts[at].id) {
                let inside = items.indices.filter { fits(items[$0]) }
                guard !inside.isEmpty else { continue }
                new.append(Row(id: .act(acts[at].id), act: at, item: nil, isInside: false))
                for place in inside { new.append(Row(id: .item(items[place].id), act: at, item: place, isInside: true)) }
            } else if items.contains(where: fits) {
                new.append(Row(id: .act(acts[at].id), act: at, item: nil, isInside: false))
            }
        }
        if new.map(\.id) == rows.map(\.id) { (rows, textTurn) = (new, textTurn + 1) } else {
            rows = new
            let there = Set(new.map(\.id))
            if !chosen.isSubset(of: there) { chosen.formIntersection(there) }
            let items = Set(new.compactMap { if case .item(let id) = $0.id { id } else { nil } })
            now = now.filter { items.contains($0.key) }
            rowsTurn += 1
        }
    }

    /// Each word in its address, its name or one of its values.
    private func has(_ item: ProcessLabChanges.Item, _ words: [String]) -> Bool {
        let texts = ["0x" + PlaceText.hex(item.address), place(item.address), name(item.address) ?? "", value(item.before, item), value(item.written, item)]
        return words.allSatisfy { word in texts.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil } }
    }

    private func item(_ row: Row) -> ProcessLabChanges.Item? {
        guard let at = row.item, acts.indices.contains(row.act), acts[row.act].items.indices.contains(at) else { return nil }
        return acts[row.act].items[at]
    }

    /// Only an act of many opens. false: this is none.
    @discardableResult
    func open(_ row: Int, _ isOpen: Bool? = nil) -> Bool {
        guard rows.indices.contains(row), case .act(let id) = rows[row].id, isOpen ?? !opened.contains(id) != opened.contains(id) else { return false }
        if opened.remove(id) == nil { opened.insert(id) }
        arrange()
        return true
    }

    /// In place of the rows; nil: there are some.
    var instead: String? {
        if !rows.isEmpty { return nil }
        if !acts.isEmpty { return Self.noMatch }
        return session.changes.goneWords(locale) ?? (session.state == .open ? Self.empty : ProcessLabView.none)
    }
    var sum: String {
        let count = acts.count, text = count == 1 ? "1 change" : "\(number(count)) changes"
        return session.changes.hasDropped ? text + ". " + Self.dropped : text
    }
    private func number(_ count: Int) -> String { count.formatted(.number.locale(locale)) }

    // MARK: what a cell shows

    func text(_ row: Int, _ column: ProcessLabChangesColumn) -> ProcessLabHitCell.Text {
        guard rows.indices.contains(row), acts.indices.contains(rows[row].act) else { return .init(text: "") }
        let row = rows[row], act = acts[row.act], item = self.item(row)
        switch column {
        case .time: return .init(text: row.isInside ? "" : act.time.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: locale)))
        case .from: return .init(text: row.isInside ? "" : act.from.title)
        case .address:
            guard let item else { return .init(text: "\(opened.contains(act.id) ? "\u{25BE}" : "\u{25B8}") \(number(act.items.count)) places", hint: "Double-click or Return shows each of them") }
            let hex = "0x" + PlaceText.hex(item.address), own = name(item.address), text = own ?? place(item.address)
            return .init(text: (row.isInside ? "    " : "") + text, hint: text == hex ? hex : "\(text)\n\(hex)")
        case .before: return .init(text: item.map { $0.hold == nil ? value($0.before, $0) : "" } ?? "")
        case .written:
            guard let item else {
                let held = act.items.compactMap(\.hold)
                guard !held.isEmpty else { return .init(text: "") }
                // Of many, until the last of them was let go.
                return .init(text: words(act.time, held.contains { $0.until == nil } ? nil : held.compactMap(\.until).max()))
            }
            let value = self.value(item.written, item)
            guard let hold = item.hold else { return .init(text: value) }
            return .init(text: words(act.time, hold.until) + " at " + value + (hold.way == .still ? "" : hold.way == .up ? ", may go up" : ", may go down"))
        case .now:
            guard let item, let now = now[item.id] else { return .init(text: "") }
            guard let now else { return .init(text: ProcessLabHit.unreadable, isDim: true) }
            // Of bits only its own: the program goes on with their neighbors.
            let isOther = item.hold == nil && item.kind.own(now) != item.kind.own(Array(item.written.prefix(now.count)))
            return .init(text: value(now, item, of: item.written.count), hint: isOther ? value(now, item, of: item.written.count) + "\nChanged since you wrote it" : nil)
        }
    }

    private func words(_ from: Date, _ until: Date?) -> String {
        let style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale), start = from.formatted(style)
        guard let until else { return "Held since \(start)" }
        return "Held \(start) to \(until.formatted(style))"
    }

    /// Cleaned. `all`: as many bytes as the value has, when these are only its first.
    private func value(_ bytes: [UInt8], _ item: ProcessLabChanges.Item, of all: Int? = nil) -> String {
        let all = all ?? bytes.count, part = Array(bytes.prefix(Self.mostShown))
        var kind: KeptKind? = item.kind, show = item.show
        switch item.kind {
        case .number(let type): if isHex, KeptShow.hex.fits(type) { show = .hex }
        case .text(let form, _, let isEnded): kind = KeptLength(part.count).map { isHex ? .bytes($0) : .text(form, $0, isEnded: isEnded) }
        case .bytes: kind = KeptLength(part.count).map { .bytes($0) }
        case .bits: if isHex { kind = KeptLength(part.count).map { .bytes($0) } }
        }
        let text = kind.flatMap { KeptValue.text(part, kind: $0, show: $0.isNumber ? show : .usual, locale: locale) } ?? ""
        return KeptTableWords.clean(text) + (part.count < all ? "\u{2026}" : "")
    }

    func spoken(_ row: Int) -> String {
        var all: [String] = []
        for column in ProcessLabChangesColumn.allCases {
            // Without the mark of an act that opens.
            let text = self.text(row, column).text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{25BE}\u{25B8} "))
            if !text.isEmpty { all.append(column == .address ? text : "\(column.rawValue) \(text)") }
        }
        return all.joined(separator: ", ")
    }

    func copy(_ places: IndexSet) {
        PlainListController.put(places.prefix(ProcessLabModel.mostCopied).map(line), isSecret: true)
    }

    private func line(_ row: Int) -> String {
        let texts: [String] = ProcessLabChangesColumn.allCases.map { text(row, $0).text.trimmingCharacters(in: .whitespaces) }
        return texts.joined(separator: "\t")
    }

    // MARK: what lies there now

    /// The rows in sight; nil: none.
    func show(_ new: Range<Int>?) {
        guard new ?? 0..<0 != seen else { return }
        seen = new ?? 0..<0
        beat()
    }

    private var isLive: Bool { isVisible && session.state == .open && !seen.isEmpty }

    private func beat() {
        guard isLive else { return ticker = nil }
        if ticker == nil { ticker = clock.every(ProcessLabSession.beat) { [weak self] in self?.read() } }
        read()
    }

    private func read() {
        guard isLive else { return }
        // Other rows came into sight, or values were put back: once more after this one.
        guard !isReading else { return isDue = true }
        isDue = false
        var ids: [Int] = [], spots: [MemorySpot] = []
        for row in seen.clamped(to: rows.indices) {
            guard let item = self.item(rows[row]), spots.count < MemorySearch.most else { continue }
            ids.append(item.id)
            spots.append(MemorySpot(address: item.address, count: min(item.written.count, Self.mostShown)))
        }
        guard !spots.isEmpty else { return }
        isReading = true
        let mine = program
        Task { [weak self, session] in
            let values = await session.values(spots)
            guard let self else { return }
            isReading = false
            defer { if isDue { read() } }
            guard let values, mine == program, values.count == ids.count else { return }
            let old = now
            for (id, value) in zip(ids, values) { now[id] = .some(value) }
            if old != now { textTurn += 1 }
        }
    }

    // MARK: the way back

    private func items(_ ids: Set<Row.ID>) -> [ProcessLabChanges.Item] {
        session.changes.acts.flatMap { act in ids.contains(.act(act.id)) ? act.items : act.items.filter { ids.contains(.item($0.id)) } }
    }
    private func held(_ items: [ProcessLabChanges.Item]) -> Set<UInt32> { Set(items.compactMap { $0.hold?.until == nil ? $0.hold?.number : nil }) }

    /// Why nothing can be put back now; nil: it can.
    var whyNot: String? {
        if session.state != .open { return KeptTableWords.gone }
        return isBusy ? "Values are being put back." : nil
    }

    func putBack() {
        let items = self.items(chosen)
        guard whyNot == nil, !items.isEmpty else { return }
        go(ProcessLabBack.places(items), held(items))
    }

    /// Over what the program has written since.
    func putBackAnyway() {
        guard whyNot == nil, !left.isEmpty else { return }
        go(left, [], anyway: true)
    }

    func askForAll() {
        guard whyNot == nil, !session.changes.acts.isEmpty else { return }
        let items = session.changes.acts.flatMap(\.items), places = ProcessLabBack.places(items).count, held = self.held(items).count
        var parts: [String] = []
        if places > 0 { parts.append(places == 1 ? "put 1 value back to what it was before your first change" : "put \(number(places)) values back to what they were before your first changes") }
        if held > 0 { parts.append(held == 1 ? "let 1 held value go" : "let \(number(held)) held values go") }
        guard !parts.isEmpty else { return note = ProcessLabBackReport().words(locale) }
        let text = parts.joined(separator: " and ")
        question = text.prefix(1).uppercased() + text.dropFirst() + "?" + (filter.isEmpty ? "" : " This includes those that the filter hides.")
    }
    func answer(_ isYes: Bool) {
        guard question != nil else { return }
        question = nil
        guard isYes, whyNot == nil else { return }
        let items = session.changes.acts.flatMap(\.items)
        go(ProcessLabBack.places(items), held(items))
    }

    private func go(_ places: [ProcessLabBack], _ numbers: Set<UInt32>, anyway: Bool = false) {
        guard let hand else { return }
        (left, note, question) = ([], nil, nil)
        guard !places.isEmpty || !numbers.isEmpty else { return note = ProcessLabBackReport().words(locale) }
        isBusy = true
        let mine = program
        hand.putBack(places, lettingGo: numbers, anyway: anyway) { [weak self] report in
            guard let self, mine == program else { return }
            (left, note, isBusy) = (report.others, report.words(locale), false)
            beat()
        }
    }
}

private extension KeptKind { var isNumber: Bool { if case .number = self { true } else { false } } }
