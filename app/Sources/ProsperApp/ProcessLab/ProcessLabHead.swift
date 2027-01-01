import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3505: what the head of a file says, as rows: its segments with their sections, its libraries, and where they are looked for.
/// It is made of what was read with the list of the files: nothing is read for it, and nothing is opened by a name in it. All
/// names are a stranger's and are cleaned here.
struct ProcessLabHeadRows: Sendable, PointerMapPrivate {
    enum Column: String { case name, address, size, file, access, holds }
    /// Where a row lies in the program, and where its code begins; nil: it has none.
    struct Spot: Equatable, Sendable, PointerMapPrivate { let start: UInt64, code: UInt64? }
    static let libraries = "libraries", paths = "paths"

    private(set) var rows: [PlainListRow] = [], spots: [String: Spot] = [:]
    private let head: ImageHead, locale: Locale

    /// nil: no longer wanted. `typed`: in the names; a segment stays with each of its sections that fits. `opens`: the bytes can be shown.
    init?(_ head: ImageHead, typed: String, opens: Bool, locale: Locale, isWanted: () -> Bool) {
        (self.head, self.locale) = (head, locale)
        let wanted = typed.split(whereSeparator: \.isWhitespace).map { RowMatcher.Form.folded.of(String($0)) }
        func fits(_ name: String) -> Bool {
            guard !wanted.isEmpty else { return true }
            let text = RowMatcher.Form.folded.of(name)
            return wanted.allSatisfy { text.range(of: $0, options: .literal) != nil }
        }
        for (place, segment) in head.segments.enumerated() {
            guard isWanted() else { return nil }
            let id = "s\(place)", name = Self.shown(segment.name), isWhole = fits(name)
            var inside: [PlainListRow] = []
            for (number, section) in segment.sections.enumerated() {
                if number % 512 == 511, !isWanted() { return nil }
                let name = Self.shown(section.name)
                guard isWhole || fits(name) else { continue }
                var row = part("\(id).\(number)", name, section.address, section.size, segment, section, opens)
                row.parent = id
                inside.append(row)
            }
            guard isWhole || !inside.isEmpty else { continue }
            rows.append(part(id, name, segment.address, segment.size, segment, nil, opens))
            rows += inside
        }
        func group(_ id: String, _ title: String, _ all: [(name: String, words: String)], _ one: String) {
            let some = all.enumerated().filter { fits($0.element.name) }
            guard !some.isEmpty else { return }
            let count = some.count < all.count ? "\(number(some.count)) of \(number(all.count))" : number(all.count)
            var caption = PlainListCell("\(title) (\(count))", .nan)
            caption.isBold = true
            var row = PlainListRow(id: id, cells: [caption], spoken: "\(title), group, \(count)")
            row.isCaption = true
            rows.append(row)
            for (place, (name, words)) in some {
                let none = PlainListCell("", .nan)
                var row = PlainListRow(id: "\(id)\(place)", cells: [Self.cell(name), none, none, none, none, PlainListCell(words, hint: words)],
                                       spoken: "\(ProcessLabFiles.cut(name)), \(one)" + (words.isEmpty ? "" : ", \(words)"))
                row.parent = id
                rows.append(row)
            }
        }
        group(Self.libraries, "Libraries", head.libraries.map { (Self.shown($0.name), Self.words($0)) }, "library")
        group(Self.paths, "Search Paths", head.searchPaths.map { (Self.shown($0), "") }, "search path")
        guard isWanted() else { return nil }
    }

