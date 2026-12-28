import Darwin
import XCTest
@testable import StatsCore

/// #3149: launchctl as these rows have it: it keeps what it was given, and changes the made-up jobs as it is told to.
final class FakeLaunchctl: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = [], _held = false, _answer: (@Sendable ([String]) -> LaunchAnswer)?
    let feed: ServiceFeed
    init(_ feed: ServiceFeed) { self.feed = feed }

    /// Each with its path.
    var calls: [[String]] { lock.withLock { _calls } }
    var lines: [String] { calls.map { $0.dropFirst().joined(separator: " ").replacingOccurrences(of: feed.folders[0].path, with: "OWN") } }
    /// None ends while this is true.
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    /// In place of what it does itself.
    var answer: (@Sendable ([String]) -> LaunchAnswer)? { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }

    func run(_ argv: [String]) async -> LaunchAnswer {
        lock.withLock { _calls.append(argv) }
        while held { try? await Task.sleep(for: .milliseconds(2)) }
        if let answer { return answer(argv) }
        return obey(argv)
    }
    @discardableResult
    func obey(_ argv: [String]) -> LaunchAnswer {
        let verb = argv.dropFirst().first ?? "", last = argv.last ?? ""
        let label = verb == "bootstrap" ? ((last as NSString).lastPathComponent as NSString).deletingPathExtension : (last as NSString).lastPathComponent
        var jobs = feed.loaded[.user] ?? []
        let place = jobs.firstIndex { $0.label == label }
        switch verb {
        case "bootstrap": jobs.append(LaunchLoaded(label: label, status: 0))
        case "kickstart": if let place, jobs[place].pid == nil || argv.contains("-k") { jobs[place].pid = (jobs[place].pid ?? 900) + 1 }
        case "kill": if let place { jobs[place].pid = nil }
        case "bootout": if let place { jobs.remove(at: place) }
        case "enable": feed.disabled[.user]?[label] = false
        case "disable": feed.disabled[.user]?[label] = true
        default: return LaunchAnswer(status: 64, text: "unknown")
        }
        feed.loaded[.user] = jobs
        return LaunchAnswer(status: 0)
    }
}

/// #3149: what is given to launchctl, and what never is. Its caller is made up; no row starts a program.
final class LaunchJobsDoerTests: XCTestCase {
    private struct Rig {
        let feed: ServiceFeed, launchctl: FakeLaunchctl, reader: LaunchJobReader, doer: LaunchDoer
        func job(_ label: String) async -> LaunchJob? { await reader.read(isFull: true).reading.jobs.first { $0.label == label } }
    }
    private func rig(limit: Duration = .seconds(5), refusal: @escaping @Sendable (LaunchAction, LaunchJob) -> String? = { _, _ in nil }) throws -> Rig {
        let feed = ServiceFeed(tempDir("3149")), launchctl = FakeLaunchctl(feed), reader = LaunchJobReader(feed.source)
        try feed.put("com.example.backup", .own)
        try feed.put("com.example.kept", .agents, ["KeepAlive": true])
        try feed.put("com.example.fresh", .own)
        try feed.put("com.example.login", .own, ["RunAtLoad": true])
        try feed.put("com.example.off", .own, ["Disabled": true])
        try feed.put("com.example.daemon", .daemons)
        feed.loaded = [.user: [LaunchLoaded(label: "com.example.backup", pid: 41, status: 0), LaunchLoaded(label: "com.example.kept", pid: 42), LaunchLoaded(label: "com.example.loose", pid: 43, isOnDemand: false)],
                       .system: [LaunchLoaded(label: "com.example.daemon", pid: 44)]]
        return Rig(feed: feed, launchctl: launchctl, reader: reader, doer: LaunchDoer(reader: reader, uid: 501, limit: limit, pause: { _ in }, refusal: refusal, run: { await launchctl.run($0) }))
    }

    func testTheExactArgumentsOfEachActionAndState() async throws {
        let cases: [(LaunchAction, String, [String])] = [
            (.stop, "com.example.backup", ["kill SIGTERM gui/501/com.example.backup"]),
            (.stop, "com.example.kept", ["bootout gui/501/com.example.kept"]),
            (.stop, "com.example.loose", ["bootout gui/501/com.example.loose"]),
            (.restart, "com.example.backup", ["kickstart -k gui/501/com.example.backup"]),
            (.enable, "com.example.off", ["enable gui/501/com.example.off"]),
            (.disable, "com.example.backup", ["disable gui/501/com.example.backup"]),
            (.disable, "com.example.loose", ["disable gui/501/com.example.loose"]),
            (.start, "com.example.fresh", ["bootstrap gui/501 OWN/com.example.fresh.plist", "kickstart gui/501/com.example.fresh"])]
        for (action, label, wanted) in cases {
            let rig = try rig(), found = await rig.job(label), job = try XCTUnwrap(found, label)
            let sent = await rig.doer.send(action, job)
            XCTAssertEqual(sent, .accepted, "\(action) \(label)")
            XCTAssertEqual(rig.launchctl.lines, wanted, "\(action) \(label)")
            XCTAssertTrue(rig.launchctl.calls.allSatisfy { $0.first == "/bin/launchctl" })
            let now = await rig.doer.look(action, job)
            XCTAssertTrue(now.map { LaunchDoer.isReached(action, job, $0) } == true, "\(action) \(label)")
        }
        // Loaded and not running.
        let rig = try rig()
        rig.feed.loaded[.user] = [LaunchLoaded(label: "com.example.backup", status: 0)]
        let stopped = await rig.job("com.example.backup"), one = try XCTUnwrap(stopped)
        _ = await rig.doer.send(.start, one)
        XCTAssertEqual(rig.launchctl.lines, ["kickstart gui/501/com.example.backup"])
        // It starts by itself once it is loaded: no second start.
        let login = await rig.job("com.example.login"), two = try XCTUnwrap(login)
        rig.launchctl.answer = { argv in
            rig.feed.loaded[.user]?.append(LaunchLoaded(label: "com.example.login", pid: 77))
            return LaunchAnswer(status: 0)
        }
        _ = await rig.doer.send(.start, two)
        XCTAssertEqual(rig.launchctl.lines.dropFirst(), ["bootstrap gui/501 OWN/com.example.login.plist"])
    }

