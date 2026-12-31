import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private let me = ProcessCellContent.ownUser, other = ProcessCellContent.ownUser &+ 1

/// #3124: a made-up program of a given user. Nothing real is read.
private func program(_ pid: Int32, _ name: String, parent: Int32 = 1, _ path: String? = nil, uid: uid_t = me, user: String? = "example", start: Int = 10,
                     cpu: Double = 0, memory: UInt64? = 1 << 20, disk: Double = 0) -> ProcessRow {
    ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: uid, user: user,
               state: .running, nice: 0, name: name, path: path ?? "/Applications/\(name).app/Contents/MacOS/\(name)",
               numbers: memory.map { ProcessNumbers(cpuSeconds: 1, memory: $0, diskRead: 0, diskWritten: 0) },
               rates: memory.map { _ in ProcessRates(cpu: cpu, diskRead: disk, diskWritten: 0) })
}

/// launchd and a daemon are another user's, `tool` below the daemon is the person's own.
private let few = [program(1, "launchd", parent: 0, "/sbin/launchd", uid: other), program(2, "agent", "/System/Library/agent"),
                   program(3, "daemon", "/opt/daemon", uid: other), program(4, "tool", parent: 3, "/opt/tool"),
                   program(5, "Editor"), program(6, "logd", "/usr/libexec/logd", uid: other)]

/// The window with its table, never ordered in.
@MainActor
private final class RuleStage {
    let feed: ProcessFeed, w = ProcessInspectorWindow(), mac = FakeTotals(), model: ProcessInspectorModel, window: NSWindow
    var clock = ProcessFeed.still
    var frame: ProcessFrame { model.frame }

    init(_ rows: [ProcessRow], columns: [ProcessColumn] = ProcessColumn.usual, setting: ((inout ProcessFrame.Settings) -> Void)? = nil,
         first: Bool = true, highlighting: @escaping ProcessInspectorModel.Pause = { _ in try await Task.sleep(for: .seconds(3_600)) }) async throws {
        let feed = ProcessFeed(rows), mac = self.mac
        self.feed = feed
        var tick: () -> SuspendingClock.Instant = { ProcessFeed.still }
        w.present = { _ in }
        w.rememberFrame = { $0.setContentSize(NSSize(width: 980, height: 420)) }
        w.isCovered = { _ in false }
        w.makeModel = {
            let model = feed.model(columns: columns, highlighting: highlighting, totals: mac.book(), now: { tick() })
            if let setting { model.frame.change(setting) }
            return model
        }
        w.extLive = true
        w.show()
        window = try XCTUnwrap(w.window)
        model = try XCTUnwrap(w.model)
        tick = { [unowned self] in clock }
        if first { await eventually("first") { feed.waits.count == 1 } }
        await settle()
    }

    func settle() async {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    func next(_ rows: [ProcessRow]? = nil) async {
        let waits = feed.waits.count
        if let rows { feed.rows = rows }
        mac.pass()
        feed.go()
        await eventually("next") { feed.waits.count == waits + 1 }
        await settle()
    }
    func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
        guard let view = view ?? window.contentView else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    var table: ProcessNSTableView? { views(ProcessNSTableView.self).first }
    var pids: [Int32] { model.rows.map(\.id.pid) }
    var chosen: [Int32] { model.actions.selected.map(\.pid).sorted() }
    func select(_ wanted: [Int32]) {
        table?.selectRowIndexes(IndexSet(model.rows.indices.filter { wanted.contains(model.rows[$0].id.pid) }), byExtendingSelection: false)
    }
    func run(_ command: ProcessCommand, shows wanted: [Int32], line: UInt = #line) async {
        command.run(in: model)
        await eventually("\(command) shows \(wanted), not \(pids)", line: line) { pids == wanted }
        await settle()
        XCTAssertEqual(table?.numberOfRows, wanted.count, line: line)
    }
    func type(_ text: String, shows wanted: [Int32], line: UInt = #line) async {
        model.type(text)
        await eventually("\(text) shows \(wanted), not \(pids)", line: line) { pids == wanted }
        await settle()
    }
    func text(_ id: String) -> String? { fields.first { $0.id == id }?.text }
    var fields: [ProcessStatusBar.Field] { ProcessStatusBar.fields(frame.numbers, selected: model.actions.selection.count, on: frame.settings.fields) }
}

@MainActor
final class ProcessHideRulesTests: XCTestCase {
    private func stage(_ rows: [ProcessRow] = few, columns: [ProcessColumn] = ProcessColumn.usual, first: Bool = true,
                       _ setting: ((inout ProcessFrame.Settings) -> Void)? = nil) async throws -> RuleStage {
        let s = try await RuleStage(rows, columns: columns, setting: setting, first: first)
        addTeardownBlock { @MainActor in s.w.window?.close() }
        return s
    }
    private let others = ProcessCommand.hide(.others), macOS = ProcessCommand.hide(.macOS)

