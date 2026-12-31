import AppKit
import Darwin
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3089: what each group has used, as a row sets it. A group in `hung` gets no answer until it is taken out.
private final class FakeCoalitions: CoalitionReader, @unchecked Sendable {
    private let lock = NSLock()
    private var _answers: [UInt64: ProcessAnswer<CoalitionUsage>] = [:], _calls: [UInt64] = [], _hung: Set<UInt64> = [], _time = 100.0

    var answers: [UInt64: ProcessAnswer<CoalitionUsage>] { get { lock.withLock { _answers } } set { lock.withLock { _answers = newValue } } }
    var calls: [UInt64] { lock.withLock { _calls } }
    var hung: Set<UInt64> { get { lock.withLock { _hung } } set { lock.withLock { _hung = newValue } } }
    var time: Double { get { lock.withLock { _time } } set { lock.withLock { _time = newValue } } }

    func usage(_ coalition: UInt64) -> ProcessAnswer<CoalitionUsage> {
        lock.withLock { _calls.append(coalition) }
        while hung.contains(coalition) { usleep(1_000) }
        return answers[coalition] ?? .refused
    }
    func book(limit: Double = 10) -> ProcessGroupBook { ProcessGroupBook(self, limit: limit, now: { self.time }) }

    static func ticks(_ seconds: Double) -> UInt64 { UInt64((seconds * 1_000_000_000 / ProcSampler.machToNS).rounded()) }
    static func used(cpu: Double = 0, read: UInt64 = 0, written: UInt64 = 0, joules: Double = 0, lived: Double = 100) -> ProcessAnswer<CoalitionUsage> {
        .given(CoalitionUsage(cpuTicks: ticks(cpu), diskRead: read, diskWritten: written, energy: UInt64(joules * 1_000_000_000),
                              lived: UInt64(lived * 1_000_000_000)))
    }
}

/// Another user's process, whose numbers macOS refuses, or with `own` CPU seconds one of the person's.
private func member(_ pid: Int32, _ coalition: UInt64?, start: Int = 10, parent: Int32 = 0, own: Double? = nil, memory: UInt64 = 1 << 20,
                    state: ProcessState? = nil) -> ProcessRow {
    var row = ProcessRow(
        id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: own == nil ? 0 : 501, user: nil,
        state: state, nice: 0, name: "p\(pid)", path: nil,
        numbers: own.map { ProcessNumbers(cpuSeconds: $0, memory: memory, diskRead: 1, diskWritten: 1) }, rates: nil, age: 50)
    if let coalition { row.facts.ids = .given(ProcessIDs(unique: UInt64(pid), coalition: coalition)) }
    return row
}
private func content(_ row: ProcessRow?, _ column: ProcessColumn) -> ProcessCellContent? {
    row.map { ProcessCellContent(FlatRow(row: $0, depth: 0, hasChildren: false, isOpen: false), column, ownUser: 501) }
}
private let dash = ProcessCellContent.dash
private let refusedOther = ProcessColumnSpec.refusedOther

/// #3089: the groups of a reading and their rates.
final class ProcessGroupBookTests: XCTestCase {
    private typealias Fake = FakeCoalitions

    func testTheOnlyMemberShowsTheNumbersOfItsGroup() async {
        let fake = Fake(), book = fake.book()
        fake.answers[5] = Fake.used(cpu: 10, read: 1 << 20, written: 2 << 20, joules: 7_200, lived: 100)
        let first = await book.fill([member(1, 5)], .coalitions).first
        for column in [ProcessColumn.cpu, .cpuOfMac, .disk, .diskRead, .diskWrite, .power] {
            XCTAssertEqual(content(first, column)?.hint, ProcessColumnSpec.tooEarly, "\(column): one reading has no rate")
        }
        let totals: [ProcessColumn] = [.cpuTime, .cpuAverage, .diskReadTotal, .diskWrittenTotal, .energy, .diskTotal]
        XCTAssertEqual(totals.map { content(first, $0)?.text }, ["0:10.00", "10.0%", "1 MB", "2 MB", "2.0 Wh", "3 MB"],
                       "the average is over the group's 100 s, not the program's 50")
        XCTAssertEqual(totals.map { content(first, $0)?.note }, Array(repeating: "Counted by macOS for this program, with its ended helpers and earlier runs", count: 6))
        fake.time += 2
        fake.answers[5] = Fake.used(cpu: 13, read: (1 << 20) + 4_000, written: (2 << 20) + 6_000, joules: 7_201)
        let second = await book.fill([member(1, 5)], .coalitions).first
        XCTAssertEqual([ProcessColumn.cpu, .disk, .diskRead, .diskWrite, .power].map { content(second, $0)?.text },
                       ["150%", "5 KB/s", "2 KB/s", "3 KB/s", "500 mW"])
        XCTAssertTrue(content(second, .cpu)?.hint == nil)
        for column in [ProcessColumn.cpuSystem, .cpuProgram, .memory, .wakeups, .fastCores] {
            XCTAssertEqual(content(second, column)?.hint, refusedOther, "\(column) is not told of a group")
        }
    }