    func testOnlyPlainLabelsGoThrough() async throws {
        let odd = ["com example", "a/b", "../x", "..", "-k", "", "a\nb", "a;b", "\u{43f}\u{440}\u{438}\u{43c}\u{435}\u{440}", String(repeating: "a", count: 1_000)]
        for label in odd { XCTAssertFalse(LaunchDoer.isPlain(label), label.prefix(20).description) }
        for label in ["com.example.a-b_C9", "a", String(repeating: "a", count: 255)] { XCTAssertTrue(LaunchDoer.isPlain(label)) }
        let rig = try rig()
        rig.feed.loaded[.user] = odd.filter { !$0.isEmpty }.map { LaunchLoaded(label: $0, pid: 50) }
        let jobs = await rig.reader.read(isFull: true).reading.jobs.filter { $0.pid == 50 }
        XCTAssertEqual(jobs.count, odd.count - 1)
        for job in jobs {
            for action in LaunchAction.allCases {
                guard case .refused(let why) = await rig.doer.send(action, job) else { XCTFail("sent"); continue }
                XCTAssertTrue(why.contains("label"), why)
            }
        }
        XCTAssertEqual(rig.launchctl.calls.count, 0)
    }

    func testOnlyThePersonsOwnDomainAndWhatTheRulesLetThrough() async throws {
        let rig = try rig { action, job in job.label == "com.example.kept" && action != .start ? "it is a part of Prosper" : nil }
        for (label, words) in [("com.example.daemon", "whole Mac"), ("com.example.kept", "part of Prosper")] {
            let found = await rig.job(label), job = try XCTUnwrap(found)
            for action in LaunchAction.allCases where action != .start || label.hasSuffix("daemon") {
                guard case .refused(let why) = await rig.doer.send(action, job) else { XCTFail("sent"); continue }
                XCTAssertTrue(why.contains(words), why)
            }
        }
        // What makes no sense, by what it is now.
        for (action, label) in [(LaunchAction.start, "com.example.backup"), (.start, "com.example.off"), (.stop, "com.example.fresh"), (.restart, "com.example.fresh"), (.enable, "com.example.backup"), (.disable, "com.example.off")] {
            let found = await rig.job(label), job = try XCTUnwrap(found)
            guard case .refused = await rig.doer.send(action, job) else { XCTFail("\(action) \(label)"); continue }
        }
        XCTAssertEqual(rig.launchctl.calls.count, 0)
    }

    func testWhatChangedSinceTheMenuIsLeftAlone() async throws {
        let rig = try rig(), found = await rig.job("com.example.backup"), running = try XCTUnwrap(found)
        rig.feed.loaded[.user]?[0].pid = 1_041
        for action in [LaunchAction.stop, .restart, .disable] {
            let sent = await rig.doer.send(action, running)
            XCTAssertEqual(sent, .refused(LaunchDoer.changed), "\(action): the number belongs to another program")
        }
        rig.feed.loaded[.user] = nil
        let untold = await rig.doer.send(.stop, running)
        XCTAssertEqual(untold, .refused(LaunchDoer.untold))
        rig.feed.loaded[.user] = []

        let path = rig.feed.folders[0].path + "/com.example.fresh.plist", files = FileManager.default
        let other = await rig.job("com.example.fresh"), fresh = try XCTUnwrap(other)
        try rig.feed.put("com.example.fresh", .own, ["ProgramArguments": ["/bin/other"]])
        var sent = await rig.doer.send(.start, fresh)
        XCTAssertEqual(sent, .refused(LaunchDoer.changed), "another program under the same name")
        try files.moveItem(atPath: path, toPath: path + ".old")
        try files.createSymbolicLink(atPath: path, withDestinationPath: path + ".old")
        sent = await rig.doer.send(.start, fresh)
        XCTAssertEqual(sent, .refused(LaunchDoer.changed), "a link now")
        try files.removeItem(atPath: path)
        sent = await rig.doer.send(.start, fresh)
        XCTAssertEqual(sent, .refused(LaunchDoer.changed), "gone")
        XCTAssertEqual(rig.launchctl.calls.count, 0)
    }

