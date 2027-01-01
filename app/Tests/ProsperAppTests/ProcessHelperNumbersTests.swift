import Darwin
import Foundation
import ProcessHelperCore
@testable import ProcessHelperAppSide
@testable import ProcessHelperService
@testable import ProsperApp
@testable import StatsCore
import XCTest

/// #3201: the root helper's numbers in the list of all programs. No helper runs: its answers are made here.
@MainActor
final class ProcessHelperNumbersTests: XCTestCase {
    /// One program as the helper tells it; the layout is in ProcessHelperReads.swift.
    private struct Told {
        var pid: Int32 = 70, unique: UInt64 = 700, state: UInt32 = 2
        var memory: UInt64 = 4_096, read: UInt64 = 10, written: UInt64 = 20, energy: UInt64 = 3_000_000_000
        var user = Told.ticks(2), system = Told.ticks(1), resident: UInt64 = 8_192, threads: Int32 = 5, running: Int32 = 1, switches: Int32 = 100

        static func ticks(_ seconds: Double) -> UInt64 { UInt64((seconds * 1_000_000_000 / ProcSampler.machToNS).rounded()) }

        var entry: Data {
            var data = Data()
            func put<Value>(_ value: Value) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
            put(pid); put(Int32(3)); put(unique); put(state); put(memory); put(read); put(written); put(energy)
            var task = proc_taskinfo()
            (task.pti_total_user, task.pti_total_system, task.pti_resident_size) = (user, system, resident)
            (task.pti_threadnum, task.pti_numrunning, task.pti_csw, task.pti_virtual_size) = (threads, running, switches, 1 << 30)
            put(task)
            while data.count > 52, data.last == 0 { data.removeLast() }
            return data
        }
    }

    /// The kernel as the app sees it: 70 is another user's, 7 is the person's own.
    private final class Mac: @unchecked Sendable {
        var time = 100.0
        var pids: [Int32] = [70]
        var usages: [Int32: ProcessUsage] = [:], uniques: [Int32: UInt64] = [70: 700, 7: 7]
        var uniqueCalls = 0

        var source: ProcessSource {
            var source = ProcessSource(
                now: { self.time },
                list: { self.pids.map { ProcessRecord(id: ProcessIdentity(pid: $0, startSeconds: 10, startMicroseconds: 0), parentPID: 1,
                                                      userID: $0 == 7 ? 501 : 0, state: .running, nice: 0, shortName: "tool") } },
                usage: { self.usages[$0] }, path: { _ in nil }, userName: { _ in nil })
            source.uniqueID = { self.uniqueCalls += 1; return self.uniques[$0] }
            return source
        }
    }

    private func answer(_ told: Told..., at time: Double = 100) -> ProcessHelperNumbers { ProcessHelperNumbers(told.map(\.entry), time: time) }
    private func text(_ column: ProcessColumn, _ row: ProcessRow) -> String? { column.spec.text(row) }

    // MARK: the bytes

    func testAWholeEntry() throws {
        let program = try XCTUnwrap(answer(Told()).program(70))
        XCTAssertEqual(program.uniqueID, 700)
        XCTAssertEqual(program.usage.cpuTicks, Told.ticks(2) + Told.ticks(1))
        XCTAssertEqual(program.usage.systemTicks, Told.ticks(1))
        XCTAssertEqual([program.usage.memory, program.usage.diskRead, program.usage.diskWritten, program.usage.energy], [4_096, 10, 20, 3_000_000_000])
        XCTAssertEqual(program.usage.residentMemory, 8_192)
        XCTAssertTrue(program.usage.peakMemory == nil && program.usage.wakeups == nil && program.usage.fastTicks == nil, "not told")
        XCTAssertEqual(program.task.threads, 5)
        XCTAssertEqual(program.task.running, 1)
        XCTAssertEqual(program.task.switches, 100)
        XCTAssertEqual(program.task.virtualSize, 1 << 30)
    }

    func testWhatWasNotReadIsNotZero() throws {
        let none = try XCTUnwrap(answer(Told(state: 0)).program(70)).usage
        XCTAssertTrue([none.memory, none.diskRead, none.diskWritten, none.energy].allSatisfy { $0 == nil })
        XCTAssertGreaterThan(none.cpuTicks, 0)
        let old = try XCTUnwrap(answer(Told(state: 1)).program(70)).usage
        XCTAssertEqual(old.memory, 4_096)
        XCTAssertTrue(old.energy == nil)
    }

