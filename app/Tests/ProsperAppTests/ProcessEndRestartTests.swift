import AppKit
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3156: an app and its helpers ended together, a Restart that is overtaken, and the programs below in the window of one
/// program. Every program, signal, request to quit and opening is made up (`FakeSignals`).
@MainActor
final class ProcessEndRestartTests: XCTestCase {
    private typealias Rig = ProcessSuspendTests.Rig
    private let browserFile = URL(fileURLWithPath: "/Applications/Browser.app"), notesFile = URL(fileURLWithPath: "/Applications/Notebook.app")

    private func row(_ pid: Int32, parent: Int32 = 0, start: Int = 10, _ name: String, path: String? = nil) -> ProcessRow {
        fakeProcess(pid, parent: parent, start: start, name: name, path: path)
    }
    /// 301 stands below the app 300; 302 is started by launchd, its file is in the app's bundle; 500 has nothing to do with it.
    private var rows: [ProcessRow] {
        [row(300, "Browser", path: "/Applications/Browser.app/Contents/MacOS/Browser"), row(301, parent: 300, "tab"),
         row(302, "drawing", path: "/Applications/Browser.app/Contents/Helpers/drawing"), row(500, "tool", path: "/Applications/Browser.apps/tool")]
    }
    private func rig(_ rows: [ProcessRow]? = nil, apps: [pid_t: URL]? = nil) -> Rig {
        let r = Rig(rows ?? self.rows)
        r.fake.bundles = apps ?? [300: browserFile]
        addTeardownBlock { @MainActor in r.actions.stop() }
        return r
    }
    private func ids(_ pids: Int32...) -> [ProcessIdentity] { rows.filter { pids.contains($0.id.pid) }.map(\.id) }
    private func end(_ r: Rig, _ ids: [ProcessIdentity], force: Bool = false) {
        r.actions.ask(force: force, ids)
        r.actions.answer(true)
    }
    /// The next `count` waits pass, one after the other.
    private func pass(_ r: Rig, _ count: Int) async {
        let before = r.clock.waits.count
        for n in 0..<count {
            await eventually("wait \(n)") { r.clock.waits.count >= before + n }
            r.clock.go()
        }
    }
    /// The clock runs until it is so.
    private func run(_ r: Rig, _ what: String, until isSo: () -> Bool) async {
        for _ in 0..<600 where !isSo() {
            r.clock.go()
            try? await Task.sleep(for: .milliseconds(3))
        }
        XCTAssertTrue(isSo(), what)
    }
    private func rest() async { try? await Task.sleep(for: .milliseconds(60)) }

    // MARK: 1. an app and its helpers

