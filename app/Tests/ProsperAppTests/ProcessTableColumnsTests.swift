import AppKit
import Darwin
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3087: a kernel whose answers a row sets between two readings; it counts the calls that are made only when asked for.
private final class CountingKernel: @unchecked Sendable {
    private let lock = NSLock()
    private var _time = 100.0, _date = 1_000.0, _tasks = 0, _files = 0
    private var _records: [ProcessRecord] = []
    private var _usage: [Int32: ProcessUsage] = [:], _task: [Int32: ProcessTaskNumbers] = [:], _open: [Int32: Int] = [:]

    var time: Double { get { lock.withLock { _time } } set { lock.withLock { _time = newValue } } }
    var date: Double { get { lock.withLock { _date } } set { lock.withLock { _date = newValue } } }
    var records: [ProcessRecord] { get { lock.withLock { _records } } set { lock.withLock { _records = newValue } } }
    var usage: [Int32: ProcessUsage] { get { lock.withLock { _usage } } set { lock.withLock { _usage = newValue } } }
    var task: [Int32: ProcessTaskNumbers] { get { lock.withLock { _task } } set { lock.withLock { _task = newValue } } }
    var open: [Int32: Int] { get { lock.withLock { _open } } set { lock.withLock { _open = newValue } } }
    /// Calls for the task and for the open files so far.
    var calls: [Int] { lock.withLock { [_tasks, _files] } }

    var source: ProcessSource {
        ProcessSource(
            now: { self.time }, list: { self.records }, usage: { self.usage[$0] }, path: { _ in nil }, userName: { _ in "example" },
            date: { self.date },
            task: { pid in self.lock.withLock { self._tasks += 1; return self._task[pid] } },
            files: { pid in self.lock.withLock { self._files += 1; return self._open[pid] } })
    }

    static func record(_ pid: Int32, start: Int = 10, parent: Int32 = 0, state: ProcessState = .running) -> ProcessRecord {
        ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: 501,
                      state: state, nice: 0, shortName: "p\(pid)")
    }
    static func task(threads: Int = 1, running: Int = 0, switches: UInt64? = 0, faults: UInt64? = 0) -> ProcessTaskNumbers {
        ProcessTaskNumbers(threads: threads, running: running, switches: switches, faults: faults, virtualSize: 1 << 30)
    }
}

/// #3087: what a reading takes, and only when it is asked for.
final class ProcessTableReadsTests: XCTestCase {
    private typealias Kernel = CountingKernel

    func testWhatIsNotAskedForIsNotCalled() {
        let kernel = Kernel()
        kernel.records = [Kernel.record(1), Kernel.record(2, parent: 1)]
        kernel.task = [1: Kernel.task(threads: 3)]
        kernel.open = [1: 5]
        var table = ProcessTable(source: kernel.source)
        let plain = table.read()?.first
        XCTAssertEqual(kernel.calls, [0, 0])
        XCTAssertEqual(plain?.task, .notAsked)
        XCTAssertEqual(plain?.openFiles, .notAsked)
        XCTAssertTrue(plain != nil && plain?.children == nil && plain?.state == nil)
        let task = table.read(.task)
        XCTAssertEqual(kernel.calls, [2, 0], "one for each process")
        XCTAssertEqual(task?.first?.task.value?.threads, 3)
        XCTAssertEqual(task?.last?.task, .refused)
        XCTAssertEqual(task?.last?.openFiles, .notAsked)
        let files = table.read(.files)
        XCTAssertEqual(kernel.calls, [2, 2])
        XCTAssertEqual(files?.map(\.openFiles), [.given(5), .refused])
        _ = table.read(.children)
        XCTAssertEqual(kernel.calls, [2, 2], "counting children asks nobody")
        _ = table.read([.task, .files])
        XCTAssertEqual(kernel.calls, [4, 4])
    }