    func testABadEntryIsLeftOut() {
        let good = Told(pid: 7, unique: 7)
        for (what, entry) in [
            ("empty", Data()), ("short", Told().entry.prefix(51)), ("long", Told().entry + Data(repeating: 0, count: 200)),
            ("pid 1", Told(pid: 1).entry), ("pid 0", Told(pid: 0).entry), ("a negative pid", Told(pid: -70).entry), ("no id", Told(unique: 0).entry),
            ("state 3", Told(state: 3).entry), ("state max", Told(state: .max).entry), ("CPU time past the end", Told(user: .max, system: 1).entry),
            ("negative threads", Told(threads: -1).entry), ("negative running", Told(running: .min).entry),
        ] as [(String, Data)] {
            let all = ProcessHelperNumbers([entry, good.entry], time: 1)
            XCTAssertEqual(all.count, 1, what)
            XCTAssertTrue(all.program(7) != nil, what)
        }
        XCTAssertEqual(ProcessHelperNumbers([Told().entry.prefix(52)], time: 1).count, 1, "all zeros after the head are not sent")
        let twice = answer(Told(), good, Told(unique: 701), Told())
        XCTAssertTrue(twice.program(70) == nil, "which of them is true is not known")
        XCTAssertTrue(twice.program(7) != nil)
    }

    /// The largest numbers there are, through every column, the Statistics page and the rates.
    func testTheLargestNumbersBreakNothing() throws {
        let mac = Mac()
        var table = ProcessTable(source: mac.source), statistics = ProcessStatistics()
        let huge = Told(memory: .max, read: .max, written: .max, energy: .max, user: .max - 5, system: 5, resident: .max, threads: .max, running: .max, switches: .max)
        for (told, time) in [(Told(), 100.0), (huge, 101), (huge, 102), (Told(), 103)] {
            mac.time = time
            let row = try XCTUnwrap(table.read(.task, helped: answer(told, at: time))?.first)
            for column in ProcessColumn.allCases { _ = (column.spec.text(row), column.spec.missing(row, isOwn: false)) }
            statistics.take(row)
            XCTAssertGreaterThan(statistics.lines([]).count, 0)
            _ = ProcessLeaders.of([row])
        }
    }

    // MARK: the join

    func testItFillsWhatMacOSRefuses() throws {
        let mac = Mac()
        var table = ProcessTable(source: mac.source)
        let bare = try XCTUnwrap(table.read(.task)?.first)
        XCTAssertTrue(bare.numbers == nil)
        XCTAssertEqual(bare.task, .refused)
        XCTAssertEqual(mac.uniqueCalls, 0, "without an answer nothing more is asked of macOS")
        let row = try XCTUnwrap(table.read(.task, helped: answer(Told()))?.first), numbers = try XCTUnwrap(row.numbers)
        XCTAssertEqual(numbers.cpuSeconds, 3, accuracy: 0.001)
        XCTAssertEqual(numbers.systemSeconds, 1, accuracy: 0.001)
        XCTAssertEqual([numbers.memory, numbers.diskRead, numbers.diskWritten], [4_096, 10, 20])
        XCTAssertEqual(numbers.residentMemory, 8_192)
        XCTAssertEqual(numbers.energy ?? 0, 3, accuracy: 0.001)
        XCTAssertEqual(row.task.value?.threads, 5)
        XCTAssertEqual(table.read([], helped: answer(Told()))?.first?.task, .notAsked, "threads only when they are asked for")
    }

    func testTheAppsOwnNumbersAlwaysWin() throws {
        let mac = Mac()
        mac.pids = [7]
        mac.usages[7] = ProcessUsage(cpuTicks: Told.ticks(9), memory: 1, diskRead: 2, diskWritten: 3)
        var table = ProcessTable(source: mac.source)
        let numbers = try XCTUnwrap(table.read([], helped: answer(Told(pid: 7, unique: 7)))?.first?.numbers)
        XCTAssertEqual(numbers.cpuSeconds, 9, accuracy: 0.001)
        XCTAssertEqual(numbers.memory, 1)
        XCTAssertFalse(numbers.isPartial)
        XCTAssertEqual(mac.uniqueCalls, 0)
    }

