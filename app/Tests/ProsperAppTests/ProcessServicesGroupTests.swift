import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3370: the groups of a flat list. Made-up rows, no window.
@MainActor
final class ProcessPlainListGroupTests: XCTestCase {
    private func row(_ id: String, _ kind: PlainListCell, _ size: Double) -> PlainListRow {
        PlainListRow(id: id, cells: [PlainListCell(id), kind, PlainListCell("\(Int(size))", size)], spoken: id)
    }
    private func list(isMarking: Bool = false, layout: PlainListLayout = .init(), keep: @escaping (PlainListLayout) -> Void = { _ in }) -> PlainList {
        let list = PlainList(name: "things", columns: [PlainListColumn(id: "name", title: "Name", hint: "", width: 200, isWide: true), PlainListColumn(id: "kind", title: "Kind", hint: "", width: 90),
                                                       PlainListColumn(id: "size", title: "Size", hint: "", width: 60, isRight: true)], isMarking: isMarking, layout: layout, keep: keep)
        (list.groupColumns, list.rowWords) = (["kind"], ("thing", "things"))
        return list
    }
    /// "Late" and "Early" are equal in the order of their column.
    private var rows: [PlainListRow] {
        [row("a", PlainListCell("Late", 1), 5), row("b", PlainListCell(unknown: "Nobody told."), 9), row("c", PlainListCell("First", 0), 1), row("d", PlainListCell("Early", 1), 7),
         row("e", PlainListCell("Late", 1), 8), row("f", PlainListCell("First", 0), 3)]
    }
    private func lines(_ list: PlainList) -> [String] { list.lines.map { $0.isHead ? $0.cells.map(\.text).joined(separator: " ") : $0.id } }

    func testTheSortWorksInsideAGroupAndTheGroupsStay() {
        let list = list()
        list.show(rows)
        XCTAssertEqual(lines(list), ["a", "b", "c", "d", "e", "f"], "no groups until they are chosen")
        list.set(group: "kind")
        XCTAssertEqual(lines(list), ["First 2", "c", "f", "Early 1", "d", "Late 2", "a", "e", "Not known 1", "b"])
        XCTAssertEqual(list.visible.map(\.id), ["c", "f", "d", "a", "e", "b"], "a header is no row")
        XCTAssertEqual(list.lines.first?.saidNow, "First, group, 2 things, open")
        XCTAssertEqual(list.lines.last { $0.isHead }?.saidNow, "Not known, group, 1 thing, open")
        list.click("size")
        XCTAssertEqual(lines(list), ["First 2", "f", "c", "Early 1", "d", "Late 2", "e", "a", "Not known 1", "b"])
        for _ in 0..<2 {
            list.click("kind")
            XCTAssertEqual(lines(list).filter { $0.contains(" ") }, ["First 2", "Early 1", "Late 2", "Not known 1"], "also by their own column")
        }
        list.set(group: nil)
        XCTAssertEqual(list.lines.map(\.id), list.visible.map(\.id))
        XCTAssertEqual(list.lines.count, 6)
    }

    func testASearchLeavesTheGroupsWithAHit() {
        let list = list()
        list.show(rows)
        list.set(group: "kind")
        list.filter = "late 8"
        XCTAssertEqual(lines(list), ["Late 1 of 2", "e"])
        XCTAssertEqual(list.lines.first?.saidNow, "Late, group, 1 of 2 things, open")
        XCTAssertEqual(list.count, "1 of 6", "headers are not counted")
        list.filter = "first"
        XCTAssertEqual(lines(list), ["First 2", "c", "f"], "all of it")
        list.filter = "group"
        XCTAssertEqual(lines(list), [], "a header is not found")
        list.filter = ""
        XCTAssertEqual(list.visible.count, 6)
    }