    func testSeveralMembersShareANumberAndSayIt() async {
        let fake = Fake(), book = fake.book()
        fake.answers[5] = Fake.used(cpu: 62)
        let rows = (1...4).map { member($0, 5) }
        let first = await book.fill(rows, .coalitions)
        XCTAssertEqual(content(first.last, .cpu)?.hint, "Shared by 4 processes")
        XCTAssertEqual(content(first.last, .cpuTime)?.hint, "Shared by 4 processes: 1:02.00 together")
        fake.time += 1
        fake.answers[5] = Fake.used(cpu: 62.123)
        let second = await book.fill(rows, .coalitions)
        XCTAssertEqual(second.map { content($0, .cpu)?.hint }, Array(repeating: "Shared by 4 processes: 12.3% together", count: 4))
        XCTAssertEqual(second.map { content($0, .cpu)?.text }, Array(repeating: dash, count: 4))
        XCTAssertEqual(ProcessColumn.cpu.spec.sorted(second + [member(9, 6, own: 1)], false).count, 5)
    }

    /// CPU of process 1 and what is said, second by second; the group uses one core more in each.
    private func seen(_ readings: [(time: Double, rows: [ProcessRow])]) async -> [String?] {
        let fake = Fake(), book = fake.book()
        var texts: [String?] = []
        for (time, rows) in readings {
            fake.time = time
            fake.answers[5] = Fake.used(cpu: time)
            let row = await book.fill(rows, .coalitions).first { $0.id.pid == 1 }
            let shown = content(row, .cpu)
            texts.append(shown?.text == dash ? shown?.hint : shown?.text)
        }
        return texts
    }

    func testAMemberThatComesOrGoesMakesOneDashAndNoJump() async {
        let one = [member(1, 5)], two = [member(1, 5), member(2, 5)], early = ProcessColumnSpec.tooEarly
        let texts = await seen([(1, one), (2, one), (3, two), (4, two), (5, one), (6, one)])
        XCTAssertEqual(texts, [early, "100%", "Shared by 2 processes: 100.0% together", "Shared by 2 processes: 100.0% together", early, "100%"])
        let between = await seen([(1, one), (2, one), (2.1, two), (2.5, one), (3, one)])
        XCTAssertEqual(between, [early, "100%", "Shared by 2 processes: 100.0% together", early, "100%"],
                       "one that came and went between two compared readings")
        let quick = await seen([(1, one), (2, one), (2.1, one)])
        XCTAssertEqual(quick, [early, "100%", "100%"], "too soon: the rate of before")
        var silent = member(2, nil, parent: 1)
        silent.facts.ids = .late
        let unsure = await seen([(1, one), (2, one), (3, one + [silent]), (4, one), (5, one)])
        XCTAssertEqual(unsure, [early, "100%", ProcessColumnSpec.notComing, early, "100%"], "one that may have been a member then")
    }

    /// The use jumps in 0.1 s: no rate is made from so short a time, neither now nor later.
    func testTwoReadingsCloseToEachOtherAreNotCompared() async {
        let fake = Fake(), book = fake.book()
        var texts: [String?] = []
        for (time, cpu) in [(1.0, 0.0), (2, 1), (2.1, 5), (4, 5)] {
            fake.time = time
            fake.answers[5] = Fake.used(cpu: cpu)
            texts.append(content(await book.fill([member(1, 5)], .coalitions).first, .cpu)?.text)
        }
        XCTAssertEqual(texts, [dash, "100%", "100%", "200%"], "the last one is over the 2 s since the reading that was compared")
    }

