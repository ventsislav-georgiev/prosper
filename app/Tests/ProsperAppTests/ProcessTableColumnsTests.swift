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
    private var _ports: [Int32: Int] = [:], _portCalls = 0          // #3641

    var time: Double { get { lock.withLock { _time } } set { lock.withLock { _time = newValue } } }
    var date: Double { get { lock.withLock { _date } } set { lock.withLock { _date = newValue } } }
    var records: [ProcessRecord] { get { lock.withLock { _records } } set { lock.withLock { _records = newValue } } }
    var usage: [Int32: ProcessUsage] { get { lock.withLock { _usage } } set { lock.withLock { _usage = newValue } } }
    var task: [Int32: ProcessTaskNumbers] { get { lock.withLock { _task } } set { lock.withLock { _task = newValue } } }
    var open: [Int32: Int] { get { lock.withLock { _open } } set { lock.withLock { _open = newValue } } }
    var ports: [Int32: Int] { get { lock.withLock { _ports } } set { lock.withLock { _ports = newValue } } }
    var portCalls: Int { lock.withLock { _portCalls } }
    /// Calls for the task and for the open files so far.
    var calls: [Int] { lock.withLock { [_tasks, _files] } }

    var source: ProcessSource {
        ProcessSource(
            now: { self.time }, list: { self.records }, usage: { self.usage[$0] }, path: { _ in nil }, userName: { _ in "example" },
            date: { self.date },
            task: { pid in self.lock.withLock { self._tasks += 1; return self._task[pid] } },
            files: { pid in self.lock.withLock { self._files += 1; return self._open[pid] } },
            ports: { pid in self.lock.withLock { self._portCalls += 1; return self._ports[pid] } })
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

    /// #3641
    func testThePortsAreAskedForAlone() {
        let kernel = Kernel()
        kernel.records = [Kernel.record(1), Kernel.record(2)]
        kernel.ports = [1: 12]
        var table = ProcessTable(source: kernel.source)
        XCTAssertEqual(table.read([.task, .files, .children])?.map(\.ports), [.notAsked, .notAsked])
        XCTAssertEqual(kernel.portCalls, 0)
        let calls = kernel.calls
        XCTAssertEqual(table.read(.ports)?.map(\.ports), [.given(12), .refused])
        XCTAssertEqual(kernel.portCalls, 2, "one for each process")
        XCTAssertEqual(kernel.calls, calls, "and no other")
    }

    func testAnAnswerThatIsNoTableOfPortsIsNotKnown() {
        func ports(_ places: UInt32, _ free: UInt32, size: Int32 = 8) -> Int? { ProcessSource.ports(size: size, places: places, free: free) }
        XCTAssertEqual([ports(32, 20), ports(128, 16), ports(32, 31), ports(1, 0), ports(1 << 24, 0)], [11, 111, 0, 0, 1 << 24 - 1])
        for (places, free) in [(0, 0), (32, 32), (32, 33), (0, .max), (.max, .max), (.max, 0), (1 << 24 + 1, 5)] as [(UInt32, UInt32)] {
            XCTAssertTrue(ports(places, free) == nil, "\(places) \(free)")
        }
        for size in [-1, 0, 4, 7, 9, 16] as [Int32] { XCTAssertTrue(ports(32, 20, size: size) == nil, "\(size) bytes") }
    }

    /// This test program itself, whose other threads may take and give back a few, and a child of it.
    func testThePortsOfThisProgramAndOfAChildOnTheRealMac() throws {
        let before = try XCTUnwrap(ProcessSource.countPorts(getpid()))
        var names: [mach_port_name_t] = []
        defer { for name in names { mach_port_mod_refs(mach_task_self_, name, MACH_PORT_RIGHT_RECEIVE, -1) } }
        for _ in 0..<2_000 {
            var name = mach_port_name_t()
            guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &name) == KERN_SUCCESS else { break }
            names.append(name)
        }
        XCTAssertEqual(names.count, 2_000)
        XCTAssertEqual(Double(try XCTUnwrap(ProcessSource.countPorts(getpid())) - before), 2_000, accuracy: 300)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["60"]
        (p.standardInput, p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
        try p.run()
        defer { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        let id = try ProcessDetailSource.record(p.processIdentifier).get().id
        let counts = try XCTUnwrap(ProcessDetailSource.live(file: { _, _ in nil }).counts(id))
        XCTAssertTrue((1..<1_000).contains(counts.ports.value ?? -1), "\(counts.ports)")
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
        XCTAssertTrue(ProcessSource.countPorts(p.processIdentifier) == nil, "it has ended")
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
                                    energy: n, fastSeconds: 10 * n * n * n, cycles: u),
            rates: ProcessRates(cpu: n, diskRead: n, diskWritten: n, cpuSystem: n / 4, wakeups: n, memoryChange: n, power: n),
            age: 100 * n, children: k,
            task: .given(ProcessTaskNumbers(threads: k, running: 0, switches: u, faults: u, virtualSize: u)), switchRate: n, openFiles: .given(k), ports: .given(k))
        row.architecture = k == 1 ? .apple : .rosetta
        row.group = ProcessGroup(members: 2, memory: n, usage: .given(CoalitionUsage()), rates: .init(cpu: n, power: n))
        row.facts.signing = .given(ProcessSigning(flags: k == 1 ? 0x2001_0801 : 0x2000_0001, team: "TEAM\(k)"))
        row.facts.isSandboxed = .given(k == 1)
        row.facts.bundle = .given(ProcessBundle(name: "App \(k)", version: "\(k).0", identifier: "com.example.\(k)"))
        row.facts.responsible = .given(ProcessResponsible(pid: 50, name: "owner \(k)"))
        row.gpu = .given(ProcessGPU(clients: 1, seconds: Double(k), share: Double(k) / 10))
        row.network = .given(ProcessNetwork(received: u, sent: u, rates: FlowRates(received: n, sent: n), since: Date(timeIntervalSince1970: 0)))      // #3507
        row.comment = "note \(k)"
        (row.isBackground, row.service) = (k == 1, .label("com.example.\(k)"))
        row.window = .title("Window \(k)", more: 0)
        (row.commandLine, row.workingFolder) = (.line("--number \(k)"), .given("/opt/work\(k)"))        // #3233
        row.session = ProcessRowSession(name: "s\(k)", master: ProcessIdentity(pid: 50, startSeconds: 1, startMicroseconds: 0))
        return row
    }
    /// Nothing is known of it.
    private func bare(user: UInt32 = 501, task: ProcessAnswer<ProcessTaskNumbers> = .refused, files: ProcessAnswer<Int> = .refused, ports: ProcessAnswer<Int> = .refused) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: 9, startSeconds: 0, startMicroseconds: 0), parentPID: 0, userID: user, user: nil, state: nil, nice: 0,
                   name: "bare", path: nil, numbers: nil, rates: nil, task: task, openFiles: files, ports: ports)
    }

    func testTheTextOfEveryColumn() {
        var row = ProcessRow(
            id: ProcessIdentity(pid: 7, startSeconds: 1_000_000, startMicroseconds: 0), parentPID: 3, userID: 0, user: "root", state: .sleeping,
            nice: 5, name: "tool", path: "/usr/bin/tool",
            numbers: ProcessNumbers(cpuSeconds: 3_725.5, memory: 50 << 20, diskRead: 3 << 20, diskWritten: 2 << 30, systemSeconds: 1,
                                    peakMemory: 80 << 20, residentMemory: 60 << 20, energy: 7_200, fastSeconds: 372.55, cycles: 12_345_678_901),
            rates: ProcessRates(cpu: 1.5, diskRead: 2_000_000, diskWritten: 3_000, cpuSystem: 0.5, wakeups: 12.4, memoryChange: -Double(5 << 20), power: 0.25),
            age: 90_061, children: 2,
            task: .given(ProcessTaskNumbers(threads: 9, running: 0, switches: 100, faults: 4_096, virtualSize: 4 << 30)),
            switchRate: 250, openFiles: .given(11), ports: .given(12_345))
        (row.architecture, row.isBackground, row.service) = (.rosetta, true, .label("com.example\n.tool\u{202E}"))
        row.window = .title("Orders\n\u{202E}2026", more: 2)
        (row.commandLine, row.workingFolder) = (.line("--all \"a b\""), .given("/opt/a\n\u{202E}b"))     // #3233
        row.gpu = .given(ProcessGPU(clients: 2, seconds: 75.5, share: 0.12345))
        row.network = .given(ProcessNetwork(received: 3 << 20, sent: 2 << 30, rates: FlowRates(received: 2_000_000, sent: 3_000), since: row.id.started))
        row.comment = "Keep\n[this](https://example.com)\u{202E}"
        row.session = ProcessRowSession(name: "api\u{202E}", master: row.id)
        row.group = ProcessGroup(members: 3, memory: Double(70 << 20), membersWithoutMemory: 1, usage: .given(CoalitionUsage()),
                                 rates: .init(cpu: 1.75, power: 3.21))
        row.facts.signing = .given(ProcessSigning(flags: 0x2000_0001, team: "ABCDE12345"))
        row.facts.isSandboxed = .given(false)
        row.facts.bundle = .given(ProcessBundle(name: "Example\nApp", version: "1.2\u{202E}", identifier: "com.example.app"))
        row.facts.responsible = .given(ProcessResponsible(pid: 5, name: "Example"))
        let cores = Double(ProcessInfo.processInfo.processorCount)
        let texts: [ProcessColumn: String] = [
            .name: "tool", .pid: "7", .parentPID: "3", .children: "2",
            .cpu: "150%", .cpuOfMac: String(format: "%.2f%%", 150 / cores), .cpuAverage: "4.1%", .cpuSystem: "50.0%", .cpuProgram: "100.0%",
            .cpuTime: "1:02:05", .cpuHistory: String(format: "%.2f%%", 150 / cores), .memoryHistory: "50 MB", .diskHistory: "2.0 MB/s",
            .gpu: "12.35%", .gpuTime: "1:15.50", .gpuHistory: "12.35%",
            .memory: "50 MB", .peakMemory: "80 MB", .memoryChange: "\u{2212}5 MB", .residentMemory: "60 MB", .virtualSize: "4.0 GB",
            .disk: "2.0 MB/s", .diskRead: "2.0 MB/s", .diskWrite: "3 KB/s", .diskReadTotal: "3 MB", .diskWrittenTotal: "2.0 GB", .diskTotal: "2.0 GB",
            .networkReceive: "2.0 MB/s", .networkSend: "3 KB/s", .network: "2.0 MB/s", .networkReceived: "3 MB", .networkSent: "2.0 GB", .networkTotal: "2.0 GB",
            .user: "root", .root: "Yes", .nice: "5", .background: "Yes", .state: "Sleeping",
            .threads: "9", .switches: "250", .faults: "4096", .wakeups: "12", .openFiles: "11", .ports: "12345",
            .power: "250 mW", .energy: "2.0 Wh", .fastCores: "10.0%", .cycles: "12.35 G", .appCPU: "175%", .appMemory: "70 MB", .appPower: "3.2 W",
            .timeline: row.id.started.formatted(date: .numeric, time: .standard),
            .started: row.id.started.formatted(date: .numeric, time: .standard), .age: "1 d 1 h", .path: "/usr/bin/tool",
            .signer: "Developer (ABCDE12345)", .team: "ABCDE12345", .sandboxed: "No", .hardened: "No", .protected: "No", .architecture: "Intel (Rosetta)",
            .appName: "Example App", .version: "1.2", .bundleID: "com.example.app", .responsible: "Example (5)",
            .comment: "Keep [this](https://example.com)", .session: "api", .service: "com.example .tool", .windowTitle: "Orders 2026 +2",
            .arguments: "--all \"a b\"", .folder: "/opt/a b",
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
        XCTAssertEqual(ProcessColumn.usual, [.name, .pid, .cpuOfMac, .cpuHistory, .gpu, .memory, .disk, .user])
        XCTAssertEqual(ProcessColumn.usual.map(\.spec.title), ["Name", "PID", "CPU", "CPU History", "GPU", "Memory", "Disk", "User"])
        XCTAssertEqual(ProcessColumn.usual.map(\.spec.width), [300, 70, 70, 100, 70, 90, 100, 130])
    }

    func testADashSaysWhy() {
        func hint(_ row: ProcessRow, _ column: ProcessColumn) -> String? {
            let content = ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), column, ownUser: 501)
            XCTAssertEqual(content.text, "\u{2013}", "\(column)")
            return content.hint
        }
        for column in [ProcessColumn.threads, .switches, .faults, .virtualSize, .state, .openFiles, .ports, .peakMemory, .wakeups, .cpuAverage] {
            XCTAssertEqual(hint(bare(), column), ProcessColumnSpec.refused, "\(column)")
            XCTAssertEqual(hint(bare(user: 0), column), ProcessColumnSpec.refusedOther, "\(column)")
        }
        for column in [ProcessColumn.threads, .switches, .faults, .virtualSize, .state, .openFiles, .ports, .children] {
            XCTAssertEqual(hint(bare(user: 0, task: .notAsked, files: .notAsked, ports: .notAsked), column), ProcessColumnSpec.tooEarly, "\(column)")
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
        XCTAssertEqual(ProcessColumn.reads(ProcessColumn.usual, sort: nil), [.coalitions, .totals, .gpu])
        XCTAssertEqual(ProcessColumn.reads([.name, .threads, .faults], sort: nil), .task)
        XCTAssertEqual(ProcessColumn.reads([.name, .children], sort: ProcessSort(column: .openFiles, ascending: true)), [.children, .files])
        XCTAssertEqual(ProcessColumn.reads([.name, .ports], sort: nil), .ports)
        let calls = ProcessColumn.allCases.filter { !$0.spec.reads.isEmpty }
        XCTAssertEqual(calls, [.children, .cpuOfMac, .cpuHistory, .cpu, .cpuAverage, .cpuTime, .gpu, .gpuTime, .gpuHistory, .memory, .memoryHistory, .virtualSize, .disk, .diskHistory, .diskRead, .diskWrite, .diskReadTotal, .diskWrittenTotal, .diskTotal,
                               .networkReceive, .networkSend, .network, .networkReceived, .networkSent, .networkTotal,
                               .state, .threads, .switches, .faults, .openFiles, .ports, .power, .energy, .appCPU, .appMemory, .appPower,
                               .signer, .team, .sandboxed, .hardened, .protected, .appName, .version, .bundleID, .responsible, .session, .service, .windowTitle, .arguments, .folder])
    }

    @MainActor
    func testAnUnknownOrDamagedStoredChoice() {
        XCTAssertEqual(ProcessColumn.shown(stored: ["path", "from-the-future", "cpu", "name", "path"]), [.name, .path, .cpu], "in the person's order, the name first, each once")
        XCTAssertEqual(ProcessColumn.shown(stored: ["name", "pid", "cpu", "user", "path"]), [.name, .pid, .cpu, .user, .path], "as the version before kept it")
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
        XCTAssertEqual(Preferences.defaults.object(forKey: key) as? [String], ["name", "threads", "cpu"], "at the end")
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

    /// #3641: from the click to the cell, a saved set and a saved list.
    func testThePortsAreReadOnlyWhileTheirColumnIsShown() async {
        let kernel = CountingKernel()
        kernel.records = [CountingKernel.record(1), CountingKernel.record(2)]
        kernel.ports = [1: 4_321]
        let feed = ProcessFeed(), table = ReaderBox(kernel.source)
        feed.answer = { table.read($0) }
        let model = feed.model(), (controller, window) = await started(feed, model)
        XCTAssertFalse(model.columns.contains(.ports), "off at first")
        XCTAssertEqual(kernel.portCalls, 0)
        model.setShown(.ports, true)
        await eventually("read at once") { feed.waits.count == 2 }
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(kernel.portCalls, 2)
        XCTAssertEqual(Set([text(controller, .ports), text(controller, .ports, row: 1)]), ["4321", "\u{2013}"])
        XCTAssertTrue(ProcessListFile.text(model.shot().table(false)).contains("4321"))
        XCTAssertEqual(ProcessColumnSet(name: "Mine", stored: model.columns.map(\.rawValue)).columns.last, .ports)
        model.setShown(.ports, false)
        feed.go()
        await eventually("hidden") { feed.waits.count == 3 }
        XCTAssertEqual(kernel.portCalls, 2)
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
        let model = feed.model(columns: ProcessColumn.texts, keepColumns: { kept.append($0) }), (controller, window) = await started(feed, model)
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
        XCTAssertEqual(ids(controller), ["name", "pid", "cpu", "memory", "disk", "user", "parentPID", "path"])
        XCTAssertEqual(text(controller, .path, row: 60), "/opt/p61")
        XCTAssertEqual(text(controller, .cpu, row: 60), "0%")
        let path = table.view(atColumn: table.column(withIdentifier: .init("path")), row: 60, makeIfNecessary: false) as? ProcessCell
        let parent = table.view(atColumn: 6, row: 60, makeIfNecessary: false) as? ProcessCell
        XCTAssertEqual(path?.label.alignment, .left)
        XCTAssertEqual(parent?.label.alignment, .right)
        XCTAssertEqual(parent?.label.font, ProcessTableLook(generation: 1).digits)
        let column = table.tableColumn(withIdentifier: .init("parentPID"))
        XCTAssertEqual(column?.headerToolTip, "Parent PID")
        XCTAssertEqual(column?.headerCell.stringValue, "Parent")
        XCTAssertEqual(column?.headerCell.accessibilityLabel(), "Parent PID, not sorted")
        XCTAssertEqual(column?.width ?? 0, sz(70), accuracy: 0.5)
        XCTAssertEqual(table.tableColumn(withIdentifier: .init("cpu"))?.headerToolTip, "CPU per Core, all programs together not known\n100% is one core. A program that keeps several busy has more.")
        XCTAssertTrue(table.tableColumn(withIdentifier: .init("user"))?.headerToolTip == nil)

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
        func items(_ menu: NSMenu?) -> [NSMenuItem] {
            menu?.items.filter { item in ProcessColumnGroup.allCases.contains { $0.rawValue == item.title } }.flatMap { $0.submenu?.items ?? [] } ?? []
        }
        let menu = try XCTUnwrap(header.onMenu?(2))
        XCTAssertEqual(menu.items.map(\.title), ["Hide CPU", ""] + ProcessColumnGroup.allCases.map(\.rawValue)
            + ["", "Choose Columns\u{2026}", "Column Sets", "Usual Columns", "", "Row Colours\u{2026}"])
        XCTAssertEqual(items(menu).count, ProcessColumn.allCases.count)
        XCTAssertEqual(Set(items(menu).map(\.title)), Set(ProcessColumn.allCases.map(\.spec.name)), "every column once")
        XCTAssertEqual(Set(items(menu).filter { $0.state == .on }.map(\.title)), ["Name", "PID", "CPU", "CPU History", "GPU", "Memory", "Disk", "User"])
        XCTAssertEqual(items(menu).filter { !$0.isEnabled }.map(\.title), ["Name"])
        XCTAssertEqual(menu.items.first { $0.title == "Usual Columns" }?.isEnabled, false, "they are shown")
        press(items(menu).first { $0.title == "Nice value" })
        press(menu.items.first)
        XCTAssertEqual(ids(controller), ["name", "pid", "cpuHistory", "gpu", "memory", "disk", "user", "nice"])
        let next = try XCTUnwrap(header.onMenu?(0))
        XCTAssertEqual(Set(items(next).filter { $0.state == .on }.map(\.title)), ["Name", "PID", "CPU History", "GPU", "Memory", "Disk", "User", "Nice value"])
        XCTAssertEqual(next.items.first?.title, "Hide Name")
        XCTAssertEqual(next.items.first?.isEnabled, false)
        XCTAssertEqual(header.onMenu?(-1)?.items.first?.title, "Process", "past the last column there is nothing to hide")
        press(next.items.first { $0.title == "Usual Columns" })
        XCTAssertEqual(model.columns, ProcessColumn.usual)
        let rect = header.headerRect(ofColumn: 5), at = header.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertEqual(header.menu(for: click)?.items.first?.title, "Hide Memory", "the one under the pointer")
        for column in ProcessColumn.usual where column != .name { press(header.onMenu?(controller.table.column(withIdentifier: .init(column.rawValue)))?.items.first) }
        XCTAssertEqual(ids(controller), ["name"], "the last one beside the name can go too")
        model.actions.ask(force: false, model.rows.map(\.id))
        XCTAssertTrue(header.onMenu?(0) == nil, "not under a question")
        model.actions.answer(false)
    }

    private func press(_ item: NSMenuItem?) {
        guard let item = item as? ProcessMenuItem else { return XCTFail("no such entry") }
        item.press()
    }

    // MARK: the order (#3090)

    /// AppKit moves the column and tells the delegate; the drag itself needs a mouse.
    func testADraggedHeaderChangesTheOrderAndNothingElse() async throws {
        let feed = ProcessFeed((1...300).map { fakeProcess($0, cpu: Double($0)) })
        var kept: [[ProcessColumn]] = []
        let model = feed.model(columns: ProcessColumn.texts, keepColumns: { kept.append($0) }), (controller, window) = await started(feed, model)
        let table = controller.table, clip = controller.scroll.contentView
        XCTAssertTrue(table.allowsColumnReordering)
        model.click(.cpu)
        table.selectRowIndexes([60], byExtendingSelection: false)
        clip.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: 55).minY + 5))
        controller.scroll.reflectScrolledClipView(clip)
        window.contentView?.layoutSubtreeIfNeeded()
        let top = clip.bounds.minY, made = controller.changedCells, widths = table.tableColumns.map(\.width).sorted()
        let cell = table.view(atColumn: 2, row: 60, makeIfNecessary: false)
        XCTAssertTrue(cell != nil)
        table.moveColumn(2, toColumn: 4)
        XCTAssertEqual(kept, [[.name, .pid, .memory, .disk, .cpu, .user]], "one save")
        XCTAssertEqual(model.columns, [.name, .pid, .memory, .disk, .cpu, .user])
        XCTAssertTrue(model.move(.user, to: 1))
        XCTAssertEqual(ids(controller), ["name", "user", "pid", "memory", "disk", "cpu"], "and the model moves the table")
        XCTAssertEqual(kept.count, 2)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(table.view(atColumn: 5, row: 60, makeIfNecessary: false) === cell, "the cells move along")
        XCTAssertEqual(controller.changedCells, made)
        XCTAssertEqual(table.selectedRowIndexes, [60])
        XCTAssertEqual(clip.bounds.minY, top, accuracy: 0.5)
        XCTAssertEqual(table.tableColumns.map(\.width).sorted(), widths)
        XCTAssertEqual(model.tree.sort?.column, .cpu)
        XCTAssertEqual(table.tableColumns.last?.headerCell.accessibilityLabel(), "CPU per Core, all programs together not known, sorted descending")
        feed.rows = (1...300).map { fakeProcess($0, cpu: Double($0), memory: 9 << 20) }
        XCTAssertEqual(feed.reads, 1, "a move reads nothing")
        feed.go()
        await eventually("refreshed") { feed.waits.count == 2 }
        XCTAssertEqual(text(controller, .memory, row: 60), "9 MB", "each cell is filled by its own column")
    }

    func testNothingGoesBeforeTheName() async {
        let feed = ProcessFeed([fakeProcess(1)])
        var kept: [[ProcessColumn]] = []
        let model = feed.model(keepColumns: { kept.append($0) }), (controller, _) = await started(feed, model), table = controller.table
        func may(_ from: Int, _ to: Int) -> Bool? { table.delegate?.tableView?(table, shouldReorderColumn: from, toColumn: to) }
        XCTAssertEqual([may(0, -1), may(0, 2), may(2, 0)], [false, false, false])
        XCTAssertEqual([may(2, -1), may(2, 1), may(1, 5)], [true, true, true])
        table.moveColumn(2, toColumn: 0)
        XCTAssertEqual(ids(controller), ProcessColumn.usual.map(\.rawValue), "put back")
        for (column, place) in [(ProcessColumn.name, 2), (.cpuOfMac, 0), (.cpuOfMac, -1), (.cpuOfMac, 8), (.cpuOfMac, 2), (.threads, 1)] {
            XCTAssertFalse(model.move(column, to: place), "\(column) \(place)")
        }
        XCTAssertEqual(kept, [])
        model.stop()
        XCTAssertFalse(model.move(.cpuOfMac, to: 1))
        XCTAssertEqual(kept, [], "a closed window keeps nothing")
    }

    /// The drag began over other columns than the model has at its end.
    func testADragThatEndsAfterTheColumnsChangedGivesWay() async {
        let feed = ProcessFeed([fakeProcess(1)]), model = feed.model(), (controller, _) = await started(feed, model)
        let tell = model.onColumns
        model.onColumns = nil
        model.show([.name, .cpu, .path])
        model.onColumns = tell
        controller.table.moveColumn(1, toColumn: 3)
        XCTAssertEqual(model.columns, [.name, .cpu, .path])
        XCTAssertEqual(ids(controller), ["name", "cpu", "path"])
    }

    // MARK: sets (#3090)

    func testASetIsOneSaveAndOneReading() async throws {
        let kernel = CountingKernel()
        kernel.records = [CountingKernel.record(1), CountingKernel.record(2)]
        kernel.task = [1: CountingKernel.task(threads: 3), 2: CountingKernel.task(threads: 4)]
        let feed = ProcessFeed(), table = ReaderBox(kernel.source)
        feed.answer = { table.read($0) }
        let many: [ProcessColumn] = [.threads, .openFiles, .children, .state, .faults, .virtualSize, .nice, .path, .age, .parentPID]
        let sets = [ProcessColumnSet(name: "All", stored: many.map(\.rawValue)),
                    ProcessColumnSet(name: "Later", stored: ["from-the-future"])]
        var kept: [[ProcessColumn]] = []
        let model = feed.model(keepColumns: { kept.append($0) }, sets: sets), (controller, window) = await started(feed, model)
        func choose(_ name: String) {
            let menu = (controller.table.headerView as? ProcessHeaderView)?.onMenu?(-1)
            press(menu?.items.first { $0.title == "Column Sets" }?.submenu?.items.first { $0.title == name })
        }
        feed.held = true
        feed.go()
        await eventually("reading") { feed.running == 1 }
        model.click(.cpuOfMac)
        choose("All")
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(ids(controller), ["name"] + many.map(\.rawValue), "in the set's order")
        XCTAssertEqual(kept, [[.name] + many])
        XCTAssertTrue(model.tree.sort == nil, "CPU is not there any more")
        let n = controller.table.column(withIdentifier: .init("threads"))
        let cell = controller.table.view(atColumn: n, row: 0, makeIfNecessary: false) as? ProcessCell
        XCTAssertEqual(cell?.label.stringValue, "\u{2013}")
        XCTAssertEqual(cell?.label.toolTip, ProcessColumnSpec.tooEarly)
        feed.held = false
        await eventually("one more") { feed.waits.count == 2 }
        XCTAssertEqual(feed.reads, 3, "one reading for all ten")
        XCTAssertEqual(feed.asked.last, [.task, .files, .children])
        XCTAssertEqual(Set([text(controller, .threads), text(controller, .threads, row: 1)]), ["3", "4"])
        choose("Later")
        XCTAssertEqual(ids(controller), ["name"], "nothing this version knows")
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(controller.shown.count, 2)
        choose("All")
        choose("All")
        XCTAssertEqual(kept.count, 3, "the same again is no change")
        XCTAssertEqual(feed.reads, 3, "all of it was in the last reading")
        model.togglePause()
        model.show([.name, .signer])
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(feed.reads, 3, "paused")
        model.togglePause()
        await eventually("on") { feed.reads == 4 }
        XCTAssertEqual(feed.asked.last, .signing)
    }

    /// Without a view over it: also a table that still has the keys does nothing under a panel.
    func testTheTableIsQuietUnderAPanel() async throws {
        let feed = ProcessFeed([fakeProcess(1), fakeProcess(2, parent: 1)]), model = feed.model(), (controller, window) = await started(feed, model)
        let table = controller.table
        var found = 0
        model.focusField = { found += 1 }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                           characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        let left = String(Character(NSEvent.SpecialKey.leftArrow.unicodeScalar))
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([0], byExtendingSelection: false)
        for open in [model.choice.openChooser, model.choice.askName] {
            open()
            XCTAssertFalse(table.acceptsFirstResponder)
            for event in [try key(3, "f", .command), try key(15, "r", .command), try key(35, "p", .command), try key(51, "\u{7F}", .command)] {
                _ = table.performKeyEquivalent(with: event)
            }
            table.keyDown(with: try key(123, left))
            XCTAssertEqual(found, 0)
            XCTAssertEqual(feed.reads, 1)
            XCTAssertFalse(model.refresh.isPaused)
            XCTAssertTrue(model.actions.question == nil)
            XCTAssertEqual(controller.shown.count, 2, "the branch stays open")
            XCTAssertTrue(controller.menu(at: 0) == nil && controller.columnMenu(at: 1) == nil)
            model.choice.close()
            XCTAssertTrue(window.firstResponder === table)
        }
        table.keyDown(with: try key(123, left))
        XCTAssertEqual(controller.shown.count, 1, "and works again")
        model.actions.ask(force: false, model.rows.map(\.id))
        model.choice.openChooser()
        XCTAssertTrue(model.choice.panel == nil, "one at a time")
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
