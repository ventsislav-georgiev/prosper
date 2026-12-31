import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3451: when the lab asks its tool to pause the program and to let it go on, and what is shown of it. Over a made-up tool.
@MainActor
final class ProcessLabPauseTests: XCTestCase {
    private typealias Rig = LabSessionRig

    /// Open, and with the yes for changing.
    private func open() async -> Rig {
        let rig = Rig()
        await rig.open()
        await rig.say(.mayChange(.yes))
        return rig
    }
    private func paused() async -> Rig {
        let rig = await open()
        rig.session.pressPause()
        await rig.answer(.success(.paused(true)))
        return rig
    }
    private func kinds(_ rig: Rig) -> [String] {
        rig.tool.asked.map { switch $0 { case .pause: "pause"; case .goOn: "go on"; case .first, .next: "search"; case .rows, .values: "read"; default: "other" } }
    }
    private func search(_ rig: Rig) {
        rig.session.send(.value("5"))
        rig.session.send(.search)
    }
    private func title(_ rig: Rig) -> String? { ProcessLabPauseLook(rig.session)?.title }

    // MARK: the press

    func testThePressPausesAndLetsGoOn() async {
        let rig = Rig()
        XCTAssertNil(ProcessLabPauseLook(rig.session), "no program")
        rig.session.pressPause()
        await rig.open()
        XCTAssertEqual(ProcessLabPauseLook(rig.session)?.isOn, false)
        XCTAssertEqual(ProcessLabPauseLook(rig.session)?.hint, ProcessLabPause.needsRight)
        rig.session.pressPause()
        XCTAssertEqual(rig.tool.asked, [], "not without the yes")
        XCTAssertEqual(rig.session.status, ProcessLabPause.needsRight)

        await rig.say(.mayChange(.yes))
        XCTAssertEqual(ProcessLabPauseLook(rig.session)?.isOn, true)
        rig.session.pressPause()
        rig.session.pressPause()
        XCTAssertEqual(kinds(rig), ["pause"], "macOS may be asking: one question")
        XCTAssertFalse(rig.session.pause.isPaused, "not before the tool says so")
        XCTAssertEqual(ProcessLabPauseLook(rig.session)?.isOn, false)
        await rig.answer(.success(.paused(true)))
        XCTAssertTrue(rig.session.pause.isPaused)
        XCTAssertEqual(title(rig), "Go On")
        rig.session.pressPause()
        await rig.answer(.success(.paused(false)))
        XCTAssertEqual(kinds(rig), ["pause", "go on"])
        XCTAssertFalse(rig.session.pause.isPaused)
        XCTAssertEqual(title(rig), "Pause")
    }

    func testARefusalSaysWhyAndPausesNothing() async {
        for no in [MemoryNo.changeNotAllowed, .neverPaused, .busy] {
            let rig = await open()
            rig.session.pressPause()
            await rig.answer(.failure(no))
            XCTAssertEqual(rig.session.status, no.words)
            XCTAssertFalse(rig.session.pause.isPaused)
            rig.session.pressPause()
            XCTAssertEqual(kinds(rig), ["pause", "pause"], "the next press asks anew")
        }
        let rig = await paused()
        rig.session.pressPause()
        await rig.answer(.failure(.busy))
        XCTAssertTrue(rig.session.pause.isPaused, "it still stands still")
        XCTAssertEqual(title(rig), "Go On")
        rig.session.pressPause()
        await rig.answer(.success(.paused(false)))
        XCTAssertFalse(rig.session.pause.isPaused)
        rig.session.pressPause()
        await rig.answer(.success(.asking))
        XCTAssertEqual(rig.session.state, .over, "an answer to nothing that was asked")
    }

    // MARK: #3469: a program that gets keys and clicks first

    func testAProgramThatGetsKeysAndClicksFirstIsNotPaused() async {
        XCTAssertTrue(MemoryNo.getsInputFirst.words?.contains("gets your keys and clicks before other programs do") == true)
        for (what, taps, no) in [("of all", [Rig.tap(8), Rig.tap(7)], MemoryNo.getsInputFirst), ("of one other program", [Rig.tap(7, onlyOf: 9)], .getsInputFirst),
                                 ("beside one that only listens", [Rig.tap(7, .listenOnly), Rig.tap(7)], .getsInputFirst), ("no list", nil, .inputUnknown)] {
            let rig = await open()
            rig.front.taps = taps
            rig.session.pressPause()
            XCTAssertEqual(kinds(rig), [], what)
            XCTAssertEqual(rig.session.status, no.words, what)
            XCTAssertFalse(rig.session.pause.isPaused || rig.session.pause.isAsking, what)
            rig.front.taps = []
            rig.session.pressPause()
            XCTAssertEqual(kinds(rig), ["pause"], "\(what): the next press asks macOS anew")
            XCTAssertNil(rig.session.words, what)
        }
    }