    func testContextSwitchesNeedTwoReadingsOfTheSameProcess() {
        let kernel = Kernel()
        kernel.records = [Kernel.record(7)]
        var table = ProcessTable(source: kernel.source)
        func read(at time: Double, _ switches: UInt64?, _ reads: ProcessReads = .task) -> Double? {
            kernel.time = time
            kernel.task[7] = Kernel.task(switches: switches)
            return table.read(reads)?.first?.switchRate
        }
        XCTAssertTrue(read(at: 100, 1_000, []) == nil)
        XCTAssertTrue(read(at: 101, 2_000) == nil, "just switched on")
        XCTAssertEqual(read(at: 103, 2_500) ?? -1, 250, accuracy: 0.001)
        XCTAssertEqual(read(at: 103.2, 9_000) ?? -1, 250, accuracy: 0.001, "too soon: the rate of before")
        XCTAssertEqual(read(at: 104, 2_600) ?? -1, 100, accuracy: 0.001, "compared with the reading at 103")
        XCTAssertTrue(read(at: 105, 10) == nil, "a counter that went back")
        XCTAssertEqual(read(at: 106, 40) ?? -1, 30, accuracy: 0.001)
        XCTAssertTrue(read(at: 107, 50, []) == nil, "switched off")
        XCTAssertTrue(read(at: 108, 60) == nil, "and on again: the old base is gone")
        XCTAssertTrue(read(at: 107, 90) == nil, "the clock went back")
        XCTAssertTrue(read(at: 108, nil) == nil, "a full counter")
        XCTAssertTrue(read(at: 109, 100) == nil)
        kernel.records = [Kernel.record(7, start: 11)]
        XCTAssertTrue(read(at: 110, 200) == nil, "the pid was given out again")
        XCTAssertEqual(read(at: 111, 205) ?? -1, 5, accuracy: 0.001)
    }

