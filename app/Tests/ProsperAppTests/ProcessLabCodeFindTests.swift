import AppKit
import Combine
@testable import InstructionLines
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3525: the small window that finds instructions, over a made-up program, in windows that are never on screen.
@MainActor
final class ProcessLabCodeFindTests: XCTestCase {
    private final class Hands {
        var isCovered = false, isFindCovered = false, copied: [String] = [], presented = 0, orders: [(NSWindow, NSWindow)] = [], clock = 0.0, most = CodeFindWalk.most
        var beats: [() -> LabSessionRig.Beat?] = []
    }
    private struct Stage {
        let rig: LabSessionRig, program: BytesProgram, names: NamesRig, held: ProcessLabCodeWindow, hands: Hands
        @MainActor var code: ProcessLabCode { held.model }
        @MainActor var head: UInt64? { code.selection?.head.lowerBound }
    }
    private nonisolated static let base = ImageMaker.base, start = base + 0x400, heap: UInt64 = 0x6000_0000_0000, broken: UInt64 = 0x7000_0000_0000
    private nonisolated static let ret: UInt32 = 0xD65F_03C0, move: UInt32 = 0xAA01_03E0

    /// In the library: a value, a jump behind it, and one return. In the heap: a return at the start of each of its 50 pages.
    private static func memory() -> [UInt64: [UInt8]] {
        var code = [UInt32](repeating: LineRig.nop, count: 0x1000)
        code.replaceSubrange(0x104..<0x107, with: [0x5800_0080, 0x1400_0BFB, ret])
        // Behind the code of the library, in the same region.
        code[0x800] = ret
        let page = [ret] + [UInt32](repeating: LineRig.nop, count: 1_023)
        return [base: LineRig.arm(code), heap: LineRig.arm((0..<50).flatMap { _ in page }), broken: [UInt8](repeating: 1, count: 0x4000)]
    }