    func testAProgramThatOnlyListensIsPaused() async { await isPaused([Rig.tap(7, .listenOnly)]) }
    func testAProgramWhoseTapIsOffIsPaused() async { await isPaused([Rig.tap(7, isOn: false)]) }
    func testATapOfAnotherProgramDoesNotCount() async { await isPaused([Rig.tap(8), Rig.tap(8, onlyOf: 7)]) }
    private func isPaused(_ taps: [CGEventTapInformation], line: UInt = #line) async {
        let rig = await open()
        rig.front.taps = taps
        rig.session.pressPause()
        XCTAssertEqual(kinds(rig), ["pause"], line: line)
    }

    func testASearchThatWouldPauseSuchAProgramIsRefused() async {
        let rig = await open()
        rig.session.pause.whileSearching = true
        rig.front.taps = [Rig.tap(7)]
        search(rig)
        XCTAssertEqual(kinds(rig), [])
        XCTAssertEqual(rig.session.status, MemoryNo.getsInputFirst.words)
        if case .searching = rig.session.panel.phase { XCTFail("still searching") }
        rig.session.pause.whileSearching = false
        search(rig)
        XCTAssertEqual(kinds(rig), ["search"], "without the pause it searches")
    }

    func testGoingOnNeverAsks() async {
        let rig = await paused()
        XCTAssertEqual(rig.front.tapsAsked, 1)
        rig.front.taps = [Rig.tap(7)]
        rig.session.pressPause()
        await rig.answer(.success(.paused(false)))
        XCTAssertEqual(kinds(rig), ["pause", "go on"])
        XCTAssertEqual(rig.front.tapsAsked, 1)
    }

    /// Over a made-up reader: the list of macOS is never read here.
    func testTheListIsWholeOrNone() {
        func listed(_ there: Int, _ answer: CGError = .success, underXCTest: Bool = false) -> (count: Int?, rooms: [UInt32]) {
            var rooms: [UInt32] = []
            let all = ProcessLabFront.listed(underXCTest: underXCTest) { room, list, count in
                rooms.append(room)
                for place in 0..<min(there, Int(room)) { list?[place] = Rig.tap(7) }
                count?.pointee = UInt32(min(there, Int(room)))
                return answer
            }
            XCTAssertTrue(all?.allSatisfy { $0.tappingProcess == 7 } ?? true)
            return (all?.count, rooms)
        }
        for (there, rooms) in [(0, [64]), (63, [64]), (64, [64, 512]), (600, [64, 512, 4096])] as [(Int, [UInt32])] {
            let it = listed(there)
            XCTAssertEqual(it.count, there)
            XCTAssertEqual(it.rooms, rooms)
        }
        XCTAssertNil(listed(5000).count, "more than can be true")
        XCTAssertNil(listed(3, .failure).count)
        let test = listed(3, underXCTest: true)
        XCTAssertNil(test.count)
        XCTAssertEqual(test.rooms, [], "under a test nothing is read")
    }

    // MARK: it ends

    func testNothingOfItStaysAfterTheEnd() async {
        let ends: [(String, (Rig) async -> Void)] = [
            ("closed", { $0.session.close() }), ("another program", { $0.session.open(Rig.program(8)) }),
            ("the program's end", { await $0.say(.over(MemoryOver(.ended, "The program ended."))) }), ("the tool's end", { await $0.say(.over(MemoryOver(.lost, "Gone."))) }),
        ]
        for (what, end) in ends {
            let rig = await paused(), old = rig.tool
            rig.session.pause.whileSearching = true
            XCTAssertEqual(rig.frontWatches.count, 1)
            await end(rig)
            XCTAssertFalse(rig.session.pause.isPaused, what)
            XCTAssertFalse(rig.session.pause.whileSearching, what)
            XCTAssertNil(ProcessLabPauseLook(rig.session), what)
            XCTAssertEqual(rig.frontWatches.count, 0, what)
            if what == "closed" || what == "another program" { XCTAssertEqual(old.said, ["start", "stop"], "\(what): its end lets the program go on") }
        }
    }