    private mutating func part(_ id: String, _ name: String, _ start: UInt64, _ size: UInt64, _ segment: ImageSegment, _ section: ImageSection?, _ opens: Bool) -> PlainListRow {
        let code = section == nil ? segment.sections.first { $0.isCode && $0.size > 0 }?.address : section?.isCode == true ? start : nil
        let isThere = !segment.isBarred && size > 0
        if isThere { spots[id] = Spot(start: start, code: code) }
        let now = segment.access, most = segment.mostAccess
        let access = ProcessMemoryLine.short(now.rawValue) + (most.subtracting(now).isEmpty ? "" : ", up to \(ProcessMemoryLine.short(most.rawValue))")
        let holds = section.map { ImageWords.holds($0) ?? "" } ?? (segment.isEncryptedInFile ? "Encrypted in the file" : "")
        let bytes = Int64(clamping: size).formatted(.byteCount(style: .memory).locale(locale))
        let linked = segment.isBarred ? start : start &- head.slide
        var row = PlainListRow(id: id, cells: [
            Self.cell(name),
            PlainListCell(ProcessLabFiles.hex(start), Double(start), hint: "The file wants it at \(ProcessLabFiles.hex(linked))."),
            PlainListCell(bytes, Double(size), hint: "\(size.formatted(.number.locale(locale))) bytes"),
            inFile(start, size, segment, section),
            PlainListCell(access, hint: "Now: \(ProcessMemoryLine.words(now.rawValue)). At most: \(ProcessMemoryLine.words(most.rawValue))."),
            PlainListCell(holds, hint: holds.isEmpty ? nil : section == nil ? ImageWords.encrypted : holds),
        ], spoken: [ProcessLabFiles.cut(name), section == nil ? "segment" : "section", "at \(ProcessLabFiles.hex(start))", bytes, ProcessMemoryLine.words(now.rawValue), holds]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        row.canOpen = opens && isThere
        return row
    }

    /// Both lie inside the segment, whose ends were checked.
    private func inFile(_ start: UInt64, _ size: UInt64, _ segment: ImageSegment, _ section: ImageSection?) -> PlainListCell {
        let from = start - segment.address
        guard section?.isZeroes != true, from < segment.fileSize, size > 0 else { return PlainListCell(unknown: "It has no bytes in the file.") }
        let offset = segment.fileOffset + from, count = min(size, segment.fileSize - from)
        return PlainListCell("\(ProcessLabFiles.hex(offset)), \(Int64(clamping: count).formatted(.byteCount(style: .memory).locale(locale)))", Double(offset),
                             hint: "\(count.formatted(.number.locale(locale))) bytes from \(ProcessLabFiles.hex(offset)) on" + (head.isInSharedCache ? ", in one of the files of the system\u{2019}s shared cache" : ""))
    }

    private func number(_ number: Int) -> String { number.formatted(.number.locale(locale)) }
    private static func words(_ library: ImageLibrary) -> String {
        (["Version \(library.wanted)", "lowest \(library.lowest)"] + ImageWords.way(library.way)).joined(separator: ", ")
    }
    static func shown(_ name: String) -> String { name.isEmpty ? "Without a name" : ImageReadable.shown(name) }
    private static func cell(_ whole: String) -> PlainListCell {
        let text = ProcessLabFiles.cut(whole)
        var cell = PlainListCell(text, hint: text)
        if text != whole { cell.whole = whole }
        return cell
    }

    // MARK: the lines above the rows

    /// What it is, and for what; which build, and how far it was moved; what its flags mean. Empty ones are left out.
    static func facts(_ head: ImageHead) -> [String] {
        let what = (["\(ImageWords.kind(head.kind)) for \(ProcessLabFiles.words(head.processor))"] + head.platforms.map(ImageWords.platform)).joined(separator: ", ")
        let back = 0 &- head.slide
        let moved = head.slide == 0 ? "Not moved." : head.slide < back ? "Moved up by \(ProcessLabFiles.hex(head.slide))." : "Moved down by \(ProcessLabFiles.hex(back))."
        return [what + ".", "\(head.buildID.map { "Build ID \($0.uuidString)." } ?? "Without a build ID.") \(moved)", ImageWords.flags(head).joined(separator: " ")].filter { !$0.isEmpty }
    }
    static func ownName(_ head: ImageHead) -> String? { head.ownName.map { "Calls itself \(ProcessLabFiles.cut(shown($0.name))), version \($0.wanted)." } }
    static func damage(_ head: ImageHead) -> String? {
        head.damage.isEmpty ? nil : "Part of the head could not be read: " + head.damage.map(ImageWords.damage).joined(separator: " ")
    }
}

/// The page "Head" of the window of the loaded files. Its rows are made beside the main thread, while it is the page that is shown.
@MainActor
final class ProcessLabHeadList: ObservableObject {
    let list: PlainList
    /// In the names of the parts and libraries.
    @Published var typed = "" { didSet { if typed != oldValue { filter(was: oldValue) } } }
    @Published private(set) var module: ProgramModule?
    @Published private(set) var found: ProcessLabHeadRows?
    @Published private(set) var isAsking = false
    /// Whose page it is: what can be shown, and whether the program is open.
    weak var files: ProcessLabFiles? { didSet { ask() } }
    var field: ProcessLabModel.Field?