    private func stage(size: NSSize? = nil, _ change: (Hands) -> Void = { _ in }) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), program = BytesProgram(Self.memory(), bad: [Self.broken])
        change(hands)
        let names = NamesRig([NamesRig.Module(path: "/Applications/Shop.app/Contents/MacOS/Shop", slide: 0, isMain: true, id: 1)])
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) })
        let own = ProcessLabOwnNames(session: rig.session, now: { 100 }, run: { $0() }, names: { _ in nil })
        let model = ProcessLabCode(session: rig.session, own: own, clock: clock, run: { $0() }, source: { _ in program }, names: { _ in names.names() })
        model.put = { hands.copied.append($0) }
        model.speak = { _ in }
        model.popUp = { _, _ in }
        // Each look at the clock is a second later, so each piece is told.
        model.makeFind = { ProcessLabCodeFind($0, now: { hands.clock += 1; return hands.clock }, most: hands.most) }
        let held = ProcessLabCodeWindow(model)
        held.present = { _ in }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in hands.isCovered }
        held.order = { hands.orders.append(($0, $1)) }
        held.makeFinder = {
            let new = ProcessLabCodeFindWindow($0)
            new.present = { _ in hands.presented += 1 }
            new.rememberFrame = { $0.setContentSize(size ?? ProcessLabCodeFindView.usualSize(scale: ThemeRuntime.scale)) }
            new.isCovered = { _ in hands.isFindCovered }
            return new
        }
        held.show()
        try XCTUnwrap(held.window).setContentSize(ProcessLabCodeView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in program.go(); held.close() }
        let s = Stage(rig: rig, program: program, names: names, held: held, hands: hands)
        await rig.open()
        await eventually(s, "the lines are there, with their names") {
            if case .title? = model.rows.first { model.isIdle } else { false }
        }
        return s
    }
    private func eventually(_ s: Stage, _ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        repeat {
            s.held.window?.contentView?.layoutSubtreeIfNeeded()
            s.held.finder?.window?.contentView?.layoutSubtreeIfNeeded()
            if s.names.waiting > 0 {
                s.names.all()
                s.code.namesCame()
            }
            await s.rig.settle()
            if isSo() { return }
            try? await Task.sleep(for: .milliseconds(2))
        } while ContinuousClock.now < end
        XCTFail(what)
    }
    private func open(_ s: Stage) throws -> ProcessLabCodeFind {
        XCTAssertTrue(s.code.key(try key(3, "f", .command)))
        return try XCTUnwrap(s.held.finder?.model)
    }
    private func find(_ s: Stage, _ text: String, _ place: ProcessLabCodeFind.Place = .library) async throws -> ProcessLabCodeFind {
        let find = try s.held.finder?.model ?? open(s)
        (find.text, find.place) = (text, place)
        find.find()
        await eventually(s, "it is done") { find.isIdle }
        return find
    }
    private func go(_ s: Stage, to address: UInt64) async {
        s.code.show(address)
        await eventually(s, "there") { s.code.top == address && s.code.isIdle && s.code.lines.first?.address == address }
    }
    private func key(_ code: UInt16, _ text: String, _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private static func view<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        if let own = view as? V { return own }
        for one in view.subviews { if let found = Self.view(type, in: one) { return found } }
        return nil
    }
    private func table(_ s: Stage) throws -> PlainListTable { try XCTUnwrap(Self.view(ProcessLabRowsPane.self, in: s.held.finder?.window?.contentView)).table }
    private func field(_ s: Stage) throws -> NSTextView { try XCTUnwrap(s.held.finder?.model.field as? NSTextView) }

    // MARK: where

    func testItLooksThroughTheCodeOfTheLibrary() async throws {
        let s = try await stage(), find = try await find(s, "RET")
        XCTAssertEqual(find.hits.map(\.address), [Self.base + 0x418], "not what lies behind its code")
        XCTAssertEqual(find.rowText(0, "address").text, s.code.text(of: Self.base + 0x418), "as the code window names it")
        XCTAssertEqual(find.rowText(0, "function").text, s.code.functionName(at: Self.start))
        XCTAssertFalse(find.rowText(0, "function").text.isEmpty)
        XCTAssertEqual(find.rowText(0, "code").text.trimmingCharacters(in: .whitespaces), "ret")
        XCTAssertEqual(find.countWords, "1 found")
        XCTAssertTrue(find.words?.hasPrefix("All of Shop was looked through.") == true, find.words ?? "")
        s.code.addresses = .numbers
        XCTAssertEqual(find.rowText(0, "address").text, "0x100000418")
        XCTAssertEqual(s.program.readsOnMain, 0)
    }

    func testFromTheTopOfTheViewToTheEndOfTheRegion() async throws {
        let s = try await stage(), all = try await find(s, "ret", .here)
        XCTAssertEqual(all.hits.map(\.address), [Self.base + 0x418, Self.base + 0x2000])
        await go(s, to: Self.base + 0x1000)
        let some = try await find(s, "ret", .here)
        XCTAssertEqual(some.hits.map(\.address), [Self.base + 0x2000])
    }

    func testCodeOfNoLibraryIsLookedThroughByItsRegion() async throws {
        let s = try await stage()
        await go(s, to: Self.heap + 0x2000)
        let find = try await find(s, "ret")
        XCTAssertEqual(find.hits.count, 50, "from its start")
        XCTAssertEqual(find.hits.first?.address, Self.heap)
    }

    func testWhatCannotBeReadIsSaid() async throws {
        let s = try await stage()
        await go(s, to: Self.broken)
        let find = try await find(s, "ret", .here)
        XCTAssertEqual(find.rowCount, 0)
        XCTAssertEqual(find.instead, ProcessLabCodeFind.nothing)
        XCTAssertTrue(find.words?.contains("1 part could not be read.") == true, find.words ?? "")
    }

    // MARK: live

    func testRowsComeWhileItWorksAndTheChosenOneStays() async throws {
        let s = try await stage()
        await go(s, to: Self.heap)
        let find = try open(s), table = { try self.table(s) }
        var counts: [Int] = [], chosen: [Int] = [], words: [String] = []
        let watch = find.$rowsMore.dropFirst().sink { _ in
            counts.append(find.hits.count)
            words.append(find.words ?? "")
            guard let table = try? table(), let pane = table.delegate as? ProcessLabRowsPane else { return }
            pane.show(find.rowsTurn, more: counts.count + 1_000)
            if table.selectedRow < 0, table.numberOfRows > 2 { table.selectRowIndexes([2], byExtendingSelection: false) }
            chosen.append(table.selectedRow)
        }
        _ = try await self.find(s, "ret")
        watch.cancel()
        XCTAssertGreaterThan(Set(counts).count, 3, "\(counts)")
        XCTAssertEqual(counts, counts.sorted())
        XCTAssertEqual(counts.last, 50)
        XCTAssertEqual(Set(chosen), [2], "the chosen row stays")
        XCTAssertTrue(words.first?.hasPrefix("Looked through") == true, words.first ?? "")
        await eventually(s, "the table has them") { (try? table().numberOfRows) == 50 }
    }

    func testAnOlderAnswerIsNeverShown() async throws {
        let s = try await stage()
        await go(s, to: Self.heap)
        let find = try open(s)
        s.program.hold()
        find.text = "ret"
        find.find()
        await eventually(s, "the first one waits") { s.program.waiting == 1 }
        find.text = "ldr"
        find.find()
        await eventually(s, "the second one too") { s.program.waiting == 2 }
        s.program.go()
        await eventually(s, "done") { find.isIdle }
        for _ in 0..<5 { await s.rig.settle() }
        XCTAssertEqual(find.hits.count, 0, "the returns belong to the first one")
        XCTAssertEqual(find.instead, ProcessLabCodeFind.nothing)
    }

    func testStop() async throws {
        let s = try await stage()
        await go(s, to: Self.heap)
        let find = try open(s)
        s.program.hold()
        find.text = "ret"
        find.find()
        await eventually(s, "it waits") { s.program.waiting == 1 }
        XCTAssertTrue(find.isRunning)
        XCTAssertTrue(s.held.finder?.window?.isVisible == false)
        let count = s.program.reads.count
        s.held.finder?.window?.cancelOperation(nil)
        XCTAssertFalse(find.isRunning)
        XCTAssertTrue(find.words?.hasPrefix("Stopped after") == true, find.words ?? "")
        s.program.go()
        for _ in 0..<10 { await s.rig.settle(); try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(s.program.reads.count, count, "nothing more is read")
        XCTAssertEqual(find.hits.count, 0)
    }

    func testTheLimitIsSaid() async throws {
        let s = try await stage { $0.most = 1_200 }
        let few = try await find(s, "ret")
        XCTAssertFalse(few.words?.contains("more than") == true)
        await go(s, to: Self.heap)
        let find = try await find(s, "nop")
        XCTAssertEqual(find.hits.count, 1_200)
        XCTAssertTrue(find.words?.contains("more than 1,200") == true, find.words ?? "")
        XCTAssertEqual(find.countWords, "1,200 found")
    }

    func testCoveredItRestsAndGoesOn() async throws {
        let s = try await stage()
        await go(s, to: Self.heap)
        let find = try open(s)
        func look() {
            for window in [s.held.window, s.held.finder?.window] { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window) }
        }
        (s.hands.isCovered, s.hands.isFindCovered) = (true, true)
        look()
        await eventually(s, "both are covered") { !find.isVisible && !s.code.isVisible }
        let count = s.program.reads.count
        find.text = "ret"
        find.find()
        for _ in 0..<10 { await s.rig.settle(); try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(s.program.reads.count, count, "nothing is read")
        XCTAssertTrue(find.isRunning)
        s.hands.isFindCovered = false
        look()
        await eventually(s, "it goes on") { find.isIdle }
        XCTAssertEqual(find.hits.count, 50)
    }

    func testClosedItEndsAndForgets() async throws {
        let s = try await stage()
        await go(s, to: Self.heap)
        let find = try open(s)
        s.program.hold()
        find.text = "ret"
        find.find()
        await eventually(s, "it waits") { s.program.waiting == 1 }
        s.held.finder?.close()
        XCTAssertTrue(s.held.finder == nil)
        XCTAssertTrue(s.code.find == nil)
        XCTAssertFalse(find.isRunning)
        let count = s.program.reads.count
        s.program.go()
        for _ in 0..<10 { await s.rig.settle(); try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(s.program.reads.count, count)
        XCTAssertEqual(find.hits.count, 0)
        XCTAssertFalse(try open(s) === find, "a new one begins empty")
        s.held.close()
        XCTAssertTrue(s.held.finder == nil, "it closes with the code window")
    }

    func testTheProgramEnds() async throws {
        let s = try await stage(), find = try await find(s, "ret")
        XCTAssertEqual(find.rowCount, 1)
        s.program.end()
        find.find()
        await eventually(s, "over") { find.isOver }
        XCTAssertFalse(find.isRunning)
        XCTAssertEqual(find.words, ProcessLabCodeFind.endedEmpty)
    }

    func testTheProgramEndsAndTheRowsStay() async throws {
        let s = try await stage(), find = try await find(s, "ret"), row = find.rowText(0, "code").text
        s.program.end()
        for beat in s.hands.beats.compactMap({ $0() }) { beat.body() }
        await eventually(s, "over") { s.code.isOld }
        XCTAssertTrue(find.isOver)
        XCTAssertEqual(find.words, ProcessLabCodeFind.ended)
        XCTAssertEqual(find.rowText(0, "code").text, row)
        XCTAssertFalse(find.openRow(0))
        XCTAssertTrue(s.hands.orders.isEmpty)
        XCTAssertEqual(find.rowMenu([0]) { _ in }.first?.isEnabled, false)
        find.find()
        XCTAssertTrue(find.isWrong)
        XCTAssertEqual(find.words, ProcessLabCodeFind.endedEmpty)
        XCTAssertEqual(find.rowCount, 1, "the list stays")
    }

    // MARK: the window

    func testItGoesThereAndBackComesBack() async throws {
        let s = try await stage()
        s.code.show(Self.base + 0x440)
        XCTAssertEqual(s.head, Self.base + 0x440)
        let find = try await find(s, "ldr\nb")
        XCTAssertEqual(find.hits.map(\.address), [Self.base + 0x410])
        XCTAssertEqual(find.rowText(0, "code").text.components(separatedBy: " | ").count, 2)
        await eventually(s, "the row is there") { (try? self.table(s).numberOfRows) == 1 }
        let table = try table(s)
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.keyDown(with: try key(36, "\r"))
        XCTAssertEqual(s.head, Self.base + 0x410, "the first of the two")
        XCTAssertEqual(s.hands.orders.count, 1)
        XCTAssertTrue(s.hands.orders.first?.0 === s.held.window && s.hands.orders.first?.1 === s.held.finder?.window, "the code comes to sight, the list keeps the keys")
        XCTAssertTrue(s.held.finder?.window?.performKeyEquivalent(with: try key(33, "[", .command)) == true)
        XCTAssertEqual(s.head, Self.base + 0x440)
    }

    func testRefusalsInWords() async throws {
        let s = try await stage(), find = try open(s)
        XCTAssertEqual(find.instead, ProcessLabCodeFind.hint)
        for (text, part) in [("", "Type what to look for"), ("*", "fits every instruction"), (String(repeating: "a", count: 300), "too long"), ("ret\n\nret", "Line 2 is empty"), ([String](repeating: "ret", count: 9).joined(separator: "\n"), "At most 8")] {
            find.text = text
            find.find()
            XCTAssertTrue(find.isWrong)
            XCTAssertTrue(find.words?.contains(part) == true, find.words ?? "")
            XCTAssertFalse(find.isRunning)
        }
        _ = try await self.find(s, "ret")
        XCTAssertFalse(find.isWrong)
        XCTAssertEqual(find.rowCount, 1)
    }

    func testTheKeysAndTheMenuOpenOneWindow() async throws {
        let s = try await stage(), ways = ProcessLabCodeMenu.ways(s.code)
        let item = try XCTUnwrap(ways.items.first { $0.title == "Find Instructions\u{2026}" } as? ProcessMenuItem)
        XCTAssertEqual(item.keyEquivalent, "f")
        XCTAssertTrue(item.isEnabled)
        item.press()
        let first = try XCTUnwrap(s.held.finder), window = try XCTUnwrap(first.window)
        XCTAssertEqual(window.title, "Find Instructions")
        XCTAssertTrue(window.isExcludedFromWindowsMenu)
        XCTAssertFalse(window.isRestorable)
        XCTAssertTrue(window is MinimumKeepingWindow, "a double click on its title bar does what those of the others do")
        _ = try open(s)
        XCTAssertTrue(s.held.finder === first)
        XCTAssertEqual(s.hands.presented, 2)
        await eventually(s, "the text has the keys") { s.held.finder?.model.field != nil && window.firstResponder === s.held.finder?.model.field }
        let field = try field(s)
        field.insertText("ret", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(first.model.text, "ret")
        field.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        XCTAssertEqual(first.model.text, "ret\n")
        field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(first.model.isRunning, "Return finds")
        await eventually(s, "done") { first.model.isIdle }
        XCTAssertEqual(first.model.rowCount, 1)
    }

    func testTheRightClick() async throws {
        let s = try await stage(), find = try await find(s, "ldr\nb")
        var named: [UInt64] = []
        s.code.nameSheet = { named.append($0) }
        let menu = find.rowMenu([0]) { _ in }
        XCTAssertEqual(menu.map(\.title), ["Go There", "Copy", "Copy Instructions", "Copy Bytes", "Copy Address", "Name This Address\u{2026}"])
        XCTAssertTrue(menu.allSatisfy(\.isEnabled))
        for item in menu { (item as? ProcessMenuItem)?.press() }
        XCTAssertEqual(s.head, Self.base + 0x410)
        XCTAssertEqual(named, [Self.base + 0x410])
        XCTAssertEqual(s.hands.copied.count, 4)
        XCTAssertEqual(s.hands.copied.map { $0.split(separator: "\n").count }, [2, 2, 2, 1])
        XCTAssertEqual(s.hands.copied.last, "0x100000410")
        XCTAssertTrue(s.hands.copied.first?.hasPrefix("0x100000410\t80 00 00 58\tldr ") == true, s.hands.copied.first ?? "")
        try table(s).selectRowIndexes([0], byExtendingSelection: false)
        try table(s).copy(nil)
        XCTAssertEqual(s.hands.copied.last, s.hands.copied.first)
    }

    func testVoiceOverNames() async throws {
        let s = try await stage(), find = try await find(s, "ret")
        XCTAssertEqual(try field(s).accessibilityLabel(), "Instructions to find, one in each line")
        XCTAssertEqual(try table(s).accessibilityLabel(), "Found instructions")
        XCTAssertEqual(find.rowSpoken(0), "ret, at \(s.code.text(of: Self.base + 0x418)), in \(s.code.functionName(at: Self.start) ?? "")")
    }
}
