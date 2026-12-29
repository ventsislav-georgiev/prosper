import AppKit
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3198: made-up programs, dch masters and labels, and how often each was asked. No real list, no dch, no socket.
private final class MadeUpDch: @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [ProcessRow] = [], _names: [Int32: String] = [:], _labels: [Int32: String] = [:], _known: Set<String> = [], _time = 1_000.0
    private var _asked: [Int32] = [], _read: [Int32] = [], _runs = 0, _starts = 0, _lists = 0, _running = 0, _most = 0, _held = false, _onAsk: (@Sendable () -> Void)?
    private func with<Value>(_ body: () -> Value) -> Value { lock.withLock(body) }

    var rows: [ProcessRow] { get { with { _rows } } set { with { _rows = newValue } } }
    /// The masters that answer, by pid. Every program with the name dch that is not here says nothing.
    var names: [Int32: String] { get { with { _names } } set { with { _names = newValue } } }
    var labels: [Int32: String] { get { with { _labels } } set { with { _labels = newValue } } }
    var known: Set<String> { get { with { _known } } set { with { _known = newValue } } }
    var time: Double { get { with { _time } } set { with { _time = newValue } } }
    /// No socket answers while this is true.
    var held: Bool { get { with { _held } } set { with { _held = newValue } } }
    var onAsk: (@Sendable () -> Void)? { get { with { _onAsk } } set { with { _onAsk = newValue } } }
    var asked: [Int32] { with { _asked }.sorted() }
    var read: [Int32] { with { _read }.sorted() }
    var runs: Int { with { _runs } }
    /// Counted before the queue, where a second run would wait behind the first.
    var starts: Int { with { _starts } }
    var lists: Int { with { _lists } }
    var most: Int { with { _most } }

    func sessions(_ patience: TimeInterval = 5) -> ProcessSessions {
        ProcessSessions(calls: CallerSession(
            caller: { _ in nil }, isRunning: { _ in false },
            entry: { pid in
                self.rows.first { $0.id.pid == pid }.map { .init(seconds: $0.id.startSeconds, microseconds: $0.id.startMicroseconds, parent: $0.parentPID, isOurs: true) }
            },
            arguments: { pid in ["dch", "--master-of", "/Users/example/.dch/\(self.names[pid] ?? "silent-\(pid)").sock", "--", "claude"] },
            owner: { path in
                let name = String((path as NSString).lastPathComponent.dropLast(5))
                let pid = self.names.first { $0.value == name }?.key ?? Int32(name.dropFirst("silent-".count)) ?? 0
                self.with { self._asked.append(pid) }
                self.onAsk?()
                while self.held { usleep(1_000) }
                return self.names[pid] == nil ? nil : pid
            }, plain: { $0 }),
            label: { pid in self.with { self._read.append(pid); return self._labels[pid] } }, leader: { _ in 500 }, user: 501, patience: patience)
    }

    /// The folder's answer is the last thing before `find`, so a run is counted there.
    func tools(_ patience: TimeInterval = 5) -> ProcessSessionBook.Tools {
        ProcessSessionBook.Tools(sessions: sessions(patience), folders: {
            self.with { self._runs += 1; self._running += 1; self._most = max(self._most, self._running) }
            usleep(3_000)
            self.with { self._running -= 1 }
            return ["/Users/example/.dch"]
        }, rows: { self.with { self._lists += 1; return self._rows } }, known: { self.with { self._starts += 1; return self._known } }, now: { self.time })
    }
}

private let mega: UInt64 = 1 << 20
private func master(_ pid: Int32, parent: Int32 = 0) -> ProcessRow { fakeProcess(pid, parent: parent, name: "dch", memory: 2 * mega) }
private func text(_ row: ProcessRow) -> String { ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), .session).text }
private func texts(_ rows: [ProcessRow]) -> [Int32: String] { Dictionary(rows.map { ($0.id.pid, text($0)) }, uniquingKeysWith: { a, _ in a }) }

