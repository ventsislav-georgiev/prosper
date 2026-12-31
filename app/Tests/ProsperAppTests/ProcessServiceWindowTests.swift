import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3155: a main window with made-up services, and what opens from it. Nothing here reaches launchd or shows a window.
@MainActor
final class ServiceStage {
    let s: ProcessServicesTabTests.Stage, feed: ServiceFeed, launchctl: FakeLaunchctl, detail = DetailFake()
    var presented: [NSWindow] = [], revealed: [URL] = []
    var windows: ServiceWindows { s.w.details.services }
    var book: ServiceBook { windows.book }

    /// What a file with these keys would say.
    static func job(_ label: String, _ more: [String: Any] = [:], loaded: LaunchLoaded? = nil) -> LaunchJob {
        var list = LaunchPlist(path: "/made/up/\(label).plist", place: .own)
        list.take(["Label": label, "ProgramArguments": ["/bin/ls"]].merging(more) { $1 })
        return LaunchJobReader.joined([list], [.user: loaded.map { [$0] } ?? [], .system: []], [.user: [:], .system: [:]]).jobs[0]
    }

    static let rows = [fakeProcess(11, name: "launcher"), fakeProcess(412, parent: 11, name: "syncer", path: "/opt/example/syncer"), fakeProcess(15, name: "ls", path: "/bin/ls"),
                       fakeProcess(16, name: "ls", path: "/bin/ls2")]

