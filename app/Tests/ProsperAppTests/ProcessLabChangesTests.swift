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
        XCTAssertEqual(all.acts.flatMap(\.items).map(\.address), [8], "only what was not confirmed went to the memory, or may have")
    }

    // MARK: #3526: not confirmed

    func testEachAnswerToAWriteIsListedOrNot() {
        let old = LabSessionRig.bytes(1), new = LabSessionRig.bytes(2)
        let answers: [(MemoryChanged, isConfirmed: Bool?)] = [(.written(old: old), true), (.notConfirmed(now: LabSessionRig.bytes(3)), false), (.notConfirmed(now: old), false), (.notConfirmed(now: nil), false), (.otherBytes(new), nil)]
            + MemoryObstacle.allCases.map { (.notWritable($0), nil) }
        for (answer, isConfirmed) in answers {
            let all = ProcessLabChanges()
            all.wrote([Self.write(8, new, old)], [answer], ProcessLabAct(.list), at: Date())
            let items = all.acts.flatMap(\.items)
            XCTAssertEqual(items.map(\.isConfirmed), isConfirmed.map { [$0] } ?? [], answer.sizes)
            XCTAssertEqual(items.map(\.before), isConfirmed == nil ? [] : [old], answer.sizes)
        }
    }

    func testAnUnconfirmedWriteIsMarkedAndSpoken() async {
        let s = await stage(), ids = s.rig.rows([5, 6])
        s.rig.unsure[0x1000] = LabSessionRig.bytes(7)
        await change(s, ids.first, "10")
        s.list.show(0..<1)
        await s.rig.serve()
        XCTAssertEqual([s.text(0, .before), s.text(0, .written), s.text(0, .now)], ["5", "\u{26A0}\u{FE0E} Not confirmed: 10", "7"])
        XCTAssertEqual(s.list.text(0, .written).hint, "10\n" + ProcessLabChangesList.unsureHint)
        XCTAssertEqual(s.list.text(0, .now).hint, "7\nNot the value you wrote")
        XCTAssertTrue(s.list.spoken(0).contains(", Written Not confirmed: 10, "), s.list.spoken(0))
        // One of two: the line of the act says it before it is opened.
        s.rig.memory[0x1000] = LabSessionRig.bytes(5)
        s.rig.kept.change(Set(ids), to: "11")
        await s.rig.serve()
        XCTAssertEqual(s.text(0, .written), "\u{26A0}\u{FE0E} 1 not confirmed")
        XCTAssertTrue(s.list.spoken(0).contains("2 places, Written 1 not confirmed"), s.list.spoken(0))
        s.list.open(0)
        XCTAssertEqual(Set([s.text(1, .written), s.text(2, .written)]), ["\u{26A0}\u{FE0E} Not confirmed: 11", "11"])
    }

    func testAnUnconfirmedWriteIsPutBackOverWhatLiesThere() async {
        for (now, after, note) in [(10, 5, "1 value put back."), (5, 5, "1 had its value from before already."), (7, 7, "1 was changed since by the program and left alone.")] as [(Int32, Int32, String)] {
            let s = await stage(), ids = s.rig.rows([5])
            s.rig.unsure[0x1000] = LabSessionRig.bytes(now)
            await change(s, ids.first, "10")
            s.rig.unsure = [:]
            await s.back(0)
            XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(after), note)
            XCTAssertEqual(s.list.note, note)
            guard now == 7 else { continue }
            s.list.putBackAnyway()
            await s.rig.serve()
            XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(5), "the other button")
        }
    }

    /// The Put Back itself is not confirmed: it says so, and is a line as well.
    func testAPutBackThatIsNotConfirmed() async {
        let s = await stage(), ids = s.rig.rows([5])
        await change(s, ids.first, "10")
        s.rig.unsure[0x1000] = .some(nil)
        await s.back(0)
        XCTAssertEqual(s.list.note, "1 was not put back. " + KeptWords.miss(.nothingThere))
        XCTAssertEqual(s.items, [["5 10"], ["10 5"]])
        XCTAssertEqual(s.changes.acts.last?.items.map(\.isConfirmed), [false])
    }

    func testTwoActsAtOnePlaceTheFirstNotConfirmed() async {
        let s = await stage(), ids = s.rig.rows([5])
        s.rig.unsure[0x1000] = LabSessionRig.bytes(7)
        await change(s, ids.first, "10")
        s.rig.unsure = [:]
        await change(s, ids.first, "20")
        XCTAssertEqual(s.items, [["5 10"], ["7 20"]])
        await s.back(0, 1)
        XCTAssertEqual(s.rig.memory[0x1000], LabSessionRig.bytes(5), "the oldest value")
        XCTAssertEqual(s.list.note, "1 value put back.")
    }

    func testWithoutTheBytesFromBeforeThereIsNoWayBack() async {
        let s = await stage()
        s.changes.wrote([ProcessLabWrite(change: MemoryChange(address: 8, new: [1, 2], expected: []), kind: .number(.int16), show: .usual)], [.notConfirmed(now: nil)], ProcessLabAct(.list), at: Date())
        XCTAssertEqual(s.text(0, .before), "Unknown")
        XCTAssertEqual(s.list.whyNotChosen, "Select a change")
        s.choose(0)
        XCTAssertEqual(s.list.whyNotChosen, ProcessLabChangesList.whyUnknown)
        s.list.putBack()
        await s.rig.serve()
        XCTAssertTrue(s.rig.changes.isEmpty)
    }

    // MARK: #3526: what the filter hides

    /// One act at so many places; the first of them have a name.
    private func places(_ s: Stage, _ count: Int, named: Int) async -> [UInt64] {
        let all = (0..<count).map { UInt64(0x9000 + $0 * 4) }
        for (n, place) in all.enumerated() {
            s.rig.memory[place] = LabSessionRig.bytes(1)
            if n < named { s.names.all[place] = "gold" }
        }
        s.rig.hand.change(results: all, .int32, isHex: false, to: "2")
        await s.rig.serve()
        return all
    }
    private func back(_ s: Stage, _ all: [UInt64]) -> Int { all.count { s.rig.memory[$0] == LabSessionRig.bytes(1) } }

    func testHiddenPlacesOfAnActAreAskedFor() async {
        let s = await stage(), all = await places(s, 12, named: 3)
        s.list.filter = "gold"
        s.choose(0)
        s.list.putBack()
        await s.rig.serve()
        XCTAssertEqual(s.list.question, "Put back all 12 places of this change? The filter shows 3.")
        XCTAssertEqual([s.list.asked?.shown, s.list.asked?.all], ["Only the 3 Shown", "All 12"])
        XCTAssertEqual(back(s, all), 0, "nothing before the answer")
        s.list.answer(false)
        await s.rig.serve()
        XCTAssertNil(s.list.question)
        XCTAssertEqual(back(s, all), 0)
        s.list.putBack()
        s.list.answer(true, onlyShown: true)
        await s.rig.serve()
        XCTAssertEqual(back(s, all), 3)
        XCTAssertEqual(back(s, Array(all.prefix(3))), 3, "those that were seen")
        XCTAssertEqual(s.list.note, "3 values put back.")
        s.list.chosen = Set(s.list.rows.suffix(1).map(\.id))
        s.list.putBack()
        s.list.answer(true)
        await s.rig.serve()
        XCTAssertEqual(back(s, all), 12)
    }

    func testNothingIsAskedWhenNothingIsHidden() async {
        for (filter, named) in [("", 1), ("gold", 4), ("2", 0)] {
            let s = await stage(), all = await places(s, 4, named: named)
            s.list.filter = filter
            await s.back(0)
            XCTAssertNil(s.list.question, filter)
            XCTAssertEqual(back(s, all), 4, filter)
        }
        // All hidden: the row goes, and with it the choice.
        let s = await stage(), all = await places(s, 4, named: 0)
        s.choose(0)
        s.list.filter = "gold"
        XCTAssertTrue(s.list.chosen.isEmpty)
        s.list.putBack()
        await s.rig.serve()
        XCTAssertNil(s.list.question)
        XCTAssertEqual(back(s, all), 0)
    }

    /// It asked about what was hidden and chosen then: with another filter, another choice or another change it goes away.
    func testTheQuestionGoesWithWhatItAskedAbout() async {
        let s = await stage(), all = await places(s, 4, named: 1), ids = s.rig.rows([5])
        await change(s, ids.first, "2")
        func ask() {
            s.list.filter = "gold"
            s.choose(0)
            s.list.putBack()
            XCTAssertNotNil(s.list.question)
        }
        for what in ["filter", "choice", "change"] {
            ask()
            switch what {
            case "filter": s.list.filter = "gol"
            case "choice": s.list.chosen = []
            default: await change(s, ids.first, "3")
            }
            XCTAssertNil(s.list.question, what)
            s.list.answer(true)
            await s.rig.serve()
            XCTAssertEqual(back(s, all), 0, what)
        }
    }

    func testHiddenHeldValuesAreAskedFor() async {
        let s = await stage(), ids = s.rig.rows([5, 6, 7])
        s.names.all[0x1000] = "gold"
        s.rig.kept.hold(Set(ids), .still)
        await s.rig.serve()
        s.list.filter = "gold"
        s.choose(0)
        s.list.putBack()
        XCTAssertEqual(s.list.question, "Let all 3 held values of this change go? The filter shows 1.")
        s.list.answer(true, onlyShown: true)
        await s.rig.serve()
        XCTAssertEqual(s.rig.held.values.map(\.address).sorted(), [0x1004, 0x1008])
    }

    /// What was left alone is hidden by a filter that came after it.
    func testPutBackAnywayAsksForHiddenOnesToo() async {
        let s = await stage(), all = await places(s, 3, named: 1)
        for place in all { s.rig.memory[place] = LabSessionRig.bytes(9) }
        await s.back(0)
        XCTAssertEqual(s.list.left.count, 3)
        s.list.filter = "gold"
        s.list.putBackAnyway()
        await s.rig.serve()
        XCTAssertEqual(s.list.question, "Write all 3 values from before over those that are there now? The filter shows 1.")
        XCTAssertEqual(back(s, all), 0)
        s.list.answer(true, onlyShown: true)
        await s.rig.serve()
        XCTAssertEqual(all.map { s.rig.memory[$0] }, [LabSessionRig.bytes(1), LabSessionRig.bytes(9), LabSessionRig.bytes(9)])
    }

    // MARK: #3526: which library was there

    private static func library(_ build: UInt8, _ start: UInt64 = 0x9000) -> ProcessLabGround {
        .library(.build(UUID(uuid: (build, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))), start: start)
    }

    func testAPlaceWhereAnotherLibraryLiesNowIsLeftAlone() async {
        let one = Self.library(1), cases: [(ProcessLabGround, ProcessLabGround, back: Bool, anyway: Bool)] = [
            (one, one, true, true), (.none, .none, true, true), (one, Self.library(2), false, false), (one, Self.library(1, 0x8000), false, false), (one, .none, false, false), (.none, one, false, false),
            // By the bytes alone, so not where nobody looks at them.
            (.unknown, one, true, false), (one, .unknown, true, false)]
        for (n, (then, now, back, anyway)) in cases.enumerated() {
            for isAnyway in [false, true] {
                let s = await stage()
                s.rig.session.groundOf = { _ in { $0 == 0x9000 ? then : .none } }
                let all = await places(s, 2, named: 0), what = "\(n) \(isAnyway)"
                XCTAssertEqual(s.changes.acts.first?.items.map(\.ground), [then, .none], what)
                if isAnyway {
                    for place in all { s.rig.memory[place] = LabSessionRig.bytes(9) }
                    await s.back(0)
                    XCTAssertEqual(s.list.left.count, 2, what)
                }
                s.rig.session.groundOf = { _ in { $0 == 0x9000 ? now : .none } }
                if isAnyway { s.list.putBackAnyway() } else { s.choose(0); s.list.putBack() }
                await s.rig.serve()
                let goes = isAnyway ? anyway : back
                XCTAssertEqual(all.map { s.rig.memory[$0] == LabSessionRig.bytes(1) }, [goes, true], what + ": the other one goes on")
                XCTAssertEqual(s.list.note, goes ? "2 values put back." : then == .unknown || now == .unknown ? "1 value put back. 1 was left alone: " + Self.untold : "1 value put back. 1 was left alone: what is loaded at its address now is not what was there when you wrote it.", what)
                XCTAssertTrue(s.list.left.isEmpty, what + ": no button writes there")
            }
        }
    }

    private static let untold = "Prosper cannot tell whether the same is loaded at its address now, so nothing was written there."

    /// #3535
    func testWithoutTheListOfLibrariesPutBackAnywaySaysThatNobodyKnows() async {
        let s = await stage(), all = await places(s, 3, named: 0)
        for place in all { s.rig.memory[place] = LabSessionRig.bytes(9) }
        await s.back(0)
        s.rig.session.groundOf = { _ in { _ in .unknown } }
        s.list.putBackAnyway()
        await s.rig.serve()
        XCTAssertEqual(all.map { s.rig.memory[$0] }, Array(repeating: LabSessionRig.bytes(9), count: 3))
        XCTAssertEqual(s.list.note, "3 were left alone: Prosper cannot tell whether the same is loaded at their addresses now, so nothing was written there.")
    }

    /// Two libraries after one another at one address: the value from before the first is not that of the second.
    func testPlacesOfTwoLibrariesAreNotJoined() {
        let all = ProcessLabChanges()
        for (n, old) in ([1, 7] as [UInt8]).enumerated() { all.wrote([Self.write(0x9000, [2], [old])], [.written(old: [old])], ProcessLabAct(.list), at: Date(), on: { _ in Self.library(UInt8(n)) }) }
        let places = ProcessLabBack.places(all.acts.flatMap(\.items))
        XCTAssertEqual(places.count, 2)
        XCTAssertEqual(places.first { $0.ground == Self.library(1) }?.before, [7])
    }

    /// What is known later is of that write alone, not of the place written just before it in the same act.
    func testWhatIsKnownLaterIsOfThatWriteAlone() {
        let all = ProcessLabChanges(), act = ProcessLabAct(.list)
        func wrote(_ address: UInt64, on ground: ProcessLabGround) -> Range<Int> {
            all.wrote([Self.write(address, [2], [1])], [.written(old: [1])], act, at: Date(), on: { _ in ground })
        }
        _ = wrote(0x9000, on: Self.library(1))
        let later = wrote(0x9010, on: .unknown)
        all.knows(later) { _ in Self.library(2) }
        XCTAssertEqual(all.acts.map { $0.items.map(\.ground) }, [[Self.library(1), Self.library(2)]])
        let none = all.wrote([Self.write(0x9020, [2], [1])], [.otherBytes([3])], act, at: Date())
        XCTAssertTrue(none.isEmpty)
        all.knows(none) { _ in .none }
        XCTAssertEqual(all.acts.first?.items.map(\.ground), [Self.library(1), Self.library(2)])
    }

    func testTheGroundComesFromTheListOfNow() async {
        func module(_ id: UInt8, _ slide: UInt64 = 0) -> NamesRig.Module { .init(path: "/Applications/Shop.app/shop", slide: slide, isMain: true, id: id) }
        let rig = NamesRig([module(1)]), names = rig.names(), place = ImageMaker.data + 8
        let before = await ProcessLabGround.live(names)(place)
        guard case .library(.build, start: ImageMaker.base) = before else { return XCTFail("no library") }
        let same = await ProcessLabGround.live(names)
        XCTAssertEqual(same(place), before)
        XCTAssertEqual(same(8), .none)
        rig.load([module(2)])
        let other = await ProcessLabGround.live(names)(place)
        XCTAssertNotEqual(other, before, "another build")
        XCTAssertNotEqual(other, .unknown)
        rig.set(fault: .unreadable)
        let broken = await ProcessLabGround.live(names)(place), closed = await ProcessLabGround.live(nil)(place)
        XCTAssertEqual([broken, closed], [.unknown, .unknown], "the list of before counts for nothing")
    }

    /// The program goes while its libraries are asked for: the next one gets no line of it.
    func testAWriteWhoseProgramWentMeanwhileIsNotListed() async {
        let s = await stage(), ids = s.rig.rows([5])
        s.rig.session.groundOf = { session in
            session.changes.forget()
            return { _ in .none }
        }
        await change(s, ids.first, "10")
        XCTAssertEqual(s.rig.changes.count, 1)
        XCTAssertTrue(s.changes.acts.isEmpty)
    }

    /// #3535: while the window shows the act, what comes to it is written behind the others, and they are not copied for it.
    func testAWriteToAnActOfManyDoesNotCopyTheOthers() async {
        let s = await stage(), act = ProcessLabAct(.results)
        func add(_ count: Int, _ from: Int) { s.changes.wrote((0..<count).map { Self.write(UInt64(from + $0) * 4, [2], [1]) }, Array(repeating: .written(old: [1]), count: count), act, at: Date()) }
        func place() -> UInt { s.changes.acts.first?.items.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) } ?? 0 }
        add(1_000, 0)
        // Twice as much room comes with the first that does not fit.
        add(10, 1_000)
        let before = place()
        for n in 0..<10 { add(10, 1_010 + n * 10) }
        XCTAssertNotEqual(before, 0)
        XCTAssertEqual(place(), before)
        XCTAssertEqual(s.list.acts.first?.items.count, 1_110, "the window has them all")
        XCTAssertEqual(s.text(0, .address), "\u{25B8} 1,110 places")
    }

    func testTheLabAsksForTheLibraries() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/ProcessLab/ProcessLabWindow.swift")
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("session.groundOf = { await ProcessLabGround.live($0.names) }"))
    }

    // MARK: #3526: many places and a filter

    private func sifted(_ s: Stage) async { for _ in 0..<1_000_000 where s.list.isSifting { await Task.yield() } }

    func testALongFilterKeepsTheRowsUntilItIsDoneAndOnlyTheLastOneCounts() async {
        let s = await stage(), all = await places(s, 9, named: 2), ids = s.rig.rows([5])
        await change(s, ids.first, "77")
        s.list.mostAtOnce = 3
        s.choose(1)
        s.list.filter = "77"
        XCTAssertTrue(s.list.isSifting)
        XCTAssertEqual(s.list.rows.count, 2, "those of before")
        XCTAssertEqual(s.list.whyNotChosen, ProcessLabChangesList.filtering)
        s.list.putBack()
        s.list.filter = "gold"
        await sifted(s)
        XCTAssertEqual(s.list.rows.count, 1, "the first filter would have the other one")
        XCTAssertEqual(s.text(0, .address), "\u{25B8} 9 places")
        XCTAssertEqual(back(s, all), 0)
        s.list.putBack()
        XCTAssertEqual(s.list.question, "Put back all 9 places of this change? The filter shows 2.")
        // One more comes: only that one is looked at.
        s.names.all[0x1000] = "gold"
        await change(s, ids.first, "78")
        await sifted(s)
        XCTAssertEqual(s.list.rows.count, 2)
        s.list.open(1)
        XCTAssertEqual(s.list.rows.count, 4)
        s.list.filter = ""
        XCTAssertFalse(s.list.isSifting)
        XCTAssertEqual(s.list.rows.count, 12)
        s.list.filter = "gold"
        s.changes.forget()
        XCTAssertFalse(s.list.isSifting)
        XCTAssertTrue(s.list.rows.isEmpty)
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

    /// #3526
    func testAHeldValueSaysAtHowManyAddressesItWas() async {
        let s = await stage()
        func hold(_ number: UInt32, at address: UInt64) {
            if number > 1 { s.changes.letGo([number - 1], at: Date()) }
            s.changes.holds([ProcessLabHeld(hold: MemoryHold(id: number, address: address, bytes: [1], way: .exactly), kind: .number(.uint8), show: .usual, way: .still, was: number > 1 ? number - 1 : nil)], ProcessLabAct(.list), at: Date())
        }
        let words = [nil, nil, "Held at 2 addresses, one after the other", "Held at 2 addresses, one after the other", "Held at 3 addresses, one after the other"]
        for (n, address) in ([0x10, 0x10, 0x20, 0x20, 0x30] as [UInt64]).enumerated() {
            hold(UInt32(n + 1), at: address)
            XCTAssertEqual(s.changes.acts.count, 1)
            XCTAssertEqual(s.list.text(0, .address).hint, (["0x" + PlaceText.hex(address), words[n]] as [String?]).compactMap { $0 }.joined(separator: "\n"))
            XCTAssertEqual(s.list.spoken(0).contains(" addresses, one after the other"), words[n] != nil)
        }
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
        // #3526: what was there before the first change is not known of every place any more.
        s.list.askForAll()
        XCTAssertEqual(s.list.question, "Put 1,000 values back to what they were before the oldest changes of them that are still listed?")
        s.list.answer(false)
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

    /// #3573: a type of one's own: the shown numbers, and in hexadecimal the bytes as they lie in memory. The way back writes those bytes.
    func testAnOwnTypeIsListedByItsShownNumber() async throws {
        let s = await stage(), type = try OwnType(name: "Health", type: .int32, formula: "value / 8")
        s.rig.memory[0x2000] = [96, 0, 0, 0]
        let id = try XCTUnwrap(s.rig.kept.add([KeptContent(name: "own", data: KeptData(place: .address(0x2000), kind: .ownType(type)))]).first)
        s.rig.end()
        s.rig.kept.edit { $0.take([[96, 0, 0, 0]], for: $0.reads(for: [id])) }
        await change(s, id, "+5")
        XCTAssertEqual([s.text(0, .before), s.text(0, .written)], ["12", "17"])
        s.list.isHex = true
        XCTAssertEqual(s.text(0, .written).replacingOccurrences(of: " ", with: "").uppercased(), "88000000")
        s.list.isHex = false
        await s.back(0)
        XCTAssertEqual(s.rig.memory[0x2000], [96, 0, 0, 0])
    }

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

    /// #3526: it was nearly through, and past the places that fit the next one.
    func testAnOlderFilterThatWasHalfDoneCountsForNothing() async {
        let s = await stage(), all = await places(s, 20, named: 0)
        s.names.all[all[9]] = "gold"
        s.list.mostAtOnce = 1
        s.list.filter = "zzz"
        for _ in 0..<16 { await Task.yield() }
        XCTAssertTrue(s.list.isSifting)
        s.list.filter = "gold"
        await sifted(s)
        XCTAssertEqual(s.list.rows.count, 1)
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
            s.list.answer(false)
            // #3526
            s.rig.unsure = [0x1000: LabSessionRig.bytes(3), 0x1008: nil]
            s.rig.kept.change(Set(ids.prefix(3)), to: "40")
            await s.rig.serve()
            if let id = ids.first { await change(s, id, "41") }
            s.list.open(1)
            try await take("5-not-confirmed")
            s.list.filter = "health"
            s.choose(1)
            s.list.putBack()
            try await take("6-hidden")
            // #3535
            s.list.answer(false)
            s.list.filter = ""
            s.rig.unsure = [:]
            await change(s, ids.first, "44")
            s.rig.memory[0x1000] = LabSessionRig.bytes(9)
            await s.back(0)
            s.rig.session.groundOf = { _ in { _ in .unknown } }
            s.list.putBackAnyway()
            await s.rig.serve()
            try await take("7-nobody-knows")
        }
    }
}