final class ProcessSessionLookTests: XCTestCase {
    /// api (10) > shell (11) > api-qa (12) > tests (13); 20 has no answer; 30 lost its parent.
    private let rows = [master(10), fakeProcess(11, parent: 10, memory: 3 * mega), master(12, parent: 11), fakeProcess(13, parent: 12, memory: 5 * mega),
                        master(20), fakeProcess(21, parent: 20), fakeProcess(30, parent: 1), fakeProcess(31, parent: 1)]
    private let names: [Int32: String] = [10: "api", 12: "api-qa"]

    private func look(_ rows: [ProcessRow]? = nil) -> ProcessSessionLook {
        let dch = MadeUpDch()
        (dch.rows, dch.names, dch.labels) = (rows ?? self.rows, names, [30: "api", 31: "somebody"])
        let found = dch.sessions().find(dch.rows, folders: ["/Users/example/.dch"], known: ["api"])
        return ProcessSessionLook(found, rows: dch.rows)
    }
    private func filled(_ rows: [ProcessRow], _ look: ProcessSessionLook) -> [ProcessRow] {
        var rows = rows
        ProcessSessionLook.fill(look, &rows)
        return rows
    }

    func testTheNearestMasterTheOneWithoutANameAndTheLabel() {
        let all = filled(rows, look())
        XCTAssertEqual(texts(all), [10: "api", 11: "api", 12: "api-qa", 13: "api-qa", 20: "", 21: "", 30: "says api", 31: ""])
        XCTAssertEqual(all.first?.session?.tip, "api: 2 programs, 5 MB together", "the program that only says so is not counted")
        XCTAssertEqual(all.last { $0.id.pid == 13 }?.session?.tip, "api-qa: 2 programs, 7 MB together")
        XCTAssertTrue(look().session(of: rows[6].id) == nil, "it does not belong there")
        XCTAssertEqual(look().session(of: rows[1].id)?.programs, 2)
    }

    func testWhatACellSays() {
        let all = filled(rows, look())
        func cell(_ pid: Int32) -> ProcessCellContent? {
            all.first { $0.id.pid == pid }.map { ProcessCellContent(FlatRow(row: $0, depth: 0, hasChildren: false, isOpen: false), .session) }
        }
        XCTAssertEqual(cell(11)?.note, "api: 2 programs, 5 MB together")
        XCTAssertTrue(cell(11).map { $0.hint == nil } ?? false, "drawn as a sure one")
        XCTAssertEqual(cell(30)?.hint, "Its parent has ended. It says it was started by api.", "a hint: drawn dim")
        XCTAssertTrue(cell(30).map { $0.note == nil } ?? false)
        XCTAssertTrue(cell(21).map { $0.text.isEmpty && $0.hint == nil && $0.note == nil } ?? false, "empty, and no tooltip")
        let spec = ProcessColumn.session.spec
        XCTAssertEqual([spec.title, spec.name], ["Agent Session", "Agent Session"])
        XCTAssertFalse(spec.isUsual || ProcessColumn.session.addsUp)
        XCTAssertEqual(ProcessColumn.session.group, .process)
    }

    func testAPidThatAnotherProgramHasNow() {
        let look = look()
        var later = rows
        later[1] = fakeProcess(11, parent: 10, start: 99)
        XCTAssertEqual(texts(filled(later, look))[11], "")
        XCTAssertEqual(filled(later, look).first?.session?.programs, 1)
        ProcessSessionLook.fill(nil, &later)
        XCTAssertTrue(later.allSatisfy { $0.session == nil })
    }

    func testMemoryThatIsNotKnown() {
        var some = rows
        some[1] = fakeProcess(11, parent: 10, cpu: nil)
        XCTAssertEqual(filled(some, look(some)).first?.session?.tip, "api: 2 programs, at least 2 MB together")
        some[0] = fakeProcess(10, name: "dch", cpu: nil)
        XCTAssertEqual(filled(some, look(some)).first?.session?.tip, "api: 2 programs, memory not known")
        some.remove(at: 1)
        some[0] = master(10)
        XCTAssertEqual(filled(some, look(some)).first?.session?.tip, "api: 1 program, 2 MB")
    }

    func testEmptyCellsComeLastBothWays() {
        let all = filled(rows, look()), spec = ProcessColumn.session.spec
        XCTAssertEqual(spec.sorted(all, true).map(text), ["api", "api", "api-qa", "api-qa", "says api", "", "", ""])
        XCTAssertEqual(spec.sorted(all, false).map(text), ["says api", "api-qa", "api-qa", "api", "api", "", "", ""])
    }

