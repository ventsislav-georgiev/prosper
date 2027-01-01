import Foundation
import StatsCore
import SwiftUI
import os

/// #3131: the columns of the Libraries page, in their usual order. The raw value is what is stored.
enum ProcessLibraryColumn: String, CaseIterable, Sendable {
    case name, base, size, description, version, path, type, signedBy, architecture, modified, fileSize

    static let all: [PlainListColumn] = allCases.map(\.column)
    static let usual = PlainListLayout.Sort(column: name.rawValue, ascending: true), then = PlainListLayout.Sort(column: base.rawValue, ascending: true)

    private var column: PlainListColumn {
        switch self {
        case .name: PlainListColumn(id: rawValue, title: "Name", hint: "The name of the file. The program's own is the first, in bold.", width: 170, isWide: true, isCutInMiddle: true)
        case .base: PlainListColumn(id: rawValue, title: "Base address", hint: "Where in the program's memory its first part begins.", width: 104, isRight: true)
        case .size: PlainListColumn(id: rawValue, title: "Size", hint: "How much of the program's memory it takes, all its parts together. Parts that the program has changed are its own memory and not counted.",
                                    width: 78, isRight: true)
        case .description: PlainListColumn(id: rawValue, title: "Description", hint: "The app, framework or bundle that the file is a part of.", width: 170, isWide: true)
        case .version: PlainListColumn(id: rawValue, title: "Version", hint: "Of the framework or bundle; of a single library its own.", width: 90, isUsual: false)
        case .path: PlainListColumn(id: rawValue, title: "File name", hint: "The path of the file.", width: 220, isUsual: false, isCutInMiddle: true)
        case .type: PlainListColumn(id: rawValue, title: "Type", hint: "What it is: a library, programs for the graphics chip, or only data that the program has mapped.", width: 96, isUsual: false)
        case .signedBy: PlainListColumn(id: rawValue, title: "Signed by", hint: "Whose signature is on the file. Checked on the file, not in the memory; the network is not asked.", width: 180, isUsual: false)
        case .architecture: PlainListColumn(id: rawValue, title: "Architecture", hint: "The kind of processor that the loaded part of it is for.", width: 100, isUsual: false)
        case .modified: PlainListColumn(id: rawValue, title: "File modified", hint: "When the file was last written.", width: 150, isUsual: false)
        case .fileSize: PlainListColumn(id: rawValue, title: "File size", hint: "The size of the file on the disk.", width: 84, isRight: true, isUsual: false)
        }
    }
}

/// The raw value is what is stored.
enum ProcessLibraryOption: String, CaseIterable, Sendable {
    case hideApples, hideVerified, highlightUnsigned, highlightOther, highlightMapped, highlightApples

    /// Those that go by the signature.
    static let ofSignatures: [ProcessLibraryOption] = [.hideApples, .hideVerified, .highlightUnsigned, .highlightApples]

    /// #3237: in the line under the list, after the number of the hidden ones.
    static func hiddenWords(_ on: Set<ProcessLibraryOption>) -> String {
        !on.contains(.hideVerified) ? "of Apple's" : on.contains(.hideApples) ? "of Apple's or with a verified signature" : "with a verified signature"
    }

    static let all: [PlainListOption] = [
        PlainListOption(id: hideApples.rawValue, title: "Hide Apple's", hint: "Leaves out what Apple has signed and what is a part of macOS."),
        PlainListOption(id: hideVerified.rawValue, title: "Hide Verified", hint: "Leaves out what has a valid signature from Apple, the Mac App Store or a developer whom Apple knows."),
        PlainListOption(id: highlightUnsigned.rawValue, title: "Highlight Unsigned", hint: "Colours the libraries without a signature, or with one that is not valid.", isUsual: true),
        PlainListOption(id: highlightOther.rawValue, title: "Highlight Other Architecture", hint: "Colours what is for another kind of processor than the program itself."),
        PlainListOption(id: highlightMapped.rawValue, title: "Highlight Mapped Files", hint: "Colours the files that are only data."),
        PlainListOption(id: highlightApples.rawValue, title: "Highlight Apple's", hint: "Colours what Apple has signed and what is a part of macOS."),
    ]
}

