import AppKit
import ProsperControl
@testable import ProsperEngineKernel
import XCTest
import os
@testable import ProsperApp
@testable import StatsCore

/// Stands in for `sample`: it writes a made-up report where it is told to.
private final class MadeUpSample: @unchecked Sendable {
    struct State { var bytes: Data?, look: ProcessLook?, result = ProcessRun.Result(status: 0), argv: [[String]] = [], isHeld = false, before: (@Sendable () -> Void)? }
    private let state: OSAllocatedUnfairLock<State>
    let parent: String
    init(_ parent: String, _ bytes: Data?) { (self.parent, state) = (parent, .init(uncheckedState: State(bytes: bytes))) }

    func set(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }
    var argv: [[String]] { state.withLockUnchecked { $0.argv } }
    var left: [String] { (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? ["unreadable"] }

    private func run(_ argv: [String]) async -> ProcessRun.Result {
        let now = state.withLockUnchecked { $0.argv.append(argv); return $0 }
        if let bytes = now.bytes, let file = argv.last { try? bytes.write(to: URL(fileURLWithPath: file)) }
        now.before?()
        while state.withLockUnchecked({ $0.isHeld }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return now.result
    }
    func sampler(_ there: @escaping @Sendable (ProcessIdentity) -> ProcessLook) -> ProcessStuckSampler {
        ProcessStuckSampler(look: { id in self.state.withLockUnchecked { $0.look } ?? there(id) }, run: { argv, _ in await self.run(argv) }, parent: { self.parent })
    }
}

/// #3633, #3659: who has a file open, the open files of one program and a sample of it. Nobody is asked, and every row runs with
/// "Let agents control Prosper" off. Made-up programs; the two real ones are the rows' own children.
@MainActor final class ControlProcessFilesTests: XCTestCase {
    private let mac = ControlMadeUpPrograms()
    private var shown = 0, now = 1_000.0
    private let inspector = OSAllocatedUnfairLock(initialState: true)
    private var undo: () -> Void = {}
    private let both = ["procs.files", "procs.sample"]

    override func setUp() async throws {
        _ = ThemeStore.shared
        let processes = (ControlProcesses.isOn, ControlProcesses.reader, ControlProcesses.fileTime)
        let acts = (ControlProcessActs.desk, ControlProcessActs.signals, ControlProcessActs.isAllowed)
        let own = (ControlProcessFiles.search, ControlProcessFiles.sampler, ControlProcessFiles.home), key = EngineSettings.Key.agentControlEnabled
        undo = {
            (ControlProcesses.isOn, ControlProcesses.reader, ControlProcesses.fileTime) = processes
            (ControlProcessActs.desk, ControlProcessActs.signals, ControlProcessActs.isAllowed) = acts
            (ControlProcessFiles.search, ControlProcessFiles.sampler, ControlProcessFiles.home) = own
            EngineHost.current.defaults.removeObject(forKey: key)
        }
        EngineHost.current.defaults.set(false, forKey: key)
        mac.add(11, "notes")
        let mac = mac, desk = PersonAskDesk()
        ControlProcesses.isOn = { [inspector] in inspector.withLock { $0 } }
        ControlProcesses.reader = .init(table: { ProcessTable(source: mac.source) }, pause: {}, sessions: mac.sessions)
        ControlProcesses.fileTime = .seconds(60)
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in XCTFail("read"); return .not(.refused) })
        ControlProcessFiles.sampler = { XCTFail("sampled"); return ProcessStuckSampler(look: { _ in .ended }, run: { _, _ in .init() }) }
        ControlProcessFiles.home = { "/Users/example" }
        desk.mac.clock = { [unowned self] in now }
        desk.mac.show = { [unowned self] _ in shown += 1 }
        desk.mac.takeKeyboard = { _ in }
        desk.mac.isSeen = { _ in true }
        desk.mac.isCovered = { _ in false }
        desk.mac.place = { NSRect(x: 0, y: 0, width: 1400, height: 900) }
        desk.mac.say = { _, _ in }
        desk.person = PersonAskMac(isAway: { false }, isHere: { _ in true })
        ControlProcessActs.desk = desk
    }
    override func tearDown() async throws {
        XCTAssertEqual(shown, 0, "nobody is asked")
        now += 1_000
        ControlProcessActs.desk.look()
        undo()
    }

    // MARK: helpers

