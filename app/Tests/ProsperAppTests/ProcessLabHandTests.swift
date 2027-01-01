import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProsperEngineKernel

/// #3434: a made-up program behind the made-up tool: it takes, refuses and holds values as the real tool answers.
@MainActor
final class LabHandRig {
    let lab = LabSessionRig(), kept: KeptTableModel, hand: ProcessLabHand, undo = UndoManager()
    var memory: [UInt64: [UInt8]] = [:], obstacles: [UInt64: MemoryObstacle] = [:], held: [UInt32: MemoryHold] = [:]
    /// Each question for a change, with its new bytes.
    private(set) var changes: [[MemoryChange]] = [], holds: [[MemoryHold]] = [], letGo: [[UInt32]] = []
    /// The answer to the next questions for a change or a hold.
    var refusal: MemoryNo?
    /// #3547: so many of the next questions to let go find no room.
    var busy = 0
    /// #3526: written, but these lie there at once; nil: nothing can be read there any more. As MachWriter.writeHeld answers.
    var unsure: [UInt64: [UInt8]?] = [:]
    var ofResults: String?
    var session: ProcessLabSession { lab.session }

    init(_ kept: KeptTableModel = KeptTableModel(locale: Locale(identifier: "en_US"))) {
        self.kept = kept
        hand = ProcessLabHand(lab.session, kept)
        kept.hand = hand
        kept.undoManager = { [undo] in undo }
        hand.sayOfResults = { [unowned self] in ofResults = $0 }
    }

    func open(_ pid: Int32 = 7, allowed: Bool = true) async {
        await lab.open(LabSessionRig.program(pid))
        start()
        if allowed { await allow() }
    }
    func start() { kept.onChoose = { [hand] in hand.change($0, to: $1.value) } }
    func allow() async {
        session.pressChanging()
        await serve()
        await lab.say(.mayChange(.yes))
        await serve()
    }
    /// As ProcessLabModel does it.
    func gone() { hand.forget(); kept.programEnded(); kept.onChoose = nil }

    @discardableResult
    func rows(_ values: [Int32], at start: UInt64 = 0x1000) -> [KeptID] {
        for (n, value) in values.enumerated() { memory[start + UInt64(n) * 4] = LabSessionRig.bytes(value) }
        let ids = kept.add(values.indices.map { KeptTableRig.row("n\($0)", start + UInt64($0) * 4, .int32) })
        end()
        return ids
    }
    func value(_ id: KeptID) -> Int32? {
        guard case .at(let address)? = kept.list.address(of: id), let bytes = memory[address] else { return nil }
        return bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    }
    func shown(_ id: KeptID) -> String { kept.content(id, .value).text }

    /// The next step of the undo is one of its own, as with the next event of the app.
    func end() { if undo.groupingLevel > 0 { RunLoop.main.run(mode: .default, before: Date()) } }

    /// Answers until nothing is asked any more, or `most` questions.
    func serve(_ most: Int = .max) async {
        var idle = 0, count = 0
        while idle < 4, count < most {
            await lab.settle()
            guard let ask = lab.tool.open.first?.ask else { idle += 1; continue }
            (idle, count) = (0, count + 1)
            await lab.answer(answer(ask))
        }
        await lab.settle()
        end()
    }

    private func answer(_ ask: MemoryAsk) -> LabMadeUpTool.Answer {
        switch ask {
        case .values(let spots): return .success(.values(spots.map { spot in memory[spot.address].flatMap { $0.count >= spot.count ? Array($0.prefix(spot.count)) : nil } }))
        case .change(let list):
            changes.append(list)
            if let refusal { return .failure(refusal) }
            return .success(.changed(list.map { change in
                if let why = obstacles[change.address] { return .notWritable(why) }
                guard let now = memory[change.address] else { return .notWritable(.nothingThere) }
                guard now == change.expected else { return .otherBytes(now) }
                if let after = unsure[change.address] {
                    memory[change.address] = after
                    return .notConfirmed(now: after)
                }
                memory[change.address] = change.new
                return .written(old: now)
            }))
        case .hold(let rows):
            holds.append(rows)
            if let refusal { return .failure(refusal) }
            for row in rows { held[row.id] = row }
            return .success(.holding(held.count))
        case .letGo(let ids):
            letGo.append(ids)
            if busy > 0 {
                busy -= 1
                return .failure(.busy)
            }
            for id in ids { held[id] = nil }
            return .success(.holding(held.count))
        case .askToChange: return .success(.asking)
        case .takeBack: held = [:]; return .success(.takenBack)
        case .rows(let from, let count, _, _): return LabSessionRig.rows(from..<from + count)
        default: return .failure(.unreadable)
        }
    }
}