    func testTheAppIsAskedFirstAndItsHelpersEndAfterIt() async {
        let r = rig()
        end(r, rows.map(\.id))
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "500 TERM"], "nothing for its helpers while it is asked")
        await eventually("both wait") { r.clock.waits.count == 2 }
        XCTAssertEqual(r.clock.waits.sorted(), [.milliseconds(500), .seconds(5)])
        await run(r, "ten looks") { r.clock.waits.count >= 12 }
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "500 TERM"], "it may be asking about unsaved work")
        r.fake.end(300)
        await run(r, "ended after it") { r.fake.sent.count >= 4 }
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "500 TERM", "301 TERM", "302 TERM"])
    }

    func testTheAppStaysAndSoDoItsHelpers() async {
        let r = rig()
        end(r, ids(300, 301, 302))
        let line = "tab (301) was left alone: Browser (300) is still running"
        await run(r, "said") { r.notes.contains(line) }
        XCTAssertEqual(r.fake.sent, ["300 QUIT"])
        XCTAssertEqual(r.notes, ["Browser (300) is still running 5 seconds after End. It may be asking you something.", line,
                                 "drawing (302) was left alone: Browser (300) is still running"])
        XCTAssertEqual(r.actions.notes.map(\.offersForce), [true, true, true])
        r.fake.end(300)
        await rest()
        XCTAssertEqual(r.fake.sent, ["300 QUIT"], "it is over, also when the app ends later")
        r.show([])
        XCTAssertEqual(r.notes, [])
    }

    func testAHelperThatIsGoneOrIsAnotherProgramGetsNothing() async {
        let r = rig()
        end(r, ids(300, 301, 302))
        await eventually("both wait") { r.clock.waits.count == 2 }
        r.fake.end(301)
        r.fake.add(row(302, start: 99, "stranger"))
        r.fake.end(300)
        await run(r, "read again") { r.waited == 2 }
        XCTAssertEqual(r.fake.sent, ["300 QUIT"])
        XCTAssertEqual(r.notes, [])
    }

    func testALaterActionOnAHelperTakesItOut() async {
        let r = rig()
        end(r, ids(300, 301))
        end(r, ids(301), force: true)
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "301 KILL"])
        r.fake.end(300)
        await run(r, "looked") { r.waited >= 2 }
        await rest()
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "301 KILL"])
    }

    func testTheAppCannotBeAskedOrHasEnded() async {
        let r = rig()
        r.fake.refusesQuit = [300]
        end(r, ids(300, 301))
        await rest()
        XCTAssertEqual(r.fake.sent, ["300 QUIT"])
        XCTAssertEqual(r.notes, ["Browser (300) is still running: macOS did not take the request to quit",
                                 "tab (301) was left alone: Browser (300) is still running"])

        let gone = rig()
        gone.actions.ask(.end, ids(300, 301))
        gone.fake.add(row(300, start: 99, "stranger"))      // an app too, with the number of the old one
        gone.actions.answer(true)
        await eventually("nothing to wait for") { gone.fake.sent == ["301 TERM"] }
    }

    func testAnAppInAnAppAndThreeCopiesOfOne() async {
        let all = [row(300, "Browser"), row(400, parent: 300, "Notebook"), row(401, parent: 400, "spelling")]
        let r = rig(all, apps: [300: browserFile, 400: notesFile])
        end(r, all.map(\.id))
        XCTAssertEqual(r.fake.sent, ["300 QUIT"])
        r.fake.end(300)
        await run(r, "then the inner one") { r.fake.sent.count >= 2 }
        await rest()
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "400 QUIT"], "its own helper waits for it")
        r.fake.end(400)
        await run(r, "then its helper") { r.fake.sent.count >= 3 }
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "400 QUIT", "401 TERM"])

        let file = "/Applications/Browser.app/Contents/MacOS/Browser", copies = [300, 310, 320].map { row($0, "Browser", path: file) }
        let three = rig(copies, apps: [300: browserFile, 310: browserFile, 320: browserFile])
        end(three, copies.map(\.id))
        XCTAssertEqual(three.fake.sent, ["300 QUIT", "310 QUIT", "320 QUIT"], "none waits for another")
    }

    func testForceEndTakesAllAtOnceAndAClosedWindowEndsNothing() async {
        let r = rig()
        end(r, ids(300, 301, 302), force: true)
        XCTAssertEqual(r.fake.sent, ["300 KILL", "301 KILL", "302 KILL"])

        let closed = rig()
        end(closed, ids(300, 301))
        await eventually("both wait") { closed.clock.waits.count == 2 }
        closed.actions.stop()
        closed.fake.end(300)
        await eventually("no timer is left") { closed.clock.cancelled == 2 }
        await rest()
        XCTAssertEqual(closed.fake.sent, ["300 QUIT"])
    }

    // MARK: 2. and 4. Restart

    func testForceEndEndsARestartToo() async {
        for (isOther, isListed) in [(false, false), (true, false), (false, true)] {
            let r = rig(), clock = HandClock()
            let other = ProcessActions(signals: r.fake.signals, pause: { try await clock.wait($0) })        // the window of this program
            defer { other.stop() }
            other.take(rows, [])
            r.actions.ask(.restart, ids(300))
            r.actions.answer(true)
            if isListed {
                r.fake.stillListed = [300]
                r.fake.end(300)
                await run(r, "macOS lists it") { r.clock.waits.contains(.milliseconds(100)) }
            }
            let asker = isOther ? other : r.actions
            asker.ask(.forceEnd, ids(300))
            asker.answer(true)
            r.fake.end(300)
            r.fake.stillListed = []
            await run(r, "it is over") { r.actions.restarting.isEmpty }
            await rest()
            XCTAssertEqual(r.fake.opened, [], "other window \(isOther), listed \(isListed)")
            XCTAssertEqual(r.fake.sent, isListed ? ["300 QUIT"] : ["300 QUIT", "300 KILL"])

            let again = rig()               // the next Restart opens it
            again.actions.ask(.restart, ids(300))
            again.actions.answer(true)
            again.fake.end(300)
            await run(again, "opened") { !again.fake.opened.isEmpty }
        }
    }

    func testARefusedForceEndDoesNotStopARestart() async {
        let r = rig()
        r.actions.ask(.restart, ids(300))
        r.actions.answer(true)
        r.actions.ask(.forceEnd, ids(300))
        r.fake.roots = [300]
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["300 QUIT"])
        r.fake.end(300)
        await run(r, "opened") { r.fake.opened == ["Browser.app"] }
    }

    func testItIsOpenedOnlyWhenMacOSNoLongerListsTheOldOne() async {
        for letsGo in [true, false] {
            let r = rig()
            r.fake.stillListed = [300]
            r.fake.openError = letsGo ? nil : "It is still open."
            r.actions.ask(.restart, ids(300))
            r.actions.answer(true)
            r.fake.end(300)
            await eventually("the first look") { r.clock.waits.count == 1 }
            await pass(r, 3)
            await eventually("listed") { r.clock.waits.count == 4 }
            XCTAssertEqual(r.clock.waits.dropFirst(), [.milliseconds(100), .milliseconds(100), .milliseconds(100)])
            XCTAssertEqual(r.fake.opened, [], "not yet")
            if letsGo { r.fake.stillListed = [] }
            await run(r, "opened") { r.waited == 1 }
            XCTAssertEqual(r.fake.opened, ["Browser.app"], "once")
            XCTAssertEqual(r.clock.waits.count, letsGo ? 4 : 51)
            XCTAssertEqual(r.notes, letsGo ? [] : ["Browser (300) ended, but was not opened again: It is still open."])
        }
    }

    func testTheWindowClosesWhileMacOSListsTheOldOne() async {
        let r = rig()
        r.fake.stillListed = [300]
        r.actions.ask(.restart, ids(300))
        r.actions.answer(true)
        r.fake.end(300)
        await eventually("the first look") { r.clock.waits.count == 1 }
        r.clock.go()
        await eventually("listed") { r.clock.waits.count == 2 }
        r.actions.stop()
        r.fake.stillListed = []
        await eventually("no timer is left") { r.clock.cancelled == 1 }
        await rest()
        XCTAssertEqual(r.fake.opened, [])
    }

    // MARK: 6. the window of one program

    private enum Main { case closed, paused, open }
    private let launcher = fakeProcess(1, name: "launcher"), tool = fakeProcess(7, parent: 1, name: "tool")
    private var all: [ProcessRow] { [launcher, tool, fakeProcess(8, parent: 7, name: "below"), fakeProcess(9, parent: 8, name: "deeper"), fakeProcess(20, name: "other")] }

    /// The window of `tool`, never on screen, beside a main window in that state.
    private func detail(_ state: Main) async throws -> (ProcessDetailModel, FakeSignals) {
        let main = ProcessInspectorWindow(), feed = ProcessFeed(all), fake = FakeSignals(all), look = DetailFake()
        look.look = .there(tool, parent: launcher)
        main.present = { _ in }
        main.rememberFrame = { _ in }
        main.isCovered = { _ in false }
        main.makeModel = { feed.model(signals: fake.signals) }
        let windows = main.details
        windows.present = { _ in }
        windows.rememberFrame = { _, _ in }
        windows.keepFrame = { _ in }
        windows.isCovered = { _ in false }
        windows.makeModel = { [weak windows] row, reading in
            ProcessDetailModel(row: row, reading: reading, source: look.source, icon: { _, _ in nil }, signals: fake.signals,
                               isFed: { windows?.isFed() ?? false }, pause: { _ in try await look.wait() },
                               ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
        }
        main.extLive = true
        addTeardownBlock { @MainActor in fake.isHeld = false; main.extLive = false }
        if state != .closed {
            main.show()
            await eventually("first") { feed.waits.count == 1 }
            if state == .paused { main.model?.togglePause() }
        }
        XCTAssertTrue(windows.open(tool, state == .open ? all : []) == nil)
        let model = try XCTUnwrap(windows.model(tool.id))
        await eventually("it waits") { look.waits >= 1 }
        return (model, fake)
    }

    func testTheProgramsBelowAreSaidWithTheMainWindowClosedPausedAndOpen() async throws {
        for state in [Main.closed, .paused, .open] {
            let (model, fake) = try await detail(state)
            fake.listed = all
            for (number, force) in [false, true].enumerated() {
                model.actions.ask(force: force, [tool.id])
                XCTAssertTrue(model.actions.question != nil, "at once")
                await eventually("read") { fake.lists == number + 1 }
                await eventually("\(state)") { model.actions.question?.hidden == "2 programs below it are not ended." }
                model.actions.answer(false)
            }
            XCTAssertEqual(fake.sent, [])
        }
    }

    func testAReadingThatFailsOrComesLateSaysNothingWrong() async throws {
        let (model, fake) = try await detail(.closed)
        model.actions.ask(force: false, [tool.id])
        await eventually("read") { fake.lists == 1 }
        await rest()
        XCTAssertEqual(model.actions.question?.title, "End tool (7)?")
        XCTAssertTrue(model.actions.question?.hidden == nil, "it could not be read")
        model.actions.answer(false)

        fake.listed = all
        fake.isHeld = true
        model.actions.ask(force: false, [tool.id])
        await eventually("asked for") { fake.lists == 2 }
        model.actions.answer(false)
        fake.isHeld = false
        await rest()
        XCTAssertTrue(model.actions.question == nil, "the question has gone")

        fake.isHeld = true
        model.actions.ask(force: false, [tool.id])
        await eventually("asked for") { fake.lists == 3 }
        model.actions.answer(true)
        XCTAssertEqual(fake.sent, ["7 TERM"], "the answer does not wait for it")
        model.actions.ask(force: true, [tool.id])
        await eventually("asked for") { fake.lists == 4 }
        model.stop()
        fake.isHeld = false
        await rest()
        XCTAssertTrue(model.actions.question == nil)
    }

    func testTheMainWindowTakesNoReadingForAQuestion() async {
        let r = rig()
        r.actions.ask(.end, ids(300))
        await rest()
        XCTAssertEqual(r.fake.lists, 0)
    }
}