    func testStopChangingEndsIt() async {
        let rig = await paused()
        rig.session.pressChanging()
        await rig.answer(.success(.takenBack))
        await rig.say(.mayChange(.takenBack))
        XCTAssertFalse(rig.session.pause.isPaused)
        XCTAssertEqual(kinds(rig), ["pause", "other"], "the tool did it with the yes")
    }

    /// An answer that comes from a tool that was left does not count.
    func testALateAnswerOfTheToolBeforeDoesNotCount() async {
        let rig = await open(), old = rig.tool
        rig.session.pressPause()
        await rig.open(Rig.program(8))
        await rig.say(.mayChange(.yes))
        await rig.answer(.success(.paused(true)), old)
        XCTAssertFalse(rig.session.pause.isPaused)
        XCTAssertEqual(ProcessLabPauseLook(rig.session)?.isOn, true)
    }

    // MARK: during a search

    func testASearchPausesFirstAndEachEndLetsGoOn() async {
        let ends: [(String, (Rig) async -> Void)] = [
            ("done", { await $0.answer(.success(.started)); await $0.say(.done(found: 3)) }), ("stopped", { await $0.answer(.success(.started)); await $0.say(.stopped(.cancelled)) }),
            ("broken off", { await $0.answer(.success(.started)); await $0.say(.stopped(.someFile, words: "The disk.")) }), ("refused", { await $0.answer(.failure(.scan(.badRule))) }),
        ]
        for (what, end) in ends {
            let rig = await open()
            rig.session.pause.whileSearching = true
            search(rig)
            XCTAssertEqual(kinds(rig), ["pause"], "\(what): not before it stands still")
            await rig.answer(.success(.paused(true)))
            XCTAssertEqual(kinds(rig), ["pause", "search"], what)
            XCTAssertTrue(rig.session.pause.isPaused, what)
            await end(rig)
            XCTAssertEqual(kinds(rig), ["pause", "search", "go on"], what)
            await rig.answer(.success(.paused(false)))
            XCTAssertFalse(rig.session.pause.isPaused, what)
        }
    }

    func testAPauseOfThePersonStaysAfterASearch() async {
        let rig = await paused()
        rig.session.pause.whileSearching = true
        await rig.search(3)
        XCTAssertEqual(kinds(rig), ["pause", "search"], "at once, and nothing after it")
        XCTAssertTrue(rig.session.pause.isPaused)
    }

    func testACancelWhileMacOSAsksBeginsNoSearchAndLeavesNoPause() async {
        let rig = await open()
        rig.session.pause.whileSearching = true
        search(rig)
        rig.session.send(.cancel)
        if case .searching = rig.session.panel.phase { XCTFail("still searching") }
        XCTAssertEqual(rig.tool.said, ["start"], "the tool has no search to cancel")
        await rig.answer(.success(.paused(true)))
        XCTAssertEqual(kinds(rig), ["pause", "go on"])
        await rig.answer(.success(.paused(false)))
        XCTAssertFalse(rig.session.pause.isPaused)
    }

    func testASearchThatCannotPauseIsRefusedAndSaysWhy() async {
        let rig = await open()
        rig.session.pause.whileSearching = true
        search(rig)
        await rig.answer(.failure(.changeNotAllowed))
        XCTAssertEqual(kinds(rig), ["pause"])
        XCTAssertEqual(rig.session.status, MemoryNo.changeNotAllowed.words)
        if case .searching = rig.session.panel.phase { XCTFail("still searching") }
    }

    /// The next search starts before the tool has said that the program goes on: it is paused anew first.
    func testASearchRightAfterAnotherWaitsForItsOwnPause() async {
        let rig = await open()
        rig.session.pause.whileSearching = true
        search(rig)
        await rig.answer(.success(.paused(true)))
        await rig.answer(.success(.started))
        await rig.say(.done(found: 3))
        rig.session.send(.next)
        XCTAssertEqual(kinds(rig), ["pause", "search", "go on"])
        await rig.answer(.success(.paused(false)))
        await rig.answer(.success(.paused(true)))
        XCTAssertEqual(kinds(rig), ["pause", "search", "go on", "pause", "search"])
    }

    func testOnlyASearchPausesAndOnlyWithTickAndRight() async {
        let rig = await open()
        XCTAssertFalse(rig.session.pause.whileSearching, "off at first")
        await rig.search(3)
        rig.session.pause.whileSearching = true
        rig.session.show(0..<3)
        await rig.answer(Rig.rows(0..<3))
        await rig.beat()
        XCTAssertEqual(Set(kinds(rig)), ["search", "read"])

        let reading = Rig()
        await reading.open()
        reading.session.pause.whileSearching = true
        search(reading)
        XCTAssertEqual(kinds(reading), ["search"], "without the yes it searches as ever")
    }