    func testTheFurtherCountersOfTheNumbers() {
        let kernel = Kernel()
        func second(_ n: Double) -> UInt64 { UInt64((n * 1_000_000_000 / ProcSampler.machToNS).rounded()) }
        func usage(_ cpu: Double, system: Double, memory: UInt64, wakeups: UInt64) -> ProcessUsage {
            ProcessUsage(cpuTicks: second(cpu), memory: memory, diskRead: 0, diskWritten: 0, systemTicks: second(system),
                         peakMemory: 900, residentMemory: 70, wakeups: wakeups)
        }
        kernel.records = [Kernel.record(7)]
        kernel.usage[7] = usage(2, system: 1, memory: 800, wakeups: 10)
        var table = ProcessTable(source: kernel.source)
        let first = table.read()?.first
        XCTAssertEqual(first?.numbers?.systemSeconds ?? -1, 1, accuracy: 0.001)
        XCTAssertEqual(first?.numbers?.peakMemory, 900)
        XCTAssertEqual(first?.numbers?.residentMemory, 70)
        kernel.time += 2
        kernel.usage[7] = usage(5, system: 2, memory: 300, wakeups: 30)
        let rates = table.read()?.first?.rates
        XCTAssertEqual(rates?.cpu ?? -1, 1.5, accuracy: 0.001)
        XCTAssertEqual(rates?.cpuSystem ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(rates?.wakeups ?? -1, 10, accuracy: 0.001)
        XCTAssertEqual(rates?.memoryChange, -500, "in all, not per second")
        kernel.time += 1
        kernel.usage[7] = usage(6, system: 1, memory: 300, wakeups: 3)
        let back = table.read()?.first?.rates
        XCTAssertEqual(back?.cpu ?? -1, 1, accuracy: 0.001, "this one went on")
        XCTAssertTrue(back != nil && back?.cpuSystem == nil && back?.wakeups == nil, "these went back")
    }

    func testChildrenAgeAndState() {
        let kernel = Kernel()
        kernel.records = [Kernel.record(1, start: 10), Kernel.record(2, start: 20, parent: 1), Kernel.record(3, start: 30, parent: 1, state: .stopped),
                          Kernel.record(4, start: 5, parent: 1, state: .zombie), Kernel.record(5, start: 2_000, parent: 5), Kernel.record(6, parent: 99)]
        kernel.task = [1: Kernel.task(running: 1), 2: Kernel.task(threads: 4), 3: Kernel.task(running: 1)]
        var table = ProcessTable(source: kernel.source)
        let rows = table.read([.children, .task])
        XCTAssertEqual(rows?.map(\.children), [2, 0, 0, 0, 0, 0], "4 is older than its parent, 5 is its own")
        XCTAssertEqual(rows?.map(\.age), [990, 980, 970, 995, nil, 990], "5 starts after the clock's time")
        XCTAssertEqual(rows?.map(\.state), [.running, .sleeping, .stopped, .zombie, nil, nil])
        XCTAssertEqual(ProcessSource.counter(5), 5)
        XCTAssertTrue(ProcessSource.counter(.max) == nil && ProcessSource.counter(-3) == nil, "full, or over its end")
    }

    /// Children of this test: one thread each, and the second has one file more open.
    func testThreadsAndOpenFilesOfAChildOnTheRealMac() throws {
        func child(_ script: String) throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script]
            (p.standardInput, p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
            try p.run()
            return p
        }
        let plain = try child("exec /bin/sleep 60"), more = try child("exec 5</dev/null; exec /bin/sleep 60")
        defer { for p in [plain, more] { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() } }
        var table = ProcessTable(), rows: [ProcessRow] = []
        func row(_ p: Process) -> ProcessRow? { rows.first { $0.id.pid == p.processIdentifier } }
        func read(until holds: () -> Bool) {
            for _ in 0..<200 {
                rows = table.read([.task, .files, .children]) ?? []
                if holds() { return }
                usleep(20_000)
            }
        }
        read { [plain, more].allSatisfy { row($0)?.name == "sleep" && row($0)?.state == .sleeping } }
        XCTAssertEqual(row(plain)?.state, .sleeping)
        XCTAssertEqual(row(plain)?.task.value?.threads, 1)
        XCTAssertEqual(row(more)?.task.value?.threads, 1)
        let files = try XCTUnwrap(row(plain)?.openFiles.value)
        XCTAssertGreaterThanOrEqual(files, 3)
        XCTAssertEqual(row(more)?.openFiles.value, files + 1)
        XCTAssertEqual(ProcessSource.countFiles(more.processIdentifier, room: 1), files + 1, "a buffer that was full")
        XCTAssertGreaterThan(row(plain)?.task.value?.virtualSize ?? 0, 0)
        XCTAssertGreaterThan(row(plain)?.numbers?.peakMemory ?? 0, 0)
        XCTAssertGreaterThan(row(plain)?.numbers?.residentMemory ?? 0, 0)
        XCTAssertLessThan(row(plain)?.age ?? .infinity, 60)
        XCTAssertGreaterThanOrEqual(rows.first { $0.id.pid == getpid() }?.children ?? 0, 2)
        XCTAssertEqual(rows.first { $0.id.pid == 1 }?.task, .refused, "launchd is not the person's")
        XCTAssertEqual(rows.first { $0.id.pid == 1 }?.openFiles, .refused)
        kill(plain.processIdentifier, SIGSTOP)
        read { row(plain)?.state == .stopped }
        XCTAssertEqual(row(plain)?.state, .stopped)
    }
}

