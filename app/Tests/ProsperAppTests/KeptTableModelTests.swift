import AppKit
import ProsperCore
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3377: the model of the kept values: reading, undo, filter, sort, copy and paste.
@MainActor
final class KeptTableModelTests: XCTestCase {
    private typealias Rig = KeptTableRig

    /// a at 0x10, b at 0x20, a group with c at 0x30; a and b are "on screen".
    private func rig() -> (Rig, [KeptID], KeptID) {
        let rig = Rig(), ids = rig.model.add([Rig.row("b", 0x20), Rig.row("a", 0x10), KeptContent(name: "group", data: nil)])
        let inner = rig.model.add([Rig.row("c", 0x30)], at: .into(ids[2]))
        rig.model.onScreen = { Array(ids.prefix(2)) }
        // Outside of `event` nothing is kept: a manager without a group open throws.
        rig.model.undoManager = { [unowned rig] in rig.undo.groupingLevel > 0 || rig.undo.isUndoing || rig.undo.isRedoing ? rig.undo : nil }
        rig.source.values = [0x10: [1], 0x20: [2], 0x30: [3]]
        addTeardownBlock { @MainActor in rig.model.setOnScreen(false); rig.model.setTarget(nil); rig.source.answer(.gone) }
        return (rig, ids, inner[0])
    }

    // MARK: reading

    func testOnlyRowsOnScreenAndOnlyWhileTheTableIs() async {
        let (rig, ids, inner) = rig(), model = rig.model
        model.setTarget(rig.source)
        XCTAssertFalse(model.isReading, "not on screen")
        model.setOnScreen(true)
        await rig.eventually("read") { rig.clock.waits == 1 }
        XCTAssertEqual(rig.source.asked.map { $0.map(\.address) }, [[0x20, 0x10]])
        XCTAssertFalse(rig.source.wasOnMain)
        XCTAssertEqual(model.content(ids[0], .value).text, "2")
        XCTAssertEqual(model.content(inner, .value).text, KeptTableWords.unknown)
        model.setOnScreen(false)
        XCTAssertFalse(model.isReading)
        rig.clock.tick()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(rig.source.asked.count, 1)
        model.setOnScreen(true)
        await rig.eventually("again") { rig.source.asked.count > 1 }
    }

    func testAChangedValueIsMarkedForTwoReadings() async {
        let (rig, ids, _) = rig(), model = rig.model
        model.setTarget(rig.source)
        model.setOnScreen(true)
        await rig.eventually("first") { rig.clock.waits == 1 }
        XCTAssertFalse(model.isChanged(ids[0]), "the first value is no change")
        rig.source.values = [0x10: [1], 0x20: [9]]
        rig.clock.tick()
        await rig.eventually("second") { rig.clock.waits == 2 }
        XCTAssertTrue(model.content(ids[0], .value).isChanged)
        XCTAssertFalse(model.content(ids[1], .value).isChanged)
        XCTAssertEqual(model.spoken(ids[0]), "b, 9, Whole number, 1 byte, never below zero, changed")
        rig.clock.tick()
        await rig.eventually("third") { rig.clock.waits == 3 }
        XCTAssertTrue(model.isChanged(ids[0]))
        rig.source.values = [0x10: [1]]
        rig.clock.tick()
        await rig.eventually("fourth") { rig.clock.waits == 4 }
        XCTAssertFalse(model.isChanged(ids[0]))
        XCTAssertEqual(model.content(ids[0], .value), KeptCellContent(text: "??", hint: "Cannot be read.", isDim: true))
    }

    /// Gone and back while an answer is owed: the same loop goes on, and no second question is asked meanwhile.
    func testOffAndOnWhileAnAnswerIsOwed() async {
        let (rig, ids, _) = rig(), model = rig.model
        rig.source.isHeld = true
        model.setTarget(rig.source)
        model.setOnScreen(true)
        await rig.eventually("asked") { rig.source.isWaitedFor }
        model.setOnScreen(false)
        model.setOnScreen(true)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(rig.source.asked.count, 1)
        rig.source.answer(.values([[5], [6]]))
        await rig.eventually("taken") { rig.clock.waits == 1 }
        XCTAssertEqual(model.content(ids[0], .value).text, "5")
        rig.clock.tick()
        await rig.eventually("asked again") { rig.source.isWaitedFor }
        model.setOnScreen(false)
        rig.source.answer(.values([[7], [8]]))
        await rig.eventually("over") { !model.isReading }
        XCTAssertEqual(model.content(ids[0], .value).text, "5", "too late")
    }

    func testAHungProgramHoldsUpNoOtherAndItsAnswerCountsNoMore() async {
        let (rig, ids, _) = rig(), model = rig.model, next = KeptTableFakeSource()
        rig.source.isHeld = true
        model.setTarget(rig.source)
        model.setOnScreen(true)
        await rig.eventually("asked") { rig.source.isWaitedFor }
        next.values = [0x10: [11], 0x20: [22]]
        model.setTarget(next)
        await rig.eventually("next") { rig.clock.waits == 1 }
        rig.source.answer(.gone)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(model.isGone)
        XCTAssertTrue(model.isReading)
        XCTAssertEqual(model.content(ids[0], .value).text, "22")
    }

