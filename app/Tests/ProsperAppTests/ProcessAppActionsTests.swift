import AppKit
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3136: End as an app's own Quit, Restart, Priority and Background. Every app, signal and setting here is made up (`FakeSignals`).
@MainActor
final class ProcessAppActionsTests: XCTestCase {
    private typealias Rig = ProcessSuspendTests.Rig
    private let browserFile = URL(fileURLWithPath: "/Applications/Browser.app"), notesFile = URL(fileURLWithPath: "/Applications/Notebook.app")

    private func row(_ pid: Int32, parent: Int32 = 0, start: Int = 10, _ name: String, _ state: ProcessState = .running, nice: Int32 = 0) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: 501, user: "example",
                   state: state, nice: nice, name: name, path: nil, numbers: nil, rates: nil)
    }
    /// 300 and 400 are apps; 301 stands below 300.
    private var rows: [ProcessRow] { [row(300, "Browser"), row(301, parent: 300, "tab"), row(400, "Notebook"), row(500, "tool")] }

    private func rig(_ rows: [ProcessRow]? = nil) -> Rig {
        let r = Rig(rows ?? self.rows)
        r.fake.bundles = [300: browserFile, 400: notesFile]
        addTeardownBlock { @MainActor in
            r.fake.isOpenHeld = false
            r.actions.stop()
        }
        return r
    }
    private func ids(_ pids: Int32...) -> [ProcessIdentity] { rows.filter { pids.contains($0.id.pid) }.map(\.id) }

    /// The next `count` waits pass, one after the other.
    private func pass(_ r: Rig, _ count: Int) async {
        for n in 1..<(count + 1) {
            await eventually("wait \(n)") { r.clock.waits.count >= n }
            r.clock.go()
        }
    }
    private func item(_ title: String, _ r: Rig, _ ids: [ProcessIdentity]) -> NSMenuItem? {
        ProcessTableController.rowMenu(ids, r.actions).items.first { $0.title.replacingOccurrences(of: "\u{2026}", with: "") == title }
    }
    private func choose(_ title: String, _ r: Rig, _ ids: [ProcessIdentity]) { (item(title, r, ids) as? ProcessMenuItem)?.press() }

    // MARK: End

    func testAnAppIsAskedToQuitAndTheOthersGetTheSignal() {
        let r = rig()
        r.actions.ask(.end, ids(300))
        XCTAssertEqual(r.said, ["End Browser (300)? It is asked to quit, as with Quit in its menu. It may ask you about unsaved work."])
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["300 QUIT"])

        let both = rig()
        both.actions.ask(.end, ids(300, 400))
        XCTAssertEqual(both.actions.question?.warning, "They are asked to quit, as with Quit in their menus. They may ask you about unsaved work.")
        both.actions.answer(true)
        XCTAssertEqual(both.fake.sent, ["300 QUIT", "400 QUIT"])

        let mix = rig()
        mix.actions.ask(.end, ids(300, 500))
        XCTAssertEqual(mix.actions.question?.warning,
                       "They are asked to quit. An app may ask you about unsaved work, as with Quit in its menu; in the others it may be lost.")
        mix.actions.answer(true)
        XCTAssertEqual(mix.fake.sent, ["300 QUIT", "500 TERM"])

        let plain = rig()
        plain.actions.ask(.end, ids(500))
        XCTAssertEqual(plain.actions.question?.warning, "It is asked to quit. Unsaved work may be lost.", "the old text")
        plain.actions.answer(false)
        plain.actions.ask(.forceEnd, ids(300))
        XCTAssertEqual(plain.actions.question?.warning, "It ends at once. Unsaved work is lost.")
        plain.actions.answer(true)
        XCTAssertEqual(plain.fake.sent, ["300 KILL"], "Force End is the signal for an app too")
    }

    func testWhatAProgramIsCountsAtTheAnswer() {
        let r = rig()
        r.actions.ask(.end, ids(300, 500))
        r.fake.bundles = [500: notesFile]
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["300 TERM", "500 QUIT"])

        let s = rig()
        s.actions.ask(.end, ids(300, 400))
        s.fake.add(row(300, start: 99, "stranger"))         // an app too, with the number of the old one
        s.fake.end(400)
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, [], "another program with the number is not asked to quit")
        XCTAssertEqual(s.notes, ["Browser (300) was left alone: it has ended", "Notebook (400) was left alone: no such process"])
        XCTAssertEqual(s.clock.waits, [])
    }

    func testAnAppThatStaysMayBeAsking() async {
        let r = rig()
        r.actions.ask(.end, ids(300, 400, 500))
        r.actions.answer(true)
        await eventually("5 seconds") { r.clock.waits == [.seconds(5)] }
        r.fake.suspended = [400]
        r.clock.go()
        await eventually("said") { r.notes.count == 3 }
        XCTAssertEqual(r.notes, ["Browser (300) is still running 5 seconds after End. It may be asking you something.",
                                 "Notebook (400) is still running 5 seconds after End", "tool (500) is still running 5 seconds after End"],
                       "a suspended app asks nothing")
        XCTAssertEqual(r.actions.notes.map(\.offersForce), [true, true, true])
        XCTAssertEqual(r.said.last, r.notes.joined(separator: ". "))
        r.actions.ask(.forceEnd, ids(300))
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent.last, "300 KILL")
    }

    func testMacOSDoesNotTakeTheRequest() {
        let r = rig()
        r.fake.refusesQuit = [300]
        r.actions.ask(.end, ids(300))
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["300 QUIT"], "and no signal in its place")
        XCTAssertEqual(r.notes, ["Browser (300) is still running: macOS did not take the request to quit"])
        XCTAssertEqual(r.actions.notes.map(\.offersForce), [true])
        XCTAssertEqual(r.clock.waits, [])
        r.show([])
        XCTAssertEqual(r.notes, [], "it ended after all")
    }

    func testWithItsTreeAnAppGetsTheSignalLikeItsHelpers() async {
        let all = [row(300, "Browser"), row(301, parent: 300, "tab"), row(400, parent: 301, "Notebook")], r = rig(all)
        r.fake.listed = all
        r.actions.ask(.end, tree: true, [all[0].id])
        XCTAssertEqual(r.actions.question?.warning, "They are asked to quit. Unsaved work may be lost.")
        r.actions.answer(true)
        await eventually("sent") { r.fake.sent.count == 3 }
        XCTAssertEqual(r.fake.sent, ["300 TERM", "301 TERM", "400 TERM"], "an app that asks and stays would have lost its helpers")
    }

    // MARK: Restart

    func testAnAppIsOpenedAgainAsSoonAsItEnded() async {
        for looks in [1, 6] {           // at once, and after 3 seconds
            let r = rig()
            choose("Restart", r, ids(300))
            XCTAssertEqual(r.said, ["Restart Browser (300)? It is asked to quit and opened again. Unsaved work may be lost. Keep this window open until it is back."])
            XCTAssertEqual(r.actions.question?.verb, "Restart")
            XCTAssertEqual(r.fake.sent, [])
            r.actions.answer(true)
            XCTAssertEqual(r.fake.sent, ["300 QUIT"])
            await pass(r, looks - 1)
            await eventually("the last look") { r.clock.waits.count == looks }
            XCTAssertEqual(r.fake.opened, [], "it still runs")
            r.fake.end(300)
            r.clock.go()
            await eventually("read again") { r.waited == 1 }
            XCTAssertEqual(r.fake.opened, ["Browser.app"])
            XCTAssertEqual(r.clock.waits, Array(repeating: .milliseconds(500), count: looks))
            XCTAssertEqual(r.said.last, "Browser was opened again")
            XCTAssertEqual(r.notes, [])
            XCTAssertEqual(r.fake.sent, ["300 QUIT"])
        }
    }

    func testAnAppThatDoesNotEndIsNotOpened() async {
        let r = rig()
        r.actions.ask(.restart, ids(300))
        r.actions.answer(true)
        await pass(r, 120)
        await eventually("said") { r.notes.count == 1 }
        XCTAssertEqual(r.notes, ["Browser (300) is still running 60 seconds after Restart, so it was not opened again. It may be asking you something."])
        XCTAssertEqual(r.clock.waits.count, 120)
        r.fake.end(300)
        r.show([])
        XCTAssertEqual(r.notes, [], "it ended later")
        XCTAssertEqual(r.fake.opened, [])
    }

    func testItsNumberIsAnotherProgramByThen() async {
        let r = rig()
        r.actions.ask(.restart, ids(300))
        r.actions.answer(true)
        r.fake.add(row(300, start: 99, "stranger"))
        await pass(r, 1)
        await eventually("opened") { r.fake.opened == ["Browser.app"] }
        XCTAssertEqual(r.fake.sent, ["300 QUIT"], "the stranger is asked nothing")

        let s = rig()                   // and between question and answer
        s.actions.ask(.restart, ids(300))
        s.fake.add(row(300, start: 99, "stranger"))
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, [])
        XCTAssertEqual(s.notes, ["Browser (300) was left alone: it has ended"])
        XCTAssertEqual(s.clock.waits, [])
    }

    func testNothingIsOpenedWhenItCannotBeAskedOrItsFileIsGone() async {
        let refused = rig()
        refused.fake.refusesQuit = [300]
        refused.actions.ask(.restart, ids(300))
        refused.actions.answer(true)
        XCTAssertEqual(refused.notes, ["Browser (300) is still running: macOS did not take the request to quit"])
        XCTAssertEqual(refused.clock.waits, [])

        let under = rig()
        under.actions.ask(.restart, ids(300))
        under.fake.missing = [browserFile]
        under.actions.answer(true)
        XCTAssertEqual(under.fake.sent, [], "it is not ended for nothing")
        XCTAssertEqual(under.notes, ["Browser (300) was left alone: its file is no longer there"])

        let late = rig()
        late.actions.ask(.restart, ids(300))
        late.actions.answer(true)
        late.fake.end(300)
        late.fake.missing = [browserFile]
        await pass(late, 1)
        await eventually("said") { late.notes == ["Browser (300) ended, but was not opened again: its file is no longer there"] }

        let error = rig()
        error.actions.ask(.restart, ids(300))
        error.actions.answer(true)
        error.fake.end(300)
        error.fake.openError = "It is\ndamaged."
        await pass(error, 1)
        await eventually("said") { error.notes == ["Browser (300) ended, but was not opened again: It is damaged."] }
        error.show([])
        XCTAssertEqual(error.notes.count, 1, "the line stays although the row goes")
        XCTAssertEqual(refused.fake.opened + under.fake.opened + late.fake.opened, [])
    }

    func testTheWindowClosesAtEachStepOfARestart() async {
        let asked = rig()
        asked.actions.ask(.restart, ids(300))
        asked.actions.stop()
        asked.actions.answer(true)
        XCTAssertEqual(asked.fake.sent, [])

        let waiting = rig()
        waiting.actions.ask(.restart, ids(300))
        waiting.actions.answer(true)
        await eventually("waits") { waiting.clock.waits.count == 1 }
        waiting.actions.stop()
        waiting.fake.end(300)
        await eventually("no timer is left") { waiting.clock.cancelled == 1 }
        XCTAssertEqual(waiting.fake.opened, [])

        let opening = rig()
        opening.fake.isOpenHeld = true
        opening.actions.ask(.restart, ids(300))
        opening.actions.answer(true)
        opening.fake.end(300)
        await pass(opening, 1)
        await eventually("opens") { opening.fake.opened.count == 1 }
        let said = opening.said
        opening.actions.stop()
        opening.fake.isOpenHeld = false
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(opening.said, said)
        XCTAssertEqual(opening.waited, 0)
    }

    func testRestartPressedTwice() async {
        let r = rig()
        r.actions.ask(.restart, ids(300))
        r.actions.answer(true)
        r.actions.answer(true)
        XCTAssertEqual(item("Restart", r, ids(300))?.toolTip, "Restart is not possible: it is being restarted")
        r.actions.ask(.restart, ids(300))
        XCTAssertTrue(r.actions.question == nil)
        XCTAssertEqual(r.fake.sent, ["300 QUIT"])
        r.fake.end(300)
        await pass(r, 1)
        await eventually("opened") { r.waited == 1 }
        XCTAssertEqual(r.fake.opened, ["Browser.app"])
        XCTAssertEqual(r.notes, [], "the line about the second press goes")
        XCTAssertTrue(r.actions.restarting.isEmpty)
    }

    func testAnEarlierEndSaysNothingDuringARestart() async {
        let r = rig()
        r.actions.ask(.end, ids(300))
        r.actions.answer(true)
        await eventually("5 seconds") { r.clock.waits.count == 1 }
        r.actions.ask(.restart, ids(300))
        r.actions.answer(true)
        await eventually("half a second") { r.clock.waits.count == 2 }
        r.clock.go()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(r.notes, [])
    }

    func testWhoCanBeRestarted() {
        let some = rows + [row(600, "rootd"), row(4242, "Host"), row(700, "Paper", .stopped), row(800, "gone", .zombie)], r = rig(some)
        r.fake.roots = [600]
        r.fake.bundles[600] = notesFile
        r.fake.bundles[4242] = notesFile
        r.fake.bundles[700] = notesFile
        func why(_ pids: Int32...) -> String? {
            let found = item("Restart", r, some.filter { pids.contains($0.id.pid) }.map(\.id))
            return found?.isEnabled == true ? "possible: \(found?.toolTip ?? "")" : found?.toolTip
        }
        XCTAssertEqual(why(300), "possible: Asks the app to quit and opens it again. The arguments and the environment it was started with are not kept.")
        XCTAssertEqual(why(500), "Restart is not possible: only an app can be opened again")
        XCTAssertEqual(why(300, 400), "Restart is not possible: select one app")
        XCTAssertEqual(why(600), "Restart is not possible: belongs to root")
        XCTAssertEqual(why(4242), "Restart is not possible: that's Prosper")
        XCTAssertEqual(why(700), "Restart is not possible: resume it first")
        XCTAssertEqual(why(800), "Restart is not possible: it has ended")
        r.fake.missing = [browserFile]
        XCTAssertEqual(why(300), "Restart is not possible: its file is no longer there")
        r.actions.ask(.restart, ids(300, 400))
        XCTAssertTrue(r.actions.question == nil, "one app only")
    }

    // MARK: Background

    func testBackgroundIsSetAtOnceAndTakenBack() {
        let r = rig()
        XCTAssertEqual(item("Background", r, ids(300, 500))?.state, .off)
        choose("Background", r, ids(500))
        XCTAssertTrue(r.actions.question == nil, "it asks nothing")
        XCTAssertEqual(r.said, ["Put 1 program in the background"])
        XCTAssertEqual(item("Background", r, ids(500))?.state, .on)
        XCTAssertEqual(item("Background", r, ids(300, 500))?.state, .mixed)
        choose("Background", r, ids(300, 500))
        XCTAssertEqual(r.fake.sent, ["500 BACK on", "300 BACK on"], "the one that has it is left as it is")
        XCTAssertEqual(item("Background", r, ids(300, 500))?.state, .on)
        choose("Background", r, ids(300, 500))
        XCTAssertEqual(r.fake.sent.suffix(2), ["300 BACK off", "500 BACK off"])
        XCTAssertEqual(r.said.last, "Took 2 programs out of the background")
        XCTAssertEqual(r.notes, [])
    }

    func testARefusedOneDoesNotKeepTheMarkFromTheOthers() {
        let some = rows + [row(600, "rootd"), row(601, "Dock"), row(602, "shell"), row(603, "gone", .zombie)], r = rig(some)
        r.fake.roots = [600]
        r.fake.parents = [602: 4242]
        func id(_ pid: Int32) -> [ProcessIdentity] { some.filter { $0.id.pid == pid }.map(\.id) }
        for (pid, why) in [(600, "belongs to root"), (601, "this Mac needs it at full speed"), (602, "Prosper runs it"), (603, "it has ended")] as [(Int32, String)] {
            for title in ["Background", "Priority"] {
                let entry = item(title, r, id(pid))
                XCTAssertEqual(entry?.isEnabled, false, "\(pid)")
                XCTAssertEqual(entry?.toolTip, "\(title) is not possible: \(why)")
            }
        }
        choose("Background", r, ids(500) + id(601))
        XCTAssertEqual(r.fake.sent, ["500 BACK on"])
        XCTAssertEqual(r.notes, ["Dock (601) was left alone: this Mac needs it at full speed"])
        XCTAssertEqual(item("Background", r, ids(500) + id(601))?.state, .on)
        choose("Background", r, ids(500) + id(601))
        XCTAssertEqual(r.fake.sent, ["500 BACK on", "500 BACK off"])
        r.fake.background = [601]
        XCTAssertEqual(item("Background", r, id(601))?.state, .on)
        choose("Background", r, id(601))
        XCTAssertEqual(r.fake.sent.last, "601 BACK off", "what is on can always be undone")
    }

    func testBackgroundThatDoesNotTakeOrMeetsAnotherProgram() {
        let r = rig()
        r.fake.stuck = [500]
        choose("Background", r, ids(500))
        XCTAssertEqual(r.notes, ["tool (500) was left alone: macOS did not change it"])
        r.fake.stuck = []
        choose("Background", r, ids(500))
        XCTAssertEqual(r.notes, [], "the line of the first try goes")
        r.fake.parents = [500: 4242]
        r.actions.ask(.lower(10), ids(500))
        XCTAssertEqual(r.notes, ["tool (500) was left alone: Prosper runs it"])
        r.fake.parents = [:]
        r.actions.ask(.lower(10), ids(500))
        r.actions.answer(true)
        XCTAssertEqual(r.notes, [])
        r.fake.starts[300] = 99
        choose("Background", r, ids(300))
        XCTAssertEqual(r.fake.sent, ["500 BACK on", "500 BACK on", "500 NICE 10"])
        XCTAssertEqual(r.notes, ["Browser (300) was left alone: it has ended"])
        r.actions.stop()
        r.actions.toggleBackground(ids(400))
        XCTAssertEqual(r.fake.sent.count, 3, "the window is closed")
    }

    // MARK: Priority

    /// "Normal*" has the mark, "(Low)" is grey.
    private func levels(_ r: Rig, _ ids: [ProcessIdentity]) -> [String] {
        (item("Priority", r, ids)?.submenu?.items ?? []).map { ($0.isEnabled ? $0.title : "(\($0.title))") + ($0.state == .on ? "*" : "") }
    }

    func testThePriorityGoesOnlyDown() {
        let r = rig()
        XCTAssertEqual(levels(r, ids(500)), ["(Normal)*", "Below Normal", "Low"])
        r.actions.ask(.lower(10), ids(500))
        XCTAssertEqual(r.said, ["Lower the priority of tool (500) to Below Normal? It gives way to other programs. "
                                + "macOS allows only an administrator to raise it again, so it stays until the program is started again."])
        XCTAssertEqual(r.actions.question?.verb, "Lower Priority")
        XCTAssertEqual(r.fake.sent, [])
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["500 NICE 10"])
        XCTAssertEqual(r.said.last, "Lowered the priority of 1 program")
        XCTAssertEqual(r.waited, 1, "the Nice column reads again")
        XCTAssertEqual(r.clock.waits, [])
        XCTAssertEqual(levels(r, ids(500)), ["(Normal)", "(Below Normal)*", "Low"], "before the next reading too")
        let entries = item("Priority", r, ids(500))?.submenu?.items
        XCTAssertEqual(entries?.first?.toolTip, "Normal is not possible: macOS allows only an administrator to raise it again")
        XCTAssertEqual(entries?.dropFirst().first?.toolTip, "Below Normal is not possible: it has this priority already")
        r.fake.nices[500] = 5
        XCTAssertEqual(levels(r, ids(500)), ["(Normal)", "(Now: 5)*", "Below Normal", "Low"])
        r.fake.nices[500] = -5
        XCTAssertEqual(levels(r, ids(500)), ["(Now: -5)*", "Normal", "Below Normal", "Low"])
        r.fake.nices[500] = 20
        XCTAssertEqual(levels(r, ids(500)), ["(Normal)", "(Below Normal)", "(Low)*"])
    }

    func testThePriorityOfSeveral() {
        let r = rig()
        r.fake.nices = [300: 0, 400: 10, 500: 20]
        XCTAssertEqual(levels(r, ids(300, 400, 500)), ["(Normal)", "Below Normal", "Low"], "no mark: they differ")
        (item("Priority", r, ids(300, 400, 500))?.submenu?.items.last as? ProcessMenuItem)?.press()
        XCTAssertEqual(r.actions.question?.title, "Lower the priority of 2 programs to Low?")
        XCTAssertEqual(r.actions.question?.names, ["Browser (300)", "Notebook (400)"])
        r.fake.nices[300] = 20 as Int32
        r.fake.starts[400] = 99
        r.actions.answer(true)
        XCTAssertEqual(r.fake.sent, ["300 NICE 20"])
        XCTAssertEqual(r.notes, ["Notebook (400) was left alone: it has ended"])

        let s = rig()
        s.actions.ask(.lower(10), ids(300))
        s.fake.nices[300] = 15          // by somebody else, under the question
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, [])
        XCTAssertEqual(s.notes, ["Browser (300) was left alone: macOS allows only an administrator to raise it again"])
        XCTAssertEqual(s.waited, 0)
        s.actions.ask(.lower(20), ids(400))
        s.actions.stop()
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, [], "closed with the question open")
    }

    // MARK: the menu and the window

    func testTheMenuInTheOriginalsOrder() {
        let menu = ProcessTableController.rowMenu(ids(300), rig().actions)
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "-" : $0.title.replacingOccurrences(of: "\u{2026}", with: "") },
                       ["Properties", "Show in Finder", "Search Online", "-", "End", "End Tree", "Suspend", "Suspend Tree", "Resume", "Resume Tree", "Restart", "Force End", "Force End Tree", "-",
                        "Priority", "Background", "-", "Show Details"])
        XCTAssertTrue(menu.items.allSatisfy { $0.keyEquivalent.isEmpty })
        XCTAssertEqual(ProcessTableController.rowMenu(ids(300), rig().actions, inOwnWindow: true).items.map(\.title), ["End\u{2026}", "Force End\u{2026}"])
    }

    func testTheQuestionAndTheLineInTheWindow() async {
        for still in [false, true] {
            let fake = FakeSignals(rows), clock = HandClock(), feed = ProcessFeed(rows)
            fake.bundles = [300: browserFile]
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
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            await settle()
            let height = find(ProcessNSTableView.self, in: view)?.enclosingScrollView?.frame.height ?? 0
            model.actions.ask(.restart, ids(300))
            await settle()
            XCTAssertEqual(find(QuestionKeysView.self, in: view)?.accessibilityLabel(), model.actions.question?.spoken)
            XCTAssertTrue(model.actions.question != nil)
            fake.refusesQuit = [300]
            model.actions.answer(true)
            await settle()
            XCTAssertTrue(find(QuestionKeysView.self, in: view) == nil)
            XCTAssertEqual(model.actions.notes.count, 1)
            XCTAssertLessThan(find(ProcessNSTableView.self, in: view)?.enclosingScrollView?.frame.height ?? 0, height, "the line has its place under the table")
            XCTAssertEqual(fake.sent, ["300 QUIT"])
        }
    }

    // MARK: who can do it

    /// No extension, no agent and no other window. Real apps are reached only where the two windows are made.
    func testOnlyTheProcessInspectorDoesThis() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardizedFileURL
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
            .filter { ["swift", "lua"].contains($0.pathExtension) }
        XCTAssertGreaterThan(files.count, 100)
        func users(_ text: String) throws -> [String] {
            try files.filter { try String(contentsOf: $0, encoding: .utf8).contains(text) }.map(\.lastPathComponent).sorted()
        }
        for name in ["setNice", "setBackground(", "KillProcessSupport.quit("] {
            let keeper = name == "setBackground(" ? ["ProcessBackgroundKeeper.swift"] : []      // #3168
            XCTAssertTrue(Set(try users(name)).isSubset(of: ["KillProcessSupport.swift", "ProcessActions.swift", "ProcessAppActions.swift"] + keeper), name)
        }
        // #3440: the menu of its item in the menu bar asks only whether an entry can be done; the window of the program does it.
        // #3441: the small window is the Process Inspector too, with the same questions before anything ends.
        // #3632: and what an agent asks for, after the person's yes.
        XCTAssertEqual(try users("ProcessSignals(apps: .live)"), ["ControlProcessActs.swift", "ProcessDetailWindow.swift", "ProcessInspectorModel.swift", "ProcessMenuBarMenu.swift",
                                                                  "ProcessSmallWindowModel.swift"])
        XCTAssertFalse(ProcessSignals().apps.isApp(getpid()), "left out, no app is known")
    }
}