    // MARK: the rules

    func testWhoseAProgramIs() {
        func by(_ row: ProcessRow) -> [ProcessHideRule] { ProcessHideRule.allCases.filter { $0.hides(row) } }
        XCTAssertEqual(few.map(by), [[.others, .macOS], [.macOS], [.others], [], [], [.others, .macOS]])
        XCTAssertEqual(by(program(7, "x", uid: other, user: nil)), [.others], "a user without a name is not the person")
        XCTAssertEqual(by(program(7, "x", user: nil)), [], "the number is the person's own")
        XCTAssertEqual(by(program(7, "x", "/usr/local/bin/x")), [])
        XCTAssertEqual(by(program(0, "kernel_task", parent: 0, "", uid: 0)).contains(.macOS), true, "it has no file at all")
        XCTAssertFalse(ProcessHideRule.macOS.hides(fakeProcess(7, path: nil)), "an unknown path is not Apple's")
        for row in few { XCTAssertEqual(ProcessHideRule.macOS.hides(row), ProcessRowTraits.of([row])[row.id]?.contains(ProcessRowTraits(.system)), "as its colour says: \(row.name)") }
        XCTAssertEqual(Set<ProcessHideRule>().hidden(in: few), [])
        XCTAssertEqual(Set(ProcessHideRule.allCases).hidden(in: few).map(\.pid).sorted(), [1, 2, 3, 6])
    }

    func testWhatWasKeptByAnotherVersion() {
        XCTAssertEqual(ProcessHideRule.on(stored: ["macOS", "later", 7, "macOS"] as [Any]), [.macOS])
        for damaged in [nil, "others", 5, [], ["others": true], Data()] as [Any?] {
            XCTAssertEqual(ProcessHideRule.on(stored: damaged), [], "\(String(describing: damaged)): never a hidden row by accident")
        }
        XCTAssertEqual(ProcessStatusField.on(stored: ["threads", "later", 7] as [Any]), [.threads])
        XCTAssertEqual(ProcessStatusField.on(stored: [String]()), [], "none is a choice")
        for damaged in [nil, "cpu", 5, ["later"], [7], ["cpu": true]] as [Any?] {
            XCTAssertEqual(ProcessStatusField.on(stored: damaged), ProcessStatusField.usual, "\(String(describing: damaged))")
        }
    }

    // MARK: the rows