    func testTheProgramEndsAndTheRowsStay() async {
        let (rig, ids, inner) = rig(), model = rig.model
        model.setColor([ids[0]], .red)
        rig.source.isHeld = true
        model.setTarget(rig.source)
        model.setOnScreen(true)
        await rig.eventually("asked") { rig.source.isWaitedFor }
        rig.source.answer(.gone)
        await rig.eventually("gone") { model.isGone }
        XCTAssertFalse(model.isReading)
        XCTAssertEqual(rig.names(), ["b", "a", "group"])
        for id in ids + [inner] {
            for column in KeptColumn.allCases where !model.content(id, column).text.isEmpty { XCTAssertTrue(model.content(id, column).isDim) }
            XCTAssertTrue(model.paint(id) == nil)
        }
        XCTAssertEqual(model.spoken(ids[1]), "a, Whole number, 1 byte, never below zero, the program has ended")
        rig.source.isHeld = false
        model.setTarget(rig.source)
        XCTAssertFalse(model.isGone)
        await rig.eventually("read again") { model.content(ids[0], .value).text == "2" }
    }

    func testAnUnownedTableEndsItsLoop() async {
        let source = KeptTableFakeSource()
        weak var gone: KeptTableModel?
        do {
            let model = KeptTableModel(locale: Locale(identifier: "en_US")) { try await Task.sleep(for: .milliseconds(1)) }
            let ids = model.add([Rig.row("a", 0x10)])
            model.onScreen = { ids }
            model.setTarget(source)
            model.setOnScreen(true)
            let end = ContinuousClock.now + .seconds(30)
            while source.asked.count < 2, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
            XCTAssertGreaterThan(source.asked.count, 1)
            gone = model
        }
        let end = ContinuousClock.now + .seconds(30)
        while gone != nil, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(gone == nil)
    }

    // MARK: order and filter

    func testSortLeavesTheOrderKeptAndTheThirdClickGivesItBack() {
        let (rig, ids, _) = rig(), model = rig.model
        model.click(.name)
        XCTAssertEqual(rig.names(), ["a", "b", "group"])
        model.click(.name)
        XCTAssertEqual(rig.names(), ["group", "b", "a"])
        XCTAssertEqual(model.list.children(of: nil), ids)
        XCTAssertNil(model.spot(for: [ids[0]], below: nil, at: 0), "no place between sorted rows")
        XCTAssertEqual(model.spot(for: [ids[0]], below: ids[2], at: nil), .into(ids[2]))
        model.click(.name)
        XCTAssertEqual(rig.names(), ["b", "a", "group"])
        XCTAssertNil(model.sort)
        XCTAssertEqual(model.spot(for: [ids[0]], below: nil, at: 3), .end)
        XCTAssertEqual(model.spot(for: [ids[2]], below: nil, at: 0), .before(ids[0]))
        XCTAssertNil(model.spot(for: [ids[2]], below: ids[2], at: 0), "into itself")
    }

    func testTheFilterShowsWhatFitsAndTheRowsAboveIt() {
        let (rig, ids, inner) = rig(), model = rig.model
        model.setFilter(" C ")
        XCTAssertEqual(rig.names(), ["group"])
        XCTAssertEqual(rig.names(ids[2]), ["c"])
        XCTAssertEqual(model.dimmed, [ids[2]])
        XCTAssertFalse(model.content(inner, .name).isDim)
        model.setFilter("20")
        XCTAssertEqual(rig.names(), ["b"], "by address")
        model.setFilter("")
        XCTAssertEqual(rig.names().count, 3)
    }

    // MARK: acts

    func testManyRowsAreOneStepOfTheWindowsUndo() {
        let (rig, ids, _) = rig(), model = rig.model, all = Set(ids)
        rig.event { model.rename(all, to: "same") }
        XCTAssertEqual(rig.undo.undoActionName, "Rename 3 Rows")
        rig.event { model.setColor(all, .green) }
        rig.event {
            model.rename(all, to: "same")
            model.delete([ids[2]])
        }
        XCTAssertEqual(model.list.count, 2)
        rig.undo.undo()
        XCTAssertEqual(model.list.count, 4)
        XCTAssertEqual(model.list[ids[0]]?.color, .green, "the same name again was no step")
        rig.undo.undo()
        XCTAssertNil(model.list[ids[0]]?.color)
        rig.undo.undo()
        XCTAssertEqual(rig.names(), ["b", "a", "group"])
        XCTAssertFalse(rig.undo.canUndo, "three acts, three steps")
        rig.undo.redo()
        rig.undo.redo()
        XCTAssertEqual(rig.names(), ["same", "same", "same"])
        XCTAssertEqual(model.list[ids[0]]?.color, .green)
        rig.undo.undo()
        XCTAssertNil(model.list[ids[0]]?.color)
    }

