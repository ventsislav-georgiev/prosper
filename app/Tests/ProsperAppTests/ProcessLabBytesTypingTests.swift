import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProsperClipboard

/// #3461: typing over bytes, the undo of it and two views, over a made-up program and a made-up tool. No window is on screen.
@MainActor
final class ProcessLabBytesTypingTests: XCTestCase {
    private final class Hands {
        var now = 100.0, beats: [() -> LabSessionRig.Beat?] = [], obstacles: [UInt64: MemoryObstacle] = [:], changes: [[MemoryChange]] = [], menus: [NSMenu] = []
        let names = NamesRig([NamesRig.Module(path: "/Applications/Shop.app/Contents/MacOS/Shop", slide: 0, isMain: true, id: 1)])
        /// Questions of the tool that were answered, by name.
        var asked: [String] = []
    }
    private struct Stage {
        let rig: LabSessionRig, program: BytesProgram, kept: KeptTableModel, hand: ProcessLabHand, own: ProcessLabOwnNames, held: ProcessLabBytesWindow, window: NSWindow, undo: UndoManager, hands: Hands
        @MainActor var model: ProcessLabBytes { held.model }
        @MainActor func view() throws -> ByteViewModel { try XCTUnwrap(held.model.view) }
        @MainActor func pane(second: Bool = false) throws -> ByteView {
            let wanted = try XCTUnwrap(second ? held.model.pair?.second : held.model.view)
            return try XCTUnwrap(ProcessLabBytesTypingTests.views(ByteView.self, in: window.contentView).first { $0.model === wanted })
        }
    }
    private nonisolated static let code: UInt64 = 0x1_0000_0000, heap: UInt64 = 0x6000_0000_0000, broken: UInt64 = 0x1_0001_0000
    private static let start = heap + 0x100

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func stage(allowed: Bool = true, size: NSSize? = nil) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), kept = KeptTableModel(locale: Locale(identifier: "en_US")), hand = ProcessLabHand(rig.session, kept)
        let program = BytesProgram([Self.code: (0..<0x10000).map { UInt8(truncatingIfNeeded: $0 % 200) }, Self.broken: [UInt8](repeating: 1, count: 0x4000),
                                    Self.heap: (0..<0x40000).map { UInt8(truncatingIfNeeded: $0 % 251) }], bad: [Self.broken])
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) })
        let own = ProcessLabOwnNames(session: rig.session, now: { hands.now }, run: { $0() }, names: { _ in hands.names.names() })
        let model = ProcessLabBytes(session: rig.session, libraries: { nil }, clock: clock, now: { hands.now }, source: { _ in program }, own: own, hand: hand)
        model.popUp = { menu, _ in hands.menus.append(menu) }
        model.made = { $0.reduceMotion = { true } }
        let held = ProcessLabBytesWindow(model)
        held.present = { _ in }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in false }
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabBytesView.usualSize(scale: ThemeRuntime.scale))
        let s = Stage(rig: rig, program: program, kept: kept, hand: hand, own: own, held: held, window: window, undo: try XCTUnwrap(window.undoManager), hands: hands)
        Pasteboard.general.clearContents()
        addTeardownBlock { @MainActor in
            program.go()
            held.close()
            Pasteboard.general.clearContents()
        }
        model.isVisible = true
        await open(s, allowed: allowed)
        return s
    }
    private func open(_ s: Stage, pid: Int32 = 7, allowed: Bool = true) async {
        await s.rig.open(LabSessionRig.program(pid))
        await eventually("the bytes are there") { s.model.view != nil }
        if allowed {
            s.rig.session.pressChanging()
            await serve(s)
            await s.rig.say(.mayChange(.yes))
        }
        await draw(s)
        s.model.view?.go(to: Self.start...Self.start)
        await draw(s)
        if let pane = try? s.pane() { s.window.makeFirstResponder(pane) }
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<3 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            for view in Self.views(ByteView.self, in: s.window.contentView) {
                view.isCovered = { _ in false }
                view.differentiates = { false }
                view.model.ask()
            }
            await s.rig.settle()
        }
        await eventually("read") { s.model.view?.isIdle != false && s.model.pair?.second.isIdle != false }
    }
    private func beat(_ s: Stage) async {
        for one in s.hands.beats.compactMap({ $0() }) { one.body() }
        await eventually("read") { s.model.view?.isIdle != false && s.model.pair?.second.isIdle != false }
    }
    private func eventually(_ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(isSo(), what)
    }

    // MARK: the tool

    private func answer(_ s: Stage, _ ask: MemoryAsk) -> LabMadeUpTool.Answer {
        switch ask {
        case .change(let list):
            s.hands.asked.append("change")
            s.hands.changes.append(list)
            return .success(.changed(list.map { change in
                if let why = s.hands.obstacles[change.address] { return .notWritable(why) }
                guard let now = s.program.peek(change.address, change.new.count) else { return .notWritable(.nothingThere) }
                guard now == change.expected else { return .otherBytes(now) }
                s.program.put(change.new, at: change.address)
                return .written(old: now)
            }))
        case .values(let spots):
            s.hands.asked.append("values")
            return .success(.values(spots.map { s.program.peek($0.address, $0.count) }))
        case .askToChange:
            s.hands.asked.append("ask")
            return .success(.asking)
        case .takeBack:
            s.hands.asked.append("take back")
            return .success(.takenBack)
        case .letGo: return .success(.holding(0))
        case .hold(let rows): return .success(.holding(rows.count))
        default:
            s.hands.asked.append("other")
            return .failure(.unreadable)
        }
    }
    /// Answers until nothing is asked any more.
    private func serve(_ s: Stage) async {
        var idle = 0
        while idle < 4 {
            if s.hands.names.waiting > 0 {
                s.hands.names.all()
                s.own.come()
            }
            await s.rig.settle()
            guard let ask = s.rig.tool.open.first?.ask else { idle += 1; continue }
            idle = 0
            await s.rig.answer(answer(s, ask))
        }
        end(s)
    }
    /// The next step of the undo is one of its own, as with the next event of the app.
    private func end(_ s: Stage) { if s.undo.groupingLevel > 0 { RunLoop.main.run(mode: .default, before: Date()) } }

    // MARK: the keys

    private func event(_ text: String, _ code: UInt16 = 0, _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private func type(_ s: Stage, _ text: String, second: Bool = false) throws {
        let pane = try s.pane(second: second)
        for letter in text { pane.keyDown(with: try event(String(letter))) }
    }
    private func enter(_ s: Stage) throws { try s.pane().keyDown(with: event("\r", 36)) }
    private func escape(_ s: Stage) throws { try s.pane().keyDown(with: event("\u{1B}", 53)) }
    private func undo(_ s: Stage) throws -> Bool { s.model.key(try event("z", 6, .command), isTyping: false) }
    private func redo(_ s: Stage) throws -> Bool { s.model.key(try event("z", 6, [.command, .shift]), isTyping: false) }
    private func shown(_ view: ByteViewModel, _ address: UInt64, _ count: UInt64) -> [UInt8] {
        (address..<address + count).compactMap { if case .value(let byte) = view.shownBytes[$0] { byte } else { nil } }
    }
    private func there(_ s: Stage, _ count: Int, _ address: UInt64 = start) -> [UInt8] { s.program.peek(address, count) ?? [] }

    // MARK: typing

    func testWhatIsTypedWaitsForReturnAndGoesInOneChange() async throws {
        let s = try await stage(), view = try s.view(), old = there(s, 3)
        try type(s, "1f2")
        XCTAssertEqual(view.typed?.bytes, [0x1F, 0x20 | (old.dropFirst().first ?? 0) & 0x0F], "the other half of the last byte is still that of the program")
        try type(s, "0A")
        XCTAssertEqual(view.typed?.bytes, [0x1F, 0x20, 0xA0 | (old.last ?? 0) & 0x0F])
        try type(s, "7")
        await beat(s)
        XCTAssertEqual(shown(view, Self.start, 3), [0x1F, 0x20, 0xA7], "a reading does not wipe it")
        XCTAssertTrue(view.isTyped(Self.start + 2) && !view.isTyped(Self.start + 3))
        XCTAssertTrue(view.status.contains("3 bytes typed, not written yet"), view.status)
        XCTAssertTrue(view.spoken(row: view.layout.row(of: Self.start)).contains("3 typed, not written yet"))
        await serve(s)
        XCTAssertEqual(there(s, 3), old)
        XCTAssertEqual(s.hands.changes.count, 0, "nothing without Return")
        try enter(s)
        XCTAssertTrue(view.isTyped(Self.start), "on its way it still has its sign")
        await serve(s)
        XCTAssertEqual(s.hands.changes, [[MemoryChange(address: Self.start, new: [0x1F, 0x20, 0xA7], expected: old)]], "one change, with the bytes that were seen")
        XCTAssertEqual(there(s, 3), [0x1F, 0x20, 0xA7])
        XCTAssertTrue(view.typed == nil && view.going.isEmpty)
        XCTAssertEqual(shown(view, Self.start, 3), [0x1F, 0x20, 0xA7], "known without another reading")
        XCTAssertTrue(view.marks(in: Self.start...Self.start + 2).isEmpty, "no change of the program")
    }

    /// #3545: whoever is typing goes on typing there, whatever a script shows.
    func testAScriptNeverMovesWhatAPersonTypes() async throws {
        let s = try await stage(), view = try s.view(), far = Self.heap + 0x20000
        try type(s, "1F")
        XCTAssertEqual(s.model.showForScript(far), ProcessLabScriptWords.typing)
        XCTAssertEqual(view.typed?.start, Self.start)
        XCTAssertEqual(view.typed?.bytes, [0x1F])
        try enter(s)
        XCTAssertFalse(view.going.isEmpty)
        XCTAssertEqual(s.model.showForScript(far), ProcessLabScriptWords.typing, "on its way")
        await serve(s)
        s.model.filling = ""
        XCTAssertEqual(s.model.showForScript(far), ProcessLabScriptWords.typing, "filling")
        s.model.filling = nil
        view.go(to: Self.start...Self.start)
        Pasteboard.general.clearContents()
        Pasteboard.general.setString("01 02 03", forType: .string)
        view.paste()
        XCTAssertNotNil(view.question)
        XCTAssertEqual(s.model.showForScript(far), ProcessLabScriptWords.typing, "asked about")
        view.answer(false)
        XCTAssertEqual(view.selection?.range, Self.start...Self.start)
        XCTAssertNil(s.model.showForScript(far))
        XCTAssertEqual(view.selection?.range, far...far)
    }

    /// #3545: the way there can wait for the regions, and the person begins meanwhile.
    func testAScriptThatArrivesWhileAPersonTypesMovesNothing() async throws {
        let s = try await stage(), view = try s.view(), new: UInt64 = 0x5000_0000
        s.program.add(new, [UInt8](repeating: 3, count: 0x4000))
        XCTAssertNil(s.model.showForScript(new))
        try type(s, "1F")
        await eventually("the script was told off") { s.model.message != nil || view.typed == nil }
        XCTAssertEqual(s.model.message, ProcessLabScriptWords.typing)
        XCTAssertEqual(view.typed?.start, Self.start)
        XCTAssertEqual(view.typed?.bytes, [0x1F])
        XCTAssertEqual(view.selection?.range.contains(new), false)
    }

    /// #3545
    func testAScriptThatShowsManyPlacesIsOneStepBack() async throws {
        let s = try await stage(), view = try s.view(), before = s.model.back.count
        for step in 1...130 { XCTAssertNil(s.model.showForScript(Self.heap + UInt64(step) * 0x400)) }
        XCTAssertEqual(s.model.back.count, before + 1)
        s.model.goBack()
        XCTAssertEqual(view.selection?.range, Self.start...Self.start, "where the person was")
        XCTAssertNil(s.model.showForScript(Self.heap + 0x400))
        view.go(to: Self.start + 8...Self.start + 8)
        XCTAssertNil(s.model.showForScript(Self.heap + 0x800))
        XCTAssertEqual(s.model.back.count, before + 2, "the person went on from there")
    }

    func testEscapeDropsAndDeleteTakesBack() async throws {
        let s = try await stage(), view = try s.view(), old = there(s, 2)
        try type(s, "1F20")
        try s.pane().keyDown(with: event("\u{7F}", 51))
        XCTAssertEqual(view.typed?.bytes, [0x1F])
        try escape(s)
        await serve(s)
        XCTAssertTrue(view.typed == nil)
        XCTAssertEqual(view.selection?.range.lowerBound, Self.start, "back where it began")
        XCTAssertEqual(shown(view, Self.start, 2), old)
        XCTAssertEqual(s.hands.changes, [], "Escape writes nothing")
        try enter(s)
        await serve(s)
        XCTAssertEqual(s.hands.changes, [])
        XCTAssertFalse(s.undo.canUndo)
    }

    func testTheCaretPutElsewhereByHandWritesAndLettersGoIntoTheText() async throws {
        let s = try await stage(), view = try s.view()
        view.isText = true
        try type(s, "Hi z")
        XCTAssertEqual(view.typed?.bytes, Array("Hi z".utf8))
        view.select(Self.start + 0x20)
        XCTAssertEqual(view.selection?.range.lowerBound, Self.start + 0x20)
        await serve(s)
        XCTAssertEqual(there(s, 4), Array("Hi z".utf8))
        XCTAssertEqual(s.hands.changes.count, 1)
        try type(s, "\u{4E2D}")
        XCTAssertTrue(view.typed == nil)
        XCTAssertTrue(view.problem?.contains("no such character") == true, view.problem ?? "")
        view.isText = false
        try type(s, "g")
        XCTAssertTrue(view.typed == nil, "no digit")
        view.way = .signed4
        try type(s, "1")
        XCTAssertTrue(view.typed == nil)
        XCTAssertTrue(view.problem?.contains("single bytes") == true, view.problem ?? "")
    }

    /// Whatever AppKit does with the keys of a window that closes: without Return, or the caret put elsewhere by hand, nothing is written.
    func testNothingElseWritesWhatIsTyped() async throws {
        let ways: [(String, Bool, @MainActor (Stage) async throws -> Void)] = [
            ("the window closes", true, { $0.window.close() }),
            ("the program ends", true, { await $0.rig.say(.over(MemoryOver(.ended, "The program has ended."))) }),
            ("split", true, { $0.model.split() }),
            ("Go To", true, { $0.model.show(Self.heap + 0x3000) }),
            ("Back", true, { $0.model.goBack() }),
            ("the view leaves the window", true, { $0.window.contentViewController = nil }),
            ("the keys go to a field", false, { s in XCTAssertTrue(s.model.key(try self.event("f", 3, .command), isTyping: false)) }),
        ]
        for (name, isDropped, run) in ways {
            let s = try await stage(), view = try s.view(), old = there(s, 2)
            s.model.show(Self.heap + 0x2000)
            s.model.show(Self.start)
            await draw(s)
            let pane = try s.pane()
            XCTAssertTrue(s.window.makeFirstResponder(pane))
            XCTAssertTrue(s.window.firstResponder === pane)
            try type(s, "1F20")
            XCTAssertEqual(view.typed?.bytes.count, 2, name)
            try await run(s)
            s.window.contentView?.layoutSubtreeIfNeeded()
            await serve(s)
            XCTAssertEqual(s.hands.changes, [], name)
            XCTAssertEqual(there(s, 2), old, name)
            XCTAssertEqual(view.typed == nil, isDropped, name)
            s.held.close()
        }
    }

    /// #3477
    func testARightClickLeavesWhatIsTypedAlone() async throws {
        let s = try await stage(), view = try s.view(), pane = try s.pane(), old = there(s, 2)
        func far() -> NSPoint { NSPoint(x: pane.look.pad + (CGFloat(view.layout.column(number: 3)) + 0.5) * pane.look.advance, y: pane.room.minY + 6.5 * pane.look.rowHeight) }
        func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items.flatMap { [$0] + ($0.submenu.map(all) ?? []) } }
        let other = pane.address(at: far())
        XCTAssertFalse((Self.start...Self.start + 2).contains(other))
        try type(s, "1F2")
        let typed = view.typed, chosen = view.selection
        XCTAssertEqual(typed?.bytes.count, 2)
        _ = pane.menu(at: far())
        XCTAssertEqual(view.typed, typed)
        XCTAssertEqual(view.selection, chosen, "the caret stays")
        let place = pane.convert(far(), to: nil)
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseDragged] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: place, modifierFlags: .control, timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if kind == .leftMouseDown { pane.mouseDown(with: click) } else { pane.mouseDragged(with: click) }
            XCTAssertEqual(view.typed, typed, "\(kind.rawValue)")
            XCTAssertEqual(view.selection, chosen, "\(kind.rawValue)")
        }
        await serve(s)
        XCTAssertEqual(s.hands.changes, [], "a look at the menu writes nothing")
        // The rest of the digit goes where it belongs.
        try type(s, "0")
        XCTAssertEqual(view.typed?.bytes, [0x1F, 0x20])
        // And no item of the menu writes it.
        let count = all(pane.menu(at: far())).count
        XCTAssertGreaterThan(count, 20)
        for number in 0..<count {
            (view.way, view.length, view.start, view.isText, s.model.filling) = (.hex1, nil, nil, false, nil)
            view.dropTyped()
            view.go(to: Self.start...Self.start)
            await draw(s)
            try type(s, "1F20")
            XCTAssertEqual(view.typed?.bytes, [0x1F, 0x20])
            let item = all(pane.menu(at: far())).dropFirst(number).first
            if let item = item as? ProcessMenuItem, item.isEnabled { item.press() }
            await serve(s)
            XCTAssertEqual(s.hands.changes, [], item?.title ?? "")
        }
        XCTAssertEqual(there(s, 2), old)
        // Nothing typed: it chooses what is under it, as ever.
        (view.way, view.length, view.start) = (.hex1, nil, nil)
        view.dropTyped()
        view.go(to: Self.start...Self.start)
        await draw(s)
        let under = pane.address(at: far())
        _ = pane.menu(at: far())
        XCTAssertEqual(view.selection?.range, under...under)
        await serve(s)
    }

    func testAnotherPlaceSaysThatNothingWasWritten() async throws {
        let s = try await stage(), view = try s.view()
        try type(s, "1F20")
        s.model.show(Self.heap + 0x3000)
        XCTAssertEqual(view.problem, "2 bytes typed were not written.")
        XCTAssertEqual(view.selection?.range.lowerBound, Self.heap + 0x3000)
    }

    func testClosingTheSplitDropsWhatIsTypedInBoth() async throws {
        for isSecond in [false, true] {
            let s = try await stage()
            s.model.split()
            await draw(s)
            let view = try XCTUnwrap(isSecond ? s.model.pair?.second : s.model.view), pane = try s.pane(second: isSecond)
            view.go(to: Self.start...Self.start)
            s.window.makeFirstResponder(pane)
            XCTAssertEqual(s.model.isSecond, isSecond, "the view with the keys")
            try type(s, "1F", second: isSecond)
            XCTAssertEqual(view.typed?.bytes, [0x1F])
            s.model.unsplit()
            await draw(s)
            await serve(s)
            XCTAssertTrue(view.typed == nil)
            XCTAssertEqual(s.hands.changes, [], "\(isSecond)")
            s.held.close()
        }
    }

    // MARK: the yes

    func testWithoutTheYesNothingCanBeTypedAndTheButtonAsks() async throws {
        let s = try await stage(allowed: false), view = try s.view()
        XCTAssertFalse(s.model.isLocked)
        try type(s, "1F")
        XCTAssertTrue(view.typed == nil)
        XCTAssertTrue(s.model.isLocked)
        await serve(s)
        XCTAssertEqual(s.hands.asked, [], "a digit asks for nothing")
        s.model.pressChanging()
        await serve(s)
        XCTAssertEqual(s.hands.asked, ["ask"])
        await s.rig.say(.mayChange(.yes))
        XCTAssertFalse(s.model.isLocked, "the line goes with the yes")
        try type(s, "1F")
        XCTAssertEqual(view.typed?.bytes, [0x1F])
        // The yes is taken back before Return.
        await s.rig.say(.mayChange(.takenBack))
        try enter(s)
        await serve(s)
        XCTAssertEqual(s.hands.changes, [])
        XCTAssertEqual(view.typed?.bytes, [0x1F], "it is there to be tried again")
        XCTAssertTrue(s.model.isLocked)
    }

    // MARK: what the program has by then

    func testOverChangedBytesNothingIsWrittenAndItSaysWhatLiesThere() async throws {
        let s = try await stage(), view = try s.view()
        try type(s, "1F20")
        s.program.put([0xAA, 0xBB], at: Self.start)
        try enter(s)
        await serve(s)
        XCTAssertEqual(there(s, 2), [0xAA, 0xBB])
        XCTAssertEqual(s.model.message, "Nothing was written: the program has other bytes at 600000000100 by now, AA BB.")
        XCTAssertEqual(view.typed?.bytes, [0x1F, 0x20], "still there")
        XCTAssertFalse(s.undo.canUndo)
        try enter(s)
        await serve(s)
        XCTAssertEqual(there(s, 2), [0x1F, 0x20], "over the bytes that it has said")
        XCTAssertEqual(s.hands.changes.last?.first?.expected, [0xAA, 0xBB])
    }

    func testWhatCannotBeWrittenIsRefusedWithItsReason() async throws {
        let s = try await stage(), view = try s.view(), old = there(s, 1)
        s.hands.obstacles[Self.start] = .protected
        try type(s, "1F")
        try enter(s)
        await serve(s)
        XCTAssertEqual(there(s, 1), old)
        XCTAssertTrue(view.typed == nil && view.going.isEmpty)
        XCTAssertEqual(shown(view, Self.start, 1), old)
        XCTAssertEqual(s.model.message, "Nothing was written at 600000000100. \(KeptWords.miss(.readOnly))")
        XCTAssertFalse(s.undo.canUndo)
        view.go(to: Self.broken...Self.broken)
        await draw(s)
        try type(s, "1")
        XCTAssertTrue(view.typed == nil)
        XCTAssertTrue(view.problem?.contains("cannot be read") == true, view.problem ?? "")
    }

    // MARK: undo

    func testUndoAndRedoGoStepByStepAndLeaveWhatTheProgramWrote() async throws {
        let s = try await stage(), old = there(s, 1)
        for text in ["11", "22", "33"] {
            try s.view().select(Self.start)
            try type(s, text)
            try enter(s)
            await serve(s)
        }
        XCTAssertEqual(there(s, 1), [0x33])
        XCTAssertEqual(s.undo.undoActionName, "Typed Bytes")
        XCTAssertTrue(try undo(s))
        await serve(s)
        XCTAssertEqual(there(s, 1), [0x22])
        XCTAssertEqual(s.model.message, "Took back 1 byte at 600000000100.")
        XCTAssertTrue(try undo(s))
        await serve(s)
        XCTAssertEqual(there(s, 1), [0x11])
        XCTAssertTrue(try redo(s))
        await serve(s)
        XCTAssertEqual(there(s, 1), [0x22])
        XCTAssertTrue(try undo(s))
        await serve(s)
        s.program.put([0x77], at: Self.start)
        XCTAssertTrue(try undo(s))
        await serve(s)
        XCTAssertEqual(there(s, 1), [0x77], "not over what the program wrote")
        XCTAssertEqual(s.model.message, "Nothing was changed: the program has other bytes at 600000000100 by now, 77.")
        XCTAssertNotEqual(old, [0x77])
        // While something is typed, Command-Z drops only that.
        try s.view().select(Self.start)
        try type(s, "4")
        let changes = s.hands.changes.count
        XCTAssertTrue(try undo(s))
        await serve(s)
        XCTAssertTrue(try s.view().typed == nil)
        XCTAssertEqual(s.hands.changes.count, changes)
        XCTAssertFalse(s.model.key(try event("z", 6, .command), isTyping: true), "a field has its own")
    }

    /// #3477: the tool puts a held value back a moment later, and the window says so.
    func testBytesOverAHeldValueSayThatTheListPutsItBack() async throws {
        let ways: [(KeptHoldWay, String)] = [(.still, "The list holds a value there and puts it back."), (.up, "The list holds a value there and may put it back.")]
        for (way, words) in ways {
            let s = try await stage(), view = try s.view()
            func write(_ text: String, at address: UInt64) async throws {
                view.go(to: address...address)
                try type(s, text)
                try enter(s)
                await serve(s)
            }
            // Four bytes from 0x104 on.
            let ids = s.kept.add([KeptTableRig.row("health", Self.start + 4, .int32)])
            end(s)
            s.hand.hold(Set(ids), way)
            await serve(s)
            XCTAssertEqual(s.hand.held, 1)
            try await write("1F", at: Self.start + 3)
            XCTAssertEqual(there(s, 1, Self.start + 3), [0x1F])
            XCTAssertNil(s.model.message, "before it")
            try await write("1F", at: Self.start + 8)
            XCTAssertEqual(there(s, 1, Self.start + 8), [0x1F])
            XCTAssertNil(s.model.message, "behind it")
            try await write("1F20", at: Self.start + 3)
            XCTAssertEqual(s.model.message, "Wrote 2 bytes at 600000000103. \(words)", "its first byte")
            try await write("1F20", at: Self.start + 7)
            XCTAssertEqual(s.model.message, "Wrote 2 bytes at 600000000107. \(words)", "its last byte")
            XCTAssertTrue(try undo(s))
            await serve(s)
            XCTAssertEqual(s.model.message, "Took back 2 bytes at 600000000107. \(words)")
            XCTAssertTrue(try redo(s))
            await serve(s)
            XCTAssertEqual(s.model.message, "Wrote again 2 bytes at 600000000107. \(words)")
            s.hand.letAllGo()
            await serve(s)
            XCTAssertEqual(s.hand.held, 0)
            try await write("21", at: Self.start + 4)
            XCTAssertEqual(there(s, 1, Self.start + 4), [0x21])
            XCTAssertNil(s.model.message, "let go")
            s.held.close()
        }
    }

    func testTheUndoIsGoneWithTheProgram() async throws {
        let s = try await stage()
        try type(s, "11")
        try enter(s)
        await serve(s)
        XCTAssertTrue(s.undo.canUndo)
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        s.hand.forget()
        XCTAssertFalse(s.undo.canUndo)
        XCTAssertFalse(try undo(s))
        await open(s, pid: 8)
        XCTAssertFalse(s.undo.canUndo || s.undo.canRedo)
        let changes = s.hands.changes.count
        _ = try undo(s)
        await serve(s)
        XCTAssertEqual(s.hands.changes.count, changes, "nothing is written into the next program")
    }

    /// The write that the tool has already is ended there; the one behind it never begins, and neither leaves an undo.
    func testAWindowThatClosesWhileItWrites() async throws {
        let s = try await stage(), view = try s.view(), undo = s.undo, later = there(s, 1, Self.start + 0x40)
        try type(s, "11")
        try enter(s)
        view.select(Self.start + 0x40)
        try type(s, "22")
        try enter(s)
        await eventually("the first is asked") { s.rig.tool.open.contains { if case .change = $0.ask { true } else { false } } }
        XCTAssertEqual(view.going.count, 2)
        s.window.close()
        await serve(s)
        XCTAssertEqual(there(s, 1), [0x11])
        XCTAssertEqual(there(s, 1, Self.start + 0x40), later)
        XCTAssertEqual(s.hands.changes.count, 1)
        XCTAssertFalse(undo.canUndo || undo.canRedo)
        XCTAssertNil(s.model.message)
        XCTAssertTrue(view.going.isEmpty && view.typed == nil, "no byte is held")
    }

    /// Command-Z is under way when the window closes.
    func testAWindowThatClosesWhileItTakesBack() async throws {
        let s = try await stage(), manager = s.undo, old = there(s, 1)
        try type(s, "11")
        try enter(s)
        await serve(s)
        XCTAssertTrue(try undo(s))
        await eventually("asked") { s.rig.tool.open.contains { if case .change = $0.ask { true } else { false } } }
        s.window.close()
        await serve(s)
        XCTAssertEqual(there(s, 1), old, "it was under way")
        XCTAssertFalse(manager.canUndo || manager.canRedo)
    }

    // MARK: paste and fill

    func testAPasteLongerThanTheSelectionAsksOnce() async throws {
        let s = try await stage(), view = try s.view()
        XCTAssertNotEqual(Pasteboard.general.name, .general, "the board of the tests")
        Pasteboard.general.setString("AA bb 0xCC", forType: .string)
        view.select(Self.start + 1, extending: true)
        view.paste()
        XCTAssertTrue(view.typed == nil)
        XCTAssertEqual(view.questionWords, "3 bytes are on the clipboard and 2 are selected. Paste past the selection?")
        view.answer(false)
        XCTAssertTrue(view.typed == nil && view.question == nil)
        view.paste()
        view.answer(true)
        XCTAssertEqual(view.typed?.bytes, [0xAA, 0xBB, 0xCC])
        view.paste()
        XCTAssertTrue(view.problem?.contains("First write") == true, "what stands there is neither written nor lost")
        XCTAssertEqual(view.typed?.bytes.count, 3)
        await serve(s)
        XCTAssertEqual(s.hands.changes, [], "a paste waits for Return too")
        try enter(s)
        await serve(s)
        XCTAssertEqual(there(s, 3), [0xAA, 0xBB, 0xCC])
        view.select(Self.start)
        view.select(Self.start + 7, extending: true)
        view.paste()
        XCTAssertTrue(view.question == nil, "it is no longer than the selection")
        XCTAssertEqual(view.typed?.bytes.count, 3, "and fills no more than it has")
        try escape(s)
        for (text, word) in [("AA ??", "could not be read"), ("AA zz", "Word 2"), ("", "no text")] {
            Pasteboard.general.clearContents()
            if !text.isEmpty { Pasteboard.general.setString(text, forType: .string) }
            view.paste()
            XCTAssertTrue(view.typed == nil)
            XCTAssertTrue(view.problem?.contains(word) == true, "\(text): \(view.problem ?? "")")
        }
        // Digits typed while the question stands answer it with no.
        Pasteboard.general.setString("AA BB", forType: .string)
        view.select(Self.start)
        view.paste()
        XCTAssertTrue(view.question != nil)
        try type(s, "12")
        XCTAssertTrue(view.question == nil)
        view.answer(true)
        XCTAssertEqual(view.typed?.bytes, [0x12])
    }

    func testFillTakesOneByteOverTheSelection() async throws {
        let s = try await stage(), view = try s.view()
        view.select(Self.start + 0x0F, extending: true)
        view.onFill()
        XCTAssertEqual(s.model.filling, "")
        s.model.filling = "90 90"
        s.model.endFilling(true)
        XCTAssertEqual(s.model.filling, "90 90", "it stays, and says why")
        XCTAssertNotNil(s.model.message)
        s.model.filling = "90"
        s.model.endFilling(true)
        XCTAssertEqual(view.typed?.bytes, [UInt8](repeating: 0x90, count: 16))
        try enter(s)
        await serve(s)
        XCTAssertEqual(there(s, 17), [UInt8](repeating: 0x90, count: 16) + [UInt8(0x110 % 251)])
        // More than is on screen is read first, and what is typed meanwhile is not replaced by it.
        view.select(Self.start)
        view.select(Self.start + 0x7FFF, extending: true)
        s.program.hold()
        view.fill(0)
        await eventually("reads") { s.program.waiting > 0 }
        try type(s, "12")
        s.program.go()
        await eventually("read") { view.isIdle }
        await s.rig.settle()
        XCTAssertEqual(view.typed?.bytes, [0x12])
        try escape(s)
        view.select(Self.start)
        view.select(Self.start + 0x7FFF, extending: true)
        view.fill(0)
        await eventually("read") { view.typed != nil }
        XCTAssertEqual(view.typed?.bytes.count, 0x8000)
        try enter(s)
        await serve(s)
        XCTAssertEqual(there(s, 0x8000), [UInt8](repeating: 0, count: 0x8000))
        XCTAssertEqual(s.program.readsOnMain, 0)
    }

    /// #3477: the field with the keys, if one has them: all fields share one editor.
    private func keyField(_ s: Stage) -> NSTextField? { (s.window.firstResponder as? NSTextView)?.delegate as? NSTextField }
    private func fillField(_ s: Stage) -> NSTextField? {
        s.window.contentView?.layoutSubtreeIfNeeded()
        return Self.views(NSTextField.self, in: s.window.contentView).first { $0.accessibilityLabel() == ProcessLabBytesView.fillVoice }
    }

    /// #3477: what lies below a long paste or fill is read first. Who is in another field by then keeps the keys.
    func testALatePasteLeavesTheKeysWhereThePersonIs() async throws {
        enum Press: CaseIterable { case paste, pasteAll, fill }
        enum Then: CaseIterable { case stays, find, goTo }
        let count = 0x4000, text = [String](repeating: "90", count: 0x4000).joined(separator: " ")
        for press in Press.allCases {
            for then in Then.allCases {
                let name = "\(press), \(then)", s = try await stage(), view = try s.view(), pane = try s.pane(), old = there(s, count)
                let find = try XCTUnwrap(s.model.findField?.view), goTo = try XCTUnwrap(s.model.goTo.field?.view)
                Pasteboard.general.setString(text, forType: .string)
                if press != .pasteAll { view.select(Self.start + UInt64(count) - 1, extending: true) }
                await draw(s)
                XCTAssertTrue(s.window.firstResponder === pane, name)
                switch press {
                case .paste:
                    s.program.hold()
                    view.paste()
                case .pasteAll:
                    view.paste()
                    XCTAssertTrue(view.question != nil, name)
                    // The keys are in a field when the button is pressed: they come to the view all the same.
                    s.window.makeFirstResponder(goTo)
                    XCTAssertTrue(keyField(s) === goTo, name)
                    s.program.hold()
                    view.answer(true)
                case .fill:
                    view.onFill()
                    await eventually("\(name): the field has the keys") { self.fillField(s).map { $0 === self.keyField(s) } ?? false }
                    s.model.filling = "90"
                    s.program.hold()
                    s.model.endFilling(true)
                    if then == .stays { await eventually("\(name): the field is gone") { self.fillField(s) == nil } }
                }
                await eventually("\(name): reads") { s.program.waiting > 0 }
                XCTAssertTrue(view.typed == nil, name)
                let field: NSTextField? = switch then {
                case .stays: nil
                case .find: find
                // Paste All was pressed with the keys in Go To already.
                case .goTo: press == .pasteAll ? find : goTo
                }
                if let field {
                    s.window.makeFirstResponder(field)
                    XCTAssertTrue(keyField(s) === field, name)
                }
                s.program.go()
                await eventually("\(name): typed") { view.typed != nil }
                XCTAssertEqual(view.typed?.bytes.count, count, name)
                guard let field else {
                    XCTAssertTrue(s.window.firstResponder === pane, "\(name): the view has the keys")
                    s.held.close()
                    continue
                }
                XCTAssertTrue(keyField(s) === field, "\(name): the keys stay")
                await serve(s)
                XCTAssertEqual(s.hands.changes, [], name)
                // Return there is for that field.
                if field === goTo { s.model.goTo.type("600000003000") } else { (s.model.find.kind, s.model.find.text) = (.bytes, "01 02 03") }
                await serve(s)
                s.window.contentView?.layoutSubtreeIfNeeded()
                (s.window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                for _ in 0..<4 { await serve(s) }
                await eventually("\(name): Return did its own") { view.typed == nil }
                await serve(s)
                XCTAssertEqual(s.hands.changes, [], name)
                XCTAssertEqual(there(s, count), old, name)
                XCTAssertEqual(view.problem, "16,384 bytes typed were not written.", name)
                s.held.close()
            }
        }
    }

    // MARK: two views

    func testLinkedViewsKeepTheirDistance() async throws {
        let s = try await stage(), first = try s.view()
        s.model.split()
        await draw(s)
        let pair = try XCTUnwrap(s.model.pair), second = pair.second
        first.go(to: ByteViewModel.Place(top: Self.heap + 0x1000, selection: nil))
        second.go(to: ByteViewModel.Place(top: Self.code + 0x80, selection: nil))
        let other = second.place.top
        first.scroll(by: 4)
        XCTAssertEqual(second.place.top, other, "not linked")
        first.scroll(by: -4)
        pair.link(true)
        first.scroll(by: 5)
        XCTAssertEqual(second.place.top, other + 5 * 16)
        second.scroll(by: -2)
        XCTAssertEqual(first.place.top, Self.heap + 0x1000 + 3 * 16)
        // Beyond the first address the second one waits there, and comes back to where it was.
        first.scroll(to: 0)
        XCTAssertEqual(second.place.top, 0)
        first.scroll(to: first.layout.row(of: Self.heap + 0x1000))
        XCTAssertEqual(second.place.top, other)
        // One goes elsewhere: from there on both go on.
        s.model.show(Self.heap + 0x8000)
        XCTAssertEqual(second.place.top, other)
        let top = first.place.top
        second.scroll(by: 3)
        XCTAssertEqual(first.place.top, top + 3 * 16)
    }

    func testDifferencesAreMarkedCountedAndGoneTo() async throws {
        let s = try await stage(), first = try s.view()
        let same = [UInt8](repeating: 5, count: 0x4000)
        s.program.put(same, at: Self.heap)
        s.program.put(same, at: Self.heap + 0x10000)
        for place in [0x12, 0x13, 0x3000] as [UInt64] { s.program.put([6], at: Self.heap + 0x10000 + place) }
        s.model.split()
        let pair = try XCTUnwrap(s.model.pair), second = pair.second
        first.go(to: ByteViewModel.Place(top: Self.heap, selection: nil))
        second.go(to: ByteViewModel.Place(top: Self.heap + 0x10000, selection: nil))
        await draw(s)
        await beat(s)
        await s.rig.settle()
        XCTAssertEqual(first.differences, [Self.heap + 0x12, Self.heap + 0x13])
        XCTAssertEqual(second.differences, [Self.heap + 0x10012, Self.heap + 0x10013])
        XCTAssertEqual(pair.words, "\u{2260} 2 bytes differ on screen")
        XCTAssertTrue(first.spoken(row: first.layout.row(of: Self.heap + 0x10)).contains("2 different from the other view"))
        func look(_ way: ByteFind.Way) async {
            s.model.difference(way)
            await eventually("looked") { !pair.isLooking }
        }
        await look(.next)
        XCTAssertEqual(first.selection?.range.lowerBound, Self.heap + 0x12)
        XCTAssertEqual(second.selection?.range.lowerBound, Self.heap + 0x10012)
        await look(.next)
        XCTAssertEqual(first.selection?.range.lowerBound, Self.heap + 0x3000, "the next run, not the next byte")
        XCTAssertEqual(second.selection?.range.lowerBound, Self.heap + 0x13000)
        await look(.back)
        XCTAssertEqual(first.selection?.range.lowerBound, Self.heap + 0x12, "the first byte of the run before")
        s.model.goBack()
        XCTAssertEqual(first.selection?.range.lowerBound, Self.heap + 0x3000)
        XCTAssertEqual(s.program.readsOnMain, 0)
    }

    func testAByteThatCannotBeReadIsNeverEqual() {
        XCTAssertEqual(ByteDifference.pair(.hole, .value(0)), .differs)
        XCTAssertEqual(ByteDifference.pair(.value(0), .hole), .differs)
        XCTAssertEqual(ByteDifference.pair(.hole, .hole), .unknown)
        XCTAssertEqual(ByteDifference.pair(.value(1), .value(1)), .equal)
        XCTAssertEqual(ByteDifference.pair(.value(1), .value(2)), .differs)
        XCTAssertEqual(ByteDifference.pair(.late, .value(2)), .late)
        let one = SeenBytes(start: 0x1000, bytes: [1, nil, nil, 4]), other = SeenBytes(start: 0x2000, bytes: [1, nil, 0, 5])
        let found = ByteDifference(one, 0x1000...0x1003, other, way: 0x1000)
        XCTAssertEqual(found.places, [0x1002, 0x1003])
        XCTAssertEqual(found.unknown, 1)
        XCTAssertEqual(ByteDifference.moved(5, by: -9), 0)
    }

    func testTheSecondViewReadsOnlyWhileItIsThere() async throws {
        let s = try await stage(), first = try s.view()
        XCTAssertEqual(first.most, ByteViewModel.mostLive)
        s.model.split()
        await draw(s)
        let second = try XCTUnwrap(s.model.pair?.second)
        XCTAssertLessThanOrEqual(first.most + second.most, ByteViewModel.mostLive, "one limit for both")
        second.go(to: ByteViewModel.Place(top: Self.code, selection: nil))
        await draw(s)
        func readsOfSecond() -> Int { s.program.reads.flatMap { $0 }.filter { $0.address < Self.code + 0x10000 }.count }
        let before = readsOfSecond()
        await beat(s)
        XCTAssertGreaterThan(readsOfSecond(), before, "both are read again")
        let last = readsOfSecond()
        s.model.unsplit()
        XCTAssertEqual(first.most, ByteViewModel.mostLive)
        second.ask()
        await beat(s)
        await eventually("nothing is on its way") { second.isIdle }
        await draw(s)
        await beat(s)
        XCTAssertEqual(readsOfSecond(), last, "closed it reads nothing")
        XCTAssertEqual(s.hands.beats.compactMap { $0() }.count, 1)
        XCTAssertEqual(Self.views(ByteView.self, in: s.window.contentView).count, 1)
    }

    /// What is typed in one view is shown in the other once it is written.
    func testBothViewsShowWhatWasWritten() async throws {
        let s = try await stage(), first = try s.view()
        s.model.split()
        await draw(s)
        let second = try XCTUnwrap(s.model.pair?.second)
        for view in [first, second] { view.go(to: Self.start...Self.start) }
        await draw(s)
        s.window.makeFirstResponder(try s.pane())
        try type(s, "EE")
        XCTAssertFalse(second.isTyped(Self.start))
        try enter(s)
        await serve(s)
        XCTAssertEqual(second.shownBytes[Self.start], .value(0xEE))
    }

    // MARK: go to

    func testGoToKnowsOwnNamesAndCompletesThem() async throws {
        let s = try await stage(), view = try s.view()
        s.own.set(.lab, isVisible: true)        // its window stands behind this one
        await serve(s)
        let added = Task { await s.own.add("health", at: Self.heap + 0x200) }
        for _ in 0..<4 { await serve(s) }
        let refusal = await added.value
        XCTAssertNil(refusal)
        s.model.goTo.type("hea")
        for _ in 0..<4 { await serve(s) }
        XCTAssertEqual(s.model.goTo.rows.map(\.text), ["health"])
        s.model.goTo.down()
        s.model.goToTyped()
        for _ in 0..<4 { await serve(s) }
        XCTAssertEqual(s.model.goTo.text, "health", "Return takes the chosen name")
        XCTAssertEqual(view.selection?.range.lowerBound, Self.start, "and goes nowhere yet")
        s.model.goTo.type("health+8")
        for _ in 0..<4 { await serve(s) }
        s.model.goToTyped()
        for _ in 0..<4 { await serve(s) }
        XCTAssertEqual(view.selection?.range.lowerBound, Self.heap + 0x208)
    }

    // MARK: look

    func testTheSplitFitsTheSmallestWindow() async throws {
        let s = try await stage(size: ProcessLabBytesView.smallestSize(scale: ThemeRuntime.scale)), pane = try s.pane()
        s.model.split()
        await draw(s)
        XCTAssertTrue(try s.pane() === pane, "the first view stays as it is")
        XCTAssertTrue(s.window.firstResponder === pane, "with its keys")
        let page = try XCTUnwrap(s.window.contentView), below = try s.pane(second: true)
        XCTAssertLessThanOrEqual(page.fittingSize.width, page.bounds.width + 0.5)
        let frames = [pane, below].map { $0.convert($0.bounds, to: nil) }
        XCTAssertEqual(frames.first?.minX ?? 0, frames.last?.minX ?? 1, accuracy: 1, "narrow, one is below the other")
        XCTAssertGreaterThan(frames.first?.minY ?? 0, frames.last?.maxY ?? 0)
        for frame in frames { XCTAssertGreaterThan(frame.height, 40) }
        s.window.setContentSize(NSSize(width: 1_300 * ThemeRuntime.scale, height: 640 * ThemeRuntime.scale))
        await draw(s)
        let wide = [try s.pane(), try s.pane(second: true)].map { $0.convert($0.bounds, to: nil) }
        XCTAssertLessThanOrEqual(wide.first?.maxX ?? 1, wide.last?.minX ?? 0, "beside it")
        XCTAssertTrue(s.window.firstResponder === pane)
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            let s = try await stage()
            s.window.appearance = look
            func take(_ name: String) async throws {
                await draw(s)
                let page = try XCTUnwrap(s.window.contentView)
                for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                let png = try XCTUnwrap(picture.representation(using: .png, properties: [:])), file = "typing-\(name)-\(isDark ? "dark" : "light").png"
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
            }
            try type(s, "DEADBEEF4")
            try await take("1-typed")
            s.program.put([0xAA], at: Self.start)
            try enter(s)
            await serve(s)
            try await take("2-refused")
            try escape(s)
            s.program.put([UInt8](repeating: 5, count: 0x1000), at: Self.heap)
            s.program.put([UInt8](repeating: 5, count: 0x1000), at: Self.heap + 0x10000)
            for place in [0x12, 0x13, 0x47, 0x80] as [UInt64] { s.program.put([0x41], at: Self.heap + 0x10000 + place) }
            s.model.split()
            await draw(s)
            s.model.view?.go(to: ByteViewModel.Place(top: Self.heap, selection: nil))
            s.model.pair?.second.go(to: ByteViewModel.Place(top: Self.heap + 0x10000, selection: nil))
            s.model.pair?.link(true)
            await draw(s)
            await beat(s)
            try await take("3-below")
            s.window.setContentSize(NSSize(width: 1_300 * ThemeRuntime.scale, height: 640 * ThemeRuntime.scale))
            await draw(s)
            s.model.goTo.type("0x6000")
            await serve(s)
            try await take("4-beside")
            s.held.close()
        }
    }
}
