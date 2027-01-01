import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3196: the Process Inspector's tree while a column sorts it, and what a closed branch shows. Made-up programs only.
@MainActor
final class ProcessTreeSortTests: XCTestCase {
    /// 20 dch > 21 gamma, 22 alpha > (24 deep > 25 deeper), 23 beta; 30 dch > 31 zeta, 32 eta; 40 app. 22 and 23 have equal values.
    private let some = [
        fakeProcess(25, parent: 24, name: "deeper", cpu: 0.3), fakeProcess(40, name: "app", cpu: 1), fakeProcess(23, parent: 20, name: "beta", cpu: 0.5),
        fakeProcess(31, parent: 30, name: "zeta", cpu: 0.2), fakeProcess(22, parent: 20, name: "alpha", cpu: 0.5), fakeProcess(30, name: "dch", cpu: 3),
        fakeProcess(24, parent: 22, name: "deep", cpu: 2), fakeProcess(20, name: "dch", cpu: 0.1), fakeProcess(32, parent: 30, name: "eta", cpu: 0.4),
        fakeProcess(21, parent: 20, name: "gamma", cpu: 0.9),
    ]
    private func id(_ pid: Int32) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0) }
    private func pids(_ rows: [FlatRow]) -> [Int32] { rows.map(\.id.pid) }
    private func made(_ column: ProcessColumn?, up: Bool = false, child: Bool = false, root: Bool = false, closed: [Int32] = [22]) -> FlatTree {
        var tree = FlatTree()
        tree.sort = column.map { ProcessSort(column: $0, ascending: up) }
        (tree.sortsChildren, tree.sortsRoots) = (child, root)
        for pid in closed { tree.setOpen(id(pid), false) }
        return tree
    }

    // MARK: the five cases

    func testTheFiveCases() {
        let usual: [Int32] = [20, 21, 22, 23, 30, 31, 32, 40], flat: [Int32] = [30, 24, 40, 21, 22, 23, 32, 25, 31, 20]
        for (sort, child, root, wanted) in [
            (nil, false, false, usual), (nil, false, true, usual), (nil, true, false, usual), (nil, true, true, usual),
            (.cpu, false, false, flat), (.cpu, false, true, flat),
            (.cpu, true, false, [20, 22, 21, 23, 30, 32, 31, 40]),
            (.cpu, true, true, [30, 32, 31, 40, 20, 22, 21, 23]),
        ] as [(ProcessColumn?, Bool, Bool, [Int32])] {
            var tree = made(sort, child: child, root: root)
            let isTree = sort == nil || child, said = "\(sort?.rawValue ?? "none") \(child) \(root)"
            XCTAssertEqual(tree.isTree, isTree, said)
            let rows = tree.rows(of: some)
            XCTAssertEqual(pids(rows), wanted, said)
            XCTAssertEqual(rows.contains { $0.depth > 0 }, isTree, said)
            XCTAssertEqual(rows.contains(where: \.hasChildren), isTree, said)
            XCTAssertEqual(rows.first { $0.id.pid == 22 }?.below.count, isTree ? 2 : 0, said)
        }
    }

    func testNamesGoFromAToZOnEachLevelAndTheSameNameByPID() {
        var both = made(.name, up: true, child: true, root: true), back = made(.name, child: true, root: true)
        XCTAssertEqual(pids(both.rows(of: some)), [40, 20, 22, 23, 21, 30, 32, 31])
        XCTAssertEqual(pids(back.rows(of: some)), [20, 21, 23, 22, 30, 31, 32, 40])
    }

    func testWhatLooksTheSameStandsByPID() {
        let rows = [fakeProcess(1), fakeProcess(3, parent: 1, cpu: 0.503), fakeProcess(2, parent: 1, cpu: 0.5), fakeProcess(4, parent: 1, cpu: nil)]
        for up in [true, false] {
            var tree = made(.cpu, up: up, child: true, closed: [])
            XCTAssertEqual(pids(tree.rows(of: rows)), [1, 2, 3, 4], "50% twice, and no number goes last")
        }
    }

    func testASearchInTheSortedTreeKeepsTheParentsAndOpens() {
        var tree = made(.cpu, child: true, root: true)
        let hits: Set = [id(25), id(31)]
        let rows = tree.rows(of: some, fitting: hits)
        XCTAssertEqual(pids(rows), [30, 31, 20, 22, 24, 25])
        XCTAssertEqual(rows.map(\.fits), [false, true, false, false, false, true])
        tree.setOpen(id(22), false, inSearch: true)
        let shut = tree.rows(of: some, fitting: hits)
        XCTAssertEqual(pids(shut), [30, 31, 20, 22])
        XCTAssertEqual(shut.last?.text(.cpu), "280%", "what the search hides below it counts too")
        XCTAssertEqual(pids(tree.rows(of: some)), [30, 32, 31, 40, 20, 22, 21, 23], "without the search it is closed as before")
    }

    func testARuleKeepsTheParentsInTheSortedTreeToo() {
        var tree = made(.cpu, child: true, root: true, closed: [])
        let rows = tree.rows(of: some, hidden: [id(20), id(30), id(31), id(32)])
        XCTAssertEqual(pids(rows), [40, 20, 21, 22, 24, 25, 23])
        XCTAssertEqual(rows.filter(\.isRuled).map(\.id.pid), [20])
    }

    // MARK: sums

    func testAClosedBranchShowsTheSumOfAllLevels() {
        var tree = made(nil)
        func row(_ pid: Int32) -> FlatRow? { tree.rows(of: some).first { $0.id.pid == pid } }
        XCTAssertEqual(row(22)?.text(.cpu), "280%")
        XCTAssertEqual(row(22)?.note(.cpu), "Together with 2 hidden programs")
        XCTAssertEqual(row(22)?.text(.memory), StatsFormat.bytes(3 * 1_048_576))
        for column in [ProcessColumn.name, .pid, .user, .cpuTime, .peakMemory, .started] {
            XCTAssertEqual(row(22)?.text(column), column.spec.text(some[4]), "\(column): its own")
            XCTAssertTrue(row(22)?.note(column) == nil, "\(column)")
        }
        XCTAssertEqual(row(23)?.text(.cpu), "50%")
        XCTAssertEqual(row(20)?.text(.cpu), "10%", "open, with a closed branch in it: its own")
        if let item = row(22) {
            let cell = ProcessCellContent(item, .cpu)
            XCTAssertEqual(cell.text, "280%")
            XCTAssertEqual(cell.note, "Together with 2 hidden programs")
            XCTAssertEqual(ProcessCellContent.spoken(item), "alpha, PID 22, CPU \(ofMac(2.8)), with 2 hidden programs")
        } else { XCTFail("no row") }
        tree.setOpen(id(22), true)
        XCTAssertEqual(row(22)?.text(.cpu), "50%", "open: its own again")
        XCTAssertTrue(row(22)?.note(.cpu) == nil)
        tree.setOpen(id(22), false)
        tree.setOpen(id(20), false)
        XCTAssertEqual(row(20)?.text(.cpu), "430%", "a closed branch in a closed one counts once")
        XCTAssertEqual(row(20)?.withHidden, "with 5 hidden programs")
        tree.sumsClosed = false
        XCTAssertEqual(row(20)?.text(.cpu), "10%")
        XCTAssertTrue(row(20)?.withHidden == nil)
    }

    func testAMissingReadingCountsAsNothing() {
        let mixed = [fakeProcess(1, cpu: nil), fakeProcess(2, parent: 1, cpu: 0.5), fakeProcess(3, parent: 1, cpu: nil), fakeProcess(4, parent: 1, cpu: .nan)]
        var tree = made(nil, closed: [1])
        let row = tree.rows(of: mixed).first
        XCTAssertEqual(row?.text(.cpu), "50%", "also when the program's own is missing")
        XCTAssertEqual(row?.note(.cpu), "Together with 3 hidden programs. 3 of these 4 give no number")
        XCTAssertEqual(tree.rows(of: Array(mixed.prefix(2))).first?.note(.cpu), "Together with 1 hidden program. 1 of these 2 gives no number")
        let none = tree.rows(of: [mixed[0], mixed[2]]).first
        XCTAssertTrue(none?.text(.cpu) == nil)
        XCTAssertTrue(none.map { ProcessCellContent($0, .cpu).hint != nil } ?? false, "and says why")
    }

    func testAnEndedRowIsInNoSum() {
        var tree = made(nil)
        let row = tree.rows(of: some, ended: [id(24)]).first { $0.id.pid == 22 }
        XCTAssertEqual(row?.text(.cpu), "80%")
        XCTAssertEqual(row?.withHidden, "with 1 hidden program")
    }

    func testTheOrderFollowsTheNumberThatIsShown() {
        var tree = made(.cpu, child: true)
        XCTAssertEqual(pids(tree.rows(of: some)).prefix(4), [20, 22, 21, 23])
        tree.sumsClosed = false
        XCTAssertEqual(pids(tree.rows(of: some)).prefix(4), [20, 21, 22, 23])
        tree.sumsClosed = true
        tree.setOpen(id(22), true)
        XCTAssertEqual(pids(tree.rows(of: some)).prefix(6), [20, 21, 22, 24, 25, 23])
    }

    func testWhichColumnsAddUp() {
        XCTAssertEqual(ProcessColumn.allCases.filter(\.addsUp), [
            .cpuOfMac, .cpu, .cpuSystem, .cpuProgram, .gpu, .memory, .memoryChange, .residentMemory, .virtualSize, .disk, .diskRead, .diskWrite,
            .diskReadTotal, .diskWrittenTotal, .diskTotal, .networkReceive, .networkSend, .network, .networkReceived, .networkSent, .networkTotal, .threads, .switches, .faults, .wakeups, .openFiles, .ports, .power, .energy, .cycles])
        for column in ProcessColumn.allCases where column.addsUp {
            XCTAssertTrue(column.spec.number != nil && !column.spec.isText, "\(column)")
        }
    }

    // MARK: the window

    /// The window with its table, never ordered in.
    @MainActor
    private final class Stage {
        let feed: ProcessFeed, w = ProcessInspectorWindow(), mac = FakeTotals(), model: ProcessInspectorModel, window: NSWindow

        init(_ rows: [ProcessRow], columns: [ProcessColumn], _ setting: @escaping (inout ProcessFrame.Settings) -> Void) async throws {
            let feed = ProcessFeed(rows), mac = self.mac
            self.feed = feed
            w.present = { _ in }
            w.rememberFrame = { $0.setContentSize(NSSize(width: 980, height: 420)) }
            w.isCovered = { _ in false }
            w.makeModel = {
                var signals = ProcessSignals()
                signals.refusal = { _ in nil }
                signals.kill = { _, _, _ in XCTFail("a signal"); return "a test" }
                signals.start = { _ in 10_000_000 }
                signals.suspendRefusal = { _ in nil }
                signals.setSuspended = { _, _, _ in XCTFail("a signal"); return "a test" }
                signals.isSuspended = { _ in nil }
                signals.list = { nil }
                let model = feed.model(signals: signals, columns: columns, totals: mac.book())
                model.frame.change(setting)
                return model
            }
            w.extLive = true
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
            await eventually("first") { feed.waits.count == 1 }
            await settle()
        }
        func settle() async {
            for _ in 0..<5 {
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        var table: ProcessNSTableView? { views(ProcessNSTableView.self).first }
        var pids: [Int32] { model.rows.map(\.id.pid) }
        var chosen: [Int32] { model.actions.selected.map(\.pid).sorted() }
        var totals: [String] { table?.tableColumns.compactMap { $0.headerCell.representedObject as? String } ?? [] }
        func select(_ pid: Int32) {
            table?.selectRowIndexes(IndexSet(model.rows.indices.filter { model.rows[$0].id.pid == pid }), byExtendingSelection: false)
        }
        func press(_ key: NSEvent.SpecialKey) {
            let text = String(Character(key.unicodeScalar))
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                                               windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                                               isARepeat: false, keyCode: key == .rightArrow ? 124 : 123) else { return XCTFail("no event") }
            table?.keyDown(with: event)
        }
        func isInView(_ pid: Int32) -> Bool {
            guard let table, let place = model.rows.firstIndex(where: { $0.id.pid == pid }) else { return false }
            return table.visibleRect.contains(table.rect(ofRow: place))
        }
    }
    private func stage(_ rows: [ProcessRow]? = nil, columns: [ProcessColumn] = ProcessColumn.texts,
                       _ setting: @escaping (inout ProcessFrame.Settings) -> Void = { _ in }) async throws -> Stage {
        let s = try await Stage(rows ?? some, columns: columns, setting)
        addTeardownBlock { @MainActor in s.w.window?.close() }
        return s
    }
    private let child = ProcessCommand.tree(.children), root = ProcessCommand.tree(.roots), atStart = ProcessCommand.tree(.atStart), sums = ProcessCommand.tree(.sums)

    func testAnOptionActsAtOnceAlsoPausedAndTheChoiceStays() async throws {
        let s = try await stage()
        s.model.togglePause()
        s.model.click(.cpu)
        let reads = s.feed.reads
        s.select(23)
        XCTAssertEqual(s.pids.count, 10, "flat")
        for command in [ProcessCommand.collapse, .expand] {
            XCTAssertFalse(command.look(in: s.model).isEnabled)
            XCTAssertTrue(command.look(in: s.model).tip.contains("Sort Child Processes"))
        }
        child.run(in: s.model)
        XCTAssertEqual(s.pids, [20, 21, 22, 24, 25, 23, 30, 32, 31, 40])
        XCTAssertEqual(child.look(in: s.model).isOn, true)
        for command in [ProcessCommand.collapse, .expand] { XCTAssertTrue(command.look(in: s.model).isEnabled) }
        root.run(in: s.model)
        XCTAssertEqual(s.pids, [30, 32, 31, 40, 20, 21, 22, 24, 25, 23])
        XCTAssertEqual(s.chosen, [23])
        XCTAssertTrue(s.isInView(23))
        ProcessCommand.collapse.run(in: s.model)
        XCTAssertEqual(s.pids, [20, 30, 40], "by the sums: 430%, 360%, 100%")
        ProcessCommand.expand.run(in: s.model)
        XCTAssertEqual(s.pids.count, 10)
        child.run(in: s.model)
        XCTAssertEqual(s.pids, [30, 24, 40, 21, 22, 23, 32, 25, 31, 20], "flat again, though the roots are on")
        XCTAssertEqual(s.feed.reads, reads, "nothing was read for it")
        s.w.window?.close()
        child.run(in: s.model)
        XCTAssertEqual(s.pids, [], "closed: nothing comes back")
    }

    func testAnOptionDuringAReadingCounts() async throws {
        let s = try await stage()
        s.model.click(.cpu)
        s.feed.held = true
        s.feed.go()
        await eventually("reading") { s.feed.running == 1 }
        child.run(in: s.model)
        s.feed.held = false
        await eventually("read") { s.feed.waits.count == 2 }
        XCTAssertEqual(s.pids, [20, 21, 22, 24, 25, 23, 30, 32, 31, 40])
    }

    func testAJumpOpensTheBranchesOfTheSortedTree() async throws {
        let s = try await stage { $0.sortsChildren = true }
        s.model.click(.cpu)
        ProcessCommand.collapse.run(in: s.model)
        XCTAssertEqual(s.pids, [20, 30, 40])
        XCTAssertTrue(s.model.goToProgram(25) == nil)
        XCTAssertEqual(s.pids, [20, 21, 22, 24, 25, 23, 30, 40])
        XCTAssertEqual(s.chosen, [25])
    }

    func testAllIsClosedWhenTheWindowOpensAndNotLater() async throws {
        let s = try await stage { $0.foldsAtStart = true }
        XCTAssertEqual(s.pids, [20, 30, 40])
        XCTAssertTrue(s.model.goToProgram(24) == nil)
        XCTAssertEqual(s.pids, [20, 21, 22, 24, 23, 30, 40], "a jump opens as always")
        s.feed.go()
        await eventually("read") { s.feed.waits.count == 2 }
        XCTAssertEqual(s.pids, [20, 21, 22, 24, 23, 30, 40], "the next reading closes nothing")
        let open = try await stage()
        atStart.run(in: open.model)
        XCTAssertEqual(open.pids.count, 10, "a window that is open stays as it is")
        open.feed.go()
        await eventually("read") { open.feed.waits.count == 2 }
        XCTAssertEqual(open.pids.count, 10)
    }

    func testAFailedFirstReadingDoesNotUseUpTheStart() async throws {
        let feed = ProcessFeed(nil), model = feed.model()
        defer { model.stop() }
        model.frame.change { $0.foldsAtStart = true }
        model.start()
        await eventually("failed") { feed.waits.count == 1 }
        feed.rows = some
        feed.go()
        await eventually("read") { feed.waits.count == 2 }
        XCTAssertEqual(pids(model.rows), [20, 30, 40])
    }

    func testRightGoesToTheFirstChildOfAnOpenBranch() async throws {
        let s = try await stage()
        s.model.setOpen(id(22), false)
        s.select(20)
        s.press(.rightArrow)
        XCTAssertEqual(s.chosen, [21])
        s.press(.rightArrow)
        XCTAssertEqual(s.chosen, [21], "it has none")
        s.select(22)
        s.press(.rightArrow)
        XCTAssertEqual(s.chosen, [22], "it opens first")
        XCTAssertTrue(s.pids.contains(24))
        s.press(.rightArrow)
        XCTAssertEqual(s.chosen, [24])
        s.press(.leftArrow)
        XCTAssertEqual(s.chosen, [24], "its own branch closes")
        s.press(.leftArrow)
        XCTAssertEqual(s.chosen, [22])
    }

    func testTheHeaderDoesNotCountASum() async throws {
        let s = try await stage()
        let before = s.totals
        XCTAssertFalse(before.isEmpty)
        ProcessCommand.collapse.run(in: s.model)
        XCTAssertEqual(s.model.rows.first?.text(.cpu), "430%")
        XCTAssertEqual(s.totals, before)
        XCTAssertEqual(s.model.shot().table(false).rows.first?.cells.dropFirst(2).first, "430%", "a saved list says what is shown")
        sums.run(in: s.model)
        XCTAssertEqual(s.model.rows.first?.text(.cpu), "10%")
        XCTAssertEqual(s.totals, before)
    }

    func testEndSaysHowManyAClosedBranchHides() async throws {
        let s = try await stage()
        ProcessCommand.collapse.run(in: s.model)
        s.select(20)
        s.model.actions.ask(force: false, s.model.actions.selected)
        XCTAssertEqual(s.model.actions.question?.hidden, "5 programs below it are not ended.")
        s.model.actions.answer(false)
    }

    // MARK: kept

    func testTheOptionsAreInTheMenuOnceAndAreKept() {
        let keys = ["SortsChildren", "SortsRoots", "FoldsAtStart", "SumsClosed"].map { "processInspector" + $0 }
        let before = keys.map { Preferences.defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, before) { Preferences.defaults.set(value, forKey: key) } }
        for key in keys { Preferences.defaults.removeObject(forKey: key) }
        let model = ProcessInspectorWindow().makeModel()            // the app's own; never started
        defer { model.stop() }
        model.announce = { _ in }
        XCTAssertEqual(ProcessTreeOption.allCases.map { ProcessCommand.tree($0).look(in: model).isOn }, [false, false, false, true], "as an older version left it")
        for option in ProcessTreeOption.allCases {
            let command = ProcessCommand.tree(option)
            XCTAssertEqual(ProcessMenu.list.filter { if case .command(command) = $0 { true } else { false } }.count, 1)
            XCTAssertFalse(command.look(in: model).tip.isEmpty)
            command.run(in: model)
        }
        XCTAssertEqual([model.tree.sortsChildren, model.tree.sortsRoots, model.tree.sumsClosed], [true, true, false])
        let next = ProcessInspectorWindow().makeModel()
        defer { next.stop() }
        XCTAssertEqual(ProcessTreeOption.allCases.map { ProcessCommand.tree($0).look(in: next).isOn }, [true, true, true, false])
        for key in keys { Preferences.defaults.set("x", forKey: key) }
        XCTAssertEqual(Preferences.processInspectorFrame, .init(), "rubbish is the usual")
    }

    // MARK: cost

    func testSevenHundredRowsPrintTheirTime() {
        let rows = (1...700).map { fakeProcess(Int32($0), parent: Int32($0 / 8), name: "process \($0 % 97)", cpu: Double($0 % 50) / 10) }
        for column in [ProcessColumn.name, .cpu] {
            for (said, child, shut) in [("flat", false, false), ("tree", true, false), ("tree, all closed", true, true)] {
                var tree = made(column, up: column == .name, child: child, root: true, closed: [])
                if shut { tree.setAllOpen(false, in: rows) }
                var times: [Double] = []
                for _ in 0..<21 {
                    let start = DispatchTime.now().uptimeNanoseconds
                    XCTAssertFalse(tree.rows(of: rows).isEmpty)
                    times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                }
                times.sort()
                print("TREESORT 700 rows by \(column.rawValue), \(said): median \(times[times.count / 2]) ms")
            }
        }
    }
}
