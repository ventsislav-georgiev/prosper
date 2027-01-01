import AppKit
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3639: "Try Again" takes only what failed. Every program, signal and setting here is made up (`FakeSignals`).
@MainActor
final class ProcessEndAgainTests: XCTestCase {
    private typealias Rig = ProcessSuspendTests.Rig

    private func row(_ pid: Int32, parent: Int32 = 0, start: Int = 10, _ name: String, _ state: ProcessState = .running) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: ProcessCellContent.ownUser,
                   user: "example", state: state, nice: 0, name: name, path: "/Users/example/bin/\(name)", numbers: nil, rates: nil)
    }
    private var rows: [ProcessRow] { [row(12, "tab"), row(13, "worker"), row(14, "helper", .stopped), row(15, "other")] }
    private func ids(_ pids: Int32...) -> [ProcessIdentity] { pids.compactMap { pid in rows.first { $0.id.pid == pid }?.id } }
    private func rig(_ rows: [ProcessRow]? = nil) -> Rig {
        let r = Rig(rows ?? self.rows)
        addTeardownBlock { @MainActor in r.actions.stop() }
        return r
    }
    /// Done, and its wait is over.
    private func act(_ r: Rig, _ action: ProcessAction, _ ids: [ProcessIdentity], ended: [Int32] = []) async {
        let waited = r.waited, waits = r.clock.waits.count
        r.actions.ask(action, ids)
        if r.actions.question != nil { r.actions.answer(true) }
        ended.forEach { r.fake.end($0) }
        await eventually("it waits") { r.clock.waits.count > waits }
        r.clock.go()
        await eventually("it looked") { r.waited > waited }
    }
    private func failed(_ r: Rig) -> [Int32] { r.actions.failed.map(\.id.pid) }

    // MARK: who is taken

    func testTwoOfThreeFailedAndOnlyTheyGetTheSignalAgain() async {
        let r = rig()
        await act(r, .end, ids(12, 13, 15), ended: [15])
        XCTAssertEqual(failed(r), [12, 13])
        XCTAssertEqual(ProcessActions.againTitle(r.actions.failed.count), "Try Again (2)")
        XCTAssertEqual(ProcessActions.againSpoken(r.actions.failed), "Try to end 2 programs again")
        let lines = r.notes
        r.actions.tryAgain()
        r.actions.tryAgain()
        XCTAssertEqual(r.actions.question?.title, "End 2 programs?")
        XCTAssertEqual(r.actions.question?.names, ["tab (12)", "worker (13)"])
        XCTAssertEqual(r.fake.sent, ["12 TERM", "13 TERM", "15 TERM"], "nothing before the answer")
        XCTAssertEqual(r.notes, lines)
        r.actions.answer(true)
        r.actions.tryAgain()
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent.dropFirst(3), ["12 TERM", "13 TERM"], "pressed twice, once")
        XCTAssertEqual(r.notes, [], "their lines go when it begins")
        XCTAssertEqual(failed(r), [])
        r.fake.end(13)
        let waited = r.waited
        r.clock.go()
        await eventually("it looked again") { r.waited > waited }
        XCTAssertEqual(r.notes, ["tab (12) is still running 5 seconds after End"], "one line for what failed again")
        XCTAssertEqual(ProcessActions.againTitle(r.actions.failed.count), "Try Again")
        XCTAssertEqual(ProcessActions.againSpoken(r.actions.failed), "Try to end 1 program again")
    }

    func testOneThatEndedAndOneWhoseNumberIsAnotherProgramsAreNotTaken() async {
        let r = rig()
        await act(r, .end, ids(12, 13, 15))
        XCTAssertEqual(failed(r), [12, 13, 15])
        r.fake.end(13)
        r.fake.starts[15] = 99
        r.actions.tryAgain()                            // before the next reading
        XCTAssertEqual(r.actions.question?.title, "End tab (12)?")
        r.actions.answer(false)
        XCTAssertEqual(failed(r), [12])
        r.show([row(12, "tab"), row(15, start: 99, "new")])
        XCTAssertEqual(failed(r), [12])
        r.fake.end(12)
        r.show([row(15, start: 99, "new")])
        XCTAssertEqual(failed(r), [], "no button is left")
    }

    func testWhatIsRefusedForGoodIsNotCounted() async {
        let r = rig(rows + [row(20, "rootd"), row(21, "Dock"), row(4242, "Prosper")])
        r.fake.roots = [20]
        for (pid, action) in [(20, .end), (21, .suspend), (4242, .forceEnd)] as [(Int32, ProcessAction)] {
            r.actions.ask(action, [row(pid, "").id])
        }
        XCTAssertEqual(r.notes.count, 3)
        XCTAssertEqual(failed(r), [])
        r.actions.tryAgain()
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.fake.sent, [])
        await act(r, .end, ids(12, 13))
        XCTAssertEqual(failed(r), [12, 13])
        r.fake.roots.insert(13)                          // it became an administrator's
        r.show(rows)
        XCTAssertEqual(failed(r), [12])
        // A line that is not about a failed action, and one of a rule that says no for good.
        r.actions.clearNotes()
        r.actions.tell(ids(12)[0], "a word")
        r.actions.say([.refused(EndTarget(id: ids(15)[0], name: "other"), "it is part of macOS")], .background(true), isFinal: true)
        XCTAssertEqual(r.notes.count, 2)
        XCTAssertEqual(failed(r), [])
    }

    func testAnAppAndItsHelperAreTriedTogether() {
        let some = [row(300, "Browser"), row(301, parent: 300, "page")], r = rig(some)
        r.fake.bundles = [300: URL(fileURLWithPath: "/Applications/Browser.app")]
        r.fake.refusesQuit = [300]
        r.actions.ask(.end, some.map(\.id))
        r.actions.answer(true)
        XCTAssertEqual(failed(r).sorted(), [300, 301])
        r.actions.tryAgain()
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "300 QUIT"], "nothing for the helper while its app is there")
        XCTAssertEqual(r.notes.count, 2, "one line each")
    }

    // MARK: the same action

    func testThePriorityKeepsItsValue() {
        let r = rig()
        r.fake.denied = [13, 15]
        r.actions.ask(.lower(20), ids(12, 13, 15))
        r.actions.answer(true)
        XCTAssertEqual(failed(r), [13, 15])
        r.fake.denied = []
        r.actions.tryAgain()
        XCTAssertEqual(r.actions.question?.title, "Lower the priority of 2 programs to Low?")
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent.dropFirst(3), ["13 NICE 20", "15 NICE 20"])
        XCTAssertEqual(r.notes, [])
    }

    func testWhatAsksNothingAsksNothingNow() async {
        let r = rig()
        r.fake.deaf = [14]
        await act(r, .resume, ids(14))
        XCTAssertEqual(r.notes, ["helper (14) is still suspended 1 second after Resume"])
        r.actions.tryAgain()
        r.actions.tryAgain()
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.fake.sent, ["14 CONT", "14 CONT"], "pressed twice, once")
        r.fake.stuck = [12, 13]
        r.actions.toggleBackground(ids(12, 13))
        XCTAssertEqual(failed(r), [12, 13])
        XCTAssertEqual(ProcessActions.againSpoken(r.actions.failed), "Try to put 2 programs in the background again")
        r.fake.stuck = []
        r.fake.background = [12]                        // by another hand
        r.actions.tryAgain()
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.fake.sent.dropFirst(4), ["13 BACK on"], "never out of it")
        XCTAssertEqual(failed(r), [])
    }

    func testEachActionHasItsOwnQuestionAndCancelIsForTheRest() async {
        let r = rig()
        r.fake.deaf = [14]
        await act(r, .forceEnd, ids(15))
        await act(r, .end, ids(12))
        await act(r, .resume, ids(14))
        XCTAssertEqual(failed(r), [15, 12, 14])
        let sent = r.fake.sent.count
        r.actions.tryAgain()
        XCTAssertEqual(r.fake.sent.dropFirst(sent), ["14 CONT"], "it asks nothing, so it goes first")
        XCTAssertEqual(r.actions.question?.title, "Force End other (15)?")
        r.actions.answer(false)
        XCTAssertTrue(r.actions.question == nil, "no second question after Cancel")
        XCTAssertEqual(failed(r), [15, 12])
        r.actions.tryAgain()
        r.actions.answer(true)
        XCTAssertEqual(r.actions.question?.title, "End tab (12)?")
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent.dropFirst(sent + 1), ["15 KILL", "12 TERM"])
        XCTAssertTrue(r.actions.question == nil)
    }

    func testOneThatEndsUnderTheFirstQuestionIsNotAskedAboutNext() async {
        let r = rig()
        await act(r, .forceEnd, ids(15))
        await act(r, .end, ids(12))
        r.actions.tryAgain()
        r.fake.end(12)
        r.actions.answer(true)
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.fake.sent, ["15 KILL", "12 TERM", "15 KILL"])
    }

    func testRestartAsksForOneAppAtATime() {
        let some = [row(300, "Browser"), row(400, "Notebook")], r = rig(some)
        r.fake.bundles = [300: URL(fileURLWithPath: "/Applications/Browser.app"), 400: URL(fileURLWithPath: "/Applications/Notebook.app")]
        r.fake.refusesQuit = [300, 400]
        for one in some {
            r.actions.ask(.restart, [one.id])
            r.actions.answer(true)
        }
        XCTAssertEqual(failed(r), [300, 400])
        r.actions.tryAgain()
        XCTAssertEqual(r.actions.question?.title, "Restart Browser (300)?")
        r.actions.answer(true)
        XCTAssertEqual(r.actions.question?.title, "Restart Notebook (400)?")
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["300 QUIT", "400 QUIT", "300 QUIT", "400 QUIT"])
        XCTAssertEqual(failed(r), [300, 400])
    }

    // MARK: the window

    func testTheWindowClosesUnderTheQuestion() async {
        let r = rig()
        await act(r, .end, ids(12, 13))
        r.actions.tryAgain()
        XCTAssertTrue(r.actions.question != nil)
        r.actions.stop()
        r.actions.answer(true)
        r.actions.tryAgain()
        XCTAssertEqual(r.fake.sent, ["12 TERM", "13 TERM"])
        XCTAssertTrue(r.actions.question == nil && r.actions.trying.isEmpty && r.actions.failed.isEmpty)
    }

    /// The window of one program reads before it acts without a question: what comes next waits for that, and Clear ends it.
    func testWhatComesNextWaitsForTheReading() async {
        for isCleared in [false, true] {
            let r = rig()
            await act(r, .end, ids(15))
            await act(r, .forceEnd, ids(12))
            r.actions.asks = { false }
            r.actions.readsBelow = true
            r.fake.listed = rows
            r.fake.isHeld = true
            r.actions.tryAgain()
            await eventually("it reads") { r.fake.lists == 1 }
            XCTAssertTrue(r.actions.question == nil)
            if isCleared { r.actions.clearNotes() }
            r.fake.isHeld = false
            await eventually("sent") { r.fake.sent.count == 3 }
            XCTAssertEqual(r.fake.sent, ["15 TERM", "12 KILL", "15 TERM"])
            XCTAssertEqual(r.actions.question?.title, isCleared ? nil : "Force End tab (12)?")
        }
    }

    /// A second question is a new card: the mark is on Cancel again and the keys are with it.
    func testTheNextQuestionStartsOnCancel() async throws {
        for still in [false, true] {
            let r = rig()
            await act(r, .end, ids(12))
            await act(r, .forceEnd, ids(15))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let view = NSHostingView(rootView: ProcessQuestionLayer(actions: r.actions).environment(\._accessibilityReduceMotion, still))
            window.contentView = view
            defer { window.contentView = nil }
            r.actions.giveKeys = { [weak window] in window?.makeFirstResponder(nil) }
            func find(_ view: NSView) -> QuestionKeysView? { (view as? QuestionKeysView) ?? view.subviews.lazy.compactMap { find($0) }.first }
            func shade(_ title: String) async throws -> QuestionKeysView {
                await eventually(title) {
                    view.layoutSubtreeIfNeeded()
                    return find(view)?.accessibilityLabel()?.hasPrefix(title) == true
                }
                return try XCTUnwrap(find(view))
            }
            func press(_ code: UInt16, _ text: String, _ shade: QuestionKeysView) throws {
                shade.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                                   characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
            }
            r.actions.tryAgain()
            let first = try await shade("End tab (12)?")
            first.turn?()
            // The mark has moved when Space no longer means Cancel: the view has its new closures after the next pass.
            for _ in 0..<5 {
                view.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
            try press(49, " ", first)
            XCTAssertEqual(r.fake.sent, ["12 TERM", "15 KILL", "12 TERM"])
            let second = try await shade("Force End other (15)?")
            XCTAssertTrue(window.firstResponder === second, "the keys are with the new question")
            try press(49, " ", second)
            XCTAssertEqual(r.fake.sent.count, 3, "Space is Cancel")
            XCTAssertTrue(r.actions.question == nil)
        }
    }

    // MARK: the bar

    func testTheButtonIsThereOnlyForWhatFailedAndTheBarFits() {
        _ = ThemeStore.shared
        let many = (100..<400).map { row($0, "a program with quite a long name") }, r = rig(many)
        func width(_ proposed: CGFloat) -> CGFloat {
            let host = NSHostingController(rootView: ProcessEndResults(actions: r.actions).environment(\._accessibilityReduceMotion, true))
            return host.sizeThatFits(in: CGSize(width: proposed, height: 10_000)).width
        }
        func least() -> CGFloat { width(1) }
        let lines = many.map { EndNote.running(EndTarget(id: $0.id, name: $0.shownName), .end) }
        r.actions.say(lines, nil)
        let without = least()
        r.actions.say(lines, .end)
        XCTAssertEqual(ProcessActions.againTitle(r.actions.failed.count), "Try Again (300)")
        XCTAssertGreaterThan(least(), without + sz(60), "the button has its place left of Clear")
        // The narrowest window with this bar is the small one; a line keeps room for its text beside its own button.
        let narrowest = sz(ProcessSmallLayout.leastSize.width)
        let force = NSHostingController(rootView: ProcessButton(title: "Force End\u{2026}") {}).sizeThatFits(in: CGSize(width: 1, height: 100)).width
        XCTAssertGreaterThan(force, sz(40))
        XCTAssertLessThanOrEqual(width(narrowest), narrowest + 0.5)
        XCTAssertLessThanOrEqual(least() + force + sz(60), narrowest)
        r.actions.clearNotes()
        r.actions.say(Array(lines.prefix(3)), .end)     // without a scroll view
        XCTAssertEqual(r.actions.failed.count, 3)
        XCTAssertLessThanOrEqual(width(narrowest), narrowest + 0.5)
    }
}
