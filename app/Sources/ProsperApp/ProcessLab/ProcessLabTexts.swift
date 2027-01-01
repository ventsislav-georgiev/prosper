import AppKit
import Combine
import ProcessMemoryCore
import SwiftUI

/// #3485: the texts of a library that fit the filter, in their order. It never changes and any thread may ask.
struct ProcessLabTextRows: Sendable, PointerMapPrivate {
    enum Column: String, Sendable { case address, text, uses, first }
    struct Sort: Equatable, Sendable { var column = Column.address, isUp = true }
    /// With more rows than this they stand by address.
    static let mostSorted = 100_000

    let turn: Int, library: ProcessLabLibrary, shift: UInt64, sort: Sort
    /// Asked for another order, and there are too many for it.
    let isTooMany: Bool
    /// nil: all of them, by address.
    private let order: [UInt32]?
    var count: Int { order?.count ?? library.letters.count }

    /// nil: no longer wanted.
    init?(_ turn: Int, _ library: ProcessLabLibrary, _ shift: UInt64, typed: String, sort: Sort, most: Int = mostSorted, isWanted: () -> Bool) {
        let letters = library.letters
        var some: [UInt32]?
        if !typed.isEmpty {
            var fits: [UInt32] = []
            for number in 0..<letters.count {
                if number % 512 == 0, !isWanted() { return nil }
                if letters[number].range(of: typed, options: .caseInsensitive) != nil { fits.append(UInt32(number)) }
            }
            some = fits
        }
        let count = some?.count ?? letters.count
        isTooMany = sort.column != .address && count > most
        let sort = isTooMany ? Sort() : sort
        if sort != Sort() {
            var all = some ?? (0..<letters.count).map { UInt32($0) }
            switch sort.column {
            case .text:
                let keys = all.map { (letters[Int($0)].lowercased(), $0) }
                guard isWanted() else { return nil }
                all = keys.sorted { $0 < $1 }.map(\.1)
            case .uses: all.sort { (letters.counts[Int($0)], $0) < (letters.counts[Int($1)], $1) }
            case .address, .first: break
            }
            if !sort.isUp { all.reverse() }
            some = all
        }
        guard isWanted() else { return nil }
        (self.turn, self.library, self.shift, self.sort, order) = (turn, library, shift, sort, some)
    }

    /// The number of the text in the library.
    func number(_ row: Int) -> Int? {
        guard row >= 0, row < count else { return nil }
        return order.map { Int($0[row]) } ?? row
    }
    /// In the program.
    func range(_ row: Int) -> Range<UInt64>? {
        guard let text = number(row).flatMap({ library.uses.texts(from: $0, limit: 1).rows.first }) else { return nil }
        let start = text.address &+ shift, (end, isOver) = start.addingReportingOverflow(UInt64(text.length))
        return isOver ? nil : start..<end
    }
}

/// The page "Texts" of the window of the loaded files.
@MainActor
final class ProcessLabTextList: ObservableObject, ProcessLabRowsSource {
    @Published var typed = "" { didSet { if typed != oldValue { ask() } } }
    @Published private(set) var found: ProcessLabTextRows?
    @Published private(set) var isAsking = false
    @Published private(set) var state = ProcessLabUses.State.never
    /// The program is no longer open: nothing more can be read.
    @Published private(set) var isOver = false
    private(set) var module: ProgramModule?
    private(set) var sort = ProcessLabTextRows.Sort()
    /// The one of the window of Process Lab, else its own.
    var uses: ProcessLabUses { didSet { if uses !== oldValue { move(from: oldValue) } } }
    var field: ProcessLabModel.Field?
    weak var pane: ProcessLabRowsPane?

    /// #3623: another library, or other news of it.
    var onRenew: () -> Void = {}

    private struct Question: Equatable { let key: ProcessLabLibrary.Key, shift: UInt64, text: String, sort: ProcessLabTextRows.Sort }
    private var asked: Question?, asking: ProcessLabFiles.Wanted?, turn = 0
    private var names: ProgramNames?, isSeen = false, watch: AnyCancellable?

    init(_ uses: ProcessLabUses) {
        self.uses = uses
        listen()
    }

    private func listen() { watch = uses.changed.sink { [weak self] in self?.renew() } }
    private func move(from old: ProcessLabUses) {
        old.leave(self)
        listen()
        if module != nil { uses.sit(self, isSeen: isSeen) }
        renew()
    }

    // MARK: the library

    /// Another library ends what was read for the one before.
    func follow(_ new: ProgramModule?, _ names: ProgramNames?) {
        self.names = names
        guard new?.id != module?.id else { return }
        uses.leave(self)
        module = new
        drop()
        if !typed.isEmpty { typed = "" }
        if new != nil { uses.sit(self, isSeen: isSeen) }
        renew()
    }
    func see(_ isSeen: Bool) {
        self.isSeen = isSeen
        if module != nil { uses.sit(self, isSeen: isSeen) }
    }
    func close() {
        follow(nil, nil)
        watch = nil
    }