    /// The pid was given to another program between the answer and the list.
    func testAnotherProgramWithTheSamePID() {
        let mac = Mac()
        var table = ProcessTable(source: mac.source)
        mac.uniques[70] = 701
        for _ in 0..<2 { XCTAssertTrue(table.read([], helped: answer(Told()))?.first.map { $0.numbers == nil } ?? false) }
        XCTAssertTrue(table.read([], helped: answer(Told(unique: 701)))?.first?.numbers != nil)
        XCTAssertEqual(mac.uniqueCalls, 1, "asked once for each program")
        mac.uniques[71] = nil
        mac.pids = [71]
        XCTAssertTrue(table.read([], helped: answer(Told(pid: 71)))?.first.map { $0.numbers == nil } ?? false, "macOS does not tell who it is")
    }

    func testWhatIsNotToldIsADash() throws {
        let mac = Mac()
        var table = ProcessTable(source: mac.source)
        _ = table.read([], helped: answer(Told()))
        mac.time = 102
        var row = try XCTUnwrap(table.read([], helped: answer(Told(user: Told.ticks(3)), at: 102))?.first)
        for column in [ProcessColumn.peakMemory, .wakeups, .fastCores] {
            XCTAssertTrue(text(column, row) == nil, "\(column)")
            XCTAssertEqual(column.spec.missing(row, isOwn: false), ProcessColumnSpec.refused, "\(column)")
        }
        for column in [ProcessColumn.cpu, .memory, .disk, .energy] { XCTAssertTrue(text(column, row) != nil, "\(column)") }
        var statistics = ProcessStatistics()
        statistics.take(row)
        for line in statistics.lines([]) where [.peakMemory, .wakeups, .fastTime].contains(line.id) {
            XCTAssertTrue(line.value == nil, "\(line.id)")
            XCTAssertEqual(line.why, ProcessColumnSpec.refused, "\(line.id)")
        }

        // The usage was not read: CPU stays, the rest is a dash.
        mac.time = 104
        row = try XCTUnwrap(table.read([], helped: answer(Told(state: 0, user: Told.ticks(4)), at: 104))?.first)
        XCTAssertEqual(row.rates?.cpu ?? 0, 0.5, accuracy: 0.001)
        for column in [ProcessColumn.memory, .memoryChange, .disk, .diskRead, .diskWrite, .diskReadTotal, .energy] {
            XCTAssertTrue(text(column, row) == nil, "\(column)")
            XCTAssertEqual(column.spec.missing(row, isOwn: false), ProcessColumnSpec.refused, "\(column)")
        }
        statistics.take(row)
        for line in statistics.lines([]) where [.memory, .diskRead, .diskTotal, .diskAverageRate].contains(line.id) {
            XCTAssertEqual(line.why, ProcessColumnSpec.refused, "\(line.id)")
        }
    }

    // MARK: rates

    func testRatesComeFromTwoAnswers() {
        let mac = Mac()
        var table = ProcessTable(source: mac.source)
        func read(_ cpu: Double, _ disk: UInt64, answered: Double, at time: Double) -> ProcessRates? {
            mac.time = time
            return table.read([], helped: answer(Told(read: disk, user: Told.ticks(cpu)), at: answered))?.first?.rates
        }
        XCTAssertTrue(read(10, 0, answered: 100, at: 101) == nil)
        let first = read(11, 1_000, answered: 102, at: 103.9)
        XCTAssertEqual(first?.cpu ?? 0, 0.5, accuracy: 0.001, "over the time between the answers")
        XCTAssertEqual(first?.diskRead ?? 0, 500, accuracy: 0.001)
        XCTAssertTrue(first != nil && first?.wakeups == nil, "not told")
        XCTAssertEqual(read(11, 1_000, answered: 102, at: 105.8)?.cpu ?? 0, 0.5, accuracy: 0.001, "the same answer again")
        XCTAssertEqual(read(40, 1_000, answered: 102.2, at: 106)?.cpu ?? 0, 0.5, accuracy: 0.001, "too soon after it")
        XCTAssertEqual(read(15, 1_000, answered: 106, at: 107)?.cpu ?? 0, 1, accuracy: 0.001)
        XCTAssertTrue(read(14, 1_000, answered: 108, at: 109) == nil, "a counter that went back")
    }

