import AppKit
import Darwin
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3088: answers a row sets, and every call in its order. A pid in `hung` gets no answer until it is taken out.
private final class FakeFacts: ProcessFactReader, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = [], _hung: Set<Int32> = [], _signing: [Int32: ProcessAnswer<ProcessSigning>] = [:]
    private var _sandbox: [Int32: ProcessAnswer<Bool>] = [:], _hungBundles = false, _isFirstOnly = false
    /// Seconds each call takes.
    let slow: Double
    /// Of the hung calls only the very first waits.
    var isFirstOnly: Bool { get { lock.withLock { _isFirstOnly } } set { lock.withLock { _isFirstOnly = newValue } } }

    init(slow: Double = 0) { self.slow = slow }
    /// #3381: stands still until a row moves it.
    private var _now = ContinuousClock.now
    var now: ContinuousClock.Instant { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }

    var calls: [String] { lock.withLock { _calls } }
    var hung: Set<Int32> { get { lock.withLock { _hung } } set { lock.withLock { _hung = newValue } } }
    var hungBundles: Bool { get { lock.withLock { _hungBundles } } set { lock.withLock { _hungBundles = newValue } } }
    var signings: [Int32: ProcessAnswer<ProcessSigning>] { get { lock.withLock { _signing } } set { lock.withLock { _signing = newValue } } }
    var sandboxes: [Int32: ProcessAnswer<Bool>] { get { lock.withLock { _sandbox } } set { lock.withLock { _sandbox = newValue } } }

    private func note(_ call: String, _ pid: Int32) {
        let count = lock.withLock { _calls.append("\(call) \(pid)"); return _calls.count }
        if slow > 0 { usleep(UInt32(slow * 1_000_000)) }
        while hung.contains(pid), !isFirstOnly || count == 1 { usleep(1_000) }
    }

    func signing(_ pid: Int32) -> ProcessAnswer<ProcessSigning> {
        let answer = signings[pid] ?? .given(ProcessSigning(flags: 0x2000_0001, team: "T\(pid)"))
        note("signing", pid)
        return answer
    }
    func isSandboxed(_ pid: Int32) -> ProcessAnswer<Bool> { note("sandbox", pid); return sandboxes[pid] ?? .given(true) }
    func responsible(_ pid: Int32) -> ProcessAnswer<Int32> { note("responsible", pid); return .given(1) }
    func ids(_ pid: Int32) -> ProcessAnswer<ProcessIDs> { note("ids", pid); return .given(ProcessIDs(unique: UInt64(pid), coalition: 9)) }
    func bundle(around program: String) -> ProcessBundle {
        lock.withLock { _calls.append("bundle \(program)") }
        while hungBundles { usleep(1_000) }
        return ProcessBundle(name: program)
    }
}

/// #3088: each fact once per process, for as long as it runs that program.
final class ProcessFactBookTests: XCTestCase {
    private func rows(_ pids: ClosedRange<Int32>, start: Int = 10) -> [ProcessRow] {
        pids.map { fakeProcess($0, start: start, path: "/opt/p\($0)") }
    }
    private func team(_ row: ProcessRow?) -> String? { row?.facts.signing.value?.team }

