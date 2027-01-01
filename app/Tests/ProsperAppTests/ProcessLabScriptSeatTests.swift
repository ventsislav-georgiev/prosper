import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
@testable import ProsperApp
import XCTest

/// #3611: a script searches beside the tabs of its window, in a set of its own. Over a made-up tool, and once over the real one without its process.
@MainActor
final class ProcessLabScriptSeatTests: XCTestCase {
    private typealias Rig = LabSessionRig
    private static let grey = "A script is searching: Stop is in the window Scripts."
    private static let area = ScanArea(range: ScanRange(start: 0, end: .max), pages: .usual)

    private final class Heard { var ends: [String] = [] }

    private func five() throws -> MemorySearch {
        MemorySearch(try ScanRule(.exact, type: .int32, text: "5", secondText: "", isNot: false, isPercent: false, locale: Locale(identifier: MemorySearch.locale)), step: 4, area: Self.area, first: "5")
    }
    private func words<Value>(_ sought: ProcessLabScriptSought<Value>) -> String {
        switch sought {
        case .done(let value): "\(value)"
        case .gone: "gone"
        case .not(let why): "\(why)"
        }
    }
    private func begin(_ seat: ProcessLabScriptSeat, isFirst: Bool = true) throws -> Heard {
        let heard = Heard()
        seat.begin(try five(), isFirst: isFirst) { heard.ends.append(self.words($0)) }
        return heard
    }
    /// A seat with so many results, in this set.
    private func found(_ count: Int, _ rig: Rig, set: Int = 1) async throws -> ProcessLabScriptSeat {
        let seat = ProcessLabScriptSeat(rig.session), heard = try begin(seat)
        await rig.answer(.success(.started))
        await rig.say(.done(found: count, set: set))
        XCTAssertEqual(heard.ends, ["\(count)"])
        return seat
    }
    private func opened() async -> Rig {
        let rig = Rig()
        await rig.open()
        return rig
    }
    private func drops(_ tool: LabMadeUpTool) -> [Int] { tool.asked.compactMap { if case .drop(let set) = $0 { set } else { nil } } }
    private func firsts(_ tool: LabMadeUpTool) -> [Int] { tool.asked.compactMap { if case .first(_, let set, _) = $0 { set } else { nil } } }
    private func busy(_ rig: Rig) -> [String?] { rig.session.tabs.map(\.panel.busy) }