/// #3087: the table of columns.
final class ProcessTableColumnsTests: XCTestCase {
    /// Every value grows with `k`; of the facts the text does.
    private func made(_ k: Int) -> ProcessRow {
        let n = Double(k), u = UInt64(k)
        var row = ProcessRow(
            id: ProcessIdentity(pid: Int32(k), startSeconds: 1_000 * k, startMicroseconds: 0), parentPID: Int32(k), userID: k == 1 ? 0 : 501,
            user: "u\(k)", state: k == 1 ? .running : .sleeping, nice: Int32(k), name: "n\(k)", path: "/opt/n\(k)",
            numbers: ProcessNumbers(cpuSeconds: 100 * n * n, memory: u, diskRead: u, diskWritten: u, systemSeconds: n, peakMemory: u, residentMemory: u,
                                    energy: n, fastSeconds: 10 * n * n * n),
            rates: ProcessRates(cpu: n, diskRead: n, diskWritten: n, cpuSystem: n / 4, wakeups: n, memoryChange: n, power: n),
            age: 100 * n, children: k,
            task: .given(ProcessTaskNumbers(threads: k, running: 0, switches: u, faults: u, virtualSize: u)), switchRate: n, openFiles: .given(k))
        row.architecture = k == 1 ? .apple : .rosetta
        row.group = ProcessGroup(members: 2, memory: n, usage: .given(CoalitionUsage()), rates: .init(cpu: n, power: n))
        row.facts.signing = .given(ProcessSigning(flags: k == 1 ? 0x2001_0001 : 0x2000_0001, team: "TEAM\(k)"))
        row.facts.isSandboxed = .given(k == 1)
        row.facts.bundle = .given(ProcessBundle(name: "App \(k)", version: "\(k).0", identifier: "com.example.\(k)"))
        row.facts.responsible = .given(ProcessResponsible(pid: 50, name: "owner \(k)"))
        return row
    }
    /// Nothing is known of it.
    private func bare(user: UInt32 = 501, task: ProcessAnswer<ProcessTaskNumbers> = .refused, files: ProcessAnswer<Int> = .refused) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: 9, startSeconds: 0, startMicroseconds: 0), parentPID: 0, userID: user, user: nil, state: nil, nice: 0,
                   name: "bare", path: nil, numbers: nil, rates: nil, task: task, openFiles: files)
    }

    func testTheTextOfEveryColumn() {
        var row = ProcessRow(
            id: ProcessIdentity(pid: 7, startSeconds: 1_000_000, startMicroseconds: 0), parentPID: 3, userID: 0, user: "root", state: .sleeping,
            nice: 5, name: "tool", path: "/usr/bin/tool",
            numbers: ProcessNumbers(cpuSeconds: 3_725.5, memory: 50 << 20, diskRead: 3 << 20, diskWritten: 2 << 30, systemSeconds: 1,
                                    peakMemory: 80 << 20, residentMemory: 60 << 20, energy: 7_200, fastSeconds: 372.55),
            rates: ProcessRates(cpu: 1.5, diskRead: 2_000_000, diskWritten: 3_000, cpuSystem: 0.5, wakeups: 12.4, memoryChange: -Double(5 << 20), power: 0.25),
            age: 90_061, children: 2,
            task: .given(ProcessTaskNumbers(threads: 9, running: 0, switches: 100, faults: 4_096, virtualSize: 4 << 30)),
            switchRate: 250, openFiles: .given(11))
        row.architecture = .rosetta
        row.group = ProcessGroup(members: 3, memory: Double(70 << 20), membersWithoutMemory: 1, usage: .given(CoalitionUsage()),
                                 rates: .init(cpu: 1.75, power: 3.21))
        row.facts.signing = .given(ProcessSigning(flags: 0x2000_0001, team: "ABCDE12345"))
        row.facts.isSandboxed = .given(false)
        row.facts.bundle = .given(ProcessBundle(name: "Example\nApp", version: "1.2\u{202E}", identifier: "com.example.app"))
        row.facts.responsible = .given(ProcessResponsible(pid: 5, name: "Example"))
        let cores = Double(ProcessInfo.processInfo.processorCount)
        let texts: [ProcessColumn: String] = [
            .name: "tool", .pid: "7", .parentPID: "3", .children: "2",
            .cpu: "150%", .cpuOfMac: String(format: "%.1f%%", 150 / cores), .cpuAverage: "4.1%", .cpuSystem: "50.0%", .cpuProgram: "100.0%",
            .cpuTime: "1:02:05",
            .memory: "50 MB", .peakMemory: "80 MB", .memoryChange: "\u{2212}5 MB", .residentMemory: "60 MB", .virtualSize: "4.0 GB",
            .disk: "2.0 MB/s", .diskRead: "2.0 MB/s", .diskWrite: "3 KB/s", .diskReadTotal: "3 MB", .diskWrittenTotal: "2.0 GB",
            .user: "root", .root: "Yes", .nice: "5", .state: "Sleeping",
            .threads: "9", .switches: "250", .faults: "4096", .wakeups: "12", .openFiles: "11",
            .power: "250 mW", .energy: "2.0 Wh", .fastCores: "10.0%", .appCPU: "175%", .appMemory: "70 MB", .appPower: "3.2 W",
            .started: row.id.started.formatted(date: .numeric, time: .standard), .age: "1 d 1 h", .path: "/usr/bin/tool",
            .signer: "Developer (ABCDE12345)", .team: "ABCDE12345", .sandboxed: "No", .hardened: "No", .architecture: "Intel (Rosetta)",
            .appName: "Example App", .version: "1.2", .bundleID: "com.example.app", .responsible: "Example (5)",
        ]
        for column in ProcessColumn.allCases {
            let content = ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), column)
            XCTAssertEqual(content.text, texts[column], "\(column)")
            XCTAssertTrue(content.hint == nil, "\(column)")
        }
        XCTAssertEqual([59.9, 61, 7_260].map(ProcessFormat.span), ["59 s", "1 min 1 s", "2 h 1 min"])
        XCTAssertEqual([1.239, 61].map(ProcessFormat.cpuTime), ["0:01.23", "1:01.00"])
        XCTAssertEqual([0, 100, 1_048_576].map(ProcessFormat.change), ["0 KB", "0 KB", "+1 MB"])
        for damaged in [Double.infinity, .nan, 1e300, -5] {
            XCTAssertTrue(ProcessFormat.span(damaged) == nil && ProcessFormat.cpuTime(damaged) == nil, "\(damaged)")
        }
    }

    func testEveryColumnSortsBothWaysAndNamesItself() {
        let low = made(1), high = made(2), none = bare()
        for column in ProcessColumn.allCases {
            let spec = column.spec
            for ascending in [true, false] {
                let pids = spec.sorted([none, high, low], ascending).map(\.id.pid)
                XCTAssertEqual(pids.filter { $0 != 9 }, ascending ? [1, 2] : [2, 1], "\(column) \(ascending)")
                if spec.text(none) == nil || column == .user { XCTAssertEqual(pids.last, 9, "\(column) \(ascending): no value goes last") }
            }
            XCTAssertEqual(ProcessSort.after(nil, click: column), ProcessSort(column: column, ascending: spec.isText))
            XCTAssertGreaterThanOrEqual(spec.width, 60)
            XCTAssertFalse(spec.title.isEmpty || spec.name.isEmpty)
        }
        XCTAssertEqual(Set(ProcessColumn.allCases.map(\.spec.name)).count, ProcessColumn.allCases.count)
        XCTAssertEqual(Set(ProcessColumn.allCases.map(\.spec.title)).count, ProcessColumn.allCases.count)
        XCTAssertEqual(ProcessColumn.usual, [.name, .pid, .cpu, .memory, .disk, .user])
        XCTAssertEqual(ProcessColumn.usual.map(\.spec.title), ["Name", "PID", "CPU", "Memory", "Disk", "User"])
        XCTAssertEqual(ProcessColumn.usual.map(\.spec.width), [300, 70, 70, 90, 100, 130])
    }

    func testADashSaysWhy() {
        func hint(_ row: ProcessRow, _ column: ProcessColumn) -> String? {
            let content = ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), column, ownUser: 501)
            XCTAssertEqual(content.text, "\u{2013}", "\(column)")
            return content.hint
        }
        for column in [ProcessColumn.threads, .switches, .faults, .virtualSize, .state, .openFiles, .peakMemory, .wakeups, .cpuAverage] {
            XCTAssertEqual(hint(bare(), column), ProcessColumnSpec.refused, "\(column)")
            XCTAssertEqual(hint(bare(user: 0), column), ProcessColumnSpec.refusedOther, "\(column)")
        }
        for column in [ProcessColumn.threads, .switches, .faults, .virtualSize, .state, .openFiles, .children] {
            XCTAssertEqual(hint(bare(user: 0, task: .notAsked, files: .notAsked), column), ProcessColumnSpec.tooEarly, "\(column)")
        }
        let first = bare(task: .given(CountingKernel.task(switches: 5))), full = bare(task: .given(CountingKernel.task(switches: nil, faults: nil)))
        XCTAssertEqual(hint(first, .switches), ProcessColumnSpec.tooEarly)
        XCTAssertEqual(hint(full, .switches), ProcessColumnSpec.full)
        XCTAssertEqual(hint(full, .faults), ProcessColumnSpec.full)
        XCTAssertEqual(hint(bare(), .path), ProcessColumnSpec.noPath)
        XCTAssertEqual(hint(bare(), .started), ProcessColumnSpec.noStart)
        XCTAssertEqual(hint(bare(), .age), ProcessColumnSpec.noStart)
    }

    func testWhatMustBeReadComesFromTheShownAndTheSortedColumn() {
        XCTAssertEqual(ProcessColumn.reads(ProcessColumn.usual, sort: nil), .coalitions)
        XCTAssertEqual(ProcessColumn.reads([.name, .threads, .faults], sort: nil), .task)
        XCTAssertEqual(ProcessColumn.reads([.name, .children], sort: ProcessSort(column: .openFiles, ascending: true)), [.children, .files])
        let calls = ProcessColumn.allCases.filter { !$0.spec.reads.isEmpty }
        XCTAssertEqual(calls, [.children, .cpu, .cpuOfMac, .cpuAverage, .cpuTime, .virtualSize, .disk, .diskRead, .diskWrite, .diskReadTotal, .diskWrittenTotal,
                               .state, .threads, .switches, .faults, .openFiles, .power, .energy, .appCPU, .appMemory, .appPower,
                               .signer, .team, .sandboxed, .hardened, .appName, .version, .bundleID, .responsible])
    }

    @MainActor
    func testAnUnknownOrDamagedStoredChoice() {
        XCTAssertEqual(ProcessColumn.shown(stored: ["path", "from-the-future", "cpu"]), [.name, .cpu, .path], "in the table's order, with the name")
        XCTAssertEqual(ProcessColumn.shown(stored: ["cpu", 7, "cpu"] as [Any]), [.name, .cpu])
        for damaged in [nil, "cpu", 5, [], ["from-the-future"], [1, 2], ["cpu": true], Data()] as [Any?] {
            XCTAssertEqual(ProcessColumn.shown(stored: damaged), ProcessColumn.usual, "\(String(describing: damaged))")
        }
        let key = "processInspectorColumns", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        Preferences.defaults.set(["name", "from-the-future", "threads"], forKey: key)
        let model = ProcessInspectorWindow().makeModel()        // never started: it reads no real process
        XCTAssertEqual(model.columns, [.name, .threads])
        model.setShown(.cpu, true)
        XCTAssertEqual(Preferences.defaults.object(forKey: key) as? [String], ["name", "cpu", "threads"])
        model.setShown(.cpu, false)
        model.setShown(.threads, false)
        XCTAssertEqual(Preferences.processInspectorColumns, [.name], "only the name is a choice too")
    }
}