    func testAskedOnceOverTenRefreshesAndForgottenWithTheProcess() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 10)
        var last: [ProcessRow] = []
        for _ in 0..<10 { last = await book.fill(rows(1...3), .facts) }
        XCTAssertEqual(fake.calls.count, 15, "five facts of three processes")
        XCTAssertEqual(Set(fake.calls).count, 15)
        XCTAssertEqual(last.map(team), ["T1", "T2", "T3"])
        XCTAssertEqual(last.last?.facts.responsible, .given(ProcessResponsible(pid: 1, name: "p1")))
        XCTAssertEqual(last.last?.facts.bundle.value?.name, "/opt/p3")
        XCTAssertEqual(last.last?.facts.ids.value?.unique, 3)
        last = await book.fill(rows(1...2), [])
        XCTAssertEqual(book.knownCount, 2, "gone in the same refresh, also with no column shown")
        XCTAssertEqual(last.map(team), ["T1", "T2"], "once asked, it is kept")
        XCTAssertEqual(fake.calls.count, 15)
    }

    func testWhatNoColumnNeedsIsNotAsked() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 10)
        let plain = await book.fill(rows(1...3), [.task, .files, .children])
        XCTAssertEqual(fake.calls, [])
        XCTAssertEqual(book.knownCount, 0)
        XCTAssertEqual(plain.last?.facts, ProcessFacts())
        let some = await book.fill(rows(1...3), .sandbox)
        XCTAssertEqual(fake.calls, ["sandbox 1", "sandbox 2", "sandbox 3"])
        XCTAssertEqual(some.last?.facts.signing, .notAsked)
    }

    func testAReusedPidNeverShowsTheOldFacts() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 0.5)
        _ = await book.fill(rows(7...7), .signing)
        fake.hung = [7]
        fake.signings[7] = .given(ProcessSigning(flags: 0x2000_0001, team: "NEW"))
        let reused = await book.fill(rows(7...7, start: 11), .signing)
        XCTAssertEqual(reused.last?.facts.signing, .late, "not one refresh with the old answer")
        fake.hung = []
        var next: [ProcessRow] = []
        for _ in 0..<200 where team(next.last) == nil {
            next = await book.fill(rows(7...7, start: 11), .signing)
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(team(next.last), "NEW", "a late answer counts")
        XCTAssertEqual(fake.calls, ["signing 7", "signing 7"])
    }

    func testAnotherProgramInTheSameProcessIsAskedAgain() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 10)
        _ = await book.fill(rows(7...7), .signing)
        fake.signings[7] = .given(ProcessSigning(flags: 0x2400_0001, team: nil))
        var row = fakeProcess(7)
        row.program = 1
        let after = await book.fill([row], .signing)
        XCTAssertEqual(after.last?.facts.signing.value?.signer, .apple)
        XCTAssertEqual(fake.calls.count, 2)
    }

    func testALateAnswerOfTheProgramBeforeIsDropped() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 0.5)
        (fake.isFirstOnly, fake.hung) = (true, [7])
        _ = await book.fill(rows(7...7), .signing)
        XCTAssertEqual(fake.calls.count, 1, "the old program's, still waiting")
        fake.signings[7] = .given(ProcessSigning(flags: 0x2000_0001, team: "NEW"))
        var row = fakeProcess(7)
        row.program = 1
        let new = await book.fill([row], .signing)
        XCTAssertEqual(team(new.last), "NEW")
        fake.hung = []
        try? await Task.sleep(for: .milliseconds(100))
        let after = await book.fill([row], .signing)
        XCTAssertEqual(team(after.last), "NEW")
    }

    /// A program enters its sandbox some time after its start.
    func testANoFromTheFirstSecondsIsAskedAgain() async {
        func row(_ age: Double) -> ProcessRow {
            var row = fakeProcess(7)
            row.age = age
            return row
        }
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 10)
        fake.sandboxes[7] = .given(false)
        let first = await book.fill([row(0.01)], .sandbox)
        XCTAssertEqual(first.last?.facts.isSandboxed, .given(false))
        fake.sandboxes[7] = .given(true)
        let second = await book.fill([row(31)], .sandbox)
        XCTAssertEqual(second.last?.facts.isSandboxed, .given(true), "the next reading may come much later")
        for age in [3.0, 60] { _ = await book.fill([row(age)], .sandbox) }
        XCTAssertEqual(fake.calls.count, 2, "a yes is kept")
        let old = FakeFacts(), other = ProcessFactBook(old, limit: 10)
        old.sandboxes[7] = .given(false)
        for age in [60.0, 62] { _ = await other.fill([row(age)], .sandbox) }
        XCTAssertEqual(old.calls.count, 1, "so is the no of an old one")
    }

    func testOneThatIsJustBeingMadeIsAskedLater() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 10)
        let young = ProcessRow(id: ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: 501, user: nil,
                               state: .starting, nice: 0, name: "p7", path: nil, numbers: nil, rates: nil)
        let first = await book.fill([young], .signing)
        XCTAssertEqual(first.last?.facts.signing, .notAsked)
        let second = await book.fill(rows(7...7), .signing)
        XCTAssertEqual(team(second.last), "T7")
    }

    func testTheFirstFillingStopsAtItsLimitAndBeginsOnScreen() async {
        let fake = FakeFacts(slow: 0.005), book = ProcessFactBook(fake, limit: 0.03)
        let all = rows(1...40), seen = Set(all.suffix(2).map(\.id))
        var got = await book.fill(all, .signing, first: seen)
        for _ in 0..<200 where fake.calls.isEmpty { got = await book.fill(all, .signing, first: seen) }   // a busy Mac
        XCTAssertEqual(got.count, 40, "every row is there")
        let early = got.filter { $0.facts.signing.value != nil }.count
        XCTAssertLessThan(early, 40)
        XCTAssertEqual(fake.calls.first, "signing 39")
        for _ in 0..<200 where got.contains(where: { $0.facts.signing.value == nil }) { got = await book.fill(all, .signing, first: seen) }
        XCTAssertTrue(got.allSatisfy { $0.facts.signing.value != nil })
        XCTAssertEqual(fake.calls.count, 40)
        XCTAssertEqual(Set(fake.calls).count, 40)
    }

    func testAnAnswerThatNeverComesDoesNotHoldTheOthers() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 0.05)
        fake.hung = [1]
        fake.hungBundles = true
        defer { fake.hung = []; fake.hungBundles = false }
        let begun = ContinuousClock.now
        var got = await book.fill(rows(1...9), [.signing, .bundle])
        XCTAssertLessThan(ContinuousClock.now - begun, .seconds(2))
        XCTAssertEqual(got.first?.facts.signing, .late)
        for _ in 0..<200 where got.dropFirst().contains(where: { $0.facts.signing.value == nil }) || fake.calls.filter({ $0.hasPrefix("bundle") }).count < 4 {
            got = await book.fill(rows(1...9), [.signing, .bundle])
        }
        XCTAssertEqual(got.dropFirst().compactMap(team).count, 8, "hung files do not hold the kernel's calls")
        for _ in 0..<3 { got = await book.fill(rows(1...9), [.signing, .bundle]) }
        XCTAssertEqual(got.first?.facts.signing, .late)
        XCTAssertEqual(fake.calls.filter { $0.hasPrefix("bundle") }.count, ProcessFactBook.mostHung, "no thread more than that")
        XCTAssertEqual(got.last?.facts.bundle, .notAsked)
    }

    func testTwoAtOnceAskEachFactOnce() async {
        let fake = FakeFacts(slow: 0.001), book = ProcessFactBook(fake, limit: 10), all = rows(1...30)
        async let a = book.fill(all, .signing)
        async let b = book.fill(all, .signing)
        _ = await (a, b)
        XCTAssertEqual(fake.calls.count, 30)
        XCTAssertEqual(Set(fake.calls).count, 30)
    }

    func testAProcessThatEndsWhileItIsAskedLeavesNothing() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 0.03)
        fake.hung = [1]
        _ = await book.fill(rows(1...1), .signing)
        _ = await book.fill(rows(2...2), .signing)
        fake.hung = []
        try? await Task.sleep(for: .milliseconds(60))
        let after = await book.fill(rows(2...2), .signing)
        XCTAssertEqual(book.knownCount, 1)
        XCTAssertEqual(after.map(team), ["T2"])
    }

    func testClosedDuringAFillingItAsksNothingMore() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 10), all = rows(1...30)
        fake.hung = [1]
        async let filling = book.fill(all, .signing)
        for _ in 0..<1_000 where fake.calls.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
        book.close()
        fake.hung = []
        let got = await filling
        XCTAssertEqual(fake.calls, ["signing 1"])
        XCTAssertEqual(got.count, 30)
        XCTAssertEqual(got.first?.facts, ProcessFacts())
        _ = await book.fill(all, .signing)
        XCTAssertEqual(fake.calls.count, 1)
        XCTAssertEqual(book.knownCount, 0)
    }

    // MARK: asked again (#3381)

    private let broken = ProcessAnswer.given(ProcessSigning(flags: 0x2000_0000, team: nil))

    func testASignatureThatBreaksIsSeen() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 10), all = rows(1...3), seen = Set(all.prefix(1).map(\.id)), hidden = Set(all.dropFirst().prefix(1).map(\.id))
        _ = await book.fill(all, .signing, first: seen, hidden: hidden)
        fake.signings = [1: broken, 2: broken, 3: broken]
        fake.now += .seconds(29)
        var got = await book.fill(all, .signing, first: seen, hidden: hidden)
        XCTAssertEqual(got.map(team), ["T1", "T2", "T3"])
        XCTAssertEqual(fake.calls.count, 3, "not so soon")
        fake.now += .seconds(1)
        got = await book.fill(all, .signing, first: seen)
        XCTAssertEqual(fake.calls.count, 3, "nobody sees them")
        got = await book.fill(all, .sandbox, first: seen, hidden: hidden)
        XCTAssertEqual(fake.calls.filter { $0.hasPrefix("signing") }.count, 3, "nothing shown needs them")
        got = await book.fill(all, .signing, first: seen, hidden: hidden)
        XCTAssertEqual(got.map { $0.facts.signing.value?.isBroken }, [true, true, false], "the one on screen, the hidden one, and not the one further down")
        XCTAssertEqual(fake.calls.filter { $0.hasPrefix("signing") }.suffix(2), ["signing 1", "signing 2"])
        fake.signings[1] = .refused
        fake.now += .seconds(30)
        got = await book.fill(all, .signing, first: seen, hidden: [])
        XCTAssertEqual(fake.calls.last, "signing 1")
        XCTAssertEqual(got.first?.facts.signing, broken, "no answer changes nothing")
    }

    func testTheOldAnswerStaysUntilTheNewOneIsThere() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 0.2), all = rows(1...1), seen = Set(all.map(\.id))
        var got = await book.fill(all, .signing, first: seen, hidden: [])
        for _ in 0..<200 where team(got.first) == nil { got = await book.fill(all, .signing, first: seen, hidden: []) }
        (fake.hung, fake.signings) = ([1], [1: broken])
        defer { fake.hung = [] }
        fake.now += .seconds(30)
        for _ in 0..<200 where fake.calls.count < 2 { got = await book.fill(all, .signing, first: seen, hidden: []) }
        for _ in 0..<3 {
            fake.now += .seconds(30)
            got = await book.fill(all, .signing, first: seen, hidden: [])
            XCTAssertEqual(team(got.first), "T1", "not late")
        }
        XCTAssertEqual(fake.calls.count, 2, "one that hangs is not asked a third time")
        fake.hung = []
        for _ in 0..<200 where got.first?.facts.signing != broken {
            got = await book.fill(all, .signing, first: seen, hidden: [])
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(got.first?.facts.signing, broken)
    }

    func testAFewInEachRound() async {
        let fake = FakeFacts(), book = ProcessFactBook(fake, limit: 10), all = rows(1...800), seen = Set(all.prefix(40).map(\.id)), hidden = Set(all.dropFirst(100).map(\.id))
        _ = await book.fill(all, .signing, first: seen, hidden: hidden)
        fake.now += .seconds(30)
        let begun = ContinuousClock.now
        _ = await book.fill(all, .signing, first: seen, hidden: hidden)
        let round = ContinuousClock.now - begun, still = ContinuousClock.now
        _ = await book.fill(all, .signing, first: seen)
        print("3381: a round with 800 programs \(round), one that asks nothing \(ContinuousClock.now - still)")
        let own = LiveProcessFacts { _, _ in nil }, asked = ContinuousClock.now
        for _ in 0..<1_600 { _ = own.signing(getpid()) }
        print("3381: 16 questions to the kernel \((ContinuousClock.now - asked) / 100)")
        let first = fake.calls.dropFirst(800).compactMap { Int32($0.dropFirst(8)) }
        XCTAssertEqual(first, Array(1...8) + Array(101...108), "by turns")
        for _ in 0..<60 { _ = await book.fill(all, .signing, first: seen, hidden: hidden) }
        let again = fake.calls.dropFirst(800)
        XCTAssertEqual(again.count, 740, "each once in this time")
        XCTAssertEqual(Set(again).count, 740)
    }

    // MARK: exec, as the list and the numbers show it

    func testAnotherNameOrAnotherProgramFileIsAnotherProgram() {
        final class Kernel: @unchecked Sendable { var name = "a", program: UUID?, isTranslated = false, paths = 0, refuses = false }
        let kernel = Kernel(), first = UUID(), second = UUID()
        var table = ProcessTable(source: ProcessSource(
            now: { 1 }, list: {
                [ProcessRecord(id: ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: 501, state: .running,
                               nice: 0, shortName: kernel.name, isTranslated: kernel.isTranslated)]
            }, usage: { _ in
                kernel.refuses ? nil : ProcessUsage(cpuTicks: 0, memory: 0, diskRead: 0, diskWritten: 0, program: kernel.program)
            }, path: { _ in kernel.paths += 1; return "/opt/\(kernel.paths)" }, userName: { _ in nil }, isAppleSilicon: true))
        func program() -> Int? { table.read()?.last?.program }
        kernel.program = first
        XCTAssertEqual([program(), program()], [0, 0])
        kernel.program = second
        XCTAssertEqual(program(), 1, "the same name, another file")
        XCTAssertEqual(table.read()?.last?.path, "/opt/2", "its path is asked again too")
        kernel.refuses = true
        XCTAssertEqual(program(), 1, "a refusal is no sign")
        kernel.refuses = false
        XCTAssertEqual(program(), 1)
        kernel.name = "b"
        kernel.isTranslated = true
        XCTAssertEqual(program(), 2)
        XCTAssertEqual(table.read()?.last?.architecture, .rosetta)
        kernel.isTranslated = false
        XCTAssertEqual(table.read()?.last?.architecture, .apple)
    }

    // MARK: the bundle

    /// Writes `list` as the property list of an app and reads it as the program inside would be.
    private func read(_ list: Data?, in dir: URL, app: String = "Example.app") throws -> ProcessBundle {
        let folder = dir.appendingPathComponent(app).appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try list?.write(to: folder.appendingPathComponent("Info.plist"))
        return bundle(folder.path + "/MacOS/tool")
    }
    private func bundle(_ program: String) -> ProcessBundle {
        LiveProcessFacts { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }.bundle(around: program)
    }

    func testTheBundleSaysNameVersionAndIdentifier() throws {
        let dir = tempDir()
        func list(_ values: [String: Any]) throws -> Data { try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0) }
        let full = try list(["CFBundleDisplayName": "Example", "CFBundleName": "other", "CFBundleShortVersionString": "1.2", "CFBundleVersion": "77",
                             "CFBundleIdentifier": "com.example.app"])
        XCTAssertEqual(try read(full, in: dir), ProcessBundle(name: "Example", version: "1.2", identifier: "com.example.app"))
        XCTAssertEqual(try read(list(["CFBundleVersion": "77", "CFBundleIdentifier": 5]), in: dir, app: "Plain.app"), ProcessBundle(name: "Plain", version: "77"))
        XCTAssertEqual(try read(list(["CFBundleName": String(repeating: "x", count: 5_000)]), in: dir, app: "Long.app").name?.count, 256)
        // A helper inside an app is told by its own bundle.
        let inner = try read(list(["CFBundleIdentifier": "com.example.helper"]), in: dir.appendingPathComponent("Example.app/Contents"), app: "Helper.xpc")
        XCTAssertEqual(inner, ProcessBundle(name: "Helper", identifier: "com.example.helper"))
        // As a framework keeps it: a link inside the bundle.
        let frame = dir.appendingPathComponent("Kit.framework")
        try FileManager.default.createDirectory(at: frame.appendingPathComponent("Versions/A/Resources"), withIntermediateDirectories: true)
        try full.write(to: frame.appendingPathComponent("Versions/A/Resources/Info.plist"))
        try FileManager.default.createSymbolicLink(atPath: frame.path + "/Resources", withDestinationPath: "Versions/A/Resources")
        XCTAssertEqual(bundle(frame.path + "/Versions/A/tool").identifier, "com.example.app")
    }

    func testABrokenHugeOrForeignListIsOneFailedFact() throws {
        let dir = tempDir(), failed = ProcessBundle(problem: .unreadable)
        XCTAssertEqual(try read(nil, in: dir, app: "None.app"), failed)
        XCTAssertEqual(try read(Data("<plist><dict><key>".utf8), in: dir, app: "Broken.app"), failed)
        XCTAssertEqual(try read(Data(), in: dir, app: "Empty.app"), failed)
        let text = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundleName</key><string>x</string></dict></plist>"
        XCTAssertEqual(try read(Data(text.utf8), in: dir, app: "Good.app").name, "x")
        XCTAssertEqual(try read(Data((text + String(repeating: " ", count: 1 << 20)).utf8), in: dir, app: "Huge.app"), failed)
        XCTAssertEqual(try read(Data("<plist><array/></plist>".utf8), in: dir, app: "List.app"), failed)
        let link = dir.appendingPathComponent("Link.app/Contents")
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path + "/Info.plist", withDestinationPath: dir.path + "/Good.app/Contents/Info.plist")
        XCTAssertEqual(bundle(link.path + "/MacOS/tool"), failed, "a link out of the bundle")
        let pipe = dir.appendingPathComponent("Pipe.app/Contents")
        try FileManager.default.createDirectory(at: pipe, withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(pipe.path + "/Info.plist", 0o600), 0)
        XCTAssertEqual(bundle(pipe.path + "/MacOS/tool"), failed)
    }

    func testNoFileIsOpenedInAGuardedFolderOrWithoutABundle() {
        func read(_ program: String) -> ProcessBundle { ProcessBundle.read(around: program) { path, _ in XCTFail("opened \(path)"); return nil } }
        XCTAssertEqual(read("/usr/bin/tool"), ProcessBundle(problem: .noBundle))
        XCTAssertEqual(read("tool"), ProcessBundle(problem: .noBundle))
        for folder in ["/Users/example/Downloads", "/Users/example/Desktop/a", "/Users/example/Documents", "/Volumes/Disk",
                       "/Users/example/Library/Containers/x", "/Users/example/Library/Mobile Documents"] {
            XCTAssertEqual(read(folder + "/A.app/Contents/MacOS/a"), ProcessBundle(problem: .guarded), folder)
        }
        for place in ["/Users/example/Documents/A.app", "/Volumes/Disk/A.app", "/System/Volumes/Data/Users/example/Documents/A.app",
                      "/.nofollow/Users/example/Documents/A.app"] {     // #3306
            let led = ProcessBundle.read(around: "/opt/example/A.app/Contents/MacOS/a", real: { place + $0.dropFirst("/opt/example/A.app".count) }) { path, _ in
                XCTFail("opened \(path)")
                return nil
            }
            XCTAssertEqual(led, ProcessBundle(problem: .guarded), "a link to \(place)")
        }
        for free in ["/Applications/A.app", "/Users/example/Applications/A.app", "/Users/example/Library/Services/A.app", "/opt/Downloads/A.app",
                     "/System/Volumes/Data/Applications/A.app"] {
            XCTAssertFalse(ProcessBundle.isGuarded(free), free)
        }
        XCTAssertEqual(ProcessBundle.app(around: "/Applications/A.app/Contents/Helpers/B.app/Contents/MacOS/b"), "/Applications/A.app/Contents/Helpers/B.app")
        XCTAssertEqual(ProcessBundle.app(around: "/Applications/A.app/Contents/XPCServices/B.xpc/Contents/MacOS/b"), "/Applications/A.app")
        XCTAssertTrue(ProcessBundle.app(around: "/usr/bin/tool") == nil)
    }

    // MARK: this Mac

    func testAMissingCallIsMissing() {
        var live = LiveProcessFacts { _, _ in nil }
        (live.csops, live.sandboxCheck, live.responsibleCall) = (nil, nil, nil)
        XCTAssertEqual(live.signing(getpid()), .missing)
        XCTAssertEqual(live.isSandboxed(getpid()), .missing)
        XCTAssertEqual(live.responsible(getpid()), .missing)
        live.sandboxCheck = { _, _, _ in -1 }
        XCTAssertEqual(live.isSandboxed(getpid()), .refused, "an error is not No")
        live.sandboxCheck = { _, _, _ in 1 }
        XCTAssertEqual(live.isSandboxed(getpid()), .refused, "nobody can say that it still runs")
        live.csops = LiveProcessFacts.liveCSOps
        XCTAssertEqual(live.isSandboxed(getpid()), .given(true))
    }

    /// The test's own process and a child of it.
    func testOwnProcessAndAChildOnTheRealMac() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
        let live = LiveProcessFacts { _, _ in nil }, own = getpid(), other = child.processIdentifier
        let a = try XCTUnwrap(live.ids(own).value), b = try XCTUnwrap(live.ids(other).value)
        XCTAssertNotEqual(a.unique, b.unique)
        XCTAssertGreaterThan(a.unique, 0)
        XCTAssertGreaterThan(b.coalition, 0)
        var signing: ProcessSigning?
        for _ in 0..<200 where signing?.signer != .apple {      // until it runs sleep
            signing = live.signing(other).value
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(signing?.signer, .apple)
        XCTAssertTrue(signing?.team == nil && signing?.isTeamKnown == true)
        XCTAssertTrue(live.signing(own).value != nil)
        XCTAssertTrue(live.isSandboxed(other).value != nil)
        XCTAssertGreaterThan(live.responsible(other).value ?? 0, 0)
        XCTAssertGreaterThan(ResponsibleProcess.owner(of: other), 0, "the volume mixer asks the same call")
        var table = ProcessTable()
        let row = table.read()?.first { $0.id.pid == own }
        #if arch(arm64)
        XCTAssertEqual(row?.architecture, .apple)
        #else
        XCTAssertEqual(row?.architecture, ProcessSource.liveIsAppleSilicon ? .rosetta : .intel)
        #endif
        kill(other, SIGKILL)
        for _ in 0..<1_000 where child.isRunning { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(live.signing(other), .refused, "gone")
        XCTAssertEqual(live.isSandboxed(other), .refused)
        XCTAssertEqual(live.ids(other), .refused)
    }
}

