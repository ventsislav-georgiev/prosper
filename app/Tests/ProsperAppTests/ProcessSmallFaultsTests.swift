import AppKit
import OSLog
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3151: small faults a person sees in the Process Inspector. No window is shown, in front or key.
@MainActor
final class ProcessSmallFaultsTests: XCTestCase {
    private typealias Stage = ProcessServicesTabTests.Stage

    private func many(_ count: Int32 = 60) -> [ProcessRow] { (1...count).map { fakeProcess($0, name: "program \($0)") } }

    private func stage(_ rows: [ProcessRow], width: CGFloat = 980, tab: ProcessTab = .processes, fill: (ServiceFeed) throws -> Void) async throws -> Stage {
        let feed = ServiceFeed(tempDir("3151"))
        try fill(feed)
        let starts = Dictionary(uniqueKeysWithValues: rows.map { ($0.id.pid, $0.id.startedMicroseconds) })
        let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { starts[$0] ?? nil }, suspendRefusal: { _ in nil },
                                     setSuspended: { _, _, _ in XCTFail("a signal"); return "a test" }, isSuspended: { _ in nil }, list: { nil })
        let s = try Stage(feed, rows, size: NSSize(width: width, height: 420), tab: tab.name, paused: false, signals: signals)
        addTeardownBlock { @MainActor in feed.held = false; s.w.window?.close() }
        await eventually("processes") { s.processes.reads == 1 }
        if tab.name == ProcessTab.services.name { await eventually("services") { s.feed.waits.count == 1 } }
        await s.settle()
        return s
    }
    private func services(_ count: Int) -> (ServiceFeed) throws -> Void {
        { feed in for n in 0..<count { try feed.put(String(format: "com.example.job%02d", n), .own) } }
    }
    /// The first row under the header and its distance from the upper edge.
    private func top(_ table: NSTableView) throws -> (row: Int, offset: CGFloat) {
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
        let row = table.row(at: NSPoint(x: 1, y: clip.bounds.minY + clip.contentInsets.top + 1))
        return (row, table.rect(ofRow: row).minY - clip.bounds.minY)
    }
    private func scroll(_ table: NSTableView, down: CGFloat) throws {
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: down))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    /// What AppKit and SwiftUI complain of in this process.
    private func complaints(since start: Date) throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        return try store.getEntries(at: store.position(date: start)).compactMap { $0 as? OSLogEntryLog }.filter { $0.date >= start }.map(\.composedMessage)
            .filter { $0.contains("Publishing changes from within view updates") || $0.contains("is negative") }
    }

    // MARK: 1. the tabs

    func testTheListOfProcessesComesBackAsItWas() async throws {
        let s = try await stage(many(), fill: services(3))
        let table = try XCTUnwrap(s.views(ProcessNSTableView.self).first)
        try scroll(table, down: table.rect(ofRow: 24).minY + 7)
        let before = try top(table)
        guard s.model.rows.count == 60, before.row > 5, before.row < 40 else { return XCTFail("scrolled to \(before)") }
        let first = s.model.rows[before.row].id, second = s.model.rows[before.row + 1].id, chosen = [before.row + 2, before.row + 4].map { s.model.rows[$0].id }
        let distance = table.rect(ofRow: before.row + 1).minY - table.rect(ofRow: before.row).minY
        table.selectRowIndexes([before.row + 2, before.row + 4], byExtendingSelection: false)
        for (gone, there, offset, still) in [([], first, before.offset, chosen), ([first, chosen[1]], second, before.offset + distance, [chosen[0]])] as [([ProcessIdentity], ProcessIdentity, CGFloat, [ProcessIdentity])] {
            await s.open(.services)
            XCTAssertTrue(s.views(ProcessNSTableView.self).isEmpty)
            if !gone.isEmpty {
                let reads = s.processes.reads
                s.processes.rows = many().filter { !gone.contains($0.id) }
                s.model.refreshNow()
                await eventually("read") { s.processes.reads > reads && s.model.rows.count == 60 - gone.count }
            }
            await s.open(.processes)
            let back = try XCTUnwrap(s.views(ProcessNSTableView.self).first)
            XCTAssertEqual(back.selectedRowIndexes.compactMap { s.model.rows.indices.contains($0) ? s.model.rows[$0].id : nil }, still)
            XCTAssertEqual(s.model.actions.selected, still)
            let place = try XCTUnwrap(s.model.rows.firstIndex { $0.id == there }), clip = try XCTUnwrap(back.enclosingScrollView?.contentView)
            XCTAssertEqual(back.rect(ofRow: place).minY - clip.bounds.minY, offset, accuracy: 1)
            XCTAssertTrue(s.window.firstResponder === back, "and it has the keys")
        }
    }

    func testTheProgramOfAServiceWinsOverTheOldPlace() async throws {
        let s = try await stage(many(), fill: services(3))
        let table = try XCTUnwrap(s.views(ProcessNSTableView.self).first)
        try scroll(table, down: table.rect(ofRow: 30).minY)
        table.selectRowIndexes([32], byExtendingSelection: false)
        await s.open(.services)
        guard let wanted = s.model.rows.first?.id else { return XCTFail("no rows") }
        XCTAssertTrue(s.model.goToProgram(wanted.pid) == nil)
        await s.settle()
        let back = try XCTUnwrap(s.views(ProcessNSTableView.self).first)
        XCTAssertEqual(back.selectedRowIndexes, [0])
        XCTAssertEqual(s.model.actions.selected, [wanted])
        XCTAssertEqual(try top(back).row, 0, "it is on screen")
    }

    func testTheListOfServicesComesBackAsItWas() async throws {
        let s = try await stage(many(3), tab: .services, fill: services(50))
        let table = try XCTUnwrap(s.table)
        XCTAssertEqual(table.numberOfRows, 50)
        try scroll(table, down: table.rect(ofRow: 20).minY + 5)
        let before = try top(table)
        XCTAssertGreaterThan(before.row, 5)
        table.selectRowIndexes([before.row + 1, before.row + 3], byExtendingSelection: false)
        await s.open(.processes)
        XCTAssertTrue(s.table == nil)
        await s.open(.services)
        let back = try XCTUnwrap(s.table), now = try top(back)
        XCTAssertEqual(back.selectedRowIndexes, [before.row + 1, before.row + 3])
        XCTAssertEqual(now.row, before.row)
        XCTAssertEqual(now.offset, before.offset, accuracy: 1)
        XCTAssertTrue(s.window.firstResponder === back)
    }

    // MARK: 2. nothing is told while views are made

    func testATableThatIsMadeAnewTellsNothingAtOnce() async throws {
        let model = ProcessFeed([fakeProcess(1), fakeProcess(2)]).model()
        defer { model.stop() }
        model.start()
        await eventually("read") { model.rows.count == 2 }
        let gone = fakeProcess(9).id, there = fakeProcess(1).id
        model.actions.select([gone, there])
        var told = 0
        let watch = model.actions.objectWillChange.sink { told += 1 }
        defer { watch.cancel() }
        let controller = ProcessTableController(model: model)
        XCTAssertEqual(told, 0, "SwiftUI makes the table in the middle of an update")
        await eventually("a moment later") { model.actions.selected == [there] }
        XCTAssertEqual(controller.numberOfRows(in: NSTableView()), 2)
    }

    func testNoComplaintsWhileTabsChangeAndGraphsGo() async throws {
        let start = Date()
        let s = try await stage(many(), fill: services(3))
        s.model.actions.select([fakeProcess(2).id, fakeProcess(99).id])
        await s.open(.services)
        s.processes.rows = many(20)
        s.model.refreshNow()
        await eventually("read") { s.model.rows.count == 20 }
        s.model.actions.select([fakeProcess(3).id, fakeProcess(40).id])
        await s.open(.processes)
        let graph = try XCTUnwrap(s.views(ProcessToolGraphView.self).first { !$0.isHidden && $0.item.title == "CPU" })
        graph.mouseEntered(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: graph.convert(NSPoint(x: 20, y: 5), to: nil), modifierFlags: [], timestamp: 0,
                                                                  windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        XCTAssertTrue(s.model.frame.hover.shown != nil)
        ProcessCommand.graph("CPU").run(in: s.model)
        await s.settle()
        XCTAssertTrue(s.model.frame.hover.shown == nil)
        XCTAssertEqual(try complaints(since: start), [])
    }

    func testAListWithoutASizeHasNoNegativeParts() {
        let scroll = ProcessScrollView(frame: .zero)
        scroll.scrollerStyle = .legacy
        scroll.hasVerticalScroller = true
        scroll.documentView = NSTableView()
        for size in [NSSize.zero, NSSize(width: 5, height: 300), NSSize(width: 300, height: 5), NSSize(width: 300, height: 200)] {
            scroll.setFrameSize(size)
            scroll.tile()
            XCTAssertTrue(scroll.subviews.allSatisfy { $0.frame.width >= 0 && $0.frame.height >= 0 }, "\(size)")
        }
        XCTAssertGreaterThan(scroll.contentView.frame.width, 250, "laid out once there is room")
    }

    // MARK: 3. the placeholder

    func testThePlaceholderCanBeReadInEveryTheme() throws {
        _ = ThemeStore.shared
        let palette = ThemeRuntime.palette
        defer { ThemeRuntime.palette = palette }
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let themes = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("theme-") }
        XCTAssertGreaterThanOrEqual(themes.count, 21)
        let store = ThemeStore(defaults: scratchDefaults("3151"), cacheDir: tempDir("3151-themes"))
        store.setAvailable(try themes.map {
            let json = $0.appendingPathComponent("theme.json")
            return ThemeDescriptor(id: $0.lastPathComponent, title: $0.lastPathComponent, appearance: try ThemeSpec.decode(Data(contentsOf: json)).appearance, extensionID: "test", jsonPath: json)
        })
        func ratio() throws -> CGFloat {
            let words = ScaledTextField.placeholder("Search", font: .systemFont(ofSize: 12), on: Neon.cardHi)
            return ThemeContrastTests.contrast(try XCTUnwrap(words.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor), on: NSColor(Neon.cardHi))
        }
        for theme in themes {
            store.select(id: theme.lastPathComponent)
            XCTAssertGreaterThanOrEqual(try ratio(), 4.5, theme.lastPathComponent)
        }
        ThemeRuntime.palette = .default
        ThemeRuntime.palette.textSecondary = ThemeRuntime.palette.cardHi
        XCTAssertGreaterThanOrEqual(try ratio(), 4.5, "a theme of the person with a quiet text that cannot be seen")
    }

    func testThePlaceholderOfBothTabsEndsWithAnEllipsis() async throws {
        let s = try await stage(many(3), width: 560, fill: services(3))
        for tab in ProcessTab.all {
            await s.open(tab)
            let whole = tab.name == ProcessTab.services.name ? ServiceSearchField.placeholder : tab.name == ProcessTab.network.name ? ServiceSearchField.Words.network.placeholder
                : tab.name == ProcessTab.disk.name ? ServiceSearchField.Words.disk.placeholder : ProcessSearchField.placeholder
            for (width, isWhole) in [(560, false), (1_300, true), (560, false)] as [(CGFloat, Bool)] {
                s.window.setContentSize(NSSize(width: width, height: 420))
                await s.settle()
                let field = try XCTUnwrap(s.field as? ScaledHintField, tab.name), words = try XCTUnwrap(field.placeholderAttributedString)
                XCTAssertEqual(words.string == whole, isWhole, "\(width): \(words.string)")
                XCTAssertTrue(words.string.hasPrefix("Search name") && words.string.hasSuffix("\u{2026}") == !isWhole, words.string)
                XCTAssertLessThanOrEqual(words.size().width, field.room)
                XCTAssertEqual(field.accessibilityPlaceholderValue(), whole)
            }
        }
    }

    // MARK: 4. an empty list

    func testNoColumnLinesInAnEmptyList() async throws {
        let s = try await stage(many(), fill: services(3))
        let table = try XCTUnwrap(s.views(ProcessNSTableView.self).first)
        for (text, count) in [("nothing has this", 0), ("", 60), ("program 7", 1), ("nothing has this", 0)] {
            s.model.type(text)
            await eventually(text) { table.numberOfRows == count }
            XCTAssertEqual(table.gridStyleMask, count == 0 ? [] : .solidVerticalGridLineMask, text)
        }
        await s.open(.services)
        let list = try XCTUnwrap(s.table)
        for (text, count) in [("nothing has this", 0), ("", 3)] {
            s.list.filter = text
            await eventually(text) { list.numberOfRows == count }
            XCTAssertEqual(list.gridStyleMask, count == 0 ? [] : .solidVerticalGridLineMask, text)
        }
    }

    // MARK: 5. the wide columns

    func testTheWideColumnsTakeTheRestAtOnce() async throws {
        let s = try await stage(many(3), width: 1_300, tab: .services, fill: services(3))
        let table = try XCTUnwrap(s.table), controller = try XCTUnwrap(table.delegate as? PlainListController)
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView), pid = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "pid" })
        func sum() -> CGFloat { table.tableColumns.map(\.width).reduce(0, +) }
        XCTAssertEqual(sum(), clip.bounds.width, accuracy: 1)
        for width in [pid.width + 60, pid.width] {
            pid.width = width
            XCTAssertEqual(pid.width, width)
            XCTAssertEqual(sum(), clip.bounds.width, accuracy: 1, "no gap and nothing out of sight")
        }
        pid.width = 900
        let least = Dictionary(uniqueKeysWithValues: s.list.columns.map { ($0.id, sz(CGFloat($0.width)).rounded()) })
        for column in table.tableColumns where column !== pid { XCTAssertGreaterThanOrEqual(column.width, least[column.identifier.rawValue] ?? .infinity) }
        controller.isDragged = { true }
        pid.width = 80
        XCTAssertGreaterThan(clip.bounds.width - sum(), 100, "not while the mouse holds the edge")
        await eventually("let go") { abs(sum() - clip.bounds.width) <= 1 }
    }

    // MARK: 6. keys

    func testThePanelsWorkByKeysAlone() async throws {
        let s = try await stage(many(3), fill: services(3)), choice = s.model.choice
        func who() -> String {
            ((s.window.firstResponder as? NSTextView)?.delegate as? NSView ?? s.window.firstResponder as? NSView)?.accessibilityLabel() ?? "nobody"
        }
        func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) async throws {
            try s.press(code, text, flags)
            await s.settle()
        }
        func walk(_ stops: [String]) async throws {
            await eventually(stops[0]) { s.window.contentView?.layoutSubtreeIfNeeded(); return who() == stops[0] }
            for next in stops.dropFirst() + stops.prefix(1) { try await press(48, "\t"); XCTAssertEqual(who(), next) }
            for next in stops.reversed() { try await press(48, "\u{19}", .shift); XCTAssertEqual(who(), next) }
        }
        choice.openColours()
        await s.settle()
        try await walk(["Row colours", "Reset", "Done"])
        try await press(48, "\t")
        XCTAssertEqual(who(), "Reset")
        try await press(49, " ")
        XCTAssertEqual(s.model.coloursOff, [])
        XCTAssertEqual(who(), "Reset", "off now, and Tab goes on from it")
        try await press(48, "\t")
        XCTAssertEqual(who(), "Done")
        try await press(36, "\r")
        XCTAssertTrue(choice.panel == nil)
        choice.openChooser()
        await s.settle()
        try await walk(["Find a column", "All columns", "Shown columns in their order", "Done"])
        choice.pick(.pid)
        choice.move(by: 1)
        await s.settle()
        try await walk(["Find a column", "All columns", "Shown columns in their order", "Up", "Down", "Undo", "Usual Columns", "Done"])
        try await press(48, "\u{19}", .shift)
        XCTAssertEqual(who(), "Done")
        try await press(53, "\u{1B}")
        XCTAssertTrue(choice.panel == nil, "Escape on a button")
        choice.askName()
        await s.settle()
        try await walk(["Name of the set", "Cancel", "Save"])
        choice.close()
    }

    func testCommandWGoesByTheLetter() throws {
        final class Closing: NSObject, NSWindowDelegate {
            var asked = 0
            func windowShouldClose(_ sender: NSWindow) -> Bool { asked += 1; return false }
        }
        let window = ProcessDetailNSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let closing = Closing()
        window.delegate = closing
        // The place of W on Dvorak is a comma, and its W is the comma key of the US keyboard; on a Russian one Command gives the Latin letter.
        for (code, text, bare, closes) in [(13, "w", "w", true), (13, ",", ",", false), (43, "w", "w", true), (13, "w", "\u{0446}", true)] as [(UInt16, String, String, Bool)] {
            let before = closing.asked
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                                       characters: text, charactersIgnoringModifiers: bare, isARepeat: false, keyCode: code))
            _ = window.performKeyEquivalent(with: event)
            XCTAssertEqual(closing.asked - before, closes ? 1 : 0, "\(code) \(text)")
        }
    }

    // MARK: 7. a pid given again

    func testAChildStandsUnderTheNewProgramOfItsPid() {
        let old = fakeProcess(7, start: 10), new = fakeProcess(7, start: 20)
        let itsOwn = fakeProcess(8, parent: 7, start: 11), child = fakeProcess(9, parent: 7, start: 21), below = fakeProcess(10, parent: 9, start: 22)
        for rows in [[old, new, itsOwn, child, below], [new, old, below, child, itsOwn]] {
            let tree = ProcessTable.treeOrder(rows)
            XCTAssertEqual(tree.count, 5)
            func parent(_ id: ProcessIdentity) -> ProcessIdentity? {
                guard let place = tree.firstIndex(where: { $0.row.id == id }) else { return nil }
                return tree[..<place].last { $0.depth == tree[place].depth - 1 }?.row.id
            }
            XCTAssertEqual([child, below, itsOwn].map { parent($0.id) }, [new.id, child.id, old.id])
            XCTAssertEqual([child, below, itsOwn].map { ProcessDetailSource.parent(of: $0, in: rows)?.id }, [new.id, child.id, old.id], "the card and the window of one program name the same")
        }
    }

    // MARK: 8. who leads in a group

    func testTheFirstOfAGroupStandsForAllOfIt() {
        func group(_ members: Int, cpu: Double?, isComplete: Bool = true) -> ProcessGroup {
            ProcessGroup(members: members, isComplete: isComplete, usage: .given(CoalitionUsage()), rates: .init(cpu: cpu, diskRead: 40, diskWritten: 60))
        }
        func refused(_ pid: Int32, _ group: ProcessGroup) -> ProcessRow {
            var row = ProcessRow(id: fakeProcess(pid).id, parentPID: 1, userID: 0, user: "root", state: .running, nice: 0, name: "p\(pid)", path: nil, numbers: nil, rates: nil)
            row.group = group
            return row
        }
        func leaders(_ rows: [ProcessRow]) -> ProcessLeaders { ProcessLeaders.of(rows, time: .distantPast, steady: 0, cores: 4) }
        var mine = fakeProcess(4, name: "mine", cpu: 1, disk: 30)
        let all = group(4, cpu: 4)
        mine.group = all
        let found = leaders([refused(9, all), mine, refused(5, all), refused(7, all)])
        XCTAssertEqual(found.cpu, ProcessLeader(id: fakeProcess(5).id, name: "p5", value: 0.75, others: 2), "3 of 4 cores, without what is known to be of mine")
        XCTAssertEqual(found.disk, ProcessLeader(id: fakeProcess(5).id, name: "p5", value: 70, others: 2))
        XCTAssertEqual(leaders([mine, refused(5, all), refused(7, all)]).cpu?.name, "mine", "one of the group is not in the reading")
        let unsure = group(2, cpu: 4, isComplete: false)
        XCTAssertTrue(leaders([refused(5, unsure), refused(7, unsure)]).cpu == nil)
        XCTAssertEqual([0, 1, 3].map { ProcessLeader(id: mine.id, name: "a", value: 1, others: $0).more }, ["", " and 1 more", " and 3 more"])
        var data = ProcessGraphData(title: "CPU", first: .init(name: "CPU", color: .memory))
        data.samples = [ProcessGraphSample(time: .distantPast, first: 0.5, leader: found.cpu)]
        XCTAssertTrue(data.lines(0).map(\.text).contains("p5 (5) and 2 more: 75.0%"), "\(data.lines(0))")
    }

    // MARK: 9. the list is paused

    func testThePausedGraphStaysWhileOneWindowReadsOn() {
        let history = ProcessHistory(start: .distantPast), day = Date(timeIntervalSince1970: 1_000)
        func row(_ cpu: Double) -> ProcessRow { fakeProcess(7, cpu: cpu) }
        for n in 0..<60 { history.take([row(Double(n))], at: day + Double(n)) }
        let id = row(0).id, points = history.points(id, 50, .cpu), samples = history.newestListed(id, 50)
        XCTAssertEqual(points.map(\.all), (10..<60).map(Double.init))
        for n in 60..<800 {
            history.add(row(Double(n)), at: day + Double(n))
            if [60, 511, 520, 570, 799].contains(n) {
                XCTAssertEqual(history.points(id, 50, .cpu), points, "\(n)")
                XCTAssertEqual(history.newestListed(id, 50), samples)
            }
        }
        XCTAssertEqual(history.newest(id, 1).first?.cpu, 799, "its own window has them all")
        history.take([row(800)], at: day + 800)
        XCTAssertEqual(history.points(id, 3, .cpu).map(\.all), [798, 799, 800], "read again")
        history.hold(id)
        history.freeAllNotHeld()
        let bytes = history.bytes
        for n in 801..<805 { history.add(row(Double(n)), at: day + Double(n)) }
        XCTAssertEqual(history.bytes, bytes, "the main window closed: no copy for a list that is not there")
    }

    // MARK: 10. numbers

    func testBytesAndTemperatures() {
        let gb = 1_073_741_824.0
        XCTAssertEqual([1_023.9 * gb, 1_024 * gb, 57_220.5 * gb, gb, 512 * 1_024, -1].map(StatsFormat.bytes), ["1023.9 GB", "1.0 TB", "55.9 TB", "1.0 GB", "512 KB", "0 KB"])
        XCTAssertEqual([36, 36.4, 104.6].map(StatsFormat.tempWhole), ["36 °C", "36 °C", "105 °C"])
        XCTAssertEqual(StatsFormat.temp(36.4), "36°", "the menu bar stays")
    }

    func testAChangeOfTheMemoryHasNoMark() {
        XCTAssertTrue(ProcessStatisticLine(id: .memoryChange, value: 900, average: 1).side == nil)
        XCTAssertTrue(ProcessStatisticLine(id: .memory, value: 900, average: 1).side == .above)
    }

    // MARK: 11. the GPU of one program

    func testThePageWithTheGPUIsReadAtOnce() async throws {
        let row = fakeProcess(7, name: "tool"), fake = DetailFake()
        fake.look = .there(row, parent: nil)
        for isFed in [false, true] {
            var main = 0
            func make(_ page: ProcessPage) -> ProcessDetailModel {
                let model = ProcessDetailModel(row: row, source: fake.source, icon: { _, _ in nil },
                                               signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { _ in nil }),
                                               isFed: { isFed }, page: page, pause: { _ in try await Task.sleep(for: .seconds(3_600)) }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
                model.startMainGPU = { main += 1 }
                return model
            }
            let model = make(.general), first = fake.count("look")
            defer { model.stop() }
            model.start()
            if !isFed { await eventually("its first reading") { fake.count("look") == first + 1 } }
            XCTAssertEqual(main, 0)
            model.turn(to: .statistics)
            if isFed { XCTAssertEqual(main, 1) } else { await eventually("at once") { fake.count("look") == first + 2 } }
            model.turn(to: .performance)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual([main, fake.count("look") - first], isFed ? [1, 0] : [0, 2], "it goes on: not once more")
            let other = make(.statistics)
            defer { other.stop() }
            other.start()
            XCTAssertEqual(main, isFed ? 2 : 0, "opened on that page")
        }
    }

    func testTheMainWindowReadsForThatPage() async throws {
        final class Reads: @unchecked Sendable {
            private let lock = NSLock()
            private var all = 0
            var count: Int { lock.withLock { all } }
            func one() { lock.withLock { all += 1 } }
        }
        let feed = ProcessFeed(many(3)), gpu = Reads(), fake = DetailFake(), w = ProcessInspectorWindow()
        w.present = { _ in }
        w.rememberFrame = { _ in }
        w.isCovered = { _ in false }
        w.makeModel = { feed.model(columns: ProcessColumn.texts, gpu: ProcessGPUBook(read: { gpu.one(); return nil }, now: { 1 })) }
        w.extLive = true
        w.show()
        defer { w.extLive = false }
        await eventually("first") { feed.waits.count == 1 }
        w.details.present = { _ in }
        w.details.rememberFrame = { _, _ in }
        w.details.keepFrame = { _ in }
        w.details.isCovered = { _ in false }
        w.details.makeModel = { [weak details = w.details] row, reading in
            ProcessDetailModel(row: row, reading: reading, source: fake.source, icon: { _, _ in nil },
                               signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { _ in nil }),
                               isFed: { details?.isFed() ?? false }, pause: { _ in try await Task.sleep(for: .seconds(3_600)) }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
        }
        guard let row = many(3).first else { return }
        XCTAssertTrue(w.details.open(row, many(3)) == nil)
        XCTAssertEqual(gpu.count, 0)
        w.details.model(row.id)?.turn(to: .statistics)
        await eventually("the GPU, at once") { gpu.count == 1 }
        XCTAssertEqual(feed.reads, 1, "no reading of all programs before its time")
        w.details.window(row.id)?.close()
    }

    // MARK: pictures

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3151"), cacheDir: tempDir("3151-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            for width in [980, 560] as [CGFloat] {
                // Only services of Apple's, which are hidden: the list is empty and nothing is typed.
                let s = try await stage(many(3), width: width, tab: .services) { try $0.put("com.apple.made-up", .appleAgents) }
                let page = try XCTUnwrap(s.window.contentView)
                page.appearance = NSApp?.appearance
                await s.settle()
                try save(page, dir.appendingPathComponent("look-\(theme)-search-empty\(width == 980 ? "" : "-560").png"))
                await s.open(.processes)
                try save(page, dir.appendingPathComponent("look-\(theme)-search-processes\(width == 980 ? "" : "-560").png"))
                s.model.type("nothing has this")
                await eventually("empty") { s.views(ProcessNSTableView.self).first?.numberOfRows == 0 }
                await s.settle()
                try save(page, dir.appendingPathComponent("look-\(theme)-processes-empty\(width == 980 ? "" : "-560").png"))
                guard width == 980, theme == "dark" else { continue }
                s.model.choice.openColours()
                await s.settle()
                try s.press(48, "\t")
                try s.press(48, "\t")
                await s.settle()
                try save(page, dir.appendingPathComponent("look-dark-panel-keys.png"))
            }
        }
    }
    private func save(_ view: NSView, _ file: URL) throws {
        view.layoutSubtreeIfNeeded()
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: picture)
        try picture.representation(using: .png, properties: [:])?.write(to: file)
    }
}
