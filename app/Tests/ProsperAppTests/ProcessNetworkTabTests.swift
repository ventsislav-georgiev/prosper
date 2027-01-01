import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3374: made-up connections. A reading can be held, and the waits end by hand.
final class FlowFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var _isOpen = false, _holdsNames = false, _names: [@Sendable () -> Void] = []
    private var _flows: [RawFlow] = [], _isCounted = true, _isOver = false, _reads = 0, _held = false, _waits = 0, _going = 0, _ended: Set<Int32> = [], _asked: [String] = [], _called: [Int32: String] = [:]
    var flows: [RawFlow] { get { lock.withLock { _flows } } set { lock.withLock { _flows = newValue } } }
    var isCounted: Bool { get { lock.withLock { _isCounted } } set { lock.withLock { _isCounted = newValue } } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var ended: Set<Int32> { get { lock.withLock { _ended } } set { lock.withLock { _ended = newValue } } }
    /// Names of programs other than the two usual ones.
    var called: [Int32: String] { get { lock.withLock { _called } } set { lock.withLock { _called = newValue } } }
    /// The time of the marks.
    var isOver: Bool { get { lock.withLock { _isOver } } set { lock.withLock { _isOver = newValue } } }
    var reads: Int { lock.withLock { _reads } }
    /// #3389: something of macOS stays open since the last reading.
    var isOpen: Bool { lock.withLock { _isOpen } }
    /// The names do not come before `tellNames`.
    var holdsNames: Bool { get { lock.withLock { _holdsNames } } set { lock.withLock { _holdsNames = newValue } } }
    func tellNames() { for one in lock.withLock({ let all = _names; _names = []; return all }) { one() } }
    var waits: Int { lock.withLock { _waits } }
    /// The addresses whose names were asked for.
    var asked: [String] { lock.withLock { _asked } }
    func go() { lock.withLock { _going += 1 } }

    var source: FlowSource {
        FlowSource(counted: {
            while self.held { usleep(2_000) }
            self.lock.withLock { self._isOpen = true }
            return self.isCounted ? self.flows : nil
        }, opened: { self.flows.map { var one = $0; one.key = "f " + one.key; return one } }, program: { pid in
            self.ended.contains(pid) ? nil : FlowProgram(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), name: self.called[pid] ?? ["", "syncer", "browser"][Int(pid) % 3], path: "/usr/bin/true")
        }, now: { Double(self.lock.withLock { self._reads += 1; return self._reads }) }, leave: { self.lock.withLock { self._isOpen = false } })
    }
    var names: FlowNames {
        FlowNames { address, _, done in
            self.lock.withLock { self._asked.append(address.text) }
            let tell: @Sendable () -> Void = { done(address.text.hasSuffix(".4") ? "api.example.com" : nil) }
            if self.holdsNames { self.lock.withLock { self._names.append(tell) } } else { tell() }
        }
    }
    func wait(_ time: Duration) async throws {
        lock.withLock { _waits += 1 }
        while !lock.withLock({ if _going > 0 { _going -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
    }

    static func flow(_ pid: Int32, _ key: String, _ tcp: ProcessSocket.TCP?, port: UInt16, to remote: (String, UInt16)? = nil, _ bytes: (UInt64, UInt64) = (0, 0)) -> RawFlow {
        var socket = ProcessSocket(family: .ipv4, kind: tcp == nil ? .udp : .tcp, local: .init(host: remote == nil ? "0.0.0.0" : "192.0.2.10", port: port, isAny: remote == nil), remote: remote.map { .init(host: $0.0, port: $0.1) })
        socket.tcp = tcp
        return RawFlow(pid: pid, socket: socket, received: bytes.0, sent: bytes.1, key: key)
    }
    /// 1 is "syncer", 2 is "browser".
    func fill() {
        flows = [Self.flow(1, "a", .established, port: 50_001, to: ("198.51.100.4", 443), (2_048, 100)), Self.flow(1, "b", .listen, port: 8_080), Self.flow(1, "c", .timeWait, port: 50_002, to: ("198.51.100.5", 80)),
                 Self.flow(2, "d", .established, port: 50_003, to: ("127.0.0.1", 8_080), (10, 9_000_000)), Self.flow(2, "e", nil, port: 5_353)]
    }
}

@MainActor
final class ProcessNetworkTabTests: XCTestCase {
    @MainActor final class Stage {
        let feed = FlowFeed(), processes: ProcessFeed, w = ProcessInspectorWindow(), window: NSWindow, model: ProcessInspectorModel
        var covered = false, opened: [String] = []
        var live: ProcessNetworkLive { model.frame.network }
        var list: PlainList { live.list }
        var table: PlainListTable? { views(PlainListTable.self).first }

        init(size: NSSize, tab: ProcessTab, paused: Bool) throws {
            let processes = ProcessFeed([fakeProcess(1, name: "syncer"), fakeProcess(2, name: "browser")]), feed = feed
            self.processes = processes
            feed.fill()
            w.present = { _ in }
            w.rememberFrame = { $0.setContentSize(size) }
            w.makeModel = {
                let model = processes.model(coloursOff: [])
                model.frame.network.reader = FlowReader(feed.source)
                model.frame.network.names = feed.names
                model.frame.network.services = ProcessServices { Data("https 443/tcp\nhttp 80/tcp\n".utf8) }
                model.frame.network.pause = { try await feed.wait($0) }
                model.frame.network.use(highlighting: { _ in while !feed.isOver { try await Task.sleep(for: .milliseconds(2)) } })
                model.frame.change { $0.tab = tab.name }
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
            model.frame.openNet = { [unowned self] tool, whom in opened.append("\(tool.title) \(whom.used.text)"); return tool == .trace ? "too many windows" : nil }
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
        func texts(_ column: NetworkColumn) -> [String?] { list.visible.map { row in list.places[column.rawValue].flatMap(row.cell)?.text } }
        var ports: [String?] { texts(.localPort) }
        var notes: [String] { model.frame.services.actions.notes.map(\.text) }
        /// The next reading, and its rows.
        func next() async {
            let before = feed.reads
            await eventually("a wait") { !self.live.isReading }
            feed.go()
            await eventually("the next reading") { self.feed.reads > before && !self.live.isReading }
        }
        func menu(_ port: String) throws -> NSMenu {
            let table = try XCTUnwrap(table), row = try XCTUnwrap(ports.firstIndex(of: port))
            return try XCTUnwrap(table.onMenu?(row, 0))
        }
        func run(_ title: String, _ menu: NSMenu) throws {
            let item = try XCTUnwrap(menu.items.first { $0.title == title } as? ProcessMenuItem, title)
            item.press()
        }
    }

    private func stage(_ size: NSSize = NSSize(width: 980, height: 420), tab: ProcessTab = .network, paused: Bool = false) async throws -> Stage {
        let s = try Stage(size: size, tab: tab, paused: paused)
        addTeardownBlock { @MainActor in s.feed.held = false; s.w.window?.close() }
        await eventually("processes") { s.processes.reads == 1 }
        if tab.name == ProcessTab.network.name, !paused { await eventually("connections") { s.feed.waits == 1 } }
        await s.settle()
        return s
    }

    func testTheListAndItsWords() async throws {
        let s = try await stage()
        XCTAssertEqual(ProcessTab.all.map(\.name), ["Processes", "Services", "Network", "Disk"])
        XCTAssertEqual(s.texts(.name), ["browser", "browser", "syncer", "syncer", "syncer"])
        XCTAssertEqual(s.table?.numberOfRows, 5)
        s.list.set(sort: .init(column: NetworkColumn.localPort.rawValue, ascending: true))
        XCTAssertEqual(s.ports, ["5353", "8080", "50001", "50002", "50003"])
        XCTAssertEqual(s.texts(.pid), ["2", "1", "1", "1", "2"])
        XCTAssertEqual(s.texts(.protocol), ["UDP", "TCP", "TCP", "TCP", "TCP"])
        XCTAssertEqual(s.texts(.remote), ["", "", "198.51.100.4", "198.51.100.5", "127.0.0.1"])
        XCTAssertEqual(s.texts(.remotePort), ["", "", "443", "80", "8080"])
        XCTAssertEqual(s.texts(.remoteService), ["", "", "https", "http", ""])
        XCTAssertEqual(s.texts(.state), ["", "Listen", "Established", "Time wait", "Established"])
        XCTAssertEqual(s.texts(.received).last, StatsFormat.bytes(10))
        XCTAssertEqual(s.texts(.sent).last, StatsFormat.bytes(9_000_000))
        XCTAssertEqual(s.texts(.bytes)[2], StatsFormat.bytes(2_148))
        XCTAssertEqual(Set(s.texts(.receiveRate)), [ProcessCellContent.dash], "one reading has no rate")
        XCTAssertTrue(s.texts(.firstSeen).allSatisfy { $0?.hasPrefix("before ") == true })
        XCTAssertEqual(s.list.visible.first?.spoken, "browser, UDP, local 0.0.0.0 port 5353")
        XCTAssertTrue(NetworkColumn.all.allSatisfy { !$0.hint.isEmpty })

        s.feed.flows[0].received = 4_048
        await s.next()
        XCTAssertEqual(s.texts(.receiveRate)[2], StatsFormat.rateMenu(2_000))
        XCTAssertEqual(s.texts(.sendRate)[2], "", "nothing was sent")
        XCTAssertEqual(s.texts(.rate)[2], StatsFormat.rateMenu(2_000))
        s.list.filter = "syncer 443"
        XCTAssertEqual(s.ports, ["50001"])
        XCTAssertEqual(s.list.count, "1 of 5")
    }

    func testItReadsOnlyWhileItIsSeen() async throws {
        let s = try await stage(tab: .processes)
        XCTAssertTrue(s.feed.reads == 0 && s.feed.waits == 0, "another tab is open")
        s.model.frame.change { $0.tab = ProcessTab.network.name }
        await eventually("opened") { s.feed.waits == 1 }
        XCTAssertEqual(s.feed.reads, 1)
        await s.next()
        XCTAssertEqual(s.feed.reads, 2)

        XCTAssertTrue(s.feed.isOpen, "between two readings")
        s.covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await eventually("covered") { !s.live.isSeen && !s.feed.isOpen }
        ProcessCommand.refresh.run(in: s.model)
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(s.feed.reads, 2, "covered")
        s.covered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await eventually("seen again") { s.feed.reads == 3 && !s.live.isReading }
        XCTAssertTrue(s.feed.isOpen)
        XCTAssertEqual(Set(s.texts(.receiveRate)), [ProcessCellContent.dash], "no rate over the time between")

        s.model.togglePause()
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(s.feed.reads == 3 && !s.feed.isOpen, "paused")
        ProcessCommand.refresh.run(in: s.model)
        await eventually("asked for") { s.feed.reads == 4 && !s.live.isReading }
        XCTAssertFalse(s.feed.isOpen, "once, and nothing stays open")

        let live = s.live
        s.feed.held = true
        live.ask()
        s.w.window?.close()
        s.feed.held = false
        for _ in 0..<10 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(live.list.rows.isEmpty && live.reader == nil && live.names == nil && live.list.main == nil, "closed during a reading")
        await eventually("nothing stays open") { s.feed.reads == 5 && !s.feed.isOpen }
    }

    func testAnotherTabClosesWhatStaysOpen() async throws {
        let s = try await stage()
        XCTAssertTrue(s.feed.isOpen)
        s.model.frame.change { $0.tab = ProcessTab.processes.name }
        XCTAssertFalse(s.feed.isOpen)
        s.model.frame.change { $0.tab = ProcessTab.network.name }
        await eventually("open again") { s.feed.reads == 2 && !s.live.isReading && s.feed.isOpen }

        s.feed.held = true
        s.live.ask()
        s.model.frame.change { $0.tab = ProcessTab.processes.name }
        s.feed.held = false
        await eventually("left during a reading") { s.feed.reads == 3 && !s.live.isReading }
        XCTAssertFalse(s.feed.isOpen)
    }

    func testNamesThatHadNotComeWhenItWasLeft() async throws {
        let s = try await stage()
        s.model.togglePause()
        s.feed.holdsNames = true
        ProcessCommand.network(.names).run(in: s.model)
        ProcessCommand.refresh.run(in: s.model)
        await eventually("asked") { s.feed.reads == 2 && !s.live.isReading && s.texts(.host).contains("\u{2026}") }
        s.model.frame.change { $0.tab = ProcessTab.processes.name }
        s.feed.tellNames()               // too late: nobody looks
        s.feed.holdsNames = false
        s.model.frame.change { $0.tab = ProcessTab.network.name }
        await eventually("named") { s.texts(.host).contains("api.example.com") && !s.texts(.host).contains("\u{2026}") }
        XCTAssertEqual(s.feed.reads, 2, "the names alone: it is paused")
    }

    /// #3389: a reading that got no bytes in time comes from the open files, which have other ids.
    func testASlowReadingKeepsTheSelectionAndFirstSeen() async throws {
        let s = try await stage(), place = try XCTUnwrap(s.ports.firstIndex(of: "50001"))
        s.table?.selectRowIndexes([place], byExtendingSelection: false)
        await eventually("selected") { s.list.selection.count == 1 }
        let chosen = s.list.selection
        for isCounted in [false, true] {
            s.feed.isCounted = isCounted
            await s.next()
            await s.settle()
            XCTAssertEqual(s.live.totals.isCounted, isCounted)
            XCTAssertEqual(s.list.selection, chosen)
            XCTAssertEqual(s.list.visible.first { chosen.contains($0.id) }.flatMap { row in s.list.places[NetworkColumn.remotePort.rawValue].flatMap(row.cell)?.text }, "443")
            XCTAssertTrue(s.list.visible.count == 5 && s.list.visible.allSatisfy { $0.mark == nil }, "none is new and none has ended")
            XCTAssertTrue(s.texts(.firstSeen).allSatisfy { $0?.hasPrefix("before ") == true })
            XCTAssertEqual(s.texts(.received).contains(ProcessCellContent.dash), !isCounted, "the bytes are unknown then")
        }
    }

    func testPausedFromTheStart() async throws {
        let s = try await stage(paused: true)
        XCTAssertTrue(s.feed.reads == 0 && s.live.state == .paused)
        XCTAssertTrue(s.live.instead?.hasPrefix("Paused.") == true)
        ProcessCommand.refresh.run(in: s.model)
        await eventually("once") { s.list.rows.count == 5 && !s.live.isReading }
        XCTAssertTrue(s.feed.reads == 1 && s.feed.waits == 0)
    }

    func testTheChoicesOfTheViewMenu() async throws {
        let s = try await stage()
        let view = try XCTUnwrap(ProcessMenu.all.first { $0.name == "View" })
        func titles() -> [String] { view.entries(in: s.model).prefix(3).compactMap { if case .command(let one) = $0 { one.look(in: s.model).title } else { nil } } }
        XCTAssertEqual(titles(), ["Hide Waiting Connections", "Group by Process", "Look Up Names of Remote Hosts"])
        XCTAssertEqual(NetworkOption.allCases.map { ProcessCommand.network($0).look(in: s.model).isOn }, [false, false, false], "all off at first")

        ProcessCommand.network(.hideWaiting).run(in: s.model)
        XCTAssertEqual(Set(s.ports), ["5353", "8080", "50001", "50003"], "the one that listens stays")
        XCTAssertEqual(s.list.counts.unnamed, 1)
        ProcessCommand.network(.hideWaiting).run(in: s.model)

        s.list.set(sort: .init(column: NetworkColumn.sent.rawValue, ascending: true))
        XCTAssertEqual(s.ports.last, "50003")
        ProcessCommand.network(.group).run(in: s.model)
        XCTAssertEqual(s.texts(.name), ["browser", "browser", "syncer", "syncer", "syncer"])
        XCTAssertEqual(Array(s.ports.prefix(2)), ["5353", "50003"], "by the bytes inside the program")
        s.list.set(sort: .init(column: NetworkColumn.name.rawValue, ascending: false))
        XCTAssertEqual(s.texts(.name).first, "syncer", "the click on the title turns the groups")
        XCTAssertEqual(PlainListLayout(stored: s.list.layout.kept).turned, ["group"], "it is kept")
        XCTAssertFalse(ProcessCommand.end.look(in: s.model).isEnabled, "nothing acts on the hidden tab")
        s.model.frame.change { $0.tab = ProcessTab.services.name }
        XCTAssertFalse(titles().contains("Group by Process"))
    }

    func testNoNameIsLookedUpUntilItIsChosen() async throws {
        let s = try await stage()
        XCTAssertFalse(s.list.shownColumns.contains { $0.id == NetworkColumn.host.rawValue })
        s.list.toggle(NetworkColumn.host.rawValue)
        await s.next()
        XCTAssertEqual(s.feed.asked, [], "the column alone asks nobody")
        s.list.toggle(NetworkColumn.host.rawValue)

        ProcessCommand.network(.names).run(in: s.model)
        XCTAssertTrue(s.list.shownColumns.contains { $0.id == NetworkColumn.host.rawValue }, "its column comes with it")
        await eventually("named") { s.texts(.host).contains("api.example.com") && s.texts(.host).contains(ProcessCellContent.dash) }
        await s.next()
        XCTAssertEqual(s.feed.asked.sorted(), ["198.51.100.4", "198.51.100.5"], "each once, and never this Mac itself")

        ProcessCommand.network(.names).run(in: s.model)
        await eventually("forgotten") { !s.live.isReading && !s.texts(.host).contains("api.example.com") }
        XCTAssertFalse(s.list.shownColumns.contains { $0.id == NetworkColumn.host.rawValue })
        await s.next()
        XCTAssertEqual(s.feed.asked.count, 2)
    }

    func testNewAndClosedOnesAreMarked() async throws {
        let s = try await stage()
        XCTAssertTrue(s.list.visible.allSatisfy { $0.mark == nil }, "the first reading marks nothing")
        s.feed.flows.removeAll { $0.key == "a" }
        s.feed.flows.append(FlowFeed.flow(2, "new", .synSent, port: 50_009, to: ("198.51.100.9", 443)))
        await s.next()
        let marks = Dictionary(zip(s.ports.map { $0 ?? "" }, s.list.visible.map(\.mark)), uniquingKeysWith: { a, _ in a })
        XCTAssertTrue(marks["50009"] == .some(.new) && marks["50001"] == .some(.ended) && marks["8080"] == .some(nil))
        let place = try XCTUnwrap(s.ports.firstIndex(of: "50009"))
        XCTAssertFalse(s.texts(.firstSeen)[place]?.hasPrefix("before") ?? true)
        s.feed.isOver = true
        await eventually("gone with the time of the marks") { !s.ports.contains("50001") }
    }

    func testTheMenuOfARow() async throws {
        let s = try await stage()
        let menu = try s.menu("50001")
        XCTAssertEqual(menu.items.prefix(6).map(\.title), ["Go to Process", "Copy Remote Address", "", "Ping", "Traceroute", "Whois"])
        try s.run("Ping", menu)
        XCTAssertEqual(s.opened, ["Ping 198.51.100.4"])
        try s.run("Traceroute", menu)
        XCTAssertEqual(s.notes, ["too many windows"])
        for (port, why) in [("8080", "nobody is at the other end"), ("50003", "this Mac itself")] {
            let ping = try s.menu(port).items.first { $0.title == "Ping" }
            XCTAssertTrue(ping?.isEnabled == false && ping?.toolTip?.contains(why) == true, "\(port): \(ping?.toolTip ?? "")")
        }

        s.feed.ended = [1]
        let ended = try s.menu("50001")
        XCTAssertEqual(ended.items.first?.toolTip, "syncer (1) does not exist any more: the program has ended")
        try s.run("Go to Process", ended)
        XCTAssertEqual(s.notes, ["syncer (1) does not exist any more: the program has ended"])
        XCTAssertTrue(s.model.frame.isOnNetwork)
        s.feed.ended = []
        try s.run("Go to Process", try s.menu("50003"))
        XCTAssertTrue(s.notes.first?.hasPrefix("Go to Process: ") ?? s.model.actions.selected.contains { $0.pid == 2 }, "\(s.notes)")
    }

    func testWhatIsNotShownIsSaid() async throws {
        let s = try await stage()
        XCTAssertEqual((0..<3).map { s.live.field(length: $0).text }, ["5 connections, not those of the system and other users", "5 connections", "5 connections"])
        XCTAssertTrue(s.live.field(length: 0).tip.contains("of 2 programs") && s.live.field(length: 0).tip.contains("also of the parts of macOS that do") && s.live.field(length: 0).tip.contains("are not shown"))
        XCTAssertEqual(ProcessStatusBar.fields(s.model.frame.numbers, s.live, less: 0).last?.id, "network")
        s.feed.isCounted = false
        await s.next()
        XCTAssertEqual((0..<3).map { s.live.field(length: $0).text }, ["5 connections, bytes not known, not those of the system and other users", "5 connections, bytes not known", "5 connections"])
        XCTAssertEqual(Set(s.texts(.received) + s.texts(.sendRate)), [ProcessCellContent.dash])
        s.feed.flows = []
        await s.next()
        XCTAssertEqual(s.live.instead, "There are no network connections to display.")
    }

    // MARK: look

    /// CI draws one pixel per point and rounds each text up; one point more is left.
    func testNoHeaderAndNoCellIsCut() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            func wide(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1 }
            for column in NetworkColumn.all {
                let title = ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width.rounded(.up) + 1
                XCTAssertLessThanOrEqual(title, (sz(column.width) - sz(12)).rounded(.down), "\(column.title) \(size)")
            }
            let look = PlainListLook(generation: 1, isMain: true)
            for (column, text) in [(NetworkColumn.pid, "99999"), (.protocol, "TCP6"), (.local, "192.168.100.100"), (.remote, "192.168.100.100"), (.localPort, "65535"), (.remotePort, "65535"), (.state, "SYN received"), (.state, "Established"),
                                   (.received, "1023.9 MB"), (.sent, "1023.9 MB"), (.receiveRate, "999.9 MB/s"), (.sendRate, "999.9 MB/s"), (.rate, "999.9 MB/s"), (.bytes, "1023.9 MB"), (.firstSeen, "before 12:59:59 PM")] {
                let width = NetworkColumn.all.first { $0.id == column.rawValue }?.width ?? 0
                XCTAssertLessThanOrEqual(wide(text, look.digits) + 4, sz(width) - 2 * look.gap, "\(column) \(text) \(size)")
            }
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR, as those of the tab Services.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3374"), cacheDir: tempDir("3374-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        let states: [ProcessSocket.TCP?] = [.established, .listen, nil, .established, .timeWait, .established, .closeWait, .synSent]
        func flows(_ round: UInt64) -> [RawFlow] {
            (0..<24).map { n in
                let tcp = states[n % states.count], isAlone = n % 8 == 1 || n % 16 == 2, bytes = UInt64(n * n) * 90_000
                var one = FlowFeed.flow(Int32(300 + n / 3), "\(n)", tcp, port: UInt16(isAlone ? 8_000 + n : 51_000 + n * 7), to: isAlone ? nil : ("198.51.100.\(n + 1)", n % 3 == 0 ? 80 : 443),
                                        (bytes + round * UInt64(n % 4) * 700_000, bytes / 7 + round * UInt64(n % 5) * 3_000))
                if n % 6 == 5 {
                    one.socket.local = .init(host: "2001:db8:85a3:8d3:1319:8a2e:370:7348", port: 51_900)
                    one.socket.remote = .init(host: "2001:db8:1f70:999:de8:7648:6e8:\(n)", port: 443)
                }
                return one
            }
        }
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            for size in [NSSize(width: 1_500, height: 520), NSSize(width: 980, height: 480), NSSize(width: 560, height: 360)] {
                let s = try await stage(size), page = try XCTUnwrap(s.window.contentView)
                page.appearance = NSApp?.appearance
                for (n, name) in ["browser", "Calendar Helper (Renderer)", "cloud sync", "database", "mail", "music", "tunnel", "updater"].enumerated() { s.feed.called[Int32(300 + n)] = name }
                for round in 1...2 {
                    s.feed.flows = flows(UInt64(round))
                    await s.next()
                }
                func save(_ kind: String) async throws {
                    await s.settle()
                    let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width) * 2, pixelsHigh: Int(page.bounds.height) * 2, bitsPerSample: 8,
                                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    picture.size = page.bounds.size
                    page.cacheDisplay(in: page.bounds, to: picture)
                    let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                    try png.write(to: dir.appendingPathComponent("look-\(theme)-network\(kind).png"))
                }
                s.table?.selectRowIndexes([2], byExtendingSelection: false)
                try await save("-\(Int(size.width))")
                guard size.width == 1_500, theme == "dark" else { continue }
                s.feed.isOver = true
                ProcessCommand.network(.group).run(in: s.model)
                ProcessCommand.network(.hideWaiting).run(in: s.model)
                ProcessCommand.network(.names).run(in: s.model)
                await eventually("named") { s.texts(.host).contains("api.example.com") && !s.live.isReading }
                try await save("-choices")
            }
        }
    }

    func testTheWholeViewAtTheSmallestSizeWithAndWithoutReduceMotion() async throws {
        for still in [false, true] {
            let s = try await stage(NSSize(width: 560, height: 360))
            s.window.contentView = NSHostingView(rootView: ProcessInspectorView(model: s.model).environment(\._accessibilityReduceMotion, still))
            await s.settle()
            let table = try XCTUnwrap(s.table), clip = try XCTUnwrap(table.enclosingScrollView)
            XCTAssertEqual(clip.frame.height, 360 - sz(22 + 26 + 23 + 20), accuracy: 3)
            XCTAssertEqual(table.numberOfRows, 5)
            let field = try XCTUnwrap(s.views(NSTextField.self).first { $0.isEditable })
            XCTAssertEqual(field.accessibilityLabel(), "Search connections")
            s.model.frame.change { $0.tab = ProcessTab.services.name }
            await s.settle()
            XCTAssertEqual(s.views(NSTextField.self).first { $0.isEditable }?.accessibilityLabel(), "Search services", "each tab has its own field")
        }
    }
}
