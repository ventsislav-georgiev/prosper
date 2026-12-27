import Darwin
import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3062: programs in the helper, over the real pipe: started, kept, let go. All made up: no program starts here.
final class StageAppsTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let bundle = "/Applications/Example.app"

    func testEachRequestAndItsAnswer() throws {
        let rig = try Rig()
        XCTAssertEqual(rig.ask(1, .windows), .windows([], foreign: 0, more: 0))
        let app = StageAppID(pid: 100, started: 1000)
        XCTAssertEqual(rig.ask(2, .open(bundle: bundle, file: "/Users/example/a.txt")), .opened(app, windows: 1))
        XCTAssertEqual(rig.runner.log, ["start \(bundle) with /Users/example/a.txt", "move 1000"])
        XCTAssertEqual(rig.ask(3, .windows), .windows([StageWindow(id: 1000, app: app, rect: Rig.inside, isInside: true, stays: false)], foreign: 0, more: 0))
        XCTAssertEqual(rig.ask(4, .bringHome(app)), .home(left: 0))
        XCTAssertEqual(rig.rect(1000), Rig.home)
        XCTAssertEqual(rig.ask(5, .quit(app)), .ended, "still ours, so it can be asked")
        XCTAssertEqual(rig.runner.asked("quit"), ["quit 100"])
        XCTAssertEqual(rig.runner.watched, [])
        XCTAssertFalse(rig.news.contains(.ended(app)), "the answer has said it")
    }

    func testWithoutTheRightNothingIsStarted() throws {
        var state = StageFakeRunner.State()
        state.mayMove = false
        let rig = try Rig(state)
        XCTAssertEqual(rig.ask(1, .open(bundle: bundle, file: nil)), .refused(.noRight))
        XCTAssertEqual(rig.runner.log, [])
        XCTAssertTrue(StageRefusal.noRight.words.contains("Accessibility"))
    }

    func testAnAppThatRunsIsLeftAlone() throws {
        var state = StageFakeRunner.State()
        state.running = ["/Applications/Other.app"]
        let rig = try Rig(state)
        XCTAssertEqual(rig.ask(1, .open(bundle: "/Applications/Other.app", file: nil)), .alreadyOpen)
        XCTAssertEqual(rig.runner.log, [])
        rig.open()
        XCTAssertEqual(rig.ask(2, .open(bundle: bundle + "/", file: nil)), .alreadyOpen, "one of ours, before macOS lists it")
        XCTAssertEqual(rig.runner.asked("start").count, 1)
    }

    func testTheFifthAppIsRefused() throws {
        let rig = try Rig()
        for n in 0..<4 { rig.open("Example\(n)", pid: 100 + Int32(n)) }
        XCTAssertEqual(rig.ask(9, .open(bundle: bundle, file: nil)), .refused(.tooMany))
        XCTAssertEqual(rig.runner.asked("start").count, 4)
    }

    func testARequestBeforeTheDisplayAndANumberTwice() throws {
        let early = try Rig(isReady: false) { $0.settle = 1 }
        XCTAssertEqual(early.ask(1, .open(bundle: bundle, file: nil)), .refused(.noDisplay))
        XCTAssertEqual(early.runner.log, [])

        var state = StageFakeRunner.State()
        state.answers = false
        let rig = try Rig(state)
        rig.say(.request(1, .open(bundle: bundle, file: nil)))
        rig.say(.request(1, .windows))
        XCTAssertEqual(rig.exits.wait(5), [.broken])
        XCTAssertFalse(rig.maker.isHeld)
    }

    func testAPidThatWasThereBeforeIsNotOurs() throws {
        var state = StageFakeRunner.State()
        state.next = 90   // the program of the person
        let rig = try Rig(state)
        XCTAssertEqual(rig.ask(1, .open(bundle: bundle, file: nil)), .refused(.notStarted))
        rig.say(.stop)
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual(rig.runner.log, ["start \(bundle)"])
    }

    func testAStartThatFailsOrIsTooLate() throws {
        var state = StageFakeRunner.State()
        state.next = nil
        XCTAssertEqual(try Rig(state).ask(1, .open(bundle: bundle, file: nil)), .refused(.notStarted))

        state.answers = false
        let late = try Rig(state) { $0.apps.start = 0.1 }
        XCTAssertEqual(late.ask(1, .open(bundle: bundle, file: nil)), .refused(.notStarted))
        late.runner.change { $0.processes[100] = 1000; $0.windows = [StageListed(id: 1000, pid: 100, layer: 0, rect: StageFakeRunner.first)] }
        late.runner.answerStart(100)
        XCTAssertEqual(late.ask(2, .windows), .windows([], foreign: 0, more: 0))
        XCTAssertEqual(late.runner.log, ["start \(bundle)"], "not moved and not asked to quit")
    }

    func testAnAppWithoutAWindowIsOpenAfterTheTimeOfAStart() throws {
        var state = StageFakeRunner.State()
        state.showsWindow = false
        let rig = try Rig(state) { $0.apps.start = 0.1 }
        rig.open(windows: 0)
    }

    func testAnAppThatEndsBeforeItsFirstWindow() throws {
        var state = StageFakeRunner.State()
        state.showsWindow = false
        let rig = try Rig(state)
        rig.say(.request(1, .open(bundle: bundle, file: nil)))
        rig.until("watched") { rig.runner.watched == [100] }
        rig.runner.change { $0.processes[100] = nil }
        XCTAssertEqual(rig.hearWord(), .answer(1, .refused(.endedEarly)))
        XCTAssertEqual(rig.news, [], "Prosper never knew it")
        XCTAssertEqual(rig.runner.watched, [])
    }

    func testAnAppThatEndsIsToldOnce() throws {
        let rig = try Rig(), app = rig.open()
        rig.runner.change(tell: 100) { $0.processes[100] = nil; $0.windows = [] }
        rig.heard("its end") { $0 == .ended(app) }
        XCTAssertNil(rig.hear(0.15))
        XCTAssertEqual(rig.ask(2, .quit(app)), .refused(.notOurs))
    }

    /// Another program has the pid now, with a window where ours was not.
    func testAPidUsedAgainIsAnotherProgram() throws {
        let rig = try Rig(), app = rig.open(), other = StageRect(x: 5, y: 60, width: 500, height: 400)!
        let before = rig.runner.log
        rig.runner.change(tell: 100) { $0.processes[100] = 5555; $0.windows = [StageListed(id: 7, pid: 100, layer: 0, rect: other)] }
        rig.heard("the end of ours") { $0 == .ended(app) }
        XCTAssertEqual(rig.ask(2, .quit(app)), .refused(.notOurs))
        XCTAssertEqual(rig.ask(3, .bringHome(app)), .refused(.notOurs))
        XCTAssertEqual(rig.ask(4, .windows), .windows([], foreign: 0, more: 0))
        XCTAssertEqual(rig.runner.log, before, "not moved, not asked to quit")
        XCTAssertEqual(rig.rect(7), other)
    }

    /// The same, seen first by the request itself: no notice and no look came before.
    func testAPidUsedAgainIsSeenByTheRequestItself() throws {
        let rig = try Rig { $0.apps.slow = 60 }, app = rig.open()
        rig.until("calm") { rig.hear(0.2) == nil }
        rig.runner.change { $0.processes[100] = 5555 }
        XCTAssertEqual(rig.ask(2, .quit(app)), .refused(.notOurs))
        XCTAssertEqual(rig.runner.asked("quit"), [])
    }

    // MARK: Quit

    func testAnAppThatDoesNotQuitGoesHomeAndIsNoLongerOurs() throws {
        var state = StageFakeRunner.State()
        state.quits = false
        let rig = try Rig(state), app = rig.open()
        rig.say(.request(2, .quit(app)))
        XCTAssertEqual(rig.ask(3, .quit(app)), .refused(.busy))
        XCTAssertEqual(rig.hearWord(), .answer(2, .stillOpen(left: 0)))
        XCTAssertEqual(rig.rect(1000), Rig.home)
        XCTAssertEqual(rig.runner.watched, [])
        XCTAssertEqual(rig.ask(4, .quit(app)), .refused(.notOurs))
        XCTAssertEqual(rig.runner.asked("quit"), ["quit 100"], "asked once, and never by force")
        XCTAssertNotNil(rig.runner.now.processes[100])
    }

    func testAnAppThatDoesNotQuitAndWhoseWindowWillNotGoHome() throws {
        var state = StageFakeRunner.State()
        state.quits = false
        let rig = try Rig(state), app = rig.open()
        rig.runner.change { $0.fixed = [1000] }
        XCTAssertEqual(rig.ask(2, .quit(app)), .stillOpen(left: 1))
    }

    func testAnAppThatEndsWhileItGoesHome() throws {
        let rig = try Rig { $0.apps.home = 5 }, app = rig.open()
        rig.runner.change { $0.fixed = [1000] }
        rig.say(.request(2, .bringHome(app)))
        rig.until("asked home") { rig.runner.asked("move").count > 1 }
        rig.runner.change { $0.processes[100] = nil; $0.windows = [] }
        XCTAssertEqual(rig.hearWord(), .answer(2, .ended))
    }

    // MARK: #3112: a window that would not go home is asked again

    func testASecondBringHomeAsksAgainAndMovesNoneThatIsHome() throws {
        let rig = try Rig(), app = rig.open()
        rig.runner.change(tell: 100) { $0.windows.append(StageListed(id: 1001, pid: 100, layer: 0, rect: StageFakeRunner.first)) }
        rig.until("both inside") { rig.rect(1001) == Rig.inside }
        rig.runner.change { $0.fixed = [1000] }
        XCTAssertEqual(rig.ask(2, .bringHome(app)), .home(left: 1))
        XCTAssertEqual(rig.rect(1001), Rig.home)
        let moves = rig.runner.asked("move 1001").count
        rig.runner.change { $0.fixed = [] }
        XCTAssertEqual(rig.ask(3, .bringHome(app)), .home(left: 0))
        XCTAssertEqual(rig.rect(1000), Rig.home)
        XCTAssertEqual(rig.runner.asked("move 1001").count, moves, "it was home")
    }

    func testAStopAfterAFailedWayHomeAsksAgain() throws {
        let rig = try Rig { $0.leave = 20 }, app = rig.open()
        rig.runner.change { $0.fixed = [1000] }
        XCTAssertEqual(rig.ask(2, .bringHome(app)), .home(left: 1))
        rig.runner.change { $0.fixed = [] }
        rig.say(.stop)
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual(rig.rect(1000), Rig.home)
        XCTAssertFalse(rig.news.contains { if case .left = $0 { true } else { false } })
    }

    // MARK: #3112: one app, two paths

    func testAnAppAndALinkToItAreOneApp() throws {
        let dir = tempDir(), real = dir.appendingPathComponent("Real/Example.app").path
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        func link(_ name: String, to path: String) throws -> String {
            let link = dir.appendingPathComponent(name).path
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
            return link
        }
        let straight = try link("Link.app", to: real), folder = try link("Folder", to: dir.appendingPathComponent("Real").path) + "/Example.app"
        let twice = try link("Twice.app", to: straight), one = StageBundle.resolved(real)
        XCTAssertTrue(one.hasSuffix("/Real/Example.app"), one)
        for path in [straight, folder, twice, real + "/"] { XCTAssertEqual(StageBundle.resolved(path), one, path) }
        let other = "/System/Volumes/Data" + one
        XCTAssertTrue(FileManager.default.fileExists(atPath: other), "the same folder, and no link")
        XCTAssertEqual(StageBundle.resolved(other), one)

        var state = StageFakeRunner.State()
        state.answers = false   // the first is still starting
        let rig = try Rig(state)
        rig.say(.request(1, .open(bundle: straight, file: nil)))
        for (n, path) in [real, straight, folder, twice, real + "/"].enumerated() {
            XCTAssertEqual(rig.ask(UInt32(n) + 2, .open(bundle: path, file: nil)), .alreadyOpen, path)
        }
        XCTAssertEqual(rig.runner.log, ["start \(one)"])

        state.running = [one]
        let running = try Rig(state)
        XCTAssertEqual(running.ask(1, .open(bundle: twice, file: nil)), .alreadyOpen, "the copy of the person")
        XCTAssertEqual(running.runner.log, [])
    }

    func testALinkThatLeadsNowhereIsRefusedLikeAnAppThatIsNotThere() throws {
        let dir = tempDir(), nowhere = dir.appendingPathComponent("Nowhere.app").path, circle = dir.appendingPathComponent("Circle.app").path
        try FileManager.default.createSymbolicLink(atPath: nowhere, withDestinationPath: dir.appendingPathComponent("gone").path)
        try FileManager.default.createSymbolicLink(atPath: circle, withDestinationPath: circle)
        var state = StageFakeRunner.State()
        state.next = nil   // what macOS says to a path without an app
        let rig = try Rig(state)
        for (n, path) in [nowhere, circle, dir.appendingPathComponent("Missing.app").path].enumerated() {
            XCTAssertEqual(rig.ask(UInt32(n) + 1, .open(bundle: path, file: nil)), .refused(.notStarted), path)
        }
    }

    // MARK: #3112: an app that opens late

    func testAnAppThatOpensAfterItsStartWasGivenUpIsToldOnceAndLeftAlone() throws {
        for (pid, isThere, isTold) in [(100, true, true), (nil, false, false), (100, false, false), (90, true, false)] as [(Int32?, Bool, Bool)] {
            var state = StageFakeRunner.State()
            state.answers = false
            let rig = try Rig(state) { $0.apps.start = 0.1 }
            XCTAssertEqual(rig.ask(7, .open(bundle: bundle, file: nil)), .refused(.notStarted))
            if isThere, pid == 100 {
                rig.runner.change { $0.processes[100] = 1000; $0.windows = [StageListed(id: 1000, pid: 100, layer: 0, rect: StageFakeRunner.first)] }
            }
            rig.runner.answerStart(pid)
            if isTold { XCTAssertEqual(rig.hear(), .news(.openedLate(7))) }
            XCTAssertNil(rig.hear(0.1), "nothing more; \(String(describing: pid)) there: \(isThere)")
            rig.say(.stop)
            XCTAssertEqual(rig.hear(), .stopped)
            XCTAssertEqual(rig.runner.log, ["start \(bundle)"], "not moved, not asked to quit")
        }
    }

    // MARK: Stop, Prosper gone, display gone

    func testAStopBeforeMacOSHasStartedTheApp() throws {
        var state = StageFakeRunner.State()
        state.answers = false
        let rig = try Rig(state)
        rig.say(.request(1, .open(bundle: bundle, file: nil)))
        rig.until("asked") { !rig.runner.log.isEmpty }
        rig.say(.stop)
        XCTAssertEqual(rig.hear(), .stopped, "and no answer to the open; Prosper itself knows of it")
        XCTAssertEqual(rig.exits.wait(5), [.done])
        rig.runner.change { $0.processes[100] = 1000 }
        rig.runner.answerStart(100)
        usleep(30_000)
        XCTAssertEqual(rig.runner.log, ["start \(bundle)"])
        XCTAssertEqual(rig.runner.watched, [])
    }

    func testAStopBeforeAndAfterTheFirstWindow() throws {
        for shows in [false, true] {
            var state = StageFakeRunner.State()
            state.showsWindow = shows
            state.fixed = [1000]   // so the open is not answered yet
            let rig = try Rig(state) { $0.apps.refuses = 60 }
            rig.say(.request(1, .open(bundle: bundle, file: nil)))
            rig.until("started") { rig.runner.watched == [100] && (!shows || !rig.runner.asked("move").isEmpty) }
            rig.say(.stop)
            XCTAssertEqual(rig.hearWord(), .stopped)
            XCTAssertEqual(rig.exits.wait(5), [.done])
            XCTAssertEqual(rig.runner.asked("quit"), [], "a stop asks no program to quit")
            XCTAssertEqual(rig.runner.watched, [])
        }
    }

    func testWindowsGoHomeBeforeTheDisplayGoes() throws {
        let rig = try Rig { ($0.leave, $0.apps.refuses) = (20, 60) }   // a slow Mac: it must not count as staying meanwhile
        rig.open()
        rig.runner.change { $0.fixed = [1000] }
        rig.say(.stop)
        rig.until("asked home") { rig.runner.asked("move").count > 1 }
        usleep(50_000)
        XCTAssertTrue(rig.maker.isHeld, "the display waits for the window")
        rig.runner.change { $0.fixed = [] }
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual(rig.rect(1000), Rig.home)
        XCTAssertEqual(rig.maker.log, ["make 9", "let go"])
        XCTAssertFalse(rig.news.contains(.left(windows: 0)))
    }

    func testAWindowThatWillNotGoHomeIsToldAndTheDisplayStillGoes() throws {
        let rig = try Rig { $0.leave = 0.4 }
        rig.open()
        rig.runner.change { $0.fixed = [1000] }
        rig.say(.stop)
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual(rig.news.last, .left(windows: 1))
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertFalse(rig.maker.isHeld)
    }

    /// The shipped limits of the server, whose lifeline ends it after 1.5 s.
    func testProsperGoneWithTwoAppsHeld() throws {
        for fixed in [false, true] {
            let rig = try Rig()
            rig.open("One")
            rig.open("Two", pid: 101)
            if fixed { rig.runner.change { $0.fixed = [1000] } }
            let gone = Date()
            rig.shut()
            XCTAssertEqual(rig.exits.wait(5), [.done])
            XCTAssertLessThan(Date().timeIntervalSince(gone), 1.4)
            XCTAssertEqual(rig.rect(1010), Rig.home)
            XCTAssertEqual(rig.rect(1000), fixed ? Rig.inside : Rig.home)
            XCTAssertEqual(rig.runner.asked("quit"), [])
            XCTAssertFalse(rig.maker.isHeld)
        }
    }

    func testProsperGoneDuringAStopShortensTheWayHome() throws {
        let rig = try Rig { $0.leave = 60 }
        rig.open()
        rig.runner.change { $0.fixed = [1000] }
        rig.say(.stop)
        rig.until("asked home") { rig.runner.asked("move").count > 1 }
        rig.shut()
        XCTAssertEqual(rig.exits.wait(3), [.done])
    }

    func testTheDisplayTakenAwaySendsTheWindowsHome() throws {
        let rig = try Rig()
        rig.open()
        rig.maker.change { held, _ in held = nil }
        guard case .failed(let reason)? = rig.hearWord() else { return XCTFail("no reason") }
        XCTAssertTrue(reason.contains("took the invisible display away"))
        XCTAssertEqual(rig.exits.wait(5), [.failed])
        XCTAssertEqual(rig.rect(1000), Rig.home)
    }

    func testTheLimitsFitInEachOther() {
        let server = StageServerLimits()
        XCTAssertLessThan(server.leaveAlone, 1.5, "the lifeline in main.swift")
        XCTAssertLessThan(server.homeShare, 1)
        XCTAssertGreaterThan(server.leave * (1 - server.homeShare), 1, "the display is off the list in this time")
    }

    // MARK: The try by hand, with everything made up

    func testTheTryMeasuresTimesAndCountsOnly() {
        final class Clock: @unchecked Sendable { var now = 100.0 }
        let clock = Clock(), maker = StageFakeDisplay(), fake = StageFakeRunner()
        _ = maker.make(StageOrder(serial: 9))
        let watch = StageTryRunner(fake, maker: maker) { clock.now }
        XCTAssertEqual(watch.report.first, "macOS answered: never")
        watch.start(bundle: bundle, file: nil) { _ in }
        let app = StageAppID(pid: 100, started: 1000)
        clock.now += 0.02
        _ = watch.windows()   // on the main display
        fake.change { $0.front = 100 }
        _ = watch.front()
        clock.now += 0.03
        watch.move(1000, of: app, to: StageAppsRig.inside, resized: false)
        watch.giveFront(to: StageAppID(pid: 90, started: 900))
        _ = watch.windows()
        clock.now += 0.5
        _ = (watch.windows(), watch.front())
        watch.quit(app)
        clock.now += 0.2
        _ = watch.started(100)
        XCTAssertEqual(watch.report, ["macOS answered: 0 ms", "first window: 20 ms", "on a real display: 30 ms", "moves: 1", "took the front: 20 ms",
                                      "given back: 30 ms, seen back: 530 ms", "ended after the request to quit: 200 ms"])
    }

    func testTheTryNeedsItsSecondWord() {
        XCTAssertEqual(StageProgram.from(["--try-app", bundle, "5", "--make-a-real-display"]), .tryApp(bundle: bundle, seconds: 5, types: false))
        XCTAssertEqual(StageProgram.from(["--try-app", bundle, "5", "--make-a-real-display", "--type-and-click"]), .tryApp(bundle: bundle, seconds: 5, types: true))
        XCTAssertNil(StageProgram.from(["--try-app", bundle, "5", "--type-and-click"]))
        XCTAssertNil(StageProgram.from(["--try-app", bundle, "5", "--make-a-real-display", "--other"]))
        XCTAssertNil(StageProgram.from(["--try-app", bundle, "5", "--make-a-real-display", "--type-and-click", "x"]))
        for refused in [["--try-app", bundle, "5"], ["--try-app", bundle, "5", "--yes"], ["--try-app", "Example.app", "5", "--make-a-real-display"],
                        ["--try-app", bundle, "0", "--make-a-real-display"], ["--try-app", bundle, "21", "--make-a-real-display"], ["--try-app", bundle, "x", "--make-a-real-display"]] {
            XCTAssertNil(StageProgram.from(refused), "\(refused)")
        }
    }
}
