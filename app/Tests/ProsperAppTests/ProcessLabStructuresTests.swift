import AppKit
import ProsperClipboard
import ProsperCore
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3453: what the window of structures reads, marks and changes.
@MainActor
final class ProcessLabStructuresTests: XCTestCase {
    private typealias Rig = LabStructuresRig
    private static let a = Rig.first, b = Rig.first + 0x1000, c = Rig.first + 0x2000, d = Rig.first + 0x3000
    private static func number(_ offset: Int64, _ name: String) -> StructureField { StructureField(offset: offset, name: name, type: .value(.int32)) }

    // MARK: reading

    func testItReadsWhatIsOnScreenWithOneQuestionABeat() async throws {
        let rig = Rig()
        for (at, address) in [Self.a, Self.b].enumerated() { for offset in 0..<40 { rig.put(Int32(offset + at), at: address + UInt64(offset * 4)) } }
        try await rig.start((0..<40).map { Self.number(Int64($0 * 4), "f\($0)") }, [Self.a, Self.b])
        XCTAssertEqual(try rig.cell(3).text, "3")
        XCTAssertEqual(try rig.cell(3, 1).text, "4")
        rig.model.show(10..<15)
        await rig.feed()
        rig.forgetQuestions()
        await rig.beat()
        XCTAssertEqual(rig.questions, [[MemorySpot(address: Self.a + 40, count: 20), MemorySpot(address: Self.b + 40, count: 20)]])
        XCTAssertEqual(rig.beats.map(\.seconds), [0.25])
        rig.model.isFront = false
        XCTAssertEqual(rig.beats.map(\.seconds), [1])
    }

    func testNothingIsReadWhileCovered() async throws {
        let rig = Rig()
        rig.put(Int32(5), at: Self.a)
        try await rig.start([Self.number(0, "n")], [Self.a])
        XCTAssertEqual(rig.beats.count, 1)
        rig.model.isVisible = false
        rig.forgetQuestions()
        XCTAssertEqual(rig.beats.count, 0, "no timer")
        rig.model.show(0..<1)
        await rig.feed()
        XCTAssertEqual(rig.questions.count, 0)
        rig.model.isVisible = true
        await rig.beat()
        XCTAssertGreaterThan(rig.questions.count, 0)
    }

    func testCoveredBetweenTwoQuestionsAsksNoMore() async throws {
        let rig = Rig()
        rig.put(Self.b, at: Self.a)
        rig.put(Int32(7), at: Self.b)
        try await rig.start([StructureField(offset: 0, name: "p", type: .pointer(nil))], [Self.a])
        rig.model.toggle(0)
        await rig.lab.settle()
        await rig.feed()
        rig.put(Self.c, at: Self.a)      // the pointer moves: a second question will be needed
        rig.beats.forEach { $0.body() }
        await rig.lab.settle()
        XCTAssertEqual(rig.lab.tool.open.count, 1)
        rig.model.isVisible = false
        rig.forgetQuestions()
        await rig.feed()
        XCTAssertEqual(rig.questions.count, 1, "only the one that was under way")
    }

    func testAChangedValueIsMarkedForAMomentAndWatchShowsOldAndNew() async throws {
        let rig = Rig()
        rig.put(Int32(5), at: Self.a)
        try await rig.start([Self.number(0, "n")], [Self.a])
        rig.put(Int32(6), at: Self.a)
        await rig.beat()
        XCTAssertEqual(try rig.cell(0), .init(text: "6", isChanged: true))
        await rig.beat()
        await rig.beat()
        XCTAssertFalse(try rig.cell(0).isChanged)
        rig.model.switchWatch()
        await rig.feed()
        XCTAssertFalse(try rig.cell(0).isChanged)
        rig.put(Int32(9), at: Self.a)
        for _ in 0..<4 { await rig.beat() }
        XCTAssertEqual(try rig.cell(0).text, "6 \u{21E2} 9", "it stays")
        XCTAssertTrue(try rig.cell(0).isChanged)
    }

    func testANewProgramKeepsNoAddressAndNoValueButTheStructures() async throws {
        let rig = Rig()
        rig.put(Int32(5), at: Self.a)
        try await rig.start([Self.number(0, "n")], [Self.a])
        await rig.lab.say(.over(MemoryOver(.ended, "It has ended.")))
        XCTAssertEqual(rig.model.stand, .ended)
        XCTAssertEqual(try rig.cell(0).text, "5", "what was read last stays")
        XCTAssertTrue(try rig.cell(0).isDim)
        XCTAssertEqual(rig.beats.count, 0)
        await rig.lab.open(LabSessionRig.program(8))
        XCTAssertTrue(rig.model.cells.isEmpty)
        XCTAssertTrue(rig.model.objects.isEmpty)
        XCTAssertEqual(rig.model.list.shared.count, 1)
        rig.model.close()
        XCTAssertEqual(rig.model.list.shared.count, 0, "nothing is left with the window of the lab")
    }