/// One file as the page shows it.
struct ProcessLibraryLine {
    enum Kind { case program, library, framework, bundle, linker, mapped, graphics }
    static let notYet = "Not looked at yet"

    /// Most libraries are a few megabytes: one digit more than the page of all programs shows.
    static func bytes(_ count: UInt64) -> String {
        (1 << 20..<1 << 30).contains(count) ? String(format: "%.1f MB", Double(count) / 1_048_576) : StatsFormat.bytes(Double(count))
    }

    let library: ProcessLibrary, facts: ProcessLibraryStore.Facts
    private var file: MemoryRegion.File { library.file }
    private var slice: MachOFile.Slice? { facts.contents?.library?.slice(at: library.offset) ?? facts.contents?.library?.slices.first }
    private var isLookedAt: Bool { facts.place == .there || facts.place == .personal }
    private var isRead: Bool { isLookedAt && facts.contents?.isUnread == false }

    /// nil: not known (yet).
    var kind: Kind? {
        if library.isProgram { return .program }
        guard isRead else { return library.canRun ? .library : nil }
        guard let slice else { return facts.contents?.code?.isForGraphics == true ? .graphics : .mapped }
        switch slice.type {
        case 2: return .program
        case 7: return .linker
        case 8: return .bundle
        default: return file.path.contains(".framework/") ? .framework : .library
        }
    }

    var isLate: Bool { facts.place == nil || isLookedAt && facts.contents == nil }

    var name: String { ProcessText.shown((file.path as NSString).lastPathComponent) }

    /// #3645: why the file cannot be looked into: in few words for its row, and whole. nil: it can, or it was not looked at yet.
    private var refusal: (words: String, why: String)? {
        switch facts.place {
        case .gone: ("Deleted, still in use", "The file is no longer on the disk. The program goes on with what it has loaded.")
        case .replaced: ("Replaced since", "Another file is in its place now. The program goes on with the old one, which cannot be read any more.")
        case .guarded: ("Guarded by macOS", "macOS guards this file's folder.")
        case .remote: ("On a network", "It is on a network, which is not asked.")
        case .noPath: ("No path", "macOS does not tell its path.")
        case .there, .personal: facts.contents?.isUnread == true ? ("macOS refuses access", "macOS refuses to open the file.") : nil
        case nil: nil
        }
    }
    /// Why nothing is known of what stands in the file; nil: it is known.
    private var why: String? { isLate ? Self.notYet : refusal?.why }
    /// What only a program or library has.
    private func only(_ words: String) -> String { "Only programs and libraries for the processor \(words)." }

    /// The bundle's version is that of its programs and of a framework's one library, not of all that lies in it.
    private var hasBundlesVersion: Bool {
        switch kind {
        case .program, .bundle: return true
        case .framework: return file.path.contains("/\(name).framework/")
        default: return false
        }
    }

    var isApples: Bool { facts.signature == .apple || ProcessRowTraits.isOfMacOS(file.path) }
    var isUnsigned: Bool {
        switch facts.signature {
        case .notSigned, .notValid: true
        default: false
        }
    }

    /// #3237: Apple stands behind it. One that anybody could have made, or that is not checked yet, is not.
    var isVerified: Bool {
        switch facts.signature {
        case .apple, .appStore, .developer: true
        case .other, .adHoc, .notSigned, .notValid, .notRead, nil: false
        }
    }
    /// The processor of the part that is loaded. nil: not known, no program, or a file with several parts that is mapped as a whole.
    var processor: UInt32? { isRead ? facts.contents?.library?.slice(at: library.offset)?.cpu : nil }

