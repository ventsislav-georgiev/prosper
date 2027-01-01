import Combine
import Foundation
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3601: a second tab, which only these tests make. Over a made-up tool.
@MainActor
final class ProcessLabTabTests: XCTestCase {
    private typealias Rig = LabSessionRig
    private static let busy = "Search 1 is searching. Wait until it ends, or cancel it there."

    /// Two tabs with three results each, in sets 1 and 2. The first is shown.
    private func two() async -> (rig: Rig, a: ProcessLabTab, b: ProcessLabTab) {
        let rig = Rig(), session = rig.session
        await rig.open()
        let a = session.shown, b = session.newTab()
        await rig.search(3)
        session.show(tab: b)
        await rig.search(3, set: 2)
        session.show(tab: a)
        return (rig, a, b)
    }
    /// The next search of the tab on screen, which the tool has begun.
    private func next(_ rig: Rig) async {
        rig.session.send(.next)
        await rig.answer(.success(.started))
    }
    private func drops(_ rig: Rig) -> [Int] { rig.tool.asked.compactMap { if case .drop(let set) = $0 { set } else { nil } } }
    private func forgets(_ rig: Rig) -> [Int] { rig.tool.asked.compactMap { if case .forget(let set) = $0 { set } else { nil } } }
    private func searches(_ rig: Rig) -> [Int] {
        rig.tool.asked.compactMap {
            switch $0 {
            case .first(_, let set, _), .next(_, let set): set
            default: nil
            }
        }
    }

    // MARK: T1

    func testNewsReachTheTabWhoseSetItIs() async {
        let (rig, a, b) = await two(), session = rig.session
        await next(rig)
        session.show(tab: b)
        var told = 0
        let watch = session.objectWillChange.sink { told += 1 }
        defer { watch.cancel() }
        await rig.say(.progress(done: 1, all: 4, set: 1))
        guard case .searching(let search) = a.panel.phase else { return XCTFail("\(a.panel.phase)") }
        XCTAssertEqual(search.progress, .at(1, of: 4))
        XCTAssertEqual(told, 0, "what is on screen does not change")
        await rig.say(.forgot([1], set: 1))
        await rig.say(.done(found: 2, set: 2))
        XCTAssertTrue(a.isSearching, "the second one does not search")
        await rig.say(.done(found: 2, set: 1))
        XCTAssertEqual(a.count, 2)
        XCTAssertEqual(session.count, 3)
        XCTAssertEqual(b.panel.phase, .between)
        session.show(tab: a)
        XCTAssertEqual(session.count, 2)
        XCTAssertEqual(session.panel, a.panel)

        // Why it stopped is said where it stopped.
        await next(rig)
        session.show(tab: b)
        await rig.say(.stopped(.someFile, words: "The disk.", set: 1))
        XCTAssertNotEqual(session.status, "The disk.")
        session.show(tab: a)
        XCTAssertEqual(session.status, "The disk.")
    }

    /// sec-1, C6.
    func testNewsOfASetThatIsGoneAreNothingAndOfOneNeverSentTheEnd() async {
        func news(_ set: Int) -> [MemoryNews] {
            [.progress(done: 1, all: 2, set: set), .done(found: 1, set: set), .repeated(found: 1, set: set), .forgot([1], set: set), .stopped(.cancelled, set: set)]
        }
        let (rig, _, b) = await two(), session = rig.session
        session.end(tab: b)
        for one in news(2) { await rig.say(one) }
        XCTAssertEqual(session.state, .open)
        XCTAssertEqual(session.count, 3)
        for one in news(3) {
            let (rig, a, b) = await two()
            await rig.say(one)
            XCTAssertEqual(rig.session.state, .over, "\(one)")
            XCTAssertEqual([a.count, b.count], [0, 0], "nothing of it is believed")
            XCTAssertEqual(rig.tool.said.last, "stop")
        }
    }

    // MARK: T2