/// #3087: columns that come and go in the window's table.
@MainActor
final class ProcessTableColumnChoiceTests: XCTestCase {
    private func started(_ feed: ProcessFeed, _ model: ProcessInspectorModel) async -> (ProcessTableController, NSWindow) {
        let controller = ProcessTableController(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 404), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scroll
        addTeardownBlock { @MainActor in model.stop(); window.contentView = nil }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        window.contentView?.layoutSubtreeIfNeeded()
        return (controller, window)
    }
    private func text(_ controller: ProcessTableController, _ column: ProcessColumn, row: Int = 0) -> String? {
        let n = controller.table.column(withIdentifier: .init(column.rawValue))
        guard n >= 0, controller.shown.indices.contains(row) else { return nil }
        return (controller.table.view(atColumn: n, row: row, makeIfNecessary: false) as? ProcessCell)?.label.stringValue
    }
    private func ids(_ controller: ProcessTableController) -> [String] { controller.table.tableColumns.map(\.identifier.rawValue) }

    /// The real reader over a counting kernel, from the click to the cell.
    func testAColumnIsReadOnlyWhileItIsShown() async {
        let kernel = CountingKernel()
        kernel.records = [CountingKernel.record(1), CountingKernel.record(2)]
        kernel.task = [1: CountingKernel.task(threads: 3, switches: 100)]
        let feed = ProcessFeed(), table = ReaderBox(kernel.source)
        feed.answer = { table.read($0) }
        let model = feed.model(), (controller, window) = await started(feed, model)
        XCTAssertEqual(kernel.calls, [0, 0], "today's columns")
        kernel.time += 1
        model.setShown(.switches, true)
        await eventually("read at once") { feed.waits.count == 2 }
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(kernel.calls, [2, 0])
        XCTAssertEqual([text(controller, .switches), text(controller, .switches, row: 1)], ["\u{2013}", "\u{2013}"], "no rate yet; refused")
        model.setShown(.threads, true)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(text(controller, .threads), "3", "from the reading that is there")
        XCTAssertEqual(feed.reads, 2)
        kernel.time += 1
        kernel.task = [1: CountingKernel.task(threads: 4, switches: 150)]
        feed.go()
        await eventually("next") { feed.waits.count == 3 }
        XCTAssertEqual([text(controller, .switches), text(controller, .threads)], ["50", "4"])
        XCTAssertEqual(kernel.calls, [4, 0], "one call for both columns")
        model.click(.threads)
        model.setShown(.switches, false)
        feed.go()
        await eventually("sorted") { feed.waits.count == 4 }
        XCTAssertEqual(kernel.calls, [6, 0])
        XCTAssertEqual(model.tree.sort?.column, .threads)
        model.setShown(.threads, false)
        XCTAssertTrue(model.tree.sort == nil, "nothing is sorted by a column that is not there")
        feed.go()
        await eventually("hidden") { feed.waits.count == 5 }
        XCTAssertEqual(kernel.calls, [6, 0])
        XCTAssertEqual(feed.asked, [.coalitions, [.task, .coalitions], [.task, .coalitions], [.task, .coalitions], .coalitions])
    }