    func begin() { if let module, let names { uses.read(module, names) } }
    func stop() { uses.stop() }

    private func drop() {
        asking?.end()
        turn += 1
        (asked, asking) = (nil, nil)
        if found != nil { found = nil }
        if isAsking { isAsking = false }
    }

    /// #3623: as it is kept, so that it holds after a new start. nil: the files are not known.
    func place(of address: UInt64) -> KeptPlace? { names?.modules?.place(of: address) }

    private func renew() {
        let new = module.map { uses.state(of: $0) } ?? .never
        if new != state { state = new }
        if uses.isOver != isOver { isOver = uses.isOver }
        onRenew()
        ask()
    }

    // MARK: the rows

    /// Beside the main thread; only the answer to the newest question counts.
    private func ask() {
        guard let module, let library = uses.library(module) else { return drop() }
        let question = Question(key: library.key, shift: library.shift(to: module), text: typed.trimmingCharacters(in: .whitespacesAndNewlines), sort: sort)
        guard question != asked else { return }
        asking?.end()
        turn += 1
        let mine = turn, wanted = ProcessLabFiles.Wanted()
        (asked, asking) = (question, wanted)
        if !isAsking { isAsking = true }
        uses.run { [weak self] in
            guard let new = ProcessLabTextRows(mine, library, question.shift, typed: question.text, sort: question.sort, isWanted: { wanted.isOn }) else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }
                    (self.found, self.isAsking, self.asking) = (new, false, nil)
                }
            }
        }
    }

    static func places(_ count: Int, _ uses: ProcessLabUses) -> String { count == 1 ? "1 place" : "\(uses.number(count)) places" }
    var countWords: String {
        guard let found else { return "" }
        return (found.count == 1 ? "1 text" : "\(uses.number(found.count)) texts") + (isAsking ? "\u{2026}" : "")
    }
    var statusWords: String? { if case .reading(let progress) = state { progress.words } else { nil } }
    /// One line under the table.
    var under: String? {
        guard let found else { return nil }
        let order = found.isTooMany ? "Sorted by address: only up to \(uses.number(ProcessLabTextRows.mostSorted)) texts can be sorted in another way." : nil
        let all = [order, found.library.gapWords].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }
    var instead: String? {
        guard let found, found.count == 0 else { return nil }
        return found.library.letters.count > 0 ? "No text fits this filter." : "No texts were found in this file."
    }

    private var placeNames: ProcessLabPlaceNames? { found.flatMap { found in names.map { ProcessLabPlaceNames(view: $0.view, library: found.library, shift: found.shift) } } }

    // MARK: ProcessLabRowsSource

    let rowsVoice = "Texts"
    let rowColumns = [
        ProcessLabRowsColumn(id: "address", title: "Address", hint: "The nearest name before it, or the file, and how far behind that it begins.", least: 120, usual: 190, isSortable: true),
        ProcessLabRowsColumn(id: "text", title: "Text", hint: "Signs that cannot be seen are written out.", least: 160, usual: 330, isWide: true, isSortable: true),
        ProcessLabRowsColumn(id: "uses", title: "Used By", hint: "How many places in this file use it.", least: 76, usual: 80, isSortable: true),
        ProcessLabRowsColumn(id: "first", title: "First Function", hint: "The first function that uses it.", least: 120, usual: 190),
    ]
    var rowCount: Int { found?.count ?? 0 }
    var rowsTurn: Int { found?.turn ?? 0 }
    var rowSort: (column: String, isUp: Bool)? { found.map { ($0.sort.column.rawValue, $0.sort.isUp) } }

    private func letters(_ row: Int) -> String { found.flatMap { found in found.number(row).map { found.library.letters[$0] } } ?? "" }
    private func uses(_ row: Int) -> Int { found.flatMap { found in found.number(row).map { Int(found.library.letters.counts[$0]) } } ?? 0 }

    func rowText(_ row: Int, _ column: String) -> ProcessLabHitCell.Text {
        guard let found, let number = found.number(row), let range = found.range(row) else { return .init(text: KeptTableWords.unknown, isDim: true) }
        switch ProcessLabTextRows.Column(rawValue: column) {
        case .address: return .init(text: placeNames?.name(of: range.lowerBound) ?? ProcessLabFiles.hex(range.lowerBound), hint: ProcessLabFiles.hex(range.lowerBound))
        case .text:
            let text = letters(row)
            return text.isEmpty ? .init(text: "Cannot be read", isDim: true) : .init(text: ProcessLabFiles.cut(text))
        case .uses: return .init(text: uses.number(uses(row)))
        case .first, nil:
            let own = found.library.uses.texts(from: number, limit: 1).rows.first?.range
            guard let start = own.flatMap({ ProcessLabUsers($0, in: found.library.uses).firstFunction })?.lowerBound, let names = placeNames else { return .init(text: "\u{2013}", isDim: true) }
            return .init(text: names.name(of: start &+ found.shift))
        }
    }
    func rowSpoken(_ row: Int) -> String {
        let text = letters(row)
        return "\(text.isEmpty ? "A text that cannot be read" : ProcessLabFiles.cut(text)), used by \(Self.places(uses(row), uses))"
    }
    func clickRowColumn(_ column: String) {
        guard let column = ProcessLabTextRows.Column(rawValue: column) else { return }
        sort = .init(column: column, isUp: sort.column == column ? !sort.isUp : column != .uses)
        ask()
    }
    func openRow(_ row: Int) -> Bool {
        guard let onGo = uses.onGo, !uses.isOver, let range = found?.range(row) else { return false }
        onGo(range.lowerBound)
        return true
    }
    func copyRows(_ rows: IndexSet) { copy(rows) { "\($1)\t\($0)" } }
    private func copy(_ rows: IndexSet, _ line: (_ text: String, _ address: String) -> String) {
        PlainListController.put(rows.prefix(ProcessLabFiles.mostCopied).compactMap { row in
            found?.range(row).map { line(letters(row), ProcessLabFiles.hex($0.lowerBound)) }
        }, isSecret: true)
    }
    func rowMenu(_ rows: IndexSet, present: @escaping (NSWindow) -> Void) -> [NSMenuItem] {
        let at = rows.count == 1 ? rows.first.flatMap { found?.range($0) }?.lowerBound : nil
        let copies = [("Copy", { "\($1)\t\($0)" }), ("Copy Text", { text, _ in text }), ("Copy Address", { $1 })] as [(String, (String, String) -> String)]
        return copies.map { title, line in
            let item = ProcessMenuItem(title: title) { [weak self] in self?.copy(rows, line) }
            item.isEnabled = !rows.isEmpty
            return item
        } + [processLabUsesItem(at, .users, uses, names: names, present: present), processLabShowBytesItem(at, uses)]
    }
}

