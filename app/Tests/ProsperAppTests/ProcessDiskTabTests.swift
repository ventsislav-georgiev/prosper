import AppKit
import ProsperClipboard
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3661: a made-up source: no trace, no helper, no list of real threads. The waits end by hand, and so does the time.
extension DiskDesk {
    /// Both steps, with nobody to ask.
    func beat(_ inbox: DiskInbox, began: Double?, at now: Double, isLast: Bool, _ threads: DiskThreads.Read) -> DiskRows? {
        read(inbox, began: began, threads).map { rows($0, at: now, isLast: isLast, told: nil, list: []) }
    }
}

final class DiskFeed: DiskTraceSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _tell: (@Sendable (DiskTraceEvent) -> Void)?, _starts = 0, _stops = 0, _reads = 0, _onMain = 0, _waits = 0, _going = 0, _time = 100.0, _held = false
    private var _threads: DiskThreads? = DiskFeed.threads()

    var starts: Int { lock.withLock { _starts } }
    var stops: Int { lock.withLock { _stops } }
    /// How often the thread table was asked for, and how often of these on the main thread.
    var reads: Int { lock.withLock { _reads } }
    var onMain: Int { lock.withLock { _onMain } }
    var waits: Int { lock.withLock { _waits } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var time: Double { get { lock.withLock { _time } } set { lock.withLock { _time = newValue } } }
    var threads: DiskThreads? { get { lock.withLock { _threads } } set { lock.withLock { _threads = newValue } } }

    func start(_ tell: @escaping @Sendable (DiskTraceEvent) -> Void) { lock.withLock { _starts += 1; _tell = tell } }
    func stop() { lock.withLock { _stops += 1 } }
    /// #3676: how often it was asked for the threads of all programs, and what it says then.
    private var _asked = 0, _others: OtherThreads?
    var asked: Int { lock.withLock { _asked } }
    var told: OtherThreads? { get { lock.withLock { _others } } set { lock.withLock { _others = newValue } } }
    func others() async -> OtherThreads? { lock.withLock { _asked += 1; return _others } }
    /// Also after `stop`, as a source that is late.
    var tell: @Sendable (DiskTraceEvent) -> Void { lock.withLock { _tell } ?? { _ in } }
    func send(_ lines: [String]) { tell(.bytes(Data((lines.joined(separator: "\n") + "\n").utf8))) }

    var read: DiskThreads.Read {
        {
            self.lock.withLock { self._reads += 1; if Thread.isMainThread { self._onMain += 1 } }
            while self.held { usleep(2_000) }
            return self.threads
        }
    }
    func go() { lock.withLock { _going += 1 } }
    func wait(_ time: Duration) async throws {
        // A wait that was cancelled neither counts nor takes the `go` of the next one, also when it is only now begun.
        lock.withLock { if !Task.isCancelled { _waits += 1 } }
        while !lock.withLock({ if _going > 0, !Task.isCancelled { _going -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
    }

    static func id(_ pid: Int32, start: Int = 10) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0) }
    /// 1 is "syncer" with thread 11, 2 is "browser" with 12, 3 and 4 are both "worker" with 13 and 14.
    static func threads(without gone: Set<Int32> = []) -> DiskThreads {
        let all = [(Int32(1), "syncer"), (2, "browser"), (3, "worker"), (4, "worker")].filter { !gone.contains($0.0) }
        return DiskThreads(owners: Dictionary(uniqueKeysWithValues: all.map { (UInt64($0.0) + 10, id($0.0)) }),
                           programs: Dictionary(uniqueKeysWithValues: all.map { (id($0.0), FlowProgram(id: id($0.0), name: $0.1, path: "/usr/bin/true")) }))
    }
    static func line(_ thread: Int, _ path: String = "", bytes: Int = 0x1000, writes: Bool = false, name: String = "text", device: String = "disk3s5", seconds: String = "0.000146") -> String {
        "16:18:16.462642    \(writes ? "WrData" : "RdData")[A]       D=0x0199a085  B=0x\(String(bytes, radix: 16))  /dev/\(device)  \(path)    \(seconds) W \(name).\(thread)"
    }
    /// Four rows: a file read, a file written, a path cut in front, and a disk without a path.
    static let usual = [line(11, "/Users/example/notes.txt", bytes: 4_000_000), line(12, "/Users/example/cache.db", bytes: 2_000_000, writes: true, seconds: "0.002000"),
                        line(12, "ry/long/name.bin", bytes: 1_000_000), line(13, bytes: 500_000)]
}

@MainActor
final class ProcessDiskTabTests: XCTestCase {
    @MainActor final class Stage {
        let feed = DiskFeed(), processes: ProcessFeed, w: ProcessInspectorWindow, window: NSWindow, model: ProcessInspectorModel
        var covered = false, revealed: [String] = [], allowed = 0
        var live: ProcessDiskLive { model.frame.disk }
        var list: PlainList { live.list }
        var table: PlainListTable? { views(PlainListTable.self).first }

        init(size: NSSize, tab: ProcessTab, facts: ProcessHelperSwitch) throws {
            w = ProcessInspectorWindow(details: ProcessDetailWindows(allFacts: facts))
            let processes = ProcessFeed([fakeProcess(1, name: "syncer"), fakeProcess(2, name: "browser"), fakeProcess(3, start: 99, name: "worker")]), feed = feed
            self.processes = processes
            let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { $0 == 3 ? 99_000_000 : 10_000_000 },
                                         suspendRefusal: { _ in nil }, setSuspended: { _, _, _ in XCTFail("a signal"); return "a test" }, isSuspended: { _ in nil }, list: { nil })
            w.present = { _ in }
            w.rememberFrame = { $0.setContentSize(size) }
            w.makeModel = {
                let model = processes.model(signals: signals)
                model.frame.tabs = ProcessTab.tabs(hasDisk: true)
                model.frame.disk.feed = (feed, feed.read)
                model.frame.disk.clock = { feed.time }
                model.frame.disk.pause = { try await feed.wait($0) }
                model.frame.change { $0.tab = tab.name }
                return model
            }
            w.extLive = true
            var isCovered: () -> Bool = { false }
            w.isCovered = { _ in isCovered() }
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
            isCovered = { [unowned self] in covered }
            live.reveal = { [unowned self] in revealed.append($0.path) }
            live.allow = { [unowned self] in allowed += 1 }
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
        func texts(_ column: DiskColumn) -> [String] { list.visible.map { row in list.places[column.rawValue].flatMap(row.cell)?.text ?? "nil" } }
        func row(_ place: String) throws -> PlainListRow { try XCTUnwrap(list.visible.first { $0.cells[2].text == place }, place) }
        var notes: [String] { model.frame.services.actions.notes.map(\.text) }
        /// The next batch, two seconds later.
        func next(_ lines: [String] = []) async {
            let before = feed.reads
            await eventually("a wait") { !self.live.isReading }
            if !lines.isEmpty { feed.send(lines) }
            feed.time += 2
            feed.go()
            await eventually("the next batch") { self.feed.reads == before + 1 && !self.live.isReading }
        }
        func cover(_ new: Bool) {
            covered = new
            model.isCovered = new
        }
        func menu(_ place: Int) throws -> NSMenu? { try XCTUnwrap(table).onMenu?(place, 0) }
        func item(_ title: String, _ place: String) throws -> ProcessMenuItem {
            let n = try XCTUnwrap(list.visible.firstIndex { $0.cells[2].text == place }, place)
            return try XCTUnwrap(menu(n)?.items.first { $0.title == title } as? ProcessMenuItem, title)
        }
    }

    private func stage(_ size: NSSize = NSSize(width: 980, height: 420), tab: ProcessTab = .disk, facts: ProcessHelperSwitch = ProcessHelperSwitch()) async throws -> Stage {
        let s = try Stage(size: size, tab: tab, facts: facts)
        addTeardownBlock { @MainActor in s.feed.held = false; s.w.window?.close() }
        await eventually("processes") { s.processes.reads == 1 }
        await s.settle()
        return s
    }
    /// Without a window.
    private func rows(_ lines: [String], _ threads: DiskThreads? = DiskFeed.threads(), then: [(Double, DiskThreads?)] = []) -> DiskRows? {
        let desk = DiskDesk(), inbox = DiskInbox {}
        inbox.tell(.bytes(Data((lines.joined(separator: "\n") + "\n").utf8)))
        var made = desk.beat(inbox, began: 0, at: 2, isLast: false) { threads }
        for (time, threads) in then { made = desk.beat(inbox, began: nil, at: time, isLast: false) { threads } }
        return made
    }
    private func text(_ row: PlainListRow?, _ column: DiskColumn) -> String? { DiskColumn.allCases.firstIndex(of: column).flatMap { row?.cell($0) }?.text }

    // MARK: whether it is there

    func testTheAppHasTheTabAndWithoutASourceThereIsNone() async throws {
        XCTAssertTrue(ProcessDiskLive.feedOfApp != nil)
        XCTAssertEqual(ProcessTab.all.map(\.name), ["Processes", "Services", "Network", "Disk"])
        XCTAssertEqual(ProcessTab.tabs(hasDisk: false).map(\.name), ["Processes", "Services", "Network"])
        let frame = ProcessFrame()
        frame.change { $0.tab = "Disk" }
        XCTAssertTrue(frame.isOnDisk, "the kept tab opens")
        frame.tabs = ProcessTab.tabs(hasDisk: false)
        XCTAssertEqual(frame.tab.name, "Processes", "a name that was kept opens nothing")
        XCTAssertFalse(frame.isOnDisk)
        XCTAssertTrue(frame.disk.feed == nil)
    }

    // MARK: when it works

    func testItWorksOnlyWhileItIsSeen() async throws {
        let s = try await stage(tab: .processes)
        func counts() -> [Int] { [s.feed.starts, s.feed.stops, s.feed.reads, s.feed.waits] }
        XCTAssertEqual(counts(), [0, 0, 0, 0], "another tab is open")
        s.model.frame.change { $0.tab = ProcessTab.disk.name }
        await eventually("opened") { s.feed.waits == 1 }
        XCTAssertEqual(counts(), [1, 0, 0, 1])
        await s.next(DiskFeed.usual)
        await eventually("waits again") { s.feed.waits == 2 }
        XCTAssertEqual(counts(), [1, 0, 1, 2])
        // Another tab; then a covered or minimised window; then a locked screen.
        let ways: [(Bool) -> Void] = [{ isOn in s.model.frame.change { $0.tab = isOn ? ProcessTab.disk.name : ProcessTab.services.name } }, { s.cover(!$0) }, { s.live.isScreenHidden = !$0 }, { _ in s.model.togglePause() }]
        for (n, show) in ways.enumerated() {
            let waits = s.feed.waits
            show(false)
            XCTAssertEqual([s.feed.starts, s.feed.stops], [n + 1, n + 1], "way \(n)")
            s.feed.send(DiskFeed.usual)         // late: nobody takes it
            s.feed.time += 50
            await s.settle()
            XCTAssertEqual([s.feed.reads, s.feed.waits], [1, waits], "hidden, way \(n): no thread table and no timer")
            show(true)
            XCTAssertEqual([s.feed.starts, s.feed.stops], [n + 2, n + 1], "way \(n)")
            await eventually("a wait") { s.feed.waits == waits + 1 }
        }
        XCTAssertEqual(s.feed.onMain, 0)
        XCTAssertEqual(s.list.visible.count, 4, "the rows stay")
        s.w.window?.close()
        XCTAssertEqual([s.feed.starts, s.feed.stops], [5, 5])
    }

    func testABatchThatIsUnderWayWhenItIsHidden() async throws {
        let s = try await stage()
        s.feed.held = true
        s.feed.send(DiskFeed.usual)
        s.feed.time += 2
        s.feed.go()
        await eventually("it reads") { s.feed.reads == 1 }
        s.cover(true)
        s.cover(false)
        s.feed.held = false
        await eventually("over") { !s.live.isReading }
        XCTAssertEqual([s.feed.starts, s.feed.stops, s.feed.reads], [2, 1, 1])
        XCTAssertEqual(s.list.visible.count, 0, "it is of the run before")
        await s.next()
        XCTAssertEqual(s.list.visible.count, 4, "and not lost")
    }

    /// The thread table is not read for a run that nobody looks at any more.
    func testAClosedRunReadsNothing() {
        let desk = DiskDesk(), inbox = DiskInbox { XCTFail("it has not ended") }, feed = DiskFeed()
        inbox.tell(.bytes(Data("x\n".utf8)))
        inbox.close()
        XCTAssertTrue(desk.beat(inbox, began: 0, at: 1, isLast: false, feed.read) == nil)
        XCTAssertEqual(feed.reads, 0)
        inbox.tell(.end(.ended))
        XCTAssertTrue(inbox.end == nil)
    }

    func testTheAveragesGoOnAfterAPause() async throws {
        let s = try await stage()
        await s.next([DiskFeed.line(11, "/f", bytes: 8_000_000)])
        XCTAssertEqual(s.texts(.averageRead), [StatsFormat.rateMenu(4_000_000)])
        s.cover(true)
        s.feed.time += 1_000
        s.cover(false)
        await s.next()
        XCTAssertEqual(s.texts(.averageRead), [StatsFormat.rateMenu(2_000_000)], "8 MB in the four seconds it was shown")
        XCTAssertEqual(s.texts(.read), [StatsFormat.bytes(8_000_000)])
        XCTAssertEqual(s.texts(.readRate), [""], "nothing in the last two")
    }

    // MARK: states

    func testWhatIsSaidInEachState() async throws {
        let s = try await stage()
        XCTAssertEqual(s.live.instead, "Reading what the disks do\u{2026}")
        await s.next()
        XCTAssertEqual(s.live.instead, "macOS has told of nothing read or written yet.")
        XCTAssertEqual(s.live.field(length: 0).tip, "macOS has told of nothing read or written yet. \(ProcessDiskLive.about)")
        XCTAssertTrue(s.live.button == nil)
        for (n, (end, sentence, title)) in [(DiskTraceEnd.busy, "Another program uses the disk trace of macOS. Only one can at a time.", "Try Again"),
                                            (.ended, "The disk trace of macOS has ended.", "Try Again"),
                                            (.notAllowed, "This needs the facts of all programs, and they are off.", "Allow\u{2026}")].enumerated() {
            s.processes.said = []
            s.feed.tell(.end(end))
            await eventually(sentence) { s.live.state == .over(end) }
            XCTAssertEqual(s.live.instead, sentence)
            XCTAssertEqual(s.live.button?.title, title)
            XCTAssertEqual([s.feed.starts, s.feed.stops], [n + 1, n + 1], "stopped once")
            XCTAssertEqual(s.processes.said, [sentence])
            let waits = s.feed.waits
            await s.settle()
            XCTAssertEqual(s.feed.waits, waits, "no timer")
            guard end != .notAllowed else { break }
            s.live.button?.run()
            XCTAssertEqual(s.feed.starts, n + 2)
            await eventually("waits") { s.feed.waits == waits + 1 }
        }
        s.live.button?.run()
        XCTAssertEqual(s.allowed, 1)
        // Shown again it asks anew, and the same answer is not spoken again.
        s.cover(true)
        s.cover(false)
        XCTAssertEqual([s.feed.starts, s.feed.stops], [4, 3])
        s.feed.tell(.end(.notAllowed))
        await eventually("the same") { s.live.state == .over(.notAllowed) }
        XCTAssertEqual(s.processes.said.count, 1)
        s.model.togglePause()
        XCTAssertEqual(s.live.instead, "Paused. Nothing is read from the disk trace.")
        XCTAssertEqual([s.feed.starts, s.feed.stops], [4, 4])
    }

    /// #3666: turned on in the panel: the tab tries again by itself.
    func testItTriesAgainWhenTheFactsAreOn() async throws {
        let rig = SwitchRig()
        await rig.live()
        let s = try await stage(facts: rig.model)
        s.feed.tell(.end(.notAllowed))
        await eventually("refused") { s.live.state == .over(.notAllowed) && !s.live.isReading }
        rig.model.turnOn()
        await rig.reaches(.on(nil))
        await eventually("a new run") { s.feed.starts == 2 }
        XCTAssertEqual(s.live.state, .late)
        // An end for another reason waits for the person.
        s.feed.tell(.end(.busy))
        await eventually("busy") { s.live.state == .over(.busy) && !s.live.isReading }
        rig.model.turnOff()
        await rig.reaches(.off(nil))
        rig.model.turnOn()
        await rig.reaches(.on(nil))
        await s.settle()
        XCTAssertEqual(s.feed.starts, 2)
    }

    /// What came before the end is shown, and nothing has a rate then.
    func testAnEndWithRows() async throws {
        let s = try await stage()
        s.feed.send(DiskFeed.usual)
        s.feed.tell(.end(.ended))
        await eventually("ended") { s.live.state == .over(.ended) && s.list.visible.count == 4 }
        XCTAssertEqual(Set(s.texts(.rate)), [ProcessCellContent.dash])
        XCTAssertEqual(s.live.button?.title, "Try Again")
        s.feed.send(DiskFeed.usual)             // after its end
        s.live.renew()
        await s.next()
        XCTAssertEqual(s.list.visible.count, 4)
        XCTAssertNil(s.live.instead)
        XCTAssertEqual(s.texts(.operations), ["1", "1", "1", "1"])
    }

    func testTheMissedLineIsThereOnlyWhenSomethingWasMissed() async throws {
        let s = try await stage()
        await s.next(DiskFeed.usual)
        XCTAssertFalse(s.live.hasMissed)
        let whole = try XCTUnwrap(s.table?.enclosingScrollView?.frame.height)
        // The half of a line that stood there when the tab was hidden is no loss.
        s.feed.tell(.bytes(Data("16:18:16.46".utf8)))
        await s.next()
        s.cover(true)
        s.cover(false)
        await s.next(DiskFeed.usual)
        XCTAssertFalse(s.live.hasMissed)
        s.feed.tell(.lost(3))
        await s.next()
        XCTAssertTrue(s.live.hasMissed)
        await s.settle()
        XCTAssertLessThan(try XCTUnwrap(s.table?.enclosingScrollView?.frame.height), whole, "a line below the list")
        XCTAssertEqual(ProcessDiskLive.missed, "Some activity was missed, so these sums are too small.")
        XCTAssertEqual(rows(["not a line of it"])?.hasMissed, true, "not understood")
    }

    func testMoreThanItHoldsIsALossAndNotMemory() {
        let inbox = DiskInbox {}
        let piece = Data(count: DiskInbox.most / 2)
        for _ in 0..<3 { inbox.tell(.bytes(piece)) }
        inbox.tell(.lost(4))
        inbox.tell(.lost(.max))
        XCTAssertEqual(inbox.take(), [.bytes(piece), .bytes(piece), .lost(.max)])
        XCTAssertEqual(inbox.take(), [])
    }

    func testTheScreenIsWatched() {
        let (distributed, workspace) = (NotificationCenter(), NotificationCenter())
        var told: [Bool] = []
        var watch: DiskScreenWatch? = DiskScreenWatch(center: { $0 == .distributed ? distributed : workspace }) { told.append($0) }
        XCTAssertTrue(watch != nil)
        let names = ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"].map { Notification.Name($0) }
        for name in names { distributed.post(name: name, object: nil) }
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] { workspace.post(name: name, object: nil) }
        XCTAssertEqual(told, [false, true, false, true, false, true, false])
        watch = nil
        distributed.post(name: names[0], object: nil)
        XCTAssertEqual(told.count, 7)
    }

    // MARK: rows

    func testTheColumnsAndTheirWords() async throws {
        let s = try await stage()
        await s.next(DiskFeed.usual)
        XCTAssertEqual(s.list.shownColumns.map(\.title), ["Name", "PID", "File or disk", "Read rate", "Write rate", "Total rate", "Response time"])
        XCTAssertEqual(DiskColumn.all.filter { !$0.isUsual }.map(\.title), ["Bytes read", "Bytes written", "Average read rate", "Average write rate", "Operations", "Last seen"])
        XCTAssertEqual(s.texts(.name), ["syncer", "browser", "browser", "worker"], "the name of the thread table, and the largest rate first")
        XCTAssertEqual(s.texts(.pid), ["1", "2", "2", "3"])
        XCTAssertEqual(s.texts(.place), ["/Users/example/notes.txt", "/Users/example/cache.db", "ry/long/name.bin", "disk3s5"])
        XCTAssertEqual(s.texts(.readRate), [StatsFormat.rateMenu(2_000_000), "", StatsFormat.rateMenu(500_000), StatsFormat.rateMenu(250_000)])
        XCTAssertEqual(s.texts(.writeRate), ["", StatsFormat.rateMenu(1_000_000), "", ""])
        XCTAssertEqual(s.texts(.rate).first, StatsFormat.rateMenu(2_000_000))
        XCTAssertEqual(s.texts(.response).prefix(2), ["0.15 ms", "2.00 ms"])
        XCTAssertEqual(try s.row("disk3s5").cells[2].hint, "macOS did not say which file.")
        XCTAssertEqual(s.list.visible.map(\.spoken).last, "worker, disk3s5, macOS did not say which file")
        XCTAssertEqual(s.table?.accessibilityLabel(), "Disk")
        XCTAssertEqual(s.live.field(length: 0).text, "4 files and disks, 3 programs")
        XCTAssertTrue(s.live.field(length: 0).tip.hasSuffix(" " + ProcessDiskLive.about))
        XCTAssertTrue(ProcessDiskLive.about.contains("no sum here is complete") && ProcessDiskLive.about.contains("macOS pauses its own background recording"))
        XCTAssertTrue(DiskColumn.all.allSatisfy { !$0.hint.isEmpty })
        let sums: [DiskColumn] = [.readRate, .writeRate, .rate, .read, .written, .averageRead, .averageWrite, .operations]
        for column in sums { XCTAssertEqual(DiskColumn.all.first { $0.id == column.rawValue }?.hint.hasSuffix(", as far as macOS told."), true, "\(column)") }
        XCTAssertEqual([0.4, 59.9, 60, 7_300, .nan].map(DiskColumn.ago), ["Now", "59 s ago", "1 min ago", "2 h ago", "Now"])
    }

    func testTheOthersAreLastInEverySort() throws {
        let gone = DiskFeed.threads(without: [1])
        let made = try XCTUnwrap(rows(DiskFeed.usual + [DiskFeed.line(99, "/z", bytes: 0x10)], then: [(3, gone), (70, gone)]))
        XCTAssertEqual(made.rows.count, 5)
        XCTAssertEqual(made.rows.last?.id, DiskRows.othersID)
        XCTAssertEqual(text(made.rows.last, .read), StatsFormat.bytes(4_000_000), "what it read is not lost")
        let list = PlainList(name: "disk", columns: DiskColumn.all, usual: DiskColumn.usual, then: DiskColumn.then)
        list.show(made.rows)
        for column in DiskColumn.allCases {
            for ascending in [true, false] {
                list.set(sort: .init(column: column.rawValue, ascending: ascending))
                XCTAssertEqual(list.visible.last?.id, DiskRows.othersID, "\(column) \(ascending)")
                XCTAssertEqual(list.visible.count, 5)
            }
        }
        list.set(sort: .init(column: DiskColumn.pid.rawValue, ascending: true))
        XCTAssertEqual(list.visible.map { text($0, .pid) }, ["2", "2", "3", ProcessCellContent.dash, ""])
        list.set(sort: .init(column: DiskColumn.response.rawValue, ascending: false))
        XCTAssertEqual(text(list.visible.first, .place), "/Users/example/cache.db")
        list.filter = "others"
        XCTAssertEqual(list.visible.count, 0, "it is not what a search is for")
    }

    func testEqualRowsKeepTheirPlaces() throws {
        let paths = (10..<50).map { "/Users/example/\($0)" }
        let made = try XCTUnwrap(rows(paths.shuffled().map { DiskFeed.line(11, $0) }))
        XCTAssertEqual(made.rows.map { text($0, .place) }, paths)
    }

    func testTheSearch() async throws {
        let s = try await stage()
        await s.next(DiskFeed.usual)
        for (words, places) in [("SYNC", ["/Users/example/notes.txt"]), ("3 disk", ["disk3s5"]), ("cache.db", ["/Users/example/cache.db"]), ("browser name", ["ry/long/name.bin"]), ("2.00", []), ("KB/s", [])] {
            s.list.filter = words
            XCTAssertEqual(s.texts(.place), places, words)
        }
        let id = DiskFeed.id(4_711), made = rows([DiskFeed.line(1, "/a")], DiskThreads(owners: [1: id], programs: [id: .init(id: id, name: "tool")]))
        XCTAssertEqual(made?.rows.first?.words, "tool\n4711\n/a")
    }

    func testTheMenuOfARow() async throws {
        let s = try await stage(), dir = tempDir(), file = dir.appendingPathComponent("there.txt")
        try Data("x".utf8).write(to: file)
        await s.next(DiskFeed.usual + [DiskFeed.line(11, file.path), DiskFeed.line(99, "/Users/example/other", name: "syncer")])
        XCTAssertEqual(try s.menu(0)?.items.prefix(4).map(\.title), ["Go to Process", "Copy Path", "Show in Finder", ""])
        XCTAssertFalse(try XCTUnwrap(s.menu(0)).items.contains { $0.title.hasPrefix("Save") }, "no file of it")
        for (place, hasPath) in [("/Users/example/notes.txt", true), ("ry/long/name.bin", false), ("disk3s5", false)] {
            XCTAssertEqual(try s.item("Copy Path", place).isEnabled, hasPath, place)
            XCTAssertEqual(try s.item("Show in Finder", place).isEnabled, hasPath, place)
            XCTAssertTrue(try s.item("Go to Process", place).isEnabled, place)
        }
        try s.item("Show in Finder", file.path).press()
        await eventually("shown") { s.revealed == [file.path] }
        try s.item("Show in Finder", "/Users/example/notes.txt").press()
        await eventually("it is gone") { s.notes == ["Show in Finder: it is no longer there"] }
        XCTAssertEqual(s.revealed.count, 1)

        // The text says "syncer", and the thread table does not know the thread.
        let unknown = try s.item("Go to Process", "/Users/example/other")
        XCTAssertFalse(unknown.isEnabled)
        XCTAssertEqual(unknown.toolTip, "Go to Process is not possible: it could not be told which program this is")
        // Number 3 is another program now: the row does not go to it.
        try s.item("Go to Process", "disk3s5").press()
        XCTAssertTrue(s.model.frame.isOnDisk)
        XCTAssertTrue(s.notes.first?.hasPrefix("Go to Process: its program is not in the list") == true, "\(s.notes)")

        s.feed.threads = DiskFeed.threads(without: [2])
        await s.next()
        let ended = try s.item("Go to Process", "/Users/example/cache.db")
        XCTAssertFalse(ended.isEnabled)
        XCTAssertEqual(ended.toolTip, "Go to Process is not possible: the program has ended")
        XCTAssertTrue(try s.row("/Users/example/cache.db").cells.allSatisfy(\.isDim))
        XCTAssertFalse(try s.row("/Users/example/notes.txt").cells[0].isDim)

        let save = ProcessCommand.save.look(in: s.model)
        XCTAssertFalse(save.isEnabled)
        try s.item("Go to Process", "/Users/example/notes.txt").press()
        XCTAssertFalse(s.model.frame.isOnDisk)
        XCTAssertEqual(s.model.actions.selected.map(\.pid), [1])
    }

    func testTheRowOfTheOthersHasNoMenu() async throws {
        let s = try await stage()
        await s.next(DiskFeed.usual)
        s.feed.threads = DiskFeed.threads(without: [1])
        await s.next()
        s.feed.time += 61
        await s.next()
        XCTAssertEqual(s.texts(.name), ["browser", "browser", "worker", "Others"])
        XCTAssertTrue(try s.menu(3) == nil)
        XCTAssertTrue(try s.menu(2) != nil)
    }

    /// Only the thread table says whose a line is. Two programs of one name are two rows, and a name in the text names nobody.
    func testWhoseARowIs() throws {
        let made = try XCTUnwrap(rows([DiskFeed.line(13, "/a", name: "syncer"), DiskFeed.line(14, "/a", name: "syncer"), DiskFeed.line(99, "/a", name: "worker")]))
        XCTAssertEqual(Set(made.rows.map(\.id)).count, 3)
        XCTAssertEqual(made.rows.map { text($0, .name) }, ["worker", "worker", "worker"])
        XCTAssertEqual(Set(made.rows.compactMap { made.programs[$0.id] }), [DiskFeed.id(3), DiskFeed.id(4)])
        let unknown = try XCTUnwrap(made.rows.first { made.programs[$0.id] == nil })
        XCTAssertFalse(unknown.canOpen)
        XCTAssertEqual(text(unknown, .pid), ProcessCellContent.dash)
        XCTAssertEqual(rows(DiskFeed.usual, nil)?.programs.count, 0, "the table could not be read")
        // No name makes the id of another row.
        var table = DiskTable(), one = DiskLine(), other = DiskLine()
        (one.name, one.path, other.name, other.path) = ("a\nfile /b", "/c", "a", "/b\nfile /c")
        table.take([one, other], owners: [:], at: 0)
        XCTAssertEqual(Set(DiskRows(table.rows, others: nil, [:], hasMissed: false).rows.map(\.id)).count, 2)
    }

    // MARK: programs of other users (#3676)

    private func other(_ pid: Int32, _ name: String, start: Int = 10, user: UInt32 = getuid() &+ 1) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 3), parentPID: 1, userID: user, user: "root", state: .running, nice: 0, name: name,
                   path: "/usr/libexec/\(name)", numbers: nil, rates: nil)
    }
    /// One batch of these lines, and what was asked.
    private func batch(_ desk: DiskDesk, _ lines: [String], _ told: OtherThreads?, _ list: [ProcessRow], at now: Double = 2) throws -> (rows: DiskRows, strangers: Set<UInt64>) {
        let inbox = DiskInbox {}
        inbox.tell(.bytes(Data((lines.joined(separator: "\n") + "\n").utf8)))
        let read = try XCTUnwrap(desk.read(inbox, began: now == 2 ? 0 : nil) { DiskFeed.threads() })
        return (desk.rows(read, at: now, isLast: false, told: told, list: list), read.strangers)
    }

    /// The name is the one of the list, for that pid and that start, whatever the line says.
    func testAProgramOfAnotherUserHasItsName() throws {
        let told = OtherThreads([otherThreadsEntry(70, threads: [500]), otherThreadsEntry(71, threads: [501]), otherThreadsEntry(72, threads: [502])], isCut: false) {
            $0 == 71 ? ProcessHelperProgram(pid: 71, uniqueID: 9_999, pidVersion: 1) : otherThreadsLive($0)
        }
        let lines = (500...503).map { DiskFeed.line($0, "/\($0)", name: "liar") }
        // 71 became another one; 72 has another start in the list; 503 is in no answer.
        let made = try batch(DiskDesk(), lines, told, [other(70, "indexer"), other(71, "changed"), other(72, "later", start: 11)])
        XCTAssertEqual(made.strangers, [500, 501, 502, 503])
        XCTAssertEqual(made.rows.rows.map { [text($0, .place), text($0, .name), text($0, .pid)] }.sorted { $0[0] ?? "" < $1[0] ?? "" },
                       [["/500", "indexer", "70"], ["/501", "liar", ProcessCellContent.dash], ["/502", "liar", ProcessCellContent.dash], ["/503", "liar", ProcessCellContent.dash]])
        XCTAssertEqual(Array(made.rows.programs.values), [ProcessIdentity(pid: 70, startSeconds: 10, startMicroseconds: 3)])
        XCTAssertEqual(made.rows.rows.filter(\.canOpen).count, 1)
    }

    func testWhatIsKnownIsNotAskedAgain() throws {
        let desk = DiskDesk(), list = [other(70, "indexer")]
        func line(_ thread: Int) -> [String] { [DiskFeed.line(thread, "/\(thread)")] }
        XCTAssertEqual(try batch(desk, line(11) + line(0), nil, list).strangers, [], "this person's, and no number at all")
        XCTAssertEqual(try batch(desk, line(500), nil, list, at: 3).strangers, [500], "no answer")
        let cut = OtherThreads([otherThreadsEntry(70, threads: [500])], isCut: true, live: otherThreadsLive), whole = OtherThreads([otherThreadsEntry(70, threads: [501])], isCut: false, live: otherThreadsLive)
        XCTAssertEqual(try batch(desk, line(500) + line(501) + line(600), cut, list, at: 4).strangers, [500, 501, 600])
        XCTAssertEqual(try batch(desk, line(500) + line(501) + line(600), whole, list, at: 5).strangers, [501, 600], "what a cut answer does not have is asked again")
        let last = try batch(desk, line(500) + line(501) + line(600), nil, list, at: 6)
        XCTAssertEqual(last.strangers, [], "600 is in no whole answer, and 500 was in the one before")
        XCTAssertEqual(last.rows.programCount, 3, "1, 70 and the unknown one")
        // No longer in the list: it has ended.
        XCTAssertEqual(try batch(desk, [], nil, [other(71, "x")], at: 7).rows.rows.filter { $0.cells[0].isDim }.count, 2)
    }

    func testItAsksOnlyForAThreadThatNobodyKnows() async throws {
        let s = try await stage()
        await s.next(DiskFeed.usual)
        XCTAssertEqual(s.feed.asked, 0, "all of them are known")
        let stranger = DiskFeed.line(900, "/Users/example/x", name: "liar")
        await s.next([stranger])
        XCTAssertEqual(s.feed.asked, 1)
        XCTAssertEqual(try s.row("/Users/example/x").cells[1].text, ProcessCellContent.dash)
        await s.next()
        XCTAssertEqual(s.feed.asked, 1, "no line, no question")
        s.feed.send([stranger])
        s.cover(true)
        await s.settle()
        XCTAssertEqual(s.feed.asked, 1, "hidden")
        s.cover(false)
        s.feed.told = OtherThreads([], isCut: false)
        await s.next([stranger])
        XCTAssertEqual(s.feed.asked, 2)
        await s.next([stranger])
        XCTAssertEqual(s.feed.asked, 2, "the answer said that nobody has it")
    }

    /// The real source and the switch off: the tab says how to allow it, and the helper hears nothing.
    func testWithTheFactsOffItSaysHowToAllowIt() async throws {
        let rig = SwitchRig()
        await rig.live()
        let s = try await stage(tab: .processes, facts: rig.model), before = rig.far.log
        s.live.feed = (DiskTraceOfHelper(rig.model.client), s.feed.read)
        s.model.frame.change { $0.tab = ProcessTab.disk.name }
        await eventually("refused") { s.live.state == .over(.notAllowed) && !s.live.isReading }
        XCTAssertEqual(s.live.instead, "This needs the facts of all programs, and they are off.")
        XCTAssertEqual(s.live.button?.title, "Allow\u{2026}")
        await s.settle()
        XCTAssertEqual(rig.far.log, before)
        XCTAssertEqual(s.feed.asked, 0)
    }

    func testNamesAndPathsAreCleaned() throws {
        let id = DiskFeed.id(1), path = "/Users/example/a\u{202E}txt.\r\u{7}b"
        let threads = DiskThreads(owners: [11: id], programs: [id: .init(id: id, name: "good\nname\u{200F} x")])
        let row = try XCTUnwrap(rows([DiskFeed.line(11, path)], threads)?.rows.first)
        XCTAssertEqual(text(row, .name), ProcessText.shown("good\nname\u{200F} x"))
        XCTAssertEqual(text(row, .name), "good name  x")
        XCTAssertEqual(text(row, .place), "/Users/example/a txt. b")
        for shown in [row.spoken, row.cells[2].hint ?? "", row.words.replacingOccurrences(of: "\n", with: "")] { XCTAssertEqual(ProcessText.shown(shown), shown) }
        XCTAssertEqual(row.path, path, "copied as it is")
        XCTAssertEqual(text(try XCTUnwrap(rows([DiskFeed.line(99, "/a", name: "e\u{202E}vil")])?.rows.first), .name), "e vil")
    }

    /// 2,000 rows: what of a batch is done on the main thread. Its own processor time, so that a busy Mac does not count.
    func testABatchOfTwoThousandRows() async throws {
        let s = try await stage(), ids = (1...200).map { DiskFeed.id(Int32($0)) }
        s.feed.threads = DiskThreads(owners: Dictionary(uniqueKeysWithValues: ids.map { (UInt64($0.pid), $0) }), programs: Dictionary(uniqueKeysWithValues: ids.map { ($0, .init(id: $0, name: "p\($0.pid)")) }))
        func lines(_ round: Int) -> [String] { (0..<2_000).map { DiskFeed.line($0 % 200 + 1, "/Users/example/folder/\($0)", bytes: 4_096 * (1 + ($0 * 7 + round * 131) % 997)) } }
        await s.next(lines(0))
        XCTAssertEqual(s.list.visible.count, 2_000)
        let desk = DiskDesk(), inbox = DiskInbox {}, read = s.feed.read
        var times: [Double] = []
        for round in 1...6 {
            inbox.tell(.bytes(Data((lines(round).joined(separator: "\n") + "\n").utf8)))
            let past = s.list.past()
            let made = await ProcessDetailWork.kernel { desk.beat(inbox, began: round == 1 ? 0 : nil, at: Double(round) * 2, isLast: false, read).map { past.made($0.rows, at: 0, longest: .infinity, off: []) } }
            let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            s.list.take(try XCTUnwrap(made))
            s.window.contentView?.layoutSubtreeIfNeeded()
            CATransaction.flush()
            times.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began) / 1_000_000)
        }
        print("DISK BATCH main thread ms: \(times.map { String(format: "%.1f", $0) }.joined(separator: " "))")
        XCTAssertLessThan(times.min() ?? .infinity, 50)
    }

    // MARK: look

    func testNoHeaderAndNoCellIsCut() {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            func wide(_ text: String, _ font: NSFont) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1 }
            for column in DiskColumn.all {
                let title = ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width.rounded(.up) + 1
                XCTAssertLessThanOrEqual(title, (sz(column.width) - sz(12)).rounded(.down), "\(column.title) \(size)")
            }
            let look = PlainListLook(generation: 1, isMain: true)
            for (column, text) in [(DiskColumn.pid, "99999"), (.readRate, "999.9 MB/s"), (.writeRate, "999.9 MB/s"), (.rate, "999.9 MB/s"), (.averageRead, "999.9 MB/s"), (.averageWrite, "999.9 MB/s"), (.response, "9999 ms"),
                                   (.read, "1023.9 GB"), (.written, "1023.9 GB"), (.operations, "9,999,999"), (.lastSeen, "59 min ago")] {
                let width = DiskColumn.all.first { $0.id == column.rawValue }?.width ?? 0
                XCTAssertLessThanOrEqual(wide(text, look.digits) + 4, sz(width) - 2 * look.gap, "\(column) \(text) \(size)")
            }
        }
    }

    func testTheWholeViewAtTheSmallestSizeWithAndWithoutReduceMotion() async throws {
        for still in [false, true] {
            let s = try await stage(NSSize(width: 560, height: 360))
            s.window.contentView = NSHostingView(rootView: ProcessInspectorView(model: s.model).environment(\._accessibilityReduceMotion, still))
            await s.next(DiskFeed.usual)
            await s.settle()
            let table = try XCTUnwrap(s.table), clip = try XCTUnwrap(table.enclosingScrollView)
            XCTAssertEqual(clip.frame.height, 360 - sz(22 + 26 + 23 + 20), accuracy: 3)
            XCTAssertEqual(table.numberOfRows, 4)
            XCTAssertEqual(s.views(NSTextField.self).first { $0.isEditable }?.accessibilityLabel(), "Search disk activity")
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR, as those of the tab Network.
    func testPictures() async throws {
        let folder = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        guard folder != nil else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3661"), cacheDir: tempDir("3661-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            for size in [NSSize(width: 980, height: 360), NSSize(width: 560, height: 360)] {
                let s = try await stage(size), page = try XCTUnwrap(s.window.contentView)
                page.appearance = NSApp?.appearance
                func save(_ kind: String) async throws {
                    await s.settle()
                    for dots in [1, 2] {
                        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width) * dots, pixelsHigh: Int(page.bounds.height) * dots, bitsPerSample: 8,
                                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                        picture.size = page.bounds.size
                        page.cacheDisplay(in: page.bounds, to: picture)
                        let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                        try folder.map { try png.write(to: $0.appendingPathComponent("look-\(theme)-disk-\(Int(size.width))\(kind)@\(dots)x.png")) }
                    }
                }
                await s.next()
                try await save("-nothing")
                if size.width < 600 || theme == "light" {
                    s.feed.tell(.end(.notAllowed))
                    await eventually("off") { s.live.state == .over(.notAllowed) }
                    try await save("-off")
                    s.live.renew()
                }
                await s.next(DiskFeed.usual)
                s.feed.threads = DiskFeed.threads(without: [1])
                await s.next()
                s.feed.time += 61
                s.feed.threads = DiskFeed.threads(without: [3])
                await s.next([DiskFeed.line(12, "/Users/example/Library/Caches/browser/a long name of a folder/cache-entry-0001.db", bytes: 9_000_000, writes: true), DiskFeed.line(99, "/private/var/tmp/x", name: "short")])
                s.table?.selectRowIndexes([1], byExtendingSelection: false)
                try await save("")
                s.feed.tell(.lost(1))
                s.feed.tell(.end(.busy))
                await eventually("busy") { s.live.state == .over(.busy) }
                try await save("-busy")
            }
        }
    }
}