    func testACancelIsForTheSearchOfItsTab() async {
        let (rig, a, b) = await two(), session = rig.session
        await rig.say(.mayChange(.yes))
        session.send(.repeats(true))
        await next(rig)
        session.show(tab: b)
        XCTAssertFalse(session.panel.look(.cancel).isThere)
        session.send(.cancel)
        XCTAssertEqual(rig.tool.cancels, [])
        // The program is going to stand still, so the one that repeats ends, wherever it is.
        session.pause.whileSearching = true
        XCTAssertEqual(rig.tool.cancels, [1])
        XCTAssertEqual([a.panel.still, b.panel.still], [.whileSearching, .whileSearching])
        XCTAssertEqual(session.newTab().panel.still, .whileSearching)
        await rig.say(.stopped(.cancelled, set: 1))
        session.pause.whileSearching = false
        await next(rig)
        session.send(.cancel)
        XCTAssertEqual(rig.tool.cancels, [1, 2])
    }

    func testTheEndOfNewSearchForgetsOnlyTheResultsOfItsTab() async throws {
        let (rig, a, b) = await two(), session = rig.session
        session.send(.search)
        session.show(tab: b)
        session.send(.search)
        XCTAssertEqual(a.panel.newSearch, b.panel.newSearch, "each counts for itself")
        XCTAssertNotNil(a.panel.newSearch)
        XCTAssertEqual(rig.alarms.count, 2)
        try XCTUnwrap(rig.alarms.first).body()
        XCTAssertEqual(forgets(rig), [1])
        XCTAssertNil(a.panel.newSearch)
        session.send(.undo)
        XCTAssertEqual(session.count, 3)
        XCTAssertEqual(rig.alarms.count, 0)
    }

    func testASearchThatWaitsForTheTextsIsCancelledInItsTabAndGoesWithIt() async {
        for isEnded in [false, true] {
            let (rig, a, b) = await two(), session = rig.session
            _ = session.findTexts(readOnlyToo: false, least: 4, typed: "")
            await rig.answer(.success(.started))
            session.send(.next)
            session.show(tab: b)
            XCTAssertEqual(b.panel.look(.next).reason, Self.busy)
            if isEnded { session.end(tab: a) } else {
                session.show(tab: a)
                session.send(.cancel)
                XCTAssertEqual(a.panel.phase, .between)
            }
            XCTAssertNil(b.panel.busy)
            XCTAssertEqual(rig.tool.cancels, [])
            let asked = searches(rig)
            await rig.say(.textsStopped(number: 1, .unreadable))
            XCTAssertEqual(searches(rig), asked, "nobody waits any more")
        }
    }

    // MARK: T3, T4

    func testRowsGoToTheTabThatAskedOneQuestionAtATime() async {
        let (rig, a, b) = await two(), session = rig.session
        session.show(0..<3)
        for tab in [b, a, b] {
            session.show(tab: tab)
            session.show(0..<3)
        }
        XCTAssertEqual(rig.tool.open.count, 1, "over all tabs")
        await rig.answer(Rig.rows(0..<3))
        XCTAssertEqual(a.page.rows.count, 3)
        XCTAssertEqual(b.page.rows.count, 0)
        XCTAssertEqual(a.hits, [], "not on screen")
        XCTAssertEqual(rig.tool.open.last?.ask, .rows(from: 0, count: 3, set: 2))
        await rig.answer(Rig.rows(0..<3, now: 9))
        XCTAssertEqual(session.hits.map(\.now), ["9", "9", "9"])
        session.show(tab: a)
        session.show(0..<3)
        XCTAssertEqual(session.hits.map(\.now), ["0", "1", "2"], "those held, at once")

        // Values that were asked for before the switch.
        await rig.beat()
        session.show(tab: b)
        session.show(0..<3)
        await rig.answer(.success(.values([7, 7, 7].map { Rig.bytes($0) })))
        XCTAssertEqual(a.page.rows.map(\.now), [7, 7, 7].map { Rig.bytes($0) })
        XCTAssertEqual(session.hits.map(\.now), ["9", "9", "9"])

        // Hidden, nothing is read.
        session.show(nil)
        XCTAssertEqual(rig.ticks.count, 0)
    }

