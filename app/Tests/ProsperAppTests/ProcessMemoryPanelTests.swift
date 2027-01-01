import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3157: the search panel as a plain model: states, controls and words, with a real `ScanSession` on made-up memory.
final class ProcessMemoryPanelTests: XCTestCase {
    private static let start: UInt64 = 0x10000

    /// A panel and the session it speaks to. Each order is done for real and has to be taken; the answer waits until
    /// the test hands it over.
    private final class Rig {
        var panel: ScanPanel
        let target = FakeTarget(pages: 1, at: ProcessMemoryPanelTests.start)
        private(set) var orders: [ScanOrder] = []
        private(set) var answers: [ScanEvent] = []
        private let test: XCTestCase, settings: ScanSettings
        private var memory: RangedMemory
        private(set) var session: ScanSession

        init(_ test: XCTestCase, _ folder: URL, locale: String = "en_US") {
            self.test = test
            panel = ScanPanel(locale: Locale(identifier: locale))
            var settings = test.scanSettings(folder)
            // Three sevens are too many, "unknown" is not counted.
            settings.limits.results = 2
            self.settings = settings
            for (index, value) in [Int32(7), 7, 7, 100, 100].enumerated() {
                target.put(value, at: ProcessMemoryPanelTests.start + UInt64(index * 4))
            }
            memory = RangedMemory(target)
            session = ScanSession(memory: memory, settings: settings)
        }

        @discardableResult
        func send(_ events: ScanEvent..., file: StaticString = #filePath, line: UInt = #line) -> ScanOrder? {
            var last: ScanOrder?
            for event in events {
                last = panel.handle(event)
                if event == .program(.opened) {
                    memory = RangedMemory(target)
                    session = ScanSession(memory: memory, settings: settings)
                }
                if let last { obey(last, file, line) }
            }
            return last
        }

        /// Hands over what the engine said last.
        @discardableResult
        func answer(file: StaticString = #filePath, line: UInt = #line) -> ScanOrder? {
            guard let last = answers.last else { XCTFail("no search", file: file, line: line); return nil }
            return send(last, file: file, line: line)
        }

        private func obey(_ order: ScanOrder, _ file: StaticString, _ line: UInt) {
            orders.append(order)
            do {
                switch order {
                case .first(let number, let rule, let step, let area):
                    memory.range = area.range
                    let end = try test.ending { try session.first(rule, step: step, ending: area.ending, done: $0) }
                    take(number, end)
                case .next(let number, let rule, let step, let area, _, _):
                    XCTAssertEqual(step ?? area.ending?.step, session.result?.step, file: file, line: line)
                    let end = try test.ending { try session.next(rule, done: $0) }
                    take(number, end)
                case .cancel: session.cancel()
                case .undo: XCTAssertTrue(session.undo(), "no step in the engine", file: file, line: line)
                case .forget: session.clear()
                }
            } catch { XCTFail("the engine refused \(order): \(error)", file: file, line: line) }
        }

        private func take(_ number: Int, _ end: ScanEnd?) {
            guard let end else { return }
            answers.append(.finished(number, ScanOutcome(end, found: session.result?.count ?? 0)))
        }
    }

    /// Every state a panel can be in, by the way that leads there.
    private func states() -> [(name: String, rig: Rig)] {
        let folder = tempDir()
        func rig(_ way: (Rig) -> Void) -> Rig {
            let rig = Rig(self, folder)
            way(rig)
            return rig
        }
        func between(_ rig: Rig) { rig.send(.program(.opened), .rule(.unknown), .search); rig.answer() }
        func stepped(_ rig: Rig) { between(rig); rig.send(.value("100"), .next); rig.answer() }
        return [
            ("no program", rig { _ in }),
            ("refused", rig { $0.send(.program(.refused)) }),
            ("before", rig { $0.send(.program(.opened)) }),
            ("before, typed", rig { $0.send(.program(.opened), .value("100")) }),
            ("before, wrong", rig { $0.send(.program(.opened), .value("12.7")) }),
            ("first", rig { $0.send(.program(.opened), .value("100"), .search) }),
            ("first, stopping", rig { $0.send(.program(.opened), .value("100"), .search, .cancel) }),
            ("first stopped", rig { $0.send(.program(.opened), .value("7"), .search); $0.answer() }),
            ("between", rig(between)),
            ("between, a step", rig(stepped)),
            ("next", rig { between($0); $0.send(.value("100"), .next) }),
            ("next, stopping", rig { stepped($0); $0.send(.rule(.same), .next, .cancel) }),
            ("next stopped", rig { between($0); $0.send(.value("7"), .next); $0.answer() }),
            ("nothing left", rig { between($0); $0.send(.value("55"), .next); $0.answer() }),
            ("new search", rig { stepped($0); $0.send(.search) }),
            ("first after new search", rig { stepped($0); $0.send(.search, .search) }),
            ("first after new search, final", rig {
                stepped($0)
                $0.send(.search)
                if let number = $0.panel.newSearch { $0.send(.search, .newSearchIsFinal(number)) }
            }),
            ("ended", rig { stepped($0); $0.send(.program(.ended)) }),
        ]
    }

