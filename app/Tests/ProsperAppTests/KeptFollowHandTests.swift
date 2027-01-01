import AppKit
import Carbon
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProsperShortcuts

/// #3488: the kept list and the hand at one made-up program, whose pointers move when the test says so.
@MainActor
final class LabFollowRig {
    let clock: KeptTableFakeClock, rig: LabHandRig
    var kept: KeptTableModel { rig.kept }
    var hand: ProcessLabHand { rig.hand }
    var asked: [MemoryAsk] { rig.lab.tool.asked }

    init() {
        let clock = KeptTableFakeClock()
        self.clock = clock
        rig = LabHandRig(KeptTableModel(locale: Locale(identifier: "en_US")) { try await clock.wait() })
    }

    /// A row whose pointer at 1000 leads to 2000, and its value 10 behind that.
    func row(_ value: Int32 = 5) -> KeptID {
        rig.memory = [0x1000: KeptFollowTests.pointer(0x2000), 0x2010: LabSessionRig.bytes(value), 0x3010: LabSessionRig.bytes(70)]
        let ids = kept.add([KeptFollowTests.row("led", .address(0x1000), [0x10], .int32)])
        rig.end()
        kept.onScreen = { ids }
        return ids[0]
    }
    func lead(to address: UInt64) { rig.memory[0x1000] = KeptFollowTests.pointer(address) }

    func open(allowed: Bool = true, isOnScreen: Bool = true) async {
        await rig.open(allowed: allowed)
        kept.setTarget(ProcessLabKeptSource(rig.session))
        if isOnScreen {
            kept.setOnScreen(true)
            await until("the first time around") { self.clock.waits == 1 }
        }
    }
    func again() async {
        let waits = clock.waits
        clock.tick()
        await until("once more around") { self.clock.waits > waits }
        await rig.serve()
    }
    /// Answers all questions until it is so.
    func until(_ what: String, _ isSo: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end {
            if rig.lab.tool.open.isEmpty { try? await Task.sleep(for: .milliseconds(2)) } else { await rig.serve(1) }
        }
        XCTAssertTrue(isSo(), what)
    }
    /// Only what holds and lets go, in their order.
    var order: [String] {
        asked.compactMap { ask in
            switch ask {
            case .hold(let rows): "hold " + rows.map { PlaceText.hex($0.address) }.joined(separator: " ")
            case .letGo: "let go"
            default: nil
            }
        }
    }
    func places(from start: Int) -> [[UInt64]] {
        asked.dropFirst(start).compactMap { if case .values(let spots) = $0 { spots.map(\.address) } else { nil } }
    }
}

@MainActor
final class KeptFollowHandTests: XCTestCase {
    private func rig() -> LabFollowRig {
        let s = LabFollowRig()
        addTeardownBlock { @MainActor in s.kept.setTarget(nil) }
        return s
    }

    // MARK: writing