    func testAQuestionOfATabThatHasGoneHoldsUpNobody() async {
        let (rig, a, b) = await two(), session = rig.session
        session.show(0..<3)
        session.end(tab: a)
        XCTAssertTrue(session.shown === b)
        session.show(0..<3)
        await rig.answer(.failure(.setGone))
        XCTAssertNil(session.words)
        await rig.answer(.success(.forgotten))
        await rig.answer(Rig.rows(0..<3))
        XCTAssertEqual(session.hits.count, 3)
    }

    func testNoTwoListsHaveTheSameTurn() async {
        let (rig, a, b) = await two(), session = rig.session
        XCTAssertEqual(a.count, b.count)
        var turns = [a.listTurn, b.listTurn]
        for tab in [b, a, b, a] {
            session.show(tab: tab)
            await next(rig)
            await rig.say(.done(found: 3, set: tab === a ? 1 : 2))
            turns.append(tab.listTurn)
        }
        turns.append(session.newTab().listTurn)
        XCTAssertEqual(Set(turns).count, turns.count, "\(turns)")
    }

    func testTheHitsThatAreTakenAreThoseOfTheTabOnScreen() async {
        let (rig, _, b) = await two(), session = rig.session
        await next(rig)
        XCTAssertNotNil(session.whyNotTake)
        session.show(tab: b)
        XCTAssertNil(session.whyNotTake, "its results stand still")
        let taking = Task { await session.take([0, 1, 2]) }
        await rig.settle()
        XCTAssertEqual(rig.tool.open.last?.ask, .rows(from: 0, count: 3, set: 2))
        session.show(tab: session.tabs[0])
        await rig.answer(Rig.rows(0..<3))
        let taken = await taking.value
        XCTAssertEqual(taken?.count, 3)
    }

    // MARK: T6

    func testNoOtherTabCanSearchAndEachSaysWhy() async {
        let (rig, a, b) = await two(), session = rig.session
        let empty = session.newTab()
        await next(rig)
        XCTAssertNil(a.panel.busy)
        XCTAssertFalse(a.panel.look(.next).reason == Self.busy)
        session.show(tab: b)
        let before = session.panel, asked = rig.tool.asked.count
        XCTAssertEqual(before.look(.next).reason, Self.busy)
        XCTAssertFalse(before.look(.next).isOn)
        session.send(.next)
        session.send(.enter)
        XCTAssertEqual(session.panel, before)
        XCTAssertTrue(before.look(.value).isOn)
        XCTAssertTrue(before.look(.search).isOn, "New Search asks nothing of the tool")
        session.show(tab: empty)
        XCTAssertEqual(session.panel.look(.search).reason, Self.busy)
        let typed = session.panel
        session.send(.enter)
        XCTAssertEqual(session.panel, typed, "also with nothing typed it marks no field")
        session.send(.value("5"))
        session.send(.enter)
        session.send(.search)
        XCTAssertEqual(session.panel.phase, .before)
        XCTAssertEqual(rig.tool.asked.count, asked)
        await rig.say(.done(found: 1, set: 1))
        XCTAssertEqual(session.tabs.map(\.panel.busy), [nil, nil, nil])
        session.send(.enter)
        XCTAssertEqual(searches(rig).last, 3)
    }

