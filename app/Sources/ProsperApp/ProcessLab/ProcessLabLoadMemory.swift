import AppKit
import ProcessMemoryCore
import ProsperCore
import ProsperEngineKernel
import StatsCore
import UniformTypeIdentifiers

/// #3532: a file of saved memory, and where each of its ranges would go in the opened program. The file may come from anybody: it is
/// opened once, read from that one handle, its texts are cleaned, and its numbers are checked here again.
@MainActor
final class ProcessLabLoadMemory: ProcessLabLargeWrite {
    struct Row: Identifiable, PointerMapPrivate {
        let id: Int, count: UInt64
        /// Where it lay and what it was. Cleaned.
        let was: String
        /// As it is typed.
        var to = ""
        /// Why it goes there.
        var why: String
        /// nil: nowhere.
        var start: UInt64?
        var wrong: String?
        /// The person gave the address.
        var isMoved = false, isTicked: Bool
        fileprivate(set) var range: ClosedRange<UInt64>?
    }
    /// Whether the open program is the one of the file.
    enum Match: Equatable { case same, otherVersion, otherProgram, unknown }
    struct Opened: Sendable, PointerMapPrivate { let file: SavedMemoryFile, version: String?, build: UUID? }

    nonisolated static let title = "Load Saved Memory\u{2026}", hint = "Writes the bytes of a saved file into the program, after it was shown what differs"
    nonisolated static let changed = "This file was changed or replaced since you chose it. Choose it again."
    nonisolated static let downloaded = "This file was downloaded. Load it only if you trust who made it: its bytes can make the program do anything."

    @Published private(set) var rows: [Row] = []
    @Published private(set) var match: Match?
    /// The file was not taken.
    @Published private(set) var refused: String?
    /// What the file says of itself.
    @Published private(set) var about = ""
    /// #3571
    @Published private(set) var isDownloaded = false
    private var openedVersion = ""
    private var file: SavedMemoryFile?, opening: Task<Void, Never>?
    var version: @Sendable (_ path: String) -> String? = { _ in nil }
    var open: @Sendable (URL) -> Result<SavedMemoryFile, SavedMemoryFault> = { url in
        do throws(SavedMemoryFault) { return .success(try SavedMemoryFile(url)) } catch { return .failure(error) }
    }

    /// Once the seams are set.
    func begin(_ url: URL) {
        guard isOpen, let choice, let source else { return }
        let start = libraries()?.entries.first(where: \.isProgram)?.start
        opening = Task { [weak self, open, version] in
            let opened = await ByteViewModel.away { () -> Result<Opened, SavedMemoryFault> in
                let file: SavedMemoryFile
                switch open(url) {
                case .failure(let fault): return .failure(fault)
                case .success(let one): file = one
                }
                var build: UUID?
                if let start { build = await source.build(at: start) }
                return .success(Opened(file: file, version: version(choice.path), build: build))
            }
            guard let self, !Task.isCancelled, isOpen else { return }
            switch opened {
            case .failure(let fault): refused = SavedMemoryWords.fault(fault)
            case .success(let opened): take(opened, choice)
            }
        }
        begin()
    }

    static func match(_ head: SavedMemoryHead, _ choice: ProcessLabChoice, version: String?, build: UUID?) -> Match {
        guard head.bundleID == choice.bundleID, head.bundleID != nil || head.program == choice.name else { return .otherProgram }
        if let one = head.programVersion, let other = version, one != other { return .otherVersion }
        // Two builds can have one version.
        if let one = head.build, let other = build { return one == other ? .same : .otherVersion }
        return .unknown
    }