    @MainActor
    func testTheStatusBarNamesTheSession() {
        let numbers = ProcessStatusNumbers()
        func said(_ session: ProcessRowSession) -> String {
            numbers.take(ProcessListNumbers(selectedMemory: Double(3 * mega), selectedSession: session))
            return ProcessStatusBar.fields(numbers, selected: 1, on: [.selectedMemory]).first?.text ?? ""
        }
        var session = ProcessRowSession(name: "api", master: rows[0].id), long = ProcessRowSession(name: String(repeating: "x", count: 64), master: rows[0].id)
        (session.programs, session.memory, long.memory) = (3, Double(5 * mega), Double(5 * mega))
        let whole = said(session)
        session.untold = 1
        let list = [whole, said(session), said(long)] + ProcessStatusBar.fields(numbers, selected: 1, on: [.selected]).map(\.text)
        XCTAssertEqual(list, ["Selected memory: 3 MB (all of api: 5 MB)", "Selected memory: 3 MB (all of api: at least 5 MB)",
                              "Selected memory: 3 MB (all of \(String(repeating: "x", count: 23))\u{2026}: 5 MB)", "Selected: 1"])
    }

    /// 700 programs, 40 sessions: what a reading takes longer for it.
    func testTheTimeOfTheJoin() {
        var rows = (0..<40).map { master(Int32(1_000 + $0)) }, names: [Int32: String] = [:]
        for row in rows { names[row.id.pid] = "s\(row.id.pid)" }
        for n in 0..<660 { rows.append(fakeProcess(Int32(2_000 + n), parent: Int32(1_000 + n % 40))) }
        let dch = MadeUpDch()
        (dch.rows, dch.names) = (rows, names)
        let look = ProcessSessionLook(dch.sessions().find(rows, folders: ["/Users/example/.dch"], known: []))
        let times = (0..<30).map { _ in ContinuousClock().measure { ProcessSessionLook.fill(look, &rows) } }.sorted()
        let least = times.first ?? .seconds(9)
        print("#3198 join of 700 rows, 40 masters: least \(least), middle \(times[times.count / 2])")
        XCTAssertEqual(rows.count { $0.session != nil }, 700)
        XCTAssertLessThan(least, .milliseconds(ProcessInfo.processInfo.environment["CI"] == nil ? 2 : 10))
    }
}

/// When the sessions are looked for.
@MainActor
final class ProcessSessionBookTests: XCTestCase {
    private let rows = [master(10), fakeProcess(11, parent: 10, name: "node", memory: 3 * mega), master(12), fakeProcess(13, parent: 12, name: "make"),
                        fakeProcess(30, parent: 1, name: "left"), fakeProcess(40, name: "other")]

    @MainActor private final class Rig {
        let dch = MadeUpDch(), feed: ProcessFeed, model: ProcessInspectorModel, book = ProcessSessionBook()
        var answers = 0
        init(_ rows: [ProcessRow], columns: [ProcessColumn] = [.name, .session], patience: TimeInterval = 5) {
            feed = ProcessFeed(rows)
            model = feed.model(columns: columns)
            (dch.rows, dch.names, dch.labels) = (rows, [10: "api", 12: "api-qa"], [30: "api"])
            book.tools = dch.tools(patience)
            book.isWanted = { [weak self] in self?.model.wantsSessions ?? false }
            book.onAnswer = { [weak self] in self?.answers += 1; self?.model.sessionsChanged() }
            model.sessions = book
        }
        func next() async {
            let waits = feed.waits.count
            feed.go()
            await eventually("a reading") { self.feed.waits.count > waits }
        }
        var texts: [Int32: String] { Dictionary(model.rows.map { ($0.id.pid, text($0.row)) }, uniquingKeysWith: { a, _ in a }) }
        func rest() async { await eventually("no run") { !self.book.isRunning } }
    }
    private func rig(columns: [ProcessColumn] = [.name, .session], patience: TimeInterval = 5) async -> Rig {
        let r = Rig(rows, columns: columns, patience: patience)
        addTeardownBlock { @MainActor in r.dch.held = false; r.model.stop(); await r.rest() }
        r.model.start()
        await eventually("first") { r.feed.waits.count == 1 }
        await r.rest()
        return r
    }
    private let all: [Int32: String] = [10: "api", 11: "api", 12: "api-qa", 13: "api-qa", 30: "says api", 40: ""]

