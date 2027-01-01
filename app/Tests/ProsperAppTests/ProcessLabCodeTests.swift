import AppKit
@testable import InstructionLines
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3481: the window of the code over a made-up program, in a window that is never on screen.
@MainActor
final class ProcessLabCodeTests: XCTestCase {
    private final class Hands {
        var isCovered = false, beats: [() -> LabSessionRig.Beat?] = [], copied: [String] = [], clipboard = 0, spoken: [String] = [], widths: [[String: Double]] = [], presented = 0
        var program: BytesProgram?, names = NamesRig([])
        var ticks: [LabSessionRig.Beat] { beats.compactMap { $0() } }
    }
    private struct Stage {
        let rig: LabSessionRig, program: BytesProgram, held: ProcessLabCodeWindow, window: NSWindow, hands: Hands
        @MainActor var model: ProcessLabCode { held.model }
        @MainActor var head: UInt64? { model.selection?.head.lowerBound }
        @MainActor func line(_ address: UInt64) -> CodeLine? { model.lines.first { $0.address == address } }
    }
    private nonisolated static let base = ImageMaker.base, heap: UInt64 = 0x6000_0000_0000, broken = base + 0x4000
    private nonisolated static let start = base + 0x400

    /// At the start: a loop, a call, a value, a jump far away, a return; the rest does nothing.
    private static func memory(intel: Bool = false) -> [UInt64: [UInt8]] {
        let words: [UInt32] = [LineRig.nop, LineRig.nop, 0x54FF_FFE1, 0x9400_001D, 0x5800_0080, 0x1400_0BFB, 0xD65F_03C0]
        let nops = LineRig.arm([UInt32](repeating: LineRig.nop, count: 0x1000))
        let code = Array(nops.prefix(0x400)) + LineRig.arm(words)
        let arm = code + nops.dropFirst(code.count)
        return [base: intel ? [UInt8](repeating: 0x90, count: 0x4000) : arm, broken: [UInt8](repeating: 1, count: 0x4000), heap: nops + nops]
    }