    private func take(_ opened: Opened, _ choice: ProcessLabChoice) {
        let head = opened.file.head, match = Self.match(head, choice, version: opened.version, build: opened.build), libraries = libraries()
        func shown(_ text: String?, _ most: Int) -> String { OutsideText.shown(text ?? "", max: most) }
        let name = shown(head.program, 60), version = shown(head.programVersion, 30)
        about = "Saved from \(name.isEmpty ? "a program without a name" : "\u{201C}\(name)\u{201D}")\(version.isEmpty ? "" : ", version \(version)"), on \(head.made.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)))."
        openedVersion = shown(opened.version, 30)
        rows = head.parts.enumerated().map { id, part in
            let last = part.start.addingReportingOverflow(part.count - 1), region = shown(part.region, 40)
            let was = "\(ProcessLabFiles.hex(part.start)) to \(last.overflow ? "?" : ProcessLabFiles.hex(last.partialValue)) \u{B7} \(size(part.count))\(region.isEmpty ? "" : " \u{B7} \(region)")"
            let (start, why) = place(part, libraries)
            // For another program the person chooses each one.
            return Row(id: id, count: part.count, was: was, to: start.map(ProcessLabFiles.hex) ?? "", why: why, start: start, isTicked: match == .same)
        }
        (file, self.match, isDownloaded) = (opened.file, match, opened.file.isDownloaded)
        // The sheet stands there already, without it.
        if isDownloaded { announce([about, Self.downloaded, warning].compactMap { $0 }.joined(separator: " ")) }
        refresh()
    }

    /// Where a range goes before the person says anything.
    private func place(_ part: SavedMemoryPart, _ libraries: PlaceLibraries?) -> (UInt64?, String) {
        guard let text = part.library else { return (part.start, "The same address") }
        // Nothing but a library and a distance: no number that says something else than the address.
        guard let read = try? PlaceReader(libraries: libraries, hasParent: false).read(text), case .library = read.place.base else {
            return (nil, "It was in a library that Prosper cannot tell here. Type an address.")
        }
        let name = OutsideText.shown(text, max: 60)
        switch read.place.workedOut(in: libraries, parent: nil) {
        case .at(let address): return (address, address == part.start ? "The same address, in its library: \(name)" : "The same distance from its library, which lies elsewhere now: \(name)")
        case .nowhere(let fault): return (nil, "\(name): \(PlaceWords.fault(fault)) Type an address.")
        }
    }

    // MARK: what the person does

    func tick(_ id: Int, _ isOn: Bool) {
        guard phase == .form, rows.indices.contains(id), rows[id].isTicked != isOn, !isOn || rows[id].wrong == nil else { return }
        rows[id].isTicked = isOn
        refresh()
    }
    /// The others stay.
    func move(_ id: Int, to text: String) {
        guard phase == .form, rows.indices.contains(id), rows[id].to != text else { return }
        (rows[id].to, rows[id].isMoved, rows[id].why) = (text, true, "The address you typed")
        switch address(text, "The address") {
        case .success(let start): (rows[id].start, rows[id].wrong) = (start, nil)
        case .failure(let fault): (rows[id].start, rows[id].wrong) = (nil, fault.words)
        }
        refresh()
    }

    // MARK: what comes of it

    override func refresh() {
        guard phase == .form, let file, let regions else { return }
        var targets: [ProcessLabTarget] = []
        for id in rows.indices {
            rows[id].range = nil
            guard let start = rows[id].start else { continue }
            rows[id].wrong = nil
            let (last, isOver) = start.addingReportingOverflow(rows[id].count - 1)
            guard !isOver else {
                rows[id].wrong = "It would go past the last address there is."
                continue
            }
            let target = ProcessLabTarget(id: id, range: start...last, new: .file(file, part: id), skips: file.head.parts[id].unread, isWanted: rows[id].isTicked), stretches = target.stretches
            // Where it lay it may be of two regions, as it was saved.
            rows[id].wrong = stretches.isEmpty ? "None of it could be read when it was saved." : stretches.lazy.compactMap { Self.refusal($0, regions, crosses: !self.rows[id].isMoved) }.first
            guard rows[id].wrong == nil else { continue }
            rows[id].range = start...last
            targets.append(target)
        }
        compare(targets)
    }

    private var ticked: [Row] { rows.filter { $0.isTicked && $0.range != nil && found[$0.id]?.wrong == nil } }

