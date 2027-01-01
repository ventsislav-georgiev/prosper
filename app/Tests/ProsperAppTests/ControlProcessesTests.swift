import Darwin
import Foundation
import ProsperControl
import XCTest
import os
@testable import ProsperApp
@testable import StatsCore

/// #3197: a made-up Mac: its processes, what they answer and what they were started with. No real list, no dch, no socket.
final class ControlMadeUpPrograms: @unchecked Sendable {
    static let folder = "/Users/example/.dch", other = "/Users/example/.dch-other", user: UInt32 = 501
    struct Program {
        var record: ProcessRecord, path: String?, memory: UInt64?, arguments: [String]?, owner: Int32?, said: [UInt8]?, leader: Int32
    }
    private let lock = NSLock()
    private var programs: [Program] = []
    private var asked: [String: [Int32]] = [:], owners: [String] = []
    /// Runs before a call to one process: a row changes the Mac here.
    var before: (@Sendable (_ call: String, _ pid: Int32) -> Void)?
    /// Runs before a socket is asked, outside the lock.
    var beforeOwner: (@Sendable (String) -> Void)?
    var hasNoList = false
    var time = 100.0, busyTicks: UInt64 = 0
    /// #3436: bytes read, wakeups and nanojoules of each program, times its number.
    var used: UInt64 = 0

    func add(_ pid: Int32, parent: Int32 = 1, start: Int = 10, _ name: String = "tool", path: String? = nil, memory: UInt64? = 100, user: UInt32 = ControlMadeUpPrograms.user,
             state: ProcessState = .running, arguments: [String]? = ["tool"], owner: Int32? = nil, said: [UInt8]? = nil, leader: Int32 = 500) {
        lock.withLock {
            programs.append(Program(
                record: ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: user, state: state, nice: 0, shortName: name),
                path: path ?? "/opt/example/\(name)", memory: memory, arguments: arguments, owner: owner, said: said, leader: leader))
        }
    }
    /// `owner`: who answers on its socket; by default it does.
    func master(_ pid: Int32, parent: Int32 = 1, start: Int = 10, _ session: String, in folder: String = ControlMadeUpPrograms.folder, owner: Int32? = nil) {
        add(pid, parent: parent, start: start, "dch", arguments: ["dch", "--master-of", "\(folder)/\(session).sock", "--", "claude"], owner: owner ?? pid)
    }
    func change(_ pid: Int32, _ change: (inout Program) -> Void) {
        lock.withLock { if let place = programs.firstIndex(where: { $0.record.id.pid == pid }) { change(&programs[place]) } }
    }
    func end(_ pid: Int32) { lock.withLock { programs.removeAll { $0.record.id.pid == pid } } }
    func calls(_ kind: String) -> [Int32] { lock.withLock { asked[kind] ?? [] }.sorted() }
    var ownerCalls: [String] { lock.withLock { owners }.sorted() }

    private func program(_ call: String, _ pid: Int32) -> Program? {
        before?(call, pid)
        return lock.withLock {
            asked[call, default: []].append(pid)
            return programs.first { $0.record.id.pid == pid }
        }
    }

    var source: ProcessSource {
        ProcessSource(
            now: { self.time }, list: { self.hasNoList ? nil : self.lock.withLock { self.programs.map(\.record) } },
            usage: { pid in
                self.lock.withLock { self.programs.first { $0.record.id.pid == pid }?.memory }
                    .map { ProcessUsage(cpuTicks: self.busyTicks * UInt64(pid), memory: $0, diskRead: self.used * UInt64(pid), diskWritten: 0, wakeups: self.used * UInt64(pid), energy: self.used * UInt64(pid)) }
            },
            path: { pid in self.lock.withLock { self.programs.first { $0.record.id.pid == pid }?.path } }, userName: { $0 == 0 ? "root" : "example" })
    }

    var sessions: ProcessSessions {
        ProcessSessions(calls: CallerSession(
            caller: { _ in nil }, isRunning: { _ in false },
            entry: { pid in
                self.program("entry", pid).map { .init(seconds: $0.record.id.startSeconds, microseconds: $0.record.id.startMicroseconds,
                                                       parent: $0.record.parentPID, isOurs: $0.record.userID == Self.user) }
            },
            arguments: { self.program("arguments", $0)?.arguments },
            owner: { path in
                self.beforeOwner?(path)
                return self.lock.withLock {
                    self.owners.append(path)
                    return self.programs.first { $0.arguments?.contains(path) == true }?.owner
                }
            },
            plain: { $0 }),
            label: { pid in self.program("label", pid)?.said.flatMap { bytes in bytes.withUnsafeBytes(ProcessSessionLabel.parse) } },
            leader: { self.program("leader", $0)?.leader ?? -1 }, user: Self.user)
    }

    var rows: [ProcessRow] {
        var table = ProcessTable(source: source)
        return table.read() ?? []
    }

    func find(known: Set<String> = [], patience: TimeInterval = 5) -> ProcessSessions.Found {
        var sessions = sessions
        sessions.patience = patience
        return sessions.find(rows, folders: [Self.folder, Self.other], known: known)
    }
}

