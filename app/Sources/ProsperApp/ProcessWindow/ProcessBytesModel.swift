import AppKit
import ProcessMemoryCore
import ProsperEngineKernel
import StatsCore

/// #3562: one question of all windows at a time. The tool takes seven at once and says "busy" to more, and then a page that can be read
/// would stand there as one that cannot. Each question takes the reader anew and nobody holds it: after the end there is none.
@MainActor
final class ProcessBytesLine {
    private let desk: ProcessMemoryDesk
    private var last: Task<Void, Never>?
    init(_ desk: ProcessMemoryDesk) { self.desk = desk }

    func ask(_ spots: [MemorySpot], of program: ProcessLabChoice) async -> Result<MemoryAnswer, MemoryNo> {
        await ask(of: program) { $0.values(spots, $1) }
    }

    typealias Question = @Sendable (MemoryReading, @escaping MemoryReading.Answer) -> Void
    /// `isWanted`: asked when its turn has come.
    func ask(of program: ProcessLabChoice, isWanted: @escaping @MainActor () -> Bool = { true }, _ question: @escaping Question) async -> Result<MemoryAnswer, MemoryNo> {
        let before = last
        let task = Task { [weak self] () -> Result<MemoryAnswer, MemoryNo> in
            await before?.value
            // #3563: nobody waits for it any more: it is not asked.
            if Task.isCancelled { return .failure(.over) }
            guard isWanted(), let reading = self?.reading(of: program) else { return .failure(.over) }
            return await withCheckedContinuation { done in question(reading) { done.resume(returning: $0) } }
        }
        last = Task { _ = await task.value }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// #3565: at once, past the questions that wait: a look for texts begins and stops when the person says so.
    func askNow(of program: ProcessLabChoice, _ question: Question, _ answer: @escaping @MainActor (Result<MemoryAnswer, MemoryNo>) -> Void) {
        guard let reading = reading(of: program) else { return answer(.failure(.over)) }
        question(reading) { reply in DispatchQueue.main.async { MainActor.assumeIsolated { answer(reply) } } }
    }

    /// Another program can be open by now.
    private func reading(of program: ProcessLabChoice) -> MemoryReading? {
        guard desk.program?.isSame(program) == true, let reading = desk.reading else { return nil }
        return reading
    }
}

extension ProcessLabChoice {
    /// As the desk takes it. What its bundle says can come later.
    func isSame(_ other: Self) -> Bool { id == other.id && path == other.path }
}

/// The bytes of one program, a hole for each page that cannot be read. nil: nothing may be read any more.
struct ProcessBytesSource: ProcessLabBytesMemory {
    let line: ProcessBytesLine, program: ProcessLabChoice

    /// The map is the kernel's and needs no tool (ProcessMemoryReader.map).
    func regions() async -> ByteRegions? { nil }
    func values(_ spots: [MemorySpot]) async -> [[UInt8]?]? {
        switch await line.ask(spots, of: program) {
        case .success(.values(let values)) where values.count == spots.count: values
        case .failure(.over): nil
        default: [[UInt8]?](repeating: nil, count: spots.count)
        }
    }
}

/// #3562: what one window with bytes shows: a region of a program, how the question stands, and the ways to another place. It asks for
/// nothing by itself: the person opens it, scrolls, refreshes or asks again. After the end of the access it keeps what it has, as old.
@MainActor
final class ProcessBytesModel: ObservableObject {
    enum Phase: Equatable { case asking, open, over(String) }
    struct Note: Equatable {
        let text: String
        /// A region to go to.
        var next: UInt64?
    }
    typealias Region = StatsCore.MemoryRegion
    static let noAddress = "This is no address.", nothing = "Nothing is here.", isGone = "This region is not there any more.", mostPlaces = 100
    static let isOld = "Prosper does not read this program any more. Ask again to go to another region."
    static let asks = "Prosper asks you in a window of its own whether it may read this program."

    let program: ProcessLabChoice, source: ProcessBytesSource
    /// The kernel's list of now.
    let readMap: @Sendable () async -> MemoryMapReading?, now: () -> Date, locale: Locale

    @Published private(set) var phase = Phase.asking
    @Published private(set) var region: Region
    /// nil: the region is gone.
    @Published private(set) var view: ByteViewModel?
    /// Of the bytes that are shown. nil: none were read.
    @Published private(set) var readAt: Date?
    /// Of all that was read last, nothing could be.
    @Published private(set) var isBlind = false
    @Published private(set) var note: Note?
    @Published var typed = ""
    @Published private(set) var back: [UInt64] = []
    @Published private(set) var forward: [UInt64] = []
    private(set) var map: MemoryMapReading
    private var refreshing: Task<Void, Never>?, isRefreshing = false

