import AppKit
import Combine
import ImageUsesCore
import ProcessMemoryCore
import SwiftUI

/// #3623: the places in the data of a library that its code uses and that fit the filter, in their order. It never changes and any
/// thread may make one. By address without a typed text only the begin of each page is held, else the rows that fit.
struct ProcessLabFixedRows: Sendable, PointerMapPrivate {
    enum Column: String, Sendable { case address, name, uses, value }
    struct Sort: Equatable, Sendable { var column = Column.address, isUp = true }
    /// With more rows than this they stand by address; of a typed text no more are listed.
    static let most = 100_000, page = 200

    let turn: Int, library: ProcessLabLibrary, shift: UInt64, sort: Sort, count: Int
    /// Asked for another order, and there are too many for it.
    let isTooMany: Bool
    /// More rows fit than are listed.
    let isCut: Bool
    private let range: ClosedRange<UInt64>, least: Int
    /// Where the pages begin.
    private let begins: [UInt32]
    private let some: [ImageDataTarget]?

    /// `name`: the library, as it stands before the "+". nil: no longer wanted.
    init?(_ turn: Int, _ library: ProcessLabLibrary, _ shift: UInt64, name: String, own: OwnNames?, typed: String, least: Int, sort: Sort,
          most: Int = most, isWanted: () -> Bool) {
        let offsets = Self.range(typed), text = offsets == nil && !typed.isEmpty ? typed : nil
        let range = offsets.map { Self.addresses($0, from: library.base) } ?? 0...UInt64.max
        func fits(_ one: ImageDataTarget, _ text: String) -> Bool {
            if Self.place(name, one.address &- library.base).range(of: text, options: .caseInsensitive) != nil { return true }
            guard let own, own.count > 0 else { return false }
            return own.names(at: one.address &+ shift).contains { own[$0]?.name.range(of: text, options: .caseInsensitive) != nil }
        }
        var begins: [UInt32] = [], some: [ImageDataTarget] = [], count = 0, next = range == nil ? nil : Optional(0)
        while let from = next, text == nil || some.count <= most {
            guard isWanted() else { return nil }
            let page = library.uses.dataTargets(in: range ?? 0...0, least: least, from: from, limit: Self.page)
            if let text {
                some += page.rows.filter { fits($0, text) }
            } else {
                begins.append(UInt32(clamping: from))
                count += page.rows.count
                if sort.column == .uses, some.count <= most { some += page.rows }
            }
            next = page.next
        }
        if text != nil { count = some.count }
        isCut = text != nil && count > most
        isTooMany = sort.column != .address && count > most
        let sort = isTooMany ? Sort() : sort
        if isCut { (some, count) = (Array(some.prefix(most)), most) }
        if sort.column == .uses { some.sort { ($0.count, $0.address) < ($1.count, $1.address) } }
        guard isWanted() else { return nil }
        (self.turn, self.library, self.shift, self.sort, self.count) = (turn, library, shift, sort, count)
        (self.range, self.least, self.begins) = (range ?? 0...0, least, begins)
        self.some = text != nil || sort.column == .uses ? some : nil
    }

    static func place(_ name: String, _ offset: UInt64) -> String { name + "+" + ProcessLabFiles.hex(offset) }

    /// "0x4000-0x5000": from the first to the last offset in the library. nil: a text to look for.
    static func range(_ typed: String) -> ClosedRange<UInt64>? {
        let ends = typed.split(separator: "-", omittingEmptySubsequences: false).map { one -> UInt64? in
            let one = one.trimmingCharacters(in: .whitespaces).lowercased()
            return one.hasPrefix("0x") && !one.dropFirst(2).hasPrefix("+") ? UInt64(one.dropFirst(2), radix: 16) : nil
        }
        guard ends.count == 2, let low = ends[0], let high = ends[1], low <= high else { return nil }
        return low...high
    }
    /// nil: all of it lies behind the last address there is.
    static func addresses(_ offsets: ClosedRange<UInt64>, from base: UInt64) -> ClosedRange<UInt64>? {
        let low = base.addingReportingOverflow(offsets.lowerBound), high = base.addingReportingOverflow(offsets.upperBound)
        return low.overflow ? nil : low.partialValue...(high.overflow ? .max : high.partialValue)
    }

    /// The rows of one page: which those are, and the places there. An address of this library, not of the program.
    func rows(around row: Int) -> (from: Int, all: [ImageDataTarget])? {
        guard row >= 0, row < count else { return nil }
        let place = sort.isUp ? row : count - 1 - row, from = place - place % Self.page
        if let some { return (from, Array(some[from..<min(from + Self.page, some.count)])) }
        guard begins.indices.contains(from / Self.page) else { return nil }
        return (from, library.uses.dataTargets(in: range, least: least, from: Int(begins[from / Self.page]), limit: Self.page).rows)
    }
}

