import AppKit
import Combine
import os
import ProcessMemoryCore
import ProsperCore
import ProsperEngineKernel
import StatsCore
import UniformTypeIdentifiers

/// #3531: for which start of a program the person has read what such a file can hold. Known while the lab is open, kept nowhere.
@MainActor
final class ProcessLabSaveMemoryTold { var program: ProcessIdentity? }

/// #3531: pieces of the opened program's memory into a file that the person chooses. One for each sheet. Only a press in the lab's own
/// windows makes one: nothing of it can be reached by a command or an agent.
@MainActor
final class ProcessLabSaveMemory: ObservableObject {
    enum Phase: Equatable {
        case form
        /// The panel of macOS stands there.
        case choosing
        case working
        case done
    }
    /// What the sheet says of one range.
    struct Line: Equatable { let range: String, what: String, gap: String? }

    static let secrets = "Saved memory can hold passwords, letters and keys that this program has open. Keep the file where only you can read it."
    static let goesOn = "The program goes on while this is saved, so the file is not of one single moment."
    static let standsStill = "The program is paused, so the file is of one single moment."
    static let gone = "The program is no longer open. Nothing was saved."
    static let cancelled = "Cancelled. Nothing was saved."
    static let waits = "Waits until the search is over."
    static let fileEnding = "prospermemory", title = "Save Memory\u{2026}"

    let locale: Locale
    /// Cleaned.
    let program: String
    /// The sentence about passwords is there: this program's memory was not saved before.
    let isFirst: Bool
    @Published private(set) var phase = Phase.form
    /// More than one: they were chosen, and are not typed.
    @Published private(set) var chosen: [ClosedRange<UInt64>]
    @Published var from = "" { didSet { if from != oldValue { typed() } } }
    /// The last byte belongs to it, as in the map of the regions.
    @Published var to = "" { didSet { if to != oldValue { typed() } } }
    @Published var isPlain = false
    /// nil: they are not known yet.
    @Published private(set) var lines: [Line]?
    /// Why it cannot be saved.
    @Published private(set) var wrong: String?
    /// What became of the last try.
    @Published private(set) var note: String?
    @Published private(set) var done: UInt64 = 0
    @Published private(set) var all: UInt64 = 0
    @Published private(set) var isWaiting = false
    @Published private(set) var isPaused: Bool
    /// What the sheet says at the end.
    @Published private(set) var result = ""

    // Seams: a row shows no panel, starts no Finder, writes in its own folder only and reads no file of a program.
    var askWhere: (_ isPlain: Bool, @escaping (URL?) -> Void) -> Void = { $1(nil) }
    var reveal: (URL) -> Void = { _ in }
    var close: () -> Void = {}
    var now: () -> Date = { Date() }
    /// One line for the log of macOS. Never a name, a path or an address.
    var log: (String) -> Void = { _ in }
    var announce: (String) -> Void = { _ in }
    var version: @Sendable (_ path: String) -> String? = { _ in nil }
    var write = SaveMemoryRun.write(passing: nil)

    private let session: ProcessLabSession, told: ProcessLabSaveMemoryTold, choice: ProcessLabChoice?, libraries: () -> PlaceLibraries?
    private let source: (any ProcessLabBytesMemory)?
    /// #3563: the reading and the writing, as the Process Inspector has it too.
    private let run: SaveMemoryRun?
    private var regions: ByteRegions?, watches: Set<AnyCancellable> = [], looking: Task<Void, Never>?, saved: URL?
    private var isOpen: Bool

