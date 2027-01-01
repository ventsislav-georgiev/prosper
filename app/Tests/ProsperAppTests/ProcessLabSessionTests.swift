import Combine
import Foundation
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3396: the session between the search panel and the memory tool, with a made-up tool and a made-up clock.
@MainActor
final class ProcessLabSessionTests: XCTestCase {
    private typealias Rig = LabSessionRig
    private func number(_ rig: LabSessionRig) -> Int? { if case .searching(let search) = rig.session.panel.phase { search.number } else { nil } }

    // MARK: the program

    func testOpeningSaysWhatIsAwaitedAndEndsTheToolBefore() async {
        let rig = Rig(), session = rig.session
        XCTAssertEqual(session.panel.phase, .noProgram)
        session.open(Rig.program(7, name: "Sh\u{202E}op"))
        XCTAssertEqual(session.state, .opening)
        XCTAssertEqual(session.status, "Prosper asks you whether it may read \u{201C}Sh op\u{201D}. After your yes, macOS may ask too.")
        XCTAssertEqual(session.panel.phase, .noProgram, "no search before it is open")
        XCTAssertEqual(rig.tool.said, ["start"])
        await rig.say(.opened)
        XCTAssertEqual(session.state, .open)
        XCTAssertEqual(session.panel.phase, .before)
        XCTAssertNil(session.status)
        await rig.search(3)
        session.show(0..<3)
        await rig.answer(Rig.rows(0..<3))
        XCTAssertEqual(session.hits.count, 3)

        session.open(Rig.program(8))
        XCTAssertEqual(rig.tools.map(\.said), [["start", "stop"], ["start"]])
        XCTAssertEqual(session.hits, [], "the hits of the one before go at once")
        XCTAssertEqual(session.count, 0)
        XCTAssertFalse(session.isOld)
        XCTAssertEqual(session.program?.id.pid, 8)
    }

    func testEachEndOfTheOpening() async {
        let rows: [(MemoryOver.Kind, ProcessLabSession.State, ScanPanel.Phase)] = [
            (.ended, .over, .programEnded), (.lost, .over, .programRefused), (.refused, .over, .programRefused), (.broken, .over, .programRefused),
            (.cancelled, .none, .noProgram), (.stopped, .none, .noProgram),
        ]
        XCTAssertEqual(rows.count, MemoryOver.Kind.allCases.count)
        for (kind, state, phase) in rows {
            let rig = Rig()
            rig.session.open(Rig.program(7))
            rig.session.cancelOpening()
            XCTAssertEqual(rig.tool.said, ["start", "cancel"])
            await rig.say(.over(MemoryOver(kind, "Why.")))
            XCTAssertEqual(rig.session.state, state, "\(kind)")
            XCTAssertEqual(rig.session.panel.phase, phase, "\(kind)")
            XCTAssertEqual(rig.session.status, "Why.", "\(kind)")
            await rig.say(.opened)
            XCTAssertEqual(rig.session.state, state, "\(kind): nothing after the last word")
        }
        let rig = Rig()
        rig.isThere = false
        rig.session.open(Rig.program(7))
        XCTAssertEqual(rig.session.status, ProcessLabSession.notTheChosen)
        XCTAssertEqual(rig.session.panel.phase, .programEnded)
    }

