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

/// #3633: who has a file open, and, after the person's yes, the open files and a sample of one program. Made-up programs; the
/// two real ones are the rows' own children.
@MainActor final class ControlProcessFilesTests: XCTestCase {
    private let mac = ControlMadeUpPrograms()
    private var fake = FakeSignals([]), now = 1_000.0, isAllowed = true, isAway = false, isHere = true, shown = 0
    private let inspector = OSAllocatedUnfairLock(initialState: true)
    private var undo: () -> Void = {}
    private var desk: PersonAskDesk { ControlProcessActs.desk }
    private typealias Act = @MainActor (ControlRegistry, [String: ControlJSON]) async throws -> ControlJSON
    // Not two closures in one `let`: the compiler gave both names the first one.
    private var files: Act { { try await ControlProcessFiles.files($0, $1) } }
    private var sample: Act { { try await ControlProcessFiles.sample($0, $1) } }

    override func setUp() async throws {
        _ = ThemeStore.shared
        let processes = (ControlProcesses.isOn, ControlProcesses.reader, ControlProcesses.fileTime)
        let acts = (ControlProcessActs.desk, ControlProcessActs.signals, ControlProcessActs.isAllowed)
        let own = (ControlProcessFiles.search, ControlProcessFiles.sampler, ControlProcessFiles.home)
        undo = {
            (ControlProcesses.isOn, ControlProcesses.reader, ControlProcesses.fileTime) = processes
            (ControlProcessActs.desk, ControlProcessActs.signals, ControlProcessActs.isAllowed) = acts
            (ControlProcessFiles.search, ControlProcessFiles.sampler, ControlProcessFiles.home) = own
        }
        mac.add(11, "notes")
        let mac = mac, desk = PersonAskDesk()
        fake = FakeSignals(mac.rows)
        ControlProcesses.isOn = { [inspector] in inspector.withLock { $0 } }
        ControlProcesses.reader = .init(table: { ProcessTable(source: mac.source) }, pause: {}, sessions: mac.sessions)
        ControlProcesses.fileTime = .seconds(60)
        ControlProcessActs.desk = desk
        ControlProcessActs.signals = { [unowned self] in fake.signals }
        ControlProcessActs.isAllowed = { [unowned self] in isAllowed }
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
        desk.person = PersonAskMac(isAway: { [unowned self] in isAway }, isHere: { [unowned self] _ in isHere })
    }
    override func tearDown() async throws {
        now += 1_000
        desk.look()
        undo()
    }

    // MARK: helpers

    private func registry() -> ControlRegistry {
        var r = ControlRegistry()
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

    /// The answer, or "error" with its words. `answer` is given when the question stands; without one no question may come.
    private func run(_ act: @escaping Act, _ args: [String: ControlJSON]? = nil, answer: ((PersonAskPanel) -> Void)? = nil, line: UInt = #line) async throws -> [String: ControlJSON] {
        let args = try args ?? self.args(), registry = registry(), before = shown
        var said: [String: ControlJSON]?
        let task = Task {
            do { said = object(try await act(registry, args)) } catch { said = ["error": .string((error as? ControlError)?.message ?? "\(error)")] }
        }
        await until("a question or an answer", line: line) { said != nil || desk.panel != nil }
        if let panel = desk.panel {
            now += 0.5
            desk.look()
            if let answer { answer(panel) } else { panel.onAnswer(false) }
        }
        XCTAssertEqual(shown - before, answer == nil ? 0 : 1, "asked", line: line)
        await task.value
        return said ?? [:]
    }
    private let yes: (PersonAskPanel) -> Void = { $0.onAnswer(true) }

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
        fake = FakeSignals(mac.rows)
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
        XCTAssertEqual(shown, 0, "nobody is asked")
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
        var said = try await run(files, answer: yes)
        XCTAssertEqual(text(said["error"]), ControlProcesses.notInTime)
        said = try await run(files, answer: yes)
        XCTAssertEqual(text(said["error"]), ControlProcesses.diskIsBusy + ": try again later")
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
        let told = try await run(files, args(child.processIdentifier), answer: yes)
        XCTAssertTrue(rows(told).contains { text($0["path"]).hasSuffix("/held/a.txt") && $0["readable"] == .bool(true) && $0["writable"] == .bool(false) }, "\(told)")
    }