    func testAClosedGroupStaysClosedAndKeepsWhatIsChosen() {
        let list = list()
        list.show(rows)
        list.set(group: "kind")
        list.selection = ["e", "d"]
        let late = list.lines.first { $0.cells.first?.text == "Late" }?.id ?? ""
        list.setOpen(late, false)
        XCTAssertEqual(lines(list), ["First 2", "c", "f", "Early 1", "d", "Late 2", "Not known 1", "b"])
        XCTAssertEqual(list.lines.first { $0.id == late }?.saidNow, "Late, group, 2 things, closed")
        XCTAssertEqual(list.selection, ["e", "d"], "as in a branch")
        list.show(rows + [row("g", PlainListCell("Late", 1), 2)])
        XCTAssertEqual(lines(list).filter { $0.hasPrefix("Late") || $0 == "g" }, ["Late 3"], "a new reading does not open it")
        list.set(group: nil)
        XCTAssertEqual(list.visible.count, 7)
        list.set(group: "kind")
        XCTAssertEqual(list.visible.count, 4, "still closed")
        XCTAssertTrue(list.openGroups(of: ["g"]))
        XCTAssertEqual(list.visible.count, 7)
        XCTAssertFalse(list.openGroups(of: ["g"]))
    }

    func testNewAndEndedRowsHaveTheirMarks() {
        let list = list(isMarking: true)
        list.set(group: "kind")
        list.show(rows, at: 1)
        list.show(rows.filter { $0.id != "d" && $0.id != "a" } + [row("g", PlainListCell("Late", 1), 2)], at: 2)
        XCTAssertEqual(lines(list), ["First 2", "c", "f", "Early 0", "d", "Late 2", "e", "g", "a", "Not known 1", "b"], "what has gone is not counted")
        XCTAssertEqual(list.visible.compactMap { row in row.mark.map { "\(row.id) \($0)" } }, ["d ended", "g new", "a ended"])
        list.setOpen(list.lines.first { $0.cells.first?.text == "Early" }?.id ?? "", false)
        list.selection = ["a", "e"]
        list.rest()
        XCTAssertEqual(lines(list), ["First 2", "c", "f", "Late 2", "e", "g", "Not known 1", "b"], "a group goes with its last row, also a closed one")
        XCTAssertEqual(list.selection, ["e"])
        XCTAssertTrue(list.visible.allSatisfy { $0.mark == nil })
    }

    func testTheChoiceIsKept() {
        var kept: [PlainListLayout] = []
        let list = list { kept.append($0) }
        list.set(group: "kind")
        XCTAssertEqual(kept.last.map { PlainListLayout(stored: $0.kept).group }, "kind")
        list.set(group: "kind")
        XCTAssertEqual(kept.count, 1, "nothing new, nothing kept")
        let next = self.list(layout: PlainListLayout(stored: kept.last?.kept))
        next.show(rows)
        XCTAssertEqual(next.lines.filter(\.isHead).count, 4)
        for other in ["size", "nowhere"] {
            let odd = self.list(layout: PlainListLayout(stored: ["group": other]))
            odd.show(rows)
            XCTAssertTrue(odd.group == nil && odd.lines.count == 6, "nobody can choose \(other)")
        }
        list.set(group: nil)
        XCTAssertTrue(kept.last?.kept["group"] == nil)
        XCTAssertEqual(PlainListLayout(stored: ["group": 5]), PlainListLayout())
    }

