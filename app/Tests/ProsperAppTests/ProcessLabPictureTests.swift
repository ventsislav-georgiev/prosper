import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3502: the window of the picture over a made-up program, in a window that is never on screen.
@MainActor
final class ProcessLabPictureTests: XCTestCase {
    private final class Hands {
        var isCovered = false, beats: [() -> LabSessionRig.Beat?] = [], copied: [String] = [], went: [UInt64] = [], presented = 0, asks: [(URL?) -> Void] = []
        var program: BytesProgram?, choices = ProcessLabPictureChoices(), menus: [NSMenu] = []
        var ticks: [LabSessionRig.Beat] { beats.compactMap { $0() } }
    }
    private struct Stage {
        let rig: LabSessionRig, program: BytesProgram, held: ProcessLabPictureWindow, window: NSWindow, hands: Hands
        @MainActor var model: ProcessLabPicture { held.model }
        @MainActor var start: UInt64? { model.seen?.lowerBound }
    }
    private nonisolated static let base: UInt64 = 0x1_0000_0000, broken = base + 0x20_0000, heap: UInt64 = 0x6000_0000_0000, last: UInt64 = 0x7000_0000_0000

    /// Each dot of four bytes says its own number.
    private static func numbers(_ count: Int) -> [UInt8] { (0..<count).map { UInt8((($0 >> 2) >> (($0 & 3) * 8)) & 255) } }
    private static let memory: [UInt64: [UInt8]] = [base: numbers(0x10_0000), broken: [UInt8](repeating: 1, count: 0x8000), heap: numbers(0x8_0000), last: numbers(0x1000)]