    private struct Question: Equatable { let text: String, opens: Bool }
    private let locale: Locale, run: ProcessLabFiles.Run
    private var asked: Question?, asking: ProcessLabFiles.Wanted?, turn = 0, isSeen = false
    /// The branches that were closed before a filter opened all.
    private var shut: Set<String> = []

    private typealias Column = ProcessLabHeadRows.Column
    private static let columns = [
        PlainListColumn(id: Column.name.rawValue, title: "Name", hint: "A segment with its sections, or a library as the file writes it.", width: 190, isWide: true, isCutInMiddle: true),
        PlainListColumn(id: Column.address.rawValue, title: "Address", hint: "Where it lies in the program.", width: 112),
        PlainListColumn(id: Column.size.rawValue, title: "Size", hint: "How much room it takes in the program.", width: 78, isRight: true),
        PlainListColumn(id: Column.file.rawValue, title: "In the File", hint: "Where its bytes begin in the file, and how many they are.", width: 160),
        PlainListColumn(id: Column.access.rawValue, title: "Access", hint: "What the program may do with it: read (r), write (w), run code from it (x), and the most it can be when that is more.", width: 104),
        PlainListColumn(id: Column.holds.rawValue, title: "What It Holds", hint: "What the file says is in it. Of a library, the version it was made with and the lowest it takes.", width: 320),
    ]

    init(locale: Locale, run: @escaping ProcessLabFiles.Run) {
        (self.locale, self.run) = (locale, run)
        list = PlainList(name: "head", columns: Self.columns)
        list.isPrivate = true
        list.treeColumn = Column.name.rawValue
        list.focusField = { [weak self] in self?.field?.view.map { _ = $0.window?.makeFirstResponder($0) } }
        list.opening = (title: "Show Bytes", hint: "Shows its first bytes in the program", run: { [weak self] in
            if let self, isLive, let start = found?.spots[$0.id]?.start { files?.onShowBytes?(start) }
        })
        list.openingHint = { [weak self] in
            guard let self, $0.count == 1 else { return "Select one segment or section" }
            return !isLive ? "The program is no longer open" : found?.spots[$0[0].id] == nil ? "Nothing of the program lies here" : nil
        }
        list.copying = [(one: "Copy Address", many: "Copy Addresses", text: { [weak self] in (self?.found?.spots[$0.id]?.start).map(ProcessLabFiles.hex) })]
        list.entries = { [weak self] in self?.entries($0) ?? [] }
    }

    private var isLive: Bool { files?.stand == .open }

    private func entries(_ rows: [PlainListRow]) -> [PlainList.Main.Entry?] {
        let code = rows.count == 1 ? found?.spots[rows[0].id]?.code : nil, isOn = code != nil && isLive && files?.onShowCode != nil
        let hint = rows.count != 1 ? "Select one segment or section" : code == nil ? "This part holds no code" : isOn ? "Shows the code from its first address on" : "The program is no longer open"
        return [.init(title: ProcessLabCodeWindow.showTitle, hint: hint, isEnabled: isOn) { [weak self] in
            if let self, isLive, let code { files?.onShowCode?(code) }
        }]
    }

    // MARK: the file

    /// Another file ends what was made for the one before.
    func follow(_ new: ProgramModule?) {
        guard new != module else { return }
        drop()
        let isOther = new?.id != module?.id
        module = new
        if isOther {
            shut = []
            list.set(closed: [])
            if !typed.isEmpty { typed = "" }
        }
        ask()
    }
    /// It is the page that is shown.
    func see(_ isSeen: Bool) {
        self.isSeen = isSeen
        ask()
    }

    private func drop() {
        asking?.end()
        turn += 1
        (asked, asking) = (nil, nil)
        if isAsking { isAsking = false }
        guard found != nil else { return }
        found = nil
        list.empty()
    }