    /// #3237: the first that is true and on, with what VoiceOver says for it; nil there: it is said already.
    func light(_ on: Set<ProcessLibraryOption>, program: UInt32?) -> (kind: ProcessRowKind, word: String?)? {
        if on.contains(.highlightUnsigned), isUnsigned { return (.unsigned, ProcessRowKind.unsigned.word) }
        if on.contains(.highlightOther), let program, let processor, processor != program { return (.root, "for another processor") }
        if on.contains(.highlightMapped), kind?.isData == true { return (.debugged, nil) }
        if on.contains(.highlightApples), isApples { return (.job, "Apple's") }
        return nil
    }

    func cell(_ column: ProcessLibraryColumn) -> PlainListCell {
        func known(_ make: () -> PlainListCell) -> PlainListCell { why.map { PlainListCell(unknown: $0) } ?? make() }
        switch column {
        case .name:
            guard !name.isEmpty else { return PlainListCell(none: "macOS does not tell its path.") }
            let hint = [ProcessText.shown(file.path), kind?.title].compactMap { $0 }.joined(separator: "\n")
            guard library.isProgram else { return PlainListCell(name, hint: hint) }
            var cell = PlainListCell(name, sortedBy: "\u{1}", hint: hint)       // before every other name
            cell.isBold = true
            return cell
        case .base: return PlainListCell("0x" + String(library.base, radix: 16), Double(library.base))
        case .size:
            return PlainListCell(Self.bytes(UInt64(clamping: library.size)), Double(library.size),
                                 hint: "\(library.size.formatted()) bytes in \(library.regions.formatted()) \(library.regions == 1 ? "part" : "parts")")
        case .description:
            if let refusal { return PlainListCell(refusal.words, hint: refusal.why, isDim: true) }
            return known {
                guard let bundle = facts.contents?.bundle, bundle.problem != .noBundle else { return PlainListCell(none: "It is in no app, framework or bundle.") }
                guard bundle.problem == nil, let title = bundle.name.map(ProcessText.shown), !title.isEmpty else { return PlainListCell(none: "The description of its bundle cannot be read.") }
                return PlainListCell(title, hint: hasBundlesVersion ? nil : "It is a part of \(title).")
            }
        case .version:
            return known {
                if hasBundlesVersion, let version = facts.contents?.bundle?.version.map(ProcessText.shown) { return PlainListCell(version, sortedBy: Self.key(version)) }
                if let version = slice?.versionText { return PlainListCell(version, sortedBy: Self.key(version)) }
                return PlainListCell(none: kind?.isData == true ? only("have a version") : "The file names no version.")
            }
        case .path: return file.path.isEmpty ? PlainListCell(none: "macOS does not tell its path.") : PlainListCell(ProcessText.shown(file.path))
        case .type: return kind.map { PlainListCell($0.title) } ?? PlainListCell(unknown: why ?? Self.notYet)
        case .signedBy:
            return known {
                guard facts.contents?.library != nil else { return PlainListCell(none: only("have a signature")) }
                guard let signature = facts.signature else { return PlainListCell(unknown: Self.notYet) }
                return PlainListCell(ProcessGeneralContent.text(signature))
            }
        case .architecture:
            return known {
                guard let slice, let code = facts.contents?.library else { return PlainListCell(none: "Only programs and libraries are for a processor.") }
                return PlainListCell(slice.architecture, hint: code.slices.count > 1 ? "The file has \(code.slices.map(\.architecture).joined(separator: ", "))." : nil)
            }
        case .modified, .fileSize:
            if ProcessLibraryFiles.isPersonal(library) { return PlainListCell(none: "Prosper does not tell this of data in a person's folder.") }
            if column == .fileSize { return PlainListCell(Self.bytes(UInt64(clamping: file.size)), Double(file.size), hint: "\(file.size.formatted()) bytes") }
            return PlainListCell(Date(timeIntervalSince1970: file.modified).formatted(date: .abbreviated, time: .shortened), file.modified)
        }
    }

