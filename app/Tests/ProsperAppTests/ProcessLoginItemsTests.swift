import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3651: the login items in the tab Services, from a made-up list. Nothing here opens System Settings or Finder.
@MainActor
final class ProcessLoginItemsTests: XCTestCase {
    private func write(_ folder: URL, _ fill: (LoginItemList) -> Void) throws {
        let list = LoginItemList()
        fill(list)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try list.data().write(to: folder.appendingPathComponent(LoginItemList.name(18)))
    }
    private func usual(_ list: LoginItemList) {
        list.put("2.com.example.app", 2, 2, name: "Example", maker: "Example Ltd", url: "file:///Applications/Example.app/", used: 800_000_000)
        list.put("4.com.example.helper", 4, 9, name: "Helper", url: "Contents/Library/LoginItems/Helper.app/", container: "2.com.example.app")
        list.put("2.com.apple.made-up", 2, 0xB, name: "Of Apple", url: "file:///System/Applications/Example.app/")
        list.put("8192.com.example.task", 0x2000, 0x2B, name: "Strange")
        list.put("8.com.example.sync", 8, 0xB, name: "syncer")
    }

    private func stage(tab: ProcessTab = .services, _ fill: (LoginItemList) -> Void) async throws -> (ServiceStage, URL, LoginItemReader) {
        let folder = tempDir("3651-tab"), reader = LoginItemList.reader(folder)
        try write(folder, fill)
        let r = try ServiceStage(tempDir("3651-jobs"), tab: tab) { feed in
            try feed.fill()
            feed.items = reader
        }
        r.book.makeItems = { LoginItemList.reader(folder) }
        r.book.openSettings = { r.feed.opened += 1 }
        addTeardownBlock { @MainActor in r.done() }
        if tab.name == ProcessTab.services.name { await eventually("services") { r.feed.waits.count == 1 } }
        await r.s.settle()
        return (r, folder, reader)
    }
    private func cell(_ r: ServiceStage, _ name: String, _ column: ServiceColumn) -> PlainListCell? {
        r.s.list.rows.first { $0.cells.first?.text == name }.flatMap { row in r.s.list.places[column.rawValue].map { row.cells[$0] } }
    }

    func testTheirRowsStandBesideTheServices() async throws {
        let (r, _, _) = try await stage(usual), list = r.s.list
        XCTAssertEqual(r.s.labels, ["com.example.backup", "com.example.old", "com.example.sync", "Example", "Helper", "Strange"], "what is a job has no second row, and Apple's is hidden")
        XCTAssertEqual(["Example", "Helper", "Strange"].map { cell(r, $0, .type)?.text }, ["App in the background", "Login item", "Not known"])
        XCTAssertEqual(["Example", "Helper", "Of Apple", "Strange"].map { cell(r, $0, .start)?.text }, ["Off", "Not allowed", "On", "Not known"])
        XCTAssertEqual(cell(r, "Example", .signer)?.text, "Example Ltd")
        XCTAssertEqual(cell(r, "Helper", .program)?.text, "/Applications/Example.app/Contents/Library/LoginItems/Helper.app")
        XCTAssertTrue(cell(r, "Example", .name)?.hint?.contains("Last used: ") == true)
        XCTAssertTrue(r.s.live.totals.hint.contains("4 login items and background items"))
        XCTAssertEqual(r.s.live.totals.others, 3, "they are no services")

        ProcessCommand.services(.hideItems).run(in: r.s.model)
        await eventually("hidden") { r.s.labels == ["com.example.backup", "com.example.old", "com.example.sync"] }
        ProcessCommand.services(.hideItems).run(in: r.s.model)
        ProcessCommand.services(.hideApple).run(in: r.s.model)
        await eventually("Apple's too") { r.s.labels.contains("Of Apple") }

        let all = list.rows.map { "\($0.cells) \($0.words) \($0.spoken)" }.joined() + r.s.live.totals.hint
        XCTAssertFalse(all.contains(LoginItemList.secret))
    }

