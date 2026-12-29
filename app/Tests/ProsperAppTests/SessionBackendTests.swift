import XCTest
@testable import ProsperApp
import ProsperTerminal
import ProsperEngineKernel
@testable import ProsperDCH

private final class OffMainBox<T>: @unchecked Sendable { var v: T? }

/// #2495: counts runs of a dch argv seam (stopShellRun, viewAgentRun); with a shim none may run.
private final class DchRuns: @unchecked Sendable {
    let lock = NSLock()
    var n = 0
    var count: Int { lock.withLock { n } }
    var run: @Sendable ([String], [String: String], TimeInterval) -> Data? {
        { _, _, _ in self.lock.withLock { self.n += 1 }; return nil }
    }
}

/// #2494 (#2489 step 3a): the session backend handshake, a test dch shim's core verbs (uniform form), the verbs gate, the Settings path
/// check and the list-only poll. Every backend here is a /bin/sh script in a tempDir(); no dch runs, and every key's
/// socket dir is a tempDir().
final class SessionBackendTests: XCTestCase {
    override func tearDown() {
        SessionBackends.pathOverride = nil
        SessionBackends.resetCache()
        super.tearDown()
    }

    /// A shim script in `dir`; every call appends its argv to `dir/calls`.
    private func script(_ dir: URL, _ name: String = "shim", body: String) -> String {
        let path = dir.appendingPathComponent(name).path
        let text = "#!/bin/sh\necho \"$*\" >> '\(dir.path)/calls'\n" + body
        FileManager.default.createFile(atPath: path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o755])
        return path
    }

    private func calls(_ dir: URL) -> String {
        (try? String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
    }

    /// A shim answering the handshake with `verbs`, and list (api live since epoch 1700000000), read, kill.
    private func shim(_ dir: URL, verbs: String = #""list","attach","create","kill","rename","read","send","keys""#,
                      interface: String = "1.0", compat: String = "") -> String {
        script(dir, body: """
        case "$1" in
        info) printf '{"interface":"\(interface)","name":"test-shim","version":"0.1.0","verbs":[\(verbs)]\(compat)}\\n' ;;
        list) printf '[{"name":"api","activity_epoch":1700000000,"state":"idle"}]\\n' ;;
        read) printf '{"screen":"screen of %s","cursor":{"row":3,"col":4}}\\n' "$2" ;;
        send) echo '{}' ;;
        kill) if [ "$2" = api ]; then echo '{}'; else echo '{"error":{"code":"no_session","message":"no session"}}'; exit 1; fi ;;
        *) echo '{"error":{"code":"unsupported","message":"no such verb"}}'; exit 1 ;;
        esac
        """)
    }

    /// Off main, as every backend call runs (on main a handshake miss is never probed in line).
    private func offMain<T>(_ body: @escaping @Sendable () -> T) -> T {
        let box = OffMainBox<T>(), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.v = body(); done.signal() }
        XCTAssertEqual(done.wait(timeout: .now() + 20), .success)
        guard let v = box.v else { fatalError("offMain: no answer in 20 s") }
        return v
    }

    /// dch is the empty setting, never probed; a shim with no `info` answer keeps the required verbs only.
    func testAShimWithoutInfoOffersTheRequiredVerbsOnly() {
        XCTAssertTrue(SessionBackends.current is DchBackend, "empty setting: the bundled dch")
        let dir = tempDir()
        let path = script(dir, body: "echo 'usage: shim ...'\n")
        XCTAssertTrue(SessionBackends.handshake(path) == nil, "exit 0 without JSON is no handshake")
        let b = offMain { SessionBackends.backend(at: path) }
        XCTAssertTrue(b is DchShimBackend)
        XCTAssertFalse(b.isDefault)
        XCTAssertTrue(b.offers("list"))
        XCTAssertFalse(b.offers("status"))
    }

    // MARK: #3277: a shim without an answer is asked again after probeTimeoutTTL (the probe seam; no shim runs)

    /// The probe seam: its answers in turn (the last one stays), how often it was asked, whether ever on main.
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [BackendInfo?], n = 0, main = false
        init(_ answers: [BackendInfo?]) { self.answers = answers }
        var count: Int { lock.withLock { n } }
        var onMain: Bool { lock.withLock { main } }
        func next() -> BackendInfo? {
            lock.withLock {
                n += 1
                if Thread.isMainThread { main = true }
                return answers.count > 1 ? answers.removeFirst() : answers.first ?? nil
            }
        }
    }

    private static func answer(_ interface: String = "1.0") -> BackendInfo? {
        BackendInfo.parse(Data(#"{"interface":"\#(interface)","name":"x","version":"1","verbs":["list","status"]}"#.utf8))
    }

    /// A plain file at a fixed mtime; it is never run.
    private func asked(_ name: String = "shim") throws -> String {
        let path = tempDir().appendingPathComponent(name).path
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data()))
        try Self.setMtime(path, 5_000)
        return path
    }

    private static func setMtime(_ path: String, _ t: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: t)], ofItemAtPath: path)
    }

    private func setTTL(_ s: TimeInterval) {
        let was = DchCommand.probeTimeoutTTL
        addTeardownBlock { DchCommand.probeTimeoutTTL = was }
        DchCommand.probeTimeoutTTL = s
    }

    private func offersStatus(_ path: String, _ a: Asked) -> Bool {
        offMain { SessionBackends.backend(at: path, probe: { _ in a.next() }).offers("status") }
    }

    func testAShimWithoutAnAnswerIsNotAskedAgainWithinItsTime() throws {
        setTTL(3_600)
        let path = try asked(), a = Asked([nil, Self.answer()])
        XCTAssertFalse(offersStatus(path, a))
        XCTAssertFalse(offersStatus(path, a), "kept for the time")
        XCTAssertEqual(a.count, 1)
        try Self.setMtime(path, 6_000)
        XCTAssertTrue(offersStatus(path, a), "a new mtime is asked at once")
        XCTAssertEqual(a.count, 2)
    }

    func testAShimWithoutAnAnswerIsAskedAgainPastItsTimeAndAnAnswerStays() throws {
        setTTL(0)
        let path = try asked(), a = Asked([nil, Self.answer(), nil])
        XCTAssertFalse(offersStatus(path, a))
        XCTAssertTrue(offersStatus(path, a), "past the time it is asked again at the same mtime")
        XCTAssertTrue(offersStatus(path, a), "an answer stays for the mtime")
        XCTAssertEqual(a.count, 2)
        let newer = try asked("newer"), b = Asked([Self.answer("2.0"), nil])
        for _ in 0..<2 {
            XCTAssertTrue(offMain { SessionBackends.backend(at: newer, probe: { _ in b.next() }).isDefault }, "refused is an answer")
        }
        XCTAssertEqual(b.count, 1)
    }

    /// The outer probe ends without an answer after an overlapping one (made inside it) has kept its own.
    func testAnOverlappingAnswerIsNotWrittenOverByAFailure() throws {
        setTTL(3_600)
        let path = try asked(), good = Asked([Self.answer(), nil]), later = Asked([nil])
        _ = offMain {
            SessionBackends.backend(at: path, probe: { p in
                _ = SessionBackends.backend(at: p, probe: { _ in good.next() })
                return nil
            }).path
        }
        XCTAssertEqual(good.count, 1)
        XCTAssertTrue(offersStatus(path, later), "the answer is still there")
        XCTAssertEqual(later.count, 0)
        // The same when the file was replaced meanwhile: the old file's failure says nothing about the new one.
        let moved = try asked("moved"), new = Asked([Self.answer(), nil]), after = Asked([nil])
        _ = offMain {
            SessionBackends.backend(at: moved, probe: { p in
                try? Self.setMtime(p, 6_000)
                _ = SessionBackends.backend(at: p, probe: { _ in new.next() })
                return nil
            }).path
        }
        XCTAssertEqual(new.count, 1)
        XCTAssertTrue(offersStatus(moved, after))
        XCTAssertEqual(after.count, 0)
    }

    /// On main an expired failure starts one probe in the background and answers the required verbs at once; that probe
    /// failing too, the next one past the time is started the same way.
    func testOnMainAnExpiredFailureIsAskedInTheBackgroundOneAtATime() throws {
        XCTAssertTrue(Thread.isMainThread)
        setTTL(0)
        let path = try asked(), a = Asked([nil, nil, Self.answer()]), gate = DispatchSemaphore(value: 0)
        XCTAssertFalse(offersStatus(path, a))
        let onMain: () -> Bool = {
            SessionBackends.backend(at: path, probe: { _ in
                let i = a.next()
                if !Thread.isMainThread { _ = gate.wait(timeout: .now() + 20) }   // a mutant on main must fail, not hang
                return i
            }).offers("status")
        }
        for _ in 0..<5 { XCTAssertFalse(onMain(), "nothing waits: the required verbs meanwhile") }
        XCTAssertFalse(a.onMain, "never probed on main")
        for _ in 0..<10 { gate.signal() }
        let end = Date().addingTimeInterval(10)
        var landed = false
        while !landed, Date() < end { landed = onMain(); Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertTrue(landed, "the later answer is kept")
        XCTAssertEqual(a.count, 3, "one probe at a time")
        XCTAssertFalse(a.onMain)
    }

    func testDchVerbsComeFromItsVersion() {
        XCTAssertTrue(BackendInfo.dch(version: [1, 130, 0]).offers("passive"))
        XCTAssertFalse(BackendInfo.dch(version: [1, 129, 9]).offers("passive"))
        XCTAssertTrue(BackendInfo.dch(version: nil).offers("status"), "the 3a verbs need no gate")
        XCTAssertEqual(BackendInfo.dch(version: [1, 225, 0]).compatDch, [1, 225, 0])
    }

    func testHandshakeParse() {
        let ok = BackendInfo.parse(Data(#"{"interface":"1.2","name":"rex-shim","version":"0.4.0","verbs":["list"],"compat_dch":"1.225.0"}"#.utf8))
        XCTAssertEqual(ok?.interface, [1, 2])
        XCTAssertEqual(ok?.compatDch, [1, 225, 0])
        XCTAssertEqual(ok?.verbs, ["list"])
        for bad in [#"{"interface":"1","name":"x","verbs":[]}"#, #"{"interface":"x.0","name":"x","verbs":[]}"#,
                    #"{"interface":"12345.0","name":"x","verbs":[]}"#, #"{"interface":"1.0","name":"","verbs":[]}"#,
                    #"{"interface":"1.0","name":"x"}"#, #"["list"]"#, "dch 1.225.0"] {
            XCTAssertTrue(BackendInfo.parse(Data(bad.utf8)) == nil, bad)
        }
        XCTAssertTrue(BackendInfo.parse(Data(#"{"interface":"1.0","name":"x","verbs":[],"compat_dch":"v1"}"#.utf8))?.compatDch == nil)
    }

    func testShimAnswersListReadKillThroughTheInterface() {
        let dir = tempDir(), ns = tempDir("ns").path
        let path = shim(dir)
        let b = offMain { SessionBackends.backend(at: path) }
        XCTAssertTrue(b is DchShimBackend)
        XCTAssertFalse(b.isDefault)
        XCTAssertFalse(b.sideChannels, "Q5: list only")
        XCTAssertEqual(b.info()?.name, "test-shim")
        let key = AgentSessionKey(dir: ns, name: "api")
        XCTAssertEqual(offMain { b.list(dir: ns)?.map { $0.name } }, ["api"])
        let screen = offMain { b.read(key, ansi: true, cursor: true) }
        XCTAssertEqual(screen.map { String(decoding: $0.screen, as: UTF8.self) }, "screen of api")
        XCTAssertEqual(screen?.cursor, "\u{1b}[3;4H")
        XCTAssertEqual(screen?.noMirror, false)
        XCTAssertEqual(offMain { b.kill(key) }, true)
        XCTAssertEqual(offMain { b.kill(AgentSessionKey(dir: ns, name: "gone")) }, false)
        XCTAssertTrue(offMain { b.isLive(key) }, "live by list membership, no .sock in the dir")
        XCTAssertFalse(offMain { b.isLive(AgentSessionKey(dir: ns, name: "gone")) })
        XCTAssertEqual(offMain { b.activity(dirs: [ns]) }, [key: 1_700_000_000])
        let log = calls(dir)
        XCTAssertTrue(log.contains("read api --ansi"), log)
        XCTAssertTrue(log.contains("kill api"), log)
    }

    func testVerbsTurnAnOptionalFeatureOff() {
        let dir = tempDir(), ns = tempDir("ns").path
        let b = offMain { [path = shim(dir)] in SessionBackends.backend(at: path) }
        let key = AgentSessionKey(dir: ns, name: "api")
        XCTAssertTrue(offMain { b.status(key) } == nil, "status not declared")
        XCTAssertTrue(offMain { b.say(key, text: "hi") } == nil, "say not declared")
        XCTAssertTrue(b.followList(dir: ns) == nil, "list-follow not declared: polled")
        XCTAssertFalse(calls(dir).contains("status api"), "an undeclared verb never runs")
        XCTAssertFalse(calls(dir).contains("say api"))
        let dir2 = tempDir("declared")
        let on = offMain { [path = shim(dir2, verbs: #""list","status","list-follow""#)] in SessionBackends.backend(at: path) }
        XCTAssertEqual(on.followList(dir: ns)?.args, ["list", "--follow"])
    }

    func testANewerInterfaceMajorFallsBackToTheBundledDch() {
        let dir = tempDir()
        let b = offMain { [path = shim(dir, interface: "2.0")] in SessionBackends.backend(at: path) }
        XCTAssertTrue(b.isDefault)
        XCTAssertEqual(b.path, SessionBackends.bundledPath)
        SessionBackends.pathOverride = dir.appendingPathComponent("shim").path
        XCTAssertTrue(offMain { SessionBackends.controlBinary() } == nil, "refused: the candidate search runs as before")
    }

    func testSettingsPathIsCheckedAndFallsBack() throws {
        let dir = tempDir()
        let good = shim(dir)
        XCTAssertTrue(SessionBackends.refusal("") == nil)
        XCTAssertTrue(SessionBackends.refusal(good) == nil)
        XCTAssertEqual(SessionBackends.refusal("bin/shim"), "Not an absolute path; using the bundled dch.")
        XCTAssertEqual(SessionBackends.refusal(dir.appendingPathComponent("missing").path), "No such file; using the bundled dch.")
        XCTAssertEqual(SessionBackends.refusal(dir.path), "Not an executable file; using the bundled dch.")
        let open = script(dir, "open", body: "exit 0\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o757], ofItemAtPath: open)
        XCTAssertEqual(SessionBackends.refusal(open), "Must be owned by you or root and not writable by others; using the bundled dch.")
        for bad in ["bin/shim", open] {
            SessionBackends.pathOverride = bad
            XCTAssertTrue(SessionBackends.configuredPath == nil, bad)
            XCTAssertTrue(SessionBackends.current.isDefault, "falls back to the bundled dch")
            XCTAssertEqual(SessionBackends.current.path, SessionBackends.bundledPath)
            XCTAssertTrue(SessionBackends.controlBinary() == nil, "the candidate search runs as before")
        }
        SessionBackends.pathOverride = good
        XCTAssertEqual(SessionBackends.configuredPath, good)
        XCTAssertEqual(offMain { SessionBackends.current.path }, good)
        XCTAssertEqual(DchCommand.dchPath, SessionBackends.bundledPath, "dch argv never reach a dch shim")
        XCTAssertTrue(offMain { SessionBackends.controlBinary() } == .some(nil), "a shim: no control binary, no search")
        XCTAssertFalse(calls(dir).contains("--version"), "a shim is never probed as dch")
    }

    /// Q5: a shim's detach check is its list, not a connect to a .sock that is not there.
    func testExitIsDetachAsksTheShimsList() {
        let dir = tempDir(), ns = tempDir("ns").path
        SessionBackends.pathOverride = shim(dir)
        XCTAssertTrue(offMain { DchCommand.exitIsDetach(code: 0, name: "api", dir: ns) })
        XCTAssertFalse(offMain { DchCommand.exitIsDetach(code: 0, name: "gone", dir: ns) })
        XCTAssertFalse(offMain { DchCommand.exitIsDetach(code: 1, name: "api", dir: ns) })
    }

    /// Q5: a list-only backend's sessions show with no socket file, from list's own activity, at most every 2 s.
    func testListOnlyPollerListsWithoutSocketFiles() {
        final class Clock: @unchecked Sendable { var t: TimeInterval = 1000, lists = 0 }
        let ns = tempDir().path, clock = Clock()
        let poller = AgentIslandPoller(now: { clock.t }, dirs: { [ns] }, list: { dirs, _ in
            clock.lists += 1
            return dirs.map { AgentSession(key: AgentSessionKey(dir: $0, name: "api"), alias: "", activity: 1_700_000_000,
                                          state: .idle, agents: 0, version: "") }
        }, listOnly: { true })
        XCTAssertEqual(poller.tick()?.map(\.name), ["api"])
        XCTAssertEqual(poller.tick()?.first?.activity, nil, "unchanged: nothing published")
        clock.t += 1
        _ = poller.tick()
        XCTAssertEqual(clock.lists, 1, "not more often than every 2 s")
        clock.t += 1
        _ = poller.tick()
        XCTAssertEqual(clock.lists, 2)
        _ = poller.tick(force: true)
        XCTAssertEqual(clock.lists, 3, "a forced tick lists at once")
        let dchPoller = AgentIslandPoller(now: { clock.t }, dirs: { [ns] }, list: { _, _ in clock.lists += 1; return [] },
                                          listOnly: { false })
        _ = dchPoller.tick()
        XCTAssertEqual(clock.lists, 3, "dch: no .sock, no fork, as before")
    }

    // MARK: - #2494 routing: with a dch shim set the core call sites speak its uniform form; empty: dch's argv unchanged.

    final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var argv: [[String]] = []
        func add(_ a: [String]) { lock.withLock { argv.append(a) } }
    }

    func testIslandListReadAndSendGoToTheShim() {
        let dir = tempDir(), ns = tempDir("ns").path, rec = Recorder()
        SessionBackends.pathOverride = shim(dir)
        let key = AgentSessionKey(dir: ns, name: "api")
        XCTAssertEqual(offMain { AgentIsland.listed(dirs: [ns]).map(\.name) }, ["api"])
        let io = AgentPromptIO.live(run: { a, _ in rec.add(a); return Data() }, send: { a, _ in rec.add(a); return nil })
        XCTAssertEqual(offMain { io.read(key) }, "screen of api")
        XCTAssertTrue(offMain { io.sent(key, "hi") })
        XCTAssertEqual(offMain { io.status(key) }, "", "status not declared: nothing runs")
        XCTAssertTrue(rec.argv.isEmpty, "no dch argv while a shim is set: \(rec.argv)")
        let log = calls(dir)
        XCTAssertTrue(log.contains("list\n"), log)
        XCTAssertTrue(log.contains("read api\n"), log)
        XCTAssertTrue(log.contains("send api -- hi"), log)
        XCTAssertFalse(log.contains("--read"), log)

        SessionBackends.pathOverride = ""
        XCTAssertTrue(SessionBackends.shim == nil, "empty setting: dch")
        _ = offMain { io.read(key) }
        _ = offMain { io.sent(key, "hi") }
        XCTAssertEqual(rec.argv, [["--read", "api"], ["--send", "api", "--", "hi"]], "dch's argv unchanged")
    }

    func testWindowAttachArgvGoesToTheShim() {
        let dir = tempDir(), ns = tempDir("ns").path
        let key = AgentSessionKey(dir: ns, name: "api")
        let dch = AgentTerminalSpawn.backendAttach(key, cols: 80, rows: 24)
        XCTAssertEqual(dch.args, ["-E", "-a", "api"], "empty setting: dch's attach")
        XCTAssertEqual(dch.scrollback(500).args, ["-E", "-a", "api", "--scrollback", "500"])
        let path = shim(dir)
        SessionBackends.pathOverride = path
        let s = AgentTerminalSpawn.backendAttach(key, cols: 80, rows: 24)
        XCTAssertEqual(s.exe, path)
        XCTAssertEqual(s.args, ["attach", "api"])
        XCTAssertEqual(s.env["DCH_SOCKET_DIR"], ns)
        XCTAssertEqual(s.scrollback(500).args, ["attach", "api"], "interface 1.0 has no scrollback")
        let remote = AgentTerminalSpawn.backendAttach(AgentTerminalSpawn.remoteKey(host: "mini", name: "api"), cols: 80, rows: 24)
        XCTAssertEqual(remote.args, ["-E", "--host", "mini", "-a", "api"], "a remote session is dch's own")
    }

    func testPhoneListKillRenameAndCreateGoToTheShim() {
        let dir = tempDir()
        XCTAssertEqual(DchCommand.phoneSpawn(name: "api", command: ["zsh"], attach: true).args, ["-E", "-f", "-n", "api", "--", "zsh"])
        let path = shim(dir)
        SessionBackends.pathOverride = path
        XCTAssertEqual(offMain { DchCommand.listSessions().map(\.name) }, ["api"])
        offMain { DchCommand.kill("api") }
        XCTAssertEqual(offMain { DchCommand.setAlias("api", alias: "x") }, "Couldn't rename api: no such verb")
        let p = DchCommand.phoneSpawn(name: "api", command: ["zsh"], attach: true)
        XCTAssertEqual(p.exe, path)
        XCTAssertEqual(p.args, ["attach", "api", "--force", "--create", "--", "zsh"])
        let unnamed = DchCommand.phoneSpawn(name: nil, command: [], attach: false).args
        XCTAssertEqual(unnamed.count, 4)
        XCTAssertTrue(unnamed.first == "attach" && unnamed.last == "--" && (unnamed.dropFirst().first ?? "").hasPrefix("phone-"), "\(unnamed)")
        let log = calls(dir)
        XCTAssertTrue(log.contains("list\n"), log)
        XCTAssertTrue(log.contains("kill api\n"), log)
        XCTAssertTrue(log.contains("rename api -- x"), log)   // #2495 (QA n1): the alias after `--`
        XCTAssertFalse(log.contains("-k api") || log.contains("--ls-json"), log)
    }

    func testNewSessionAndEditorSpeakTheShimsCreate() {
        XCTAssertEqual(AgentIsland.shimCreateArgs("api", command: ["zsh"], group: "web", cwd: "/Users/example/p"),
                       ["create", "api", "--group", "web", "--cwd", "/Users/example/p", "--", "zsh"])
        let key = AgentSessionKey(dir: "/Users/example/ns", name: "edit-a")
        let viaShim = TerminalEditor.Spawn(dch: "/Users/example/shim", key: key, argv: ["/usr/bin/vi", "/Users/example/a"], env: [:], shim: true)
        XCTAssertEqual(viaShim.request(cols: 80, rows: 24).args, ["attach", "edit-a", "--create", "--", "/usr/bin/vi", "/Users/example/a"])
        let viaDch = TerminalEditor.Spawn(dch: "/Users/example/dch", key: key, argv: ["/usr/bin/vi", "/Users/example/a"], env: [:])
        XCTAssertEqual(viaDch.request(cols: 80, rows: 24).args, ["-E", "-n", "edit-a", "--", "/usr/bin/vi", "/Users/example/a"])
        var io = TerminalEditorIO.inert
        XCTAssertEqual(TerminalEditor.plan(command: "vi", path: "/Users/example/a", io: io), .refused(TerminalEditor.needsDch))
        io.shim = { "/Users/example/shim" }
        XCTAssertNotEqual(TerminalEditor.plan(command: "vi", path: "/Users/example/a", io: io), .refused(TerminalEditor.needsDch),
                          "a dch shim answers no dch gate")
    }

    /// Q4: the phone's raw ctl (dch argv) is offered for dch and for a shim whose info names compat_dch, else hidden.
    func testCtlIsOfferedForDchAndACompatShimOnly() {
        let dir = tempDir(), dir2 = tempDir("compat")
        XCTAssertEqual(SessionBackends.ctlPath(dch: "/Users/example/dch", shim: nil), "/Users/example/dch")
        XCTAssertTrue(DchCtlOps().offered(), "empty setting: dch")
        let plain = offMain { [p = shim(dir)] in SessionBackends.backend(at: p) as? DchShimBackend }
        XCTAssertTrue(SessionBackends.ctlPath(dch: "/Users/example/dch", shim: plain) == nil)
        let compat = offMain { [p = shim(dir2, compat: #","compat_dch":"1.225.0""#)] in SessionBackends.backend(at: p) as? DchShimBackend }
        XCTAssertEqual(SessionBackends.ctlPath(dch: "/Users/example/dch", shim: compat), dir2.appendingPathComponent("shim").path)
        SessionBackends.pathOverride = dir.appendingPathComponent("shim").path
        XCTAssertFalse(offMain { DchCtlOps().offered() }, "a shim without compat_dch: hidden")
        let hidden = DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, ctl: false)["ops"] as? [String] ?? []
        let shown = DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil)["ops"] as? [String] ?? []
        XCTAssertFalse(hidden.contains("ctl") || hidden.contains("ctl-cancel"), "\(hidden)")
        XCTAssertTrue(hidden.contains("create"))
        XCTAssertTrue(shown.contains("ctl") && shown.contains("ctl-cancel"))
    }

    // MARK: - #2495 (3b): the optional action, history and config verbs

    nonisolated static func info(_ verbs: Set<String>, keys: Set<String> = []) -> BackendInfo {
        BackendInfo(interface: [1, 0], name: "test-shim", version: "0.1.0", verbs: BackendInfo.required.union(verbs), compatDch: nil,
                    configKeys: keys)
    }
    static let actionVerbs: Set<String> = ["history", "revive", "stop", "restart", "pin", "unpin", "forget", "group-set",
                                           "stop-shell", "view-agent", "passive", "active", "config-set", "say"]

    func testActionArgvBecomesTheUniformFormOnlyWhenOffered() {
        let all = DchShimBackend(path: "/Users/example/shim", handshake: Self.info(Self.actionVerbs))
        let r = DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "api"))
        let revive = AgentIsland.reviveArgs(r, live: ["api"], records: [], noMessage: true) ?? []
        XCTAssertEqual(all.actArgs(revive + ["--env", "K=V", "--unset", "U"]),
                       ["revive", "api", "--as", "api-2", "--no-message", "--env", "K=V", "--unset", "U"])
        XCTAssertEqual(all.actArgs(AgentIsland.stopArgs(["api", "web"]) ?? []), ["stop", "api", "web"])
        XCTAssertEqual(all.actArgs(AgentIsland.restartArgs("api") ?? []), ["restart", "api", "--include-agents", "--force"])
        XCTAssertEqual(all.actArgs(AgentIsland.restartArgs("api", force: false) ?? []), ["restart", "api", "--include-agents"])
        XCTAssertEqual(all.actArgs(AgentIsland.pinArgs(["api"], pin: true) ?? []), ["pin", "api"])
        XCTAssertEqual(all.actArgs(AgentIsland.pinArgs(["api"], pin: false) ?? []), ["unpin", "api"])
        XCTAssertEqual(all.actArgs(AgentIsland.forgetArgs(["api"]) ?? []), ["forget", "api"])
        XCTAssertEqual(all.actArgs(AgentIsland.forgetAllArgs), ["forget", "--all"])
        XCTAssertEqual(all.actArgs(AgentIsland.groupSetArgs("api", "web") ?? []), ["group-set", "api", "web"])
        XCTAssertEqual(all.actArgs(AgentIsland.groupSetArgs("api", nil) ?? []), ["group-set", "api", "--auto"])
        XCTAssertEqual(all.actArgs(AgentIsland.killArgs("api") ?? []), ["kill", "api"])
        XCTAssertEqual(all.actArgs(AgentIsland.messageArgs(["api"], "-hi") ?? []), ["say", "api", "--", "-hi"])
        XCTAssertEqual(all.actArgs(["-m", "api", "--force"]), ["rename", "api", "--", "--force"], "QA n1: an alias that looks like a flag")
        XCTAssertEqual(all.actArgs(["create", "api", "--", "zsh"]), ["create", "api", "--", "zsh"], "3a's create passes through")
        for dchOnly in [AgentIsland.reviveAllArgs, AgentIsland.restartAllArgs, AgentIsland.restartAllForceArgs,
                        ["--restart", "api", "--include-agents", "--codex-drop-provider", "--json"], ["--xray", "api", "--json"],
                        AgentIsland.messageArgs(["api", "web"], "hi") ?? [], ["--stop", "--json"], []] {
            XCTAssertTrue(all.actArgs(dchOnly) == nil, "never dch argv to a shim: \(dchOnly)")
        }
        let core = DchShimBackend(path: "/Users/example/shim", handshake: Self.info([]))
        for verb in [AgentIsland.stopArgs(["api"]), AgentIsland.restartArgs("api"), AgentIsland.pinArgs(["api"], pin: true),
                     AgentIsland.forgetArgs(["api"]), AgentIsland.groupSetArgs("api", nil), revive] {
            XCTAssertTrue(core.actArgs(verb ?? []) == nil, "not in info's verbs: \(verb ?? [])")
        }
        XCTAssertEqual(core.actArgs(AgentIsland.killArgs("api") ?? []), ["kill", "api"], "kill is required")
    }

    func testShimActionLinesParseAndErrorsReadAsText() {
        let out = #"{"name":"api","phase":"pausing"}"# + "\n" + #"{"name":"api","result":"ok","as":"api-2","session_id":"s1","agent":"claude"}"#
            + "\n" + #"{"error":{"code":"no_session","message":"no session api"}}"# + "\n"
        let r = DchShimBackend.normalized(AgentIsland.actionResult(status: 1, output: Data(out.utf8)), kill: nil)
        XCTAssertEqual(r.json.count, 2)
        XCTAssertEqual(r.json.last?.revivedAs, "api-2")
        XCTAssertEqual(r.json.last?.agent, "claude")
        XCTAssertEqual(r.json.first?.isPhase, true)
        XCTAssertEqual(r.text, ["no session api"], "the error object's message, never its JSON")
        XCTAssertTrue(AgentIsland.killed(DchShimBackend.normalized(AgentIsland.actionResult(status: 0, output: Data("{}\n".utf8)), kill: "api")))
        let gone = DchShimBackend.normalized(AgentIsland.actionResult(status: 1, output: Data(#"{"error":{"code":"no_session","message":""}}"#.utf8)), kill: "api")
        XCTAssertTrue(AgentIsland.killGone(gone))
        XCTAssertFalse(AgentIsland.killed(gone))
    }

    func testHistoryRenameAndConfigSetGoToTheShimWhenOffered() {
        let dir = tempDir(), sock = tempDir().path
        let path = script(dir, body: """
        case "$1" in
        history) printf '[{"name":"old","cwd":"/Users/example/p","argv":["zsh"],"ended":1700000000,"end":"signal 15","pinned":true}]\\n' ;;
        *) echo '{}' ;;
        esac
        """)
        let all = DchShimBackend(path: path, handshake: Self.info(Self.actionVerbs, keys: DchShimBackend.configKeys))
        let h = offMain { all.history(dir: sock) }
        XCTAssertEqual(h?.map(\.name), ["old"])
        XCTAssertEqual(h?.first?.pinned, true)
        XCTAssertEqual(h?.first?.key.dir, sock)
        XCTAssertTrue(offMain { all.rename(AgentSessionKey(dir: sock, name: "api"), alias: "--force") } == nil)
        XCTAssertTrue(offMain { DchConfigWriter.shimSet(all, autoAllow: true, pattern: "-qa$", groups: ["Web = ^web", "QA = -qa$"], colors: []) })
        XCTAssertTrue(DchConfigWriter.shimNote(all, about: DchConfigWriter.promptKeys + DchConfigWriter.groupKeys) == nil)
        let log = calls(dir)
        XCTAssertTrue(log.contains("history\n"), log)
        XCTAssertTrue(log.contains("rename api -- --force\n"), log)
        XCTAssertTrue(log.contains("config-set auto_allow -- true\n"), log)
        XCTAssertTrue(log.contains("config-set sidekick_pattern -- -qa$\n"), log)
        XCTAssertTrue(log.contains("config-set group -- Web = ^web QA = -qa$\n"), log)
        XCTAssertTrue(log.contains("config-set group_color --\n"), log)

        let core = DchShimBackend(path: path, handshake: Self.info([]))
        XCTAssertTrue(offMain { core.history(dir: sock) } == nil)
        XCTAssertFalse(offMain { DchConfigWriter.shimSet(core, autoAllow: true, pattern: "", groups: [], colors: []) })
        XCTAssertFalse(offMain { core.configSet("auto_allow", ["true"]) })
        XCTAssertFalse(offMain { all.configSet("not_a_key", ["x"]) }, "only the four keys")
        XCTAssertEqual(calls(dir), log, "nothing ran for a verb info does not list")
    }

    /// #2495 F3: `config_keys` parses like `verbs` (absent: none); config-set sends only the keys it lists, and only a
    /// shim that lists auto_allow answers prompts itself (offering config-set alone does not say so).
    func testConfigSetSendsOnlyTheConfigKeysInfoListsAndAutoAllowDecidesWhoAnswers() {
        let parsed = BackendInfo.parse(Data(#"{"interface":"1.0","name":"x","verbs":["config-set"],"config_keys":["group","auto_allow"]}"#.utf8))
        XCTAssertEqual(parsed?.configKeys, ["group", "auto_allow"])
        XCTAssertEqual(BackendInfo.parse(Data(#"{"interface":"1.0","name":"x","verbs":["config-set"]}"#.utf8))?.configKeys, [], "absent: none")
        XCTAssertEqual(BackendInfo.parse(Data(#"{"interface":"1.0","name":"x","verbs":[],"config_keys":"auto_allow"}"#.utf8))?.configKeys, [],
                       "not an array: none")

        let dir = tempDir()
        let path = script(dir, body: "echo '{}'\n")
        let groupsOnly = DchShimBackend(path: path, handshake: Self.info(["config-set"], keys: ["group", "group_color"]))
        XCTAssertTrue(offMain { DchConfigWriter.shimSet(groupsOnly, autoAllow: true, pattern: "-qa$", groups: ["Web = ^web"], colors: ["Web = blue"]) })
        let log = calls(dir)
        XCTAssertTrue(log.contains("config-set group -- Web = ^web\n"), log)
        XCTAssertTrue(log.contains("config-set group_color -- Web = blue\n"), log)
        XCTAssertFalse(log.contains("auto_allow") || log.contains("sidekick_pattern"), "only the listed keys: \(log)")
        XCTAssertFalse(groupsOnly.answersPrompts, "config-set offered, auto_allow not listed: Prosper answers")
        XCTAssertFalse(offMain { groupsOnly.configSet("auto_allow", ["true"]) })

        let prompts = DchShimBackend(path: path, handshake: Self.info(["config-set"], keys: ["auto_allow"]))
        XCTAssertTrue(prompts.answersPrompts, "auto_allow listed: the shim answers")
        let listedNotOffered = DchShimBackend(path: path, handshake: Self.info([], keys: ["auto_allow", "group"]))
        XCTAssertFalse(listedNotOffered.answersPrompts, "no config-set: it never hears the toggle")
        XCTAssertFalse(offMain { DchConfigWriter.shimSet(listedNotOffered, autoAllow: true, pattern: "", groups: [], colors: []) })
        XCTAssertFalse(DchShimBackend(path: path, handshake: nil).answersPrompts, "no handshake yet: Prosper answers")
        let oddKey = DchShimBackend(path: path, handshake: Self.info(["config-set"], keys: ["not_a_key"]))
        XCTAssertFalse(offMain { oddKey.configSet("not_a_key", ["x"]) }, "only the four keys, whatever config_keys lists")
        XCTAssertEqual(calls(dir), log, "nothing more ran")
    }

    /// #2495 F3: the Settings rows' notes under a shim, per key it does not take; none without a shim.
    func testSettingsNotesSayPerMissingKeyWhatStaysProspers() {
        let prompts = "The dch shim does not take auto_allow: Prosper answers prompts itself."
        let groups = "The dch shim does not take sidekick_pattern, group, group_color: groups stay Prosper's own."
        let none = DchShimBackend(path: "/Users/example/shim", handshake: Self.info([]))
        XCTAssertEqual(DchConfigWriter.shimNote(none, about: DchConfigWriter.promptKeys), prompts)
        XCTAssertEqual(DchConfigWriter.shimNote(none, about: DchConfigWriter.groupKeys), groups)
        let keysButNoVerb = DchShimBackend(path: "/Users/example/shim", handshake: Self.info([], keys: DchShimBackend.configKeys))
        XCTAssertEqual(DchConfigWriter.shimNote(keysButNoVerb, about: DchConfigWriter.promptKeys), prompts, "config-set not offered")
        let some = DchShimBackend(path: "/Users/example/shim", handshake: Self.info(["config-set"], keys: ["auto_allow", "group"]))
        XCTAssertTrue(DchConfigWriter.shimNote(some, about: DchConfigWriter.promptKeys) == nil, "auto_allow taken")
        XCTAssertEqual(DchConfigWriter.shimNote(some, about: DchConfigWriter.groupKeys),
                       "The dch shim does not take sidekick_pattern, group_color: groups stay Prosper's own.")
        let prosperAll = DchShimBackend(path: "/Users/example/shim", handshake: Self.info(["config-set"], keys: ["group"]))
        XCTAssertEqual(DchConfigWriter.shimNote(prosperAll, about: DchConfigWriter.promptKeys + DchConfigWriter.groupKeys),
                       prompts + " The dch shim does not take sidekick_pattern, group_color: groups stay Prosper's own.")
        XCTAssertTrue(DchConfigWriter.shimNote(nil, about: DchConfigWriter.promptKeys + DchConfigWriter.groupKeys) == nil, "no shim: no note")
        XCTAssertTrue(DchConfigWriter.shimNote(about: DchConfigWriter.promptKeys) == nil, "the XCTest setting is empty: dch, no note")
    }

    /// #2495 F1: the window model's stop-shell and view-agent with a dch shim: its uniform form at its path in the key's
    /// namespace, the reply read as dch's; refused with the shim's reason (nothing runs) when `info` does not list the
    /// verb; an error object reads as its message. dch's argv seams never run.
    @MainActor
    func testWindowStopShellAndViewAgentGoThroughTheShimOnlyWhenOffered() async {
        let dir = tempDir(), sock = tempDir().path
        let path = script(dir, body: """
        echo "$DCH_SOCKET_DIR" > '\(dir.path)/sock'
        case "$1" in
        stop-shell) if [ "$3" = b1 ]; then echo '{"name":"api","id":"b1","result":"ok","reason":""}'; else echo '{"error":{"code":"no_session","message":"no session api"}}'; exit 1; fi ;;
        view-agent) if [ "$3" = a1 ]; then echo '{"name":"api","result":"switched","reason":"","detail":""}'; else echo '{"error":{"code":"failed","message":"no such agent"}}'; exit 1; fi ;;
        *) echo '{"error":{"code":"unsupported","message":"no such verb"}}'; exit 1 ;;
        esac
        """)
        let key = AgentSessionKey(dir: sock, name: "api"), dch = DchRuns(), m = AgentWindowModel()
        m.stopShellRun = dch.run
        m.viewAgentRun = dch.run
        let offered = DchShimBackend(path: path, handshake: Self.info(["stop-shell", "view-agent"]))
        m.backendShim = { offered }
        let stopped = await m.stopShell(key, id: "b1")
        XCTAssertTrue(stopped == nil, "ok: stopped")
        let failed = await m.stopShell(key, id: "b2")
        XCTAssertEqual(failed, "no session api", "the error object's message")
        let shown = await m.viewAgent(key, id: "a1")
        XCTAssertEqual(shown, .shown("a1"))
        let refused = await m.viewAgent(key, id: nil)
        XCTAssertEqual(refused, .refused("no such agent"), "the error object's message")
        let log = calls(dir)
        XCTAssertEqual(log, "stop-shell api b1\nstop-shell api b2\nview-agent api a1\nview-agent api main\n")
        XCTAssertEqual((try? String(contentsOfFile: dir.appendingPathComponent("sock").path, encoding: .utf8)) ?? "", sock + "\n",
                       "the key's namespace")

        let core = DchShimBackend(path: path, handshake: Self.info([]))
        m.backendShim = { core }
        let notStopped = await m.stopShell(key, id: "b1")
        XCTAssertEqual(notStopped, AgentIsland.shimRefusal)
        let notViewed = await m.viewAgent(key, id: "a1")
        XCTAssertEqual(notViewed, .refused(AgentIsland.shimRefusal))
        XCTAssertEqual(calls(dir), log, "not offered: nothing ran")
        XCTAssertEqual(dch.count, 0, "dch's argv never ran with a shim")
    }

    // MARK: - #2496 (#2489 step 3c): X-ray as the optional `xray` verb

    /// dch's X-ray argv, built by today's builders (pinned byte for byte: no shim changes them), and the same call in the
    /// `xray` verb's uniform form: `--json` dropped only in flag position, values kept, a record by its NAME.
    func testXrayArgvIsDchsAndTheShimsUniformForm() {
        let t = XrayTarget(name: "api", dir: "/Users/example/sock")
        let rows: [([String], [String], String)] = [
            (t.chaptersArgs, ["xray", "api"], "chapters"),
            (t.args("tasks"), ["xray", "api", "--tasks"], "tasks"),
            (t.args("clear"), ["xray", "api", "--clear"], "clear"),
            (t.searchArgs("--json", scope: "project"), ["xray", "api", "--search", "--json", "--scope", "project"], "a search text is a value"),
            (t.chapterArgs("c7"), ["xray", "api", "--chapter", "c7"], "chapter"),
            (t.refArgs("#12"), ["xray", "api", "--ref", "#12", "--scope", "project", "--full"], "ref"),
            (t.lightArgs("#12", budget: 900), ["xray", "api", "--ref", "#12", "--scope", "project", "--budget-ms", "300"], "light ref"),
            (t.sinceArgs(Date(timeIntervalSince1970: 1_700_000_000)), ["xray", "api", "--since", "1700000000"], "recap"),
            (t.answerArgs("q1", notify: "n"), ["xray", "api", "--answer", "q1", "-", "--notify", "n"], "answer: text on stdin"),
            (t.followArgs(tasks: true, schedules: true), ["xray", "api", "--follow", "--tasks", "--memory", "--schedules"], "follow"),
        ]
        let dch: [[String]] = [
            ["--xray", "api", "--json"], ["--xray", "api", "--tasks", "--json"], ["--xray", "api", "--clear", "--json"],
            ["--xray", "api", "--search", "--json", "--scope", "project", "--json"], ["--xray", "api", "--chapter", "c7", "--json"],
            ["--xray", "api", "--ref", "#12", "--scope", "project", "--full", "--json"],
            ["--xray", "api", "--ref", "#12", "--scope", "project", "--budget-ms", "300", "--json"],
            ["--xray", "api", "--since", "1700000000", "--json"], ["--xray", "api", "--answer", "q1", "-", "--json", "--notify", "n"],
            ["--xray", "api", "--follow", "--tasks", "--memory", "--schedules", "--json"],
        ]
        XCTAssertEqual(rows.map { $0.0 }, dch, "dch's argv unchanged")
        let shim = DchShimBackend(path: "/Users/example/shim", handshake: Self.info(["xray"]))
        for (args, form, what) in rows {
            XCTAssertEqual(DchShimBackend.xrayArgs(args), form, what)
            XCTAssertEqual(XrayPanels.routed("/Users/example/shim", args, shim: shim), form, "routed to the shim: \(what)")
            XCTAssertEqual(XrayPanels.routed("/Users/example/dch", args, shim: shim), args, "another path: dch's argv: \(what)")
            XCTAssertEqual(XrayPanels.routed("/Users/example/shim", args, shim: nil), args, "no shim: unchanged: \(what)")
        }
        XCTAssertEqual(DchShimBackend.xrayArgs(["--xray", "api-qa.json", "--json"]), ["xray", "api-qa"], "a record by its NAME")
        XCTAssertTrue(DchShimBackend.xrayArgs(["--xray", "--requests", "--json"]) == nil, "dch's all-session reader: no form")
        XCTAssertTrue(DchShimBackend.xrayArgs(["--xray", "/Users/example/api.json", "--json"]) == nil, "a path: no form")
        XCTAssertTrue(DchShimBackend.xrayArgs(["--xray", ".json", "--json"]) == nil, "no name")
        XCTAssertTrue(DchShimBackend.xrayArgs(["--xray", "api", "--search"]) == nil, "a value missing")
        XCTAssertTrue(DchShimBackend.xrayArgs(["--read", "api"]) == nil, "not X-ray")
        XCTAssertTrue(XrayPanels.routed("/Users/example/shim", ["--xray", "--requests", "--json"], shim: shim) == nil)
    }

    /// The gate: with a dch shim its `xray` verb decides (the shim's path, else nil), whatever the bundled dch is; no
    /// shim: XrayTabs.gate as before. The off reason names the shim.
    @MainActor
    func testXrayGateIsTheShimsVerbAndItsOffReasonNamesTheShim() {
        let dch = DchCommand.Binary(path: "/Users/example/dch", version: [1, 280, 0])
        let offered = DchShimBackend(path: "/Users/example/shim", handshake: Self.info(["xray"]))
        let core = DchShimBackend(path: "/Users/example/shim", handshake: Self.info([]))
        XCTAssertEqual(XrayPanels.gate(dch, shim: nil), "/Users/example/dch", "no shim: dch")
        XCTAssertTrue(XrayPanels.gate(DchCommand.Binary(path: "/Users/example/dch", version: [1, 77, 0]), shim: nil) == nil)
        XCTAssertEqual(XrayPanels.gate(dch, shim: offered), "/Users/example/shim")
        XCTAssertEqual(XrayPanels.gate(nil, shim: offered), "/Users/example/shim", "the shim's verb, not dch's probe")
        XCTAssertTrue(XrayPanels.gate(dch, shim: core) == nil, "not listed: off, never dch")
        XCTAssertTrue(XrayPanels.gate(dch, shim: DchShimBackend(path: "/Users/example/shim", handshake: nil)) == nil, "no handshake yet")

        let (gate, shimmed) = (XrayPanels.dch, XrayPanels.shimmed)
        defer { (XrayPanels.dch, XrayPanels.shimmed) = (gate, shimmed) }
        XrayPanels.dch = { nil }
        XrayPanels.shimmed = { true }
        XCTAssertEqual(AgentXrayButton.offReason(nil), AgentXrayButton.noShim)
        XrayPanels.shimmed = { false }
        XCTAssertEqual(AgentXrayButton.offReason(nil), AgentXrayButton.noDch)
        XrayPanels.shimmed = shimmed
        XCTAssertFalse(XrayPanels.shimmed(), "the XCTest setting is empty: no shim")
    }

    /// One read and one follow run against a temp shim: it gets `xray NAME FORM...` in the target's namespace and its
    /// JSON comes back as dch's would.
    func testXrayReadAndFollowReachTheShimInItsForm() throws {
        let dir = tempDir(), sock = tempDir().path
        let path = script(dir, body: """
        echo "$DCH_SOCKET_DIR" > '\(dir.path)/sock'
        case "$1 $3" in
        "xray --tasks") printf '{"schema":1,"tasks":[]}\n' ;;
        "xray --follow") printf '{"n":1}\n{"n":2}\n' ;;
        *) echo '{"error":{"code":"unsupported","message":"no such form"}}'; exit 1 ;;
        esac
        """)
        let shim = DchShimBackend(path: path, handshake: Self.info(["xray"]))
        let t = XrayTarget(name: "api", dir: sock)
        let args = try XCTUnwrap(XrayPanels.routed(path, t.args("tasks"), shim: shim))
        let r = offMain { XrayPanels.runBounded(XrayChild(), path, args, t.env, timeout: 10) }
        XCTAssertEqual(r.status, 0)
        XCTAssertEqual(String(decoding: r.out, as: UTF8.self), "{\"schema\":1,\"tasks\":[]}\n")
        let fargs = try XCTUnwrap(XrayPanels.routed(path, t.followArgs(tasks: false, schedules: false), shim: shim))
        final class Lines: @unchecked Sendable { var all: [Data] = [] }
        let lines = Lines()
        let status = offMain { XrayPanels.streamLines(XrayChild(), path, fargs, t.env) { lines.all += $0 } }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(lines.all.count, 2, "two JSON lines")
        XCTAssertEqual(calls(dir), "xray api --tasks\nxray api --follow\n")
        XCTAssertEqual((try? String(contentsOfFile: dir.appendingPathComponent("sock").path, encoding: .utf8)) ?? "", sock + "\n")
    }

    /// A shim's failure reads as its error object's message, else its code, else the exit status; never the raw JSON.

    func testShimErrorsShowTheirMessageNotTheirJSON() {
        let taken = #"{"error":{"code":"name_taken","message":"api already exists"}}"#
        XCTAssertEqual(DchShimBackend.failureText(["starting", taken], status: 1), "api already exists")
        XCTAssertEqual(DchShimBackend.failureText([#"{"error":{"code":"bad_name"}}"#], status: 1), "bad_name")
        XCTAssertEqual(DchShimBackend.failureText([#"{"error":{"code":"weird","message":""}}"#], status: 1), "failed",
                       "a code off the fixed list reads failed")
        XCTAssertEqual(DchShimBackend.failureText(["boom"], status: 2), "exit 2")
        XCTAssertTrue(DchShimBackend.decodeError(Data("[1]".utf8)) == nil)
        XCTAssertEqual(DchShimBackend.decodeError(Data(taken.utf8))?.code, "name_taken")
    }
}
