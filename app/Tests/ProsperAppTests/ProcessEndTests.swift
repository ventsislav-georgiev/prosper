import AppKit
import ProsperClipboard
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// Made-up processes under KillProcessSupport's real rules. A signal is written down and goes nowhere.
@MainActor
final class FakeSignals {
    var names: [pid_t: String] = [:], starts: [pid_t: UInt64] = [:], roots: Set<pid_t> = []
    private(set) var sent: [String] = []
    /// #3093: stopped now; `deaf` ones take the signal and nothing changes.
    var suspended: Set<pid_t> = [], deaf: Set<pid_t> = [], parents: [pid_t: pid_t] = [:]
    /// #3639: macOS says no to a signal or a priority for these, though every rule lets it through.
    var denied: Set<pid_t> = []
    /// The list read at the answer; nil: it cannot be read. Held, it does not come.
    var listed: [ProcessRow]?, isHeld = false
    private(set) var lists = 0
    /// #3136: made-up apps by pid; some do not take the request to quit. `bundles` stay when a program ends.
    var bundles: [pid_t: URL] = [:], refusesQuit: Set<pid_t> = [], stillListed: Set<pid_t> = [], missing: Set<URL> = []
    /// What was opened; held, the opening does not end.
    private(set) var opened: [String] = []
    var openError: String?, isOpenHeld = false
    /// `stuck`: macOS says yes to Background and nothing changes.
    var nices: [pid_t: Int32] = [:], background: Set<pid_t> = [], stuck: Set<pid_t> = []
    /// #3671: macOS does not tell whether these are in the background.
    var unread: Set<pid_t> = []

    init(_ rows: [ProcessRow]) { rows.forEach(add) }

    func add(_ row: ProcessRow) {
        names[row.id.pid] = row.name
        starts[row.id.pid] = row.id.startedMicroseconds
        nices[row.id.pid] = row.nice
    }
    private func open(_ bundle: URL) async -> String? {
        opened.append(bundle.lastPathComponent)
        while isOpenHeld { try? await Task.sleep(for: .milliseconds(2)) }
        return openError
    }
    func end(_ pid: pid_t) { (names[pid], starts[pid]) = (nil, nil) }
    private func list() async -> [ProcessRow]? {
        lists += 1
        while isHeld, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return listed
    }

