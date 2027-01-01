import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3503: the list of the own changes, and the way back.
@MainActor
final class ProcessLabChangesTests: XCTestCase {
    private typealias Item = ProcessLabChanges.Item
    private typealias Column = ProcessLabChangesColumn
    private final class Beats { var all: [() -> LabSessionRig.Beat?] = []; var ticks: [LabSessionRig.Beat] { all.compactMap { $0() } } }
    private final class Names { var all: [UInt64: String] = [:] }
    private struct Stage {
        let rig: LabHandRig, list: ProcessLabChangesList, beats: Beats, names: Names
        @MainActor var changes: ProcessLabChanges { rig.session.changes }
        @MainActor var items: [[String]] { changes.acts.map { $0.items.map { "\(Stage.number($0.before)) \(Stage.number($0.written))" } } }
        @MainActor var from: [ProcessLabChangeFrom] { changes.acts.map(\.from) }
        static func number(_ bytes: [UInt8]) -> Int32 { bytes.count == 4 ? bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) } : -1 }
        @MainActor func text(_ row: Int, _ column: Column) -> String { list.text(row, column).text }
        @MainActor func choose(_ rows: Int...) { list.chosen = Set(rows.compactMap { list.rows.indices.contains($0) ? list.rows[$0].id : nil }) }
        @MainActor func back(_ rows: Int...) async {
            list.chosen = Set(rows.compactMap { list.rows.indices.contains($0) ? list.rows[$0].id : nil })
            list.putBack()
            await rig.serve()
        }
    }

    private func stage(isVisible: Bool = true) async -> Stage {
        let rig = LabHandRig(), beats = Beats(), names = Names()
        await rig.open()
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            beats.all.append { [weak beat] in beat }
            return beat
        }, once: { seconds, body in LabSessionRig.Beat(seconds, false, body) })
        let list = ProcessLabChangesList(rig.session, rig.hand, clock: clock, place: { "0x" + PlaceText.hex($0) }, name: { names.all[$0] })
        list.isVisible = isVisible
        addTeardownBlock { @MainActor in list.close() }
        return Stage(rig: rig, list: list, beats: beats, names: names)
    }
    private func change(_ s: Stage, _ id: KeptID?, _ text: String) async {
        guard let id else { return XCTFail("no row") }
        s.rig.kept.change([id], to: text)
        await s.rig.serve()
    }
    private func ended(_ s: Stage) async {
        await s.rig.lab.say(.over(MemoryOver(.ended, "It ended.")))
        s.rig.gone()
        await s.rig.lab.settle()
    }
    private static func write(_ address: UInt64, _ new: [UInt8], _ old: [UInt8]) -> ProcessLabWrite {
        ProcessLabWrite(change: MemoryChange(address: address, new: new, expected: old), kind: KeptLength(new.count).map { .bytes($0) } ?? .number(.uint8), show: .usual)
    }

    // MARK: what is recorded

    func testEachWayOfWritingIsOneLineThatSaysWhereItCameFrom() async throws {
        let s = await stage(), ids = s.rig.rows([5, 6, 7]), id = try XCTUnwrap(ids.first)
        await change(s, id, "10")
        XCTAssertEqual(s.from, [.list])
        s.rig.undo.undo()
        await s.rig.serve()
        s.rig.undo.redo()
        await s.rig.serve()
        XCTAssertEqual(s.from, [.list, .undo, .redo])
        XCTAssertEqual(s.items, [["5 10"], ["10 5"], ["5 10"]])

        s.rig.memory[0x9000] = LabSessionRig.bytes(1)
        s.rig.hand.change(results: [0x9000], .int32, isHex: false, to: "2")
        await s.rig.serve()
        XCTAssertEqual(s.from.last, .results)

        var written = 0
        let typed = ByteTyped(start: 0x9000, bytes: LabSessionRig.bytes(3), seen: LabSessionRig.bytes(2))
        let bytes = try XCTUnwrap(ProcessLabBytesWrite(typed, s.rig.hand, locale: s.list.locale, manager: { nil }, isWritten: { _, _ in written += 1 }, tell: { _ in }))
        bytes.start { _ in }
        await s.rig.serve()
        XCTAssertEqual(written, 1)
        XCTAssertEqual(s.from.last, .bytes)

        // The value is put back when the keys are let go: a write of its own.
        let press = ProcessLabPress(id, isHold: true) { _ in }
        s.rig.hand.press(press, "77")
        await s.rig.serve()
        s.rig.hand.release(press)
        await s.rig.serve()
        XCTAssertEqual(s.from.suffix(2), [.hotkey, .hotkey])
        XCTAssertEqual(s.items.suffix(2), [["10 77"], ["77 10"]])

        let hotkeys = ProcessLabHotkeys(s.rig.session, s.rig.kept, s.rig.hand, .none), panel = ProcessLabSmallPanelModel(s.rig.session, s.rig.kept, hotkeys)
        panel.isVisible = true
        panel.show(0..<1_000)
        s.rig.kept.setInPanel([id], true)
        s.rig.end()
        await s.rig.lab.settle()
        panel.type(id, "20")
        XCTAssertTrue(panel.set(id), panel.fault ?? "the small panel took no value")
        await s.rig.serve()
        panel.stop()
        XCTAssertEqual(s.from.last, .smallPanel)
        XCTAssertEqual(s.items.last, ["10 20"])
        XCTAssertEqual(s.changes.acts.count, 8)
        XCTAssertEqual(s.changes.acts.flatMap(\.items).count, s.rig.changes.count, "as many as the tool was asked for")
    }

    /// The compiler holds the rest: whoever asks the session to write has to say what act it is.
    func testOnlyTheSessionHasTheToolWrite() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp")
        var asking: [String] = [], files = 0
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            files += 1
            let text = try String(contentsOf: file, encoding: .utf8)
            for what in ["reply(.change(", "reply(.hold(", "ask(.change(", "ask(.hold(", "MemoryAsk.change", "MemoryAsk.hold"] where text.contains(what) {
                asking.append("\(file.lastPathComponent) \(what) \(text.components(separatedBy: what).count - 1)")
            }
        }
        XCTAssertGreaterThan(files, 100)
        XCTAssertEqual(asking, ["ProcessLabSession.swift reply(.change( 1", "ProcessLabSession.swift reply(.hold( 1"])
    }

    func testOnlyWhatWasReallyWrittenIsListed() async {
        let s = await stage(), ids = s.rig.rows([5, 6])
        s.rig.obstacles[0x1004] = .protected
        s.rig.kept.change(Set(ids), to: "9")
        await s.rig.serve()
        XCTAssertEqual(s.items, [["5 9"]], "the other one was not writable")
        s.rig.refusal = .onlyReading
        await change(s, ids.first, "11")
        XCTAssertEqual(s.items.count, 1)
        let all = ProcessLabChanges(), old = LabSessionRig.bytes(1), new = LabSessionRig.bytes(2)
        all.wrote((0..<3).map { Self.write(UInt64($0) * 4, new, old) }, [.otherBytes(new), .notWritable(.nothingThere), .notConfirmed(now: new)], ProcessLabAct(.list), at: Date())
        XCTAssertTrue(all.acts.isEmpty)
    }

    func testManyPlacesOfOneActAreOneLineThatOpens() async {
        let s = await stage(), places = (0..<300).map { UInt64(0x9000 + $0 * 4) }
        for place in places { s.rig.memory[place] = LabSessionRig.bytes(1) }
        s.rig.hand.change(results: places, .int32, isHex: false, to: "2")
        await s.rig.serve()
        XCTAssertEqual(s.rig.changes.count, 2, "two questions")
        XCTAssertEqual(s.list.rows.count, 1)
        XCTAssertEqual(s.text(0, .address), "\u{25B8} 300 places")
        XCTAssertTrue(s.list.open(0))
        XCTAssertEqual(s.list.rows.count, 301)
        XCTAssertEqual([s.text(1, .before), s.text(1, .written), s.text(1, .from), s.text(1, .time)], ["1", "2", "", ""])
        XCTAssertFalse(s.list.open(1), "one place does not open")
        XCTAssertTrue(s.list.open(0, false))
        XCTAssertEqual(s.list.rows.count, 1)
    }

    // MARK: held values

    func testAHeldValueIsOneLineUntilItIsLetGo() async throws {
        let s = await stage(), ids = s.rig.rows([250]), id = try XCTUnwrap(ids.first)
        s.rig.kept.hold([id], .still)
        await s.rig.serve()
        s.list.show(0..<1)
        for _ in 0..<5 {
            s.beats.ticks.forEach { $0.body() }
            await s.rig.lab.beat()
            await s.rig.serve()
        }
        XCTAssertEqual(s.changes.acts.count, 1)
        XCTAssertTrue(s.text(0, .written).hasPrefix("Held since ") && s.text(0, .written).hasSuffix(" at 250"), s.text(0, .written))
        XCTAssertEqual(s.text(0, .before), "")

        // It was let go for the write, which came to nothing: the same line goes on.
        s.rig.obstacles[0x1000] = .refused
        await change(s, id, "300")
        XCTAssertEqual(s.changes.acts.count, 1)
        XCTAssertNil(s.changes.acts.last?.items.last?.hold?.until)
        s.rig.obstacles = [:]

        await change(s, id, "300")
        XCTAssertEqual(s.changes.acts.count, 3, "the old one, the change, and the new one")
        XCTAssertNotNil(s.changes.acts.first?.items.first?.hold?.until)
        XCTAssertTrue(s.text(2, .written).hasPrefix("Held ") && s.text(2, .written).contains(" to "), s.text(2, .written))
        XCTAssertTrue(s.text(0, .written).hasSuffix(" at 300"), s.text(0, .written))

        s.rig.kept.hold([id], nil)
        await s.rig.serve()
        XCTAssertNotNil(s.changes.acts.last?.items.last?.hold?.until)
        XCTAssertEqual(s.changes.acts.count, 3)
    }

    func testTheToolAndStopEndTheLineOfAHeldValue() async throws {
        let s = await stage(), ids = s.rig.rows([1, 2])
        for id in ids {
            s.rig.kept.hold([id], .up)
            await s.rig.serve()
        }
        func untils() -> [Bool] { s.changes.acts.flatMap(\.items).map { $0.hold?.until != nil } }
        XCTAssertEqual(untils(), [false, false])
        XCTAssertTrue(s.text(0, .written).hasSuffix(", may go up"))
        let number = try XCTUnwrap(ids.first.flatMap { s.rig.hand.holds[$0]?.number })
        await s.rig.lab.say(.letGo(id: number, .protected))
        XCTAssertEqual(untils(), [true, false])
        s.rig.session.pressChanging()
        await s.rig.serve()
        await s.rig.lab.say(.mayChange(.takenBack))
        XCTAssertEqual(untils(), [true, true])
        XCTAssertEqual(s.list.rows.count, 2, "the list stays to be read")
    }

    func testAHoldThatWasLetGoBeforeItsAnswerCameIsOver() {
        let all = ProcessLabChanges(), hold = MemoryHold(id: 4, address: 8, bytes: [1], way: .exactly)
        all.letGo([4], at: Date())
        all.holds([ProcessLabHeld(hold: hold, kind: .number(.uint8), show: .usual, way: .still)], ProcessLabAct(.list), at: Date())
        XCTAssertNotNil(all.acts.first?.items.first?.hold?.until)
    }

    /// Its pointers lead elsewhere (#3488), as often as they like: one line, and it says where the value is held now.
    func testAHeldValueThatMovesStaysOneLine() {
        let all = ProcessLabChanges()
        func hold(_ number: UInt32, at address: UInt64, was: UInt32?) {
            if let was { all.letGo([was], at: Date()) }
            all.holds([ProcessLabHeld(hold: MemoryHold(id: number, address: address, bytes: [1], way: .exactly), kind: .number(.uint8), show: .usual, way: .still, was: was)], ProcessLabAct(.list), at: Date())
        }
        hold(1, at: 8, was: nil)
        for number in 2...5 as ClosedRange<UInt32> { hold(number, at: UInt64(number) * 16, was: number - 1) }
        XCTAssertEqual(all.acts.flatMap(\.items).map(\.address), [80])
        XCTAssertNil(all.acts.first?.items.first?.hold?.until)
        all.letGo([5], at: Date())
        XCTAssertNotNil(all.acts.first?.items.first?.hold?.until)
    }

    // MARK: how much is held

    func testTheOldestGoFirst() {
        let all = ProcessLabChanges()
        for n in 0..<1_001 { all.wrote([Self.write(UInt64(n), [2], [1])], [.written(old: [1])], ProcessLabAct(.list), at: Date()) }
        XCTAssertEqual(all.acts.count, 1_000)
        XCTAssertEqual(all.acts.first?.items.first?.address, 1)
        XCTAssertTrue(all.hasDropped)

        let wide = ProcessLabChanges(), old = [UInt8](repeating: 1, count: 65_536), new = [UInt8](repeating: 2, count: 65_536)
        func add(_ n: Int, _ act: ProcessLabAct) { wide.wrote([Self.write(UInt64(n) << 16, new, old)], [.written(old: old)], act, at: Date()) }
        for n in 0..<256 { add(n, ProcessLabAct(.list)) }
        XCTAssertEqual(wide.acts.count, 256, "16 MB fit")
        XCTAssertFalse(wide.hasDropped)
        add(256, ProcessLabAct(.list))
        XCTAssertEqual(wide.acts.count, 256)
        XCTAssertEqual(wide.acts.first?.items.first?.address, 1 << 16)

        // One act that is too large alone loses its oldest places.
        wide.forget()
        XCTAssertFalse(wide.hasDropped)
        let one = ProcessLabAct(.results)
        for n in 0..<258 { add(n, one) }
        XCTAssertEqual(wide.acts.count, 1)
        XCTAssertEqual(wide.acts.first?.items.count, 256)
        XCTAssertEqual(wide.acts.first?.items.first?.address, 2 << 16)
    }

    func testTheWindowSaysThatOlderOnesAreGone() async {
        let s = await stage()
        for n in 0..<1_001 { s.changes.wrote([Self.write(UInt64(n), [2], [1])], [.written(old: [1])], ProcessLabAct(.list), at: Date()) }
        XCTAssertEqual(s.list.sum, "1,000 changes. Older changes are no longer listed.")
    }

    // MARK: the way back

    func testPutBackWritesOnlyOverWhatWasWritten() async {
        let s = await stage(), ids = s.rig.rows([5])
        await change(s, ids.first, "10")
        await s.back(0)
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(5))
        XCTAssertEqual(s.items.last, ["10 5"])
        XCTAssertEqual(s.from.last, .undo)
        XCTAssertEqual(s.list.note, "1 value put back.")

        // The way back of the way back.
        await s.back(0)
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(10))
        XCTAssertEqual(s.items.last, ["5 10"])

        s.rig.memory[0x1000] = LabSessionRig.bytes(99)
        let asked = s.rig.changes.count
        await s.back(0)
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(99))
        XCTAssertEqual(s.rig.changes.count, asked, "nothing was even tried")
        XCTAssertEqual(s.list.note, "1 was changed since by the program and left alone.")
        XCTAssertEqual(s.list.left.count, 1)
        s.list.putBackAnyway()
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(5))
        XCTAssertEqual(s.items.last, ["99 5"])
        XCTAssertTrue(s.list.left.isEmpty)
    }

    func testPutBackOfAPlaceThatIsGone() async {
        let s = await stage(), ids = s.rig.rows([5])
        await change(s, ids.first, "10")
        s.rig.memory[0x1000] = nil
        await s.back(0)
        XCTAssertEqual(s.list.note, "1 was not put back. " + KeptWords.miss(.cannotBeRead))
        XCTAssertEqual(s.changes.acts.count, 1)
        XCTAssertFalse(s.list.isBusy)
    }

    func testSeveralAtOnePlaceGiveTheOldestValueOnce() async {
        let s = await stage(), ids = s.rig.rows([5])
        for text in ["10", "20", "30"] { await change(s, ids.first, text) }
        let asked = s.rig.changes.count
        await s.back(0, 1, 2)
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(5))
        XCTAssertEqual(s.rig.changes.count, asked + 1)
        XCTAssertEqual(s.items.last, ["30 5"])
    }

    func testPlacesThatLieOverOneAnotherAndBitsGoBackAsOne() throws {
        let all = ProcessLabChanges()
        // Four bytes, then the second of them alone; and the lowest bit of a byte whose others the program goes on with.
        all.wrote([Self.write(0x10, [9, 9, 9, 9], [1, 2, 3, 4])], [.written(old: [1, 2, 3, 4])], ProcessLabAct(.list), at: Date())
        all.wrote([Self.write(0x11, [7], [9])], [.written(old: [9])], ProcessLabAct(.list), at: Date())
        let bit = try XCTUnwrap(KeptBits(first: 0, count: 1))
        all.wrote([ProcessLabWrite(change: MemoryChange(address: 0x20, new: [0b101], expected: [0b100]), kind: .bits(bit), show: .usual)], [.written(old: [0b100])], ProcessLabAct(.list), at: Date())
        let places = ProcessLabBack.places(all.acts.flatMap(\.items))
        XCTAssertEqual(places.map(\.address), [0x10, 0x20])
        XCTAssertEqual(places.first?.before, [1, 2, 3, 4])
        XCTAssertEqual(places.first?.written, [9, 7, 9, 9])
        let last = try XCTUnwrap(places.last)
        XCTAssertTrue(last.isThere([0b11_0001]), "the other bits are not ours")
        XCTAssertFalse(last.isThere([0b11_0000]))
        XCTAssertEqual(last.write(over: [0b11_0001]).change.new, [0b11_0000])
    }

    func testAHeldValueIsLetGoFirst() async throws {
        let s = await stage(), ids = s.rig.rows([5]), id = try XCTUnwrap(ids.first)
        await change(s, id, "10")
        s.rig.kept.hold([id], .still)
        await s.rig.serve()
        await s.back(1)
        XCTAssertTrue(s.rig.held.isEmpty, "the tool would write the held value again")
        XCTAssertTrue(s.rig.hand.holds.isEmpty)
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(5))
        XCTAssertEqual(s.list.note, "1 held value was let go. 1 value put back.")

        // The line of a held one alone: it is let go, and nothing is written.
        s.rig.kept.hold([id], .still)
        await s.rig.serve()
        let asked = s.rig.changes.count
        await s.back(0)
        XCTAssertTrue(s.rig.held.isEmpty)
        XCTAssertEqual(s.rig.changes.count, asked)
        XCTAssertEqual(s.list.note, "1 held value was let go.")
    }

    func testStopInTheMiddleEndsIt() async {
        let s = await stage(), places = (0..<300).map { UInt64(0x9000 + $0 * 4) }
        for place in places { s.rig.memory[place] = LabSessionRig.bytes(1) }
        s.rig.hand.change(results: places, .int32, isHex: false, to: "2")
        await s.rig.serve()
        s.choose(0)
        s.list.putBack()
        XCTAssertTrue(s.list.isBusy)
        await s.rig.serve(2)
        s.rig.session.pressChanging()
        await s.rig.serve()
        await s.rig.lab.say(.mayChange(.takenBack))
        await s.rig.serve()
        XCTAssertEqual(places.filter { s.rig.memory[$0] == LabSessionRig.bytes(1) }.count, 256)
        XCTAssertEqual(s.changes.acts.last?.items.count, 256)
        XCTAssertEqual(s.list.note, "256 values put back. 44 were not put back. " + KeptWords.miss(.stopped))
        XCTAssertFalse(s.list.isBusy)
    }

    func testWithoutTheYesItAsksAndAfterANoNothingIsWritten() async {
        let s = await stage(), ids = s.rig.rows([5])
        await change(s, ids.first, "10")
        s.rig.session.pressChanging()
        await s.rig.serve()
        await s.rig.lab.say(.mayChange(.takenBack))
        let asked = s.rig.changes.count
        s.choose(0)
        s.list.putBack()
        await s.rig.serve()
        XCTAssertEqual(s.rig.session.changing, .asking)
        await s.rig.lab.say(.mayChange(.no))
        await s.rig.serve()
        XCTAssertEqual(s.rig.changes.count, asked)
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(10))
        XCTAssertFalse(s.list.isBusy)
    }

    func testAllAreAskedForWithTheirNumber() async {
        let s = await stage(), ids = s.rig.rows([5, 6])
        for id in ids { await change(s, id, "10") }
        await change(s, ids.first, "20")
        s.list.askForAll()
        XCTAssertEqual(s.list.question, "Put 2 values back to what they were before your first changes?")
        s.list.answer(false)
        await s.rig.serve()
        XCTAssertNil(s.list.question)
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(20))
        s.list.askForAll()
        await change(s, ids.first, "21")
        XCTAssertNil(s.list.question, "its number may be another one by now")
        s.list.askForAll()
        s.list.answer(true)
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(5))
        XCTAssertEqual(s.rig.memory[0x1004], LabSessionRig.bytes(6))
        XCTAssertEqual(s.changes.acts.last?.items.count, 2, "one act")
    }

    // MARK: the program

    func testTheListGoesWithTheProgramAndSaysSo() async {
        let s = await stage(), ids = s.rig.rows([5])
        await change(s, ids.first, "10")
        await change(s, ids.first, "11")
        s.choose(0)
        s.list.putBack()        // under way when the program goes
        await ended(s)
        XCTAssertTrue(s.changes.acts.isEmpty)
        XCTAssertTrue(s.list.rows.isEmpty)
        XCTAssertEqual(s.list.instead, "2 changes of yours went with the program and are no longer listed.")
        XCTAssertEqual(s.rig.session.words, "It ended. 2 changes of yours went with the program and are no longer listed.")
        XCTAssertFalse(s.list.isBusy)
        XCTAssertNotNil(s.list.whyNot)

        await s.rig.open(8)
        let again = s.rig.rows([5], at: 0x2000)
        s.rig.hand.change(Set(again), to: "10")      // the made-up lab gives the kept list no program again
        await s.rig.serve()
        XCTAssertNil(s.changes.goneWords(s.list.locale))
        await s.rig.lab.open(LabSessionRig.program(9))
        XCTAssertTrue(s.changes.acts.isEmpty, "another program is chosen")
        XCTAssertEqual(s.list.instead, "1 change of yours went with the program and is no longer listed.")
    }

    // MARK: what is read

    func testOnlyRowsInSightAreReadAndOnlyWhileTheWindowIsSeen() async {
        let s = await stage(isVisible: false), ids = s.rig.rows([1, 2, 3, 4])
        for id in ids { await change(s, id, "10") }
        func asked() -> [[UInt64]] { s.rig.lab.tool.asked.compactMap { if case .values(let spots) = $0 { spots.map(\.address) } else { nil } } }
        var before = asked().count
        s.list.show(0..<2)
        await s.rig.serve()
        XCTAssertEqual(asked().count, before, "hidden")
        XCTAssertTrue(s.beats.ticks.isEmpty)
        s.list.isVisible = true
        await s.rig.serve()
        XCTAssertEqual(asked().dropFirst(before), [[0x100C, 0x1008]])
        XCTAssertEqual(s.text(0, .now), "10")
        XCTAssertEqual(s.text(3, .now), "", "not in sight")
        XCTAssertEqual(s.beats.ticks.map(\.seconds), [ProcessLabSession.beat])
        s.rig.memory[0x100C] = LabSessionRig.bytes(12)
        s.beats.ticks.forEach { $0.body() }
        await s.rig.serve()
        XCTAssertEqual(s.text(0, .now), "12")
        s.list.show(1..<2)
        s.list.show(3..<4)
        await s.rig.serve()
        XCTAssertEqual(s.text(3, .now), "10", "it came into sight while others were read")
        s.list.isVisible = false
        before = asked().count
        XCTAssertTrue(s.beats.ticks.isEmpty)
        await s.rig.serve()
        XCTAssertEqual(asked().count, before)
    }

    // MARK: what a row says

    func testARowSaysItsNameTypeAndHexadecimal() async throws {
        let s = await stage(), ids = s.rig.rows([5]), act = { s.changes.acts.last }
        s.names.all[0x1000] = "health"
        await change(s, ids.first, "255")
        let time = try XCTUnwrap(act()).time.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: s.list.locale))
        XCTAssertEqual(Column.allCases.filter { $0 != .now }.map { s.text(0, $0) }, [time, "health", "5", "255", "List"])
        XCTAssertEqual(s.list.text(0, .address).hint, "health\n0x1000")
        s.list.isHex = true
        XCTAssertTrue(s.text(0, .written).uppercased().hasSuffix("FF"), s.text(0, .written))
        s.list.isHex = false

        // A text of the program cannot turn the row around, and a shorter one than its row has is shown too.
        let text = s.rig.kept.add([KeptContent(name: "t", data: KeptData(place: .address(0x3000), kind: .text(.utf8, try XCTUnwrap(KeptLength(8)), isEnded: true)))])
        s.rig.end()
        s.rig.memory[0x3000] = Array("a\u{202E}bcd".utf8)
        XCTAssertEqual(s.rig.memory[0x3000]?.count, 7)
        s.rig.memory[0x3000]?.append(0)
        s.changes.wrote([ProcessLabWrite(change: MemoryChange(address: 0x3000, new: Array("no\0".utf8), expected: Array("a\u{202E}".utf8.prefix(3))), kind: .text(.utf8, try XCTUnwrap(KeptLength(8)), isEnded: true), show: .usual),
                         ProcessLabWrite(change: MemoryChange(address: 0x3008, new: Array("x\u{202E}y".utf8), expected: Array("x\u{202E}z".utf8)), kind: .text(.utf8, try XCTUnwrap(KeptLength(5)), isEnded: false), show: .usual)],
                        [.written(old: Array("a\u{202E}".utf8.prefix(3))), .written(old: Array("x\u{202E}z".utf8))], ProcessLabAct(.list), at: Date())
        XCTAssertFalse(text.isEmpty)
        s.list.open(0)
        XCTAssertEqual(s.text(1, .written), "no")
        XCTAssertFalse(s.text(2, .before).unicodeScalars.contains("\u{202E}"))
        XCTAssertTrue(s.text(2, .before).hasPrefix("x"))
    }

    func testTheFilterFindsAddressNameAndValue() async {
        let s = await stage(), ids = s.rig.rows([5, 6])
        s.names.all[0x1004] = "Gold"
        await change(s, ids.first, "1234")
        await change(s, ids.last, "77")
        for (text, count) in [("gold", 1), ("1234", 1), ("0x100", 2), ("1004 77", 1), ("nothing", 0), ("", 2)] {
            s.list.filter = text
            XCTAssertEqual(s.list.rows.count, count, text)
        }
        s.list.filter = "nothing"
        XCTAssertEqual(s.list.instead, ProcessLabChangesList.noMatch)
        s.list.askForAll()
        XCTAssertTrue(s.list.question?.hasSuffix("those that the filter hides.") == true)
    }

    func testWrittenOutItSaysSizesOnly() {
        let all = ProcessLabChanges()
        all.wrote([Self.write(0xABCDE, [201, 202], [203, 204])], [.written(old: [203, 204])], ProcessLabAct(.list), at: Date())
        let items = all.acts.flatMap(\.items), text = "\(items) \(ProcessLabBack.places(items)) \(String(reflecting: items))"
        XCTAssertFalse(items.isEmpty)
        for secret in ["20", "703710", "ABCDE"] { XCTAssertFalse(text.contains(secret), secret) }
    }

    // MARK: the window

    private func window(_ s: Stage, _ size: NSSize? = nil, covered: @escaping () -> Bool = { false }) async throws -> (held: ProcessLabChangesWindow, window: NSWindow) {
        _ = ThemeStore.shared
        let held = ProcessLabChangesWindow(s.list)
        (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in covered() })
        held.show()
        addTeardownBlock { @MainActor in held.close() }
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabChangesView.usualSize(scale: ThemeRuntime.scale))
        await draw(s, window)
        return (held, window)
    }
    private func draw(_ s: Stage, _ window: NSWindow) async {
        for _ in 0..<4 {
            window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.serve()
        }
    }
    private func pane(_ window: NSWindow) throws -> ProcessLabChangesPane {
        func find(_ view: NSView?) -> ProcessLabChangesPane? { view as? ProcessLabChangesPane ?? view?.subviews.lazy.compactMap { find($0) }.first }
        return try XCTUnwrap(find(window.contentView))
    }

    func testTheWindowShowsTheRowsKeepsTheChosenAndReadsWhatIsInSight() async throws {
        let s = await stage(isVisible: false), ids = s.rig.rows([5, 6])
        await change(s, ids.first, "10")
        var isCovered = false
        let (held, window) = try await window(s) { isCovered }, pane = try pane(window)
        XCTAssertEqual(pane.table.numberOfRows, 1)
        XCTAssertEqual(s.text(0, .now), "10", "the table said what is in sight")
        pane.table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(s.list.chosen.count, 1)
        await change(s, ids.last, "11")
        await draw(s, window)
        XCTAssertEqual(pane.table.numberOfRows, 2)
        XCTAssertEqual(pane.table.selectedRowIndexes, [1], "the newest came before it")

        XCTAssertNil(pane.table.onDelete, "Delete puts nothing back")
        let menu = pane.menu(row: 0)
        XCTAssertEqual(menu.items.map(\.title), ["Put Back", "", "Copy"])
        XCTAssertEqual(pane.table.selectedRowIndexes, [0])
        XCTAssertEqual(menu.items.first?.isEnabled, true)

        let key = try XCTUnwrap(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .option, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58))
        window.flagsChanged(with: key)
        XCTAssertTrue(s.list.isHex)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(s.list.isHex)

        isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(s.list.isVisible)
        XCTAssertTrue(s.beats.ticks.isEmpty)
        var isClosed = false
        held.onClose = { isClosed = true }
        held.close()
        XCTAssertTrue(isClosed)
        XCTAssertNil(held.window)
    }

    func testEachColumnHasRoomForItsUsualTexts() async throws {
        let s = await stage(isVisible: false), ids = s.rig.rows([5])
        await change(s, ids.first, "-2147483648")
        let (_, window) = try await window(s), pane = try pane(window)
        func wide(_ text: String) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: ProcessTableLook(generation: 0).digits]).width) + 2 * sz(6) + 1 }
        for (column, text) in [(Column.time, "12:58:58 PM"), (.address, "0x7FFF12345678"), (.before, "-2147483648"), (.written, "Held 12:58 PM to 12:59 PM at 1,000"), (.now, "-2147483648"), (.from, "Small Panel")] {
            let one = try XCTUnwrap(pane.table.tableColumn(withIdentifier: .init(column.rawValue)))
            XCTAssertGreaterThanOrEqual(one.width, wide(text), column.rawValue)
        }
        for size in [ProcessLabChangesView.usualSize(scale: ThemeRuntime.scale), ProcessLabChangesView.smallestSize(scale: ThemeRuntime.scale)] {
            window.setContentSize(size)
            await draw(s, window)
            XCTAssertEqual(window.contentView?.bounds.size, size)
            XCTAssertLessThanOrEqual(pane.table.tableColumns.reduce(0) { $0 + $1.width }, pane.scroll.contentView.bounds.width + 1, "the columns fit, also beside a permanent scroll bar")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(pane.table.tableColumn(withIdentifier: .init(Column.written.rawValue))).width, wide("Held 12:58 PM to 12:59 PM at 1,000"))
        }
    }

    func testTheLabOpensHoldsAndClosesIt() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), libraries = PlaceLibraries([PlaceEntry(name: "e\u{202E}vil", path: "/Applications/Shop.app/e", start: 0x1_0000_0000, size: 0xC000, isProgram: true)], number: 1)
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in libraries })
        let lab = ProcessLabWindow { model }
        (lab.present, lab.rememberFrame, lab.isCovered, lab.quitting) = ({ _ in }, { _ in }, { _ in false }, NotificationCenter())
        lab.makeChanges = { model in
            let made = ProcessLabChangesWindow(ProcessLabChangesList(model))
            (made.present, made.rememberFrame, made.isCovered) = ({ _ in }, { _ in }, { _ in false })
            return made
        }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        await rig.open()
        for _ in 0..<200 where model.libraries == nil { await rig.settle() }
        XCTAssertNotNil(model.libraries)
        model.run(.changes)
        let held = try XCTUnwrap(lab.changes)
        model.run(.changes)
        XCTAssertTrue(lab.changes === held, "one at a time")
        rig.session.changes.wrote([Self.write(0x1_0000_0010, [1], [2])], [.written(old: [2])], ProcessLabAct(.list), at: Date())
        let text = held.list.text(0, .address)
        XCTAssertFalse((text.text + (text.hint ?? "")).unicodeScalars.contains("\u{202E}"), "a foreign name is cleaned")
        XCTAssertFalse(text.text.isEmpty)
        lab.close()
        XCTAssertNil(lab.changes)
        XCTAssertNil(held.window)
    }

    /// For the eye.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua), s = await stage(isVisible: false)
            NSApp?.appearance = look
            let (_, window) = try await window(s)
            func take(_ name: String) async throws {
                for (size, end) in [(ProcessLabChangesView.usualSize(scale: 1), "usual"), (ProcessLabChangesView.smallestSize(scale: 1), "small")] {
                    window.setContentSize(size)
                    window.appearance = look
                    await draw(s, window)
                    let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                    page.cacheDisplay(in: page.bounds, to: picture)
                    let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("changes-\(name)-\(isDark ? "dark" : "light")-\(end).png"))
                }
            }
            try await take("1-empty")
            let ids = s.rig.rows([5, 6, 7, 2_147_483_647])
            s.names.all[0x1000] = "health"
            for (id, text) in zip(ids, ["100", "-2147483648", "70", "1"]) { await change(s, id, text) }
            s.rig.kept.change(Set(ids.prefix(3)), to: "250")
            await s.rig.serve()
            s.list.open(0)
            try await take("2-full")
            if let id = ids.first { s.rig.kept.hold([id], .still) }
            if let id = ids.last { s.rig.kept.hold([id], .up) }
            await s.rig.serve()
            if let id = ids.last { s.rig.kept.hold([id], nil) }
            await s.rig.serve()
            s.rig.memory[0x1004] = LabSessionRig.bytes(9)
            await s.back(2, 3)
            try await take("3-held")
            s.list.askForAll()
            try await take("4-question")
        }
    }
}
