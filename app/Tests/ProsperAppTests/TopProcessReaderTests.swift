import AppKit
import os
import XCTest

@testable import ProsperApp
@testable import StatsCore

/// #3239: the CPU and energy lists of the Stats popup without `top`, names only for the rows shown, and icons kept by the
/// path of their app. The kernel is a fake but in the rows that say "live", which know this process only.
final class TopProcessReaderTests: XCTestCase {
    /// Processes, groups and a clock. Everything under the lock.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var time = 100.0
        private var groupOf: [Int32: UInt64] = [:]
        private var usages: [UInt64: CoalitionUsage] = [:]
        private var names: [Int32: String] = [:]
        private var started: [Int32: UInt64] = [:]
        private var log: [String] = []

        func set(_ change: (inout [Int32: UInt64], inout [UInt64: CoalitionUsage], inout [Int32: String], inout [Int32: UInt64]) -> Void) {
            lock.withLock { change(&groupOf, &usages, &names, &started) }
        }
        func pass(_ seconds: Double) { lock.withLock { time += seconds } }
        var now: Double { lock.withLock { time } }
        /// The questions since the last time.
        func asked(_ kind: String) -> [String] {
            lock.withLock {
                defer { log.removeAll { $0.hasPrefix(kind) } }
                return log.filter { $0.hasPrefix(kind) }.sorted()
            }
        }
        private func ask<Value>(_ words: String, _ answer: () -> Value) -> Value { lock.withLock { log.append(words); return answer() } }