    func testNothingIsAskedWhileTheColumnIsOff() async {
        let r = await rig(columns: [.name, .memory])
        await r.next()
        XCTAssertEqual([r.dch.runs, r.dch.lists, r.dch.asked.count, r.dch.read.count, r.answers], [0, 0, 0, 0, 0])
        XCTAssertTrue(r.model.rows.allSatisfy { $0.row.session == nil })
        let reads = r.feed.reads
        r.model.setShown(.session, true)
        await eventually("the answer") { r.texts == self.all }
        XCTAssertEqual(r.feed.reads, reads + 1, "read at once")
        XCTAssertEqual(r.dch.lists, 0, "the rows are those of the reading")
        r.model.setShown(.session, false)
        XCTAssertTrue(r.model.rows.allSatisfy { $0.row.session == nil } && r.book.last == nil, "at once")
        await r.rest()
        let runs = r.dch.runs
        await r.next()
        await r.next()
        XCTAssertEqual(r.dch.runs, runs, "and nothing more is asked")
    }

    func testACoveredWindowAsksNothing() async {
        let r = await rig()
        let runs = r.dch.runs
        r.model.isCovered = true
        await r.next()
        await r.next()
        await r.rest()
        XCTAssertEqual(r.dch.runs, runs)
        r.model.isCovered = false
        await eventually("seen again") { r.dch.runs > runs }
    }

    func testOnOffAndOnQuicklyIsOneRunAtATime() async {
        let r = await rig(columns: [.name])
        r.dch.held = true
        for _ in 0..<4 {
            r.model.setShown(.session, true)
            await eventually("asked") { r.book.isRunning && r.feed.running == 0 }
            r.model.setShown(.session, false)
        }
        let waits = r.feed.waits.count
        r.model.setShown(.session, true)
        await eventually("read with the column") { r.feed.waits.count > waits }
        XCTAssertEqual([r.dch.starts, r.dch.runs], [1, 1], "the first one still waits for its answer")
        r.dch.held = false
        await eventually("the answer") { r.texts == self.all }
        await r.rest()
        XCTAssertEqual(r.dch.most, 1)
        XCTAssertEqual(r.dch.asked, [10, 12], "each once")
        XCTAssertEqual(r.dch.read, [30])
    }

    func testAnAnswerForAWindowThatIsGone() async {
        let r = await rig(columns: [.name])
        r.dch.held = true
        r.model.setShown(.session, true)
        await eventually("asked") { r.dch.asked.count == 2 }
        r.model.stop()
        r.dch.held = false
        await r.rest()
        XCTAssertEqual(r.answers, 0)
        XCTAssertTrue(r.book.last == nil)
    }

    func testADchThatNeverAnswersDoesNotHoldTheList() async {
        let r = await rig(patience: 3)
        XCTAssertEqual(r.texts, all)
        r.dch.held = true
        r.dch.time += 10
        await r.next()
        await eventually("asked again") { r.dch.asked.count == 4 }
        let reads = r.feed.reads
        r.feed.rows = rows + [fakeProcess(41, name: "new")]
        r.dch.rows = rows + [fakeProcess(41, name: "new")]
        await r.next()
        XCTAssertEqual(r.feed.reads, reads + 1, "the list goes on")
        XCTAssertEqual(r.model.rows.count, 7)
        XCTAssertEqual(r.texts[11], "api", "the old answer stays")
        await eventually("then it is empty") { r.texts[11] == "" }
        await r.rest()
        r.dch.time += 60
        await r.next()
        await r.rest()
        XCTAssertEqual(r.dch.asked.count, 4, "one that still has not answered is not asked again")
        r.dch.held = false
        for _ in 0..<60 where r.texts[11] != "api" {        // the late answer counts with the first reading after it
            try? await Task.sleep(for: .milliseconds(50))
            await r.next()
        }
        XCTAssertEqual(r.texts[11], "api", "and counts, or it is asked again")
    }