    /// - Parameter ranges: what was chosen; the sheet fills in the addresses of a single one.
    init(_ ranges: [ClosedRange<UInt64>], session: ProcessLabSession, told: ProcessLabSaveMemoryTold, libraries: @escaping () -> PlaceLibraries?,
         source: (ProcessLabSession) -> (any ProcessLabBytesMemory)? = { $0.byteSource.map(ProcessLabBytesSource.init) }) {
        (self.session, self.told, self.libraries, choice, locale) = (session, told, libraries, session.program, session.panel.locale)
        // The way to this program, held: after another one was opened it still leads to this one only, and that one is over.
        let memory = source(session)
        (self.source, run, chosen, isOpen, isPaused) = (memory, memory.map(SaveMemoryRun.init), ranges, session.state == .open, session.pause.isPaused)
        let name = OutsideText.shown(session.program?.name ?? "", max: 120)
        program = name.isEmpty ? "Without a name" : name
        isFirst = session.program.map { $0.id != told.program } ?? true
        if ranges.count < 2, let one = ranges.first { (from, to) = (ProcessLabFiles.hex(one.lowerBound), ProcessLabFiles.hex(one.upperBound)) }
        session.$state.removeDuplicates().sink { [weak self] in if $0 != .open { self?.ended() } }.store(in: &watches)
        // Told a moment before it stands there.
        session.objectWillChange.sink { [weak self] in DispatchQueue.main.async { [weak self] in self?.look() } }.store(in: &watches)
        // None while a search runs: both would wait for the same memory.
        run?.mayGoOn = { [weak self] in self?.isSearching != true }
        run?.onWait = { [weak self] in self?.isWaiting = $0 }
        run?.onStep = { [weak self] in self?.done += $0 }
        check()
        looking = Task { [weak self, source = self.source] in
            let found = await ByteViewModel.away { await source?.regions() }
            guard let self, !Task.isCancelled, isOpen else { return }
            guard let found else { return ended() }
            regions = found
            check()
        }
    }

    private var isSearching: Bool { if case .searching = session.panel.phase { true } else { false } }
    private func look() {
        if isPaused != session.pause.isPaused { isPaused = session.pause.isPaused }
        if !isSearching { run?.goOn() }
    }

    // MARK: what will be written

    var isOne: Bool { chosen.count < 2 }
    var canSave: Bool { phase == .form && isOpen && wrong == nil && lines != nil }
    var moment: String { isPaused ? Self.standsStill : Self.goesOn }
    var sum: String { "\(size(all)) (\(all.formatted(.number.locale(locale))) \(all == 1 ? "byte" : "bytes"))\(isOne ? "" : " in \(chosen.count.formatted(.number.locale(locale))) ranges")" }

    var progress: String { "\(size(done)) of \(size(all))" }