    // MARK: in front for long

    func testAProgramPausedInFrontForLongIsAskedAboutAndNothingGoesOnByItself() async {
        let rig = await paused(), pause = rig.session.pause
        rig.inFront(7, at: 0)
        XCTAssertEqual(rig.alarms.count, 0, "hidden, nothing runs")
        pause.isVisible = true
        XCTAssertEqual(rig.alarms.map(\.seconds), [600])
        rig.inFront(1, at: 599)
        XCTAssertEqual(rig.alarms.count, 0, "in the back again")
        rig.inFront(7, at: 1000)
        rig.front.now = 1600
        rig.alarms.first?.body()
        XCTAssertTrue(pause.isLong)
        XCTAssertEqual(rig.alarms.count, 0)
        XCTAssertEqual(kinds(rig), ["pause"], "only a question")
        pause.keep()
        XCTAssertFalse(pause.isLong)
        XCTAssertEqual(rig.alarms.map(\.seconds), [600], "asked again")
        pause.isVisible = false
        XCTAssertEqual(rig.alarms.count, 0)
        // It covered the window the whole time, and then the person comes to the window.
        rig.inFront(1, at: 2300)
        XCTAssertTrue(pause.isLong)
        rig.session.pressPause()
        await rig.answer(.success(.paused(false)))
        XCTAssertFalse(pause.isLong)
        XCTAssertEqual([rig.alarms.count, rig.frontWatches.count], [0, 0])
    }

    // MARK: drawn

    private func size<V: View>(_ view: V) -> NSSize {
        let host = NSHostingView(rootView: view.environment(\._accessibilityReduceMotion, true))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    func testTheWordAndTheLineAreThereOnlyWhilePaused() async {
        _ = ThemeStore.shared
        let rig = await paused(), session = rig.session
        let word = (ProcessLabPauseLook.paused as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: sz(11), weight: .semibold)]).width
        XCTAssertGreaterThan(size(ProcessLabPausedWord(session: session)).width, word, "a word and a mark, not a colour alone")
        XCTAssertGreaterThan(size(ProcessLabPauseLine(session: session)).height, sz(11))
        XCTAssertTrue(ProcessLabPauseLook.line.contains("does not answer until it goes on") && ProcessLabPauseLook.line.contains("Nothing else is wrong"))
        await rig.say(.over(MemoryOver(.ended, "The program ended.")))
        XCTAssertEqual(size(ProcessLabPausedWord(session: session)).width, 0)
        XCTAssertEqual(size(ProcessLabPauseLine(session: session)).height, 0)
    }

    func testTheTickFitsAndIsGreyWithItsReasonWithoutTheRight() async {
        _ = ThemeStore.shared
        let rig = Rig(), tick = ProcessLabPauseTick(session: rig.session)
        await rig.open()
        rig.session.pause.whileSearching = true
        XCTAssertFalse(tick.may)
        XCTAssertFalse(tick.isTicked)
        XCTAssertEqual(tick.hint, ProcessLabPause.needsRight)
        XCTAssertGreaterThan(size(tick).height, sz(8))
        XCTAssertLessThan(size(tick).width, sz(ProcessLabPanelView.width) - 2 * sz(10) - 16, "beside a scroll bar that always shows")
        await rig.say(.mayChange(.yes))
        XCTAssertTrue(tick.may)
        XCTAssertTrue(tick.isTicked)
        XCTAssertNotEqual(tick.hint, ProcessLabPause.needsRight)
    }

    func testTheKeyIsTheButton() async throws {
        let rig = await open(), picker = LabRig([])
        let model = ProcessLabModel(session: rig.session, picker: picker.picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        defer { model.close() }
        func key(_ flags: NSEvent.ModifierFlags, repeats: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: "p",
                                           charactersIgnoringModifiers: "p", isARepeat: repeats, keyCode: 35))
        }
        XCTAssertFalse(model.key(try key(.command)))
        XCTAssertTrue(model.key(try key([.command, .option], repeats: true)))
        XCTAssertEqual(kinds(rig), [], "held down it is no second press")
        XCTAssertTrue(model.key(try key([.command, .option])))
        XCTAssertEqual(kinds(rig), ["pause"])
        model.isVisible = true
        XCTAssertTrue(rig.session.pause.isVisible)
        rig.session.close()
        XCTAssertFalse(model.key(try key([.command, .option])), "no program is open")
    }
}