    private func lab() -> (rig: Rig, model: ProcessLabModel, runner: ProcessLabScriptRunner) {
        let rig = Rig(), model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        return (rig, model, .live(model))
    }
    private func lines(_ runner: ProcessLabScriptRunner) -> [String] { Array(runner.output.lines) }
    private func end(_ runner: ProcessLabScriptRunner, line: UInt = #line) async { await until("the end", line: line) { !runner.state.isActive } }

    // MARK: beside the tabs (B1, B2, B7, B9)

    func testAScriptSearchesInASetOfItsOwnWhileEightTabsHoldResults() async throws {
        let rig = await opened(), session = rig.session
        await rig.search(1)
        for set in 2...8 {
            XCTAssertTrue(session.addTab() != nil)
            await rig.search(set, set: set)
        }
        session.show(0..<8)
        await rig.answer(Rig.rows(0..<8))
        session.shown.desk.note = "Kept."
        session.shown.desk.chosen = [1]
        session.shown.top = (0, 3)
        let hits = session.hits, turns = session.tabs.map(\.listTurn), panels = session.tabs.map(\.panel)
        func isAsBefore(_ what: String) {
            XCTAssertEqual(session.hits, hits, what)
            XCTAssertEqual(session.tabs.map(\.listTurn), turns, what)
            XCTAssertEqual(session.tabs.map(\.count), Array(1...8), what)
            XCTAssertEqual(session.shown.desk.note, "Kept.", what)
            XCTAssertEqual(session.shown.desk.chosen, [1], what)
            XCTAssertEqual(session.shown.top.row, 3, what)
            XCTAssertEqual(session.tabs.map(\.isUnseen), session.tabs.map { _ in false }, what)
        }
        XCTAssertEqual(hits.count, 8)

        let seat = ProcessLabScriptSeat(session), heard = try begin(seat)
        XCTAssertEqual(rig.tool.asked.last, .first(try five(), set: 9, isSmall: true))
        XCTAssertEqual(busy(rig), Array(repeating: Self.grey, count: 8))
        XCTAssertTrue(session.isSearching, "what saves and writes waits")
        await rig.answer(.success(.started))
        // Return and the button do nothing, nor does anything else that reads the whole memory.
        let asked = rig.tool.asked.count
        session.send(.enter)
        session.send(.next)
        session.makeMap()
        XCTAssertEqual(session.pointersMap, .failed(ProcessLabSession.searchRuns))
        session.findPaths(to: 9)
        XCTAssertEqual(session.pointerPaths, .failed(ProcessLabSession.searchRuns))
        var texts: [ProcessLabSession.TextsNews] = []
        session.onTexts = { texts.append($0) }
        XCTAssertNil(session.findTexts(readOnlyToo: false, least: 4, typed: ""))
        XCTAssertEqual(texts, [.refused(ProcessLabSession.searchRuns)])
        XCTAssertEqual(rig.tool.asked.count, asked)
        XCTAssertEqual(rig.tool.cancels.count, 0)
        await rig.say(.progress(done: 1, all: 2, set: 9))
        await rig.say(.forgot([1], set: 9))
        isAsBefore("while it searches")
        await rig.say(.done(found: 4, set: 9))
        XCTAssertEqual(heard.ends, ["4"])
        XCTAssertEqual(busy(rig), Array(repeating: nil, count: 8))
        XCTAssertFalse(session.isSearching)
        XCTAssertEqual(session.tabs.map(\.panel), panels)
        isAsBefore("when it is done")

        // A next one, and back: in the same set.
        let next = try begin(seat, isFirst: false)
        XCTAssertEqual(rig.tool.asked.last, .next(try five(), set: 9))
        await rig.answer(.success(.started))
        await rig.say(.done(found: 2, set: 9))
        XCTAssertEqual(next.ends, ["2"])
        let back = Task { self.words(await seat.stepBack()) }
        await until("the question") { rig.tool.open.contains { $0.ask == .undo(set: 9) } }
        await rig.answer(.success(.undone(found: 4)))
        let count = await back.value
        XCTAssertEqual(count, "4")
        isAsBefore("after the step back")
        seat.drop()
        seat.drop()
        XCTAssertEqual(drops(rig.tool), [9], "once")
        isAsBefore("after the end")
    }

    func testRowsComeInPagesBesideThoseOfTheTabOnScreen() async throws {
        let rig = await opened(), session = rig.session
        await rig.search(2)
        session.show(0..<2)
        await rig.answer(Rig.rows(0..<2))
        let seat = try await found(5, rig, set: 2), hits = session.hits
        // One question of each is open at a time.
        rig.ticks.forEach { $0.body() }
        let rows = Task { await seat.rows(from: 1, most: 1_000) }
        await until("both") { rig.tool.open.count == 2 }
        rig.ticks.forEach { $0.body() }
        XCTAssertEqual(rig.tool.open.count, 2)
        XCTAssertEqual(rig.tool.open.last?.ask, .rows(from: 1, count: 4, base: 0, set: 2), "no more than there are")
        let gone = MemoryRow(address: 0x9000, old: [5, 0, 0, 0], now: nil)
        rig.tool.answerNewest(.success(.rows([gone, gone])))
        await until("the rest") { rig.tool.asked.last == .rows(from: 3, count: 2, base: 0, set: 2) }
        rig.tool.answerNewest(.failure(.busy))
        await until("asked again") { rig.tool.asked.filter { $0 == .rows(from: 3, count: 2, base: 0, set: 2) }.count == 2 }
        rig.tool.answerNewest(.success(.rows([gone, gone, gone])))
        guard case .done(let all) = await rows.value else { return XCTFail("no rows") }
        XCTAssertEqual(all.count, 4)
        XCTAssertTrue(all.allSatisfy { $0.now == nil && $0.address == 0x9000 })
        XCTAssertEqual(session.hits, hits)
        XCTAssertEqual(session.count, 2)
        // The values of the tab were not held up.
        await rig.answer(.success(.values([Rig.bytes(70), Rig.bytes(71)])))
        XCTAssertEqual(session.hits.map(\.now), ["70", "71"])
        // None past the end: nothing is asked.
        let asked = rig.tool.asked.count
        for (from, most) in [(5, 1), (-1, 1), (.max, 1), (0, 0), (0, -1)] {
            guard case .done(let none) = await seat.rows(from: from, most: most) else { return XCTFail("\(from) \(most)") }
            XCTAssertEqual(none.count, 0)
        }
        XCTAssertEqual(rig.tool.asked.count, asked)
        // An end that comes before the count says so.
        let short = Task { await seat.rows(from: 0, most: 5) }
        await until("the question") { rig.tool.asked.count > asked }
        rig.tool.answerNewest(.success(.rows([])))
        guard case .done(let few) = await short.value else { return XCTFail("no rows") }
        XCTAssertEqual(few.count, 0)
    }

    func testNewsOfADroppedSetAreIgnoredAndThoseOfANumberNeverSentAreNot() async throws {
        let rig = await opened(), seat = try await found(3, rig)
        seat.drop()
        await rig.answer(.success(.forgotten))
        for news in [MemoryNews.done(found: 9, set: 1), .stopped(.cancelled, set: 1), .progress(done: 1, all: 2, set: 1)] { await rig.say(news) }
        XCTAssertEqual(rig.session.state, .open)
        XCTAssertEqual(rig.session.count, 0)
        await rig.say(.done(found: 1, set: 2))
        XCTAssertEqual(rig.session.state, .over)
    }

    // MARK: the person comes first (B1)

    func testWhileThePersonDoesSomethingAScriptIsRefusedAtOnce() async throws {
        let rows: [(String, String, (Rig) async -> Void)] = [
            ("a search", "busy(ProsperApp.ProcessLabScriptSearchNot.Work.search)", { $0.session.send(.value("5")); $0.session.send(.search) }),
            ("a repeated one between two runs", "busy(ProsperApp.ProcessLabScriptSearchNot.Work.search)", { rig in
                await rig.search(3)
                rig.session.send(.repeats(true))
                rig.session.send(.next)
                await rig.answer(.success(.started))
                await rig.say(.repeated(found: 2))
            }),
            ("a search that waits for the pause", "busy(ProsperApp.ProcessLabScriptSearchNot.Work.search)", { rig in
                await rig.say(.mayChange(.yes))
                rig.session.pause.whileSearching = true
                rig.session.send(.value("5"))
                rig.session.send(.search)
            }),
            ("a map", "busy(ProsperApp.ProcessLabScriptSearchNot.Work.map)", { $0.session.makeMap() }),
            ("ways", "busy(ProsperApp.ProcessLabScriptSearchNot.Work.paths)", { rig in
                rig.session.makeMap()
                await rig.answer(.success(.started))
                await rig.say(.mapMade(MemoryMapMade(pointers: 1, size: 1 << 20, hasGaps: false, hasLoaded: true)))
                rig.session.findPaths(to: 9)
            }),
            ("texts", "busy(ProsperApp.ProcessLabScriptSearchNot.Work.texts)", { _ = $0.session.findTexts(readOnlyToo: false, least: 4, typed: "") }),
        ]
        for (what, no, act) in rows {
            let rig = await opened()
            await act(rig)
            let asked = rig.tool.asked.count, panel = rig.session.panel, heard = try begin(ProcessLabScriptSeat(rig.session))
            XCTAssertEqual(heard.ends, [no], what)
            XCTAssertEqual(rig.tool.asked.count, asked, what)
            XCTAssertEqual(rig.tool.cancels.count, 0, what)
            XCTAssertEqual(rig.session.panel, panel, what)
        }
    }

    func testOfTwoScriptsTheSecondIsRefusedAndEachHasItsOwnResults() async throws {
        let (rig, model, one) = lab(), two = ProcessLabScriptRunner.live(model)
        await rig.open()
        XCTAssertNil(one.start("print(search.first({value = 5})) print(search.count())"))
        await until("it searches") { rig.tool.open.count == 1 }
        XCTAssertTrue(one.isSearching)
        XCTAssertNil(two.start("print(search.first({value = 6}))"))
        await end(two)
        XCTAssertEqual(lines(two), ["nil\tA search is running in Process Lab."])
        XCTAssertFalse(two.isSearching)
        await rig.answer(.success(.started))
        await rig.say(.done(found: 3, set: 1))
        await end(one)
        XCTAssertEqual(lines(one), ["3", "3"])
        XCTAssertEqual(drops(rig.tool), [1])
        // Two runs, one after the other: two sets, and the first one is gone.
        await rig.answer(.success(.forgotten))
        XCTAssertNil(one.start("print(search.first({value = 5}))"))
        await until("it searches") { rig.tool.open.count == 1 }
        await rig.answer(.success(.started))
        await rig.say(.done(found: 1, set: 2))
        await end(one)
        XCTAssertEqual(firsts(rig.tool), [1, 2])
        XCTAssertEqual(drops(rig.tool), [1, 2])
    }

    // MARK: numbers (B2, C2)

    func testANumberThatMadeNoSetIsUsed() async throws {
        let rig = await opened(), seat = ProcessLabScriptSeat(rig.session)
        let early = try begin(seat, isFirst: false)
        XCTAssertEqual(early.ends, ["refused"], "there is nothing to go on with")
        for (no, words) in [(MemoryNo.busy, "crowded"), (.tooManySets, "crowded"), (.scan(.badRule), "refused"), (.unreadable, "refused"), (.scan(.alreadyScanning), "busy(ProsperApp.ProcessLabScriptSearchNot.Work.search)")] {
            let heard = try begin(seat)
            await rig.answer(.failure(no))
            XCTAssertEqual(heard.ends, [words], "\(no)")
            XCTAssertEqual(busy(rig), [nil], "\(no)")
        }
        seat.drop()
        XCTAssertEqual(firsts(rig.tool), [1, 2, 3, 4, 5])
        XCTAssertEqual(drops(rig.tool), [], "there was none")
        // The tab takes the next one, and so does the script; a refused next one leaves the set.
        await rig.search(2, set: 6)
        _ = try begin(seat)
        await rig.answer(.success(.started))
        await rig.say(.done(found: 1, set: 7))
        _ = try begin(seat, isFirst: false)
        await rig.answer(.failure(.scan(.badRule)))
        _ = try begin(seat, isFirst: false)
        XCTAssertEqual(rig.tool.asked.last, .next(try five(), set: 7))
    }

    func testAClosedTabGoesBeforeASearchOfAScript() async throws {
        let rig = await opened(), a = rig.session.shown
        await rig.search(3)
        rig.session.newTab()
        rig.session.close(tab: a)
        XCTAssertEqual(drops(rig.tool), [])
        _ = try begin(ProcessLabScriptSeat(rig.session))
        XCTAssertEqual(rig.tool.asked.suffix(2), [.drop(set: 1), .first(try five(), set: 2, isSmall: true)], "the room is made first")
        XCTAssertTrue(rig.session.closed == nil)
    }

    // MARK: each ends once (B4, S6)

    func testEachBeginEndsOnce() async throws {
        let over = MemoryNews.over(MemoryOver(.ended, "It ended."))
        let ends: [(String, String, Bool, (Rig) async -> Void)] = [
            ("found", "2", true, { await $0.say(.done(found: 2, set: 1)) }),
            ("cancelled", "cancelled", true, { await $0.say(.stopped(.cancelled, set: 1)) }),
            ("no regions", "unreadable", true, { await $0.say(.stopped(.noRegions, set: 1)) }),
            ("too many", "tooMany(limit: 7)", true, { await $0.say(.stopped(.results(limit: 7), set: 1)) }),
            ("memory", "full(ProsperApp.ProcessLabScriptSearchNot.Room.memory, found: nil)", true, { await $0.say(.stopped(.memory(limit: 1), set: 1)) }),
            ("disk", "full(ProsperApp.ProcessLabScriptSearchNot.Room.disk, found: nil)", true, { await $0.say(.stopped(.disk(limit: 1), set: 1)) }),
            ("free space", "full(ProsperApp.ProcessLabScriptSearchNot.Room.freeSpace, found: nil)", true, { await $0.say(.stopped(.freeSpace(mustStay: 1), set: 1)) }),
            ("a file", "noFile", true, { await $0.say(.stopped(.someFile, words: "The disk of Search 2.", set: 1)) }),
            ("what no script knows", "refused", true, { await $0.say(.stopped(.baseGone, set: 1)) }),
            ("the target", "gone", true, { await $0.say(.stopped(.targetGone, set: 1)) }),
            ("the program ends", "gone", false, { await $0.say(over) }),
            ("another program", "gone", false, { await $0.open(Rig.program(8)) }),
            ("the lab closes", "gone", false, { $0.session.close() }),
            ("the tool is not to be trusted", "gone", false, { await $0.say(.done(found: 1, set: 99)) }),
        ]
        for isFirst in [true, false] {
            for hasStarted in [true, false] {
                for (what, word, needsStart, end) in ends where hasStarted || !needsStart {
                    let what = "\(what), first \(isFirst), started \(hasStarted)", rig = await opened(), old = rig.tool
                    let seat = isFirst ? ProcessLabScriptSeat(rig.session) : try await found(3, rig), heard = try begin(seat, isFirst: isFirst)
                    if hasStarted { await rig.answer(.success(.started)) }
                    await end(rig)
                    XCTAssertEqual(heard.ends, [word], what)
                    XCTAssertFalse(rig.session.isSearching, what)
                    XCTAssertEqual(busy(rig), [nil], what)
                    for news in [MemoryNews.done(found: 9, set: 1), .stopped(.cancelled, set: 1)] { await rig.say(news, old) }
                    XCTAssertEqual(heard.ends, [word], "late: \(what)")
                    // One the run takes for no beginning is dropped here; all others when the run drops them. Never in another tool.
                    seat.drop()
                    XCTAssertEqual(drops(old), needsStart ? [1] : [], what)
                    if rig.tool !== old { XCTAssertEqual(rig.tool.asked.count, 0, what) }
                }
            }
        }
        // After the end of the tool, and without a window.
        let rig = await opened(), seat = ProcessLabScriptSeat(rig.session)
        rig.session.close()
        let closed = try begin(seat), nobody = try begin(ProcessLabScriptSeat(nil))
        XCTAssertEqual(closed.ends + nobody.ends, ["gone", "gone"])
        // Open Again.
        let again = await opened(), last = try begin(ProcessLabScriptSeat(again.session))
        await again.say(over)
        again.session.programs([Rig.program(9, start: 20)])
        again.session.openItAgain()
        await again.say(.opened)
        XCTAssertEqual(last.ends, ["gone"])
        let new = ProcessLabScriptSeat(again.session)
        _ = try begin(new)
        XCTAssertEqual(firsts(again.tool), [1], "the numbers begin anew")
        let second = try begin(new)
        XCTAssertEqual(second.ends, ["busy(ProsperApp.ProcessLabScriptSearchNot.Work.own)"])
    }

    func testTheLimitsOfScriptsReachTheScriptInItsWords() async {
        for (stop, line) in [(ScanStop.disk(limit: 5_000_000_000), "nil\tThe results need more room on the disk than scripts may use. Look for something rarer, or in a smaller part of memory."),
                             (.memory(limit: 128 << 20), "nil\tThe results need more memory than scripts may use. Look for something rarer, or in a smaller part of memory.")] {
            let (rig, model, runner) = lab()
            defer { withExtendedLifetime(model) {} }
            await rig.open()
            XCTAssertNil(runner.start("print(search.first({value = 5}))"))
            await until("it searches") { rig.tool.open.count == 1 }
            await rig.answer(.success(.started))
            await rig.say(.stopped(stop, set: 1))
            await end(runner)
            XCTAssertEqual(lines(runner), [line])
            XCTAssertEqual(drops(rig.tool), [1])
        }
    }

    // MARK: Stop (B5, B6, S2)

    func testStopCancelsAtOnceAndTheTabsWaitForTheWordOfTheTool() async throws {
        for hasStarted in [true, false] {
            let rig = await opened(), seat = ProcessLabScriptSeat(rig.session), heard = try begin(seat)
            if hasStarted { await rig.answer(.success(.started)) }
            seat.cancel()
            seat.drop()
            XCTAssertEqual(rig.tool.cancels, [1])
            XCTAssertEqual(drops(rig.tool), [1])
            if !hasStarted { await rig.answer(.success(.started)) }
            await rig.answer(.success(.forgotten))
            XCTAssertEqual(busy(rig), [Self.grey])
            XCTAssertEqual(heard.ends, [])
            // First Search of the person does nothing.
            rig.session.send(.value("5"))
            let asked = rig.tool.asked.count
            rig.session.send(.search)
            rig.session.send(.enter)
            XCTAssertEqual(rig.tool.asked.count, asked)
            await rig.say(.stopped(.cancelled, set: 1))
            XCTAssertEqual(busy(rig), [nil])
            XCTAssertEqual(heard.ends, ["cancelled"])
            seat.cancel()
            XCTAssertEqual(rig.tool.cancels, [1], "nothing runs")
        }
    }

    func testALateEndOfAStoppedRunDoesNotMeetTheNextRun() async {
        let (rig, model, runner) = lab()
        defer { withExtendedLifetime(model) {} }
        await rig.open()
        XCTAssertNil(runner.start("search.first({value = 5}) print('after')"))
        await until("it searches") { rig.tool.open.count == 1 }
        await rig.answer(.success(.started))
        runner.stop()
        XCTAssertEqual(rig.tool.cancels, [1], "in the same call")
        await end(runner)
        // Again at once: refused until the old one has ended, and then in a set of its own.
        XCTAssertNil(runner.start("local n repeat n = search.first({value = 5}) wait(1) until n print(n, search.count()) print(#search.results())"))
        await settle()
        XCTAssertEqual(firsts(rig.tool), [1])
        await rig.say(.stopped(.cancelled, set: 1))
        await until("the new one searches") { firsts(rig.tool) == [1, 2] }
        await rig.answer(.success(.forgotten))
        await rig.say(.done(found: 9, set: 1))
        await rig.answer(.success(.started))
        await rig.say(.stopped(.cancelled, set: 1))
        await rig.say(.done(found: 2, set: 2))
        await until("the rows") { rig.tool.open.count == 1 }
        XCTAssertEqual(rig.tool.asked.last, .rows(from: 0, count: 2, base: 0, set: 2))
        XCTAssertEqual(drops(rig.tool), [1])
        await rig.answer(Rig.rows(0..<2))
        await end(runner)
        XCTAssertEqual(lines(runner), ["2\t2", "2"])
        XCTAssertEqual(drops(rig.tool), [1, 2])
    }

    func testADropIsAskedAgainUntilItWasHeardOrTheToolIsGone() async throws {
        let rig = await opened()
        try await found(3, rig).drop()
        for times in 2...3 {
            await rig.answer(.failure(.busy))
            await until("asked again") { drops(rig.tool).count == times }
            guard drops(rig.tool).count == times else { return }
        }
        await rig.answer(.success(.forgotten))
        XCTAssertEqual(drops(rig.tool), [1, 1, 1])
        XCTAssertEqual(rig.session.state, .open)
        // The tool goes while it waits to ask again.
        let other = await opened(), old = other.tool
        try await found(3, other).drop()
        await other.answer(.failure(.busy))
        await other.open(Rig.program(8))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(drops(old), [1])
        XCTAssertEqual(other.tool.asked.count, 0, "nothing of the old tool is dropped in the new one")
        // Any other no: the two count differently.
        let wrong = await opened()
        try await found(3, wrong).drop()
        await wrong.answer(.failure(.setGone))
        XCTAssertEqual(wrong.session.state, .over)
    }

    // MARK: the questions come back (S1)

    func testAQuestionComesBackWithTheEndOfTheToolAlsoWhenItNeverAnswers() async throws {
        for end in [{ (rig: Rig) in await rig.say(.over(MemoryOver(.ended, "It ended."))) }, { $0.session.close() }, { await $0.open(Rig.program(8)) }] {
            let rig = await opened(), seat = try await found(3, rig), old = rig.tool
            let rows = Task { self.words(await seat.rows(from: 0, most: 3)) }, back = Task { self.words(await seat.stepBack()) }
            await until("both") { old.open.count == 2 }
            await end(rig)
            let (one, two) = (await rows.value, await back.value)
            XCTAssertEqual([one, two], ["gone", "gone"])
            // Late answers go nowhere.
            await rig.answer(Rig.rows(0..<3), old)
            await rig.answer(.success(.undone(found: 1)), old)
            XCTAssertEqual(rig.tool.asked.count, rig.tool === old ? 3 : 0)
        }
        let rig = await opened(), seat = try await found(3, rig)
        for (no, word) in [(MemoryNo.unreadable, "unreadable"), (.file, "noFile"), (.setGone, "refused"), (.over, "gone")] {
            let rows = Task { self.words(await seat.rows(from: 0, most: 3)) }
            await until("the question") { rig.tool.open.count == 1 }
            await rig.answer(.failure(no))
            let said = await rows.value
            XCTAssertEqual(said, word, "\(no)")
        }
    }

    func testAStoppedScriptWithOpenRowsHoldsUpNoOtherScript() async {
        for hasAnswer in [true, false] {
            let (rig, model, one) = lab(), two = ProcessLabScriptRunner.live(model)
            await rig.open()
            XCTAssertNil(one.start("search.first({value = 5}) search.results()"))
            await until("it searches") { rig.tool.open.count == 1 }
            await rig.answer(.success(.started))
            await rig.say(.done(found: 3, set: 1))
            await until("the rows") { rig.tool.open.count == 1 }
            one.stop()
            await end(one)
            let old = rig.tool
            XCTAssertEqual(drops(old), [1])
            if hasAnswer {
                XCTAssertNil(two.start("print(read(0x1000, 'uint8'))"))
                await settle()
                XCTAssertEqual(old.open.count, 2, "the place is taken: the rows and the drop")
                await rig.answer(Rig.rows(0..<3))
                await rig.answer(.success(.forgotten))
            } else {
                // The tool goes without an answer, and the same desk serves the scripts on the next program.
                await rig.open(Rig.program(8))
                XCTAssertNil(two.start("print(read(0x1000, 'uint8'))"))
            }
            await until("the question of the other") { rig.tool.open.count == 1 }
            await rig.answer(.success(.values([[9]])))
            await end(two)
            XCTAssertEqual(lines(two), ["9"])
        }
    }

    // MARK: the pause (B3, S4)

    private func kinds(_ rig: Rig) -> [String] { rig.tool.asked.map { switch $0 { case .pause: "pause"; case .goOn: "go on"; case .first, .next: "search"; case .drop: "drop"; default: "other" } } }

    func testTheProgramGoesOnAgainAtEachEnd() async throws {
        func pausing() async -> Rig {
            let rig = await opened()
            await rig.say(.mayChange(.yes))
            rig.session.pause.whileSearching = true
            return rig
        }
        let ends: [(String, String, (Rig, ProcessLabScriptSeat) async -> Void)] = [
            ("found", "3", { rig, _ in await rig.answer(.success(.started)); await rig.say(.done(found: 3, set: 1)) }),
            ("full", "full(ProsperApp.ProcessLabScriptSearchNot.Room.disk, found: nil)", { rig, _ in await rig.answer(.success(.started)); await rig.say(.stopped(.disk(limit: 1), set: 1)) }),
            ("refused", "crowded", { rig, _ in await rig.answer(.failure(.busy)) }),
            ("Stop", "cancelled", { rig, seat in await rig.answer(.success(.started)); seat.cancel(); await rig.say(.stopped(.cancelled, set: 1)) }),
        ]
        for (what, word, end) in ends {
            let rig = await pausing(), seat = ProcessLabScriptSeat(rig.session), heard = try begin(seat)
            XCTAssertEqual(kinds(rig), ["pause"], what)
            XCTAssertEqual(busy(rig), [Self.grey], "\(what): from the beginning")
            XCTAssertTrue(rig.session.isSearching, what)
            await rig.answer(.success(.paused(true)))
            XCTAssertEqual(kinds(rig), ["pause", "search"], what)
            XCTAssertEqual(busy(rig), [Self.grey], what)
            await end(rig, seat)
            XCTAssertEqual(heard.ends, [word], what)
            XCTAssertEqual(kinds(rig), ["pause", "search", "go on"], what)
            await rig.answer(.success(.paused(false)))
            XCTAssertFalse(rig.session.pause.isPaused, what)
        }
        // Stop before it stands still: there is no search, and it goes on.
        let rig = await pausing(), seat = ProcessLabScriptSeat(rig.session), heard = try begin(seat)
        seat.cancel()
        seat.drop()
        XCTAssertEqual(heard.ends, ["cancelled"])
        XCTAssertEqual(busy(rig), [nil])
        await rig.answer(.success(.paused(true)))
        XCTAssertEqual(kinds(rig), ["pause", "go on"])
        XCTAssertEqual(rig.tool.cancels.count, 0)
        // It cannot be paused, or the right for it goes, or the program.
        for (word, end) in [("cannotPause", { (rig: Rig) in await rig.answer(.failure(.neverPaused)) }), ("crowded", { await $0.answer(.failure(.busy)) }), ("cannotPause", { await $0.say(.mayChange(.takenBack)) }), ("gone", { $0.session.close() })] {
            let rig = await pausing(), heard = try begin(ProcessLabScriptSeat(rig.session))
            await end(rig)
            XCTAssertEqual(heard.ends, [word])
            XCTAssertFalse(kinds(rig).contains("search"), word)
            XCTAssertFalse(rig.session.isSearching, word)
            XCTAssertEqual(busy(rig), [nil], word)
        }
    }

    // MARK: the window Scripts (B8)

    func testTheWindowSaysThatAScriptSearches() async throws {
        let (rig, model, _) = lab(), scripts = ProcessLabScripts.live(model, folder: .init(url: tempDir().appendingPathComponent("Scripts")))
        defer { scripts.close(); withExtendedLifetime(model) {} }
        await rig.open()
        scripts.add()
        let item = try XCTUnwrap(scripts.chosen)
        item.text.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "print(search.first({value = 5}))")
        scripts.run()
        await until("the search") { rig.tool.open.count == 1 }
        XCTAssertEqual(item.words, "Searching")
        XCTAssertTrue(ProcessLabScriptsList.sign(item).words?.hasPrefix("Searching") == true)
        await rig.answer(.success(.started))
        scripts.stop()
        XCTAssertEqual(item.words, "Stopping\u{2026}")
        await until("the end") { !item.state.isActive }
        XCTAssertEqual(item.words, "Stopped")
        XCTAssertEqual(rig.tool.cancels, [1])
    }