    func testMastersAreAskedEveryTenSecondsAndANewOneAtOnce() async {
        let r = await rig()
        r.dch.time += 9.9
        await r.next()
        await r.rest()
        XCTAssertEqual(r.dch.asked, [10, 12])
        let more = rows + [master(50), fakeProcess(51, parent: 50)]
        (r.feed.rows, r.dch.rows, r.dch.names) = (more, more, [10: "api", 12: "api-qa", 50: "web"])
        await r.next()
        await eventually("the new one") { r.texts[51] == "web" }
        XCTAssertEqual(r.dch.asked, [10, 12, 50], "at once, and only that one")
        await r.rest()
        let less = more.filter { $0.id.pid != 12 }
        (r.feed.rows, r.dch.rows) = (less, less)
        await r.next()
        await eventually("one that ended") { r.texts[13] == "" }
        await r.rest()
        r.dch.time += 0.2
        await r.next()
        await r.rest()
        XCTAssertEqual(r.dch.asked, [10, 10, 12, 50], "ten seconds after its last time")
        XCTAssertEqual(r.dch.read, [30], "a label once, however often the list is read")
    }

    func testALabelIsReadOnceAndKnownWhenItsNameIs() async {
        let r = await rig()
        let late = fakeProcess(31, parent: 1), more = rows + [late]
        r.dch.labels = [30: "api", 31: "old-one"]
        (r.feed.rows, r.dch.rows) = (more, more)
        await r.next()
        await r.rest()
        XCTAssertEqual(r.texts[31], "", "nobody knows that name")
        XCTAssertFalse("\(String(describing: r.book.last))".contains("old-one"))
        r.dch.known = ["old-one"]
        await r.next()
        await eventually("dch knows it now") { r.texts[31] == "says old-one" }
        XCTAssertEqual(r.dch.read, [30, 31])
        let again = rows + [fakeProcess(31, parent: 1, start: 99)]
        (r.feed.rows, r.dch.rows) = (again, again)
        await r.next()
        await r.rest()
        XCTAssertEqual(r.dch.read, [30, 31, 31], "another program with that pid")
    }

    func testAMasterThatEndsWhileItsAnswerIsOnTheWay() async {
        let r = await rig(columns: [.name])
        r.dch.onAsk = { [dch = r.dch] in dch.rows = dch.rows.filter { $0.id.pid != 10 } }
        r.model.setShown(.session, true)
        await eventually("the answer") { r.answers > 0 }
        XCTAssertEqual(r.texts, [10: "", 11: "", 12: "api-qa", 13: "api-qa", 30: "", 40: ""])
    }

    func testTheSumUnderASearchAndTheSearchForAName() async {
        let r = await rig()
        r.model.type("node")
        await eventually("found") { r.model.rows.map(\.id.pid) == [10, 11] || r.model.rows.map(\.id.pid) == [11] }
        XCTAssertEqual(r.model.rows.last?.row.session?.tip, "api: 2 programs, 5 MB together", "of all programs")
        r.model.type("says api")
        await eventually("found by the column") { r.model.rows.map(\.id.pid) == [30] }
        r.model.setShown(.session, false)
        await eventually("not by a column that is not there") { r.model.rows.isEmpty }
    }

    func testTheSelectionOfOneSession() async {
        let r = await rig()
        r.model.frame.change { $0.fields = [.selectedMemory] }
        func said(_ pids: Set<Int32>) -> String? {
            r.model.actions.select(rows.map(\.id).filter { pids.contains($0.pid) })
            r.model.tellList()
            return r.model.frame.numbers.list.selectedSession?.name
        }
        XCTAssertEqual([said([11]), said([10, 11])], ["api", "api"])
        XCTAssertEqual(ProcessStatusBar.fields(r.model.frame.numbers, selected: 2, on: [.selectedMemory]).first?.text, "Selected memory: 5 MB (all of api: 5 MB)")
        XCTAssertEqual([said([10, 12]), said([11, 40]), said([11, 30]), said([30]), said([40]), said([])], [nil, nil, nil, nil, nil, nil])
        r.model.frame.change { $0.fields = [.selected] }
        XCTAssertTrue(said([10, 11]) == nil, "the field is off")
    }

