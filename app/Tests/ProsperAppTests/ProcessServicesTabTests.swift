import AppKit
import ProsperClipboard
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3148: made-up jobs in made-up folders. A reading can be held, and the waits end by hand.
final class ServiceFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var _loaded: [LaunchDomain: [LaunchLoaded]] = [:], _disabled: [LaunchDomain: [String: Bool]] = [.user: [:], .system: [:]]
    private var _asked = 0, _files = 0, _held = false, _isOld = false, _waits: [Duration] = [], _going = 0
    /// #3651: the login items, which most rows do without; and how often System Settings was asked for.
    var items: LoginItemReader?
    var opened = 0
    let folders: [LaunchFolder]

    init(_ dir: URL) {
        folders = [("own", LaunchFolder.Place.own), ("agents", .agents), ("daemons", .daemons), ("apple-agents", .appleAgents), ("apple-daemons", .appleDaemons)]
            .map { LaunchFolder(dir.appendingPathComponent($0.0).path, $0.1) }
    }
    var loaded: [LaunchDomain: [LaunchLoaded]] { get { lock.withLock { _loaded } } set { lock.withLock { _loaded = newValue } } }
    var disabled: [LaunchDomain: [String: Bool]] { get { lock.withLock { _disabled } } set { lock.withLock { _disabled = newValue } } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    /// A held reading gives what was there when it began.
    var isOld: Bool { get { lock.withLock { _isOld } } set { lock.withLock { _isOld = newValue } } }
    /// Readings of what runs, and of the files.
    var asked: Int { lock.withLock { _asked } }
    var files: Int { lock.withLock { _files } }
    var waits: [Duration] { lock.withLock { _waits } }
    func go() { lock.withLock { _going += 1 } }
    /// An end that no wait took.
    func forget() { lock.withLock { _going = 0 } }

    var source: LaunchJobSource {
        LaunchJobSource(folders: folders, loaded: { domain in
            if domain == .user { self.lock.withLock { self._asked += 1 } }
            let old = self.loaded[domain]
            while self.held { usleep(2_000) }
            return self.isOld ? old : self.loaded[domain]
        }, disabled: { domain in self.lock.withLock { if domain == .user { self._files += 1 }; return self._disabled[domain] } })
    }
    func wait(_ time: Duration) async throws {
        lock.withLock { _waits.append(time) }
        while !lock.withLock({ if _going > 0 { _going -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
    }

    func put(_ label: String, _ place: LaunchFolder.Place, _ more: [String: Any] = [:]) throws {
        guard let folder = folders.first(where: { $0.place == place })?.path else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let all: [String: Any] = ["Label": label, "ProgramArguments": ["/bin/ls"]].merging(more) { $1 }
        try PropertyListSerialization.data(fromPropertyList: all, format: .xml, options: 0).write(to: URL(fileURLWithPath: folder + "/\(label).plist"))
    }

    /// Three of others, one of them running and one disabled, and two of Apple's, one running.
    func fill() throws {
        try put("com.example.backup", .own, ["StartInterval": 300])
        try put("com.example.sync", .agents, ["KeepAlive": true])
        try put("com.example.old", .daemons, ["Disabled": true])
        try put("com.apple.made-up", .appleAgents, ["RunAtLoad": true])
        try put("com.apple.other", .appleDaemons)
        loaded = [.user: [LaunchLoaded(label: "com.example.backup", status: 78 << 8), LaunchLoaded(label: "com.example.sync", pid: 412, status: 0), LaunchLoaded(label: "com.apple.made-up", pid: 90)],
                  .system: [LaunchLoaded(label: "com.apple.other", status: 9)]]
    }
}

@MainActor
final class ProcessServicesTabTests: XCTestCase {
    @MainActor final class Stage {
        let feed: ServiceFeed, processes: ProcessFeed, w = ProcessInspectorWindow(), window: NSWindow, model: ProcessInspectorModel
        var covered = false, shown: [URL] = []
        var live: ProcessServicesLive { model.frame.services }
        var list: PlainList { live.list }
        var labels: [String] { list.visible.map { $0.cells.first?.text ?? "" } }

        init(_ feed: ServiceFeed, _ rows: [ProcessRow], size: NSSize, tab: String, paused: Bool, signals: ProcessSignals? = nil) throws {
            let processes = ProcessFeed(rows), mac = FakeTotals()
            (self.feed, self.processes) = (feed, processes)
            (mac.load, mac.used) = (0.0421, 9 << 30)
            w.present = { _ in }
            w.rememberFrame = { $0.setContentSize(size) }
            w.makeModel = {
                let model = processes.model(signals: signals, totals: mac.book())
                model.frame.services.reader = LaunchJobReader(feed.source)
                (model.frame.services.itemReader, model.frame.services.openSettings) = (feed.items, { feed.opened += 1 })       // #3651
                model.frame.services.pause = { try await feed.wait($0) }
                model.frame.change { $0.tab = tab }
                if paused { model.togglePause() }
                return model
            }
            w.extLive = true
            var isCovered: () -> Bool = { false }
            w.isCovered = { _ in isCovered() }
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
            isCovered = { [unowned self] in covered }
            live.reveal = { [unowned self] in shown.append($0) }
        }
        func settle() async {
            for _ in 0..<6 {
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        func button(_ title: String) -> ProcessStripButton? { views(ProcessStripView.self).flatMap(\.buttons).first { $0.item.title == title } }
        var table: PlainListTable? { views(PlainListTable.self).first }
        var field: NSTextField? { views(NSTextField.self).first { $0.isEditable } }
        func open(_ tab: ProcessTab) async {
            model.frame.change { $0.tab = tab.name }
            await settle()
        }
        /// As a press of the keys: the shortcuts first, then who has the keys.
        func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            if !flags.contains(.command) || !window.performKeyEquivalent(with: event) { window.firstResponder?.keyDown(with: event) }
        }
    }

    private let rows = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell"), fakeProcess(15, name: "other")]

    private func stage(_ size: NSSize = NSSize(width: 980, height: 420), tab: ProcessTab = .services, paused: Bool = false, fill: (ServiceFeed) throws -> Void = { try $0.fill() }) async throws -> Stage {
        let feed = ServiceFeed(tempDir("3148"))
        try fill(feed)
        let s = try Stage(feed, rows, size: size, tab: tab.name, paused: paused)
        addTeardownBlock { @MainActor in feed.held = false; s.w.window?.close() }
        await eventually("processes") { s.processes.reads == 1 }
        if tab.name == ProcessTab.services.name, !paused { await eventually("services") { s.feed.waits.count == 1 } }
        await s.settle()
        return s
    }
    private func cell(_ s: Stage, _ label: String, _ column: ServiceColumn) -> PlainListCell? {
        s.list.rows.first { $0.cells.first?.text == label }.flatMap { row in s.list.places[column.rawValue].map { row.cells[$0] } }
    }

    // MARK: rows

    func testTheListAndItsWords() async throws {
        let s = try await stage()
        XCTAssertEqual(s.labels, ["com.example.backup", "com.example.old", "com.example.sync"], "Apple's are hidden")
        XCTAssertEqual(s.table?.numberOfRows, 3)
        XCTAssertEqual(s.table?.tableColumns.map(\.headerCell.stringValue), ["Name \u{2191}", "PID", "Display name", "Type", "Status", "Start type", "Signed by"])
        func texts(_ label: String) -> [String?] { [.pid, .display, .type, .status, .start].map { cell(s, label, $0)?.text } }
        XCTAssertEqual(texts("com.example.backup"), ["", "ls", "Agent (user)", "Stopped", "On a schedule"])
        XCTAssertEqual(texts("com.example.sync"), ["412", "ls", "Agent (all)", "Running", "Always kept running"])
        XCTAssertEqual(texts("com.example.old"), ["", "ls", "Daemon (all)", "Not loaded", "Disabled"])
        XCTAssertEqual(texts("com.apple.made-up"), ["90", "ls", "Agent (all)", "Running", "At login"])
        XCTAssertEqual(cell(s, "com.example.backup", .exit)?.text, "78")
        XCTAssertEqual(cell(s, "com.apple.other", .exit)?.text, "Signal 9")
        XCTAssertEqual(cell(s, "com.example.backup", .wakes)?.text, "Time")
        XCTAssertEqual(cell(s, "com.example.old", .user)?.text, "root")
        XCTAssertEqual(["com.example.backup", "com.example.sync", "com.example.old"].map { cell(s, $0, .name)?.isDim }, [true, false, true], "grey is what does not run")
        XCTAssertEqual(s.list.visible.last?.spoken, "com.example.sync, Running, Always kept running")
        XCTAssertEqual(s.live.field(length: 0).text, "3 services, 1 running, 2 of Apple hidden")

        ProcessCommand.services(.hideApple).run(in: s.model)
        await s.settle()
        XCTAssertEqual(s.labels.count, 5)
        XCTAssertEqual(s.live.field(length: 0).text, "5 services, 2 running")
        let row = try XCTUnwrap(s.table?.view(atColumn: 0, row: 0, makeIfNecessary: true) as? PlainListCellView)
        XCTAssertTrue(row.icon?.image === ProcessIcons.general)
        XCTAssertEqual(s.table?.rowHeight, ProcessTableLook(generation: 1).rowHeight)
        XCTAssertTrue(ServiceColumn.all.allSatisfy { !$0.hint.isEmpty })
    }

    func testNotToldIsADashAndNotStopped() async throws {
        let s = try await stage { feed in
            try feed.fill()
            (feed.loaded[.system], feed.disabled[.system]) = (nil, nil)
        }
        for column in [ServiceColumn.status, .pid, .start] {
            let one = cell(s, "com.example.old", column)
            XCTAssertTrue(one?.text == ProcessCellContent.dash && one?.hint?.isEmpty == false && one?.order == .unknown, "\(column)")
        }
        XCTAssertEqual(s.live.field(length: 0).text, "3 services, running not told, 2 of Apple hidden")
        XCTAssertTrue(s.live.totals.hint.contains("daemons"))
        XCTAssertFalse(s.list.rows.first { $0.cells.first?.text == "com.example.old" }?.cells.first?.isDim ?? true, "grey would say that it does not run")

        let none = try await stage { _ in }
        XCTAssertEqual(none.live.state, .refused)
        XCTAssertTrue(none.live.instead?.hasPrefix("macOS did not tell") == true)
        let empty = try await stage { $0.loaded = [.user: [], .system: []] }
        XCTAssertEqual(empty.live.instead, "There are no services to display.")
    }

    func testSecretsInACommandLine() async throws {
        func line(_ arguments: [String]) -> String { ServiceCommand(["/bin/x"] + arguments, hides: true).text }
        XCTAssertEqual(line(["--token=abc", "-v"]), "/bin/x --token=Hidden -v")
        XCTAssertEqual(line(["--password", "abc", "--port", "80"]), "/bin/x --password Hidden --port 80")
        XCTAssertEqual(line(["--password", "--port"]), "/bin/x --password --port")
        XCTAssertEqual(line(["-c", "export API_KEY=abc; run"]), "/bin/x -c Hidden")
        XCTAssertEqual(line(["https://example:abc@example.com"]), "/bin/x Hidden")
        XCTAssertEqual(line(["--token:YWJj=", "--secretKey:abc=def"]), "/bin/x --token:Hidden --secretKey:Hidden", "whichever sign comes first")
        XCTAssertEqual(line(["-xhttps://example:a=c@example.com"]), "/bin/x -xhttps:Hidden")
        XCTAssertEqual(line(["/Users/example/a.txt", "", "a\nb"]), "/bin/x /Users/example/a.txt \"\" a\\nb")

        // #3149
        for hidden in [["--password", "-abc"], ["-u", "name:abc"], ["--user", "name:abc"], ["-su", "name:abc"], ["--pwd", "abc"], ["-pwd", "-abc"]] {
            XCTAssertEqual(line(hidden + ["-v"]), "/bin/x \(hidden[0]) Hidden -v")
        }
        XCTAssertEqual(line(["--user=name:abc", "--pwd=abc"]), "/bin/x --user=Hidden --pwd=Hidden")
        XCTAssertEqual(line(["-c", "curl -u name" + ":abc example.com"]), "/bin/x -c Hidden")
        XCTAssertEqual(line(["-uname" + ":abc", "-uname"]), "/bin/x -uname:Hidden -uname", "right behind the letter")
        XCTAssertEqual(line(["-c", "curl -uname" + ":abc example.com"]), "/bin/x -c Hidden")
        XCTAssertEqual(line(["-c", "curl -sSu name" + ":abc example.com", "-su", "name"]), "/bin/x -c Hidden -su name")
        XCTAssertEqual(line(["-u", "name", "--user", "name", "--user=name", "-c", "ls -u name"]), "/bin/x -u name --user name --user=name -c ls -u name", "a name alone is none")

        let s = try await stage { try $0.put("com.example.secret", .own, ["ProgramArguments": ["/bin/ls", "--token=made-up"]]); $0.loaded = [.user: [], .system: []] }
        s.list.filter = "made-up"
        XCTAssertEqual(s.list.visible.count, 0, "the search does not find it either")
        s.list.filter = ""
        XCTAssertEqual(cell(s, "com.example.secret", .command)?.text, "/bin/ls --token=Hidden")
        ProcessCommand.services(.hideSecrets).run(in: s.model)
        await eventually("shown") { self.cell(s, "com.example.secret", .command)?.text == "/bin/ls --token=made-up" }
        XCTAssertEqual(s.list.rows.first?.secretColumn, "command", "its copy has the mark for clipboard histories")
    }

    /// Hidden again while the rows that show it are being made: they are made once more, though nothing else has changed.
    /// Many jobs make that take long enough to fall into.
    func testHidingASecretIsNeverLost() async throws {
        let s = try await stage {
            try $0.put("com.example.secret", .own, ["ProgramArguments": ["/bin/ls", "--token=made-up"]])
            $0.loaded = [.user: (0..<1_500).map { LaunchLoaded(label: "com.example.job\($0)", pid: Int32(1_000 + $0)) }, .system: []]
        }
        await eventually("all") { s.list.rows.count == 1_501 }
        for round in 0..<12 {
            var asked = s.feed.asked
            s.feed.held = true
            ProcessCommand.services(.hideSecrets).run(in: s.model)
            await eventually("asked") { s.feed.asked > asked }
            s.feed.held = false
            try? await Task.sleep(for: .milliseconds(round * 4))
            asked = s.feed.asked
            ProcessCommand.services(.hideSecrets).run(in: s.model)
            await eventually("asked again") { s.feed.asked > asked }
            await s.settle()
            await eventually("hidden, round \(round)") {
                self.cell(s, "com.example.secret", .command)?.text == "/bin/ls --token=Hidden"
                    && s.list.rows.first { $0.id.hasSuffix("com.example.secret.plist") }?.secretColumn == nil
            }
        }
    }

    func testAMissingProgramAndANewOne() async throws {
        let s = try await stage()
        try s.feed.put("com.example.gone", .own, ["Program": "/nowhere/to/be/found"])
        s.feed.go()
        await eventually("came") { s.list.rows.count == 6 }
        let row = s.list.visible.first { $0.id.hasSuffix("com.example.gone.plist") }
        XCTAssertEqual(row?.kind, .unsigned)
        XCTAssertTrue(row?.spoken.hasSuffix("its program is not there") == true)
        XCTAssertEqual(row?.mark, nil, "the colours are off in this row's model")
        XCTAssertTrue(row?.cells.first?.hint?.contains("/nowhere/to/be/found") == true)
    }

    // MARK: search

    func testTheSearchFindsWordsAndEachTabKeepsItsOwn() async throws {
        let s = try await stage()
        for (text, wanted) in [("running", ["com.example.sync"]), ("STOPPED", ["com.example.backup"]), ("disabled", ["com.example.old"]), ("412", ["com.example.sync"]),
                               ("agent user", ["com.example.backup"]), ("always", ["com.example.sync"])] {
            s.list.filter = text
            XCTAssertEqual(s.labels, wanted, text)
        }
        // Always kept running, and it does not run now: "running" does not find it.
        s.feed.loaded[.user] = [LaunchLoaded(label: "com.example.sync")]
        s.live.ask(isFull: true)
        await eventually("stopped") { s.list.rows.first { $0.cells.first?.text == "com.example.sync" }?.cells[4].text == "Stopped" }
        s.list.filter = "running"
        XCTAssertEqual(s.labels, [])
        s.list.filter = "always"
        XCTAssertEqual(s.labels, ["com.example.sync"])
        XCTAssertEqual(s.list.count, "1 of 3")
        XCTAssertEqual(s.field?.accessibilityLabel(), "Search services")
        await s.open(.processes)
        XCTAssertEqual(s.field?.accessibilityLabel(), "Search processes")
        XCTAssertEqual(s.model.search.text, "")
        s.model.type("shell")
        await s.open(.services)
        XCTAssertEqual(s.list.filter, "always")
        XCTAssertEqual(s.field?.stringValue, "always")
        await s.open(.processes)
        XCTAssertEqual(s.model.search.text, "shell")
        XCTAssertEqual(s.field?.stringValue, "shell")
    }

    // MARK: what acts here

    func testNothingActsOnTheHiddenTab() async throws {
        let s = try await stage(tab: .processes)
        let processes = try XCTUnwrap(s.views(ProcessNSTableView.self).first)
        processes.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(s.model.actions.selected.count, 1)
        ProcessCommand.details.run(in: s.model)
        XCTAssertTrue(s.model.actions.isCardOpen)
        var opened = 0
        s.model.actions.properties = { _, _ in opened += 1; return nil }
        await s.open(.services)
        XCTAssertEqual(s.model.actions.selected.count, 1, "it is still chosen there")
        XCTAssertTrue(s.window.firstResponder === s.table, "the list has the keys")
        s.table?.selectRowIndexes([0], byExtendingSelection: false)
        for flags in [NSEvent.ModifierFlags.command, [.command, .option], []] { try s.press(51, "\u{7F}", flags) }
        try s.press(36, "\r")
        for command in [ProcessCommand.end, .forceEnd, .details, .columns, .colours, .mode(.regex), .hide(.macOS), .collapse, .expand, .tree(.children), .tree(.sums), .scrollToNew, .tipArguments] {
            let look = command.look(in: s.model)
            XCTAssertFalse(look.isEnabled, "\(command)")
            XCTAssertFalse(look.tip.isEmpty)
            command.run(in: s.model)
        }
        XCTAssertTrue(s.model.actions.question == nil && s.model.choice.panel == nil && opened == 0 && s.model.actions.isCardOpen)
        XCTAssertEqual(s.model.search.modes, [])
        XCTAssertTrue(s.model.frame.settings.hides.isEmpty && !s.model.frame.settings.scrollsToNew)
        XCTAssertEqual(["End\u{2026}", "Force End\u{2026}"].map { s.button($0)?.isEnabled }, [false, false])
        XCTAssertEqual(["Refresh", "Options", "System Information", "Pause"].map { s.button($0)?.isEnabled }, [true, true, true, true])
        await s.open(.processes)
        // Its table is made anew at a change of tab, with nothing selected.
        let back = try XCTUnwrap(s.views(ProcessNSTableView.self).first)
        XCTAssertTrue(s.window.firstResponder === back, "the keys go back too")
        back.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertTrue(ProcessCommand.end.look(in: s.model).isEnabled)
    }

    func testTheKeysAndTheMenuOfTheList() async throws {
        let s = try await stage(), table = try XCTUnwrap(s.table)
        let before = (s.feed.files, s.processes.reads)
        try s.press(15, "r", .command)
        await eventually("read") { s.feed.files == before.0 + 1 && s.feed.waits.count == 2 }
        XCTAssertEqual(s.processes.reads, before.1, "the hidden list is not read for it")
        try s.press(3, "f", .command)
        XCTAssertTrue((s.window.firstResponder as? NSTextView)?.delegate === s.field)
        s.model.focusTable?(true)
        XCTAssertEqual(table.selectedRowIndexes, [0])
        try s.press(0, "a", .command)
        XCTAssertEqual(table.selectedRowIndexes.count, 3)
        table.selectRowIndexes([2], byExtendingSelection: false)
        try s.press(8, "c", .command)
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "com.example.sync\t412\tls\tAgent (all)\tRunning\tAlways kept running\t\u{2013}")
        try s.press(35, "p", .command)
        XCTAssertTrue(s.model.refresh.isPaused)

        let menu = try XCTUnwrap(table.onMenu?(2, 0))
        XCTAssertEqual(menu.items.map(\.title), ["Properties\u{2026}", "", "Start", "Stop\u{2026}", "Restart\u{2026}", "", "Disable\u{2026}", "", "Go to Program", "Show Plist in Finder", "Show Program in Finder", "", "Copy", "Copy \"Name\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
        for item in menu.items where item.title.hasPrefix("Show") { (item as? ProcessMenuItem)?.press() }
        XCTAssertEqual(s.shown.map(\.lastPathComponent), ["com.example.sync.plist", "ls"])
        let view = try XCTUnwrap(ProcessMenu.all.first { $0.name == "View" })
        XCTAssertEqual(ProcessMenu.menu(view.entries(in: s.model), in: s.model).items.prefix(4).map(\.title), ["Hide Apple's Services", "Hide Arguments That May Be Secret", "Hide Login Items of Apps", "Group by"])
        await s.open(.processes)
        XCTAssertEqual(ProcessMenu.menu(view.entries(in: s.model), in: s.model).items.first?.title, "System Information")
    }

    // MARK: when it reads

    func testItReadsOnlyWhileItIsSeen() async throws {
        let s = try await stage(tab: .processes)
        XCTAssertEqual(s.feed.asked, 0, "not on the other tab")
        await s.open(.services)
        await eventually("first") { s.feed.waits.count == 1 }
        XCTAssertEqual([s.feed.asked, s.feed.files], [1, 1])
        s.feed.go()
        await eventually("second") { s.feed.waits.count == 2 }
        XCTAssertEqual([s.feed.asked, s.feed.files], [2, 1], "the files only when a folder changes")
        s.model.choose(.half)
        await eventually("no less") { s.feed.waits.last == .seconds(2) && s.feed.waits.count == 3 }
        s.model.choose(.ten)
        await eventually("the window's own") { s.feed.waits.last == .seconds(10) }
        let asked = s.feed.asked

        s.covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        s.feed.go()
        await s.settle()
        XCTAssertEqual(s.feed.asked, asked, "covered")
        s.feed.forget()
        s.covered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await eventually("seen again") { s.feed.asked == asked + 1 }
        XCTAssertEqual(s.feed.files, 1)
        s.model.togglePause()
        await s.settle()
        let paused = s.feed.asked
        s.feed.go()
        await s.settle()
        XCTAssertEqual(s.feed.asked, paused, "paused")
        ProcessCommand.refresh.run(in: s.model)
        await eventually("once by hand") { s.feed.asked == paused + 1 }
        s.feed.forget()
        s.model.togglePause()
        await eventually("goes on") { s.feed.asked == paused + 2 }
        await s.open(.processes)
        s.feed.go()
        await s.settle()
        XCTAssertEqual(s.feed.asked, paused + 2, "on the other tab")
    }

    func testPausedFromTheStart() async throws {
        let s = try await stage(paused: true)
        XCTAssertEqual([s.feed.asked, s.list.rows.count], [0, 0])
        XCTAssertEqual(s.live.state, .paused)
        ProcessCommand.refresh.run(in: s.model)
        await eventually("read") { s.list.rows.count == 5 }
        XCTAssertEqual(s.live.state, .given)
    }

    func testLeavingDuringAReading() async throws {
        let s = try await stage(tab: .processes)
        s.feed.held = true
        await s.open(.services)
        await eventually("asked") { s.feed.asked == 1 }
        XCTAssertEqual(s.live.instead, PlainListRefresh.reading)
        await s.open(.processes)
        await s.open(.services)
        XCTAssertEqual(s.feed.asked, 1, "there and back: never two at once")
        await s.open(.processes)
        s.feed.held = false
        await eventually("the first reading is over") { !s.live.isReading }
        await s.settle()
        XCTAssertEqual(s.list.rows.count, 0, "the late answer is dropped")
        await s.open(.services)
        await eventually("and read again") { s.list.rows.count == 5 }

        s.feed.held = true
        s.feed.go()
        await eventually("asked again") { s.feed.asked >= 3 }
        let live = s.live
        s.w.window?.close()
        s.feed.held = false
        for _ in 0..<10 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(live.list.rows.isEmpty && live.reader == nil && live.list.main == nil, "closed")
    }

    /// #3124: the fields the person chose, without those about the list of processes.
    func testTheChosenFieldsOfTheStatusBar() async throws {
        let s = try await stage(), all = Set(ProcessStatusField.allCases)
        func ids(_ on: Set<ProcessStatusField>, _ less: Int = 0) -> [String] { ProcessStatusBar.fields(s.model.frame.numbers, s.live, on: on, less: less).map(\.id) }
        XCTAssertEqual(ids(ProcessStatusField.usual), ["cpu", "used", "free", "services"])
        XCTAssertEqual(ids(all), ["cpu", "used", "free", "threads", "openFiles", "diskRead", "diskWritten", "topCPU", "topDisk", "services"])
        XCTAssertEqual(ids([.threads, .selected, .visible]), ["threads"], "the services stand where the processes would")
        XCTAssertEqual(ids(all, 3), ["cpu", "used", "threads", "openFiles", "diskRead", "diskWritten", "topCPU", "topDisk", "services"], "then its words get shorter")
        XCTAssertEqual(ids(all, 4), ["cpu", "used", "threads", "openFiles", "diskRead", "diskWritten", "topCPU", "services"])
        XCTAssertEqual(ids(all, ProcessStatusBar.going(all.subtracting(ProcessStatusField.ofTheList)).count + 2), ["cpu", "used", "services"])
        XCTAssertEqual(ids([.count, .threads], 2), ["threads", "services"], "no free memory to give away first")
    }

    // MARK: look

    /// CI draws one pixel per point and rounds each text up; one point more is left.
    func testNoHeaderAndNoStatusIsCut() async throws {
        let s = try await stage()
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        s.model.frame.numbers.take(processes: 1_234)
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            func wide(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1 }
            for column in ServiceColumn.all {
                let title = ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width.rounded(.up) + 1
                XCTAssertLessThanOrEqual(title, (sz(column.width) - sz(12)).rounded(.down), "\(column.title) \(size)")
            }
            let look = PlainListLook(generation: 1, isMain: true)
            for (column, text) in [("start", "Always kept running"), ("status", "Not loaded"), ("status", "Restarting"), ("type", "Daemon (all)"), ("type", "App in the background"), ("start", "Needs your approval"), ("pid", "99999")] {
                let width = ServiceColumn.all.first { $0.id == column }?.width ?? 0
                XCTAssertLessThanOrEqual(wide(text, look.digits) + 4, sz(width) - 2 * look.gap, "\(text) \(size)")     // a label has 2 points at each side
            }
            let font = NSFont.monospacedDigitSystemFont(ofSize: sz(11), weight: .regular)
            func row(_ less: Int) -> CGFloat {
                (ProcessStatusBar.fields(s.model.frame.numbers, s.live, less: less).map(\.text) + ["Every 0.5 s"]).map { wide($0, font) + 2 * sz(7) + 1 }.reduce(0, +)
            }
            XCTAssertLessThanOrEqual(row(3), 560 * CGFloat(size), "the smallest window, \(size)")
            XCTAssertLessThanOrEqual(row(0), 980 * CGFloat(size), "the usual window, \(size)")
        }
        let many = ServiceTotals(others: 1_412, othersRunning: 1_118, apples: 1_380)
        XCTAssertEqual((0..<3).map { many.text(hidesApple: true, length: $0) }, ["\(1_412.formatted()) services, \(1_118.formatted()) running, \(1_380.formatted()) of Apple hidden",
                                                                                "\(1_412.formatted()) services, \(1_118.formatted()) running", "\(1_412.formatted()) services"])
    }

    func testTheWholeViewAtTheSmallestSizeWithAndWithoutReduceMotion() async throws {
        for still in [false, true] {
            let s = try await stage(NSSize(width: 560, height: 360))
            let host = NSHostingView(rootView: ProcessInspectorView(model: s.model).environment(\._accessibilityReduceMotion, still))
            s.window.contentView = host
            await s.settle()
            let table = try XCTUnwrap(s.table), clip = try XCTUnwrap(table.enclosingScrollView)
            XCTAssertEqual(clip.frame.height, 360 - sz(22 + 26 + 23 + 20), accuracy: 3)
            XCTAssertEqual(table.headerView?.frame.height, ProcessTableLook(generation: 1).headerHeight)
            XCTAssertEqual(table.numberOfRows, 3)
            XCTAssertEqual(s.views(ProcessStripView.self).count, 3)
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR: the tab beside Processes, from one run.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3148"), cacheDir: tempDir("3148-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        func fill(_ feed: ServiceFeed) throws {
            let kinds: [[String: Any]] = [["KeepAlive": true], ["RunAtLoad": true], ["StartInterval": 3_600], ["MachServices": ["com.example.port": true]], ["WatchPaths": ["/tmp"]], ["Disabled": true]]
            var loaded: [LaunchDomain: [LaunchLoaded]] = [.user: [], .system: []]
            for (n, name) in ["backup", "calendar.helper", "cloud.sync", "colour.picker", "database", "fonts.updater", "keyboard.agent", "license.check", "mail.watcher", "network.monitor",
                              "photos.import", "printer.queue", "screen.recorder", "tunnel", "updater", "vm.bridge"].enumerated() {
                let label = "com.example.\(name)", place = [LaunchFolder.Place.own, .agents, .daemons][n % 3], app = name.prefix(1).uppercased() + name.dropFirst().prefix { $0 != "." }
                try feed.put(label, place, kinds[n % 6].merging(["Program": n % 5 == 2 ? "/bin/ls" : n == 9 ? "/Applications/Nowhere.app/Contents/MacOS/nowhere" : "/usr/bin/true", "ProgramArguments": [String(app)]]) { $1 })
                if n % 6 != 5 { loaded[place.domain]?.append(LaunchLoaded(label: label, pid: n % 6 < 2 ? Int32(300 + n * 57) : nil, status: 0)) }
            }
            for n in 0..<24 {
                let place = n % 2 == 0 ? LaunchFolder.Place.appleAgents : .appleDaemons
                try feed.put("com.apple.made-up.\(n)", place, kinds[n % 6])
                if n % 6 != 5 { loaded[place.domain]?.append(LaunchLoaded(label: "com.apple.made-up.\(n)", pid: n % 3 == 0 ? Int32(90 + n) : nil, status: 0)) }
            }
            feed.loaded = loaded
        }
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            for size in [NSSize(width: 980, height: 480), NSSize(width: 560, height: 360)] where theme == "dark" || size.width > 600 {
                let s = try await stage(size, fill: fill), page = try XCTUnwrap(s.window.contentView)
                s.live.signers.store = LaunchSignerStore { $0.hasSuffix("/ls") ? .notSigned : .developer(name: "Example Ltd (EXAMPLE123)", team: "EXAMPLE123") }     // #3236
                s.live.ask(isFull: true)
                await eventually("signers") { s.list.visible.contains { $0.cells.last?.text == "Not signed" } }
                page.appearance = NSApp?.appearance
                func save(_ kind: String) async throws {
                    await s.settle()
                    let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width) * 2, pixelsHigh: Int(page.bounds.height) * 2, bitsPerSample: 8,
                                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    picture.size = page.bounds.size
                    page.cacheDisplay(in: page.bounds, to: picture)
                    try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("look-\(theme)-\(kind).png"))
                }
                s.table?.selectRowIndexes([2], byExtendingSelection: false)
                try await save(size.width > 600 ? "services" : "services-small")
                guard size.width > 600 else { continue }
                if theme == "dark" {
                    s.list.filter = "running"
                    try await save("services-filter")
                    s.list.filter = ""
                    s.list.turn(ServiceOption.hideApple.rawValue)
                    try await save("services-apple")
                }
                await s.open(.processes)
                s.views(ProcessNSTableView.self).first?.selectRowIndexes([1], byExtendingSelection: false)
                try await save("processes")
            }
        }
    }
}