@MainActor
final class ProcessLabHandTests: XCTestCase {
    private typealias Rig = LabHandRig

    // MARK: changing

    func testNothingIsWrittenBeforeTheYesAndNothingWaitsAfterANo() async {
        let rig = Rig()
        await rig.open(allowed: false)
        let ids = rig.rows([5])
        rig.kept.change([ids[0]], to: "7")
        await rig.serve()
        XCTAssertEqual(rig.lab.tool.asked, [.askToChange], "the first act asks")
        await rig.lab.say(.mayChange(.no))
        await rig.serve()
        await rig.allow()
        XCTAssertEqual(rig.value(ids[0]), 5, "a later yes writes nothing that was typed before the no")
        XCTAssertTrue(rig.changes.isEmpty)
        XCTAssertFalse(rig.undo.undoActionName.contains("Value"))

        let other = Rig()
        await other.open(allowed: false)
        let row = other.rows([5])
        other.kept.change([row[0]], to: "7")
        other.kept.change([row[0]], to: "+1")
        await other.serve()
        XCTAssertTrue(other.changes.isEmpty)
        await other.lab.say(.mayChange(.yes))
        await other.serve()
        XCTAssertEqual(other.value(row[0]), 8, "both, in their order")
        XCTAssertEqual(other.lab.tool.asked.filter { $0 == .askToChange }.count, 1)
    }

    /// Beneath the hand: whoever asks it.
    func testTheSessionAsksNothingWithoutTheYes() async {
        let rig = Rig()
        await rig.open(allowed: false)
        let bytes = LabSessionRig.bytes(1)
        let change = Task { await rig.session.change([ProcessLabWrite(change: MemoryChange(address: 0x1000, new: bytes, expected: bytes), kind: .number(.int32), show: .usual)], ProcessLabAct(.list)) }
        await rig.serve()
        let hold = Task { await rig.session.hold([ProcessLabHeld(hold: MemoryHold(id: 1, address: 0x1000, bytes: bytes, way: .exactly), kind: .number(.int32), show: .usual, way: .still)], ProcessLabAct(.list)) }
        await rig.serve()
        XCTAssertTrue(rig.lab.tool.asked.isEmpty)
        guard case .failure(.onlyReading)? = await change.value else { return XCTFail("a change without the yes") }
        guard case .failure(.onlyReading)? = await hold.value else { return XCTFail("a hold without the yes") }
    }

    func testATextThatDoesNotFitSaysWhyAndAsksNothing() async {
        let rig = Rig()
        await rig.open(allowed: false)
        let ids = rig.rows([5]), group = rig.kept.newGroup([])
        for (text, why) in [("", "Type a value."), ("12x", "This is not a number."), ("1.5", "This kind holds whole numbers only."), ("99999999999", "The number is outside what this kind can hold.")] {
            rig.kept.change([ids[0]], to: text)
            XCTAssertEqual(rig.kept.problem, why)
        }
        if let group { rig.kept.change([group], to: "5") }
        XCTAssertEqual(rig.kept.problem, "A group has no value of its own.")
        await rig.serve()
        XCTAssertTrue(rig.lab.tool.asked.isEmpty)
        XCTAssertEqual(rig.session.changing, .no)
    }