/// #3623: the page "Data" of the window of the loaded files: which fixed places the code of the chosen file uses, and what stands there
/// now. What file that is, and whether it was looked through, the page "Texts" knows. Only the rows in sight are read.
@MainActor
final class ProcessLabFixedList: ObservableObject, ProcessLabRowsSource {
    static let leasts = [1, 2, 5, 10, 50, 100]
    private enum Value: Equatable { case bytes([UInt8]), missing }

    @Published var typed = "" { didSet { if typed != oldValue { ask() } } }
    /// The fewest uses of a row.
    @Published var least = 1 { didSet { if least != oldValue { ask() } } }
    /// What the value is shown as, and kept as.
    @Published var type = ValueType.int32 { didSet { if type != oldValue { forgetValues(); pane?.renew(); read() } } }
    @Published private(set) var found: ProcessLabFixedRows?
    @Published private(set) var isAsking = false
    /// What became of the last act.
    @Published private(set) var note: String?
    private(set) var sort = ProcessLabFixedRows.Sort()
    let texts: ProcessLabTextList
    var field: ProcessLabModel.Field?
    weak var pane: ProcessLabRowsPane?
    /// Set by the window of Process Lab. A name that changes is shown at once.
    weak var own: ProcessLabOwnNames? {
        didSet {
            watch = own?.$names.dropFirst().sink { [weak self] _ in
                // It is told a moment before it stands there.
                DispatchQueue.main.async { [weak self] in self?.namesChanged() }
            }
        }
    }
    /// Puts places into the kept list, of so many that were chosen; what became of it, in words.
    var onKeep: ((_ places: [KeptPlace], _ type: ValueType, _ all: Int) -> String)?

    private struct Question: Equatable { let key: ProcessLabLibrary.Key, shift: UInt64, text: String, least: Int, sort: ProcessLabFixedRows.Sort, names: Int }
    private let clock: ProcessLabClock
    private var watch: AnyCancellable?, module: ProgramModule.ID?, isSeen = false, namesTurn = 0
    private var asked: Question?, asking: ProcessLabFiles.Wanted?, turn = 0
    private var held: (from: Int, all: [ImageDataTarget])?
    private var seen = 0..<0, values: [Int: Value] = [:], ticker: AnyObject?, isReading = false, isBehind = false, readTurn = 0

    init(_ texts: ProcessLabTextList, clock: ProcessLabClock) {
        (self.texts, self.clock) = (texts, clock)
        texts.onRenew = { [weak self] in self?.renew() }
    }

    private var uses: ProcessLabUses { texts.uses }

    // MARK: the library

    /// It is the page that is shown, and the window can be seen.
    func see(_ isSeen: Bool) {
        self.isSeen = isSeen
        ask()
        keepTime()
        read()
    }

    /// Another library ends what was asked for the one before.
    private func renew() {
        if texts.module?.id != module {
            module = texts.module?.id
            drop()
            if !typed.isEmpty { typed = "" }
            if note != nil { note = nil }
        }
        ask()
        keepTime()
    }

    private func drop() {
        asking?.end()
        turn += 1
        (asked, asking, held, seen) = (nil, nil, nil, 0..<0)
        forgetValues()
        if found != nil { found = nil }
        if isAsking { isAsking = false }
    }

    private func namesChanged() {
        namesTurn += 1
        if !typed.isEmpty { ask() }
        pane?.renew()
    }

    // MARK: the rows