    private func registry() -> ControlRegistry {
        var r = ControlRegistry()
        ControlRegistry.registerProcesses(&r)
        r.process = .init(pid: 30, token: Data())
        (r.from, r.fromMaster) = ("api", .init(pid: 20, start: 1))
        return r
    }
    private func args(_ pid: Int32 = 11) throws -> [String: ControlJSON] {
        ["pid": .number(Double(pid)), "started": .string(ProcessTarget.text(try XCTUnwrap(mac.rows.first { $0.id.pid == pid }).id))]
    }
    private func until(_ what: String, line: UInt = #line, _ holds: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !holds() {
            guard ContinuousClock.now < end else { return XCTFail(what, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    private func object(_ json: ControlJSON?) -> [String: ControlJSON] { if case .object(let all)? = json { all } else { [:] } }
    private func rows(_ all: [String: ControlJSON]) -> [[String: ControlJSON]] { if case .array(let rows)? = all["rows"] { rows.map(object) } else { [] } }
    private func text(_ json: ControlJSON?) -> String { if case .string(let text)? = json { text } else { "" } }

    /// Through the channel, as an agent asks.
    private func call(_ name: String, _ args: [String: ControlJSON]? = nil) async throws -> ControlReply {
        await registry().reply(to: try JSONEncoder().encode(ControlRequest(cmd: name, args: try args ?? self.args())))
    }

    private nonisolated static func open(_ path: String, _ number: Int32 = 3, _ kind: ProcessOpenFile.Kind = .file, read: Bool? = true, write: Bool? = false) -> ProcessOpenFile {
        ProcessOpenFile(number, kind, name: path, isPath: !path.isEmpty, canRead: read, canWrite: write, object: UInt64(number))
    }
    private func search(_ open: [Int32: [ProcessOpenFile]], refused: Set<Int32> = [], mapped: [Int32: String] = [:]) {
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, folder: { _ in XCTFail("the working folder is not asked for"); return .not(.refused) },
            files: { refused.contains($0.pid) ? .not(.refused) : .given(ProcessFileReading(open[$0.pid] ?? [])) },
            libraries: { id, _ in
                .given(ProcessLibraryReading(mapped[id.pid].map { [ProcessLibrary(MemoryRegion.File(path: $0, object: 1), base: 0x1000, size: 4_096, canRun: false)] } ?? []))
            })
    }
    private func sampler(_ bytes: Data?) -> MadeUpSample {
        let made = MadeUpSample(tempDir().path, bytes)
        let row = mac.rows.first { $0.id.pid == 11 }
        ControlProcessFiles.sampler = { made.sampler { _ in row.map { .there($0, parent: nil) } ?? .ended } }
        return made
    }
    private func report() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/sample-reports/waits.txt"))
    }
    /// A child of the row, in the list of made-up programs.
    private func child(_ input: FileHandle? = nil) throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["600"]
        if let input { child.standardInput = input }
        try child.run()
        let pid = child.processIdentifier, start = try XCTUnwrap(ProcessSignals(apps: .live).start(pid))
        mac.add(pid, "sleep", path: "/bin/sleep")
        mac.change(pid) {
            $0.record = ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: Int(start / 1_000_000), startMicroseconds: Int32(start % 1_000_000)), parentPID: 1, userID: ControlMadeUpPrograms.user,
                                      state: .running, nice: 0, shortName: "sleep")
        }
        return child
    }

    // MARK: files.users

    private func users(_ path: String) async throws -> [String: ControlJSON] {
        object(try await ControlProcessFiles.users(["path": .string(path)], folders: { [ControlMadeUpPrograms.folder] }))
    }
    private func pids(_ all: [String: ControlJSON]) -> [Double] { rows(all).compactMap { if case .number(let pid)? = $0["pid"] { pid } else { nil } } }

    func testWhoHasItOpen() async throws {
        let dir = tempDir(), real = try XCTUnwrap(CleanupFinder.realPath(dir.path))
        for name in ["docs", "docs2"] { try FileManager.default.createDirectory(atPath: real + "/" + name, withIntermediateDirectories: true) }
        try Data().write(to: URL(fileURLWithPath: real + "/docs/a.txt"))
        try FileManager.default.createSymbolicLink(atPath: real + "/link", withDestinationPath: real + "/docs")
        mac.master(40, "api")
        mac.add(41, parent: 40, "claude")
        mac.add(12, "neighbour")
        mac.add(13, "mapper")
        mac.add(14, "theirs", user: 502)
        mac.add(15, "silent")
        search([11: [Self.open(real + "/docs/a.txt")], 12: [Self.open(real + "/docs2/a.txt")], 14: [Self.open(real + "/docs/a.txt")], 41: [Self.open(real + "/docs", 4, .folder)]],
               refused: [15], mapped: [13: real + "/docs/a.txt"])
        for path in [real + "/docs", real + "/link", real + "/docs/"] {
            let all = try await users(path)
            XCTAssertEqual(pids(all), [11, 13, 41], path)
            XCTAssertEqual(all["path"], .string(path), "where the link leads is not told")
            XCTAssertEqual([all["count"], all["truncated"], all["notRead"]], [.number(3), .bool(false), .number(1)])
            XCTAssertEqual(rows(all).last?["session"], .string("api"))
            XCTAssertEqual(Set(rows(all).first?.keys ?? [:].keys), ["pid", "started", "name"])
        }
        let file = try await users(real + "/docs/a.txt")
        XCTAssertEqual(pids(file), [11, 13])
    }

    func testAPathThatIsNone() async throws {
        search([:])
        for path in ["notes.txt", "", "~/x", "/a\u{0}b", "/" + String(repeating: "x", count: 2_000), tempDir().path + "/none"] {
            do {
                _ = try await users(path)
                XCTFail(path)
            } catch let error as ControlError { XCTAssertTrue(error.message.contains("absolute path") || error.message.contains("no such file"), error.message) }
        }
        inspector.withLock { $0 = false }
        do { _ = try await users("/"); XCTFail("off") } catch let error as ControlError { XCTAssertEqual(error.message, ControlProcesses.off) }
    }

    func testRowsAndTimeHaveALimit() async throws {
        let dir = try XCTUnwrap(CleanupFinder.realPath(tempDir().path)), many = ControlProcessFiles.mostRows + 5
        for pid in 0..<Int32(many) { mac.add(1_000 + pid, "many") }
        let file = Self.open(dir + "/a")
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { $0.pid >= 1_000 ? .given(ProcessFileReading([file])) : .given(ProcessFileReading()) })
        let all = try await users(dir)
        XCTAssertEqual(rows(all).count, ControlProcessFiles.mostRows)
        XCTAssertEqual([all["count"], all["truncated"]], [.number(Double(many)), .bool(true)])

        // The time is over while the second program is read: the first is told, the third is not looked at.
        let asked = OSAllocatedUnfairLock(initialState: [Int32]()), three = Array(mac.rows.filter { $0.id.pid >= 1_000 }.prefix(3))
        let source = ProcessFileSearchSource(programs: { nil }, files: { id in asked.withLock { $0.append(id.pid) }; return .given(ProcessFileReading([file])) })
        let found = ControlProcessFiles.look(for: dir, in: three, source) { asked.withLock { $0.count < 2 } }
        XCTAssertEqual(found.rows.map(\.id.pid), [1_000])
        XCTAssertTrue(found.isCut)
        XCTAssertEqual(asked.withLock { $0 }, [1_000, 1_001])
    }

    func testADiskThatDoesNotAnswer() async throws {
        let isHeld = OSAllocatedUnfairLock(initialState: true), isBack = OSAllocatedUnfairLock(initialState: false)
        defer { isHeld.withLock { $0 = false } }
        ControlProcesses.fileTime = .milliseconds(50)
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in
            while isHeld.withLock({ $0 }) { usleep(1_000) }
            isBack.withLock { $0 = true }
            return .given(ProcessFileReading())
        })
        var said = try await call("procs.files")
        XCTAssertEqual(said, .failure(ControlProcesses.notInTime, code: "busy"))
        said = try await call("procs.files")
        XCTAssertEqual(said, .failure(ControlProcesses.diskIsBusy + ": try again later", code: "busy"))
        isHeld.withLock { $0 = false }
        await until("it is back") { isBack.withLock { $0 } }
        ControlProcesses.fileTime = .seconds(60)
        // The place is free a moment after the call is back.
        for _ in 0..<1_000 {
            guard case .busy = await ControlProcesses.disk({ 1 }) else { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("the place stays taken")
    }

    /// The row's own child holds a file as its input.
    func testARealChildHoldsAFile() async throws {
        let dir = tempDir().path
        for name in ["held", "held2"] { try FileManager.default.createDirectory(atPath: dir + "/" + name, withIntermediateDirectories: true) }
        try Data("x".utf8).write(to: URL(fileURLWithPath: dir + "/held/a.txt"))
        let input = try XCTUnwrap(FileHandle(forReadingAtPath: dir + "/held/a.txt")), child = try child(input)
        defer { child.terminate() }
        try input.close()
        ControlProcessFiles.search = .live
        for (path, isHeld) in [("/held/a.txt", true), ("/held", true), ("/held2", false)] {
            let all = try await users(dir + path)
            XCTAssertEqual(pids(all).contains(Double(child.processIdentifier)), isHeld, path)
        }
        let told = object(try await call("procs.files", args(child.processIdentifier)).result)
        XCTAssertTrue(rows(told).contains { text($0["path"]).hasSuffix("/held/a.txt") && $0["readable"] == .bool(true) && $0["writable"] == .bool(false) }, "\(told)")
    }

    // MARK: procs.files

    func testTheOpenFiles() async throws {
        search([11: [Self.open("/Users/example/a.txt", write: true), Self.open("/opt", 4, .folder, read: nil, write: nil), Self.open("", 5), Self.open("/dev/null", 6, .device),
                     Self.open("/private/secret.sock", 7, .socket), Self.open("", 8, .pipe), Self.open("", 9, .pipe), Self.open("shared name", 10, .sharedMemory)]])
        let all = object(try await call("procs.files").result)
        XCTAssertEqual(rows(all), [
            ["path": .string("/Users/example/a.txt"), "kind": .string("file"), "readable": .bool(true), "writable": .bool(true)], ["path": .string("/opt"), "kind": .string("folder")],
            ["path": .null, "kind": .string("file"), "readable": .bool(true), "writable": .bool(false)], ["path": .string("/dev/null"), "kind": .string("device"), "readable": .bool(true), "writable": .bool(false)],
        ])
        XCTAssertEqual([all["total"], all["leftOut"], all["sockets"], all["pipes"], all["others"]], [.number(4), .number(0), .number(1), .number(2), .number(1)])
        XCTAssertEqual(all["unknown"], .array([]))
        XCTAssertFalse("\(all)".contains("secret") || "\(all)".contains("shared name"), "only how many")

        let most = ControlProcessFiles.mostRows, many = (0..<Int32(most + 1)).map { Self.open("/opt/\($0)", $0) }
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in .given(ProcessFileReading(many, total: 9_000)) })
        let cut = object(try await call("procs.files").result)
        XCTAssertEqual(rows(cut).count, most)
        XCTAssertEqual([cut["total"], cut["leftOut"]], [.number(Double(most + 1)), .number(1)])
        XCTAssertTrue("\(cut["unknown"] ?? .null)".contains("the rest of the files"), "\(cut["unknown"] ?? .null)")
        search([:], refused: [11])
        let refused = try await call("procs.files")
        XCTAssertEqual(refused, .failure(ProcessTarget.refused))
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in .not(.ended) })
        let gone = try await call("procs.files")
        XCTAssertEqual(gone, .failure("the program with the number 11 ended while it was read"))
    }

    // MARK: procs.sample

    func testTheSample() async throws {
        let made = sampler(try report())
        var given = try args()
        given["seconds"] = .number(3)
        let all = object(try await call("procs.sample", given).result)
        XCTAssertEqual(text(all["text"]), String(decoding: try report(), as: UTF8.self).replacingOccurrences(of: "\t", with: " "))
        XCTAssertEqual(all["truncated"], .bool(false))
        XCTAssertEqual(made.argv.first.map { Array($0.prefix(3)) }, ["/usr/bin/sample", "11", "3"])
        XCTAssertEqual(made.left, [], "nothing stays on the disk")
        for bad in [0, 6, 1.5] {
            given["seconds"] = .number(bad)
            let said = try await call("procs.sample", given)
            XCTAssertTrue(said.error?.contains("from 1 to 5") == true, "\(said)")
        }
        XCTAssertEqual(made.argv.count, 1)
    }

    /// A second one is refused at once; the next one works, after the first ended and after it was cancelled.
    func testOneSampleAtATime() async throws {
        let made = sampler(try report())
        for isCancelled in [false, true] {
            made.set { ($0.isHeld, $0.argv) = (true, []) }
            let first = Task { try await call("procs.sample") }
            await until("it runs") { made.argv.count == 1 }
            XCTAssertEqual(made.left.count, 1)
            var second: ControlReply?
            let other = Task { second = try await call("procs.sample") }
            await until("the second is refused or runs") { second != nil || made.argv.count == 2 }
            XCTAssertEqual(made.argv.count, 1, "one at a time")
            XCTAssertEqual(second?.code, "busy")
            if isCancelled { first.cancel() } else { made.set { $0.isHeld = false } }
            let told = try await first.value
            XCTAssertEqual(told.ok, !isCancelled, "\(told)")
            made.set { $0.isHeld = false }
            try await other.value
            XCTAssertEqual(made.left, [], "its file is gone")
            let third = try await call("procs.sample")
            XCTAssertTrue(third.ok, "\(third)")
        }
    }

    func testTheTextHasALimitAndNoHome() {
        let line = "    12 work  (in api) + 4  /Users/example/api/a.c:3"
        let (short, isShort) = ControlProcessFiles.text(Data("\(line)\n/Users/example2/b /Users/example\n\u{1B}[31mred\n".utf8), home: "/Users/example")
        XCTAssertEqual(short, "    12 work  (in api) + 4  ~/api/a.c:3\n/Users/example2/b ~\n[31mred\n")
        XCTAssertFalse(isShort)
        let many = Data(String(repeating: line + "\n", count: 9_000).utf8), (long, isCut) = ControlProcessFiles.text(many, home: "/Users/example")
        XCTAssertTrue(isCut)
        XCTAssertLessThanOrEqual(long.utf8.count, 64 << 10)
        XCTAssertGreaterThan(long.utf8.count, (64 << 10) - 100)
        XCTAssertTrue(long.hasSuffix("~/api/a.c:3\n"), "whole lines")
        let one = ControlProcessFiles.text(Data(repeating: 65, count: 300_000), home: "/")
        XCTAssertEqual(one.text, "")
        XCTAssertTrue(one.isCut)
    }

    func testWhatMacOSRefusesAndWhatEnds() async throws {
        let made = sampler(nil)
        made.set { $0.result = ProcessRun.Result(status: 1, stderr: "sample cannot examine process 11 (notes) in /Users/example/x; try running with sudo") }
        var said = try await call("procs.sample")
        XCTAssertTrue(said.error?.hasPrefix(ProcessTarget.refused + ": sample cannot examine") == true, "\(said)")
        XCTAssertFalse("\(said)".contains("sudo") || "\(said)".contains("/Users/example"), "\(said)")
        XCTAssertEqual(made.argv.count, 1, "nothing else is tried")
        made.set { $0.look = .ended }
        said = try await call("procs.sample")
        XCTAssertEqual(said, .failure("the program with the number 11 ended while it was read"))
        made.set { $0.look = nil; $0.result = ProcessRun.Result(status: 0, timedOut: true) }
        said = try await call("procs.sample")
        XCTAssertTrue(said.error?.contains("not done after 21 seconds") == true, "\(said)")
        XCTAssertEqual(made.left, [])
    }

    /// The one real sample: of the row's own child.
    func testARealSample() async throws {
        let child = try child()
        defer { child.terminate() }
        let parent = tempDir().path
        ControlProcessFiles.sampler = {
            var live = ProcessStuckSampler.live()
            live.parent = { parent }
            return live
        }
        let said = try await call("procs.sample", args(child.processIdentifier))
        XCTAssertTrue(text(object(said.result)["text"]).contains("Call graph:"), "\(said)")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent), [])
    }

    // MARK: what is refused; `search` and `sampler` of setUp fail a row that reads

    func testNobodyIsAskedButForAnEnd() async throws {
        search([11: [Self.open("/opt/a")]])
        _ = sampler(try report())
        for name in both {
            let said = try await call(name)
            XCTAssertTrue(said.ok, "\(said)")
        }
        XCTAssertEqual(shown, 0)
        let signals = FakeSignals(mac.rows), registry = registry(), args = try args(), desk = ControlProcessActs.desk
        ControlProcessActs.signals = { signals.signals }
        ControlProcessActs.isAllowed = { true }
        let end = Task { try await ControlProcessActs.run(.end, registry, args) }
        await until("the question") { desk.panel != nil }
        XCTAssertEqual(shown, 1, "an end is asked about")
        now += 1_000
        desk.look()
        let told = object(try await end.value)
        XCTAssertEqual(told["outcome"], .string("unanswered"))
        XCTAssertEqual(signals.sent, [])
        shown = 0
    }

    /// A sample makes it stand still; its open files can be read.
    func testNoSampleOfProsper() async throws {
        mac.add(16, "ProsperHelper", path: "/Applications/Prosper.app/Contents/MacOS/ProsperHelper")
        search([16: [Self.open("/opt/a")]])
        let said = try await call("procs.sample", args(16)), files = try await call("procs.files", args(16))
        XCTAssertTrue(said.error?.hasSuffix("it is a part of Prosper") == true, "\(said)")
        XCTAssertTrue(files.ok, "\(files)")
    }

    func testNoSampleOfWhatHoldsSessions() async throws {
        mac.add(14, "host")
        mac.master(20, parent: 14, "api")
        mac.add(21, parent: 20, "claude")
        search([:])
        for pid in [14, 20, 21] as [Int32] {
            let said = try await call("procs.sample", args(pid)), files = try await call("procs.files", args(pid))
            XCTAssertTrue(said.error?.hasSuffix("Prosper's sessions run in it") == true, "\(pid): \(said)")
            XCTAssertTrue(files.ok, "\(pid): \(files)")
        }
    }

    /// The list of protected programs is about ending them. Without `started`, as the other readings.
    func testAProtectedProgramIsRead() async throws {
        mac.change(11) {
            $0.record = ProcessRecord(id: $0.record.id, parentPID: 1, userID: ControlMadeUpPrograms.user, state: .running, nice: 0, shortName: "Finder")
            $0.path = "/opt/example/Finder"
        }
        search([11: [Self.open("/opt/a")]])
        _ = sampler(try report())
        for name in both {
            let said = try await call(name, ["pid": .number(11)])
            XCTAssertTrue(said.ok, "\(said)")
        }
    }

    func testWhatIsRefusedIsNotRead() async throws {
        mac.add(15, "theirs", user: 502)
        for name in both {
            var said = try await call(name, args(15))
            XCTAssertTrue(said.error?.contains("belongs to") == true, "\(said)")
            var other = try args()
            other["started"] = .string("2001-01-01T00:00:00Z")
            said = try await call(name, other)
            XCTAssertEqual(said, .failure(ProcessTarget.another(11)))
            said = try await call(name, ["pid": .number(99)])
            XCTAssertTrue(said.error?.contains("it has ended") == true, "\(said)")
            inspector.withLock { $0 = false }
            said = try await call(name)
            XCTAssertEqual(said, .failure(ControlProcesses.off))
            inspector.withLock { $0 = true }
        }
    }

    /// Process Inspector goes off while the reading runs: what was read is not told.
    func testSwitchedOffWhileItReads() async throws {
        let inspector = inspector, made = sampler(try report()), off: @Sendable () -> Void = { inspector.withLock { $0 = false } }
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in off(); return .given(ProcessFileReading([Self.open("/opt/a")])) })
        made.set { $0.before = off }
        for name in both {
            let said = try await call(name)
            XCTAssertEqual(said, .failure(ControlProcesses.off), name)
            inspector.withLock { $0 = true }
        }
        XCTAssertEqual(made.argv.count, 1, "it was off only once it ran")
    }

    func testWhoHasItOpenIsNotToldOnceItIsOff() async throws {
        let dir = try XCTUnwrap(CleanupFinder.realPath(tempDir().path)), inspector = inspector, file = Self.open(dir + "/a")
        mac.add(1_000, "one")
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in inspector.withLock { $0 = false }; return .given(ProcessFileReading([file])) })
        do {
            let told = try await users(dir)
            XCTFail("told: \(told)")
        } catch { XCTAssertEqual((error as? ControlError)?.message, ControlProcesses.off) }
    }

    func testTheCommands() throws {
        let all = ControlRegistry.standard().commands
        for name in ["files.users"] + both {
            let command = try XCTUnwrap(all[name])
            XCTAssertEqual([command.mutates, command.endsWithCaller, command.namesCaller], [false, name == "procs.sample", false], name)
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Control/ControlProcessFiles.swift").standardized
        let text = try String(contentsOf: file, encoding: .utf8).lowercased()
        for word in ["helper", "xpc", "privileged", "authorization", "logger", "pasteboard"] { XCTAssertFalse(text.contains(word), word) }
    }
}
