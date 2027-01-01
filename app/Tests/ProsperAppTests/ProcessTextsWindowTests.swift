import AppKit
import ProsperClipboard
import ProsperCore
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import StatsCore

/// A made-up tool: text `n` lies at 0x10000 + 0x40 * n and says "text n", or what the row gave. It answers at once, or when it is let go.
final class TextsTool: MemoryTool, @unchecked Sendable {
    typealias Answer = @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void
    private let lock = NSLock()
    private var asked: [MemoryAsk] = [], held: [() -> Void] = [], holds = false, own: [Int: MemoryText] = [:], no: MemoryNo?, words: [String] = [], total = 0, most = 200, lives = false, where_: DispatchQueue?
    let news: @Sendable (MemoryNews) -> Void
    init(_ news: @escaping @Sendable (MemoryNews) -> Void) { self.news = news }

    var questions: [MemoryAsk] { lock.withLock { asked } }
    var wishes: [MemoryTextsWish] { questions.compactMap { if case .findTexts(let wish) = $0 { wish } else { nil } } }
    var pages: [Range<Int>] { questions.compactMap { if case .texts(_, let from, let count) = $0 { from..<from + count } else { nil } } }
    var stops: [Bool] { questions.compactMap { if case .stopTexts(let keeps) = $0 { keeps } else { nil } } }
    var said: [String] { lock.withLock { words } }
    var waiting: Int { lock.withLock { held.count } }
    var count: Int { get { lock.withLock { total } } set { lock.withLock { total = newValue } } }
    /// Of one answer.
    var mostRows: Int { get { lock.withLock { most } } set { lock.withLock { most = newValue } } }
    /// Instead of any answer.
    var refuses: MemoryNo? { get { lock.withLock { no } } set { lock.withLock { no = newValue } } }
    /// #3566: at the address of a text lie its bytes, for a question by address too.
    var hasMemory: Bool { get { lock.withLock { lives } } set { lock.withLock { lives = newValue } } }
    /// #3566: it answers there, as the real one does, and not on the thread that asks.
    var queue: DispatchQueue? { get { lock.withLock { where_ } } set { lock.withLock { where_ = newValue } } }
    func put(_ text: MemoryText, at place: Int) { lock.withLock { own[place] = text } }
    func hold() { lock.withLock { holds = true } }
    func go() { lock.withLock { holds = false; defer { held = [] }; return held }.forEach { $0() } }

    /// #3566: what waits is answered, and the next one waits again.
    func step() { lock.withLock { defer { held = [] }; return held }.forEach { $0() } }

    func start() { lock.withLock { words.append("start") } }
    func stop() { lock.withLock { words.append("stop") } }
    func cancel(set: Int?) { lock.withLock { words.append("cancel") } }
    func ask(_ question: MemoryAsk, _ answer: @escaping Answer) {
        let isHeld = lock.withLock {
            asked.append(question)
            if holds { held.append { [self] in reply(question, answer) } }
            return holds
        }
        if isHeld { return }
        if let queue { queue.async { [self] in reply(question, answer) } } else { reply(question, answer) }
    }
    private func bytes(_ spot: MemorySpot) -> [UInt8]? {
        let place = Int((spot.address - 0x10000) / 0x40)
        switch (own[place] ?? made(place, "text \(place)")).now {
        case .text(let bytes): return bytes.count >= spot.count ? Array(bytes.prefix(spot.count)) : bytes + [UInt8](repeating: 0x61, count: spot.count - bytes.count)
        case .noText: return [UInt8](repeating: 1, count: spot.count)
        case .unreadable: return nil
        }
    }
    private func reply(_ question: MemoryAsk, _ answer: Answer) {
        if let refuses { return answer(.failure(refuses)) }
        switch question {
        case .findTexts: answer(.success(.started))
        case .stopTexts: answer(.success(.heard))
        case .values(let spots) where hasMemory: answer(.success(.values(lock.withLock { spots.map(bytes) })))
        case .values(let spots): answer(.success(.values(spots.map { [UInt8](repeating: 0x61, count: $0.count) })))
        case .texts(let number, let from, let count):
            // Fewer than were asked for: the rest is asked for behind them.
            let rows = lock.withLock { (from..<max(from, min(total, from + min(count, most)))).map { own[$0] ?? made($0, "text \($0)") } }
            answer(.success(.texts(MemoryTextsPage(number: number, count: self.count, rows: rows))))
        default: answer(.failure(.busy))
        }
    }
}

private func made(_ place: Int, _ text: String, length: Int? = nil, form: TextForm = .utf8) -> MemoryText {
    let bytes = form == .utf8 ? Array(text.utf8) : text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    return MemoryText(address: 0x10000 + 0x40 * UInt64(place), length: UInt32(length ?? bytes.count), form: form, now: .text(bytes))
}