    func testThePathIsAPlainFileInAKnownFolder() throws {
        let dir = tempDir(), files = FileManager.default, own = [LaunchFolder(dir.path, .own)]
        try Data("x".utf8).write(to: dir.appendingPathComponent("a.plist"))
        try files.createSymbolicLink(atPath: dir.path + "/link.plist", withDestinationPath: dir.path + "/a.plist")
        try files.createDirectory(atPath: dir.path + "/folder.plist", withIntermediateDirectories: true)
        func isUsable(_ path: String, _ place: LaunchFolder.Place = .own, _ folders: [LaunchFolder]? = nil) -> Bool { LaunchDoer.isUsable(LaunchPlist(path: path, place: place), in: folders ?? own) }
        XCTAssertTrue(isUsable(dir.path + "/a.plist"))
        for name in ["link.plist", "folder.plist", "gone.plist", "../\(dir.lastPathComponent)/a.plist", "./a.plist"] { XCTAssertFalse(isUsable(dir.path + "/" + name), name) }
        XCTAssertFalse(isUsable("/tmp/a.plist"))
        XCTAssertFalse(isUsable(dir.path + "/a.plist", .daemons, [LaunchFolder(dir.path, .daemons)]), "a folder of the whole Mac")
    }

    func testAStuckLaunchctlAndTwoActionsAtOnce() async throws {
        let rig = try rig(limit: .milliseconds(60)), a = await rig.job("com.example.backup"), b = await rig.job("com.example.kept")
        let one = try XCTUnwrap(a), two = try XCTUnwrap(b)
        rig.launchctl.held = true
        let sent = await rig.doer.send(.stop, one)
        XCTAssertEqual(sent, .late)
        guard case .refused = await rig.doer.send(.stop, two) else { return XCTFail("a second one beside it") }
        XCTAssertEqual(rig.launchctl.calls.count, 1)
        rig.launchctl.held = false
        var again = LaunchSent.late
        for _ in 0..<400 {
            again = await rig.doer.send(.stop, two)
            if again == .accepted { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(again, .accepted, "it came back")

        let slow = try self.rig(), c = await slow.job("com.example.backup"), three = try XCTUnwrap(c)
        slow.launchctl.held = true
        async let first = slow.doer.send(.stop, three)
        for _ in 0..<400 where slow.launchctl.calls.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        guard case .refused = await slow.doer.send(.restart, three) else { return XCTFail("two at once") }
        slow.launchctl.held = false
        let end = await first
        XCTAssertEqual(end, .accepted)
        XCTAssertEqual(slow.launchctl.calls.count, 1)
    }

    func testWhatLaunchctlSays() {
        func sent(_ status: Int32?, _ text: String = "") -> LaunchSent { LaunchDoer.sent(LaunchAnswer(status: status, text: text)) }
        XCTAssertEqual([sent(0), sent(36), sent(150), sent(nil)], [.accepted, .accepted, .forbidden, .failed("launchctl did not start")])
        XCTAssertEqual(sent(1, "Operation not permitted while System Integrity Protection is engaged"), .forbidden)
        XCTAssertEqual(sent(113, "\n  \nCould not find service\nmore"), .failed("Could not find service"))
        XCTAssertEqual(sent(5), .failed("error 5"))
        XCTAssertEqual(sent(5, String(repeating: "x", count: 10 << 20)), .failed(String(repeating: "x", count: LaunchDoer.longestLine)))
        XCTAssertEqual(LaunchDoer.sent(LaunchAnswer(status: 0, isLate: true)), .late)
    }

    /// r2: launchctl refused or late: the last answer stays, with its time.
    func testTheLastWordOnDisabledIsKept() async throws {
        let rig = try rig()
        rig.feed.disabled[.user] = ["com.example.backup": true]
        var job = await rig.job("com.example.backup")
        XCTAssertTrue(job?.isDisabled == true && job?.disabledRead == nil)
        rig.feed.disabled[.user] = nil
        job = await rig.job("com.example.backup")
        XCTAssertTrue(job?.isDisabled == true && job?.disabledRead != nil, "kept, and dated")
        let now = try await rig.reader.now(XCTUnwrap(job), withDisabled: true)
        XCTAssertTrue(now != nil && now?.isDisabled == nil, "an outcome is never told from an old answer")
        rig.feed.disabled[.user] = [:]
        job = await rig.job("com.example.backup")
        XCTAssertTrue(job?.isDisabled == false && job?.disabledRead == nil)
        let never = LaunchJobReader(LaunchJobSource(folders: rig.feed.folders, loaded: { _ in [] }, disabled: { _ in nil }))
        let first = await never.read(isFull: true).reading.jobs.first { $0.label == "com.example.backup" }
        XCTAssertTrue(first != nil && first?.isDisabled == nil && first?.disabledRead == nil, "never told")
    }
}