private extension ProcessSessions.Found {
    /// "pid:session", "-" for a master without a name; by pid.
    var list: [String] {
        masterOf.map { (pid: $0.key.pid, name: masters[$0.value].name ?? "-") }.sorted { $0.pid < $1.pid }.map { "\($0.pid):\($0.name)" }
    }
    var says: [Int32: String] { Dictionary(startedBySays.map { ($0.key.pid, $0.value) }, uniquingKeysWith: { first, _ in first }) }
}

/// As KERN_PROCARGS2 gives it: the count, the path, zeros up to a multiple of 8, the arguments, the variables.
private func started(_ rest: String) -> [UInt8] { started(1, rest) }
private func started(_ count: Int32, _ rest: String) -> [UInt8] {
    withUnsafeBytes(of: count) { Array($0) } + Array("/opt/example/tool".utf8) + Array(repeating: 0, count: 7) + Array(rest.utf8)
}

final class ControlProcessesSessionTests: XCTestCase {
    func testEachProgramBelongsToTheNearestMaster() {
        let mac = ControlMadeUpPrograms()
        mac.add(1, parent: 0, "launchd", user: 0)
        mac.master(10, "api")
        mac.add(11, parent: 10)
        mac.master(12, parent: 11, "api-qa")
        mac.add(13, parent: 12)
        mac.add(14, parent: 13, user: 0)    // root's own between them
        mac.add(15, parent: 14)
        mac.add(16, parent: 11)
        mac.add(17)
        let found = mac.find()
        XCTAssertEqual(found.list, ["10:api", "11:api", "12:api-qa", "13:api-qa", "14:api-qa", "15:api-qa", "16:api"])
        XCTAssertEqual(found.withoutAnswer, 0)
        XCTAssertEqual(Set(mac.calls("arguments")), [10, 12], "of no other program")
        XCTAssertEqual(mac.ownerCalls, ["/Users/example/.dch/api-qa.sock", "/Users/example/.dch/api.sock"], "one call for each master")
    }

    func testTwoSessionsOfOneName() {
        let mac = ControlMadeUpPrograms()
        mac.master(10, "api")
        mac.add(11, parent: 10)
        mac.master(20, "api", in: ControlMadeUpPrograms.other)
        mac.add(21, parent: 20, memory: 50)
        mac.master(30, "api", in: "/Users/example/elsewhere")
        mac.add(31, parent: 30)
        let found = mac.find()
        XCTAssertEqual(found.list, ["10:api", "11:api", "20:api", "21:api", "30:-", "31:-"], "a folder that is not listed gives no name")
        XCTAssertEqual(found.withoutAnswer, 0, "it was not asked")
        let answer = object(ProcessQuery().answer(mac.rows, found, user: ControlMadeUpPrograms.user).json)
        let sums: [ControlJSON] = [200, 150].map { (memory: Double) -> ControlJSON in .object(["name": .string("api"), "processes": .number(2), "memoryBytes": .number(memory)]) }
        XCTAssertEqual(answer["sessions"], .array(sums), "not added up")
    }

