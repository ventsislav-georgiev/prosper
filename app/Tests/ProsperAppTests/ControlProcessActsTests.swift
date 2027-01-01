import AppKit
import ProsperControl
import XCTest
import os
@testable import ProsperApp
@testable import StatsCore

/// #3632: an agent asks to end, pause, resume or slow down a program. Made-up programs; the one real child is the row's own.
@MainActor final class ControlProcessActsTests: XCTestCase {
    private let mac = ControlMadeUpPrograms()
    private var fake = FakeSignals([]), now = 1_000.0, isAllowed = true, isAway = false, isHere = true
    private let inspector = OSAllocatedUnfairLock(initialState: true)
    private var onPause: () -> Void = {}, shown = 0
    private var undo: () -> Void = {}
    private var desk: PersonAskDesk { ControlProcessActs.desk }

    @MainActor private final class Step {
        private unowned let row: ControlProcessActsTests
        init(_ row: ControlProcessActsTests) { self.row = row }
        func run() { row.onPause() }
    }

    override func setUp() async throws {
        _ = ThemeStore.shared
        let processes = (ControlProcesses.isOn, ControlProcesses.reader)
        let acts = (ControlProcessActs.desk, ControlProcessActs.signals, ControlProcessActs.isAllowed, ControlProcessActs.pause)
        undo = {
            (ControlProcesses.isOn, ControlProcesses.reader) = processes
            (ControlProcessActs.desk, ControlProcessActs.signals, ControlProcessActs.isAllowed, ControlProcessActs.pause) = acts
        }
        mac.add(11, "notes")
        let mac = mac, desk = PersonAskDesk()
        fake = FakeSignals(mac.rows)
        ControlProcesses.isOn = { [inspector] in inspector.withLock { $0 } }
        ControlProcesses.reader = .init(table: { ProcessTable(source: mac.source) }, pause: {}, sessions: mac.sessions)
        ControlProcessActs.desk = desk
        ControlProcessActs.signals = { [unowned self] in fake.signals }
        ControlProcessActs.isAllowed = { [unowned self] in isAllowed }
        ControlProcessActs.pause = { [step = Step(self)] _ in await step.run() }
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

    private func registry(_ name: String? = "api", sender: String? = nil) -> ControlRegistry {
        var r = ControlRegistry()
        r.process = .init(pid: 30, token: Data())
        r.sender = sender
        if let name { (r.from, r.fromMaster) = (name, .init(pid: 20, start: 1)) }
        return r
    }
    /// As the next list has it.
    private func list(_ pid: Int32, as state: ProcessState) {
        mac.change(pid) {
            let old = $0.record
            $0.record = ProcessRecord(id: old.id, parentPID: old.parentPID, userID: old.userID, state: state, nice: old.nice, shortName: old.shortName)
        }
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
    /// What the command answered: "outcome: seen", or "error: …". `answer` is given when the question stands.
    private func run(_ action: ProcessAction, _ args: [String: ControlJSON]? = nil, _ registry: ControlRegistry? = nil, answer: ((PersonAskPanel) -> Void)? = nil, line: UInt = #line) async throws -> String {
        let args = try args ?? self.args(), registry = registry ?? self.registry(), before = shown
        var said: String?
        let task = Task {
            do {
                guard case .object(let told) = try await ControlProcessActs.run(action, registry, args), case .string(let outcome)? = told["outcome"], case .string(let seen)? = told["seen"] else { said = "no answer"; return }
                XCTAssertEqual(told["done"], .bool(outcome == "done"), line: line)
                XCTAssertEqual(Set(told.keys), ["pid", "started", "done", "outcome", "seen"], line: line)
                said = "\(outcome): \(seen)"
            } catch { said = "error: \((error as? ControlError)?.message ?? "\(error)")" }
        }
        await until("a question or an answer", line: line) { said != nil || desk.panel != nil }
        if let panel = desk.panel {
            now += 0.5
            desk.look()
            if let answer { answer(panel) } else { panel.onAnswer(false) }
        }
        XCTAssertEqual(shown - before, answer == nil ? 0 : 1, "asked", line: line)
        await task.value
        return said ?? ""
    }
    private let yes: (PersonAskPanel) -> Void = { $0.onAnswer(true) }

    /// Started through a shell, so the agent is not directly below dch: the question says whose work it is.
    func testTheQuestionNamesTheSessionItRunsIn() async throws {
        mac.master(40, "api")
        mac.add(41, parent: 40, "zsh")
        mac.add(42, parent: 41, "claude")
        mac.master(50, "else", in: "/elsewhere")
        mac.add(51, parent: 50, "zsh")
        mac.add(52, parent: 51, "claude")
        fake = FakeSignals(mac.rows)
        for (pid, fact) in [(42, "It runs in the session “api”."), (52, "It runs in an agent session."), (11, nil)] as [(Int32, String?)] {
            var facts: [String] = [], r = registry("worker")
            r.sessionFolders = { [ControlMadeUpPrograms.folder] }
            let said = try await run(.end, args(pid), r) { facts = $0.ask.facts; $0.onAnswer(true) }
            XCTAssertFalse(said.hasPrefix("error"), said)
            XCTAssertEqual(Array(facts.dropFirst()), [fact].compactMap { $0 }, "\(pid)")
        }
    }

    func testEachActAfterAYes() async throws {
        onPause = { [unowned self] in fake.end(11) }
        var said = try await run(.end, answer: yes)
        XCTAssertEqual(said, "done: notes (11) has ended")
        XCTAssertEqual(fake.sent, ["11 TERM"])
        onPause = {}
        fake = FakeSignals(mac.rows)
        said = try await run(.suspend, answer: yes)
        XCTAssertTrue(said.hasPrefix("done: "), said)
        list(11, as: .stopped)
        said = try await run(.resume, answer: yes)
        XCTAssertTrue(said.hasPrefix("done: "), said)
        list(11, as: .running)
        said = try await run(.resume)
        XCTAssertEqual(said, "error: notes (11) was left alone: it is not suspended")
        said = try await run(.background(true), answer: yes)
        XCTAssertTrue(said.hasPrefix("done: "), said)
        said = try await run(.background(true))
        XCTAssertEqual(said, "error: notes (11) was left alone: it is in the background already")
        said = try await run(.background(false), answer: yes)
        XCTAssertTrue(said.hasPrefix("done: "), said)
        XCTAssertEqual(fake.sent, ["11 STOP", "11 CONT", "11 BACK on", "11 BACK off"])
        fake.stuck = [11]
        said = try await run(.background(true), answer: yes)
        XCTAssertTrue(said.hasPrefix("refused: "), said)
    }

    func testForceOnlyWhenAsked() async throws {
        onPause = { [unowned self] in fake.end(11) }
        var title = "", button = ""
        let said = try await run(.forceEnd) { (title, button) = ($0.texts.first?.stringValue ?? "", $0.yes.title); $0.onAnswer(true) }
        XCTAssertEqual(said, "done: notes (11) has ended")
        XCTAssertEqual(title, "“api” wants to force “notes” to end")
        XCTAssertEqual(button, "Force End")
        XCTAssertEqual(fake.sent, ["11 KILL"])
    }

    func testStillRunningIsSaid() async throws {
        let said = try await run(.end, answer: yes)
        XCTAssertTrue(said.hasPrefix("unchanged: notes (11)"), said)
        XCTAssertEqual(fake.sent, ["11 TERM"])
    }

    func testNoAndNobody() async throws {
        var said = try await run(.end) { $0.onAnswer(false) }
        XCTAssertEqual(said, "denied: the question was denied: nothing was done")
        said = try await run(.end) { [unowned self] _ in now += 60; desk.look() }
        XCTAssertEqual(said, "unanswered: nobody answered within 60 seconds: nothing was done")
        said = try await run(.end)
        XCTAssertEqual(said, "error: \(PersonAsk.Why.worn.error.message)")
        XCTAssertEqual(fake.sent, [])
    }

    func testOneYesIsForOneCall() async throws {
        _ = try await run(.suspend, answer: yes)
        let said = try await run(.suspend) { $0.onAnswer(false) }
        XCTAssertTrue(said.hasPrefix("denied"), said)
        XCTAssertEqual(fake.sent, ["11 STOP"])
    }

    func testTheNumberIsUsedAgainWhileTheQuestionStands() async throws {
        let said = try await run(.end) { [unowned self] in
            mac.end(11)
            mac.add(11, start: 99, "other")
            fake = { let new = FakeSignals([]); return new }()
            $0.onAnswer(true)
        }
        XCTAssertFalse(said.hasPrefix("done"), said)
        XCTAssertEqual(fake.sent, [])
        var old = try args()
        old["started"] = .string("2001-01-01T00:00:00Z")
        let refused = try await run(.end, old)
        XCTAssertTrue(refused.hasPrefix("error: "), refused)
        old["started"] = nil
        let missing = try await run(.end, old)
        XCTAssertEqual(missing, "error: argument 'started' is missing")
    }

    /// Only the signals' own look says it: the list still has the old one.
    func testItEndedBeforeTheYes() async throws {
        let signals = fake
        let said = try await run(.end) { signals.end(11); $0.onAnswer(true) }
        XCTAssertEqual(said, "gone: notes (11) had ended before anything was done")
        XCTAssertEqual(fake.sent, [])
    }

    func testASwitchGoesOffWhileTheQuestionStands() async throws {
        var said = try await run(.end) { [unowned self] in isAllowed = false; $0.onAnswer(true) }
        XCTAssertEqual(said, "error: \(ControlChanges.offError)")
        said = try await run(.end)
        XCTAssertEqual(said, "error: \(ControlChanges.offError)")
        isAllowed = true
        said = try await run(.end) { [unowned self] in inspector.withLock { $0 = false }; $0.onAnswer(true) }
        XCTAssertEqual(said, "error: \(ControlProcesses.off)")
        said = try await run(.end)
        XCTAssertEqual(said, "error: \(ControlProcesses.off)")
        XCTAssertEqual(fake.sent, [])
    }

    func testARefusalThatCameWithTheAnswer() async throws {
        let said = try await run(.end) { [unowned self] in fake.roots = [11]; $0.onAnswer(true) }
        XCTAssertTrue(said.hasPrefix("error: notes (11) was left alone: "), said)
        XCTAssertEqual(fake.sent, [])
    }

    func testEachRefusalComesBeforeTheQuestion() async throws {
        mac.add(12, "WindowServer")
        mac.add(13, "Finder")
        mac.add(14, "host")
        mac.master(20, parent: 14, "api")
        mac.add(21, parent: 20, "claude")
        mac.add(15, "theirs", user: 502)
        mac.add(16, "child")
        mac.add(4242, "Prosper")
        fake = FakeSignals(mac.rows)
        fake.parents = [16: 4242]
        for (pid, why) in [(12, "WindowServer"), (13, "protected: Finder"), (14, "Prosper's sessions run in it"), (20, "Prosper's sessions run in it"), (21, "Prosper's sessions run in it"),
                           (15, "another user"), (16, "Prosper runs it"), (4242, "that's Prosper")] as [(Int32, String)] {
            for action in [.end, .forceEnd, .suspend, .resume, .background(true)] as [ProcessAction] {
                list(pid, as: action == .resume ? .stopped : .running)
                let said = try await run(action, args(pid))
                // For Finder the window has words of its own for each act.
                XCTAssertTrue(said.hasPrefix("error: ") && (said.contains(why) || (pid == 13 && !action.ends)), "\(pid) \(action): \(said)")
            }
        }
        XCTAssertEqual(fake.sent, [])
    }

    func testFarAndLockedAndBusy() async throws {
        isHere = false
        var said = try await run(.end)
        XCTAssertEqual(said, "error: \(PersonAsk.Why.elsewhere.error.message)")
        isHere = true
        var none = registry()
        none.process = nil
        said = try await run(.end, nil, none)
        XCTAssertEqual(said, "error: \(PersonAsk.Why.elsewhere.error.message)")
        isAway = true
        said = try await run(.end)
        XCTAssertEqual(said, "error: \(PersonAsk.Why.away.error.message)")
        XCTAssertEqual(fake.sent, [])
    }

    func testTheCallersName() async throws {
        for (registry, title) in [(registry("api", sender: "Nice"), "“Nice” wants to end “notes”"), (registry(nil, sender: "Liar"), "A program on this Mac wants to end “notes”")] {
            _ = try await run(.end, nil, registry) {
                XCTAssertEqual($0.texts.first?.stringValue, title)
                $0.onAnswer(false)
            }
        }
    }

    /// The row's own child: the real signal, and the real end.
    func testARealChild() async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["600"]
        try child.run()
        let pid = child.processIdentifier
        defer { if child.isRunning { child.terminate() } }
        var live = ProcessSignals(apps: .live)
        let refused = live.suspendRefusal(pid)
        XCTAssertEqual(refused, "Prosper runs it", "a program of Prosper's own is known as one")
        live.suspendRefusal = { _ in nil }
        let start = try XCTUnwrap(live.start(pid))
        mac.add(pid, "sleep", path: "/bin/sleep")
        mac.change(pid) {
            $0.record = ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: Int(start / 1_000_000), startMicroseconds: Int32(start % 1_000_000)), parentPID: 1, userID: ControlMadeUpPrograms.user,
                                      state: .running, nice: 0, shortName: "sleep")
        }
        let signals = live
        ControlProcessActs.signals = { signals }
        ControlProcessActs.pause = { try await Task.sleep(for: $0) }
        let paused = try await run(.suspend, args(pid), answer: yes)
        XCTAssertEqual(paused, "refused: sleep (\(pid)) was left alone: Prosper runs it", "the signal itself has the rule once more")
        let said = try await run(.end, args(pid), answer: yes)
        XCTAssertEqual(said, "done: sleep (\(pid)) has ended")
    }

    func testTheCommands() throws {
        let all = ControlRegistry.standard().commands.values
        let acts = ["procs.background", "procs.end", "procs.files", "procs.resume", "procs.sample", "procs.suspend"]   // #3633: two that only read
        XCTAssertEqual(all.filter(\.namesCaller).map(\.name).sorted(), ["jobs.control"] + acts)
        for command in all where acts.contains(command.name) {
            XCTAssertTrue(command.mutates && command.endsWithCaller, command.name)
            XCTAssertEqual([command.args["pid"]?.required, command.args["started"]?.required], [true, true], command.name)
        }
    }

    func testNoRootHelperInTheseFiles() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp").standardized
        for file in ["Control/ControlProcessActs.swift", "PersonAsk/PersonAsk.swift", "PersonAsk/PersonAskDesk.swift"] {
            let text = try String(contentsOf: app.appendingPathComponent(file), encoding: .utf8)
            for word in ["helper", "xpc", "privileged", "authorization"] { XCTAssertFalse(text.lowercased().contains(word), "\(file): \(word)") }
        }
    }
}