        var source: TopProcessSource {
            TopProcessSource(
                now: { self.now }, group: { pid in self.ask("group \(pid)") { self.groupOf[pid] } },
                usage: { id in self.ask("usage \(id)") { self.usages[id] } },
                ownName: { pid in self.ask("name \(pid)") { self.names[pid] ?? "pid \(pid)" } },
                otherName: { pid in self.ask("name \(pid)") { self.names[pid] } },
                starts: StartReader(clock: { 0 },
                                    start: { pid in self.lock.withLock { self.started[pid] }.map { _ in
                                        ProcessIdentity(pid: pid, startSeconds: 1_700_000_000, startMicroseconds: pid) } },
                                    startTicks: { pid in self.lock.withLock { self.started[pid] } }))
        }
    }

    private static func ticks(_ seconds: Double) -> UInt64 { UInt64((seconds * 1_000_000_000 / ProcSampler.machToNS).rounded()) }

    private func reading(_ mac: Mac, began: UInt64, own: [Int32: (started: UInt64, cpu: Double, idle: UInt64)] = [:],
                         silent: [Int32] = []) -> ProcReading {
        ProcReading(time: mac.now, began: began,
                    own: own.mapValues { .init(started: $0.started, cpuTicks: Self.ticks($0.cpu), idleWakeups: $0.idle) }, silent: silent)
    }
    private func used(_ cpu: Double, _ idle: UInt64 = 0) -> CoalitionUsage { CoalitionUsage(cpuTicks: Self.ticks(cpu), idleWakeups: idle) }

    // MARK: the numbers

    /// Its own numbers, the group's for one that tells none, and energy = CPU% + 0.02 for each idle wakeup a second.
    func testOwnNumbersAndThoseOfAGroupOfOne() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { group, usage, names, started in
            group = [10: 1, 20: 2]; usage = [2: used(100, 1_000)]; names = [10: "mine", 20: "roots"]; started = [10: 5]
        }
        XCTAssertTrue(reader.rows(reading(mac, began: 50, own: [10: (5, 3, 0)], silent: [20]), limit: 5).isEmpty, "nothing to compare with")
        mac.pass(2)
        mac.set { _, usage, _, _ in usage = [2: used(103, 1_400)] }
        let rows = reader.rows(reading(mac, began: 60, own: [10: (5, 4, 100)], silent: [20]), limit: 5)
        XCTAssertEqual(rows.map(\.pid), [20, 10])
        XCTAssertEqual(rows.map(\.name), ["roots", "mine"])
        XCTAssertEqual(rows.first?.cpu ?? 0, 1.5, accuracy: 0.001)
        XCTAssertEqual(rows.first?.power ?? 0, 154, accuracy: 0.01)
        XCTAssertEqual(rows.last?.cpu ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(rows.last?.power ?? 0, 51, accuracy: 0.01)
        XCTAssertTrue(rows.first?.identity == nil && rows.last?.identity?.pid == 10)
    }

    /// What the others in the group used is taken off; the lowest pid stands for those that tell nothing.
    func testTheRestOfASharedGroup() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { group, usage, names, started in
            group = [10: 1, 21: 1, 20: 1]; usage = [1: used(10, 100)]; names = [10: "mine", 20: "first", 21: "second"]; started = [10: 5]
        }
        _ = reader.rows(reading(mac, began: 50, own: [10: (5, 1, 0)], silent: [21, 20]), limit: 5)
        mac.pass(1)
        mac.set { _, usage, _, _ in usage = [1: used(11, 400)] }
        let rows = reader.rows(reading(mac, began: 60, own: [10: (5, 1.75, 200)], silent: [21, 20]), limit: 5)
        XCTAssertEqual(rows.map(\.name), ["mine", "first"])
        XCTAssertEqual(rows.last?.cpu ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(rows.last?.power ?? 0, 27, accuracy: 0.01)
        // The two are not read at one moment: never less than nothing.
        mac.pass(1)
        let next = reader.rows(reading(mac, began: 70, own: [10: (5, 2.75, 200)], silent: [21, 20]), limit: 5)
        XCTAssertEqual(next.last?.cpu, 0)
    }

    /// What a member that ended had used stays in the group's numbers. It is not the root program's: no row for that one then.
    /// A group of root programs alone keeps its row.
    func testWhatEndedInASharedGroupIsNobodys() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        func used(_ cpu: Double, ended: UInt64) -> CoalitionUsage {
            CoalitionUsage(cpuTicks: Self.ticks(cpu), energy: UInt64(cpu * 1e9), idleWakeups: 0, ended: ended)
        }
        mac.set { group, usage, names, started in
            group = [10: 1, 20: 1, 30: 2]; names = [10: "shell", 20: "root", 30: "alone"]; started = [10: 5]
            usage = [1: used(10, ended: 7), 2: used(10, ended: 7)]
        }
        _ = reader.rows(reading(mac, began: 50, own: [10: (5, 1, 0)], silent: [20, 30]), limit: 5)
        mac.pass(1)
        mac.set { _, usage, _, _ in usage = [1: used(14, ended: 9), 2: used(12, ended: 9)] }
        XCTAssertEqual(reader.rows(reading(mac, began: 60, own: [10: (5, 1.5, 0)], silent: [20, 30]), limit: 5).map(\.name), ["alone", "shell"])
        mac.pass(1)
        mac.set { _, usage, _, _ in usage = [1: used(15, ended: 9), 2: used(12, ended: 9)] }
        let next = reader.rows(reading(mac, began: 70, own: [10: (5, 1.75, 0)], silent: [20, 30]), limit: 5)
        XCTAssertEqual(next.first { $0.name == "root" }?.cpu ?? 0, 0.75, accuracy: 0.001, "nobody ended")
    }

    /// #3386: the same when it was the last own member of the group: for one reading the root program has no row, then its own use.
    func testTheLastOwnMemberThatEndedInASharedGroupIsNobodys() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        func used(_ cpu: Double, ended: UInt64) -> CoalitionUsage {
            CoalitionUsage(cpuTicks: Self.ticks(cpu), energy: UInt64(cpu * 1e9), idleWakeups: 0, ended: ended)
        }
        mac.set { group, usage, names, started in
            group = [10: 1, 20: 1]; names = [10: "shell", 20: "root"]; started = [10: 5]; usage = [1: used(10, ended: 7)]
        }
        _ = reader.rows(reading(mac, began: 50, own: [10: (5, 1, 0)], silent: [20]), limit: 5)
        mac.pass(1)
        mac.set { _, usage, _, _ in usage = [1: used(14, ended: 8)] }
        XCTAssertTrue(reader.rows(reading(mac, began: 60, silent: [20]), limit: 5).isEmpty)
        mac.pass(1)
        mac.set { _, usage, _, _ in usage = [1: used(14.5, ended: 9)] }
        let next = reader.rows(reading(mac, began: 70, silent: [20]), limit: 5)
        XCTAssertEqual(next.map(\.name), ["root"], "only root programs are left in it")
        XCTAssertEqual(next.first?.cpu ?? 0, 0.5, accuracy: 0.001)
    }

    /// The kernel's use is not launchd's.
    func testTheGroupOfTheKernelIsNotListed() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { group, usage, names, _ in group = [0: 1, 1: 1, 20: 2]; usage = [1: used(10), 2: used(1)]; names = [0: "kernel", 1: "launchd", 20: "other"] }
        _ = reader.rows(reading(mac, began: 50, silent: [1, 0, 20]), limit: 5)
        mac.pass(1)
        mac.set { _, usage, _, _ in usage = [1: used(12), 2: used(1.5)] }
        XCTAssertEqual(reader.rows(reading(mac, began: 60, silent: [1, 0, 20]), limit: 5).map(\.pid), [20])
    }

    // MARK: names

    func testOnlyTheRowsShownAreNamed() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { group, _, _, started in for pid in Int32(1)...40 { group[pid] = UInt64(pid); started[pid] = 5 } }
        func all(_ busy: Bool) -> [Int32: (started: UInt64, cpu: Double, idle: UInt64)] {
            var own: [Int32: (started: UInt64, cpu: Double, idle: UInt64)] = [:]
            for pid in Int32(1)...40 {
                let cpu: Double = busy ? 1 + Double(pid) / 100 : 1
                let idle: UInt64 = busy && pid <= 2 ? 1_000_000 : 0
                own[pid] = (started: 5, cpu: cpu, idle: idle)
            }
            return own
        }
        _ = reader.rows(reading(mac, began: 50, own: all(false)), limit: 3)
        XCTAssertEqual(mac.asked("name"), [])
        mac.pass(1)
        let rows = reader.rows(reading(mac, began: 60, own: all(true)), limit: 3)
        XCTAssertEqual(rows.map(\.pid), [40, 39, 38, 2, 1], "3 by CPU, then those of the 3 by energy that are not among them")
        XCTAssertEqual(mac.asked("name"), ["name 1", "name 2", "name 38", "name 39", "name 40"], "each once")
    }

    func testTheMemoryAndDiskListsNameTheirRowsOnly() {
        let me = getpid(), log = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        var sampler = ProcSampler(starts: .live, pids: { [me, 0] }, names: { pid in log.withLock { $0.append(pid) }; return "example" })
        let none = sampler.sample(limit: 0)
        XCTAssertTrue(none.byMemory.isEmpty)
        XCTAssertEqual(log.withLock { $0 }, [], "read, but not shown")
        XCTAssertEqual(Array(none.reading.own.keys), [me])
        XCTAssertEqual(none.reading.silent, [0])
        XCTAssertEqual(sampler.sample(limit: 5).byMemory.map(\.name), ["example"])
        XCTAssertEqual(log.withLock { $0 }, [me])
    }

    // MARK: a pid used again

    /// Pid 10 ended and another process has it: the old one's use is not taken off, and what the new one used counts whole.
    func testAPidGivenToANewProcess() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { group, _, names, started in group = [10: 1, 11: 1]; names = [10: "old", 11: "stays"]; started = [10: 5, 11: 5] }
        _ = reader.rows(reading(mac, began: 50, own: [10: (5, 0.25, 0), 11: (5, 1, 0)]), limit: 5)
        mac.pass(1)
        mac.set { _, _, names, started in names[10] = "new"; started[10] = 55 }
        let rows = reader.rows(reading(mac, began: 60, own: [10: (55, 0.5, 0), 11: (5, 1, 0)]), limit: 5)
        XCTAssertEqual(rows.map(\.name), ["new", "stays"])
        XCTAssertEqual(rows.first?.cpu ?? 0, 0.5, accuracy: 0.001)
        // Older than the last reading, which did not have it: how much it used since is not known.
        mac.pass(1)
        mac.set { _, _, _, started in started[12] = 30 }
        let third = reader.rows(reading(mac, began: 70, own: [11: (5, 1, 0), 12: (30, 9, 0)]), limit: 5)
        XCTAssertEqual(third.map(\.pid), [11])
    }

    /// Between the reading and its name: the row is left out, whether the pid is free or another's by then.
    func testAProcessThatEndedBeforeItsNameWasAsked() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        let own: [Int32: (started: UInt64, cpu: Double, idle: UInt64)] = [10: (5, 1, 0), 11: (5, 1, 0), 12: (5, 1, 0)]
        mac.set { group, usage, names, started in
            group = [10: 1, 11: 1, 12: 1, 20: 2]; usage = [2: used(1)]
            names = [10: "ten", 11: "eleven", 12: "twelve", 20: "roots"]; started = [10: 5, 11: 5, 12: 5]
        }
        _ = reader.rows(reading(mac, began: 50, own: own, silent: [20]), limit: 5)
        mac.pass(1)
        mac.set { _, _, names, started in names[10] = "another"; started[10] = 61; started[11] = nil }
        XCTAssertEqual(reader.rows(reading(mac, began: 60, own: own, silent: [20]), limit: 5).map(\.name), ["twelve", "roots"])
    }

    /// Of a process that tells no start time the group is asked again after the name.
    func testARootPidThatWentToAnotherGroup() {
        let mac = Mac()
        let moving = OSAllocatedUnfairLock(initialState: false)
        var source = mac.source
        let name = source.otherName
        source.otherName = { pid in
            if moving.withLock({ $0 }) { mac.set { group, _, _, _ in group[20] = 3 } }
            return name(pid)
        }
        let reader = TopProcessReader(source: source)
        mac.set { group, usage, names, _ in group = [20: 2]; usage = [2: used(1), 3: used(1)]; names = [20: "another"] }
        _ = reader.rows(reading(mac, began: 50, silent: [20]), limit: 5)
        mac.pass(1)
        XCTAssertEqual(reader.rows(reading(mac, began: 60, silent: [20]), limit: 5).map(\.pid), [20])
        mac.pass(1)
        moving.withLock { $0 = true }
        XCTAssertTrue(reader.rows(reading(mac, began: 70, silent: [20]), limit: 5).isEmpty)
    }

    // MARK: time, and what is kept

    func testReadingsTooCloseOrTooFarApartGiveNoRows() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { group, _, _, started in group = [10: 1]; started = [10: 5] }
        func rows(_ cpu: Double) -> [ProcInfo] { reader.rows(reading(mac, began: 50, own: [10: (5, cpu, 0)]), limit: 5) }
        _ = rows(1)
        mac.pass(0.25)
        XCTAssertTrue(rows(1.25).isEmpty, "too close")
        mac.pass(0.75)
        XCTAssertEqual(rows(1.5).first?.cpu ?? 0, 0.5, accuracy: 0.001, "compared with the first, not with the one too close")
        mac.pass(60)
        XCTAssertTrue(rows(40).isEmpty, "the popup was closed")
        mac.pass(1)
        XCTAssertEqual(rows(40.25).first?.cpu ?? 0, 0.25, accuracy: 0.001)
    }

    /// A group is asked for once in the life of a process that tells its numbers, and only groups that are needed are read.
    func testWhatIsAskedInEachReading() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { group, usage, _, started in group = [10: 1, 20: 2]; usage = [1: used(1), 2: used(1)]; started = [10: 5] }
        _ = reader.rows(reading(mac, began: 50, own: [10: (5, 1, 0)], silent: [20]), limit: 0)
        XCTAssertEqual(mac.asked("group"), ["group 10", "group 20"])
        mac.pass(1)
        _ = reader.rows(reading(mac, began: 60, own: [10: (5, 1, 0)], silent: [20]), limit: 0)
        XCTAssertEqual(mac.asked("group"), ["group 20"])
        XCTAssertEqual(mac.asked("usage"), ["usage 2", "usage 2"])
        mac.pass(1)
        _ = reader.rows(reading(mac, began: 70, own: [10: (65, 1, 0)], silent: [20]), limit: 0)
        XCTAssertEqual(mac.asked("group"), ["group 10", "group 20"], "another process with the pid")
        mac.pass(1)
        _ = reader.rows(reading(mac, began: 80, silent: [20]), limit: 0)
        mac.pass(1)
        _ = mac.asked("group")
        _ = reader.rows(reading(mac, began: 90, own: [10: (65, 1, 0)], silent: [20]), limit: 0)
        XCTAssertEqual(mac.asked("group"), ["group 10", "group 20"], "an ended one is forgotten")
    }

    /// A refresh answers through `onUpdate`; one without rows leaves the last ones and says nothing.
    func testRefreshKeepsTheLastRows() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { group, _, names, started in group = [10: 1]; names = [10: "mine"]; started = [10: 5] }
        let came = expectation(description: "rows")
        reader.onUpdate = { came.fulfill() }
        // A refresh while one runs is dropped, so the first is waited for by its question.
        reader.refresh(reading(mac, began: 50, own: [10: (5, 1, 0)]))
        let end = ContinuousClock.now + .seconds(20)
        while mac.asked("group").isEmpty, ContinuousClock.now < end { usleep(1_000) }
        mac.pass(1)
        let second = reading(mac, began: 60, own: [10: (5, 1.5, 0)])
        while reader.latest().isEmpty, ContinuousClock.now < end { reader.refresh(second); usleep(1_000) }
        wait(for: [came], timeout: 20)
        XCTAssertEqual(reader.latest().map(\.name), ["mine"])
    }

    // MARK: #3240: watts and fast cores

    private func told(_ mac: Mac, began: UInt64, _ own: [Int32: (cpu: Double, joules: Double?, fast: Double?)], silent: [Int32] = []) -> ProcReading {
        ProcReading(time: mac.now, began: began, own: own.mapValues {
            .init(started: 5, cpuTicks: Self.ticks($0.cpu), idleWakeups: 0, energy: $0.joules.map { UInt64($0 * 1e9) }, fastTicks: $0.fast.map(Self.ticks))
        }, silent: silent)
    }

    /// The list is by watts, of the process itself or of its group less what the others in it used.
    func testWattsOfAProcessAndOfAGroup() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        func group(_ joules: Double) -> CoalitionUsage { CoalitionUsage(cpuTicks: Self.ticks(joules), energy: UInt64(joules * 1e9), idleWakeups: 0) }
        mac.set { of, usage, names, started in
            of = [10: 1, 11: 2, 20: 2]; usage = [2: group(10)]; names = [10: "busy", 11: "hungry", 20: "roots"]; started = [10: 5, 11: 5]
        }
        _ = reader.rows(told(mac, began: 50, [10: (1, 1, nil), 11: (1, 1, nil)], silent: [20]), limit: 5)
        mac.pass(2)
        mac.set { _, usage, _, _ in usage = [2: group(20)] }
        let rows = reader.rows(told(mac, began: 60, [10: (3, 2, nil), 11: (1.5, 7, nil)], silent: [20]), limit: 5)
        let list = ProcInfo.byEnergy(rows, limit: 5)
        XCTAssertEqual(list.map(\.name), ["hungry", "roots", "busy"], "by watts, not by the score")
        for (row, watts) in zip(list, [3, 2, 0.5]) { XCTAssertEqual(row.watts ?? -1, watts, accuracy: 0.001, row.name) }
    }

    /// One that tells no watts: then all have the score.
    func testNeverTwoUnitsInOneList() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { of, _, names, started in of = [10: 1, 11: 2]; names = [10: "told", 11: "untold"]; started = [10: 5, 11: 5] }
        _ = reader.rows(told(mac, began: 50, [10: (1, 1, nil), 11: (1, nil, nil)]), limit: 5)
        mac.pass(1)
        let rows = reader.rows(told(mac, began: 60, [10: (1.25, 50, nil), 11: (1.5, nil, nil)]), limit: 5)
        XCTAssertEqual(ProcInfo.byEnergy(rows, limit: 5).map(\.name), ["untold", "told"])
        XCTAssertTrue(rows.allSatisfy { $0.watts == nil })
        XCTAssertEqual(rows.count, 2)
    }

    func testTheFastShareIsSinceTheStart() {
        let mac = Mac(), reader = TopProcessReader(source: mac.source)
        mac.set { of, _, names, started in of = [10: 1, 11: 2]; names = [10: "two kinds", 11: "one kind"]; started = [10: 5, 11: 5] }
        _ = reader.rows(told(mac, began: 50, [10: (3, nil, 0), 11: (1, nil, nil)]), limit: 5)
        mac.pass(1)
        let rows = reader.rows(told(mac, began: 60, [10: (4, nil, 1), 11: (1.5, nil, nil)]), limit: 5)
        XCTAssertEqual(rows.first?.fastShare ?? -1, 0.25, accuracy: 0.001)
        XCTAssertTrue(rows.last?.name == "one kind" && rows.last?.fastShare == nil)
    }

    /// One call for each process gives them, where this Mac has them at all.
    func testLiveEnergyAndFastCores() {
        let me = getpid()
        var sampler = ProcSampler(starts: .live, pids: { [me] }, names: { _ in "example" })
        let own = sampler.sample().reading.own[me]
        XCTAssertTrue(own != nil)
        XCTAssertEqual(own?.energy != nil, ProcessSource.liveCountsEnergy)
        XCTAssertEqual(own?.fastTicks != nil, ProcessSource.liveHasFastCores)
        XCTAssertLessThanOrEqual(own?.fastTicks ?? 0, own?.cpuTicks ?? 0)
        XCTAssertTrue(ProcSampler.newest(.max) == nil)
    }

    /// On a real Mac each program has watts, of itself or of its group, so the list is in watts; on a virtual one none has.
    func testLiveOneUnitForAllPrograms() {
        var sampler = ProcSampler(starts: .live, names: { _ in "example" })
        var source = TopProcessSource.live
        source.ownName = { _ in "example" }
        source.otherName = { _ in "example" }
        let reader = TopProcessReader(source: source)
        _ = reader.rows(sampler.sample().reading, limit: 5)
        usleep(600_000)
        let rows = reader.rows(sampler.sample().reading, limit: 5)       // after a stall over 5 s there are none
        for row in rows { XCTAssertEqual(row.watts != nil, ProcessSource.liveCountsEnergy) }
        print("UNIT rows \(rows.count) counts energy \(ProcessSource.liveCountsEnergy) most watts \(rows.map { $0.watts ?? -1 }.max() ?? -1)")
    }

    // MARK: live, this process only

    func testLiveThisProcess() throws {
        let me = getpid()
        var sampler = ProcSampler(starts: .live, pids: { [me] }, names: { _ in "example" })
        var source = TopProcessSource.live
        source.ownName = { _ in "example" }
        let reader = TopProcessReader(source: source)
        XCTAssertTrue(reader.rows(sampler.sample().reading, limit: 5).isEmpty)
        let end = ContinuousClock.now + .milliseconds(500)
        var x = 1.0
        while ContinuousClock.now < end { x = sin(x) + 1 }
        XCTAssertGreaterThan(x, 0)
        let rows = reader.rows(sampler.sample().reading, limit: 5)
        // A stall over 5 s between the two readings gives none.
        if let row = rows.first {
            XCTAssertEqual(row.pid, me)
            XCTAssertGreaterThan(row.cpu, 0)
            XCTAssertGreaterThanOrEqual(row.power, row.cpu * 100)
            XCTAssertTrue(row.identity?.pid == me)
        }
        let group = try XCTUnwrap(source.group(me))
        XCTAssertTrue(source.usage(group)?.idleWakeups != nil)
        XCTAssertTrue(source.otherName(me)?.isEmpty == false)
        XCTAssertTrue(source.otherName(.max) == nil)
    }

    func testTheStatsStartNoTop() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/StatsCore")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 10)
        // #3643: one look when an agent asks for the memory of other users' programs; no stat reads it.
        let asked = "TopMemoryReader.swift"
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(text.contains("\"/usr/bin/top\""), file.lastPathComponent == asked, file.lastPathComponent)
            if file.lastPathComponent != asked { XCTAssertFalse(text.contains("TopMemoryReader"), file.lastPathComponent) }
        }
    }

    // MARK: icons

    func testAnIconIsKeptUnderThePathNotThePid() {
        let cache = NSCache<NSString, NSImage>(), one = NSImage(size: NSSize(width: 8, height: 8)), two = NSImage(size: NSSize(width: 9, height: 9))
        one.accessibilityDescription = "one"; two.accessibilityDescription = "two"
        var app: (path: String?, icon: NSImage?)? = ("/Users/example/One.app", one)
        var asked = 0
        func icon(_ pid: pid_t, _ path: String?, _ size: CGFloat = 32) -> NSImage {
            ResponsibleProcess.icon(for: pid, path: path, pointSize: size, cache: cache, running: { _ in asked += 1; return app })
        }
        let first = icon(7, "/Users/example/One.app")
        XCTAssertEqual(first.accessibilityDescription, "one")
        XCTAssertTrue(icon(8, "/Users/example/One.app") === first, "the app was started again")
        XCTAssertEqual(asked, 1)
        XCTAssertFalse(icon(7, "/Users/example/One.app", 16) === first, "another size")
        // Pid 7 is another app's now.
        app = ("/Users/example/Two.app", two)
        XCTAssertEqual(icon(7, "/Users/example/Two.app").accessibilityDescription, "two")
        XCTAssertTrue(icon(7, "/Users/example/One.app") === first)
        // The row still says the app that had the pid: neither the new one's icon nor anything kept.
        let gone = icon(7, "/Users/example/Three.app")
        XCTAssertNotEqual(gone.accessibilityDescription, "two")
        app = ("/Users/example/Three.app", one)
        XCTAssertEqual(icon(7, "/Users/example/Three.app").accessibilityDescription, "one")
        // Without a path nothing is kept.
        app = (nil, one)
        asked = 0
        _ = icon(9, nil); _ = icon(9, nil)
        XCTAssertEqual(asked, 2)
    }
}