    init(_ dir: URL, tab: ProcessTab = .services, rows: [ProcessRow] = ServiceStage.rows, fill: (ServiceFeed) throws -> Void) throws {
        let feed = ServiceFeed(dir), launchctl = FakeLaunchctl(feed), open = ServiceGuard(end: { _ in nil }, suspend: { _ in nil })
        try fill(feed)
        (self.feed, self.launchctl) = (feed, launchctl)
        let starts = Dictionary(rows.map { ($0.id.pid, $0.id.startedMicroseconds) }, uniquingKeysWith: { first, _ in first })
        let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { starts[$0] ?? nil }, suspendRefusal: { _ in nil },
                                     setSuspended: { _, _, _ in XCTFail("a signal"); return "a test" }, isSuspended: { _ in nil }, list: { nil })
        s = try ProcessServicesTabTests.Stage(feed, rows, size: NSSize(width: 980, height: 420), tab: tab.name, paused: false, signals: signals)
        func doer(_ reader: LaunchJobReader) -> LaunchDoer {
            LaunchDoer(reader: reader, uid: 501, pause: { _ in }, refusal: { open.refusal($0, $1) }, run: { await launchctl.run($0) })
        }
        let acts = s.live.actions
        acts.rules = open
        acts.pause = { _ in try await Task.sleep(for: .milliseconds(1)) }
        if let reader = s.live.reader { acts.doer = doer(reader) }
        let windows = s.w.details.services, book = windows.book, details = s.w.details, detail = detail
        windows.present = { [unowned self] in presented.append($0) }
        (windows.rememberFrame, windows.keepFrame) = ({ _, _ in }, { _ in })
        book.make = { (LaunchJobReader(feed.source), doer(LaunchJobReader(feed.source))) }
        (book.rules, book.pause) = (open, { _ in try await Task.sleep(for: .milliseconds(1)) })
        book.reveal = { [unowned self] in revealed.append($0) }
        details.present = { [unowned self] in presented.append($0) }
        (details.rememberFrame, details.keepFrame, details.isCovered) = ({ _, _ in }, { _ in }, { _ in false })
        details.makeModel = { row, reading in
            detail.look = .there(row, parent: nil)
            return ProcessDetailModel(row: row, reading: reading, source: detail.source, icon: { _, _ in nil }, signals: signals, isFed: { true }, pause: { _ in try await detail.wait() })
        }
    }

    func job(_ label: String) throws -> LaunchJob { try XCTUnwrap(book.last?.jobs.first { $0.label == label }, label) }
    func open(_ label: String) throws -> (ServiceWindowModel, ProcessDetailNSWindow) {
        let job = try job(label)
        XCTAssertTrue(windows.open(job) == nil)
        return (try XCTUnwrap(windows.model(job)), try XCTUnwrap(windows.window(job)))
    }
    func menu(_ row: ProcessRow) -> NSMenuItem? { ProcessTableController.rowMenu([row.id], s.model.actions).items.first { $0.title == "Service" } }
    func done() {
        (feed.held, detail.held, launchctl.held) = (false, false, false)
        s.w.extLive = false
    }
    static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    static func settle(_ window: NSWindow) async {
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// What the window says of each kind of file, by the files themselves.
@MainActor
final class ProcessServiceContentTests: XCTestCase {
    private func contents(_ fill: (ServiceFeed) throws -> Void) async throws -> [String: ServiceContent] {
        let feed = ServiceFeed(tempDir("3155"))
        try fill(feed)
        if feed.loaded.isEmpty { feed.loaded = [.user: [], .system: []] }
        let jobs = await LaunchJobReader(feed.source).read(isFull: true).reading.jobs
        return Dictionary(jobs.map { ($0.label, ServiceContent($0)) }, uniquingKeysWith: { first, _ in first })
    }
    private func texts(_ content: ServiceContent?, _ title: String) -> [String] { content?.groups.flatMap(\.lines).filter { $0.title == title }.map(\.text) ?? [] }

    func testEachKindOfFile() async throws {
        let all = try await contents { feed in
            try feed.put("a.interval", .own, ["StartInterval": 300, "RunAtLoad": true, "ThrottleInterval": 30])
            try feed.put("a.calendar", .own, ["StartCalendarInterval": [["Hour": 3, "Minute": 5], ["Weekday": 1, "Day": 2, "Month": 12, "Hour": 9], ["Minute": 7], [String: Any](), ["Hour": 99]]])
            try feed.put("a.once", .own, ["StartCalendarInterval": ["Weekday": 7, "Hour": 0, "Minute": 0]])
            try feed.put("a.wakes", .own, ["WatchPaths": ["/tmp/a"], "QueueDirectories": ["/tmp/b"], "Sockets": ["Listener": [String: Any]()], "MachServices": ["com.example.y": true, "com.example.x": true], "StartOnMount": true])
            try feed.put("a.always", .own, ["KeepAlive": true])
            try feed.put("a.rules", .own, ["KeepAlive": ["SuccessfulExit": false, "Crashed": true, "NetworkState": true, "PathState": ["/tmp/there": true, "/tmp/away": false], "OtherJobEnabled": ["com.example.x": true], "New": 1]])
            try feed.put("a.plain", .daemons, ["UserName": "example"])
        }
        XCTAssertEqual(texts(all["a.interval"], "Interval"), ["Every 300 seconds"])
        XCTAssertEqual(ServiceContent.seconds(1), "1 second")
        XCTAssertEqual(texts(all["a.interval"], "At login"), ["As soon as macOS loads it"])
        XCTAssertEqual(texts(all["a.interval"], "Throttle"), ["At least 30 seconds between two starts"])
        XCTAssertEqual(texts(all["a.interval"], "Kept alive"), [], "what the file does not say has no line")
        XCTAssertEqual(texts(all["a.calendar"], "Time"), ["At 03:05", "Each minute from 09:00 to 09:59, on each Monday and on day 2 of the month, in December", "Each hour at minute 7", "Each minute", "A time that no calendar has: hour 99"])
        XCTAssertEqual(texts(all["a.once"], "Time"), ["At 00:00, on each Sunday"])
        XCTAssertEqual(texts(all["a.wakes"], "Folder"), ["A change of /tmp/a", "Something in /tmp/b"])
        XCTAssertEqual(["Socket", "Mach name", "Disk"].map { texts(all["a.wakes"], $0) }, [["Listener"], ["com.example.x", "com.example.y"], ["Each time a disk is mounted"]])
        XCTAssertEqual(texts(all["a.always"], "Kept alive"), ["Always: macOS starts it again whenever it ends"])
        XCTAssertEqual(texts(all["a.rules"], "Kept alive"), ["Again after a crash", "While the network is there. macOS no longer heeds this condition", "A condition that Prosper does not know: New",
                                                             "While this service is loaded: com.example.x", "While this file is not there: /tmp/away", "While this file is there: /tmp/there", "Again after it ended with an error"])
        XCTAssertEqual(all["a.plain"]?.groups.map(\.title), ["Service"], "nothing wakes it, and nothing keeps it running")
        XCTAssertEqual(texts(all["a.plain"], "Account"), ["example"])
        XCTAssertEqual(texts(all["a.plain"], "Kind"), ["Daemon (all)"])
        XCTAssertEqual(texts(all["a.plain"], "Arguments"), [])
    }

    func testFilesThatCannotBeRead() async throws {
        let all = try await contents { feed in
            try feed.put("b.binary", .own, ["StartInterval": 60])
            let own = URL(fileURLWithPath: feed.folders[0].path), binary = own.appendingPathComponent("b.binary.plist")
            let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: binary), format: nil)
            try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0).write(to: binary)
            try Data("<plist><dict>".utf8).write(to: own.appendingPathComponent("b.damaged.plist"))
            try Data(count: LaunchPlist.largest + 1).write(to: own.appendingPathComponent("b.large.plist"))
            try feed.put("b.locked", .own)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: own.path + "/b.locked.plist")
        }
        XCTAssertEqual(texts(all["b.binary"], "Interval"), ["Every 60 seconds"])
        for (label, why) in [("b.damaged", "cannot be read"), ("b.large", "larger than 1 MB"), ("b.locked", "cannot be read")] {
            XCTAssertTrue(texts(all[label], "Note").first?.contains(why) == true, label)
            XCTAssertEqual(texts(all[label], "Program"), ["Not told"], label)
            XCTAssertEqual(all[label]?.groups.count, 1, label)
            XCTAssertTrue(all[label]?.file != nil, "Finder can still show it")
        }
    }

    func testAProgramThatIsNotAWholePath() {
        func content(_ more: [String: Any], _ program: String? = nil) -> ServiceContent {
            ServiceContent(ServiceStage.job("c.one", more, loaded: LaunchLoaded(label: "c.one", program: program)))
        }
        let relative = content(["Program": "tool"])
        XCTAssertEqual(texts(relative, "Program"), ["tool"])
        XCTAssertTrue(texts(relative, "Found at").first?.hasPrefix("Not told") == true && relative.program == nil)
        XCTAssertEqual(texts(content(["Program": "tool"], "/opt/example/tool"), "Found at"), ["/opt/example/tool"])
        let inApp = content(["ProgramArguments": [String](), "BundleProgram": "Contents/MacOS/tool"], "/Applications/Example.app/Contents/MacOS/tool")
        XCTAssertEqual(texts(inApp, "Program"), ["Contents/MacOS/tool (inside its app)"])
        XCTAssertEqual(texts(inApp, "Belongs to"), ["Example"])
        XCTAssertEqual(inApp.program, "/Applications/Example.app/Contents/MacOS/tool")
        XCTAssertEqual(texts(content([:]), "Found at"), [], "a whole path needs no second line")
    }

    /// The arguments and the values of the environment are in the window's own box, or nowhere.
    func testSecretsStayInTheWindow() {
        let content = ServiceContent(ServiceStage.job("d.one", ["ProgramArguments": ["/bin/ls", "--token", "made-up-secret"], "EnvironmentVariables": ["TOKEN": "made-up-value", "A": "made-up-value"]]))
        XCTAssertEqual(content.arguments, ["--token", "made-up-secret"])
        XCTAssertEqual(texts(content, "Arguments"), ["2 arguments"])
        XCTAssertEqual(texts(content, "Environment"), ["A, TOKEN; values are not shown"])
        for line in content.groups.flatMap(\.lines) { XCTAssertFalse((line.text + (line.hint ?? "")).contains("made-up"), line.title) }
        XCTAssertFalse(content.text.contains("made-up"), "Copy All")
        XCTAssertTrue(content.text.contains("2 arguments (not copied"))
    }

    func testTheSentence() {
        func sentence(_ loaded: LaunchLoaded?, _ more: [String: Any] = [:]) -> String { ServiceContent(ServiceStage.job("e.one", more, loaded: loaded)).sentence }
        XCTAssertEqual(sentence(LaunchLoaded(label: "e.one", pid: 512)), "Running as 512")
        XCTAssertTrue(sentence(LaunchLoaded(label: "e.one", status: 3 << 8)).hasSuffix("Its last run ended with the exit code 3."))
        XCTAssertTrue(sentence(LaunchLoaded(label: "e.one"), ["KeepAlive": true]).hasSuffix("only Disable keeps it away."))
        XCTAssertTrue(sentence(nil, ["Disabled": true]).hasPrefix("Disabled"))
        XCTAssertTrue(sentence(nil).hasPrefix("Not loaded"))
    }
}

