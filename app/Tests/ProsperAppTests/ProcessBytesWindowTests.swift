import AppKit
import ProsperClipboard
import ProsperCore
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import StatsCore

/// Made-up memory: each byte is the low part of its address, and `extra` more. It answers at once, or when it is let go.
private final class BytesTool: MemoryTool, @unchecked Sendable {
    typealias Answer = @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void
    private let lock = NSLock()
    private var asked: [MemoryAsk] = [], held: [() -> Void] = [], holds = false, more: UInt8 = 0, lost: Set<UInt64>, own: [UInt64: [UInt8]] = [:], words: [String] = [], most = 0
    let news: @Sendable (MemoryNews) -> Void
    init(bad: Set<UInt64>, _ news: @escaping @Sendable (MemoryNews) -> Void) { (lost, self.news) = (bad, news) }

    var questions: [MemoryAsk] { lock.withLock { asked } }
    var said: [String] { lock.withLock { words } }
    var mostAtOnce: Int { lock.withLock { most } }
    var waiting: Int { lock.withLock { held.count } }
    var extra: UInt8 { get { lock.withLock { more } } set { lock.withLock { more = newValue } } }
    /// Pages that cannot be read.
    var bad: Set<UInt64> { get { lock.withLock { lost } } set { lock.withLock { lost = newValue } } }
    func put(_ bytes: [UInt8], at address: UInt64) { lock.withLock { own[address] = bytes } }
    func hold() { lock.withLock { holds = true } }
    func go() { lock.withLock { holds = false; defer { held = [] }; return held }.forEach { $0() } }

    func start() { lock.withLock { words.append("start") } }
    func stop() { lock.withLock { words.append("stop") } }
    func cancel(set: Int?) { lock.withLock { words.append("cancel") } }
    func ask(_ question: MemoryAsk, _ answer: @escaping Answer) {
        let isHeld = lock.withLock {
            asked.append(question)
            guard holds else { return false }
            held.append { [self] in reply(question, answer) }
            most = max(most, held.count)
            return true
        }
        if !isHeld { reply(question, answer) }
    }
    private func reply(_ question: MemoryAsk, _ answer: Answer) {
        guard case .values(let spots) = question else { return answer(.failure(.busy)) }
        answer(.success(.values(lock.withLock { spots.map(bytes) })))
    }
    private func bytes(_ spot: MemorySpot) -> [UInt8]? {
        let all = (0..<UInt64(spot.count)).map { spot.address + $0 }
        if all.contains(where: { lost.contains($0 / 0x1000) }) { return nil }
        return all.map { address in
            for (start, bytes) in own where address >= start && address - start < UInt64(bytes.count) { return bytes[Int(address - start)] }
            return UInt8(truncatingIfNeeded: address) &+ more
        }
    }
}

private func region(_ address: UInt64, _ size: UInt64, rights: UInt32 = 3, share: StatsCore.MemoryRegion.Share = .own, tag: UInt32 = 1) -> StatsCore.MemoryRegion {
    var one = StatsCore.MemoryRegion(address: address, size: size, protection: rights, mostProtection: 7)
    (one.share, one.tag) = (share, tag)
    return one
}