    private func events(_ panel: ScanPanel) -> [ScanEvent] {
        var number = 0
        if case .searching(let search) = panel.phase { number = search.number }
        return ScanProgramEvent.allCases.map { .program($0) } + RuleKind.allCases.map { .rule($0) }
            + ValueShape.allCases.map { .shape($0) }
            + [.search, .next, .enter, .undo, .cancel, .value("100"), .value(""), .secondValue("5"), .sign(false), .hex(true),
               .not(true), .percent(true), .ignoreCase(true),
               .start("10000"), .end("0"), .allMemory, .everyByte(true), .rounding(.cut), .ending("10"), .ending("x"),
               .writable(.either), .executable(.must), .copied(.mustNot), .changedOnly(true), .usualPages, .allPages, .takeOffer(.first), .takeOffer(.second),
               .progress(number, ScanProgress(done: 1, all: 2)), .progress(number - 1, ScanProgress(done: 1, all: 2)),
               .finished(number, .done(found: 1)), .finished(number, .stopped(.cancelled)),
               .finished(number, .stopped(.targetGone)), .finished(number - 1, .done(found: 9)),
               .refused(number, .badStep), .refused(number, .needsEarlierScan), .newSearchIsFinal(panel.newSearch ?? 0)]
    }

    // MARK: States

    func testEveryEventInEveryStateAsksForNothingTheEngineRefuses() {
        let count = states().count, all = events(ScanPanel(locale: Locale(identifier: "en_US"))).count
        for number in 0..<all {
            let states = states()
            XCTAssertEqual(states.count, count)
            for (name, rig) in states {
                let events = events(rig.panel)
                guard number < events.count else { return XCTFail("\(name): fewer events") }
                let event = events[number], before = rig.panel
                var wasSearching = false
                if case .searching = before.phase { wasSearching = true }
                let order = rig.send(event)
                switch order {
                case .first, .next:
                    XCTAssertFalse(wasSearching, "\(name), \(event): two searches at once")
                    XCTAssertNil(rig.panel.handle(event), "\(name), \(event): asked twice")
                case .cancel:
                    XCTAssertTrue(wasSearching, "\(name), \(event)")
                    XCTAssertNil(rig.panel.handle(event), "\(name), \(event): asked twice")
                case .undo: XCTAssertFalse(wasSearching, "\(name), \(event)")
                case .forget, nil: break
                }
                XCTAssertTrue(rig.panel.rules.contains(rig.panel.fields.rule), "\(name), \(event)")
                checkLooks(rig.panel, "\(name), \(event)")
            }
        }
    }

    private func checkLooks(_ panel: ScanPanel, _ name: String) {
        for control in ScanControl.allCases {
            let look = panel.look(control)
            XCTAssertFalse(look.title.isEmpty || look.voice.isEmpty, "\(name): \(control)")
            XCTAssertEqual(look.reason?.isEmpty, look.isThere && !look.isOn ? false : nil, "\(name): \(control)")
            XCTAssertTrue(look.isThere || !look.isOn, "\(name): \(control)")
        }
        let keys = ScanControl.allCases.map(panel.look).filter(\.isOn).compactMap(\.key)
        XCTAssertEqual(keys.count, Set(keys).count, "\(name): one key, one control")
    }