    func testAnotherProcessWithTheNumberOfAMaster() {
        for moment in ["entry", "arguments"] {      // before it is asked, and after its arguments
            let mac = ControlMadeUpPrograms()
            mac.master(10, "api")
            mac.add(11, parent: 10)
            let rows = mac.rows
            let isDone = OSAllocatedUnfairLock(initialState: false)
            mac.before = { call, pid in
                guard call == moment, pid == 10, !isDone.withLock({ done in defer { done = true }; return done }) else { return }
                mac.change(10) { $0.record.id = ProcessIdentity(pid: 10, startSeconds: 99, startMicroseconds: 0) }
            }
            let found = mac.sessions.find(rows, folders: [ControlMadeUpPrograms.folder], known: ["api"])
            XCTAssertEqual(found.list, ["10:-", "11:-"], moment)
            XCTAssertEqual(found.withoutAnswer, 1, moment)
            XCTAssertEqual(found.says, [:], moment)
        }
    }

    func testAMasterThatEndsMeanwhile() {
        let mac = ControlMadeUpPrograms()
        mac.master(10, "api")
        mac.add(11, parent: 10)
        mac.add(12, "dch")          // a short command that has ended too: no master, nothing below it
        mac.add(13, "dch", state: .zombie, arguments: nil)
        let rows = mac.rows
        mac.beforeOwner = { _ in mac.end(10) }
        mac.end(12)
        let found = mac.sessions.find(rows, folders: [ControlMadeUpPrograms.folder], known: [])
        XCTAssertEqual(found.list, ["10:-", "11:-"])
        XCTAssertEqual(found.withoutAnswer, 1)
    }

    func testAMasterThatDoesNotAnswer() {
        let mac = ControlMadeUpPrograms()
        mac.master(10, "api", owner: 99)    // another process has its socket
        mac.add(11, parent: 10, said: started("tool\0DCH_SESSION=web\0"))
        mac.master(12, parent: 11, "web")
        mac.add(13, parent: 12)
        mac.add(20, "dch", arguments: nil)
        mac.add(21, parent: 20)
        mac.add(22, "dch", arguments: ["dch", "-l"])
        mac.add(23, parent: 22)
        let found = mac.find(known: ["web"])
        XCTAssertEqual(found.list, ["10:-", "11:-", "12:web", "13:web", "20:-", "21:-"])
        XCTAssertEqual(found.withoutAnswer, 2)
    }

    /// One that never answers holds up the others for no longer than all may take together.
    func testTheTimeForAllMasters() {
        let mac = ControlMadeUpPrograms(), gate = DispatchSemaphore(value: 0)
        for n in Int32(1)...12 {
            mac.master(n * 10, "s\(n)")
            mac.add(n * 10 + 1, parent: n * 10)
        }
        mac.beforeOwner = { if $0.hasSuffix("/s3.sock") { gate.wait() } }
        let start = ContinuousClock.now, found = mac.find(patience: 5), time = ContinuousClock.now - start
        gate.signal()
        XCTAssertEqual(found.withoutAnswer, 1)
        XCTAssertEqual(found.list.filter { $0.hasSuffix(":-") }, ["30:-", "31:-"])
        XCTAssertEqual(found.list.count, 24)
        XCTAssertLessThan(time, .seconds(20), "the silent one does not hold up the others for good")
    }

    func testALoop() {
        let mac = ControlMadeUpPrograms()
        mac.add(5, parent: 6)
        mac.add(6, parent: 5)
        mac.add(7, parent: 7)
        mac.master(10, parent: 11, "api")
        mac.add(11, parent: 10)
        let list = mac.find().list
        XCTAssertTrue(list.contains("10:api"), "\(list)")
        XCTAssertTrue(Set(list).isSubset(of: ["10:api", "11:api"]), "\(list)")
    }