/// #3562: the window with the bytes of a region. The tool and its memory are made up; no window is shown, no program is read.
@MainActor
final class ProcessBytesWindowTests: XCTestCase {
    /// The kernel's list of regions.
    private final class Map: @unchecked Sendable {
        private let lock = NSLock()
        private var _now: MemoryMapReading?, _reads = 0
        init(_ now: MemoryMapReading) { _now = now }
        var now: MemoryMapReading? { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
        var reads: Int { lock.withLock { _reads } }
        func read() -> MemoryMapReading? { lock.withLock { _reads += 1; return _now } }
    }
    @MainActor private final class Rig {
        var tools: [BytesTool] = [], ends: [@MainActor () -> Void] = [], presented: [NSWindow] = [], covered = false, kept = 0, clock = Date(timeIntervalSince1970: 1_000_000)
        let desk = ProcessMemoryDesk(), map: Map
        private(set) var windows: ProcessBytesWindows
        init(_ all: [StatsCore.MemoryRegion]) {
            map = Map(MemoryMapReading(all))
            windows = ProcessBytesWindows(desk)
            windows.isOnTop = { false }
            windows.present = { [unowned self] in presented.append($0) }
            windows.rememberFrame = { _, _ in }
            windows.keepFrame = { [unowned self] _ in kept += 1 }
            desk.use(madeUp(), isOffered: true, isOn: true)
            desk.isLive = true
            windows.extLive = true
        }
        private func madeUp() -> ProcessMemoryDesk.Tools {
            ProcessMemoryDesk.Tools(make: { [unowned self] _, news, _ in
                var tool: BytesTool?
                let reading = MemoryReading(news: news) { news in
                    let made = BytesTool(bad: [0x12], news)
                    tool = made
                    return made
                }
                guard let reading, let tool else { return nil }
                tools.append(tool)
                return ProcessMemoryAccess(reading: reading, start: { tool.start() }, stop: { tool.stop() })
            }, watch: { [unowned self] in ends.append($0); return NSObject() })
        }
        func open(_ place: Int = 0, _ program: ProcessLabChoice = LabSessionRig.program(7)) -> String? {
            guard let all = map.now, all.regions.indices.contains(place) else { return "no such region" }
            return windows.open(program, all.regions[place], in: all, readMap: { [map] in map.read() })
        }
        func model(_ place: Int = 0) throws -> ProcessBytesModel { try XCTUnwrap(windows.windows.dropFirst(place).first?.model) }
        func window(_ place: Int = 0) throws -> NSWindow { try XCTUnwrap(windows.windows.dropFirst(place).first?.window) }
        func say(_ news: MemoryNews) async {
            tools.last?.news(news)
            await settle()
        }
        /// As long as anything comes of it.
        func settle() async {
            for _ in 0..<4 {
                for (window, model) in windows.windows {
                    window.contentView?.layoutSubtreeIfNeeded()
                    for view in ProcessFilesPageTests.views(ByteView.self, in: window.contentView) { view.isCovered = { [unowned self] _ in covered } }
                    model.view?.ask()
                }
                for _ in 0..<4 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
            }
        }
        func idle() async {
            await settle()
            if tools.last?.waiting != 0 { return }
            await eventually("read") { self.windows.windows.allSatisfy { $0.model.view?.isIdle != false } }
            await settle()
        }
        func done() {
            for tool in tools { tool.go() }
            windows.extLive = false
            desk.isLive = false
        }
    }
    private static let heap = region(0x10000, 0x4000), stack = region(0x20000, 0x1000, tag: 30), reserved = region(0x18000, 0x4000, rights: 0, share: .empty, tag: 0)