    func testTheWindowsUndoOutlivesTheTable() {
        let undo = UndoManager()
        undo.groupsByEvent = false
        do {
            let model = KeptTableModel()
            model.undoManager = { undo }
            undo.beginUndoGrouping()
            model.add([Rig.row("a", 0x10)])
            undo.endUndoGrouping()
        }
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertFalse(undo.canUndo)
    }

    func testARefusalIsSaidAndNoStepIsLeft() {
        let (rig, ids, _) = rig(), model = rig.model
        rig.event { model.move([ids[2]], to: .into(ids[2])) }
        XCTAssertEqual(model.problem, "A row cannot go inside itself.")
        rig.event { model.setKind([ids[2]], .float) }
        XCTAssertEqual(model.problem, "A group has no value of its own.")
        rig.event { model.rename([ids[0]], to: "x") }
        XCTAssertNil(model.problem)
    }

    func testNewGroups() {
        let (rig, ids, _) = rig(), model = rig.model
        let around = rig.event { model.newGroup([ids[0], ids[1]]) }
        XCTAssertEqual(rig.names(around), ["b", "a"])
        let empty = rig.event { model.newGroup([]) }
        XCTAssertEqual(model.children[nil]?.last, empty)
        XCTAssertEqual(model.list.count, 6)
    }

    // MARK: names of values

    func testChoicesAreOffUntilSomebodyTakesThem() async {
        let (rig, ids, _) = rig(), model = rig.model
        XCTAssertEqual(model.setChoices([ids[0]], "2 = Two\n999 = Much"), "Line 2: The number is outside what this kind can hold.")
        XCTAssertEqual(model.choices(of: [ids[0]]), [])
        XCTAssertNil(model.setChoices([ids[0]], "2 = Two\n3 = Three"))
        XCTAssertEqual(model.choices(of: [ids[0], ids[2]]).map(\.name), ["Two", "Three"], "a group does not count")
        XCTAssertEqual(model.choices(of: [ids[0], ids[1]]), [])
        model.setTarget(rig.source)
        model.setOnScreen(true)
        await rig.eventually("read") { rig.clock.waits == 1 }
        XCTAssertEqual(model.content(ids[0], .value), KeptCellContent(text: "Two", hint: "Two\n2", hasChoices: true))
        let three = KeptChoice(value: "3", name: "Three")
        var taken: [KeptChoice] = []
        model.choose(three, for: [ids[0]])
        XCTAssertNotNil(model.choiceObstacle)
        model.onChoose = { taken.append($1); XCTAssertEqual($0, [ids[0]]) }
        model.choose(three, for: [ids[0]])
        XCTAssertEqual(taken, [three])
        model.programEnded()
        model.choose(three, for: [ids[0]])
        XCTAssertEqual(taken.count, 1, "nobody is there to take it")
    }

    // MARK: copy and paste

    func testCopyAndPasteBelowTheChosenRow() {
        let (rig, ids, _) = rig(), model = rig.model
        model.copy([])
        XCTAssertNil(rig.clipboard)
        model.copy([ids[2]])
        XCTAssertEqual(rig.clipboard, "Process Lab rows, version 1\n\"group\"; group\n  \"c\"; 30; uint8\n")
        let new = rig.event { model.paste(after: [ids[0]]) }
        XCTAssertEqual(rig.names(), ["b", "group", "a", "group"])
        XCTAssertEqual(rig.names(new.first), ["c"])
        rig.undo.undo()
        XCTAssertEqual(model.list.count, 4)
        rig.clipboard = "Process Lab rows, version 1\n\"x\"; 1; int8\n\"y\"; 1; int7\n"
        XCTAssertEqual(rig.event { model.paste(after: []) }, [])
        XCTAssertEqual(model.problem, "Nothing was pasted. Line 3: There is no type with this name.")
        XCTAssertEqual(model.list.count, 4)
        rig.clipboard = nil
        model.paste(after: [])
        XCTAssertEqual(model.problem, "Nothing was pasted. The clipboard holds no rows of Process Lab.")
    }

    func testForeignNamesAreShownWithoutHiddenSigns() {
        let rig = Rig(), bad = "lib\u{202E}x\n.dylib"
        let id = rig.model.add([KeptContent(name: "a\u{202E}b\nc", data: KeptData(place: .library(.named(bad), .zero), kind: .int8))])[0]
        let texts = KeptColumn.allCases.flatMap { [rig.model.content(id, $0).text] } + [rig.model.spoken(id)]
        XCTAssertEqual(texts.first, "a b c")
        for text in texts { XCTAssertFalse(text.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\n" }, text) }
        let hint = rig.model.content(id, .address).hint
        XCTAssertFalse(hint.contains("\u{202E}"))
        XCTAssertTrue(hint.hasSuffix("The library is not loaded."), "why it says ??")
        XCTAssertEqual(rig.model.content(id, .value).text, "??")
    }

    /// Values of another program's memory: no clipboard history takes them.
    func testWhatIsCopiedHasTheMarkThatHistoriesPassOver() {
        KeptTableClipboard.general.write("5")
        XCTAssertEqual(KeptTableClipboard.general.read(), "5")
        XCTAssertEqual(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)), true)
    }
}