    // MARK: What a program without a parent says

    func testOnlyAProgramWithoutAParentIsAsked() {
        let mac = ControlMadeUpPrograms(), said = started("tool\0DCH_SESSION=api\0")
        mac.add(1, parent: 0, "launchd", user: 0)
        mac.master(10, "web")
        mac.add(11, parent: 10, said: said)
        mac.add(20, said: said)
        mac.add(21, parent: 20, said: said)
        mac.add(22, user: 0, said: said)
        mac.add(23, state: .zombie, said: said)
        mac.add(24, path: "/Applications/Example.app/Contents/MacOS/Example", said: said)
        mac.add(25, path: "/System/Library/example", said: said)
        mac.add(26, path: "/usr/libexec/example", said: said)
        mac.add(27, said: started("tool\0DCH_SESSION=web\0"))
        mac.add(28)
        let found = mac.find(known: ["api"])
        XCTAssertEqual(found.says, [20: "api", 24: "api", 27: "web"], "a listed one, a browser left running, and one whose master runs")
        XCTAssertEqual(mac.calls("label"), [20, 24, 27, 28])
        XCTAssertEqual(found.list, ["10:web", "11:web"], "a label is no session")
    }

    /// `open` in a session gives an app the session's variables, but launchd starts it: it is the person's.
    func testWhatLaunchdStartedIsNotAsked() {
        let mac = ControlMadeUpPrograms(), said = started("tool\0DCH_SESSION=api\0"), app = "/Applications/Example.app/Contents/MacOS/Example"
        mac.add(20, path: app, said: said, leader: 1)
        mac.add(21, path: app, said: said, leader: 700)
        mac.add(22, said: said, leader: 1)
        mac.add(23, said: said, leader: 23)
        mac.add(24, said: said, leader: -1)
        XCTAssertEqual(mac.find(known: ["api"]).says, [21: "api", 23: "api"])
        XCTAssertEqual(mac.calls("label"), [21, 23], "the variables of the others are not read")
    }

    func testANameNobodyKnowsIsNotGivenOut() {
        let mac = ControlMadeUpPrograms()
        mac.add(20, said: started("tool\0DCH_SESSION=made-up-secret\0"))
        XCTAssertEqual(mac.find(known: ["api"]).says, [:])
        XCTAssertEqual(mac.calls("label"), [20])
    }

    func testTheNumberIsAnotherProgramsAroundTheLabel() {
        for moment in ["before", "after", "parent"] {
            let mac = ControlMadeUpPrograms()
            mac.add(20, said: started("tool\0DCH_SESSION=api\0"))
            let rows = mac.rows
            let next: @Sendable (inout ControlMadeUpPrograms.Program) -> Void = { program in
                if moment == "parent" { program.record.parentPID = 7 } else { program.record.id = ProcessIdentity(pid: 20, startSeconds: 99, startMicroseconds: 0) }
            }
            if moment == "before" { mac.change(20, next) } else { mac.before = { call, _ in if call == "label" { mac.change(20, next) } } }
            XCTAssertEqual(mac.sessions.find(rows, folders: [], known: ["api"]).says, [:], moment)
        }
    }