    private func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale)) }

    private func typed() {
        note = nil
        func address(_ text: String, _ name: String) -> Result<UInt64, ProcessLabRegionAddressFault> {
            guard !text.allSatisfy(\.isWhitespace) else { return .failure(.init(words: "\(name) is empty.")) }
            do throws(PlaceRefusal) {
                let libraries = libraries()
                switch try PlaceReader(libraries: libraries, hasParent: false).read(text).place.workedOut(in: libraries, parent: nil) {
                case .at(let address): return .success(address)
                case .nowhere(let fault): return .failure(.init(words: "\(name): " + PlaceWords.fault(fault)))
                }
            } catch { return .failure(.init(words: "\(name): " + PlaceWords.refusal(error.reason, locale: locale))) }
        }
        do {
            let low = try address(from, "From").get(), high = try address(to, "To").get()
            guard low <= high else { return refuse("To is before From.") }
            chosen = [low...high]
            check()
        } catch { refuse(error.words) }
    }
    private func refuse(_ words: String) { (wrong, lines, all) = (words, nil, 0) }

    private func check() {
        guard isOpen else { return refuse(Self.gone) }
        if let refusal = SavedMemoryHead.refusal(chosen) { return refuse(SavedMemoryWords.refusal(refusal, locale: locale)) }
        all = chosen.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) + 1 }       // as `refusal` has checked
        guard let regions else { return (wrong, lines) = (nil, nil) }
        let new = chosen.map { line($0, regions) }
        (lines, wrong) = (new, regions.isWhole && chosen.allSatisfy { Self.gaps($0, regions).contains($0) } ? "Nothing in this range can be read." : nil)
    }

    private static func inside(_ range: ClosedRange<UInt64>, _ regions: ByteRegions) -> [MachRegion] {
        var low = 0, high = regions.all.count
        while low < high {
            let middle = low + (high - low) / 2, one = regions.all[middle].memory
            if ProcessLabRegion.last(one.start, one.size) < range.lowerBound { low = middle + 1 } else { high = middle }
        }
        return Array(regions.all[low...].prefix { $0.memory.start <= range.upperBound })
    }
    /// Where nothing can be read, as far as the list of the regions knows it.
    static func gaps(_ range: ClosedRange<UInt64>, _ regions: ByteRegions) -> [ClosedRange<UInt64>] {
        var gaps: [ClosedRange<UInt64>] = [], at = range.lowerBound
        for region in inside(range, regions) where region.protection & 1 != 0 {
            let start = region.memory.start, last = ProcessLabRegion.last(start, region.memory.size)
            if start > at { gaps.append(at...start - 1) }
            guard last < range.upperBound else { return gaps }
            at = max(at, last + 1)
        }
        return gaps + [at...range.upperBound]
    }

    private func part(_ range: ClosedRange<UInt64>, _ regions: ByteRegions) -> SavedMemoryPart {
        var part = SavedMemoryPart(range), kinds: [String] = []
        let rows = ProcessLabRegionList.of(Self.inside(range, regions), isWhole: true, nil).rows
        for row in rows where !kinds.contains(row.kind) { kinds.append(row.kind) }
        part.region = kinds.joined(separator: ", ")
        part.protection = rows.first.flatMap { first in rows.allSatisfy { $0.protection == first.protection } ? first.protection : nil }
        if let place = libraries()?.place(of: range.lowerBound), case .library = place.base { part.library = PlaceText.whole(place) }
        return part
    }

    private func line(_ range: ClosedRange<UInt64>, _ regions: ByteRegions) -> Line {
        let part = part(range, regions), gaps = Self.gaps(range, regions)
        var what = [size(part.count), part.region.isEmpty ? "no region" : part.region]
        if let place = libraries()?.place(of: range.lowerBound), case .library = place.base { what.append(PlaceText.short(place)) }
        if let rights = part.protection { what.append([(1, "read"), (2, "write"), (4, "run")].filter { rights & $0.0 != 0 }.map(\.1).joined(separator: ", ")) }
        let gap: String? = gaps.first.map { first in
            guard regions.isWhole else { return "Prosper does not know all regions: some of this may not be readable. That becomes zeros." }
            let bytes = gaps.reduce(UInt64(0)) { $0 + ($1.upperBound - $1.lowerBound) + 1 }
            let more = gaps.count == 1 ? "" : " and \((gaps.count - 1).formatted(.number.locale(locale))) more"
            return "\(size(bytes)) of it cannot be read and will be zero: \(ProcessLabFiles.hex(first.lowerBound)) to \(ProcessLabFiles.hex(first.upperBound))\(more)."
        }
        return Line(range: "\(ProcessLabFiles.hex(range.lowerBound)) to \(ProcessLabFiles.hex(range.upperBound))", what: what.filter { !$0.isEmpty }.joined(separator: " \u{B7} "), gap: gap)
    }

    // MARK: the work

    /// The press on Save. With `isFirst` the person has the sentence about passwords before them.
    func save() {
        guard canSave, let choice else { return }
        told.program = choice.id
        (phase, note) = (.choosing, nil)
        askWhere(isPlain && isOne) { [weak self] url in
            guard let self, phase == .choosing else { return }
            phase = .form
            if let url { begin(url, choice) }
        }
    }

    private func begin(_ url: URL, _ choice: ProcessLabChoice) {
        guard canSave, let source, let run, let regions else { return }
        var head = SavedMemoryHead(made: now(), parts: chosen.map { part($0, regions) })
        (head.program, head.bundleID) = (choice.name, choice.bundleID)
        let start = libraries()?.entries.first(where: \.isProgram)?.start, plain = isPlain && isOne
        (phase, done, isWaiting) = (.working, 0, false)
        run.start(head, to: url, isPlain: plain, write: write, ready: { [version] head in
            var head = head
            head.programVersion = version(choice.path)
            if let start { head.build = await source.build(at: start) }
            return head
        }, onEnd: { [weak self] in self?.over($0, url) })
    }

    private func over(_ end: SaveMemoryRun.End, _ url: URL) {
        switch end {
        case .gone, .lost, .unreadable: ended()
        case .fault(let fault): fail(SavedMemoryWords.fault(fault))
        case .saved(let holes):
            (saved, phase) = (url, .done)
            result = "Saved \(size(all)).\(holes == 0 ? "" : " \(size(holes)) of it could not be read and \(isPlain && isOne ? "is" : "is marked in the file and is") zero there.")"
            log("memory saved: \(all) bytes")
            announce(result)
        }
    }

    private func fail(_ words: String) {
        run?.end()
        (phase, note, isWaiting) = (.form, words, false)
        announce(words)
    }

    func cancel() {
        // In its last step: the next moment says that it is saved.
        guard phase == .working, run?.stop() != false else { return }
        fail(Self.cancelled)
    }

    /// The program is over, was closed or is another one.
    private func ended() {
        guard isOpen else { return }
        isOpen = false
        looking?.cancel()
        switch phase {
        case .done: break
        case .working where done == all: break      // all of it was read; the file is complete
        case .working: fail(Self.gone)
        case .form, .choosing: phase = .form
        }
        regions = nil
        guard phase == .form else { return }
        note = nil
        refuse(Self.gone)
    }

    /// The sheet is gone, by whatever way.
    func end() {
        run?.end()
        looking?.cancel()
        watches = []
        (isOpen, regions) = (false, nil)
        if phase == .working { phase = .form }
    }

    /// Escape: ends the work first, then closes.
    func escape() { if phase == .working { cancel() } else if phase != .choosing { close() } }
    /// Return.
    func enter() {
        switch phase {
        case .form: save()
        case .done: close()
        case .choosing, .working: break
        }
    }
    func showInFinder() { if let saved { reveal(saved) } }
    /// For tests.
    var isIdle: Bool { run?.isIdle != false }
}