    func testAHiddenParentStaysGreyAboveItsProgram() {
        var tree = FlatTree()
        let hidden = Set<ProcessHideRule>([.others]).hidden(in: few)
        let rows = tree.rows(of: few, hidden: hidden)
        XCTAssertEqual(rows.map(\.id.pid), [1, 2, 3, 4, 5])
        XCTAssertEqual(rows.map(\.fits), [false, true, false, true, true])
        XCTAssertEqual(rows.map(\.isRuled), [true, false, true, false, false])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 1, 2, 1])
        XCTAssertEqual(tree.rows(of: few, fitting: Set(few.suffix(3).map(\.id)), hidden: hidden).map(\.id.pid), [1, 3, 4, 5], "both must let it through")
        tree.setOpen(few[2].id, false)
        XCTAssertEqual(tree.rows(of: few, hidden: hidden).map(\.id.pid), [1, 2, 3, 5], "a rule opens no branch")
        tree.sort = ProcessSort(column: .pid, ascending: true)
        XCTAssertEqual(tree.rows(of: few, hidden: hidden).map(\.id.pid), [2, 4, 5], "sorted there are no parents")
    }

    func testAllBranchesAtOnce() {
        var tree = FlatTree()
        tree.setAllOpen(false, in: few)
        XCTAssertEqual(tree.rows(of: few).map(\.id.pid), [1, 2, 3, 5, 6], "launchd stays open")
        tree.setAllOpen(false, in: few.reversed(), inSearch: true)
        tree.setAllOpen(true, in: few)
        XCTAssertEqual(tree.rows(of: few).map(\.id.pid), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(tree.rows(of: few, fitting: [few[3].id]).map(\.id.pid), [1, 3], "a search has branches of its own")
    }

    func testEachRuleAloneBothAndWithASearch() async throws {
        let s = try await stage()
        XCTAssertEqual(s.text("count"), "Processes: 6")
        await s.run(others, shows: [1, 2, 3, 4, 5])
        XCTAssertEqual(s.text("count"), "Processes: 6 (1 hidden)", "the grey ones are on the list")
        await s.run(others, shows: [1, 2, 3, 4, 5, 6])
        await s.run(macOS, shows: [1, 3, 4, 5])
        XCTAssertEqual(s.text("count"), "Processes: 6 (2 hidden)")
        XCTAssertEqual(s.fields.first { $0.id == "count" }?.tip,
                       "All processes, also those a search hides. 2 hidden by Hide Apple's System Processes, in the View menu")
        s.model.click(.pid)
        await eventually("sorted, no parents") { s.pids == [3, 4, 5] || s.pids == [5, 4, 3] }
        for _ in 0..<2 { s.model.click(.pid) }              // the other way round, and the tree again
        await eventually("the tree") { s.pids == [1, 3, 4, 5] }
        s.feed.rows = few + [program(7, "more", "/usr/bin/more")]
        await s.next()
        XCTAssertEqual(s.pids, [1, 3, 4, 5], "a program that starts under the rule is not shown")
        XCTAssertEqual(s.text("count"), "Processes: 7 (3 hidden)")
        await s.next(few)
        ProcessCommand.hide(.others).run(in: s.model)
        await eventually("both") { s.text("count") == "Processes: 6 (2 hidden)" && s.pids == [1, 3, 4, 5] && s.model.rows.filter(\.fits).count == 2 }
        XCTAssertEqual(s.fields.first { $0.id == "count" }?.tip.hasSuffix("2 hidden by Hide Other Users' Processes and Hide Apple's System Processes, in the View menu"), true)
        await s.type("too", shows: [1, 3, 4])
        XCTAssertEqual(s.model.status.shown, 1)
        XCTAssertTrue(s.model.status.isOn && !s.model.status.isRuled)
        await s.type("", shows: [1, 3, 4, 5])
        XCTAssertEqual(s.text("count"), "Processes: 6 (2 hidden)", "the rules hold when the text goes")
        XCTAssertEqual(s.table?.rowView(atRow: 0, makeIfNecessary: true)?.accessibilityLabel(),
                       "launchd, PID 1, CPU 0.00%, hidden by the View menu, shown for a program below it")
    }

    func testTheUserOfAProgramChanges() async throws {
        let s = try await stage { $0.hides = [.others] }
        XCTAssertEqual(s.pids, [1, 2, 3, 4, 5], "from the first reading")
        s.select([5])
        await s.next(few.map { $0.id.pid == 5 ? program(5, "Editor", uid: other, user: nil) : $0 })
        XCTAssertEqual(s.pids, [1, 2, 3, 4])
        XCTAssertEqual(s.chosen, [])
        await s.next(few)
        XCTAssertEqual(s.pids, [1, 2, 3, 4, 5])
        XCTAssertEqual(s.chosen, [], "it comes back, the choice does not")
    }

    /// An ended row stays red for a second (#3091), and only one that was on the list.
    func testAHiddenProgramThatEndsIsNotShownInRed() async throws {
        let s = try await stage { $0.hides = [.macOS] }
        s.model.setColoursOff([])
        XCTAssertEqual(s.pids, [1, 3, 4, 5])
        await s.next(few.filter { $0.id.pid < 5 })
        XCTAssertEqual(Set(s.model.marks.ended.keys.map(\.pid)), [5, 6], "both have ended")
        XCTAssertEqual(s.pids, [1, 3, 4, 5])
        XCTAssertEqual(s.model.rows.last.flatMap { s.model.kind(of: $0.id) }, .ended)
        XCTAssertEqual(s.text("count"), "Processes: 4 (1 hidden)")
        await s.next()
        XCTAssertEqual(s.pids, [1, 3, 4, 5], "its second is not over")

        let over = try await RuleStage(few, setting: { $0.hides = [.macOS] }, highlighting: { _ in })
        addTeardownBlock { @MainActor in over.w.window?.close() }
        over.model.setColoursOff([])
        await over.next(few.filter { $0.id.pid < 5 })
        await eventually("the red one goes, its neighbours stay hidden") { over.model.marks.isEmpty && over.pids == [1, 3, 4] }
        await over.next(few.filter { [1, 2].contains($0.id.pid) })
        await eventually("nothing is left") { over.model.marks.isEmpty && over.pids.isEmpty }
        XCTAssertTrue(over.model.status.isRuled)
        XCTAssertEqual(over.text("count"), "Processes: 2 (2 hidden)")
    }

    func testARuleDuringAReadingAndATextWithIt() async throws {
        let s = try await stage()
        s.feed.held = true
        s.feed.go()
        await eventually("reading") { s.feed.running == 1 }
        macOS.run(in: s.model)
        s.feed.held = false
        await eventually("read") { s.feed.waits.count == 2 }
        await eventually("ruled") { s.pids == [1, 3, 4, 5] }
        macOS.run(in: s.model)
        macOS.run(in: s.model)
        s.model.type("e")
        s.model.type("")
        await eventually("the last word counts") { s.pids == [1, 3, 4, 5] }
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(s.pids, [1, 3, 4, 5], "no older answer comes late")
        let model = s.model
        macOS.run(in: s.model)
        s.w.window?.close()
        model.hidesChanged()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(model.frame.numbers.list, ProcessListNumbers(), "a closed window says nothing any more")
    }

    // MARK: the choice

    func testNothingHiddenIsChosenAndEndDoesNothing() async throws {
        let s = try await stage()
        s.select([2, 5])
        XCTAssertEqual(s.chosen, [2, 5])
        await s.run(macOS, shows: [1, 3, 4, 5])
        XCTAssertEqual(s.chosen, [5], "the part that is seen")
        await s.run(macOS, shows: [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(s.chosen, [5], "a rule that goes changes no choice")
        s.select([2])
        await s.run(macOS, shows: [1, 3, 4, 5])
        XCTAssertEqual(s.chosen, [])
        XCTAssertFalse(ProcessCommand.end.look(in: s.model).isEnabled)
        ProcessCommand.end.run(in: s.model)
        ProcessCommand.forceEnd.run(in: s.model)
        XCTAssertTrue(s.model.actions.question == nil)
        await s.run(macOS, shows: [1, 2, 3, 4, 5, 6])

        // One that a search hides is kept for later, but not from a rule.
        s.select([2, 5])
        await s.type("too", shows: [1, 3, 4])
        macOS.run(in: s.model)
        await eventually("ruled") { s.model.isRuledOut(few[1].id) }
        await s.type("", shows: [1, 3, 4, 5])
        XCTAssertEqual(s.chosen, [5])
        await s.run(macOS, shows: [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(s.chosen, [5])

        // The rule comes and goes while the search is still there: what it took does not come back with the search's end.
        s.select([2, 5])
        await s.type("too", shows: [1, 3, 4])
        macOS.run(in: s.model)
        await eventually("ruled") { s.model.isRuledOut(few[1].id) }
        macOS.run(in: s.model)
        await eventually("no rule") { !s.model.isRuledOut(few[1].id) }
        await s.type("", shows: [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(s.chosen, [5])
    }

    func testWithoutATableTheChoiceGoesToo() async {
        let feed = ProcessFeed(few), model = feed.model()
        defer { model.stop() }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        model.actions.select([few[1].id, few[4].id])
        macOS.run(in: model)
        await eventually("ruled") { model.rows.count == 4 }
        XCTAssertEqual(model.actions.selected.map(\.pid), [5])
    }

    func testTheBranchesStayAsTheyWere() async throws {
        let s = try await stage()
        ProcessCommand.collapse.run(in: s.model)
        XCTAssertEqual(s.pids, [1, 2, 3, 5, 6])
        s.select([3])
        await s.run(macOS, shows: [1, 3, 5])
        await s.run(macOS, shows: [1, 2, 3, 5, 6])
        XCTAssertEqual(s.chosen, [3])
        ProcessCommand.expand.run(in: s.model)
        XCTAssertEqual(s.pids, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(s.chosen, [3])
        s.model.click(.memory)
        for command in [ProcessCommand.collapse, .expand] {
            XCTAssertFalse(command.look(in: s.model).isEnabled)
            XCTAssertTrue(command.look(in: s.model).tip.contains("sorted by a column"))
        }
    }

    // MARK: all hidden

    func testAnEmptyListSaysWhyAndHasTheWayOut() async throws {
        let system = [few[0], few[5]], s = try await stage(system)
        s.select([1])
        await s.run(macOS, shows: [])
        XCTAssertTrue(s.model.status.isEmpty && s.model.status.isRuled && !s.model.status.isOn)
        XCTAssertEqual(s.model.status.total, 2)
        XCTAssertEqual(s.chosen, [])
        let words = ProcessSearchEmpty.words(s.model.status, s.frame.settings.hides)
        XCTAssertTrue(words == ("All processes are hidden", "The View menu has these on: Hide Apple's System Processes.", "Turn Them Off"), "\(words)")
        XCTAssertEqual(s.text("count"), "Processes: 2 (2 hidden)")
        await s.type("logd", shows: [])
        await eventually("with a text") { s.model.status.isOn && s.model.status.isRuled }
        XCTAssertEqual(ProcessSearchEmpty.words(s.model.status, [.macOS]).title, "All that fit this search are hidden")
        await s.type("zzz", shows: [])
        await eventually("nothing fits") { s.model.status.isEmpty && !s.model.status.isRuled }
        XCTAssertEqual(ProcessSearchEmpty.words(s.model.status, [.macOS]).title, "No process fits this search")
        await s.type("", shows: [])
        await eventually("hidden again") { s.model.status.isRuled }
        s.model.turnOffRules()
        XCTAssertEqual(s.pids, [1, 6])
        XCTAssertFalse(s.model.status.isEmpty || s.model.status.isRuled)
        XCTAssertEqual(s.frame.settings.hides, [])
        XCTAssertEqual(s.text("count"), "Processes: 2")
    }

    // MARK: kept, and the numbers of the Mac

    func testOnOffClosedAndOpenedAgain() async throws {
        let s = try await stage()
        var kept: [ProcessFrame.Settings] = []
        s.frame.keep = { kept.append($0) }
        await s.run(macOS, shows: [1, 3, 4, 5])
        XCTAssertEqual(s.feed.said.last, "Hide Apple's System Processes, on")
        others.run(in: s.model)
        others.run(in: s.model)
        XCTAssertEqual(s.feed.said.last, "Hide Other Users' Processes, off")
        XCTAssertEqual(kept.map(\.hides), [[.macOS], [.macOS, .others], [.macOS]])
        s.w.window?.close()
        let last = try XCTUnwrap(kept.last), again = try await stage { $0 = last }
        XCTAssertEqual(again.pids, [1, 3, 4, 5])
        XCTAssertEqual([macOS, others].map { $0.look(in: again.model).isOn }, [true, false])
    }

    func testTheTotalsAreOfTheWholeMac() async throws {
        let s = try await stage()
        await s.next()
        func totals() -> [String?] {
            [ProcessColumn.cpuOfMac, .memory, .disk].map { column in s.table?.tableColumn(withIdentifier: .init(column.rawValue))?.headerCell.representedObject as? String }
        }
        let before = totals()
        XCTAssertEqual(before, ["50.00%", "8.0 GB", "3.0 MB/s"])
        XCTAssertEqual(s.text("cpu"), "CPU usage: 50.00%", "the header's number")
        for load in [0.12346, 0.99996] {
            s.mac.load = load
            for command in [macOS, others, macOS, others] {
                command.run(in: s.model)
                await s.next()
                XCTAssertEqual(totals().first.flatMap { $0 }.map { "CPU usage: \($0)" }, s.text("cpu"))
                XCTAssertEqual(totals().dropFirst(), before.dropFirst())
                XCTAssertTrue(s.text("count")?.hasPrefix("Processes: 6") == true)
            }
        }
    }

    // MARK: new programs

    func testANewProgramIsShownOnlyWhileNothingIsDone() async throws {
        let many = (1...300).map { program(Int32($0), "p\($0)", parent: 0) }
        let s = try await stage(many) { $0.scrollsToNew = true }, table = try XCTUnwrap(s.table), scroll = try XCTUnwrap(table.enclosingScrollView)
        func top() async { table.scrollRowToVisible(0); await s.settle() }
        func sees(_ pid: Int32) -> Bool {
            s.model.rows.firstIndex { $0.id.pid == pid }.map { table.rows(in: table.visibleRect).contains($0) } ?? false
        }
        var rows = many, pid: Int32 = 900
        /// One more program, and whether the list goes to it.
        func one(start: Int = 20, path: String? = nil) async -> Bool {
            pid += 1
            rows.append(program(pid, "p\(pid)", parent: 0, path, start: start))
            await top()
            await s.next(rows)
            return sees(pid)
        }
        XCTAssertFalse(sees(300), "not at the first reading")
        var goes = await one()
        XCTAssertTrue(goes)
        XCTAssertEqual(s.chosen, [], "it is shown, not chosen")
        goes = await one(start: 5)
        XCTAssertFalse(goes, "the kernel had left it out: it is not new")

        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        s.clock += .seconds(60)
        goes = await one()
        XCTAssertFalse(goes, "the fingers are on the trackpad")
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        goes = await one()
        XCTAssertFalse(goes, "just scrolled")
        s.clock += .seconds(3)
        goes = await one()
        XCTAssertTrue(goes)

        let menu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        goes = await one()
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertFalse(goes, "a menu is open")

        s.frame.isPressed = { true }
        goes = await one()
        XCTAssertFalse(goes, "a button is down")
        s.frame.isPressed = { false }
        s.model.type("p")
        await eventually("searched") { s.model.status.isOn }
        goes = await one()
        XCTAssertFalse(goes, "typing")
        s.model.type("")
        s.clock += .seconds(3)
        table.onTouch?()
        goes = await one()
        XCTAssertFalse(goes, "a key in the list")
        s.clock += .seconds(3)

        s.select([1])
        s.model.actions.ask(force: false, s.model.actions.selected)
        XCTAssertTrue(s.model.isAsking)
        goes = await one()
        XCTAssertFalse(goes, "a question is up")
        s.model.actions.answer(false)
        s.clock += .seconds(3)

        goes = await one(path: "/usr/bin/hidden")
        XCTAssertTrue(goes)
        macOS.run(in: s.model)
        await eventually("ruled") { s.pids.last == pid - 1 }
        goes = await one(path: "/usr/bin/hidden")
        XCTAssertFalse(goes)
        XCTAssertEqual(table.rows(in: table.visibleRect).location, 0, "one that is hidden moves nothing")

        s.model.togglePause()
        rows.append(program(990, "p990", parent: 0, start: 30))
        s.feed.rows = rows
        await top()
        let reads = s.feed.reads
        s.model.togglePause()
        await eventually("goes on") { s.feed.reads > reads && s.pids.contains(990) }
        await s.settle()
        XCTAssertFalse(sees(990), "nobody knows when it came")
        goes = await one(start: 40)
        XCTAssertTrue(goes, "the next one is new")
        ProcessCommand.scrollToNew.run(in: s.model)
        goes = await one(start: 50)
        XCTAssertFalse(goes, "switched off")
    }
}

/// #3124: what the status bar shows.
@MainActor
final class ProcessStatusFieldsTests: XCTestCase {
    private func stage(_ rows: [ProcessRow] = few, columns: [ProcessColumn] = [.name], _ setting: ((inout ProcessFrame.Settings) -> Void)? = nil) async throws -> RuleStage {
        let s = try await RuleStage(rows, columns: columns, setting: setting)
        addTeardownBlock { @MainActor in s.w.window?.close() }
        return s
    }
    private let dash = "\u{2013}"

    private func numbers(name: String = "compiler") -> ProcessStatusNumbers {
        let numbers = ProcessStatusNumbers()
        numbers.take(ProcessTotals(cpu: 0.0421, memory: Double(9 << 30), memoryFree: Double(7 << 30), memorySize: Double(16 << 30),
                                   diskRead: 2_000_000, diskWritten: 1_000_000, threads: 12, openFiles: 9_587), disk: true)
        numbers.take(processes: 612)
        let id = ProcessIdentity(pid: 42, startSeconds: 1, startMicroseconds: 0)
        numbers.take(ProcessListNumbers(hidden: 418, rules: [.macOS], visible: 194, topCPU: ProcessLeader(id: id, name: name, value: 0.125),
                                        topDisk: ProcessLeader(id: id, name: name, value: 3_000_000), selectedMemory: Double(3 << 30), untold: 1, selectedResident: Double(2 << 30), untoldResident: 2))
        return numbers
    }

    func testEachFieldAlone() {
        let numbers = numbers(), empty = ProcessStatusNumbers()
        let texts: [(ProcessStatusField, String, String)] = [
            (.cpu, "CPU usage: 4.21%", "CPU usage: \(dash)"), (.used, "Physical memory: 9.0 GB (56.25%)", "Physical memory: \(dash)"),
            (.free, "Free memory: 7.0 GB (43.75%)", "Free memory: \(dash)"), (.count, "Processes: 612 (418 hidden)", "Processes: \(dash)"),
            (.threads, "Threads: 12", "Threads: \(dash)"), (.openFiles, "Open files: \(9_587.formatted())", "Open files: \(dash)"), (.visible, "Visible: 194", "Visible: \(dash)"), (.selected, "Selected: 2", "Selected: 2"),
            (.diskRead, "Disk read: 2.0 MB/s", "Disk read: \(dash)"), (.diskWritten, "Disk written: 1.0 MB/s", "Disk written: \(dash)"),
            (.topCPU, "Highest CPU: compiler (42): 12.50%", "Highest CPU: \(dash)"),
            (.topDisk, "Highest disk: compiler (42): 3.0 MB/s", "Highest disk: \(dash)"),
            (.selectedMemory, "Selected memory: 3.0 GB", "Selected memory: \(dash)"),
            (.selectedResident, "Selected resident: 2.0 GB", "Selected resident: \(dash)"),
        ]
        XCTAssertEqual(texts.map(\.0), ProcessStatusField.allCases)
        for (field, text, none) in texts {
            XCTAssertEqual(ProcessStatusBar.fields(numbers, selected: 2, on: [field]).map(\.text), [text])
            XCTAssertEqual(ProcessStatusBar.fields(empty, selected: 2, on: [field]).map(\.text), [none])
            XCTAssertFalse(field.tip.isEmpty)
        }
        let all = Set(ProcessStatusField.allCases)
        XCTAssertEqual(ProcessStatusBar.fields(numbers, selected: 2, on: all).map(\.text), texts.map(\.1), "always in this order")
        XCTAssertEqual(ProcessStatusBar.fields(numbers, selected: 0, on: all).count, 13, "nothing selected, no such field")
        XCTAssertEqual(ProcessStatusBar.fields(numbers, selected: 2, on: []), [])
        XCTAssertEqual(ProcessStatusBar.fields(numbers, selected: 2, on: [.selectedMemory]).first?.tip,
                       "The memory of the selected programs together. macOS does not tell that of 1 of them")
        XCTAssertEqual(ProcessStatusBar.fields(numbers, selected: 2, on: [.selectedResident]).first?.tip,
                       "The resident memory of the selected programs together. What they share is counted for each of them. macOS does not tell that of 2 of them")
        let long = self.numbers(name: "An Extremely Long Name of a Program")
        XCTAssertEqual(ProcessStatusBar.fields(long, selected: 0, on: [.topCPU]).first?.text, "Highest CPU: An Extremely Long Name \u{2026} (42): 12.50%", "the number is never cut")
    }

    func testWhatGoesFirstInANarrowWindow() {
        let numbers = numbers(), all = Set(ProcessStatusField.allCases)
        func ids(_ on: Set<ProcessStatusField>, _ less: Int) -> [String] { ProcessStatusBar.fields(numbers, selected: 1, on: on, less: less).map(\.id) }
        XCTAssertEqual([ids(ProcessStatusField.usual, 1), ids(ProcessStatusField.usual, 2)], [["cpu", "used", "count", "selected"], ["cpu", "used", "selected"]], "as before")
        XCTAssertEqual(ids(all, 3), ["cpu", "used", "threads", "openFiles", "visible", "selected", "diskRead", "diskWritten", "topCPU", "topDisk", "selectedMemory"])
        XCTAssertEqual(ids(all, ProcessStatusBar.going(all).count), ["cpu", "used", "selected"])
        XCTAssertEqual(ids([.free, .threads], 1), ["threads"])
    }

    /// The bar itself, hosted at the smallest window: what it picks fits, and with a point to spare.
    func testAllFieldsAtTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let all = Set(ProcessStatusField.allCases), numbers = numbers(name: "An Extremely Long Name of a Program")
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            let font = NSFont.monospacedDigitSystemFont(ofSize: sz(11), weight: .regular)
            func wide(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1 + 2 * sz(7) }
            let room = ProcessInspectorWindow.contentMinSize(scale: CGFloat(size)).width
            func width(_ less: Int) -> CGFloat {
                ProcessStatusBar.fields(numbers, selected: 1_234, on: all, less: less).reduce(wide(ProcessInterval.ten.short)) { $0 + wide($1.text) + 1 }
            }
            XCTAssertGreaterThan(width(0), room, "there is something to leave out")
            let least = width(ProcessStatusBar.going(all).count)
            XCTAssertLessThanOrEqual(least, room, "\(size)")
        }
    }

    func testNothingIsReadForAFieldThatIsOffAndNothingTwice() async throws {
        let s = try await stage { $0.graphsOff = Set(ProcessToolGraph.names) }      // #3160: they say who led, and ask for the groups
        XCTAssertEqual(s.mac.asked, [1, 1, 0], "CPU and memory; the table is told nothing of what only the status bar shows")
        XCTAssertEqual(s.feed.askedTotals.last, [])
        XCTAssertEqual(s.feed.asked.last, [])
        XCTAssertEqual(s.mac.threadsAsked, 0)
        XCTAssertNil(s.frame.numbers.mac.threads)
        func turn(_ field: ProcessStatusField) async { ProcessCommand.field(field).run(in: s.model); await s.settle() }
        var reads = s.feed.reads
        await turn(.threads)
        await eventually("read at once") { s.mac.threadsAsked == 1 && s.feed.waits.count == reads + 1 }
        XCTAssertEqual(s.text("threads"), "Threads: \(4_872.formatted())")
        await turn(.diskRead)
        await eventually("read at once") { s.feed.waits.count == reads + 2 }
        await turn(.diskWritten)
        XCTAssertEqual(s.feed.reads, reads + 2, "it has been read for the other one")
        await s.next()
        await s.settle()
        XCTAssertEqual([s.text("diskRead"), s.text("diskWritten")], ["Disk read: 2.0 MB/s", "Disk written: 1.0 MB/s"])
        XCTAssertEqual(s.mac.asked.last, 2, "once with each reading")
        reads = s.feed.reads
        await turn(.visible)
        await turn(.selectedMemory)
        for field in [ProcessStatusField.threads, .diskRead, .diskWritten, .cpu, .used, .free] { await turn(field) }
        XCTAssertEqual(s.feed.reads, reads, "neither a field of the list nor one that goes")
        let asked = s.mac.asked, threadsAsked = s.mac.threadsAsked
        await s.next()
        XCTAssertEqual(s.feed.reads, reads + 1)
        XCTAssertEqual(s.mac.asked, asked, "all six are off")
        XCTAssertEqual(s.mac.threadsAsked, threadsAsked)
        XCTAssertEqual(s.text("visible"), "Visible: 6")
        await turn(.topCPU)
        await eventually("read at once") { s.feed.asked.last == .coalitions }
        ProcessCommand.statusBar.run(in: s.model)
        await s.next()
        XCTAssertEqual(s.feed.asked.last, [], "a hidden bar asks for nothing")
    }

    func testTheLeadersAndTheChosenOnes() async throws {
        let rows = [program(1, "launchd", parent: 0, "/sbin/launchd", uid: other, cpu: 0.75, memory: 1 << 30), program(2, "writer", disk: 5_000_000), program(3, "secret", uid: other, memory: nil)]
        let s = try await stage(rows) { $0.fields = Set(ProcessStatusField.allCases) }
        XCTAssertEqual(s.text("topCPU"), "Highest CPU: launchd (1): \(ofMac(0.75))")
        XCTAssertEqual(s.text("topDisk"), "Highest disk: writer (2): 5.0 MB/s")
        XCTAssertEqual(s.text("selectedMemory"), "Selected memory: \(dash)")
        s.select([1, 3])
        XCTAssertEqual(s.text("selectedMemory"), "Selected memory: 1.0 GB")
        XCTAssertEqual(s.frame.numbers.list.untold, 1)
        s.model.setOpen(rows[0].id, false)
        XCTAssertEqual(s.text("visible"), "Visible: 1")
        s.model.setOpen(rows[0].id, true)
        ProcessCommand.hide(.macOS).run(in: s.model)
        await eventually("ruled") { s.model.rows.first?.fits == false }
        XCTAssertEqual(s.text("topCPU"), "Highest CPU: launchd (1): \(ofMac(0.75))", "a hidden program still leads")
        await s.next(rows.map { program($0.id.pid, $0.name, parent: $0.parentPID, $0.path) })
        XCTAssertEqual(s.text("topCPU"), "Highest CPU: \(dash)", "a quiet Mac")
    }

    func testTheMenusHaveEveryFieldAndTheRightClickIsTheirOnlyWay() async throws {
        let s = try await stage(), view = try XCTUnwrap(s.views(ProcessRightClickView.self).first)
        func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        XCTAssertTrue(ProcessRightClickView.opensMenu(try event(.rightMouseDown)))
        XCTAssertTrue(ProcessRightClickView.opensMenu(try event(.leftMouseDown, .control)))
        XCTAssertFalse(ProcessRightClickView.opensMenu(try event(.leftMouseDown)))
        XCTAssertFalse(ProcessRightClickView.opensMenu(nil))
        XCTAssertGreaterThan(view.bounds.width, 900, "it lies over the whole bar")
        XCTAssertTrue(view.hitTest(view.frame.origin) == nil, "every other click goes to the fields")
        let menu = try XCTUnwrap(view.menu(for: try event(.rightMouseDown)))
        XCTAssertEqual(menu.items.map(\.title), ProcessStatusField.allCases.map(\.title))
        XCTAssertEqual(menu.items.filter { $0.state == .on }.map(\.title), ["CPU Usage", "Physical Memory", "Free Memory", "Processes", "Selected"])
        XCTAssertTrue(menu.items.allSatisfy { $0.toolTip?.isEmpty == false })
        (menu.items.first { $0.title == "Visible" } as? ProcessMenuItem)?.press()
        XCTAssertTrue(s.frame.settings.fields.contains(.visible))
        s.select([4])
        s.model.actions.ask(force: false, s.model.actions.selected)
        XCTAssertTrue(view.menu(for: try event(.rightMouseDown)) == nil, "not under a question")
        s.model.actions.answer(false)
        for entry in ProcessHideRule.allCases.map({ ProcessCommand.hide($0) }) + [.collapse, .expand, .scrollToNew, .tipArguments] {
            XCTAssertFalse(entry.look(in: s.model).tip.isEmpty)
            XCTAssertNotEqual(entry.look(in: s.model).isOn, true, "all off at first")
        }
    }

    func testTheKernelTellsTheThreads() {
        XCTAssertGreaterThan(ThreadCount.read() ?? 0, 10)
    }
}