    /// 1.10 comes after 1.9: each number has the same length.
    static func key(_ version: String) -> String {
        version.split(separator: ".", omittingEmptySubsequences: false).map { part in
            String(repeating: "0", count: max(0, 12 - part.prefix { $0.isASCII && $0.isNumber }.count)) + part
        }.joined(separator: ".")
    }

    var spoken: String {
        [name.isEmpty ? "without a name" : name, kind?.spoken, Self.bytes(UInt64(clamping: library.size)), refusal?.words].compactMap { $0 }.joined(separator: ", ")
    }

    /// `program`: the processor of the program itself.
    func row(_ on: Set<ProcessLibraryOption>, program: UInt32?) -> PlainListRow {
        let light = light(on, program: program)
        var row = PlainListRow(id: library.id, cells: ProcessLibraryColumn.allCases.map(cell), spoken: [spoken, light?.word].compactMap { $0 }.joined(separator: ", "),
                               kind: light?.kind)
        // The program itself is always there.
        if isVerified, !library.isProgram { row.otherOptions = [ProcessLibraryOption.hideVerified.rawValue] }
        if isApples, !library.isProgram { row.option = ProcessLibraryOption.hideApples.rawValue }
        if file.isPath { (row.path, row.canOpen) = (file.path, true) }
        return row
    }
}

extension ProcessLibraryLine.Kind {
    var title: String {
        switch self {
        case .program: "Program"
        case .library: "Library"
        case .framework: "Framework"
        case .bundle: "Bundle"
        case .linker: "Dynamic linker"
        case .mapped: "Mapped file"
        case .graphics: "GPU programs"
        }
    }
    var spoken: String { self == .graphics ? title : title.lowercased() }
    /// No library: counted with the mapped files.
    var isData: Bool { self == .mapped || self == .graphics }
}

/// What the page shows beside the rows.
enum ProcessLibrariesState: Equatable, Sendable {
    case late, given(status: String, hint: String, isEmpty: Bool), not(String)
    static let shared = "Apple's own libraries are in one shared cache and not listed."
    /// A reading above this many seconds is made every tenth time.
    static let dear = 0.02

    init(_ lines: [ProcessLibraryLine], of reading: ProcessLibraryReading) {
        let kinds = lines.map(\.kind), count = lines.count
        let mapped = kinds.count { $0?.isData == true }, libraries = kinds.count { $0 != nil && $0?.isData != true && $0 != .program }
        func words(_ count: Int, _ one: String, _ many: String) -> String? { count == 0 ? nil : "\(count.formatted()) \(count == 1 ? one : many)" }
        // Until each was looked at the parts would not add up.
        let parts = lines.contains { $0.isLate } ? [] : [words(kinds.count { $0 == .program }, "program", "programs"),
                                                         words(libraries, "library", "libraries"), words(mapped, "mapped file", "mapped files"),
                                                         words(kinds.count { $0 == nil }, "cannot be read", "cannot be read")].compactMap { $0 }
        let all = reading.total > count ? "The first \(count.formatted()) of \(reading.total.formatted()) files" : words(count, "file", "files") ?? ""
        let cut = reading.isWhole ? "" : " The reading broke off: there may be more."
        let slow = reading.cost < Self.dear ? "" : "\nOne reading takes \(Int(min(reading.cost, 1_000) * 1_000)) ms, so the list is read every tenth time. \u{2318}R reads it now."
        self = .given(status: all + (parts.isEmpty ? "" : ": " + parts.joined(separator: ", ")) + "." + cut + " " + Self.shared,
                      hint: Self.shared + " macOS maps them as one piece, the same for all programs, and does not tell which of them this one uses." + cut + slow, isEmpty: count == 0)
    }

    var status: String { if case .given(let status, _, false) = self { status } else { "" } }
    var hint: String { if case .given(_, let hint, false) = self { hint } else { "" } }
    /// In place of the rows.
    var instead: String? {
        switch self {
        case .late: "Reading the libraries\u{2026}"
        case .given(_, _, let isEmpty): isEmpty ? "There are no libraries to display." : nil
        case .not(let why): why
        }
    }
}