    func trouble(_ row: Row) -> String? { row.wrong ?? (row.start == nil ? row.why : found[row.id]?.wrong) }
    func isOn(_ row: Row) -> Bool { row.isTicked && trouble(row) == nil }
    /// How much differs, and how much stays.
    func lines(_ row: Row) -> [String] {
        guard trouble(row) == nil else { return [] }
        var all = [row.why + "."]
        if let found = found[row.id] { all.append(found.differs == 0 ? "All of its bytes lie there already." : "\(bytes(found.differs)) differ\(found.differs == 1 ? "s" : "") from what lies there now.") }
        let holes = unread(row)
        if holes > 0 { all.append("\(bytes(holes)) could not be read when it was saved: what lies there now stays.") }
        if let range = row.range, let held = held(range) { all.append(held) }
        return all
    }
    private func unread(_ row: Row) -> UInt64 { file?.head.parts[row.id].unread.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } ?? 0 }

    override var wrong: String? {
        if let refused { return refused }
        let sorted = ticked.compactMap(\.range).sorted { $0.lowerBound < $1.lowerBound }
        return zip(sorted, sorted.dropFirst()).contains { $0.upperBound >= $1.lowerBound } ? "Two of these ranges would go to the same addresses." : nil
    }

    /// Of another program it is said before anything is written.
    var warning: String? {
        switch match {
        case nil, .same?: nil
        case .otherProgram?: "This file is of another program than the open one, \u{201C}\(program)\u{201D}. Its bytes mean something else there and can make it crash. Tick what you want to load all the same."
        case .otherVersion?: "This file is of another version of this program than the open one\(openedVersion.isEmpty ? "" : " (\(openedVersion))"). Its bytes may belong elsewhere there. Tick what you want to load all the same."
        case .unknown?: "Prosper cannot tell whether this file is of the same version as the open program. Tick what you want to load."
        }
    }

    /// Beside the button.
    var sum: String {
        if !isOpen { return Self.gone }
        if let why = wrong ?? fault { return why }
        if file == nil || regions == nil { return "Reading\u{2026}" }
        let ticked = ticked
        if ticked.isEmpty { return "Nothing is ticked." }
        if isTooMuch { return tooMuch }
        if isWaiting { return Self.waits }
        if !isCompared { return "Comparing: \(size(looked))" }
        if differs == 0 { return Self.same }
        return "Will be written: \(bytes(differs)) in \(ticked.count == 1 ? "1 range" : "\(number(UInt64(ticked.count))) ranges")."
    }

    override func start() {
        guard let file else { return }
        write(.loaded) { file.isAsOpened ? nil : ProcessLabLoadMemory.changed }
    }
    override func end() {
        super.end()
        opening?.cancel()
        file = nil
    }
}

extension ProcessLabLoadMemory {
    static func live(_ url: URL, _ lab: ProcessLabModel) -> ProcessLabLoadMemory {
        let model = ProcessLabLoadMemory(lab.session, hand: lab.hand, libraries: { [weak lab] in lab?.libraries }, source: { $0.byteSource.map(ProcessLabBytesSource.init) })
        model.announce = { ProcessListSaver.shared.announce($0) }
        // As it was written into the file.
        model.version = { path in LiveProcessFacts { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }.bundle(around: path).version }
        model.begin(url)
        return model
    }

    /// This kind of file only, and only on a window that is on screen: a sheet would bring it there.
    static func askWhich(_ window: NSWindow?, _ answer: @escaping (URL?) -> Void) {
        guard let window, window.isVisible else { return answer(nil) }
        let panel = NSOpenPanel()
        if let type = UTType(filenameExtension: ProcessLabSaveMemory.fileEnding) { panel.allowedContentTypes = [type] }
        (panel.canChooseDirectories, panel.allowsMultipleSelection, panel.prompt) = (false, false, "Choose")
        panel.beginSheetModal(for: window) { result in answer(result == .OK ? panel.url : nil) }
    }
}
