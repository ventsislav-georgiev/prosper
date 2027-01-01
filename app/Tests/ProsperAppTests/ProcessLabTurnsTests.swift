@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
import ProsperAppBlock
@testable import ProsperApp
import XCTest

/// #3363: one question at a time in all of Prosper. No tool is started: they are made up, and their processes end when a row says so.
@MainActor
final class ProcessLabTurnsTests: XCTestCase {
    /// Every tool made, with the word that its process is gone.
    private final class Made {
        var tools: [(tool: LabMadeUpTool, gone: @Sendable () -> Void)] = [], asked = 0
    }

    private func maker(_ turns: ProcessLabTurns, _ made: Made) -> ProcessLabSession.Maker {
        let clock = ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() })
        return { _, news in
            ProcessLabOpening(ask: { made.asked += 1; return .none }, clock: clock, turns: turns, news: news) { _, gone in
                let tool = LabMadeUpTool(news)
                made.tools.append((tool, gone))
                return tool
            }
        }
    }
    private func session(_ turns: ProcessLabTurns, _ made: Made) -> ProcessLabSession { ProcessLabSession(make: maker(turns, made)) }
    /// All that waits for the main thread, and the tasks behind it.
    private func settle() async {
        for _ in 0..<10 {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            await Task.yield()
        }
    }
    private func said(_ made: Made) -> [[String]] { made.tools.map(\.tool.said) }

    /// Another program is picked while the question stands. The older tool's last word is not its end: its window can still be there.
    func testAnotherProgramIsAskedForOnlyWhenTheOlderToolIsGone() async {
        let made = Made(), session = session(ProcessLabTurns(), made)
        session.open(LabSessionRig.program(7))
        await eventually("the first asks") { made.tools.count == 1 }
        session.open(LabSessionRig.program(8))
        await settle()
        XCTAssertEqual(said(made), [["start", "stop"]])
        made.tools.first?.tool.news(.over(MemoryOver(.stopped, "")))
        await settle()
        XCTAssertEqual(said(made), [["start", "stop"]], "its process still runs")
        XCTAssertEqual(made.asked, 1, "the sessions are asked when it is its turn, not before")
        XCTAssertEqual(session.state, .opening)
        made.tools.first?.gone()
        await eventually("the second asks") { made.tools.count == 2 }
        XCTAssertEqual(said(made), [["start", "stop"], ["start"]])
        made.tools.first?.gone()
        session.open(LabSessionRig.program(9))
        await settle()
        XCTAssertEqual(made.tools.count, 2, "an end that is told twice frees nobody else's turn")
        made.tools.last?.gone()
        await eventually("the third asks") { made.tools.count == 3 }
        session.close()
        made.tools.last?.gone()
    }

    /// The window closed and opened again at once, and the extension turned off and on, each make a new session. A second window would too.
    func testANewSessionWaitsForTheToolOfTheOneBefore() async {
        for isClosed in [true, false] {
            let made = Made(), turns = ProcessLabTurns()
            var old: ProcessLabSession? = session(turns, made)
            old?.open(LabSessionRig.program(7))
            await eventually("the first asks") { made.tools.count == 1 }
            if isClosed { old?.close(); old = nil }
            let new = session(turns, made)
            new.open(LabSessionRig.program(8))
            await settle()
            XCTAssertEqual(said(made), [["start", "stop"]], "told once, also when nobody closed it: \(isClosed)")
            made.tools.first?.gone()
            await eventually("the second asks") { made.tools.count == 2 }
            new.close()
            made.tools.last?.gone()
            withExtendedLifetime(old) {}
        }
    }

    /// Of those that wait only the last one asks; one that was closed while it waited never does, and holds up nobody.
    func testWhoeverIsClosedWhileItWaitsNeverAsks() async {
        let made = Made(), turns = ProcessLabTurns(), first = session(turns, made), second = session(turns, made)
        first.open(LabSessionRig.program(1))
        await eventually("the first asks") { made.tools.count == 1 }
        second.open(LabSessionRig.program(2))
        second.open(LabSessionRig.program(3))
        second.cancelOpening()
        await settle()
        XCTAssertEqual(second.state, .none)
        made.tools.first?.gone()
        await settle()
        XCTAssertEqual(made.tools.count, 1)
        XCTAssertEqual(made.asked, 1)
        second.open(LabSessionRig.program(4))
        await eventually("free again") { made.tools.count == 2 }
        second.close()
        made.tools.last?.gone()
    }

    /// As above, while somebody still holds the one that was closed.
    func testOneThatWasClosedDoesNotBeginWithItsTurn() async {
        let made = Made(), turns = ProcessLabTurns(), make = maker(turns, made), choice = LabSessionRig.program(1)
        let first = make(choice) { _ in }, second = make(choice) { _ in }, third = make(choice) { _ in }
        first?.start()
        await eventually("the first asks") { made.tools.count == 1 }
        second?.start()
        second?.cancel()
        made.tools.first?.gone()
        await settle()
        XCTAssertEqual(made.asked, 1)
        third?.start()
        await eventually("free again") { made.tools.count == 2 }
        XCTAssertEqual(made.asked, 2)
        made.tools.last?.gone()
        withExtendedLifetime((first, second, third)) {}
    }

    /// A tool that was never started, or whose maker let it go, gives its turn back by itself.
    func testATurnThatIsDroppedEnds() async {
        let turns = ProcessLabTurns()
        var begun = 0, held: ProcessLabTurn?
        turns.take(leave: {}, begin: { held = $0; begun += 1 })
        turns.take(leave: {}, begin: { _ in begun += 1 })
        await settle()
        XCTAssertEqual(begun, 1)
        withExtendedLifetime(held) {}
        held = nil
        await eventually("the next one") { begun == 2 }
        turns.take(leave: {}, begin: { _ in begun += 1 })
        await eventually("dropped at once") { begun == 3 }
    }

    /// Told to stop, the tool stays until its process is gone, also without its session: its client ends one that hangs.
    func testAToolThatWasToldToStopIsKeptUntilItIsGone() async {
        let turns = ProcessLabTurns()
        final class Weak { weak var tool: LabMadeUpTool?; var gone: (@Sendable () -> Void)? }
        let seen = Weak()
        var opening: ProcessLabOpening? = ProcessLabOpening(ask: { .none }, clock: ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() }),
                                                            turns: turns, news: { _ in }) { _, gone in
            let tool = LabMadeUpTool { _ in }
            (seen.tool, seen.gone) = (tool, gone)
            return tool
        }
        opening?.start()
        await eventually("made") { seen.gone != nil }
        opening?.stop()
        opening = nil
        await settle()
        XCTAssertEqual(seen.tool?.said, ["start", "stop"])
        seen.gone?()
        await settle()
        XCTAssertTrue(seen.tool == nil)
    }

    /// The real start: gone is told after the process ended, or at once when there is none.
    func testGoneIsToldWithTheEndOfTheProcess() {
        final class Heard: @unchecked Sendable { var all: [String] = [], exit: (@Sendable (Int32) -> Void)? }       // one thread
        let heard = Heard()
        let spawner = MemoryToolStart.telling({ heard.all.append("gone") }) { _, onExit in
            heard.exit = onExit
            return StageChild(pid: 0, end: {})
        }
        XCTAssertTrue(spawner(0) { heard.all.append("exit \($0)") } != nil)
        XCTAssertEqual(heard.all, [])
        heard.exit?(9)
        XCTAssertEqual(heard.all, ["exit 9", "gone"])
        XCTAssertTrue(MemoryToolStart.telling({ heard.all.append("none") }, { _, _ in nil })(0) { _ in } == nil)
        XCTAssertEqual(heard.all, ["exit 9", "gone", "none"])
    }

    /// Else the turn stays taken until Prosper starts again, and Process Lab opens nothing more.
    func testGoneIsAlsoToldWhenNothingWasEverStarted() {
        final class Heard: @unchecked Sendable {
            private let lock = NSLock()
            private var said: [String] = []
            var all: [String] { lock.withLock { said } }
            func add(_ word: String) { lock.withLock { said.append(word) } }
        }
        for isStarted in [true, false] {
            let heard = Heard(), told = expectation(description: "gone")
            // macOS has no pipe for it, or it is closed before its start. This program is never asked for.
            let tool = MemoryToolStart.make(pid: 1, .init(unique: 1, version: 1), path: "/nowhere/Made Up", asker: "", session: .none, reach: .lab, program: "/nowhere/tool",
                                            pair: { nil }, { _ in heard.add("over") }, gone: {
                                                heard.add("gone")
                                                told.fulfill()
                                            })
            if isStarted { tool.start() }
            tool.stop()
            wait(for: [told], timeout: 30)
            XCTAssertEqual(heard.all, ["over", "gone"], "once, after the last word")
        }
    }

    func testEveryToolOfProsperStandsInTheOneRow() throws {
        let text = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/ProcessLab/ProcessLabTool.swift"), encoding: .utf8)
        XCTAssertTrue(text.contains("turns: ProcessLabTurns = .shared,"))
        XCTAssertTrue(text.contains("clock: clock, turns: turns, news: news) { session, gone in"))
        XCTAssertTrue(text.contains("program: program, news, gone: gone)"))
    }
}