@MainActor
final class ProcessServiceWindowTests: XCTestCase {
    private func stage(_ tab: ProcessTab = .services, rows: [ProcessRow] = ServiceStage.rows, fill: (ServiceFeed) throws -> Void = { try $0.fill() }) async throws -> ServiceStage {
        let r = try ServiceStage(tempDir("3155"), tab: tab, rows: rows, fill: fill)
        addTeardownBlock { @MainActor in r.done() }
        await eventually("processes") { r.s.processes.reads == 1 }
        if tab.name == ProcessTab.services.name { await eventually("services") { r.feed.waits.count == 1 && r.book.last != nil } }
        await r.s.settle()
        return r
    }
    private func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private func read(_ r: ServiceStage) async {
        let at = r.book.last?.at
        r.s.live.ask(isFull: true)
        await eventually("read") { r.book.last?.at != at }
    }
    private func titles(_ menu: NSMenu?) -> [String] { menu?.items.map { $0.isSeparatorItem ? "" : ($0.isEnabled ? "" : "(") + $0.title } ?? [] }

    // MARK: the window

    func testEveryWayInAndTheSameWindow() async throws {
        let r = try await stage(), table = try XCTUnwrap(r.s.table)
        table.selectRowIndexes([2], byExtendingSelection: false)
        XCTAssertTrue(table.onOpen?(nil) == true, "Return")
        let job = try r.job("com.example.sync"), window = try XCTUnwrap(r.windows.window(job))
        XCTAssertEqual(window.title, "Service: com.example.sync")
        XCTAssertTrue(table.onOpen?(2) == true, "a double click")
        let item = try XCTUnwrap(table.onMenu?(2, 0)?.items.first as? ProcessMenuItem)
        XCTAssertEqual(item.title, "Properties\u{2026}")
        item.press()
        XCTAssertTrue(r.windows.count == 1 && r.presented.count == 3 && r.presented.allSatisfy { $0 === window })
        _ = try r.open("com.example.backup")
        XCTAssertEqual(r.windows.count, 2)

        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, ServiceWindows.contentMinSize(scale: 1.5))
        window.sendEvent(try key("\u{1b}", 53))
        XCTAssertEqual(r.windows.count, 1, "Escape closes it")
        r.s.w.extLive = false
        XCTAssertEqual(r.windows.count, 0)
        XCTAssertTrue(r.windows.open(job) != nil && r.book.last == nil, "off: nothing opens and nothing is kept")
    }

    func testItFollowsTheTab() async throws {
        let r = try await stage(), (model, window) = try r.open("com.example.sync")
        XCTAssertEqual(model.content.sentence, "Running as 412")
        r.feed.loaded[.user] = [LaunchLoaded(label: "com.example.sync")]
        await read(r)
        XCTAssertTrue(model.content.sentence.hasPrefix("Stopped"))
        XCTAssertTrue(model.obstacle(.stop)?.contains("only Disable keeps it away") == true, "it is kept alive, and does not run")
        r.feed.loaded[.user] = [LaunchLoaded(label: "com.example.sync", pid: 500)]
        await read(r)
        XCTAssertEqual(model.content.sentence, "Running as 500")

        // Its file goes, and launchd still has it; then that goes too; then both come back.
        let file = try XCTUnwrap(model.job.plist?.path), bytes = try Data(contentsOf: URL(fileURLWithPath: file))
        try FileManager.default.removeItem(atPath: file)
        await read(r)
        XCTAssertTrue(model.gone == nil && model.job.plist == nil && model.content.sentence == "Running as 500")
        r.feed.loaded[.user] = []
        await read(r)
        XCTAssertTrue(model.gone != nil && window.title.hasSuffix("No Longer There"))
        XCTAssertFalse(model.content.groups.isEmpty, "it stays readable")
        XCTAssertTrue(LaunchAction.allCases.allSatisfy { model.obstacle($0) == "it is no longer there" })
        try bytes.write(to: URL(fileURLWithPath: file))
        await read(r)
        XCTAssertTrue(model.gone == nil && window.title == "Service: com.example.sync")

        // Not told is not gone.
        r.feed.loaded = [:]
        await read(r)
        XCTAssertTrue(model.gone == nil && model.content.sentence.contains("did not tell"))
        // Nor is what stands in a folder that could not be read.
        var none = LaunchReading()
        none.unread = [(file as NSString).deletingLastPathComponent]
        r.book.take(none, began: Date(), at: .now)
        XCTAssertTrue(model.gone == nil)
        (none.unread, none.untold) = ([], [.user])
        r.book.take(none, began: Date(), at: .now)
        XCTAssertTrue(model.gone == nil)
        none.untold = [.system]
        r.book.take(none, began: Date(), at: .now)
        XCTAssertTrue(model.gone != nil)
    }

    func testWithoutTheMainWindowItReadsWhenAsked() async throws {
        let r = try await stage(), job = try r.job("com.example.sync")
        r.s.window.close()
        XCTAssertTrue(r.book.last == nil)
        await r.s.settle()
        var asked = r.feed.asked
        XCTAssertTrue(r.windows.open(job) == nil)
        await eventually("opened") { r.feed.asked == asked + 1 }
        let model = try XCTUnwrap(r.windows.model(job)), window = try XCTUnwrap(r.windows.window(job))
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(r.feed.asked, asked + 1, "once")
        r.feed.loaded[.user] = []
        try FileManager.default.removeItem(atPath: try XCTUnwrap(job.plist?.path))
        asked = r.feed.asked
        XCTAssertTrue(window.performKeyEquivalent(with: try key("r", 15, .command)))
        await eventually("gone") { model.gone != nil }
        XCTAssertEqual(r.feed.asked, asked + 1)
        // macOS does not answer: the last words stay, and that is said.
        r.feed.loaded = [:]
        model.refresh()
        await eventually("late") { model.isLate }
        XCTAssertTrue(model.gone != nil)
    }

    func testAnAnswerAfterItsWindowClosed() async throws {
        let r = try await stage(), job = try r.job("com.example.sync")
        r.s.window.close()
        await r.s.settle()
        r.feed.held = true
        let asked = r.feed.asked
        XCTAssertTrue(r.windows.open(job) == nil)
        let model = try XCTUnwrap(r.windows.model(job)), before = model.content
        await eventually("asked") { r.feed.asked == asked + 1 }
        r.windows.window(job)?.close()
        r.feed.loaded[.user] = []
        r.feed.held = false
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(model.content == before && model.gone == nil && !model.isLate, "it is dropped")
        XCTAssertTrue(r.windows.count == 0 && r.book.last == nil)
    }

    func testItsButtonsAreTheTabs() async throws {
        let r = try await stage(), (model, window) = try r.open("com.example.sync")
        XCTAssertEqual(LaunchAction.allCases.map { model.obstacle($0) == nil }, [false, true, true, false, true])
        model.ask(.stop)
        XCTAssertEqual(model.actions.question?.title, "Stop com.example.sync?")
        XCTAssertTrue(window.isAsking())
        XCTAssertEqual(r.launchctl.calls.count, 0, "not before the answer")
        model.actions.answer(true)
        await eventually("stopped") { model.actions.work == nil && model.content.sentence.hasPrefix("Not loaded") }
        XCTAssertEqual(r.launchctl.lines, ["bootout gui/501/com.example.sync"])
        await eventually("the list has it too") { r.s.list.rows.first { $0.cells.first?.text == "com.example.sync" }?.cells[4].text == "Not loaded" }

        let (other, _) = try r.open("com.example.old")
        XCTAssertTrue(LaunchAction.allCases.allSatisfy { other.obstacle($0)?.contains("whole Mac") == true })
        other.show(.file)
        await eventually("Finder") { r.revealed.map(\.lastPathComponent) == ["com.example.old.plist"] }
        try FileManager.default.removeItem(atPath: try XCTUnwrap(other.content.file))
        other.show(.file)
        await eventually("not there") { other.actions.notes.last?.text.hasSuffix("is no longer there") == true }
        var copied = ""
        other.copy = { copied = $0 }
        other.copyAll()
        XCTAssertTrue(copied.hasPrefix("com.example.old\n"))
    }

    func testGoToProgram() async throws {
        let r = try await stage(), (model, _) = try r.open("com.example.sync")
        model.goToProgram()
        XCTAssertFalse(r.s.model.frame.isOnServices)
        XCTAssertEqual(r.s.model.actions.selected.map(\.pid), [412])
        r.s.model.type("launcher")
        await eventually("searched") { r.s.model.rows.count == 1 }
        model.goToProgram()
        XCTAssertTrue(model.actions.notes.isEmpty, "#3231: the main window says it")
        XCTAssertEqual(r.s.model.actions.notes.last?.text.hasSuffix("(412) is hidden by the search \u{201C}launcher\u{201D}"), true)
        // The main window is closed: it opens, and the row is chosen after its first reading.
        r.s.window.close()
        model.goToProgram()
        await eventually("chosen") { r.s.w.model?.actions.selected.map(\.pid) == [412] }
    }

    /// No tooltip, label or value of any view has an argument, but for the box itself.
    func testArgumentsAreInTheirBoxOnly() async throws {
        let r = try await stage { feed in
            try feed.put("com.example.secret", .own, ["ProgramArguments": ["/bin/ls", "--token=made-up"], "EnvironmentVariables": ["TOKEN": "made-up"]])
            feed.loaded = [.user: [], .system: []]
        }
        let (model, window) = try r.open("com.example.secret")
        await ServiceStage.settle(window)
        let views = ServiceStage.views(NSView.self, in: window.contentView)
        XCTAssertEqual(views.compactMap { ($0 as? NSTextView)?.string }.filter { $0.contains("made-up") }, ["--token=made-up"])
        XCTAssertFalse(views.contains { ($0.toolTip ?? "").contains("made-up") || ($0 as? NSTextField)?.stringValue.contains("made-up") == true || ($0.accessibilityLabel() ?? "").contains("made-up") })
        XCTAssertFalse("\(model.title) \(model.content.text)".contains("made-up"))
    }

    // MARK: the page of a program

    private func page(_ r: ServiceStage, _ row: ProcessRow) async throws -> ServicePage {
        XCTAssertTrue(r.s.w.details.open(row, [row]) == nil)
        let model = try XCTUnwrap(r.s.w.details.model(row.id))
        model.turn(to: .services)
        await eventually("page") { model.services.state != .late }
        return model.services
    }
    private func labels(_ page: ServicePage) -> [String] { page.list.visible.map { $0.cells.first?.text ?? "" } }

    func testThePageOfAProgram() async throws {
        let r = try await stage(.processes)
        await eventually("services") { r.book.last != nil }
        let running = try await page(r, ServiceStage.rows[1])
        XCTAssertEqual(labels(running), ["com.example.sync"], "it runs for this one, whatever its file starts")
        XCTAssertEqual(running.list.visible.first?.cells.map(\.text), ["com.example.sync", "Running", "Always kept running", "Agent (all)"])
        let starting = try await page(r, ServiceStage.rows[2])
        XCTAssertEqual(starting.count, 5, "their files start this very file")
        let none = try await page(r, ServiceStage.rows[3])
        XCTAssertTrue(none.count == 0 && none.instead == "No service runs or starts this program.", "a longer path is another program")

        let controller = PlainListController(running.list)
        controller.update()
        let menu = controller.menu(row: 0, column: 0)
        XCTAssertEqual(menu.items.prefix(4).map(\.title), ["Properties\u{2026}", "Start", "Stop\u{2026}", "Restart\u{2026}"])
        (menu.items.first as? ProcessMenuItem)?.press()
        XCTAssertEqual(r.windows.count, 1)
        (menu.items[2] as? ProcessMenuItem)?.press()
        let detail = try XCTUnwrap(r.s.w.details.model(ServiceStage.rows[1].id))
        XCTAssertTrue(detail.isAsking && running.actions.question?.title == "Stop com.example.sync?")
        running.actions.answer(false)

        // Another page: it reads no more, and the window that is still open hears of nothing.
        detail.turn(to: .general)
        r.feed.loaded[.user] = []
        r.book.read(isFull: true)
        await eventually("read") { starting.list.rows.allSatisfy { $0.cells[1].text != "Running" } }
        XCTAssertEqual(running.list.visible.first?.cells[1].text, "Running", "left as it was")
    }

    // #3381: paused, the page takes one answer and no other.

    private func sync(_ page: ServicePage) -> String? { page.list.rows.first { $0.cells.first?.text == "com.example.sync" }?.cell(1)?.text }
    /// Others read the services again: the paused page stays as it is.
    private func staysStill(_ r: ServiceStage, _ page: ServicePage, _ loaded: [LaunchLoaded], line: UInt = #line) async {
        await eventually("nothing comes any more", line: line) { !r.book.isComing }
        let at = r.book.last?.at, before = sync(page)
        r.feed.loaded[.user] = loaded
        r.book.read(isFull: true)
        await eventually("read by others", line: line) { r.book.last?.at != at && !r.book.isComing }
        XCTAssertTrue(before != nil && sync(page) == before, "\(before ?? "nothing"), then \(sync(page) ?? "nothing")", line: line)
    }

    func testRefreshOfAPausedPage() async throws {
        let r = try await stage(.processes)
        await eventually("services") { r.book.last != nil }
        let page = try await page(r, ServiceStage.rows[2]), detail = try XCTUnwrap(r.s.w.details.model(ServiceStage.rows[2].id))
        await eventually("settled") { !r.book.isComing }
        XCTAssertEqual(sync(page), "Running")
        detail.togglePause()
        r.feed.loaded[.user] = []
        detail.refreshNow()
        await eventually("the new answer") { self.sync(page) != "Running" }
        await staysStill(r, page, [LaunchLoaded(label: "com.example.sync", pid: 412)])
        detail.togglePause()
        await eventually("it goes on") { self.sync(page) == "Running" }
    }

    func testAPageThatIsTurnedToWhilePaused() async throws {
        let r = try await stage(.processes), row = ServiceStage.rows[2]
        await eventually("services") { r.book.last != nil }
        XCTAssertTrue(r.s.w.details.open(row, [row]) == nil)
        let detail = try XCTUnwrap(r.s.w.details.model(row.id))
        await eventually("its first step is over: that one asks too") { r.detail.waits > 0 }
        detail.togglePause()
        detail.turn(to: .services)
        await eventually("one answer") { detail.services.state != .late }
        await staysStill(r, detail.services, [])
    }

    func testAPauseBeforeTheFirstAnswer() async throws {
        let r = try await stage(.processes) { try $0.fill(); $0.held = true }, row = ServiceStage.rows[2]
        XCTAssertTrue(r.s.w.details.open(row, [row]) == nil)
        let detail = try XCTUnwrap(r.s.w.details.model(row.id))
        await eventually("its first step is over: that one asks too") { r.detail.waits > 0 }
        detail.turn(to: .services)
        detail.togglePause()
        XCTAssertTrue(detail.services.state == .late)
        r.feed.held = false
        await eventually("the answer still counts") { detail.services.state != .late }
        await staysStill(r, detail.services, [])
    }

    func testANumberGivenAgainIsAnotherProgram() async throws {
        let later = fakeProcess(412, start: Int(Date().timeIntervalSince1970) + 5_000, name: "stranger", path: "/opt/example/stranger")
        let r = try await stage(rows: [later, fakeProcess(412, name: "syncer")])
        XCTAssertEqual(r.book.services(of: later).count, 0, "it began after launchd was asked")
        XCTAssertEqual(r.book.services(of: fakeProcess(412, name: "syncer")).map(\.label), ["com.example.sync"])
        XCTAssertTrue(r.menu(later) == nil)
    }

    // MARK: the menu of a process

    func testTheMenuAsksNothing() async throws {
        let r = try await stage()
        await r.s.open(.processes)
        let asked = (r.feed.asked, r.feed.files)
        let item = try XCTUnwrap(r.menu(ServiceStage.rows[1]))
        XCTAssertEqual(titles(item.submenu), ["Go to Service", "Properties\u{2026}", "", "(Start", "Stop\u{2026}", "Restart\u{2026}"])
        XCTAssertTrue(r.menu(ServiceStage.rows[0]) == nil && r.menu(ServiceStage.rows[3]) == nil, "they belong to none")
        XCTAssertTrue(r.menu(ServiceStage.rows[2]) == nil, "services start the same file, and this process is none of them")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(r.feed.asked == asked.0 && r.feed.files == asked.1 && r.launchctl.calls.isEmpty)

        (item.submenu?.items[4] as? ProcessMenuItem)?.press()
        XCTAssertEqual(r.s.live.actions.question?.title, "Stop com.example.sync?")
        r.s.live.actions.answer(true)
        await eventually("stopped") { r.launchctl.lines == ["bootout gui/501/com.example.sync"] && r.s.live.actions.work == nil }
        await eventually("and the menu knows it") { r.menu(ServiceStage.rows[1]) == nil }
    }

    /// From the menu of a process, with the tab never opened: Try Again knows the service.
    func testTryAgainWithoutTheTab() async throws {
        let r = try await stage(.processes), acts = r.s.live.actions
        await eventually("there") { r.menu(ServiceStage.rows[1]) != nil }
        r.launchctl.answer = { _ in LaunchAnswer(status: 1, text: "Not permitted") }
        (r.menu(ServiceStage.rows[1])?.submenu?.items[4] as? ProcessMenuItem)?.press()
        acts.answer(true)
        await eventually("refused") { acts.work == nil && acts.notes.last?.again == .stop }
        XCTAssertTrue(r.s.live.jobs.isEmpty, "the tab has read nothing")
        let note = try XCTUnwrap(acts.notes.last)
        acts.again(note, r.s.live.known(note.id))
        XCTAssertEqual(acts.question?.title, "Stop com.example.sync?")
    }

    /// The tab was never opened: the first reading of the programs is followed by one of the services, and later ones are not.
    func testTheMenuIsThereBeforeTheTabIsOpened() async throws {
        let r = try await stage(.processes) { feed in
            try feed.fill()
            feed.held = true
        }
        await eventually("asked") { r.feed.asked == 1 }
        XCTAssertTrue(r.menu(ServiceStage.rows[1]) == nil, "no answer yet: no entry, and nothing waits")
        func turn(_ s: ServiceStage, _ n: Int) async {
            s.s.model.refreshNow()
            await eventually("programs") { s.s.processes.reads == n }
            await s.s.settle()
        }
        await turn(r, 2)
        r.feed.held = false
        await eventually("there") { r.menu(ServiceStage.rows[1]) != nil }
        await turn(r, 3)
        XCTAssertEqual(r.feed.asked, 1, "once for each opening, not at each turn")

        // The tab is open from the start: its own reading is enough, also while it has no answer.
        let open = try ServiceStage(tempDir("3155")) { feed in
            try feed.fill()
            feed.held = true
        }
        addTeardownBlock { @MainActor in open.done() }
        await eventually("programs") { open.s.processes.reads == 1 }
        await turn(open, 2)
        open.feed.held = false
        await eventually("services") { open.book.last != nil && open.feed.waits.count == 1 }
        await turn(open, 3)
        XCTAssertEqual(open.feed.asked, 1)
    }

    func testAFirstReadingThatComesTooLate() async throws {
        let r = try await stage(.processes) { feed in
            try feed.fill()
            feed.held = true
        }
        await eventually("asked") { r.feed.asked == 1 }
        r.s.window.close()
        // Opened again before the answer: that one is of before, and another reading follows it.
        let again = ContinuousClock.now
        XCTAssertTrue(r.s.w.show())
        await eventually("programs") { r.s.processes.reads == 2 }
        await r.s.settle()
        var seen: [ContinuousClock.Instant] = []
        r.book.follow(r) { seen.append($0.at) }
        r.feed.held = false
        await eventually("read") { !seen.isEmpty }
        XCTAssertTrue(seen.allSatisfy { $0 > again } && r.feed.asked == 2, "the late answer does nothing")
        r.book.leave(r)

        // Closed for good: nothing is kept, and nobody is told.
        r.s.w.window?.close()
        XCTAssertTrue(r.book.last == nil)
        r.feed.held = true
        XCTAssertTrue(r.s.w.show())
        await eventually("asked again") { r.feed.asked == 3 }
        r.s.w.window?.close()
        r.feed.held = false
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(r.book.last == nil && r.feed.asked == 3)
    }

    func testGoToService() async throws {
        let r = try await stage()
        await r.s.open(.processes)
        func go() throws { (try XCTUnwrap(r.menu(ServiceStage.rows[1])?.submenu?.items.first) as? ProcessMenuItem)?.press() }
        r.s.list.filter = "backup"
        try go()
        XCTAssertFalse(r.s.model.frame.isOnServices)
        XCTAssertEqual(r.s.model.actions.notes.last?.text, "the search in the tab Services hides it")
        r.s.list.filter = ""
        try go()
        XCTAssertTrue(r.s.model.frame.isOnServices)
        await r.s.settle()
        XCTAssertEqual(r.s.table?.selectedRowIndexes, [2])

        // The tab has read nothing yet: the row is chosen when it has.
        let fresh = try await stage(.processes), job = ServiceStage.job("com.example.sync")
        XCTAssertTrue(fresh.s.live.goTo(job) == nil && fresh.s.model.frame.isOnServices)
        await eventually("said") { fresh.s.live.actions.notes.last?.text.contains("not in the list any more") == true }
    }

    // MARK: look

    func testItFitsAtEachSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let r = try await stage(), (model, _) = try r.open("com.example.sync")
        for size in [0.85, 1, 1.45] as [CGFloat] {
            ThemeRuntime.scale = size
            let room = ServiceWindows.contentMinSize(scale: size).width - 20 * size
            for still in [true, false] {
                let buttons = NSHostingView(rootView: ServiceWindowButtons(model: model, actions: model.actions).environment(\._accessibilityReduceMotion, still)).fittingSize.width
                let bar = NSHostingView(rootView: ServiceWindowBar(model: model).environment(\._accessibilityReduceMotion, still)).fittingSize.width
                print("SERVICE at \(size): buttons \(buttons), bar \(bar) of \(room)")
                XCTAssertLessThan(buttons + 1, room)
                XCTAssertLessThan(bar + 1, room + 20 * size)
            }
        }
    }

    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        func picture(_ name: String, isDark: Bool, _ window: (ServiceStage) async throws -> NSWindow) async throws {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let r = try await stage { feed in
                try feed.fill()
                try feed.put("com.example.sync", .agents, ["ProgramArguments": ["/bin/ls", "--folder", "/Users/example/Documents", "--every", "5"], "KeepAlive": ["SuccessfulExit": false, "PathState": ["/Users/example/on": true]],
                                                           "ThrottleInterval": 30, "StartCalendarInterval": ["Hour": 3, "Minute": 5], "WatchPaths": ["/Users/example/Library/Application Support/Example Sync/a-rather-long-folder-name/inbox"],
                                                           "MachServices": ["com.example.sync.port": true], "EnvironmentVariables": ["LANG": "x", "EXAMPLE_TOKEN": "x"]])
            }
            let window = try await window(r)
            window.contentView?.appearance = NSApp?.appearance
            await ServiceStage.settle(window)
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            r.done()
        }
        try await picture("look-dark-service", isDark: true) { try $0.open("com.example.sync").1 }
        try await picture("look-light-service", isDark: false) { try $0.open("com.example.sync").1 }
        try await picture("look-dark-service-small", isDark: true) {
            let window = try $0.open("com.example.sync").1
            window.setContentSize(window.contentMinSize)
            return window
        }
        try await picture("look-light-services-page", isDark: false) { r in
            _ = try await self.page(r, ServiceStage.rows[2])
            return try XCTUnwrap(r.s.w.details.window(ServiceStage.rows[2].id))
        }
    }
}