    // MARK: the real codec and the real sets

    /// The tool without its process: each call goes over the wire's bytes and back to the work that the tool does.
    private final class RealTool: MemoryTool, @unchecked Sendable {     // `work` is set once, before any question
        private let queue = DispatchQueue(label: "real tool")
        private(set) var work: LabWork?
        private let news: @Sendable (MemoryNews) -> Void

        init(_ folder: URL, _ news: @escaping @Sendable (MemoryNews) -> Void) throws {
            self.news = news
            var calls = MachCalls()
            let one = TargetIdentity(pid: 4711, version: 1), entry = MapEntry(start: 0x10000, size: 0x20000)
            calls.identity = { _ in one }
            calls.pageSize = { _ in 0x4000 }
            calls.region = { _, address, _ in address < entry.start + entry.size ? (KERN_SUCCESS, entry) : (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            calls.read = { _, address, buffer in
                guard address >= entry.start, address + UInt64(buffer.count) <= entry.start + entry.size else { return (KERN_INVALID_ADDRESS, 0) }
                for index in buffer.indices { buffer[index] = 5 }
                return (KERN_SUCCESS, UInt64(buffer.count))
            }
            work = LabWork(try MachReader(port: 0, expecting: one, calls: calls), settings: ScanSettings(folder: folder, workers: 1, freeSpace: { 1 << 50 })) { told in
                guard let told, case .news(let same)? = Self.sent(.news(told)) else { return }
                news(MemoryNews(.news(same)))
            }
        }
        private static func sent(_ message: LabMessage) -> LabMessage? {
            var decoder = LabDecoder(longest: LabWire.longestReply)
            decoder.push(LabWire.frame(message))
            return try? decoder.next()
        }
        func start() { news(.opened) }
        func stop() {}
        func cancel(set: Int?) { work?.cancel(set: UInt32(set ?? 0)) }
        func ask(_ question: MemoryAsk, _ answer: @escaping @Sendable (Result<MemoryAnswer, MemoryNo>) -> Void) {
            queue.async { [self] in
                guard let call = try? LabCall.of(question), case .call(_, let same)? = Self.sent(.call(1, call)), let reply = try? work?.answer(same),
                      case .reply(_, let back)? = Self.sent(.reply(1, reply)) else { return answer(.failure(.over)) }
                answer(MemoryAnswer.of(.success(back)))
            }
        }
    }

    func testAScriptSearchesWithTheRealCodecAndTheRealSets() async throws {
        let folder = tempDir()
        var tool: RealTool?
        let front = ProcessLabFront(pid: { nil }, watch: { _ in NSObject() }, now: { 0 }, taps: { [] })
        let session = ProcessLabSession(locale: Locale(identifier: "en_US"), clock: ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() }), front: front) { _, news in
            tool = try? RealTool(folder, news)
            return tool
        }
        let model = ProcessLabModel(session: session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        session.open(Rig.program(7))
        await until("open") { session.state == .open }
        session.send(.value("84215045"))
        session.send(.search)
        await until("the person's search") { !session.isSearching }
        XCTAssertEqual(session.count, 32_768)
        let runner = ProcessLabScriptRunner.live(model), sets = try XCTUnwrap(tool?.work?.sets)
        XCTAssertNil(runner.start("""
            print(search.first({value = 84215045, to = 0x14000}))
            print(search.next({rule = 'same'}), search.undo(), search.count())
            local all = search.results(4095, 10)
            print(#all, hex(all[2].address), all[2].value)
            print(search.next({value = 1}), search.count())
            """))
        await end(runner)
        XCTAssertEqual(runner.state, .ended)
        XCTAssertEqual(lines(runner), ["4096", "4096\t4096\t4096", "2\t0x13FFC\t84215045", "0\t0"])
        await until("its set is gone") { sets[2] == nil }
        XCTAssertTrue(sets[1] != nil)
        XCTAssertEqual(session.count, 32_768)
        XCTAssertEqual(session.state, .open)
        XCTAssertNil(session.panel.busy)
        session.close()
    }

    private func settle() async { for _ in 0..<20 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }
}