    func testATableWithoutGroupsIsAskedForNone() {
        let plain = PlainList(name: "things", columns: [PlainListColumn(id: "name", title: "Name", hint: "", width: 200)]), asked = #selector(NSTableViewDelegate.tableView(_:shouldSelectRow:))
        XCTAssertFalse(PlainListController(plain).responds(to: asked))
        XCTAssertTrue(PlainListController(list()).responds(to: asked))
        XCTAssertTrue(PlainListController(plain).responds(to: #selector(NSTableViewDelegate.tableView(_:rowViewForRow:))))
    }
}

/// #3370: the tab Services in groups, in a window that is not shown.
@MainActor
final class ProcessServicesGroupTests: XCTestCase {
    typealias Stage = ProcessServicesTabTests.Stage
    private func stage(_ size: NSSize = NSSize(width: 980, height: 420), tab: ProcessTab = .services, fill: (ServiceFeed) throws -> Void = { try $0.fill() }) async throws -> Stage {
        let feed = ServiceFeed(tempDir("3370"))
        try fill(feed)
        let s = try Stage(feed, [fakeProcess(11, name: "launcher")], size: size, tab: tab.name, paused: false)
        addTeardownBlock { @MainActor in feed.held = false; s.w.window?.close() }
        await eventually("processes") { s.processes.reads == 1 }
        if tab.name == ProcessTab.services.name { await eventually("services") { s.feed.waits.count == 1 } }
        await s.settle()
        return s
    }
    private func lines(_ s: Stage) -> [String] { s.list.lines.map { $0.isHead ? "# " + $0.cells.map(\.text).joined(separator: " ") : $0.cells.first?.text ?? "" } }
    private func heads(_ s: Stage) -> [PlainListHeadRowView] {
        guard let table = s.table else { return [] }
        return (0..<table.numberOfRows).compactMap { table.rowView(atRow: $0, makeIfNecessary: true) as? PlainListHeadRowView }
    }
    private func groupMenu(_ s: Stage) throws -> [NSMenuItem] {
        let view = try XCTUnwrap(ProcessMenu.all.first { $0.name == "View" })
        return try XCTUnwrap(ProcessMenu.menu(view.entries(in: s.model), in: s.model).items.first { $0.title == "Group by" }?.submenu).items
    }

    func testTheMenuGroupsByStartTypeOrByType() async throws {
        let s = try await stage()
        XCTAssertEqual(try groupMenu(s).map(\.title), ["None", "Start Type", "Type"])
        XCTAssertEqual(try groupMenu(s).map(\.state), [.on, .off, .off])
        let status = s.live.field(length: 0).text
        (try groupMenu(s)[1] as? ProcessMenuItem)?.press()
        await s.settle()
        XCTAssertEqual(try groupMenu(s).map(\.state), [.off, .on, .off])
        XCTAssertEqual(lines(s), ["# Always kept running 1", "com.example.sync", "# On a schedule 1", "com.example.backup", "# Disabled 1", "com.example.old"])
        XCTAssertEqual(s.table?.numberOfRows, 6)
        XCTAssertEqual(s.live.field(length: 0).text, status, "headers are not counted")
        XCTAssertEqual(s.list.lines.first?.saidNow, "Always kept running, group, 1 service, open")
        ProcessCommand.grouping(.type).run(in: s.model)
        s.list.turn(ServiceOption.hideApple.rawValue)
        await s.settle()
        XCTAssertEqual(lines(s), ["# Agent (all) 2", "com.apple.made-up", "com.example.sync", "# Agent (user) 1", "com.example.backup", "# Daemon (all) 2", "com.apple.other", "com.example.old"])
        ProcessCommand.grouping(.none).run(in: s.model)
        await s.settle()
        XCTAssertEqual(lines(s).count, 5)
        XCTAssertEqual(s.table?.numberOfRows, 5)
        XCTAssertEqual(heads(s).count, 0)

        // What macOS does not tell stands last.
        let untold = try await stage { feed in
            try feed.fill()
            (feed.loaded[.system], feed.disabled[.system]) = (nil, nil)
        }
        untold.list.set(group: "start")
        XCTAssertEqual(lines(untold).suffix(2), ["# Not known 1", "com.example.old"])
        XCTAssertTrue(ServiceGrouping.allCases.allSatisfy { !$0.hint.isEmpty && ($0.column == nil || ServiceColumn(rawValue: $0.rawValue) != nil) })
    }

    func testAHeaderIsNoRow() async throws {
        let s = try await stage(), table = try XCTUnwrap(s.table)
        s.list.set(group: "start")
        await s.settle()
        XCTAssertEqual((0..<6).map { table.delegate?.tableView?(table, shouldSelectRow: $0) }, [false, true, false, true, false, true])
        s.model.focusTable?(true)
        XCTAssertEqual(table.selectedRowIndexes, [1], "the first row, not the first header")
        try s.press(125, "\u{F701}", [.numericPad, .function])
        XCTAssertEqual(table.selectedRowIndexes, [3], "Down passes over a header")
        try s.press(126, "\u{F700}", [.numericPad, .function])
        XCTAssertEqual(table.selectedRowIndexes, [1])
        try s.press(0, "a", .command)
        XCTAssertEqual(table.selectedRowIndexes, [1, 3, 5])
        XCTAssertEqual(s.list.selection.count, 3)
        try s.press(8, "c", .command)
        XCTAssertEqual(Pasteboard.general.string(forType: .string)?.components(separatedBy: "\n").map { $0.prefix { $0 != "\t" } }, ["com.example.sync", "com.example.backup", "com.example.old"])
        XCTAssertTrue(table.onMenu?(0, 0) == nil, "no menu of a service on a header")
        XCTAssertEqual(table.selectedRowIndexes, [1, 3, 5])
        let menu = try XCTUnwrap(table.onMenu?(1, 0))
        (menu.items.first { $0.title == "Copy All" } as? ProcessMenuItem)?.press()
        XCTAssertEqual(Pasteboard.general.string(forType: .string)?.components(separatedBy: "\n").map { $0.prefix { $0 != "\t" } }, ["Name", "com.example.sync", "com.example.backup", "com.example.old"])
        let shot = s.list.shot()
        XCTAssertEqual([shot.count, shot.chosen], [3, 3])
        XCTAssertEqual(shot.table(false).rows.map { $0.cells.first }, ["com.example.sync", "com.example.backup", "com.example.old"])

        for head in s.list.lines.filter(\.isHead) { s.list.setOpen(head.id, false) }
        await s.settle()
        XCTAssertEqual(table.numberOfRows, 3)
        let empty = try XCTUnwrap(table.onMenu?(-1, 0))
        XCTAssertEqual(["Copy All", "Save\u{2026}"].map { title in empty.items.first { $0.title == title }?.isEnabled }, [false, false])
        XCTAssertFalse(ProcessCommand.save.look(in: s.model).isEnabled, "there is no row to save")
    }

    func testTheTriangleAndTheArrowKeys() async throws {
        let s = try await stage(), table = try XCTUnwrap(s.table)
        func key(_ code: UInt16) async throws {
            try s.press(code, code == 123 ? "\u{F702}" : "\u{F703}", [.numericPad, .function])
            await s.settle()
        }
        s.model.focusTable?(true)
        try await key(123)
        XCTAssertEqual(s.list.lines.count, 3, "without groups the keys do nothing")
        s.list.set(group: "start")
        await s.settle()
        let first = try XCTUnwrap(heads(s).first)
        XCTAssertEqual(heads(s).map(\.title.stringValue), ["Always kept running", "On a schedule", "Disabled"])
        XCTAssertEqual([first.triangle.accessibilityLabel(), first.accessibilityLabel()], ["Close the group Always kept running", "Always kept running, group, 1 service, open"])
        XCTAssertEqual(first.frame.height, ProcessTableLook(generation: 1).rowHeight)
        first.triangle.performClick(nil)
        await s.settle()
        XCTAssertEqual(lines(s), ["# Always kept running 1", "# On a schedule 1", "com.example.backup", "# Disabled 1", "com.example.old"])
        XCTAssertEqual(heads(s).first?.accessibilityLabel(), "Always kept running, group, 1 service, closed")
        XCTAssertEqual(heads(s).count, 3, "the headers stand elsewhere, and the table knows it")

        table.selectRowIndexes([2], byExtendingSelection: false)
        try await key(123)
        XCTAssertEqual(lines(s), ["# Always kept running 1", "# On a schedule 1", "# Disabled 1", "com.example.old"], "Left closes the group of the row")
        XCTAssertEqual(table.selectedRow, -1)
        try await key(124)
        XCTAssertEqual(table.selectedRowIndexes, [2], "Right opens it again, and its row is chosen as before")
        XCTAssertEqual(lines(s).count, 5)
        try await key(124)
        XCTAssertEqual(lines(s).count, 5, "a row in sight is chosen: no other group is opened")
        table.deselectAll(nil)
        try await key(124)
        XCTAssertEqual(lines(s).count, 6, "with none chosen the first closed one")
    }

    func testAReadingWithNothingNewDoesNothing() async throws {
        let s = try await stage()
        s.list.set(group: "type")
        await s.settle()
        var shown = 0
        let watch = s.list.$visible.dropFirst().sink { _ in shown += 1 }
        defer { watch.cancel() }
        s.live.ask(isFull: false)
        await eventually("read once more") { s.feed.asked == 2 && !s.live.isReading }
        await s.settle()
        XCTAssertEqual(shown, 0)
        s.list.show(s.list.rows)
        XCTAssertEqual(shown, 0, "the same rows in the same groups")
        s.feed.loaded[.user]?.append(LaunchLoaded(label: "com.example.late", pid: 77))
        s.live.ask(isFull: true)
        await eventually("it came") { s.list.visible.contains { $0.cells.first?.text == "com.example.late" } }
        await s.settle()
        XCTAssertEqual(lines(s).first, "# Agent 1", "a group that was not there")
        XCTAssertEqual(heads(s).map(\.count.stringValue), ["1", "1", "1", "1"])
        XCTAssertEqual(s.table?.numberOfRows, 8)
    }

    func testGoToServiceOpensItsGroup() async throws {
        let s = try await stage()
        s.list.set(group: "start")
        for head in s.list.lines.filter(\.isHead) { s.list.setOpen(head.id, false) }
        XCTAssertEqual(s.list.visible.count, 0)
        let job = try XCTUnwrap(s.live.jobs.values.first { $0.shownLabel == "com.example.backup" })
        XCTAssertTrue(s.live.goTo(job) == nil)
        await s.settle()
        XCTAssertEqual(lines(s), ["# Always kept running 1", "# On a schedule 1", "com.example.backup", "# Disabled 1"])
        XCTAssertEqual(s.table?.selectedRowIndexes, [2])
    }

    /// CI rounds each text up to whole points; and the whole tab at its smallest, with and without Reduce Motion.
    func testNoHeaderIsCut() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            let look = PlainListLook(generation: 1, isMain: true), head = PlainListHeadRowView { _ in }
            let grouping = PlainListGrouping(column: "kind", one: "service", many: "services")
            let row = PlainListRow(id: "a", cells: [PlainListCell("Always kept running")], spoken: "a")
            let made = try XCTUnwrap(grouping.arranged([row], of: Array(repeating: row, count: 1_234), 0).first)
            XCTAssertEqual(made.cells.last?.text, "1 of \(1_234.formatted())")
            head.frame = NSRect(x: 0, y: 0, width: sz(500), height: look.rowHeight)
            head.show(made, look)
            head.layout()
            for label in [head.title, head.count] {
                XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width, "\(size)")
                XCTAssertLessThanOrEqual(label.frame.height, head.bounds.height)
            }
            XCTAssertGreaterThan(head.count.frame.minX, head.title.frame.maxX)
        }
        ThemeRuntime.scale = scale
        for still in [false, true] {
            let s = try await stage(NSSize(width: 560, height: 360))
            s.list.set(group: "start")
            s.window.contentView = NSHostingView(rootView: ProcessInspectorView(model: s.model).environment(\._accessibilityReduceMotion, still))
            await s.settle()
            XCTAssertEqual(s.table?.numberOfRows, 6)
            XCTAssertEqual(heads(s).count, 3)
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3370"), cacheDir: tempDir("3370-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let s = try await stage(NSSize(width: 980, height: 480)) { feed in
                let kinds: [[String: Any]] = [["KeepAlive": true], ["RunAtLoad": true], ["StartInterval": 3_600], ["MachServices": ["com.example.port": true]], ["Disabled": true]]
                var loaded: [LaunchDomain: [LaunchLoaded]] = [.user: [], .system: []]
                for (n, name) in ["backup", "calendar.helper", "cloud.sync", "colour.picker", "database", "fonts.updater", "keyboard.agent", "license.check", "mail.watcher", "network.monitor",
                                  "photos.import", "printer.queue", "screen.recorder", "tunnel", "updater", "vm.bridge"].enumerated() {
                    let label = "com.example.\(name)", place = [LaunchFolder.Place.own, .agents, .daemons][n % 3]
                    try feed.put(label, place, kinds[n % 5])
                    if n % 5 != 4 { loaded[place.domain]?.append(LaunchLoaded(label: label, pid: n % 5 < 2 ? Int32(300 + n * 57) : nil, status: 0)) }
                }
                feed.loaded = loaded
            }
            let page = try XCTUnwrap(s.window.contentView)
            page.appearance = NSApp?.appearance
            s.list.set(group: "start")
            s.list.setOpen(s.list.lines.first { $0.cells.first?.text == "At login" }?.id ?? "", false)
            await s.settle()
            s.table?.selectRowIndexes([2], byExtendingSelection: false)
            await s.settle()
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width) * 2, pixelsHigh: Int(page.bounds.height) * 2, bitsPerSample: 8,
                                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = page.bounds.size
            page.cacheDisplay(in: page.bounds, to: picture)
            let data = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
            try data.write(to: dir.appendingPathComponent("look-\(theme).png"))
        }
    }
}