    func testTheMenuAndTheProperties() async throws {
        let (r, folder, _) = try await stage(usual), table = try XCTUnwrap(r.s.table)
        func menu(_ name: String) throws -> NSMenu {
            let row = try XCTUnwrap(r.s.labels.firstIndex(of: name))
            table.selectRowIndexes([row], byExtendingSelection: false)
            return try XCTUnwrap(table.onMenu?(row, 0))
        }
        let items = try menu("Example").items
        XCTAssertEqual(items.prefix(6).map(\.title), ["Properties\u{2026}", "", LoginItemWords.settings, "Show Plist in Finder", "Show Program in Finder", ""])
        XCTAssertFalse(items.contains { $0.title.hasPrefix("Start") || $0.title.hasPrefix("Disable") })
        XCTAssertTrue(items.contains { $0.title == "Copy" })
        for item in items where item.title == LoginItemWords.settings || item.title == "Show Program in Finder" { (item as? ProcessMenuItem)?.press() }
        XCTAssertEqual(r.feed.opened, 1)
        XCTAssertEqual(r.s.shown.map(\.path), ["/Applications/Example.app"])
        XCTAssertTrue(try menu("com.example.sync").items.contains { $0.title == LoginItemWords.settings }, "a job that is a login item has the way there too")
        XCTAssertFalse(try menu("com.example.old").items.contains { $0.title == LoginItemWords.settings })

        (try menu("Example").items.first as? ProcessMenuItem)?.press()
        let item = try XCTUnwrap(r.s.live.items.values.first { $0.id == "2.com.example.app" }), model = try XCTUnwrap(r.windows.model(item.standIn))
        XCTAssertEqual(model.title, "Login Item: Example")
        func lines(_ model: ServiceWindowModel) -> [String: String] { Dictionary(model.content.groups.flatMap(\.lines).map { ($0.title, $0.text) }, uniquingKeysWith: { first, _ in first }) }
        XCTAssertEqual(lines(model)["Login item"], "Off")
        XCTAssertEqual(lines(model)["Maker"], "Example Ltd")
        XCTAssertEqual(lines(model)["File"], "/Applications/Example.app")
        XCTAssertTrue(lines(model)["Last used"] != nil)
        XCTAssertTrue(LaunchAction.allCases.allSatisfy { model.obstacle($0) != nil }, "nothing can be done to it")
        XCTAssertFalse(model.content.text.contains(LoginItemList.secret))

        // Switched on in System Settings, then taken away.
        try write(folder) { $0.put("2.com.example.app", 2, 0xB, name: "Example") }
        model.refresh()
        await eventually("on") { lines(model)["Login item"] == "On" }
        try write(folder) { $0.put("2.com.example.other", 2) }
        model.refresh()
        await eventually("gone") { model.gone != nil }
    }

    func testAJobSaysWhetherItIsALoginItem() async throws {
        let (r, folder, _) = try await stage(usual)
        func line(_ model: ServiceWindowModel) -> String? { model.content.groups.flatMap(\.lines).first { $0.title == "Login item" }?.text }
        let (sync, _) = try r.open("com.example.sync"), (old, _) = try r.open("com.example.old")
        await eventually("on") { line(sync) == "On" }
        XCTAssertTrue(sync.hasItem)
        XCTAssertTrue(line(old) == nil)
        // A folder in its place cannot be read.
        let file = folder.appendingPathComponent(LoginItemList.name(18))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        sync.refresh()
        await eventually("not told") { sync.refresh(); return line(sync)?.hasPrefix("Not told: ") == true }
        XCTAssertFalse(sync.hasItem)
        try FileManager.default.removeItem(at: file)
        try Data("x".utf8).write(to: file)
        await eventually("no line") { sync.refresh(); return line(sync) == nil }
    }

    /// #3664: it would stand in the Properties of every service there is.
    func testAFormThatIsNotKnownIsNoLineOfAService() {
        var reading = LoginItemReading()
        XCTAssertTrue(reading.line(nil) == nil)
        reading.problem = .unknownForm
        XCTAssertTrue(reading.line(nil) == nil)
        for problem in [LoginItemReading.Problem.noList, .unreadable, .tooLarge, .tooMany, .late] {
            reading.problem = problem
            XCTAssertEqual(reading.line(nil)?.text, "Not told: \(problem.line)")
        }
    }

    /// #3664: the one list of macOS before 27, with the items of three persons.
    func testTheListBeforeMacOS27IsShownToo() async throws {
        let (r, folder, _) = try await stage(usual), list = LoginItemList()
        list.put("2.com.example.other", 2, name: "Of another")
        list.end("00000000-1111-2222-3333-555555555555")
        list.put("2.com.example.all", 2, 9, name: "Of all")
        list.end(LoginItemSource.everybody)
        list.put("2.com.example.mine", 2, name: "Mine")
        list.end(LoginItemList.person)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(LoginItemList.name(18)))
        try list.older().write(to: folder.appendingPathComponent(LoginItemList.name(16, nil)))
        r.feed.go()
        await eventually("the older list") { r.s.labels == ["com.example.backup", "com.example.old", "com.example.sync", "Mine", "Of all"] }
        XCTAssertEqual(["Mine", "Of all"].map { cell(r, $0, .start)?.text }, ["On", "Not allowed"])
        XCTAssertTrue(r.s.live.totals.hint.contains("2 login items and background items"))
        XCTAssertFalse((r.s.list.rows.map { "\($0.cells) \($0.words) \($0.spoken)" }.joined() + r.s.live.totals.hint).contains("another"))
    }

    func testAListThatCannotBeReadBreaksNothingElse() async throws {
        let (r, folder, _) = try await stage(usual)
        try Data("x".utf8).write(to: folder.appendingPathComponent(LoginItemList.name(18)))
        r.feed.go()
        await eventually("without them") { r.s.labels == ["com.example.backup", "com.example.old", "com.example.sync"] }
        XCTAssertTrue(r.s.live.totals.hint.contains(LoginItemReading.Problem.unknownForm.line))
        // And back, with nothing new from launchd.
        try write(folder, usual)
        r.feed.go()
        await eventually("with them") { r.s.labels.contains("Helper") }
    }

    func testNothingIsReadWhileTheTabIsNotSeen() async throws {
        let (r, _, reader) = try await stage(tab: .processes, usual)
        var reads = await reader.filesRead
        XCTAssertEqual(reads, 0)
        await r.s.open(.services)
        await eventually("seen") { r.s.labels.contains("Helper") }
        reads = await reader.filesRead
        XCTAssertEqual(reads, 1)
    }
}