    func testALateAnswerOfTheProgramBeforeDoesNotCount() async throws {
        let rig = Rig()
        rig.put(Int32(5), at: Self.a)
        try await rig.start([Self.number(0, "n")], [Self.a])
        rig.beats.forEach { $0.body() }
        await rig.lab.settle()
        let old = rig.lab.tool
        XCTAssertEqual(old.open.count, 1)
        await rig.lab.open(LabSessionRig.program(8, "/opt/example/other"))
        old.answer(.success(.values([[9, 0, 0, 0]])))
        await rig.lab.settle()
        XCTAssertTrue(rig.model.cells.isEmpty)
    }

    func testAPieceOverTheEndOfTheMemoryIsReadUpToThere() async throws {
        let rig = Rig(), at = Rig.first + 0xFF8
        for offset in 0..<2 { rig.put(Int32(offset + 1), at: at + UInt64(offset * 4)) }
        try await rig.start((0..<4).map { Self.number(Int64($0 * 4), "f") }, [at])
        XCTAssertEqual(try (0..<4).map { try rig.cell($0).text }, ["1", "2", "??", "??"])
    }

    // MARK: differences

    func testTheMarksOfTwoGroups() async throws {
        let rig = Rig()
        // same everywhere; differs inside group 1; each group alike and the groups differ; one cannot be read.
        for (address, values) in [(Self.a, [1, 1, 7]), (Self.b, [1, 2, 7]), (Self.c, [1, 3, 8]), (Self.d, [1, 3, 8])] as [(UInt64, [Int32])] {
            for (at, value) in values.enumerated() { rig.put(value, at: address + UInt64(at * 4)) }
        }
        for address in [Self.a, Self.b, Self.c] { rig.put(Int32(4), at: address + 0x20) }
        try await rig.start([Self.number(0, "same"), Self.number(4, "inside"), Self.number(8, "between"), Self.number(0x20, "hole")], [Self.a, Self.b, Self.c, Self.d], groups: [0, 0, 1, 1])
        XCTAssertEqual(try (0..<4).map { try rig.cell(0, $0).mark }, [.none, .none, .none, .none])
        XCTAssertEqual(try (0..<4).map { try rig.cell(1, $0).mark }, [.within, .within, .none, .none])
        XCTAssertEqual(try (0..<4).map { try rig.cell(2, $0).mark }, [.between, .between, .between, .between])
        XCTAssertEqual(try rig.cell(3, 3), .init(text: "??", isDim: true, hint: "Cannot be read"))
        XCTAssertTrue(rig.model.spoken(3).hasSuffix("cannot be read"))
        XCTAssertTrue(rig.model.spoken(2).contains("the groups differ"))

        rig.model.switchDifferences()
        await rig.feed()
        XCTAssertEqual(rig.names, ["inside", "between", "hole"], "nobody knows whether the last one is equal")
        rig.model.switchDifferences()
        XCTAssertEqual(rig.names.count, 4)
    }

    func testOnlyDifferencesLooksAgainWhenNothingDiffered() async throws {
        let rig = Rig()
        for address in [Self.a, Self.b] { rig.put(Int32(1), at: address) }
        try await rig.start([Self.number(0, "n")], [Self.a, Self.b])
        rig.model.switchDifferences()
        await rig.feed()
        XCTAssertEqual(rig.model.fieldRows, 0)
        rig.put(Int32(2), at: Self.b)
        for _ in 0..<4 { await rig.beat() }
        XCTAssertEqual(rig.names, ["n"])
        rig.model.remove(try XCTUnwrap(rig.model.objects.last).id)
        XCTAssertFalse(rig.model.onlyDifferences, "one address differs from nothing")
        rig.model.remove(try XCTUnwrap(rig.model.objects.first).id)
        XCTAssertEqual(rig.model.objects.count, 1, "the last one stays")
    }

    // MARK: pointers

