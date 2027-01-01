import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3441: a made-up program that macOS holds `by` responsible for.
private func program(_ pid: Int32, by: Int32? = nil, start: Int = 10, _ name: String? = nil, path: String? = nil, cpu: Double? = 0, memory: UInt64 = 1 << 20,
                     disk: Double = 0) -> ProcessRow {
    var row = fakeProcess(pid, start: start, name: name, path: path, cpu: cpu, memory: memory, disk: disk)
    row.facts.responsible = .given(ProcessResponsible(pid: by ?? pid, name: ""))
    return row
}
private let editor = "/Applications/Editor.app/Contents/MacOS/Editor"
private let editorHelper = "/Applications/Editor.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
private let terminal = "/Applications/Terminal.app/Contents/MacOS/Terminal"

/// What stands in a row, and in which.
final class ProcessSmallGroupsTests: XCTestCase {
    private func groups(_ rows: [ProcessRow]) -> [[Int32]] {
        ProcessSmallGroups.of(rows) { ProcessSmallMade.value($0, .memory, nil) }.map { $0.members.map(\.pid) }
    }
    private func made(_ section: ProcessSmallSection, _ rows: [ProcessRow]?, _ net: ProcessSmallNet? = nil) -> ProcessSmallMade {
        ProcessSmallMade(section, ProcessSmallReading(rows: rows, net: net), memory: 0, cores: 10)
    }

    func testAnAppStandsWithItsHelpers() throws {
        let rows = [program(8, by: 7, path: editorHelper, memory: 30), program(5, path: editor, memory: 100), program(7, by: 5, path: editorHelper, memory: 20),
                    program(9, by: 5, path: "/System/Library/Web.xpc/Contents/MacOS/Web", memory: 3), program(6, memory: 4)]
        XCTAssertEqual(groups(rows), [[5, 8, 7, 9], [6]], "the app first; a helper of a helper is the app's too")
        let made = made(.memory, rows), app = try XCTUnwrap(made.all.first)
        XCTAssertEqual(app.value, .given(153))
        XCTAssertEqual(app.below, "4 processes")
        XCTAssertEqual(made.all.last?.below, "1 process")
    }

    func testAHelperOfAnAppThatHasEnded() {
        XCTAssertEqual(groups([program(7, by: 5, path: editorHelper)]), [[7]], "nobody has that number")
        XCTAssertEqual(groups([program(5, start: 90, path: editor), program(7, by: 5, start: 20, path: editorHelper)]), [[5], [7]],
                       "another program has the number now: it is younger than the helper")
        XCTAssertEqual(groups([program(5, start: 20, path: editor), program(7, by: 5, start: 20, path: editorHelper)]), [[5, 7]])
    }

    func testTwoCopiesOfOneApp() {
        XCTAssertEqual(groups([program(5, path: editor), program(6, path: editor), program(7, by: 5, path: editorHelper), program(8, by: 6, path: editorHelper)]), [[5, 7], [6, 8]])
    }

    func testAShellIsNoPartOfItsTerminal() {
        XCTAssertEqual(groups([program(5, path: terminal), program(7, by: 5, path: "/bin/zsh"), program(8, by: 5, path: editorHelper), program(9, by: 5)]), [[5], [7], [8], [9]])
        XCTAssertEqual(groups([program(5, path: "/usr/bin/tool"), program(7, by: 5, path: "/usr/bin/other")]), [[5], [7]], "and no app is no group")
    }