    /// Helper, macOS itself, helper; helper, nobody, helper: every source is compared with itself.
    func testNoJumpWhenTheSourcesChange() throws {
        let mac = Mac()
        var table = ProcessTable(source: mac.source)
        func read(_ cpu: Double?, at time: Double) -> ProcessRow? {
            mac.time = time
            return table.read(.task, helped: cpu.map { answer(Told(user: Told.ticks($0), switches: Int32($0)), at: time) })?.first
        }
        XCTAssertTrue(read(10, at: 100)?.rates == nil)
        XCTAssertEqual(read(11, at: 102)?.rates?.cpu ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(table.read(.task, helped: answer(Told(user: Told.ticks(11), switches: 11), at: 102))?.first?.switchRate ?? 0, 0.5, accuracy: 0.001)

        mac.usages[70] = ProcessUsage(cpuTicks: Told.ticks(500), memory: 1, diskRead: 0, diskWritten: 0)
        XCTAssertTrue(read(13, at: 104)?.rates == nil, "macOS tells now: another source")
        mac.usages[70] = ProcessUsage(cpuTicks: Told.ticks(502), memory: 1, diskRead: 0, diskWritten: 0)
        XCTAssertEqual(read(15, at: 106)?.rates?.cpu ?? 0, 1, accuracy: 0.001)
        mac.usages[70] = nil
        XCTAssertTrue(read(1_000, at: 108)?.rates == nil, "and not any more")
        XCTAssertEqual(read(1_001, at: 110)?.rates?.cpu ?? 0, 0.5, accuracy: 0.001)

        let gone = try XCTUnwrap(read(nil, at: 112))
        XCTAssertTrue(gone.numbers == nil && gone.rates == nil && gone.switchRate == nil)
        let back = try XCTUnwrap(read(2_000, at: 114))
        XCTAssertTrue(back.numbers != nil && back.rates == nil && back.switchRate == nil)
        XCTAssertEqual(read(2_002, at: 116)?.rates?.cpu ?? 0, 1, accuracy: 0.001)
    }

    // MARK: when it is asked

    private final class Helper: @unchecked Sendable {
        private let lock = NSLock()
        private var _isOn = true, _isHeld = false, _entries: [Data]? = [Told().entry], _time = 100.0, _asked = 0, _given = 0, _ended = 0
        var isOn: Bool { get { lock.withLock { _isOn } } set { lock.withLock { _isOn = newValue } } }
        var isHeld: Bool { get { lock.withLock { _isHeld } } set { lock.withLock { _isHeld = newValue } } }
        var entries: [Data]? { get { lock.withLock { _entries } } set { lock.withLock { _entries = newValue } } }
        var time: Double { get { lock.withLock { _time } } set { lock.withLock { _time = newValue } } }
        var asked: Int { lock.withLock { _asked } }
        var given: Int { lock.withLock { _given } }
        var ended: Int { lock.withLock { _ended } }

        var source: ProcessHelperSource {
            ProcessHelperSource(isOn: { self.isOn }, numbers: {
                self.lock.withLock { self._asked += 1 }
                for _ in 0..<5_000 where self.isHeld { try? await Task.sleep(for: .milliseconds(2)) }
                return self.lock.withLock { self._given += 1; return self._entries }
            }, end: { self.lock.withLock { self._ended += 1 } }, now: { self.time })
        }
    }

    /// Waits until the answer to question `count` was given and taken.
    private func taken(_ helper: Helper, _ count: Int, by book: ProcessHelperBook? = nil) async {
        await eventually("answer \(count)") { helper.given >= count && book?.isAsking != true }
        try? await Task.sleep(for: .milliseconds(80))
    }

    func testTheGapIsTheHelpers() {
        XCTAssertEqual(ProcessHelperBook.gap, Double(HelperCall.Name.processNumbers.limits.gap) / 1_000_000_000)
    }

    func testByDefaultThereIsNoHelper() async {
        XCTAssertFalse(ProcessHelperSource.none.isOn())
        let helper = Helper()
        helper.isOn = false
        let book = ProcessHelperBook(helper.source)
        for _ in 0..<3 {
            helper.time += 2
            XCTAssertTrue(book.next(isSeen: true) == nil)
        }
        book.close()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(helper.asked, 0)
        XCTAssertEqual(helper.ended, 0)
    }

    func testOneQuestionAtATimeAndNotTooOften() async {
        let helper = Helper(), book = ProcessHelperBook(helper.source)
        defer { book.close() }
        helper.isHeld = true
        XCTAssertTrue(book.next(isSeen: true) == nil, "the reading does not wait")
        await eventually("asked") { helper.asked == 1 }
        helper.time = 110
        XCTAssertTrue(book.next(isSeen: true) == nil)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(helper.asked, 1, "the first one is on its way")
        helper.isHeld = false
        await taken(helper, 1, by: book)
        XCTAssertTrue(book.next(isSeen: true) != nil)
        await taken(helper, 2, by: book)
        helper.time = 110.3
        XCTAssertTrue(book.next(isSeen: true) != nil)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(helper.asked, 2, "less than half a second")
        helper.time = 110.6
        _ = book.next(isSeen: true)
        await eventually("asked again") { helper.asked == 3 }
    }

    func testAnOldAnswerCountsForTwoReadings() async {
        let helper = Helper(), book = ProcessHelperBook(helper.source)
        defer { book.close() }
        _ = book.next(isSeen: true)
        await taken(helper, 1, by: book)
        helper.entries = nil                // no answer from here on, as with `tooEarly`
        var seen: [Bool] = []
        for count in 2...4 {
            helper.time += 2
            seen.append(book.next(isSeen: true) != nil)
            await taken(helper, count, by: book)
        }
        XCTAssertEqual(seen, [true, true, false])
        helper.entries = [Told().entry]
        helper.time += 2
        _ = book.next(isSeen: true)
        await taken(helper, 5, by: book)
        helper.time += ProcessHelperBook.longest + 1
        XCTAssertTrue(book.next(isSeen: false) == nil, "the list stood still for long")
    }

    func testNothingIsAskedWhileNobodySees() async {
        let helper = Helper(), book = ProcessHelperBook(helper.source)
        defer { book.close() }
        for _ in 0..<3 {
            helper.time += 5
            _ = book.next(isSeen: false)
        }
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(helper.asked, 0)
    }

    func testClosedWithAnAnswerOnItsWay() async {
        let helper = Helper(), book = ProcessHelperBook(helper.source)
        helper.isHeld = true
        _ = book.next(isSeen: true)
        await eventually("asked") { helper.asked == 1 }
        book.close()
        XCTAssertEqual(helper.ended, 0, "#3302: a window of a single program may use the connection")
        helper.isHeld = false
        await taken(helper, 1, by: book)
        helper.time += 2
        XCTAssertTrue(book.next(isSeen: true) == nil)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(helper.asked, 1)
    }

    /// Off during a call and on again: the answer from before does not count.
    func testSwitchedOffWithAnAnswerOnItsWay() async {
        let helper = Helper(), book = ProcessHelperBook(helper.source)
        defer { book.close() }
        helper.isHeld = true
        _ = book.next(isSeen: true)
        await eventually("asked") { helper.asked == 1 }
        helper.isOn = false
        XCTAssertTrue(book.next(isSeen: true) == nil)
        XCTAssertEqual(helper.ended, 1)
        XCTAssertTrue(book.next(isSeen: true) == nil)
        XCTAssertEqual(helper.ended, 1, "once")
        helper.isOn = true
        helper.isHeld = false
        await taken(helper, 1, by: book)
        XCTAssertTrue(book.next(isSeen: false) == nil)
        _ = book.next(isSeen: true)
        await taken(helper, 2, by: book)
        XCTAssertTrue(book.next(isSeen: false) != nil)
    }

    // MARK: the window's reader

    /// There, gone, there again: numbers, dashes, numbers.
    func testTheListWithAHelperThatComesAndGoes() async throws {
        let mac = Mac(), helper = Helper()
        let reader = ProcessReader(source: nil, table: ProcessTable(source: mac.source), helper: helper.source, facts: NoFacts(), coalitions: NoGroups(),
                                   totals: nil, gpu: nil)
        defer { reader.close() }
        func read() async -> ProcessRow? {
            helper.time += 2
            mac.time = helper.time
            return await reader.read(FlatTree(), RowSearch(), [], isSeen: true)?.rows.first
        }
        var known: [Bool?] = []
        for count in 1...3 {
            known.append(await read().map { $0.numbers != nil })
            await taken(helper, count, by: reader.helper)
        }
        helper.isOn = false
        for _ in 0..<2 { known.append(await read().map { $0.numbers != nil }) }
        helper.isOn = true
        known.append(await read().map { $0.numbers != nil })
        await taken(helper, 4, by: reader.helper)
        let back = await read()
        known.append(back.map { $0.numbers != nil })
        XCTAssertEqual(known, [false, true, true, false, false, false, true])
        XCTAssertTrue(back != nil && back?.rates == nil, "a new base")
    }

    private struct NoFacts: ProcessFactReader {
        func signing(_ pid: Int32) -> ProcessAnswer<ProcessSigning> { .refused }
        func isSandboxed(_ pid: Int32) -> ProcessAnswer<Bool> { .refused }
        func responsible(_ pid: Int32) -> ProcessAnswer<Int32> { .refused }
        func ids(_ pid: Int32) -> ProcessAnswer<ProcessIDs> { .refused }
        func bundle(around program: String) -> ProcessBundle { ProcessBundle() }
    }
    private struct NoGroups: CoalitionReader {
        func usage(_ id: UInt64) -> ProcessAnswer<CoalitionUsage> { .refused }
    }

    func testTheModelAsksOnlyWhileItIsSeen() async {
        let helper = Helper(), feed = ProcessFeed([fakeProcess(1)]), model = feed.model(helper: helper.source)
        model.isCovered = true
        model.start()
        await eventually("read") { feed.waits.count == 1 }
        XCTAssertEqual(helper.asked, 0)
        helper.isHeld = true
        helper.time += 5
        model.isCovered = false
        await eventually("asked") { helper.asked == 1 }
        await eventually("read again") { feed.waits.count >= 2 }
        XCTAssertEqual(model.rows.count, 1, "the list does not wait")
        model.stop()
        helper.isHeld = false
        await taken(helper, 1)
        XCTAssertEqual(helper.asked, 1)
        XCTAssertEqual(helper.ended, 0)
    }

    /// The window is dropped without a `stop`.
    func testTheModelIsGoneDuringACall() async {
        let helper = Helper(), feed = ProcessFeed([fakeProcess(1)])
        var model: ProcessInspectorModel? = feed.model(helper: helper.source)
        helper.isHeld = true
        model?.start()
        await eventually("asked") { helper.asked == 1 }
        await eventually("read") { feed.waits.count >= 1 }
        weak var left = model
        model = nil
        await eventually("no model is left") { left == nil }
        helper.isHeld = false
        await taken(helper, 1)
        XCTAssertEqual([helper.asked, helper.ended], [1, 0])
    }

    // MARK: who gets them

    /// Every ctl command, extension and agent makes its rows with `ProcessTable.read(_:)`, which has no helper.
    func testOnlyTheWindowsReaderNamesTheHelper() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
        var named: Set<String> = [], count = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            count += 1
            if text.contains(#/ProcessHelper(Source|Book|Numbers|Client|Pages)\b|helped:/#.wordBoundaryKind(.simple)) { named.insert(file.lastPathComponent) }
        }
        XCTAssertGreaterThan(count, 500)
        XCTAssertEqual(named, ["ProcessHelperClient.swift", "ProcessHelperNumbers.swift", "ProcessTable.swift", "ProcessInspectorModel.swift",
                               "ProcessHelperPages.swift", "ProcessDetailWindow.swift", "ProcessHelperSourceOfClient.swift",
                               "ProcessHelperSwitch.swift", "ProcessSmallWindowReader.swift", "SocketListBook.swift",
                               "ProcessOthersEnd.swift",        // #3670: hands the client on to the run
                               "ProcessServicesRoot.swift",     // #3679: as HelperActing
                               "HelperActing.swift",     // #3667: an action goes over the client, and brings no facts
                               "ProcessConnectionClose.swift",   // #3678: the same
                               "ProcessDiskHelper.swift"])
    }