    func testSavedWithTheColumn() async {
        let r = await rig()
        let table = r.model.shot().table(false)
        XCTAssertEqual(table.titles, ["Name", "Agent Session"])
        XCTAssertEqual(table.rows.map { $0.cells.last ?? "?" }.sorted(), ["", "api", "api", "api-qa", "api-qa", "says api"], "as it is shown")
    }

    func testALongNameInANarrowColumn() {
        let name = String(repeating: "a", count: 64)
        var row = fakeProcess(11)
        row.session = ProcessRowSession(name: name, master: row.id)
        let cell = ProcessCell(.session) { _ in }, content = ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), .session)
        cell.frame = NSRect(x: 0, y: 0, width: 60, height: 20)
        _ = cell.show(content, ProcessTableLook(generation: 1))
        cell.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell.label.stringValue, name)
        XCTAssertEqual(cell.label.lineBreakMode, .byTruncatingTail)
        XCTAssertLessThanOrEqual(cell.label.frame.maxX, 60)
        XCTAssertTrue(cell.label.toolTip?.hasPrefix(name + ":") ?? false, "the tooltip has all of it")
    }

    // MARK: the window of one program

    @MainActor private final class Windows {
        let main = ProcessInspectorWindow(), dch = MadeUpDch(), feed: ProcessFeed, fake = DetailFake()
        init(_ rows: [ProcessRow]) {
            feed = ProcessFeed(rows)
            (dch.rows, dch.names, dch.labels) = (rows, [10: "api", 12: "api-qa"], [30: "api"])
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            main.makeModel = { [unowned self] in feed.model(columns: [.name]) }
            main.details.present = { _ in }
            main.details.rememberFrame = { _, _ in }
            main.details.keepFrame = { _ in }
            main.details.isCovered = { _ in false }
            main.details.sessions.tools = dch.tools()
            main.details.makeModel = { [unowned self] row, reading in
                let fake = fake, main = main
                return ProcessDetailModel(row: row, reading: reading, source: fake.source, icon: { _, _ in nil }, isFed: { [weak main] in main?.details.isFed() ?? false },
                                          pause: { _ in try await fake.wait() }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
            }
            main.extLive = true
        }
    }
    private func windows(_ chosen: ProcessRow) -> Windows {
        let w = Windows(rows)
        w.fake.look = .there(chosen, parent: nil)
        addTeardownBlock { @MainActor in w.dch.held = false; w.main.extLive = false; await eventually("no run") { !w.main.details.sessions.isRunning } }
        return w
    }

    func testTheWindowOfAProgramAsksForItself() async throws {
        let w = windows(rows[1]), book = w.main.details.sessions
        XCTAssertTrue(w.main.details.open(rows[1]) == nil)
        let model = try XCTUnwrap(w.main.details.model(rows[1].id))
        XCTAssertTrue(model.general.session == nil, "no line before the answer")
        await eventually("its line") { model.general.session == "api: 2 programs, 5 MB together" }
        XCTAssertEqual(w.dch.lists, 1, "all programs were read for it")
        let before = w.dch.runs
        await eventually("waits") { w.fake.waits == 1 }
        w.fake.go()
        await eventually("waits again") { w.fake.waits == 2 }
        XCTAssertEqual(w.dch.runs, before, "not twice in five seconds")
        model.turn(to: .statistics)
        w.dch.time += 5
        w.fake.go()
        await eventually("waits again") { w.fake.waits == 3 }
        XCTAssertEqual(w.dch.runs, before, "another page")
        model.turn(to: .general)
        await eventually("back on it") { w.dch.runs == before + 1 }
        w.main.details.window(rows[1].id)?.close()
        await eventually("no run") { !book.isRunning }
        XCTAssertTrue(book.last == nil, "nothing is kept or published for a window that is gone")
    }

    func testAProgramWithoutASessionHasNoLine() async throws {
        for row in [rows[4], rows[5]] {         // one only says so, the other has none
            let w = windows(row)
            XCTAssertTrue(w.main.details.open(row) == nil)
            let model = try XCTUnwrap(w.main.details.model(row.id))
            await eventually("the answer") { w.main.details.sessions.last != nil }
            XCTAssertTrue(model.general.session == nil, row.name)
        }
    }

    /// The main window reads for both; its own list has no such column and no such value.
    func testTheMainWindowAsksForTheWindowOfAProgram() async throws {
        let w = windows(rows[1])
        w.main.show()
        await eventually("first") { w.feed.waits.count == 1 }
        XCTAssertEqual(w.dch.runs, 0)
        XCTAssertTrue(w.main.details.open(rows[1]) == nil)
        w.feed.go()
        let model = try XCTUnwrap(w.main.details.model(rows[1].id))
        await eventually("its line") { model.general.session == "api: 2 programs, 5 MB together" }
        XCTAssertEqual(w.dch.lists, 0, "with the rows of the main window")
        XCTAssertTrue(w.main.model?.rows.allSatisfy { $0.row.session == nil } ?? false)
        w.main.details.window(rows[1].id)?.close()
        XCTAssertTrue(w.main.details.sessions.last == nil)
        await eventually("no run") { !w.main.details.sessions.isRunning }
        w.main.model?.setShown(.session, true)
        await eventually("its own column") { w.main.model?.rows.contains { text($0.row) == "says api" } ?? false }
        w.main.window?.close()
        XCTAssertTrue(w.main.details.sessions.last == nil)
    }

    func testOnlyTheRealWindowHasTheRealTools() {
        XCTAssertTrue(ProcessInspectorWindow().details.sessions.tools == nil)
    }

    // MARK: pictures

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3198"), cacheDir: tempDir("3198-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        let names: [Int32: String] = [10: "api", 12: "api-qa"]
        var many = rows
        for n in 0..<12 { many.append(fakeProcess(Int32(60 + n), parent: n % 2 == 0 ? 11 : 13, name: "worker \(n)", memory: UInt64(40 + n) * mega)) }
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let feed = ProcessFeed(many), model = feed.model(columns: [.name, .pid, .memory, .session, .user], coloursOff: []), book = ProcessSessionBook()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 520), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let dch = MadeUpDch()
            (dch.rows, dch.names, dch.labels) = (many, names, [30: "api"])
            (book.tools, book.isWanted, book.onAnswer) = (dch.tools(), { [weak model] in model?.wantsSessions ?? false }, { [weak model] in model?.sessionsChanged() })
            model.sessions = book
            model.frame.change { $0.fields = [.cpu, .used, .selected, .selectedMemory] }
            window.contentView = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, true))
            window.contentView?.appearance = NSApp?.appearance
            model.start()
            await eventually("the answer") { model.rows.contains { $0.row.session?.name == "api-qa" } }
            model.actions.select([many[0].id, many[1].id])
            model.tellList()
            try await save(window, dir.appendingPathComponent("look-\(theme)-list.png"))
            let tips = model.rows.prefix(20).map { row -> String in
                let content = ProcessCellContent(row, .session)
                return "\(row.row.name) | \(content.text) | \(content.hint ?? content.note ?? "no tooltip")"
            }
            try tips.joined(separator: "\n").write(to: dir.appendingPathComponent("look-tooltips.txt"), atomically: true, encoding: .utf8)
            model.stop()
            window.contentView = nil

            let w = windows(rows[1])
            XCTAssertTrue(w.main.details.open(rows[1]) == nil)
            let detail = try XCTUnwrap(w.main.details.model(rows[1].id)), own = try XCTUnwrap(w.main.details.window(rows[1].id))
            await eventually("asked") { detail.general.session != nil && !w.main.details.sessions.isRunning }
            own.contentView?.appearance = NSApp?.appearance
            own.setContentSize(NSSize(width: 776, height: 600))
            try await save(own, dir.appendingPathComponent("look-\(theme)-general.png"))
        }
    }
    private func save(_ window: NSWindow, _ file: URL) async throws {
        let view = try XCTUnwrap(window.contentView)
        for _ in 0..<8 { view.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: picture)
        try picture.representation(using: .png, properties: [:])?.write(to: file)
    }
}
