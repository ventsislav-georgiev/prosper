import Foundation
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2874: a card through dch. The runner's launch is a recorder: no process, no dch, no window.
/// The output rows are composed from dch 1.299.1: README "Machine-readable output" (keys, order), dch.c say_code/say_why,
/// tests/say_test.py "--json: results and reasons", tests/stop_lib.py "unknown name: failed/no_session".
@MainActor
final class SessionTalkRunnerTests: XCTestCase {

    typealias Card = SessionTalkCard
    typealias Run = SessionTalkRun

    /// Records each argv with its socket dir and prints the dir's chunks; with `steps`, each chunk (and the end) waits for one.
    private final class Proc: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(dir: String, args: [String])] = []
        var out: [String: (chunks: [String], status: Int32)] = [:]
        var steps: DispatchSemaphore?
        var args: [[String]] { lock.withLock { calls.map(\.args) } }
        var dirs: [String] { lock.withLock { calls.map(\.dir) } }

        func runner() -> DchActionRunner {
            DchActionRunner(launch: { _, args, env, _, onPid, onOutput in
                let dir = env["DCH_SOCKET_DIR"] ?? ""
                self.lock.withLock { self.calls.append((dir, args)) }
                onPid(4242)
                let (chunks, status) = self.out[dir] ?? ([], 0)
                var all = Data()
                for chunk in chunks {
                    _ = self.steps?.wait(timeout: .now() + 20)
                    all += Data(chunk.utf8)
                    onOutput(Data(chunk.utf8))
                }
                _ = self.steps?.wait(timeout: .now() + 20)
                return (status, all)
            }, signal: { _ in self.steps?.signal() })   // the one SIGTERM: a dch that then ends without a line
        }
    }

    private static func say(_ name: String, _ result: String, _ reason: String = "", _ detail: String = "") -> String {
        #"{"name":"\#(name)","result":"\#(result)","reason":"\#(reason)","detail":"\#(detail)"}"# + "\n"
    }
    private static func stop(_ name: String, _ result: String, _ reason: String = "", _ detail: String = "") -> String {
        #"{"name":"\#(name)","result":"\#(result)","reason":"\#(reason)","detail":"\#(detail)","session_id":"","agent":null}"# + "\n"
    }
    private static func phase(_ name: String, _ phase: String) -> String { #"{"name":"\#(name)","phase":"\#(phase)"}"# + "\n" }

    private func controller(_ p: Proc, _ sessions: [AgentSession], dch: DchCommand.Binary? = .init(path: "/fake/dch", version: [1, 299, 1]))
        -> AgentIslandController {
        let c = AgentIslandController()
        c.showsPanel = false
        c.monitorClicks = { _ in nil }
        c.controlDch = { dch }
        c.controlEnv = { ["DCH_SOCKET_DIR": $0] }
        c.readHistory = { _, _ in [] }
        c.historyDirs = { [] }
        c.runner = p.runner()
        let store = AgentIslandStore(geometry: AgentIslandGeometry.make(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32), safeTop: 32))
        store.controlDch = dch
        store.sessions = sessions
        c.store = store
        return c
    }

    private func s(_ name: String, dir: String = "/d", _ state: AgentState = .idle, title: String = "", id: String? = nil) -> AgentSession {
        SessionTalkAnswerTests.session(name, state, dir: dir, title: title, id: id)
    }
    private func message(_ words: String, _ sessions: [AgentSession]) throws -> Card {
        try XCTUnwrap(Card(.message(.all, words: words), sessions: sessions, text: words))
    }
    private func stopCard(_ sessions: [AgentSession]) throws -> Card {
        try XCTUnwrap(Card(.stop(.all), sessions: sessions, text: "stop all"))
    }
    private func started(_ a: SessionTalkRunner.Answer, line: UInt = #line) throws -> Run {
        guard case .started(let run) = a else { XCTFail("\(a)", line: line); throw XCTSkip("not started") }
        return run
    }
    private func refused(_ a: SessionTalkRunner.Answer) -> String? { if case .refused(let why) = a { why } else { nil } }
    private func settle(_ done: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !done() && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: The call

    func testTheWordsReachDchByteForByteAfterTheDashes() throws {
        for words in ["-x", "--all", "/model opus", "one\ntwo", "say  \"hi\" \u{2019}$HOME`ls`"] {
            let p = Proc(), all = [s("api")]
            p.out["/d"] = ([Self.say("api", "ok")], 0)
            let c = controller(p, all), run = try started(SessionTalkRunner { c }.send(message(words, all), confirmed: true))
            settle { run.finished }
            XCTAssertEqual(p.args, [["--say", "api", "--json", "--", words]])
            XCTAssertEqual(run.rows.map(\.state), [.ok])
            XCTAssertEqual(run.rows.map(\.text), ["Sent"])
        }
    }

    func testOneCallPerFolderWithExactlyTheCardsNames() throws {
        let all = [s("api"), s("web", dir: "/e"), s("qa", .blocked)], p = Proc()
        p.out["/d"] = ([Self.say("qa", "skipped", "prompt", "a prompt or dialog is waiting for you"), Self.say("api", "ok"),
                        Self.say("other", "ok")], 0)
        p.out["/e"] = ([Self.say("web", "failed", "no_session", "no such session")], 1)
        let c = controller(p, all + [s("late")])
        let run = try started(SessionTalkRunner { c }.send(message("rest", all), confirmed: true))
        settle { run.finished }
        XCTAssertEqual(Set(p.args), [["--say", "api", "qa", "--json", "--", "rest"], ["--say", "web", "--json", "--", "rest"]])
        XCTAssertEqual(p.args.count, 2)
        XCTAssertEqual(Set(p.dirs), ["/d", "/e"])
        XCTAssertEqual(run.rows.map(\.key.name), ["api", "web", "qa"])
        XCTAssertEqual(run.rows.map(\.state), [.ok, .failed, .skipped])
        XCTAssertEqual(run.rows.map(\.reason), ["", "no_session", "prompt"])
        XCTAssertEqual(run.rows.map(\.text), ["Sent", "no such session", "a prompt or dialog is waiting for you"])
    }

    func testWhatDchDoesNotSayIsNotConfirmed() throws {
        let all = [s("a"), s("b"), s("c")]
        for (chunks, status) in [([Self.say("a", "ok"), "{\"name\":\"b\",\"resu", "\nplain words\n"], Int32(1)), ([Self.say("a", "ok")], -1)] {
            let p = Proc()
            p.out["/d"] = (chunks, status)
            let c = controller(p, all), run = try started(SessionTalkRunner { c }.send(message("rest", all), confirmed: true))
            settle { run.finished }
            XCTAssertEqual(run.rows.map(\.state), [.ok, .unconfirmed, .unconfirmed])
            XCTAssertEqual(run.rows.last?.text, "Not confirmed, look at it")
            XCTAssertEqual(p.args.count, 1, "never tried again")
        }
    }

    func testACallCutByItsLimitIsNotConfirmed() throws {
        let all = [s("a"), s("b")], p = Proc()
        p.steps = DispatchSemaphore(value: 0)
        let c = controller(p, all), run = try started(SessionTalkRunner { c }.send(message("rest", all), confirmed: true))
        settle { p.args.count == 1 }
        XCTAssertEqual(run.rows.map(\.state), [.running, .running])
        c.runner.cancel(AgentSessionKey(dir: "/d", name: ""))   // what the limit does
        settle { run.finished }
        XCTAssertEqual(run.rows.map(\.state), [.unconfirmed, .unconfirmed])
        XCTAssertEqual(p.args.count, 1)
        XCTAssertGreaterThanOrEqual(SessionTalkRunner.bound(.stop), DchActionRunner.restartBound)
        XCTAssertGreaterThan(SessionTalkRunner.bound(.message), 30 + 25, "dch's land wait and Enter retries fit")
    }

    func testAStopsLinesComeOneByOne() throws {
        let all = [s("a"), s("b")], p = Proc(), steps = DispatchSemaphore(value: 0)
        p.steps = steps
        p.out["/d"] = ([Self.phase("a", "pausing"), Self.stop("b", "ok"), Self.stop("a", "failed", "not_idle", "claude did not go idle")], 1)
        let c = controller(p, all), run = try started(SessionTalkRunner { c }.send(stopCard(all), confirmed: true))
        XCTAssertEqual(run.rows.map(\.text), ["Stopping…", "Stopping…"])
        steps.signal()
        settle { run.rows.first?.text == "Pausing…" }
        XCTAssertEqual(run.rows.map(\.state), [.running, .running])
        steps.signal()
        settle { run.rows.last?.state == .ok }
        XCTAssertEqual(run.rows.map(\.state), [.running, .ok])
        XCTAssertEqual(run.rows.last?.text, "Stopped")
        steps.signal()
        steps.signal()
        settle { run.finished }
        XCTAssertEqual(run.rows.map(\.state), [.failed, .ok])
        XCTAssertEqual(run.rows.first?.text, "claude did not go idle")
        XCTAssertEqual(p.args, [["--stop", "a", "b", "--json"]])
        settle { !c.runner.isBusy(AgentSessionKey(dir: "/d", name: "a")) }
    }

    // MARK: When

    func testACardGoesOutOnce() throws {
        let all = [s("api")], p = Proc()
        p.out["/d"] = ([Self.say("api", "ok")], 0)
        let c = controller(p, all), runner = SessionTalkRunner { c }, card = try message("rest", all)
        guard case .askFirst = runner.send(card) else { return XCTFail("all is asked again") }
        XCTAssertEqual(p.args, [])
        let run = try started(runner.send(card, confirmed: true))
        guard case .already = runner.send(card, confirmed: true) else { return XCTFail("sent twice") }
        settle { run.finished }
        guard case .already = runner.send(card, confirmed: true) else { return XCTFail("sent twice") }
        XCTAssertEqual(p.args.count, 1)
    }

    func testEveryStopIsAskedAgain() throws {
        let all = [s("api")], p = Proc(), c = controller(p, all)
        let card = try XCTUnwrap(Card(.stop(.sessions(all.map(\.key))), sessions: all, text: "stop api"))
        guard case .askFirst = SessionTalkRunner(controller: { c }).send(card) else { return XCTFail("one stop needs the second step") }
        XCTAssertEqual(p.args, [])
    }

    func testTheGoneAndTheChangedAreLeftOutAndNamed() throws {
        let then = [s("a", id: "1"), s("b", id: "2"), s("c", id: "3")], p = Proc()
        p.out["/d"] = ([Self.say("a", "ok")], 0)
        let c = controller(p, then), card = try message("rest", then)
        c.store?.sessions = [s("a", id: "1"), s("b", id: "9"), s("new", id: "4")]
        let run = try started(SessionTalkRunner { c }.send(card, confirmed: true))
        settle { run.finished }
        XCTAssertEqual(p.args, [["--say", "a", "--json", "--", "rest"]])
        XCTAssertEqual(run.rows.map(\.state), [.ok, .notSent, .notSent])
        XCTAssertEqual(run.rows.map(\.text), ["Sent", Run.changedText, Run.goneText])
    }

    func testNobodyLeftIsNoCall() throws {
        let then = [s("a")], p = Proc(), c = controller(p, then), card = try message("rest", then)
        c.store?.sessions = []
        let run = try started(SessionTalkRunner { c }.send(card, confirmed: true))
        XCTAssertTrue(run.finished)
        XCTAssertEqual(p.args, [])
    }

    func testANameDchWouldReadAsAnOptionIsLeftOutAndSaid() throws {
        let all = [s("a"), s("-kl")], p = Proc()
        p.out["/d"] = ([Self.stop("a", "ok")], 0)
        let c = controller(p, all), run = try started(SessionTalkRunner { c }.send(stopCard(all), confirmed: true))
        settle { run.finished }
        XCTAssertEqual(p.args, [["--stop", "a", "--json"]])
        XCTAssertEqual(run.rows.map(\.state), [.ok, .notSent])
    }

    func testAFolderWithAnotherJobIsNotAsked() throws {
        let all = [s("a"), s("b")], p = Proc()
        p.steps = DispatchSemaphore(value: 0)
        let c = controller(p, all)
        let first = try started(SessionTalkRunner { c }.send(stopCard(all), confirmed: true))
        let second = try started(SessionTalkRunner { c }.send(message("rest", all), confirmed: true))
        XCTAssertEqual(second.rows.map(\.state), [.notSent, .notSent])
        XCTAssertEqual(second.rows.map(\.text), [AgentIsland.messageBusyText, AgentIsland.messageBusyText])
        p.steps?.signal()
        settle { first.finished }
        XCTAssertEqual(p.args.count, 1)
    }

    func testClosingTheCardOrTheIslandMidwayChangesNothing() throws {
        let all = [s("a"), s("b")], p = Proc(), steps = DispatchSemaphore(value: 0)
        p.steps = steps
        p.out["/d"] = ([Self.stop("a", "ok"), Self.stop("b", "ok")], 0)
        let c = controller(p, all)
        weak var seen: Run?
        var runner: SessionTalkRunner? = SessionTalkRunner { c }
        try autoreleasepool { seen = try started(XCTUnwrap(runner).send(stopCard(all), confirmed: true)) }
        runner = nil   // the launcher closed: nobody holds the run but its call
        c.store = nil  // and Agent Island was turned off
        settle { p.args.count == 1 }
        for _ in 0..<2 { steps.signal() }
        settle { seen?.rows.last?.state == .ok }
        XCTAssertEqual(seen?.rows.map(\.state), [.ok, .ok])
        steps.signal()
        settle { seen == nil }
        XCTAssertTrue(seen == nil, "the ended call lets it go")
        XCTAssertEqual(p.args.count, 1)
    }

    func testIslandOffOrNoDchIsOneAnswerAndNoCall() throws {
        let all = [s("api")], p = Proc(), card = try message("rest", all)
        let off = controller(p, all), runner = SessionTalkRunner { off }
        XCTAssertEqual(runner.answer(.running).summary, "Nothing is working · 1 idle, no details")
        let store = off.store
        off.store = nil
        XCTAssertEqual(refused(runner.send(card, confirmed: true)), ControlSessions.islandOff)
        XCTAssertTrue(runner.sessions == nil)
        XCTAssertEqual(runner.answer(.waiting), SessionTalkAnswer(summary: ControlSessions.islandOff))
        let none = controller(p, all, dch: nil)
        for card in [card, try stopCard(all)] {
            XCTAssertTrue(refused(SessionTalkRunner { none }.send(card, confirmed: true))?.hasPrefix("Controls needs dch ") == true)
        }
        XCTAssertEqual(p.args, [])
        off.store = store
        p.out["/d"] = ([Self.say("api", "ok")], 0)
        let run = try started(runner.send(card, confirmed: true))   // a refused card was not used up
        settle { run.finished }
        XCTAssertEqual(p.args.count, 1)
    }

    func testWhatTheCardRefusesIsNoCall() throws {
        let all = [s("a"), s("b")], p = Proc(), c = controller(p, all)
        XCTAssertEqual(refused(SessionTalkRunner { c }.send(try message("! ls", all), confirmed: true)), AgentIsland.messageShellGroupText)
        XCTAssertEqual(p.args, [])
    }

    func testADchShimGetsOneNamePerSay() throws {
        let all = [s("a"), s("b")], p = Proc()
        p.out["/d"] = ([Self.say("a", "ok"), Self.say("b", "ok")], 0)
        let c = controller(p, all)
        c.store?.shim = DchShimBackend(path: "/fake/shim", handshake: SessionBackendTests.info(["say"]))
        let run = try started(SessionTalkRunner { c }.send(message("-x", all), confirmed: true))
        settle { run.finished }
        XCTAssertEqual(Set(p.args), [["say", "a", "--", "-x"], ["say", "b", "--", "-x"]])
        XCTAssertEqual(run.rows.map(\.state), [.ok, .ok])
        XCTAssertEqual(refused(SessionTalkRunner { c }.send(try stopCard(all), confirmed: true)), "Controls stop " + AgentIsland.shimRefusal)
    }

    func testNothingReachesTheChangeLog() throws {
        let all = [s("api")], p = Proc(), before = ControlChanges.shared.entries.count
        p.out["/d"] = ([Self.say("api", "ok")], 0)
        let c = controller(p, all), run = try started(SessionTalkRunner { c }.send(message("rest", all), confirmed: true))
        settle { run.finished }
        XCTAssertEqual(ControlChanges.shared.entries.count, before)
    }

    /// No file of this feature has a way to write a line: the words, the names and the reasons stay in memory.
    func testTheFeatureHasNoLogger() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/SessionTalk")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 4)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in ["Logger", "os_log", "NSLog", "print(", "signpost", "logger(", "PerfTrace", "ControlChanges"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }
}
