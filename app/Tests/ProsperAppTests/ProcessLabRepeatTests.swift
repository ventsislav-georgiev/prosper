import Foundation
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3458: "Compare with" and "Repeat until stopped" as the lab asks for them and shows them. Over a made-up tool.
@MainActor
final class ProcessLabRepeatTests: XCTestCase {
    private typealias Rig = LabSessionRig

    private func searched(_ found: Int = 10) async -> Rig {
        let rig = Rig()
        await rig.open()
        await rig.search(found)
        return rig
    }
    /// It runs, and one run is over.
    private func repeating(_ rig: Rig, _ found: Int = 8) async {
        rig.session.send(.repeats(true))
        rig.session.send(.next)
        await rig.answer(.success(.started))
        await rig.say(.repeated(found: found))
    }
    private func next(_ rig: Rig, _ rule: RuleKind, _ found: Int) async {
        rig.session.send(.rule(rule))
        rig.session.send(.next)
        await rig.answer(.success(.started))
        await rig.say(.done(found: found))
    }
    private func lastNext(_ rig: Rig) -> MemorySearch? { if case .next(let search, _)? = rig.tool.asked.last { search } else { nil } }
    private func undos(_ rig: Rig) -> Int { rig.tool.asked.filter { $0 == .undo() }.count }

    // MARK: again and again

    func testTheNumberFallsUntilStopAndItIsOneStepBack() async {
        let rig = await searched()
        await repeating(rig)
        XCTAssertEqual(lastNext(rig)?.repeats, true)
        let asked = rig.tool.asked.count
        XCTAssertEqual(rig.session.panel.found, 8)
        XCTAssertEqual(rig.session.status, "Repeating until you press Stop: 8 results")
        XCTAssertEqual(rig.session.panel.look(.cancel).title, "Stop")
        XCTAssertTrue(rig.session.panel.look(.repeats).isOn, "it can be taken away")
        await rig.say(.repeated(found: 5))
        XCTAssertEqual(rig.session.panel.found, 5)
        XCTAssertEqual(rig.tool.asked.count, asked, "the tool repeats by itself")
        rig.session.send(.cancel)
        XCTAssertEqual(rig.tool.said, ["start", "cancel"])
        await rig.say(.done(found: 5))
        XCTAssertEqual(rig.session.panel.phase, .between)
        XCTAssertEqual(rig.session.panel.found, 5)
        await rig.say(.repeated(found: 1))
        XCTAssertEqual(rig.session.panel.found, 5, "nothing after its end counts")
        rig.session.send(.undo)
        XCTAssertEqual(undos(rig), 1)
        await rig.answer(.success(.undone(found: 10)))
        XCTAssertEqual(rig.session.panel.found, 10, "the hits before the first run")
        XCTAssertFalse(rig.session.panel.look(.undo).isOn)
    }

    /// #3483: a limit in a later run.
    func testWhatStopsALaterRunIsSaidAndTheLastWholeRunStays() async {
        for why in [ScanStop.freeSpace(mustStay: 10_000_000_000), .disk(limit: 20_000_000_000), .baseGone] {
            let rig = await searched()
            await repeating(rig)
            await rig.say(.repeated(found: 5))
            await rig.say(.stopped(why))
            XCTAssertEqual(rig.session.panel.phase, .between)
            XCTAssertEqual(rig.session.panel.found, 5)
            let said = ScanWords.stop(why, locale: Locale(identifier: "en_US"))
            XCTAssertTrue(rig.session.status?.contains(said) == true, rig.session.status ?? "no word")
            rig.session.send(.undo)
            await rig.answer(.success(.undone(found: 10)))
            XCTAssertEqual(rig.session.panel.found, 10)
        }
    }

    /// #3483: the search began after the hits were asked for, so what comes may be of either.
    func testHitsTakenWhileASearchBeginsAreNotTaken() async {
        for begins in [false, true] {
            let rig = await searched()
            let taking = Task { await rig.session.take([0], in: rig.session.shown)?.count }
            await rig.settle()
            XCTAssertEqual(rig.tool.open.count, 1)
            if begins { rig.session.send(.next) }
            await rig.answer(Rig.rows(0..<1))
            let taken = await taking.value
            XCTAssertEqual(taken, begins ? nil : 1)
        }
    }