    func testAHiddenSearchHoldsUpTheOtherLongJobs() async {
        let (rig, _, b) = await two(), session = rig.session
        var heard: [ProcessLabSession.TextsNews] = []
        session.onTexts = { heard.append($0) }
        XCTAssertFalse(session.isSearching)
        await next(rig)
        session.show(tab: b)
        XCTAssertTrue(session.isSearching)
        session.makeMap()
        XCTAssertEqual(session.pointersMap, .failed(ProcessLabSession.searchRuns))
        session.findPaths(to: 0x1000)
        XCTAssertEqual(session.pointerPaths, .failed(ProcessLabSession.searchRuns))
        XCTAssertNil(session.findTexts(readOnlyToo: false, least: 4, typed: ""))
        XCTAssertEqual(heard, [.refused(ProcessLabSession.searchRuns)])
        await rig.say(.done(found: 1, set: 1))
        XCTAssertFalse(session.isSearching)
    }

    // MARK: T7

    func testATabThatGoesDropsItsSet() async {
        let (rig, a, b) = await two(), session = rig.session
        session.end(tab: a)
        XCTAssertEqual(drops(rig), [1])
        XCTAssertEqual(forgets(rig), [])
        XCTAssertTrue(session.shown === b)
        session.end(tab: a)
        session.end(tab: b)
        XCTAssertEqual(drops(rig), [1], "once, and the last tab stays")
        XCTAssertEqual(session.tabs.count, 1)
        await rig.answer(.success(.forgotten))
        XCTAssertEqual(session.state, .open)
        // One that has sent nothing has nothing to drop.
        session.end(tab: session.newTab())
        XCTAssertEqual(drops(rig), [1])

        for no in [MemoryNo.busy, .setGone, .unreadable] {
            let (rig, a, _) = await two()
            rig.session.end(tab: a)
            await rig.answer(.failure(no))
            XCTAssertEqual(rig.session.state, .over, "\(no): it is not taken as done")
        }
        let (last, one, _) = await two()
        last.session.end(tab: one)
        await last.answer(.failure(.over))
        XCTAssertEqual(last.session.state, .open, "the news of it come next")
    }

    func testATabThatGoesDuringItsSearchLeavesTheOthersWaitingUntilTheToolHasEndedIt() async {
        for hasStarted in [true, false] {
            let (rig, a, b) = await two(), session = rig.session
            session.send(.next)
            if hasStarted { await rig.answer(.success(.started)) }
            session.end(tab: a)
            XCTAssertEqual(drops(rig), [1])
            XCTAssertEqual(b.panel.busy, "Search 1 is being stopped. Try again in a moment.")
            XCTAssertTrue(session.isSearching)
            if !hasStarted { await rig.answer(.success(.started)) }
            await rig.answer(.success(.forgotten))
            await rig.say(.stopped(.cancelled, set: 1))
            XCTAssertFalse(session.isSearching)
            XCTAssertNil(b.panel.busy)
            XCTAssertNil(session.words)
            await next(rig)
            XCTAssertEqual(searches(rig).last, 2)
        }
        // Refused, it never ran.
        let (rig, a, b) = await two()
        rig.session.send(.next)
        rig.session.end(tab: a)
        await rig.answer(.failure(.otherKind))
        XCTAssertNil(b.panel.busy)
        XCTAssertNil(rig.session.words)
    }

    /// The search had not begun: the program was to stand still first.
    func testATabThatGoesBeforeItsSearchBeganBeginsNone() async {
        let (rig, a, b) = await two(), session = rig.session
        await rig.say(.mayChange(.yes))
        session.pause.whileSearching = true
        session.send(.next)
        XCTAssertEqual(rig.tool.open.last?.ask, .pause)
        session.end(tab: a)
        let asked = searches(rig)
        await rig.answer(.success(.paused(true)))
        XCTAssertEqual(searches(rig), asked)
        XCTAssertTrue(rig.tool.asked.contains(.goOn), "nobody wants the pause any more")
        XCTAssertNil(b.panel.busy)
    }

    // MARK: T9