    func testAnOpenPointerIsFollowedInEachObjectByItself() async throws {
        let rig = Rig()
        rig.put(Self.c | 0x1234_0000_0000_0000, at: Self.a)     // the upper bits are a signature
        rig.put(Self.d, at: Self.b)
        rig.put([UInt8](repeating: 0, count: 256), at: Self.c)
        rig.put([UInt8](repeating: 0, count: 256), at: Self.d)
        rig.put(Int32(70), at: Self.c)
        rig.put(Int32(80), at: Self.d)
        for address in [Self.a, Self.b] { rig.put(Int32(1), at: address + 8) }
        try await rig.start([StructureField(offset: 0, name: "p", type: .pointer(nil)), Self.number(8, "n")], [Self.a, Self.b])
        XCTAssertEqual(try rig.cell(0).text, "\u{2192} 100003000")
        rig.model.toggle(0)
        await rig.feed()
        XCTAssertEqual(rig.model.row(1)?.depth, 2)
        XCTAssertTrue(try rig.cell(1, 0).text.contains("70"))
        XCTAssertTrue(try rig.cell(1, 1).text.contains("80"))
        rig.forgetQuestions()
        await rig.beat()
        XCTAssertEqual(rig.questions.count, 1, "where it led is known")
        rig.put(Self.c, at: Self.b)
        await rig.beat()
        XCTAssertTrue(try rig.cell(1, 1).text.contains("70"), "read again behind the new place, never the old one")
        rig.model.toggle(0)
        XCTAssertEqual(rig.names, ["p", "n"])
    }

    func testAPointerThatLeadsNowhereSaysSo() async throws {
        let rig = Rig()
        rig.put(UInt64(0), at: Self.a)
        rig.put(UInt64(0x5_0000_0000), at: Self.a + 8)
        try await rig.start([StructureField(offset: 0, name: "zero", type: .pointer(nil)), StructureField(offset: 8, name: "wild", type: .pointer(nil))], [Self.a])
        XCTAssertEqual(try rig.cell(0).text, "0, leads nowhere")
        for row in 0..<2 {
            rig.model.note = nil
            rig.model.toggle(row)
            await rig.feed()
            XCTAssertEqual(rig.model.note, "This pointer leads nowhere.")
            XCTAssertEqual(rig.names, ["zero", "wild"])
        }
        XCTAssertFalse(rig.model.isGuessing)
    }

    func testOpenInThisWindowAndBack() async throws {
        let rig = Rig()
        rig.put(Self.c, at: Self.a)
        rig.put(UInt64(0), at: Self.b)
        rig.put([UInt8](repeating: 1, count: 256), at: Self.c)
        try await rig.start([StructureField(offset: 0, name: "p", type: .pointer(nil))], [Self.a, Self.b])
        rig.model.openHere(0)
        await rig.feed()
        XCTAssertEqual(rig.model.objects.map(\.address), [Self.c])
        XCTAssertEqual(rig.model.note, "1 address is left out: its pointer leads nowhere.")
        rig.model.back()
        await rig.feed()
        XCTAssertEqual(rig.model.objects.map(\.address), [Self.a, Self.b])
        XCTAssertEqual(rig.names, ["p"])
        XCTAssertTrue(rig.model.past.isEmpty)
    }

    func testMoreRowsThanTheLimitAreTold() async throws {
        let rig = Rig()
        try await rig.start((0..<5_001).map { Self.number(Int64($0 * 4), "") }, [Self.a])
        XCTAssertEqual(rig.model.rowCount, 5_001)
        XCTAssertEqual(rig.model.tailText, "Only the first 5,000 of 5,001 rows are here. Close a pointer to see others.")
        XCTAssertTrue(rig.model.row(5_000) == nil)
    }

    // MARK: fields

    func testItOpensAtAnAddressWithAGuessAndMore() async throws {
        let rig = Rig()
        rig.put([UInt8](repeating: 0, count: 600), at: Self.a)
        rig.put(Self.b, at: Self.a)
        rig.put(Int32(100), at: Self.a + 8)
        rig.put([1], at: Self.b)
        await rig.lab.open()
        (rig.model.isFront, rig.model.isVisible) = (true, true)
        rig.model.open([Self.a, Self.a])
        rig.model.show(0..<20)
        await rig.feed()
        let root = try XCTUnwrap(rig.model.root)
        XCTAssertEqual(rig.model.objects.count, 1, "the same address once")
        XCTAssertEqual(rig.model.row(0)?.field.type, .pointer(nil), "it leads to memory that can be read")
        XCTAssertEqual(rig.model.end(of: root), 256)
        XCTAssertEqual(rig.model.tail, .more)
        rig.model.more()
        await rig.feed()
        XCTAssertEqual(rig.model.end(of: root), 512)
        rig.model.undo()
        XCTAssertEqual(rig.model.end(of: root), 256)
    }