    // MARK: procs.files

    func testTheOpenFilesAfterAYes() async throws {
        search([11: [Self.open("/Users/example/a.txt", write: true), Self.open("/opt", 4, .folder, read: nil, write: nil), Self.open("", 5), Self.open("/dev/null", 6, .device),
                     Self.open("/private/secret.sock", 7, .socket), Self.open("", 8, .pipe), Self.open("", 9, .pipe), Self.open("shared name", 10, .sharedMemory)]])
        let all = try await run(files, answer: yes)
        XCTAssertEqual(text(all["outcome"]), "done")
        XCTAssertEqual(rows(all), [
            ["path": .string("/Users/example/a.txt"), "kind": .string("file"), "readable": .bool(true), "writable": .bool(true)], ["path": .string("/opt"), "kind": .string("folder")],
            ["path": .null, "kind": .string("file"), "readable": .bool(true), "writable": .bool(false)], ["path": .string("/dev/null"), "kind": .string("device"), "readable": .bool(true), "writable": .bool(false)],
        ])
        XCTAssertEqual([all["count"], all["truncated"], all["sockets"], all["pipes"], all["others"]], [.number(4), .bool(false), .number(1), .number(2), .number(1)])
        XCTAssertFalse("\(all)".contains("secret") || "\(all)".contains("shared name"), "only how many")

        search([11: (0..<Int32(ControlProcessFiles.mostRows + 1)).map { Self.open("/opt/\($0)", $0) }])
        let many = try await run(files, answer: yes)
        XCTAssertEqual(rows(many).count, ControlProcessFiles.mostRows)
        XCTAssertEqual([many["count"], many["truncated"]], [.number(Double(ControlProcessFiles.mostRows + 1)), .bool(true)])
        search([:], refused: [11])
        let refused = try await run(files, answer: yes)
        XCTAssertEqual(text(refused["outcome"]), "refused")
        XCTAssertNil(refused["rows"])
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in .not(.ended) })
        let gone = try await run(files, answer: yes)
        XCTAssertEqual(text(gone["outcome"]), "gone")
    }

    // MARK: procs.sample

    func testTheSampleAfterAYes() async throws {
        let made = sampler(try report())
        var given = try args()
        given["seconds"] = .number(3)
        let all = try await run(sample, given, answer: yes)
        XCTAssertEqual(text(all["outcome"]), "done")
        XCTAssertEqual(text(all["text"]), String(decoding: try report(), as: UTF8.self).replacingOccurrences(of: "\t", with: " "))
        XCTAssertEqual(all["truncated"], .bool(false))
        XCTAssertEqual(made.argv.first.map { Array($0.prefix(3)) }, ["/usr/bin/sample", "11", "3"])
        XCTAssertEqual(made.left, [], "nothing stays on the disk")
        for bad in [0, 6, 1.5] {
            given["seconds"] = .number(bad)
            let said = try await run(sample, given)
            XCTAssertTrue(text(said["error"]).contains("from 1 to 5"), "\(said)")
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
        var said = try await run(sample, answer: yes)
        XCTAssertEqual(text(said["outcome"]), "refused")
        XCTAssertTrue(text(said["seen"]).hasPrefix("macOS does not let Prosper look at notes (11), and nothing else was tried: sample cannot examine"), "\(said)")
        XCTAssertFalse("\(said)".contains("sudo") || "\(said)".contains("/Users/example"), "\(said)")
        XCTAssertEqual(made.argv.count, 1, "nothing else is tried")
        made.set { $0.look = .ended }
        said = try await run(sample, answer: yes)
        XCTAssertEqual(text(said["outcome"]), "gone")
        made.set { $0.look = nil; $0.result = ProcessRun.Result(status: 0, timedOut: true) }
        said = try await run(sample, answer: yes)
        XCTAssertTrue(text(said["error"]).contains("not done after 21 seconds"), "\(said)")
        XCTAssertEqual(made.left, [])
    }

    func testTheFileIsGoneAfterACancel() async throws {
        let made = sampler(try report()), registry = registry(), args = try args(), sample = sample
        made.set { $0.isHeld = true }
        let task = Task { try await sample(registry, args) }
        await until("the question") { desk.panel != nil }
        now += 0.5
        desk.look()
        desk.panel?.onAnswer(true)
        await until("it runs") { made.argv.count == 1 }
        XCTAssertEqual(made.left.count, 1)
        task.cancel()
        let told = object(try await task.value)
        XCTAssertEqual(text(told["outcome"]), "denied")
        XCTAssertNil(told["text"])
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
        let all = try await run(sample, args(child.processIdentifier), answer: yes)
        XCTAssertEqual(text(all["outcome"]), "done", "\(all)")
        XCTAssertTrue(text(all["text"]).contains("Call graph:"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent), [])
    }

    // MARK: the question and what is refused; `search` and `sampler` of setUp fail a row that reads

    func testTheWords() async throws {
        mac.master(40, "web")
        mac.add(41, parent: 40, "zsh")
        mac.add(42, parent: 41, "node")
        fake = FakeSignals(mac.rows)
        for (act, title, button, warning) in [(files, "“api” wants to see the files that “node” has open", "Show Files", "names of its open files go to the agent"),
                                              (sample, "“api” wants to look at what “node” is doing", "Take Sample", "stands still for moments. The names of its functions, threads and libraries go to the agent")] {
            _ = try await run(act, args(42)) {
                XCTAssertEqual($0.texts.first?.stringValue, title)
                XCTAssertEqual($0.yes.title, button)
                XCTAssertTrue($0.ask.warning.contains(warning), $0.ask.warning)
                XCTAssertEqual($0.ask.place, "/opt/example/node")
                XCTAssertTrue($0.ask.facts.first?.hasPrefix("Process 42, running since ") == true)
                XCTAssertEqual($0.ask.facts.count, 2, "and whose work it is")
                $0.onAnswer(false)
            }
            now += 700
        }
    }

    func testNoAndNobodyCountWithTheActs() async throws {
        var said = try await run(files) { $0.onAnswer(false) }
        XCTAssertEqual(text(said["seen"]), "the question was denied: nothing was done")
        XCTAssertEqual(Set(said.keys), ["pid", "started", "done", "outcome", "seen"])
        said = try await run({ try await ControlProcessActs.run(.end, $0, $1) }) { [unowned self] _ in now += 60; desk.look() }
        XCTAssertEqual(text(said["outcome"]), "unanswered")
        for act in [files, sample] {
            said = try await run(act)
            XCTAssertEqual(text(said["error"]), PersonAsk.Why.worn.error.message)
        }
    }

    func testGoneOrSwitchedOffWhileTheQuestionStands() async throws {
        for act in [files, sample] {
            fake = FakeSignals(mac.rows)
            let signals = fake
            var said = try await run(act) { signals.end(11); $0.onAnswer(true) }
            XCTAssertEqual(text(said["outcome"]), "gone")
            fake = FakeSignals(mac.rows)
            said = try await run(act) { [unowned self] in isAllowed = false; $0.onAnswer(true) }
            XCTAssertEqual(text(said["error"]), ControlChanges.offError)
            isAllowed = true
            said = try await run(act) { [unowned self] in inspector.withLock { $0 = false }; $0.onAnswer(true) }
            XCTAssertEqual(text(said["error"]), ControlProcesses.off)
            inspector.withLock { $0 = true }
        }
    }

    /// The switches go off while the reading runs: what was read is not told.
    func testSwitchedOffWhileItReads() async throws {
        let allowed = OSAllocatedUnfairLock(initialState: true), inspector = inspector
        ControlProcessActs.isAllowed = { allowed.withLock { $0 } }
        let made = sampler(try report())
        let notAllowed: @Sendable () -> Void = { allowed.withLock { $0 = false } }, isOff: @Sendable () -> Void = { inspector.withLock { $0 = false } }
        for (off, why) in [(notAllowed, ControlChanges.offError), (isOff, ControlProcesses.off)] {
            ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in off(); return .given(ProcessFileReading([Self.open("/opt/a")])) })
            made.set { $0.before = off }
            for act in [files, sample] {
                let said = try await run(act, answer: yes)
                XCTAssertEqual(text(said["error"]), why)
                allowed.withLock { $0 = true }
                inspector.withLock { $0 = true }
            }
        }
    }

    /// The one without a question, too.
    func testWhoHasItOpenIsNotToldOnceItIsOff() async throws {
        let dir = try XCTUnwrap(CleanupFinder.realPath(tempDir().path)), inspector = inspector, file = Self.open(dir + "/a")
        mac.add(1_000, "one")
        ControlProcessFiles.search = ProcessFileSearchSource(programs: { nil }, files: { _ in inspector.withLock { $0 = false }; return .given(ProcessFileReading([file])) })
        do {
            let told = try await users(dir)
            XCTFail("told: \(told)")
        } catch { XCTAssertEqual((error as? ControlError)?.message, ControlProcesses.off) }
    }

    func testEachRefusalComesBeforeTheQuestion() async throws {
        mac.add(13, "Finder")
        mac.add(14, "host")
        mac.master(20, parent: 14, "api")
        mac.add(21, parent: 20, "claude")
        mac.add(15, "theirs", user: 502)
        mac.add(4242, "Prosper")
        fake = FakeSignals(mac.rows)
        for act in [files, sample] {
            for (pid, why) in [(13, "protected: Finder"), (14, "Prosper's sessions run in it"), (20, "Prosper's sessions run in it"), (21, "Prosper's sessions run in it"), (15, "another user"), (4242, "that's Prosper")] as [(Int32, String)] {
                let said = try await run(act, args(pid))
                XCTAssertTrue(text(said["error"]).contains(why), "\(pid): \(said)")
            }
            var other = try args()
            other["started"] = .string("2001-01-01T00:00:00Z")
            var said = try await run(act, other)
            XCTAssertEqual(text(said["error"]), ProcessTarget.another(11))
            other["started"] = nil
            said = try await run(act, other)
            XCTAssertEqual(text(said["error"]), "argument 'started' is missing")
            isHere = false
            said = try await run(act)
            XCTAssertEqual(text(said["error"]), PersonAsk.Why.elsewhere.error.message)
            (isHere, isAllowed) = (true, false)
            said = try await run(act)
            XCTAssertEqual(text(said["error"]), ControlChanges.offError)
            isAllowed = true
        }
    }

    func testTheCommands() throws {
        let all = ControlRegistry.standard().commands
        for (name, asks) in [("files.users", false), ("procs.files", true), ("procs.sample", true)] {
            let command = try XCTUnwrap(all[name])
            XCTAssertEqual([command.mutates, command.endsWithCaller, command.namesCaller], [asks, asks, asks], name)
            if asks { XCTAssertEqual([command.args["pid"]?.required, command.args["started"]?.required], [true, true], name) }
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Control/ControlProcessFiles.swift").standardized
        let text = try String(contentsOf: file, encoding: .utf8).lowercased()
        for word in ["helper", "xpc", "privileged", "authorization", "logger", "pasteboard"] { XCTAssertFalse(text.contains(word), word) }
    }
}