    func testAReusedPidAndAReusedGroupStartAnew() async {
        let early = ProcessColumnSpec.tooEarly
        let pid = await seen([(1, [member(1, 5)]), (2, [member(1, 5)]), (3, [member(1, 5, start: 11)]), (4, [member(1, 5, start: 11)])])
        XCTAssertEqual(pid, [early, "100%", early, "100%"])
        let fake = Fake(), book = fake.book()
        var app: [Double?] = []
        for (time, pids) in [(1.0, [1, 2]), (2, [1, 2]), (3, [7, 8]), (4, [7, 8])] as [(Double, [Int32])] {
            fake.time = time
            fake.answers[5] = Fake.used(cpu: time * 2)
            app.append(await book.fill(pids.map { member($0, 5) }, .appUse).first?.group?.rates.cpu)
        }
        XCTAssertEqual(app.map { $0.map { ($0 * 100).rounded() } }, [nil, 200, nil, 200], "none of the members from before")
    }

    func testANumberThatWentDownIsADash() async {
        let fake = Fake(), book = fake.book()
        fake.answers[5] = Fake.used(cpu: 10, read: 500, written: 500, joules: 9)
        _ = await book.fill([member(1, 5)], .coalitions)
        fake.time += 1
        fake.answers[5] = Fake.used(cpu: 4, read: 700, written: 100, joules: 3)
        let row = await book.fill([member(1, 5)], .coalitions).first
        XCTAssertEqual([ProcessColumn.cpu, .diskWrite, .disk, .power, .appCPU].map { content(row, $0)?.text }, Array(repeating: dash, count: 5))
        XCTAssertEqual(content(row, .diskRead)?.text, "200 B/s", "this one went on")
        fake.time -= 5
        let back = await book.fill([member(1, 5)], .coalitions).first
        XCTAssertEqual(content(back, .diskRead)?.text, dash, "the clock went back")
    }

    func testTheProcesssOwnNumberWins() async {
        let fake = Fake(), book = fake.book()
        fake.answers[5] = Fake.used(cpu: 10)
        _ = await book.fill([member(1, 5, own: 3)], .appUse)
        fake.time += 1
        fake.answers[5] = Fake.used(cpu: 11)
        let row = await book.fill([member(1, 5, own: 3)], .appUse).first
        XCTAssertEqual(row?.group?.rates.cpu ?? 0, 1, accuracy: 0.001)
        XCTAssertEqual(content(row, .cpuTime)?.text, "0:03.00")
        XCTAssertTrue(content(row, .cpuTime)?.note == nil)
        XCTAssertEqual(content(row, .cpu)?.hint, ProcessColumnSpec.tooEarly, "its own rate is not known yet: no mix")
        XCTAssertEqual(content(row, .power)?.hint, ProcessColumnSpec.refused, "its energy is not told")
        XCTAssertEqual(content(row, .cpuAverage)?.text, "6.0%", "3 s in 50")
        var ageless = member(1, 5, own: 3)
        ageless.age = nil
        XCTAssertEqual(content(ageless, .cpuAverage)?.hint, ProcessColumnSpec.noStart)
    }

    func testMissingOrRefusedAllIsAsBefore() async {
        let fake = Fake()
        for answer in [ProcessAnswer<CoalitionUsage>.missing, .refused] {
            fake.answers[5] = answer
            let row = await fake.book().fill([member(1, 5)], [.coalitions, .appUse]).first
            for column in [ProcessColumn.cpu, .cpuAverage, .cpuTime, .disk, .diskReadTotal, .power, .energy] {
                XCTAssertEqual(content(row, column)?.hint, refusedOther, "\(column)")
            }
            XCTAssertEqual(content(row, .appCPU)?.hint, answer == .missing ? ProcessColumnSpec.noCall : ProcessColumnSpec.refused)
        }
        var live = LiveCoalitions()
        live.call = nil
        XCTAssertEqual(live.usage(1), .missing)
        live.call = { _, _, _ in -1 }
        XCTAssertEqual(live.usage(1), .refused)
    }