    func testNothingOfAnOlderToolCounts() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        session.send(.value("5"))
        session.send(.search)
        let old = rig.tool
        await rig.open(Rig.program(8))
        await rig.answer(.success(.started), old)
        await rig.say(.done(found: 4), old)
        XCTAssertEqual(session.panel.phase, .before)
        await rig.say(.over(MemoryOver(.broken, "No.")), old)
        XCTAssertEqual(session.state, .open)
        XCTAssertNil(session.status)
        session.close()
        XCTAssertEqual(rig.tool.said, ["start", "stop"])
        await rig.say(.opened)
        XCTAssertEqual(session.state, .none)
        XCTAssertEqual(session.panel.phase, .noProgram)
    }

    /// Dropped before its last word, one that hangs would not be ended.
    func testAToolIsHeldUntilItHasEnded() async {
        let news = Shared<(@Sendable (MemoryNews) -> Void)?>(nil)
        final class Held { weak var tool: LabMadeUpTool? }
        let held = Held()
        let session = ProcessLabSession(locale: Locale(identifier: "en_US")) { _, say in
            let made = LabMadeUpTool(say)
            (news.value, held.tool) = (say, made)
            return made
        }
        session.open(Rig.program(7))
        session.close()
        XCTAssertTrue(held.tool != nil)
        news.value?(.over(MemoryOver(.stopped, "")))
        await Rig().settle()
        XCTAssertTrue(held.tool == nil)
    }

    // MARK: whether it may be changed (#3418)

    func testChangingIsAskedForShownAndTakenBack() async {
        let rig = Rig(), session = rig.session
        XCTAssertNil(ProcessLabChanging(session), "no program")
        session.pressChanging()
        await rig.open()
        XCTAssertEqual(session.changing, .no)
        XCTAssertEqual(rig.tool.asked, [], "nothing asks by itself")
        XCTAssertEqual(ProcessLabChanging(session)?.title, "Allow Changing\u{2026}")

        session.pressChanging()
        session.pressChanging()
        XCTAssertEqual(rig.tool.asked, [.askToChange], "one question")
        await rig.answer(.success(.asking))
        XCTAssertEqual(session.changing, .asking)
        XCTAssertEqual(ProcessLabChanging(session)?.isOn, false)
        XCTAssertEqual(ProcessLabChanging(session)?.title, "Waiting for Your Answer")
        await rig.say(.mayChange(.no))
        XCTAssertEqual(session.changing, .no)
        XCTAssertEqual(session.state, .open)
        XCTAssertEqual(session.status, ProcessLabSession.onlyReading)
        XCTAssertEqual(rig.tool.asked.count, 1, "only the next press asks again")

        session.pressChanging()
        await rig.answer(.success(.asking))
        await rig.say(.mayChange(.yes))
        XCTAssertEqual(session.changing, .yes)
        XCTAssertNil(session.status)
        XCTAssertEqual(ProcessLabChanging(session)?.title, "Stop Changing")
        XCTAssertEqual(ProcessLabChanging(session)?.isAllowed, true)
        session.pressChanging()
        session.pressChanging()
        XCTAssertEqual(rig.tool.asked, [.askToChange, .askToChange, .takeBack])
        XCTAssertEqual(session.changing, .stopping)
        XCTAssertEqual(session.status, "If macOS still asks for your password, press Cancel.")
        await rig.answer(.success(.takenBack))
        await rig.say(.mayChange(.takenBack))
        XCTAssertEqual(session.changing, .no)
        XCTAssertEqual(session.status, ProcessLabSession.stillAsks, "macOS' question can stand longer than the stop takes")
        session.send(.value("5"))
        XCTAssertNotEqual(session.status, ProcessLabSession.stillAsks, "until something else is done")
        XCTAssertEqual(rig.tool.said, ["start"], "it is read on")
    }

    func testTheYesIsForgottenWithTheProgram() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        await rig.say(.mayChange(.yes))
        XCTAssertEqual(session.changing, .yes, "both allowed at once")
        let old = rig.tool
        session.open(Rig.program(8))
        XCTAssertEqual(session.changing, .no)
        await rig.say(.mayChange(.yes), old)
        await rig.say(.opened)
        XCTAssertEqual(session.changing, .no, "the yes was for the one before")
        await rig.say(.mayChange(.yes))
        await rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        XCTAssertEqual(session.changing, .no)
        XCTAssertNil(ProcessLabChanging(session))
    }

    func testARefusedPressSaysWhy() async {
        let asks: [(MemoryNo, ProcessLabSession.Changing)] = [(.busy, .no), (.notOpen, .no), (.mayChangeAlready, .yes), (.alreadyAsking, .asking)]
        for (no, want) in asks {
            let rig = Rig()
            await rig.open()
            rig.session.pressChanging()
            await rig.answer(.failure(no))
            XCTAssertEqual(rig.session.changing, want, "\(no)")
            if want == .no { XCTAssertEqual(rig.session.status, no.words, "\(no)") }
        }
        for (no, want) in [(MemoryNo.busy, ProcessLabSession.Changing.yes), (.noQuestion, .no)] {
            let rig = Rig()
            await rig.open()
            await rig.say(.mayChange(.yes))
            rig.session.pressChanging()
            await rig.answer(.failure(no))
            XCTAssertEqual(rig.session.changing, want, "\(no)")
        }
    }

    // MARK: the map of pointers

    /// #3467
    func testAMapIsMadeToldAndCancelled() async {
        let rig = Rig(), session = rig.session, now = MemoryMapProgress(done: 1, all: 4, pointers: 2)
        session.makeMap()
        XCTAssertEqual(rig.tools.count, 0, "no program is open")
        await rig.open()
        let wish = MemoryMapWish(step: 4, mappedFiles: true)
        session.makeMap(wish)
        XCTAssertEqual(rig.tool.asked, [.makeMap(wish)])
        XCTAssertEqual(session.pointersMap, .running(nil))
        await rig.answer(.success(.started))
        await rig.say(.mapProgress(now))
        XCTAssertEqual(session.pointersMap, .running(now))
        session.makeMap()
        XCTAssertEqual(rig.tool.asked.count, 1, "one at a time")
        session.send(.value("5"))
        session.send(.search)
        XCTAssertEqual(rig.tool.asked.count, 1, "no search beside it")
        XCTAssertEqual(session.words, MemoryNo.mapRuns.words)
        if case .searching = session.panel.phase { XCTFail("the panel searches") }
        XCTAssertEqual(rig.tool.said, ["start"])
        session.cancelMap()
        XCTAssertEqual(rig.tool.said, ["start", "cancel"])
        await rig.say(.mapStopped(words: nil))
        XCTAssertEqual(session.pointersMap, .none)
        session.cancelMap()
        XCTAssertEqual(rig.tool.said.count, 2, "nothing to cancel")
        await rig.say(.mapProgress(now))
        XCTAssertEqual(session.pointersMap, .none, "late news")
    }

    func testAMapThatIsThereStaysAfterARefusalAndGoesWithTheProgram() async {
        let rig = Rig(), session = rig.session, made = MemoryMapMade(pointers: 1, size: 1 << 20, hasGaps: false, hasLoaded: true)
        await rig.open()
        session.makeMap()
        await rig.answer(.failure(.busy))
        XCTAssertEqual(session.pointersMap, .failed(MemoryNo.busy.words ?? ""))
        session.makeMap()
        await rig.answer(.success(.started))
        await rig.say(.mapStopped(words: "The disk."))
        XCTAssertEqual(session.pointersMap, .failed("The disk."))
        session.makeMap()
        await rig.answer(.success(.started))
        await rig.say(.mapMade(made))
        XCTAssertEqual(session.pointersMap, .there(made))
        session.makeMap()
        await rig.answer(.failure(.scan(.alreadyScanning)))
        XCTAssertEqual(session.pointersMap, .there(made))
        XCTAssertEqual(session.words, ProcessLabSession.searchRuns)
        session.send(.value("5"))
        session.send(.search)
        let asked = rig.tool.asked.count
        session.makeMap()
        XCTAssertEqual(rig.tool.asked.count, asked, "a search runs")
        XCTAssertEqual(session.pointersMap, .there(made))
        let old = rig.tool
        session.close()
        XCTAssertEqual(session.pointersMap, .none)
        await rig.say(.mapMade(made), old)
        XCTAssertEqual(session.pointersMap, .none, "of a tool that was left")
    }

    // MARK: the paths in it

    /// #3478: a program with a map.
    private func mapped() async -> Rig {
        let rig = Rig()
        await rig.open()
        rig.session.makeMap()
        await rig.answer(.success(.started))
        await rig.say(.mapMade(MemoryMapMade(pointers: 1, size: 1 << 20, hasGaps: false, hasLoaded: false)))
        return rig
    }

    /// Until the page that another task asks for is asked. A row behind it says so when it never is.
    private func asked(_ ask: MemoryAsk, of tool: LabMadeUpTool) async {
        for _ in 0..<100_000 where tool.asked.last != ask { await Task.yield() }
        XCTAssertEqual(tool.asked.last, ask)
    }

    /// #3514
    func testTheTextsOfTheNewestLookCountAndNothingRunsBesideIt() async throws {
        let rig = await mapped(), session = rig.session, tool = rig.tool, heard = Shared<[ProcessLabSession.TextsNews]>([])
        session.onTexts = { news in heard.change { $0.append(news) } }
        let first = try XCTUnwrap(session.findTexts(readOnlyToo: false, least: 5, typed: "a"))
        XCTAssertEqual(tool.asked.last, .findTexts(MemoryTextsWish(number: first, typed: "a")))
        await rig.answer(.success(.started))
        let second = try XCTUnwrap(session.findTexts(readOnlyToo: true, least: 6, typed: "ab"))
        XCTAssertEqual(tool.asked.last, .findTexts(MemoryTextsWish(number: second, filter: MemoryTextsWish.pages(readOnlyToo: true), least: 6, typed: "ab")))
        XCTAssertNotEqual(first, second)
        await rig.answer(.success(.started))
        await rig.say(.textsProgress(MemoryTextsProgress(number: first, done: 1, all: 2, texts: 0)))
        await rig.say(.textsFound(MemoryTextsFound(number: first, count: 0, end: .cancelled)))
        XCTAssertEqual(heard.value, [], "of an older look")
        let asked = tool.asked.count
        session.makeMap()
        XCTAssertEqual(session.words, MemoryNo.textsRun.words)
        session.findPaths(to: 1)
        XCTAssertEqual(tool.asked.count, asked, "one long job at a time")
        let now = MemoryTextsProgress(number: second, done: 1, all: 2, texts: 1), found = MemoryTextsFound(number: second, count: 2, end: .done)
        await rig.say(.textsProgress(now))
        await rig.say(.textsFound(found))
        await rig.say(.textsProgress(now))
        XCTAssertEqual(heard.value, [.progress(now), .found(found)])

        session.stopTexts(keeps: true)
        XCTAssertEqual(tool.asked.count, asked, "nothing runs")
        let page = MemoryTextsPage(number: second, count: 2, rows: [])
        async let shown = session.texts(second, from: 0, count: 5)
        await self.asked(.texts(number: second, from: 0, count: 5), of: tool)
        await rig.answer(.success(.texts(page)))
        let got = await shown
        XCTAssertTrue(got == .success(page))
        // A page of a look that is no longer the last.
        async let old = session.texts(second, from: 1, count: 5)
        await self.asked(.texts(number: second, from: 1, count: 5), of: tool)
        let third = try XCTUnwrap(session.findTexts(readOnlyToo: false, least: 5, typed: ""))
        await rig.answer(.success(.texts(page)))
        let gone = await old
        XCTAssertTrue(gone == nil)
        await rig.answer(.failure(.scan(.alreadyScanning)))
        guard case .refused? = heard.value.last else { return XCTFail("not refused") }
        let fourth = try XCTUnwrap(session.findTexts(readOnlyToo: false, least: 5, typed: ""))
        XCTAssertGreaterThan(fourth, third)
        await rig.answer(.success(.started))
        let before = heard.value.count
        session.stopTexts(keeps: false)
        XCTAssertEqual(tool.asked.last, .stopTexts(keeps: false))
        await rig.answer(.success(.heard))
        await rig.say(.textsFound(MemoryTextsFound(number: fourth, count: 0, end: .cancelled)))
        XCTAssertEqual(heard.value.count, before, "nobody wants it any more")
        XCTAssertFalse(tool.said.contains("cancel"), "that would end other work too")
        session.close()
        XCTAssertTrue(session.findTexts(readOnlyToo: false, least: 5, typed: "") == nil)
    }

    /// #3530
    func testASearchOfThePersonEndsTheLookForTextsAndBeginsThen() async throws {
        var rig = Rig()
        var session: ProcessLabSession { rig.session }
        var tool: LabMadeUpTool { rig.tool }
        let heard = Shared<[ProcessLabSession.TextsNews]>([])
        func isSearching() -> Bool { if case .searching = session.panel.phase { true } else { false } }
        func isFirst(_ ask: MemoryAsk?) -> Bool { if case .first? = ask { true } else { false } }
        /// Of another program each time.
        func look() async throws -> UInt32 {
            rig = Rig()
            await rig.open()
            session.onTexts = { news in heard.change { $0.append(news) } }
            session.send(.value("5"))
            let number = try XCTUnwrap(session.findTexts(readOnlyToo: false, least: 5, typed: ""))
            await rig.answer(.success(.started))
            return number
        }

        let first = try await look(), found = MemoryTextsFound(number: first, count: 2, end: .cancelled)
        session.send(.search)
        XCTAssertEqual(tool.asked.last, .stopTexts(keeps: true))
        XCTAssertEqual(heard.value, [.gaveWay])
        XCTAssertTrue(isSearching())
        XCTAssertTrue(session.findTexts(readOnlyToo: false, least: 5, typed: "") == nil, "it waits for the search")
        await rig.answer(.success(.heard))
        XCTAssertFalse(tool.asked.contains(where: isFirst), "the look has not ended yet")
        await rig.say(.textsFound(found))
        XCTAssertTrue(isFirst(tool.asked.last))
        XCTAssertEqual(heard.value.last, .found(found))
        await rig.answer(.success(.started))
        await rig.say(.done(found: 0))
        XCTAssertFalse(isSearching())
        XCTAssertTrue(session.words == nil)

        // Cancelled before it began; the look ends all the same, and nothing begins then.
        let second = try await look()
        session.send(.search)
        session.send(.cancel)
        XCTAssertFalse(isSearching())
        await rig.answer(.success(.heard))
        await rig.say(.textsFound(MemoryTextsFound(number: second, count: 0, end: .cancelled)))
        XCTAssertFalse(tool.asked.contains(where: isFirst))

        // The window of the texts is closed meanwhile: the search is asked for behind that.
        _ = try await look()
        session.send(.search)
        session.stopTexts(keeps: false)
        XCTAssertEqual(tool.asked.suffix(2).first, .stopTexts(keeps: false))
        XCTAssertTrue(isFirst(tool.asked.last))

        // The program ends meanwhile.
        await rig.say(.over(MemoryOver(.ended, "It ended.")))
        XCTAssertFalse(isSearching())
    }

    func testPathsAreSearchedForAskedAboutAndShown() async {
        let rig = await mapped(), session = rig.session, tool = rig.tool, wish = MemoryPathsWish(target: 77), now = MemoryPathsProgress(addresses: 5, paths: 1, share: 9)
        let question = MemoryPathsAsk(number: 4, why: .paths, limit: 2, paths: 2), found = MemoryPathsFound(count: 3, end: .cancelled), page = MemoryPathsPage(count: 3, libraries: [], rows: [])
        let none = await session.paths(from: 0, count: 1, bytes: 1)
        XCTAssertTrue(none == nil)
        session.findPaths(to: 77)
        XCTAssertEqual(tool.asked.last, .findPaths(wish))
        XCTAssertEqual(session.pointerPaths, .running(nil))
        await rig.answer(.success(.started))
        await rig.say(.pathsProgress(now))
        XCTAssertEqual(session.pointerPaths, .running(now))
        let asked = tool.asked.count
        session.findPaths(to: 78)
        session.makeMap()
        XCTAssertEqual(session.words, MemoryNo.pathsRun.words)
        session.send(.value("5"))
        session.send(.search)
        XCTAssertEqual(tool.asked.count, asked, "one long job at a time")
        if case .searching = session.panel.phase { XCTFail("the panel searches") }

        session.answerPaths(goOn: true)
        XCTAssertEqual(tool.asked.count, asked, "nothing was asked")
        await rig.say(.pathsAsk(question))
        XCTAssertEqual(session.pointerPaths, .asks(question))
        await rig.say(.pathsProgress(now))
        XCTAssertEqual(session.pointerPaths, .asks(question), "from before the question")
        session.answerPaths(goOn: true)
        session.answerPaths(goOn: true)
        XCTAssertEqual(tool.asked.count, asked + 1, "once")
        XCTAssertEqual(tool.asked.last, .answerPaths(number: 4, goOn: true))
        await rig.answer(.failure(.busy))
        XCTAssertEqual(session.pointerPaths, .asks(question), "it was not heard")
        session.answerPaths(goOn: false)
        XCTAssertEqual(tool.asked.last, .answerPaths(number: 4, goOn: false))
        await rig.answer(.success(.heard))
        session.cancelPaths()
        XCTAssertEqual(tool.said.last, "cancel")
        await rig.say(.pathsFound(found))
        XCTAssertEqual(session.pointerPaths, .there(found))
        let said = tool.said.count
        session.cancelPaths()
        XCTAssertEqual(tool.said.count, said, "nothing to cancel")
        for late in [MemoryNews.pathsProgress(now), .pathsAsk(question), .pathsFound(MemoryPathsFound(count: 9, end: .done)), .pathsStopped(words: "Late.")] {
            await rig.say(late)
            XCTAssertEqual(session.pointerPaths, .there(found), "late words")
        }

        // A page, and one of a search that is no longer the last.
        async let first = session.paths(from: 1, count: 2, bytes: 4)
        await self.asked(.paths(from: 1, count: 2, bytes: 4), of: tool)
        await rig.answer(.success(.paths(page)))
        let shown = await first
        XCTAssertTrue(shown == .success(page))
        async let old = session.paths(from: 2, count: 2, bytes: 4)
        await self.asked(.paths(from: 2, count: 2, bytes: 4), of: tool)
        session.findPaths(to: 79)
        await rig.answer(.success(.paths(page)))
        await rig.answer(.success(.started))
        await rig.say(.pathsFound(found))
        let gone = await old
        XCTAssertTrue(gone == nil)
        XCTAssertEqual(session.pointerPaths, .there(found))
        session.close()
        XCTAssertEqual(session.pointerPaths, .none)
        await rig.say(.pathsFound(found), tool)
        XCTAssertEqual(session.pointerPaths, .none, "of a tool that was left")
    }

    func testARefusedSearchForPathsSaysWhyAndTakesNothingAway() async {
        let bare = Rig()
        bare.session.findPaths(to: 1)
        XCTAssertEqual(bare.tools.count, 0, "no program is open")
        await bare.open()
        bare.session.findPaths(to: 1)
        XCTAssertEqual(bare.session.pointerPaths, .failed(MemoryNo.noMap.words ?? ""))
        bare.session.makeMap()
        bare.session.findPaths(to: 1)
        XCTAssertEqual(bare.session.pointerPaths, .failed(MemoryNo.mapRuns.words ?? ""))
        XCTAssertEqual(bare.tool.asked.count, 1)

        let rig = await mapped(), session = rig.session, found = MemoryPathsFound(count: 3, end: .done)
        let wrong = SearchRig.settings { $0.depth = 0 }
        session.findPaths(to: 1, wrong)
        XCTAssertEqual(session.pointerPaths, .failed(wrong.faults.first.map { PointerSearchWords.fault($0) } ?? ""))
        session.findPaths(to: 1)
        await rig.answer(.success(.started))
        await rig.say(.pathsStopped(words: "The disk."))
        XCTAssertEqual(session.pointerPaths, .failed("The disk."))
        session.findPaths(to: 1)
        await rig.answer(.success(.started))
        await rig.say(.pathsFound(found))
        session.findPaths(to: 1)
        await rig.answer(.failure(.busy))
        XCTAssertEqual(session.pointerPaths, .there(found))
        XCTAssertEqual(session.words, MemoryNo.busy.words)
        session.send(.value("5"))
        session.send(.search)
        let asked = rig.tool.asked.count
        session.findPaths(to: 1)
        XCTAssertEqual(rig.tool.asked.count, asked, "a search runs")
        XCTAssertEqual(session.words, ProcessLabSession.searchRuns)
        XCTAssertEqual(session.pointerPaths, .there(found))
    }

    // MARK: orders and answers

    /// #3600: a number that was sent is used. After a no that made no set the next first search has a new one; else all stay with theirs.
    func testAFirstSearchThatWasRefusedGivesItsNumberUp() async {
        let rig = Rig(), session = rig.session
        func number() -> Int? {
            switch rig.tool.asked.last {
            case .first(_, let set, _)?, .next(_, let set)?, .undo(let set)?: set
            default: nil
            }
        }
        await rig.open()
        session.send(.value("5"))
        for want in [1, 2] {
            session.send(.search)
            XCTAssertEqual(number(), want)
            await rig.answer(.failure(.scan(.alreadyScanning)))
        }
        session.send(.search)
        XCTAssertEqual(number(), 3)
        await rig.answer(.success(.started))
        await rig.say(.done(found: 9, set: 3))
        session.send(.next)
        XCTAssertEqual(number(), 3)
        await rig.answer(.failure(.scan(.badRule)))
        session.send(.search)   // New Search
        session.send(.search)
        guard case .first(_, 3, _)? = rig.tool.asked.last else { return XCTFail("its set is there") }
        await rig.answer(.failure(.scan(.badRule)))

        // Another tool counts anew.
        session.close()
        await rig.open()
        session.send(.search)
        XCTAssertEqual(number(), 1)
    }

    func testEachOrderIsAskedOnceAndEachAnswerReachesThePanel() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        session.send(.value("5"))
        session.send(.search)
        guard case .first(let first, _, _)? = rig.tool.asked.last else { return XCTFail("\(rig.tool.asked.count) questions") }
        XCTAssertEqual([first.first, first.second], ["5", ""])
        XCTAssertEqual(first.step, 4)
        XCTAssertEqual(first.area, ScanArea())
        await rig.answer(.success(.started))
        await rig.say(.progress(done: 1, all: 4))
        guard case .searching(let search) = session.panel.phase else { return XCTFail("\(session.panel.phase)") }
        XCTAssertEqual(search.progress, .at(1, of: 4))
        await rig.say(.done(found: 9))
        XCTAssertEqual(session.panel.phase, .between)
        XCTAssertEqual(session.count, 9)

        session.send(.value("6"))
        session.send(.next)
        guard case .next(let next, _)? = rig.tool.asked.last else { return XCTFail("no next") }
        XCTAssertEqual(next.first, "6")
        await rig.answer(.success(.started))
        await rig.say(.done(found: 2))
        XCTAssertEqual(session.count, 2)
        session.send(.undo)
        XCTAssertEqual(rig.tool.asked.last, .undo())
        await rig.answer(.success(.undone(found: 9)))
        XCTAssertEqual(session.count, 9)
        XCTAssertEqual(session.state, .open)

        session.send(.next)
        await rig.answer(.success(.started))
        session.send(.cancel)
        XCTAssertEqual(rig.tool.said, ["start", "cancel"])
        await rig.say(.stopped(.cancelled))
        XCTAssertEqual(session.panel.phase, .between)
        XCTAssertEqual(session.count, 9, "the hits before it stay")
        await rig.say(.stopped(.someFile, words: "never: no search runs"))
        XCTAssertEqual(session.status?.hasPrefix("Search cancelled."), true)
        XCTAssertEqual(rig.tool.asked.count, 4, "no question for hits that nobody looks at")
    }

    func testARefusedSearchSaysWhy() async {
        for (no, want) in [(MemoryNo.scan(.badStep), "Prosper cannot look at these places. Nothing was kept."), (.otherKind, MemoryNo.otherKind.words), (.busy, MemoryNo.busy.words),
                           (.tooLong, MemoryNo.tooLong.words)] {
            let rig = Rig()
            await rig.open()
            rig.session.send(.value("5"))
            rig.session.send(.search)
            await rig.answer(.failure(no))
            XCTAssertEqual(rig.session.panel.phase, .before, "\(no)")
            XCTAssertEqual(rig.session.status, want, "\(no)")
            rig.session.send(.search)
            XCTAssertNotNil(number(rig), "\(no): another try")
        }
    }

    func testNothingLateOfAnEndedSearchReachesTheNext() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        session.send(.value("5"))
        session.send(.search)
        await rig.answer(.success(.started))
        session.send(.cancel)
        await rig.say(.stopped(.cancelled))
        await rig.say(.progress(done: 1, all: 2))
        await rig.say(.done(found: 7))
        XCTAssertEqual(session.panel.phase, .before)
        session.send(.search)
        // Said before the tool took the new one: not of it.
        await rig.say(.done(found: 7))
        await rig.say(.progress(done: 1, all: 2))
        guard case .searching(let search) = session.panel.phase else { return XCTFail("\(session.panel.phase)") }
        XCTAssertNil(search.progress)
        await rig.answer(.success(.started))
        await rig.say(.done(found: 3))
        XCTAssertEqual(session.count, 3)
    }

    func testAnUndoThatTheToolDidNotDoEndsAll() async {
        for answer in [LabMadeUpTool.Answer.failure(.nothingToUndo), .success(.undone(found: 8))] {
            let rig = Rig(), session = rig.session
            await rig.open()
            await rig.search(9)
            session.send(.next)
            await rig.answer(.success(.started))
            await rig.say(.done(found: 2))
            session.send(.undo)
            await rig.answer(answer)
            XCTAssertEqual(session.state, .over)
            XCTAssertEqual(session.count, 0)
            XCTAssertFalse(session.isOld)
            XCTAssertEqual(rig.tool.said, ["start", "stop"])
            XCTAssertEqual(session.status?.hasPrefix("Prosper lost track of this search"), true)
        }
    }

    func testNewSearchCanBeTakenBackForAWhile() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        await rig.search(3)
        session.show(0..<3)
        await rig.answer(Rig.rows(0..<3))
        XCTAssertEqual(rig.alarms.count, 0)
        session.send(.search)
        XCTAssertEqual(rig.alarms.map(\.seconds), [ProcessLabSession.takeBack])
        XCTAssertEqual(session.hits, [])
        XCTAssertEqual(rig.ticks.count, 0)
        session.send(.undo)
        XCTAssertEqual(rig.alarms.count, 0, "taken back")
        await rig.answer(Rig.rows(0..<3))
        XCTAssertEqual(session.hits.map(\.old), ["0", "1", "2"])
        session.send(.search)
        XCTAssertEqual(rig.alarms.count, 1)
        rig.alarms.first?.body()
        XCTAssertNil(session.panel.newSearch)
        XCTAssertEqual(rig.alarms.count, 0)
        session.send(.undo)
        XCTAssertEqual(session.count, 0, "too late")
        XCTAssertEqual(rig.tool.asked.last, .forget())
        await rig.answer(.success(.forgotten))
        XCTAssertEqual(rig.tool.said, ["start"])
        XCTAssertEqual(session.state, .open)
    }

    /// #3401: the tool does its calls in their order. So a forget is asked before the first search after it, or not at all.
    func testAForgetNeverMeetsTheHitsOfALaterSearch() async {
        func kinds(_ rig: LabSessionRig) -> [String] {
            rig.tool.asked.map { switch $0 { case .first: "first"; case .next: "next"; case .undo: "undo"; case .forget: "forget"; case .drop: "drop"; case .rows: "rows"; case .values: "values"; case .modulesStamp, .modules: "modules"; case .regions: "regions"; case .pause: "pause"; case .goOn: "go on"; case .makeMap: "map"; case .findPaths, .goOnPaths, .answerPaths, .paths, .checkPaths: "paths"; case .findTexts, .stopTexts, .texts: "texts"; case .askToChange, .takeBack, .change, .hold, .letGo: "change" } }
        }
        // The time runs out, and a new search starts before the answer.
        let rig = Rig()
        await rig.open()
        await rig.search(3)
        rig.session.send(.search)
        rig.alarms.first?.body()
        rig.session.send(.search)
        XCTAssertEqual(kinds(rig), ["first", "forget", "first"])
        await rig.answer(.success(.forgotten))
        await rig.answer(.success(.started))
        await rig.say(.done(found: 4))
        XCTAssertEqual(rig.session.count, 4)
        XCTAssertEqual(rig.session.state, .open)

        // It runs out during the new search: asked once that one has stopped, and never when it is done, which frees the hits.
        for (news, want) in [(MemoryNews.stopped(.cancelled), ["first", "first", "forget"]), (.done(found: 5), ["first", "first"])] {
            let rig = Rig()
            await rig.open()
            await rig.search(3)
            rig.session.send(.search)
            let alarm = rig.alarms.first
            rig.session.send(.search)
            await rig.answer(.success(.started))
            alarm?.body()
            rig.session.send(.cancel)
            XCTAssertEqual(kinds(rig), ["first", "first"], "not while a search runs")
            await rig.say(news)
            XCTAssertEqual(kinds(rig), want)
            XCTAssertEqual(rig.session.count, news == .done(found: 5) ? 5 : 0)
        }
    }

    /// Nothing on screen hangs on a forget, so a no changes nothing. An answer to something else is another matter.
    func testWhatAForgetIsAnswered() async {
        let rows: [(LabMadeUpTool.Answer, ProcessLabSession.State)] = [
            (.success(.forgotten), .open), (.failure(.scan(.alreadyScanning)), .open), (.failure(.busy), .open), (.failure(.over), .open), (.success(.undone(found: 3)), .over),
        ]
        for (answer, state) in rows {
            let rig = Rig()
            await rig.open()
            await rig.search(3)
            rig.session.send(.search)
            rig.alarms.first?.body()
            await rig.answer(answer)
            XCTAssertEqual(rig.session.state, state, "\(answer)")
        }
    }

    /// The tool before it ends, and all it held with it.
    func testAnotherProgramNeedsNoForget() async {
        let rig = Rig()
        await rig.open()
        await rig.search(3)
        await rig.open(Rig.program(8))
        XCTAssertEqual(rig.tools.map(\.said), [["start", "stop"], ["start"]])
        XCTAssertFalse(rig.tools.contains { $0.asked.contains(.forget()) })
    }

    // MARK: the hits

    func testOnlyWhatIsOnScreenIsAskedForAlsoOfTenMillion() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        await rig.search(10_000_000)
        let before = rig.tool.asked.count
        XCTAssertEqual(rig.beats.count, 0)
        XCTAssertEqual(session.count, 10_000_000)
        session.show(5_000_000..<5_000_040)
        XCTAssertEqual(rig.tool.asked.dropFirst(before), [.rows(from: 4_999_520, count: 1000)])
        XCTAssertEqual(rig.ticks.map(\.seconds), [ProcessLabSession.beat])
        await rig.beat()
        XCTAssertEqual(rig.tool.open.count, 1, "one question at a time")
        await rig.answer(Rig.rows(4_999_520..<5_000_520))
        XCTAssertEqual(session.hits.map(\.id), Array(5_000_000..<5_000_040))
        guard case .values(let spots)? = rig.tool.asked.last else { return XCTFail("no values") }
        XCTAssertEqual(spots.count, 40)
        XCTAssertEqual(spots.first, MemorySpot(address: 0x1000 + 5_000_000 * 4, count: 4))
        await rig.answer(.success(.values(spots.map { _ in nil })))
        // In the same page: no question. Beyond it: one, and the rows before stay until it is answered.
        let asked = rig.tool.asked.count
        session.show(5_000_100..<5_000_140)
        XCTAssertEqual(rig.tool.asked.count, asked)
        session.show(9_999_990..<10_000_050)
        XCTAssertEqual(rig.tool.asked.last, .rows(from: 9_999_495, count: 505))
        XCTAssertEqual(session.hits.first?.id, 5_000_100)
        await rig.answer(Rig.rows(9_999_495..<10_000_000))
        XCTAssertEqual(session.hits.map(\.id), Array(9_999_990..<10_000_000))
        XCTAssertEqual(rig.tool.mostOpen, 1)

        session.show(nil)
        XCTAssertEqual(session.hits, [])
        XCTAssertEqual(rig.beats.count, 0, "no timer while nothing is on screen")
        XCTAssertEqual(rig.tool.open.count, 0)
    }

    func testLongRowsAreAskedForUntilTheScreenIsFull() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        await rig.search(2000)
        session.show(900..<940)
        XCTAssertEqual(rig.tool.asked.last, .rows(from: 420, count: 1000))
        await rig.answer(Rig.rows(420..<910))
        XCTAssertEqual(session.hits.map(\.id), Array(900..<910))
        XCTAssertEqual(rig.tool.asked.last, .rows(from: 910, count: 510))
        await rig.answer(.success(.rows([])))
        XCTAssertEqual(rig.tool.open.count, 0, "without a row it is the end")
        await rig.beat()
        guard case .values(let spots)? = rig.tool.asked.last else { return XCTFail("no values") }
        XCTAssertEqual(spots.count, 10)
        await rig.answer(.failure(.unreadable))
        XCTAssertEqual(session.hits.count, 10)
    }

    func testRowsThatCannotBeReadAreNotAskedForAgain() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        await rig.search(20)
        session.show(0..<20)
        await rig.answer(.failure(.file))
        XCTAssertEqual(session.status, MemoryNo.file.words)
        let asked = rig.tool.asked.count
        await rig.beat()
        XCTAssertEqual(rig.tool.asked.count, asked)
    }

    func testAnswersAfterTheHitsChangedAreDropped() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        await rig.search(9)
        session.show(0..<5)
        // The rows of the first search are still awaited while the second one is asked for.
        session.send(.next)
        XCTAssertEqual(rig.tool.open.count, 2)
        let late = rig.tool.open.first?.answer
        await rig.answer(.success(.rows([])))
        await rig.answer(.success(.started))
        await rig.beat()
        XCTAssertEqual(rig.tool.open.count, 0, "no rows during a search")
        await rig.say(.done(found: 9))
        XCTAssertEqual(rig.tool.asked.last, .rows(from: 0, count: 9), "the same count, and other hits")
        await rig.answer(Rig.rows(0..<9))
        await rig.beat()
        guard case .values? = rig.tool.asked.last else { return XCTFail("no values") }
        session.send(.undo)
        await rig.answer(.success(.values(Array(repeating: Rig.bytes(77), count: 5))))
        XCTAssertEqual(session.hits, [], "values of the hits before the step back")
        await rig.answer(.success(.undone(found: 9)))
        XCTAssertEqual(rig.tool.asked.last, .rows(from: 0, count: 9))
        // Rows asked for before New Search are not those of the next one.
        session.send(.search)
        await rig.answer(Rig.rows(0..<9))
        XCTAssertEqual(session.hits, [])
        late?(Rig.rows(0..<9))
        await rig.settle()
        XCTAssertEqual(session.hits, [])
    }

    func testValuesAreShownWithWhatChangedAndPublishedOnlyThen() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        await rig.search(3)
        session.show(0..<3)
        await rig.answer(Rig.rows(0..<3))
        XCTAssertEqual(session.hits.first.map { [$0.address, $0.old, $0.now] }, ["0x1000", "0", "0"])
        XCTAssertEqual(session.hits.map(\.hasChanged), [false, false, false])
        var told = 0
        let watch = session.objectWillChange.sink { told += 1 }
        defer { watch.cancel() }
        await rig.beat()
        await rig.answer(.success(.values((0..<3).map { Rig.bytes($0) })))
        XCTAssertEqual(told, 0, "nothing changed")
        await rig.beat()
        await rig.answer(.success(.values([Rig.bytes(0), Rig.bytes(-4), nil])))
        XCTAssertEqual(told, 1)
        XCTAssertEqual(session.hits.map(\.now), ["0", "-4", "cannot be read"])
        XCTAssertEqual(session.hits.map(\.hasChanged), [false, true, false])
        XCTAssertEqual(session.hits.map(\.canBeRead), [true, true, false])
        session.send(.hex(true))
        XCTAssertEqual(session.hits.map(\.now), ["0x00000000", "0xFFFFFFFC", "cannot be read"])
    }

    func testATextAndBytesOfTheOtherProgramAreCleaned() async {
        let locale = Locale(identifier: "en_US")
        let text = MemoryRow(address: 1, old: Array("a\u{202E}b\nc".utf8), now: Array("a\u{202E}b\nd".utf8), form: .utf8)
        let hit = ProcessLabHit(0, text, .text, hex: false, locale: locale)
        XCTAssertFalse((hit.old + hit.now).unicodeScalars.contains { $0.value == 0x202E || $0.value < 0x20 })
        XCTAssertTrue(hit.old.hasSuffix("c") && hit.now.hasSuffix("d"))
        XCTAssertTrue(hit.hasChanged)
        XCTAssertEqual(ProcessLabHit(0, MemoryRow(address: 1, old: [0x48, 0x0B], now: nil), .bytes, hex: false, locale: locale).old, "48 0B")
        XCTAssertEqual(ProcessLabHit(0, MemoryRow(address: 1, old: [1, 2], now: [1, 2]), .number(.int32), hex: false, locale: locale).now, "cannot be read",
                       "not as many bytes as the kind has")
    }

    // MARK: the end

    func testTheEndKeepsTheRowsInSightAsOld() async {
        for kind in [MemoryOver.Kind.ended, .lost] {
            let rig = Rig(), session = rig.session
            await rig.open()
            await rig.search(30)
            session.show(0..<10)
            await rig.answer(Rig.rows(0..<30))
            await rig.beat()
            XCTAssertEqual(rig.tool.open.count, 1, "a question for values is open")
            await rig.say(.over(MemoryOver(kind, "Over.")))
            await rig.answer(.success(.values(Array(repeating: Rig.bytes(77), count: 10))))
            XCTAssertEqual(session.panel.phase, .programEnded)
            XCTAssertEqual(session.status, "Over.")
            XCTAssertTrue(session.isOld)
            XCTAssertEqual(session.count, 30)
            XCTAssertEqual(session.hits.map(\.now), (0..<10).map(String.init), "nothing after the last word")
            XCTAssertEqual(rig.beats.count, 0)
            session.show(20..<30)
            XCTAssertEqual(session.hits.map(\.id), Array(20..<30), "what is held can still be looked at")
            let asked = rig.tool.asked.count
            session.send(.next)
            XCTAssertEqual(rig.tool.asked.count, asked)
            session.open(Rig.program(9))
            XCTAssertEqual(session.hits, [])
            XCTAssertEqual(session.count, 0)
            XCTAssertFalse(session.isOld)
        }
    }

    /// sec-1, G1: of a tool that broke its word nothing stays.
    func testABrokenToolLeavesNothing() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        await rig.search(3)
        session.show(0..<3)
        await rig.answer(Rig.rows(0..<3))
        await rig.say(.over(MemoryOver(.broken, "Broken.")))
        XCTAssertEqual(session.hits, [])
        XCTAssertEqual(session.count, 0)
        XCTAssertFalse(session.isOld)
        XCTAssertEqual(session.panel.phase, .programEnded)
        XCTAssertEqual(rig.beats.count, 0)
    }

    func testTheEndDuringASearch() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        session.send(.value("5"))
        session.send(.search)
        await rig.say(.over(MemoryOver(.ended, "The program ended.")))
        await rig.answer(.failure(.over))
        XCTAssertEqual(session.panel.phase, .programEnded)
        XCTAssertFalse(session.isOld, "there were no hits")
        XCTAssertEqual(session.status, "The program ended.")
    }

    func testOpenAgainIsOfferedForTheSameProgramAndOnlyPressed() async {
        let rig = Rig(), session = rig.session, same = Rig.program(20, start: 50)
        await rig.open()
        session.programs([Rig.program(7), same])
        XCTAssertNil(session.openAgain, "it still runs")
        await rig.say(.over(MemoryOver(.ended, "The program ended.")))
        XCTAssertEqual(session.openAgain, same, "it was in the list before the end")
        session.programs([Rig.program(7), Rig.program(21, "/Applications/Other/Shop"), Rig.program(22, bundleID: "com.example.other"), Rig.program(23, bundleID: nil)])
        XCTAssertNil(session.openAgain)
        let newer = Rig.program(30, start: 90)
        session.programs([newer, same])
        XCTAssertEqual(session.openAgain, newer, "of two the one started last")
        await rig.settle()
        XCTAssertEqual(rig.tools.count, 1, "never by itself")
        session.openItAgain()
        XCTAssertEqual(rig.tools.count, 2)
        XCTAssertEqual(session.state, .opening, "the person is asked anew")
        XCTAssertEqual(session.program, newer)
        XCTAssertNil(session.openAgain)
        await rig.say(.over(MemoryOver(.refused, "You did not allow it.")))
        XCTAssertNil(session.openAgain, "a no is no end")
    }

    // MARK: what is searched for

    /// sec-1, K3: it may be a password.
    func testWhatIsSearchedForIsInNoWords() async {
        let secret = "hunter2-correct-horse"
        let noes: [MemoryNo] = [.scan(.badRule), .otherKind, .nothingToUndo, .unreadable, .file, .tooLong, .busy, .notOpen, .onlyReading, .changeNotAllowed, .alreadyAsking, .mayChangeAlready, .noQuestion, .tooManyHolds]
        for no in noes {
            let rig = Rig()
            await rig.open()
            rig.session.send(.shape(.text))
            rig.session.send(.value(secret))
            rig.session.send(.search)
            guard case .first(let search, _, _)? = rig.tool.asked.last else { return XCTFail("not asked") }
            XCTAssertEqual(search.first, secret)
            await rig.answer(.failure(no))
            XCTAssertEqual(rig.session.status?.isEmpty, false, "\(no)")
            XCTAssertEqual(rig.session.status?.contains(secret), false, "\(no)")
        }
    }

    // MARK: #3422: the loaded files and their names

    func testTheNamesAreMadeAtTheFirstQuestionAndGoWithTheProgram() async throws {
        let rig = Rig(), session = rig.session
        XCTAssertNil(session.names)
        session.open(Rig.program(7))
        XCTAssertNil(session.names, "not open yet")
        await rig.say(.opened)
        let names = try XCTUnwrap(session.names)
        XCTAssertTrue(session.names === names)
        names.follow(inView: [])
        XCTAssertEqual(rig.tool.asked, [], "it reads nothing before somebody looks")
        session.open(Rig.program(8))
        XCTAssertNil(session.names)
        await rig.say(.opened)
        XCTAssertFalse(try XCTUnwrap(session.names) === names)
        await rig.say(.over(MemoryOver(.ended, "Why.")))
        XCTAssertNil(session.names)
    }

    /// Whoever waits for the tool is let go by each end of the program, also when the session is dropped without a word.
    func testEachEndOfTheProgramLetsTheNamesGo() async throws {
        let ends: [(String, @MainActor (inout ProcessLabSession?, @Sendable (MemoryNews) -> Void) -> Void)] = [
            ("closed", { session, _ in session?.close() }), ("another one", { session, _ in session?.open(Rig.program(9)) }),
            ("ended", { _, news in news(.over(MemoryOver(.ended, "Why."))) }), ("dropped", { session, _ in session = nil }),
        ]
        for (what, end) in ends {
            let tool = LabServingTool { _ in nil }, told = Shared<(@Sendable (MemoryNews) -> Void)?>(nil)
            var session: ProcessLabSession? = ProcessLabSession(locale: Locale(identifier: "en_US")) { _, news in
                told.value = news
                return tool
            }
            session?.open(Rig.program(7))
            let news = try XCTUnwrap(told.value)
            news(.opened)
            await Rig().settle()
            let names = try XCTUnwrap(session?.names, what), look = Later { names.look() }
            XCTAssertTrue(tool.waitFor { $0.held.count == 1 }, what)
            XCTAssertEqual(tool.asked, [.modulesStamp], what)
            end(&session, news)
            await Rig().settle()
            guard look.value() == .gone else { return XCTFail("\(what): it waits, or says something else") }
            XCTAssertEqual(tool.asked, [.modulesStamp], what)
        }
    }

    func testNewNamesAreTold() async throws {
        let page = ProgramModulePage(stamp: 1, count: 1, cache: nil, files: [ProgramModuleFound(path: "/a", header: 0x4000)])
        let tool = LabServingTool { $0 == .modulesStamp ? .success(.modulesStamp(1)) : $0 == .modules(from: 0) ? .success(.modules(page)) : .success(.values([nil])) }
        let told = Shared<(@Sendable (MemoryNews) -> Void)?>(nil)
        let session = ProcessLabSession(locale: Locale(identifier: "en_US")) { _, news in
            told.value = news
            return tool
        }
        session.open(Rig.program(7))
        try XCTUnwrap(told.value)(.opened)
        await Rig().settle()
        let names = try XCTUnwrap(session.names), look = Later { names.look() }
        XCTAssertEqual(look.value(), .known)
        await Rig().settle()
        XCTAssertEqual(session.namesTurn, 1)
        XCTAssertEqual(names.modules?.all.map(\.name), ["a"])
        session.close()
    }

    func testTheSourcesHaveNoWayOutForIt() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        for file in ["ProsperApp/ProcessLab/ProcessLabSession.swift", "ProsperApp/ProcessLab/ProcessLabTab.swift", "ProcessMemoryCore/MemoryTool.swift", "ProcessMemoryToolAppSide/MemoryToolClient.swift",
                     "ProcessMemoryToolAppSide/MemoryToolClient+Session.swift", "ProcessMemoryToolAppSide/MemoryToolStart.swift",
                     "ProsperApp/ProcessLab/ProcessLabTool.swift", "ProsperApp/ProcessLab/ProcessLabModel.swift", "ProsperApp/ProcessLab/ProcessLabPanel.swift",
                     "ProsperApp/ProcessLab/ProcessLabView.swift", "ProsperApp/ProcessLab/ProcessLabHand.swift", "ProsperApp/ProcessLab/KeptUndoSteps.swift",
                     "ProsperApp/ProcessLab/KeptHoldCell.swift", "ProsperApp/ProcessLab/ProcessLabHotkeys.swift", "ProsperApp/ProcessLab/ProcessLabHotkeysSheet.swift",
                     "ProcessMemoryCore/ProgramToolSource.swift", "ProcessMemoryCore/ProgramModuleReader.swift"] {
            // #3417: a copy of hits looks how often the clipboard changed, never at what is on it.
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
                .replacingOccurrences(of: "Pasteboard.general.changeCount", with: "")
            for word in ["Logger", "os_log", "NSLog", "signpost", "print(", "debugPrint", "dump(", "FileHandle", "write(to", "UserDefaults", "AppStorage", "Notification", "Pasteboard",
                         "fatalError", "precondition", "assert(", "localizedDescription", "String(describing", "String(reflecting"] {
                XCTAssertFalse(text.contains(word), "\(file): \(word)")
            }
        }
    }
}