    // MARK: on this Mac

    /// The helper's own code reads a child of the test, as this user: the same time unit, the same id.
    func testTheHelpersNumbersAreTheOnesOfTheApp() throws {
        let child = try ProcessHelperChild("/bin/sh", ["-c", "i=0; while [ $i -lt 150000 ]; do i=$((i+1)); done; echo a; read x"])
        defer { child.end() }
        XCTAssertEqual(child.line(), "a")
        let reading = ProcessHelperReads.read(.processNumbers, person: getuid())
        let entries = try XCTUnwrap(HelperFrame.read(try XCTUnwrap(reading.data), HelperCall.Name.processNumbers.limits)).entries
        let all = ProcessHelperNumbers(entries, time: 1)
        XCTAssertEqual(all.count, entries.count, "no real entry is left out")
        let told = try XCTUnwrap(all.program(child.pid)), own = try XCTUnwrap(ProcessSource.live.usage(child.pid))
        XCTAssertEqual(told.uniqueID, ProcessSource.live.uniqueID(child.pid))
        XCTAssertGreaterThan(told.usage.cpuTicks, 0)
        XCTAssertEqual(Double(told.usage.cpuTicks), Double(own.cpuTicks), accuracy: Double(own.cpuTicks) * 0.2)
        XCTAssertEqual(Double(told.usage.systemTicks), Double(own.systemTicks), accuracy: Double(own.cpuTicks) * 0.2)
        XCTAssertTrue(ProcessSource.live.uniqueID(1) != nil, "macOS tells it of root's programs")
    }