    func testATabWhoseFirstSearchWasRefusedTakesANewNumber() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        let a = session.shown, b = session.newTab()
        await rig.search(3)
        session.show(tab: b)
        session.send(.value("5"))
        session.send(.search)
        await rig.answer(.failure(.scan(.alreadyScanning)))
        session.show(tab: session.newTab())
        await rig.search(3, set: 3)
        session.show(tab: b)
        await rig.search(4, set: 4)
        session.show(tab: a)
        await next(rig)
        XCTAssertEqual(searches(rig), [1, 2, 3, 4, 1])
        XCTAssertEqual(b.count, 4)
    }

    // MARK: the ends

    func testEachEndOfTheProgramInEachState() async {
        let states: [(String, (Rig, ProcessLabTab, ProcessLabTab) async -> Void)] = [
            ("at rest", { _, _, _ in }),
            ("a hidden search", { rig, _, b in
                rig.session.send(.next)
                await rig.answer(.success(.started))
                rig.session.show(tab: b)
            }),
            ("a tab gone during its search", { rig, a, _ in
                rig.session.send(.next)
                rig.session.end(tab: a)
            }),
            ("New Search in both", { rig, _, b in
                rig.session.send(.search)
                rig.session.show(tab: b)
                rig.session.send(.search)
            }),
            ("rows asked for, then a switch", { rig, _, b in
                rig.session.show(0..<3)
                rig.session.show(tab: b)
            }),
            ("a refused first search", { rig, _, _ in
                rig.session.show(tab: rig.session.newTab())
                rig.session.send(.value("5"))
                rig.session.send(.search)
                await rig.answer(.failure(.scan(.badStep)))
            }),
        ]
        let ends: [(String, (Rig) async -> Void)] = [
            ("the tool ends", { await $0.say(.over(MemoryOver(.ended, "It ended."))) }),
            ("it cannot be trusted", { await $0.say(.done(found: 1, set: 99)) }),
            ("another program", { await $0.open(Rig.program(8)) }),
            ("open again", { rig in
                await rig.say(.over(MemoryOver(.ended, "It ended.")))
                rig.session.programs([Rig.program(9, start: 20)])
                rig.session.openItAgain()
                await rig.say(.opened)
            }),
            ("the window closes", { $0.session.close() }),
        ]
        for (state, make) in states {
            for (end, finish) in ends {
                let what = "\(state), \(end)", (rig, a, b) = await two(), session = rig.session
                await make(rig, a, b)
                let old = rig.tool, tabs = session.tabs
                await finish(rig)
                XCTAssertFalse(session.isSearching, what)
                XCTAssertEqual(session.tabs.map(\.panel.busy), tabs.map { _ in nil }, what)
                XCTAssertTrue(session.tabs.elementsEqual(tabs, by: ===), what)
                XCTAssertEqual(rig.alarms.count, 0, what)
                XCTAssertEqual(tabs.filter(\.isOld).count, end == "the tool ends" ? tabs.filter { $0.count > 0 }.count : 0, what)
                if end != "the tool ends" { XCTAssertEqual(tabs.map(\.count), tabs.map { _ in 0 }, what) }

                // Nothing late counts, and another tool counts its sets anew.
                if session.state != .open { await rig.open(Rig.program(10)) }
                await rig.say(.done(found: 7, set: 1), old)
                while !old.open.isEmpty { await rig.answer(.failure(.over), old) }
                XCTAssertEqual(session.state, .open, what)
                session.show(tab: tabs[tabs.count - 1])
                await rig.search(6)
                XCTAssertEqual(searches(rig), [1], what)
                XCTAssertEqual(session.count, 6, what)
                XCTAssertEqual(tabs.map(\.count).reduce(0, +), 6, what)
            }
        }
    }

    // MARK: who listens

    /// The end of a hidden search takes the keys from nobody; that of the one on screen gives them to its field.
    func testOnlyTheEndOfTheSearchOnScreenMovesTheKeys() async {
        let (rig, _, b) = await two(), session = rig.session
        var turns: [Int] = [], lists: [Int] = []
        let keys = ProcessLabModel.ends(session).sink { turns.append($0) }, list = ProcessLabModel.lists(session).sink { lists.append($0) }
        defer { (keys.cancel(), list.cancel()) }
        await next(rig)
        session.show(tab: b)
        XCTAssertEqual(lists, [b.listTurn], "another list, by the switch")
        await rig.say(.done(found: 1, set: 1))
        XCTAssertEqual(turns, [])
        XCTAssertEqual(lists.count, 1)
        await next(rig)
        await rig.say(.done(found: 1, set: 2))
        XCTAssertEqual(turns, [b.panel.focusTurn])
        XCTAssertEqual(lists, [lists[0], b.listTurn])
    }

    // MARK: T8

    /// The cases have set 1 by default, for the tests. In the app that would be the results of another tab.
    func testEachQuestionAndNewsOfTheSourcesNamesItsSet() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let questions = ["first", "next", "undo", "rows", "forget", "scanStart", "scanNext", "scanUndo", "results"]
        let news = ["progress", "scanDone", "scanStopped", "repeated", "forgot"]
        let folders = ["ProsperApp/ProcessLab": questions, "ProcessMemoryToolAppSide": questions + news + ["done", "stopped"],
                       "ProcessMemoryToolCore": questions + news, "ProsperMemoryTool": questions + news]
        // Views and the bytes window have words of their own that are spelt the same, without these labels.
        func isOurs(_ name: String, _ inside: Substring) -> Bool {
            if inside.contains("let ") || inside.hasPrefix("_") { return false }        // it is taken apart, not made
            return name == "rows" || name == "results" ? inside.contains("from:") : true
        }
        var found: [String: Int] = [:], missing: [String] = []
        for (folder, names) in folders {
            let call = try Regex("(?:(?:^|[^\\w)\\]}?!])|MemoryAsk|MemoryNews|LabCall|LabNews)\\.(\(names.joined(separator: "|")))\\(", as: (Substring, Substring).self)
            for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources.appendingPathComponent(folder), includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.drop { $0 == " " } }.filter { !$0.hasPrefix("//") }
                    // Of a case only what follows it.
                    .map { line in line.hasPrefix("case ") ? line[((line.range(of: "): ") ?? line.range(of: ": "))?.upperBound ?? line.endIndex)...] : line }
                    .joined(separator: "\n")
                for match in text.matches(of: call) {
                    var depth = 1, end = match.range.upperBound
                    while end < text.endIndex {
                        if text[end] == "(" { depth += 1 } else if text[end] == ")" { depth -= 1 }
                        if depth == 0 { break }
                        end = text.index(after: end)
                    }
                    let inside = text[match.range.upperBound..<end], name = String(match.output.1)
                    guard isOurs(name, inside) else { continue }
                    found[name, default: 0] += 1
                    if !inside.contains("set:") { missing.append("\(file.lastPathComponent): .\(name)(\(inside))") }
                }
            }
        }
        XCTAssertEqual(missing, [])
        XCTAssertEqual(Set(found.keys), Set(questions + news + ["done", "stopped"]), "control: each of them is found")
        let session = try String(contentsOf: sources.appendingPathComponent("ProsperApp/ProcessLab/ProcessLabSession.swift"), encoding: .utf8)
        XCTAssertEqual(session.components(separatedBy: "tool?.cancel(set: running.set)").count, 2)
        XCTAssertEqual(session.components(separatedBy: "tool?.cancel()").count, 4, "the opening, the map and the paths, which have no set")
        // Nobody makes a second tab yet (#3601).
        let lab = try FileManager.default.contentsOfDirectory(at: sources.appendingPathComponent("ProsperApp/ProcessLab"), includingPropertiesForKeys: nil)
        XCTAssertGreaterThan(lab.count, 20)
        for file in lab where file.pathExtension == "swift" { XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(".newTab("), file.lastPathComponent) }
    }
}