    func testAnAddressThatComesWhileItGuessesIsGuessedToo() async throws {
        let rig = Rig()
        rig.put([UInt8](repeating: 0, count: 256), at: Self.a)
        rig.put([UInt8](repeating: 0, count: 256), at: Self.b)
        await rig.lab.open()
        (rig.model.isFront, rig.model.isVisible) = (true, true)
        rig.model.open([Self.a])
        await rig.lab.settle()
        XCTAssertTrue(rig.model.isGuessing)
        rig.model.add([Self.b])
        await rig.feed()
        XCTAssertEqual(rig.model.list.shared.count, 1)
        XCTAssertEqual(rig.model.root, rig.model.list.shared.first)
        XCTAssertGreaterThan(rig.model.fieldRows, 0)
        XCTAssertFalse(rig.model.isGuessing)
    }

    func testEveryActOfTheFieldsIsOneUndo() async throws {
        let rig = Rig()
        rig.put([UInt8](repeating: 0, count: 64), at: Self.a)
        let root = try await rig.start([Self.number(0, "one"), Self.number(16, "two")], [Self.a])
        let model = rig.model, first = try XCTUnwrap(model.list.fields(of: root).first), before = model.list.saved
        func check(_ what: String, _ run: () -> Void) async {
            run()
            await rig.feed()
            let after = model.list.saved
            XCTAssertNotEqual(after, before, what)
            model.undo()
            XCTAssertEqual(model.list.saved, before, what)
            model.redo()
            XCTAssertEqual(model.list.saved, after, what)
            model.undo()
            XCTAssertEqual(model.list.saved, before, what)
        }
        await check("type") { model.change([first], StructureEdit(type: .value(.double))) }
        await check("shown") { model.change([first], StructureEdit(show: .hex)) }
        await check("delete") { model.delete([first]) }
        await check("behind") { model.addBehind(first) }
        await check("gaps") { model.fillGaps() }
        await check("guess") { model.guessAgain([first]) }
        await check("name and offset") {
            model.ask(.fields([first]))
            XCTAssertEqual(model.form?.offset, "+0")
            model.form?.text = "other"; model.form?.offset = "+4"
            model.enterForm()
            XCTAssertTrue(model.form == nil)
        }
        await check("move") {
            model.ask(.move(first))
            model.enterForm()
        }
        await check("new") {
            model.ask(.newField)
            XCTAssertEqual(model.form?.offset, "+14")
            model.enterForm()
        }
        model.ask(.fields([first]))
        model.form?.offset = "x"
        model.enterForm()
        XCTAssertNotNil(model.form?.fault)
        XCTAssertEqual(model.list.saved, before)
    }

    func testStructuresAreChosenRenamedAndDeleted() async throws {
        let rig = Rig()
        rig.put([UInt8](repeating: 0, count: 256), at: Self.a)
        let first = try await rig.start([Self.number(0, "one")], [Self.a]), model = rig.model
        model.ask(.newStructure)
        model.form?.text = "Second"
        model.enterForm()
        await rig.feed()
        let second = try XCTUnwrap(model.root)
        XCTAssertEqual(model.structureName(second), "Second")
        model.ask(.rename(second))
        model.form?.text = ""
        model.enterForm()
        XCTAssertNotNil(model.form?.fault)
        model.leaveForm()
        model.delete(second)
        XCTAssertEqual(model.root, first)
        model.undo()
        model.choose(second)
        XCTAssertEqual(model.root, second)
        XCTAssertTrue(model.structuresMenu().items.map(\.title).starts(with: ["Player", "Second", "", "New Structure\u{2026}", "Rename\u{2026}", "Delete"]))
    }

    func testAddressesAreTypedNamedAndGrouped() async throws {
        let rig = Rig()
        try await rig.start([Self.number(0, "n")], [Self.a])
        let model = rig.model
        model.ask(.address)
        model.form?.text = "nothing like it"
        model.enterForm()
        XCTAssertNotNil(model.form?.fault)
        model.form?.text = "0x" + String(Self.b, radix: 16)
        model.enterForm()
        XCTAssertTrue(model.form == nil)
        XCTAssertEqual(model.objects.map(\.address), [Self.a, Self.b])
        let new = try XCTUnwrap(model.objects.last).id
        model.ask(.object(new))
        model.form?.text = "Enemy"
        model.enterForm()
        model.ask(.newGroup(new))
        model.form?.text = "Bad"
        model.enterForm()
        XCTAssertEqual(model.groups.map(\.name), ["Group 1", "Bad"])
        XCTAssertEqual(model.ordered.map { model.title($0) }, ["100001000", "Enemy (100002000)"])
        model.add([Self.b])
        XCTAssertEqual(model.objects.count, 2)
        XCTAssertNotNil(model.note)
        model.remove(new)
        XCTAssertEqual(model.groups.map(\.name), ["Group 1"], "an empty group goes, the last one stays")
    }

