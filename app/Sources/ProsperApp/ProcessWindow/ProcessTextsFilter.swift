import AppKit
import ProcessMemoryCore

/// #3566: which of some texts fit. Away from the main thread.
enum ProcessTextsCheck {
    struct Part: Sendable {
        var fitting: [ProcessTextsPlace] = []
        /// So many of the first ones are done; `slow` of them took too long and are left out.
        var looked = 0, slow = 0
    }
    /// Processor time for one text, not time on the clock: a busy Mac makes none late.
    static let limit: UInt64 = 50_000_000
    /// After so much it says how far it is, in the middle of a page too.
    static let turn: UInt64 = 100_000_000

    /// It ends within one text when its task is cancelled. At least one text is looked at otherwise.
    static func look(_ texts: ArraySlice<MemoryText>, _ matcher: RowMatcher, room: Int, limit: UInt64) -> Part {
        func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        let start = now()
        var part = Part()
        for one in texts {
            if let text = one.text {
                let began = now(), fits = matcher.fits(text) { Task.isCancelled || now() - began > limit }
                if Task.isCancelled { break }
                if fits == true { part.fitting.append(ProcessTextsPlace(one)) }
                if fits == nil { part.slow += 1 }
            }
            part.looked += 1
            if part.fitting.count >= room || now() - start > turn { break }
        }
        return part
    }
}

/// #3566: what the window with the filtered texts shows: where the texts lie that fitted, by address, so they need the look no more that
/// found them. It has no text but those of the rows on screen and some around them, and forgets what was typed when it is done.
@MainActor
final class ProcessTextsFilter: ProcessTextsRows {
    enum End: Equatable {
        case done, stopped, full
        case gone(ProcessTextsModel.Gone)
        case lost(String)
        /// The access ended before it was done.
        case cutOff
    }
    enum State: Equatable { case filtering(Int), ended(End) }
    static let most = 100_000
    static let looksAt = "Each text is looked at as it is now, and only its first 1,024 bytes."
    static let filtering = "Filtering\u{2026}", stillFilters = "Wait for the end of the filter, or stop it.", noTexts = "There is no text to filter."

    @Published private(set) var state = State.filtering(0)
    private var from: ProcessTextsSource?, matcher: RowMatcher?
    private let all: Int, look: UInt32?, limit: UInt64
    private var found: [ProcessTextsPlace] = [], looked = 0, slow = 0, opening: UInt32 = 0
    private var work: Task<Void, Never>?

    init(_ program: ProcessLabChoice, line: ProcessBytesLine, _ source: ProcessTextsSource, _ matcher: RowMatcher, limit: UInt64 = ProcessTextsCheck.limit,
         now: @escaping () -> Date = Date.init, locale: Locale = .current) {
        (from, self.matcher, all, look, self.limit) = (source, matcher, source.all, source.look, limit)
        super.init(program, line: line, now: now, locale: locale)
    }
    deinit { work?.cancel() }

    // MARK: the states

    /// Also when it was asked for from another window. The rows on screen are read once more; a filter that was cut off stays so.
    override func opened() {
        opening &+= 1
        number = opening
        if rowCount > 0 { readAgain() }
    }
    override func cutOff() { finish(.cutOff) }
    /// The window is closed.
    override func stop() {
        endWork()
        super.stop()
    }

    // MARK: the filter

    var isFiltering: Bool { work != nil }
    override var isRunning: Bool { isFiltering }

    /// Once, when the window is there.
    func begin() {
        guard phase == .open, let source = from, let matcher else { return }
        from = nil
        self.matcher = nil
        work = Task { [weak self, limit] in
            let isWanted: @MainActor () -> Bool = { [weak self] in self?.isFiltering == true }
            while let at = self?.looked, at < source.all {
                let answer = await source.page(at, isWanted)
                guard isWanted() else { return }
                var texts: ArraySlice<MemoryText> = []
                switch answer {
                case .success(let some): texts = some[...]
                case .failure(.over): self?.finish(.cutOff)
                case .failure(let no): self?.finish(.lost(no.words ?? Self.lost))
                }
                guard isWanted(), !texts.isEmpty else { break }
                while let room = self?.room, !texts.isEmpty {
                    let some = texts, part = await ByteViewModel.away { ProcessTextsCheck.look(some, matcher, room: room, limit: limit) }
                    // Stopped, or cut off: a late answer is nobody's.
                    guard isWanted() else { return }
                    texts = texts.dropFirst(part.looked)
                    self?.take(part)
                    guard isWanted() else { return }
                }
            }
            self?.finish(.done)
        }
    }
    private var room: Int { Self.most - found.count }