    var signals: ProcessSignals {
        let owner: (pid_t) -> uid_t? = { self.roots.contains($0) ? 0 : geteuid() }
        return ProcessSignals(
            refusal: { KillProcessSupport.refusal(pid: $0, name: { self.names[$0] }, owner: owner, own: 4242) },
            kill: { pid, force, start in
                KillProcessSupport.kill(pid: pid, force: force, expectedStart: start, name: { self.names[$0] }, owner: owner, own: 4242,
                                        start: { self.starts[$0] },
                                        send: { pid, signal in self.sent.append("\(pid) \(signal == SIGKILL ? "KILL" : "TERM")"); return self.denied.contains(pid) ? -1 : 0 })
            },
            start: { self.starts[$0] },
            suspendRefusal: {
                KillProcessSupport.suspendRefusal(pid: $0, responsible: { _ in nil }, parent: { self.parents[$0] }, name: { self.names[$0] },
                                                  owner: owner, own: 4242)
            },
            setSuspended: { suspended, pid, start in
                KillProcessSupport.setSuspended(suspended, pid: pid, expectedStart: start, responsible: { _ in nil }, parent: { self.parents[$0] },
                                                name: { self.names[$0] }, owner: owner, own: 4242, start: { self.starts[$0] },
                                                send: { pid, signal in
                                                    self.sent.append("\(pid) \(signal == SIGSTOP ? "STOP" : signal == SIGCONT ? "CONT" : "\(signal)")")
                                                    if self.deaf.contains(pid) { return 0 }
                                                    if signal == SIGSTOP { self.suspended.insert(pid) } else { self.suspended.remove(pid) }
                                                    return 0
                                                })
            },
            isSuspended: { self.names[$0] == nil ? nil : self.suspended.contains($0) },
            list: { await self.list() },
            quit: { pid, start in
                KillProcessSupport.quit(pid: pid, expectedStart: start, ask: { pid in
                    self.sent.append("\(pid) QUIT")
                    return !self.refusesQuit.contains(pid)
                }, name: { self.names[$0] }, owner: owner, own: 4242, start: { self.starts[$0] })
            },
            nice: { self.names[$0] == nil ? nil : self.nices[$0] },
            setNice: { nice, pid, start in
                KillProcessSupport.setNice(nice, pid: pid, expectedStart: start, responsible: { _ in nil }, parent: { self.parents[$0] },
                                           name: { self.names[$0] }, owner: owner, own: 4242, start: { self.starts[$0] }, now: { self.nices[$0] },
                                           set: { _, pid, value in
                                               self.sent.append("\(pid) NICE \(value)")
                                               if self.denied.contains(pid) { return -1 }
                                               self.nices[pid] = value
                                               return 0
                                           })
            },
            isInBackground: { self.names[$0] == nil || self.unread.contains($0) ? nil : self.background.contains($0) },
            setBackground: { on, pid, start in
                KillProcessSupport.setBackground(on, pid: pid, expectedStart: start, responsible: { _ in nil }, parent: { self.parents[$0] },
                                                 name: { self.names[$0] }, owner: owner, own: 4242, start: { self.starts[$0] },
                                                 set: { _, pid, value in
                                                     self.sent.append("\(pid) BACK \(value == 0 ? "off" : "on")")
                                                     if self.stuck.contains(pid) { return 0 }
                                                     if value == 0 { self.background.remove(pid) } else { self.background.insert(pid) }
                                                     return 0
                                                 })
            },
            apps: ProcessApps(isApp: { self.names[$0] != nil && self.bundles[$0] != nil }, bundle: { self.names[$0] == nil ? nil : self.bundles[$0] },
                              isListed: { self.stillListed.contains($0) }, exists: { !self.missing.contains($0) },
                              open: { await self.open($0) }))
    }
}

/// The 5 seconds after End; they pass at `go`.
final class HandClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _waits: [Duration] = [], _passed = 0, _cancelled = 0
    var waits: [Duration] { lock.withLock { _waits } }
    var cancelled: Int { lock.withLock { _cancelled } }
    func go() { lock.withLock { _passed += 1 } }
    /// The first wait ends at the first `go`, the second at the second.
    func wait(_ time: Duration) async throws {
        let mine = lock.withLock { _waits.append(time); return _waits.count }
        do {
            while !lock.withLock({ _passed >= mine }) { try await Task.sleep(for: .milliseconds(2)) }
        } catch {
            lock.withLock { _cancelled += 1 }
            throw error
        }
    }
}

/// #3024: End, Force End and the details card of the Process Inspector, in a window that is never ordered in.
@MainActor
final class ProcessEndTests: XCTestCase {
    @MainActor private final class Stage {
        let feed: ProcessFeed, fake: FakeSignals, clock = HandClock(), model: ProcessInspectorModel, window: NSWindow
        var actions: ProcessActions { model.actions }

