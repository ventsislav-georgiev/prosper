import AppKit
import Foundation
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3602: new, show, close, bring back and rename of tabs, and what comes back with one. Over a made-up tool; nothing is on screen.
@MainActor
final class ProcessLabTabLifeTests: XCTestCase {
    private typealias Rig = LabSessionRig

    /// Two tabs with results, in sets 1 and 2; the second one is of 8 bytes. The first is shown.
    private func two(_ first: Int = 3, _ second: Int = 3) async -> (rig: Rig, a: ProcessLabTab, b: ProcessLabTab) {
        let rig = Rig(), session = rig.session
        await rig.open()
        let a = session.shown, b = session.newTab()
        await rig.search(first)
        session.show(tab: b)
        session.send(.shape(.whole8))
        await rig.search(second, set: 2)
        session.show(tab: a)
        return (rig, a, b)
    }
    private func next(_ rig: Rig) async {
        rig.session.send(.next)
        await rig.answer(.success(.started))
    }
    private func drops(_ rig: Rig) -> [Int] { rig.tool.asked.compactMap { if case .drop(let set) = $0 { set } else { nil } } }
    private func model(_ rig: Rig) -> ProcessLabModel {
        ProcessLabModel(session: rig.session, picker: LabRig([]).picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
    }

    // MARK: L1

    func testEightTabsAreTheMostAndTheLastOneStays() async {
        let rig = Rig(), session = rig.session
        await rig.open()
        session.close(tab: session.shown)
        XCTAssertEqual(session.tabs.count, 1)
        XCTAssertTrue(session.closed == nil)
        XCTAssertFalse(session.look(of: session.shown).canClose)
        for _ in 0..<7 { XCTAssertTrue(session.addTab() != nil) }
        XCTAssertEqual(session.whyNotAddTab, ProcessLabSession.noMoreTabs)
        let shown = session.shown
        XCTAssertTrue(session.addTab() == nil)
        XCTAssertEqual(session.tabs.map(\.number), Array(1...8))
        XCTAssertTrue(session.shown === shown)
        XCTAssertEqual(shown.desk.note, "Eight tabs are the most. Close one first.")
    }

    func testANewTabHasTheUsualFieldsAndComesOnScreen() async {
        let rig = Rig(), fresh = Rig(), session = rig.session
        await rig.open()
        await fresh.open()
        session.send(.shape(.double))
        session.send(.value("12.5"))
        session.send(.start("1000"))
        let old = session.shown, new = session.addTab()
        XCTAssertTrue(session.shown === new)
        XCTAssertEqual(session.panel.fields, fresh.session.panel.fields)
        XCTAssertEqual(session.panel.phase, .before)
        XCTAssertEqual(old.panel.fields.value, "12.5")
    }

    // MARK: L2

    func testAClosedTabComesBackAtItsPlaceWithAllItHad() async {
        let (rig, a, b) = await two(), session = rig.session
        let c = session.newTab()
        session.show(tab: b)
        session.send(.value("77"))
        session.rename(b, to: "Gold")
        session.close(tab: b)
        XCTAssertTrue(session.shown === a)
        XCTAssertTrue(session.tabs.elementsEqual([a, c], by: ===))
        XCTAssertEqual(drops(rig), [])
        XCTAssertEqual(rig.alarms.map(\.seconds), [60])
        XCTAssertNil(session.whyNotReopen)
        // What is said to all reaches it meanwhile.
        await rig.say(.forgot([1], set: 2))
        XCTAssertEqual(session.state, .open)
        XCTAssertTrue(session.reopen())
        XCTAssertTrue(session.tabs.elementsEqual([a, b, c], by: ===))
        XCTAssertTrue(session.shown === b)
        XCTAssertEqual(b.name, "Gold")
        XCTAssertEqual(session.count, 3)
        XCTAssertEqual(session.panel.fields.value, "77")
        XCTAssertEqual(rig.alarms.count, 0)
        XCTAssertFalse(session.reopen(), "once")
        XCTAssertEqual(drops(rig), [])
        await next(rig)
        await rig.say(.done(found: 2, set: 2))
        XCTAssertEqual(b.count, 2)
    }

    func testAClosedTabGoesForGood() async throws {
        let ends: [(String, [Int], (Rig, ProcessLabTab) async throws -> Void)] = [
            ("the time is over", [2], { rig, _ in try XCTUnwrap(rig.alarms.first).body() }),
            ("another one is closed", [2], { rig, _ in
                let c = rig.session.newTab()
                rig.session.close(tab: c)
                XCTAssertTrue(rig.session.closed?.tab === c)
                XCTAssertTrue(rig.session.reopen())
            }),
            ("a search begins", [2], { rig, _ in
                rig.session.send(.next)
                guard case .next? = rig.tool.asked.last else { return XCTFail("the room is made first") }
            }),
            ("the program ends", [], { rig, _ in await rig.say(.over(MemoryOver(.ended, "It ended."))) }),
            ("another program", [], { rig, _ in await rig.open(Rig.program(8)) }),
            ("open again", [], { rig, _ in
                await rig.say(.over(MemoryOver(.ended, "It ended.")))
                rig.session.programs([Rig.program(9, start: 20)])
                rig.session.openItAgain()
                await rig.say(.opened)
            }),
            ("the window closes", [], { rig, _ in rig.session.close() }),
        ]
        for (what, dropped, end) in ends {
            let (rig, a, b) = await two(), old = rig.tool
            rig.session.close(tab: b)
            try await end(rig, a)
            XCTAssertTrue(rig.session.closed == nil, what)
            XCTAssertEqual(old.asked.compactMap { if case .drop(let set) = $0 { set } else { nil } }, dropped, what)
            XCTAssertNil(b.set, what)
            XCTAssertEqual(rig.alarms.count, 0, what)
            XCTAssertFalse(rig.session.reopen(), what)
            XCTAssertEqual(a.desk.note ?? rig.session.shown.desk.note, ProcessLabSession.noClosedTab, what)
        }
        // The right to change says nothing about tabs.
        let (rig, _, b) = await two()
        await rig.say(.mayChange(.yes))
        rig.session.close(tab: b)
        await rig.say(.mayChange(.takenBack))
        XCTAssertTrue(rig.session.reopen())
        XCTAssertEqual(b.count, 3)
    }

    func testATabClosedDuringItsSearchIsCancelledAndHearsItsOwnNews() async {
        for isBack in [true, false] {
            let (rig, a, b) = await two(), session = rig.session
            await next(rig)
            session.close(tab: a)
            XCTAssertEqual(rig.tool.cancels, [1])
            XCTAssertEqual(drops(rig), [])
            XCTAssertEqual(b.panel.busy, "\u{201C}Search 1: 4 bytes\u{201D} is being stopped. Try again in a moment.")
            if isBack {
                await rig.say(.stopped(.cancelled, set: 1))
                XCTAssertNil(b.panel.busy)
                XCTAssertTrue(session.reopen())
                XCTAssertEqual(a.panel.phase, .between)
            } else {
                // It was done before the tool heard of it.
                await rig.say(.done(found: 2, set: 1))
                XCTAssertEqual([a.count, b.count], [2, 3])
                rig.alarms.forEach { $0.body() }
                XCTAssertEqual(drops(rig), [1])
                await rig.answer(.success(.forgotten))
                await rig.say(.done(found: 9, set: 1))
                XCTAssertEqual(session.state, .open, "sec-1, C6: a number that was sent")
                XCTAssertEqual(b.count, 3)
                await rig.say(.done(found: 9, set: 9))
                XCTAssertEqual(session.state, .over)
            }
        }
        // The tool refused it, after the tab was closed.
        let (rig, a, _) = await two(), session = rig.session
        session.send(.next)
        session.close(tab: a)
        await rig.answer(.failure(.scan(.alreadyScanning)))
        XCTAssertTrue(session.reopen())
        XCTAssertEqual(a.panel.phase, .between)
        XCTAssertFalse(session.isSearching)
    }

    func testWithEightOpenTheClosedOneCannotComeBack() async {
        let (rig, a, b) = await two(), session = rig.session
        session.close(tab: b)
        while session.addTab() != nil {}
        XCTAssertEqual(session.tabs.count, 8)
        XCTAssertFalse(session.reopen())
        XCTAssertEqual(session.shown.desk.note, ProcessLabSession.noRoomForClosed)
        XCTAssertTrue(session.closed?.tab === b)
        XCTAssertTrue(session.tabs.first === a)
    }

    // MARK: L3, L5

    func testWhatIsShownAgainIsThereAtOnceAndItsValuesAreAskedFor() async {
        let (rig, a, b) = await two(), session = rig.session
        session.show(0..<3)
        await rig.answer(Rig.rows(0..<3))
        session.show(tab: b)
        XCTAssertEqual(a.seen, 0..<0)
        XCTAssertEqual(a.hits, [])
        let asked = rig.tool.asked.count
        session.show(tab: a)
        XCTAssertEqual(session.hits.count, 3)
        XCTAssertEqual(rig.tool.asked.count, asked + 1)
        guard case .values(let spots)? = rig.tool.asked.last else { return XCTFail("no values were asked for") }
        XCTAssertEqual(spots.count, 3)
        await rig.answer(.success(.values([8, 8, 8].map { Rig.bytes($0) })))
        XCTAssertEqual(session.hits.map(\.now), ["8", "8", "8"])

        // Covered, nothing is read for any tab.
        session.show(nil)
        session.show(tab: b)
        session.show(tab: a)
        XCTAssertEqual(rig.tool.asked.count, asked + 1)
        XCTAssertEqual(rig.ticks.count, 0)

        // The rows of a program that ended are still held.
        session.show(0..<3)
        session.show(tab: b)
        await rig.say(.over(MemoryOver(.ended, "It ended.")))
        session.show(tab: a)
        XCTAssertEqual(session.hits.count, 3)
        XCTAssertTrue(a.isOld && b.isOld)
    }

    func testWhatIsSaidAndChosenComesBackWithItsTab() async {
        let (rig, a, b) = await two(), session = rig.session, model = model(rig)
        (model.chosen, a.desk.note, model.libraryText) = ([1, 2], "Kept 2.", "libshop.dylib")
        session.show(tab: b)
        XCTAssertEqual(model.chosen, [])
        XCTAssertNil(model.note)
        XCTAssertEqual(model.libraryText, "")
        model.chosen = [0]
        session.close(tab: a)
        XCTAssertTrue(session.reopen())
        XCTAssertEqual(model.chosen, [1, 2])
        XCTAssertEqual(model.note, "Kept 2.")
        XCTAssertEqual(model.libraryText, "libshop.dylib")
        // Other hits, while it is not on screen: nothing of the old ones.
        await next(rig)
        session.show(tab: b)
        XCTAssertEqual(model.chosen, [0])
        await rig.say(.done(found: 2, set: 1))
        XCTAssertEqual(model.chosen, [0])
        session.show(tab: a)
        XCTAssertEqual(model.chosen, [])
        XCTAssertNil(model.note)
        await rig.open(Rig.program(8))
        XCTAssertEqual(session.tabs.map(\.desk.libraryText), ["", ""])
    }

    private func pane(_ model: ProcessLabModel) async -> (pane: ProcessLabHitsPane, window: NSWindow) {
        _ = ThemeStore.shared
        let pane = ProcessLabHitsPane(model), window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 200), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        pane.isSeen = { _ in true }
        window.contentView = pane
        pane.look(at: 0)
        pane.layoutSubtreeIfNeeded()
        await draw(pane, model)
        return (pane, window)
    }
    private func draw(_ pane: ProcessLabHitsPane, _ model: ProcessLabModel) async {
        pane.update()
        for _ in 0..<6 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
    }