    private func make(_ rig: LabSessionRig, _ hands: Hands) -> ProcessLabCodeWindow {
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) })
        let own = ProcessLabOwnNames(session: rig.session, now: { 100 }, run: { $0() }, names: { _ in nil })
        let model = ProcessLabCode(session: rig.session, own: own, clock: clock, keepWidths: { hands.widths.append($0) }, run: { $0() },
                                   source: { _ in hands.program }, names: { _ in hands.names.names() })
        model.put = { hands.copied.append($0) }
        model.clipboardTurn = { hands.clipboard }
        model.speak = { hands.spoken.append($0) }
        model.popUp = { _, _ in }
        let held = ProcessLabCodeWindow(model)
        held.present = { _ in hands.presented += 1 }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in hands.isCovered }
        return held
    }
    private func hands(intel: Bool = false) -> Hands {
        let hands = Hands()
        var main = NamesRig.Module(path: "/Applications/Shop.app/Contents/MacOS/Shop", slide: 0, isMain: true, id: 1)
        if intel { main.maker.cpu = ImageMaker.intel }
        hands.names = NamesRig([main])
        hands.program = BytesProgram(Self.memory(intel: intel), bad: [Self.broken])
        return hands
    }
    private func stage(intel: Bool = false, holds: Bool = false, size: NSSize? = nil) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = hands(intel: intel), program = try XCTUnwrap(hands.program), held = make(rig, hands)
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabCodeView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in program.go(); held.close() }
        let s = Stage(rig: rig, program: program, held: held, window: window, hands: hands)
        if holds { program.hold() }
        await rig.open()
        if !holds {
            await eventually(s, "the lines are there, with their names") {
                if case .title? = s.model.rows.first { s.line(Self.start) != nil && s.model.isIdle } else { false }
            }
        }
        return s
    }
    /// Lays out, and works off what the names ask for, until it is so.
    private func eventually(_ s: Stage, _ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        repeat {
            s.window.contentView?.layoutSubtreeIfNeeded()
            if s.hands.names.waiting > 0 {
                s.hands.names.all()
                s.model.namesCame()
            }
            await s.rig.settle()
            if isSo() { return }
            try? await Task.sleep(for: .milliseconds(2))
        } while ContinuousClock.now < end
        XCTFail(what)
    }
    private func idle(_ s: Stage) async { await eventually(s, "nothing is on its way") { s.model.isIdle && s.hands.names.waiting == 0 } }
    private static func find<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        if let own = view as? V { return own }
        for one in view.subviews { if let found = find(type, in: one) { return found } }
        return nil
    }
    private func pane(_ s: Stage) throws -> ProcessLabCodePane { try XCTUnwrap(Self.find(ProcessLabCodePane.self, in: s.window.contentView)) }
    private func choose(_ s: Stage, _ offset: UInt64) throws { s.model.select(try XCTUnwrap(s.line(Self.base + offset))) }
    private func key(_ code: UInt16, _ text: String = "", _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    // MARK: the lines

    func testItOpensAtTheStartOfTheCodeWithNames() async throws {
        let s = try await stage()
        XCTAssertEqual(s.model.top, Self.start)
        guard case .title(let name)? = s.model.rows.first else { return XCTFail("a name stands above the first line") }
        XCTAssertEqual(s.model.rows.dropFirst().first, .line(0))
        XCTAssertEqual(Array(s.model.labels.prefix(2)), [name, "\(name)+0x4"])
        XCTAssertEqual(s.line(Self.start)?.text.contains("nop"), true)
        XCTAssertEqual(s.line(Self.base + 0x408)?.text.contains("b.ne"), true)
        XCTAssertGreaterThan(s.model.shownLines, 10)
        XCTAssertLessThanOrEqual(s.model.lines.count, s.model.rows.count * 2 + 2, "only what is seen and a page more")
        s.model.addresses = .numbers
        XCTAssertEqual(s.model.labels.first, "0x100000400")
        s.model.addresses = .modules
        XCTAssertEqual(s.model.labels.first, "program+400", "as the other tables write it")
        XCTAssertTrue(s.model.info.contains("ARM code"), s.model.info)
        XCTAssertEqual(s.program.readsOnMain, 0)
    }

    func testWhatIsNotHereYetWaitsAndWhatCannotBeReadIsShownSo() async throws {
        let s = try await stage(holds: true)
        await eventually(s, "it reads") { s.program.waiting == 1 && s.model.top != nil }
        XCTAssertEqual(s.model.rows, [.waiting], "nothing is said to be unreadable before it was read")
        s.program.go()
        await eventually(s, "read") { s.line(Self.start) != nil }
        s.model.show(Self.broken)
        await eventually(s, "a hole") { s.line(Self.broken) != nil && s.model.isIdle }
        XCTAssertEqual(s.line(Self.broken)?.isReadable, false)
        XCTAssertEqual(s.line(Self.broken)?.text.contains("??"), true)
    }

    func testNothingIsReadWhileHidden() async throws {
        let s = try await stage()
        await idle(s)
        XCTAssertEqual(s.hands.ticks.map(\.seconds), [0.5])
        s.hands.isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await s.rig.settle()
        XCTAssertFalse(s.model.isVisible)
        XCTAssertEqual(s.hands.ticks.count, 0, "no timer")
        let before = s.program.reads.count
        s.model.show(Self.heap)
        XCTAssertTrue(s.model.isIdle, "nothing is asked")
        await s.rig.settle()
        XCTAssertEqual(s.program.reads.count, before)
        s.model.isVisible = true
        await eventually(s, "seen again, it reads") { s.line(Self.heap) != nil }
        XCTAssertEqual(s.hands.ticks.count, 1)
        s.held.close()
        XCTAssertEqual(s.hands.ticks.count, 0)
        XCTAssertTrue(s.model.lines.isEmpty, "closed, it lets them go")
    }

    func testOneQuestionAtATime() async throws {
        let s = try await stage()
        await idle(s)
        s.program.hold()
        for _ in 0..<3 { s.hands.ticks.forEach { $0.body() } }
        await eventually(s, "one waits") { s.program.waiting == 1 }
        await s.rig.settle()
        XCTAssertEqual(s.program.waiting, 1)
        s.program.go()
        await idle(s)
        XCTAssertEqual(s.program.mostAtOnce, 1)
    }

    func testChangedBytesMakeOnlyTheirLinesAnew() async throws {
        let s = try await stage()
        await idle(s)
        let old = s.model.lines, before = s.model.pages.bytesDecoded
        s.hands.ticks.forEach { $0.body() }
        await idle(s)
        XCTAssertEqual(s.model.pages.bytesDecoded, before, "the same bytes: no line is made")
        s.program.put(LineRig.arm([0xD65F_03C0]), at: Self.base + 0x430)
        s.hands.ticks.forEach { $0.body() }
        await eventually(s, "the new line") { s.line(Self.base + 0x430)?.text.contains("ret") == true }
        await idle(s)
        XCTAssertLessThanOrEqual(s.model.pages.bytesDecoded - before, 32)
        XCTAssertEqual(s.model.lines.filter { $0.address != Self.base + 0x430 }, old.filter { $0.address != Self.base + 0x430 })
    }

    func testWhereTheProcessorIsNotKnownItSaysSo() async throws {
        let s = try await stage(intel: true)
        XCTAssertEqual(s.line(Self.start)?.bytes.count, 1, "Intel lines")
        s.model.show(Self.heap)
        await eventually(s, "the heap") { s.model.top == Self.heap && s.model.isIdle }
        XCTAssertEqual(s.model.rows, [.untold(ProcessLabCode.untold)])
        XCTAssertTrue(s.model.lines.isEmpty, "it does not guess")
    }

    // MARK: ways

    func testFollowBackAndForward() async throws {
        let s = try await stage(), pane = try pane(s)
        try choose(s, 0x404)
        s.model.follow()
        XCTAssertEqual(s.model.message, ProcessLabCode.nowhere)
        try choose(s, 0x40C)
        pane.keyDown(with: try key(49, " "))
        await eventually(s, "there") { s.head == Self.base + 0x480 && s.line(Self.base + 0x480) != nil }
        s.model.goBack()
        XCTAssertEqual(s.head, Self.base + 0x40C)
        XCTAssertEqual(s.model.top, Self.start)
        s.model.goForward()
        XCTAssertEqual(s.head, Self.base + 0x480)
        XCTAssertTrue(s.model.forward.isEmpty)
        XCTAssertTrue(s.model.key(try key(33, "[", .command)))
        XCTAssertEqual(s.head, Self.base + 0x40C)
        s.model.show(0x10)
        await eventually(s, "no memory there") { s.model.message != nil }
        XCTAssertEqual(s.head, Self.base + 0x40C, "the view stays")
        // A double click on the loop's jump, which stands in the fourth row, below the name.
        await idle(s)
        pane.press(NSPoint(x: 5, y: pane.look.rowHeight * 4.5), clicks: 2)
        XCTAssertEqual(s.head, Self.base + 0x404)
    }

    func testStepsByFunctionLineAndPage() async throws {
        let s = try await stage(), pane = try pane(s)
        try choose(s, 0x404)
        pane.keyDown(with: try key(125, "", .command))
        XCTAssertEqual(s.head, Self.base + 0x440)
        pane.keyDown(with: try key(125, "", .command))
        XCTAssertEqual(s.head, Self.base + 0x480)
        pane.keyDown(with: try key(126, "", .command))
        XCTAssertEqual(s.head, Self.base + 0x440)
        pane.keyDown(with: try key(119))
        await eventually(s, "its end") { s.model.chosen?.address == Self.base + 0x47C && s.model.lines.prefix(s.model.shownLines).contains { $0.address == Self.base + 0x47C } }
        pane.keyDown(with: try key(115))
        XCTAssertEqual(s.head, Self.base + 0x440)
        pane.keyDown(with: try key(126))
        XCTAssertEqual(s.head, Self.base + 0x43C)
        pane.keyDown(with: try key(125))
        XCTAssertEqual(s.head, Self.base + 0x440)
        await idle(s)
        let top = try XCTUnwrap(s.model.top)
        pane.scroll(points: -2 * pane.look.rowHeight)
        XCTAssertEqual(s.model.top, top + 8)
        await idle(s)
        pane.scroll(points: 2 * pane.look.rowHeight)
        XCTAssertEqual(s.model.top, top)
        await idle(s)
        pane.keyDown(with: try key(121))
        XCTAssertGreaterThan(s.model.top ?? 0, top + 8)
        for _ in 0..<60 {
            await idle(s)
            pane.keyDown(with: try key(125))
        }
        XCTAssertTrue(s.model.lines.prefix(s.model.shownLines).contains { $0.address == s.head }, "the chosen line stays on screen")
    }

    func testTheScrollBarGoesOverTheFile() async throws {
        let s = try await stage()
        let span = try XCTUnwrap(s.model.span)
        XCTAssertTrue(span.contains(Self.start))
        XCTAssertEqual(span.lowerBound, Self.base, "the part of the file the line lies in")
        s.model.scroll(to: 0)
        XCTAssertEqual(s.model.top, Self.base)
        XCTAssertEqual(s.model.fraction, 0)
        await idle(s)
        s.model.scroll(to: .nan)
        s.model.scroll(to: 0.5)
        XCTAssertEqual(s.model.fraction, 0.5, accuracy: 0.01)
    }

    // MARK: jump lines

    func testTheJumpLinesGoWhereTheJumpsGo() async throws {
        let s = try await stage(), pane = try pane(s)
        func shape(_ offset: UInt64) throws -> ProcessLabCodePane.Shape {
            try XCTUnwrap(pane.shapes.first { s.model.lines.indices.contains($0.arrow.from) && s.model.lines[$0.arrow.from].address == Self.base + offset })
        }
        let loop = try shape(0x408), call = try shape(0x40C), far = try shape(0x414)
        XCTAssertEqual([loop.arrow.kind, call.arrow.kind, far.arrow.kind], [.conditional, .call, .always])
        let loopStart = try XCTUnwrap(loop.line.first), loopEnd = try XCTUnwrap(loop.line.last), farStart = try XCTUnwrap(far.line.first), farEnd = try XCTUnwrap(far.line.last)
        XCTAssertEqual(loopStart.y - loopEnd.y, pane.look.rowHeight, accuracy: 0.5, "one line up")
        XCTAssertTrue(loop.head.contains(loopEnd), "the head is at the end")
        XCTAssertGreaterThan(farEnd.y, farStart.y, "down")
        XCTAssertEqual(farEnd.y, pane.room.minY + CGFloat(s.model.rows.count) * pane.look.rowHeight, accuracy: 0.5, "it ends at the edge of the page")
        XCTAssertNotEqual(call.arrow.lane, far.arrow.lane, "they run side by side")

        // How much of a jump line is drawn along its way, and how wide.
        func ink(_ from: NSPoint, _ to: NSPoint) throws -> (share: Double, count: Int) {
            let picture = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
            pane.cacheDisplay(in: pane.bounds, to: picture)
            let scale = CGFloat(picture.pixelsWide) / pane.bounds.width, low = Int(min(from.y, to.y) * scale) + 1, high = Int(max(from.y, to.y) * scale) - 1
            let middle = Int(from.x * scale), reach = Int(2 * scale)
            guard low < high, middle > reach else { XCTFail("no way to look along"); return (0, 0) }
            let ground = pane.look.background
            var rows = 0, count = 0
            for y in low..<high {
                let marked = (middle - reach...middle + reach).filter { x in picture.colorAt(x: x, y: y).map { ProcessRowPaint.contrast($0, ground) > 1.5 } ?? false }.count
                rows += marked > 0 ? 1 : 0
                count += marked
            }
            return (Double(rows) / Double(high - low), count)
        }
        // Below the last jump nothing else lies beside it.
        let from = NSPoint(x: farEnd.x, y: farStart.y + 2 * pane.look.rowHeight), to = NSPoint(x: farEnd.x, y: farEnd.y - pane.look.rowHeight)
        let whole = try ink(from, to)
        XCTAssertEqual(whole.share, 1, accuracy: 0.02, "a whole line")
        let dotted = try ink(NSPoint(x: try XCTUnwrap(call.line.last).x, y: from.y), NSPoint(x: try XCTUnwrap(call.line.last).x, y: to.y))
        XCTAssertGreaterThan(dotted.share, 0.1)
        XCTAssertLessThan(dotted.share, 0.95, "a call has gaps, not only another colour")
        try choose(s, 0x414)
        XCTAssertGreaterThan(try ink(from, to).count, whole.count, "that of the chosen line is wider")
    }

    // MARK: acts

    func testCopy() async throws {
        let s = try await stage()
        await idle(s)
        try choose(s, 0x404)
        s.model.select(try XCTUnwrap(s.line(Self.base + 0x408)), extending: true)
        for (form, _) in ProcessLabCodeMenu.forms {
            let count = s.hands.copied.count
            s.model.copy(form)
            await eventually(s, "copied") { s.hands.copied.count == count + 1 }
        }
        XCTAssertEqual(Set(s.hands.copied).count, 4, "four forms")
        XCTAssertTrue(s.hands.copied.allSatisfy { $0.split(separator: "\n").count == 2 }, "two lines each")
        s.program.hold()
        s.model.show(Self.heap + 0x8)
        s.model.copy(.bytes)
        s.hands.clipboard += 1
        s.program.go()
        await idle(s)
        XCTAssertEqual(s.hands.copied.count, 4, "something else was copied meanwhile: that stays")
    }

    func testTheMenusHoldTheActsAndTheKeys() async throws {
        let s = try await stage()
        var bytes: [UInt64] = [], kept: [UInt64] = [], named: [UInt64] = []
        s.model.showBytes = { bytes.append($0) }
        s.model.keep = { kept.append($0); return "Added." }
        s.model.nameSheet = { named.append($0) }
        try choose(s, 0x410)
        let menu = ProcessLabCodeMenu.menu(s.model)
        XCTAssertEqual(menu.items.prefix { !$0.isSeparatorItem }.map(\.title),
                       ["Follow", "Copy", "Copy Instructions", "Copy Bytes", "Copy Addresses", "Show in Bytes", "Keep", "Name This Address\u{2026}", "Write a Note\u{2026}"])
        for title in ["Show in Bytes", "Keep", "Name This Address\u{2026}"] { (menu.items.first { $0.title == title } as? ProcessMenuItem)?.press() }
        XCTAssertEqual(bytes, [Self.base + 0x410])
        XCTAssertEqual(kept, [Self.base + 0x420], "where the value lies")
        XCTAssertEqual(named, [Self.base + 0x410])
        XCTAssertEqual(s.model.message, "Added.")
        try choose(s, 0x404)
        XCTAssertEqual(ProcessLabCodeMenu.menu(s.model).items.first { $0.title == "Keep" }?.isEnabled, false)
        let ways = ProcessLabCodeMenu.ways(s.model).items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(ways.map(\.title), ["Go to Address\u{2026}", "Find Instructions\u{2026}", "Follow", "Back", "Forward", "Previous Function", "Next Function", "Start of Function", "End of Function",
                                           "Line Up", "Line Down", "Page Up", "Page Down"])
        XCTAssertTrue(ways.allSatisfy { !$0.keyEquivalent.isEmpty }, "each with its key")
        XCTAssertEqual(ways.first?.keyEquivalent, "g")
        (ProcessLabCodeMenu.addresses(s.model).items.last as? ProcessMenuItem)?.press()
        XCTAssertEqual(s.model.addresses, .numbers)
    }

    func testTheProgramEndsAndTheLinesStay() async throws {
        let s = try await stage()
        await idle(s)
        let lines = s.model.lines
        s.program.end()
        s.hands.ticks.forEach { $0.body() }
        await eventually(s, "over") { s.model.isOld }
        XCTAssertEqual(s.model.lines, lines)
        XCTAssertNil(s.model.instead)
        XCTAssertEqual(s.model.foot, ProcessLabCode.ended, "a line says so")
        XCTAssertEqual(s.hands.ticks.count, 0)
        let count = s.program.reads.count
        try choose(s, 0x40C)
        s.model.follow()
        XCTAssertEqual(s.model.message, ProcessLabCode.ended)
        await s.rig.settle()
        XCTAssertEqual(s.program.reads.count, count, "nothing is read any more")
        XCTAssertEqual(ProcessLabCodeMenu.menu(s.model).items.first?.isEnabled, false)
    }

    func testColumnsAreDrawnWiderAndTold() async throws {
        let s = try await stage(), pane = try pane(s), before = pane.frame(of: .address).width
        pane.press(NSPoint(x: before, y: 4))
        pane.pull(to: NSPoint(x: before + 40, y: 4))
        XCTAssertEqual(pane.frame(of: .address).width, before + 40, accuracy: 0.5)
        XCTAssertEqual(s.hands.widths.count, 0, "not before it is let go")
        pane.letGo()
        XCTAssertEqual(s.hands.widths.map { Array($0.keys) }, [["Address"]])
        pane.press(NSPoint(x: before + 40, y: 4))
        pane.pull(to: NSPoint(x: -500, y: 4))
        pane.letGo()
        XCTAssertGreaterThan(pane.frame(of: .address).width, 50, "it never goes away")
    }

    func testVoiceOverReadsTheLines() async throws {
        let s = try await stage(), pane = try pane(s)
        await idle(s)
        let said = (pane.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElement)?.accessibilityLabel() }
        XCTAssertEqual(said.count, s.model.rows.count)
        XCTAssertEqual(said.dropFirst().first, s.line(Self.start)?.spoken)
        XCTAssertEqual(said.first?.hasPrefix("Function "), true)
        try choose(s, 0x408)
        XCTAssertEqual(s.hands.spoken, [try XCTUnwrap(s.line(Self.base + 0x408)).spoken])
    }

    func testEachColourCanBeReadOnTheCard() {
        _ = ThemeStore.shared
        let look = ProcessLabCodeLook(generation: 0)
        for color in Array(look.parts.values) + ProcessLabCodeLook.kinds.compactMap({ look.arrows[$0] }) {
            XCTAssertGreaterThanOrEqual(ProcessRowPaint.contrast(color, look.background), 4.5)
            XCTAssertGreaterThanOrEqual(ProcessRowPaint.contrast(color, look.raised), 4.5)
        }
        XCTAssertEqual(look.arrows.count, 3)
    }

    // MARK: the window

    func testTheLabOpensOneWindowAndClosesIt() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = hands()
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, libraries: { _, _ in PlaceLibraries([], number: 1) }), lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.makeCode = { _ in self.make(rig, hands) }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        await rig.open()
        model.run(.code)
        let first = try XCTUnwrap(lab.code), window = try XCTUnwrap(first.window)
        XCTAssertEqual(window.title, "Code")
        XCTAssertTrue(window.isExcludedFromWindowsMenu)
        XCTAssertFalse(window.isRestorable)
        let s = Stage(rig: rig, program: try XCTUnwrap(hands.program), held: first, window: window, hands: hands)
        await eventually(s, "the start of the code") { first.model.top == Self.start }
        model.showCode(Self.heap + 0x40)
        XCTAssertTrue(lab.code === first, "one window")
        XCTAssertEqual(hands.presented, 2)
        XCTAssertEqual(s.head, Self.heap + 0x40)
        model.kept.onShowCode?(Self.heap + 0x80)
        XCTAssertEqual(s.head, Self.heap + 0x80)
        first.close()
        XCTAssertTrue(lab.code == nil)
        model.showCode(nil)
        let second = try XCTUnwrap(lab.code)
        lab.close()
        XCTAssertTrue(second.window == nil, "it closes with the lab")
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        try await pictures { try $1.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\($0).png")) }
    }
    private func pictures(_ take: (String, Data) throws -> Void) async throws {
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            for size in [ProcessLabCodeView.usualSize(scale: ThemeRuntime.scale), ProcessLabCodeView.smallestSize(scale: ThemeRuntime.scale)] {
                let s = try await stage(size: size)
                s.window.appearance = look
                try choose(s, 0x408)
                await idle(s)
                let page = try XCTUnwrap(s.window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                try take("code-\(isDark ? "dark" : "light")-\(Int(size.width))", png)
            }
        }
    }
}