    /// An older macOS whose record ends behind the disk bytes; and an Intel Mac.
    func testAFieldThatWasNotWrittenIsNotZero() async {
        var live = LiveCoalitions()
        live.countsEnergy = true
        live.call = { _, record, room in
            guard room == 1_024 else { return -1 }
            for place in 0..<8 { record.storeBytes(of: UInt64(place * 10), toByteOffset: place * 8, as: UInt64.self) }
            return 0
        }
        XCTAssertEqual(live.usage(1), .given(CoalitionUsage(cpuTicks: 30, diskRead: 60, diskWritten: 70, energy: nil, lived: 20, idleWakeups: 50, ended: 10)))
        live.call = { _, record, _ in
            for place in 0..<50 { record.storeBytes(of: UInt64(place * 10), toByteOffset: place * 8, as: UInt64.self) }
            return 0
        }
        XCTAssertEqual(live.usage(1).value?.energy, 110)
        live.countsEnergy = false
        XCTAssertTrue(live.usage(1).value != nil && live.usage(1).value?.energy == nil)
        let fake = Fake()
        fake.answers[5] = live.usage(1)
        let row = await fake.book().fill([member(1, 5)], [.coalitions, .appUse]).first
        XCTAssertEqual([ProcessColumn.power, .energy].map { content(row, $0)?.hint }, [refusedOther, refusedOther])
        XCTAssertEqual(content(row, .appPower)?.hint, ProcessColumnSpec.refused)
        XCTAssertEqual(content(row, .appCPU)?.hint, ProcessColumnSpec.tooEarly)
    }

    func testOnlyWhatAColumnNeedsIsAsked() async {
        let fake = Fake(), book = fake.book(), rows = [member(1, 5), member(2, 6, own: 1), member(3, 7, own: 1), member(4, 7)]
        for id in [5, 6, 7] as [UInt64] { fake.answers[id] = Fake.used() }
        let none = await book.fill(rows, [.task, .signing])
        XCTAssertTrue(none.allSatisfy { $0.group == nil } && fake.calls.isEmpty)
        let memory = await book.fill(rows, .appMembers)
        XCTAssertEqual(fake.calls, [])
        XCTAssertEqual(content(memory.last, .appMemory)?.text, "1 MB")
        XCTAssertEqual(content(memory.last, .appCPU)?.hint, ProcessColumnSpec.tooEarly, "not asked")
        _ = await book.fill(rows, .coalitions)
        XCTAssertEqual(fake.calls.sorted(), [5, 7], "6 has only numbers of its own")
        XCTAssertEqual(book.knownCount, 2)
        _ = await book.fill(rows, [.coalitions, .appUse])
        XCTAssertEqual(fake.calls.sorted(), [5, 5, 6, 7, 7], "each group once")
        _ = await book.fill([member(1, 5)], .appUse)
        XCTAssertEqual(book.knownCount, 1, "ended ones are forgotten")
        _ = await book.fill(rows, [])
        XCTAssertEqual(book.knownCount, 0)
    }

    func testAnAppIsOneNumberForAllItsMembers() async {
        let fake = Fake(), book = fake.book(), reads: ProcessReads = [.appUse, .appMembers]
        let app = [member(1, 5, own: 1, memory: 30 << 20), member(2, 5, own: 1, memory: 20 << 20), member(3, 5)], other = member(4, 6, own: 1)
        let columns: [ProcessColumn] = [.appCPU, .appMemory, .appPower]
        for id in [5, 6] as [UInt64] { fake.answers[id] = Fake.used(cpu: 10, joules: 10) }
        _ = await book.fill(app + [other], reads)
        fake.time += 2
        fake.answers[5] = Fake.used(cpu: 14, joules: 13)
        // One is listed twice, as a process that ends can be.
        let rows = await book.fill(app + [app[0], other], reads)
        for row in rows.prefix(4) {
            XCTAssertEqual(columns.map { content(row, $0)?.text }, ["200%", "50 MB", "1.5 W"])
            XCTAssertEqual(content(row, .appCPU)?.note, "Together with 2 other processes")
            XCTAssertEqual(content(row, .appMemory)?.note, "Together with 2 other processes. The memory of 1 of them is not known")
        }
        XCTAssertEqual(columns.map { content(rows.last, $0)?.text }, ["0%", "1 MB", "0 mW"])
        XCTAssertTrue(content(rows.last, .appCPU)?.note == nil, "alone")
        XCTAssertEqual(ProcessColumn.appCPU.spec.sorted(rows, false).last?.id.pid, 4, "the members stand together")
        fake.time += 2
        fake.answers[5] = Fake.used(cpu: 15, joules: 13)
        let after = await book.fill([app[0], app[2]], reads)
        XCTAssertEqual(after.map { content($0, .appCPU)?.text }, ["50%", "50%"], "one has ended; what it used stays counted")
        XCTAssertEqual(after.map { content($0, .appMemory)?.text }, ["30 MB", "30 MB"])
        XCTAssertEqual(content(after.first, .appCPU)?.note, "Together with 1 other process")
        let unknown = await book.fill([app[2]], reads)
        XCTAssertEqual(content(unknown.last, .appMemory)?.hint, ProcessColumnSpec.refused, "nothing known is not 0")
    }

