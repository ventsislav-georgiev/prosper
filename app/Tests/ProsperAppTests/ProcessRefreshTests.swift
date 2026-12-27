import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3025: when the Process Inspector reads: pause, interval, refresh now. Waits are counted, never slept through.
@MainActor
final class ProcessRefreshTests: XCTestCase {
    /// 11 > (12 > 13, 14), 15
    private let family = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell"),
                          fakeProcess(13, parent: 12, name: "worker"), fakeProcess(14, parent: 11, name: "helper"), fakeProcess(15, name: "other")]

    private func started(_ feed: ProcessFeed, _ model: ProcessInspectorModel) async {
        addTeardownBlock { @MainActor in model.stop() }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
    }
    /// Long enough for a reading or a wait that should not come.
    private func nothingMore() async { try? await Task.sleep(for: .milliseconds(60)) }

    // MARK: pause

    func testPausedNothingIsReadAndNothingWaits() async {
        let feed = ProcessFeed(family), model = feed.model()
        await started(feed, model)
        model.togglePause()
        await eventually("no wait is left") { feed.cancelled == 1 }
        XCTAssertEqual(feed.said, ["Paused"])
        model.click(.pid)
        XCTAssertEqual(model.rows.map(\.id.pid), [15, 14, 13, 12, 11], "sorted from the last reading")
        model.click(.pid)
        model.click(.pid)
        model.setOpen(family[1].id, false)
        XCTAssertEqual(model.rows.map(\.id.pid), [11, 12, 14, 15])
        model.type("helper")
        await eventually("searched") { model.rows.map(\.id.pid) == [11, 14] }
        XCTAssertEqual([feed.reads, feed.waits.count], [1, 1])
        model.togglePause()
        await eventually("read at once") { feed.waits.count == 2 }
        XCTAssertEqual(feed.reads, 2)
        XCTAssertTrue(feed.said.contains("Every 2 seconds"))
    }

    func testPausedDuringAReadingShowsItAndStops() async {
        let feed = ProcessFeed(family), model = feed.model()
        defer { model.stop() }
        feed.held = true
        model.start()
        await eventually("reading") { feed.running == 1 }
        model.togglePause()
        feed.held = false
        await eventually("shown") { model.rows.count == 5 }
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count], [1, 0])
    }

    func testResumePauseResumeQuicklyIsOneLoop() async {
        let feed = ProcessFeed(family), model = feed.model()
        await started(feed, model)
        for _ in 0..<4 { model.togglePause() }
        await eventually("read") { feed.waits.count == 2 }
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count, feed.cancelled], [2, 2, 1])
        feed.held = true
        feed.go()
        await eventually("reading") { feed.running == 1 }
        for _ in 0..<4 { model.togglePause() }
        await nothingMore()
        XCTAssertEqual(feed.running, 1)
        feed.held = false
        await eventually("one wait") { feed.waits.count == 3 }
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count, feed.most], [3, 3, 1])
    }

    private func window(_ feed: ProcessFeed) -> ProcessInspectorWindow {
        let w = ProcessInspectorWindow()
        w.present = { _ in }
        w.rememberFrame = { _ in }
        w.isCovered = { _ in false }
        w.makeModel = { feed.model() }
        w.extLive = true
        addTeardownBlock { @MainActor in w.window?.close() }
        return w
    }

    func testClosedOrTurnedOffWhilePausedAndANewWindowRuns() async {
        for turnedOff in [false, true] {
            let feed = ProcessFeed(family), w = window(feed)
            w.show()
            await eventually("first") { feed.waits.count == 1 }
            weak var model = w.model
            w.model?.togglePause()
            await eventually("paused") { feed.cancelled == 1 }
            if turnedOff { w.extLive = false } else { w.window?.close() }
            await eventually("no model is left") { model == nil }
            await nothingMore()
            XCTAssertEqual([feed.reads, feed.waits.count], [1, 1])
            w.extLive = true
            w.show()
            XCTAssertEqual(w.model?.refresh.isPaused, false)
            await eventually("it reads") { feed.waits.count == 2 }
        }
    }

    func testClosedDuringARefreshNowWhilePaused() async {
        let feed = ProcessFeed(family), w = window(feed)
        w.show()
        await eventually("first") { feed.waits.count == 1 }
        weak var model = w.model
        w.model?.togglePause()
        feed.held = true
        w.model?.refreshNow()
        await eventually("reading") { feed.running == 1 }
        w.model?.refreshNow()
        w.window?.close()
        feed.held = false
        await eventually("no model is left") { feed.running == 0 && model == nil }
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count], [2, 1])
    }

    func testCoveredAndSeenAgainWhilePausedReadsNothing() async {
        let feed = ProcessFeed(family), model = feed.model()
        await started(feed, model)
        model.togglePause()
        model.isCovered = true
        model.isCovered = false
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count], [1, 1])
    }

    // MARK: interval

    func testANewIntervalCountsAtOnce() async {
        var kept: [ProcessInterval] = []
        let feed = ProcessFeed(family), model = feed.model(keep: { kept.append($0) })
        await started(feed, model)
        model.choose(.two)
        await nothingMore()
        XCTAssertEqual([feed.reads, kept.count, feed.said.count], [1, 0, 0], "it was that already")
        model.choose(.ten)
        await eventually("not after the old wait") { feed.waits.count == 2 }
        XCTAssertEqual(feed.waits.last, .seconds(10))
        model.choose(.half)
        await eventually("again") { feed.waits.count == 3 }
        XCTAssertEqual(feed.waits.last, .milliseconds(500))
        XCTAssertEqual(feed.said, ["Every 10 seconds", "Every 0.5 seconds"])
        feed.held = true
        feed.go()
        await eventually("reading") { feed.running == 1 }
        model.choose(.five)
        feed.held = false
        await eventually("the wait after it") { feed.waits.count == 4 }
        XCTAssertEqual(feed.waits.last, .seconds(5))
        model.togglePause()
        model.choose(.one)
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count], [4, 4], "paused: kept for later")
        XCTAssertEqual(feed.said.last, "Every 1 second, paused")
        model.togglePause()
        await eventually("resumed") { feed.waits.count == 5 }
        XCTAssertEqual(feed.waits.last, .seconds(1))
        XCTAssertEqual(kept, [.ten, .half, .five, .one])
        XCTAssertEqual(feed.most, 1)
    }

    func testCoveredItWaitsForTheLongerOfTheTwo() async {
        let feed = ProcessFeed(family), model = feed.model(interval: .ten)
        await started(feed, model)
        model.isCovered = true
        feed.go()
        await eventually("covered") { feed.waits.count == 2 }
        XCTAssertEqual(feed.waits.last, .seconds(10))
        model.choose(.two)
        await eventually("a new interval while covered") { feed.waits.count == 3 }
        XCTAssertEqual(feed.waits.last, .seconds(5))
        model.choose(.one)
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count], [3, 3], "the wait stays 5 seconds")
        model.isCovered = false
        await eventually("seen") { feed.waits.count == 4 }
        XCTAssertEqual(feed.waits.last, .seconds(1))
    }

    func testAnUnknownStoredIntervalIsTwoSeconds() {
        for damaged in [nil, "5000", 0, -1, 1_999, 500.5, Double.nan, Data()] as [Any?] {
            XCTAssertEqual(ProcessInterval(stored: damaged), .two, "\(String(describing: damaged))")
        }
        let key = "processInspectorInterval", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for interval in ProcessInterval.allCases {
            Preferences.processInspectorInterval = interval
            XCTAssertEqual(Preferences.processInspectorInterval, interval)
        }
        Preferences.defaults.set("often", forKey: key)
        XCTAssertEqual(Preferences.processInspectorInterval, .two)
        Preferences.processInspectorInterval = .ten
        let model = ProcessInspectorWindow().makeModel()        // never started: it reads no real process
        model.announce = { _ in }
        XCTAssertEqual(model.refresh, ProcessRefreshState(interval: .ten, isPaused: false))
        model.choose(.five)
        XCTAssertEqual(Preferences.processInspectorInterval, .five)
    }

    func testAfterASlowReadingTheWaitIsAsLong() async {
        var time = ProcessFeed.still
        let feed = ProcessFeed(family), model = feed.model(now: { time })
        defer { model.stop() }
        feed.held = true
        model.start()
        await eventually("reading") { feed.running == 1 }
        time = time.advanced(by: .seconds(3))
        feed.held = false
        await eventually("slow") { feed.waits.count == 1 }
        XCTAssertEqual(feed.waits, [.seconds(3)])
        XCTAssertEqual(model.refresh.text, "Every 2 s", "no text for it")
        feed.go()
        await eventually("quick again") { feed.waits.count == 2 }
        XCTAssertEqual(feed.waits.last, .seconds(2))
    }

    // MARK: refresh now, and after End

    func testRefreshNowIsOneReadingAndOneMoreDuringAReading() async {
        let feed = ProcessFeed(family), model = feed.model()
        await started(feed, model)
        feed.held = true
        model.refreshNow()
        await eventually("reading") { feed.running == 1 }
        for _ in 0..<3 { model.refreshNow() }
        await nothingMore()
        XCTAssertEqual(feed.running, 1)
        feed.held = false
        await eventually("one more after it") { feed.waits.count == 2 }
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count, feed.most, feed.cancelled], [3, 2, 1, 1])
        model.togglePause()
        feed.rows = [family[0]]
        model.refreshNow()
        await eventually("read") { model.rows.count == 1 }
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count], [4, 2], "it stays paused")
        XCTAssertTrue(model.refresh.isPaused)
    }

    func testAfterAnEndTheRowGoesAlsoWhilePaused() async {
        let feed = ProcessFeed(family), fake = FakeSignals(family), clock = HandClock()
        let model = feed.model(signals: fake.signals, ending: { try await clock.wait($0) })
        await started(feed, model)
        model.togglePause()
        for force in [false, true] {
            model.actions.ask(force: force, [family[4].id])
            model.actions.answer(true)
            await eventually("5 seconds") { clock.waits.count == (force ? 2 : 1) }
        }
        XCTAssertEqual(fake.sent, ["15 TERM", "15 KILL"])
        fake.end(15)
        feed.rows = Array(family.dropLast())
        clock.go()
        await nothingMore()
        XCTAssertEqual(feed.reads, 1, "the wait of Force End speaks for it")
        clock.go()
        await eventually("its row is gone") { model.rows.count == 4 }
        await nothingMore()
        XCTAssertEqual([feed.reads, feed.waits.count], [2, 1])
        XCTAssertEqual(model.actions.notes, [])
    }

    func testTheQuestionCountsWhatASearchHidesUnderAnOpenRow() async {
        let feed = ProcessFeed(family), model = feed.model()
        await started(feed, model)
        func hidden(_ places: [Int]) -> String? {
            model.actions.ask(force: false, places.map { family[$0].id })
            defer { model.actions.answer(false) }
            return model.actions.question?.hidden
        }
        XCTAssertTrue(hidden([0]) == nil, "all have a row")
        model.type("launcher")
        await eventually("alone") { model.rows.map(\.id.pid) == [11] }
        XCTAssertEqual(hidden([0]), "3 programs below it are not ended.")
        model.type("worker")
        await eventually("a branch") { model.rows.map(\.id.pid) == [11, 12, 13] }
        XCTAssertEqual(hidden([0]), "1 program below it is not ended.")
        model.setOpen(family[1].id, false)
        XCTAssertEqual(hidden([0]), "1 program below it is not ended.", "the closed row below it speaks for itself")
        XCTAssertEqual(hidden([0, 1]), "2 programs below them are not ended.", "closed and hidden, each once")
        XCTAssertEqual(hidden([0, 1, 3]), "1 program below them is not ended.", "14 is asked about itself")
    }

    // MARK: the window

    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    func testTheKeys() async throws {
        let feed = ProcessFeed(family), w = window(feed)
        w.show()
        await eventually("first") { feed.waits.count == 1 }
        let win = try XCTUnwrap(w.window), model = try XCTUnwrap(w.model)
        win.contentView?.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(views(ProcessNSTableView.self, in: win.contentView).first)
        func press(_ text: String, _ code: UInt16, ignoring: String? = nil, held: Bool = false) throws -> Bool {
            win.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: win.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: ignoring ?? text, isARepeat: held, keyCode: code)))
        }
        win.makeFirstResponder(table)
        XCTAssertTrue(try press("p", 35))
        XCTAssertTrue(model.refresh.isPaused)
        XCTAssertTrue(try press("p", 35, held: true))
        XCTAssertTrue(model.refresh.isPaused, "a held key counts once")
        XCTAssertTrue(try press("r", 15, ignoring: "\u{43A}"))
        await eventually("read") { feed.reads == 2 }
        model.focusField?()
        _ = try press("p", 35)
        XCTAssertTrue(model.refresh.isPaused, "not from the search field")
        XCTAssertTrue(try press("r", 15))
        await eventually("from the field too") { feed.reads == 3 }
        await nothingMore()
        model.actions.ask(force: false, [family[4].id])
        _ = try press("r", 15)
        await nothingMore()
        XCTAssertEqual(feed.reads, 3, "not under a question")
    }

    /// At the smallest window and at the largest interface size, with the longest texts; the selection's text keeps some room.
    func testTheBarFits() async {
        let refusing = ProcessSignals(refusal: { _ in "it belongs to the system and cannot be ended" }, kill: { _, _, _ in "a test" }, start: { _ in nil })
        let feed = ProcessFeed(family), model = feed.model(signals: refusing, interval: .ten)
        await started(feed, model)
        model.actions.select([family[0].id])
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for scale in [1, CGFloat(Preferences.uiScaleRange.upperBound)] {
            ThemeRuntime.scale = scale
            let smallest = ProcessInspectorWindow.contentMinSize(scale: scale).width
            for _ in 0..<2 {
                let bar = NSHostingController(rootView: ProcessActionBar(actions: model.actions, model: model))
                let room = smallest - 60 * scale, needs = bar.sizeThatFits(in: NSSize(width: room, height: 200))
                XCTAssertLessThanOrEqual(needs.width, room + 1, "\(scale) \(model.refresh.text)")
                XCTAssertLessThan(needs.height, 45 * scale, "one line")
                model.togglePause()
            }
        }
    }

    func testARefreshDoesNotDrawTheBarAndAPauseDoes() async {
        for still in [false, true] {
            let feed = ProcessFeed(family), model = feed.model()
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 360), styleMask: [.borderless], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            win.contentView = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, still))
            defer { win.contentView = nil }
            await started(feed, model)
            func settle() async { for _ in 0..<8 { win.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) } }
            await settle()
            let drawn = StableMenuProbe.bodies[ProcessRefreshControls.menuID, default: 0]
            XCTAssertGreaterThan(drawn, 0)
            feed.rows = Array(family.dropLast())
            feed.go()
            await eventually("refreshed") { feed.waits.count == 2 }
            await settle()
            XCTAssertEqual(StableMenuProbe.bodies[ProcessRefreshControls.menuID], drawn)
            model.togglePause()
            await settle()
            XCTAssertGreaterThan(StableMenuProbe.bodies[ProcessRefreshControls.menuID, default: 0], drawn)
        }
    }

    func testTheWordsOfTheBar() {
        XCTAssertEqual(ProcessInterval.allCases.map(\.short), ["Every 0.5 s", "Every 1 s", "Every 2 s", "Every 5 s", "Every 10 s"])
        XCTAssertEqual(ProcessInterval.allCases.map(\.time), [.milliseconds(500), .seconds(1), .seconds(2), .seconds(5), .seconds(10)])
        XCTAssertEqual(ProcessRefreshState(interval: .one, isPaused: true).text, "Paused")
        XCTAssertEqual(ProcessRefreshState(interval: .one).spoken, "Every 1 second")
    }

    // MARK: dashes

    func testEveryDashSaysWhy() {
        func row(user: UInt32, numbers: Bool, cpu: Double?) -> FlatRow {
            FlatRow(row: ProcessRow(id: ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: user, user: nil,
                                    state: .running, nice: 0, name: "x", path: nil,
                                    numbers: numbers ? ProcessNumbers(cpuSeconds: 1, memory: 1 << 20, diskRead: 0, diskWritten: 0) : nil,
                                    rates: cpu.map { ProcessRates(cpu: $0, diskRead: $0, diskWritten: 0) }),
                    depth: 0, hasChildren: false, isOpen: false)
        }
        let early = "Known after the next reading."
        let causes: [(FlatRow, [String?])] = [
            (row(user: 0, numbers: false, cpu: nil), Array(repeating: "This program belongs to another user or to the system. macOS does not give its numbers.", count: 3)),
            (row(user: 777, numbers: false, cpu: nil), Array(repeating: "macOS does not give this number for this program.", count: 3)),
            (row(user: 777, numbers: true, cpu: nil), [early, nil, early]),
            (row(user: 777, numbers: true, cpu: .nan), [early, nil, early]),
            (row(user: 777, numbers: true, cpu: 0.5), [nil, nil, nil]),
        ]
        for (item, hints) in causes {
            for column in ProcessColumn.allCases {
                let content = ProcessCellContent(item, column, ownUser: 777)
                let hint = [ProcessColumn.cpu, .memory, .disk].firstIndex(of: column).flatMap { hints[$0] }
                XCTAssertEqual(content.hint, hint, "\(column)")
                XCTAssertEqual(content.text == "\u{2013}", hint != nil, "\(column)")
                XCTAssertNotEqual(content.text, "\u{2014}")
                let cell = ProcessCell(column) { _ in }
                _ = cell.show(content, ProcessTableLook(generation: 1))
                XCTAssertEqual(cell.label.toolTip, hint)
                if let hint { XCTAssertEqual(cell.label.accessibilityHelp(), hint) }
            }
        }
    }

    // MARK: cost, in counts

    func testARefreshOfThirteenHundredRowsTouchesTheChangedCellsOnScreen() async throws {
        func rows(_ round: Int) -> [ProcessRow] {
            (1...1_300).map { n in
                let v = n % 50 + round + 1
                return fakeProcess(Int32(n), parent: Int32(n / 8), cpu: Double(v) / 100, memory: UInt64(v) << 20, disk: Double(v) * 1_000)
            }
        }
        let feed = ProcessFeed(rows(0)), w = window(feed)
        w.show()
        await eventually("first") { feed.waits.count == 1 }
        w.window?.contentView?.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(views(ProcessNSTableView.self, in: w.window?.contentView).first)
        let controller = try XCTUnwrap(table.delegate as? ProcessTableController)
        var made = 0
        table.enumerateAvailableRowViews { _, _ in made += 1 }
        XCTAssertGreaterThan(made, 10)
        XCTAssertLessThan(made, 200)
        for round in 1...3 {
            let before = controller.changedCells
            feed.rows = rows(round)
            feed.go()
            await eventually("refreshed") { feed.waits.count == round + 1 }
            XCTAssertEqual(controller.changedCells - before, made * 3, "CPU, memory and disk; name, PID and user stay")
            XCTAssertEqual(feed.reads, round + 1)
        }
    }
}
