import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3457: single bits of a made-up program: changed, put back and held, and what is offered for them.
@MainActor
final class ProcessLabHandBitsTests: XCTestCase {
    private func row(_ rig: LabHandRig, _ first: Int, _ count: Int, _ bytes: [UInt8], at address: UInt64 = 0x2000) throws -> KeptID {
        rig.memory[address] = bytes
        let kind = KeptKind.bits(try XCTUnwrap(KeptBits(first: first, count: count)))
        let id = try XCTUnwrap(rig.kept.add([KeptContent(name: "flags", data: KeptData(place: .address(address), kind: kind))]).first)
        rig.end()
        return id
    }
    /// The bytes are read by the rows on screen; here once by hand.
    private func see(_ rig: LabHandRig, _ id: KeptID, _ bytes: [UInt8]) { rig.kept.edit { $0.take([bytes], for: $0.reads(for: [id])) } }

    func testBitsAreChangedAndPutBackAndTheirNeighborsStay() async throws {
        let rig = LabHandRig()
        await rig.open()
        let id = try row(rig, 6, 3, [0b0011_1111, 0b1111_1110])
        rig.kept.change([id], to: "111")
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], [0xFF, 0xFF])
        XCTAssertEqual(rig.shown(id), "111")
        XCTAssertEqual(rig.changes.count, 1)
        // A neighbor changes, and the list has seen it.
        rig.memory[0x2000] = [0xF0, 0xFF]
        see(rig, id, [0xF0, 0xFF])
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], [0x30, 0xFE])
        rig.undo.redo()
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], [0xF0, 0xFF])
    }

    func testNothingIsPutBackOverANeighborThatNobodyHasSeen() async throws {
        let rig = LabHandRig()
        await rig.open()
        let id = try row(rig, 0, 1, [0])
        rig.kept.change([id], to: "1")
        await rig.serve()
        rig.memory[0x2000] = [0x81]
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], [0x81])
        XCTAssertEqual(rig.kept.list.note(of: id), .notPutBack(.otherValueThere))
        rig.hand.putBackAnyway()
        await rig.serve()
        XCTAssertEqual(rig.memory[0x2000], [0x80], "anyway: but the neighbor stays")
    }

    func testAShortTextIsRefusedWithTheCountAndNothingIsAsked() async throws {
        let rig = LabHandRig()
        await rig.open()
        let id = try row(rig, 0, 3, [0])
        rig.kept.change([id], to: "11")
        await rig.serve()
        XCTAssertEqual(rig.changes.count, 0)
        XCTAssertEqual(rig.kept.problem, KeptWords.miss(.bitCount(3)))
    }

    func testBitsAreHeldWithTheirMaskAndNeverGoUpOrDown() async throws {
        let rig = LabHandRig()
        await rig.open()
        let id = try row(rig, 6, 3, [0x7F, 0xFF])
        rig.kept.hold([id], .up)
        await rig.serve()
        XCTAssertEqual(rig.holds.count, 0)
        XCTAssertEqual(rig.kept.problem, ProcessLabHand.onlyNumbers)
        rig.kept.hold([id], .still)
        await rig.serve()
        XCTAssertEqual(rig.holds.joined().map(\.way), [.onlyBits([0xC0, 0x01])])
        XCTAssertTrue(MemoryHold.fits(rig.holds.joined().map { $0 }))
        XCTAssertEqual(rig.hand.held, 1)
        rig.kept.change([id], to: "000")
        await rig.serve()
        XCTAssertEqual(rig.held.values.map(\.way), [.onlyBits([0xC0, 0x01])], "a typed value is the held one from now on")
        XCTAssertEqual(rig.memory[0x2000], [0x3F, 0xFE])
    }

    func testAKeyThatIsLetGoPutsBackOnlyItsBits() async throws {
        let s = LabKeysRig()
        await s.open()
        let id = try row(s.rig, 0, 1, [0])
        let raise = s.add(.row(id), .raise, LabKeysRig.j, "1")
        XCTAssertEqual(s.hotkeys.faults[raise], "Only a number can be raised or lowered.")
        s.hotkeys.remove(raise, from: .row(id))
        s.add(.row(id), .set, LabKeysRig.k, "1", held: true)
        XCTAssertTrue(s.down())
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2000], [1])
        s.rig.memory[0x2000] = [0x41]
        s.up()
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2000], [0x40])
    }

    // MARK: what is offered

    private func table(_ rig: LabHandRig) -> KeptTableController {
        _ = ThemeStore.shared
        let controller = KeptTableController(model: rig.kept)
        controller.present = { _, _ in }
        return controller
    }

    func testTheMenusOfferOnlyWhatMakesSense() async throws {
        let rig = LabHandRig()
        await rig.open()
        let id = try row(rig, 3, 2, [0]), holds = table(rig).holdMenu([id])
        XCTAssertEqual(holds.items.prefix(3).map(\.isEnabled), [true, false, false])
        XCTAssertEqual(holds.items.dropFirst().first?.toolTip, ProcessLabHand.onlyNumbers)
    }

    /// #3495: of single bits the others stay as they were written.
    func testHeldBitsMayPutAByteBack() async throws {
        let rig = LabHandRig(), still = "The list holds a value there and puts it back.", perhaps = "The list holds a value there and may put it back."
        await rig.open()
        let id = try row(rig, 3, 2, [0]), whole = try XCTUnwrap(rig.rows([7], at: 0x2001).first)
        XCTAssertNil(rig.hand.heldWords(in: 0x2000...0x2004), "nothing is held")
        rig.hand.hold([id], .still)
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 1)
        XCTAssertEqual(rig.hand.heldWords(in: 0x2000...0x2004), perhaps)
        XCTAssertNil(rig.hand.heldWords(in: 0x2001...0x2004), "behind them")
        rig.hand.hold([whole], .still)
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 2)
        XCTAssertEqual(rig.hand.heldWords(in: 0x2000...0x2004), still)
        XCTAssertEqual(rig.hand.heldWords(in: 0x2000...0x2000), perhaps, "only the bits")
    }

    /// #3495: said in the cell, as a hint is not seen before a value is typed.
    func testForeignBitsSayAtTheRowThatTheyAreToBeChecked() async throws {
        let rig = LabHandRig(), words = "Check which bits are meant before you change them."
        await rig.open()
        let own = try row(rig, 3, 2, [0]), content = try XCTUnwrap(rig.kept.list[own])
        XCTAssertEqual(rig.kept.content(own, .kind), KeptCellContent(text: "2 bits, from bit 3", hint: "2 bits, from bit 3"))
        XCTAssertFalse(rig.kept.content(own, .value).hint.contains(words))
        var theirs = content
        theirs.asksWhichBits = true
        let id = try XCTUnwrap(rig.kept.add([theirs]).first)
        rig.end()
        XCTAssertEqual(rig.kept.content(id, .kind).text, "Check: 2 bits, from bit 3")
        XCTAssertTrue(rig.kept.content(id, .kind).hint.contains(words))
        XCTAssertTrue(rig.kept.content(id, .value).hint.contains(words), "in the small panel too")
        table(rig).bitsSheet([id]).take()
        rig.end()
        XCTAssertEqual(rig.kept.content(id, .kind).text, "2 bits, from bit 3")
        XCTAssertFalse(rig.kept.content(id, .value).hint.contains(words))
    }

    func testTheSheetTakesOnlyBitsThatThereAre() async throws {
        let rig = LabHandRig()
        await rig.open()
        let id = try row(rig, 3, 2, [0]), sheet = table(rig).bitsSheet([id])
        XCTAssertEqual([sheet.first.stringValue, sheet.count.stringValue], ["3", "2"])
        for (first, count) in [("8", "1"), ("", "1"), ("-1", "1"), ("0", "65"), ("0", "0"), ("0", "x")] {
            (sheet.first.stringValue, sheet.count.stringValue) = (first, count)
            sheet.fault.stringValue = ""
            sheet.take()
            XCTAssertFalse(sheet.fault.stringValue.isEmpty, "\(first) \(count)")
        }
        XCTAssertEqual(rig.kept.list[id]?.data?.kind, .bits(try XCTUnwrap(KeptBits(first: 3, count: 2))))
        (sheet.first.stringValue, sheet.count.stringValue) = (" 7", "64")
        sheet.take()
        rig.end()
        XCTAssertEqual(rig.kept.list[id]?.data?.kind, .bits(try XCTUnwrap(KeptBits(first: 7, count: 64))))
    }

    func testANeighborThatChangesMarksNothing() async throws {
        var list = KeptList()
        let kind = KeptKind.bits(try XCTUnwrap(KeptBits(first: 0, count: 1)))
        let id = try XCTUnwrap(list.add([KeptContent(name: "flag", data: KeptData(place: .address(0x10), kind: kind))]).first), rig = KeptTableRig(list), model = rig.model
        rig.source.values = [0x10: [0x01]]
        model.onScreen = { [id] }
        model.setTarget(rig.source)
        model.setOnScreen(true)
        await rig.eventually("first") { rig.clock.waits == 1 }
        XCTAssertEqual(model.content(id, .value).text, "1")
        rig.source.values = [0x10: [0x81]]
        rig.clock.tick()
        await rig.eventually("second") { rig.clock.waits == 2 }
        XCTAssertFalse(model.isChanged(id))
        rig.source.values = [0x10: [0x80]]
        rig.clock.tick()
        await rig.eventually("third") { rig.clock.waits == 3 }
        XCTAssertTrue(model.isChanged(id))
        XCTAssertEqual(model.content(id, .value).text, "0")
        model.setOnScreen(false)
    }
}