    func testWhoIsAMemberMustBeKnown() async {
        let fake = Fake(), book = fake.book()
        fake.answers[5] = Fake.used(cpu: 1)
        let unasked = await book.fill([member(1, 5), member(2, nil)], [.coalitions, .appMembers])
        XCTAssertEqual(content(unasked.first, .cpuTime)?.hint, ProcessColumnSpec.notComing)
        XCTAssertEqual(content(unasked.first, .appMemory)?.hint, ProcessColumnSpec.notComing)
        XCTAssertEqual(fake.calls, [])
        var silent = member(2, nil, parent: 1)
        silent.facts.ids = .late
        for child in [member(2, nil, parent: 1, state: .starting), silent] {
            let rows = await book.fill([member(1, 5), child], .coalitions)
            XCTAssertEqual(content(rows.first, .cpuTime)?.hint, ProcessColumnSpec.notComing, "its child may belong to it")
            let stranger = await book.fill([member(1, 5), member(3, 6), ProcessRow(child, parent: 3)], .coalitions)
            XCTAssertEqual(content(stranger.first, .cpuTime)?.text, "0:01.00", "another one's child does not matter")
        }
        let ended = await book.fill([member(1, 5), member(2, 5, state: .zombie)], .coalitions)
        XCTAssertEqual(content(ended.first, .cpuTime)?.text, "0:01.00", "an ended one is no living member")
        XCTAssertTrue(ended.last?.group == nil)
        XCTAssertEqual(content(ended.last, .cpuTime)?.hint, refusedOther)
        XCTAssertEqual(content(ended.last, .appCPU)?.hint, ProcessColumnSpec.refused)
    }

    // MARK: late, closed, twice

