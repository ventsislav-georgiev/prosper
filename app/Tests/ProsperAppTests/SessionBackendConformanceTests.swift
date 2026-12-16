import Foundation
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

private final class KitBox<T>: @unchecked Sendable { var v: T? }

/// #2497 (session backend step 4): scripts/dch-shim-conformance, the kit a dch shim's author runs. Its argv table
/// (argv.json) is built here with Prosper's own code (DchShimBackend and the builders it rewrites), so the kit cannot
/// send a word Prosper does not; and the kit itself runs against its stub shim (testdata/stub-shim.py, state in a
/// JSON file in the kit's own temp namespace) and three broken copies of it. Every shim here is a /bin/sh script in a
/// tempDir() or the stub; no dch runs, no window, no pty but the kit's own.
final class SessionBackendConformanceTests: XCTestCase {

    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let kit = root.appendingPathComponent("scripts/dch-shim-conformance")

    private static func kitArgv() throws -> [String: [String]] {
        let data = try Data(contentsOf: kit.appendingPathComponent("argv.json"))
        let o = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(o["argv"] as? [String: [String]])
    }

    /// A shim that records each call's argv (one word per \u{1f}, one call per line) and answers {} (the handshake
    /// for `info`).
    private func recorder(_ dir: URL) -> String {
        let path = dir.appendingPathComponent("shim").path
        let text = "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\037' \"$a\" >> '\(dir.path)/calls'; done\n"
            + "printf '\\n' >> '\(dir.path)/calls'\n"
            + "case \"$1\" in info) echo '{\"interface\":\"1.0\",\"name\":\"rec\",\"verbs\":[]}' ;; list|history) echo '[]' ;; "
            + "status) echo '{\"state\":\"idle\"}' ;; *) echo '{}' ;; esac\n"
        FileManager.default.createFile(atPath: path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o755])
        return path
    }

    private func calls(_ dir: URL) -> [[String]] {
        let text = (try? String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { line in
            Array(line.split(separator: "\u{1f}", omittingEmptySubsequences: false).dropLast().map(String.init))
        }
    }

    private func offMain<T>(_ body: @escaping @Sendable () -> T) -> T? {
        let box = KitBox<T>(), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.v = body(); done.signal() }
        XCTAssertEqual(done.wait(timeout: .now() + 20), .success)
        return box.v
    }

    /// Every argv the kit sends is the one Prosper's code builds for that verb (NAME, PID as placeholders), and the
    /// kit sends no verb this row does not build.
    func testKitArgvIsWhatProsperSends() throws {
        let want = try Self.kitArgv(), dir = tempDir(), ns = tempDir("ns").path
        let path = recorder(dir)
        let verbs = SessionBackendTests.actionVerbs.union(["status", "list-follow", "xray"])
        let b = DchShimBackend(path: path, handshake: SessionBackendTests.info(verbs, keys: ["group"]))
        let key = AgentSessionKey(dir: ns, name: "NAME")
        var got: [String: [String]] = [:]

        // the calls DchShimBackend makes itself, recorded by the shim (in this order)
        let ran: [(String, @Sendable () -> Void)] = [
            ("info", { _ = SessionBackends.handshake(path) }),
            ("list", { _ = b.list(dir: ns) }),
            ("kill", { _ = b.kill(key) }),
            ("rename", { _ = b.rename(key, alias: "Conformance alias") }),
            ("rename-flag", { _ = b.rename(key, alias: "--force") }),
            ("rename-clear", { _ = b.rename(key, alias: "") }),
            ("read", { _ = b.read(key, ansi: false, cursor: true) }),
            ("read-ansi", { _ = b.read(key, ansi: true, cursor: true) }),
            ("send", { _ = b.send(key, text: "conformance-ping") }),
            ("keys", { _ = b.keys(key, ["enter"]) }),
            ("status", { _ = b.status(key) }),
            ("say", { _ = b.say(key, text: "conformance-ping") }),
            ("history", { _ = b.history(dir: ns) }),
            ("config-set", { _ = b.configSet("group", []) }),
        ]
        for (_, call) in ran { _ = offMain(call) }
        let log = calls(dir)
        XCTAssertEqual(log.count, ran.count, "one call each: \(log)")
        for (k, (name, _)) in ran.enumerated() where k < log.count { got[name] = log.dropFirst(k).first }

        // the argv DchShimBackend builds for a child Prosper starts itself
        got["list-follow"] = b.followList(dir: ns)?.args
        got["create"] = DchShimBackend.createArgs("NAME", argv: ["/bin/cat"], group: nil, cwd: nil)
        got["create-group"] = DchShimBackend.createArgs("NAME", argv: ["/bin/cat"], group: "conformance", cwd: nil)
        got["attach"] = b.attach(key, create: nil, force: false, scrollback: nil).args
        got["attach-create"] = b.attach(key, create: ["/bin/cat"], force: true, scrollback: 200).args

        // the action verbs: Prosper's dch builders, rewritten by actArgs (stop-shell AgentWindowModel.swift:1641,
        // view-agent :1696 and passive/active AgentTerminal.swift:649 build their dch argv inline)
        let r = DchHistoryRecord(key: AgentSessionKey(dir: ns, name: "NAME"))
        let dch: [String: [String]?] = [
            "stop": AgentIsland.stopArgs(["NAME"]), "restart": AgentIsland.restartArgs("NAME", force: false),
            "revive": AgentIsland.reviveArgs(r, live: [], records: [], noMessage: true),
            "pin": AgentIsland.pinArgs(["NAME"], pin: true), "unpin": AgentIsland.pinArgs(["NAME"], pin: false),
            "forget": AgentIsland.forgetArgs(["NAME"]), "group-set": AgentIsland.groupSetArgs("NAME", "conformance"),
            "stop-shell": ["--stop-shell", "NAME", "1", "--json"], "view-agent": ["--view-agent", "NAME", "main", "--json"],
            "passive": ["--passive", "NAME", "--pid", "PID"], "active": ["--active", "NAME", "--pid", "PID"],
        ]
        for (verb, args) in dch { got[verb] = b.actArgs(try XCTUnwrap(args, verb)) }

        for (verb, args) in want {
            XCTAssertEqual(got[verb], args, "the kit's \(verb) is not what Prosper sends")
        }
        XCTAssertEqual(Set(got.keys), Set(want.keys), "every kit argv has a Prosper builder here, and the other way round")
    }

    /// The X-ray forms the kit asks (forms.json's args after `xray NAME`) are Prosper's X-ray argv rewritten by
    /// DchShimBackend.xrayArgs (ANCHOR, QID: the kit's words for an anchor and a question id it read before).
    func testKitXrayFormsAreWhatProsperSends() throws {
        let forms = try Self.forms()
        let t = XrayTarget(name: "NAME", dir: "/Users/example/sock")
        let dch: [String: [String]] = [
            "chapters": t.chaptersArgs, "tasks": t.args("tasks"), "questions": t.args("questions"), "memory": t.args("memory"),
            "schedules": t.args("schedules"), "search": t.searchArgs("conformance"), "chapter": t.chapterArgs("ANCHOR"),
            "ref": t.refArgs("#12"), "since": t.sinceArgs(Date(timeIntervalSince1970: 0)),
            "answer": t.answerArgs("QID", notify: "NAME"), "follow": t.followArgs(tasks: true, schedules: true),
        ]
        XCTAssertEqual(Set(forms.map(\.form)), Set(dch.keys))
        for f in forms {
            let built = try XCTUnwrap(dch[f.form], f.form)
            XCTAssertEqual(DchShimBackend.xrayArgs(built), ["xray", "NAME"] + f.args, f.form)
        }
    }

    // MARK: - X-ray goldens

    struct Form { let form: String, args: [String], file: String, lines: Bool }

    private static func forms() throws -> [Form] {
        let data = try Data(contentsOf: root.appendingPathComponent("docs/protocol/golden/xray/forms.json"))
        let o = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(o["forms"] as? [[String: Any]]).map {
            Form(form: $0["form"] as? String ?? "", args: $0["args"] as? [String] ?? [], file: $0["file"] as? String ?? "",
                 lines: $0["lines"] as? Bool ?? false)
        }
    }

    private static func golden(_ file: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent("docs/protocol/golden/xray").appendingPathComponent(file))
    }

    /// Every golden decodes with the decoder Prosper reads that form with, to the sample's values: a decoder change
    /// that stops reading the frozen shape fails here. The folder holds exactly the files forms.json names.
    @MainActor
    func testEveryXrayGoldenDecodesWithTheProductDecoder() throws {
        let forms = try Self.forms()
        let dir = Self.root.appendingPathComponent("docs/protocol/golden/xray")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0 != "forms.json" && !$0.hasPrefix(".") }
        XCTAssertEqual(Set(files), Set(forms.map(\.file)), "one golden per form, each named in forms.json")
        var decoded: Set<String> = []

        let chapters = try Self.golden("chapters.json")
        XCTAssertEqual(XrayChapters.parse(chapters)?.map(\.title), ["Fix the login test", "And rerun the api suite"])
        XCTAssertEqual(XrayChapters.parse(chapters)?.first?.response, "Done: login fixed")
        // #2527 (dch #615): the first prompt was folded into the second's turn: response_from names the holder
        XCTAssertEqual(XrayChapters.parse(chapters)?.first?.responseFrom, "c1:120")
        XCTAssertEqual(XrayChapters.parse(chapters)?.first?.answeredWith, 2)
        XCTAssertTrue(XrayChapters.parse(chapters)?.last?.responseFrom == nil)
        XCTAssertEqual(XrayRefs.parse(chapters)?.entries.map(\.key), ["issue:#12"])
        XCTAssertEqual(XrayChapters.corpus(chapters)?.corpus, "claude")
        let panel = XrayPanelModel.parse(.chapters, (0, chapters), refs: true)
        XCTAssertEqual(panel.chapters?.count, 2)
        XCTAssertEqual(panel.anchors, ["c1:0": 1, "c1:120": 2])
        decoded.insert("chapters")

        let tasks = XrayPanelModel.parse(.tasks, (0, try Self.golden("tasks.jsonl")))
        XCTAssertTrue(tasks.outcome == .answer && tasks.final)
        let t = XrayTasks.parse(try Self.golden("tasks.jsonl"))
        XCTAssertEqual(t.schema, 1)
        XCTAssertEqual(t.tasks.map(\.title), ["Fix the login test"])
        XCTAssertEqual(t.tasks.first?.status, .active)
        XCTAssertTrue(t.tasks.first?.created != nil, "an ISO 8601 date")
        XCTAssertEqual(t.skippedLines, 0)
        XCTAssertFalse(t.partial)
        decoded.insert("tasks")

        let questions = XrayPanelModel.parse(.questions, (0, try Self.golden("questions.jsonl")))
        XCTAssertTrue(questions.outcome == .answer)
        XCTAssertEqual(questions.open, 1)
        let q = XrayTasks.parse(try Self.golden("questions.jsonl"))
        XCTAssertTrue(q.answerable)
        XCTAssertEqual(q.tasks.first?.options, ["yes", "no"])
        XCTAssertEqual(q.tasks.first?.recommended, "yes")
        XCTAssertEqual(q.tasks.first?.asker, "api")
        decoded.insert("questions")

        let m = XrayMemory.parse(try Self.golden("memory.jsonl"))
        XCTAssertEqual(m.items.map(\.title), ["Build"])
        XCTAssertEqual(m.items.first?.kind, .project)
        XCTAssertEqual(m.items.first?.body, "Run make test before a push.")
        XCTAssertTrue(m.skippedLines == 0 && !m.partial)
        decoded.insert("memory")

        let s = XraySchedules.parse(try Self.golden("schedules.jsonl").split(separator: 0x0A).map { Data($0) })
        XCTAssertEqual(s.schema, 1)
        XCTAssertEqual(s.schedules.map(\.id), ["s1"])
        XCTAssertEqual(s.schedules.first?.kind, .cron)
        XCTAssertTrue(s.schedules.first?.next != nil)
        XCTAssertFalse(s.partial)
        decoded.insert("schedules")

        let search = try XCTUnwrap(XraySearch.parse(try Self.golden("search.json")))
        XCTAssertEqual(search.hits.map(\.snippet), ["fix the login test"])
        XCTAssertTrue(search.hits.first?.at != nil)
        decoded.insert("search")

        let full = try XCTUnwrap(XrayChapterRead.parse(try Self.golden("chapter.json")))
        XCTAssertEqual(full.prompt, "Fix the login test")
        XCTAssertEqual(full.response, "Done: login fixed")
        decoded.insert("chapter")

        let ref = XrayRefStream.parse(try Self.golden("ref.jsonl"))
        XCTAssertEqual(ref.first?.key, "issue:#12")
        XCTAssertEqual(ref.mentions.map(\.line), ["see #12 for the login test"])
        XCTAssertTrue(ref.done && !ref.partial)
        XCTAssertEqual(ref.counts?.session, 1)
        decoded.insert("ref")

        let recap = try XCTUnwrap(XrayRecap.parse(try Self.golden("since.json")))
        XCTAssertEqual(recap.chapters.map(\.anchor), ["c1:0"])
        XCTAssertEqual(recap.refs.map(\.key), ["issue:#12"])
        XCTAssertTrue(recap.since != nil)
        decoded.insert("since")

        let answer = try XCTUnwrap(XrayAnswerResult.parse(try Self.golden("answer.json")))
        XCTAssertEqual(answer.answered, true)
        XCTAssertEqual(answer.told?.ok, true)
        decoded.insert("answer")

        let follow = XrayFollow(target: XrayTarget(name: "api", dir: "/Users/example/sock"))
        follow.take(try Self.golden("follow.jsonl").split(separator: 0x0A).map { Data($0) })
        XCTAssertEqual(follow.state?.chapters?.map(\.title), ["Fix the login test", "Rerun the api suite"])
        XCTAssertEqual(follow.state?.refs?.entries.map(\.key), ["issue:#12", "pull:#7"])
        XCTAssertEqual(follow.state?.tasks?.tasks.map(\.id), ["1"])
        XCTAssertEqual(follow.state?.memory?.items.map(\.id), ["m1"])
        XCTAssertEqual(follow.state?.schedules?.schedules.map(\.id), ["s1"])
        decoded.insert("follow")

        XCTAssertEqual(decoded, Set(forms.map(\.form)), "every form's golden is decoded above")
    }

    // MARK: - the kit against its stub

    /// /usr/bin/python3 -B -I check.py with `args`; `env` added. Its own pid is killed after `limit` s.
    private func runKit(_ args: [String], env: [String: String] = [:], limit: TimeInterval = 150) -> (status: Int32, out: String) {
        let p = Process(), pipe = Pipe(), done = DispatchSemaphore(value: 0), box = KitBox<Data>()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-B", "-I", Self.kit.appendingPathComponent("check.py").path] + args
        var e = ProcessInfo.processInfo.environment
        e["STUB_BREAK"] = nil
        p.environment = e.merging(env) { $1 }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        p.terminationHandler = { _ in done.signal() }
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.v = pipe.fileHandleForReading.readDataToEndOfFile(); read.signal() }
        do { try p.run() } catch { XCTFail("python3: \(error)"); return (-1, "") }
        if done.wait(timeout: .now() + limit) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            p.waitUntilExit()
            XCTFail("check.py ran past \(Int(limit)) s")
        }
        _ = read.wait(timeout: .now() + 10)
        return (p.terminationStatus, String(decoding: box.v ?? Data(), as: UTF8.self))
    }

    private static var stub: String { kit.appendingPathComponent("testdata/stub-shim.py").path }

    /// The stub passes every check it offers (exit 0); a broken copy fails the check its break is about (exit 1).
    func testKitPassesTheStubAndFailsBrokenCopies() throws {
        let good = runKit([Self.stub])
        XCTAssertEqual(good.status, 0, good.out)
        XCTAssertTrue(good.out.contains(" 0 failed,"), good.out)
        for check in ["info ", "create.name-taken", "kill.no-session", "attach.echo", "attach.detach", "xray.follow", "xray.answer"] {
            XCTAssertTrue(good.out.contains("PASS  " + check), "\(check): \(good.out)")
        }
        XCTAssertTrue(good.out.contains("SKIP  say                          not in info's verbs"), good.out)
        let broken: [(String, String, String)] = [
            ("kill-code", "kill", "FAIL  kill.no-session"),   // a wrong error code
            ("list-key", "list", "FAIL  list.row                     activity_epoch"),   // a missing key
            ("xray-type", "xray", "FAIL  xray.tasks"),   // a golden key of another JSON type
        ]
        for (brk, only, line) in broken {
            let r = runKit([Self.stub, "--only", only], env: ["STUB_BREAK": brk])
            XCTAssertEqual(r.status, 1, "\(brk): \(r.out)")
            XCTAssertTrue(r.out.contains(line), "\(brk): \(r.out)")
        }
        let prefix = runKit([Self.stub, "--only", "kill"], env: ["STUB_BREAK": "prefix-match"])   // #2498
        XCTAssertEqual(prefix.status, 1, prefix.out)
        XCTAssertTrue(prefix.out.contains("FAIL  kill.prefix"), prefix.out)
        XCTAssertTrue(prefix.out.contains("kill ap killed api (targets must match the whole name)"), prefix.out)
        XCTAssertEqual(runKit(["relative/shim"]).status, 2, "a shim path that is not absolute is refused")
    }

    /// #2497 r1 F1: a shim that ignores DCH_SOCKET_DIR (a tmux shim on its user's default server) lists that user's real
    /// sessions in the kit's fresh namespace. The kit stops at once with one setup FAIL, runs no other check after info's,
    /// and never kills the foreign row (the stub logs any kill of it to STUB_KILL_LOG).
    func testKitStopsBeforeAnyWriteWhenTheShimIgnoresItsNamespace() {
        let log = tempDir().appendingPathComponent("kills")
        let r = runKit([Self.stub], env: ["STUB_BREAK": "ignore-ns", "STUB_KILL_LOG": log.path])
        XCTAssertEqual(r.status, 1, r.out)
        XCTAssertTrue(r.out.contains("FAIL  setup                        the shim does not isolate by DCH_SOCKET_DIR (list in a fresh "
                                     + "namespace returned exit 0: [{\"name\": \"real-session\""), r.out)
        XCTAssertTrue(r.out.contains("no other check ran, so no real session was touched"), r.out)
        let checks = r.out.split(separator: "\n").filter { ["PASS  ", "FAIL  ", "SKIP  "].contains(String($0.prefix(6))) }
            .map { String($0.dropFirst(6).prefix(while: { $0 != " " })) }
        XCTAssertEqual(checks, ["info", "info.unknown-verb", "setup"], r.out)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path), "real-session was killed")
    }

    /// #2498: the reference shim over tmux (scripts/dch-shim-tmux) passes the kit: one tmux server per namespace under
    /// the kit's temp folder, gone once the kit kills what it made. Skipped where tmux is not on PATH (CI).
    func testReferenceTmuxShimPassesTheKit() throws {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let tmux = path.split(separator: ":").map { "\($0)/tmux" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        try XCTSkipIf(tmux == nil, "tmux is not on PATH")
        let shim = Self.root.appendingPathComponent("scripts/dch-shim-tmux/dch-shim-tmux").path
        // r3: every create carries the call's environment as -e K=V; one value ending in ";" (tmux's separator) must
        // not break it, and send text ending in ";" reads back whole (the kit's send.semicolon).
        let r = runKit([shim], env: ["DCH_SHIM_CONFORMANCE_SEMI": "a;"], limit: 150)
        XCTAssertEqual(r.status, 0, r.out)
        XCTAssertFalse(r.out.split(separator: "\n").contains { $0.hasPrefix("FAIL") }, r.out)
        XCTAssertTrue(r.out.contains(" 0 failed,"), r.out)
        XCTAssertTrue(r.out.contains("PASS  send.semicolon"), r.out)
        XCTAssertTrue(r.out.contains("PASS  name.semicolon"), r.out)   // a name "api;" beside "api"
    }
}
