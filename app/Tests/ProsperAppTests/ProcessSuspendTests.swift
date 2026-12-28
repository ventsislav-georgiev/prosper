import AppKit
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3093: Suspend, Resume and the actions on a whole tree. Every signal here is made up (`FakeSignals`).
@MainActor
final class ProcessSuspendTests: XCTestCase {
    @MainActor final class Rig {
        let fake: FakeSignals, clock = HandClock(), actions: ProcessActions
        var said: [String] = [], waited = 0, tree = FlatTree()

        init(_ rows: [ProcessRow], roots: Set<pid_t> = []) {
            fake = FakeSignals(rows)
            fake.roots = roots
            let clock = clock
            actions = ProcessActions(signals: fake.signals, pause: { try await clock.wait($0) })
            actions.announce = { [weak self] in self?.said.append($0) }
            actions.onWaited = { [weak self] in self?.waited += 1 }
            show(rows)
        }
        /// A reading, as the model hands it over.
        func show(_ rows: [ProcessRow], fitting: Set<ProcessIdentity>? = nil) {
            for row in rows where row.state == .stopped { fake.suspended.insert(row.id.pid) }
            actions.take(rows, tree.rows(of: rows, fitting: fitting))
        }
        var notes: [String] { actions.notes.map(\.text) }
        var menu: [NSMenuItem] { ProcessTableController.rowMenu(actions.selected, actions).items }
        /// What can be chosen of the entries that send a signal.
        func offered(_ ids: [ProcessIdentity]) -> [String] {
            ProcessTableController.rowMenu(ids, actions).items.dropFirst(2).dropLast(2).filter(\.isEnabled).map { $0.title.replacingOccurrences(of: "\u{2026}", with: "") }
        }
        func why(_ title: String, _ ids: [ProcessIdentity]) -> String? {
            ProcessTableController.rowMenu(ids, actions).items.first { $0.title.replacingOccurrences(of: "\u{2026}", with: "") == title }?.toolTip
        }
    }

    private func rig(_ rows: [ProcessRow], roots: Set<pid_t> = []) -> Rig {
        let r = Rig(rows, roots: roots)
        addTeardownBlock { @MainActor in r.actions.stop() }
        return r
    }