    private final class Far: NSObject, ProcessHelperProtocol, NSXPCListenerDelegate, @unchecked Sendable {
        let entries: [Data]
        init(_ entries: [Data]) { self.entries = entries }
        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: ProcessHelperProtocol.self)
            connection.exportedObject = self
            connection.resume()
            return true
        }
        func helperInfo(reply: @escaping @Sendable (Int32, UInt32) -> Void) { reply(1, 1) }
        func act(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, fifth: UInt64,
                 reply: @escaping @Sendable (Int32, Data?) -> Void) {}
        func setReads(on: Bool, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64, reply: @escaping @Sendable (Int32) -> Void) {}
        func ask(groups: UInt32, number: UInt32, count: UInt32, first: UInt64, second: UInt64, third: UInt64, fourth: UInt64,
                 reply: @escaping @Sendable (Int32, Data?) -> Void) {
            var frame = HelperFrame.Writer(HelperCall.Name.processNumbers.limits)
            for entry in entries { _ = entry.withUnsafeBytes { frame.add($0) } }
            reply(HelperResult.done.rawValue, frame.data)
        }
    }

    /// What one answer about 1,300 programs costs; the numbers are in the log.
    func testTheCostOfOneAnswer() async throws {
        let mac = Mac(), pids = Array(Int32(100)..<1_400)
        mac.pids = pids
        for pid in pids { mac.uniques[pid] = UInt64(pid) }
        var source = mac.source
        source.uniqueID = { _ = LiveProcessFacts.uniqueID(getpid()); return UInt64($0) }
        var plain = ProcessTable(source: source), table = plain
        let far = Far(pids.map { Told(pid: $0, unique: UInt64($0)).entry }), listener = NSXPCListener.anonymous()
        listener.delegate = far
        listener.resume()
        defer { listener.invalidate() }
        let door = listener.endpoint
        let requirement = try ownCodeRequirement()
        let client = ProcessHelperClient(raisedHelperFlag(), limit: 20, pause: 0) { HelperLine.over(NSXPCConnection(listenerEndpoint: door), requirement, $0) }
        defer { client.end() }
        let clock = ContinuousClock()
        for round in 1...4 {
            let begun = clock.now
            let answered = await client.ask(.processNumbers)
            let sent = clock.now, entries = try XCTUnwrap(answered?.answer?.entries)
            let numbers = ProcessHelperNumbers(entries, time: Double(round))
            let decoded = clock.now
            _ = plain.read(.task)
            let bare = clock.now
            let rows = try XCTUnwrap(table.read(.task, helped: numbers))
            let joined = clock.now
            XCTAssertEqual(rows.filter { $0.numbers != nil }.count, 1_300)
            print("#3201 cost, round \(round): there and back \(sent - begun), decoded \(decoded - sent), "
                + "list without \(bare - decoded), with \(joined - bare)")
            XCTAssertLessThan(joined - begun, .seconds(10))
        }
    }
}