    /// A filter opens all branches, so that what fits can be seen; they are closed again with it.
    private func filter(was: String) {
        let wasEmpty = was.allSatisfy(\.isWhitespace), isEmpty = typed.allSatisfy(\.isWhitespace)
        if wasEmpty, !isEmpty {
            shut = list.closed
            list.set(closed: [])
        } else if !wasEmpty, isEmpty {
            list.set(closed: shut)
        }
        ask()
    }

    /// Only the answer to the newest question counts. Called again when the program ends or a window can be opened.
    func ask() {
        guard isSeen, let head = module?.head else { return }
        let question = Question(text: typed.trimmingCharacters(in: .whitespacesAndNewlines), opens: isLive && files?.onShowBytes != nil)
        guard question != asked else { return }
        asking?.end()
        turn += 1
        let mine = turn, wanted = ProcessLabFiles.Wanted(), past = list.past(), locale = locale
        (asked, asking) = (question, wanted)
        if !isAsking { isAsking = true }
        run { [weak self] in
            guard let new = ProcessLabHeadRows(head, typed: question.text, opens: question.opens, locale: locale, isWanted: { wanted.isOn }) else { return }
            let made = past.made(new.rows, at: 0, longest: .infinity, off: [])
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.turn == mine else { return }
                    (self.found, self.isAsking, self.asking) = (new, false, nil)
                    self.list.take(made)
                }
            }
        }
    }

    var countWords: String {
        guard let head = module?.head, found != nil else { return "" }
        func count(_ number: Int, _ one: String, _ many: String) -> String { number == 1 ? "1 \(one)" : "\(number.formatted(.number.locale(locale))) \(many)" }
        return "\(count(head.segments.count, "segment", "segments")), \(count(head.libraries.count, "library", "libraries"))"
    }
    var instead: String? {
        guard let found else { return "Reading\u{2026}" }
        guard found.rows.isEmpty else { return nil }
        return typed.allSatisfy(\.isWhitespace) ? "This file names no parts." : "No part fits this filter."
    }
}

struct ProcessLabHeadView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var head: ProcessLabHeadList

    var body: some View {
        VStack(spacing: 0) {
            if let fault = head.module?.fault { words(ImageWords.fault(fault)) }
            else if let read = head.module?.head {
                facts(read)
                if let damage = ProcessLabHeadRows.damage(read) { ProcessLabUnder(text: damage) }
                Rectangle().fill(Neon.stroke).frame(height: 1)
                PlainListView(list: head.list, instead: head.instead, status: "", isBare: true)
            } else { words("Select a file to see its head.") }
        }
    }
    private func words(_ text: String) -> some View {
        Text(verbatim: text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    /// The name a library gives itself stands beside its build: a line of its own would take a row from the list.
    private func facts(_ read: ImageHead) -> some View {
        VStack(alignment: .leading, spacing: sz(2)) {
            ForEach(Array(ProcessLabHeadRows.facts(read).enumerated()), id: \.offset) { place, text in
                HStack(spacing: sz(6)) {
                    line(text, .tail).layoutPriority(1)
                    if place == 1, let name = ProcessLabHeadRows.ownName(read) { line(name, .middle) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, sz(10)).padding(.vertical, sz(4)).background(Neon.card)
    }
    private func line(_ text: String, _ cut: Text.TruncationMode) -> some View {
        Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(cut).help(Text(verbatim: text))
    }
}

/// Above the page: the file, and the filter.
struct ProcessLabHeadTop<Title: View>: View {
    @ObservedObject var head: ProcessLabHeadList
    @ViewBuilder let title: (_ name: String, _ words: String) -> Title

    var body: some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            title(head.module.map { "Head of \(ProcessLabFiles.cut(ProgramNamesWords.name($0)))" } ?? "Head", "")
            HStack(spacing: sz(10)) {
                ProcessLabField(prompt: "Filter parts and libraries", voice: ProcessLabFilesView.headVoice, text: head.typed, set: { [weak head] in head?.typed = $0 },
                                enter: { [weak head] in head?.list.focusTable?() }, escape: { [weak head] in head?.typed = "" },
                                made: { [weak head] field in head?.field = .init(field) })
                    .help("Shows the parts and libraries with all these words in their name (\u{2318}F while they have the keys). Escape empties it.")
                Text(verbatim: head.countWords).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }
}
