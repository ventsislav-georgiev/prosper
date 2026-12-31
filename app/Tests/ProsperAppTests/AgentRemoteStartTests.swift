import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperTerminal

/// #3293: a new session on another Mac with a first prompt, images or a new group. Fakes only: recorded calls, dch's answers as
/// text, a JSON list; no dch, no process, no host, no window shown.
@MainActor
final class AgentRemoteStartTests: XCTestCase {
    private typealias Start = AgentRemoteStart
    private typealias Lister = AgentWindowRemoteRowsTests.Lister

    // MARK: The work, with recorded calls

    private final class Calls: @unchecked Sendable {
        var args: [[String]] = [], stdin: [Data?] = [], files: [[String]] = [], events: [Start.Event] = []
        /// How many events there were after each chunk.
        var seen: [Int] = []
    }

    /// dch's two lines (dch.c first_say, say_print).
    private nonisolated static let started = #"{"name":"site","result":"started"}"# + "\n"
    private nonisolated static func said(_ result: String, _ reason: String = "", _ detail: String = "") -> String {
        #"{"name":"site","result":"\#(result)","reason":"\#(reason)","detail":"\#(detail)"}"# + "\n"
    }
    private static let plain = ["--host", "studio.local", "--spawn", "site", "--group", "Work", "--cwd", "/Users/example/site", "--", "claude", "--name", "site"]
    private static let withText = ["--host", "studio.local", "--spawn", "site", "--group", "Work", "--cwd", "/Users/example/site",
                                   "--say-stdin", "--json", "--", "claude", "--name", "site"]

    private func job(_ prompt: String?, images: [String] = [], newGroup: String? = nil, codex: Bool = false) -> Start.Job {
        Start.Job(dch: "/opt/example/bin/dch", version: [1, 313, 0], host: "studio.local", name: "site", args: Self.plain,
                  newGroup: newGroup, prompt: prompt, images: images, codex: codex)
    }

    /// Runs `job`; each spawn answers `chunks`, then ends with `status`.
    @discardableResult
    private func run(_ job: Start.Job, chunks: [String] = [], status: Int32 = 0, signalled: Bool = false, err: String = "",
                     group: Start.Ran = .init(status: 0), files: RemoteFiles.End = .arrived([]), stop: Start.Stop = .init(),
                     during: @escaping @Sendable () -> Void = {}) -> Calls {
        let calls = Calls()
        let io = Start.IO(files: { _, urls, _, _ in calls.files.append(urls.map(\.path)); during(); return files },
                          call: { _, args, stdin, output in
            calls.args.append(args)
            calls.stdin.append(stdin)
            if args.contains("--group-edit") { during(); return group }
            for c in chunks { output(Data(c.utf8)); calls.seen.append(calls.events.count) }
            return Start.Ran(status: status, signalled: signalled, out: Data(chunks.joined().utf8), err: err)
        })
        Start.run(job, stop, io: io) { calls.events.append($0) }
        return calls
    }

    func testThePromptGoesOnStdinAloneAndNeverInTheArgv() {
        let c = run(job("  fix the build\r\nthen test  "), chunks: [Self.started, Self.said("ok")])
        XCTAssertEqual(c.args, [Self.withText])
        XCTAssertEqual(c.stdin, [Data("fix the build\nthen test".utf8)])
        XCTAssertEqual(c.events, [.started, .ended(.delivered, text: "fix the build\nthen test")])
        XCTAssertEqual(c.files.count, 0, "no image: nothing is sent first")
    }