    func testTheTableStandsAsItWasLeftInEachTab() async {
        let (rig, a, b) = await two(400, 400), session = rig.session, model = model(rig), (pane, window) = await pane(model)
        defer { window.close() }
        func first() -> Int { pane.table.rows(in: pane.table.visibleRect).location }
        func scroll(_ row: Int) {
            pane.scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(row) * pane.table.rowHeight - pane.scroll.contentView.contentInsets.top))
        }
        pane.table.selectRowIndexes([3, 120], byExtendingSelection: false)
        scroll(100)
        XCTAssertEqual(model.chosen, [3, 120])
        let place = first()
        XCTAssertGreaterThan(place, 90)
        session.show(tab: b)
        // Before it is drawn the rows of the other one still stand there.
        pane.table.selectRowIndexes([7], byExtendingSelection: false)
        XCTAssertEqual(b.desk.chosen, [])
        pane.table.selectRowIndexes([3, 120], byExtendingSelection: false)
        await draw(pane, model)
        XCTAssertEqual(pane.table.selectedRowIndexes, [])
        XCTAssertLessThan(first(), 2)
        pane.table.selectRowIndexes([9], byExtendingSelection: false)
        session.show(tab: a)
        await draw(pane, model)
        XCTAssertEqual(pane.table.selectedRowIndexes, [3, 120])
        XCTAssertEqual(model.chosen, [3, 120])
        XCTAssertEqual(first(), place)
        XCTAssertTrue(a.seen.contains(place + 1))
        session.show(tab: b)
        await draw(pane, model)
        XCTAssertEqual(pane.table.selectedRowIndexes, [9])
        session.show(tab: a)
        await draw(pane, model)
        session.close(tab: a)
        await draw(pane, model)
        XCTAssertTrue(session.reopen())
        await draw(pane, model)
        XCTAssertEqual(pane.table.selectedRowIndexes, [3, 120])
        XCTAssertEqual(first(), place)
    }

    func testTheResultsThatShowTheirValuesAreOpenAgain() async {
        let (rig, a, _) = await two(), session = rig.session
        session.addTab()
        session.send(.shape(.together))
        await rig.search(50, value: "4:7 4:8", set: 3)
        let many = session.shown, model = model(rig), (pane, window) = await pane(model)
        defer { window.close() }
        pane.open(5, true)
        XCTAssertEqual(pane.opened.hits, [5])
        XCTAssertEqual(pane.opened.each, 2)
        session.show(tab: a)
        await draw(pane, model)
        XCTAssertEqual(pane.opened.hits, [])
        XCTAssertEqual(pane.table.numberOfRows, 3)
        session.show(tab: many)
        await draw(pane, model)
        XCTAssertEqual(pane.opened.hits, [5])
        XCTAssertEqual(pane.table.numberOfRows, 52)
    }

    // MARK: L4

    func testAPressCountsForTheTabItWasMadeIn() async {
        let (rig, a, b) = await two(), session = rig.session, model = model(rig)
        await rig.say(.mayChange(.yes))
        func rows(_ count: Int) -> MemoryAsk { .rows(from: 0, count: count, set: 1) }

        let keeping = model.keep([0, 1])
        session.show(tab: b)
        await rig.settle()
        XCTAssertEqual(rig.tool.open.map(\.ask), [rows(2)])
        await rig.answer(Rig.rows(0..<2))
        await keeping?.value
        XCTAssertEqual(a.desk.note, "Kept 2.")
        XCTAssertNil(b.desk.note)
        XCTAssertEqual(model.kept.list.shown.map { model.kept.list[$0.id]?.data?.kind }, [.number(.int32), .number(.int32)], "the other one is of 8 bytes")

        session.show(tab: a)
        let changing = model.change([0], to: "x")
        session.show(tab: b)
        await rig.settle()
        XCTAssertEqual(rig.tool.open.map(\.ask), [rows(1)])
        a.desk.note = nil
        await rig.answer(Rig.rows(0..<1))
        await changing?.value
        await rig.settle()
        XCTAssertNotNil(a.desk.note, "x is no number")
        XCTAssertNil(b.desk.note)

        var structures: [UInt64] = []
        model.showStructures = { at, _ in structures = at }
        session.show(tab: a)
        let asking = model.structure([2], adds: false)
        session.close(tab: a)
        await rig.settle()
        XCTAssertEqual(rig.tool.open.map(\.ask), [.rows(from: 2, count: 1, set: 1)], "also of one that is closed by then")
        await rig.answer(Rig.rows(2..<3))
        await asking?.value
        XCTAssertEqual(structures, [0x1008])
        XCTAssertTrue(session.reopen())

        // Nothing comes back, so nothing is copied.
        let copying = model.copy([0])
        session.show(tab: b)
        await rig.settle()
        XCTAssertEqual(rig.tool.open.map(\.ask), [rows(1)])
        await rig.answer(.failure(.unreadable))
        await copying?.value
    }

    // MARK: L6

    func testOwnTypesReachEveryTab() async throws {
        let (rig, a, b) = await two(), session = rig.session, model = model(rig), c = session.newTab()
        session.show(tab: b)
        session.close(tab: b)
        session.show(tab: a)
        XCTAssertTrue(session.closed?.tab === b)
        let type = try OwnType(name: "Health", type: .int32, formula: "value * 2")
        model.setOwnTypes([type])
        XCTAssertEqual([a, b, c].map(\.panel.ownTypes), [[type], [type], [type]])
        XCTAssertEqual(session.newTab().panel.ownTypes, [type])
        await next(rig)
        session.show(tab: c)
        model.setOwnTypes([])
        XCTAssertEqual(session.tabs.map(\.panel.ownTypes), session.tabs.map { _ in [] }, "also one that searches")
    }

    // MARK: L7, L8

    func testANameSaysTheKindAndNeverWhatWasTyped() async throws {
        let rig = Rig(), session = rig.session, secret = "73819265"
        await rig.open()
        let tab = session.shown
        XCTAssertEqual(tab.name, "Search 1: 4 bytes")
        XCTAssertEqual(tab.hint, "Whole number, 4 bytes. Exactly. No results.")
        func check(_ what: String) {
            var dumped = ""
            dump(tab, to: &dumped)
            dumped += "\(session.look(of: tab)) \(tab) \(ProcessLabSession.isBusy(tab.name))"
            XCTAssertFalse(dumped.contains(secret.prefix(4)), what)
        }
        for shape in ValueShape.allCases {
            session.send(.shape(shape))
            session.send(.start(secret))
            session.send(.value(secret))
            XCTAssertTrue("\(tab.panel.fields.typed)".contains(secret), "control: \(shape)")
            XCTAssertTrue(tab.name.hasPrefix("Search 1: "))
            check("\(shape)")
        }
        session.send(.shape(.whole4))
        session.send(.rule(.formula))
        session.send(.value("value > \(secret)"))
        check("formula")
        session.send(.rule(.between))
        session.send(.value("1"))
        session.send(.secondValue(secret))
        check("two values")
        let type = try OwnType(name: "Health", type: .int32, formula: "value * 2")
        session.setOwnTypes([type])
        session.send(.ownType(type.id))
        XCTAssertEqual(tab.name, "Search 1: Health")
    }

    func testAGivenNameIsCleanedAndStaysInItsTab() async {
        let (rig, a, b) = await two(), session = rig.session
        session.rename(a, to: "  My\n\u{202E}gold\u{7}  ")
        XCTAssertEqual(a.name, "My gold")
        XCTAssertEqual("\(a)", "ProcessLabTab(number 1, name of 7 characters, 3 results)")
        session.rename(a, to: String(repeating: "x", count: 500))
        XCTAssertEqual(a.name.count, 40)
        session.rename(a, to: "Gold")
        await next(rig)
        XCTAssertEqual(b.panel.busy, "\u{201C}Gold\u{201D} is searching. Wait until it ends, or cancel it there.")
        session.rename(a, to: " \u{200E} ")
        XCTAssertEqual(a.name, "Search 1: 4 bytes", "empty: its own one again")
        XCTAssertEqual(b.panel.busy, ProcessLabSession.isBusy("Search 1: 4 bytes"))
        XCTAssertEqual(b.name, "Search 2: 8 bytes")
    }

    func testWhatATabSaysOfAHiddenSearch() async {
        let (rig, a, b) = await two(), session = rig.session
        XCTAssertEqual(session.looks.map(\.dot), [nil, nil])
        XCTAssertEqual(session.looks.map(\.isShown), [true, false])
        XCTAssertEqual(session.looks.map(\.canClose), [true, true])
        session.send(.repeats(true))
        await next(rig)
        session.show(tab: b)
        XCTAssertEqual(session.looks.map(\.dot), [.searching, nil])
        XCTAssertEqual(session.look(of: a).hint, "Whole number, 4 bytes. Exactly. Searching.")
        await rig.say(.repeated(found: 2, set: 1))
        XCTAssertEqual(session.look(of: a).dot, .searching, "a repeated one goes on")
        XCTAssertEqual(session.looks.map(\.canCancel), [true, false])
        session.cancelSearch(of: b)
        XCTAssertEqual(rig.tool.cancels, [])
        session.cancelSearch(of: a)
        XCTAssertEqual(rig.tool.cancels, [1])
        await rig.say(.stopped(.cancelled, set: 1))
        XCTAssertNil(session.look(of: a).dot, "the person ended it")

        session.show(tab: a)
        session.send(.repeats(false))
        await next(rig)
        session.show(tab: b)
        await rig.say(.done(found: 1_234, set: 1))
        XCTAssertEqual(session.look(of: a).dot, .done)
        XCTAssertEqual(session.look(of: a).state, "1,234 results")
        session.show(tab: a)
        XCTAssertNil(session.look(of: a).dot)
        session.show(tab: b)
        XCTAssertNil(session.look(of: a).dot, "it was seen")
    }

    func testTheDotOfResultsThatAreGoneIsGone() async {
        for isOld in [true, false] {
            let (rig, a, b) = await two(), session = rig.session
            await next(rig)
            session.show(tab: b)
            await rig.say(.done(found: 1, set: 1))
            if isOld { await rig.say(.over(MemoryOver(.ended, "It ended."))) } else { await rig.open(Rig.program(8)) }
            XCTAssertEqual(session.look(of: a).dot, isOld ? .done : nil)
            XCTAssertEqual(session.look(of: a).state, isOld ? "1 result, as last seen" : "no results")
        }
    }

    // MARK: L9

    func testAFullLimitSaysCloseATabOnlyWhenAnotherOneHoldsResults() async {
        for (why, alone) in [(ScanStop.disk(limit: 20_000_000_000), "Look in a smaller part of memory."), (.memory(limit: 512 << 20), "Look for something rarer.")] {
            let (rig, a, b) = await two(), session = rig.session
            await next(rig)
            await rig.say(.stopped(why, set: 1))
            XCTAssertTrue(session.status?.contains("Close a tab, or look") == true, session.status ?? "")
            XCTAssertEqual([a.count, b.count], [3, 3], "nothing of another one is dropped")
            session.close(tab: b)
            XCTAssertTrue(session.status?.contains(alone) == true, session.status ?? "")
            XCTAssertFalse(session.status?.contains("tab") == true)
            session.addTab()
            XCTAssertFalse(a.panel.othersHold, "an empty one makes no room")
        }
    }
}