    func testKeepItTakesThePlaceBehindAPointer() async throws {
        let rig = Rig()
        rig.put(Self.c, at: Self.a)
        rig.put([UInt8](repeating: 0, count: 256), at: Self.c)
        rig.put(Int32(5), at: Self.c)
        rig.put(Int32(3), at: Self.a + 8)
        try await rig.start([StructureField(offset: 0, name: "p", type: .pointer(nil)), Self.number(8, "n"), StructureField(offset: 16, name: "t", type: .text(4))], [Self.a])
        rig.model.toggle(0)
        await rig.feed()
        let id = try XCTUnwrap(rig.model.objects.first).id, last = rig.model.fieldRows - 2
        rig.model.keepIt(last, id)
        rig.model.keepIt(1, id)
        await rig.feed()
        XCTAssertEqual(rig.kept.map { $0.data?.place.workedOut(in: nil, parent: nil) }, [.at(Self.a + 8), .at(Self.c)])
        XCTAssertEqual(rig.kept.first?.name, "n")
        XCTAssertNotNil(rig.model.whyNotKeep(try XCTUnwrap(rig.model.row(last + 1))))
    }

    // MARK: texts

    func testTextsOfTheProgramAreCleaned() async throws {
        let evil = Array("a\u{202E}b\nc".utf8) + [0, 65]
        XCTAssertEqual(ProcessLabStructureText.value(evil, .text(evil.count), .usual, Locale(identifier: "en_US")), "\u{201C}a b c\u{201D}")
        let wide = Array("x\u{2029}y".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        XCTAssertEqual(ProcessLabStructureText.value(wide, .wideText(wide.count), .usual, Locale(identifier: "en_US")), "\u{201C}x y\u{201D}")
        XCTAssertEqual(["+18", "-8", "0x10", "ff", "", "+", "+-3", "z"].map(ProcessLabStructureText.offset), [24, -8, 16, 255, nil, nil, nil, nil])
        let rig = Rig()
        rig.put(Int32(3), at: Self.a)
        try await rig.start([Self.number(0, "one\ttwo\u{202E}")], [Self.a])
        XCTAssertFalse(rig.model.spoken(0).contains("\u{202E}"))
        let copy = rig.model.copy([0, 1])
        await rig.feed()
        await copy?.value
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "+0\tone two\t4 bytes, with sign\t3".replacingOccurrences(of: "4 bytes, with sign", with: StructureWords.type(.value(.int32), locale: rig.model.locale)))
        XCTAssertNotNil(Pasteboard.general.data(forType: NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)))
    }

    func testWrittenOutItSaysSizesOnly() {
        let secret = ProcessLabObject(id: 1, address: 0xDEAD_BEEF, name: "otter")
        let form = ProcessLabStructureForm(kind: .address, text: "otter")
        let reads = ProcessLabStructureReads(pages: [], objects: [secret]), way = ProcessLabStructureReads.Way(object: 1, pointers: [0xDEAD_BEEF])
        for value in [secret, form, reads, way, ProcessLabStructureCells(bytes: [1: Array("otter".utf8)])] as [Any] {
            var text = "\(value) \(String(reflecting: value))"
            dump(value, to: &text)
            for word in ["otter", "3735928559", "111"] { XCTAssertFalse(text.contains(word), text) }
        }
    }

    // MARK: the menus

    func testTheTypeMenuShowsHowTheBytesWouldRead() async throws {
        let rig = Rig()
        rig.put([UInt8](repeating: 0, count: 64), at: Self.a)
        rig.put(Int32(77), at: Self.a)
        try await rig.start([Self.number(0, "n")], [Self.a])
        let menu = rig.model.rowMenu([0], nil)
        await rig.feed()
        let types = try XCTUnwrap(menu.items.first { $0.title == "Type" }?.submenu).items
        XCTAssertTrue(types.contains { $0.title.hasSuffix(":  77") && $0.state == .on })
        XCTAssertTrue(types.contains { $0.title.contains("Pointer:  \u{2192} 4D") })
        XCTAssertEqual(types.count, ProcessLabStructures.types.count)
        XCTAssertTrue(menu.items.contains { $0.title == "Keep It" && $0.isEnabled })
    }
}
