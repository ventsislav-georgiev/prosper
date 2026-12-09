import XCTest
@testable import ProsperApp

private final class OffMainBox<T>: @unchecked Sendable { var v: T? }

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
        XCTAssertTrue(log.contains("rename api x"), log)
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