    func testANewGroupIsMadeBeforeTheStartAndOnlyOnce() {
        let c = run(job(nil, newGroup: "Work"))
        XCTAssertEqual(c.args, [["--host", "studio.local", "--group-edit", "Work", "--add", "--json"], Self.plain], "no prompt: no --say-stdin")
        XCTAssertEqual(c.stdin, [nil, nil])
        XCTAssertEqual(c.events, [.started, .ended(.delivered, text: "")])
        let there = run(job(nil, newGroup: "Work"), group: .init(status: 1, out: Data(#"{"name":"Work","edit":"add","result":"failed","reason":"exists"}"#.utf8)))
        XCTAssertEqual(there.args.count, 2, "made by a start before: it is used")
    }

    /// #3379: an older Prosper there says ok before its dch's config has the group: the start is asked once more, and only then.
    func testAStartRightAfterTheGroupsOkIsAskedOnceMore() {
        let no = Start.Ran(status: 1, err: "dch: --group: no group Work in the config (no_group)\n"), refused = [Start.Event.refused(Start.noGroup)]
        final class Log: @unchecked Sendable { var starts: [Data?] = [], pauses: [TimeInterval] = [], events: [Start.Event] = [] }
        func go(_ prompt: String?, _ newGroup: String?, _ ends: [Start.Ran], group: Start.Ran = .init(status: 0)) -> Log {
            let log = Log()
            var io = Start.IO(files: { _, _, _, _ in .arrived([]) }, call: { _, args, stdin, output in
                if args.contains("--group-edit") { return group }
                let r = ends.indices.contains(log.starts.count) ? ends[log.starts.count] : no
                log.starts.append(stdin)
                output(r.out)
                return r
            })
            io.pause = { log.pauses.append($0) }
            Start.run(job(prompt, newGroup: newGroup), .init(), io: io) { log.events.append($0) }
            return log
        }
        let ok = Start.Ran(status: 0, out: Data((Self.started + Self.said("ok")).utf8)), hi = Data("hi".utf8)
        let text = go("hi", "Work", [no, ok])
        XCTAssertEqual(text.starts, [hi, hi])
        XCTAssertEqual(text.pauses, [2])
        XCTAssertEqual(text.events, [.started, .ended(.delivered, text: "hi")])
        let plain = go(nil, "Work", [no, .init(status: 0)])
        XCTAssertEqual(plain.starts, [nil, nil])
        XCTAssertEqual(plain.events, [.started, .ended(.delivered, text: "")])
        for prompt in ["hi", nil] {
            let twice = go(prompt, "Work", [no, no, ok])
            XCTAssertEqual(twice.starts.count, 2, "never a third")
            XCTAssertEqual(twice.events, refused)
            let old = go(prompt, nil, [no, ok])
            XCTAssertEqual(old.starts.count, 1, "no group was made")
            XCTAssertEqual(old.events, refused)
            let there = go(prompt, "Work", [no, ok], group: .init(status: 1, out: Data(#"{"name":"Work","edit":"add","result":"failed","reason":"exists"}"#.utf8)))
            XCTAssertEqual(there.starts.count, 1, "not made by this start")
            for end in [Start.Ran(status: 7), .init(status: 15, signalled: true), .init(status: 1, err: "dch: site: /Users/example/site: no such directory\n")] {
                let other = go(prompt, "Work", [end, ok])
                XCTAssertEqual(other.starts.count, 1, "it may run, or another reason")
                XCTAssertEqual(other.pauses, [])
            }
        }
    }

    func testAGroupThatIsNotMadeStartsNothing() {
        func why(_ r: Start.Ran) -> [Start.Event] {
            let c = run(job("hi", newGroup: "Work"), group: r)
            XCTAssertEqual(c.args.count, 1, "nothing was started")
            return c.events
        }
        func failed(_ reason: String) -> Start.Ran { .init(status: 1, out: Data(#"{"name":"Work","edit":"add","result":"failed","reason":"\#(reason)"}"#.utf8)) }
        XCTAssertEqual(why(failed("full")), [.refused("The group was not made: studio has all 8 groups in use")])
        XCTAssertEqual(why(failed("bad_name")), [.refused("The group was not made: studio does not take this name")])
        XCTAssertEqual(why(failed("io_error")), [.refused("The group was not made: studio could not save it")])
        XCTAssertEqual(why(.init(status: 4)), [.refused("The group was not made: studio refused it")])
        XCTAssertEqual(why(.init(status: 6)), [.refused("The group was not made: update Prosper on studio")])
        XCTAssertEqual(why(.init(status: 7)), [.refused("No answer from studio about the group. Nothing was started")])
        XCTAssertEqual(why(.init(status: 6, signalled: true)), [.refused("No answer from studio about the group. Nothing was started")])
    }

    func testTheTextIsLookedAtAfterCleaning() {
        XCTAssertEqual(Start.checked(""), .none)
        XCTAssertEqual(Start.checked(" \n\t"), .none)
        XCTAssertEqual(Start.checked("\u{1b}\u{9b}\u{0}"), .refused(Start.emptyText))
        for bare in ["/", "!", " / ", "\u{1b}!", "\u{9b}/\r", "!\u{7f}"] { XCTAssertEqual(Start.checked(bare), .refused(Start.bareText), bare.debugDescription) }
        XCTAssertEqual(Start.checked("/clear"), .text("/clear"))
        XCTAssertEqual(Start.checked("\u{1b}!ls"), .text("!ls"))
        XCTAssertEqual(Start.checked("a\u{1b}[201~!run\rb\u{9b}201~c\td"), .text("a[201~!run\nb201~c\td"), "no end of the paste is left")
        let full = String(repeating: "\u{e9}", count: Start.maxBytes / 2)
        XCTAssertEqual(Start.checked(full), .text(full), "262144 bytes")
        XCTAssertEqual(Start.checked(full + "a"), .refused(Start.tooLongText), "one byte more")
        XCTAssertEqual(run(job(full + "a")).args.count, 0)
    }

    func testTheFirstLineIsHeardAtOnceHoweverItComes() {
        let split = run(job("hi"), chunks: ["noise\n{\"name\":\"other\",\"result\":\"started\"}\n{\"name\":\"si", "te\",\"result\":\"started\"}\n", Self.said("ok")])
        XCTAssertEqual(split.seen, [0, 1, 1], "said with the chunk that ends its line, before the last line")
        XCTAssertEqual(split.events, [.started, .ended(.delivered, text: "hi")])
        XCTAssertEqual(run(job("hi"), chunks: [Self.started + Self.said("ok")]).events, [.started, .ended(.delivered, text: "hi")], "both at once")
        XCTAssertEqual(run(job("hi"), chunks: [String((Self.started + Self.said("ok")).dropLast())]).events,
                       [.started, .ended(.delivered, text: "hi")], "no line end")
        XCTAssertEqual(run(job("hi"), chunks: [Self.said("ok")]).events, [.refused(Start.silent(job("hi")))], "a last line without a first")
    }

    func testEachEndAfterTheFirstLine() {
        func end(_ last: String, status: Int32 = 0, signalled: Bool = false, text: String = "hi", codex: Bool = false) -> Start.Event? {
            let c = run(job(text, codex: codex), chunks: [Self.started, last], status: status, signalled: signalled)
            XCTAssertEqual(c.args.count, 1, "never sent again")
            XCTAssertEqual(c.events.first, .started)
            return c.events.last
        }
        XCTAssertEqual(end(Self.said("skipped", "draft"), status: 1), .ended(.failed(AgentWindowText.draft), text: "hi"))
        XCTAssertEqual(end(Self.said("skipped", "draft"), status: 1, codex: true),
                       .ended(.failed(AgentWindowText.named(AgentWindowText.draft, codex: true)), text: "hi"))
        XCTAssertEqual(end(Self.said("skipped", "draft"), status: 1, text: "!ls"), .ended(.failed(AgentWindowText.shellMode), text: "!ls"))
        XCTAssertEqual(end(Self.said("skipped", "no_screen"), status: 1), .ended(.failed(AgentWindowText.noScreen), text: "hi"))
        XCTAssertEqual(end(Self.said("failed", "a\u{202e}b"), status: 1),
                       .ended(.failed("dch didn't send it (ab). Open in terminal"), text: "hi"), "that Mac's own word, cleaned")
        XCTAssertEqual(end("", status: 0), .ended(.unknown, text: "hi"), "no last line")
        XCTAssertEqual(end(#"{"name":"site","res"#, status: 1), .ended(.unknown, text: "hi"), "half a line")
        XCTAssertEqual(end("", status: 7), .ended(.unknown, text: "hi"))
        XCTAssertEqual(end(Self.said("failed", "not_typed"), status: 7), .ended(.unknown, text: "hi"), "the link was lost")
        XCTAssertEqual(end("", status: 15, signalled: true), .ended(.unknown, text: "hi"), "our time limit")
        XCTAssertEqual(end("", status: DchCommand.overCap), .ended(.unknown, text: "hi"), "too much came")
    }

    func testEachEndBeforeTheFirstLine() {
        func why(_ status: Int32, _ err: String, signalled: Bool = false) -> [Start.Event] {
            let c = run(job("hi"), status: status, signalled: signalled, err: err)
            XCTAssertEqual(c.args.count, 1)
            return c.events
        }
        XCTAssertEqual(why(6, "dch: studio.local: does not support --say-stdin (needs dch serve 1.308.0+)\n"),
                       [.refused("Update Prosper or dch on studio")])
        XCTAssertEqual(why(6, "dch: studio.local: --spawn is off there (needs dch serve --allow-create)\n"),
                       [.refused("studio.local does not allow new sessions: run dch serve --allow-create there")])
        XCTAssertEqual(why(1, "dch: site: /Users/example/site: no such directory\n"), [.refused("No such folder on studio.local")])
        XCTAssertEqual(why(1, "dch: --group: no group Work in the config (no_group)\n"), [.refused("New session failed: " + AgentIsland.noGroupText)])
        let silent = "No answer from studio. See whether site is in the list before you start it again"
        XCTAssertEqual(why(7, "dch: studio.local: unreachable: connection lost\n"), [.refused(silent)])
        XCTAssertEqual(why(15, "", signalled: true), [.refused(silent)])
        XCTAssertEqual(why(0, ""), [.refused(silent)])
    }

    func testImagesGoFirstAndTheirPathsThereGoIntoTheText() {
        let one = "/Users/example/c/\(UUID().uuidString).png", two = "/Users/example/c/\(UUID().uuidString).png"
        let typed = "see \(one) and \(two), not /Users/example/notes.txt"
        let c = run(job(typed, images: [one, two]), chunks: [Self.started, Self.said("ok")], files: .arrived(["/tmp/there/1.png", "/tmp/there/2.png"]))
        XCTAssertEqual(c.files, [[one, two]])
        XCTAssertEqual(c.stdin, [Data("see /tmp/there/1.png and /tmp/there/2.png, not /Users/example/notes.txt".utf8)])
        for (end, words) in [
            (RemoteFiles.End.failed((two as NSString).lastPathComponent, .tooLarge, before: ["/tmp/there/1.png"]), "Image 2 is too large to send (over 32 MB)."),
            (.bad(.missing((one as NSString).lastPathComponent)), "Image 1 is not there any more."),
            (.failed((two as NSString).lastPathComponent, .lost, before: ["/tmp/there/1.png"]), "Image 2 may have arrived."),
            (.needsDch, "needs dch 1.310.0 or later on this Mac."),
            (.arrived(["/tmp/there/1.png"]), "The images did not arrive on studio."),
        ] {
            let f = run(job(typed, images: [one, two], newGroup: "Work"), files: end)
            XCTAssertEqual(f.args.count, 0, "no group and no session")
            guard case .refused(let why)? = f.events.last else { XCTFail("\(end)"); continue }
            XCTAssertTrue(why.contains(words) && why.hasSuffix("Nothing was started."), why)
            XCTAssertFalse(why.contains((two as NSString).lastPathComponent), why)
        }
    }

    func testOnlyPastedImagesAreTaken() {
        let dir = URL(fileURLWithPath: "/Users/example/c"), id = UUID().uuidString, mine = "/Users/example/c/\(id).png"
        XCTAssertEqual(Start.pasted(in: "see \(mine) \(mine)", chips: [], dir: dir), [mine], "a kept prompt whose chips are gone")
        XCTAssertEqual(Start.pasted(in: "see \(mine)", chips: [mine, "/Users/example/c/gone.png"], dir: dir), [mine])
        XCTAssertEqual(Start.pasted(in: "/Users/example/c/notes.png /Users/example/c/\(id).txt /Users/example/d/\(id).png", chips: [], dir: dir), [])
        XCTAssertEqual(Start.pasted(in: mine, chips: [], dir: nil), [])
    }

    func testCancelStopsUntilDchIsAsked() {
        let one = Start.Stop()
        let c = run(job("hi \u{41}", images: ["/a.png"], newGroup: "Work"), files: .arrived(["/tmp/a.png"]), stop: one, during: { one.stop() })
        XCTAssertEqual(c.args.count, 0, "cancelled while the image went: no group, no session")
        XCTAssertTrue(one.files.isStopped)
        let two = Start.Stop()
        XCTAssertEqual(run(job("hi", newGroup: "Work"), stop: two, during: { two.stop() }).args.count, 1, "while the group was made: no session")
        let three = Start.Stop()
        XCTAssertTrue(three.ask())
        three.stop()
        XCTAssertFalse(three.isStopped, "asked already: it goes on, and its answer counts")
    }

    // MARK: The form

    private final class Asked {
        var jobs: [Start.Job] = [], stops: [Start.Stop] = [], events: [@Sendable (Start.Event) -> Void] = []
        var verbs: [[String]] = [], local: [[String]] = [], said: [String] = []
        var landed: [@MainActor () -> Void] = []
        var verbDone: [@Sendable (DchActionResult) -> Void] = []
    }

    private struct Rig { let m: AgentWindowModel, store: AgentIslandStore, asked: Asked, lister: Lister, log: AgentWindowRemoteRowsTests.Log }

    private static let key = AgentSessionKey(dir: "@studio.local", name: "site")
    private static let row = AgentSidebar.RowID.remote(host: "studio.local", name: "site")

    private static func list(_ names: [String], groups: String = #"[{"name":"Work"},{"name":"-x"}]"#) -> String {
        let rows = names.map { #"{"name":"\#($0)","alias":"","host":"studio.local","state":"idle","stale":false,"cwd":"/Users/example/site"}"# }
        return #"{"sessions":[\#(rows.joined(separator: ","))],"hosts":[{"host":"studio.local","stale":false,"groups":\#(groups)}]}"#
    }

    private func rig(dch: [Int] = [1, 313, 0], command: String = "claude") throws -> Rig {
        let saved = AgentWindowD1Tests.newSessionPrefs.map { ($0, Preferences.defaults.object(forKey: $0)) }
        addTeardownBlock { @MainActor in for (k, v) in saved { Preferences.defaults.set(v, forKey: k) } }
        for (k, _) in saved { Preferences.defaults.removeObject(forKey: k) }
        Preferences.agentIslandNewSessionCommand = command
        let lister = Lister(Self.list(["web"])), asked = Asked()
        let (m, store, log) = AgentWindowRemoteRowsTests().model(lister, sessions: [])
        addTeardownBlock { @MainActor in m.close() }
        store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: dch)
        store.sessionGroups = [SessionGroup(id: "h1", name: "Here", pattern: "yyy")]
        let island = AgentIslandController()
        island.historyDirs = { ["/tmp/dch-test"] }
        m.island = { island }
        m.home = "/Users/example"
        m.shell = "/bin/fish"
        m.folderExists = { _ in true }
        m.farDrafts = Start.Drafts()
        m.promptImagesDir = URL(fileURLWithPath: "/Users/example/c")
        m.remoteVerb = { _, _, args, done in asked.verbs.append(args); asked.verbDone.append(done); return true }
        m.remoteStart = { job, stop, event in asked.jobs.append(job); asked.stops.append(stop); asked.events.append(event) }
        m.spawnSession = { _, argv, name, done in
            asked.local.append(argv)
            let key = AgentSessionKey(dir: "/tmp/dch-test", name: name ?? "?")
            asked.landed.append { done(key, nil) }   // dch answers later, as it does for real
            return key
        }
        m.sayFirst = { _, text, _, _ in asked.said.append(text) }
        m.refresh()
        fill(m)
        return Rig(m: m, store: store, asked: asked, lister: lister, log: log)
    }

    private func fill(_ m: AgentWindowModel, prompt: String = "fix the build") {
        m.openNewSession()
        m.setNewSessionHost("studio.local")
        m.setNewSessionFolder("/Users/example/site")
        m.setNewSessionName("site")
        m.setNewSessionPrompt(prompt)
    }

    private func tell(_ r: Rig, _ e: Start.Event, _ i: Int = 0) throws {
        try XCTUnwrap(r.asked.events.indices.contains(i) ? r.asked.events[i] : nil, "start \(i)")(e)
        settle()
    }

    private func settle() {
        let e = expectation(description: "main queue")
        DispatchQueue.main.async { e.fulfill() }
        wait(for: [e], timeout: 5)
    }

    private func take(_ r: Rig, _ names: [String]) {
        r.lister.answer(Self.list(names))
        r.log.clock += AgentWindowModel.remoteIdleMax   // after a list without news the next one is asked for later
        r.m.refresh()
    }

    func testThePromptIsOfferedFromDch1308ForClaudeAndCodex() throws {
        let r = try rig(dch: [1, 307, 9])
        XCTAssertFalse(r.m.newSessionTakesPrompt)
        XCTAssertEqual(AgentNewSessionView.promptOff(command: "claude", host: "studio.local", sends: false),
                       "A first prompt there needs dch 1.308.0 or later on this Mac")
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertEqual(r.asked.jobs.count, 0)
        XCTAssertEqual(r.asked.verbs.count, 1, "an older dch here: the call as before")
        XCTAssertFalse(r.asked.verbs.last?.contains("--say-stdin") ?? true)
        r.m.cancelNewSession()
        r.store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 308, 0])
        fill(r.m)
        XCTAssertTrue(r.m.newSessionTakesPrompt && r.m.newSessionTakesImages)
        XCTAssertFalse(r.m.newSessionClaude, "sessions.new reads it for this Mac alone")
        r.m.setNewSessionCommand("codex")
        XCTAssertTrue(r.m.newSessionTakesPrompt && !r.m.newSessionTakesImages)
        r.m.setNewSessionCommand("")
        XCTAssertFalse(r.m.newSessionTakesPrompt)
        XCTAssertEqual(AgentNewSessionView.promptOff(command: "", host: "studio.local", sends: true), AgentNewSessionView.notClaude(command: "", host: nil))
    }

    func testStartSendsTheFormAndNoPromptIsTheOldCall() throws {
        let r = try rig()
        r.m.setNewSessionGroup("Work")
        XCTAssertTrue(r.m.startNewSession())
        let j = try XCTUnwrap(r.asked.jobs.last)
        XCTAssertEqual(j.args, AgentNewSession.remoteArgs(host: "studio.local", name: "site", cwd: "/Users/example/site",
                                                          command: AgentNewSession.argv("claude", shell: nil), group: "Work"))
        XCTAssertEqual(j.prompt, "fix the build")
        XCTAssertFalse(j.args.contains { $0.contains("fix") })
        XCTAssertTrue(j.newGroup == nil && j.images.isEmpty)
        XCTAssertEqual(r.asked.verbs.count, 0)
        XCTAssertFalse(r.m.startNewSession(), "a second Start while it starts")
        XCTAssertEqual(r.asked.jobs.count, 1)
        let n = try rig()
        n.m.setNewSessionPrompt(" \n")
        XCTAssertTrue(n.m.startNewSession())
        XCTAssertEqual(n.asked.jobs.count, 0)
        XCTAssertEqual(n.asked.verbs, [AgentNewSession.remoteArgs(host: "studio.local", name: "site", cwd: "/Users/example/site",
                                                                  command: AgentNewSession.argv("claude", shell: nil))])
    }

    func testABadPromptIsRefusedInTheForm() throws {
        let r = try rig()
        for (text, why) in [("\u{1b}!", Start.bareText), ("\u{1b}", Start.emptyText), (String(repeating: "a", count: Start.maxBytes + 1), Start.tooLongText)] {
            r.m.setNewSessionPrompt(text)
            XCTAssertFalse(r.m.startNewSession())
            XCTAssertEqual(r.m.newSessionStatus, why)
            XCTAssertEqual(r.m.newSession?.prompt, text)
        }
        XCTAssertEqual(r.asked.jobs.count + r.asked.verbs.count, 0)
    }

    /// Only the person's Start sends a "!" text; an agent's (persist false, or unseen) does not.
    func testAShellPromptIsOnlyThePersonsToStart() throws {
        let r = try rig()
        for text in ["!\u{301}ls", "\u{1b}!ls"] {   // the first: "!" and a mark are one Character, and "!" is still the first byte
            r.m.setNewSessionPrompt(text)
            XCTAssertFalse(r.m.startNewSession(persist: false), text.debugDescription)
            XCTAssertEqual(r.m.newSessionStatus, Start.shellText)
        }
        let form = r.m.newSession
        r.m.unseen(form) { XCTAssertFalse(r.m.startNewSession()) }
        XCTAssertEqual(r.asked.jobs.count, 0)
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertEqual(r.asked.jobs.count, 1)
    }

    func testStartedSelectsTheSessionAndADeliveredPromptSaysNothing() throws {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started)
        XCTAssertEqual(r.m.pendingSpawn?.key, Self.key)
        XCTAssertEqual(r.m.lastPrompt, "")
        take(r, ["web", "site"])
        XCTAssertTrue(r.m.newSession == nil, "the form closes before the prompt's outcome")
        XCTAssertEqual(r.m.selection, Self.row)
        try tell(r, .ended(.delivered, text: "fix the build"))
        XCTAssertTrue(r.m.unsentFirst == nil && r.m.farDrafts[Self.key] == nil && r.m.remoteStarts.isEmpty)
    }

    func testAPromptThatDidNotArriveStaysWithItsSession() throws {
        for (end, unknown, why) in [(Start.End.failed("why"), false, "First message not sent: why"),
                                    (.unknown, true, "No answer from studio: not known whether your first message arrived")] {
            let r = try rig()
            XCTAssertTrue(r.m.startNewSession())
            try tell(r, .started)
            take(r, ["web", "site"])
            try tell(r, .ended(end, text: "sent text"))
            XCTAssertEqual(r.m.unsentFirst, .init(key: Self.key, text: "sent text", unknown: unknown))
            let far = try XCTUnwrap(r.m.focusedRemote)
            XCTAssertEqual(r.m.farNotice(far), why)
            XCTAssertEqual(r.asked.jobs.count, 1, "never sent again by itself")
            r.m.dismissUnsentFirst()
            XCTAssertTrue(r.m.unsentFirst == nil && r.m.farDrafts[Self.key] == nil && r.m.farNotice(far) == nil)
        }
    }

    /// The outcome came while another pane, or none, was shown.
    func testADraftWaitsForItsSessionToBeSelected() throws {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started)
        try tell(r, .ended(.unknown, text: "sent text"))
        XCTAssertTrue(r.m.unsentFirst == nil, "its row is not there yet")
        XCTAssertEqual(r.m.lastPrompt, "", "it still comes")
        take(r, ["web", "site"])
        XCTAssertEqual(r.m.unsentFirst?.text, "sent text")
    }

    func testAFailedStartLeavesTheFormAsItWas() throws {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .refused("Update Prosper or dch on studio"))
        XCTAssertEqual(r.m.newSessionStatus, "Update Prosper or dch on studio")
        XCTAssertEqual(r.m.newSession?.prompt, "fix the build")
        XCTAssertEqual(r.m.lastPrompt, "fix the build")
        XCTAssertTrue(r.m.pendingSpawn == nil)
        XCTAssertTrue(r.m.startNewSession(), "the person can start it again")
        XCTAssertEqual(r.asked.jobs.count, 2)
    }

    func testASessionGoneBeforeTheLastLineGivesItsPromptBack() throws {
        for (end, words) in [(Start.End.failed("why"), "did not arrive"), (.unknown, "may not have arrived")] {
            let r = try rig()
            XCTAssertTrue(r.m.startNewSession())
            try tell(r, .started)
            take(r, ["web", "site"])
            take(r, ["web"])
            try tell(r, .ended(end, text: "sent text"))
            XCTAssertEqual(r.m.lastPrompt, "fix the build")
            XCTAssertEqual(r.m.dirLine?.text, "The first prompt of site \(words): the next New session form has it")
        }
    }

    // MARK: An old draft and a new session of its name

    /// "site" ran, its prompt did not arrive and that is drawn; then it went while its Mac does not answer, which drops no draft
    /// (#3360). The form is open again for the same name.
    private func drawnThenKilled(prompt: String) throws -> Rig {
        let r = try undelivered()
        r.lister.answer(Self.quiet(["web"]))
        r.log.clock += AgentWindowModel.remoteEvery
        r.m.refresh()
        fill(r.m, prompt: prompt)
        XCTAssertTrue(kept(r), "control: drawn until something of its name starts")
        return r
    }

    private func kept(_ r: Rig) -> Bool { r.m.unsentFirst?.key == Self.key && r.m.farDrafts[Self.key]?.text == "old" }
    private func gone(_ r: Rig) -> Bool { r.m.unsentFirst == nil && r.m.farDrafts[Self.key] == nil }

    /// dch's answer to a start without a prompt.
    private func answer(_ r: Rig, _ status: Int32) throws {
        try XCTUnwrap(r.asked.verbDone.last)(DchActionResult(status: status, text: status == 0 ? [] : ["dch: site: no such directory"]))
        settle()
    }

    func testAStartOfTheSameNameDropsTheDrawnDraft() throws {
        let r = try drawnThenKilled(prompt: "new")
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertTrue(kept(r), "nothing runs yet")
        try tell(r, .started, 1)
        XCTAssertTrue(gone(r))
        take(r, ["web", "site"])
        XCTAssertEqual(r.m.selection, Self.row)
        XCTAssertTrue(gone(r), "nor over the new session")
    }

    func testAPlainStartOfTheSameNameDropsTheDrawnDraft() throws {
        let r = try drawnThenKilled(prompt: "")
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertEqual(r.asked.verbs.count, 1, "the call without a prompt")
        XCTAssertTrue(kept(r), "nothing runs yet")
        try answer(r, 0)
        XCTAssertTrue(gone(r))
        take(r, ["web", "site"])
        XCTAssertEqual(r.m.selection, Self.row)
        XCTAssertTrue(gone(r), "nor over the new session")
    }

    func testAPlainStartThatFailsKeepsTheDraft() throws {
        let r = try drawnThenKilled(prompt: "")
        XCTAssertTrue(r.m.startNewSession())
        try answer(r, 1)
        XCTAssertEqual(r.m.newSessionStatus, "No such folder on studio.local")
        XCTAssertTrue(kept(r))
    }

    func testAPlainStartDropsTheDraftWithItsFormGone() throws {
        let r = try drawnThenKilled(prompt: "")
        XCTAssertTrue(r.m.startNewSession())
        r.m.cancelNewSession()
        XCTAssertTrue(kept(r), "cancelled, not answered")
        try answer(r, 0)
        XCTAssertTrue(gone(r))
    }

    /// An agent's start, which no form shows.
    func testAnUnseenPlainStartDropsTheDraftToo() throws {
        for (status, dropped) in [(Int32(1), false), (0, true)] {
            let r = try drawnThenKilled(prompt: ""), form = r.m.newSession
            r.m.cancelNewSession()
            r.m.unseen(form) { XCTAssertTrue(r.m.startNewSession(persist: false)) }
            try answer(r, status)
            XCTAssertEqual(gone(r), dropped, "\(status)")
            XCTAssertEqual(kept(r), !dropped, "\(status)")
        }
    }

    func testAnotherSessionsDraftIsLeftAlone() throws {
        let r = try rig(), web = AgentSessionKey(dir: "@studio.local", name: "web")
        r.m.farDrafts[web] = .init(text: "web's", why: "why", unknown: false)
        r.m.cancelNewSession()
        r.m.select(.remote(host: "studio.local", name: "web"))
        XCTAssertEqual(r.m.unsentFirst?.key, web, "control: drawn")
        fill(r.m)
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started)
        XCTAssertEqual(r.m.unsentFirst?.key, web)
        XCTAssertEqual(r.m.farDrafts[web]?.text, "web's")
    }

    // MARK: The draft of a session that is gone (#3360)

    private static func quiet(_ names: [String]) -> String { list(names).replacingOccurrences(of: #""stale":false"#, with: #""stale":true"#) }

    /// "site" runs, listed; its prompt did not arrive.
    private func undelivered(shown: Bool = true) throws -> Rig {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started)
        take(r, ["web", "site"])
        if !shown { r.m.select(.remote(host: "studio.local", name: "web")) }
        try tell(r, .ended(.failed("why"), text: "old"))
        XCTAssertEqual(r.m.unsentFirst?.text, shown ? "old" : nil)
        XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "old")
        return r
    }

    func testADraftGoesWithItsSession() throws {
        for shown in [true, false] {
            let r = try undelivered(shown: shown)
            take(r, ["web", "site"])
            XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "old", "still there")
            take(r, ["web"])
            r.m.refresh()
            XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "old", "one list can be short, and a refresh is none")
            take(r, ["web"])
            r.m.refresh()   // a list without news asks for no refresh of its own
            XCTAssertTrue(gone(r), "shown: \(shown)")
            take(r, ["web", "site"])
            r.m.select(Self.row)
            XCTAssertTrue(gone(r), "nor over a later session of its name")
        }
    }

    func testAMacThatDoesNotAnswerEndsNoDraft() throws {
        let r = try undelivered()
        r.lister.answer(Self.quiet(["web"]))
        r.log.clock += AgentWindowModel.remoteEvery
        r.m.refresh()
        XCTAssertTrue(kept(r))
        take(r, ["web"])
        XCTAssertTrue(kept(r), "#3384: the list of a Mac that did not answer is not the first of two")
        r.lister.answer(Self.quiet(["web"]))
        r.log.clock += AgentWindowModel.remoteIdleMax
        r.m.refresh()
        r.m.refresh()
        XCTAssertTrue(kept(r), "nor the second")
        take(r, ["web"])
        XCTAssertTrue(gone(r), "it answers, and the session is gone")
    }

    /// #3384: one list lacks the session and the next has it again; and a call that brought no list counts for nothing.
    func testAShortListTakesNoDraft() throws {
        let r = try undelivered()
        for _ in 0..<2 {
            take(r, ["web"])
            r.lister.answer("no list")
            r.log.clock += AgentWindowModel.remoteIdleMax
            r.m.refresh()
            r.m.refresh()
            XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "old", "no list came")
            take(r, ["web", "site"])
            XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "old", "it is there again")
        }
    }

    /// #3384: ended and started anew under its name while the window was hidden: no list lacked it, but this one runs elsewhere.
    func testAnotherSessionOfTheNameAfterAHiddenWindowHasNoDraft() throws {
        for folder in ["site", "other"] {
            let r = try undelivered()
            r.m.setVisible(false)
            r.lister.answer(Self.list(["web", "site"]).replacingOccurrences(of: "/Users/example/site", with: "/Users/example/" + folder))
            r.log.clock += AgentWindowModel.remoteIdleMax
            r.m.setVisible(true)
            r.m.refresh()
            r.m.select(Self.row)
            XCTAssertEqual(gone(r), folder == "other", folder)
            XCTAssertEqual(kept(r), folder == "site", folder)
        }
    }

    func testWhatTellsTwoSessionsOfAFarNameApart() {
        typealias Mark = Start.Drafts.Mark
        let a = Mark(agent: .claude, folder: "/a")
        XCTAssertFalse(a.isAnother(a))
        XCTAssertFalse(Mark().isAnother(a) || a.isAnother(Mark()), "not said is not another")
        XCTAssertTrue(a.isAnother(Mark(agent: .codex, folder: "/a")))
        XCTAssertTrue(a.isAnother(Mark(folder: "/b")))
    }

    /// The list that comes first can be from before the start.
    func testAListFromBeforeTheSessionDropsNoDraft() throws {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started)
        try tell(r, .ended(.unknown, text: "old"))
        take(r, ["web"])
        take(r, ["web"])
        XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "old")
        take(r, ["web", "site"])
        XCTAssertEqual(r.m.unsentFirst?.text, "old")
    }

    /// Hidden, nobody keeps the list up: it says nothing of now.
    func testAHiddenWindowsListDropsNoDraft() throws {
        let r = try undelivered()
        r.m.setVisible(false)
        r.m.dropEndedFarDrafts()
        XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "old")
    }

    func testARefusedStartKeepsTheOldDraft() throws {
        let r = try rig()
        r.m.farDrafts[Self.key] = .init(text: "old", why: "why", unknown: false)
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .refused("no"))
        XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "old", "nothing was started")
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started, 1)
        XCTAssertTrue(r.m.farDrafts[Self.key] == nil)
    }

    /// Cancelled once dch was asked: the start goes on, and its refusal has no form to stand in.
    func testARefusalAfterTheFormWentIsSaidUnderTheList() throws {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertEqual(r.asked.stops.last?.ask(), true)
        r.m.cancelNewSession()
        try tell(r, .refused("Update Prosper or dch on studio"))
        XCTAssertEqual(r.m.dirLine?.text, "Update Prosper or dch on studio")
        XCTAssertEqual(r.m.lastPrompt, "fix the build", "the next form has it")
    }

    /// What stands over the session's terminal: why, that it may have arrived, and what the person can do with it.
    func testTheDraftIsDrawnOverItsTerminal() throws {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started)
        take(r, ["web", "site"])
        try tell(r, .ended(.unknown, text: "sent text"))
        let row = try XCTUnwrap(r.m.selectedRow), far = try XCTUnwrap(row.remote)
        let view = AgentDetailView(model: r.m, transcript: r.m.transcript, scrolls: false).farOverTop(row, far)
            .environment(\._accessibilityReduceMotion, true)
        func has(_ t: [AXTreeNode], _ s: String) -> Bool { t.contains { [$0.label, $0.title, $0.value].contains { $0.contains(s) } } }
        let tree = AXTreeSupport.tree(view, CGSize(width: 900, height: 200)) { has($0, AgentUnsentFirstLine.unknownTitle) }
        XCTAssertTrue(has(tree, AgentUnsentFirstLine.unknownTitle))
        XCTAssertTrue(has(tree, AgentUnsentFirstLine.unknownTitle + ": sent text"), "#3348: the text is read with the title")
        XCTAssertTrue(has(tree, "Copy first message"))
        XCTAssertTrue(has(tree, "No answer from studio: not known whether your first message arrived"))
        XCTAssertFalse(has(tree, AgentUnsentFirstLine.title))
    }

    func testCancelStopsTheStartAndSaysNothing() throws {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        r.m.cancelNewSession()
        XCTAssertEqual(r.asked.stops.last?.isStopped, true)
        fill(r.m, prompt: "another")
        XCTAssertFalse(r.m.startNewSession(), "the first one is not over")
        XCTAssertEqual(r.m.newSessionStatus, "site is busy: try again")
        try tell(r, .refused(""))
        XCTAssertEqual(r.m.newSessionStatus, "site is busy: try again", "the other form is left alone")
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertEqual(r.asked.jobs.map(\.prompt), ["fix the build", "another"])
    }

    func testTwoStartsAtOnceKeepTheirOwnAnswers() throws {
        let r = try rig()
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started)
        fill(r.m, prompt: "second")   // the first one's form is still there: closed by hand
        r.m.cancelNewSession()
        fill(r.m, prompt: "second")
        r.m.setNewSessionName("docs")
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .ended(.failed("why"), text: "first"), 0)
        XCTAssertEqual(r.m.farDrafts[Self.key]?.text, "first")
        XCTAssertEqual(r.m.newSession?.starting?.name, "docs", "the second still starts")
        try tell(r, .refused("no"), 1)
        XCTAssertEqual(r.m.newSessionStatus, "no")
    }

    func testAClosedWindowKeepsTheDraft() throws {
        let r = try rig(), drafts = r.m.farDrafts
        XCTAssertTrue(r.m.startNewSession())
        try tell(r, .started)
        r.m.close()
        try tell(r, .ended(.unknown, text: "sent text"))
        XCTAssertEqual(drafts[Self.key]?.text, "sent text")
        XCTAssertTrue(r.m.unsentFirst == nil)
    }

    func testAnotherMacChosenKeepsTextAndImages() throws {
        let r = try rig(), path = "/Users/example/c/\(UUID().uuidString).png"
        r.m.setNewSessionHost(nil)
        r.m.setNewSessionPrompt("see \(path)")
        r.m.beginNewSessionPromptPaste()
        r.m.addNewSessionPromptImages(.init(made: [.init(path: path, thumb: nil)]))
        r.m.setNewSessionHost("studio.local")
        r.m.setNewSessionFolder("/Users/example/site")
        XCTAssertEqual(r.m.newSession?.prompt, "see \(path)")
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertEqual(r.asked.jobs.last?.images, [path])
        try tell(r, .refused("no"))
        r.m.setNewSessionCommand("codex")
        XCTAssertFalse(r.m.startNewSession())
        XCTAssertEqual(r.m.newSessionStatus, Start.codexImagesText)
        XCTAssertEqual(r.asked.jobs.count, 1)
    }

    func testALocalStartIsAsBefore() throws {
        let r = try rig()
        r.m.setNewSessionHost(nil)
        r.m.setNewSessionPrompt("!ls \u{1b}x")
        XCTAssertTrue(r.m.newSessionTakesPrompt && r.m.newSessionTakesImages && !r.m.remoteTakesNewGroup)
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertEqual(r.asked.local, [AgentNewSession.argv("claude", shell: "/bin/fish")])
        r.asked.landed.last?()
        XCTAssertEqual(r.asked.said, ["!ls \u{1b}x"], "as typed: sayFirst cleans it")
        XCTAssertEqual(r.asked.jobs.count + r.asked.verbs.count, 0)
    }

    func testTheGroupsAreThatMacsAndANewOneTakesTheLocalRules() throws {
        let r = try rig()
        r.m.setNewSessionHost(nil)
        r.m.setNewSessionGroup("Here")
        r.m.setNewSessionHost("studio.local")
        r.m.setNewSessionFolder("/Users/example/site")
        XCTAssertEqual(r.m.newSessionGroups.map(\.name), ["Work"], "its own, less one dch reads as a flag")
        XCTAssertTrue(r.m.newSession?.group == nil, "this Mac's group is not carried over")
        r.m.askNewSessionGroup()
        for (name, why) in [("", "Type a name for the group"), ("a=b", "A name is 1-32 bytes, without \"=\""), ("-a", AgentIsland.dashNameText),
                            ("work", "Another group has this name")] {
            r.m.setNewSessionNewGroup(name)
            XCTAssertEqual(r.m.newSessionGroupError, why)
            XCTAssertFalse(r.m.startNewSession())
        }
        r.m.setNewSessionNewGroup(" Day ")
        XCTAssertTrue(r.m.startNewSession())
        XCTAssertEqual(r.asked.jobs.last?.newGroup, "Day")
        XCTAssertEqual(r.asked.jobs.last.map { Array($0.args[4...5]) }, ["--group", "Day"])
        try tell(r, .refused("no"))
        r.m.setNewSessionGroup("Work")
        XCTAssertTrue(r.m.newSession?.newGroup == nil && r.m.newSessionGroupArg == "Work")
        r.store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 312, 9])
        XCTAssertFalse(r.m.remoteTakesNewGroup)
        r.m.askNewSessionGroup()
        XCTAssertTrue(r.m.newSession?.newGroup == nil)
    }

    /// The form as drawn: the group's name field, and no old sentence.
    func testTheFormShowsTheNewGroupsField() throws {
        let r = try rig()
        r.m.askNewSessionGroup()
        let form = try XCTUnwrap(r.m.newSession)
        let view = AgentNewSessionView(model: r.m, form: form).environment(\._accessibilityReduceMotion, true)
        let (win, host) = AXTreeSupport.hosted(view, CGSize(width: 560, height: 700)), back = AXTreeSupport.axOn()
        defer { back(); win.contentView = nil; win.close() }
        func has(_ t: [AXTreeNode], _ s: String) -> Bool { t.contains { [$0.label, $0.title, $0.value].contains { $0.contains(s) } } }
        let tree = AXTreeSupport.poll(host) { has($0, "New group's name") }
        XCTAssertTrue(has(tree, "New group's name"))
        XCTAssertTrue(has(tree, "Type a name for the group"))
        XCTAssertFalse(has(tree, "A first prompt starts on this Mac only"))
        XCTAssertFalse(win.isVisible, "never shown")
    }
}
