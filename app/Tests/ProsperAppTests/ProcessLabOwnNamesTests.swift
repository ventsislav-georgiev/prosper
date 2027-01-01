import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3443: own names for addresses, their window and "Go to address", over a made-up tool and made-up files. No window is on screen.
@MainActor
final class ProcessLabOwnNamesTests: XCTestCase {
    private typealias Rig = LabSessionRig
    private typealias Module = NamesRig.Module
    private static let shop = Module(path: "/Applications/Shop.app/Contents/MacOS/Shop", slide: 0, isMain: true, id: 1)
    private static let one = Module(path: "/opt/example/libone.dylib", slide: 0x1_0000_0000, id: 2)
    private static let header: UInt64 = 0x2_0000_0000, main: UInt64 = 0x1_0000_0400

    private final class Hands {
        var now = 0.0, isHeld = false, blocks: [@Sendable () -> Void] = [], memory: [UInt64: UInt64] = [:], went: [UInt64] = [], sheets: [NSWindow] = [], copied: [String] = []
        var fronts = 0
    }
    private struct Stage {
        let rig: Rig, program: NamesRig, own: ProcessLabOwnNames, model: ProcessLabModel, lab: ProcessLabWindow, window: NSWindow, hands: Hands
        @MainActor var goTo: ProcessLabGoTo { own.goTo }
        @MainActor func state(_ name: String) -> OwnNameState? { own.names.state(of: name) }
        @MainActor func id(_ name: String) throws -> OwnNameID { try XCTUnwrap(own.names.id(of: name)) }
    }

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func stage(_ modules: [Module] = [ProcessLabOwnNamesTests.shop, ProcessLabOwnNamesTests.one], opens: Bool = true) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = Rig(), program = NamesRig(modules), hands = Hands(), kept = KeptTableModel(locale: Locale(identifier: "en_US"))
        kept.clipboard = KeptTableClipboard(read: { nil }, write: { hands.copied.append($0) })
        let own = ProcessLabOwnNames(session: rig.session, now: { hands.now }, run: { hands.isHeld ? hands.blocks.append($0) : $0() }, names: { _ in program.names() })
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: kept, icons: ProcessIcons(fetch: { _, _ in nil }),
                                    libraries: { _, _ in nil }, own: own)
        let lab = ProcessLabWindow { model }
        lab.present = { _ in hands.fronts += 1 }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.begin = { sheet, _ in hands.sheets.append(sheet) }
        lab.end = { _, _ in }
        lab.quitting = NotificationCenter()
        lab.makeNames = { own in
            let list = ProcessLabOwnNamesList(own, run: { $0() }), made = ProcessLabOwnNamesWindow(list)
            list.clipboard = KeptTableClipboard(read: { nil }, write: { hands.copied.append($0) })
            made.present = { _ in }
            made.rememberFrame = { _ in }
            made.isCovered = { _ in false }
            made.begin = { sheet, _ in hands.sheets.append(sheet) }
            return made
        }
        lab.show()
        let window = try XCTUnwrap(lab.window)
        window.contentView?.layoutSubtreeIfNeeded()
        await rig.settle()
        for pane in Self.views(ProcessLabHitsPane.self, in: window.contentView) { pane.isSeen = { _ in true } }
        own.goTo.caret = { nil }        // at the end: the text is not typed by hand
        addTeardownBlock { @MainActor in lab.close() }
        let s = Stage(rig: rig, program: program, own: own, model: model, lab: lab, window: window, hands: hands)
        if opens {
            await rig.open()
            await settle(s)
        }
        return s
    }

    /// All that can go on has gone on: names are read, and the tool has answered.
    private func settle(_ s: Stage) async {
        for _ in 0..<12 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            s.lab.names?.window?.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
            if s.program.waiting > 0 {
                s.program.all()
                s.own.come()
            }
            switch s.rig.tool.open.first?.ask {
            case .values(let spots)?:
                await s.rig.answer(.success(.values(spots.map { spot in s.hands.memory[spot.address].map { number in withUnsafeBytes(of: number.littleEndian) { Array($0) } } })))
            case .rows(let from, let count, _)?: await s.rig.answer(Rig.rows(from..<from + count))
            default: break
            }
        }
    }
    private final class Box<T> { var value: T? }
    /// Runs it while the made-up tool answers. One that never comes back fails and does not hang.
    private func done<T: Sendable>(_ s: Stage, _ work: @escaping @MainActor () async -> T, line: UInt = #line) async throws -> T {
        let box = Box<T>(), task = Task { @MainActor in box.value = await work() }
        for _ in 0..<20 where box.value == nil { await settle(s) }
        task.cancel()
        return try XCTUnwrap(box.value, "it did not come back", line: line)
    }
    private func add(_ s: Stage, _ name: String, _ text: String, line: UInt = #line) async throws {
        let why = try await done(s, { await s.own.add(name, at: text) }, line: line)
        XCTAssertNil(why, line: line)
    }
    /// The program loads or unloads something, and the window looks again.
    private func load(_ s: Stage, _ modules: [Module]) async {
        s.program.load(modules)
        s.hands.now += 2
        s.own.set(.lab, isVisible: false)
        s.own.set(.lab, isVisible: true)
        await settle(s)
    }
    /// The same program started again, with other files.
    private func restart(_ s: Stage, _ modules: [Module]) async {
        s.program.load(modules)
        s.rig.session.open(Rig.program(7, start: 30))
        await s.rig.say(.opened)
        await settle(s)
    }
    private func type(_ s: Stage, _ text: String) async {
        s.goTo.show()
        s.goTo.type(text)
        await settle(s)
    }
    private func enter(_ s: Stage) async throws { try await done(s) { await s.goTo.enter() } }
    private func key(_ letters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: letters,
                                       charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code))
    }

    // MARK: the names of a session

    /// #3545: `nameof` of a script, which asks once.
    func testTheFirstQuestionForANameWaitsForItsFile() async throws {
        let helper = Self.header + 0x484
        let s = try await stage()
        s.own.scripts = 1
        let first = try await done(s) { await s.own.name(near: helper) }
        XCTAssertEqual(first?.hasPrefix("helper+"), true, "\(first ?? "nil"): that one is in the whole table only")
        let again = try await done(s) { await s.own.name(near: helper) }
        XCTAssertEqual(again, first)
        let nowhere = try await done(s) { await s.own.name(near: 0x10) }
        XCTAssertNil(nowhere)

        // It waits no longer than anyone can see its answer.
        for way in ["hidden", "ended", "closed"] {
            let s = try await stage(), box = Box<Bool>()
            s.own.scripts = 1
            let asks = Task { @MainActor in _ = await s.own.name(near: helper); box.value = true }
            for _ in 0..<5 { await s.rig.settle() }
            XCTAssertNil(box.value, way)
            XCTAssertGreaterThan(s.program.waiting, 0, way)
            switch way {
            case "hidden": (s.own.scripts, _) = (0, s.own.set(.lab, isVisible: false))
            case "ended": s.rig.session.close()
            default: s.own.close()
            }
            let end = ContinuousClock.now + .seconds(30)
            while box.value == nil, ContinuousClock.now < end { await s.rig.settle() }
            XCTAssertEqual(box.value, true, way)
            asks.cancel()
        }
    }

    func testAGoneNameLeadsNowhere() async throws {
        let s = try await stage()
        s.own.onGoTo = { s.hands.went.append($0) }
        try await add(s, "gold", "libone.dylib+8")
        let id = try s.id("gold")
        let there = try await done(s) { await s.own.addressNow(id) }
        XCTAssertEqual(there, Self.header + 8)
        await load(s, [Self.shop])
        XCTAssertEqual(s.state("gold"), .notLoaded)
        let gone = try await done(s) { await s.own.addressNow(id) }
        XCTAssertNil(gone)
        let why = try await done(s) { await s.own.go(id) }
        XCTAssertEqual(why, OwnNamesWords.state(.notLoaded, locale: s.own.locale))
        XCTAssertEqual(s.hands.went, [])
        await load(s, [Self.shop, Self.one])
        XCTAssertEqual(s.state("gold"), .here(Self.header + 8), "it is back with its library")
    }

    func testPointersAreReadAgainRightBeforeAWrite() async throws {
        let s = try await stage(), place = Self.header + 8
        s.hands.memory[place] = 0x5000
        try await add(s, "hp", "[libone.dylib+8]+10")
        XCTAssertEqual(s.state("hp"), .here(0x5010))
        s.hands.memory[place] = 0x8000_0000_0000_6000       // with a signature
        let id = try s.id("hp"), now = try await done(s) { await s.own.addressNow(id) }
        XCTAssertEqual(now, 0x6010)
        s.hands.memory[place] = nil
        let none = try await done(s) { await s.own.addressNow(id) }
        XCTAssertNil(none, "what cannot be read leads nowhere")
    }

    func testANameOfThisRunGoesWithTheProgram() async throws {
        let s = try await stage()
        let why = try await done(s) { await s.own.add("spot", at: 0x5000) }
        XCTAssertNil(why)
        try await add(s, "gold", "libone.dylib+8")
        XCTAssertEqual(s.state("spot"), .here(0x5000))
        s.rig.session.open(Rig.program(7, start: 20))
        await s.rig.settle()
        XCTAssertNil(s.state("spot")?.writable, "no program is there")
        await s.rig.say(.opened)
        await settle(s)
        XCTAssertNil(s.state("spot"), "the program was started anew")
        XCTAssertEqual(s.state("gold"), .here(Self.header + 8))
        XCTAssertEqual(s.own.names.undoAct?.kind, .lastRun)
    }

    func testAnActUnderWayWhenTheProgramChangesIsNotTakenForTheNewOne() async throws {
        let s = try await stage()
        s.hands.isHeld = true
        let task = Task { await s.own.add("spot", at: 0x5000) }
        await s.rig.settle()
        XCTAssertFalse(s.hands.blocks.isEmpty, "the work is beside the main thread")
        s.rig.session.open(Rig.program(8, start: 20))
        await s.rig.say(.opened)
        s.hands.isHeld = false
        let blocks = s.hands.blocks
        s.hands.blocks = []
        blocks.forEach { $0() }
        await settle(s)
        task.cancel()
        XCTAssertNil(s.state("spot")?.writable)
        XCTAssertTrue(s.own.isSettled)
    }

    func testNothingIsReadWhileNothingIsOnScreen() async throws {
        let s = try await stage(opens: false)
        s.own.set(.lab, isVisible: false)
        await s.rig.open()
        s.hands.now += 5
        await s.rig.settle()
        XCTAssertEqual(s.program.reads, [])
        XCTAssertEqual(s.program.waiting, 0)
        s.own.set(.lab, isVisible: true)
        await settle(s)
        XCTAssertEqual(s.program.reads, [], "nobody has a name or asks for one")
        s.goTo.show()
        await settle(s)
        XCTAssertFalse(s.program.reads.isEmpty)
    }

    func testTwoActsAtOnceBothCount() async throws {
        let s = try await stage()
        async let first = s.own.add("a", at: 0x5000)
        async let second = s.own.add("b", at: 0x5008)
        let whys = await [first, second]
        XCTAssertEqual(whys, [nil, nil])
        XCTAssertEqual(s.own.names.count, 2)
        let third = await s.own.add("A", at: 0x6000)
        XCTAssertEqual(third, .taken)
        XCTAssertEqual(s.own.names.count, 2)
    }

    // MARK: the field

    func testTheFieldSaysThatAnOwnNameIsGone() async throws {
        let s = try await stage()
        s.own.onGoTo = { s.hands.went.append($0) }
        try await add(s, "main", "libone.dylib+8")
        await type(s, "main")
        XCTAssertEqual(s.goTo.address, Self.header + 8, "own names come first")
        await load(s, [Self.shop])
        XCTAssertNil(s.goTo.address, "the function of the same name does not answer")
        XCTAssertTrue(s.goTo.isWrong)
        XCTAssertTrue(s.goTo.said.contains("is one of your names. The library is not loaded."), s.goTo.said)
        try await enter(s)
        XCTAssertEqual(s.hands.went, [])
        await type(s, "Shop!main")
        XCTAssertEqual(s.goTo.address, Self.main, "the function by its full name")
    }

    func testAnOlderAnswerDoesNotReplaceTheNewer() async throws {
        let s = try await stage()
        await type(s, "main")           // reads the names
        await type(s, "")
        s.hands.isHeld = true
        s.goTo.type("hel")
        await s.rig.settle()
        s.goTo.type("only")
        await s.rig.settle()
        s.hands.isHeld = false
        let blocks = s.hands.blocks
        s.hands.blocks = []
        XCTAssertEqual(blocks.count, 2)
        for block in blocks.reversed() {
            block()
            await s.rig.settle()
        }
        XCTAssertFalse(s.goTo.rows.isEmpty)
        XCTAssertTrue(s.goTo.rows.allSatisfy { $0.text.contains("only") }, "\(s.goTo.rows)")
        XCTAssertLessThanOrEqual(s.goTo.rows.count, ProcessLabGoTo.most)
    }

    func testATextThatIsNoAddressGoesNowhere() async throws {
        let s = try await stage()
        s.own.onGoTo = { s.hands.went.append($0) }
        for text in ["", "main+*", "nobody_has_this", "[["] {
            await type(s, text)
            try await enter(s)
            XCTAssertEqual(s.hands.went, [], text)
        }
        XCTAssertTrue(s.goTo.isWrong)
        await type(s, "libone.dylib+10")
        try await enter(s)
        XCTAssertEqual(s.hands.went, [Self.header + 0x10])
    }

    func testNamesThatComeLaterAreSaidWithoutTypingAgain() async throws {
        let s = try await stage()
        s.goTo.show()
        s.goTo.type("Shop!only_exported")
        await s.rig.settle()
        XCTAssertNil(s.goTo.address, "the names are not read yet")
        XCTAssertFalse(s.goTo.isWrong && s.goTo.said.isEmpty)
        await settle(s)
        XCTAssertEqual(s.goTo.address, 0x1_0000_0440)
    }

    func testDownReturnAndEscapeInTheSuggestions() async throws {
        let s = try await stage()
        try await add(s, "maintain", "libone.dylib+8")
        await type(s, "mainta")
        XCTAssertEqual(s.goTo.rows.first?.text, "maintain")
        XCTAssertEqual(s.goTo.rows.first?.kind, "Your name")
        s.goTo.down()
        XCTAssertEqual(s.goTo.chosen, 0)
        try await enter(s)
        await settle(s)
        XCTAssertEqual(s.goTo.text, "maintain")
        XCTAssertEqual(s.goTo.address, Self.header + 8)
        XCTAssertEqual(s.goTo.rows, [])
        await type(s, "mainta")
        s.goTo.escape()
        XCTAssertTrue(s.goTo.isShown)
        XCTAssertEqual(s.goTo.rows, [])
        s.goTo.escape()
        XCTAssertFalse(s.goTo.isShown)
    }

    func testCommandLShowsTheField() async throws {
        let s = try await stage(opens: false)
        XCTAssertFalse(s.model.key(try key("l", 37, .command)), "no program is open")
        await s.rig.open()
        await settle(s)
        XCTAssertTrue(s.model.key(try key("l", 37, .command)))
        await settle(s)
        XCTAssertTrue(s.goTo.isShown)
        XCTAssertTrue(Self.views(NSTextField.self, in: s.window.contentView).contains { $0.accessibilityLabel() == ProcessLabGoToView.voice })
    }

    // MARK: where it goes

    func testItSelectsTheRowOrOffersTheList() async throws {
        let s = try await stage(), many = 100_000
        await s.rig.search(many)
        await settle(s)
        let pane = try XCTUnwrap(Self.views(ProcessLabHitsPane.self, in: s.window.contentView).first)
        s.own.onGoTo(0x1000 + 4 * 50_000)
        await settle(s)
        await settle(s)
        XCTAssertEqual(pane.table.selectedRowIndexes, [50_000], "a result that was not on screen")
        s.own.onGoTo(0x1002)
        await settle(s)
        await settle(s)
        XCTAssertEqual(s.goTo.offer, 0x1002)
        s.model.addGoneTo()
        XCTAssertNil(s.goTo.offer)
        XCTAssertEqual(s.model.kept.list.count, 1)
        s.own.onGoTo(0x1002)
        XCTAssertTrue(s.goTo.said.contains("in the list"), s.goTo.said)
        s.model.kept.setFilter("nothing like it")
        s.own.onGoTo(0x1002)
        XCTAssertTrue(s.goTo.said.contains("filter hides it"), s.goTo.said)
    }

    func testTheTablesShowTheNameAndTheAddressInTheTip() async throws {
        let s = try await stage()
        await s.rig.search(3)
        await settle(s)
        let id = try XCTUnwrap(s.model.kept.add([KeptContent(data: KeptData(place: .address(0x1004), kind: .int32))]).first)
        XCTAssertEqual(s.model.kept.content(id, .address).text, "1004")
        let why = try await done(s) { await s.own.add("coins", at: 0x1004) }
        XCTAssertNil(why)
        let kept = s.model.kept.content(id, .address), pane = try XCTUnwrap(Self.views(ProcessLabHitsPane.self, in: s.window.contentView).first)
        XCTAssertEqual(kept.text, "coins")
        XCTAssertTrue(kept.hint.contains("1004"), kept.hint)
        XCTAssertEqual(pane.text(1, .address).text, "coins")
        XCTAssertTrue(pane.text(1, .address).hint?.contains("1004") == true)
        XCTAssertNil(pane.text(0, .address).hint)
        XCTAssertTrue(pane.spoken(1).hasPrefix("coins"))
    }

    // MARK: naming a row

    func testNameThisAddressFromTheTables() async throws {
        let s = try await stage()
        await s.rig.search(3)
        await settle(s)
        let pane = try XCTUnwrap(Self.views(ProcessLabHitsPane.self, in: s.window.contentView).first)
        pane.present = { sheet, _ in s.hands.sheets.append(sheet) }
        let item = try XCTUnwrap(pane.menu(at: 1)?.items.first { $0.title == "Name This Address\u{2026}" } as? ProcessMenuItem)
        XCTAssertEqual(item.title, "Name This Address\u{2026}")
        XCTAssertTrue(item.isEnabled)
        _ = item.target?.perform(item.action, with: item)
        let sheet = try XCTUnwrap(s.hands.sheets.last as? ProcessLabNameWindow)
        XCTAssertTrue(sheet.isExcludedFromWindowsMenu)
        XCTAssertFalse(sheet.isRestorable)
        XCTAssertEqual(sheet.form.fixed, 0x1004)
        XCTAssertEqual(sheet.form.name, "place_1004", "a proposal")
        pane.table.selectRowIndexes([0, 1], byExtendingSelection: false)
        XCTAssertEqual(pane.menu(at: 1)?.items.last?.isEnabled, false, "one row at a time")
        XCTAssertNotNil(s.model.kept.nameSheet?(0x1004, "coins"))
        XCTAssertEqual((s.model.kept.nameSheet?(0x1004, "coins") as? ProcessLabNameWindow)?.form.name, "coins", "the row's own name")
    }

    /// #3529: the sheet stays open while another program is opened in the window under it.
    func testASheetOfAnotherProgramKeepsNothing() async throws {
        let s = try await stage(), other = OwnNamesWords.refusal(.otherProgram, locale: s.own.locale)
        try await add(s, "gold", "libone.dylib+8")
        let fixed = ProcessLabNameForm(s.own, at: 0x5000), note = ProcessLabNameForm(s.own, at: 0x6000, isForNote: true)
        let known = ProcessLabNameForm(s.own, at: Self.header + 8), typed = ProcessLabNameForm(s.own), all = [fixed, note, known, typed]
        var closed = 0
        for form in all { form.onClose = { closed += 1 } }
        (fixed.name, note.note, known.name, typed.name, typed.address) = ("coins", "seen here", "silver", "far", "0x7000")
        XCTAssertEqual(known.title, "Change Name")
        await restart(s, [Self.shop, Self.one])     // the same number, another start
        for form in all {
            try await done(s) { await form.keep() }
            XCTAssertEqual(form.refusal, other, form.title)
        }
        XCTAssertEqual(closed, 0, "they stay open")
        XCTAssertEqual([fixed.name, note.note, known.name, typed.name, typed.address], ["coins", "seen here", "silver", "far", "0x7000"])
        XCTAssertEqual(s.own.names.ids.compactMap { s.own.names[$0]?.name }, ["gold"])
        let now = ProcessLabNameForm(s.own, at: 0x5000)
        now.name = "coins"
        try await done(s) { await now.keep() }
        XCTAssertNil(now.refusal)
        XCTAssertEqual(s.state("coins"), .here(0x5000), "a new sheet is for the new program")
    }

    /// #3529: pressed in time, but it still waits behind another act when the other program comes.
    func testAPressThatWaitsIsStillForItsOwnProgram() async throws {
        let s = try await stage(), form = ProcessLabNameForm(s.own, at: 0x5000)
        form.name = "coins"
        s.hands.isHeld = true
        let first = Task { await s.own.add("a", at: Self.header + 8) }
        await s.rig.settle()
        XCTAssertFalse(s.hands.blocks.isEmpty, "it is under way")
        let second = Task { await form.keep() }
        await s.rig.settle()
        s.rig.session.open(Rig.program(8, start: 20))
        await s.rig.say(.opened)
        s.hands.isHeld = false
        let blocks = s.hands.blocks
        s.hands.blocks = []
        blocks.forEach { $0() }
        for _ in 0..<20 where form.isKeeping { await settle(s) }
        first.cancel()
        second.cancel()
        XCTAssertFalse(form.isKeeping)
        XCTAssertEqual(form.refusal, OwnNamesWords.refusal(.otherProgram, locale: s.own.locale))
        XCTAssertTrue(s.own.names.id(of: "coins") == nil)
    }

    func testReturnKeepsAndEscapeDoesNot() async throws {
        let s = try await stage(), form = ProcessLabNameForm(s.own, at: 0x5000)
        var closed = 0
        form.onClose = { closed += 1 }
        form.name = "bad\u{200B}name"
        XCTAssertEqual(form.hint?.text, OwnNamesWords.refusal(.hiddenSign, locale: s.own.locale))
        try await done(s) { await form.keep() }
        XCTAssertEqual(closed, 0)
        XCTAssertEqual(form.refusal, OwnNamesWords.refusal(.hiddenSign, locale: s.own.locale), "in the core's words")
        form.name = "coins"
        XCTAssertNil(form.refusal)
        try await done(s) { await form.keep() }
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(s.state("coins"), .here(0x5000))
        let again = ProcessLabNameForm(s.own, at: 0x5000)
        XCTAssertEqual(again.title, "Change Name")
        again.name = "money"
        try await done(s) { await again.keep() }
        XCTAssertEqual(s.own.names.ids.compactMap { s.own.names[$0]?.name }, ["money"], "changed, not a second one")
        let window = ProcessLabNameWindow(ProcessLabNameForm(s.own, at: 0x6000))
        window.cancelOperation(nil)
        XCTAssertEqual(s.own.names.count, 1)
        XCTAssertEqual(s.own.proposal(for: 0x7000, "money"), "money_2")
        let typed = ProcessLabNameForm(s.own)
        (typed.name, typed.address) = ("far", "libone.dylib+*")
        try await done(s) { await typed.keep() }
        XCTAssertNotNil(typed.refusal)
        XCTAssertEqual(s.own.names.count, 1)
    }

    /// #3454: from the window of the loaded files.
    func testGoToAndNameThisAddressFromTheLoadedFiles() async throws {
        let s = try await stage()
        s.lab.makeFiles = { session in
            let files = ProcessLabFiles(session: session, run: { $0() }, names: { _ in s.program.names() }), held = ProcessLabFilesWindow(files)
            (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in false })
            return held
        }
        s.model.run(.files)
        let files = try XCTUnwrap(s.lab.files)
        func draw() async {
            for _ in 0..<4 {
                files.window?.contentView?.layoutSubtreeIfNeeded()
                await settle(s)
                files.model.comeSoon()
            }
        }
        await draw()
        let pane = try XCTUnwrap(Self.views(ProcessLabNamesPane.self, in: files.window?.contentView).first), found = try XCTUnwrap(files.model.found)
        let place = try XCTUnwrap(found.rows(0..<found.count).firstIndex { $0.address != nil }), row = try XCTUnwrap(found.rows(place..<place + 1).first), address = try XCTUnwrap(row.address)
        pane.present = { sheet, _ in s.hands.sheets.append(sheet) }
        let item = try XCTUnwrap(pane.menu(row: place).items.first { $0.title == "Name This Address\u{2026}" } as? ProcessMenuItem)
        XCTAssertTrue(item.title == "Name This Address\u{2026}" && item.isEnabled)
        item.press()
        let form = try XCTUnwrap(s.hands.sheets.last as? ProcessLabNameWindow).form
        XCTAssertEqual(form.fixed, address)
        XCTAssertEqual(form.name, row.name)
        try await done(s) { await form.keep() }
        XCTAssertEqual(s.own.names.ids.compactMap { s.own.names.state(of: $0) }, [.here(address)])
        let fronts = s.hands.fronts
        files.model.go(place)
        await settle(s)
        XCTAssertEqual(s.goTo.offer, address, "neither the results nor the list have it")
        XCTAssertEqual(s.hands.fronts, fronts + 1, "the window with the field comes to the front")
        XCTAssertNil(s.lab.bytes, "the bytes are another entry")
    }

    /// #3454: from the kept list.
    func testNameThisAddressInTheKeptList() async throws {
        let s = try await stage()
        let row = KeptContent(name: "coins", data: KeptData(place: .address(0x1004), kind: .int32))
        XCTAssertEqual(s.model.kept.add([row, KeptContent(name: "a group", data: nil)]).count, 2)
        await settle(s)
        let pane = try XCTUnwrap(Self.views(KeptOutlineView.self, in: s.window.contentView).first?.delegate as? KeptTableController)
        pane.present = { sheet, _ in s.hands.sheets.append(sheet) }
        func item(_ row: Int) throws -> ProcessMenuItem { try XCTUnwrap(pane.menu(at: row).items.first { $0.title == "Name This Address\u{2026}" } as? ProcessMenuItem) }
        XCTAssertTrue(try item(0).isEnabled)
        try item(0).press()
        let form = try XCTUnwrap(s.hands.sheets.last as? ProcessLabNameWindow).form
        XCTAssertEqual(form.fixed, 0x1004)
        XCTAssertEqual(form.name, "coins", "the name of the row")
        try await done(s) { await form.keep() }
        XCTAssertEqual(s.state("coins"), .here(0x1004))
        pane.outline.deselectAll(nil)
        XCTAssertFalse(try item(1).isEnabled, "a group is nowhere")
    }

    // MARK: the window of the names

    /// #3454: numbers for the report. The rows stand and fall with the counts, not with the time.
    func testAHundredThousandNamesInTheWindow() async throws {
        let s = try await stage(), clock = ContinuousClock(), all = 100_000
        let entries = (0..<all).map { KeptJSON.object(["name": .text("name \($0)"), "place": .text("program+\(PlaceText.hex(UInt64($0) * 4))"), "build": .text(UUID().uuidString)]) }
        var list = KeptFile(KeptList())
        list.frame.names = OwnNamesPart(reading: entries)
        let first = s.own.reserve()
        var book: ProcessLabOwnNames.Book?
        let making = clock.measure { book = ProcessLabOwnNames.Book(list, first: first) }
        let taking = try clock.measure { s.own.take(try XCTUnwrap(book)) }
        await settle(s)
        s.model.run(.names)
        let held = try XCTUnwrap(s.lab.names)
        func draw() { held.window?.contentView?.layoutSubtreeIfNeeded() }
        let opening = clock.measure(draw)
        for _ in 0..<200 where held.list.shown.count < all { await settle(s) }
        let pane = try XCTUnwrap(Self.views(ProcessLabOwnNamesPane.self, in: held.window?.contentView).first)
        XCTAssertEqual(pane.table.numberOfRows, all)
        let key = clock.measure { held.list.filter = "name 9999" }          // the made-up hands work at once, so all of it is in here
        await settle(s)
        XCTAssertEqual(held.list.shown.count, 19)
        held.list.filter = ""
        await settle(s)
        var made = 0
        let page = clock.measure {
            pane.table.scrollRowToVisible(all / 2)
            pane.table.layoutSubtreeIfNeeded()
            pane.table.enumerateAvailableRowViews { _, _ in made += 1 }
        }
        XCTAssertLessThan(made, 500, "only what is on screen")
        let id = try XCTUnwrap(held.list.shown.first)
        var renaming = Duration.zero
        let why = try await done(s) { () -> OwnNameRefusal? in
            let start = clock.now
            let why = await s.own.rename(id, to: "another")
            renaming = clock.now - start
            return why
        }
        XCTAssertNil(why)
        var file = KeptFile(KeptList())
        let putting = clock.measure { _ = s.own.put(into: &file) }
        XCTAssertEqual(file.frame.names.names.count, all)
        print("#3454 measured: \(all) names, made \(making) (beside), taken \(taking), window \(opening), one key \(key) (beside), one page \(page) with \(made) rows, one act \(renaming) (beside), into a file \(putting)")
    }

    private func names(_ s: Stage) async throws -> (ProcessLabOwnNamesWindow, ProcessLabOwnNamesPane) {
        s.model.run(.names)
        await settle(s)
        let held = try XCTUnwrap(s.lab.names)
        return (held, try XCTUnwrap(Self.views(ProcessLabOwnNamesPane.self, in: held.window?.contentView).first))
    }

    func testUndoAndRedoAreSeenInTheTable() async throws {
        let s = try await stage(), (held, pane) = try await names(s)
        try await add(s, "gold", "libone.dylib+8")
        await settle(s)
        XCTAssertEqual(pane.table.numberOfRows, 1)
        XCTAssertEqual(held.undo.undoMenuItemTitle, "Undo Add Name")
        XCTAssertFalse(held.undo.canRedo)
        held.undo.undo()
        await settle(s)
        XCTAssertEqual(pane.table.numberOfRows, 0)
        XCTAssertFalse(held.undo.canUndo)
        XCTAssertEqual(held.list.redoTitle, "Redo Add Name")
        held.undo.redo()
        await settle(s)
        XCTAssertEqual(pane.table.numberOfRows, 1)
        XCTAssertTrue(held.windowWillReturnUndoManager(try XCTUnwrap(held.window)) === held.undo)
        XCTAssertEqual(held.window?.isRestorable, false)
    }

    func testTheTableIsFilteredSortedTypedInCopiedAndEmptied() async throws {
        let s = try await stage(), (held, pane) = try await names(s), list = held.list
        try await add(s, "gold", "libone.dylib+8")
        try await add(s, "arms", "Shop+20")
        await settle(s)
        XCTAssertEqual(list.shown.compactMap { s.own.names[$0]?.name }, ["gold", "arms"])
        list.click(.name)
        await settle(s)
        XCTAssertEqual(list.shown.compactMap { s.own.names[$0]?.name }, ["arms", "gold"])
        list.click(.address)
        await settle(s)
        XCTAssertEqual(list.shown.compactMap { s.own.names[$0]?.name }, ["arms", "gold"])
        list.filter = "LIBONE here"
        await settle(s)
        XCTAssertEqual(list.shown.compactMap { s.own.names[$0]?.name }, ["gold"])
        XCTAssertEqual(list.count, "1 of 2 names")
        await settle(s)
        let gold = try s.id("gold")
        XCTAssertTrue(list.content(gold, .address).text.contains("= 200000008"), list.content(gold, .address).text)
        pane.begin(gold, .name)
        let field = try XCTUnwrap(Self.views(NSTextField.self, in: pane).first { $0.isEditable })
        field.stringValue = "silver"
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field, userInfo: ["NSTextMovement": NSTextMovement.return.rawValue]))
        await settle(s)
        XCTAssertEqual(s.own.names[gold]?.name, "silver")
        pane.begin(gold, .name)
        Self.views(NSTextField.self, in: pane).first { $0.isEditable }?.stringValue = "lost"
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field, userInfo: ["NSTextMovement": NSTextMovement.tab.rawValue]))
        await settle(s)
        XCTAssertEqual(s.own.names[gold]?.name, "silver", "only Return keeps")
        list.selection = [gold]
        list.copy()
        XCTAssertEqual(s.hands.copied.last?.hasPrefix("silver\t"), true)
        XCTAssertEqual(pane.menu(at: 0).items.map(\.title).filter { !$0.isEmpty },
                       ["Go To", "Change Name\u{2026}", "Change Address\u{2026}", "Change Note\u{2026}", "Color", "Copy", "Delete"])
        try await done(s) { await list.go(gold) }
        XCTAssertGreaterThan(s.hands.fronts, 1, "the window with the row comes to the front")
        try await done(s) { await list.deleteAll() }
        await settle(s)
        XCTAssertEqual(pane.table.numberOfRows, 0)
        XCTAssertEqual(list.selection, [])
    }

    func testAnotherVersionIsUsedOnlyWhenOneSaysSo() async throws {
        let s = try await stage(), (held, _) = try await names(s), list = held.list
        try await add(s, "gold", "libone.dylib+8")
        var new = Self.one
        new.id = 9
        await restart(s, [Self.shop, new])
        let id = try s.id("gold")
        XCTAssertEqual(s.state("gold"), .otherVersion(probably: Self.header + 8))
        list.selection = [id]
        XCTAssertTrue(list.content(id, .name).isDim)
        XCTAssertEqual(list.content(id, .state).text, "Other version")
        XCTAssertEqual(list.why?.help, .useItHere)
        let before = try await done(s) { await s.own.addressNow(id) }
        XCTAssertNil(before)
        try await done(s) { await list.confirm() }
        XCTAssertEqual(s.state("gold"), .here(Self.header + 8))
        XCTAssertTrue(list.why == nil)
    }

    // MARK: the file

    func testUnreadEntriesAreShownBeforeASaveDropsThem() async throws {
        let s = try await stage()
        var list = KeptFile(KeptList())
        list.frame.names.left = [OwnNameLeft(number: 2, name: "bad\u{202E}one", reason: .wrong(.place))]
        s.own.take(ProcessLabOwnNames.Book(list, first: s.own.reserve()))
        await settle(s)
        guard case .asItWas = s.own.forFile else { return XCTFail("nothing was changed: the file's part goes back") }
        try await add(s, "gold", "libone.dylib+8")
        guard case .sayFirst(let words) = s.own.forFile else { return XCTFail("a save would drop the entry unseen") }
        XCTAssertEqual(words, "1 name of the file could not be read.")
        XCTAssertFalse(s.own.unreadLines().joined().contains("\u{202E}"))
        let (held, _) = try await names(s)
        XCTAssertNotNil(held.window)
        XCTAssertFalse(s.own.isUnreadSeen, "to have them on screen is no answer")
        s.own.unreadWasSeen()
        guard case .names(let all) = s.own.forFile else { return XCTFail("now they were seen") }
        XCTAssertEqual(all.count, 1)
        var file = KeptFile(KeptList())
        s.own.wasSaved(try XCTUnwrap(s.own.put(into: &file, isSaving: true)))
        XCTAssertNil(s.own.unreadWords)
    }

    func testTheNamesOfAnAddedFile() async throws {
        let s = try await stage()
        try await add(s, "gold", "libone.dylib+8")
        let part = OwnNamesPart(s.own.names)
        try await done(s) { _ = await s.own.deleteAll() }
        let plan = try await done(s) { await s.own.merged(with: part) }.get()
        var more = OwnNamesPart()
        more.left = [OwnNameLeft(number: 1, name: nil, reason: .missing(.name))]
        let why = try await done(s) { [more] in await s.own.merge(plan, unread: more) }
        XCTAssertNil(why)
        XCTAssertEqual(s.state("gold"), .here(Self.header + 8))
        guard case .sayFirst = s.own.forFile else { return XCTFail("the unread one of the added file") }
    }

    // MARK: the ground of made-up libraries

    func testTheGroundOfTheFilesOfAProgram() throws {
        let program = NamesRig([Self.shop, Self.one]).names()
        XCTAssertEqual(program.look(), .known)
        let modules = try XCTUnwrap(program.modules), run = OwnNameRun(pid: 7, start: 10)
        var names = OwnNames(limits: OwnNamesLimits())
        names.setGround(OwnNameGround(run: run, modules: modules))
        let fixed = try names.add("gold", at: Self.header + 8), loose = try names.add("spot", at: 0x5000), inside = try names.add("start", at: Self.main)
        XCTAssertEqual(names[fixed]?.place.mark, .fixed, "a place in a file")
        XCTAssertEqual(names.state(of: fixed), .here(Self.header + 8))
        XCTAssertEqual(names.state(of: inside), .here(Self.main))
        var moved = Self.one
        moved.slide = 0x3_0000_0000
        let next = NamesRig([Self.shop, moved]).names()
        XCTAssertEqual(next.look(), .known)
        names.setGround(OwnNameGround(run: OwnNameRun(pid: 7, start: 20), modules: try XCTUnwrap(next.modules)))
        XCTAssertEqual(names.state(of: fixed), .here(0x4_0000_0008), "it moves with its file")
        XCTAssertNil(names[loose], "a place in no file goes with the run")
        XCTAssertEqual(names.state(of: inside), .here(Self.main))
    }

    // MARK: pictures

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            let s = try await stage(), (held, _) = try await names(s), window = try XCTUnwrap(held.window)
            func take(_ name: String, _ window: NSWindow) async throws {
                window.appearance = look
                await settle(s)
                let page = try XCTUnwrap(window.contentView)
                page.wantsLayer = true
                page.layoutSubtreeIfNeeded()
                page.displayIfNeeded()
                let size = page.bounds.size
                let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.translateBy(x: 0, y: size.height * 2)
                ctx.scaleBy(x: 2, y: -2)
                try XCTUnwrap(page.layer).render(in: ctx)
                let png = try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(ctx.makeImage())).representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("own-\(name)-\(isDark ? "dark" : "light").png"))
            }
            try await take("1-empty", window)
            s.hands.memory[Self.header + 8] = 0x5000
            for (name, text) in [("health", "libone.dylib+20"), ("player", "[libone.dylib+8]+10"), ("door", "Shop+440"), ("coins", "1004")] { try await add(s, name, text) }
            var new = Self.one
            new.id = 9
            await restart(s, [Self.shop, new])
            _ = try await done(s) { await s.own.setColor([try! s.id("door")], .green) }
            _ = try await done(s) { await s.own.setNote([try! s.id("door")], "opens at noon") }
            held.list.selection = [try s.id("health")]
            try await take("2-names", window)
            try await take("3-sheet", s.own.sheet(for: 0x1008, ""))
            await s.rig.search(3)
            await type(s, "mai")
            try await take("4-goto", s.window)
            var list = KeptFile(KeptList())
            list.frame.names = OwnNamesPart(reading: [
                .object(["name": .text("gold"), "place": .text("program+440"), "build": .text(UUID().uuidString), "note": .text("in the shop")]),
                .object(["name": .text("odd")]), .object(["text": .text("x")]),
            ])
            s.own.take(ProcessLabOwnNames.Book(list, first: s.own.reserve()))
            try await take("5-opened", window)
        }
    }
}
