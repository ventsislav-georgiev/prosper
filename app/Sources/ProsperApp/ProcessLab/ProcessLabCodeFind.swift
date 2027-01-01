import AppKit
import InstructionCore
import InstructionLines
import ProcessMemoryCore

/// #3525: looks for instructions by their text in the code of the opened program, and lists them. It reads as the window of the code does,
/// one piece at a time and after it. What is looked for and what is found is in memory only, and gone with its window.
@MainActor
final class ProcessLabCodeFind: ObservableObject, ProcessLabRowsSource {
    enum Place: CaseIterable {
        case library, here
        var title: String { switch self { case .library: "This Library"; case .here: "From the Top of the View" } }
    }
    private struct Shown: Equatable { let address: String, function: String, code: String }

    static let title = "Find Instructions", menuTitle = "Find Instructions\u{2026}"
    static let hint = "Type an instruction as the code shows it, such as ldr x0, [*]. Several lines are instructions one behind the other.\n* stands for any run, ? for one character, ^ and $ for the start and the end."
    static let ended = "The program has ended. These were found before that.", endedEmpty = "The program has ended."
    static let notYet = "The code window has nothing to look through yet.", noCode = "This library has no code."
    static let nothing = "Nothing was found."
    /// Seconds between two words about the progress.
    private static let beat = 0.1
    private static let mostShown = 200

    /// The window it belongs to.
    private weak var code: ProcessLabCode?
    let locale: Locale
    var text = ""
    @Published var place = Place.library
    @Published private(set) var isRunning = false
    @Published private(set) var words: String?
    @Published private(set) var isWrong = false
    @Published private(set) var isOver = false
    @Published private(set) var rowsTurn = 0
    /// Another number when rows came behind the others, or are called otherwise.
    @Published private(set) var rowsMore = 0
    private(set) var hits: [CodeFindHit] = []
    /// Takes the keys.
    weak var field: NSView?

    private let now: () -> Double, most: Int
    private var walk: CodeFindWalk?, source: (any ProcessLabBytesMemory)?, name = "", isWhole = true
    private var processor = InstructionProcessor.arm64
    private var task: Task<Void, Never>?
    /// Goes up when what runs is no longer wanted.
    private var turn = 0
    private var told = -Double.infinity, shown: [Int: Shown] = [:], isThrough = false