    func testAnAnswerThatNeverComesDoesNotHoldTheOthers() async {
        let fake = Fake(), book = fake.book(limit: 1), rows = [member(1, 5), member(2, 6)]
        defer { fake.hung = [] }
        for id in [5, 6] as [UInt64] { fake.answers[id] = Fake.used(cpu: 1) }
        _ = await book.fill(rows, .coalitions)
        fake.hung = [5]
        fake.time += 1
        let start = ContinuousClock.now
        let during = await book.fill(rows, .coalitions)
        XCTAssertLessThan(start.duration(to: .now), .seconds(20))
        XCTAssertEqual(content(during.first, .cpu)?.hint, ProcessColumnSpec.notComing)
        fake.time += 1
        for id in [5, 6] as [UInt64] { fake.answers[id] = Fake.used(cpu: 5) }
        let next = await book.fill(rows, .coalitions)
        XCTAssertEqual(content(next.first, .cpu)?.hint, ProcessColumnSpec.notComing)
        XCTAssertEqual(content(next.last, .cpuTime)?.text, "0:05.00", "the others go on")
        XCTAssertEqual(fake.calls.filter { $0 == 5 }.count, 2, "it is not asked again while it hangs")
        fake.hung = []
        fake.time += 2
        fake.answers[5] = Fake.used(cpu: 9)
        var text: String?
        for _ in 0..<200 where text != "200%" {   // the thread that hung has to end first
            text = content(await book.fill(rows, .coalitions).first, .cpu)?.text
            if text != "200%" { try? await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertEqual(text, "200%", "8 s of CPU over the whole 4 s")
    }

    /// Each keeps its thread, so no more than so many are ever asked.
    func testSoManyThatHangAndNoMore() async {
        let fake = Fake(), book = fake.book(limit: 0.05), rows = (1...8).map { member($0, UInt64($0)) }
        fake.hung = Set(1...8)
        defer { fake.hung = [] }
        for n in 1...ProcessGroupBook.mostHung {
            for _ in 0..<100 where fake.calls.count < n { _ = await book.fill(rows, .coalitions) }
            XCTAssertEqual(fake.calls.count, n)
        }
        for _ in 0..<3 { _ = await book.fill(rows, .coalitions) }
        XCTAssertEqual(fake.calls.count, ProcessGroupBook.mostHung)
        XCTAssertEqual(Set(fake.calls).count, ProcessGroupBook.mostHung, "each once")
    }

    func testAfterAPauseTheRateIsOverTheWholeTime() async {
        let fake = Fake(), book = fake.book()
        fake.answers[5] = Fake.used(cpu: 0)
        _ = await book.fill([member(1, 5)], .coalitions)
        fake.time += 1_000
        fake.answers[5] = Fake.used(cpu: 500)
        let row = await book.fill([member(1, 5)], .coalitions).first
        XCTAssertEqual(content(row, .cpu)?.text, "50%")
    }

    func testClosedDuringAReadingNothingMoreIsAskedOrKept() async {
        let fake = Fake(), book = fake.book(), rows = (1...50).map { member($0, UInt64($0)) }
        fake.hung = Set(1...50)
        let filling = Task { await book.fill(rows, .coalitions) }
        await eventually("asked") { !fake.calls.isEmpty }
        book.close()
        fake.hung = []
        let filled = await filling.value
        XCTAssertTrue(filled.allSatisfy { $0.group == nil })
        XCTAssertEqual(fake.calls.count, 1)
        XCTAssertEqual(book.knownCount, 0)
        _ = await book.fill(rows, .coalitions)
        XCTAssertEqual(fake.calls.count, 1)
    }

    func testTwoAtOnceLeaveTheRatesRight() async {
        let fake = Fake(), book = fake.book(), rows = (1...50).map { member($0, UInt64($0)) }
        func use(_ cpu: Double) { fake.answers = Dictionary(uniqueKeysWithValues: (1...50).map { (UInt64($0), Fake.used(cpu: cpu)) }) }
        use(1)
        async let a = book.fill(rows, .coalitions), b = book.fill(rows, .coalitions)
        let both = await [a, b]
        XCTAssertEqual(both.map(\.count), [50, 50])
        for row in both.joined() {
            XCTAssertTrue(["0:01.00", dash].contains(content(row, .cpuTime)?.text ?? ""), "asked by the other one: not yet")
        }
        fake.time += 1
        use(2)
        _ = await book.fill(rows, .coalitions)
        fake.time += 1
        use(3)
        let last = await book.fill(rows, .coalitions)
        XCTAssertEqual(Set(last.map { content($0, .cpu)?.text }), ["100%"])
    }

    // MARK: this process, and the cost

    /// The group may hold other programs, whose names and ids are not looked at.
    func testTheGroupOfThisProcessOnTheRealMac() throws {
        let id = try XCTUnwrap(LiveProcessFacts { _, _ in nil }.ids(getpid()).value?.coalition), live = LiveCoalitions()
        func own() throws -> ProcessUsage { try ProcessSource.liveUsage(getpid(), version: RUSAGE_INFO_V6).get() }
        let mine = try own(), before = try XCTUnwrap(live.usage(id).value)
        // The two are not written at one moment: up to 2.4 % less for a program alone in its group (measured).
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(before.cpuTicks), mine.cpuTicks / 10 * 9)
        XCTAssertGreaterThan(try XCTUnwrap(before.lived), 0)
        let end = ContinuousClock.now + .milliseconds(200)
        var x = 1.0
        while ContinuousClock.now < end { x = sin(x) + 1 }
        XCTAssertGreaterThan(x, 0)
        let used = try own(), after = try XCTUnwrap(live.usage(id).value)
        XCTAssertGreaterThan(used.cpuTicks, mine.cpuTicks)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(after.cpuTicks) - (before.cpuTicks ?? 0), (used.cpuTicks - mine.cpuTicks) / 2)
        if let energy = used.energy {
            XCTAssertGreaterThan(energy, mine.energy ?? .max)
            XCTAssertGreaterThan(after.energy ?? 0, before.energy ?? .max)
        }
        if let fast = used.fastTicks { XCTAssertLessThanOrEqual(fast, used.cpuTicks) }
        XCTAssertEqual(live.usage(1 << 60), .refused, "no such group")
    }