    private func make(_ rig: LabSessionRig, _ hands: Hands) -> ProcessLabPictureWindow {
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) })
        let own = ProcessLabOwnNames(session: rig.session, now: { 100 }, run: { $0() }, names: { _ in nil })
        let model = ProcessLabPicture(session: rig.session, own: own, libraries: { nil }, clock: clock, choices: hands.choices, source: { _ in hands.program })
        model.put = { hands.copied.append($0) }
        model.popUp = { menu, _ in hands.menus.append(menu) }
        model.showBytes = { hands.went.append($0) }
        let held = ProcessLabPictureWindow(model)
        held.present = { _ in hands.presented += 1 }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in hands.isCovered }
        held.askWhere = { _, answer in hands.asks.append(answer) }
        addTeardownBlock { @MainActor in withExtendedLifetime(own) {} }
        return held
    }
    private func stage(_ memory: [UInt64: [UInt8]]? = nil, hands: Hands = Hands(), size: NSSize? = nil) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), program = BytesProgram(memory ?? Self.memory, bad: [Self.broken])
        hands.program = program
        let held = make(rig, hands)
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabPictureView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in program.go(); held.close() }
        let s = Stage(rig: rig, program: program, held: held, window: window, hands: hands)
        await rig.open()
        if !hands.isCovered { await drawn(s) }
        return s
    }
    private func eventually(_ s: Stage, _ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(60)
        repeat {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
            if isSo() { return }
            try? await Task.sleep(for: .milliseconds(2))
        } while ContinuousClock.now < end
        XCTFail(what)
    }
    /// The picture of this place is there, and nothing is on its way.
    private func drawn(_ s: Stage) async {
        await eventually(s, "the picture is drawn") { s.model.isIdle && s.model.drawn != nil && s.model.drawn?.bytes.plan.layout == s.model.layout && s.model.drawn?.bytes == s.model.held }
    }
    private func beat(_ s: Stage) async { s.hands.ticks.forEach { $0.body() }; await s.rig.settle() }
    private static func find<V: NSView>(_ type: V.Type, in view: NSView?) -> V? {
        guard let view else { return nil }
        if let own = view as? V { return own }
        for one in view.subviews { if let found = find(type, in: one) { return found } }
        return nil
    }
    private func pane(_ s: Stage) throws -> ProcessLabPicturePane { try XCTUnwrap(Self.find(ProcessLabPicturePane.self, in: s.window.contentView)) }
    private func key(_ code: UInt16, _ text: String = "", _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private func colour(_ picture: NSBitmapImageRep, _ x: Int, _ y: Int) -> [Int] {
        var all = [Int](repeating: -1, count: 4)
        picture.getPixel(&all, atX: x, y: y)
        return Array(all.prefix(3))
    }
    private func picture(_ s: Stage) throws -> NSBitmapImageRep { try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(s.model.snapshot()))) }

    // MARK: what is drawn

    func testTheDotsStandWhereTheirBytesDo() async throws {
        let s = try await stage(), seen = try picture(s)
        XCTAssertEqual(s.start, Self.base)
        XCTAssertEqual([s.model.row, s.model.zoom], [256, 2])
        // Number 259 is the fourth dot of the second row; it takes two points each way.
        for (x, y) in [(6, 2), (7, 2), (6, 3), (7, 3)] { XCTAssertEqual(colour(seen, x, y), [3, 1, 0]) }
        XCTAssertEqual(colour(seen, 8, 3), [4, 1, 0])
        XCTAssertEqual(colour(seen, 0, 0), [0, 0, 0])
        s.model.set(kind: .bgra)
        await drawn(s)
        XCTAssertEqual(colour(try picture(s), 6, 2), [0, 1, 3])
        s.model.set(kind: .grey)
        await drawn(s)
        XCTAssertEqual(colour(try picture(s), 8, 0), [1, 1, 1], "the fifth byte")
        XCTAssertEqual(s.program.readsOnMain, 0)
        XCTAssertLessThanOrEqual(s.program.mostAtOnce, 1)
    }

    func testWhatCannotBeReadIsAPatternAndNotBlack() async throws {
        let s = try await stage()
        s.model.show(Self.broken)
        await drawn(s)
        XCTAssertEqual(s.model.held?.pixelsAreAllHoles, true)
        let seen = try picture(s)
        XCTAssertFalse((0..<40).contains { colour(seen, $0, 9) == [0, 0, 0] })
        XCTAssertGreaterThan(Set((0..<40).map { colour(seen, $0, 9) }).count, 1, "lines")
        s.model.point(at: CGPoint(x: 3, y: 3))
        XCTAssertTrue(s.model.foot.hasSuffix("cannot be read"), s.model.foot)
    }

    func testWhatTheProgramWritesIsSeenWithTheNextBeat() async throws {
        let s = try await stage(), before = s.program.reads.count
        s.program.put([200, 100, 50, 0], at: Self.base)
        await beat(s)
        await drawn(s)
        XCTAssertEqual(colour(try picture(s), 0, 0), [200, 100, 50])
        let reads = s.program.reads.dropFirst(before)
        XCTAssertEqual(reads.count, (s.model.seenRows * 1_024 + ProgramToolSource.mostBytes - 1) / ProgramToolSource.mostBytes, "#3529: as many questions as it takes")
        let read = reads.joined().reduce(0) { $0 + $1.count }
        XCTAssertEqual(read, s.model.seenRows * 1_024, "only what is seen is read again")
    }

    // MARK: when it reads

    func testCoveredNothingIsReadAndNoTimerRuns() async throws {
        let hands = Hands()
        hands.isCovered = true
        let s = try await stage(hands: hands)
        s.model.show(Self.heap)
        s.model.fit(CGSize(width: 300, height: 300))
        await s.rig.settle()
        XCTAssertTrue(hands.ticks.isEmpty)
        XCTAssertEqual(s.program.reads.count + s.program.regionWalks, 0)
        s.model.isVisible = true
        await eventually(s, "it goes where it was sent") { s.start == Self.heap && s.model.held != nil && s.model.isIdle }
        XCTAssertEqual(hands.ticks.count, 1)
        s.model.isVisible = false
        let before = s.program.reads.count
        XCTAssertTrue(hands.ticks.isEmpty)
        s.model.scroll(rows: 500)
        await s.rig.settle()
        XCTAssertEqual(s.program.reads.count, before)
    }

    func testNothingIsReadTwiceWhenNothingMoved() async throws {
        let s = try await stage(), before = s.program.reads.count
        s.model.scroll(rows: -5)
        s.model.set(row: 256)
        s.model.set(kind: .argb)
        s.model.scroll(rows: 20)
        await drawn(s)
        XCTAssertEqual(s.program.reads.count, before, "other colours, and rows that are here already")
        s.model.scroll(rows: 600)
        await drawn(s)
        XCTAssertGreaterThan(s.program.reads.count, before)
    }

    func testALateAnswerOfAnOlderPlaceIsThrownAway() async throws {
        let s = try await stage(), old = Self.base + 0x2_0000
        s.program.hold()
        s.model.show(old)
        await eventually(s, "it asks") { s.program.waiting == 1 }
        s.model.show(Self.heap)
        s.program.go()
        s.program.hold()
        await eventually(s, "it asks for the new place") { s.program.waiting == 1 }
        XCTAssertEqual(s.model.held?.plan.layout.origin, Self.base, "the answer for the place between is not taken")
        XCTAssertEqual(s.model.drawn?.bytes.plan.layout.origin, Self.base)
        s.program.go()
        await drawn(s)
        XCTAssertEqual(s.model.held?.plan.layout.origin, Self.heap)
    }

    func testAPictureReadsAtMostFourMegabytes() async throws {
        let s = try await stage([Self.base: [UInt8](repeating: 7, count: 24 << 20)])
        s.model.zoom(by: -1)
        await drawn(s)
        let before = s.program.reads.count
        s.model.fit(CGSize(width: 1_000, height: 1_400))
        s.model.set(row: 4_096)
        await drawn(s)
        let asked = s.program.reads.dropFirst(before)
        XCTAssertLessThanOrEqual(s.model.held?.bytes.count ?? .max, 4 << 20)
        XCTAssertTrue(asked.allSatisfy { $0.count <= ProcessLabPicture.portion && $0.reduce(0) { $0 + $1.count } <= ProgramToolSource.mostBytes }, "in portions")
        XCTAssertEqual(ProcessLabPicture.portion * 4_096, 256 << 10, "#3529: the values on screen wait behind one question: not more than 256 KB")
        XCTAssertTrue(s.model.foot.contains("every 6th row"), s.model.foot)
        s.model.point(at: CGPoint(x: 10.5, y: 14.5))
        XCTAssertTrue(s.model.foot.hasPrefix(ProcessLabFiles.hex(Self.base + 12 * 16_384 + 40)), "the row that is drawn there: \(s.model.foot)")
    }

    func testTheWordForEveryNthRow() {
        XCTAssertEqual([2, 3, 4, 11, 12, 13, 21, 112].map(ProcessLabPicture.ordinal), ["2nd", "3rd", "4th", "11th", "12th", "13th", "21st", "112th"])
    }

    // MARK: the dot under the pointer

    func testTheAddressUnderThePointerAtEachZoom() async throws {
        let s = try await stage()
        for _ in 0..<20 { s.model.zoom(by: -1) }
        for zoom in ProcessLabPictureLayout.zooms {
            XCTAssertEqual(s.model.zoom, zoom)
            let point = CGPoint(x: Double(2 * zoom) + Double(zoom) / 2, y: Double(3 * zoom) + Double(zoom) / 2)
            XCTAssertEqual(s.model.dot(at: point)?.address, Self.base + 3 * 1_024 + 8, "zoom \(zoom)")
            s.model.zoom(by: 1)
        }
        await drawn(s)
        s.model.point(at: CGPoint(x: 33, y: 1))
        XCTAssertEqual(s.model.foot, "\(ProcessLabFiles.hex(Self.base + 4)) \u{B7} R 1  G 0  B 0  A 0")
        // The dot under the pointer stays there.
        s.model.scroll(rows: 100, columns: 50)
        s.model.point(at: CGPoint(x: 300, y: 200))
        let before = s.model.dot(at: CGPoint(x: 300, y: 200))?.address
        for _ in 0..<3 {
            s.model.zoom(by: -1)
            XCTAssertEqual(s.model.dot(at: CGPoint(x: 300, y: 200))?.address, before)
        }
        s.model.point(at: nil)
        XCTAssertTrue(s.model.foot.contains(" to "), "what is seen: \(s.model.foot)")
        XCTAssertTrue(s.model.dot(at: CGPoint(x: 5_000, y: 1)) == nil)
    }

    func testCopyReturnAndADoubleClick() async throws {
        let s = try await stage(), pane = try pane(s), at = Self.base + 1_024 + 12
        pane.keyDown(with: try key(36))
        XCTAssertEqual(s.hands.went, [Self.base], "no pointer: the first one")
        s.model.point(at: CGPoint(x: 6, y: 2))
        pane.keyDown(with: try key(36))
        pane.copy(nil)
        XCTAssertEqual(s.hands.went.last, at)
        XCTAssertEqual(s.hands.copied, [ProcessLabFiles.hex(at)])
        let menu = pane.placeMenu()
        s.model.point(at: nil)          // on its way to the menu
        for item in menu.items { (item as? ProcessMenuItem)?.press() }
        XCTAssertEqual(menu.items.map(\.title), ["Show Bytes", "Copy Address"])
        XCTAssertEqual(s.hands.went.suffix(2), [at, at])
        XCTAssertEqual(s.hands.copied.last, ProcessLabFiles.hex(at))
        let spot = pane.convert(NSPoint(x: 6, y: 2), to: nil)
        for count in [1, 2] {
            pane.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: spot, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
            XCTAssertEqual(s.hands.went.count, count == 1 ? 3 : 4)
        }
        XCTAssertEqual(s.hands.went.last, at)
    }

    // MARK: going about

    func testTheKeys() async throws {
        let s = try await stage(), pane = try pane(s)
        pane.keyDown(with: try key(124))
        XCTAssertEqual(s.model.row, 257)
        pane.keyDown(with: try key(123, "", .shift))
        XCTAssertEqual(s.model.row, 241)
        XCTAssertEqual(s.model.rowText, "241")
        pane.keyDown(with: try key(24, "+"))
        XCTAssertEqual(s.model.zoom, 3)
        pane.keyDown(with: try key(27, "-"))
        XCTAssertEqual(s.model.zoom, 2)
        pane.keyDown(with: try key(125))
        XCTAssertEqual(s.start, Self.base + 241 * 4)
        pane.keyDown(with: try key(126))
        XCTAssertEqual(s.start, Self.base)
        XCTAssertTrue(s.model.key(try key(24, "=", .command)))
        XCTAssertEqual(s.model.zoom, 3)
        XCTAssertFalse(s.model.key(try key(11, "b", .command)))
        pane.pinch(0.1)
        XCTAssertEqual(s.model.zoom, 3)
        pane.pinch(0.15)
        XCTAssertEqual(s.model.zoom, 4)
        pane.scroll(x: 0, y: -2.5)
        XCTAssertEqual(s.start, Self.base + 2 * 241 * 4)
        pane.scroll(x: 0, y: -0.5)
        XCTAssertEqual(s.start, Self.base + 3 * 241 * 4, "halves add up")
    }

    func testTheRowLengthByTheField() async throws {
        let s = try await stage()
        s.model.scroll(rows: 10)
        let before = s.start
        for (text, row) in [("1,000", 1_000), ("2", 4), ("99999", 4_096), ("99999999999999999999999", 4_096), ("x", 4_096)] {
            s.model.rowText = text
            s.model.endRow()
            XCTAssertEqual(s.model.row, row)
            XCTAssertEqual(s.model.rowText, String(row))
            XCTAssertEqual(s.start, before, "the first dot stays")
        }
        XCTAssertEqual(s.model.message, "Type a number of dots from 4 to 4,096.")
        await drawn(s)
    }

    func testPagesJumpOverHoles() async throws {
        let s = try await stage(), pane = try pane(s)
        s.model.page(-1)
        XCTAssertEqual(s.model.message, "This is the first region.")
        pane.keyDown(with: try key(121))
        let page = try XCTUnwrap(s.start) - Self.base
        XCTAssertGreaterThan(page, 0)
        XCTAssertEqual(page % 1_024, 0)
        pane.keyDown(with: try key(119))
        XCTAssertEqual(s.model.seen?.upperBound, Self.base + 0xF_FFFF)
        pane.keyDown(with: try key(121))
        XCTAssertEqual(s.start, Self.broken)
        s.model.page(1)
        XCTAssertEqual(s.start, Self.heap)
        pane.keyDown(with: try key(116))
        XCTAssertEqual(s.start, Self.broken)
        s.model.show(Self.last)
        s.model.page(1)
        XCTAssertEqual(s.model.message, "This is the last region.")
        s.model.page(-1)
        XCTAssertEqual(s.model.seen?.upperBound, Self.heap + 0x7_FFFF, "the end of the one before")
        await drawn(s)
    }

    func testTheAddressThatIsTyped() async throws {
        let s = try await stage()
        s.model.goTo.type(PlaceText.hex(Self.heap + 0x1010))
        s.model.goToTyped()
        await eventually(s, "it is there") { s.start == Self.heap + 0x1010 }
        await drawn(s)
        XCTAssertEqual(colour(try picture(s), 0, 0), [4, 4, 0], "number 0x404")
        s.model.show(0x5000)
        await eventually(s, "it says why not") { s.model.message != nil }
        XCTAssertEqual(s.model.message, "Nothing that can be read lies at 0x5000. The picture stays where it was.")
        XCTAssertEqual(s.start, Self.heap + 0x1010)
        s.program.add(0x5000, Self.numbers(0x1000))
        s.model.show(0x5000)
        await eventually(s, "the regions are read again before it says no") { s.start == 0x5000 }
    }

    func testAClickInTheStripGoesThere() async throws {
        let s = try await stage(), strip = try XCTUnwrap(Self.find(ProcessLabPictureStripPane.self, in: s.window.contentView))
        XCTAssertEqual(strip.strip?.bands.map(\.index), [0, 1, 2, 3])
        XCTAssertEqual(strip.accessibilityValue() as? String, "VM_ALLOCATE, 1 MB, region 1 of 4")
        let band = try XCTUnwrap(strip.strip?.bands.dropFirst(2).first)
        strip.press(at: band.y + 1)
        XCTAssertEqual(s.start.map { $0 >= Self.heap && $0 < Self.heap + 0x8_0000 }, true)
        XCTAssertTrue(strip.accessibilityPerformIncrement())
        strip.press(at: 5_000)
        await drawn(s)
    }

    // MARK: the other controls

    func testTheKindsAndTheEndsOfADecimal() async throws {
        let s = try await stage(), menu = ProcessLabPictureView.kinds(s.model)
        XCTAssertEqual(menu.items.map(\.title), ProcessLabPictureKind.allCases.map(\.title))
        XCTAssertEqual(menu.items.first { $0.state == .on }?.title, "32 Bits, RGBA")
        (menu.items.last as? ProcessMenuItem)?.press()
        XCTAssertEqual(s.model.look.kind, .decimal)
        s.model.type(low: "-1,5")
        s.model.type(high: "20")
        XCTAssertEqual([s.model.look.low, s.model.look.high], [-1.5, 20])
        s.model.type(high: "much")
        XCTAssertEqual(s.model.look.high, 20)
        XCTAssertTrue(s.model.message != nil)
        s.model.set(kind: .rgba)
        s.model.ignoreAlpha(false)
        await drawn(s)
        XCTAssertEqual(colour(try picture(s), 2, 0), [128, 128, 128], "its fourth byte is 0")
    }

    func testThePictureIsSavedAsItWasAtThePress() async throws {
        let s = try await stage(), file = tempDir().appendingPathComponent("Memory.png")
        let before = try XCTUnwrap(s.model.snapshot())
        XCTAssertTrue(s.model.key(try key(1, "s", .command)))
        s.model.save()
        XCTAssertEqual(s.hands.asks.count, 1, "one question at a time")
        s.model.show(Self.broken)
        s.hands.asks.first?(file)
        await eventually(s, "it is saved") { s.model.message == "The picture was saved." }
        XCTAssertEqual(try Data(contentsOf: file), before)
        s.model.save()
        s.hands.asks.last?(nil)
        XCTAssertFalse(s.model.isSaving)
        s.model.save()
        s.hands.asks.last?(file.appendingPathComponent("nowhere.png"))
        await eventually(s, "it says why not") { s.model.message?.hasPrefix("The picture was not saved.") == true }
    }

    // MARK: the program

    func testTheProgramEnds() async throws {
        let s = try await stage()
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        XCTAssertEqual(s.model.instead, "The program has ended. The picture is no longer shown.")
        XCTAssertTrue(s.model.held == nil && s.model.drawn == nil && s.model.layout == nil && s.model.regions == nil)
        XCTAssertEqual(s.model.foot, "")
        XCTAssertTrue(s.hands.ticks.isEmpty)
        let before = s.program.reads.count
        s.model.page(1)
        s.model.scroll(rows: 1)
        s.model.copy()
        await s.rig.settle()
        XCTAssertEqual(s.program.reads.count, before)
        XCTAssertEqual(s.hands.copied, [])
        await s.rig.open(LabSessionRig.program(8, "/Applications/Other.app/Contents/MacOS/Other", name: "Other"))
        await drawn(s)
        XCTAssertEqual(s.model.program, "Other")
        XCTAssertTrue(s.model.instead == nil)
    }

    func testAReadingFindsTheProgramGone() async throws {
        let s = try await stage()
        s.program.end()
        await beat(s)
        await eventually(s, "it says so") { s.model.stand == .over }
        XCTAssertEqual(s.model.instead, "The program has ended. The picture is no longer shown.")
        XCTAssertTrue(s.model.held == nil && s.model.drawn == nil)
    }

    /// #3529
    func testRegionsThatCannotBeReadNowAreAskedForAgain() async throws {
        let hands = Hands()
        hands.isCovered = true
        let s = try await stage(hands: hands)
        s.program.refuseRegions(true)
        s.model.isVisible = true
        await eventually(s, "it asked") { s.program.regionWalks > 0 && s.model.isIdle }
        XCTAssertEqual(s.model.instead, "Reading\u{2026}", "nothing is known yet")
        s.model.fit(CGSize(width: 300, height: 300))
        await s.rig.settle()
        XCTAssertEqual(s.program.regionWalks, 1, "not again before the next beat")
        s.program.refuseRegions(false)
        await beat(s)
        await drawn(s)
        XCTAssertTrue(s.model.instead == nil)
        XCTAssertEqual([s.start, UInt64(s.program.regionWalks)], [Self.base, 2])
        s.program.refuseRegions(true)
        for _ in 0..<ProcessLabPicture.regionBeats { await beat(s); await drawn(s) }
        XCTAssertGreaterThan(s.program.regionWalks, 2)
        XCTAssertEqual(s.model.regions?.all.count, Self.memory.count, "what was known stays")
    }

    func testAProgramWithoutRegionsSaysSo() async throws {
        let hands = Hands()
        hands.isCovered = true
        let s = try await stage([:], hands: hands)
        s.model.isVisible = true
        await eventually(s, "it says so") { s.model.instead == "Nothing of this program can be read." }
        await beat(s)
        await eventually(s, "idle") { s.model.isIdle }
        XCTAssertEqual(s.program.regionWalks, 1, "that was an answer")
    }

    func testARegionThatGrowsAndOneThatGoes() async throws {
        let s = try await stage([Self.base: Self.numbers(0x1_0000)])
        s.program.add(Self.base, Self.numbers(0x2_0000))
        for _ in 1..<ProcessLabPicture.regionBeats { await beat(s); await drawn(s) }
        s.program.hold()
        await beat(s)
        await eventually(s, "the region is as long as it is now") { s.model.layout?.span.upperBound == Self.base + 0x1_FFFF && s.program.waiting == 1 }
        XCTAssertEqual(colour(try picture(s), 6, 2), [3, 1, 0], "the old picture stays until the new one is there")
        s.program.go()
        await drawn(s)
        XCTAssertEqual(s.start, Self.base)
    }

    func testTheChoicesAreKeptForTheProgramAndTheAddressIsNot() async throws {
        let hands = Hands(), s = try await stage(hands: hands)
        s.model.set(row: 100)
        s.model.set(kind: .grey)
        s.model.zoom(by: 1)
        s.model.show(Self.heap)
        s.held.close()
        XCTAssertTrue(s.model.held == nil && s.model.drawn == nil, "nothing is kept after closing")
        XCTAssertTrue(hands.ticks.isEmpty)
        let again = try await stage(hands: hands)
        XCTAssertEqual([again.model.row, again.model.zoom], [100, 3])
        XCTAssertEqual(again.model.rowText, "100")
        XCTAssertEqual(again.model.look.kind, .grey)
        XCTAssertEqual(again.start, Self.base, "not where it was")
        XCTAssertEqual(Mirror(reflecting: ProcessLabPictureChoice()).children.compactMap(\.label), ["row", "kind", "zoom"], "no address")
        await again.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        await again.rig.open(LabSessionRig.program(8, "/Applications/Other.app/Contents/MacOS/Other"))
        await drawn(again)
        XCTAssertEqual(again.model.row, 256, "of one program")
    }

    // MARK: the window

    func testTheLabOpensOneWindowAndClosesIt() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), program = BytesProgram(Self.memory, bad: [Self.broken])
        hands.program = program
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, libraries: { _, _ in PlaceLibraries([], number: 1) }), lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.quitting = NotificationCenter()
        lab.makePicture = { _ in self.make(rig, hands) }
        lab.makeRegions = { session in
            let held = ProcessLabRegionsWindow(ProcessLabRegions(session: session, map: { _, _ in nil }))
            (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in true })
            return held
        }
        var bytes: ProcessLabBytesWindow?
        lab.makeBytes = { lab in
            let held = ProcessLabBytesWindow(ProcessLabBytes(session: lab.session, libraries: { nil }, source: { _ in hands.program }, own: lab.own))
            (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in true })
            bytes = held
            return held
        }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        await rig.open()
        model.run(.picture)
        let first = try XCTUnwrap(lab.picture), window = try XCTUnwrap(first.window)
        XCTAssertEqual(window.title, "Memory as a Picture")
        XCTAssertTrue(window.isExcludedFromWindowsMenu)
        XCTAssertFalse(window.isRestorable)
        window.contentMinSize = .zero
        AppDelegate.applyThemedWindowSizing([window], scale: 1)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 800, height: 400))
        let s = Stage(rig: rig, program: program, held: first, window: window, hands: hands)
        await drawn(s)
        // From the regions.
        model.showRegions()
        let regions = try XCTUnwrap(lab.regions)
        regions.model.showPicture?(Self.heap)
        XCTAssertTrue(lab.picture === first, "one window")
        XCTAssertEqual(hands.presented, 2)
        XCTAssertEqual(s.start, Self.heap)
        // From the bytes, at the place under the pointer; and back to them.
        model.showBytes(Self.heap + 0x40)
        let held = try XCTUnwrap(bytes)
        await eventually(s, "the bytes are there") { held.model.view?.selection?.range.lowerBound == Self.heap + 0x40 }
        let view = try XCTUnwrap(held.model.view), item = try XCTUnwrap(ByteViewMenu.menu(view).items.first { $0.title == "Show as a Picture" } as? ProcessMenuItem)
        item.press()
        XCTAssertEqual(s.start, Self.heap + 0x40)
        first.model.showBytes?(Self.base + 0x20)
        await eventually(s, "the bytes go there") { view.selection?.range.lowerBound == Self.base + 0x20 }
        first.close()
        XCTAssertTrue(lab.picture == nil)
        model.showPicture(nil)
        let second = try XCTUnwrap(lab.picture)
        lab.close()
        XCTAssertTrue(second.window == nil, "it closes with the lab")
    }

    func testNothingIsCutAtTheSmallestSize() async throws {
        let s = try await stage(size: ProcessLabPictureView.smallestSize(scale: ThemeRuntime.scale)), root = try XCTUnwrap(s.window.contentView)
        let least = NSHostingController(rootView: ProcessLabPictureView(model: s.model)).sizeThatFits(in: NSSize(width: 10, height: 10))
        XCTAssertLessThanOrEqual(least.width, root.bounds.width, "every control has its room")
        s.model.set(kind: .decimal)
        let wide = NSHostingController(rootView: ProcessLabPictureView(model: s.model)).sizeThatFits(in: NSSize(width: 10, height: 10))
        XCTAssertLessThanOrEqual(wide.width, root.bounds.width)
        // The views made for measuring took the calls of the model.
        XCTAssertGreaterThan(try pane(s).bounds.width, 500 * ThemeRuntime.scale)
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        try await pictures { try $1.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\($0).png")) }
    }
    private func pictures(_ take: (String, Data) throws -> Void) async throws {
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        // A gradient, text and a region that cannot be read.
        let gradient = (0..<0x4_0000).map { at -> UInt8 in switch at & 3 { case 0: UInt8(at / 4 % 256); case 1: UInt8(at / 1_024 % 256); case 2: 128; default: 255 } }
        let text = Array(String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 3_000).utf8.prefix(0x2_0000))
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            for (name, place, kind, size) in [("gradient", Self.base, .rgba, ProcessLabPictureView.usualSize(scale: ThemeRuntime.scale)), ("text", Self.heap, .grey, ProcessLabPictureView.smallestSize(scale: ThemeRuntime.scale)),
                                              ("hole", Self.broken, .decimal, ProcessLabPictureView.smallestSize(scale: ThemeRuntime.scale))] as [(String, UInt64, ProcessLabPictureKind, NSSize)] {
                let s = try await stage([Self.base: gradient, Self.broken: [UInt8](repeating: 1, count: 0x8000), Self.heap: text, Self.last: Self.numbers(0x1000)], size: size)
                s.window.appearance = look
                s.model.set(kind: kind)
                s.model.show(place)
                s.model.point(at: CGPoint(x: 100, y: 60))
                await drawn(s)
                let page = try XCTUnwrap(s.window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                try take("picture-\(name)-\(isDark ? "dark" : "light")", try XCTUnwrap(picture.representation(using: .png, properties: [:])))
            }
        }
    }
}

private extension ProcessLabPictureBytes {
    var pixelsAreAllHoles: Bool { pixels(ProcessLabPictureLook()).allSatisfy { $0 == 0 } }
}