    /// Beside the main thread, while it is shown; only the answer to the newest question counts.
    private func ask() {
        guard let module = texts.module, let library = uses.library(module) else { return drop() }
        guard isSeen else { return }
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = Question(key: library.key, shift: library.shift(to: module), text: text, least: least, sort: sort, names: text.isEmpty ? 0 : namesTurn)
        guard question != asked else { return }
        asking?.end()
        turn += 1
        let mine = turn, wanted = ProcessLabFiles.Wanted(), name = libraryName, names = own?.names
        (asked, asking) = (question, wanted)
        if !isAsking { isAsking = true }
        uses.run { [weak self] in
            guard let new = ProcessLabFixedRows(mine, library, question.shift, name: name, own: names, typed: question.text, least: question.least,
                                                sort: question.sort, isWanted: { wanted.isOn }) else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }
                    self.take(new)
                }
            }
        }
    }

    private func take(_ new: ProcessLabFixedRows) {
        // The table tells anew which rows are in sight.
        (held, seen, asking) = (nil, 0..<0, nil)
        forgetValues()
        keepTime()
        (found, isAsking) = (new, false)
    }

    private var libraryName: String { texts.module.map { ProcessLabFiles.cut(ProgramNamesWords.name($0)) } ?? "" }

    private func target(_ row: Int) -> (address: UInt64, count: Int)? {
        guard let found, row >= 0, row < found.count else { return nil }
        let place = found.sort.isUp ? row : found.count - 1 - row
        if held.map({ place >= $0.from && place - $0.from < $0.all.count }) != true { held = found.rows(around: row) }
        guard let held, place >= held.from, place - held.from < held.all.count else { return nil }
        let one = held.all[place - held.from]
        return (one.address &+ found.shift, one.count)
    }

    // MARK: the values

    private func forgetValues() {
        readTurn += 1
        (values, isReading, isBehind) = ([:], false, false)
    }

    func rowsSeen(_ rows: Range<Int>) {
        guard rows != seen else { return }
        seen = rows
        values = values.filter { rows.contains($0.key) }
        keepTime()
        read()
    }

    private var isLive: Bool { isSeen && !uses.isOver && found != nil && !seen.isEmpty }

    private func keepTime() {
        guard isLive else { return ticker = nil }
        if ticker == nil { ticker = clock.every(ProcessLabSession.beat) { [weak self] in self?.read() } }
    }

    /// One question at a time.
    private func read() {
        guard isLive else { return }
        guard !isReading else { return isBehind = true }
        let size = type.size, places = seen.compactMap { row in target(row).map { (row: row, spot: MemorySpot(address: $0.address, count: size)) } }
        guard !places.isEmpty else { return }
        (isReading, isBehind) = (true, false)
        let mine = readTurn, rows = places.map(\.row), spots = places.map(\.spot), session = uses.session
        Task { [weak self] in
            let answer = await session.values(spots)
            self?.come(answer, rows, mine)
        }
    }

    /// Of other rows, another type or another library: nothing of it is shown.
    private func come(_ answer: [[UInt8]?]?, _ rows: [Int], _ mine: Int) {
        guard mine == readTurn else { return }
        isReading = false
        if let answer, answer.count == rows.count {
            var new = values
            for (row, bytes) in zip(rows, answer) where seen.contains(row) { new[row] = bytes.map { .bytes($0) } ?? .missing }
            if new != values {
                values = new
                pane?.renew()
            }
        }
        // Other rows came into sight meanwhile.
        if isBehind, seen.contains(where: { values[$0] == nil }) { read() }
    }

    private func value(_ row: Int) -> (text: String, isDim: Bool) {
        switch values[row] {
        case .bytes(let bytes): KeptValue.text(bytes, kind: type, hex: false, locale: uses.locale).map { ($0, false) } ?? ("Cannot be read", true)
        case .missing: ("Cannot be read", true)
        case nil: (uses.isOver ? "Not read" : "\u{2026}", true)
        }
    }

    // MARK: words

    var countWords: String {
        guard let found else { return "" }
        return (found.count == 1 ? "1 address" : "\(uses.number(found.count)) addresses") + (isAsking ? "\u{2026}" : "")
    }
    /// One line under the table.
    var under: String? {
        guard let found else { return nil }
        let most = uses.number(ProcessLabFixedRows.most)
        let all = [texts.isOver ? "The program is no longer open. The values are those read last." : nil,
                   found.isCut ? "Only the first \(most) addresses that fit are listed." : nil,
                   found.isTooMany ? "Sorted by address: only up to \(most) addresses can be sorted in another way." : nil,
                   found.library.gapWords].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }
    var instead: String? {
        guard let found, found.count == 0 else { return nil }
        return typed.allSatisfy(\.isWhitespace) && least == 1 ? "The code of this file uses no fixed address in its data." : "No address fits this filter."
    }
    static func least(_ count: Int) -> String { count == 1 ? "All uses" : "\(count) uses or more" }

    // MARK: ProcessLabRowsSource

    let rowsVoice = "Fixed addresses"
    let rowColumns = [
        ProcessLabRowsColumn(id: "address", title: "Address", hint: "The file, and how far behind its begin. That stays the same in every start.", least: 150, usual: 300, isWide: true, isSortable: true),
        ProcessLabRowsColumn(id: "name", title: "Name", hint: "Your own name for this address.", least: 110, usual: 190),
        ProcessLabRowsColumn(id: "uses", title: "Uses", hint: "How many places in this file use it.", least: 76, usual: 90, isSortable: true),
        ProcessLabRowsColumn(id: "value", title: "Value Now", hint: "What stands there in the program, as the type chosen above.", least: 120, usual: 190),
    ]
    var rowCount: Int { found?.count ?? 0 }
    var rowsTurn: Int { found?.turn ?? 0 }
    var rowSort: (column: String, isUp: Bool)? { found.map { ($0.sort.column.rawValue, $0.sort.isUp) } }

    private func place(_ address: UInt64) -> String {
        guard let found else { return "" }
        return ProcessLabFixedRows.place(libraryName, address &- found.shift &- found.library.base)
    }

    func rowText(_ row: Int, _ column: String) -> ProcessLabHitCell.Text {
        guard let one = target(row) else { return .init(text: KeptTableWords.unknown, isDim: true) }
        switch ProcessLabFixedRows.Column(rawValue: column) {
        case .address, nil: return .init(text: place(one.address), hint: ProcessLabFiles.hex(one.address))
        case .name: return own?.shown(at: one.address).map { .init(text: $0) } ?? .init(text: "\u{2013}", isDim: true)
        case .uses: return .init(text: uses.number(one.count))
        case .value:
            let value = value(row)
            return .init(text: value.text, isDim: value.isDim)
        }
    }
    func rowSpoken(_ row: Int) -> String {
        guard let one = target(row) else { return "" }
        let value = value(row), name = own?.shown(at: one.address).map { ", \($0)" } ?? ""
        let words = switch values[row] {
        case .bytes: "value \(value.text)"
        case .missing: "value cannot be read"
        case nil: "value not read"
        }
        return "\(place(one.address))\(name), \(one.count == 1 ? "1 use" : "\(uses.number(one.count)) uses"), \(words)"
    }
    func clickRowColumn(_ column: String) {
        guard let column = ProcessLabFixedRows.Column(rawValue: column), column == .address || column == .uses else { return }
        sort = .init(column: column, isUp: sort.column == column ? !sort.isUp : column != .uses)
        ask()
    }

    // MARK: what one can do

    /// "Used By", over the window of the table.
    func openRow(_ row: Int) -> Bool {
        guard let pane, let window = pane.window, let address = target(row)?.address, uses.mayAsk(address), let sheet = uses.sheet(for: address, .users) else { return false }
        pane.present(sheet, window)
        return true
    }
    func copyRows(_ rows: IndexSet) {
        copy(rows) { [own] in "\($0)\t\(own?.shown(at: $1.address) ?? "")\t\($1.count)" }
    }
    private func copy(_ rows: IndexSet, _ line: (_ place: String, _ one: (address: UInt64, count: Int)) -> String) {
        PlainListController.put(rows.prefix(ProcessLabFiles.mostCopied).compactMap { target($0).map { line(place($0.address), $0) } }, isSecret: true)
        note = rows.count > ProcessLabFiles.mostCopied ? "Copied \(uses.number(ProcessLabFiles.mostCopied)) of \(uses.number(rows.count))." : nil
    }
    private func keep(_ rows: IndexSet) {
        guard !uses.isOver, let onKeep else { return }
        // No list takes more.
        let places = rows.prefix(ProcessLabFixedRows.most).compactMap { target($0).map { texts.place(of: $0.address) ?? .address($0.address) } }
        note = onKeep(places, type, rows.count)
    }
    func rowMenu(_ rows: IndexSet, present: @escaping (NSWindow) -> Void) -> [NSMenuItem] {
        let at = rows.count == 1 ? rows.first.flatMap { target($0) }?.address : nil
        func item(_ title: String, _ hint: String, _ isOn: Bool = true, _ run: @escaping () -> Void) -> NSMenuItem {
            let item = ProcessMenuItem(title: title, run: run)
            (item.isEnabled, item.toolTip) = (isOn && !rows.isEmpty, hint)
            return item
        }
        return [
            processLabUsesItem(at, .users, uses, present: present), processLabShowBytesItem(at, uses),
            item("Add to List", "Puts it into the list of Process Lab as the file and its offset, so that it holds after a new start", !uses.isOver && onKeep != nil) { [weak self] in self?.keep(rows) },
            .separator(),
            item("Copy", "Copies the address in the file, your name and the number of uses") { [weak self] in self?.copyRows(rows) },
            item("Copy Address", "Copies where it lies in the program now") { [weak self] in self?.copy(rows) { ProcessLabFiles.hex($1.address) } },
        ]
    }
}

