import AppKit
import ProsperControl
import XCTest
import os
@testable import ProsperApp
@testable import StatsCore

/// #3647: an agent asks to start, stop, restart, enable or disable a background job. Made-up jobs, a made-up launchctl, and no
/// program is started.
@MainActor final class ControlJobActsTests: XCTestCase {
    private static let secret = "made-up-secret"
    private let mac = ControlMadeUpPrograms(), inspector = OSAllocatedUnfairLock(initialState: true)
    private var feed: ServiceFeed!, launchctl: FakeLaunchctl!
    private var now = 1_000.0, isAllowed = true, isAway = false, isHere = true, shown = 0
    private var undo: () -> Void = {}
    private let yes: (PersonAskPanel) -> Void = { $0.onAnswer(true) }
    private var desk: PersonAskDesk { ControlProcessActs.desk }

    override func setUp() async throws {
        _ = ThemeStore.shared
        let reads = (ControlProcesses.isOn, ControlProcesses.reader, ControlProcesses.macTools, ControlProcesses.tools, ControlProcesses.fileTime)
        let acts = (ControlProcessActs.desk, ControlProcessActs.isAllowed), own = (ControlJobActs.rules, ControlJobActs.doer, ControlJobActs.pause)
        undo = {
            (ControlProcesses.isOn, ControlProcesses.reader, ControlProcesses.macTools, ControlProcesses.tools, ControlProcesses.fileTime) = reads
            (ControlProcessActs.desk, ControlProcessActs.isAllowed) = acts
            (ControlJobActs.rules, ControlJobActs.doer, ControlJobActs.pause) = own
        }
        let feed = ServiceFeed(tempDir("3647")), launchctl = FakeLaunchctl(feed), mac = mac, desk = PersonAskDesk()
        (self.feed, self.launchctl) = (feed, launchctl)
        try feed.put("com.example.idle", .own, ["ProgramArguments": ["/bin/ls", "--key=\(Self.secret)"], "EnvironmentVariables": ["TOKEN": Self.secret]])
        try feed.put("com.example.busy", .own, ["ProgramArguments": ["/bin/ls", Self.secret], "EnvironmentVariables": ["TOKEN": Self.secret]])
        try feed.put("com.example.off", .own)
        feed.loaded = [.user: [LaunchLoaded(label: "com.example.idle", status: 0), LaunchLoaded(label: "com.example.busy", pid: 41, status: 0), LaunchLoaded(label: "com.example.off", status: 0)], .system: []]
        feed.disabled = [.user: ["com.example.off": true], .system: [:]]
        mac.add(41, "ls", path: "/bin/ls")

        ControlProcesses.isOn = { [inspector] in inspector.withLock { $0 } }
        ControlProcesses.reader = .init(table: { ProcessTable(source: mac.source) }, pause: {}, sessions: mac.sessions)
        ControlProcesses.macTools.jobs = { LaunchJobReader(feed.source) }
        ControlProcesses.tools.file = { $0.hasPrefix("/no/such/") ? .not(.missing) : .given(path: $0, ProcessSignatureDetails(.apple)) }
        ControlProcesses.fileTime = .seconds(60)
        ControlProcessActs.desk = desk
        ControlProcessActs.isAllowed = { [unowned self] in isAllowed }
        let open = ServiceGuard(end: { _ in nil }, suspend: { _ in nil })
        ControlJobActs.rules = open
        ControlJobActs.doer = { LaunchDoer(reader: $0, uid: 501, pause: { _ in }, refusal: { open.refusal($0, $1) }, run: { await launchctl.run($0) }) }
        ControlJobActs.pause = { _ in try await Task.sleep(for: .milliseconds(1)) }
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

    private func registry() -> ControlRegistry {
        var r = ControlRegistry()
        r.process = .init(pid: 30, token: Data())
        (r.from, r.fromMaster) = ("api", .init(pid: 20, start: 1))
        return r
    }
    private func until(_ what: String, line: UInt = #line, _ holds: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(60)
        while !holds() {
            guard ContinuousClock.now < end else { return XCTFail(what, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    /// What the command answered: "outcome: seen", or "error: …". `answer` is given when the question stands.
    private func run(_ action: String, _ label: String, answer: ((PersonAskPanel) -> Void)? = nil, line: UInt = #line) async -> String {
        let registry = registry(), before = shown
        var said: String?
        let task = Task {
            do {
                guard case .object(let told) = try await ControlJobActs.run(registry, ["label": .string(label), "action": .string(action)]),
                      case .string(let outcome)? = told["outcome"], case .string(let seen)? = told["seen"] else { said = "no answer"; return }
                XCTAssertEqual(told["done"], .bool(outcome == "done"), line: line)
                XCTAssertEqual(told["label"], .string(label), line: line)
                XCTAssertEqual(Set(told.keys), ["label", "done", "outcome", "seen"], line: line)
                said = "\(outcome): \(seen)"
            } catch { said = "error: \((error as? ControlError)?.message ?? "\(error)")" }
        }
        await until("a question or an answer", line: line) { said != nil || desk.panel != nil }
        if let panel = desk.panel {
            XCTAssertFalse(panel.spoken.contains(Self.secret), "no argument and no variable in the question", line: line)
            now += 0.5
            desk.look()
            if let answer { answer(panel) } else { panel.onAnswer(false) }
        }
        XCTAssertEqual(shown - before, answer == nil ? 0 : 1, "asked: \(said ?? "")", line: line)
        await task.value
        XCTAssertFalse(said?.contains(Self.secret) == true, "no argument and no variable in the reply", line: line)
        return said ?? ""
    }

    func testEachActAfterAYes() async throws {
        for (action, label, done, line) in [
            ("start", "com.example.idle", "started", "kickstart gui/501/com.example.idle"), ("restart", "com.example.busy", "restarted", "kickstart -k gui/501/com.example.busy"),
            ("stop", "com.example.busy", "stopped", "kill SIGTERM gui/501/com.example.busy"), ("disable", "com.example.idle", "disabled", "disable gui/501/com.example.idle"),
            ("enable", "com.example.off", "enabled", "enable gui/501/com.example.off"),
        ] {
            let before = launchctl.lines.count, said = await run(action, label, answer: yes)
            XCTAssertEqual(said, "done: \(label) was \(done)")
            XCTAssertEqual(Array(launchctl.lines.dropFirst(before)), [line], "once, and nothing else")
        }
    }

    /// Not loaded: its own file, as it was found in the usual folder, and never one that the caller names.
    func testAJobThatIsNotLoadedIsStartedFromItsOwnFile() async throws {
        feed.loaded[.user]?.removeAll { $0.label == "com.example.idle" }
        let named = await run("start", try XCTUnwrap(feed.folders.first).path + "/com.example.idle.plist")
        XCTAssertEqual(named, "error: no job has this label: ask jobs.list")
        var facts: [String] = []
        let said = await run("start", "com.example.idle") { facts = $0.ask.facts; $0.onAnswer(true) }
        XCTAssertEqual(facts.filter { $0.hasPrefix("macOS has not loaded it. Start loads its file") }.count, 1, "\(facts)")
        XCTAssertEqual(said, "done: com.example.idle was started")
        XCTAssertEqual(launchctl.lines, ["bootstrap gui/501 OWN/com.example.idle.plist", "kickstart gui/501/com.example.idle"])
    }

    func testTheWordsOfTheQuestion() async throws {
        let file = try XCTUnwrap(feed.folders.first).path
        for (action, label, button, warning) in [
            ("start", "com.example.idle", "Start", "Run it now."), ("stop", "com.example.busy", "Stop", "It is asked to end. macOS may start it again when something needs it."),
            ("restart", "com.example.busy", "Restart", "It ends at once and is started again. What it is doing now is lost."),
            ("disable", "com.example.busy", "Disable", "macOS does not start it at login any more, until you enable it. What runs now goes on running."),
            ("enable", "com.example.off", "Enable", "Let macOS start it again, at login or when it is needed."),
        ] {
            _ = await run(action, label) { [unowned self] panel in
                XCTAssertEqual(panel.texts.first?.stringValue, "“api” wants to \(action) “\(label)”")
                XCTAssertEqual([panel.yes.title, panel.ask.warning, panel.ask.place], [button, warning, "\(file)/\(label).plist"])
                XCTAssertEqual(panel.ask.facts.first, "It runs “/bin/ls”.")
                XCTAssertEqual(panel.ask.facts.contains { $0.contains("arguments") }, label != "com.example.off", "that there are some is said")
                XCTAssertFalse(panel.ask.facts.contains { $0.contains("has not loaded it") }, "a loaded job")
                now += 1_000        // nobody: denials that are so far apart do not count together
                desk.look()
            }
        }
        XCTAssertEqual(launchctl.lines, [])
    }

    /// What stands where the path belongs can be a whole command line.
    func testAProgramThatIsNotThereIsNotTold() async throws {
        try feed.put("com.example.wrong", .own, ["ProgramArguments": ["/no/such/tool \(Self.secret)"]])
        var facts: [String] = []
        let said = await run("disable", "com.example.wrong") { facts = $0.ask.facts; $0.onAnswer(false) }
        XCTAssertTrue(said.hasPrefix("denied"), said)
        XCTAssertEqual(facts.first, "What it runs is not known: the file that it names is not there.")
    }

    func testNoAndNobodyAndBothCountWithTheOtherQuestions() async throws {
        var said = await run("start", "com.example.idle") { $0.onAnswer(false) }
        XCTAssertEqual(said, "denied: the question was denied: nothing was done")
        // The second one is of procs.end, in the same window.
        let other = Task { await desk.ask(PersonAsk(wants: "wants to end", subject: "notes", facts: [], warning: "", yes: "End"), from: .session(name: "api", dch: nil, .init(pid: 20, start: 1))) }
        await until("the other question") { desk.panel != nil }
        now += 60
        desk.look()
        let answer = await other.value
        XCTAssertEqual(answer, .unanswered)
        said = await run("start", "com.example.idle")
        XCTAssertEqual(said, "error: \(PersonAsk.Why.worn.error.message)")
        now += 601
        said = await run("start", "com.example.idle") { [unowned self] _ in now += 60; desk.look() }
        XCTAssertEqual(said, "unanswered: nobody answered within 60 seconds: nothing was done")
        XCTAssertEqual(launchctl.lines, [])
    }

    func testEachRefusalComesBeforeTheQuestion() async throws {
        try feed.put("com.example.daemon", .daemons)
        try feed.put("com.apple.made-up", .appleAgents)
        try feed.put("com.apple.pretended", .own)
        try feed.put("eu.illegible.prosper.extensions", .own)
        try feed.put("com.example.sessions", .own, ["ProgramArguments": ["/opt/example/dch"]])
        try feed.put("com.example.host", .own)
        try feed.put("com.example.twice", .own)
        try feed.put("com.example.twice", .agents)
        feed.loaded[.user]?.append(LaunchLoaded(label: "com.example.host", pid: 50))
        mac.add(50, "host")
        mac.add(51, parent: 50, "zsh")
        mac.master(52, parent: 51, "api")
        for (label, why) in [("com.example.daemon", "it is a job of the whole Mac, which only an administrator may change"), ("com.apple.made-up", "it is part of macOS"), ("com.apple.pretended", "it is part of macOS"),
                             ("eu.illegible.prosper.extensions", "it is a part of Prosper"), ("com.example.sessions", "Prosper's sessions run in it")] {
            for action in LaunchAction.allCases.map(ControlJobActs.word) {
                let said = await run(action, label)
                XCTAssertEqual(said, "error: \(label) was left alone: \(why)", action)
            }
        }
        for action in ["stop", "restart", "disable"] {
            let said = await run(action, "com.example.host")
            XCTAssertEqual(said, "error: com.example.host was left alone: Prosper's sessions run in it", "known by what runs below it")
        }
        let twice = await run("start", "com.example.twice")
        XCTAssertTrue(twice.hasPrefix("error: 2 jobs have this label"), twice)
        for folder in feed.folders.prefix(2) { XCTAssertTrue(twice.contains("\(folder.path)/com.example.twice.plist"), twice) }
        for (action, label, why) in [("start", "com.example.busy", "it runs already"), ("stop", "com.example.idle", "it does not run"), ("enable", "com.example.idle", "it is enabled already"),
                                     ("disable", "com.example.off", "it is disabled already"), ("start", "com.example.off", "it is disabled. Enable it first")] {
            let said = await run(action, label)
            XCTAssertEqual(said, "error: \(label) was left alone: \(why)")
        }
        let none = await run("start", "com.example.none"), unknown = await run("load", "com.example.idle")
        XCTAssertEqual(none, "error: no job has this label: ask jobs.list")
        XCTAssertEqual(unknown, "error: argument 'action' must be one of start, stop, restart, enable, disable")
        XCTAssertEqual(launchctl.lines, [])
    }

    func testItChangedWhileTheQuestionStood() async throws {
        let feed = try XCTUnwrap(feed), changed = "changed: the file or the program of com.example.idle changed while the question stood: nothing was done"
        func put(_ label: String, _ place: LaunchFolder.Place, _ arguments: [String]) { XCTAssertNoThrow(try feed.put(label, place, ["ProgramArguments": arguments])) }
        var said = await run("start", "com.example.idle") { put("com.example.idle", .own, ["/bin/cat"]); $0.onAnswer(true) }
        XCTAssertEqual(said, changed)
        said = await run("start", "com.example.idle") { put("com.example.idle", .own, ["/bin/cat", "other"]); $0.onAnswer(true) }
        XCTAssertEqual(said, changed, "the same program with other arguments")
        said = await run("start", "com.example.idle") { put("com.example.idle", .agents, ["/bin/cat"]); $0.onAnswer(true) }
        XCTAssertEqual(said, changed, "a second file with the label")
        said = await run("disable", "com.example.busy") {
            try? FileManager.default.removeItem(atPath: feed.folders[0].path + "/com.example.busy.plist")
            feed.loaded[.user]?.removeAll { $0.label == "com.example.busy" }
            $0.onAnswer(true)
        }
        XCTAssertEqual(said, "gone: com.example.busy was not there any more: nothing was done")
        feed.loaded[.user]?.append(LaunchLoaded(label: "com.example.loose", pid: 60, program: "/bin/ls"))
        mac.add(60, "ls", path: "/bin/ls")
        var facts: [String] = []
        said = await run("stop", "com.example.loose") { [mac] in
            facts = $0.ask.facts
            mac.master(61, parent: 60, "api")
            $0.onAnswer(true)
        }
        XCTAssertEqual(said, "error: com.example.loose was left alone: Prosper's sessions run in it", "it began to hold one meanwhile")
        XCTAssertEqual(facts, ["It runs “/bin/ls”.", "It has no file in the usual folders: an app or macOS has registered it."])
        said = await run("enable", "com.example.off") { feed.disabled[.user] = [:]; $0.onAnswer(true) }
        XCTAssertEqual(said, "error: com.example.off was left alone: it is enabled already")
        XCTAssertEqual(launchctl.lines, [])
    }

    func testASwitchGoesOffWhileTheQuestionStands() async throws {
        var said = await run("start", "com.example.idle") { [unowned self] in isAllowed = false; $0.onAnswer(true) }
        XCTAssertEqual(said, "error: \(ControlChanges.offError)")
        said = await run("start", "com.example.idle")
        XCTAssertEqual(said, "error: \(ControlChanges.offError)")
        isAllowed = true
        said = await run("start", "com.example.idle") { [unowned self] in inspector.withLock { $0 = false }; $0.onAnswer(true) }
        XCTAssertEqual(said, "error: \(ControlProcesses.off)")
        said = await run("start", "com.example.idle")
        XCTAssertEqual(said, "error: \(ControlProcesses.off)")
        XCTAssertEqual(launchctl.lines, [])
    }

    func testFarAndLocked() async throws {
        isHere = false
        var said = await run("start", "com.example.idle")
        XCTAssertEqual(said, "error: \(PersonAsk.Why.elsewhere.error.message)")
        XCTAssertEqual(feed.asked, 0, "no job is looked at for it")
        (isHere, isAway) = (true, true)
        said = await run("start", "com.example.idle")
        XCTAssertEqual(said, "error: \(PersonAsk.Why.away.error.message)")
        XCTAssertEqual(launchctl.lines, [])
    }

    func testWhatMacOSDidNotDoIsSaid() async throws {
        launchctl.answer = { _ in LaunchAnswer(status: 0) }
        var said = await run("stop", "com.example.busy", answer: yes)
        XCTAssertEqual(said, "unchanged: com.example.busy: macOS said yes, but it still runs")
        launchctl.answer = { _ in LaunchAnswer(status: 150) }
        said = await run("disable", "com.example.busy", answer: yes)
        XCTAssertEqual(said, "unchanged: com.example.busy was not disabled: macOS does not allow it")
        // What the doer itself refuses, right before launchctl.
        let launchctl = try XCTUnwrap(launchctl), before = launchctl.lines
        ControlJobActs.doer = { LaunchDoer(reader: $0, uid: 501, refusal: { _, _ in "a made-up rule" }, run: { await launchctl.run($0) }) }
        said = await run("disable", "com.example.busy", answer: yes)
        XCTAssertEqual(said, "refused: com.example.busy was left alone: a made-up rule")
        XCTAssertEqual(launchctl.lines, before)
    }

    /// Its caller hangs up while launchctl is at work: the answer comes, and launchctl is not ended.
    func testTheCallerGoesMeanwhile() async throws {
        let launchctl = try XCTUnwrap(launchctl), registry = registry()
        launchctl.held = true
        defer { launchctl.held = false }
        let task = Task { try await ControlJobActs.run(registry, ["label": .string("com.example.idle"), "action": .string("disable")]) }
        await until("the question") { desk.panel != nil }
        now += 0.5
        desk.look()
        desk.panel?.onAnswer(true)
        await until("launchctl") { !launchctl.lines.isEmpty }
        task.cancel()
        guard case .object(let told) = try await task.value else { return XCTFail("no answer") }
        XCTAssertEqual([told["outcome"], told["done"]], [.string("unchanged"), .bool(false)])
        launchctl.held = false
        let feed = try XCTUnwrap(feed)
        await until("it went on") { feed.disabled[.user]?["com.example.idle"] == true }
        XCTAssertEqual(launchctl.lines, ["disable gui/501/com.example.idle"])
    }

    func testTheCommand() async throws {
        let command = try XCTUnwrap(ControlRegistry.standard().commands["jobs.control"])
        XCTAssertTrue(command.mutates && command.endsWithCaller && command.namesCaller)
        XCTAssertEqual(command.args["action"]?.allowed, ["start", "stop", "restart", "enable", "disable"])
        XCTAssertThrowsError(try command.validate(["label": .string("a"), "action": .string("load")]))
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp").standardized
        let text = try String(contentsOf: app.appendingPathComponent("Control/ControlJobActs.swift"), encoding: .utf8).lowercased()
        for word in ["helper", "xpc", "privileged", "authorization", "/launchctl", "processrun", "write(to"] { XCTAssertFalse(text.contains(word), word) }
    }
}