    func testWhatTheListMaySay() {
        XCTAssertEqual(groups([program(5, by: 6, path: editor), program(6, by: 5, path: editor)]), [[5], [6]], "each names the other")
        XCTAssertEqual(groups([program(5, path: editor), program(5, path: editor)]), [[5]], "one named twice counts once")
        var gone = program(7, by: 5, path: editorHelper)
        gone.facts.responsible = .refused
        XCTAssertEqual(groups([program(5, path: editor), gone]), [[5], [7]])
        let dead = ProcessRow(id: ProcessIdentity(pid: 8, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: 501, user: "example", state: .zombie, nice: 0, name: "dead", path: nil,
                              numbers: nil, rates: nil)
        XCTAssertEqual(groups([program(5), dead]), [[5]])
    }

    func testARefusedValueIsNoZero() throws {
        let rows = [program(5, path: editor, cpu: 2), program(7, by: 5, path: editorHelper, cpu: nil), program(6, cpu: nil)]
        let part = made(.cpu, rows), app = try XCTUnwrap(part.all.first), other = try XCTUnwrap(part.all.last)
        XCTAssertEqual(app.value, .given(0.2), "of the whole Mac")
        XCTAssertEqual(app.below, "2 processes, 1 not told")
        XCTAssertEqual(other.value, .refused)
        XCTAssertEqual(ProcessSmallMade.text(other, .cpu), ProcessCellContent.dash)
        XCTAssertEqual(ProcessSmallGroups.top(part.all).map(\.id.pid), [5])
        XCTAssertEqual(part.notice, "macOS does not tell the CPU use of 2 other programs.")
        XCTAssertEqual(made(.memory, [program(5), program(6, cpu: nil)]).notice, "macOS does not tell the memory of 1 other program.")
        XCTAssertEqual(made(.disk, [program(6, cpu: nil)]).notice, "macOS does not tell the disk use of the programs.")
        XCTAssertFalse(made(.disk, [program(6, cpu: nil)]).isKnown)
        XCTAssertTrue(made(.cpu, [program(5)]).notice == nil)
    }

    func testAProgramAloneInItsGroupHasTheGroupsNumbers() {
        var row = program(5, cpu: nil)
        func value(_ section: ProcessSmallSection) -> ProcessSmallValue { ProcessSmallMade.value(row, section, nil) }
        row.group = ProcessGroup(members: 1, usage: .given(CoalitionUsage()), rates: .init(cpu: 3, diskRead: 5, diskWritten: 6), hasOwnRates: true)
        XCTAssertEqual([value(.cpu), value(.disk), value(.memory)], [.given(3), .given(11), .refused])
        row.group = ProcessGroup(members: 1, usage: .given(CoalitionUsage()))
        XCTAssertEqual(value(.cpu), .late)
        row.group = ProcessGroup(members: 2, usage: .given(CoalitionUsage()), rates: .init(cpu: 3, diskRead: 5, diskWritten: 6), hasOwnRates: true)
        XCTAssertEqual(value(.cpu), .refused, "those are the numbers of both")
    }

    func testTheGPUOfAProgram() {
        var row = program(5)
        func value() -> ProcessSmallValue { ProcessSmallMade.value(row, .gpu, nil) }
        XCTAssertEqual(value(), .late)
        row.gpu = .given(ProcessGPU(clients: 1, seconds: 1, share: nil))
        XCTAssertEqual(value(), .late)
        row.gpu = .given(ProcessGPU(clients: 1, seconds: 1, share: 0.5))
        XCTAssertEqual(value(), .given(0.5))
        row.gpu = .refused
        XCTAssertEqual(value(), .refused)
        XCTAssertEqual(made(.gpuMemory, nil).notice, "macOS does not tell how much of it each program uses.")
    }

    func testTheNetworkOfAProgram() {
        let one = FlowProgram(id: program(5).id, name: "p5"), two = FlowProgram(id: program(6).id, name: "p6")
        func flow(_ key: String, _ of: FlowProgram, _ bytes: UInt64?) -> NetFlow { NetFlow(id: key, program: of, socket: ProcessSocket(family: .ipv4, kind: .tcp), received: bytes, sent: bytes) }
        let reading = FlowReading([flow("a", one, 1), flow("b", one, 1), flow("c", two, 1)])
        let first = made(.network, [program(5), program(6), program(7)], ProcessSmallNet(reading, [:]))
        XCTAssertTrue(first.isLate, "the first reading has no rate; the 0 of a program without a connection changes nothing")
        let net = ProcessSmallNet(reading, ["a": FlowRates(received: 10, sent: 5), "b": FlowRates(received: 1, sent: 0)])
        let second = made(.network, [program(5), program(6), program(7)], net)
        XCTAssertEqual(second.all.map(\.value), [.given(16), .late, .given(0)])
        XCTAssertFalse(second.isLate)
        XCTAssertEqual(second.notice, "Without the programs of the system and of other users.")
        let untold = made(.network, [program(5), program(7)], ProcessSmallNet(FlowReading([flow("a", one, nil)], isCounted: false), [:]))
        XCTAssertEqual(untold.all.map(\.value), [.refused, .refused], "no zero that is not one")
        XCTAssertFalse(untold.isKnown)
        XCTAssertEqual(untold.notice, "macOS did not tell the bytes of the connections.")
    }

    func testAtMostFifteenTheBusiestFirst() {
        let rows = (1...40).map { program($0, memory: UInt64($0 % 20) * 1_000) }
        let top = ProcessSmallGroups.top(made(.memory, rows).all)
        XCTAssertEqual(top.map(\.id.pid), [19, 39, 18, 38, 17, 37, 16, 36, 15, 35, 14, 34, 13, 33, 12], "of two alike the older number first")
    }

    func testStandingStillOnlyTheNumbersChange() {
        let before = made(.memory, [program(5, memory: 50), program(6, memory: 40), program(7, memory: 30)]).all
        let now = made(.memory, [program(8, memory: 900), program(7, memory: 300), program(5, memory: 1), program(6, start: 99, memory: 7)]).all
        let still = ProcessSmallGroups.still(before, now)
        XCTAssertEqual(still.map(\.id), before.map(\.id))
        XCTAssertEqual(still.map(\.value), [.given(1), .refused, .given(300)])
        XCTAssertEqual(still.map(\.isEnded), [false, true, false], "another program with its number is not it")
        XCTAssertEqual(still.map(\.below), ["1 process", "Ended", "1 process"])
    }

    func testTheTotals() {
        var reading = ProcessSmallReading()
        func total(_ section: ProcessSmallSection, _ memory: Double = 0) -> String { ProcessSmallMade(section, reading, memory: memory).total }
        XCTAssertEqual([total(.graphs), total(.gpu), total(.disk), total(.network)], ["", "–", "R: –  W: –", "R: –  S: –"].map { $0.replacingOccurrences(of: "–", with: ProcessCellContent.dash) })
        reading.totals.gpu = 0.25
        (reading.totals.diskRead, reading.totals.diskWritten) = (0, .infinity)
        reading.net = ProcessSmallNet(received: 2_000_000, sent: 0)
        reading.gpuMemory = Double(2 << 30)
        XCTAssertEqual(total(.gpu), "25.00%")
        XCTAssertEqual(total(.disk), "R: \(StatsFormat.rateMenu(0))  W: \(ProcessCellContent.dash)")
        XCTAssertEqual(total(.network), "R: \(StatsFormat.rateMenu(2_000_000))  S: \(StatsFormat.rateMenu(0))")
        XCTAssertEqual(total(.gpuMemory, Double(16 << 30)), "\(SystemText.text(Double(2 << 30), .bytes)) / \(SystemText.size(Double(16 << 30)))")
        XCTAssertEqual(ProcessSmallMade.share(0.000_01), "< 0.01%")
        XCTAssertTrue(ProcessSmallMade.share(.nan) == nil)
    }

    func testWhatIsKept() {
        var layout = ProcessSmallLayout()
        (layout.section, layout.isPinned, layout.isAutomatic, layout.size, layout.place) = (.disk, true, false, CGSize(width: 500, height: 600), CGPoint(x: -20, y: 30))
        XCTAssertEqual(ProcessSmallLayout(stored: layout.kept), layout)
        XCTAssertEqual(ProcessSmallLayout(stored: nil), ProcessSmallLayout())
        let junk: [String: Any] = ["section": "other", "pinned": "x", "width": Double.nan, "height": 500.0, "x": 1e300, "y": 5.0]
        XCTAssertEqual(ProcessSmallLayout(stored: junk), ProcessSmallLayout())
    }

    /// Each section asks only for its own.
    func testTheReaderReadsOnlyTheSection() async {
        final class Asked: @unchecked Sendable {
            private let lock = NSLock()
            private var all: [String] = []
            func add(_ one: String) { lock.withLock { all.append(one) } }
            func take() -> [String] { lock.withLock { defer { all = [] }; return all } }
        }
        let asked = Asked(), feed = FlowFeed()
        let reader = ProcessSmallReader(list: ProcessReader(source: { asked.add($0.contains(.gpu) ? "list, gpu" : "list"); return [program(5)] }), flows: FlowReader(feed.source),
                                        network: { asked.add("network"); return (1, 2) }, graphics: { asked.add("graphics"); return 3 })
        var said: [ProcessSmallSection: [String]] = [:]
        for section in ProcessSmallSection.allCases {
            _ = await reader.read(section, list: true)
            said[section] = asked.take()
            XCTAssertEqual(feed.reads > 0, [.network, .gpu, .gpuMemory].contains(section), section.title)       // read once, for the network
        }
        XCTAssertEqual(said, [.graphs: [], .cpu: ["list"], .memory: ["list"], .disk: ["list"], .network: ["list", "network"], .gpu: ["list, gpu"], .gpuMemory: ["graphics"]])
        _ = await reader.read(.network, list: false)
        XCTAssertEqual(asked.take(), ["network"], "the main window has just read the list")
        reader.close()
        XCTAssertFalse(feed.isOpen)
    }
}

/// Where the window reads in these rows. A reading waits while `held`, a pause until `go`.
private final class SmallFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [ProcessRow] = [], _asked: [String] = [], _held = false, _going = 0, _waits: [Duration] = [], _leaves = 0, _closes = 0, _running = 0
    var rows: [ProcessRow] { get { lock.withLock { _rows } } set { lock.withLock { _rows = newValue } } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var asked: [String] { lock.withLock { _asked } }
    var waits: [Duration] { lock.withLock { _waits } }
    var leaves: Int { lock.withLock { _leaves } }
    var closes: Int { lock.withLock { _closes } }
    var running: Int { lock.withLock { _running } }
    func go() { lock.withLock { _going += 1 } }

    var source: ProcessSmallSource {
        ProcessSmallSource(read: { section, list in
            self.lock.withLock { self._asked.append(section.rawValue + (list ? "" : ", no list")); self._running += 1 }
            while self.held { await Task.detached { try? await Task.sleep(for: .milliseconds(2)) }.value }
            self.lock.withLock { self._running -= 1 }
            return ProcessSmallReading(rows: list ? self.rows : nil, net: section == .network ? ProcessSmallNet() : nil)
        }, leave: { self.lock.withLock { self._leaves += 1 } }, close: { self.lock.withLock { self._closes += 1 } })
    }
    func pause(_ time: Duration) async throws {
        lock.withLock { _waits.append(time) }
        while !lock.withLock({ if _going > 0 { _going -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
    }
}

/// No window is shown, no click is watched, nothing of this Mac is read or kept.
@MainActor
final class ProcessSmallWindowTests: XCTestCase {
    @MainActor private final class Rig {
        let main = ProcessInspectorWindow(), feed = SmallFeed(), list: ProcessFeed, mac = FakeMac(), history: MacHistory, fake: FakeSignals
        var layout = ProcessSmallLayout(), kept: [ProcessSmallLayout] = [], presented = 0, mainPresented = 0, covered = false
        var click: ((NSPoint, NSWindow?) -> Void)?, unwatched = 0
        /// #3492: a press outside of Prosper with its number, the event the item is told of, and the wait of a dragged window and of a restart.
        var press: ((NSPoint, NSEvent) -> Void)?, event: NSEvent?
        let drag = HandClock(), restart = HandClock()
        var small: ProcessSmallWindow { main.small }
        var model: ProcessSmallModel? { small.model }
        static let item = NSRect(x: 600, y: 876, width: 30, height: 24), screen = NSRect(x: 0, y: 0, width: 1_440, height: 875)

        init(_ rows: [ProcessRow], _ section: ProcessSmallSection = .memory) {
            _ = ThemeStore.shared
            (feed.rows, list, fake, history) = (rows, ProcessFeed(rows), FakeSignals(rows), mac.history())
            layout.section = section
            main.present = { [unowned self] _ in mainPresented += 1 }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            main.makeModel = { [unowned self] in list.model(signals: fake.signals) }
            small.present = { [unowned self] _ in presented += 1 }
            small.isCovered = { [unowned self] _ in covered }
            small.screens = { [Rig.screen] }
            small.watchClicks = { [unowned self] tell in
                click = { tell($0, $1, nil) }
                press = { tell($0, nil, ProcessSmallWindow.Press($1)) }
                return { [weak self] in self?.unwatched += 1 }
            }
            small.currentEvent = { [unowned self] in event }
            small.pause = { [drag] in try await drag.wait($0) }
            small.makeModel = { [unowned self] in
                let feed = feed, restart = restart
                return ProcessSmallModel(source: feed.source, history: history, machine: FakeMac.machine, layout: layout,
                                         keep: { [weak self] in self?.layout = $0; self?.kept.append($0) }, signals: fake.signals,
                                         icons: ProcessIcons(fetch: { _, _ in nil }), interval: { .seconds(5) }, pause: { try await feed.pause($0) },
                                         ending: { try await restart.wait($0) })
            }
            main.extLive = true
        }
        @discardableResult func open(_ section: ProcessSmallSection? = nil) -> Bool { small.open(under: Rig.item, section: section) }
        func close() {
            feed.held = false
            small.close()
            main.window?.close()
        }
        var pids: [Int32] { model?.content.rows.map(\.id.pid) ?? [] }
        /// The next reading by itself.
        func next(_ rows: [ProcessRow]) async {
            let before = feed.asked.count
            feed.rows = rows
            feed.go()
            await eventually("read again") { feed.asked.count > before && feed.running == 0 && feed.waits.count > before }
        }
    }
    private func rig(_ rows: [ProcessRow], _ section: ProcessSmallSection = .memory) -> Rig {
        let rig = Rig(rows, section)
        addTeardownBlock { @MainActor in rig.close() }
        return rig
    }
    private func key(_ code: UInt16, _ text: String = "", _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private let three = [program(5, "five", memory: 5_000), program(6, "six", memory: 6_000), program(7, "seven", memory: 7_000)]

    func testTheSameCallOpensAndCloses() async throws {
        let r = rig(three)
        XCTAssertTrue(r.open())
        let panel = try XCTUnwrap(r.small.panel), scale = ThemeRuntime.scale
        XCTAssertTrue(panel.isExcludedFromWindowsMenu && panel.styleMask.contains(.nonactivatingPanel) && panel.canBecomeKey && !panel.canBecomeMain)
        XCTAssertEqual(panel.frame.maxY, Rig.screen.maxY - 3, accuracy: 1, "right below the item")
        XCTAssertEqual(panel.frame.midX, Rig.item.midX, accuracy: 1)
        XCTAssertEqual(panel.frame.width, (440 * scale).rounded(), accuracy: 1)
        await eventually("the rows") { r.pids == [7, 6, 5] }
        XCTAssertFalse(r.open(), "the same call closes it")
        XCTAssertTrue(r.small.panel == nil && r.model == nil)
        XCTAssertEqual([r.presented, r.unwatched, r.feed.closes > 0 ? 1 : 0], [1, 1, 1])
        XCTAssertTrue(r.open(.disk))
        XCTAssertEqual(r.layout.section, .disk)
        r.main.extLive = false
        XCTAssertTrue(r.small.panel == nil, "it goes with its extension")
        XCTAssertFalse(r.open())
        XCTAssertEqual(r.presented, 2)
    }

    func testAClickOnTheItemOpensAndClosesAndNeverMeansTheMainWindow() {
        let r = rig(three), button = NSStatusBarButton()
        XCTAssertTrue(r.small.clicked(button, .disk))
        XCTAssertEqual(r.small.model?.section, .disk)
        XCTAssertTrue(r.small.clicked(button, .disk), "closed by it, and that was all")
        XCTAssertNil(r.small.panel)
        r.small.extLive = false
        XCTAssertFalse(r.small.clicked(button, .disk))
    }

    func testClosedNothingIsRead() async throws {
        let r = rig(three)
        XCTAssertTrue(r.feed.asked.isEmpty && r.mac.starts == 0)
        r.feed.held = true
        r.open()
        await eventually("it reads") { r.feed.running == 1 }
        let model = try XCTUnwrap(r.model)
        r.small.close()
        r.feed.held = false
        await eventually("the late answer") { r.feed.running == 0 && r.feed.leaves >= 2 }
        XCTAssertTrue(model.content.rows.isEmpty, "it is dropped")
        r.feed.go()
        model.refresh()
        model.isCovered = false
        model.take(three, ProcessTotals())
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.feed.asked, ["memory"])
        XCTAssertEqual(r.small.wanted, [])
    }

    func testClosedInAPauseItReadsNoMore() async throws {
        let r = rig(three)
        r.open()
        await eventually("the pause") { r.feed.waits == [.seconds(5)] }
        let model = try XCTUnwrap(r.model)
        r.small.close()
        r.feed.go()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.feed.asked, ["memory"])
        XCTAssertTrue(model.content.rows.isEmpty)
    }

    func testOnlyTheSectionThatIsShownIsRead() async throws {
        let r = rig(three, .graphs)
        r.open()
        XCTAssertEqual(r.mac.starts, 1)
        XCTAssertTrue(r.feed.asked.isEmpty)
        r.mac.tick()
        await eventually("a sample") { r.model?.graphs.newest?.gpu != nil }
        r.model?.turn(to: .gpuMemory)
        // To its end: turned away from in the middle it has no pause, and `next` counts one for each reading.
        await eventually("read") { r.feed.asked == ["gpuMemory"] && r.feed.running == 0 && r.feed.waits.count == 1 }
        XCTAssertEqual(r.mac.stops, 1, "the graphs are not shown")
        r.model?.turn(to: .memory)
        await eventually("read") { r.feed.asked.last == "memory" && r.pids == [7, 6, 5] }
        await r.next(three)
        XCTAssertEqual(r.feed.asked, ["gpuMemory", "memory", "memory"])
    }

    func testCoveredItRests() async throws {
        let r = rig(three)
        r.open()
        await eventually("the pause") { r.feed.waits.count == 1 }
        r.model?.isCovered = true
        XCTAssertEqual(r.small.wanted, [])
        r.feed.go()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.feed.asked.count, 1)
        r.model?.isCovered = false
        await eventually("it reads again") { r.feed.asked.count >= 2 }
    }

    func testARateIsReadASecondTimeSoon() async {
        let r = rig([program(5, cpu: 1)], .cpu)
        var first = program(5)
        first = ProcessRow(id: first.id, parentPID: 0, userID: 501, user: "example", state: .running, nice: 0, name: "five", path: nil, numbers: first.numbers, rates: nil)
        first.facts.responsible = .given(ProcessResponsible(pid: 5, name: ""))
        r.feed.rows = [first]
        r.open()
        await eventually("the first") { r.model?.content.isLate == true && r.feed.waits == [ProcessSmallModel.soon] }
        await r.next([program(5, cpu: 1)])
        await eventually("the number") { r.pids == [5] }
        XCTAssertEqual(r.feed.waits, [ProcessSmallModel.soon, .seconds(5)])
    }

    func testRefreshAutomaticallyOff() async throws {
        let r = rig(three)
        r.layout.isAutomatic = false
        r.open()
        await eventually("one reading") { r.pids == [7, 6, 5] }
        XCTAssertTrue(r.feed.waits.isEmpty, "none follows")
        XCTAssertEqual(r.small.wanted, [])
        XCTAssertTrue(r.small.take(try key(15, "r", .command)))
        await eventually("Command-R") { r.feed.asked.count == 2 && r.feed.running == 0 }
        r.model?.setAutomatic(true)
        await eventually("by itself") { r.feed.asked.count == 3 && r.feed.waits.count == 1 }
        XCTAssertEqual(r.layout.isAutomatic, true)
        r.model?.setAutomatic(false)
        r.feed.go()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.feed.asked.count, 3)
    }

    func testTheOrderStandsStillUnderThePointer() async throws {
        let r = rig(three)
        r.open()
        await eventually("the rows") { r.pids == [7, 6, 5] }
        let turned = [program(5, "five", memory: 9_000), program(6, "six", memory: 1_000), program(8, "eight", memory: 99_000)]
        r.model?.isPointerIn = true
        await r.next(turned)
        await eventually("new numbers") { r.model?.content.rows.last?.value == .given(9_000) }
        XCTAssertEqual(r.pids, [7, 6, 5])
        XCTAssertEqual(r.model?.content.rows.map(\.isEnded), [true, false, false])
        r.model?.isInMenu = true
        r.model?.isPointerIn = false
        XCTAssertEqual(r.pids, [7, 6, 5], "a menu holds it too")
        r.model?.isInMenu = false
        XCTAssertEqual(r.pids, [8, 5, 6], "in order again")
    }

    func testAQuestionHoldsTheListAndEndsAsInTheList() async throws {
        let r = rig(three)
        r.open()
        await eventually("the rows") { r.pids == [7, 6, 5] }
        XCTAssertTrue(r.small.take(try key(125)))
        XCTAssertEqual(r.model?.chosen?.pid, 7)
        XCTAssertTrue(r.small.take(try key(125)))
        XCTAssertTrue(r.small.take(try key(126)))
        XCTAssertTrue(r.small.take(try key(125)))
        XCTAssertEqual(r.model?.chosen?.pid, 6)
        XCTAssertTrue(r.small.take(try key(51, "\u{7f}", .command)))
        let actions = try XCTUnwrap(r.model?.actions)
        XCTAssertEqual(actions.question?.targets.map(\.id.pid), [6])
        XCTAssertFalse(r.small.take(try key(53, "\u{1b}")), "the question has the keys")
        await r.next([program(5, "five", memory: 9_000)] + three.dropFirst())
        await eventually("new numbers") { r.model?.content.rows.last?.value == .given(9_000) }
        XCTAssertEqual(r.pids, [7, 6, 5])
        XCTAssertTrue(r.fake.sent.isEmpty)
        actions.answer(true)
        await eventually("in order") { r.pids == [5, 7, 6] }
        XCTAssertEqual(r.fake.sent, ["6 TERM"])
    }

    func testAnotherProgramWithTheSameNumberIsNotTheChosenOne() async throws {
        let r = rig(three)
        r.open()
        await eventually("the rows") { r.pids == [7, 6, 5] }
        r.model?.choose(three.first?.id)
        r.model?.isPointerIn = true
        await r.next([program(5, start: 77, "stranger", memory: 8_000), three[1], three[2]])
        await eventually("ended") { r.model?.content.rows.last?.isEnded == true }
        r.model?.end(force: true)
        XCTAssertTrue(r.model?.actions.question == nil)
        XCTAssertTrue(r.model?.menu(three[0].id) == nil)
        r.model?.isPointerIn = false
        XCTAssertEqual(r.pids, [5, 7, 6])
        XCTAssertTrue(r.model?.chosen == nil, "the row of the stranger is not chosen")
    }

    func testWhatClosesIt() async throws {
        let r = rig(three)
        r.open()
        let panel = try XCTUnwrap(r.small.panel), outside = NSPoint(x: 20, y: 20)
        XCTAssertFalse(panel.isMovable)
        r.click?(outside, panel)
        r.click?(NSPoint(x: Rig.item.midX, y: Rig.item.midY), nil)
        XCTAssertTrue(r.small.panel === panel, "its own click, and that on the item, which closes it by itself")
        r.model?.isInMenu = true
        r.click?(outside, nil)
        XCTAssertTrue(r.small.panel === panel)
        r.model?.isInMenu = false
        r.small.togglePin()
        XCTAssertTrue(panel.isMovable && panel.level == .floating)
        r.click?(outside, nil)
        XCTAssertTrue(r.small.take(try key(53, "\u{1b}")))
        XCTAssertTrue(r.small.panel === panel, "pinned")
        r.small.togglePin()
        r.click?(outside, nil)
        XCTAssertTrue(r.small.panel == nil)
        r.open()
        XCTAssertTrue(r.small.take(try key(53, "\u{1b}")))
        XCTAssertTrue(r.small.panel == nil, "Esc")
        r.open()
        r.small.togglePin()
        XCTAssertTrue(r.small.take(try key(13, "w", .command)))
        XCTAssertTrue(r.small.panel == nil, "Command-W, also when pinned")
    }

    private func mouse(_ kind: NSEvent.EventType, _ number: Int, at time: TimeInterval) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: .zero, modifierFlags: [], timestamp: time, windowNumber: 0, context: nil,
                                         eventNumber: number, clickCount: 1, pressure: 1))
    }

    /// #3492: the watcher hears the press first and takes it for one elsewhere.
    func testThePressThatClosedItDoesNotOpenIt() throws {
        let top = NSPoint(x: Rig.item.midX, y: Rig.item.maxY), moved = NSPoint(x: Rig.item.maxX + 40, y: Rig.item.midY)
        for (what, place) in [("the top edge of the screen", top), ("the item has moved", moved)] {
            let r = rig(three), button = NSStatusBarButton()
            r.open()
            r.press?(place, try mouse(.leftMouseDown, 7, at: 10))
            XCTAssertTrue(r.small.panel == nil, what)
            r.event = try mouse(.leftMouseUp, 7, at: 10.6)
            XCTAssertTrue(r.small.clicked(button, .disk), "that was all: no main window")
            XCTAssertTrue(r.small.panel == nil, what)
            XCTAssertEqual(r.presented, 1)
            r.event = try mouse(.leftMouseUp, 8, at: 10.7)
            XCTAssertTrue(r.small.clicked(button, .disk))
            XCTAssertTrue(r.small.panel != nil, "a quick second press opens it")
            // Closed by a press elsewhere, and then the item is pressed.
            r.press?(NSPoint(x: 20, y: 20), try mouse(.leftMouseDown, 9, at: 11))
            r.event = try mouse(.leftMouseUp, 10, at: 11.2)
            XCTAssertTrue(r.small.clicked(button, .disk))
            XCTAssertTrue(r.small.panel != nil, "another press")
            // Presses without numbers of their own.
            r.press?(place, try mouse(.leftMouseDown, 0, at: 12))
            r.event = try mouse(.leftMouseUp, 0, at: 12.1)
            XCTAssertTrue(r.small.clicked(button, .disk))
            XCTAssertTrue(r.small.panel == nil, what)
            r.event = try mouse(.leftMouseUp, 0, at: 13)
            XCTAssertTrue(r.small.clicked(button, .disk))
            XCTAssertTrue(r.small.panel != nil, "one press is held back, not two")
            r.small.close()
        }
    }

    /// #3492: closed, it would not open the app again.
    func testAnAwaitedRestartKeepsItOpen() async throws {
        let r = rig(three), button = NSStatusBarButton()
        r.fake.bundles = [7: URL(fileURLWithPath: "/Applications/Seven.app")]
        r.open()
        await eventually("the rows") { r.pids == [7, 6, 5] }
        let panel = try XCTUnwrap(r.small.panel), actions = try XCTUnwrap(r.model?.actions)
        XCTAssertTrue(r.small.take(try key(125)))
        actions.ask(.restart, [three[2].id])
        XCTAssertTrue(actions.question != nil)
        actions.answer(true)
        await eventually("asked to quit") { r.restart.waits.count == 1 }
        XCTAssertEqual(r.fake.sent, ["7 QUIT"])
        XCTAssertTrue(r.small.take(try key(36, "\r")))
        await eventually("it goes there all the same") { r.main.model?.actions.selected.map(\.pid) == [7] }
        XCTAssertTrue(r.small.panel === panel, "Return")
        r.model?.goToProcess(three[2].id)
        XCTAssertTrue(r.small.panel === panel, "Go to Process")
        XCTAssertTrue(r.small.take(try key(53, "\u{1b}")))
        XCTAssertTrue(r.small.panel === panel, "Esc")
        r.event = try mouse(.leftMouseUp, 1, at: 1)
        XCTAssertTrue(r.small.clicked(button, .disk))
        XCTAssertTrue(r.small.panel === panel, "the item")
        r.click?(NSPoint(x: 20, y: 20), nil)
        XCTAssertTrue(r.small.panel === panel, "a click elsewhere")
        r.fake.end(7)
        r.restart.go()
        await eventually("opened again") { r.fake.opened == ["Seven.app"] && actions.restarting.isEmpty }
        XCTAssertTrue(r.small.panel === panel)
        // From now on as before.
        r.model?.goToProcess(three[1].id)
        XCTAssertTrue(r.small.panel == nil, "Go to Process")
        r.open()
        XCTAssertTrue(r.small.take(try key(53, "\u{1b}")))
        XCTAssertTrue(r.small.panel == nil, "Esc")
        r.open()
        XCTAssertTrue(r.small.clicked(button, .disk))
        XCTAssertTrue(r.small.panel == nil, "the item")
    }

    func testCommandWGivesUpAnAwaitedRestart() async throws {
        let r = rig(three)
        r.fake.bundles = [7: URL(fileURLWithPath: "/Applications/Seven.app")]
        r.open()
        await eventually("the rows") { r.pids == [7, 6, 5] }
        r.model?.actions.ask(.restart, [three[2].id])
        r.model?.actions.answer(true)
        await eventually("asked to quit") { r.restart.waits.count == 1 }
        XCTAssertTrue(r.small.take(try key(13, "w", .command)))
        XCTAssertTrue(r.small.panel == nil)
        await eventually("nobody waits") { r.restart.cancelled == 1 }
        XCTAssertEqual(r.fake.opened, [])
    }

    /// #3492: a drag has a step for each picture of the screen.
    func testADragIsKeptAtItsEnd() async throws {
        let r = rig(three), centre = NotificationCenter()
        r.small.centre = centre
        r.open()
        r.small.togglePin()
        let panel = try XCTUnwrap(r.small.panel), before = r.kept.count
        func move(to x: CGFloat) {
            panel.setFrameOrigin(NSPoint(x: x, y: 50))
            centre.post(name: NSWindow.didMoveNotification, object: panel)
        }
        for step in 1...50 { move(to: CGFloat(100 + step)) }
        await eventually("one wait") { r.drag.waits == [ProcessSmallWindow.keepStep] }
        XCTAssertEqual(r.kept.count, before, "nothing is written while it moves")
        r.drag.go()
        await eventually("kept") { r.kept.count > before }
        XCTAssertEqual(r.kept.count, before + 1)
        XCTAssertEqual(r.layout.place, CGPoint(x: 150, y: 50))
        move(to: 200)
        await eventually("a second wait") { r.drag.waits.count == 2 }
        centre.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(r.layout.place, CGPoint(x: 200, y: 50), "Prosper quits")
        move(to: 300)
        centre.post(name: NSWindow.willCloseNotification, object: panel)
        XCTAssertEqual(r.layout.place, CGPoint(x: 300, y: 50), "the window closes")
        XCTAssertEqual(r.kept.count, before + 3)
        XCTAssertTrue(r.small.panel == nil)
        r.small.centre = .default
    }

    func testWhereItStandsAndWhatIsKept() throws {
        let r = rig(three), scale = ThemeRuntime.scale
        r.open()
        r.small.togglePin()
        var panel = try XCTUnwrap(r.small.panel)
        panel.setFrame(NSRect(x: 100, y: 50, width: 500 * scale, height: 400 * scale), display: false)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: panel)
        r.small.close()
        XCTAssertEqual(r.layout.place, CGPoint(x: 100, y: 50))
        XCTAssertEqual(r.layout.size.width, 500, accuracy: 0.5)
        r.open()
        panel = try XCTUnwrap(r.small.panel)
        XCTAssertEqual(panel.frame.origin, CGPoint(x: 100, y: 50), "where it was left")
        XCTAssertEqual(panel.level, .floating)
        let size = CGSize(width: 440, height: 440), screen = Rig.screen
        XCTAssertEqual(ProcessSmallWindow.frame(size, under: NSRect(x: 1_420, y: 876, width: 20, height: 24), in: screen).maxX, 1_432, "inside the screen")
        XCTAssertEqual(ProcessSmallWindow.frame(size, under: NSRect(x: 0, y: 876, width: 20, height: 24), in: screen).minX, 8)
        XCTAssertEqual(ProcessSmallWindow.frame(size, at: CGPoint(x: 1_100, y: -100), on: [screen]), NSRect(x: 1_000, y: 0, width: 440, height: 440))
        XCTAssertTrue(ProcessSmallWindow.frame(size, at: CGPoint(x: 5_000, y: 0), on: [screen]) == nil, "that screen is gone")
    }

    func testTheSettingIsStoredOnce() {
        let key = "processInspectorSmall", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        var layout = ProcessSmallLayout()
        (layout.section, layout.isPinned) = (.gpu, true)
        Preferences.processInspectorSmall = layout
        XCTAssertEqual(Preferences.processInspectorSmall, layout)
    }

    private let family = [program(5, "Editor", path: editor, memory: 5_000), program(8, by: 5, "Helper", path: editorHelper, memory: 9_000), program(6, "six", memory: 6_000)]

    func testGoToProcessesChoosesAllOfThem() async throws {
        let r = rig(family)
        r.open()
        await eventually("the rows") { r.pids == [5, 6] }
        XCTAssertTrue(r.small.take(try key(125)))
        XCTAssertTrue(r.small.take(try key(36, "\r")))
        XCTAssertTrue(r.small.panel == nil, "it goes when the person goes")
        await eventually("all of the group") { Set(r.main.model?.actions.selected.map(\.pid) ?? []) == [5, 8] }
        r.open()
        await eventually("the rows") { r.pids == [5, 6] }
        r.small.togglePin()
        let shown = r.mainPresented
        r.model?.goToProcess(family.last?.id)
        await eventually("the other") { r.main.model?.actions.selected.map(\.pid) == [6] }
        XCTAssertGreaterThan(r.mainPresented, shown)
        XCTAssertTrue(r.small.panel != nil, "pinned it stays")
        XCTAssertEqual(r.main.goToPrograms([program(5, start: 99).id]), "it has ended", "another start time is another program")
    }

    func testTheMenuIsThatOfTheList() async throws {
        let r = rig(family)
        r.open()
        await eventually("the rows") { r.pids == [5, 6] }
        let model = try XCTUnwrap(r.model), id = family[0].id
        let titles = try XCTUnwrap(model.menu(id)).items.map(\.title)
        XCTAssertEqual(titles.first, "Go to Processes")
        let list = ProcessTableController.rowMenu([id], model.actions).items.map(\.title)
        XCTAssertEqual(Array(titles.dropFirst(2)), Array(list.dropLast(2)), "all but the card, which this window has not")
        XCTAssertEqual(list.last, "Show Details")
        XCTAssertTrue(titles.contains("Show in Finder"))
        XCTAssertEqual(try XCTUnwrap(model.menu(family[2].id)).items.first?.title, "Go to Process")
    }

    func testOneReadingForBothWindows() async throws {
        let r = rig(family, .memory)
        XCTAssertTrue(r.main.show())
        await eventually("the main window reads") { r.list.reads > 0 && r.list.running == 0 }
        r.open()
        await eventually("its reading") { r.pids == [5, 6] }
        XCTAssertTrue(r.feed.asked.isEmpty, "no second one")
        XCTAssertTrue(r.list.asked.last?.contains(.responsible) == true)
        r.model?.turn(to: .network)
        await eventually("only the connections") { r.feed.asked.first == "network, no list" }
        r.main.window?.close()
        r.model?.turn(to: .memory)
        await eventually("it reads for itself") { r.feed.asked.last == "memory" && r.pids == [5, 6] }
        XCTAssertTrue(r.small.panel != nil)
    }

    private func views<Kind: NSView>(_ kind: Kind.Type, in view: NSView?) -> [Kind] {
        guard let view else { return [] }
        return (view as? Kind).map { [$0] } ?? view.subviews.flatMap { views(kind, in: $0) }
    }

    func testAGraphLeadsToItsSection() async throws {
        let r = rig(three, .graphs)
        r.open()
        r.mac.tick()
        let page = try XCTUnwrap(r.small.panel?.contentView)
        await eventually("six graphs") {
            page.layoutSubtreeIfNeeded()
            return views(ProcessSmallGraphView.self, in: page).filter { $0.frame.height > 20 }.count == 6
        }
        XCTAssertEqual(ProcessSmallGraphs.all(try XCTUnwrap(r.model).graphs).map(\.section), ProcessSmallSection.allCases.filter { $0 != .graphs })
        let graphs = views(ProcessSmallGraphView.self, in: page)
        XCTAssertLessThan((graphs.map(\.frame.height).max() ?? 9) - (graphs.map(\.frame.height).min() ?? 0), 1.5, "they share the height")
        await eventually("wired") { graphs.dropFirst().first?.accessibilityPerformPress() == true && r.model?.section == .memory }
    }

    func testAMacWithoutAGPUHasFourGraphs() async {
        let r = rig(three, .graphs)
        r.mac.hasGPU = false
        r.open()
        r.mac.tick()
        await eventually("no GPU") { r.model.map { ProcessSmallGraphs.all($0.graphs).count } == 4 }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3441"), cacheDir: tempDir("3441-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        let names = ["Editor", "Browser", "Mail", "Music", "Calendar", "Notes", "Database", "Player", "Terminal", "Backup", "Photos", "Reader", "Chat", "Maps", "Weather", "Clock"]
        var rows = names.enumerated().map { program(Int32(100 + $0.offset), $0.element, path: $0.offset == 0 ? editor : nil, cpu: 3 / Double($0.offset + 1), memory: UInt64(3 << 30) / UInt64($0.offset + 1)) }
        rows += [program(200, by: 100, path: editorHelper, cpu: 1), program(201, by: 100, path: editorHelper, cpu: nil), program(300, "guard", cpu: nil)]
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            for section in ProcessSmallSection.allCases {
                let r = rig(rows, section)
                r.open()
                for _ in 0..<40 { r.mac.user = 0.2 + Double.random(in: 0...0.3); r.mac.tick() }
                r.model?.choose(rows.first?.id)
                let page = try XCTUnwrap(r.small.panel?.contentView)
                page.appearance = NSApp?.appearance
                await eventually("read") { section == .graphs ? r.model?.graphs.newest != nil : r.model?.content.isRead == true }
                r.model?.move(by: -1)
                for _ in 0..<8 { page.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(10)) }
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width) * 2, pixelsHigh: Int(page.bounds.height) * 2, bitsPerSample: 8,
                                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                picture.size = page.bounds.size
                page.cacheDisplay(in: page.bounds, to: picture)
                try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("small-\(theme)-\(section.rawValue).png"))
                r.close()
            }
        }
    }
}