    func testTheLabelFromBytes() {
        func label(_ bytes: [UInt8]) -> String? { bytes.withUnsafeBytes(ProcessSessionLabel.parse) }
        let longest = String(repeating: "a", count: 64)
        XCTAssertEqual(label(started("tool\0A=1\0DCH_SESSION=api-qa_1.b\0B=2\0")), "api-qa_1.b")
        XCTAssertEqual(label(started("tool\0DCH_SESSION=\(longest)\0")), longest)
        XCTAssertEqual(label(started(2, "tool\0DCH_SESSION=fake\0DCH_SESSION=api\0")), "api", "an argument that looks like it")
        XCTAssertEqual(label(started(3, "\0\0DCH_SESSION=fake\0DCH_SESSION=api\0")), "api", "empty arguments are counted")
        for (why, bytes) in [
            ("only an argument", started(2, "tool\0DCH_SESSION=fake\0A=1\0")), ("a line break", started("tool\0DCH_SESSION=api\nX\0")),
            ("65 characters", started("tool\0DCH_SESSION=\(longest)a\0")), ("empty", started("tool\0DCH_SESSION=\0")), ("no ASCII", started("tool\0DCH_SESSION=\u{E9}\0")),
            ("a space", started("tool\0DCH_SESSION=a b\0")), ("a slash", started("tool\0DCH_SESSION=../a\0")),
            ("another name", started("tool\0MY_DCH_SESSION=api\0DCH_SESSION2=api\0dch_session=api\0")),
            ("cut in the value", started("tool\0DCH_SESSION=ap")), ("cut in the name", started("tool\0DCH_SES")), ("cut in the arguments", started(2, "tool\0DCH_SESSION=api")),
            ("more arguments than there are", started(9, "tool\0DCH_SESSION=api\0")), ("fewer than none", started(-1, "tool\0DCH_SESSION=api\0")),
            ("nothing", []), ("half a count", [1, 0]), ("only a count", [1, 0, 0, 0]), ("a path without its end", [1, 0, 0, 0, 65]),
        ] as [(String, [UInt8])] { XCTAssertTrue(label(bytes) == nil, why) }
    }

    /// Started suspended, so none of its code runs; the variables are made up.
    func testTheLabelOfARealChild() throws {
        let run = Process(), out = Pipe()
        (run.executableURL, run.arguments, run.standardOutput) = (URL(fileURLWithPath: "/usr/bin/xcrun"), ["-f", "xctest"], out)
        try run.run()
        let path = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        run.waitUntilExit()
        func child(_ variables: [String]) throws -> String? {
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED))
            var arguments: [UnsafeMutablePointer<CChar>?] = (["tool", "", "DCH_SESSION=fake"] as [String]).map { strdup($0) } + [nil]
            var values: [UnsafeMutablePointer<CChar>?] = variables.map { strdup($0) } + [nil]
            defer { for text in arguments + values { free(text) } }
            var pid: pid_t = 0
            XCTAssertEqual(posix_spawn(&pid, path, nil, &attributes, &arguments, &values), 0, path)
            guard pid > 0 else { return nil }
            defer { kill(pid, SIGKILL); waitpid(pid, nil, 0) }
            return ProcessSessionLabel.read(pid)
        }
        XCTAssertEqual(try child(["EXAMPLE_TOKEN=made-up-secret", "DCH_SESSION=api", "EXAMPLE=1"]), "api")
        XCTAssertTrue(try child(["EXAMPLE_TOKEN=made-up-secret"]) == nil)
    }
}

private func object(_ json: ControlJSON?) -> [String: ControlJSON] { if case .object(let all)? = json { all } else { [:] } }

@MainActor
final class ControlProcessesTests: XCTestCase {
    private let mac = ControlMadeUpPrograms()
    private var saved: (isOn: @MainActor () -> Bool, names: @MainActor () -> Set<String>, reader: ControlProcesses.Reader, patience: Duration, log: @MainActor (Int, Int) -> Void)?
    private var logged: [Int] = []
    /// Also changed off the main thread.
    private let isSwitchedOn = OSAllocatedUnfairLock(initialState: true)
    private var isOn: Bool {
        get { isSwitchedOn.withLock { $0 } }
        set { isSwitchedOn.withLock { $0 = newValue } }
    }

    override func setUp() async throws {
        saved = (ControlProcesses.isOn, ControlProcesses.knownNames, ControlProcesses.reader, ControlProcesses.patience, ControlProcesses.log)
        ControlProcesses.isOn = { [unowned self] in isOn }
        ControlProcesses.knownNames = { ["api", "web"] }
        ControlProcesses.log = { [unowned self] rows, _ in logged.append(rows) }
        let mac = mac
        ControlProcesses.reader = .init(table: { ProcessTable(source: mac.source) }, pause: { (mac.time, mac.busyTicks) = (mac.time + 0.5, mac.busyTicks + 1_000_000) }, sessions: mac.sessions)
    }