    func testWhichControlIsOnInEachState() {
        let fields: Set<ScanControl> = [.value, .rule, .hex, .not], fixed: Set<ScanControl> = [.kind, .sign, .step, .start, .end, .allMemory, .ending,
                                                                                                        .writable, .executable, .copied, .changedOnly, .usualPages, .allPages]
        let expected: [String: Set<ScanControl>] = [
            "no program": [], "refused": [], "ended": [],
            "before": fields.union(fixed), "before, wrong": fields.union(fixed),
            "before, typed": fields.union(fixed).union([.search]), "first stopped": fields.union(fixed).union([.search]),
            "first": [.cancel], "next": [.cancel], "first after new search": [.cancel], "first after new search, final": [.cancel],
            "first, stopping": [], "next, stopping": [],
            "between": fields.union([.search, .repeats]), "between, a step": fields.union([.search, .next, .undo, .repeats]),
            "next stopped": fields.union([.search, .next, .repeats]), "nothing left": fields.union([.search, .undo]),
            "new search": fields.union(fixed).union([.search, .undo]),
        ]
        let states = states()
        XCTAssertEqual(states.count, expected.count)
        for (name, rig) in states {
            XCTAssertEqual(Set(ScanControl.allCases.filter { rig.panel.look($0).isOn }), expected[name], name)
        }
    }

    func testReasonsKeysAndTitlesOfTheButtons() {
        let rig = Rig(self, tempDir())
        XCTAssertEqual(rig.panel.look(.search).reason, "Choose a program first.")
        rig.send(.program(.opened))
        XCTAssertEqual(rig.panel.look(.search).reason, "Type a number.")
        XCTAssertEqual(rig.panel.look(.search).title, "First Search")
        XCTAssertEqual(rig.panel.look(.search).key, .enter)
        XCTAssertFalse(rig.panel.look(.cancel).isThere)
        XCTAssertFalse(rig.panel.look(.secondValue).isThere)
        rig.send(.value("100"), .search)
        XCTAssertEqual(rig.panel.look(.value).reason, "Wait until the search ends, or cancel it.")
        rig.answer()
        XCTAssertEqual(rig.panel.look(.kind).reason, "Start a new search to change this.")
        XCTAssertEqual(rig.panel.look(.search).title, "New Search")
        XCTAssertEqual(rig.panel.look(.next).key, .enter)
        XCTAssertEqual(rig.panel.look(.search).key, .optionCommandN)
        rig.send(.shape(.double), .everyByte(true), .start("5"))
        XCTAssertEqual([rig.panel.fields.shape == .whole4, rig.panel.fields.everyByte, rig.panel.fields.start.isEmpty], [true, false, true])
        rig.send(.rule(.between))
        XCTAssertTrue(rig.panel.look(.secondValue).isOn)
        XCTAssertEqual(rig.panel.look(.next).reason, "Type a number.")
        rig.send(.rule(.exact), .search, .shape(.double))
        XCTAssertFalse(rig.panel.look(.hex).isThere || rig.panel.look(.sign).isThere)
        rig.send(.shape(.whole1))
        XCTAssertFalse(rig.panel.look(.step).isThere, "one byte: both steps are the same")
    }

    // MARK: With the engine

    func testAHundredThenChangedThenUndo() throws {
        let rig = Rig(self, tempDir())
        rig.send(.program(.opened), .value("100"), .enter)
        XCTAssertEqual(rig.panel.focusTurn, 0)
        rig.answer()
        XCTAssertEqual(rig.panel.found, 2)
        XCTAssertEqual(rig.panel.status, "2 found")
        XCTAssertEqual(rig.panel.focus, .value)
        XCTAssertEqual(rig.panel.focusTurn, 1)
        rig.target.put(Int32(90), at: Self.start + 12)
        rig.send(.rule(.changed))
        XCTAssertFalse(rig.panel.look(.value).isThere)
        XCTAssertEqual(rig.panel.focus, .next)
        rig.send(.enter)
        rig.answer()
        XCTAssertEqual(rig.panel.found, 1)
        XCTAssertEqual(rig.panel.fields.rule, .changed, "the rule stays")
        XCTAssertEqual(try addresses(rig.session), [Self.start + 12])
        XCTAssertEqual(rig.send(.undo), .undo)
        XCTAssertEqual(rig.panel.found, rig.session.result?.count)
        XCTAssertEqual(rig.panel.status, "One step back. Your 2 results are still here.")
        XCTAssertNil(rig.send(.undo), "one step")
        XCTAssertEqual(rig.panel.look(.undo).reason, "There is no step to go back to.")
    }