    func testShownDuringAReadingItIsReadAfterItAndPausedNotAtAll() async {
        let feed = ProcessFeed([fakeProcess(1)]), model = feed.model()
        let (controller, window) = await started(feed, model)
        feed.held = true
        feed.go()
        await eventually("reading") { feed.running == 1 }
        model.setShown(.threads, true)
        model.setShown(.openFiles, true)
        feed.held = false
        await eventually("one more") { feed.waits.count == 2 }
        XCTAssertEqual(feed.asked, [.coalitions, .coalitions, [.task, .files, .coalitions]])
        XCTAssertEqual(feed.most, 1)
        model.togglePause()
        model.setShown(.children, true)
        window.contentView?.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(feed.reads, 3, "paused: the rows stay as they are")
        XCTAssertEqual(text(controller, .children), "\u{2013}")
        model.stop()
        model.setShown(.children, false)
        XCTAssertTrue(model.columns.contains(.children), "a closed window keeps nothing")
    }

    func testAColumnComesAndGoesAndTheRestStays() async throws {
        let feed = ProcessFeed((1...300).map { fakeProcess($0, parent: $0 == 2 ? 1 : 0, path: "/opt/p\($0)") })
        var kept: [[ProcessColumn]] = []
        let model = feed.model(keepColumns: { kept.append($0) }), (controller, window) = await started(feed, model)
        let table = controller.table, clip = controller.scroll.contentView
        XCTAssertEqual(ids(controller), ["name", "pid", "cpu", "memory", "disk", "user"])
        model.setOpen(ProcessIdentity(pid: 1, startSeconds: 10, startMicroseconds: 0), false)
        model.type("p")
        await eventually("searched") { model.isSearching }
        table.selectRowIndexes([60], byExtendingSelection: false)
        clip.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: 55).minY + 5))
        controller.scroll.reflectScrolledClipView(clip)
        window.contentView?.layoutSubtreeIfNeeded()
        let top = clip.bounds.minY, rows = model.rows.count, made = controller.changedCells
        let cell = table.view(atColumn: 1, row: 60, makeIfNecessary: false)
        XCTAssertTrue(cell != nil)

        model.setShown(.parentPID, true)
        model.setShown(.path, true)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(ids(controller), ["name", "pid", "parentPID", "cpu", "memory", "disk", "user", "path"])
        XCTAssertEqual(text(controller, .path, row: 60), "/opt/p61")
        XCTAssertEqual(text(controller, .cpu, row: 60), "0%")
        let path = table.view(atColumn: table.column(withIdentifier: .init("path")), row: 60, makeIfNecessary: false) as? ProcessCell
        let parent = table.view(atColumn: 2, row: 60, makeIfNecessary: false) as? ProcessCell
        XCTAssertEqual(path?.label.alignment, .left)
        XCTAssertEqual(parent?.label.alignment, .right)
        XCTAssertEqual(parent?.label.font, ProcessTableLook(generation: 1).digits)
        let column = table.tableColumn(withIdentifier: .init("parentPID"))
        XCTAssertEqual(column?.headerToolTip, "Parent PID")
        XCTAssertEqual(column?.headerCell.stringValue, "Parent")
        XCTAssertEqual(column?.headerCell.accessibilityLabel(), "Parent PID, not sorted")
        XCTAssertEqual(column?.width ?? 0, sz(70), accuracy: 0.5)
        XCTAssertTrue(table.tableColumn(withIdentifier: .init("cpu"))?.headerToolTip == nil)

        model.setShown(.cpu, false)
        model.setShown(.parentPID, false)
        model.setShown(.name, false)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(ids(controller), ["name", "pid", "memory", "disk", "user", "path"], "the name cannot go")
        XCTAssertEqual(kept.last, [.name, .pid, .memory, .disk, .user, .path])
        XCTAssertEqual(kept.count, 4)
        XCTAssertEqual(clip.bounds.minY, top, accuracy: 0.5)
        XCTAssertEqual(table.selectedRowIndexes, [60])
        XCTAssertEqual(model.rows.count, rows)
        XCTAssertEqual(model.search.text, "p")
        XCTAssertFalse(model.tree.closed.isEmpty)
        XCTAssertTrue(table.view(atColumn: 1, row: 60, makeIfNecessary: false) === cell, "the cells of the other columns stay")
        XCTAssertEqual(controller.changedCells, made)
        XCTAssertEqual(feed.reads, 1, "nothing here needs another reading")
        feed.rows = (1...300).map { fakeProcess($0, memory: 9 << 20) }
        feed.go()
        await eventually("refreshed") { feed.waits.count == 2 }
        XCTAssertEqual(text(controller, .memory, row: 60), "9 MB", "each cell is filled by its own column")
    }

    func testTheHeadersMenuHasATickForEachColumn() async throws {
        let feed = ProcessFeed([fakeProcess(1)]), model = feed.model(), (controller, _) = await started(feed, model)
        let header = try XCTUnwrap(controller.table.headerView as? ProcessHeaderView)
        let menu = try XCTUnwrap(header.onMenu?())
        XCTAssertEqual(menu.items.map(\.title), ProcessColumn.allCases.map(\.spec.name))
        XCTAssertEqual(menu.items.filter { $0.state == .on }.map(\.title), ["Name", "PID", "CPU", "Memory", "Disk", "User"])
        XCTAssertEqual(menu.items.filter { !$0.isEnabled }.map(\.title), ["Name"])
        (menu.items.first { $0.title == "Nice value" } as? ProcessMenuItem)?.press()
        (menu.items.first { $0.title == "CPU" } as? ProcessMenuItem)?.press()
        XCTAssertEqual(ids(controller), ["name", "pid", "memory", "disk", "user", "nice"])
        let next = header.onMenu?()?.items.filter { $0.state == .on }.map(\.title)
        XCTAssertEqual(next, ["Name", "PID", "Memory", "Disk", "User", "Nice value"])
        model.actions.ask(force: false, model.rows.map(\.id))
        XCTAssertTrue(header.onMenu?() == nil, "not under a question")
        model.actions.answer(false)
    }
}

/// The real table behind a feed, for one reading at a time.
private final class ReaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var table: ProcessTable
    init(_ source: ProcessSource) { table = ProcessTable(source: source) }
    func read(_ reads: ProcessReads) -> [ProcessRow]? { lock.withLock { table.read(reads) } }
}
