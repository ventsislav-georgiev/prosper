import Darwin
import XCTest
@testable import StatsCore

/// #3148: what the property lists of launchd say and what runs. The folders and answers are made up, but for one row over Apple's own.
final class LaunchJobsTests: XCTestCase {
    private final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var _loaded: [LaunchDomain: [LaunchLoaded]] = [.user: [], .system: []], _disabled: [LaunchDomain: [String: Bool]] = [.user: [:], .system: [:]], _asked = 0
        var loaded: [LaunchDomain: [LaunchLoaded]] { get { lock.withLock { _loaded } } set { lock.withLock { _loaded = newValue } } }
        var disabled: [LaunchDomain: [String: Bool]] { get { lock.withLock { _disabled } } set { lock.withLock { _disabled = newValue } } }
        var asked: Int { lock.withLock { _asked } }
        func source(_ folders: [LaunchFolder]) -> LaunchJobSource {
            LaunchJobSource(folders: folders, loaded: { self.loaded[$0] }, disabled: { domain in self.lock.withLock { self._asked += 1; return self._disabled[domain] } })
        }
    }

    private func put(_ all: Any, _ name: String, in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: all, format: .xml, options: 0).write(to: folder.appendingPathComponent(name + ".plist"))
    }
    private func plist(_ label: String, _ more: [String: Any] = [:]) -> [String: Any] {
        ["Label": label, "ProgramArguments": ["/bin/ls", "-l"]].merging(more) { $1 }
    }
    private func one(_ more: [String: Any], _ place: LaunchFolder.Place = .own, disabled: [String: Bool]? = [:]) -> LaunchJob? {
        var list = LaunchPlist(path: "/made/up/com.example.one.plist", place: place)
        list.take(plist("com.example.one", more))
        return LaunchJobReader.joined([list], [.user: [], .system: []], disabled.map { [.user: $0, .system: $0] } ?? [:]).jobs.first
    }

    func testEachKindOfStart() {
        let cases: [([String: Any], LaunchJob.Start)] = [
            ([:], .onDemand), (["RunAtLoad": true], .atStart), (["KeepAlive": true, "RunAtLoad": true], .always), (["KeepAlive": false], .onDemand),
            (["KeepAlive": ["SuccessfulExit": false]], .atStart), (["KeepAlive": ["Crashed": true]], .onDemand),
            (["StartInterval": 300], .schedule), (["StartInterval": -1], .onDemand), (["StartInterval": "often"], .onDemand),
            (["StartCalendarInterval": ["Hour": 3]], .schedule), (["StartCalendarInterval": [["Hour": 3], ["Hour": 5]]], .schedule),
            (["Disabled": true, "KeepAlive": true], .disabled), (["MachServices": ["com.example.port": true]], .onDemand)]
        for (more, wanted) in cases { XCTAssertEqual(one(more)?.start, wanted, "\(more)") }
        XCTAssertEqual(one(["Disabled": true], disabled: ["com.example.one": false])?.start, .onDemand, "what was said by hand counts more")
        XCTAssertEqual(one(["RunAtLoad": true], disabled: ["com.example.one": true])?.start, .disabled)
        XCTAssertEqual(one(["RunAtLoad": true], disabled: nil)?.start, .atStart)
        XCTAssertTrue(one(["RunAtLoad": true], disabled: nil)?.isDisabled == nil, "not told")
        XCTAssertEqual(one(["Disabled": true], disabled: nil)?.start, .notTold, "never a guess")
        let all = one(["StartCalendarInterval": [["Hour": 3], ["Hour": 5]], "WatchPaths": ["/tmp/a"], "QueueDirectories": ["/tmp/b"], "Sockets": ["Listeners": [String: Any]()],
                       "MachServices": ["b": true, "a": true], "LaunchEvents": ["x": [String: Any]()], "ThrottleInterval": 30, "UserName": "example",
                       "EnvironmentVariables": ["TOKEN": "made-up-secret"]])?.plist
        XCTAssertEqual([all?.times, all?.throttle, all?.watched.count, all?.queues.count], [2, 30, 1, 1])
        XCTAssertEqual([all?.sockets, all?.machNames, [all?.user ?? ""]], [["Listeners"], ["a", "b"], ["example"]])
        XCTAssertEqual(all?.hasEvents, true)
        XCTAssertFalse("\(String(describing: all))".contains("made-up-secret"), "no value of the environment is in the model")
    }

    func testOddFiles() async throws {
        let dir = tempDir(), own = dir.appendingPathComponent("own"), agents = dir.appendingPathComponent("agents"), empty = dir.appendingPathComponent("empty")
        let apple = dir.appendingPathComponent("apple")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try put(plist("com.example.twice"), "com.example.twice", in: own)
        try put(plist("com.example.twice"), "com.example.twice", in: agents)
        try put(plist("com.example.other"), "another-name", in: own)
        try put(["ProgramArguments": ["/bin/ls"]], "no-label", in: own)
        try put(["a", "b"], "array", in: own)
        try put(plist("com.example.gone", ["Program": "/nowhere/to/be/found"]), "com.example.gone", in: own)
        try put(plist("com.example.relative", ["Program": "ls"]), "com.example.relative", in: own)
        try Data("not a property list <".utf8).write(to: own.appendingPathComponent("broken.plist"))
        try Data(count: LaunchPlist.largest + 1).write(to: own.appendingPathComponent("huge.plist"))
        try Data("x".utf8).write(to: own.appendingPathComponent("readme.txt"))
        try FileManager.default.createDirectory(at: own.appendingPathComponent("folder.plist"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: apple, withIntermediateDirectories: true)
        for folder in [own, apple] {
            try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.plist"), withDestinationURL: agents.appendingPathComponent("com.example.twice.plist"))
        }
        let fake = Fake(), reader = LaunchJobReader(fake.source([LaunchFolder(own.path, .own), LaunchFolder(agents.path, .agents), LaunchFolder(empty.path, .daemons),
                                                                 LaunchFolder(dir.path + "/not-there", .daemons), LaunchFolder(apple.path, .appleDaemons)]))
        let reading = await reader.read(isFull: false).reading
        func problem(_ file: String) -> LaunchPlist.Problem? { reading.jobs.first { $0.plist?.file == file && $0.plist?.place == .own }?.plist?.problem }
        XCTAssertEqual(reading.jobs.count, 12)
        XCTAssertEqual(["broken", "folder", "huge", "link", "array", "no-label"].map(problem), [.unreadable, .unreadable, .tooLarge, .link, .notDictionary, .noLabel])
        XCTAssertEqual(reading.jobs.first { $0.plist?.file == "no-label" }?.label, "no-label")
        XCTAssertEqual(reading.jobs.first { $0.plist?.place == .appleDaemons }?.label, "com.example.twice", "a link of Apple's is followed")
        XCTAssertEqual(reading.jobs.filter { $0.twin != nil }.map(\.label), ["com.example.twice", "com.example.twice"], "the daemon is another domain")
        XCTAssertEqual(reading.jobs.filter { $0.plist?.isProgramMissing == true }.map(\.label), ["com.example.gone"])
        XCTAssertTrue(reading.jobs.contains { $0.label == "com.example.other" && $0.plist?.file == "another-name" })
        XCTAssertEqual(reading.unread, [], "a folder that is not there is no fault")
        XCTAssertEqual(Set(reading.jobs.map(\.id)).count, reading.jobs.count)
    }

    func testWhatRuns() {
        var list = LaunchPlist(path: "/made/up/com.example.one.plist", place: .own)
        list.take(plist("com.example.one"))
        func state(_ jobs: [LaunchLoaded]?) -> LaunchJob? { LaunchJobReader.joined([list], jobs.map { [.user: $0] } ?? [:], [:]).jobs.first }
        XCTAssertEqual(state([LaunchLoaded(label: "com.example.one", pid: 41, status: 0)])?.state, .running(41))
        XCTAssertEqual(state([LaunchLoaded(label: "com.example.one", status: 78 << 8)])?.state, .stopped)
        XCTAssertEqual(state([LaunchLoaded(label: "com.example.one", status: 78 << 8)])?.exit, .code(78))
        XCTAssertEqual(state([LaunchLoaded(label: "com.example.one", status: 9)])?.exit, .signal(9))
        XCTAssertEqual(state([])?.state, .notLoaded)
        XCTAssertEqual(state(nil)?.state, .notTold, "and not stopped")
        XCTAssertTrue(state(nil)?.exit == nil)
        XCTAssertTrue(LaunchLoaded(["PID": 4]) == nil, "no label")
        XCTAssertTrue(LaunchLoaded(["Label": "a", "PID": 0])?.pid == nil)

        let loose = [LaunchLoaded(label: "application.com.example.app.1.2", pid: 5), LaunchLoaded(label: "com.example.helper", pid: 6, isOnDemand: false),
                     LaunchLoaded(label: "com.apple.true", program: "/usr/libexec/true"), LaunchLoaded(label: "com.apple.false", program: "/Users/example/false"),
                     LaunchLoaded(label: "com.apple.silent"), LaunchLoaded(label: "com.apple.sly", program: "/usr/libexec/../../Users/example/sly"),
                     LaunchLoaded(label: "com.apple.shell", program: "/bin/sh")]
        let reading = LaunchJobReader.joined([], [.user: loose, .system: []], [:])
        XCTAssertEqual(reading.apps, 1)
        XCTAssertEqual(reading.jobs.map(\.isApple), [false, true, false, false, false, false], "a label alone proves nothing, nor does a shell")
        XCTAssertEqual(reading.jobs.map(\.start), [.always, .notTold, .notTold, .notTold, .notTold, .notTold])
    }

    func testOnlyWhatChangedIsReadAgain() async throws {
        let dir = tempDir(), own = dir.appendingPathComponent("own"), fake = Fake()
        try put(plist("com.example.one"), "com.example.one", in: own)
        fake.loaded[.user] = [LaunchLoaded(label: "com.example.one", pid: 7), LaunchLoaded(label: "com.example.loose", pid: 8)]
        let reader = LaunchJobReader(fake.source([LaunchFolder(own.path, .own)]))
        func read(_ isFull: Bool = false) async -> (files: Int, isSame: Bool, jobs: [LaunchJob]) {
            let answer = await reader.read(isFull: isFull)
            return (await reader.filesRead, answer.isSame, answer.reading.jobs)
        }
        var now = await read()
        XCTAssertTrue(now.files == 1 && !now.isSame && now.jobs.count == 2)
        now = await read()
        XCTAssertTrue(now.files == 1 && now.isSame, "nothing is read or shown again")
        XCTAssertEqual(fake.asked, 2, "launchctl is asked with the files only, once for each domain")
        now = await read(true)
        XCTAssertTrue(now.files == 2 && now.isSame)
        try put(plist("com.example.two"), "com.example.two", in: own)
        now = await read()
        XCTAssertTrue(now.files == 3 && now.jobs.count == 3, "the folder has another date")
        fake.loaded = [:]
        now = await read()
        XCTAssertEqual(now.jobs.map(\.state), [.notTold, .notTold, .notTold], "no answer ends no job")
        fake.loaded = [.user: [], .system: []]
        now = await read()
        XCTAssertEqual(now.jobs.map(\.state), [.notLoaded, .notLoaded])
    }

    func testAStuckCallIsGivenUpAndNotAskedAgain() async {
        let gate = DispatchSemaphore(value: 0), calls = LockedCount()
        let source = LaunchJobSource(folders: [], loaded: { domain in
            calls.up()
            if domain == .user { gate.wait() }
            return [LaunchLoaded(label: "com.example.\(domain)")]
        }, disabled: { _ in nil })
        let reader = LaunchJobReader(source, limit: .milliseconds(50))
        for _ in 0..<2 {
            let reading = await reader.read(isFull: false).reading
            XCTAssertEqual(reading.untold, [.user, .system])
            XCTAssertTrue(reading.isRefused)
        }
        for _ in 0..<400 where calls.count < 1 { try? await Task.sleep(for: .milliseconds(5)) }   // a busy Mac begins it late
        XCTAssertEqual(calls.count, 1, "one call is still out")
        gate.signal()
        for _ in 0..<400 where calls.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        gate.signal()               // for the call of the next reading
        var labels: [String] = []
        for _ in 0..<100 where labels.isEmpty { labels = await reader.read(isFull: false).reading.jobs.map(\.label); gate.signal() }
        XCTAssertEqual(labels, ["com.example.user", "com.example.system"], "and it is asked again once it is back")
    }

    func testTheWordsOfLaunchctl() {
        let text = "\n\tdisabled services = {\n\t\t\"com.example.a\" => enabled\n\t\t\"com.example.b\" => disabled\n\t\t\"com.example.c\" => true\n\t\t\"com.example.d\" => false\n\t\t\"odd\n\t}\n"
        XCTAssertEqual(LaunchJobSource.overrides(text), ["com.example.a": false, "com.example.b": true, "com.example.c": true, "com.example.d": false])
        XCTAssertTrue(LaunchJobSource.overrides("Could not find domain") == nil)
        XCTAssertEqual(LaunchJobSource.overrides("disabled services = {\n}"), [:])
    }

    /// The only row that asks macOS, and only of Apple's own folders. It prints counts, no label.
    func testApplesOwnFolders() async throws {
        let folders = LaunchFolder.usual(home: "/nowhere").filter(\.place.isApple)
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), reader = LaunchJobReader(LaunchJobSource(folders: folders, loaded: { LaunchJobSource.copyLoaded($0)?.filter { $0.label.hasPrefix("com.apple.") } }, disabled: { _ in nil }))
        let reading = await reader.read(isFull: true).reading, took = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6
        let running = reading.jobs.filter { if case .running = $0.state { true } else { false } }.count
        print("LAUNCH live: \(reading.jobs.count) jobs of Apple, \(running) running, \(reading.jobs.filter { $0.plist?.problem != nil }.count) with a problem, not told \(reading.untold.count), \(took) ms")
        guard !reading.jobs.isEmpty else { throw XCTSkip("this Mac tells none") }
        XCTAssertGreaterThan(reading.jobs.count, 100)
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func up() { lock.withLock { value += 1 } }
}