    func testASearchThatStopsLeavesWhatTheSessionLeaves() throws {
        let rig = Rig(self, tempDir())
        rig.send(.program(.opened), .value("7"), .search)
        rig.answer()
        XCTAssertEqual(rig.panel.phase, .before)
        XCTAssertTrue(rig.session.result == nil)
        XCTAssertEqual(rig.panel.status, "Stopped: more than 2 results. Look for something rarer. Nothing was kept.")
        rig.send(.value("100"), .search)
        rig.answer()
        rig.send(.rule(.same), .next)
        rig.answer()
        let held = rig.session.result
        // Cancelled while the engine really reads.
        let stop = ReadStop()
        rig.target.onRead = { _ in stop.hold() }
        guard case .next(let number, let rule, _, _, _, _)? = rig.panel.handle(.next) else { return XCTFail("no order") }
        let end = try ending { done in
            try rig.session.next(rule, done: done)
            XCTAssertTrue(stop.waitUntilHeld())
            XCTAssertEqual(rig.panel.handle(.cancel), .cancel(number: number))
            rig.session.cancel()
            stop.letGo()
        }
        rig.target.onRead = { _ in }
        XCTAssertNil(rig.panel.handle(.finished(number, ScanOutcome(try XCTUnwrap(end), found: 99))))
        XCTAssertEqual(rig.panel.phase, .between)
        XCTAssertTrue(rig.session.result === held)
        XCTAssertEqual(rig.panel.found, held?.count)
        XCTAssertEqual(rig.panel.status, "Search cancelled. Your 2 results are still here.")
        XCTAssertEqual(rig.send(.undo), .undo, "the step back is there too")
    }

    func testALateAnswerChangesNothing() throws {
        let rig = Rig(self, tempDir())
        rig.send(.program(.opened), .value("100"), .search)
        let old = try XCTUnwrap(rig.answers.last)
        rig.answer()
        rig.send(.search)
        XCTAssertNil(rig.send(.undo), "the engine still has the hits")
        rig.send(.next)
        let before = rig.panel
        for late in [old, .progress(1, ScanProgress(done: 1, all: 1)), .refused(1, .badStep), .finished(2, .done(found: 9))] {
            XCTAssertNil(rig.panel.handle(late))
            XCTAssertEqual(rig.panel, before, "\(late)")
        }
        rig.answer()
        XCTAssertEqual(rig.panel.found, 2)
        let after = rig.panel
        XCTAssertNil(rig.panel.handle(try XCTUnwrap(rig.answers.last)))
        XCTAssertEqual(rig.panel, after, "the same answer twice")
    }

    func testNewSearchAndBack() throws {
        let rig = Rig(self, tempDir())
        rig.send(.program(.opened), .value("100"), .search)
        rig.answer()
        rig.send(.rule(.same), .next)
        rig.answer()
        let before = rig.panel
        XCTAssertNil(rig.send(.search), "asks nothing, frees nothing")
        XCTAssertEqual(rig.panel.fields.rule, .exact, "\"Not changed\" cannot start a search")
        XCTAssertEqual(rig.panel.status, "Undo brings back your 2 results.")
        XCTAssertEqual(rig.panel.look(.undo).voice, "Undo new search")
        // A first search that stops frees nothing either.
        rig.send(.value("7"), .search)
        rig.answer()
        XCTAssertEqual(rig.panel.phase, .before)
        XCTAssertNil(rig.send(.undo))
        XCTAssertEqual(rig.panel.fields, before.fields)
        XCTAssertEqual(rig.panel.status, before.status)
        XCTAssertEqual(rig.panel.found, rig.session.result?.count)
        XCTAssertEqual(rig.send(.undo), .undo)

        // The time runs out: before, during, and for an earlier New Search.
        rig.send(.search)
        let first = try XCTUnwrap(rig.panel.newSearch)
        rig.send(.undo, .search)
        let second = try XCTUnwrap(rig.panel.newSearch)
        XCTAssertNil(rig.send(.newSearchIsFinal(first)))
        XCTAssertNotNil(rig.panel.newSearch)
        rig.send(.value("7"), .search)
        XCTAssertNil(rig.send(.newSearchIsFinal(second)), "clear would cancel the search")
        XCTAssertEqual(rig.answer(), .forget)
        XCTAssertFalse(rig.panel.look(.undo).isOn)
        rig.send(.value("100"), .search)
        rig.answer()
        rig.send(.search)
        XCTAssertEqual(rig.send(.newSearchIsFinal(try XCTUnwrap(rig.panel.newSearch))), .forget)
        XCTAssertTrue(rig.session.result == nil)
        XCTAssertNil(rig.panel.status)
    }