/// One reading as rows; made off the main thread.
struct ProcessLibraryRows: Equatable, Sendable {
    let rows: [PlainListRow], state: ProcessLibrariesState

    init(_ reading: ProcessLibraryReading, _ store: ProcessLibraryStore, _ on: Set<ProcessLibraryOption>) {
        let lines = reading.libraries.map { ProcessLibraryLine(library: $0, facts: store.facts($0)) }
        let program = lines.first { $0.library.isProgram }?.processor
        rows = lines.map { $0.row(on, program: program) }
        state = ProcessLibrariesState(lines, of: reading)
    }
}

/// Goes to `false` when the page is left, covered or closed: whatever still reads for it stops at its next step.
final class ProcessWanted: Sendable {
    private let on = OSAllocatedUnfairLock(initialState: true)
    var isOn: Bool { on.withLock { $0 } }
    /// #3160: and what still waits for its turn gives it up.
    func stop() {
        on.withLock { $0 = false }
        ProcessDetailWork.line.sweep()
    }
}

/// Reads for the Libraries page in three steps, each beside the main thread and each shown when it is there: the regions, what
/// stands in the files, and the signatures. A step that a disk holds up leaves what was read before it on the page.
@MainActor
final class ProcessLibraryReader {
    static let everyTenth = 10
    typealias Answer = ProcessDetailAnswer<ProcessLibraryReading>
    /// #3303: as ProcessMemoryReader's.
    typealias Further = @Sendable (_ own: Answer, _ isShown: Bool, _ isWanted: @Sendable () -> Bool) async -> Answer?
    private let id: ProcessIdentity, source: ProcessDetailSource, further: Further
    private let list: PlainList, live: ProcessDetailLive
    private let off: () -> Set<ProcessRowKind>, longest: () -> Double
    /// The page is on screen, also after the program ended; the program is still read.
    var isOnPage: () -> Bool = { false }, isLive: () -> Bool = { false }
    /// The next `ask` reads, whatever a reading costs.
    var isDue = true

    private let store = ProcessLibraryStore()
    private var reading: ProcessLibraryReading?
    private var visit = ProcessWanted(), passed = 0
    private(set) var isAsking = false, isLooking = false, isChecking = false
    private var isShowing = false, isShowWanted = false
    /// For tests: nothing is on its way.
    var isIdle: Bool { !isAsking && !isLooking && !isChecking && !isShowing }

    init(id: ProcessIdentity, source: ProcessDetailSource, further: @escaping Further, list: PlainList, live: ProcessDetailLive,
         off: @escaping () -> Set<ProcessRowKind>, longest: @escaping () -> Double) {
        (self.id, self.source, self.further, self.list, self.live, self.off, self.longest) = (id, source, further, list, live, off, longest)
        list.hiddenWords = ProcessLibraryOption.hiddenWords(on)
        list.onOption = { [weak self] in
            if let self { self.list.hiddenWords = ProcessLibraryOption.hiddenWords(on) }
            self?.show()
            self?.check()
        }
    }

    private var on: Set<ProcessLibraryOption> { Set(ProcessLibraryOption.allCases.filter { list.isOn($0.rawValue) }) }
    private var isRead: Bool { isLive() && isOnPage() }
    /// What came for an earlier visit is not shown before the new reading: it would be marked as new. After the end there is none.
    private func isCurrent(_ visit: ProcessWanted) -> Bool { visit.isOn || !isLive() }

    /// The page is left, covered or closed, or the program ended.
    func rest() {
        visit.stop()
        visit = ProcessWanted()
        isDue = true
    }