    private func row(_ pid: Int32, parent: Int32 = 0, start: Int = 10, _ name: String, _ state: ProcessState = .running) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: 501, user: "example",
                   state: state, nice: 0, name: name, path: nil, numbers: nil, rates: nil)
    }

    /// 11 > (12 > 13, 14), 15
    private var family: [ProcessRow] {
        [row(11, "browser"), row(12, parent: 11, "tab"), row(13, parent: 12, "worker"), row(14, parent: 11, "helper"), row(15, "other")]
    }

    // MARK: one program and several

    func testSuspendAsksOnceAndResumeDoesNot() async {
        let r = rig(family)
        r.actions.ask(.suspend, [family[4].id])
        XCTAssertEqual(r.said, ["Suspend other (15)? It stops until you resume it. Its windows do not answer."], "VoiceOver")
        XCTAssertEqual(r.actions.question?.verb, "Suspend")
        XCTAssertEqual(r.fake.sent, [], "asking stops nothing")
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["15 STOP"])
        await eventually("a second") { r.clock.waits == [.seconds(1)] }
        r.clock.go()
        await eventually("read again") { r.waited == 1 }
        XCTAssertEqual(r.said.last, "Suspended 1 program")
        XCTAssertEqual(r.notes, [], "no line when all went well")

        r.show(family.map { $0.id.pid == 15 ? row(15, "other", .stopped) : $0 })
        r.actions.ask(.resume, [family[4].id])
        XCTAssertTrue(r.actions.question == nil, "Resume needs no question")
        XCTAssertEqual(r.fake.sent, ["15 STOP", "15 CONT"])
        await eventually("a second") { r.clock.waits == [.seconds(1), .seconds(1)] }
        r.clock.go()
        await eventually("read again") { r.waited == 2 }
        XCTAssertEqual(r.said.last, "Resumed 1 program")
        XCTAssertEqual(r.notes, [])
    }

    func testNoStopsNothingAndAnAnswerCountsOnce() {
        let r = rig(family)
        r.actions.ask(.suspend, [family[4].id])
        r.actions.answer(false)
        XCTAssertEqual(r.fake.sent, [])
        r.actions.ask(.suspend, [family[4].id])
        r.actions.answer(true)
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["15 STOP"])
    }

    func testOnlyWhatCanChangeIsAskedAbout() {
        let rows = [row(21, "runs"), row(22, "stands", .stopped), row(23, "gone", .zombie), row(24, "sleeps", .sleeping), row(25, "rootd"), row(26, "Dock")]
        let r = rig(rows, roots: [25])
        r.actions.ask(.suspend, rows.map(\.id))
        XCTAssertEqual(r.actions.question?.title, "Suspend 2 programs?")
        XCTAssertEqual(r.actions.question?.names, ["runs (21)", "sleeps (24)"])
        XCTAssertEqual(r.actions.question?.warning, "They stop until you resume them. Their windows do not answer.")
        XCTAssertEqual(r.actions.question?.leftOut, ["rootd (25) is left alone: belongs to root",
                                                     "Dock (26) is left alone: without it you may not reach the window to resume it"])
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["21 STOP", "24 STOP"])
        r.actions.ask(.resume, rows.map(\.id))
        XCTAssertEqual(r.fake.sent, ["21 STOP", "24 STOP", "22 CONT"], "by the last reading, which has only this one suspended")
        r.actions.ask(.suspend, [rows[5].id])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.notes, ["Dock (26) was left alone: without it you may not reach the window to resume it"])
        let mixed = [row(22, "stands", .stopped), row(25, "rootd", .stopped)], s = rig(mixed, roots: [25])
        s.actions.ask(.resume, mixed.map(\.id))
        XCTAssertEqual(s.fake.sent, ["22 CONT"])
        XCTAssertEqual(s.notes, ["rootd (25) was left alone: belongs to root"])
    }

    func testAnotherStartTimeOrAnotherProgramWithTheNumberGetsNoSignal() {
        for action in [ProcessAction.suspend, .resume] {
            let state = action == .resume ? ProcessState.stopped : .running, r = rig([row(15, "other", state)])
            let old = row(15, "other").id
            r.fake.starts[15] = 99_000_000
            r.actions.ask(action, [old])
            r.actions.answer(true)
            XCTAssertEqual(r.fake.sent, [], "\(action)")
            XCTAssertEqual(r.notes, ["other (15) was left alone: it has ended"], "\(action)")
            XCTAssertEqual(r.clock.waits, [], "\(action)")
        }
    }

    func testTheSelectionAndTheRowsChangeUnderTheQuestion() {
        let r = rig(family)
        r.actions.select([family[3].id])
        r.actions.ask(.suspend, r.actions.selected)
        r.actions.select([family[4].id])
        r.show([family[4]])
        r.actions.ask(.end, [family[4].id])
        XCTAssertEqual(r.actions.question?.title, "Suspend helper (14)?", "one question at a time")
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["14 STOP"])
    }

    func testSomebodyElseSuspendsItUnderTheQuestion() async {
        let r = rig(family)
        r.actions.ask(.suspend, [family[3].id, family[4].id])
        r.fake.suspended = [15]
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["14 STOP"], "it is not stopped a second time")
        await eventually("a second") { r.clock.waits.count == 1 }
        r.clock.go()
        await eventually("read again") { r.waited == 1 }
        XCTAssertEqual(r.said.last, "Suspended 2 programs")
        XCTAssertEqual(r.notes, [])
    }

    func testAClosedBranchSaysHowManyAreLeftAsTheyAre() {
        let r = rig(family)
        r.tree.setOpen(family[1].id, false)
        r.show(family)
        r.actions.ask(.suspend, [family[1].id])
        XCTAssertEqual(r.actions.question?.hidden, "1 program below it is left as it is.")
        r.actions.answer(false)
        r.tree.setOpen(family[0].id, false)
        r.show(family)
        r.actions.ask(.suspend, [family[0].id])
        XCTAssertEqual(r.actions.question?.hidden, "3 programs below it are left as they are.")
    }

    // MARK: after a second

    func testALineForEachThatDidNotStopOrGoOn() async {
        let r = rig(family)
        r.fake.deaf = [14]
        r.actions.ask(.suspend, [family[2].id, family[3].id, family[4].id])
        r.actions.answer(true)
        await eventually("a second") { r.clock.waits.count == 1 }
        r.fake.end(13)
        r.clock.go()
        await eventually("said") { r.notes.count == 1 }
        XCTAssertEqual(r.notes, ["helper (14) is still running 1 second after Suspend"], "and nothing about the ended one")
        XCTAssertEqual(r.said.last, "Suspended 1 program. helper (14) is still running 1 second after Suspend")
        XCTAssertEqual(r.actions.notes.map(\.offersForce), [false])
        r.show([row(14, "helper", .stopped)])
        r.actions.ask(.resume, [row(14, "helper").id])
        XCTAssertEqual(r.notes, [], "its old line is gone")
        await eventually("a second") { r.clock.waits.count == 2 }
        r.clock.go()
        await eventually("said") { r.notes.count == 1 }
        XCTAssertEqual(r.notes, ["helper (14) is still suspended 1 second after Resume"])
        r.show([])
        XCTAssertEqual(r.notes, [], "it ended after all")
    }

    func testManyLinesAreOneSentence() async {
        let rows = (21...24).map { row($0, "p\($0)") }, r = rig(rows)
        r.fake.deaf = [21, 22, 23, 24]
        r.actions.ask(.suspend, rows.map(\.id))
        r.actions.answer(true)
        await eventually("a second") { r.clock.waits.count == 1 }
        r.clock.go()
        await eventually("said") { r.notes.count == 4 }
        XCTAssertEqual(r.said.last, "4 programs were not suspended")
    }

    func testANewerActionSpeaksForItself() async {
        let r = rig(family)
        r.actions.ask(.suspend, [family[4].id])
        r.actions.answer(true)
        await eventually("first") { r.clock.waits.count == 1 }
        r.show(family.map { $0.id.pid == 15 ? row(15, "other", .stopped) : $0 })
        r.actions.ask(.resume, [family[4].id])
        await eventually("second") { r.clock.waits.count == 2 }
        let said = r.said
        r.clock.go()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(r.said, said, "it was resumed a moment ago")
        XCTAssertEqual(r.notes, [])
        r.clock.go()
        await eventually("read again") { r.waited == 1 }
        XCTAssertEqual(r.said.last, "Resumed 1 program")
    }

    // MARK: the tree

    func testTheTreeTakesWhatIsHiddenAndAParentComesFirst() async {
        let r = rig(family)
        r.tree.setOpen(family[1].id, false)
        r.show(family, fitting: [family[0].id])
        for (action, signal) in [(ProcessAction.end, "TERM"), (.forceEnd, "KILL"), (.suspend, "STOP")] {
            let before = r.fake.sent.count
            r.fake.listed = family
            r.actions.ask(action, tree: true, [family[0].id])
            XCTAssertEqual(r.actions.question?.title, "\(action.verb) the tree of browser (11), 4 programs?")
            XCTAssertEqual(r.actions.question?.names, ["browser (11)", "tab (12)", "worker (13)", "helper (14)"])
            XCTAssertEqual(r.actions.question?.verb, "\(action.verb) Tree")
            XCTAssertTrue(r.actions.question?.hidden == nil)
            r.actions.answer(true)
            await eventually("sent") { r.fake.sent.count == before + 4 }
            XCTAssertEqual(Array(r.fake.sent.dropFirst(before)), [11, 12, 13, 14].map { "\($0) \(signal)" })
        }
        XCTAssertEqual(r.fake.lists, 3, "the list is read once for each answer")
        XCTAssertEqual(r.notes, [])
        r.show(family.map { row($0.id.pid, parent: $0.parentPID, $0.name, .stopped) })
        r.actions.ask(.resume, tree: true, [family[0].id])
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(Array(r.fake.sent.suffix(4)), ["14 CONT", "13 CONT", "12 CONT", "11 CONT"], "from the bottom up")
    }

    func testFourteenNamesInTheQuestion() {
        let rows = [row(20, "browser")] + (21...33).map { row($0, parent: 20, "p\($0)") }, r = rig(rows)
        r.actions.ask(.suspend, tree: true, [rows[0].id])
        XCTAssertEqual(r.actions.question?.title, "Suspend the tree of browser (20), 14 programs?")
        XCTAssertEqual(r.actions.question?.names, ["browser (20)"] + (21...27).map { "p\($0) (\($0))" } + ["and 6 more"])
    }

    func testARefusedAnEndedAndASuspendedOneInTheTree() async {
        let rows = [row(11, "browser"), row(12, parent: 11, "login"), row(13, parent: 12, "shell"), row(14, parent: 11, "gone", .zombie),
                    row(16, parent: 11, "stands", .stopped), row(17, parent: 11, "late")]
        let r = rig(rows, roots: [12])
        r.actions.ask(.suspend, tree: true, [rows[0].id])
        XCTAssertEqual(r.actions.question?.names, ["browser (11)", "shell (13)", "late (17)"], "what stands below a refused one is part of it")
        XCTAssertEqual(r.actions.question?.leftOut, ["login (12) is left alone: belongs to root"])
        r.fake.end(17)
        r.fake.listed = Array(rows.dropLast())
        r.actions.answer(true)
        await eventually("sent") { r.fake.sent.count == 2 }
        XCTAssertEqual(r.fake.sent, ["11 STOP", "13 STOP"])
        XCTAssertEqual(r.notes, [], "one that ended meanwhile is no failure")
        r.actions.ask(.end, tree: true, [rows[0].id])
        XCTAssertEqual(r.actions.question?.names, ["browser (11)", "shell (13)", "stands (16)"], "a suspended one can be ended")
        XCTAssertEqual(r.actions.question?.leftOut, ["login (12) is left alone: belongs to root"], "nothing about one that ended since the reading")
    }

    func testARefusedOneAsTheRootRefusesTheWholeTree() {
        let rows = [row(1, "launchd"), row(11, parent: 1, "login"), row(12, parent: 11, "shell"), row(13, parent: 1, "Finder"), row(14, parent: 13, "helper")]
        let r = rig(rows, roots: [1, 11])
        let want: [(Int, ProcessAction, String)] = [(0, .end, "launchd (1) was left alone: system pid"), (1, .end, "login (11) was left alone: belongs to root"),
                                                    (3, .suspend, "Finder (13) was left alone: without it you may not reach the window to resume it")]
        for (place, action, text) in want {
            r.actions.clearNotes()
            r.actions.ask(action, tree: true, [rows[place].id])
            XCTAssertTrue(r.actions.question == nil, text)
            XCTAssertEqual(r.notes, [text])
        }
        XCTAssertEqual(r.fake.sent, [])
        r.actions.ask(.end, tree: true, [rows[3].id])
        XCTAssertEqual(r.actions.question?.names, ["Finder (13)", "helper (14)"], "Finder can be ended: it comes back")
        r.actions.answer(false)
        r.actions.ask(.end, tree: true, [rows[1].id, rows[3].id])
        XCTAssertTrue(r.actions.question == nil, "one row")
    }

    func testAChildBornUnderTheQuestionIsNamedAndLeftAlone() async {
        for (action, word) in [(ProcessAction.end, "TERM"), (.suspend, "STOP")] {
            let r = rig(family)
            r.actions.ask(action, tree: true, [family[1].id])
            let born = [row(31, parent: 13, start: 20, "new"), row(32, parent: 12, start: 21, "newer"), row(33, parent: 12, start: 22, "done", .zombie),
                        row(34, parent: 12, start: 23, "rootd"), row(35, parent: 11, start: 24, "beside")]
            born.forEach(r.fake.add)
            r.fake.roots = [34]
            r.fake.listed = family + born
            r.actions.answer(true)
            await eventually("sent") { r.fake.sent.count == 2 }
            XCTAssertEqual(r.fake.sent, ["12 \(word)", "13 \(word)"])
            XCTAssertEqual(r.notes, ["2 programs that started meanwhile were left alone: new (31), newer (32)"])
            XCTAssertEqual(r.said.last, r.notes.first)
            let note = r.actions.notes.last
            XCTAssertEqual(note?.more?.title, "\(action.verb) Them Too\u{2026}")
            guard let note else { return }
            r.actions.askMore(note)             // the window has no reading with them yet
            XCTAssertEqual(r.actions.question?.names, ["new (31)", "newer (32)"], "asked for, not ended at once")
            r.actions.answer(false)
            XCTAssertEqual(r.notes.count, 1, "No keeps the line")
            r.actions.askMore(note)
            r.actions.answer(true)
            XCTAssertEqual(r.fake.sent.suffix(2), ["31 \(word)", "32 \(word)"])
            XCTAssertEqual(r.notes, [])
        }
    }

    func testTheLineOfNewOnesGoesWhenTheyEndedByThemselves() async {
        let r = rig(family), new = row(31, parent: 13, start: 20, "new")
        r.actions.ask(.end, tree: true, [family[1].id])
        r.fake.add(new)
        r.fake.listed = family + [new]
        r.actions.answer(true)
        await eventually("said") { r.notes == ["1 program that started meanwhile was left alone: new (31)"] }
        XCTAssertEqual(r.actions.notes.last?.more?.title, "End It Too\u{2026}")
        r.fake.end(31)
        if let note = r.actions.notes.last { r.actions.askMore(note) }
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.notes, [])
    }

    func testTheLineGoesWhenOneOfTheNewOnesEndedAndTheOtherIsTaken() async {
        let r = rig(family), born = [row(31, parent: 13, start: 20, "new"), row(32, parent: 13, start: 21, "newer")]
        r.actions.ask(.end, tree: true, [family[1].id])
        born.forEach(r.fake.add)
        r.fake.listed = family + born
        r.actions.answer(true)
        await eventually("said") { r.notes == ["2 programs that started meanwhile were left alone: new (31), newer (32)"] }
        r.fake.end(31)
        r.show(family + [born[1]])
        if let note = r.actions.notes.last { r.actions.askMore(note) }
        XCTAssertEqual(r.actions.question?.title, "End newer (32)?")
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent.last, "32 TERM")
        XCTAssertEqual(r.notes, [])
    }

    func testAListThatCannotBeReadIsTheWindowsOwn() async {
        let r = rig(family), new = row(31, parent: 12, start: 20, "new")
        r.actions.ask(.suspend, tree: true, [family[1].id])
        r.fake.add(new)
        r.show(family + [new])
        r.actions.answer(true)
        await eventually("sent") { r.fake.sent.count == 2 }
        XCTAssertEqual(r.fake.sent, ["12 STOP", "13 STOP"])
        XCTAssertEqual(r.notes, ["1 program that started meanwhile was left alone: new (31)"])
    }

    func testANumberThatChangedHandsInTheTree() async {
        let r = rig(family)
        r.actions.ask(.forceEnd, tree: true, [family[1].id])
        let other = row(13, parent: 1, start: 99, "stranger")
        r.fake.add(other)
        r.fake.listed = family.map { $0.id.pid == 13 ? other : $0 }
        r.actions.answer(true)
        await eventually("sent") { !r.fake.sent.isEmpty }
        XCTAssertEqual(r.fake.sent, ["12 KILL"])
        XCTAssertEqual(r.notes, [], "it is neither a failure nor a new one of this tree")
    }

    func testTheWindowClosesWithTheQuestionOpenOrTheListOnItsWay() async {
        let r = rig(family)
        r.actions.ask(.suspend, tree: true, [family[0].id])
        r.actions.stop()
        XCTAssertTrue(r.actions.question == nil)
        r.actions.answer(true)
        XCTAssertEqual(r.fake.lists, 0)

        let s = rig(family)
        s.fake.isHeld = true
        s.fake.listed = family
        s.actions.ask(.end, tree: true, [family[0].id])
        s.actions.answer(true)
        await eventually("asked") { s.fake.lists == 1 }
        s.actions.stop()
        s.fake.isHeld = false
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(r.fake.sent + s.fake.sent, [], "closed before the first signal")
    }

    /// The original does the same: nobody resumes them on the way out.
    func testSuspendedProgramsStaySuspendedWhenTheWindowCloses() async {
        let r = rig(family)
        r.actions.ask(.suspend, [family[4].id])
        r.actions.answer(true)
        await eventually("a second") { r.clock.waits.count == 1 }
        r.actions.stop()
        await eventually("no timer is left") { r.clock.cancelled == 1 }
        XCTAssertEqual(r.fake.sent, ["15 STOP"])
    }

    // MARK: the menu

    func testTheMenuForEachMixOfStates() {
        let rows = [row(11, "browser"), row(12, parent: 11, "tab", .stopped), row(13, "alone"), row(14, "stands", .stopped), row(15, "gone", .zombie),
                    row(16, "rootd"), row(17, parent: 16, "below"), row(18, "Dock"), row(19, parent: 18, "tile")]
        let r = rig(rows, roots: [16])
        func ids(_ pids: Int32...) -> [ProcessIdentity] { rows.filter { pids.contains($0.id.pid) }.map(\.id) }
        XCTAssertEqual(r.offered(ids(11)), ["End", "End Tree", "Suspend", "Suspend Tree", "Resume Tree", "Force End", "Force End Tree"])
        XCTAssertEqual(r.why("Resume", ids(11)), "Resume is not possible: it is not suspended")
        XCTAssertEqual(r.offered(ids(13)), ["End", "Suspend", "Force End"])
        XCTAssertEqual(r.why("End Tree", ids(13)), "End Tree is not possible: no program is below it")
        XCTAssertEqual(r.offered(ids(14)), ["End", "Resume", "Force End"])
        XCTAssertEqual(r.why("Suspend", ids(14)), "Suspend is not possible: it is already suspended")
        XCTAssertEqual(r.offered(ids(13, 14)), ["End", "Suspend", "Resume", "Force End"], "one of each")
        XCTAssertEqual(r.why("Suspend Tree", ids(13, 14)), "Suspend Tree is not possible: select one program")
        XCTAssertEqual(r.offered(ids(16)), [])
        XCTAssertEqual(r.why("Suspend", ids(16)), "Suspend is not possible: belongs to root")
        XCTAssertEqual(r.why("End Tree", ids(16)), "End Tree is not possible: belongs to root")
        XCTAssertEqual(r.offered(ids(18)), ["End", "End Tree", "Force End", "Force End Tree"])
        XCTAssertEqual(r.offered(ids(13, 16)), ["End", "Suspend", "Force End"])
        XCTAssertEqual(r.why("Suspend", ids(15)), "Suspend is not possible: it has ended")
        r.show([])
        XCTAssertEqual(r.offered(ids(11)), [], "it ended under the menu")
        XCTAssertTrue(r.why("End", ids(13)) != nil)
    }

    // MARK: in the window

    func testTheQuestionAndTheLinesInTheWindow() async throws {
        for still in [false, true] {
            let fake = FakeSignals(family), clock = HandClock(), feed = ProcessFeed(family)
            let model = feed.model(signals: fake.signals, ending: { try await clock.wait($0) })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let view = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, still))
            window.contentView = view
            defer { model.stop(); window.contentView = nil }
            func settle() async {
                for _ in 0..<5 {
                    view.layoutSubtreeIfNeeded()
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            func find<V: NSView>(_ type: V.Type, in view: NSView) -> V? { (view as? V) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first }
            func key(_ code: UInt16, _ text: String) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                               characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            }
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            await settle()
            let table = try XCTUnwrap(find(ProcessNSTableView.self, in: view)), height = table.enclosingScrollView?.frame.height ?? 0
            fake.listed = family + [row(31, parent: 11, start: 20, "new")]
            fake.add(row(31, parent: 11, start: 20, "new"))
            model.actions.ask(.suspend, tree: true, [family[0].id])
            await settle()
            let shade = try XCTUnwrap(find(QuestionKeysView.self, in: view))
            XCTAssertEqual(shade.accessibilityLabel(), model.actions.question?.spoken)
            shade.keyDown(with: try key(48, "\t"))
            await settle()
            shade.keyDown(with: try key(49, " "))
            await eventually("sent") { fake.sent == ["11 STOP", "12 STOP", "13 STOP", "14 STOP"] }
            await settle()
            XCTAssertTrue(find(QuestionKeysView.self, in: view) == nil)
            XCTAssertEqual(model.actions.notes.count, 1)
            XCTAssertLessThan(table.enclosingScrollView?.frame.height ?? 0, height, "the line has its place under the table")
        }
    }

    // MARK: who can do it

    /// No extension, no agent and no other window: the call stands where it is made and in the rules.
    func testOnlyTheProcessInspectorSuspends() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardizedFileURL
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
            .filter { ["swift", "lua"].contains($0.pathExtension) }
        XCTAssertGreaterThan(files.count, 100)
        let users = try files.filter { try String(contentsOf: $0, encoding: .utf8).contains("setSuspended") }.map(\.lastPathComponent)
        XCTAssertEqual(users.sorted(), ["KillProcessSupport.swift", "ProcessActions.swift"])
    }
}