struct ProcessLabTextsView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var texts: ProcessLabTextList

    var body: some View {
        VStack(spacing: 0) {
            if let module = texts.module, let fault = module.fault { words(ImageWords.fault(fault)) }
            else if texts.module == nil { words("Select a file to see its texts.") }
            else if texts.found == nil, texts.isAsking { words("Reading\u{2026}") }
            else if texts.found == nil, let module = texts.module {
                ProcessLabUsesOffer(state: texts.state, size: texts.uses.size(module), isOver: texts.isOver, begin: { [weak texts] in texts?.begin() }, stop: { [weak texts] in texts?.stop() })
                    .background(Neon.card)
            } else {
                ProcessLabRowsView(source: texts, turn: texts.rowsTurn, generation: liveTheme.generation, made: { [weak texts] in texts?.pane = $0 })
                    .overlay { if let instead = texts.instead { words(instead).allowsHitTesting(false) } }
                if let under = texts.under { ProcessLabUnder(text: under) }
            }
        }
    }
    private func words(_ text: String) -> some View {
        Text(verbatim: text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One line under a table; the whole of it in its hint.
struct ProcessLabUnder: View {
    let text: String
    var body: some View {
        Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.tail).help(Text(verbatim: text))
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, sz(10)).padding(.vertical, sz(4)).background(Neon.card)
    }
}

/// Above the texts: the file, and their filter.
struct ProcessLabTextsHead<Title: View>: View {
    @ObservedObject var texts: ProcessLabTextList
    @ViewBuilder let title: (_ name: String, _ words: String) -> Title

    var body: some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            title(texts.module.map { "Texts in \(ProcessLabFiles.cut(ProgramNamesWords.name($0)))" } ?? "Texts", "")
            HStack(spacing: sz(10)) {
                ProcessLabField(prompt: "Filter texts", voice: ProcessLabFilesView.textsVoice, text: texts.typed, set: { [weak texts] in texts?.typed = $0 },
                                enter: { [weak texts] in texts?.pane.map { _ = $0.window?.makeFirstResponder($0.table) } }, escape: { [weak texts] in texts?.typed = "" },
                                made: { [weak texts] field in texts?.field = .init(field) })
                    .help("Shows the texts with this in them (\u{2318}F while the texts have the keys). Escape empties it.")
                Text(verbatim: texts.countWords).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }
}

/// The status line of the window: how far the reading of the chosen file is, else what there was to say.
struct ProcessLabTextsStatus<Line: View>: View {
    @ObservedObject var texts: ProcessLabTextList
    let status: String
    @ViewBuilder let line: (String) -> Line

    var body: some View { line(texts.statusWords ?? status) }
}
