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
    /// #3526: what is asked before values are put back, and the places it asked about: its answer means these, whatever comes later.
    struct Question {
        fileprivate struct Way { var places: [ProcessLabBack] = [], held: Set<UInt32> = [], anyway = false, scripts: [ProcessLabScriptWay] = [] }
        let text: String
        /// The buttons. `shown` nil: there is no such choice.
        let all: String, shown: String?
        fileprivate let every: Way, some: Way, isOfChosen: Bool
    }
    static let unsure = "\u{26A0}\u{FE0E} ", unknown = "Unknown"
    static let unsureHint = "It was written, but when it was read again something else was there, or it could not be read."
    static let whyUnknown = "What was there before is not known."
    static let empty = "You changed nothing in this program yet."
    static let noMatch = "No change has these words."
    static let filtering = "The changes are being filtered."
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
    @Published var filter = "" { didSet { if filter != oldValue { filterChanged() } } }
    @Published private(set) var note: String?
    @Published private(set) var isBusy = false
    /// Before all of them are put back, or some that the filter hides: how many places that are. It goes when the filter, the changes or the
    /// chosen rows it asks about are others.
    @Published private(set) var asked: Question?
    var question: String? { asked?.text }
    @Published var chosen: Set<Row.ID> = [] { didSet { if chosen != oldValue, asked?.isOfChosen == true { asked = nil } } }
    /// Those that the last Put Back left alone.
    private(set) var left: [ProcessLabBack] = []
    /// Option is down.
    var isHex = false { didSet { if isHex != oldValue { textTurn += 1 } } }
    var isVisible = false {
        didSet {
            guard isVisible != oldValue else { return }
            session.changes.isSeen(by: self, isVisible)
            follow()
        }
    }
    var filterField: ProcessLabModel.Field?

    let session: ProcessLabSession, locale: Locale
    private weak var hand: ProcessLabHand?
    private let clock: ProcessLabClock, place: (UInt64) -> String, name: (UInt64) -> String?
    /// The words of the filter.
    private var sought: [String] = []
    /// #3526: with a filter so many places are looked at in one go. More of them go part by part, with everything else of the app in
    /// between: 16 MB of changes are 262,144 places, and each makes five texts. The rows stay those of before until all are done.
    var mostAtOnce = 100
    @Published private(set) var isSifting = false
    private var sifting: Task<Void, Never>?
    /// Of the items up to this number: those that fit, and the last of them in each act. Items go only from the front of an act.
    private var siftedTo = 0, fitting: Set<Int> = [], lastFitting: [Int: Int] = [:]
    private var opened: Set<Int> = [], now: [Int: [UInt8]?] = [:], seen: Range<Int> = 0..<0
    private var ticker: AnyObject?, isReading = false, isDue = false, isStale = true, program: Int
    private var watches: Set<AnyCancellable> = []

    /// `place`: an address as the lab shows it. `name`: the own name of it, cleaned.
    init(_ session: ProcessLabSession, _ hand: ProcessLabHand, clock: ProcessLabClock = .live, place: @escaping (UInt64) -> String, name: @escaping (UInt64) -> String?) {
        (self.session, self.hand, self.clock, self.place, self.name) = (session, hand, clock, place, name)
        (locale, program) = (session.panel.locale, session.changes.program)
        // #3535: `hear` comes before anything else can look at the rows, and has the acts again then.
        session.changes.willAdd = { [weak self] in if let self, isVisible, sifting == nil, sought.isEmpty { acts = [] } }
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
        forgetSifted()
        watches = []
    }

    // MARK: the rows

    private func hear() {
        if program != session.changes.program {
            program = session.changes.program
            forgetSifted()
            (left, opened, now, note, asked, isBusy, chosen) = ([], [], [:], nil, nil, false, [])
        }
        // Its number may be another one by now.
        if asked != nil { asked = nil }
        isStale = true
        if isVisible { arrange() }
    }

    private func follow() {
        if isVisible, isStale { arrange() }
        beat()
    }

    private func filterChanged() {
        (asked, sought) = (nil, filter.split(whereSeparator: \.isWhitespace).map(String.init))
        forgetSifted()
        arrange()
    }

    private func forgetSifted() {
        sifting?.cancel()
        (sifting, siftedTo, fitting, lastFitting) = (nil, 0, [], [:])
        if isSifting { isSifting = false }
    }

    /// false: that takes longer, and the rows are made when it is done.
    private func isSifted(_ acts: [ProcessLabChanges.Act]) -> Bool {
        if sought.isEmpty || acts.reduce(0, { $0 + $1.items.count }) <= mostAtOnce { return true }
        let to = acts.compactMap { $0.items.last?.id }.max() ?? 0
        if to <= siftedTo { return true }
        let from = siftedTo, part = max(mostAtOnce, 1)
        if !isSifting { isSifting = true }
        sifting = Task { [weak self] in
            var count = 0
            for act in acts {
                for item in act.items.reversed() {
                    if item.id <= from { break }
                    guard !Task.isCancelled, let self else { return }
                    if matches(item) {
                        fitting.insert(item.id)
                        lastFitting[act.id] = max(lastFitting[act.id] ?? 0, item.id)
                    }
                    count += 1
                    if count % part == 0 { await Task.yield() }
                }
            }
            guard !Task.isCancelled, let self else { return }
            (sifting, siftedTo) = (nil, to)
            arrange()
        }
        return false
    }

    private func arrange() {
        // What comes meanwhile is looked at after it.
        guard sifting == nil else { return }
        let all = session.changes.acts
        guard isSifted(all) else { return }
        if isSifting { isSifting = false }
        isStale = false
        acts = all
        var new: [Row] = []
        for at in acts.indices.reversed() {
            let items = acts[at].items
            if let script = acts[at].script {
                if fits(script) { new.append(Row(id: .act(acts[at].id), act: at, item: nil, isInside: false)) }
            } else if items.count == 1, let item = items.first {
                if fits(item) { new.append(Row(id: .item(item.id), act: at, item: 0, isInside: false)) }
            } else if opened.contains(acts[at].id) {
                let inside = items.indices.filter { fits(items[$0]) }
                guard !inside.isEmpty else { continue }
                new.append(Row(id: .act(acts[at].id), act: at, item: nil, isInside: false))
                for place in inside { new.append(Row(id: .item(items[place].id), act: at, item: place, isInside: true)) }
            } else if fits(acts[at]) {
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

    /// Each word of the filter in its address, its name or one of its values.
    private func fits(_ item: ProcessLabChanges.Item) -> Bool {
        if sought.isEmpty { return true }
        // A held value can be at another address by now.
        let isHeld = item.hold.map { $0.until == nil } ?? false
        return item.id <= siftedTo && !isHeld ? fitting.contains(item.id) : matches(item)
    }
    private func fits(_ act: ProcessLabChanges.Act) -> Bool {
        // Values are held by acts of their own, of 100 at most.
        guard let last = act.items.last, last.id <= siftedTo, last.hold == nil, let first = act.items.first else { return act.items.contains(where: fits) }
        return lastFitting[act.id].map { $0 >= first.id } ?? false
    }
    private func matches(_ item: ProcessLabChanges.Item) -> Bool {
        let texts = ["0x" + PlaceText.hex(item.address), place(item.address), name(item.address) ?? "", value(item.before, item), value(item.written, item)]
        return sought.allSatisfy { word in texts.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil } }
    }

    /// #3592: the line of a script by its name.
    private func fits(_ script: ProcessLabScriptWay) -> Bool {
        sought.allSatisfy { word in [script.script, ProcessLabChangeFrom.script.title].contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil } }
    }

    private func item(_ row: Row) -> ProcessLabChanges.Item? {
        guard let at = row.item, acts.indices.contains(row.act), acts[row.act].items.indices.contains(at) else { return nil }
        return acts[row.act].items[at]
    }

    /// Only an act of many opens. false: this is none.
    @discardableResult
    func open(_ row: Int, _ isOpen: Bool? = nil) -> Bool {
        guard rows.indices.contains(row), case .act(let id) = rows[row].id, acts.indices.contains(rows[row].act), acts[rows[row].act].script == nil, isOpen ?? !opened.contains(id) != opened.contains(id) else { return false }
        if opened.remove(id) == nil { opened.insert(id) }
        arrange()
        return true
    }

    /// In place of the rows; nil: there are some.
    var instead: String? {
        if !rows.isEmpty { return nil }
        if isSifting { return Self.filtering }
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
        if let script = act.script, let text = self.text(script, column) { return text }
        switch column {
        case .time: return .init(text: row.isInside ? "" : act.time.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: locale)))
        case .from: return .init(text: row.isInside ? "" : act.from.short, hint: act.from.short == act.from.title ? nil : act.from.title)
        case .address:
            guard let item else { return .init(text: "\(opened.contains(act.id) ? "\u{25BE}" : "\u{25B8}") \(number(act.items.count)) places", hint: "Double-click or Return shows each of them") }
            let hex = "0x" + PlaceText.hex(item.address), own = name(item.address), text = own ?? place(item.address)
            return .init(text: (row.isInside ? "    " : "") + text, hint: (text == hex ? hex : "\(text)\n\(hex)") + (wandered(item).map { "\n" + $0 } ?? ""))
        case .before: return .init(text: item.map { $0.hold != nil ? "" : $0.isKnown ? value($0.before, $0) : Self.unknown } ?? "")
        case .written:
            guard let item else {
                let unsure = act.items.count { !$0.isConfirmed }
                if unsure > 0 { return .init(text: "\(Self.unsure)\(number(unsure)) not confirmed", hint: "Double-click or Return shows each of them") }
                let held = act.items.compactMap(\.hold)
                guard !held.isEmpty else { return .init(text: "") }
                // Of many, until the last of them was let go.
                return .init(text: words(act.time, held.contains { $0.until == nil } ? nil : held.compactMap(\.until).max()))
            }
            let value = self.value(item.written, item)
            guard item.isConfirmed else { return .init(text: "\(Self.unsure)Not confirmed: \(value)", hint: "\(value)\n\(Self.unsureHint)") }
            guard let hold = item.hold else { return .init(text: value) }
            return .init(text: words(act.time, hold.until) + " at " + value + (hold.way == .still ? "" : hold.way == .up ? ", may go up" : ", may go down"))
        case .now:
            guard let item, let now = now[item.id] else { return .init(text: "") }
            guard let now else { return .init(text: ProcessLabHit.unreadable, isDim: true) }
            // Of bits only its own: the program goes on with their neighbors.
            let isOther = item.hold == nil && item.kind.own(now) != item.kind.own(Array(item.written.prefix(now.count)))
            return .init(text: value(now, item, of: item.written.count), hint: isOther ? value(now, item, of: item.written.count) + (item.isConfirmed ? "\nChanged since you wrote it" : "\nNot the value you wrote") : nil)
        }
    }

    /// #3592: how many places the run wrote, and the name of its script. nil: as for every act.
    private func text(_ script: ProcessLabScriptWay, _ column: ProcessLabChangesColumn) -> ProcessLabHitCell.Text? {
        switch column {
        case .time, .from: nil
        case .address: .init(text: script.count == 0 ? "Taken back" : script.count == 1 ? "1 place" : "\(number(script.count)) places", hint: "All that this run of the script wrote. Put Back takes it back, and ends the script if it still runs.")
        case .written: .init(text: "By \u{201C}\(script.script)\u{201D}", hint: script.script)
        case .before, .now: .init(text: "")
        }
    }

    /// Of a held value that follows pointers, once it was held at more than one address.
    private func wandered(_ item: ProcessLabChanges.Item) -> String? {
        guard let count = item.hold?.addresses, count > 1 else { return nil }
        return "Held at \(number(count)) addresses, one after the other"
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
        case .bits, .ownType: if isHex { kind = KeptLength(part.count).map { .bytes($0) } }
        }
        let text = kind.flatMap { KeptValue.text(part, kind: $0, show: $0.isNumber ? show : .usual, locale: locale) } ?? ""
        return KeptTableWords.clean(text) + (part.count < all ? "\u{2026}" : "")
    }

    func spoken(_ row: Int) -> String {
        var all: [String] = []
        for column in ProcessLabChangesColumn.allCases {
            // Without the mark of an act that opens, and the sign before words that say the same.
            let text = self.text(row, column).text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{25BE}\u{25B8}\u{26A0}\u{FE0E} "))
            if !text.isEmpty { all.append(column == .address ? text : "\(column.rawValue) \(text)") }
        }
        if rows.indices.contains(row), let item = item(rows[row]), let wandered = wandered(item) { all.append(wandered) }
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
    /// #3592: of these lines, or of all; the newest first.
    private func scripts(_ ids: Set<Row.ID>? = nil) -> [ProcessLabScriptWay] {
        session.changes.acts.reversed().compactMap { act in ids?.contains(.act(act.id)) ?? true ? act.script : nil }.filter { $0.count > 0 }
    }
    private func held(_ items: [ProcessLabChanges.Item]) -> Set<UInt32> { Set(items.compactMap { $0.hold?.until == nil ? $0.hold?.number : nil }) }

    /// Why nothing can be put back now; nil: it can.
    var whyNot: String? {
        if session.state != .open { return KeptTableWords.gone }
        return isBusy ? "Values are being put back." : nil
    }

    /// The same for the chosen rows.
    var whyNotChosen: String? {
        if let whyNot { return whyNot }
        if chosen.isEmpty { return "Select a change" }
        if isSifting { return Self.filtering }
        let hasKnown = session.changes.acts.contains { act in
            let isWhole = chosen.contains(.act(act.id))
            return act.items.contains { $0.isKnown && (isWhole || chosen.contains(.item($0.id))) }
        }
        return hasKnown || !scripts(chosen).isEmpty ? nil : Self.whyUnknown
    }

    private func way(_ items: [ProcessLabChanges.Item]) -> Question.Way { .init(places: ProcessLabBack.places(items), held: held(items), scripts: scripts(chosen)) }

    /// #3526: asks first when the filter hides some of what would be put back.
    func putBack() {
        guard whyNotChosen == nil else { return }
        let items = self.items(chosen), all = items.filter(\.canGoBack), shown = all.filter(fits)
        guard shown.count < all.count else { return go(way(items)) }
        let acts = session.changes.acts.count { act in chosen.contains(.act(act.id)) || act.items.contains { chosen.contains(.item($0.id)) } }
        let byScripts = scripts(chosen).reduce(0) { $0 + $1.count }, whole = all.count + byScripts
        let held = byScripts == 0 && all.allSatisfy { $0.hold != nil }, which = acts == 1 ? " of this change" : " of the chosen changes", count = number(whole)
        let text = held ? (all.count == 1 ? "Let the held value\(which) go" : "Let all \(count) held values\(which) go") : whole == 1 ? "Put back the 1 place\(which)" : "Put back all \(count) places\(which)"
        ask(text, whole, shown.count + byScripts, way(all), way(shown), isOfChosen: true)
    }

    private func ask(_ text: String, _ all: Int, _ shown: Int, _ every: Question.Way, _ some: Question.Way, isOfChosen: Bool) {
        let filter = shown > 0 ? "The filter shows \(number(shown))." : all == 1 ? "The filter hides it." : "The filter shows none of them."
        note = nil
        asked = Question(text: text + "? " + filter, all: all == 1 ? "Yes" : "All \(number(all))", shown: shown > 0 ? "Only the \(number(shown)) Shown" : nil, every: every, some: some, isOfChosen: isOfChosen)
    }

    /// Over what the program has written since.
    func putBackAnyway() {
        guard whyNot == nil, !isSifting, !left.isEmpty else { return }
        let every = Question.Way(places: left, anyway: true)
        if sought.isEmpty { return go(every) }
        let shown = ProcessLabBack.places(left, of: session.changes.acts.flatMap(\.items).filter(fits))
        guard shown.count < left.count else { return go(every) }
        let text = left.count == 1 ? "Write the value from before over the one that is there now" : "Write all \(number(left.count)) values from before over those that are there now"
        ask(text, left.count, shown.count, every, .init(places: shown, anyway: true), isOfChosen: false)
    }

    func askForAll() {
        guard whyNot == nil, !session.changes.acts.isEmpty else { return }
        let items = session.changes.acts.flatMap(\.items), places = ProcessLabBack.places(items), held = self.held(items), scripts = scripts(), count = scripts.reduce(places.count) { $0 + $1.count }
        var parts: [String] = []
        // Of a place that was changed before those that are listed its first value is not known any more.
        let isCut = session.changes.hasDropped
        if count > 0 { parts.append(count == 1 ? "put 1 value back to what it was before \(isCut ? "the oldest change of it that is still listed" : "your first change")" : "put \(number(count)) values back to what they were before \(isCut ? "the oldest changes of them that are still listed" : "your first changes")") }
        if !held.isEmpty { parts.append(held.count == 1 ? "let 1 held value go" : "let \(number(held.count)) held values go") }
        guard !parts.isEmpty else { return note = ProcessLabBackReport().words(locale) }
        let text = parts.joined(separator: " and ")
        let way = Question.Way(places: places, held: held, scripts: scripts)
        asked = Question(text: text.prefix(1).uppercased() + text.dropFirst() + "?" + (filter.isEmpty ? "" : " This includes those that the filter hides."), all: ProcessLabChangesView.all, shown: nil,
                         every: way, some: way, isOfChosen: false)
    }
    /// `onlyShown`: without those that the filter hid when it was asked.
    func answer(_ isYes: Bool, onlyShown: Bool = false) {
        guard let asked else { return }
        self.asked = nil
        guard isYes, whyNot == nil else { return }
        go(onlyShown ? asked.some : asked.every)
    }

    private func go(_ way: Question.Way) {
        guard let hand else { return }
        (left, note, asked) = ([], nil, nil)
        guard !way.places.isEmpty || !way.held.isEmpty || !way.scripts.isEmpty else { return note = ProcessLabBackReport().words(locale) }
        isBusy = true
        let mine = program
        hand.putBack(way.places, lettingGo: way.held, anyway: way.anyway) { [weak self] report in self?.goOn(way.scripts[...], report, mine, new: report) }
    }

    /// #3592: then what scripts wrote, run after run. What was left alone before that is tried once more: a script may have written over it.
    private func goOn(_ scripts: ArraySlice<ProcessLabScriptWay>, _ report: ProcessLabBackReport, _ mine: Int, isAgain: Bool = false, new: ProcessLabBackReport) {
        guard mine == program, let hand else { return }
        // #3597: where the bytes from before lie again by another way than its own, a script has nothing to take back either.
        if !new.places.isEmpty { for act in session.changes.acts { act.script?.areBack(new.places) } }
        if let script = scripts.first { return hand.takeBack(script) { [weak self] more in self?.goOn(scripts.dropFirst(), report.with(more), mine, isAgain: true, new: more) } }
        if isAgain, !report.others.isEmpty, report.back > 0 {
            var before = report
            before.others = []
            return hand.putBack(report.others, lettingGo: []) { [weak self] more in self?.goOn([], before.with(more), mine, new: more) }
        }
        (left, note, isBusy) = (report.others, report.words(locale), false)
        beat()
    }
}

private extension KeptKind { var isNumber: Bool { if case .number = self { true } else { false } } }