        init(_ rows: [ProcessRow], still: Bool = false, size: NSSize = NSSize(width: 800, height: 600)) async {
            feed = ProcessFeed(rows)
            fake = FakeSignals(rows)
            let clock = clock
            model = feed.model(signals: fake.signals, ending: { try await clock.wait($0) })
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, still))
            window.contentView?.layoutSubtreeIfNeeded()
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            await settle()
        }
        func settle() async {
            for _ in 0..<5 {
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        func next(_ rows: [ProcessRow]) async {
            let waits = feed.waits.count
            feed.rows = rows
            feed.go()
            await eventually("next") { feed.waits.count == waits + 1 }
            await settle()
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        var table: ProcessNSTableView? { views(ProcessNSTableView.self).first }
        var controller: ProcessTableController? { table?.delegate as? ProcessTableController }
        var shade: QuestionKeysView? { views(QuestionKeysView.self).first }
        var field: NSTextField? { views(NSTextField.self).first { $0.isEditable } }
        func place(_ pid: Int32) -> Int { controller?.shown.firstIndex { $0.id.pid == pid } ?? -1 }
        func select(_ pids: [Int32]) { table?.selectRowIndexes(IndexSet(pids.map(place).filter { $0 >= 0 }), byExtendingSelection: false) }
        var selected: [Int32] { actions.selected.map(\.pid) }
        func cell(_ pid: Int32, _ column: ProcessColumn) -> ProcessCell? {
            guard let n = table?.column(withIdentifier: .init(column.rawValue)), n >= 0, place(pid) >= 0 else { return nil }
            return table?.view(atColumn: n, row: place(pid), makeIfNecessary: false) as? ProcessCell
        }
    }

    private func stage(_ rows: [ProcessRow], still: Bool = false) async -> Stage {
        let s = await Stage(rows, still: still)
        addTeardownBlock { @MainActor in s.model.stop(); s.window.contentView = nil }
        return s
    }

    private func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], held: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code))
    }

    /// 1 > (2 > 3, 4), 5
    private let family = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell"),
                          fakeProcess(13, parent: 12, name: "worker"), fakeProcess(14, parent: 11, name: "helper"), fakeProcess(15, name: "other")]

    // MARK: life cycle

    func testAProgramThatEndsWhileTheQuestionIsOpen() async {
        let s = await stage(family)
        s.select([13, 15])
        s.actions.ask(force: false, s.actions.selected)
        s.fake.end(13)
        await s.next(family.filter { $0.id.pid != 13 })
        XCTAssertEqual(s.actions.question?.names, ["worker (13)", "other (15)"], "the names asked for stay")
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, ["15 TERM"])
        XCTAssertEqual(s.actions.notes.map(\.text), ["worker (13) was left alone: no such process"])
        XCTAssertEqual(s.actions.notes.map(\.offersForce), [false])
    }

    func testItsNumberIsTakenWhileTheQuestionIsOpen() async {
        let s = await stage(family)
        s.select([13])
        s.actions.ask(force: true, s.actions.selected)
        let another = fakeProcess(13, parent: 12, start: 99, name: "worker")
        s.fake.add(another)
        await s.next(family.map { $0.id.pid == 13 ? another : $0 })
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, [], "the new owner of the number is left alone")
        XCTAssertEqual(s.actions.notes.map(\.text), ["worker (13) was left alone: it has ended"])
        XCTAssertEqual(s.clock.waits, [], "nothing was asked to end, nothing is waited for")
    }

    func testTheWindowClosesOrTheExtensionGoesOffWithAQuestionOpen() async throws {
        for turnedOff in [false, true] {
            let feed = ProcessFeed(family), fake = FakeSignals(family), clock = HandClock(), w = ProcessInspectorWindow()
            w.present = { _ in }
            w.rememberFrame = { _ in }
            w.makeModel = { feed.model(signals: fake.signals, ending: { try await clock.wait($0) }) }
            w.extLive = true
            defer { w.window?.close() }
            w.show()
            await eventually("first") { feed.waits.count == 1 }
            let actions = try XCTUnwrap(w.model?.actions)
            actions.ask(force: false, [family[4].id])
            actions.answer(true)
            await eventually("5 seconds") { clock.waits == [.seconds(5)] }
            actions.ask(force: true, family.map(\.id))
            XCTAssertTrue(actions.question != nil)
            if turnedOff { w.extLive = false } else { w.window?.close() }
            XCTAssertTrue(actions.question == nil)
            actions.answer(true)                                // a click that was already on its way
            actions.ask(force: true, family.map(\.id))
            actions.answer(true)
            XCTAssertEqual(fake.sent, ["15 TERM"], "only what was answered before")
            await eventually("no timer is left") { clock.cancelled == 1 }
            XCTAssertEqual(actions.notes, [])
        }
    }

    func testARefreshAndASearchUnderAnOpenQuestion() async {
        let s = await stage(family)
        s.select([12, 15])
        s.actions.ask(force: false, s.actions.selected)
        let asked = s.actions.question
        s.model.type("helper")
        await eventually("searched") { s.model.rows.map(\.id.pid) == [11, 14] }
        XCTAssertEqual(s.selected, [], "the rows are hidden now")
        await s.next(family + [fakeProcess(16, name: "late")])
        XCTAssertEqual(s.actions.question, asked)
        s.actions.ask(force: true, [family[0].id])
        XCTAssertEqual(s.actions.question, asked, "one question at a time")
        s.actions.answer(true)
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, ["12 TERM", "15 TERM"], "once each")
    }

    // MARK: the question

    func testTheQuestionNamesEightAndTheNumberOfTheOthers() async {
        let rows = (21...40).map { fakeProcess(Int32($0)) }, s = await stage(rows)
        s.actions.ask(force: true, rows.map(\.id))
        let many = s.actions.question
        XCTAssertEqual(many?.title, "Force End 20 programs?")
        XCTAssertEqual(many?.names, (21...28).map { "p\($0) (\($0))" } + ["and 12 more"])
        XCTAssertEqual(many?.warning, "They end at once. Unsaved work is lost.")
        XCTAssertTrue(many?.hidden == nil)
        s.actions.answer(false)
        XCTAssertEqual(s.fake.sent, [])
        s.actions.ask(force: false, [rows[0].id])
        XCTAssertEqual(s.actions.question?.title, "End p21 (21)?")
        XCTAssertEqual(s.actions.question?.names, [])
        XCTAssertEqual(s.actions.question?.warning, "It is asked to quit. Unsaved work may be lost.")
        XCTAssertEqual(s.feed.said.last, "End p21 (21)? It is asked to quit. Unsaved work may be lost.", "VoiceOver")
    }

    func testAClosedBranchSaysHowManyAreNotEnded() async {
        let s = await stage(family)
        s.model.setOpen(family[1].id, false)
        s.actions.ask(force: false, [family[1].id])
        XCTAssertEqual(s.actions.question?.hidden, "1 program below it is not ended.")
        s.actions.answer(false)
        s.actions.ask(force: false, [family[0].id])
        XCTAssertTrue(s.actions.question?.hidden == nil, "an open branch shows its rows")
        s.actions.answer(false)
        s.model.setOpen(family[0].id, false)
        s.actions.ask(force: false, [family[0].id])
        XCTAssertEqual(s.actions.question?.hidden, "3 programs below it are not ended.", "all levels")
        s.actions.answer(false)
        s.actions.ask(force: false, [family[0].id, family[4].id])
        XCTAssertEqual(s.actions.question?.hidden, "3 programs below them are not ended.")
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, ["11 TERM", "15 TERM"])
    }

    func testReturnAndEscapeEndNothing() async throws {
        for still in [false, true] {
            let s = await stage(family, still: still)
            s.select([15])
            for (code, text) in [(UInt16(36), "\r"), (76, "\u{3}"), (53, "\u{1B}"), (49, " ")] {
                for turned in [false, true] where !(turned && code == 49) {
                    s.actions.ask(force: true, s.actions.selected)
                    await s.settle()
                    let shade = try XCTUnwrap(s.shade)
                    XCTAssertTrue(s.window.firstResponder === shade, "the question has the keys")
                    if turned {
                        shade.keyDown(with: try key(48, "\t"))
                        await s.settle()
                    }
                    shade.keyDown(with: try key(code, text))
                    XCTAssertTrue(s.actions.question == nil, "key \(code)")
                    await s.settle()
                    XCTAssertTrue(s.shade == nil)
                    XCTAssertTrue(s.window.firstResponder === s.table, "the keys are the table's again")
                }
            }
            XCTAssertEqual(s.fake.sent, [])
            XCTAssertEqual(s.selected, [15], "only the question closed")
        }
    }

    func testTheKeyboardCanEndAndNoOtherKeyGetsThrough() async throws {
        let s = await stage(family)
        s.select([15])
        s.actions.ask(force: false, s.actions.selected)
        await s.settle()
        let shade = try XCTUnwrap(s.shade), table = try XCTUnwrap(s.table)
        _ = table.performKeyEquivalent(with: try key(3, "f", .command))
        XCTAssertTrue(s.window.firstResponder === shade, "Command-F does not take the keys away")
        XCTAssertTrue(s.controller?.menu(at: 0) == nil)
        shade.keyDown(with: try key(0, "a"))
        shade.keyDown(with: try key(48, "\t"))
        await s.settle()
        shade.keyDown(with: try key(49, " ", held: true))
        XCTAssertTrue(s.actions.question != nil, "a key held down answers nothing")
        shade.keyDown(with: try key(49, " "))
        XCTAssertEqual(s.fake.sent, ["15 TERM"])
    }

    // MARK: the result

    func testSilentWhenAllEnded() async {
        let s = await stage(family)
        s.actions.ask(force: false, [family[4].id])
        s.actions.answer(true)
        await eventually("waiting") { s.clock.waits == [.seconds(5)] }
        s.fake.end(15)
        let said = s.feed.said.count
        s.clock.go()
        await s.settle()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(s.actions.notes, [])
        XCTAssertEqual(s.feed.said.count, said)
    }

    func testStillThereAfterFiveSecondsOffersForceEndForItAlone() async {
        let s = await stage(family)
        s.actions.ask(force: false, [family[3].id, family[4].id])
        s.actions.answer(true)
        await eventually("waiting") { s.clock.waits.count == 1 }
        s.fake.end(14)
        s.clock.go()
        await eventually("said") { s.actions.notes.count == 1 }
        await eventually("read once after it") { s.feed.waits.count == 2 }
        XCTAssertEqual(s.actions.notes.map(\.text), ["other (15) is still running 5 seconds after End"])
        XCTAssertEqual(s.actions.notes.map(\.offersForce), [true])
        s.actions.ask(force: true, s.actions.notes.map(\.id))
        XCTAssertEqual(s.actions.question?.title, "Force End other (15)?", "asked for again")
        XCTAssertEqual(s.fake.sent, ["14 TERM", "15 TERM"])
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent.last, "15 KILL")
        XCTAssertEqual(s.actions.notes, [], "its old line is gone")
        await eventually("waiting") { s.clock.waits.count == 2 }
        s.clock.go()
        await eventually("said") { s.actions.notes.count == 1 }
        await eventually("read once after it") { s.feed.waits.count == 3 }
        XCTAssertEqual(s.actions.notes.map(\.text), ["other (15) is still running 5 seconds after Force End"])
        XCTAssertEqual(s.actions.notes.map(\.offersForce), [false])
        await s.next(family.filter { $0.id.pid != 15 })
        XCTAssertEqual(s.actions.notes, [], "it ended after all")
    }

    func testAnOlderWaitSaysNothingAfterForceEnd() async {
        let s = await stage(family)
        s.actions.ask(force: false, [family[4].id])
        s.actions.answer(true)
        await eventually("first") { s.clock.waits.count == 1 }
        s.actions.ask(force: true, [family[4].id])
        s.actions.answer(true)
        await eventually("second") { s.clock.waits.count == 2 }
        s.clock.go()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(s.actions.notes, [], "Force End was sent a moment ago")
        s.clock.go()
        await eventually("said") { s.actions.notes.count == 1 }
        XCTAssertEqual(s.actions.notes.map(\.offersForce), [false])
    }

    // MARK: refused programs

    func testARefusedProgramIsNamedAndNeverCountedAsEnded() async {
        let rows = family + [fakeProcess(16, name: "rootd"), fakeProcess(17, name: "WindowServer")], s = await stage(rows)
        s.fake.roots = [16]
        s.select([16])
        XCTAssertEqual(s.actions.selection, EndSelection(count: 1, refusal: "belongs to root"))
        XCTAssertFalse(s.actions.selection.canEnd)
        XCTAssertEqual(ProcessCommand.end.look(in: s.model).tip, "End is not possible: belongs to root")
        s.actions.ask(force: false, s.actions.selected)
        XCTAssertTrue(s.actions.question == nil)
        XCTAssertEqual(s.actions.notes.map(\.text), ["rootd (16) was left alone: belongs to root"], "asked by a key")
        s.actions.clearNotes()
        s.select([15, 16, 17])
        XCTAssertTrue(s.actions.selection.canEnd, "one of them can be")
        s.actions.ask(force: false, s.actions.selected)
        XCTAssertEqual(s.actions.question?.title, "End other (15)?")
        XCTAssertEqual(s.actions.question?.leftOut, ["rootd (16) is left alone: belongs to root",
                                                     "WindowServer (17) is left alone: protected: WindowServer"])
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, ["15 TERM"])
        // Refused only at the signal.
        s.actions.ask(force: true, [family[3].id])
        s.fake.roots = [14, 16]
        s.actions.answer(true)
        XCTAssertEqual(s.fake.sent, ["15 TERM"])
        XCTAssertEqual(s.actions.notes.map(\.text), ["helper (14) was left alone: belongs to root"])
    }

    // MARK: menu and keys

    func testTheMenuIsAboutTheRowUnderThePointer() async throws {
        let rows = family + [fakeProcess(16, name: "rootd")], s = await stage(rows)
        s.fake.roots = [16]
        s.select([13, 14])
        let both = try XCTUnwrap(s.controller?.menu(at: s.place(14)))
        XCTAssertEqual(s.selected, [13, 14], "a row of the selection keeps it")
        XCTAssertEqual(both.items.map(\.title), ["Properties\u{2026}", "Show in Finder", "Search Online", "", "End\u{2026}", "End Tree\u{2026}", "Suspend\u{2026}", "Suspend Tree\u{2026}",
                                                 "Resume", "Resume Tree", "Restart\u{2026}", "Force End\u{2026}", "Force End Tree\u{2026}", "",
                                                 "Priority", "Background", "", "Show Details", "", "Copy", "Copy All"])
        XCTAssertFalse(both.autoenablesItems)
        XCTAssertEqual(both.items.filter { $0.isEnabled && !$0.isSeparatorItem }.map(\.title), ["End\u{2026}", "Suspend\u{2026}", "Force End\u{2026}", "Priority", "Background", "Show Details", "Copy", "Copy All"])
        let table = try XCTUnwrap(s.table)
        let at = table.convert(NSPoint(x: 40, y: table.rect(ofRow: s.place(15)).midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let other = try XCTUnwrap(table.menu(for: click))
        XCTAssertEqual(s.selected, [15], "another row is selected first")
        await s.next(rows.filter { $0.id.pid != 12 })           // the rows moved under the open menu
        s.select([13])
        (other.items.first { $0.title == "Force End\u{2026}" } as? ProcessMenuItem)?.press()
        XCTAssertEqual(s.actions.question?.title, "Force End other (15)?")
        s.actions.answer(false)
        let refused = try XCTUnwrap(s.controller?.menu(at: s.place(16)))
        let ends = refused.items.filter { $0.title == "End\u{2026}" || $0.title == "Force End\u{2026}" }
        XCTAssertEqual(ends.map(\.toolTip), ["End is not possible: belongs to root", "Force End is not possible: belongs to root"])
        XCTAssertEqual(ends.map(\.isEnabled), [false, false])
        XCTAssertTrue(s.controller?.menu(at: -1) == nil, "below the last row")
    }

    func testCommandDeleteAsksOnlyWhileTheTableHasTheKeys() async throws {
        let s = await stage(family), table = try XCTUnwrap(s.table), field = try XCTUnwrap(s.field)
        let end = try key(51, "\u{7F}", .command), force = try key(51, "\u{7F}", [.command, .option])
        s.window.makeFirstResponder(table)
        XCTAssertFalse(table.performKeyEquivalent(with: end), "nothing is selected")
        s.select([15])
        XCTAssertTrue(table.performKeyEquivalent(with: end))
        XCTAssertEqual(s.actions.question?.force, false)
        s.actions.answer(false)
        XCTAssertTrue(table.performKeyEquivalent(with: force))
        XCTAssertEqual(s.actions.question?.force, true)
        s.actions.answer(false)
        XCTAssertFalse(table.performKeyEquivalent(with: try key(51, "\u{7F}", [.command, .shift])))
        XCTAssertFalse(table.performKeyEquivalent(with: try key(51, "\u{7F}", .command, held: true)))
        s.window.makeFirstResponder(field)
        XCTAssertFalse(table.performKeyEquivalent(with: end), "there it deletes text")
        XCTAssertTrue(s.actions.question == nil)
        XCTAssertEqual(s.fake.sent, [])
    }

    // MARK: names

    func testANameWithLineBreaksIsOneLineEverywhere() async {
        XCTAssertEqual(ProcessText.shown("a\r\nb\u{2028}\u{7}c\u{85}"), "a b c")
        XCTAssertEqual(ProcessText.shown("\nexe\u{202E}gpj"), "exe gpj")
        XCTAssertEqual(ProcessText.shown("Наблюдател 👩‍👩‍👧"), "Наблюдател 👩‍👩‍👧")
        let odd = fakeProcess(15, name: "other\nand\u{B}more\r\n", path: "/tmp/a\nb", user: "ex\nample")
        let s = await stage([fakeProcess(14, name: "plain"), odd, fakeProcess(16, parent: 15)])
        let plain = s.cell(14, .name)?.label.frame ?? .zero, broken = s.cell(15, .name)?.label.frame ?? .zero
        XCTAssertGreaterThan(plain.height, 5)
        XCTAssertEqual(broken.height, plain.height, "one line high")
        XCTAssertEqual(broken.minY, plain.minY)
        XCTAssertGreaterThanOrEqual(broken.minY, 0, "inside its row")
        XCTAssertEqual(s.cell(15, .name)?.label.stringValue, "other and more")
        XCTAssertEqual(s.cell(15, .user)?.label.frame.height, s.cell(14, .user)?.label.frame.height)
        XCTAssertEqual(s.table?.rowView(atRow: s.place(15), makeIfNecessary: false)?.accessibilityLabel(), "other and more, PID 15, CPU 0.00%")
        XCTAssertEqual(s.cell(15, .name)?.triangle?.accessibilityLabel(), "Close the branch of other and more")
        s.select([15])
        s.actions.toggleCard()
        XCTAssertEqual(s.actions.card?.name, "other and more")
        XCTAssertEqual(s.actions.card?.path, "/tmp/a b")
        XCTAssertEqual(s.actions.card?.file, "/tmp/a\nb", "Finder gets the real one")
        XCTAssertEqual(s.actions.card?.copied.components(separatedBy: .newlines).count, 6)
        s.actions.ask(force: false, s.actions.selected)
        XCTAssertEqual(s.actions.question?.title, "End other and more (15)?")
        s.actions.answer(false)
    }

    func testAParentThatDoesNotFitIsSlantedToo() async throws {
        let contrast = ThemeRuntime.increaseContrast
        defer { ThemeRuntime.increaseContrast = contrast }
        for high in [false, true] {
            ThemeRuntime.increaseContrast = high
            let s = await stage(family)
            s.model.type("worker")
            await eventually("found") { s.model.rows.map(\.id.pid) == [11, 12, 13] }
            await s.settle()
            func isSlanted(_ pid: Int32, _ column: ProcessColumn) -> Bool? {
                s.cell(pid, column)?.label.font?.fontDescriptor.symbolicTraits.contains(.italic)
            }
            for column in [ProcessColumn.name, .pid, .cpuOfMac, .memory, .disk, .user] {
                XCTAssertEqual(isSlanted(11, column), true, "\(column), contrast \(high)")
                XCTAssertEqual(isSlanted(13, column), false, "\(column), contrast \(high)")
            }
            s.model.type("")
            await s.settle()
            XCTAssertEqual(isSlanted(11, .name), false)
        }
    }

    // MARK: the card

    func testTheCardIsAboutOneSelectedRowAndReadsNothing() async throws {
        let file = tempDir("process-card").appendingPathComponent("tool")
        try Data().write(to: file)
        let rows = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, start: 20, name: "shell", path: file.path),
                    fakeProcess(13, parent: 99, name: "lost")]
        let s = await stage(rows)
        s.select([12])
        XCTAssertTrue(s.actions.card == nil, "closed: nothing is looked up")
        s.actions.toggleCard()
        let card = try XCTUnwrap(s.actions.card)
        XCTAssertEqual(card.user, "example (501)")
        XCTAssertEqual(card.parent, .init(pid: 11, name: "launcher", row: rows[0].id))
        card.copy()
        defer { Pasteboard.general.clearContents() }
        XCTAssertEqual(Pasteboard.general.string(forType: .string),
                       "Name: shell\nPath: \(file.path)\nUser: example (501)\nPID: 12\nParent: launcher (11)\nStarted: \(card.started)")
        var shown: [URL] = []
        s.actions.reveal = { shown.append($0) }
        s.actions.showInFinder()
        XCTAssertEqual(shown.map(\.path), [file.path])
        try FileManager.default.removeItem(at: file)
        s.actions.showInFinder()
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(s.actions.notes.map(\.text), ["The file of shell (12) is no longer there"])
        s.actions.clearNotes()

        await s.settle()
        var published = 0
        let watch = s.actions.objectWillChange.sink { published += 1 }
        await s.next([rows[0], fakeProcess(12, parent: 11, start: 20, name: "shell", path: file.path, cpu: 0.7), rows[2]])
        XCTAssertEqual(published, 0, "a refresh with new numbers draws nothing of the card, the bar or the question")
        watch.cancel()

        let row = try XCTUnwrap(card.parent?.row)
        s.actions.goTo?(row)
        XCTAssertEqual(s.selected, [11])
        XCTAssertEqual(s.actions.card?.name, "launcher")
        s.select([13])
        XCTAssertEqual(s.actions.card?.parent, .init(pid: 99, name: nil, row: nil))
        s.select([11, 12])
        XCTAssertTrue(s.actions.card == nil, "two rows")
        s.select([12])
        await s.next([rows[0], rows[2]])
        XCTAssertTrue(s.actions.card == nil, "it ended")
        XCTAssertEqual(s.actions.selection, EndSelection())
    }

    func testAYoungerProcessWithTheParentsNumberIsNotTheParent() {
        let rows = [fakeProcess(11, start: 50, name: "late"), fakeProcess(12, parent: 11, start: 20)]
        let card = ProcessCardContent(rows[1], in: rows)
        XCTAssertEqual(card.parent, .init(pid: 11, name: nil, row: nil))
        let old = fakeProcess(11, name: "old"), other = ProcessCardContent(rows[1], in: [old, rows[1]])
        XCTAssertEqual(other.parent, .init(pid: 11, name: "old", row: old.id))
    }

    // MARK: real processes, only children these rows started

    private func sleeper() throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        addTeardownBlock {
            if child.isRunning { child.terminate() }
            while child.isRunning { try await Task.sleep(for: .milliseconds(5)) }   // waitUntilExit after an await can stand still for good
        }
        return child
    }

    func testTheLiveRoutePassesTheStartTimeOn() throws {
        let child = try sleeper()
        XCTAssertEqual(ProcessSignals().kill(child.processIdentifier, false, 1), "it has ended")
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(child.isRunning, "a child with another start time is left alone")
    }

    /// The list's own start time is the one the guard compares with, and the signal arrives.
    func testARealChildIsEndedByItsRow() async throws {
        let child = try sleeper(), pid = child.processIdentifier
        var table = ProcessTable()
        let row = try XCTUnwrap(table.read()?.first { $0.id.pid == pid })
        XCTAssertEqual(row.id.startedMicroseconds, KillProcessSupport.startTime(pid))
        let live = ProcessSignals()
        let only = ProcessSignals(refusal: live.refusal, kill: { asked, force, start in
            guard asked == pid else { XCTFail("not the child"); return "not the child" }
            return live.kill(asked, force, start)
        }, start: live.start)
        let clock = HandClock()
        let actions = ProcessActions(signals: only, pause: { try await clock.wait($0) })
        defer { actions.stop() }
        actions.take([row], [])
        actions.ask(force: false, [row.id])
        XCTAssertEqual(actions.question?.title, "End sleep (\(pid))?")
        XCTAssertTrue(child.isRunning, "asking ends nothing")
        actions.answer(true)
        await eventually("ended") { !child.isRunning }
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.terminationStatus, SIGTERM)
        await eventually("waiting") { clock.waits.count == 1 }
        clock.go()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(actions.notes, [], "ended as asked: silent")
    }
}