extension ProcessLabModel {
    /// #3623: into the kept list, as many as it still takes; what became of it, in words.
    func keepFixed(_ places: [KeptPlace], as type: ValueType, of all: Int) -> String {
        func number(_ number: Int) -> String { number.formatted(.number.locale(session.locale)) }
        let room = kept.list.limits.rows - kept.list.count
        guard room > 0 else { return "The list is full: \(number(kept.list.limits.rows)) rows is the most." }
        let some = places.prefix(room), made = kept.add(some.map { KeptContent(data: KeptData(place: $0, kind: .number(type))) })
        guard let first = made.first else { return kept.problem ?? "The list did not take it." }
        _ = kept.showRow?(first)
        // Two files of one name and path, for one.
        let loose = some.reduce(0) { if case .library = $1.base { $0 } else { $0 + 1 } }
        return (made.count < all ? "Added \(number(made.count)) of \(number(all)) addresses to the list." : made.count == 1 ? "Added 1 address to the list." : "Added \(number(made.count)) addresses to the list.")
            + (loose > 0 ? " \(number(loose)) without the file, which cannot be told from others: good only until the program ends." : "")
    }
}

struct ProcessLabFixedView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var fixed: ProcessLabFixedList
    @ObservedObject var texts: ProcessLabTextList

    var body: some View {
        VStack(spacing: 0) {
            if let module = texts.module, let fault = module.fault { words(ImageWords.fault(fault)) }
            else if texts.module == nil { words("Select a file to see which addresses its code uses.") }
            else if fixed.found == nil, fixed.isAsking { words("Reading\u{2026}") }
            else if fixed.found == nil, let module = texts.module {
                ProcessLabUsesOffer(state: texts.state, size: texts.uses.size(module), isOver: texts.isOver, begin: { [weak texts] in texts?.begin() }, stop: { [weak texts] in texts?.stop() })
                    .background(Neon.card)
            } else {
                ProcessLabRowsView(source: fixed, turn: fixed.rowsTurn, generation: liveTheme.generation, made: { [weak fixed] in fixed?.pane = $0 })
                    .overlay { if let instead = fixed.instead { words(instead).allowsHitTesting(false) } }
                if let under = fixed.under { ProcessLabUnder(text: under) }
            }
        }
    }
    private func words(_ text: String) -> some View {
        Text(verbatim: text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Above the addresses: the file, their filter, and the type of the values.
struct ProcessLabFixedHead<Title: View>: View {
    @ObservedObject var fixed: ProcessLabFixedList
    @ObservedObject var texts: ProcessLabTextList
    @ViewBuilder let title: (_ name: String, _ words: String) -> Title

    var body: some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            title(texts.module.map { "Fixed addresses in \(ProcessLabFiles.cut(ProgramNamesWords.name($0)))" } ?? "Fixed addresses", fixed.note ?? "")
            HStack(spacing: sz(10)) {
                ProcessLabField(prompt: "Filter addresses", voice: ProcessLabFilesView.fixedVoice, text: fixed.typed, set: { [weak fixed] in fixed?.typed = $0 },
                                enter: { [weak fixed] in fixed?.pane.map { _ = $0.window?.makeFirstResponder($0.table) } }, escape: { [weak fixed] in fixed?.typed = "" },
                                made: { [weak fixed] field in fixed?.field = .init(field) })
                    .help("Shows the addresses with this in them or in your name for them. 0x4000-0x5000 shows those from one offset in the file to another (\u{2318}F while the addresses have the keys). Escape empties it.")
                StableMenu("processlab.fixed.least", entries: fixed.least, run: { [weak fixed] (count: Int) in fixed?.least = count }) { now, run in
                    ForEach(ProcessLabFixedList.leasts, id: \.self) { count in
                        Button { run(count) } label: { if count == now { Label(ProcessLabFixedList.least(count), systemImage: "checkmark") } else { Text(ProcessLabFixedList.least(count)) } }
                    }
                } label: { now in Text(ProcessLabFixedList.least(now)).font(Neon.font(11)) }
                    .menuStyle(.borderlessButton).fixedSize().help("How often an address has to be used to be listed")
                    .accessibilityLabel("Smallest number of uses").accessibilityValue(ProcessLabFixedList.least(fixed.least))
                HStack(spacing: sz(4)) {
                    Text("Value as").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                    Picker("", selection: Binding(get: { fixed.type }, set: { [weak fixed] in fixed?.type = $0 })) { ForEach(ProcessLabAdd.kinds, id: \.self) { Text(ScanWords.name($0)).tag($0) } }
                        .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel("Type of the value")
                }
                .help("The type of the values, also of the rows that are put into the list")
                Text(verbatim: fixed.countWords).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }
}