    func testWhatARefreshCostsMore() async {
        let fake = Fake(), book = fake.book()
        for id in 1...640 as ClosedRange<UInt64> { fake.answers[id] = Fake.used(cpu: 1) }
        var rows: [ProcessRow] = []
        for n in 1...1_300 {
            let own: Double? = n % 4 == 0 ? nil : 1, id = UInt64(n % 640 + 1)
            rows.append(member(Int32(n), id, own: own))
        }
        for reads in [ProcessReads.coalitions, [.coalitions, .appUse, .appMembers]] {
            var times: [Double] = []
            for _ in 0..<20 {
                fake.time += 1
                let start = ContinuousClock.now
                let filled = await book.fill(rows, reads)
                let took = start.duration(to: .now)
                times.append(Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1_000)
                XCTAssertEqual(filled.count, 1_300)
            }
            times.sort()
            print(String(format: "#3089 cost, 1,300 processes in 640 groups, reads %d: median %.2f worst %.2f ms", reads.rawValue, times[10], times[19]))
            XCTAssertLessThan(times[10], 50)
        }
    }
}

private extension ProcessRow {
    /// The same process under another parent.
    init(_ row: ProcessRow, parent: Int32) {
        self.init(id: row.id, parentPID: parent, userID: row.userID, user: nil, state: row.state, nice: 0, name: row.name, path: nil, numbers: nil, rates: nil)
        facts = row.facts
    }
}

/// Each process in the group of ten times its pid.
private struct OnlyIDs: ProcessFactReader {
    func signing(_ pid: Int32) -> ProcessAnswer<ProcessSigning> { .refused }
    func isSandboxed(_ pid: Int32) -> ProcessAnswer<Bool> { .refused }
    func responsible(_ pid: Int32) -> ProcessAnswer<Int32> { .refused }
    func ids(_ pid: Int32) -> ProcessAnswer<ProcessIDs> { .given(ProcessIDs(unique: UInt64(pid), coalition: UInt64(pid) * 10)) }
    func bundle(around program: String) -> ProcessBundle { ProcessBundle() }
}