    private func take(_ part: ProcessTextsCheck.Part) {
        found += part.fitting
        (looked, slow) = (looked + part.looked, slow + part.slow)
        if room <= 0 { return finish(looked < all ? .full : .done) }
        if isVisible { state = .filtering(looked) }
    }

    /// What was found until then stays. Only the first end counts.
    private func finish(_ end: End) {
        guard isFiltering else { return }
        endWork()
        state = .ended(end)
        rowsTurn += 1
        say(instead ?? [countWords, under].compactMap { $0 }.joined(separator: ". "))
    }
    private func endWork() {
        work?.cancel()
        work = nil
    }
    func stopFiltering() { finish(.stopped) }
    /// The texts of a look are not there any more.
    func gone(_ number: UInt32, _ why: ProcessTextsModel.Gone) { if look == number { finish(.gone(why)) } }

    override func appeared() { if isFiltering { state = .filtering(looked) } }

    // MARK: a filter of it

    override var source: ProcessTextsSource? {
        guard whyNoFilter == nil else { return nil }
        let line = line, program = program, list = found
        return ProcessTextsSource(all: list.count, look: nil) { from, isWanted in await Self.texts(line, program, list.dropFirst(from), isWanted) }
    }
    override var whyNoFilter: String? { isFiltering ? Self.stillFilters : rowCount == 0 ? Self.noTexts : super.whyNoFilter }

    // MARK: words

    override var done: Double? { isFiltering && all > 0 ? min(1, Double(looked) / Double(all)) : nil }
    override var countWords: String {
        switch state {
        case .filtering(let looked): "\(number(looked)) of \(texts(all))"
        case .ended: texts(found.count)
        }
    }
    private var slowWords: String? { slow == 0 ? nil : "\(texts(slow)) took too long to check." }
    private var endWords: String? {
        guard case .ended(let end) = state else { return nil }
        return switch end {
        case .done: nil
        case .stopped: found.isEmpty ? "Stopped. No text that fits was found until then." : "Stopped. These are the texts found until then."
        case .full: "Stopped at \(number(Self.most)) results."
        case .gone(.again): "The filter ended early: the texts were looked for again."
        case .gone(.closed): "The filter ended early: the window with the texts was closed."
        case .gone(.lost): "The filter ended early: the texts could not be read any more."
        case .lost(let why): "The filter ended early. \(why)"
        case .cutOff: "The access ended before the filter was done."
        }
    }
    override var under: String? {
        let all = [rowCount > 0 ? endWords : nil, instead == nil || isFiltering ? slowWords : nil].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }
    override var instead: String? {
        switch state {
        case .filtering: Self.filtering
        case .ended(let end): found.isEmpty ? [end == .done ? "No text fits." : nil, endWords, slowWords].compactMap { $0 }.joined(separator: " ") : nil
        }
    }

    // MARK: the rows

    override var rowsVoice: String { "Filtered texts" }
    override var rowCount: Int { if case .ended = state { found.count } else { 0 } }
    override func part(_ mine: UInt32, _ wanted: Range<Int>, _ isWanted: @escaping @MainActor () -> Bool) async -> Result<[MemoryText], MemoryNo> {
        await Self.texts(line, program, found[wanted.clamped(to: 0..<found.count)], isWanted)
    }

    // MARK: keys

    /// The rows on screen once more; after the end of the access it asks the person again.
    func refresh() {
        switch phase {
        case .asking: break
        case .open: if rowCount > 0 { readAgain() }
        case .over: askAgain()
        }
    }
    override func key(_ event: NSEvent) -> Bool { takes("f", event, askFilter) || takes("r", event, refresh) }
}