    func ask() {
        guard isRead, !isAsking else { return }
        passed += 1
        guard isDue || passed >= Self.everyTenth || (reading?.cost ?? 0) < ProcessLibrariesState.dear else { return check() }
        (isDue, passed, isAsking) = (false, 0, true)
        let id = id, read = source.libraries, visit = visit, further = further, isShown = reading != nil
        Task { [weak self] in
            var found = await ProcessDetailWork.openFiles(of: id, for: .regions, visit) { read(id) { visit.isOn } }
            if let own = found { found = await further(own, isShown) { visit.isOn } }
            guard let self else { return }
            isAsking = false
            // Left meanwhile, and perhaps back already: then at once.
            guard visit.isOn, isRead else { return isDue ? ask() : () }
            switch found {
            case .given(let new):
                reading = new
                show()
                look()
            // #3322: as ProcessMemoryReader's: after a missed answer the next look reads again, also when a reading is dear.
            case .not(.ended), .late, nil: isDue = true
            case .not(let why):
                reading = nil
                list.empty()
                live.libraries = .not(ProcessGeneralContent.text(why))
            }
        }
    }

    private func look() {
        guard !isLooking, let all = reading?.libraries, !all.isEmpty else { return }
        isLooking = true
        let id = id, files = source.libraryFiles, store = store, visit = visit
        Task { [weak self] in
            _ = await ProcessDetailWork.openFiles(of: id, for: .libraryFiles, visit) { store.look(all, files) { visit.isOn } }
            guard let self else { return }
            isLooking = false
            if isCurrent(visit) { show() }
            check()
            // #3140: another list came meanwhile, or the page was left and is back: the next reading can be ten looks away.
            if isRead, reading?.libraries != all || !visit.isOn { look() }
        }
    }

    private var needsSignatures: Bool {
        !on.isDisjoint(with: ProcessLibraryOption.ofSignatures) || list.isFiltered
            || list.shownColumns.contains { $0.id == ProcessLibraryColumn.signedBy.rawValue }
    }

    private func check() {
        guard !isChecking, isRead, needsSignatures, let all = reading?.libraries.filter({ store.facts($0).canCheck }), !all.isEmpty else { return }
        isChecking = true
        let id = id, read = source.signature, store = store, visit = visit
        Task { [weak self] in
            var shown = ContinuousClock.now
            for one in all {
                // No reader is held while a disk is waited for. nil: an earlier one has not come back.
                guard self?.goesOn(visit, &shown) == true,
                      await ProcessDetailWork.openFiles(of: id, for: .signatures, visit, { store.check(one, read) }) != nil else { break }
            }
            guard let self else { return }
            isChecking = false
            if isCurrent(visit) { show() }
            if !visit.isOn { check() }          // left and back meanwhile
        }
    }

    /// Between two signatures: what is known by now is shown four times a second.
    private func goesOn(_ visit: ProcessWanted, _ shown: inout ContinuousClock.Instant) -> Bool {
        guard visit.isOn, needsSignatures else { return false }
        if shown.duration(to: .now) > .milliseconds(250) {
            show()
            shown = .now
        }
        return true
    }

    /// The rows of the last reading with what is known by now. One at a time, so that an older one never comes last.
    private func show() {
        guard reading != nil, isOnPage() else { return }
        guard !isShowing else { return isShowWanted = true }
        guard let reading else { return }
        isShowing = true
        let store = store, on = on, past = list.past(), longest = longest(), off = off(), visit = visit
        Task { [weak self] in
            let (made, state) = await ProcessDetailWork.kernel { () -> (PlainListMade, ProcessLibrariesState) in
                let new = ProcessLibraryRows(reading, store, on)
                return (past.made(new.rows, at: reading.time, longest: longest, off: off), new.state)
            }
            guard let self else { return }
            isShowing = false
            let isMore = isShowWanted
            isShowWanted = false
            // Refused meanwhile: there are no rows any more.
            if self.reading != nil, visit.isOn, isOnPage() {
                list.take(made)
                if live.libraries != state { live.libraries = state }
            }
            if isMore || !visit.isOn && !isLive() { show() }
        }
    }
}

struct ProcessLibrariesPage: View {
    @ObservedObject var live: ProcessDetailLive
    let list: PlainList

    var body: some View { PlainListView(list: list, instead: live.libraries.instead, status: live.libraries.status, statusHint: live.libraries.hint) }
}