    func testTheProgramEndsAndTheFieldsStay() {
        let rig = Rig(self, tempDir())
        rig.send(.program(.opened), .value("100"), .search)
        rig.answer()
        rig.target.end()
        rig.send(.next)
        XCTAssertEqual(rig.answer(), .forget)
        XCTAssertEqual(rig.panel.phase, .programEnded)
        XCTAssertEqual(rig.panel.fields.value, "100")
        XCTAssertTrue(rig.panel.found == nil && rig.session.result == nil)
        XCTAssertNil(rig.send(.program(.ended)), "said twice")
        rig.send(.program(.opened))
        XCTAssertTrue(rig.panel.look(.search).isOn)
    }

    func testARangeAndAStepReachTheEngine() throws {
        let rig = Rig(self, tempDir())
        rig.send(.program(.opened), .value("100"), .start("0x1_0010"), .search)
        rig.answer()
        XCTAssertEqual(try addresses(rig.session), [Self.start + 16])
        rig.send(.search, .start(""), .end("1 0010"), .search)
        rig.answer()
        XCTAssertEqual(try addresses(rig.session), [Self.start + 12], "a value has to end before the end")
        rig.target.put(Int32(0x64), at: Self.start + 33)
        rig.send(.search, .start("10011"), .end(""), .search)
        rig.answer()
        XCTAssertEqual(try addresses(rig.session), [], "the start moves up to a full step")
        rig.send(.search, .everyByte(true), .search)
        rig.answer()
        XCTAssertEqual(try addresses(rig.session), [Self.start + 33])
        rig.send(.search, .everyByte(false), .value("100"), .ending("10"), .search)
        rig.answer()
        XCTAssertEqual(try addresses(rig.session), [], "from 10011 on")
        rig.send(.search, .start(""), .search)
        rig.answer()
        XCTAssertEqual(try addresses(rig.session), [Self.start + 16])
        rig.send(.rule(.same), .next)
        rig.answer()
        XCTAssertEqual(rig.panel.found, 1)
        let high = RangedMemory(FakeTarget([(.max - 99, [UInt8](repeating: 0, count: 50))]))
        high.range = ScanRange(start: .max - 80, end: .max)
        XCTAssertEqual(try high.regions(), [MemoryRegion(start: .max - 80, size: 31)])
        high.range = ScanRange(start: 0, end: 5)
        XCTAssertEqual(try high.regions(), [])
    }

    func testBetweenInTheWrongOrderIsTakenWithoutAWord() {
        let rig = Rig(self, tempDir())
        rig.send(.program(.opened), .rule(.between), .value("150"), .secondValue("50"))
        XCTAssertTrue(rig.panel.note(.value) == nil && rig.panel.note(.secondValue) == nil)
        rig.send(.enter)
        rig.answer()
        XCTAssertEqual(rig.panel.found, 2)
    }

    func testTheNewFilesNeedFoundationOnly() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProcessMemoryCore")
        for name in ["ScanPanel", "ScanPanelControls", "ScanPanelFields", "ScanPanelWords", "ScanRange", "ScanEnding"] {
            let text = try String(contentsOf: dir.appendingPathComponent(name + ".swift"), encoding: .utf8)
            XCTAssertEqual(ImportScan.modules(in: text), ["Foundation"], name)
            for word in ["mach_", "task_", "MachCalls", "MachReader", "MachWriter"] {
                XCTAssertFalse(text.contains(word), "\(name): \(word)")
            }
        }
    }
}