    /// By the person: asks again. The answer: why not.
    var onAsk: () -> String? = { nil }
    var onCancel: () -> Void = {}
    /// #3563: asks about a file for `rangeToSave`.
    var onSave: () -> Void = {}
    /// #3566: opens the window with the texts of this program. The answer: why not.
    var onTexts: () -> String? = { nil }
    weak var field: NSTextField?
    var say: (String) -> Void = {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    init(_ program: ProcessLabChoice, _ region: Region, in map: MemoryMapReading, source: ProcessBytesSource, readMap: @escaping @Sendable () async -> MemoryMapReading?,
         now: @escaping () -> Date = Date.init, locale: Locale = .current) {
        (self.program, self.region, self.map, self.source, self.readMap, self.now, self.locale) = (program, region, map, source, readMap, now, locale)
        show(region)
    }
    deinit { refreshing?.cancel() }

    var title: String {
        let name = ProcessText.shown(program.name)
        return "Memory of \(name.isEmpty ? "a program" : name)"
    }
    func shows(_ address: UInt64) -> Bool { view?.span.contains(address) == true }
    /// #3563: what is chosen, else the whole region. One number of the view is the place where a click or Go To led, not a piece. nil: nothing can be read now.
    var rangeToSave: ClosedRange<UInt64>? {
        guard phase == .open, let view else { return nil }
        guard let chosen = view.selection, chosen.anchor != chosen.head else { return view.span }
        return chosen.range
    }
    func save() { if rangeToSave != nil { onSave() } }

    // MARK: the states

    func take(_ state: ProcessMemoryDesk.State) {
        switch state {
        case .asking: phase = .asking
        case .open:
            guard phase != .open else { return }
            (phase, note) = (.open, nil)
            renew()
        case .over(let reason): end(reason.sentence)
        case .closed: if phase == .asking || phase == .open { end("Access to this program has ended.") }
        }
    }
    private func end(_ why: String) {
        phase = .over(why)
        stopRenewing()
        view?.rest()
    }
    /// The window is closed.
    func stop() {
        stopRenewing()
        view?.end()
    }
    private func stopRenewing() {
        refreshing?.cancel()
        (refreshing, isRefreshing) = (nil, false)
    }

    func askAgain() {
        guard case .over = phase else { return }
        note = onAsk().map { Note(text: $0) }
    }

    /// What stands there is of then.
    var old: String? {
        guard case .over(let why) = phase else { return nil }
        return readAt.map { "Old bytes, read on \($0.formatted(Date.FormatStyle(locale: locale).day().month().hour().minute().second())). \(why)" } ?? why
    }
    /// In place of the bytes.
    var instead: String? {
        if view == nil { return Self.isGone }
        if readAt != nil || phase == .open { return nil }
        return phase == .asking ? "Nothing is read before you say yes." : "Nothing of this region was read."
    }
    var readWords: String { readAt.map { "Read at \($0.formatted(Date.FormatStyle(locale: locale).hour().minute().second()))" } ?? "Not read yet" }
    var line: String { ProcessMemoryLine(region: region, page: MemoryMapReading.kernelPage).spoken }

    // MARK: Refresh

    /// After the end it asks the person again.
    func refresh() {
        switch phase {
        case .asking: break
        case .open: renew()
        case .over: askAgain()
        }
    }

    /// First the map, then what is on screen. One at a time.
    private func renew() {
        guard !isRefreshing else { return }
        isRefreshing = true
        let readMap = readMap
        refreshing = Task { [weak self] in
            let new = await readMap()
            guard let self, !Task.isCancelled else { return }
            refreshing = nil
            take(new)
        }
    }
    private func take(_ new: MemoryMapReading?) {
        // Not read: what was known goes on, and the tool says whether the program has ended.
        if let new {
            map = new
            guard let found = Self.region(at: region.address, in: new) ?? view.flatMap({ Self.region(at: $0.place.top, in: new) }) else {
                // A list that broke off says nothing of what comes after it.
                if !new.isWhole, new.regions.last.map({ $0.address < region.address }) != false { return read() }
                isRefreshing = false
                view?.end()
                (view, readAt, isBlind) = (nil, nil, false)
                return say(Self.isGone)
            }
            region = found
            if let view { view.resize(to: Self.span(found)) } else { show(found) }
        }
        read()
    }
    private func read() { if let view { view.refresh() } else { isRefreshing = false } }

    private func show(_ new: Region) {
        let before = view, view = ByteViewModel(span: Self.span(new), source: source, way: before?.way ?? .hex1, locale: locale)
        if let before {
            (view.code, view.length, view.group) = (before.code, before.length, before.group)
            if before.start != nil { view.start = view.span.lowerBound }
        }
        view.isUnseen = { OutsideText.isUnseen($0) }
        view.onRead = { [weak self, weak view] in if let self, let view, self.view === view { hasRead(view) } }
        if phase != .open { view.rest() }
        before?.end()
        (region, readAt, isBlind) = (new, nil, false)
        self.view = view
    }
    private func hasRead(_ view: ByteViewModel) {
        readAt = now()
        isBlind = !view.seen.bytes.isEmpty && view.seen.bytes.allSatisfy { $0 == nil }
        if isRefreshing {
            isRefreshing = false
            say("Read again")
        }
    }
    var blindWords: String? {
        guard isBlind, let view else { return nil }
        return view.seen.covers(view.span) ? "None of this region can be read now." : "Nothing of this part can be read now."
    }

    // MARK: places

    /// Hex, with or without "0x"; with "#" decimal. nil: no address.
    static func address(_ text: String) -> UInt64? {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { return number(text.dropFirst(), 10) }
        return number(text.lowercased().hasPrefix("0x") ? text.dropFirst(2) : text[...], 16)
    }
    /// A sign in front would be taken too.
    private static func number(_ digits: Substring, _ radix: Int) -> UInt64? {
        digits.utf8.first.map { $0 != UInt8(ascii: "+") && $0 != UInt8(ascii: "-") } == true ? UInt64(digits, radix: radix) : nil
    }

    private static func span(_ region: Region) -> ClosedRange<UInt64> {
        region.address...region.address + min(max(region.size, 1) - 1, .max - region.address)
    }
    /// A reserved range has no memory: nothing is there.
    static func region(at address: UInt64, in map: MemoryMapReading) -> Region? {
        map.regions.first { $0.address <= address && address - $0.address < $0.size && $0.use != .reserved }
    }

    func goTyped() {
        guard let address = Self.address(typed) else { return tell(Note(text: Self.noAddress)) }
        go(to: address)
    }
    /// The button beside "Nothing is here."
    func goNext() { if let next = note?.next { go(to: next) } }

    func go(to address: UInt64) { go(to: address...address) }
    /// Chooses these bytes, as far as they lie in the region of the first one.
    func go(to range: ClosedRange<UInt64>) {
        let from = view?.place.top
        guard arrive(at: range.lowerBound), let view else { return }
        if let from { back = (back + [from]).suffix(Self.mostPlaces) }
        forward = []
        view.go(to: range.clamped(to: view.span))
        focusBytes()
    }
    func goBack() { step(\.back, \.forward) }
    func goForward() { step(\.forward, \.back) }
    private func step(_ from: ReferenceWritableKeyPath<ProcessBytesModel, [UInt64]>, _ to: ReferenceWritableKeyPath<ProcessBytesModel, [UInt64]>) {
        guard let address = self[keyPath: from].last, case let here = view?.place.top, arrive(at: address) else { return }
        self[keyPath: from].removeLast()
        if let here { self[keyPath: to].append(here) }
        view?.go(to: ByteViewModel.Place(top: address, selection: nil))
    }

    /// Shows the region of this address, or says why not.
    private func arrive(at address: UInt64) -> Bool {
        note = nil
        if shows(address) { return true }
        guard let found = Self.region(at: address, in: map) else {
            if let next = map.regions.first(where: { $0.address > address && $0.use != .reserved })?.address {
                tell(Note(text: "\(Self.nothing) The next region begins at \(ProcessMemoryLine.hex(next)).", next: next))
            } else {
                tell(Note(text: map.isWhole ? "\(Self.nothing) No region comes after it." : "Prosper does not know what is here: the list of regions ends before it."))
            }
            return false
        }
        // The old bytes would go for a region that cannot be read.
        guard phase == .open else {
            tell(Note(text: Self.isOld))
            return false
        }
        show(found)
        return true
    }
    private func tell(_ new: Note) {
        note = new
        say(new.text)
    }

    func findTexts() { note = onTexts().map { Note(text: $0) } }

    // MARK: keys

    /// The first Escape empties the field, the next one leaves it.
    func escapeField() {
        note = nil
        if typed.isEmpty { focusBytes() } else { typed = "" }
    }
    /// After the view has taken over another region.
    private func focusBytes() { DispatchQueue.main.async { [weak self] in self?.view?.takeKeys() } }

    /// false: it is for somebody else.
    func key(_ event: NSEvent) -> Bool {
        func takes(_ letter: String, _ run: () -> Void) -> Bool {
            guard ProcessNSTableView.isCommand(letter, event) else { return false }
            if !event.isARepeat { run() }
            return true
        }
        return takes("l") { if let field { field.window?.makeFirstResponder(field) } } || takes("r", refresh) || takes("s", save) || takes("[", goBack) || takes("]", goForward)
    }
}