    func testTheOldValueStaysUntilTheToolHasAnswered() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        rig.kept.change([ids[0]], to: "7")
        await rig.serve(1)
        XCTAssertEqual(rig.lab.tool.open.count, 1, "the change is asked and not answered")
        XCTAssertEqual(rig.shown(ids[0]), "5" + KeptTableWords.going)
        XCTAssertTrue(rig.kept.spoken(ids[0]).contains("waiting for an answer"))
        await rig.serve()
        XCTAssertEqual(rig.shown(ids[0]), "7")
        XCTAssertNil(rig.kept.problem)
    }

    func testManyRowsAreOneStepOfTheUndo() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6, 7])
        rig.kept.change(Set(ids), to: "+10")
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [15, 16, 17])
        XCTAssertEqual(rig.undo.undoActionName, "Change Value of 3 Rows")
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [5, 6, 7])
        XCTAssertEqual(rig.undo.undoActionName, "Add 3 Rows", "one step for all three")
        XCTAssertEqual(rig.undo.redoActionName, "Change Value of 3 Rows")
        rig.undo.redo()
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [15, 16, 17])
        rig.kept.change(Set(ids), to: "+-1")
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [14, 15, 16])
    }

    func testAnUndoLeavesWhatTheProgramChangedItselfUntilItIsAskedAgain() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6])
        rig.kept.change(Set(ids), to: "100")
        await rig.serve()
        rig.memory[0x1000] = LabSessionRig.bytes(42)
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [42, 6])
        XCTAssertEqual(rig.kept.problem, "1 of 2 put back. 1 has another value by now and was left alone.")
        XCTAssertTrue(rig.hand.left?.box === rig.kept)
        rig.hand.putBackAnyway()
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [5, 6])
        XCTAssertNil(rig.hand.left)
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 42, "it is an act of its own")
    }

    // MARK: #3535: which library was there

    private static func library(_ build: UInt8) -> ProcessLabGround { .library(.build(UUID(uuid: (build, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))), start: 0x1000) }
    private static func ground(_ rig: Rig, _ one: ProcessLabGround) { rig.session.groundOf = { _ in { $0 == 0x1000 ? one : .none } } }
    private static let elsewhere = "What is loaded at its address now is not what was there when you wrote it."
    private static let untold = "Prosper cannot tell whether the same is loaded there now, so nothing was written."

    /// The same bytes lie there each time: they tell nothing.
    func testUndoAndRedoLeaveAValueAloneWhereAnotherLibraryLiesNow() async {
        let one = Self.library(1), cases: [(ProcessLabGround, ProcessLabGround, Bool)] = [
            (one, one, true), (one, Self.library(2), false), (one, .none, false), (.none, one, false), (one, .unknown, true), (.unknown, one, true)]
        for (n, (then, now, goes)) in cases.enumerated() {
            for isRedo in [false, true] {
                let rig = Rig(), what = "\(n) \(isRedo)"
                await rig.open()
                let ids = rig.rows([5, 6])
                Self.ground(rig, then)
                rig.kept.change(Set(ids), to: "100")
                await rig.serve()
                if isRedo {
                    rig.undo.undo()
                    await rig.serve()
                    XCTAssertEqual(ids.map { rig.value($0) }, [5, 6], what)
                }
                Self.ground(rig, now)
                if isRedo { rig.undo.redo() } else { rig.undo.undo() }
                await rig.serve()
                let (old, new): ([Int32], Int32) = isRedo ? ([100, 100], 5) : ([5, 6], 100)
                XCTAssertEqual(ids.map { rig.value($0) }, [goes ? old[0] : new, old[1]], what + ": the other one goes on")
                XCTAssertEqual(rig.kept.problem, goes ? nil : "1 of 2 \(isRedo ? "changed" : "put back"). " + Self.elsewhere, what)
                XCTAssertNil(rig.hand.left, what + ": no button writes there")
            }
        }
    }

    /// Put Back Anyway looks at no bytes, so it writes only where the library is known to be the same as at the write, not as at the undo.
    func testPutBackAnywayOfTheListLooksAtTheLibraryOfTheWrite() async {
        let one = Self.library(1)
        for (then, undo, now, why) in [(one, one, one, nil), (one, one, Self.library(2), Self.elsewhere), (.unknown, one, one, Self.untold), (one, .unknown, .unknown, Self.untold), (one, .unknown, one, nil)] as [(ProcessLabGround, ProcessLabGround, ProcessLabGround, String?)] {
            let rig = Rig(), what = "\(then) \(undo) \(now)"
            await rig.open()
            let ids = rig.rows([5])
            Self.ground(rig, then)
            rig.kept.change(Set(ids), to: "100")
            await rig.serve()
            rig.memory[0x1000] = LabSessionRig.bytes(42)
            Self.ground(rig, undo)
            rig.undo.undo()
            await rig.serve()
            XCTAssertNotNil(rig.hand.left, what)
            Self.ground(rig, now)
            rig.hand.putBackAnyway()
            await rig.serve()
            XCTAssertEqual(ids.map { rig.value($0) }, [why == nil ? 5 : 42], what)
            XCTAssertEqual(rig.kept.problem, why.map { "0 of 1 changed. " + $0 }, what)
        }
    }

    func testTheUndoOfResultsLooksAtTheLibraryToo() async {
        let rig = Rig()
        await rig.open()
        rig.memory[0x1000] = LabSessionRig.bytes(5)
        Self.ground(rig, Self.library(1))
        rig.hand.change(results: [0x1000], .int32, isHex: false, to: "7")
        await rig.serve()
        Self.ground(rig, Self.library(2))
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.memory[0x1000], LabSessionRig.bytes(7))
        XCTAssertEqual(rig.ofResults, "0 of 1 put back. " + Self.elsewhere)
    }

    func testAHeldValueIsNotHeldOnInAnotherLibraryAfterAnUndo() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        Self.ground(rig, Self.library(1))
        rig.kept.change(Set(ids), to: "100")
        await rig.serve()
        rig.kept.hold(Set(ids), .still)
        await rig.serve()
        XCTAssertEqual(rig.held.count, 1)
        Self.ground(rig, Self.library(2))
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 100)
        XCTAssertTrue(rig.held.isEmpty)
        XCTAssertEqual(rig.hand.lost[ids[0]], .otherLibrary)
    }

    /// None of it was put back: the window offers no redo of nothing.
    func testAnUndoThatPutNothingBackLeavesNoRedo() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        rig.kept.change([ids[0]], to: "100")
        await rig.serve()
        rig.memory[0x1000] = nil
        rig.undo.undo()
        await rig.serve()
        XCTAssertFalse(rig.undo.canRedo)
        XCTAssertEqual(rig.kept.problem, "0 of 1 put back. This place in memory is gone.")
        XCTAssertEqual(rig.undo.undoActionName, "Add Row")
        rig.undo.undo()
        XCTAssertEqual(rig.kept.list.count, 0, "the step before it still goes")
    }

    func testAValueThatHasJustChangedIsTypedOver() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        rig.kept.change([ids[0]], to: "+1")
        await rig.serve(1)
        rig.memory[0x1000] = LabSessionRig.bytes(50)
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 51, "calculated with what is there")
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 50)
    }

    func testARowThatBecameAnotherKindTakesNothing() async {
        let rig = Rig()
        await rig.open(allowed: false)
        let ids = rig.rows([5])
        rig.kept.change([ids[0]], to: "7")
        await rig.serve()
        rig.kept.setKind([ids[0]], .float)
        rig.end()
        await rig.lab.say(.mayChange(.yes))
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 5)
        XCTAssertEqual(rig.kept.problem, "These rows are others by now, so nothing was changed.")
    }

    func testAValueTypedTwiceQuickly() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        rig.kept.change([ids[0]], to: "7")
        rig.kept.change([ids[0]], to: "9")
        await rig.serve(3)      // read, written, read
        XCTAssertEqual(rig.value(ids[0]), 7)
        XCTAssertEqual(rig.lab.tool.mostOpen, 1, "one after the other")
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 9)
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 7)
    }

    func testEachRefusalIsSaid() async {
        for (why, words) in [(MemoryObstacle.nothingThere, "This place in memory is gone."), (.protected, "This place in memory can only be read."), (.cannotBeRead, "The value cannot be read."),
                             (.refused, "The program did not take the value."), (.stopped, "Changing was stopped before it was written.")] {
            let rig = Rig()
            await rig.open()
            let ids = rig.rows([5, 6])
            rig.obstacles[0x1000] = why
            rig.kept.change(Set(ids), to: "8")
            await rig.serve()
            XCTAssertEqual(rig.kept.problem, "1 of 2 changed. " + words)
            XCTAssertEqual(rig.shown(ids[0]), "5")
            XCTAssertTrue(rig.kept.content(ids[0], .value).hint.contains(words))
            XCTAssertEqual(rig.undo.undoActionName, "Change Value of Row")
        }
        for (no, words) in [(MemoryNo.changeNotAllowed, "The program did not take the value."), (.onlyReading, "Changing was stopped before it was written.")] {
            let rig = Rig()
            await rig.open()
            let ids = rig.rows([5])
            rig.refusal = no
            rig.kept.change([ids[0]], to: "8")
            await rig.serve()
            XCTAssertEqual(rig.kept.problem, "0 of 1 changed. " + words)
            XCTAssertEqual(rig.undo.undoActionName, "Add Row")
        }
    }

    func testStopChangingInTheMiddleOfAThousandRows() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows(Array(repeating: 5, count: 1_000))
        rig.kept.change(Set(ids), to: "7")
        await rig.serve(2)      // all are read, the first 256 written
        XCTAssertEqual(rig.changes.map(\.count), [256])
        rig.session.pressChanging()
        await rig.serve()
        XCTAssertEqual(rig.changes.count, 2, "the one that was asked already, and no other")
        await rig.lab.say(.mayChange(.takenBack))
        await rig.serve()
        XCTAssertEqual(rig.changes.count, 2)
        XCTAssertEqual(ids.filter { rig.value($0) == 7 }.count, 512)
        XCTAssertEqual(rig.kept.problem, "512 of 1,000 changed. Changing was stopped before it was written.")
        XCTAssertEqual(rig.undo.undoActionName, "Change Value of 512 Rows")
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.changes.count, 2, "an undo needs a new yes")
        XCTAssertEqual(rig.session.changing, .asking)
        await rig.allowAsked()
        XCTAssertEqual(ids.filter { rig.value($0) == 5 }.count, 1_000)
    }

    func testAThousandRowsAreAFewQuestions() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows(Array(0..<1_000)), before = rig.lab.tool.asked.count
        rig.kept.change(Set(ids), to: "1")
        await rig.serve()
        XCTAssertEqual(rig.changes.map(\.count), [256, 256, 256, 232])
        XCTAssertEqual(rig.lab.tool.asked.count - before, 5, "one that reads, four that write")
        XCTAssertEqual(Set(ids.map { rig.value($0) }), [1])
    }

    func testTheProgramEndsInTheMiddle() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6])
        rig.kept.change([ids[0]], to: "7")
        rig.kept.hold([ids[1]], .still)
        await rig.serve(1)
        XCTAssertEqual(rig.lab.tool.open.count, 1)
        await rig.lab.say(.over(MemoryOver(.ended, "The program has ended.")))
        rig.gone()
        await rig.serve()
        XCTAssertTrue(rig.hand.holds.isEmpty)
        XCTAssertTrue(rig.holds.isEmpty)
        XCTAssertEqual(rig.undo.undoActionName, "Add 2 Rows")
        rig.kept.change([ids[0]], to: "9")
        XCTAssertEqual(rig.kept.problem, KeptTableWords.gone)
        // The next program is not held up by it.
        rig.kept.setTarget(nil)
        await rig.open(8)
        rig.kept.change([ids[0]], to: "8")
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 8)
    }

    // MARK: holding

    func testTheThreeWaysOfHolding() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6, 7])
        for (id, way) in zip(ids, KeptHoldWay.allCases) { rig.kept.hold([id], way) }
        XCTAssertEqual(rig.hand.held, 0, "not before the tool says so")
        XCTAssertEqual(rig.kept.holdContent(ids[0])?.isOnItsWay, true)
        await rig.serve()
        XCTAssertEqual(rig.holds.joined().map(\.way), [.exactly, .onlyGrows(.int32), .onlyFalls(.int32)])
        XCTAssertEqual(rig.holds.joined().map(\.bytes), [5, 6, 7].map { LabSessionRig.bytes($0) })
        XCTAssertEqual(rig.hand.held, 3)
        XCTAssertTrue(rig.kept.spoken(ids[1]).contains("may go up"))
        rig.kept.switchHold(Set(ids))
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 0)
        XCTAssertTrue(rig.held.isEmpty)
        rig.kept.switchHold([ids[0]])
        await rig.serve()
        rig.kept.switchHold(Set(ids))
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 3, "one of them was off, so all are on")
        rig.hand.letAllGo()
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 0)
    }

    func testAHoldAsksFirstToo() async {
        let rig = Rig()
        await rig.open(allowed: false)
        let ids = rig.rows([5])
        rig.kept.switchHold([ids[0]])
        await rig.serve()
        await rig.lab.say(.mayChange(.no))
        await rig.serve()
        XCTAssertTrue(rig.holds.isEmpty)
        XCTAssertEqual(rig.kept.holdContent(ids[0])?.isOnItsWay, false)
    }

    func testATypedValueForAHeldRowIsTheHeldOne() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([50])
        rig.kept.hold([ids[0]], .up)
        await rig.serve()
        rig.kept.change([ids[0]], to: "7")
        await rig.serve()
        XCTAssertEqual(rig.held.values.map(\.bytes), [LabSessionRig.bytes(7)], "one hold, with the new value")
        XCTAssertEqual(rig.held.values.map(\.way), [.onlyGrows(.int32)])
        XCTAssertEqual(rig.hand.held, 1)
        let order = rig.lab.tool.asked.suffix(4).map { switch $0 { case .values: "read"; case .letGo: "let go"; case .change: "change"; case .hold: "hold"; default: "?" } }
        XCTAssertEqual(order, ["read", "let go", "change", "hold"], "or the tool would put the old one back")
        rig.obstacles[0x1000] = .refused
        rig.kept.change([ids[0]], to: "9")
        await rig.serve()
        XCTAssertEqual(rig.held.values.map(\.bytes), [LabSessionRig.bytes(7)], "one that was not written stays held as it was")
    }

    func testARowThatTheToolLetsGoSaysWhy() async throws {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6])
        rig.kept.hold(Set(ids), .still)
        await rig.serve()
        let number = try XCTUnwrap(rig.hand.holds[ids[0]]?.number)
        await rig.lab.say(.letGo(id: number, .protected))
        XCTAssertEqual(rig.hand.held, 1)
        XCTAssertEqual(rig.kept.holdContent(ids[0])?.isLost, true)
        XCTAssertEqual(rig.kept.problem, "1 value is not held any more. This place in memory can only be read.")
        rig.kept.hold([ids[0]], .still)
        await rig.serve()
        await rig.lab.say(.letGo(id: number, .protected))
        XCTAssertEqual(rig.hand.held, 2, "the word about an earlier hold does not count")
        XCTAssertEqual(rig.kept.holdContent(ids[0])?.isLost, false)
    }

    func testWhatCannotBeHeldIsSaid() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows(Array(repeating: 1, count: 101))
        rig.kept.hold(Set(ids), .still)
        XCTAssertEqual(rig.kept.problem, "Prosper holds 100 values at most.")
        rig.kept.edit { list in KeptLength(4).map { try? list.setKind([ids[0]], KeptKind.bytes($0)) } }
        rig.kept.hold([ids[0]], .up)
        XCTAssertEqual(rig.kept.problem, "Only a number can be held so that it may go up or down.")
        rig.memory[0x1004] = nil
        rig.kept.hold([ids[1]], .still)
        await rig.serve()
        XCTAssertEqual(rig.kept.problem, "What cannot be read cannot be held.")
        rig.refusal = .changeNotAllowed
        rig.kept.hold([ids[2]], .still)
        await rig.serve()
        XCTAssertEqual(rig.kept.problem, "macOS did not allow Prosper to change this program.")
        XCTAssertTrue(rig.hand.holds.isEmpty)
    }

    /// The app sends nothing for them, however long they are held.
    func testAHundredHeldRowsAskNothingMore() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows(Array(repeating: 1, count: 100)), before = rig.lab.tool.asked.count
        rig.kept.hold(Set(ids), .still)
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 100)
        XCTAssertEqual(rig.lab.tool.asked.count - before, 2)
        XCTAssertTrue(rig.lab.ticks.isEmpty, "no clock")
        await rig.serve()
        XCTAssertEqual(rig.lab.tool.asked.count - before, 2)
    }

    func testStopChangingLetsAllGo() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        rig.kept.hold([ids[0]], .still)
        await rig.serve()
        rig.session.pressChanging()
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 1, "held until the tool says so")
        await rig.lab.say(.mayChange(.takenBack))
        await rig.serve()
        XCTAssertEqual(rig.hand.held, 0)
        await rig.allow()
        XCTAssertEqual(rig.holds.count, 1, "a new yes holds nothing by itself")
    }

    func testAnotherProgramHoldsNothing() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        rig.kept.hold([ids[0]], .still)
        await rig.serve()
        await rig.open(8)
        XCTAssertTrue(rig.hand.holds.isEmpty)
        XCTAssertTrue(rig.holds.count == 1)
        XCTAssertNil(rig.kept.holdContent(ids[0])?.way)
    }

    func testARowThatGoesOrIsAnotherIsLetGo() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6])
        rig.kept.hold(Set(ids), .still)
        await rig.serve()
        rig.kept.delete([ids[0]])
        rig.end()
        rig.kept.setKind([ids[1]], .uint32)
        await rig.serve()
        XCTAssertTrue(rig.held.isEmpty)
        XCTAssertEqual(rig.hand.held, 0)
        rig.undo.undo()
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.kept.list.count, 2)
        XCTAssertEqual(rig.holds.count, 1, "a row that comes back is not held")
    }

    func testAnOpenedListHoldsNothing() async throws {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        rig.kept.hold([ids[0]], .still)
        await rig.serve()
        let place = PlaceText.whole(.address(0x1000))
        let text = "{\"format\": \"Process Lab list\", \"version\": 1, \"rows\": [{\"name\": \"a\", \"type\": \"int32\", \"place\": \"\(place)\", \"held\": true, \"hold\": \"still\"}]}"
        let file = try KeptFile(reading: Array(text.utf8))
        let new = rig.kept.edit { (try? $0.open(file)) ?? [] }
        rig.kept.show()
        rig.kept.setFilter("a")     // the rows are put together anew, as after each act
        await rig.serve()
        XCTAssertEqual(new.count, 1)
        XCTAssertTrue(rig.held.isEmpty)
        XCTAssertEqual(rig.hand.held, 0)
        XCTAssertNil(rig.kept.holdContent(new[0])?.way)
        XCTAssertEqual(rig.holds.count, 1)
    }

    // MARK: results

    func testResultsAreChangedWithAnUndoOfTheirOwn() async {
        let rig = Rig()
        await rig.open()
        for n in 0..<3 { rig.memory[0x1000 + UInt64(n) * 4] = LabSessionRig.bytes(5) }
        rig.hand.change(results: [0x1000, 0x1004, 0x1008], .int32, isHex: false, to: "+2")
        await rig.serve(1)
        XCTAssertEqual(rig.hand.addresses, [0x1000, 0x1004, 0x1008])
        await rig.serve()
        XCTAssertTrue(rig.hand.addresses.isEmpty)
        XCTAssertEqual(rig.memory[0x1008], LabSessionRig.bytes(7))
        XCTAssertEqual(rig.undo.undoActionName, "Change Value of 3 Rows")
        rig.memory[0x1004] = LabSessionRig.bytes(1)
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual([0x1000, 0x1004, 0x1008].map { rig.memory[$0] }, [5, 1, 5].map { LabSessionRig.bytes($0) })
        XCTAssertEqual(rig.ofResults, "2 of 3 put back. 1 has another value by now and was left alone.")
        rig.hand.change(results: [0x1000], .int32, isHex: false, to: "x")
        XCTAssertEqual(rig.ofResults, "This is not a number.")
        await rig.lab.say(.over(MemoryOver(.ended, "The program has ended.")))
        rig.gone()
        XCTAssertFalse(rig.undo.canUndo)
        XCTAssertFalse(rig.undo.canRedo)
    }

    // MARK: the table

    private func stage(_ rig: Rig, _ size: NSSize = NSSize(width: 700, height: 260)) -> (KeptTablePane, NSWindow) {
        _ = ThemeStore.shared
        let pane = KeptTablePane(model: rig.kept)
        rig.kept.undoManager = { [undo = rig.undo] in undo }
        pane.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in window.contentView = nil }
        return (pane, window)
    }
    private func cell<C: NSView>(_ pane: KeptTablePane, _ id: KeptID, _ column: Int) throws -> C {
        let row = try XCTUnwrap(pane.controller.shown.firstIndex(of: id))
        return try XCTUnwrap(pane.controller.outline.view(atColumn: column, row: row, makeIfNecessary: true) as? C)
    }
    private func ended(_ field: NSTextField, _ movement: NSTextMovement) -> Notification {
        Notification(name: NSControl.textDidEndEditingNotification, object: field, userInfo: ["NSTextMovement": movement.rawValue])
    }

    func testReturnWritesAndEscapeAClickAndSortingDoNot() async throws {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6]), (pane, _) = stage(rig)
        func type(_ text: String) throws -> NSTextField {
            pane.controller.beginChange([ids[0]])
            let cell: KeptCell = try cell(pane, ids[0], 3)
            XCTAssertTrue(cell.label.isEditable)
            cell.label.stringValue = text
            return cell.label
        }
        _ = pane.controller.control(try type("70"), textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        pane.controller.controlTextDidEndEditing(ended(try type("71"), .other))
        let field = try type("72")
        rig.kept.click(.name)
        pane.controller.controlTextDidEndEditing(ended(field, .return))
        await rig.serve()
        XCTAssertTrue(rig.changes.isEmpty)
        pane.controller.controlTextDidEndEditing(ended(try type("73"), .return))
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 73)
        let shown: KeptCell = try cell(pane, ids[0], 3)
        XCTAssertEqual(shown.label.stringValue, "73")
    }

    func testSpaceHoldsAndTheBarCounts() async throws {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6]), (pane, _) = stage(rig)
        XCTAssertTrue(pane.letAllGo.isHidden)
        pane.controller.outline.selectRowIndexes([0, 1], byExtendingSelection: false)
        let space = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: " ",
                                                   charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        pane.controller.outline.keyDown(with: space)
        let box: KeptHoldCell = try cell(pane, ids[0], 4)
        XCTAssertEqual(box.box.state, .mixed, "on its way")
        await rig.serve()
        XCTAssertEqual(box.box.state, .on)
        XCTAssertEqual(pane.held.stringValue, "2 held")
        XCTAssertFalse(pane.letAllGo.isHidden)
        box.box.performClick(nil)
        XCTAssertEqual(box.box.state, .mixed)
        await rig.serve()
        XCTAssertEqual(box.box.state, .off)
        XCTAssertEqual(pane.held.stringValue, "1 held")
        pane.letAllGo.performClick(nil)
        await rig.serve()
        XCTAssertTrue(pane.held.isHidden)
        XCTAssertEqual(pane.controller.holdMenu([ids[0]]).items.map(\.title), ["Hold Still", "Hold, May Go Up", "Hold, May Go Down", "", "Let Go"])
    }

    func testTheBoxesAreOnScreenInTheSmallestWindow() async {
        _ = ThemeStore.shared
        let rig = Rig()
        await rig.open()
        rig.rows([5])
        let wide = ProcessLabView.smallestSize(scale: ThemeRuntime.scale).width, (pane, _) = stage(rig, NSSize(width: wide, height: 260)), outline = pane.controller.outline
        XCTAssertEqual(outline.numberOfColumns, 5)
        if let last = outline.tableColumns.indices.last { XCTAssertLessThanOrEqual(outline.rect(ofColumn: last).maxX, pane.controller.scroll.contentSize.width + 0.5) }
    }

    func testTheSheetForSeveralRows() async throws {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5, 6]), (pane, _) = stage(rig)
        var sheets: [KeptValueWindow] = []
        pane.controller.present = { sheet, _ in (sheet as? KeptValueWindow).map { sheets.append($0) } }
        for (act, text, want) in [(KeptValueWindow.Act.set, "10", [10, 10]), (.add, "5", [15, 15]), (.takeAway, "6", [9, 9])] as [(KeptValueWindow.Act, String, [Int32])] {
            pane.controller.beginChange(Set(ids))
            let sheet = try XCTUnwrap(sheets.last)
            sheet.choice.selectItem(at: act.rawValue)
            sheet.field.stringValue = text
            sheet.take()
            await rig.serve()
            XCTAssertEqual(ids.map { rig.value($0) }, want)
        }
        XCTAssertEqual(sheets.count, 3)
    }

    /// For the eye.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua), rig = Rig()
            NSApp?.appearance = look
            await rig.open()
            let ids = rig.rows([5, 6, 7, 8, 9, 10])
            rig.kept.setColor([ids[1]], .red)
            rig.end()
            for (id, way) in zip(ids, KeptHoldWay.allCases) { rig.kept.hold([id], way) }
            rig.kept.hold([ids[4]], .still)
            rig.kept.change([ids[3]], to: "80")
            await rig.serve()
            rig.memory[0x100C] = LabSessionRig.bytes(1)
            rig.undo.undo()
            await rig.serve()
            if let number = rig.hand.holds[ids[4]]?.number { await rig.lab.say(.letGo(id: number, .protected)) }
            rig.kept.hold([ids[5]], .still)
            rig.kept.say("0 of 1 put back. 1 has another value by now and was left alone.")
            await rig.serve(1)
            for width in [760, 430] as [CGFloat] {
                let (pane, window) = stage(rig, NSSize(width: width, height: 230))
                window.appearance = look
                pane.layoutSubtreeIfNeeded()
                let picture = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds))
                pane.cacheDisplay(in: pane.bounds, to: picture)
                let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("hold-\(isDark ? "dark" : "light")-\(Int(width)).png"))
            }
        }
    }
}

private extension LabHandRig {
    /// The question stands already.
    func allowAsked() async {
        await lab.say(.mayChange(.yes))
        await serve()
    }
}