    func testAWriteGoesWhereThePointersLeadAndIsFollowedDirectlyBefore() async throws {
        let s = rig(), id = s.row()
        await s.open()
        XCTAssertEqual(s.rig.shown(id), "5")
        let start = s.asked.count
        s.kept.change([id], to: "+2")
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(7))
        XCTAssertEqual(s.places(from: start), [[0x2010], [0x1000]])
        guard case .change? = s.asked.last else { return XCTFail("nothing stands between the last look at the pointers and the write") }
        s.rig.undo.undo()
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(5))
    }

    func testNothingIsWrittenWhenThePointersLeadElsewhereByThen() async {
        let s = rig(), id = s.row()
        await s.open()
        s.lead(to: 0x3000)
        s.kept.change([id], to: "9")
        await s.rig.serve()
        XCTAssertTrue(s.rig.changes.isEmpty)
        XCTAssertEqual(s.kept.list.note(of: id), .notChanged(.leadsElsewhere))
        XCTAssertTrue(s.kept.content(id, .value).hint.contains("The pointers lead somewhere else by now. Look at the value and try again."))
        XCTAssertTrue(s.kept.problem?.contains("lead somewhere else") == true)
        XCTAssertFalse(s.rig.undo.undoActionName.contains("Value"))
        await s.again()
        XCTAssertEqual(s.rig.shown(id), "70")
        s.kept.change([id], to: "9")
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x3010], LabSessionRig.bytes(9))
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(5))
        s.lead(to: 0x2000)
        s.rig.undo.undo()
        await s.rig.serve()
        XCTAssertEqual(s.rig.changes.count, 1, "an undo writes to no old address either")
        XCTAssertEqual(s.rig.memory[0x3010], LabSessionRig.bytes(9))
    }

    func testAnAnswerToTheQuestionThatComesLateWritesToNoOtherAddressThanTheOneSeen() async {
        let s = rig(), id = s.row()
        await s.open(allowed: false)
        s.kept.change([id], to: "9")
        await s.rig.serve()
        s.lead(to: 0x3000)
        await s.again()
        XCTAssertEqual(s.kept.list.address(of: id), .at(0x3010))
        await s.rig.lab.say(.mayChange(.yes))
        await s.rig.serve()
        XCTAssertTrue(s.rig.changes.isEmpty)
        XCTAssertEqual(s.kept.list.note(of: id), .notChanged(.leadsElsewhere))
    }

    func testARowThatLeadsNowhereIsRefusedWithTheWordsOfItsFault() async {
        let s = rig(), id = s.row()
        await s.open(isOnScreen: false)
        let start = s.asked.count
        s.kept.change([id], to: "9")
        await s.rig.serve()
        XCTAssertEqual(s.kept.problem, PlaceWords.fault(.notFollowed))
        XCTAssertEqual(s.asked.count, start, "nothing is asked")
        s.kept.setOnScreen(true)
        await s.until("read") { s.clock.waits == 1 }
        s.lead(to: 0)
        s.kept.change([id], to: "9")
        await s.rig.serve()
        XCTAssertTrue(s.rig.changes.isEmpty)
        XCTAssertTrue(s.kept.problem?.contains(PlaceWords.fault(.step(1))) == true, s.kept.problem ?? "-")
        await s.again()
        s.kept.change([id], to: "9")
        XCTAssertEqual(s.kept.problem, PlaceWords.fault(.step(1)))
        s.kept.hold([id], .still)
        await s.rig.serve()
        XCTAssertTrue(s.rig.holds.isEmpty)
        XCTAssertEqual(s.kept.problem, "What cannot be read cannot be held. " + PlaceWords.fault(.step(1)))
    }

    // MARK: holding

    func testAHoldMovesWithTheWayAndTheOldOneEndsFirst() async throws {
        let s = rig(), id = s.row()
        await s.open()
        s.kept.hold([id], .up)
        await s.rig.serve()
        XCTAssertEqual(s.order, ["hold 2010"])
        s.lead(to: 0x3000)
        await s.again()
        XCTAssertEqual(s.order, ["hold 2010", "let go", "hold 3010"])
        XCTAssertEqual(s.rig.letGo, [s.rig.holds.first?.map(\.id)])
        let old = try XCTUnwrap(s.rig.holds.first?.first), new = try XCTUnwrap(s.rig.holds.last?.first)
        XCTAssertEqual(new.bytes, old.bytes, "the same value")
        XCTAssertEqual(new.way, old.way)
        XCTAssertEqual(s.rig.held.values.map(\.address), [0x3010])
        XCTAssertEqual(s.kept.holdContent(id)?.way, .up)
        await s.again()
        XCTAssertEqual(s.order.count, 3, "nothing moved")
    }

    func testAHoldWithAWayThatBreaksEnds() async {
        let s = rig(), id = s.row()
        await s.open()
        s.kept.hold([id], .still)
        await s.rig.serve()
        s.lead(to: 0)
        await s.again()
        XCTAssertEqual(s.order, ["hold 2010", "let go"])
        XCTAssertTrue(s.rig.held.isEmpty)
        XCTAssertNil(s.hand.holds[id])
        XCTAssertEqual(s.kept.holdContent(id)?.hint, "Not held any more. Step 1 of the pointers leads nowhere.")
        XCTAssertEqual(s.kept.problem, "1 value is not held any more. Step 1 of the pointers leads nowhere.")
    }

    func testCoveredOnlyHeldPointerRowsAreFollowed() async {
        let s = rig(), id = s.row()
        let more = s.kept.add([KeptFollowTests.row("other", .address(0x1100), [0], .int32), KeptTableRig.row("plain", 0x2010, .int32)])
        s.rig.memory[0x1100] = KeptFollowTests.pointer(0x3010)
        s.kept.onScreen = { [id] + more }
        await s.open()
        s.kept.hold([id, more[1]], .still)
        await s.rig.serve()
        s.kept.setOnScreen(false)
        let start = s.asked.count
        await s.again()
        XCTAssertEqual(s.places(from: start), [[0x1000]], "its pointer alone, and no value")
        s.lead(to: 0x3000)
        await s.again()
        XCTAssertEqual(Set(s.rig.held.values.map(\.address)), [0x2010, 0x3010], "it moves all the same")
        s.kept.hold([id], nil)
        await s.rig.serve()
        s.clock.tick()
        await s.until("no reading any more") { !s.kept.isReading }
        let end = s.asked.count
        s.kept.hold([id], .still)
        await s.until("held while covered, and followed from then on") { s.kept.isReading && s.hand.holds[id]?.isOnItsWay == false }
        XCTAssertGreaterThan(s.asked.count, end)
        s.rig.gone()
        XCTAssertFalse(s.kept.isReading)
    }

    func testAHeldRowWithOtherStepsIsLetGoAndNotHeldAnew() async {
        let s = rig(), id = s.row()
        s.rig.memory[0x2018] = LabSessionRig.bytes(8)
        await s.open()
        s.kept.hold([id], .still)
        await s.rig.serve()
        XCTAssertTrue(s.kept.setPlace([id], .address(0x1000), path: KeptPath([PlaceDistance(0x18)])))
        await s.rig.serve()
        await s.again()
        XCTAssertEqual(s.order, ["hold 2010", "let go"])
        XCTAssertEqual(s.rig.shown(id), "8")
    }

    func testAValueTypedOverAHeldOneThatMovedStaysHeldWhereItLeadsNow() async {
        let s = rig(), id = s.row()
        await s.open()
        s.kept.hold([id], .still)
        await s.rig.serve()
        s.lead(to: 0x3000)
        s.kept.change([id], to: "9")
        await s.rig.serve()
        XCTAssertTrue(s.rig.changes.isEmpty)
        XCTAssertEqual(s.order, ["hold 2010", "let go", "hold 3010"])
        XCTAssertEqual(s.rig.holds.last?.first?.bytes, LabSessionRig.bytes(5))
    }

    func testAHoldThatTheToolLetGoMeanwhileIsNotBegunAnew() async {
        let s = rig(), id = s.row()
        await s.open()
        s.kept.hold([id], .still)
        await s.rig.serve()
        s.lead(to: 0x3000)
        s.rig.refusal = .tooManyHolds
        await s.again()
        XCTAssertNil(s.hand.holds[id], "the tool took no new one")
        XCTAssertEqual(s.kept.problem, MemoryNo.tooManyHolds.words)
        s.rig.refusal = nil
        await s.again()
        XCTAssertEqual(s.order, ["hold 2010", "let go", "hold 3010"], "and it is not tried again")
    }

    func testAnOlderLookAtThePointersIsNotPutOverANewerOne() async {
        let s = rig(), id = s.row()
        // A long way beside it: its last answers come after the hand has followed the row anew.
        for n in 0..<8 { s.rig.memory[0x5000 + UInt64(n) * 8] = KeptFollowTests.pointer(0x5008 + UInt64(n) * 8) }
        let long = s.kept.add([KeptFollowTests.row("long", .address(0x5000), Array(repeating: 0, count: 8), .int32)])
        s.kept.onScreen = { [id] + long }
        await s.open()
        s.clock.tick()
        await s.until("the first page is asked") { s.asked.last == .values([MemorySpot(address: 0x1000, count: 8), MemorySpot(address: 0x5000, count: 8)]) }
        await s.rig.serve(1)
        s.lead(to: 0x3000)
        s.kept.change([id], to: "9")
        await s.until("once more around") { s.clock.waits == 2 }
        await s.rig.serve()
        XCTAssertTrue(s.rig.changes.isEmpty)
        XCTAssertEqual(s.kept.list.address(of: id), .at(0x3010))
        XCTAssertEqual(s.rig.shown(id), "70")
    }

    // MARK: hotkeys

    func testAHotkeyFollowsFirstAndPutsNothingBackAtAnOldAddress() async {
        let s = rig(), id = s.row(), world = LabKeysRig.World(), hotkeys = ProcessLabHotkeys(s.rig.session, s.kept, s.hand, LabKeysRig.hands(world))
        s.kept.hotkeys = hotkeys
        await s.open(isOnScreen: false)
        hotkeys.follow(.open)
        let key = hotkeys.add(.row(id)) ?? -1
        hotkeys.change(key, in: .row(id)) { ($0.act, $0.keys, $0.value, $0.onlyWhileHeld) = (.set, LabKeysRig.k, "99", true) }
        world.front = 7
        world.watch?.hear(7, true)
        XCTAssertEqual(world.handles.filter(\.isTaken).count, 1)
        world.handles.last { $0.isTaken }?.down()
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(99), "nobody has looked at the row yet")
        s.lead(to: 0x3000)
        world.handles.last { $0.isTaken }?.up()
        await s.rig.serve()
        XCTAssertEqual(s.rig.changes.count, 1)
        XCTAssertEqual(s.rig.memory[0x2010], LabSessionRig.bytes(99))
        XCTAssertEqual(s.kept.problem, "The value from before the hotkey was not put back. The pointers lead somewhere else by now. Look at the value and try again.")
    }
}