    func testTakingTheTickAwayStopsIt() async {
        let rig = await searched()
        await repeating(rig)
        rig.session.send(.repeats(false))
        XCTAssertEqual(rig.tool.said, ["start", "cancel"])
        await rig.say(.done(found: 8))
        rig.session.send(.next)
        XCTAssertEqual(lastNext(rig)?.repeats, false)
    }

    func testItNeverGoesOnWithoutItsWindowOrItsProgram() async {
        let ends: [(String, (Rig) async -> Void)] = [
            ("closed", { $0.session.close() }), ("another program", { await $0.open(Rig.program(8)) }),
            ("the program's end", { await $0.say(.over(MemoryOver(.ended, "The program ended."))) }), ("the tool's end", { await $0.say(.over(MemoryOver(.lost, "Gone."))) }),
        ]
        for (what, end) in ends {
            let rig = await searched()
            await repeating(rig)
            let old = rig.tool
            await end(rig)
            XCTAssertFalse(rig.session.panel.isRepeating, what)
            if what == "closed" || what == "another program" { XCTAssertEqual(old.said, ["start", "stop"], what) }
            let found = rig.session.panel.found
            await rig.say(.repeated(found: 3), old)
            XCTAssertEqual(rig.session.panel.found, found, "\(what): nothing it says counts")
            XCTAssertEqual(rig.ticks.count, 0, "\(what): no timer is left")
        }
    }

    func testAProgramThatStandsStillIsNotSearchedAgainAndAgain() async {
        let rig = await searched()
        await rig.say(.mayChange(.yes))
        await repeating(rig)
        rig.session.pause.whileSearching = true
        XCTAssertEqual(rig.tool.said, ["start", "cancel"], "one that runs ends")
        await rig.say(.done(found: 8))
        XCTAssertFalse(rig.session.panel.look(.repeats).isOn)
        XCTAssertEqual(rig.session.panel.look(.repeats).reason, ScanWords.still(.whileSearching))
        rig.session.pause.whileSearching = false
        XCTAssertTrue(rig.session.panel.look(.repeats).isOn)
        rig.session.pressPause()
        await rig.answer(.success(.paused(true)))
        XCTAssertEqual(rig.session.panel.look(.repeats).reason, ScanWords.still(.paused))
        guard case .tick(let isOn, _) = ProcessLabItem(.repeats, rig.session.panel).form else { return XCTFail("no tick") }
        XCTAssertFalse(isOn, "a grey tick does not say that it repeats")
        rig.session.send(.next)
        XCTAssertEqual(lastNext(rig)?.repeats, false, "the tick does not count")
    }

    func testTheHotkeyStartsAndEndsIt() async {
        let s = LabKeysRig()
        s.add(.search, .next, LabKeysRig.k)
        await s.open()
        await s.rig.lab.search(9)
        s.rig.session.send(.repeats(true))
        s.down()
        s.up()
        XCTAssertEqual(lastNext(s.rig.lab)?.repeats, true)
        await s.rig.lab.answer(.success(.started))
        await s.rig.lab.say(.repeated(found: 7))
        s.down()
        s.up()
        XCTAssertEqual(s.rig.lab.tool.said, ["start", "cancel"])
    }

    // MARK: compare with