    override func tearDown() async throws {
        guard let saved else { return }
        (ControlProcesses.isOn, ControlProcesses.knownNames, ControlProcesses.reader, ControlProcesses.patience, ControlProcesses.log) = saved
    }

    private func call(_ args: [String: ControlJSON] = [:]) async -> ControlReply {
        var r = ControlRegistry()
        r.sessionFolders = { [ControlMadeUpPrograms.folder] }
        ControlRegistry.registerProcesses(&r)
        return await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: "procs.list", args: args)))
    }
    private func rows(_ reply: ControlReply) -> [[String: ControlJSON]] {
        if case .array(let all)? = object(reply.result)["rows"] { all.map { object($0) } } else { [] }
    }
    private func pids(_ reply: ControlReply) -> [Int] { rows(reply).compactMap { if case .number(let pid)? = $0["pid"] { Int(pid) } else { nil } } }

    func testOneRow() async {
        mac.master(10, "api")
        mac.add(11, parent: 10, start: 1_800_000_000, "node", memory: 4_096)
        mac.add(12, "left", said: started("left\0TOKEN=made-up-secret\0DCH_SESSION=web\0"))
        mac.add(13, "roots", user: 0)
        let reply = await call(["pid": .number(11)])
        let row: [String: ControlJSON] = [
            "pid": .number(11), "parent": .number(10), "started": .string("2027-01-15T08:00:00Z"), "name": .string("node"), "path": .string("/opt/example/node"),
            "cpuPercent": .null, "memoryBytes": .number(4_096), "session": .string("api"), "startedBySays": .null,
        ]
        let session: [String: ControlJSON] = ["name": .string("api"), "processes": .number(1), "memoryBytes": .number(4_096)]
        let wanted: [String: ControlJSON] = [
            "rows": .array([.object(row)]), "sessions": .array([.object(session)]), "total": .number(1), "truncated": .bool(false),
            "memoryBytes": .number(4_096), "mastersWithoutAnswer": .number(0),
        ]
        XCTAssertEqual(reply.result, .object(wanted), reply.error ?? "")
        let all = await call()
        XCTAssertEqual(pids(all), [11, 10, 12], "none of another user")
        let left = await call(["startedBySays": .bool(true)])
        XCTAssertEqual(pids(left), [12])
        XCTAssertEqual(rows(left).first?["startedBySays"], .string("web"))
        XCTAssertEqual(rows(left).first?["session"], .null, "a label is no session")
        XCTAssertEqual(object(left.result)["sessions"], .array([]))
        XCTAssertEqual(logged, [1, 3, 1], "only numbers are logged")
        for reply in [all, left] {
            let line = String(decoding: reply.line, as: UTF8.self)
            for word in ["made-up-secret", "TOKEN", "--master-of", ".sock"] { XCTAssertFalse(line.contains(word), word) }
        }
    }

    func testARefusedNameIsInNoAnswer() async {
        mac.add(12, said: started("tool\0DCH_SESSION=made-up-secret\0"))
        let reply = await call()
        XCTAssertEqual(rows(reply).first?["startedBySays"], .null)
        XCTAssertFalse(String(decoding: reply.line, as: UTF8.self).contains("made-up-secret"))
    }

    func testFilters() async {
        mac.master(10, "api")
        mac.add(11, parent: 10, "Node")
        mac.add(12, "node-gyp")
        mac.add(13, "zsh")
        for (args, wanted) in [(["name": .string("NODE")], [11, 12]), (["session": .string("api")], [10, 11]), (["session": .string("API")], []), (["pid": .number(13)], [13]),
                               (["name": .string("node"), "session": .string("api")], [11]), (["startedBySays": .bool(false), "sort": .string("pid")], [10, 11, 12, 13])] as [([String: ControlJSON], [Int])] {
            let reply = await call(args)
            XCTAssertEqual(pids(reply), wanted, "\(args)")
            XCTAssertEqual(object(reply.result)["total"], .number(Double(wanted.count)))
            XCTAssertEqual(object(reply.result)["memoryBytes"], .number(Double(wanted.count * 100)))
        }
        let calls = mac.calls("entry").count
        for args in [["limit": .number(0)], ["limit": .number(501)], ["limit": .number(1.5)], ["pid": .number(-1)], ["pid": .number(1e300)], ["name": .string(" ")], ["session": .string("")],
                     ["sort": .string("size")], ["user": .string("root")]] as [[String: ControlJSON]] {
            let reply = await call(args)
            XCTAssertFalse(reply.ok, "\(args)")
        }
        XCTAssertEqual(mac.calls("entry").count, calls, "refused before anything is read")
    }

    func testSortedBeforeTheCut() async {
        mac.add(20, start: 30, "b", memory: 10)
        mac.add(21, start: 10, "C", memory: 30)
        mac.add(22, start: 20, "a", memory: nil)
        mac.add(23, start: 40, "d", memory: 20)
        for (sort, wanted) in [("memory", [21, 23, 20, 22]), ("cpu", [23, 21, 20, 22]), ("name", [22, 20, 21, 23]), ("pid", [20, 21, 22, 23]), ("age", [21, 22, 20, 23])] {
            let all = await call(["sort": .string(sort)]), cut = await call(["sort": .string(sort), "limit": .number(2)])
            XCTAssertEqual(pids(all), wanted, sort)
            XCTAssertEqual(pids(cut), Array(wanted.prefix(2)), sort)
            XCTAssertEqual(object(cut.result)["total"], .number(4))
            XCTAssertEqual([object(all.result)["truncated"], object(cut.result)["truncated"]], [.bool(false), .bool(true)])
            XCTAssertEqual(object(cut.result)["memoryBytes"], .number(60), "of all that matched")
        }
        let usual = await call()
        XCTAssertEqual(pids(usual), [21, 23, 20, 22], "memory, the largest first")
        for pid in Int32(100)..<160 { mac.add(pid) }
        let many = await call()
        XCTAssertEqual(rows(many).count, 50)
    }

    func testUnknownIsNullAndNotNothing() async {
        mac.master(10, "api")
        mac.change(10) { $0.memory = nil }
        mac.add(11, parent: 10, memory: nil)
        let unknown = await call(["sort": .string("cpu")])
        XCTAssertEqual(rows(unknown).map { $0["memoryBytes"] }, [.null, .null])
        XCTAssertEqual(rows(unknown).map { $0["cpuPercent"] }, [.null, .null])
        XCTAssertEqual(object(unknown.result)["memoryBytes"], .null)
        XCTAssertEqual(object(unknown.result)["sessions"], .array([.object(["name": .string("api"), "processes": .number(2), "memoryBytes": .null])]))
        mac.add(12, memory: 7)
        let one = await call()
        XCTAssertEqual(object(one.result)["memoryBytes"], .number(7), "of those that are known")
        let none = await call(["name": .string("nothing-has-this-name")])
        XCTAssertEqual(object(none.result)["memoryBytes"], .number(0))
    }

    func testCPUNeedsTwoReadings() async {
        mac.add(20)
        let one = await call(), two = await call(["sort": .string("cpu")])
        XCTAssertEqual(rows(one).first?["cpuPercent"], .null)
        guard case .number(let percent)? = rows(two).first?["cpuPercent"] else { return XCTFail("\(two)") }
        let wanted = 20_000_000 * ProcSampler.machToNS / 1_000_000_000 / 0.5 * 100
        XCTAssertEqual(percent, wanted, accuracy: 0.051)
    }

    func testOnlyWhileProcessInspectorIsOn() async {
        mac.add(20)
        isOn = false
        let off = await call()
        XCTAssertEqual(off, .failure(ControlProcesses.off))
        XCTAssertTrue(ControlProcesses.off.contains("Settings"))
        XCTAssertEqual(mac.calls("label"), [], "nothing is read")
        isOn = true
        let mac = mac
        ControlProcesses.reader.pause = { [isSwitchedOn] in isSwitchedOn.withLock { $0 = false }; mac.time += 0.5 }
        let meanwhile = await call(["sort": .string("cpu")])
        XCTAssertEqual(meanwhile, .failure(ControlProcesses.off), "turned off during the reading")
        XCTAssertEqual(logged, [])
        isOn = true
        let again = await call()
        XCTAssertTrue(again.ok, "the next one is not held up")
    }

    func testNoList() async {
        mac.hasNoList = true
        let reply = await call()
        XCTAssertEqual(reply, .failure(ControlProcesses.noList))
        mac.hasNoList = false
        let again = await call()
        XCTAssertTrue(again.ok)
    }

    func testTwoCallsAtOnce() async {
        mac.add(20)
        let mac = mac, gate = DispatchSemaphore(value: 0), begun = expectation(description: "the first one reads")
        let readings = OSAllocatedUnfairLock(initialState: 0)
        ControlProcesses.reader.table = { readings.withLock { $0 += 1 }; return ProcessTable(source: mac.source) }
        ControlProcesses.reader.pause = { begun.fulfill(); gate.wait(); mac.time += 0.5 }
        let first = Task { await call(["sort": .string("cpu")]) }
        await fulfillment(of: [begun], timeout: 10)

        ControlProcesses.patience = .milliseconds(60)
        let late = await call()
        XCTAssertEqual(late, .failure(ControlProcesses.busy, code: "busy"))
        XCTAssertEqual(readings.withLock { $0 }, 1)

        ControlProcesses.patience = .seconds(30)
        let second = Task { await call() }
        for _ in 0..<5 { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(readings.withLock { $0 }, 1, "it waits")
        gate.signal()
        let answers = [await first.value, await second.value]
        XCTAssertEqual(answers.map(\.ok), [true, true])
        XCTAssertEqual(readings.withLock { $0 }, 2)
    }

    func testTheRealGateIsTheExtension() async throws {
        let isOnForReal = try XCTUnwrap(saved?.isOn)
        XCTAssertFalse(ProcessInspectorWindow.shared.extLive, "nothing turned it on here")
        XCTAssertFalse(isOnForReal())
    }

    func testTheExtensionSaysWhatAgentsRead() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions/processinspector/extension.toml")
        let text = try String(contentsOf: file, encoding: .utf8)
        for words in ["agents can read the names, paths, numbers, threads, libraries, windows (without titles), past and sessions of your own programs",
                      "the file name of the script that one runs, which of them work in a folder, and whose signature is on a file",
                      "the names, users and memory of other users' programs", "They can also see which of your programs have a file open. For the names of the files that a program has open, or a sample of what it is doing, they have to ask you each time.",
                      "They can ask you to end, pause, resume or slow down one of your programs, or to start, stop or switch off one of your background jobs; you answer each time."] {
            XCTAssertTrue(text.contains(words), words)
        }
    }

    /// 700 programs, 40 of them masters.
    func testTheTimeOfOneCall() async {
        for n in Int32(0)..<40 { mac.master(1_000 + n, "s\(n)") }
        for n in Int32(0)..<660 { mac.add(2_000 + n, parent: n % 4 == 0 ? 1 : 1_000 + n % 40, said: started("tool\0A=1\0DCH_SESSION=web\0")) }
        var times: [Duration] = [], last: ControlReply?
        for _ in 0..<20 {
            let start = ContinuousClock.now
            last = await call(["limit": .number(500)])
            times.append(ContinuousClock.now - start)
        }
        print("#3197 one call, 700 programs, 40 masters, median of 20: \(times.sorted().dropFirst(10).first ?? .zero)")
        XCTAssertEqual(object(last?.result)["total"], .number(700))
        XCTAssertEqual(object(last?.result)["mastersWithoutAnswer"], .number(0))
        XCTAssertLessThan(times.min() ?? .seconds(9), .seconds(1))
    }
}