/// #3565: the window with the texts in the memory of a program. The tool and what it finds are made up; no window is shown, no program is read.
@MainActor
final class ProcessTextsWindowTests: XCTestCase {
    @MainActor final class Rig {
        var tools: [TextsTool] = [], takers: [@MainActor () -> Void] = [], ends: [@MainActor () -> Void] = [], presented: [NSWindow] = [], covered = false
        let desk = ProcessMemoryDesk(), bytes: ProcessBytesWindows, texts: ProcessTextsWindows
        var map = MemoryMapReading([ProcessTextsWindowTests.heap, ProcessTextsWindowTests.stack])
        init() {
            bytes = ProcessBytesWindows(desk)
            texts = ProcessTextsWindows(bytes)
            ProcessTextsWindowTests.still(bytes, texts)
            bytes.present = { [unowned self] in presented.append($0) }
            texts.present = { [unowned self] in presented.append($0) }
            texts.isCovered = { [unowned self] _ in covered }
            desk.use(.init(make: { [unowned self] _, news, taken in
                var tool: TextsTool?
                let reading = MemoryReading(news: news) { news in
                    let made = TextsTool(news)
                    tool = made
                    return made
                }
                guard let reading, let tool else { return nil }
                tools.append(tool)
                takers.append(taken)
                return ProcessMemoryAccess(reading: reading, start: { tool.start() }, stop: { tool.stop() })
            }, watch: { [unowned self] in ends.append($0); return NSObject() }), isOffered: true, isOn: true)
            desk.isLive = true
            (bytes.extLive, texts.extLive) = (true, true)
        }
        func open(_ program: ProcessLabChoice = LabSessionRig.program(7)) -> String? {
            let map = map
            return texts.open(program, readMap: { map })
        }
        func model(_ place: Int = 0) throws -> ProcessTextsModel { try XCTUnwrap(texts.windows.dropFirst(place).first?.model) }
        func window(_ place: Int = 0) throws -> NSWindow { try XCTUnwrap(texts.windows.dropFirst(place).first?.window) }
        func tool() throws -> TextsTool { try XCTUnwrap(tools.last) }
        func say(_ news: MemoryNews) async {
            tools.last?.news(news)
            await settle()
        }
        func cover(_ new: Bool) async {
            covered = new
            for window in texts.windows.map(\.window) + texts.filtered.map(\.window) { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window) }
            await settle()
        }
        /// As long as anything comes of it.
        func settle() async {
            for _ in 0..<5 {
                for window in texts.windows.map(\.window) + texts.filtered.map(\.window) + bytes.windows.map(\.window) { window.contentView?.layoutSubtreeIfNeeded() }
                for _ in 0..<5 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
            }
        }
        func found(_ count: Int, _ end: MemoryTextsFound.End = .done) async throws {
            let tool = try tool(), number = try XCTUnwrap(tool.wishes.last).number
            tool.count = count
            await say(.textsFound(MemoryTextsFound(number: number, count: UInt64(count), end: end)))
        }
        func done() {
            for tool in tools { tool.go() }
            (texts.extLive, bytes.extLive, desk.isLive) = (false, false, false)
        }
    }
    static let heap = region(0x10000, 0x800000), stack = region(0x900000, 0x1000)
    static func region(_ address: UInt64, _ size: UInt64) -> StatsCore.MemoryRegion {
        var one = StatsCore.MemoryRegion(address: address, size: size, protection: 3, mostProtection: 7)
        (one.share, one.tag) = (.own, 1)
        return one
    }
    /// No window comes to the front and no frame is kept.
    fileprivate static func still(_ bytes: ProcessBytesWindows, _ texts: ProcessTextsWindows) {
        (bytes.present, bytes.rememberFrame, bytes.keepFrame, bytes.isOnTop) = ({ _ in }, { _, _ in }, { _ in }, { false })
        (texts.present, texts.rememberFrame, texts.keepFrame, texts.isOnTop) = ({ _ in }, { _, _ in }, { _ in }, { false })
    }

    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    /// With the yes of the person, and with so many texts.
    private func opened(_ count: Int? = nil) async throws -> (Rig, ProcessTextsModel) {
        let r = rig()
        XCTAssertTrue(r.open() == nil)
        await r.say(.opened)
        let model = try r.model()
        if let count {
            model.find()
            try await r.found(count)
            await eventually("the first rows") { count == 0 || self.line(model, 0) != ProcessTextsModel.notRead }
        }
        return (r, model)
    }
    private func line(_ model: ProcessTextsModel, _ row: Int) -> String { model.rowText(row, "text").text }
    private func pane(_ r: Rig) throws -> ProcessLabRowsPane { try XCTUnwrap(ProcessFilesPageTests.views(ProcessLabRowsPane.self, in: r.window().contentView).first) }
    private func key(_ letter: String, _ code: UInt16, _ held: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: letter,
                                       charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
    }
    /// A model without a tool, for its words.
    private func words() -> ProcessTextsModel {
        let model = ProcessTextsModel(LabSessionRig.program(7), line: ProcessBytesLine(ProcessMemoryDesk()), takeNumber: { 1 }, locale: Locale(identifier: "en_US"))
        model.say = { _ in }
        model.take(.open)
        return model
    }
    private func plain(_ text: String?) -> String? { text?.replacing("\u{A0}", with: " ").replacing("\u{202F}", with: " ") }
    private var clipboard: String? { Pasteboard.general.string(forType: .string) }
    private var isMarked: Bool { Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true }

    // MARK: a look begins when the person says so

    func testALookBeginsOnlyAtAPress() async throws {
        let r = rig()
        XCTAssertTrue(r.open() == nil)
        let model = try r.model(), window = try r.window(), tool = try r.tool()
        XCTAssertEqual(model.instead, "Nothing is read before you say yes.")
        model.find()
        XCTAssertFalse(model.mayFind)
        await r.say(.opened)
        XCTAssertEqual(tool.questions, [], "neither the yes nor an early press begins one")
        XCTAssertEqual(model.instead, ProcessTextsModel.first)
        model.choices.typed = "ab"
        model.choices.least = 8
        await r.settle()
        XCTAssertEqual(tool.questions, [], "nor a letter or a choice")

        model.find()
        XCTAssertEqual(tool.wishes.map(\.typed), ["ab"])
        XCTAssertTrue(window.performKeyEquivalent(with: try key("r", 15)))
        XCTAssertEqual(tool.wishes.count, 2, "Command-R")
        let field = try XCTUnwrap(model.field)
        XCTAssertTrue(field.delegate?.control?(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))) == true || field.sendAction(field.action, to: field.target))
        XCTAssertEqual(tool.wishes.count, 3, "Return in the field")
        XCTAssertEqual(Set(tool.wishes.map(\.number)).count, 3)
    }

    func testTheChoices() async throws {
        let (r, model) = try await opened(), tool = try r.tool()
        XCTAssertEqual(model.choices, ProcessTextsChoices(forms: [.utf8, .utf16], memory: .own, least: 5, typed: ""))
        model.find()
        let usual = try XCTUnwrap(tool.wishes.last)
        XCTAssertTrue(usual.makesSense)
        XCTAssertEqual([usual.forms.rawValue, usual.memory.rawValue], [3, 1])
        XCTAssertEqual([usual.filter.sharedCache, usual.filter.privateOnly], [false, false])
        XCTAssertEqual(usual.filter.writable, .either)
        model.choices = ProcessTextsChoices(forms: .utf16, memory: [.libraries, .mapped], least: 64, typed: "  \(String(repeating: "x", count: 64)) ")
        model.find()
        let other = try XCTUnwrap(tool.wishes.last)
        XCTAssertTrue(other.makesSense)
        XCTAssertEqual([other.forms.rawValue, other.memory.rawValue], [2, 6])
        XCTAssertFalse(other.filter.sharedCache, "never the system's own libraries")
        XCTAssertEqual([other.least, other.typed.count], [64, 64])
        XCTAssertEqual(ProcessLabMemoryTexts.leasts.first.map { [$0, ProcessLabMemoryTexts.leasts.last ?? 0] }, [3, 64])

        // Refused here, and not asked for.
        let count = tool.questions.count
        for (bad, why) in [(ProcessTextsChoices(forms: []), ProcessTextsChoices.noForm), (ProcessTextsChoices(memory: []), ProcessTextsChoices.noMemory),
                           (ProcessTextsChoices(typed: String(repeating: "x", count: 65)), "\u{201C}Contains\u{201D} takes 64 characters at most.")] {
            model.choices = bad
            XCTAssertEqual(model.whyNot, why)
            XCTAssertFalse(model.mayFind)
            model.find()
            await r.settle()
            XCTAssertTrue(ProcessFilesPageTests.views(NSTextField.self, in: try r.window().contentView).isEmpty == false)
        }
        XCTAssertEqual(tool.questions.count, count)
        XCTAssertTrue(model.isLooking, "the one that runs goes on")
    }

    /// The window is closed and opened again: nothing of the choices is kept.
    func testTheChoicesAreNotKept() async throws {
        let (r, model) = try await opened()
        model.choices = ProcessTextsChoices(forms: .utf8, memory: .all, least: 12, typed: "ab")
        try r.window().close()
        XCTAssertTrue(r.open() == nil)
        XCTAssertEqual(try r.model().choices, ProcessTextsChoices())
    }

    // MARK: how it goes

    func testProgressAndStop() async throws {
        let (r, model) = try await opened(), tool = try r.tool()
        model.find()
        let number = try XCTUnwrap(tool.wishes.last).number
        XCTAssertEqual(model.countWords, ProcessTextsModel.looking)
        await r.say(.textsProgress(MemoryTextsProgress(number: number, done: 1, all: 4, texts: 2)))
        XCTAssertEqual(model.done, 0.25)
        tool.hold()
        model.stopLooking()
        model.stopLooking()
        XCTAssertEqual(tool.stops, [true], "at once, and once")
        tool.go()
        try await r.found(3, .cancelled)
        XCTAssertEqual(model.under, "Stopped. These are the texts found until then.")
        await eventually("they are read") { self.line(model, 2) == "text 2" }
        XCTAssertFalse(model.isLooking)
        // The tool does not take the Stop: it can be pressed again.
        model.find()
        tool.refuses = .busy
        model.stopLooking()
        await r.settle()
        XCTAssertEqual(model.note, MemoryNo.busy.words)
        XCTAssertTrue(model.isLooking)
        tool.refuses = nil
        model.stopLooking()
        XCTAssertEqual(tool.stops, [true, true, true])
    }

    func testTheWordsOfProgress() {
        let model = words()
        model.isVisible = true
        model.find()
        model.hear(.textsProgress(MemoryTextsProgress(number: 1, done: 312 << 20, all: 1_503_238_553, texts: 20_311)))
        XCTAssertEqual(plain(model.countWords), "312 MB of 1.4 GB, 20,311 texts")
        model.hear(.textsProgress(MemoryTextsProgress(number: 1, done: 0, all: 0, texts: 0)))
        XCTAssertEqual(model.countWords, ProcessTextsModel.looking)
        XCTAssertTrue(model.done == nil)
    }

    func testLateNewsOfAnEarlierLookAreNobodys() async throws {
        let (r, model) = try await opened(), tool = try r.tool()
        model.find()
        let first = try XCTUnwrap(tool.wishes.last).number
        model.find()
        XCTAssertEqual(tool.wishes.count, 2, "the second takes the place of the first in the tool")
        await r.say(.textsProgress(MemoryTextsProgress(number: first, done: 1, all: 2, texts: 9)))
        await r.say(.textsFound(MemoryTextsFound(number: first, count: 9, end: .done)))
        await r.say(.textsStopped(number: first, .unreadable))
        XCTAssertEqual(model.look, .looking(nil))
        try await r.found(2)
        XCTAssertEqual(model.rowCount, 2, "control: its own")
        // The window is closed while the bytes keep the access, and opened again: another number.
        XCTAssertTrue(r.bytes.open(model.program, Self.stack, in: r.map, readMap: { nil }) == nil)
        model.find()
        let old = try XCTUnwrap(tool.wishes.last).number
        try r.window().close()
        XCTAssertEqual(tool.stops, [false], "nobody wants them any more")
        XCTAssertTrue(r.open() == nil)
        let second = try r.model()
        XCTAssertEqual(second.phase, .open, "nobody is asked again")
        second.find()
        await r.say(.textsFound(MemoryTextsFound(number: old, count: 9, end: .done)))
        XCTAssertTrue(second.isLooking)
    }

    func testARefusedLookSaysWhy() async throws {
        let (r, model) = try await opened(), tool = try r.tool()
        tool.refuses = .badTexts
        model.find()
        await r.settle()
        XCTAssertEqual(model.look, .refused(MemoryNo.badTexts.words ?? ""))
        XCTAssertEqual(model.instead, MemoryNo.badTexts.words)
        tool.refuses = nil
        model.find()
        await r.say(.textsStopped(number: try XCTUnwrap(tool.wishes.last).number, .nothingToRead))
        XCTAssertEqual(model.instead, MemoryTextsStop.nothingToRead.words)
    }

    // MARK: the ends

    func testTheAccessEndsDuringALook() async throws {
        for isLock in [true, false] {
            let (r, model) = try await opened(), tool = try r.tool(), gone = MemoryOver(.ended, "The program has ended.")
            model.find()
            let number = try XCTUnwrap(tool.wishes.last).number
            if isLock { r.ends.last?() } else { await r.say(.over(gone)) }
            XCTAssertEqual(model.phase, .over(isLock ? ProcessMemoryDesk.Reason.locked.sentence : gone.words))
            XCTAssertEqual(model.instead, ProcessTextsModel.isCutOff)
            if isLock { XCTAssertEqual(tool.said, ["start", "stop"]) }
            await r.say(.textsFound(MemoryTextsFound(number: number, count: 9, end: .done)))
            XCTAssertEqual(model.look, .cutOff, "late")
            let count = tool.questions.count
            model.stopLooking()
            XCTAssertEqual(tool.questions.count, count)
            r.done()
        }
    }

    func testWhatIsShownStaysAsOldUntilALookOfThePerson() async throws {
        let (r, model) = try await opened(5_000), tool = try r.tool()
        XCTAssertNil(model.access)
        r.ends.last?()
        await r.settle()
        XCTAssertEqual(line(model, 0), "text 0", "it stays")
        XCTAssertEqual(line(model, 4_000), ProcessTextsModel.notRead)
        XCTAssertTrue(model.rowText(4_000, "text").isDim)
        XCTAssertTrue(model.access?.hasPrefix("Old texts, read on ") == true && model.access?.hasSuffix(ProcessMemoryDesk.Reason.locked.sentence) == true, model.access ?? "")
        let count = tool.questions.count
        try pane(r).table.scrollRowToVisible(4_000)
        await r.settle()
        XCTAssertEqual(tool.questions.count, count)
        XCTAssertEqual(line(model, 4_000), ProcessTextsModel.notRead)

        // Command-R asks the person, and no look begins by itself.
        XCTAssertTrue(model.key(try key("r", 15)))
        XCTAssertEqual([r.tools.count, try r.tool().questions.count], [2, 0])
        XCTAssertEqual(model.phase, .asking)
        XCTAssertTrue(model.access?.hasPrefix("Old texts, read on ") == true)
        await r.say(.opened)
        XCTAssertEqual(try r.tool().questions, [], "its rows are of the tool that is gone")
        XCTAssertTrue(model.access?.hasPrefix("Old texts, read on ") == true, "open again, and they are still old")
        model.find()
        try await r.found(1)
        await eventually("anew") { self.line(model, 0) == "text 0" }
        XCTAssertNil(model.access)
    }

    func testCancelAndAskAgain() async throws {
        let r = rig()
        XCTAssertTrue(r.open() == nil)
        let model = try r.model()
        model.onCancel()
        XCTAssertEqual(model.access, ProcessMemoryDesk.Reason.cancelled.sentence)
        XCTAssertEqual(model.instead, "No texts were looked for.")
        r.desk.turn(on: false)
        model.askAgain()
        XCTAssertEqual(model.note, ProcessMemoryDesk.isOff)
        r.desk.turn(on: true)
        model.askAgain()
        model.askAgain()
        XCTAssertEqual([r.tools.count, model.phase == .asking ? 1 : 0], [2, 1], "one question")
    }

    // MARK: the rows

    func testAHundredThousandTextsAreNotAllRead() async throws {
        let (r, model) = try await opened(100_000), tool = try r.tool(), table = try pane(r).table
        XCTAssertEqual(table.numberOfRows, 100_000)
        tool.hold()
        let before = tool.pages.count
        for row in stride(from: 1_000, to: 100_000, by: 500) { table.scrollRowToVisible(row) }
        table.scrollRowToVisible(99_999)
        await r.settle()
        XCTAssertLessThanOrEqual(tool.pages.count - before, 1, "one question at a time")
        tool.go()
        await eventually("where it came to rest") { self.line(model, 99_999) == "text 99999" }
        XCTAssertLessThanOrEqual(tool.pages.count - before, 4, "what was scrolled past is not read")
        XCTAssertTrue(tool.pages.allSatisfy { $0.count <= 1_000 })
        let count = tool.questions.count
        await r.settle()
        XCTAssertEqual(tool.questions.count, count, "no beat")
        table.scrollRowToVisible(0)
        await eventually("read anew when it comes on screen") { self.line(model, 0) == "text 0" }
        XCTAssertGreaterThan(tool.questions.count, count, "control")
    }

    func testRowsThatAreGone() async throws {
        let (r, model) = try await opened(), tool = try r.tool()
        tool.put(MemoryText(address: 0x10000, length: 6, form: .utf8, now: .noText), at: 0)
        tool.put(MemoryText(address: 0x10040, length: 6, form: .utf16, now: .unreadable), at: 1)
        model.find()
        try await r.found(3)
        await eventually("read") { self.line(model, 2) == "text 2" }
        XCTAssertEqual((0..<2).map { line(model, $0) }, ["No longer there", "Cannot be read"])
        XCTAssertEqual((0..<3).map { model.rowText($0, "text").isDim }, [true, true, false])
        XCTAssertEqual(["address", "kind", "length"].map { model.rowText(1, $0).text }, ["0x10040", "UTF-16", "6"])
        // A refusal for a page: not for good when the tool is only busy.
        tool.refuses = .textsGone
        tool.count = 2_000
        model.find()
        tool.refuses = nil
        await r.settle()
        model.find()
        tool.refuses = .textsGone
        try await r.found(2_000)
        await r.settle()
        XCTAssertEqual(model.look, .refused(MemoryNo.textsGone.words ?? ""))
    }

    func testATextAsItIsShown() {
        func shown(_ text: String, length: Int? = nil) -> String? { ProcessTextsModel.shown(made(0, text, length: length)) }
        XCTAssertEqual(shown("one\r\ntwo\tthree\u{2028}four"), "one  two three four", "no line end reaches a terminal")
        XCTAssertEqual(shown("a\u{3164}b\u{2800}c\u{34F}d\u{E000}e\u{202E}f\u{200B}g"), "abcdefg")
        XCTAssertEqual(shown("e" + String(repeating: "\u{301}", count: 9) + "x"), "e\u{301}\u{301}\u{301}x")
        XCTAssertEqual(shown("Здравей, 世界"), "Здравей, 世界", "control")
        let long = String(repeating: "a", count: MemoryText.mostShown)
        XCTAssertEqual(shown(long, length: 5_000), long + "\u{2026}")
        XCTAssertEqual(shown(long), long, "control: it is no longer than that")
        XCTAssertTrue(ProcessLabHitCell().clipsToBounds)
    }

    // MARK: nothing, and the limits

    func testNothingFoundSaysWhatWasLeftOut() {
        let model = words()
        func nothing(_ choices: ProcessTextsChoices = .init(), _ end: MemoryTextsFound.End = .done, notRead: UInt64 = 0) -> String? {
            model.choices = choices
            model.find()
            model.choices.least = 3         // of a later look
            model.hear(.textsFound(MemoryTextsFound(number: 1, count: 0, end: end, notRead: notRead)))
            return plain(model.instead)
        }
        let others = "Libraries were left out. Mapped files and shared memory were left out."
        XCTAssertEqual(nothing(), "No text of 5 or more characters was found. \(others)")
        XCTAssertEqual(nothing(.init(typed: "x")), "No text of 5 or more characters with this in it was found. \(others)")
        XCTAssertEqual(nothing(.init(memory: .all, least: 12)), "No text of 12 or more characters was found. The system's own libraries were left out.")
        XCTAssertEqual(nothing(.init(), .cancelled), "Stopped. No text was found until then. \(others)")
        XCTAssertEqual(nothing(notRead: 4_096)?.hasSuffix("4 kB could not be read, so texts can be missing."), true)
    }

    func testTheLimitsHaveTheirSentences() {
        let model = words()
        for end in [MemoryTextsFound.End.texts, .bytes] {
            let found = MemoryTextsFound(number: 1, count: 1_000_000, end: end)
            model.find()
            model.hear(.textsFound(found))
            XCTAssertEqual(model.under, found.words(locale: model.locale))
            XCTAssertTrue(model.under?.hasPrefix("Stopped at the limit") == true)
            XCTAssertEqual(model.countWords, "1,000,000 texts")
        }
    }

    // MARK: seen and unseen

    func testCoveredItAsksNothingButTheLookGoesOn() async throws {
        let (r, model) = try await opened(5_000), tool = try r.tool()
        model.find()
        let number = try XCTUnwrap(tool.wishes.last).number
        await r.cover(true)
        let count = tool.questions.count
        await r.say(.textsProgress(MemoryTextsProgress(number: number, done: 1, all: 2, texts: 3)))
        XCTAssertEqual(model.look, .looking(nil), "not drawn")
        await r.cover(false)
        XCTAssertEqual(model.done, 0.5, "control: seen again")
        await r.cover(true)
        try await r.found(5_000)
        XCTAssertEqual(tool.questions.count, count, "covered, no row is read")
        XCTAssertEqual(model.rowCount, 5_000)
        await r.cover(false)
        await eventually("seen again") { self.line(model, 0) == "text 0" }
        let after = tool.questions.count
        await r.cover(true)
        try pane(r).table.scrollRowToVisible(3_000)
        await r.settle()
        XCTAssertEqual(tool.questions.count, after)
        try pane(r).table.scrollRowToVisible(0)
        await r.cover(false)
        XCTAssertEqual(tool.questions.count, after, "what is there is not read anew by itself")
        // Covered while the answers come: the rest waits.
        (tool.mostRows, model.say) = (10, { _ in })
        tool.hold()
        try pane(r).table.scrollRowToVisible(4_000)
        await eventually("asked") { tool.waiting == 1 }
        await r.cover(true)
        tool.go()
        await r.settle()
        XCTAssertEqual(tool.questions.count, after + 1)
        await r.cover(false)
        await eventually("the rest") { self.line(model, 4_000) == "text 4000" }
    }

    // MARK: menu, keys, Copy

    func testShowBytesOpensAtTheText() async throws {
        let (r, model) = try await opened(3), table = try pane(r).table
        table.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertTrue(table.onOpen?(1) ?? false, "Return")
        await eventually("its window") { r.bytes.windows.count == 1 }
        let view = try XCTUnwrap(r.bytes.windows.first?.model.view)
        XCTAssertEqual(view.selection?.range, 0x10040...0x10045)
        try item(r, 2, "Show Bytes").press()
        await eventually("the same window at the other text") { view.selection?.range == 0x10080...0x10085 }
        XCTAssertEqual([r.bytes.windows.count, r.tools.count], [1, 1])
        r.ends.last?()
        XCTAssertFalse(try item(r, 2, "Show Bytes").isEnabled)
        XCTAssertTrue(model.openRow(1))
        XCTAssertEqual(model.note, ProcessTextsModel.isOld)
        // Of two there is no one place.
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        XCTAssertFalse(try item(r, 0, "Show Bytes").isEnabled)
    }

    func testShowBytesOfARegionThatIsGone() async throws {
        let r = rig()
        r.map = MemoryMapReading([Self.stack])
        XCTAssertTrue(r.open() == nil)
        await r.say(.opened)
        let model = try r.model()
        model.find()
        try await r.found(1)
        await eventually("read") { self.line(model, 0) == "text 0" }
        XCTAssertTrue(model.openRow(0))
        await eventually("said where the press was") { model.note == ProcessBytesModel.isGone }
        XCTAssertEqual(r.bytes.windows.count, 0)
    }

    private func item(_ r: Rig, _ row: Int, _ title: String) throws -> ProcessMenuItem {
        try XCTUnwrap(pane(r).menu(row: row).items.first { $0.title == title } as? ProcessMenuItem, title)
    }

    func testTheMenuAndCopy() async throws {
        let (r, model) = try await opened(), tool = try r.tool()
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        tool.put(made(0, "first\nline"), at: 0)
        tool.put(made(1, "Здравей", form: .utf16), at: 1)
        tool.put(MemoryText(address: 0x10080, length: 6, form: .utf8, now: .noText), at: 2)
        model.find()
        try await r.found(3_000)
        await eventually("read") { self.line(model, 1) == "Здравей" }
        XCTAssertEqual(try pane(r).menu(row: 1).items.filter { !$0.isSeparatorItem }.map(\.title), ["Show Bytes", "Copy Text", "Copy Address", "Copy"])
        try item(r, 0, "Copy Text").press()
        XCTAssertEqual(clipboard, "first line")
        XCTAssertTrue(isMarked)
        try item(r, 1, "Copy Address").press()
        XCTAssertEqual(clipboard, "0x10040")
        XCTAssertTrue(isMarked)
        let table = try pane(r).table
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        table.onCopy?()
        XCTAssertEqual(clipboard, "0x10000\tUTF-8\t10\tfirst line\n0x10040\tUTF-16\t14\tЗдравей")
        XCTAssertTrue(isMarked)
        let change = Pasteboard.general.changeCount
        try item(r, 2, "Copy Text").press()
        XCTAssertEqual(Pasteboard.general.changeCount, change, "there is no text")
        XCTAssertEqual(model.note, "Nothing was copied: there is no text.")

        // Rows that were not on screen are read for it; what was copied meanwhile stays.
        model.copy([2_500, 2_501], .text)
        await eventually("read for it") { self.clipboard == "text 2500\ntext 2501" }
        tool.hold()
        model.copy([2_600], .text)
        await eventually("asked") { tool.waiting > 0 }
        Pasteboard.general.clearContents()
        Pasteboard.general.setString("mine", forType: .string)
        tool.go()
        await r.settle()
        XCTAssertEqual(clipboard, "mine")
        // Old: only what is there.
        r.ends.last?()
        model.copy([1, 2_700], .text)
        XCTAssertEqual(clipboard, "Здравей")
        XCTAssertEqual(model.note, "Copied 1 of 2.")
    }

    func testCopyHasAnEnd() async throws {
        let (r, model) = try await opened(), tool = try r.tool(), long = String(repeating: "a", count: 1_000)
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        for place in 0..<1_200 { tool.put(made(place, long), at: place) }
        model.find()
        try await r.found(1_200)
        model.copy(IndexSet(0..<1_200), .text)
        await eventually("copied") { self.clipboard?.hasPrefix("aaa") == true }
        XCTAssertLessThanOrEqual(clipboard?.utf8.count ?? .max, 1 << 20)
        XCTAssertEqual(model.note, "Copied \(1_047.formatted()) of \(1_200.formatted()).")
    }

    func testKeys() async throws {
        let (r, model) = try await opened(1), window = try r.window()
        window.makeFirstResponder(nil)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f", 3)))
        XCTAssertTrue(model.field?.currentEditor() != nil, "into Contains")
        model.choices.typed = "ab"
        model.escapeField()
        XCTAssertEqual(model.choices.typed, "")
        model.escapeField()
        XCTAssertTrue(window.firstResponder === (try pane(r).table))
        XCTAssertFalse(model.key(try key("x", 7)), "for somebody else")
    }

    // MARK: the windows

    func testOneWindowForAProgramAndFiveAtMost() async throws {
        let (r, model) = try await opened(), window = try r.window()
        model.choices.typed = "secret"
        await r.settle()
        XCTAssertEqual(window.title, "Texts in Memory")
        XCTAssertTrue(!window.isExcludedFromWindowsMenu && !window.isRestorable && !window.isReleasedWhenClosed)
        XCTAssertTrue(r.open() == nil)
        XCTAssertEqual(r.texts.windows.count, 1)
        XCTAssertTrue(r.presented.last === window, "to the front")
        XCTAssertEqual(r.open(LabSessionRig.program(8)), ProcessMemoryDesk.second)
        for pid in 8..<12 as Range<Int32> {
            r.ends.last?()
            XCTAssertTrue(r.open(LabSessionRig.program(pid)) == nil)
        }
        r.ends.last?()
        XCTAssertEqual(r.open(LabSessionRig.program(12)), ProcessTextsWindows.full)
        XCTAssertEqual(r.texts.windows.count, 5)
    }

    func testTheAccessIsOneWithTheWindowsOfTheBytes() async throws {
        let (r, model) = try await opened(1), other = LabSessionRig.program(9)
        XCTAssertTrue(r.bytes.open(model.program, Self.stack, in: r.map, readMap: { nil }) == nil)
        XCTAssertEqual(r.tools.count, 1, "one question")
        try XCTUnwrap(r.bytes.windows.first).window.close()
        XCTAssertEqual(r.desk.state, .open, "the texts are still there")
        XCTAssertTrue(r.bytes.open(model.program, Self.stack, in: r.map, readMap: { nil }) == nil)
        r.ends.last?()
        // Asked for again from the bytes: the texts have the access too.
        try XCTUnwrap(r.bytes.windows.first).model.askAgain()
        XCTAssertEqual(model.phase, .asking)
        await r.say(.opened)
        XCTAssertEqual(model.phase, .open)
        try XCTUnwrap(r.bytes.windows.first).window.close()
        XCTAssertEqual(r.desk.state, .open)
        // An old window of the texts holds no access of another program.
        r.ends.last?()
        XCTAssertTrue(r.bytes.open(other, Self.stack, in: r.map, readMap: { nil }) == nil)
        await r.say(.opened)
        XCTAssertEqual(model.phase, .over(ProcessMemoryDesk.Reason.locked.sentence))
        let count = try r.tool().questions.count
        model.copy([0, 1], .text)
        XCTAssertFalse(try r.tool().questions.dropFirst(count).contains { if case .texts = $0 { true } else { false } }, "never the texts of another program")
        try XCTUnwrap(r.bytes.windows.first).window.close()
        XCTAssertEqual(r.desk.state, .closed)
        XCTAssertEqual(try r.tool().said, ["start", "stop"])
        XCTAssertEqual(r.texts.windows.count, 1)
    }

    // MARK: the way in

    func testTheMenuOfTheMemoryPage() async throws {
        for isProgram in [true, false] {
            let s = ProcessMemoryMapPageTests.stage([Self.heap, Self.stack]), answers = s.r.answers
            // The usual made-up program is hardened.
            s.r.answers = {
                answers?(&$0)
                $0.facts = { _ in ProcessDetailFacts(signing: .given(ProcessSigning(flags: 0x2000_0001, team: "ABCDE12345")), isSandboxed: .given(false), responsible: .notAsked) }
            }
            addTeardownBlock { @MainActor in s.r.done() }
            let bytes = s.r.windows.bytes, texts = s.r.windows.texts, desk = s.r.windows.memory
            bytes.user = s.r.row.userID
            Self.still(bytes, texts)
            let (model, window) = try await ProcessFilesPageTests.opened(s.r)
            await ProcessFilesPageTests.settle(window)
            let table = try XCTUnwrap(ProcessFilesPageTests.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
            func titles() -> [String] { controller.menu(row: 0, column: 0).items.map(\.title) }
            func entry(_ title: String = ProcessDetailModel.findTexts) -> ProcessMenuItem? { controller.menu(row: 0, column: 0).items.first { $0.title == title } as? ProcessMenuItem }
            XCTAssertTrue(entry() == nil, "this Prosper has no tool")
            func offer(_ isOn: Bool) {
                desk.use(.init(make: { _, news, _ in
                    MemoryReading(news: news) { TextsTool($0) }.map { ProcessMemoryAccess(reading: $0, start: {}, stop: {}) }
                }), isOffered: true, isOn: isOn)
            }
            offer(false)
            XCTAssertEqual(entry().map { [$0.isEnabled.description, $0.toolTip] }, ["false", ProcessMemoryDesk.isOff])
            offer(true)
            bytes.user = s.r.row.userID &+ 1
            XCTAssertEqual(entry()?.isEnabled, false, "another person's")
            XCTAssertEqual(entry()?.toolTip, entry(ProcessDetailModel.showBytes)?.toolTip, "the same reason")
            bytes.user = s.r.row.userID
            XCTAssertEqual(titles().firstIndex(of: ProcessDetailModel.findTexts), titles().firstIndex(of: ProcessDetailModel.showBytes).map { $0 + 1 }, "under Show Bytes")
            try XCTUnwrap(entry()).press()
            XCTAssertNil(model.memory.notSaved)
            XCTAssertEqual([texts.windows.count, bytes.windows.count], [1, 0])
            // It goes with the window of its program and with the Inspector.
            if isProgram { window.close() } else { s.r.windows.extLive = false }
            XCTAssertEqual(texts.windows.count, 0, "\(isProgram)")
            XCTAssertEqual(desk.state, .closed, "\(isProgram)")
        }
    }

    /// #3566: "Find Texts…" is for the whole program, whatever is chosen in the list; what is known against the program counts.
    func testFindTextsIsForTheProgramWhateverIsChosen() async throws {
        var reserved = Self.region(0x10000, 0x1000)
        (reserved.protection, reserved.mostProtection, reserved.share, reserved.tag) = (0, 0, .empty, 0)
        let s = ProcessMemoryMapPageTests.stage([reserved, Self.stack]), answers = s.r.answers
        s.r.answers = {
            answers?(&$0)
            $0.facts = { _ in ProcessDetailFacts(signing: .given(ProcessSigning(flags: 0x2000_0001, team: "ABCDE12345")), isSandboxed: .given(false), responsible: .notAsked) }
        }
        addTeardownBlock { @MainActor in s.r.done() }
        let bytes = s.r.windows.bytes, texts = s.r.windows.texts
        bytes.user = s.r.row.userID
        Self.still(bytes, texts)
        let (model, window) = try await ProcessFilesPageTests.opened(s.r)
        await ProcessFilesPageTests.settle(window)
        s.r.windows.memory.use(.init(make: { _, news, _ in
            MemoryReading(news: news) { TextsTool($0) }.map { ProcessMemoryAccess(reading: $0, start: {}, stop: {}) }
        }), isOffered: true, isOn: true)
        let all = model.memory.rows, free = all.filter { $0.span?.lowerBound == reserved.address }
        XCTAssertEqual([free.count, all.count >= 2 ? 2 : all.count], [1, 2], "control: both are in the list")
        for (chosen, why) in [(Array(all.prefix(2)), ProcessDetailModel.oneRegion), (free, ProcessBytesModel.nothing)] {
            let items = model.memory.items?(chosen) ?? []
            XCTAssertEqual(items.map(\.isEnabled), [false, true], "\(chosen.count) chosen")
            XCTAssertEqual(items.first?.toolTip, why, "control: for the bytes it counts")
        }
        bytes.user = s.r.row.userID &+ 1
        XCTAssertEqual(model.memory.items?([]).map(\.isEnabled), [false, false], "another person's")
        bytes.user = s.r.row.userID
        (model.memory.items?([]).last as? ProcessMenuItem)?.press()
        XCTAssertEqual(texts.windows.count, 1)
    }

    /// #3566: asked for again from a window of the other kind: these have the access too, and hold it after that one is closed.
    func testAskedForAgainFromTheOtherKindOfWindow() async throws {
        for isFromBytes in [true, false] {
            let (r, model) = try await opened(), other = LabSessionRig.program(9)
            XCTAssertTrue(r.bytes.open(model.program, Self.stack, in: r.map, readMap: { nil }) == nil)
            let bytes = try XCTUnwrap(r.bytes.windows.first)
            r.ends.last?()
            XCTAssertTrue(r.open(other) == nil, "another program")
            await r.say(.opened)
            r.ends.last?()
            if isFromBytes { bytes.model.askAgain() } else { model.askAgain() }
            await r.say(.opened)
            XCTAssertEqual(r.desk.state, .open)
            if isFromBytes { bytes.window.close() } else { try r.window().close() }
            XCTAssertEqual(r.desk.state, .open, "from the bytes \(isFromBytes): the other one holds it")
            if isFromBytes { try r.window().close() } else { bytes.window.close() }
            XCTAssertEqual(r.desk.state, .closed, "control")
            r.done()
        }
    }

    // MARK: the look

    func testNothingIsCutInTheSmallestWindow() async throws {
        let (r, model) = try await opened(300), window = try r.window()
        model.choices.memory = .all
        r.ends.last?()
        window.setContentSize(ProcessTextsView.smallestSize(scale: ThemeRuntime.scale))
        await r.settle()
        let content = try XCTUnwrap(window.contentView), pane = try pane(r)
        XCTAssertEqual(content.bounds.width, ProcessTextsView.smallestSize(scale: ThemeRuntime.scale).width, accuracy: 1)
        XCTAssertGreaterThan(pane.scroll.contentView.bounds.height, 60, "the rows have room under all sentences")
        XCTAssertTrue(content.bounds.insetBy(dx: -1, dy: -1).contains(pane.convert(pane.bounds, to: content)))
        let boxes = ProcessFilesPageTests.views(NSButton.self, in: content).filter { ["UTF-8 and ASCII", "Mapped files and shared memory"].contains($0.title) }
        for box in boxes { XCTAssertTrue(content.bounds.insetBy(dx: -1, dy: -1).contains(box.convert(box.bounds, to: content)), box.title) }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua), r = rig()
            NSApp?.appearance = look
            XCTAssertTrue(r.open() == nil)
            let window = try r.window(), model = try r.model()
            window.appearance = look
            if !isDark { window.setContentSize(ProcessTextsView.smallestSize(scale: ThemeRuntime.scale)) }
            func take(_ name: String) async throws {
                await r.settle()
                try ProcessToolbarTests.picture(XCTUnwrap(window.contentView), to: dir.appendingPathComponent("process-texts-\(name)-\(isDark ? "dark" : "light-narrow").png"))
            }
            await r.say(.opened)
            model.find()
            let tool = try r.tool(), number = try XCTUnwrap(tool.wishes.last).number
            await r.say(.textsProgress(MemoryTextsProgress(number: number, done: 312 << 20, all: 1_503_238_553, texts: 20_311)))
            try await take("1-looking")
            tool.put(made(1, "Здравей, 世界", form: .utf16), at: 1)
            tool.put(MemoryText(address: 0x10080, length: 24, form: .utf8, now: .noText), at: 2)
            tool.put(MemoryText(address: 0x100C0, length: 24, form: .utf8, now: .unreadable), at: 3)
            tool.put(made(4, String(repeating: "a longer text ", count: 73), length: 4_000), at: 4)
            try await r.found(20_311)
            await eventually("read") { self.line(model, 5) == "text 5" }
            try await take("2-found")
            model.choices.memory = .all
            r.ends.last?()
            try await take("3-over")
            model.askAgain()
            await r.say(.opened)
            model.find()
            try await r.found(0)
            try await take("4-empty")
        }
    }
}