/// #3088: the columns of the facts, and the window over them.
@MainActor
final class ProcessFactColumnTests: XCTestCase {
    private func content(_ row: ProcessRow, _ column: ProcessColumn) -> ProcessCellContent {
        ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), column, ownUser: 501)
    }

    func testTheWordsForASignature() {
        func word(_ flags: UInt32, _ team: String? = nil) -> String? { ProcessFormat.signer(ProcessSigning(flags: flags, team: team)) }
        XCTAssertEqual(word(0x2400_0001), "Apple")
        XCTAssertEqual(word(0x2001_0001, "ABCDE12345"), "Developer (ABCDE12345)")
        XCTAssertEqual(word(0x2000_0003), "Ad hoc")
        XCTAssertEqual(word(0), "Not signed")
        XCTAssertEqual(word(0x2000_0001), "Not known", "signed, by whom the kernel does not say")
        XCTAssertEqual(word(0x2400_0000), "Broken signature", "changed since")
        let all = ProcessSigning(flags: 0x2001_0005, team: nil)
        XCTAssertTrue(all.isValid && all.allowsDebugging && all.isHardened && !all.isAdHoc && !all.isPlatform)
    }

    func testADashSaysWhyAndIsNeverNo() {
        let columns: [ProcessColumn] = [.signer, .team, .sandboxed, .hardened, .responsible, .appName, .version, .bundleID]
        func all(_ change: (inout ProcessFacts) -> Void) -> [String?] {
            var row = fakeProcess(7)
            change(&row.facts)
            return columns.map { column in
                let shown = content(row, column)
                XCTAssertEqual(shown.text, ProcessCellContent.dash, "\(column)")
                return shown.hint
            }
        }
        XCTAssertEqual(all { _ in }, Array(repeating: ProcessColumnSpec.tooEarly, count: 8))
        XCTAssertEqual(all { $0.signing = .late; $0.isSandboxed = .late; $0.responsible = .late; $0.bundle = .late }, Array(repeating: ProcessColumnSpec.notComing, count: 8))
        XCTAssertEqual(all { $0.signing = .missing; $0.isSandboxed = .missing; $0.responsible = .missing; $0.bundle = .missing }, Array(repeating: ProcessColumnSpec.noCall, count: 8))
        XCTAssertEqual(all { $0.signing = .refused; $0.isSandboxed = .refused; $0.responsible = .refused; $0.bundle = .refused },
                       Array(repeating: ProcessColumnSpec.refused, count: 5) + Array(repeating: ProcessColumnSpec.noPath, count: 3))
        var row = fakeProcess(7)
        for (problem, reason) in [(ProcessBundle.Problem.noBundle, ProcessColumnSpec.noApp), (.guarded, ProcessColumnSpec.guardedApp),
                                  (.unreadable, ProcessColumnSpec.unreadableApp)] {
            row.facts.bundle = .given(ProcessBundle(problem: problem))
            XCTAssertEqual(content(row, .appName).hint, reason)
        }
        row.facts.bundle = .given(ProcessBundle(name: "x"))
        XCTAssertEqual(content(row, .version).hint, ProcessColumnSpec.silentApp)
        row.facts.signing = .given(ProcessSigning(flags: 0x2400_0001, team: nil))
        XCTAssertEqual(content(row, .team).hint, ProcessColumnSpec.noTeam)
        row.facts.signing = .given(ProcessSigning(flags: 0x2000_0001, team: nil, isTeamKnown: false))
        XCTAssertEqual(content(row, .team).hint, ProcessColumnSpec.refused)
        XCTAssertEqual(content(row, .hardened).text, "No", "here the call has answered")
        row.facts.responsible = .given(ProcessResponsible(pid: 5, name: nil))
        XCTAssertEqual(content(row, .responsible).text, "PID 5")
        XCTAssertEqual(content(row, .architecture).hint, ProcessColumnSpec.refused)
    }

    private func started(_ feed: ProcessFeed, _ model: ProcessInspectorModel, _ icons: ProcessIcons = ProcessIcons()) async -> (ProcessTableController, NSWindow) {
        let controller = ProcessTableController(model: model, icons: icons)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 404), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scroll
        addTeardownBlock { @MainActor in model.stop(); window.contentView = nil }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        window.contentView?.layoutSubtreeIfNeeded()
        return (controller, window)
    }
    private func cell(_ controller: ProcessTableController, _ column: ProcessColumn, row: Int = 0) -> ProcessCell? {
        let n = controller.table.column(withIdentifier: .init(column.rawValue))
        guard n >= 0, controller.shown.indices.contains(row) else { return nil }
        return controller.table.view(atColumn: n, row: row, makeIfNecessary: false) as? ProcessCell
    }

    func testAFactIsAskedFromTheClickOnAndKept() async {
        let fake = FakeFacts(), feed = ProcessFeed([fakeProcess(1), fakeProcess(2)]), model = feed.model(facts: fake)
        let (controller, window) = await started(feed, model)
        XCTAssertEqual(fake.calls, [], "today's columns")
        model.setShown(.hardened, true)
        await eventually("read at once") { feed.waits.count == 2 }
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell(controller, .hardened)?.label.stringValue, "No")
        XCTAssertEqual(fake.calls, ["signing 1", "signing 2"])
        model.setShown(.team, true)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell(controller, .team, row: 1)?.label.stringValue, "T2", "from the same answer")
        model.setShown(.hardened, false)
        model.setShown(.team, false)
        feed.go()
        await eventually("hidden") { feed.waits.count == 3 }
        model.click(.team)
        feed.go()
        await eventually("sorted by it") { feed.waits.count == 4 }
        XCTAssertEqual(fake.calls.count, 2)
        XCTAssertEqual(feed.asked.suffix(2), [.coalitions, [.signing, .coalitions]])
    }

    func testPausedOrClosedDuringTheFirstFillingNothingMoreIsAsked() async {
        for closes in [false, true] {
            let fake = FakeFacts(slow: 0.01), feed = ProcessFeed((1...200).map { fakeProcess($0) }), model = feed.model(facts: fake)
            let (controller, _) = await started(feed, model)
            model.setShown(.sandboxed, true)
            await eventually("begun") { !fake.calls.isEmpty }
            if closes { model.stop() } else {
                await eventually("shown") { feed.waits.count == 2 }
                model.togglePause()
                XCTAssertEqual(controller.shown.count, 200)
            }
            try? await Task.sleep(for: .milliseconds(100))      // the one that runs ends
            let asked = fake.calls.count
            XCTAssertLessThan(asked, 200)
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(fake.calls.count, asked)
            guard !closes else { continue }
            XCTAssertTrue(controller.shown.contains { $0.row.facts.isSandboxed == .notAsked })
            model.togglePause()
            await eventually("it goes on") { fake.calls.count > asked }
            XCTAssertEqual(Set(fake.calls).count, fake.calls.count)
        }
    }

    // MARK: icons

    nonisolated private static func picture() -> CGImage? {
        CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }
    /// Which apps an icon was fetched for; none comes while `held`, and none ever for "Gone.app".
    private final class Shelf: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [String] = [], _held = false
        var asked: [String] { lock.withLock { _asked } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        func fetch(_ app: String, _ pixels: Int) -> CGImage? {
            lock.withLock { _asked.append(app) }
            while held { usleep(1_000) }
            return app.hasSuffix("Gone.app") ? nil : ProcessFactColumnTests.picture()
        }
    }

    func testRowsOfOneAppShareItsIconAndTheTextStaysWhereItIs() async {
        let shelf = Shelf(), app = "/Applications/A.app/Contents/MacOS/a"
        shelf.held = true
        let feed = ProcessFeed([fakeProcess(1, path: app), fakeProcess(2, path: app), fakeProcess(3, path: "/Applications/Gone.app/Contents/MacOS/g"),
                                fakeProcess(4, path: "/usr/bin/tool"), fakeProcess(5)])
        let icons = ProcessIcons(fetch: { shelf.fetch($0, $1) }), model = feed.model()
        let (controller, window) = await started(feed, model, icons)
        func images() -> [NSImage?] { (0..<5).map { cell(controller, .name, row: $0)?.icon?.image } }
        XCTAssertTrue(images().allSatisfy { $0 === ProcessIcons.general }, "no hole")
        let text = cell(controller, .name)?.label.frame
        XCTAssertGreaterThanOrEqual(text?.minX ?? 0, cell(controller, .name)?.icon?.frame.maxX ?? .infinity)
        shelf.held = false
        await eventually("it came") { cell(controller, .name)?.icon?.image !== ProcessIcons.general }
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell(controller, .name)?.label.frame, text)
        XCTAssertTrue(images()[0] === images()[1])
        XCTAssertTrue(images().suffix(3).allSatisfy { $0 === ProcessIcons.general })
        let before = images(), touched = controller.changedCells
        feed.go()
        await eventually("refreshed") { feed.waits.count == 2 }
        XCTAssertTrue(zip(images(), before).allSatisfy { $0 === $1 })
        XCTAssertEqual(controller.changedCells, touched)
        XCTAssertEqual(shelf.asked.sorted(), ["/Applications/A.app", "/Applications/Gone.app"], "one that is gone is not asked again")
    }

    func testIconsAreBoundedAndMadeAnewForAnotherSize() async {
        let shelf = Shelf(), icons = ProcessIcons(fetch: { shelf.fetch($0, $1) }, mostKept: 3)
        var came = 0
        icons.onCome = { came += 1 }
        icons.use(points: 16)
        func ask(_ n: Int) -> NSImage { icons.image(for: "/Applications/\(n).app/Contents/MacOS/a") }
        for n in 1...3 { _ = ask(n) }
        await eventually("three") { came == 3 }
        XCTAssertEqual(ask(1).size, NSSize(width: 16, height: 16))
        _ = ask(4)
        XCTAssertEqual(icons.keptCount, 3)
        XCTAssertFalse(ask(1) === ProcessIcons.general, "the one used last stays")
        await eventually("four") { came == 4 }
        shelf.held = true
        _ = ask(5)
        await eventually("on its way") { shelf.asked.count == 5 }
        icons.use(points: 20)
        XCTAssertEqual(icons.keptCount, 0)
        shelf.held = false
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(came, 4, "one of the old size is dropped")
        _ = ask(5)
        await eventually("new") { came == 5 }
        XCTAssertEqual(ask(5).size.width, 20)
    }

    func testATestRunFetchesNoRealIcon() { XCTAssertTrue(ProcessIcons.usual("/System/Applications/Calculator.app", 32) == nil) }
}