/// #3089: the columns' words and order, and the window over them.
@MainActor
final class ProcessGroupColumnTests: XCTestCase {
    func testTheUnits() {
        XCTAssertEqual([0, 0.0004, 0.25, 0.9994, 0.9996, 12.34].map(ProcessFormat.watts), ["0 mW", "0 mW", "250 mW", "999 mW", "1.0 W", "12.3 W"])
        XCTAssertEqual([0, 3.6, 3_600, 90_000].map(ProcessFormat.energy), ["0 mWh", "1 mWh", "1.0 Wh", "25.0 Wh"])
        let second = UInt64((1_000_000_000 / ProcSampler.machToNS).rounded())
        for (from, to, watts) in [(1, 3, 1.0), (3, 1, nil), (nil, 3, nil), (1, nil, nil)] as [(UInt64?, UInt64?, Double?)] {
            func usage(_ joules: UInt64?) -> ProcessUsage {
                ProcessUsage(cpuTicks: 0, memory: 0, diskRead: 0, diskWritten: 0, energy: joules.map { $0 * 1_000_000_000 }, fastTicks: second)
            }
            let rates = ProcessTable.rates(from: usage(from), to: usage(to), seconds: 2)
            XCTAssertTrue(rates != nil && rates?.power == watts)
            XCTAssertEqual(ProcessTable.numbers(usage(to)).energy, to.map { Double($0) })
            XCTAssertEqual(ProcessTable.numbers(usage(to)).fastSeconds ?? 0, 1, accuracy: 0.001, "ticks")
        }
        let used = CoalitionUsage(cpuTicks: second, lived: 4_000_000_000)
        XCTAssertEqual(ProcessGroup(members: 1, usage: .given(used)).cpuSeconds ?? 0, 1, accuracy: 0.001)
        XCTAssertEqual(ProcessGroup(members: 1, usage: .given(used)).cpuAverage ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(ProcessGroupBook.rates(from: CoalitionUsage(cpuTicks: 0), to: used, seconds: 2).cpu ?? 0, 0.5, accuracy: 0.001)
        XCTAssertTrue(ProcessGroupBook.rates(from: CoalitionUsage(cpuTicks: 0), to: used, seconds: 0).cpu == nil)
    }

    func testTheShareOfTheFastCores() {
        func row(_ cpu: Double, _ fast: Double?) -> ProcessRow {
            ProcessRow(id: ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: 501, user: nil, state: nil, nice: 0,
                       name: "x", path: nil, numbers: ProcessNumbers(cpuSeconds: cpu, memory: 1, diskRead: 0, diskWritten: 0, fastSeconds: fast), rates: nil)
        }
        XCTAssertEqual(content(row(4, 1), .fastCores)?.text, "25.0%")
        XCTAssertEqual(content(row(4, nil), .fastCores)?.hint, ProcessColumnSpec.oneKind)
        XCTAssertEqual(content(row(0, 0), .fastCores)?.text, dash)
        XCTAssertEqual(content(member(1, 5), .fastCores)?.hint, refusedOther)
    }

    /// Dashes last both ways, also those of a shared number.
    func testTheOrder() {
        func row(_ pid: Int32, _ members: Int, _ cpu: Double) -> ProcessRow {
            var row = member(pid, 5)
            row.group = ProcessGroup(members: members, usage: .given(CoalitionUsage()), rates: .init(cpu: cpu), hasOwnRates: members == 1)
            return row
        }
        let rows = [row(1, 1, 0.2), row(2, 3, 0.9), row(3, 1, 0.5)]
        XCTAssertEqual(ProcessColumn.cpu.spec.sorted(rows, false).map(\.id.pid), [3, 1, 2])
        XCTAssertEqual(ProcessColumn.cpu.spec.sorted(rows, true).map(\.id.pid), [1, 3, 2])
        XCTAssertEqual(ProcessColumn.appCPU.spec.sorted(rows, false).map(\.id.pid), [2, 3, 1])
    }

    /// A value with a note is not dim like a dash, and its cell says the note.
    func testACellSaysTheNote() {
        var row = member(1, 5)
        row.group = ProcessGroup(members: 1, usage: .given(CoalitionUsage()), rates: .init(cpu: 0.5), hasOwnRates: true)
        let cell = ProcessCell(.cpu) { _ in }, look = ProcessTableLook(generation: 1)
        guard let shown = content(row, .cpu), let bare = content(member(1, 5), .cpu) else { return XCTFail("no content") }
        _ = cell.show(shown, look)
        XCTAssertEqual(cell.label.stringValue, "50%")
        XCTAssertEqual(cell.label.toolTip, ProcessColumnSpec.countedTogether)
        XCTAssertEqual(cell.label.accessibilityHelp(), ProcessColumnSpec.countedTogether)
        XCTAssertEqual(cell.label.textColor, look.text)
        _ = cell.show(bare, look)
        XCTAssertEqual(cell.label.toolTip, refusedOther)
        XCTAssertEqual(cell.label.textColor, look.dim)
    }

    /// The usual columns show no fact, but who belongs together is one; a closed reader asks nobody.
    func testTheReaderAsksForTheIdsItself() async {
        let fake = FakeCoalitions(), row = member(7, nil)
        fake.answers[70] = FakeCoalitions.used(cpu: 60)
        func shown(isClosed: Bool) async -> String? {
            let reader = ProcessReader(source: { _ in [row] }, facts: OnlyIDs(), coalitions: fake)
            if isClosed { reader.close() }
            let read = await reader.read(FlatTree(), RowSearch(), ProcessColumn.reads(ProcessColumn.usual, sort: nil))
            return content(read?.rows.first, .cpuTime)?.text
        }
        var text: String?
        for _ in 0..<50 where text != "1:00.00" { text = await shown(isClosed: false) }   // an answer may take longer than the 50 ms
        XCTAssertEqual(text, "1:00.00")
        XCTAssertEqual(Set(fake.calls), [70])
        let before = fake.calls.count
        let closed = await shown(isClosed: true)
        XCTAssertEqual(closed, dash)
        XCTAssertEqual(fake.calls.count, before)
    }

    /// Through the window's model: who belongs together is asked for the CPU column, all groups only for an app column.
    func testTheWindowAsksForWhatItShows() async {
        let fake = FakeCoalitions(), feed = ProcessFeed([member(1, 5), member(2, 6, own: 1)]), model = feed.model(coalitions: fake)
        for id in [5, 6] as [UInt64] { fake.answers[id] = FakeCoalitions.used(cpu: 60) }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        XCTAssertEqual(fake.calls, [5])
        XCTAssertEqual(content(model.rows.first { $0.id.pid == 1 }?.row, .cpuTime)?.text, "1:00.00")
        model.setShown(.appPower, true)
        await eventually("read at once") { feed.waits.count == 2 }
        XCTAssertEqual(fake.calls.count, 3)
        model.togglePause()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fake.calls.count, 3, "paused")
        for column in ProcessColumn.usual + [.appPower] { model.setShown(column, false) }
        model.togglePause()
        await eventually("on") { feed.waits.count == 3 }
        XCTAssertEqual(fake.calls.count, 3, "no column needs it")
        model.stop()
    }
}