    func testTheChoiceNamesTheKeptSearchesAndGoesWithTheQuestions() async {
        let rig = await searched()
        await next(rig, .changed, 8)
        await next(rig, .up, 6)
        await next(rig, .down, 4)
        XCTAssertEqual(rig.session.panel.bases, [.last, .first, .number(2), .number(3)])
        let titles = rig.session.panel.bases.map { rig.session.panel.title($0) }
        XCTAssertEqual(titles.prefix(2), ["Last search", "First search"])
        XCTAssertTrue(titles[2].hasPrefix("2: \(ScanWords.name(.changed, shape: .whole4, isPercent: false)), "), titles[2])
        XCTAssertTrue(titles[3].contains(":") && titles[3].last?.isLetter == true, "with its time: \(titles[3])")
        rig.session.show(0..<3)
        guard case .rows(_, _, 0, _)? = rig.tool.asked.last else { return XCTFail("rows of the last search") }
        await rig.answer(Rig.rows(0..<4))
        rig.session.send(.base(.first))
        await rig.settle()
        XCTAssertTrue(rig.tool.asked.contains { if case .rows(_, _, 1, _) = $0 { true } else { false } }, "the old values shown are those of the first")
        while !rig.tool.open.isEmpty { await rig.answer(Rig.rows(0..<4)) }
        rig.session.show(nil)
        rig.session.send(.rule(.up))
        rig.session.send(.next)
        XCTAssertEqual(lastNext(rig)?.base, 1)
        await rig.answer(.success(.started))
        await rig.say(.done(found: 2))
        rig.session.send(.base(.number(3)))
        rig.session.send(.undo)
        await rig.answer(.success(.undone(found: 4)))
        XCTAssertEqual(rig.session.panel.base, .first, "the step back brings back the choice")
        XCTAssertEqual(rig.session.panel.bases, [.last, .first, .number(2), .number(3)])
    }

    private func panel(_ rules: [RuleKind]) -> ScanPanel {
        var panel = ScanPanel(locale: Locale(identifier: "en_US")), number = 1
        for event in [.program(.opened), .value("5"), .search, .finished(1, .done(found: 9))] as [ScanEvent] { _ = panel.handle(event) }
        for rule in rules {
            number += 1
            for event in [.rule(rule), .next, .finished(number, .done(found: 9))] as [ScanEvent] { _ = panel.handle(event) }
        }
        return panel
    }

    func testTheChoiceIsGreyWhereNoOldValueIsNeeded() {
        var panel = panel([.changed])
        XCTAssertTrue(panel.look(.base).isOn)
        _ = panel.handle(.rule(.exact))
        XCTAssertFalse(panel.look(.base).isOn)
        XCTAssertNotNil(panel.look(.base).reason)
        XCTAssertNotNil(ScanPanel(locale: Locale(identifier: "en_US")).look(.base).voice)
    }

    func testASearchThatMadeRoomIsSaidAndNeverReplacedSilently() {
        var panel = panel([.changed, .changed, .changed])
        _ = panel.handle(.base(.number(2)))
        _ = panel.handle(.forgot([2]))
        XCTAssertEqual(panel.base, .last)
        XCTAssertEqual(panel.baseNumber, 0)
        XCTAssertEqual(panel.note(.base)?.text, "There was no more room for the search you chose. The next one compares with the last search.")
        _ = panel.handle(.base(.first))
        XCTAssertNil(panel.note(.base))
        _ = panel.handle(.base(.last))
        _ = panel.handle(.forgot([1]))
        XCTAssertEqual(panel.bases, [.last, .number(3)])
        XCTAssertEqual(panel.note(.base)?.text, "There was no more room for the first search, so it is not kept any more.")
        _ = panel.handle(.base(.first))
        XCTAssertEqual(panel.base, .last, "one that is gone cannot be chosen")
    }

    func testANewFirstSearchStartsWithTheLastAndTakingItBackBringsAllBack() {
        var panel = panel([.changed, .changed])
        for event in [.base(.first), .repeats(true)] as [ScanEvent] { _ = panel.handle(event) }
        let before = panel.compared     // each New Search has a number of the panel too, but none of the engine
        _ = panel.handle(.search)
        XCTAssertNil(panel.handle(.undo))
        XCTAssertEqual(panel.compared, before)
        XCTAssertTrue(panel.repeats)
        for event in [.search, .rule(.exact), .value("5"), .search, .finished(6, .done(found: 3))] as [ScanEvent] { _ = panel.handle(event) }
        XCTAssertEqual(panel.base, .last)
        XCTAssertEqual(panel.bases, [.last, .first])
        XCTAssertFalse(panel.repeats)
        _ = panel.handle(.rule(.changed))
        _ = panel.handle(.base(.first))
        XCTAssertEqual(panel.baseNumber, 4, "as the engine counts")
    }
}