extension ProcessLabSaveMemory {
    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "processlab")

    static func live(_ ranges: [ClosedRange<UInt64>], _ lab: ProcessLabModel) -> ProcessLabSaveMemory {
        let model = ProcessLabSaveMemory(ranges, session: lab.session, told: lab.toldOfMemory, libraries: { [weak lab] in lab?.libraries })
        model.reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        model.log = { log.notice("\($0, privacy: .public)") }
        model.announce = { ProcessListSaver.shared.announce($0) }
        // Where the copy of a list waits too (ProcessLabSavedHands.live).
        model.write = SaveMemoryRun.write(passing: SaveMemoryRun.ownFolder)
        // Not from a folder where macOS would ask the person first.
        model.version = { path in LiveProcessFacts { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }.bundle(around: path).version }
        return model
    }

    /// Only on a window that is on screen: a sheet would bring it there. The name says nothing of the program.
    static func askWhere(_ window: NSWindow?, _ isPlain: Bool, _ answer: @escaping (URL?) -> Void) {
        guard let window, window.isVisible else { return answer(nil) }
        let panel = Self.panel(isPlain)
        panel.beginSheetModal(for: window) { result in answer(result == .OK ? panel.url : nil) }
    }
    static func fileName(_ isPlain: Bool) -> String { "Memory." + (isPlain ? "bin" : fileEnding) }
    static func panel(_ isPlain: Bool) -> NSSavePanel {
        let panel = NSSavePanel(), name = fileName(isPlain)
        if let type = UTType(filenameExtension: (name as NSString).pathExtension) { panel.allowedContentTypes = [type] }
        (panel.nameFieldStringValue, panel.isExtensionHidden, panel.canSelectHiddenExtension) = (name, false, false)
        return panel
    }
}