    private func rig(_ all: [StatsCore.MemoryRegion] = [heap, reserved, stack]) -> Rig {
        let r = Rig(all)
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func opened(_ all: [StatsCore.MemoryRegion] = [heap, reserved, stack]) async throws -> (Rig, ProcessBytesModel) {
        let r = rig(all)
        XCTAssertTrue(r.open() == nil)
        await r.say(.opened)
        let model = try r.model()
        await eventually("the first bytes") { model.readAt != nil }
        await r.idle()
        return (r, model)
    }
    private func byte(_ model: ProcessBytesModel, _ address: UInt64) -> SeenBytes.Byte? { model.view?.seen[address] }
    private func key(_ letter: String, _ code: UInt16, _ held: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: letter,
                                       charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
    }

    // MARK: what it shows

    func testItReadsAfterTheYesAndShowsAPageThatCannotBeRead() async throws {
        let r = rig()
        XCTAssertTrue(r.open() == nil)
        await r.settle()
        let model = try r.model(), window = try r.window(), tool = try XCTUnwrap(r.tools.first)
        XCTAssertEqual(model.phase, .asking)
        XCTAssertEqual(model.instead, "Nothing is read before you say yes.")
        XCTAssertEqual(tool.questions, [])
        XCTAssertEqual(window.title, "Memory of Shop")
        XCTAssertTrue(window.isExcludedFromWindowsMenu == false && !window.isRestorable && !window.isReleasedWhenClosed)
        await r.say(.opened)
        await eventually("read") { model.readAt != nil }
        XCTAssertNil(model.instead)
        XCTAssertNil(model.old)
        XCTAssertEqual(byte(model, 0x10005), .value(5))
        XCTAssertEqual(model.line, "\(Self.heap.kind), Heap, 16 KB, readable and writable, at 0x10000")

        model.go(to: 0x12000)
        await r.idle()
        let view = try XCTUnwrap(model.view), hole = view.sign(at: 0x12000, in: view.seen)
        XCTAssertEqual(byte(model, 0x12000), .hole)
        XCTAssertEqual(hole.shown, ".", "never 0 and no sign of a text")
        XCTAssertEqual(byte(model, 0x11FFF), .value(0xFF), "the page before it is there")
        XCTAssertNil(model.blindWords, "a part can be read")
        XCTAssertTrue(tool.questions.allSatisfy { if case .values = $0 { true } else { false } })
        XCTAssertTrue(view.mayType == nil)
    }

    func testARegionOfWhichNothingCanBeReadSaysSo() async throws {
        let r = rig([region(0x12000, 0x1000), Self.stack])
        XCTAssertTrue(r.open() == nil)
        await r.say(.opened)
        let model = try r.model()
        await eventually("read") { model.readAt != nil }
        XCTAssertEqual(model.blindWords, model.view.map { $0.seen.covers($0.span) } == true ? "None of this region can be read now." : "Nothing of this part can be read now.")
    }

    func testCoveredItAsksNothing() async throws {
        let (r, model) = try await opened(), tool = try XCTUnwrap(r.tools.first), before = tool.questions.count
        r.covered = true
        await r.settle()
        model.go(to: 0x13800)
        model.refresh()
        await eventually("the list of the kernel") { r.map.reads == 2 }
        await r.settle()
        XCTAssertEqual(tool.questions.count, before)
        r.covered = false
        await r.settle()
        await eventually("seen again, and the person had asked") { tool.questions.count > before }
        await r.idle()
        let after = tool.questions.count
        r.covered = true
        await r.settle()
        r.covered = false
        await r.idle()
        XCTAssertEqual(tool.questions.count, after, "not by itself")
    }

    // MARK: the ends

    func testWhatIsThereStaysAsOldUntilThePersonAsksAgain() async throws {
        let over = MemoryOver(.stopped, "Access ended after ten minutes without use."), gone = MemoryOver(.ended, "The program has ended.")
        for (end, words) in [(nil, ProcessMemoryDesk.Reason.locked.sentence), (over, over.words), (gone, gone.words)] as [(MemoryOver?, String)] {
            let (r, model) = try await opened(), first = try XCTUnwrap(r.tools.first)
            if let end { await r.say(.over(end)) } else { r.ends.last?() }
            await r.settle()
            XCTAssertEqual(model.phase, .over(words))
            XCTAssertTrue(model.old?.hasPrefix("Old bytes, read on ") == true && model.old?.hasSuffix(words) == true, model.old ?? "")
            XCTAssertNil(model.instead)
            XCTAssertEqual(byte(model, 0x10005), .value(5), "it stays")
            let count = first.questions.count
            model.go(to: 0x13800)
            await r.settle()
            XCTAssertEqual(byte(model, 0x13800), .late, "what was not read is not read")
            model.go(to: 0x20000)
            XCTAssertEqual(model.note?.text, ProcessBytesModel.isOld)
            XCTAssertEqual(first.questions.count, count)
            XCTAssertEqual(r.tools.count, 1, "nobody is asked by itself")

            model.refresh()
            XCTAssertEqual(model.phase, .asking)
            XCTAssertEqual(r.tools.count, 2)
            r.tools.last?.extra = 1
            await r.say(.opened)
            model.go(to: 0x10000)
            await r.settle()
            await eventually("read anew") { self.byte(model, 0x10005) == .value(6) }
            XCTAssertNil(model.old)
            r.done()
        }
    }

    func testCancelAndAskAgain() async throws {
        let r = rig()
        XCTAssertTrue(r.open() == nil)
        let model = try r.model()
        model.onCancel()
        XCTAssertEqual(model.old, ProcessMemoryDesk.Reason.cancelled.sentence)
        XCTAssertEqual(model.instead, "Nothing of this region was read.")
        model.askAgain()
        XCTAssertEqual(model.phase, .asking)
        model.askAgain()
        XCTAssertEqual(r.tools.count, 2, "one question")
        r.desk.turn(on: false)
        XCTAssertEqual(model.old, ProcessMemoryDesk.Reason.off.sentence)
        model.askAgain()
        XCTAssertEqual(model.note?.text, ProcessMemoryDesk.isOff)
    }

    // MARK: Refresh

    func testRefreshReadsAgainInPlace() async throws {
        let (r, model) = try await opened(), tool = try XCTUnwrap(r.tools.first)
        var said: [String] = []
        model.say = { said.append($0) }
        model.go(to: 0x11010)
        await r.idle()
        let place = model.view?.place
        tool.extra = 2
        r.map.now = MemoryMapReading([region(0x10000, 0x8000), Self.stack])
        XCTAssertTrue(try r.window().performKeyEquivalent(with: key("r", 15)))
        await eventually("anew") { self.byte(model, 0x11010) == .value(0x12) }
        XCTAssertEqual(model.view?.place, place)
        XCTAssertEqual(model.view?.span, 0x10000...0x17FFF, "it has grown")
        XCTAssertEqual(said, ["Read again"])

        r.map.now = nil
        tool.extra = 3
        model.refresh()
        await eventually("the list cannot be read: the region stays") { self.byte(model, 0x11010) == .value(0x13) }
        r.map.now = MemoryMapReading([region(0x1000, 0x1000)], isWhole: false)
        tool.extra = 4
        model.refresh()
        await eventually("the list broke off before it") { self.byte(model, 0x11010) == .value(0x14) }
        r.map.now = MemoryMapReading([Self.stack])
        model.refresh()
        await eventually("gone") { model.view == nil }
        XCTAssertEqual([model.instead, said.last], [ProcessBytesModel.isGone, ProcessBytesModel.isGone])
        XCTAssertNil(model.readAt)
        model.go(to: 0x20000)
        await r.settle()
        await eventually("another region") { self.byte(model, 0x20000) == .value(4) }
    }

    // MARK: Go To

    func testAnAddressAsTyped() {
        for (text, address) in [("10", 0x10), (" 0xfF ", 0xFF), ("0XA", 0xA), ("#10", 10), ("ffffffffffffffff", .max), ("#18446744073709551615", .max)] as [(String, UInt64)] {
            XCTAssertEqual(ProcessBytesModel.address(text), address, text)
        }
        for text in ["", "0x", "#", "+1", "-1", "0x+1", "#+1", "g", "1 2", "#a", "10000000000000000", "#18446744073709551616"] { XCTAssertTrue(ProcessBytesModel.address(text) == nil, text) }
    }

    func testGoTo() async throws {
        let (r, model) = try await opened()
        func go(_ text: String) async {
            model.typed = text
            model.goTyped()
            await r.idle()
        }
        await go("10003")
        XCTAssertEqual(model.view?.selection?.range, 0x10003...0x10003)
        await go("0x13fff")
        XCTAssertEqual(model.view?.selection?.range, 0x13FFF...0x13FFF, "the last one")
        XCTAssertEqual(byte(model, 0x13FFF), .value(0xFF))
        await go("nowhere")
        XCTAssertEqual(model.note, .init(text: "This is no address."))
        await go("14000")
        XCTAssertEqual(model.note, .init(text: "Nothing is here. The next region begins at 0x20000.", next: 0x20000))
        await go("18000")
        XCTAssertEqual(model.note?.next, 0x20000, "only set aside")
        XCTAssertEqual(model.region.address, 0x10000)
        model.view?.way = .unsigned8
        model.goNext()
        await r.idle()
        XCTAssertEqual(model.view?.span, 0x20000...0x20FFF)
        XCTAssertEqual(model.view?.way, .unsigned8, "as it was set")
        XCTAssertNil(model.note)
        await eventually("read") { self.byte(model, 0x20000) == .value(0) }
        await go("21000")
        XCTAssertEqual(model.note, .init(text: "Nothing is here. No region comes after it."))

        XCTAssertTrue(model.key(try key("[", 33)))
        await r.idle()
        XCTAssertEqual(model.region.address, 0x10000)
        XCTAssertTrue(model.key(try key("]", 30)))
        XCTAssertEqual(model.region.address, 0x20000)
        XCTAssertFalse(model.key(try key("x", 7)), "for somebody else")
        model.typed = "12"
        model.escapeField()
        XCTAssertEqual(model.typed, "")
    }

    func testTheListOfPlacesHasAnEnd() async throws {
        let (_, model) = try await opened()
        for place in 0..<UInt64(ProcessBytesModel.mostPlaces + 5) { model.go(to: 0x10000 + place) }
        XCTAssertEqual(model.back.count, ProcessBytesModel.mostPlaces)
    }

    // MARK: more than one

    func testFiveWindowsAndOneForARegion() async throws {
        let r = rig((0..<6).map { region(0x10000 + 0x10000 * UInt64($0), 0x1000) })
        for place in 0..<5 { XCTAssertTrue(r.open(place) == nil) }
        XCTAssertEqual(r.open(5), ProcessBytesWindows.full)
        XCTAssertEqual([r.windows.windows.count, r.tools.count], [5, 1], "one question for all")
        XCTAssertTrue(r.open(2) == nil)
        XCTAssertEqual(r.windows.windows.count, 5)
        XCTAssertTrue(r.presented.last === (try r.window(2)), "to the front")
        r.tools.first?.hold()
        await r.say(.opened)
        await eventually("they read") { r.tools.first?.waiting == 1 }
        await r.settle()
        XCTAssertEqual(r.tools.first?.mostAtOnce, 1, "one after the other: the tool says busy to too many")
        r.tools.first?.go()
        await eventually("each") { r.windows.windows.allSatisfy { $0.model.readAt != nil } }
    }

    /// #3563: the view takes its own question back when it asks anew. That is no end of the access.
    func testAQuestionTakenBackInALineLeavesAnOpenWindowAsItIs() async throws {
        let (r, model) = try await opened(), tool = try XCTUnwrap(r.tools.first), view = try XCTUnwrap(model.view), before = tool.questions.count
        tool.hold()
        view.refresh()
        await eventually("the first is with the tool") { tool.waiting == 1 }
        view.refresh()
        await r.settle()
        view.refresh()
        await r.settle()
        tool.extra = 1
        tool.go()
        await r.idle()
        XCTAssertEqual(tool.questions.count, before + 2, "the one between them was not asked")
        XCTAssertEqual(byte(model, 0x10005), .value(6), "the last one is shown")
        XCTAssertFalse(view.isGone)
        XCTAssertEqual(model.phase, .open)
        XCTAssertNil(model.old)
        XCTAssertNil(model.note)
        model.go(to: 0x20000)
        XCTAssertNil(model.note, "another region can still be read")
    }

    func testTheLastWindowEndsTheAccess() async throws {
        let (r, _) = try await opened()
        XCTAssertTrue(r.open(2) == nil)
        XCTAssertEqual(r.desk.state, .open)
        try r.window().close()
        XCTAssertEqual([r.windows.windows.count, r.kept], [1, 1])
        XCTAssertEqual(r.desk.state, .open)
        let second = try r.model()
        await r.settle()
        await eventually("the other one goes on") { second.readAt != nil }
        try r.window().close()
        XCTAssertEqual(r.desk.state, .closed)
        XCTAssertEqual(r.tools.first?.said, ["start", "stop"])
    }

    func testAnotherProgram() async throws {
        let (r, model) = try await opened(), other = LabSessionRig.program(9)
        XCTAssertEqual(r.open(2, other), ProcessMemoryDesk.second)
        XCTAssertEqual(r.windows.windows.count, 1)
        r.ends.last?()
        XCTAssertTrue(r.open(2, other) == nil)
        await r.say(.opened)
        XCTAssertTrue(model.old != nil, "the old one is not open again with the other")
        let count = r.tools.last?.questions.count
        let answer = await model.source.values([MemorySpot(address: 0x10000, count: 1)])
        XCTAssertTrue(answer == nil, "never the memory of another program")
        XCTAssertEqual(r.tools.last?.questions.count, count)
        try r.window(1).close()
        XCTAssertEqual(r.desk.state, .closed, "an old window holds no access")
        XCTAssertEqual(r.windows.windows.count, 1)
    }

    func testTheyCloseWithTheInspectorAndTheWindowOfTheProgram() async throws {
        for isProgram in [true, false] {
            let (r, model) = try await opened()
            if isProgram {
                r.windows.close(of: LabSessionRig.program(9).id)
                XCTAssertEqual(r.windows.windows.count, 1, "another one")
                r.windows.close(of: model.program.id)
            } else {
                r.windows.extLive = false
            }
            XCTAssertEqual(r.windows.windows.count, 0)
            XCTAssertEqual(r.desk.state, .closed)
        }
    }

    // MARK: Copy, and no way to change

    func testCopyIsMarkedAsSecretAndAsShown() async throws {
        let (r, model) = try await opened(), tool = try XCTUnwrap(r.tools.first)
        // "a", a letter that shows nothing (U+3164), "b", a line end, "c", and an accent
        let bytes: [UInt8] = [0x61, 0xE3, 0x85, 0xA4, 0x62, 0x0A, 0x63, 0xCC, 0x81]
        tool.put(bytes, at: 0x10000)
        model.refresh()
        await eventually("read") { self.byte(model, 0x10000) == .value(0x61) }
        let view = try XCTUnwrap(model.view)
        view.code = .utf8
        view.go(to: 0x10000...0x10008)
        view.copy(.text)
        let text = try XCTUnwrap(Pasteboard.general.string(forType: .string))
        XCTAssertEqual(text, "a.b.c\u{25CC}\u{301}")
        XCTAssertTrue(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true)
        view.isUnseen = nil
        view.copy(.text)
        XCTAssertTrue(Pasteboard.general.string(forType: .string)?.unicodeScalars.contains("\u{3164}") == true, "control: as the lab has it")
    }

    func testNoKeyAndNoPasteChangesAnything() async throws {
        let (r, model) = try await opened(), tool = try XCTUnwrap(r.tools.first), window = try r.window()
        let bytes = try XCTUnwrap(ProcessFilesPageTests.views(ByteView.self, in: window.contentView).first), before = model.view?.seen, count = tool.questions.count
        XCTAssertFalse(bytes.performKeyEquivalent(with: try key("v", 9)))
        for letter in ["4", "a"] { bytes.keyDown(with: try key(letter, 0, [])) }
        await r.settle()
        XCTAssertTrue(model.view?.seen == before)
        XCTAssertEqual(tool.questions.count, count)
        let view = try XCTUnwrap(model.view), isPaste = { (item: NSMenuItem) in item.title.contains("Paste") }
        XCTAssertFalse(ByteViewMenu.menu(view).items.contains(where: isPaste))
        view.mayType = { true }
        XCTAssertTrue(ByteViewMenu.menu(view).items.contains(where: isPaste), "control: with a writer")
    }

    // MARK: the ways in

    func testTheMenuAndCommandReturnOfTheMemoryPage() async throws {
        let s = ProcessMemoryMapPageTests.stage([Self.heap, Self.stack]), answers = s.r.answers
        // The usual made-up program is hardened.
        s.r.answers = {
            answers?(&$0)
            $0.facts = { _ in ProcessDetailFacts(signing: .given(ProcessSigning(flags: 0x2000_0001, team: "ABCDE12345")), isSandboxed: .given(false), responsible: .notAsked) }
        }
        addTeardownBlock { @MainActor in s.r.done() }
        let bytes = s.r.windows.bytes, desk = s.r.windows.memory
        bytes.user = s.r.row.userID
        bytes.present = { _ in }
        bytes.rememberFrame = { _, _ in }
        bytes.keepFrame = { _ in }
        bytes.isOnTop = { false }
        let (model, window) = try await ProcessFilesPageTests.opened(s.r), list = model.memory
        await ProcessFilesPageTests.settle(window)
        let table = try XCTUnwrap(ProcessFilesPageTests.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
        func entry(_ row: Int = 0) -> NSMenuItem? { controller.menu(row: row, column: 0).items.first { $0.title == ProcessDetailModel.showBytes } }
        XCTAssertTrue(entry() == nil, "this Prosper has no tool")

        var asked = 0
        func offer(_ isOn: Bool) { desk.use(.init(make: { _, _, _ in asked += 1; return nil }), isOffered: true, isOn: isOn) }
        offer(false)
        XCTAssertEqual(entry().map { [$0.isEnabled.description, $0.toolTip] }, ["false", ProcessMemoryDesk.isOff])
        offer(true)
        bytes.user = s.r.row.userID &+ 1
        XCTAssertEqual(entry()?.isEnabled, false, "another person's")
        bytes.user = s.r.row.userID
        let item = try XCTUnwrap(entry() as? ProcessMenuItem), titles = controller.menu(row: 0, column: 0).items.map(\.title)
        XCTAssertTrue(item.isEnabled, item.toolTip ?? "")
        XCTAssertLessThan(try XCTUnwrap(titles.firstIndex(of: item.title)), try XCTUnwrap(titles.firstIndex(of: "Copy")))
        item.press()
        XCTAssertEqual([asked, bytes.windows.count], [1, 0])
        XCTAssertEqual(list.notSaved, ProcessMemoryDesk.isGone, "the answer of the desk")

        list.selection = ["0x10000"]
        await ProcessFilesPageTests.settle(window)
        window.makeFirstResponder(table)
        XCTAssertTrue(table.performKeyEquivalent(with: try key("\r", 36)))
        XCTAssertEqual(asked, 2)
        list.selection = ["0x10000", "0x20000"]
        await ProcessFilesPageTests.settle(window)
        XCTAssertEqual(entry()?.toolTip, ProcessDetailModel.oneRegion)
        list.turn(ProcessMemoryOption.hideFree.rawValue)
        await eventually("the free ones") { list.visible.contains { $0.option == ProcessMemoryOption.hideFree.rawValue } }
        let free = try XCTUnwrap(list.visible.firstIndex { $0.option == ProcessMemoryOption.hideFree.rawValue })
        list.selection = []
        await ProcessFilesPageTests.settle(window)
        XCTAssertEqual(entry(free)?.toolTip, ProcessBytesModel.nothing)
        XCTAssertEqual(asked, 2)
    }

    /// The two wires in the windows of the programs: opened from the page, it goes with the window of its program and with the Inspector.
    func testItGoesWithTheWindowOfTheProgramItWasOpenedFrom() async throws {
        for isProgram in [true, false] {
            let s = ProcessMemoryMapPageTests.stage([Self.heap, Self.stack]), answers = s.r.answers
            s.r.answers = {
                answers?(&$0)
                $0.facts = { _ in ProcessDetailFacts(signing: .given(ProcessSigning(flags: 0x2000_0001, team: "ABCDE12345")), isSandboxed: .given(false), responsible: .notAsked) }
            }
            addTeardownBlock { @MainActor in s.r.done() }
            let bytes = s.r.windows.bytes, desk = s.r.windows.memory
            bytes.user = s.r.row.userID
            bytes.present = { _ in }
            bytes.rememberFrame = { _, _ in }
            bytes.keepFrame = { _ in }
            bytes.isOnTop = { false }
            desk.use(.init(make: { _, news, _ in
                MemoryReading(news: news) { BytesTool(bad: [], $0) }.map { ProcessMemoryAccess(reading: $0, start: {}, stop: {}) }
            }), isOffered: true, isOn: true)
            let (_, window) = try await ProcessFilesPageTests.opened(s.r)
            await ProcessFilesPageTests.settle(window)
            let table = try XCTUnwrap(ProcessFilesPageTests.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
            let item = try XCTUnwrap(controller.menu(row: 0, column: 0).items.first { $0.title == ProcessDetailModel.showBytes } as? ProcessMenuItem)
            item.press()
            XCTAssertEqual(bytes.windows.count, 1, "\(isProgram)")
            if isProgram { window.close() } else { s.r.windows.extLive = false }
            XCTAssertEqual(bytes.windows.count, 0, "\(isProgram)")
            XCTAssertEqual(desk.state, .closed, "\(isProgram)")
        }
    }

    func testAHardenedProgramIsGreyWithItsReason() async throws {
        let s = ProcessMemoryMapPageTests.stage([Self.heap]), desk = s.r.windows.memory
        addTeardownBlock { @MainActor in s.r.done() }
        s.r.windows.bytes.user = s.r.row.userID
        desk.use(.init(make: { _, _, _ in XCTFail("nobody is asked"); return nil }), isOffered: true, isOn: true)
        let (model, _) = try await ProcessFilesPageTests.opened(s.r), rows = Array(model.memory.visible.prefix(1))
        let item = try XCTUnwrap(model.memory.items?(rows).first)
        XCTAssertFalse(item.isEnabled)
        XCTAssertEqual(item.toolTip, ProcessLabRefusal.hardened.words)
        XCTAssertEqual(model.memory.onCommandReturn?(rows), true)
        XCTAssertEqual(model.memory.notSaved, ProcessLabRefusal.hardened.words)
    }

    // MARK: the look

    func testNothingIsCutInTheSmallestWindow() async throws {
        let (r, model) = try await opened(), window = try r.window()
        r.ends.last?()
        model.typed = "14000"
        model.goTyped()
        window.setContentSize(ProcessBytesView.smallestSize(scale: ThemeRuntime.scale))
        await r.settle()
        let content = try XCTUnwrap(window.contentView), bytes = try XCTUnwrap(ProcessFilesPageTests.views(ByteView.self, in: content).first)
        XCTAssertEqual(content.bounds.width, ProcessBytesView.smallestSize(scale: ThemeRuntime.scale).width, accuracy: 1)
        XCTAssertGreaterThan(bytes.visibleRect.height, 60, "the bytes have room under both sentences")
        XCTAssertTrue(content.bounds.insetBy(dx: -1, dy: -1).contains(bytes.convert(bytes.visibleRect, to: content)))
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
            if !isDark { window.setContentSize(ProcessBytesView.smallestSize(scale: ThemeRuntime.scale)) }
            func take(_ name: String) async throws {
                await r.idle()
                let page = try XCTUnwrap(window.contentView)
                try ProcessToolbarTests.picture(page, to: dir.appendingPathComponent("process-bytes-\(name)-\(isDark ? "dark" : "light-narrow").png"))
            }
            try await take("1-asking")
            await r.say(.opened)
            model.go(to: 0x11FC0)
            await r.idle()
            try await take("2-open")
            r.ends.last?()
            model.typed = "14000"
            model.goTyped()
            try await take("3-over")
        }
    }
}