    init(_ code: ProcessLabCode, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }, most: Int = CodeFindWalk.most) {
        (self.code, locale, self.now, self.most) = (code, code.locale, now, most)
        isOver = code.isOld
    }

    // MARK: the search

    /// Its window can be seen. Without it and that of the code nothing is read; then it goes on from there.
    var isVisible = false { didSet { if isVisible != oldValue { look() } } }
    func look() {
        if isVisible || code?.isVisible == true { run() } else { rest() }
    }
    private func rest() {
        task?.cancel()
        task = nil
    }
    private func forget() {
        rest()
        turn += 1
        (walk, source, isRunning) = (nil, nil, false)
    }

    /// Ends the one before.
    func find() {
        let wanted: CodeFindText
        do throws(CodeFindRefusal) { wanted = try CodeFindText(text) } catch { return refuse(CodeWords.refusal(error)) }
        guard let code, !code.isOld else { return refuse(Self.endedEmpty) }
        guard let ground = code.ground else { return refuse(Self.notYet) }
        forget()
        empty()
        (isRunning, isWrong, isOver, told) = (true, false, false, -.infinity)
        say("Reading the list of regions\u{2026}")
        let mine = turn, place = place, most = most
        // Not the task of the reading: covered meanwhile, it still gets its list and then waits.
        Task { [weak self] in
            await self?.code?.calm()
            guard self?.turn == mine else { return }
            let source = ground.source, found = await ByteViewModel.away { await source.regions() }
            guard let self, turn == mine else { return }
            guard let found else { return over() }
            switch Self.plan(place, from: ground.top, ground.kinds, found) {
            case .failure(let why): fail(why.words)
            case .success(let plan):
                let names = ground.names
                (self.source, name, isWhole, processor) = (source, plan.name, found.isWhole, plan.processor)
                let new = CodeFindWalk(wanted, in: plan.ranges, as: plan.processor, shut: plan.shut, most: most) { names.functionStart(after: $0) }
                walk = new
                say(progress(new))
                look()
            }
        }
    }

    struct Plan { let ranges: [ClosedRange<UInt64>], shut: Int, processor: InstructionProcessor, name: String }
    struct Why: Error { let words: String }

    /// Where it looks. Code that belongs to no library: all of its region.
    static func plan(_ place: Place, from top: UInt64, _ kinds: ProcessLabCodeKinds, _ regions: ByteRegions) -> Result<Plan, Why> {
        let memory = ProcessLabCodeMemory()
        memory.regions = regions
        guard let region = memory.region(at: top) else { return .failure(Why(words: "The memory at the top of the view cannot be read.")) }
        guard case .known(let processor) = kinds.kind(at: top, in: region) else { return .failure(Why(words: ProcessLabCode.untold)) }
        var wanted = [place == .here ? top...region.upperBound : region], name = place == .here ? "the rest of the region" : "the region"
        if place == .library, let module = kinds.modules?.module(at: top) {
            wanted = module.segments.flatMap(\.sections).filter { $0.isCode && $0.size > 0 }.map { $0.address...$0.address + min($0.size - 1, .max - $0.address) }
            name = ProcessLabFiles.cut(ProgramNamesWords.name(module))
            if wanted.isEmpty { return .failure(Why(words: noCode)) }
        }
        let readable = regions.all.filter { $0.protection & 1 != 0 }.map { $0.memory.start...$0.memory.start + ($0.memory.size - 1) }
        let (ranges, shut) = CodeFindWalk.ranges(wanted, readable: readable)
        return .success(Plan(ranges: ranges, shut: shut, processor: processor, name: name))
    }

    func stop() {
        guard isRunning else { return }
        let walk = walk
        forget()
        finish(walk.map { "Stopped after \(size($0.done)) of \(size($0.all)) of \(name)." } ?? "Stopped.", walk)
    }

    /// One piece after the other, each read and looked through off the main thread. A piece counts once its answer is there, so one that
    /// was given up is read again.
    private func run() {
        guard isRunning, task == nil, walk != nil else { return }
        let mine = turn
        task = Task { [weak self] in
            while let self, turn == mine, !Task.isCancelled, let source, let walk {
                guard let range = walk.next else { return end(walk) }
                await code?.calm()
                guard turn == mine, !Task.isCancelled else { return }
                let answer = await ByteViewModel.away { await Self.piece(range, walk, source) }
                guard turn == mine, !Task.isCancelled else { return }
                guard let answer else { return over() }
                self.walk = answer.walk
                hits += answer.found
                tell(answer.walk)
            }
        }
    }

    /// Nil: the program is gone, or nobody waits any more.
    nonisolated private static func piece(_ range: ClosedRange<UInt64>, _ walk: CodeFindWalk, _ source: any ProcessLabBytesMemory) async -> (walk: CodeFindWalk, found: [CodeFindHit])? {
        let spots = ProcessLabBytesSource.spots(range, page: 4_096)
        guard let values = await source.values(spots), !Task.isCancelled else { return nil }
        var walk = walk
        guard let found = walk.take(zip(spots, values).map { ($0.count, $1) }, stop: { Task.isCancelled }) else { return nil }
        return (walk, found)
    }

    private func end(_ walk: CodeFindWalk) {
        forget()
        isThrough = true
        finish(walk.isFull ? "Stopped: there are more than \(number(most)). Type more of the instruction." : "All of \(name) was looked through.", walk)
    }
    private func finish(_ text: String, _ walk: CodeFindWalk?) {
        say(([text] + more(walk)).joined(separator: " "))
        rowsMore += 1
    }
    private func more(_ walk: CodeFindWalk?) -> [String] {
        guard let walk else { return [] }
        return (walk.unread > 0 ? [walk.unread == 1 ? "1 part could not be read." : "\(number(walk.unread)) parts could not be read."] : [])
            + (isWhole ? [] : ["The list of regions is not whole: there may be more."])
    }
    private func tell(_ walk: CodeFindWalk) {
        guard now() - told >= Self.beat else { return }
        told = now()
        say(progress(walk))
        rowsMore += 1
    }
    private func progress(_ walk: CodeFindWalk) -> String { (["Looked through \(size(walk.done)) of \(size(walk.all)) of \(name)."] + more(walk)).joined(separator: " ") }
    private func say(_ text: String) {
        if words != text { words = text }
        if isWrong { isWrong = false }
    }

    /// What is in the list stays; what runs ends, or its next word would stand over this one.
    private func refuse(_ why: String) {
        if isRunning { stop() }
        (words, isWrong) = (why, true)
    }
    private func fail(_ why: String) {
        forget()
        (words, isWrong) = (why, true)
    }

    /// The program has ended. The rows stay.
    func over() {
        let walk = walk, wasRunning = isRunning
        forget()
        isOver = true
        if wasRunning || !hits.isEmpty { finish(hits.isEmpty ? Self.endedEmpty : Self.ended, walk) }
    }
    /// Another program, or none.
    func clear() {
        forget()
        empty()
        (words, isWrong, isOver) = (nil, false, false)
    }
    private func empty() {
        (hits, shown, isThrough) = ([], [:], false)
        rowsTurn += 1
    }

    /// For the rows: nothing is on its way.
    var isIdle: Bool { !isRunning }

    /// Back and forward of the window of the code.
    func key(_ event: NSEvent) -> Bool {
        guard ProcessNSTableView.isCommand("[", event) || ProcessNSTableView.isCommand("]", event) else { return false }
        return code?.key(event) ?? false
    }

    // MARK: words

    private func size(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale)) }
    private func number(_ number: Int) -> String { number.formatted(.number.locale(locale)) }
    var countWords: String { rowsTurn == 0 || hits.isEmpty ? "" : "\(number(hits.count)) found" }
    /// In place of the rows.
    var instead: String? {
        guard hits.isEmpty else { return nil }
        if isRunning { return "Looking\u{2026}" }
        return isThrough ? Self.nothing : Self.hint
    }

    // MARK: ProcessLabRowsSource

    var rowsVoice: String { "Found instructions" }
    var rowColumns: [ProcessLabRowsColumn] {
        [ProcessLabRowsColumn(id: "address", title: "Address", hint: "As the code window shows addresses", least: 90, usual: 150),
         ProcessLabRowsColumn(id: "function", title: "Function", hint: "The function it lies in, as far as names are known", least: 80, usual: 150),
         ProcessLabRowsColumn(id: "code", title: "Instruction", hint: "What was found; several are parted by a bar", least: 140, usual: 280, isWide: true)]
    }
    var rowCount: Int { hits.count }
    var rowSort: (column: String, isUp: Bool)? { nil }
    func clickRowColumn(_ column: String) {}

    private func make(_ hit: CodeFindHit) -> Shown {
        Shown(address: code?.text(of: hit.address) ?? PlaceText.hex(hit.address), function: code?.functionName(at: hit.address) ?? "",
              code: hit.lines(as: processor).map(\.text).joined(separator: " | "))
    }
    private func shown(_ row: Int) -> Shown? {
        if let old = shown[row] { return old }
        guard hits.indices.contains(row) else { return nil }
        if shown.count >= Self.mostShown { shown = [:] }
        let new = make(hits[row])
        shown[row] = new
        return new
    }
    /// Names came, or addresses are shown otherwise.
    func renew() {
        var new: [Int: Shown] = [:]
        for row in shown.keys where hits.indices.contains(row) { new[row] = make(hits[row]) }
        guard new != shown else { return }
        shown = new
        rowsMore += 1
    }

    func rowText(_ row: Int, _ column: String) -> ProcessLabHitCell.Text {
        guard let one = shown(row) else { return .init(text: KeptTableWords.unknown, isDim: true) }
        return .init(text: column == "address" ? one.address : column == "function" ? one.function : one.code)
    }
    func rowSpoken(_ row: Int) -> String {
        shown(row).map { [$0.code, "at " + $0.address, $0.function.isEmpty ? nil : "in " + $0.function].compactMap { $0 }.joined(separator: ", ") } ?? ""
    }
    /// It goes there in the window of the code, whose Back comes back.
    func openRow(_ row: Int) -> Bool {
        guard let code, hits.indices.contains(row) else { return false }
        guard !isOver, !code.isOld else {
            (words, isWrong) = (Self.ended, true)
            return false
        }
        code.show(hits[row].address)
        code.raise()
        return true
    }
    func copyRows(_ rows: IndexSet) { copy(rows, .bytesAndInstructions) }
    func copy(_ rows: IndexSet, _ form: CodeCopy.Form) {
        let some = rows.filter(hits.indices.contains)
        guard !some.isEmpty else { return }
        guard some.reduce(0, { $0 + (form == .addresses ? 1 : hits[$1].count) }) <= CodeLimits.linesCopied else {
            return (words, isWrong) = (CodeWords.refusal(.tooManyLines(CodeLimits.linesCopied), locale: locale), true)
        }
        let lines = some.flatMap { row in
            let all = hits[row].lines(as: processor)
            return form == .addresses ? Array(all.prefix(1)) : all
        }
        code?.put(CodeCopy.text(lines, as: form))
    }
    func rowMenu(_ rows: IndexSet, present: @escaping (NSWindow) -> Void) -> [NSMenuItem] {
        let one = rows.count == 1 ? rows.first : nil, at = one.flatMap { hits.indices.contains($0) ? hits[$0].address : nil }
        func item(_ title: String, _ isOn: Bool, _ hint: String? = nil, _ run: @escaping () -> Void) -> NSMenuItem {
            let item = ProcessMenuItem(title: title, run: run)
            (item.isEnabled, item.toolTip) = (isOn, hint)
            return item
        }
        let go = item("Go There", at != nil && !isOver, "Shows it in the code window (also a double click or Return)") { [weak self] in if let one { _ = self?.openRow(one) } }
        let copies = ProcessLabCodeMenu.forms.map { form, title in
            item(form == .addresses && rows.count == 1 ? "Copy Address" : title, !rows.isEmpty) { [weak self] in self?.copy(rows, form) }
        }
        let canName = code?.nameSheet != nil && !isOver
        return [go] + copies + [processLabNameItem(at, isOn: canName) { [weak self] in
            self?.code?.raise()
            self?.code?.nameSheet?($0)
        }]
    }
}
