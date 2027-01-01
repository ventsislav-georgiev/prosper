import Darwin
import Foundation
import Network
import os.log
import Security
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #776: docs/protocol/golden's fixtures against a real DchSessionServer on 127.0.0.1, on a
/// kernel-picked port, so Prosper's CI holds the server to the spec any server must pass.
/// Fakes only: the list, kill and rename are recorders, the watch hub is fed by hand, and
/// attach runs a shell script that prints a repaint and echoes, never dch (#800: a create that
/// names a command runs that command instead, as dch would). Never 8771,
/// never the Tailscale address, and `onReady` is a no-op so no real dch client is swept.
final class RemoteFramesGoldenTests: XCTestCase {

    private static let golden = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/protocol/golden")

    private static let rows = [
        DchListRow(name: "alpha", alias: "Alpha", activityEpoch: 1_799_999_999, state: "working", agents: 2, cwd: "/golden/alpha",
                   model: "Opus 4.7", effort: "high"),
        DchListRow(name: "beta", alias: "", activityEpoch: 0, state: "", agents: 0),
    ]

    private var server: DchSessionServer!
    /// #3278: the same server with a TLS listener too, only in the rows that ask for it (serveTLS).
    private var secure: DchSessionServer?
    private var port: UInt16 = 0
    private let ran = Recorder()
    /// #777: the addresses the setUp server's owner check asked whois about.
    private let asked = Recorder()
    /// #1119: the sessions' socket dir every connection's exit frame probes, never the Mac's own.
    private var sockDir = ""

    /// #777: an owner check whose whois fake answers `peer` (a throw: whois unavailable) for every
    /// address, the host being user 1. The default is the phone on a personal tailnet: user 1 too.
    /// Loopback passes `allowPeer: { _ in true }` only, so it is checked like any tailnet peer.
    private static func owner(_ peer: @escaping @Sendable () throws -> TailscaleNode? = { TailscaleNode(userID: 1, name: "iphone") },
                      asked: Recorder? = nil, relax: Bool = false) -> DchOwnerCheck {
        DchOwnerCheck(whois: { ip, _ in
            asked?.add([ip])
            return TailscaleWhois(host: TailscaleNode(userID: 1, name: "mac"), peer: try peer())
        }, allowWhenDown: { relax })
    }

    override func setUpWithError() throws {
        let script = tempDir("golden-dch").appendingPathComponent("fake-dch")
        // dch's spawn args are -E [-f] [-n name] [-- command...] (DchCommand.spawnArgs). #838: a ctl --read
        // prints a screen, as dch's would. #841: a ctl --follow prints a frame and runs until it is ended. #885: a
        // session prints a line on SIGURG, as a 1.58.0 client's re-attach repaints; cat runs in the background so
        // the trap runs at once (a shell defers it until a foreground child ends), on stdin kept through fd 3. The
        // trap is set before the repaint, so a 0x07 sent on seeing the repaint always finds it.
        try ("#!/bin/sh\n[ \"$1\" = --read ] && { printf 'golden screen of %s\\n' \"$2\"; exit 0; }\n"
            + "[ \"$1\" = --follow ] && { printf 'golden follow of %s\\n' \"$2\"; exec /bin/sleep 30; }\n"
            // #1562: a ctl --xray prints one JSON line; with --follow it then runs until it is ended.
            + "[ \"$1\" = --xray ] && { printf '{\"golden\":\"xray of %s\"}\\n' \"$2\"; case \" $* \" in *\" --follow \"*) exec /bin/sleep 30;; esac; exit 0; }\n"
            + "while [ $# -gt 0 ]; do case $1 in -E|-f) shift;; -n) shift 2;; --) shift; break;; *) break;; esac; done\n"
            + "[ $# -gt 0 ] && exec \"$@\"\ntrap 'printf \"golden rearm\\r\\n\"' URG\n"
            + "printf '\\033[2J\\033[Hgolden repaint\\r\\n'\nexec 3<&0\n/bin/cat <&3 3<&- & c=$!\n"
            + "while kill -0 $c 2>/dev/null; do wait $c; done\n")
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        DchCommand.dchPathOverride = script.path
        sockDir = tempDir("x1119").path
        server = makeServer()
        try server.start()
        port = try XCTUnwrap(server.boundPort)
        XCTAssertNotEqual(port, 0)
        XCTAssertNotEqual(port, DchSessionServer.port, "never the live server's port")
    }

    private func makeServer(tls: DchTLSSetup? = nil, owner: DchOwnerCheck? = nil, signIn: DchSignIn? = nil, web: DchWeb? = nil) -> DchSessionServer {
        let ran = ran, rows = Self.rows, sockDir = sockDir
        let s = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                  allowPeer: { _ in true },
                                  owner: owner ?? Self.owner(asked: asked),
                                  configure: { c in
                                      c.listSessions = { rows }
                                      c.signIn = signIn   // #3254: nil, a build without the frames
                                      c.web = web   // #3516: as signIn
                                      c.sessionSocketDir = { sockDir }
                                      c.kill = { ran.add(["-k", $0]) }
                                      c.rename = { ran.add(["-m", $0, $1]); return nil }
                                      c.clipboard.enabled = { false }
                                      c.commands.enabled = { false }
                                  },
                                  tls: tls)
        s.queue.sync {
            s.watch.remoteDir = { "/golden" }
            s.watch.sidekick = { DchSidekickOps.Value(pattern: "", updated: 0) }
            s.watch.island(DchWatchHub.Cache(dir: "/golden", rows: rows))
        }
        return s
    }

    override func tearDown() {
        for s in [server, secure].compactMap({ $0 }) {
            s.stop()
            _ = s.isRunning
            s.queue.sync {}   // closes every connection, which SIGHUPs the fake dch
        }
        DchCommand.dchPathOverride = nil
        server = nil
        secure = nil
        super.tearDown()
    }

    // MARK: - Golden fixtures

    func testEveryGoldenFixturePassesAgainstTheServer() throws { try everyFixture(port: port) }

    /// #3278: the same set inside TLS. Its client takes only the key named in 0x18.
    func testEveryGoldenFixturePassesOverTLS() throws {
        let (port, hash) = try serveTLS()
        try everyFixture(port: port, tls: hash)
    }

    private func everyFixture(port: UInt16, tls: String? = nil) throws {
        let files = try FileManager.default.contentsOfDirectory(at: try goldenDir(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertGreaterThanOrEqual(files.count, 16, "the fixtures are read from \(Self.golden.path)")
        let info = try machineInfo(port: port, tls: tls), ops = Set(info["ops"] as? [String] ?? [])
        XCTAssertEqual(info["tls"] as? String, tls, "only a server with a TLS listener names a key")
        XCTAssertTrue(ops.contains("watch"), "the hub has a list, so every requires_op fixture runs")
        var skipped: [String] = []
        for file in files {
            let fx = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            let id = fx["id"] as? String ?? file.lastPathComponent
            // #1562: 44-47 need xray, which no XCTest server lists by default (testXrayFixturesPassWhereXrayIsListed).
            if Self.requiredOps(fx).contains("xray"), !ops.contains("xray") { skipped.append(id); continue }
            // #3254: 49 to 51 need signin_passkey, which no build lists yet (testSignInFixturesPassWhereTheFramesAre).
            if Self.requiredOps(fx).contains(DchFrame.signInOp), !ops.contains(DchFrame.signInOp) { skipped.append(id); continue }
            if Self.requiredOps(fx).contains("web_blocks"), !ops.contains("web_blocks") { skipped.append(id); continue }   // #3516: the row below
            for op in Self.requiredOps(fx) { XCTAssertTrue(ops.contains(op), "\(id) would be skipped") }
            // #838: 22 and 23 run only where create is off (testCtlFixturesAgainstAServerWithCreateOff).
            if let op = fx["unless_op"] as? String, ops.contains(op) { skipped.append(id); continue }
            do { try run(fx, port: port, tls: tls) } catch { XCTFail("\(id): \(error)") }
            for hex in fx["cleanup"] as? [String] ?? [] {
                let c = try Client(port: port, tls: tls)
                try c.send(Self.unhex(hex))
                _ = try c.frame()
            }
        }
        XCTAssertEqual(skipped, Self.createOffOnly + Self.xraySet + Self.signInSet + Self.webSet)
        let calls = ran.all
        XCTAssertTrue(calls.contains(["-k", "golden-838-18"]), "18's cleanup: \(calls)")
        for n in 26...29 { XCTAssertTrue(calls.contains(["-k", "golden-841-\(n)"]), "\(n)'s cleanup: \(calls)") }
        XCTAssertTrue(calls.contains(["-k", "golden-776-no-such-session"]), "\(calls)")
        XCTAssertTrue(calls.contains(["-m", "golden-776-no-such-session", ""]), "\(calls)")
        XCTAssertTrue(calls.contains(["-k", "golden-776"]), "the attach fixture's cleanup: \(calls)")
        // QA #625 INFO-R3-6: 14 and 15 own their session names, so a dying master of one fixture's
        // session cannot reach the next fixture.
        XCTAssertTrue(calls.contains(["-k", "golden-776-14"]), "14's cleanup: \(calls)")
        XCTAssertTrue(calls.contains(["-k", "golden-776-15"]), "15's cleanup: \(calls)")
        XCTAssertTrue(calls.contains(["-k", "golden-776-16"]), "16's cleanup: \(calls)")
        for id in ["golden-885", "golden-885-38", "golden-885-39"] { XCTAssertTrue(calls.contains(["-k", id]), "\(id): \(calls)") }
        XCTAssertFalse(calls.contains { $0.contains("-golden-776") }, "13: a dash name never reaches dch: \(calls)")
        XCTAssertFalse(calls.contains { $0.contains("golden-850-no-such-session") }, "32: an id-shaped alias never reaches dch: \(calls)")
        XCTAssertFalse(calls.contains { $0.contains("-golden-863") }, "33: a dash name with an id-shaped alias never reaches dch: \(calls)")
    }

    /// #877: fixture 02 allows the optional "cwd" (dch 1.52+), and the server sends it for a row that has one
    /// and leaves the key out (never null or "") for a row that has none.
    func testTheListCarriesCwdOnlyWhenKnown() throws {
        let fx = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(contentsOf: try goldenDir().appendingPathComponent("02-list.json"))) as? [String: Any])
        let row = try XCTUnwrap(((fx["steps"] as? [[String: Any]])?[1]["expect"] as? [String: Any])?["json"] as? [[String: Any]])
        XCTAssertEqual(row.first?["?cwd"] as? String, "string~.+")
        let c = try Client(port: port)
        try c.send(DchFrame.encode(DchFrame.list, []))
        let (type, payload) = try c.frame()
        XCTAssertEqual(type, DchFrame.listResp)
        let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: payload) as? [[String: Any]])
        XCTAssertEqual(rows.first { $0["name"] as? String == "alpha" }?["cwd"] as? String, "/golden/alpha")
        XCTAssertNil(rows.first { $0["name"] as? String == "beta" }?["cwd"], "absent, not null")
    }

    /// #1519: fixture 02 allows "model", "effort" and "activity"; the server sends each for a row that has it and leaves
    /// the key out (never null, "" or 0) for a row that has none.
    func testTheListCarriesModelEffortAndActivityOnlyWhenKnown() throws {
        let fx = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(contentsOf: try goldenDir().appendingPathComponent("02-list.json"))) as? [String: Any])
        let row = try XCTUnwrap(((fx["steps"] as? [[String: Any]])?[1]["expect"] as? [String: Any])?["json"] as? [[String: Any]])
        XCTAssertEqual(row.first?["?model"] as? String, "string~.+")
        XCTAssertEqual(row.first?["?activity"] as? String, "int")
        XCTAssertTrue(row.first?["?effort"] is String)
        let c = try Client(port: port)
        try c.send(DchFrame.encode(DchFrame.list, []))
        let (type, payload) = try c.frame()
        XCTAssertEqual(type, DchFrame.listResp)
        let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: payload) as? [[String: Any]])
        let alpha = rows.first { $0["name"] as? String == "alpha" }, beta = rows.first { $0["name"] as? String == "beta" }
        XCTAssertEqual(alpha?["model"] as? String, "Opus 4.7")
        XCTAssertEqual(alpha?["effort"] as? String, "high")
        XCTAssertEqual(alpha?["activity"] as? Int, 1_799_999_940, "floored to the minute")
        XCTAssertTrue(beta?["model"] == nil && beta?["effort"] == nil && beta?["activity"] == nil, "absent, not null")
    }

    /// The runner dch CI uses, against the same server: it must read the fixtures as this test does.
    func testPythonRunnerPassesAgainstTheServer() throws { try pythonRunnerPasses(["127.0.0.1:\(port)"]) }

    /// #3278: run.py makes the hash from the certificate by itself, so Swift and Python agree on what `tls` is.
    func testPythonRunnerPassesOverTLS() throws {
        let exe = try Self.pythonWithTLS13(), (port, hash) = try serveTLS()
        try pythonRunnerPasses(["127.0.0.1:\(port)", "--tls", hash], exe: exe)
    }

    private func pythonRunnerPasses(_ args: [String], exe: String = "/usr/bin/python3") throws {
        let (status, text) = try python([try goldenDir().appendingPathComponent("run.py").path] + args + ["--mutating"], exe: exe)
        XCTAssertEqual(status, 0, text)
        XCTAssertTrue(text.contains("server=prosper proto=1.1"), text)
        // #838: only the create-off fixtures skip on a server that allows create; #1562: and the xray set, xray being off.
        XCTAssertEqual(text.components(separatedBy: "SKIP").count - 1, Self.createOffOnly.count + Self.xraySet.count + Self.signInSet.count + Self.webSet.count, text)
        for id in Self.createOffOnly { XCTAssertTrue(text.contains("SKIP \(id): 'create' in ops"), text) }
        for id in Self.xraySet { XCTAssertTrue(text.contains("SKIP \(id): 'xray' not in ops"), text) }
        for id in Self.signInSet { XCTAssertTrue(text.contains("SKIP \(id): 'signin_passkey' not in ops"), text) }
        for id in Self.webSet { XCTAssertTrue(text.contains("SKIP \(id): 'web_blocks' not in ops"), text) }
        XCTAssertTrue(text.contains("PASS 18-ctl-read-round-trip"), text)
        XCTAssertFalse(text.contains("FAIL"), text)
        XCTAssertTrue(text.contains("OK (0 failed)"), text)
    }

    /// QA #625 INFO-6: without --mutating, run.py runs nothing that reaches dch on the server:
    /// 07 (kill), 08 (rename), 12, 14 and 15 (attach), 16 (create) are skipped, the read-only rest passes.
    func testPythonRunnerSkipsMutatingFixturesByDefault() throws {
        let (status, text) = try python([try goldenDir().appendingPathComponent("run.py").path, "127.0.0.1:\(port)"])
        XCTAssertEqual(status, 0, text)
        for id in ["07-kill-unknown-name", "08-rename-unknown-name", "12-attach-redraws", "14-attach-twice-ignored",
                   "15-session-exit-closes", "16-create-exit-closes", "18-ctl-read-round-trip",
                   "33-rename-dash-id-shaped-refused", "34-attach-padded-id-shaped-refused",
                   "35-attach-dash-name-refused", "36-create-line-separator-name-refused",
                   "37-attach-redraw-rearms", "38-attach-bom-refused", "39-attach-duplicate-name-refused"] + Self.cancelSet {
            XCTAssertTrue(text.contains("SKIP \(id): mutating"), text)
        }
        XCTAssertTrue(text.contains("PASS 13-kill-dash-refused"), text)
        XCTAssertTrue(text.contains("PASS 40-ctl-duplicate-argv-refused"), text)
        XCTAssertTrue(text.contains("PASS 41-ctl-bom-refused"), text)
        XCTAssertFalse(text.contains("FAIL"), text)
        XCTAssertEqual(ran.all, [], "no kill or rename reached the server's dch")
    }

    /// QA #625 INFO-R2: fixture 12's expect_quiet catches a server that answers resize (an empty
    /// 0x14, the likeliest wrong reply): both runners fail it against a loopback fake that does,
    /// and pass it against the same fake when resize gets no reply.
    func testBothRunnersFailFixture12WhenResizeIsAnswered() throws {
        let fx = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(contentsOf: try goldenDir().appendingPathComponent("12-attach-redraws.json"))) as? [String: Any])
        let code = """
            import json, sys
            sys.path.insert(0, sys.argv[1])
            import run
            try:
                run.run(json.loads(sys.argv[2]), ("127.0.0.1", int(sys.argv[3])), 5)
                print("PASS")
            except run.Fail as e:
                print("FAIL", e)
            """
        let fxJSON = String(decoding: try JSONSerialization.data(withJSONObject: fx), as: UTF8.self)
        for answered in [false, true] {
            let fake = try FakeServer(resizeReply: answered ? DchFrame.encode(DchFrame.ok, []) : nil)
            defer { fake.stop() }
            var swift = "PASS"
            do { try run(fx, port: fake.port) } catch { swift = "FAIL \(error)" }
            let (status, out) = try python(["-B", "-c", code, try goldenDir().path, fxJSON, "\(fake.port)"])
            XCTAssertEqual(status, 0, out)
            if answered {
                XCTAssertEqual(swift, "FAIL want no reply, got 14", "the Swift runner")
                XCTAssertTrue(out.hasPrefix("FAIL want no reply, got 0x14"), "run.py: \(out)")
            } else {
                XCTAssertEqual(swift, "PASS", "the Swift runner, resize unanswered")
                XCTAssertEqual(out, "PASS\n", "run.py, resize unanswered")
            }
        }
    }

    /// #811: fixture 08 takes dch serve's empty 0x14 or Prosper's 0x13 when `dch -m` refuses the
    /// name (the setUp server's rename takes it). Both runners pass a refusing Prosper, and fail it
    /// once the 0x13 choice is dropped: expect_one_of matches one of its frames, not any frame.
    func testBothRunnersTakeEitherRenameReplyInFixture08() throws {
        var fx = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(contentsOf: try goldenDir().appendingPathComponent("08-rename-unknown-name.json"))) as? [String: Any])
        let refusing = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                        allowPeer: { _ in true }, owner: Self.owner(),
                                        configure: { c in c.rename = { n, _ in "Couldn't rename \(n): no session: \(n)" } })
        try refusing.start()
        defer { refusing.stop(); refusing.queue.sync {} }
        let port = try XCTUnwrap(refusing.boundPort)
        let code = """
            import json, sys
            sys.path.insert(0, sys.argv[1])
            import run
            try:
                run.run(json.loads(sys.argv[2]), ("127.0.0.1", int(sys.argv[3])), 5)
                print("PASS")
            except run.Fail as e:
                print("FAIL", e)
            """
        for dropRefusal in [false, true] {
            if dropRefusal {
                var steps = try XCTUnwrap(fx["steps"] as? [[String: Any]])
                steps[1]["expect_one_of"] = [(steps[1]["expect_one_of"] as? [Any])?.first as Any]
                fx["steps"] = steps
            }
            let fxJSON = String(decoding: try JSONSerialization.data(withJSONObject: fx), as: UTF8.self)
            var swift = "PASS"
            do { try run(fx, port: port) } catch { swift = "FAIL \(error)" }
            let (status, out) = try python(["-B", "-c", code, try goldenDir().path, fxJSON, "\(port)"])
            XCTAssertEqual(status, 0, out)
            XCTAssertEqual(swift.hasPrefix("FAIL"), dropRefusal, "the Swift runner: \(swift)")
            XCTAssertEqual(out.hasPrefix("FAIL"), dropRefusal, "run.py: \(out)")
            XCTAssertEqual(out.hasPrefix("PASS"), !dropRefusal, "run.py: \(out)")
        }
    }

    /// #803: dch serve without --allow-create refuses an attach to an unknown name, so 12, 14 and
    /// 15 (each attach starts a session) need "create" as 16 does. run.py --mutating against a
    /// server whose 0x08 lists no "create" skips all four and sends no attach or create.
    func testFixturesThatStartASessionNeedCreate() throws {
        let ids = ["12-attach-redraws", "14-attach-twice-ignored", "15-session-exit-closes", "16-create-exit-closes"]
        let dir = tempDir("golden-803-fixtures")
        for id in ids {
            let src = try goldenDir().appendingPathComponent("\(id).json")
            let fx = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: src)) as? [String: Any])
            XCTAssertEqual(fx["requires_op"] as? String, "create", id)
            try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent("\(id).json"))
        }
        let fake = try FakeServer(machineInfo: ["device_id": "d", "hostname": "h", "name": "h", "server": "dch",
                                                "os": "Linux 6.8", "proto": "1.0", "ops": ["watch"]])
        defer { fake.stop() }
        let (status, text) = try python([try goldenDir().appendingPathComponent("run.py").path, "127.0.0.1:\(fake.port)",
                                          "--mutating", "--fixtures", dir.path])
        XCTAssertEqual(status, 0, text)
        for id in ids { XCTAssertTrue(text.contains("SKIP \(id): 'create' not in ops"), text) }
        XCTAssertFalse(text.contains("PASS") || text.contains("FAIL"), text)
        XCTAssertEqual(fake.seen.all, [["08"]], "only the handshake reached the server")
    }

    /// #838: ctl sits behind the same gate as attach: a peer the owner check refuses gets no frame and
    /// its 0x30 is never read, so no dch is chosen or run.
    func testARefusedPeersCtlRunsNothing() throws {
        let reached = Recorder()
        let refusing = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                        allowPeer: { _ in true },
                                        owner: Self.owner({ TailscaleNode(userID: 2, login: "bob@example.com", name: "bobs-phone") }),
                                        configure: { c in c.ctl.path = { reached.add(["ctl"]); return "/bin/echo" } })
        try refusing.start()
        defer { refusing.stop(); _ = refusing.isRunning; refusing.queue.sync {} }
        let c = try Client(port: try XCTUnwrap(refusing.boundPort))
        try c.send(DchFrame.encode(DchFrame.ctl, json: ["argv": ["--read", "alpha"]]))
        XCTAssertThrowsError(try c.frame(timeout: 5), "refused: closed with no frame") {
            XCTAssertEqual($0 as? Client.Failure, .closed)
        }
        refusing.queue.sync {}
        XCTAssertEqual(reached.all, [])
    }

    /// #1562: a server like setUp's whose ctl has --xray, so its 0x08 lists "xray"; `owner` decides who gets in, and
    /// `reached` records every ctl that got as far as choosing a dch (the setUp fake).
    private func xrayServer(_ owner: DchOwnerCheck, reached: Recorder) throws -> DchSessionServer {
        let ran = ran, rows = Self.rows, sockDir = sockDir, script = DchCommand.dchPathOverride
        let s = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {}, allowPeer: { _ in true }, owner: owner,
                                 configure: { c in
                                     c.listSessions = { rows }
                                     c.sessionSocketDir = { sockDir }
                                     c.kill = { ran.add(["-k", $0]) }
                                     c.rename = { ran.add(["-m", $0, $1]); return nil }
                                     c.clipboard.enabled = { false }
                                     c.commands.enabled = { false }
                                     c.ctl.xray = { true }
                                     c.ctl.path = { reached.add(["ctl"]); return script }
                                     c.ctl.env = { ["DCH_SOCKET_DIR": sockDir, "PATH": "/usr/bin:/bin"] }
                                 })
        try s.start()
        addTeardownBlock { s.stop(); _ = s.isRunning; s.queue.sync {} }
        return s
    }

    /// #1562 (QA677 H5): `--xray <name> --clear --json` runs only for the owner's device, as dch serve's whois gate comes
    /// before ctl (tests/serve_test.py:309-319@v1.99.0: another user's node gets not_owner, nothing run). Prosper's gate
    /// is the connection's owner check, before any byte is read; every identity it refuses gets no frame and runs no dch.
    func testXrayClearRunsOnlyForTheOwnersDevice() throws {
        let mac = TailscaleNode(userID: 1, nodeID: "nMac", name: "mac")
        let down: @Sendable () throws -> TailscaleWhois = { throw WhoisUnavailable(cause: "Tailscale isn't installed") }
        func w(_ host: TailscaleNode, _ peer: TailscaleNode?) -> @Sendable () throws -> TailscaleWhois { { TailscaleWhois(host: host, peer: peer) } }
        let cases: [(what: String, whois: @Sendable () throws -> TailscaleWhois, relax: Bool, runs: Bool)] = [
            ("the owner's phone", w(mac, TailscaleNode(userID: 1, nodeID: "nPhone", name: "iphone")), false, true),
            ("an owner whose user id is 0", w(TailscaleNode(userID: 0, nodeID: "nMac"), TailscaleNode(userID: 0, nodeID: "nPhone")), false, true),
            ("Tailscale down, let in by the relax setting", down, true, true),
            ("another user's node", w(mac, TailscaleNode(userID: 2, nodeID: "nBob", login: "bob@example.com", name: "bobs-phone")), false, false),
            ("a tagged peer", w(mac, TailscaleNode(userID: 1, nodeID: "nTag", tagged: true)), false, false),
            ("a tagged host", w(TailscaleNode(userID: 1, nodeID: "nMac", tagged: true), TailscaleNode(userID: 1, nodeID: "nPhone")), false, false),
            ("this Mac's own node", w(mac, TailscaleNode(userID: 1, nodeID: "nMac")), false, false),
            ("a peer whois gives no node id", w(mac, TailscaleNode(userID: 1)), false, false),
            ("an address Tailscale doesn't know", w(mac, nil), false, false),
            ("a negative host id, the peer's the same", w(TailscaleNode(userID: -1, nodeID: "nMac"), TailscaleNode(userID: -1, nodeID: "nPhone")), false, false),
            ("Tailscale down", down, false, false),
        ]
        for k in cases {
            let reached = Recorder(), whois = k.whois, relax = k.relax
            let s = try xrayServer(DchOwnerCheck(whois: { _, _ in try whois() }, allowWhenDown: { relax }), reached: reached)
            let c = try Client(port: try XCTUnwrap(s.boundPort))
            try c.send(DchFrame.encode(DchFrame.ctl, json: ["argv": ["--xray", "golden-1562", "--clear", "--json"]]))
            if k.runs {
                let out = try c.frame(timeout: 5), end = try c.frame(timeout: 5)
                XCTAssertEqual(out.0, DchFrame.ctlStdout, k.what)
                XCTAssertEqual(end.0, DchFrame.ctlExit, k.what)
                XCTAssertEqual(end.1, Data(#"{"exit":0}"#.utf8), k.what)
                XCTAssertEqual(reached.all, [["ctl"]], k.what)
            } else {
                XCTAssertThrowsError(try c.frame(timeout: 5), "refused, closed with no frame: \(k.what)") {
                    XCTAssertEqual($0 as? Client.Failure, .closed, k.what)
                }
                s.queue.sync {}
                XCTAssertEqual(reached.all, [], "no dch chosen: \(k.what)")
            }
        }
    }

    /// #1562: 44-47 against a server that lists xray, in both runners: --json and --clear run, a --clear without
    /// --json gets its 0x13 byte for byte and the FIN, a 0x34 during --xray --follow gets the cancel 0x33 byte for byte.
    /// 30 (unless_op xray) skips there.
    func testXrayFixturesPassWhereXrayIsListed() throws {
        let reached = Recorder()
        let s = try xrayServer(Self.owner(), reached: reached)
        let port = try XCTUnwrap(s.boundPort)
        let dir = tempDir("golden-1562-fixtures")
        for id in Self.xraySet + ["30-ctl-xray-refused"] {
            let src = try goldenDir().appendingPathComponent("\(id).json")
            try FileManager.default.copyItem(at: src, to: dir.appendingPathComponent("\(id).json"))
            guard id != "30-ctl-xray-refused" else { continue }
            let fx = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: src)) as? [String: Any])
            do { try run(fx, port: port) } catch { XCTFail("\(id): \(error)") }
            for hex in fx["cleanup"] as? [String] ?? [] {
                let c = try Client(port: port)
                try c.send(Self.unhex(hex))
                _ = try c.frame()
            }
        }
        let (status, text) = try python([try goldenDir().appendingPathComponent("run.py").path, "127.0.0.1:\(port)",
                                          "--mutating", "--fixtures", dir.path])
        XCTAssertEqual(status, 0, text)
        for id in Self.xraySet { XCTAssertTrue(text.contains("PASS \(id)"), text) }
        XCTAssertTrue(text.contains("SKIP 30-ctl-xray-refused: 'xray' in ops"), text)
        for n in [44, 45, 47] { XCTAssertTrue(ran.all.contains(["-k", "golden-1562-\(n)"]), "\(n)'s cleanup: \(ran.all)") }
        // 46 is refused before a dch is chosen: two runners times 44, 45 and 47 reached one each.
        XCTAssertEqual(reached.all.count, 6, "\(reached.all)")
    }

    /// #3254: 0x36 on a server whose build has it: the word stands in ops on the TLS port alone, 49 to 51 pass there, and 48 on the plain
    /// one. The node the owner check gives reaches the check of the frame: the recorded one gets its list, and one that whois did not
    /// vouch for gets `off`, whoever may answer.
    /// Async, so off main: the check of the frame runs there, and the clients here block their thread.
    func testSignInFixturesPassWhereTheFramesAre() async throws {
        let nobody = DchSignIn(isOn: { true }, turnOff: {}, engine: { nil })
        let (port, hash) = try serveTLS(signIn: nobody), plain = try XCTUnwrap(secure?.boundPort)
        func ops(_ port: UInt16, _ tls: String?) throws -> [String] { try machineInfo(port: port, tls: tls)["ops"] as? [String] ?? [] }
        XCTAssertTrue(try ops(port, hash).contains(DchFrame.signInOp))
        XCTAssertFalse(try ops(plain, nil).contains(DchFrame.signInOp))
        for (id, port, tls) in Self.signInSet.map({ ($0, port, hash as String?) }) + [("48-signin-unlisted-ignored", plain, nil)] {
            let fx = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: try goldenDir().appendingPathComponent("\(id).json"))) as? [String: Any])
            do { try run(fx, port: port, tls: tls) } catch { XCTFail("\(id): \(error)") }
        }
        let node = TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone")
        // #3486: with a node the same 51 says why.
        secure?.stop()
        let (keyed, its) = try serveTLS(owner: Self.owner({ node }), signIn: DchSignIn(mayAnswer: { _ in false }, confirms: { _, _ in .otherKey }))
        let c = try Client(port: keyed, tls: its)
        try c.send(DchFrame.encode(DchFrame.signIn, json: ["v": 1, "do": "confirmed", "key": String(repeating: "A", count: 43)]))
        let (kind, said) = try c.frame()
        XCTAssertEqual(kind, DchFrame.error)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: said) as? [String: Any])?["why"] as? String, "other_key")
        let phone = DchSignIn(mayAnswer: { $0.nodeID == "n-phone" }, isOn: { true }, turnOff: {}, engine: { nil })
        let all = DchSignIn(mayAnswer: { _ in true }, isOn: { true }, turnOff: {}, engine: { nil })
        for (owner, signIn, want) in [(Self.owner({ node }), phone, "14"), (Self.owner(), all, "13"),
                                      (Self.owner({ throw WhoisUnavailable(cause: "off") }, relax: true), all, "13")] {
            secure?.stop()
            let (port, hash) = try serveTLS(owner: owner, signIn: signIn), c = try Client(port: port, tls: hash)
            try c.send(DchFrame.encode(DchFrame.signIn, json: ["v": 1, "do": "list"]))
            let (type, payload) = try c.frame()
            XCTAssertEqual(String(format: "%02x", type), want, String(decoding: payload, as: UTF8.self))
        }
    }

    /// #3516: 0x39 for a device the owner check named, and the real path from its verdict to the answer. One that whois did not vouch for
    /// gets no word and `not_you`, also where Remote Terminal lets it in.
    func testWebFixturesPassForANamedDevice() async throws {
        var web = DchWeb()
        web.isOn = { true }
        web.folder = { "/golden" }
        web.blocks = { _ in [] }
        for (owner, isNamed) in [(Self.owner({ TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone") }), true), (Self.owner(), false),
                                 (Self.owner({ throw WhoisUnavailable(cause: "off") }, relax: true), false)] {
            secure?.stop()
            let s = makeServer(owner: owner, web: web)
            secure = s
            try s.start()
            let port = try XCTUnwrap(s.boundPort), ops = try machineInfo(port: port, tls: nil)["ops"] as? [String] ?? []
            XCTAssertEqual(ops.contains("web_blocks"), isNamed)
            let c = try Client(port: port, tls: nil)
            try c.send(DchFrame.encode(DchFrame.web, json: ["v": 1, "do": "list", "session": "api"]))
            let (type, payload) = try c.frame()
            XCTAssertEqual(type, isNamed ? DchFrame.ok : DchFrame.error)
            XCTAssertEqual(String(decoding: payload, as: UTF8.self).contains("not_you"), !isNamed)
            for id in Self.webSet where isNamed && !Self.lookSet.contains(id) {
                let fx = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: try goldenDir().appendingPathComponent("\(id).json"))) as? [String: Any])
                do { try run(fx, port: port, tls: nil) } catch { XCTFail("\(id): \(error)") }
            }
        }
    }

    /// #3519: a `look` over TLS, from the owner check to the answer: only there the same device gets further than `not_you`.
    /// Async, so off main, as the sign-ins above.
    func testLookFixturesPassOverTLS() async throws {
        var web = DchWeb()
        web.isOn = { true }
        web.folder = { "/golden" }
        web.blocks = { _ in [] }
        web.pictures = { true }
        web.mayLook = { $0.nodeID == "n-phone" }
        let (port, hash) = try serveTLS(owner: Self.owner({ TailscaleNode(userID: 1, nodeID: "n-phone", name: "iphone") }), web: web)
        for id in Self.lookSet {
            let fx = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: try goldenDir().appendingPathComponent("\(id).json"))) as? [String: Any])
            do { try run(fx, port: port, tls: hash) } catch { XCTFail("\(id): \(error)") }
        }
    }

    /// #852: DchSessionServer.stop (Remote Terminal turned off) cuts a running ctl with dch serve's 2 s grace
    /// (serve.c:1251@v1.45.1, :1480-1481@v1.45.1; v1.57.0 serve.c:1281-1286, :1522-1523), an agent verb's too, whose close or 0x34 gets 660 s.
    func testAServerStopCutsARunningAgentCtlWithTheShortGrace() throws {
        let dir = tempDir("golden-852-stop"), script = dir.appendingPathComponent("dch")
        try "#!/bin/sh\necho $$ > '\(dir.path)/pid'\ntrap '' TERM\nprintf 'working\\n'\nwhile :; do /bin/sleep 0.05; done\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let s = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                 allowPeer: { _ in true }, owner: Self.owner(),
                                 configure: { c in
                                     c.ctl.path = { script.path }
                                     c.ctl.env = { ["PATH": "/usr/bin:/bin"] }
                                 })
        try s.start()
        var pid: pid_t = 0
        defer {
            s.stop(); s.queue.sync {}
            if pid > 1, Darwin.kill(pid, 0) == 0 { Darwin.kill(pid, SIGKILL) }
        }
        let c = try Client(port: try XCTUnwrap(s.boundPort))
        try c.send(DchFrame.encode(DchFrame.ctl, json: ["argv": ["--say", "alpha", "--json", "--", "hi"]]))
        XCTAssertEqual(try c.frame(timeout: 5).0, DchFrame.ctlStdout)
        pid = try XCTUnwrap(pid_t((try String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        let at = Date()
        s.stop()
        s.queue.sync {}
        let end = Date() + 5
        while Darwin.kill(pid, 0) == 0, Date() < end { usleep(50_000) }
        XCTAssertNotEqual(Darwin.kill(pid, 0), 0, "SIGKILLed after the stop")
        XCTAssertLessThan(Date().timeIntervalSince(at), 4, "2 s, not 660 s")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(at), 1.9)
    }

    /// #838: a server with create off (dch serve without --allow-create; on Prosper only through the
    /// createAllowed seam): no "create" in ops, so 22 and 23 run and pass in both runners, 18 and 24
    /// (they need create) skip, and no ctl runs a dch; only 58 and 59 (#3669) ask for its version.
    func testCtlFixturesAgainstAServerWithCreateOff() throws {
        let reached = Recorder()
        let off = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                   allowPeer: { _ in true }, owner: Self.owner(),
                                   configure: { c in
                                       c.createAllowed = { false }
                                       c.ctl.path = { reached.add(["ctl"]); return nil }
                                   })
        try off.start()
        defer { off.stop(); off.queue.sync {} }
        let port = try XCTUnwrap(off.boundPort)
        let dir = tempDir("golden-838-fixtures")
        let files = try FileManager.default.contentsOfDirectory(at: try goldenDir(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("-ctl-") }
        XCTAssertEqual(files.count, 23, "17-30, 40, 41, 44-47, 58-60")
        for f in files { try FileManager.default.copyItem(at: f, to: dir.appendingPathComponent(f.lastPathComponent)) }
        let (status, text) = try python([try goldenDir().appendingPathComponent("run.py").path, "127.0.0.1:\(port)",
                                          "--mutating", "--fixtures", dir.path])
        XCTAssertEqual(status, 0, text)
        for id in ["17-ctl-listed-with-proto-1-1", "19-ctl-unlisted-flag-refused", "20-ctl-dash-name-refused",
                   "21-ctl-short-argv-refused", "25-ctl-colon-name-refused", "30-ctl-xray-refused",
                   "40-ctl-duplicate-argv-refused", "41-ctl-bom-refused",
                   "58-ctl-say-stdin-over-limit", "59-ctl-say-stdin-no-count", "60-ctl-revive-model-dash"] + Self.createOffOnly {
            XCTAssertTrue(text.contains("PASS \(id)"), text)
        }
        for id in ["18-ctl-read-round-trip", "24-ctl-spawn-cwd-missing"] + Self.cancelSet {
            XCTAssertTrue(text.contains("SKIP \(id): 'create' not in ops"), text)
        }
        for id in Self.createOffOnly {
            let fx = try XCTUnwrap(try JSONSerialization.jsonObject(
                with: Data(contentsOf: try goldenDir().appendingPathComponent("\(id).json"))) as? [String: Any])
            XCTAssertNoThrow(try run(fx, port: port), id)
        }
        XCTAssertEqual(reached.all, [["ctl"], ["ctl"]], "every refusal comes before the dch is chosen, but for 58 and 59: what --say takes is by its version (#3669)")
    }

    /// QA #625 INFO-R3-4: a session that keeps drawing and never exits fails fixture 15's
    /// expect_close in both runners within the step's deadline (1 s here), not one recv timeout
    /// after the last byte, i.e. never. Hard bounds: run.py is SIGKILLed after 15 s, and the Swift
    /// runner runs off this thread and is given 15 s before the fake is stopped under it.
    func testBothRunnersFailExpectCloseWhenTheSessionKeepsDrawing() throws {
        let fx = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(contentsOf: try goldenDir().appendingPathComponent("15-session-exit-closes.json"))) as? [String: Any])
        let fake = try FakeServer(redrawForever: true)
        defer { fake.stop() }

        let result = OSAllocatedUnfairLock(initialState: "")
        let done = DispatchSemaphore(value: 0)
        let started = Date(), port = fake.port
        Thread.detachNewThread { [self] in
            let r: String
            do { try run(fx, port: port, timeout: 1); r = "PASS" } catch { r = "FAIL \(error)" }
            result.withLock { $0 = r }
            done.signal()
        }
        if done.wait(timeout: .now() + 15) == .timedOut {
            XCTFail("the Swift runner hung on a session that keeps drawing")
            fake.stop()   // ends the stream and closes the socket, so the thread can finish
            _ = done.wait(timeout: .now() + 10)
        }
        let swiftSecs = Date().timeIntervalSince(started)
        XCTAssertEqual(result.withLock { $0 }, "FAIL the server did not close the connection", "the Swift runner")
        XCTAssertLessThan(swiftSecs, 4, "one 1 s deadline for the step, not per read")

        let code = """
            import json, sys
            sys.path.insert(0, sys.argv[1])
            import run
            try:
                run.run(json.loads(sys.argv[2]), ("127.0.0.1", int(sys.argv[3])), 1)
                print("PASS")
            except run.Fail as e:
                print("FAIL", e)
            """
        let fxJSON = String(decoding: try JSONSerialization.data(withJSONObject: fx), as: UTF8.self)
        let pyFake = try FakeServer(redrawForever: true)   // its own, whatever the Swift half did to `fake`
        defer { pyFake.stop() }
        let pyStart = Date()
        let (status, out) = try python(["-B", "-c", code, try goldenDir().path, fxJSON, "\(pyFake.port)"], kill: 15)
        let pySecs = Date().timeIntervalSince(pyStart)
        XCTAssertEqual(status, 0, "run.py was killed (it hung): \(out)")
        XCTAssertEqual(out, "FAIL the server did not close the connection\n", "run.py")
        XCTAssertLessThan(pySecs, 5, "one 1 s deadline for the step, not per read")
    }

    /// QA #627 INFO-4: both runners arm the deadline per step, not once per connection. A fake
    /// answers the 0x08 with two 0x14s, each 0.9 s after the last (0.6 of the 1.5 s step timeout):
    /// every expect step gets its frame in time, while one deadline from the connect expires
    /// before the second (1.8 s > 1.5 s). Mutants: run.py without run()'s c.arm(), the Swift
    /// runner with `end` hoisted out of the step loop; each fails here.
    func testBothRunnersArmTheDeadlinePerStep() throws {
        let fx: [String: Any] = ["id": "per-step", "steps": [["send": "08 00000000"],
                                                             ["expect": ["type": "14"]], ["expect": ["type": "14"]]]]
        let fake = try FakeServer(pacedReplies: 0.9)
        defer { fake.stop() }
        var swift = "PASS"
        do { try run(fx, port: fake.port, timeout: 1.5) } catch { swift = "FAIL \(error)" }
        XCTAssertEqual(swift, "PASS", "the Swift runner")

        let code = """
            import json, sys
            sys.path.insert(0, sys.argv[1])
            import run
            try:
                run.run(json.loads(sys.argv[2]), ("127.0.0.1", int(sys.argv[3])), 1.5)
                print("PASS")
            except run.Fail as e:
                print("FAIL", e)
            """
        let fxJSON = String(decoding: try JSONSerialization.data(withJSONObject: fx), as: UTF8.self)
        let pyFake = try FakeServer(pacedReplies: 0.9)
        defer { pyFake.stop() }
        let (status, out) = try python(["-B", "-c", code, try goldenDir().path, fxJSON, "\(pyFake.port)"], kill: 15)
        XCTAssertEqual(status, 0, out)
        XCTAssertEqual(out, "PASS\n", "run.py")
    }

    /// QA #625 INFO-7: the Swift checker and run.py's shape_ok agree, a trailing newline included
    /// (both reject it: ICU's `$` alone would accept "idle\n").
    func testSwiftAndPythonShapeChecksAgree() throws {
        let json = #"[["string~idle","idle"],["string~idle","idle\n"],["string~idle","idler"],["string~.+",""],"#
            + #"["int",1],["int",1.5],["int",true],["number",1.5],["bool",true],["bool",0],"#
            + #"[{"name":"string"},{"name":1}],[{"?a":"int"},{}],[["string"],["a",2]],[[],[1]]]"#
        let cases = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[Any]])
        let swift = cases.map { Self.mismatch($0[0], $0[1]) == nil }
        XCTAssertEqual(swift, [true, false, false, false, true, false, false, true, true, false, false, true, false, true])
        let code = "import json,sys; sys.path.insert(0, sys.argv[1]); import run; "
            + "print(json.dumps([run.shape_ok(s, v) is None for s, v in json.loads(sys.argv[2])]))"
        let (status, out) = try python(["-B", "-c", code, try goldenDir().path, json])
        XCTAssertEqual(status, 0, out)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [Bool], swift, out)
    }

    /// The shape check rejects what it should: a wrong-typed key, a missing one, a regex miss.
    func testShapeCheckRejectsMismatches() {
        let row: [String: Any] = ["name": "string", "?state": "string~working|idle|blocked|done", "?agents": "int"]
        XCTAssertNil(Self.mismatch([row], [["name": "a", "state": "idle", "agents": 2]]))
        XCTAssertNotNil(Self.mismatch([row], [["name": "a", "state": "idler"]]))
        XCTAssertNotNil(Self.mismatch([row], [["alias": "a"]]))
        XCTAssertNotNil(Self.mismatch([row], [["name": "a", "agents": true]]))
        XCTAssertNotNil(Self.mismatch(["proto": "string~1\\.[0-9]+"], ["proto": "2.0"]))
        XCTAssertNotNil(Self.mismatch(["n": "int"], ["n": 1.5]))
        XCTAssertNotNil(Self.mismatch("string~idle", "idle\n"), "a trailing newline fails, as in run.py")
        XCTAssertNil(Self.mismatch(["n": "number"], ["n": 1.5]))
    }

    // MARK: - 0x08's 1.0 keys

    /// #800: "create" and "paste_image" are always listed: 0x02 and 0x0a are served whatever the
    /// clipboard, chat, commands and watch flags say.
    func testMachineInfoListsCreateAndPasteImageAlways() {
        for flag in [false, true] {
            let ops = DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, clipboard: flag, chat: flag,
                                           commands: flag, reviveNoMessage: flag, watch: flag)["ops"] as? [String] ?? []
            XCTAssertTrue(ops.contains("create"), "\(ops)")
            XCTAssertTrue(ops.contains("paste_image"), "\(ops)")
        }
    }

    func testMachineInfoCarriesServerOsNameAndProto() throws {
        let info = DchFrame.machineInfo(deviceID: "id", hostname: "Studio", wakeId: nil)
        XCTAssertEqual(info["server"] as? String, "prosper")
        XCTAssertEqual(info["name"] as? String, "Studio", "the computer name, as hostname")
        XCTAssertEqual(info["proto"] as? String, "1.1")
        XCTAssertEqual(info["os"] as? String, DchFrame.osName)
        XCTAssertNotNil(DchFrame.osName.range(of: #"^macOS [0-9]+\.[0-9]+(\.[0-9]+)?$"#, options: .regularExpression), DchFrame.osName)
        XCTAssertEqual(DchFrame.osName, DchFrame.osLabel(ProcessInfo.processInfo.operatingSystemVersion))
        // Added only: the keys an older phone reads are as before.
        XCTAssertEqual(info["device_id"] as? String, "id")
        XCTAssertEqual(info["hostname"] as? String, "Studio")
        XCTAssertEqual(info["ops"] as? [String], DchFrame.ops)
        XCTAssertNil(info["wakeId"])
    }

    /// QA #625 INFO-8: "os" drops a zero patch and keeps a non-zero one.
    func testOsLabelDropsAZeroPatch() {
        XCTAssertEqual(DchFrame.osLabel(OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)), "macOS 15.0")
        XCTAssertEqual(DchFrame.osLabel(OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0)), "macOS 27.1")
        XCTAssertEqual(DchFrame.osLabel(OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 1)), "macOS 15.0.1")
    }

    /// The handshake over the wire: device_id present (the phone's decodeMachineInfo needs it), proto 1.x.
    func testMachineInfoOverTheWireIsProto1() throws {
        let c = try Client(port: port)
        try c.send(Data([0x08, 0, 0, 0, 0]))
        let (type, payload) = try c.frame()
        XCTAssertEqual(type, DchFrame.machineInfoResp)
        let info = try XCTUnwrap(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertFalse((info["device_id"] as? String ?? "").isEmpty)
        XCTAssertEqual((info["proto"] as? String)?.split(separator: ".").first, "1")
        XCTAssertEqual(info["server"] as? String, "prosper")
    }

    // MARK: - Owner check (#777)

    /// The phone on a personal tailnet: every golden fixture above runs through the owner check,
    /// whose whois fake answers the host's own user. This pins that the check ran (and passed).
    func testThePhonePathRunsThroughTheOwnerCheck() throws {
        let c = try Client(port: port)
        try c.send(Data([0x08, 0, 0, 0, 0]))
        XCTAssertEqual(try c.frame().0, DchFrame.machineInfoResp)
        XCTAssertEqual(asked.all.last, ["127.0.0.1"], "whois was asked about the peer's address")
    }

    /// A refused peer is decided before a byte is read: while whois is pending the connection is
    /// not started (a pipelined 0x08 and 0x03 get nothing, no handler exists), and once whois
    /// refuses it the server closes it with no frame. Then the same for every refusal cause.
    func testRefusedPeerGetsNoFrameAndIsClosed() throws {
        let release = DispatchSemaphore(value: 0)
        let handlers = Recorder()
        let pending = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                       allowPeer: { _ in true },
                                       owner: Self.owner({
                                           release.wait()
                                           return TailscaleNode(userID: 2, login: "bob@example.com", name: "bobs-phone")
                                       }),
                                       configure: { c in
                                           handlers.add(["configured"])
                                           c.listSessions = { handlers.add(["list"]); return [] }
                                       })
        defer { release.signal(); release.signal(); pending.stop(); _ = pending.isRunning; pending.queue.sync {} }
        try pending.start()
        let c = try Client(port: try XCTUnwrap(pending.boundPort))
        try c.send(Data([0x08, 0, 0, 0, 0]) + DchFrame.encode(DchFrame.list, []))
        // One byte only: a server that read anything would have drained it and close with EOF.
        let one = try Client(port: try XCTUnwrap(pending.boundPort))
        try one.send(Data([0x08]))
        XCTAssertThrowsError(try c.frame(timeout: 0.5), "nothing is read or answered while whois is pending") {
            XCTAssertEqual($0 as? Client.Failure, .timeout)
        }
        XCTAssertEqual(handlers.all, [], "no connection handler before the owner check allows")
        release.signal()
        release.signal()
        XCTAssertThrowsError(try c.frame(timeout: 5), "refused: closed with no frame") {
            XCTAssertEqual($0 as? Client.Failure, .closed)
        }
        XCTAssertEqual(one.closedByReset(), true,
                       "closed with our one byte still unread (a reset, not EOF): no byte was read")
        pending.queue.sync {}
        XCTAssertEqual(handlers.all, [], "the refused peer never got a handler")

        let causes: [(String, @Sendable () throws -> TailscaleNode?)] = [
            ("tagged peer", { TailscaleNode(userID: 1, name: "exit-node", tagged: true) }),
            ("unknown peer", { nil }),
            ("tailscale not answering", { throw WhoisUnavailable(cause: "Tailscale isn't installed") }),
            ("whois unusable", { throw WhoisUnusable(cause: "tailscale whois failed (boom)") }),
        ]
        for (name, peer) in causes {
            let s = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                     allowPeer: { _ in true }, owner: Self.owner(peer),
                                     configure: { _ in handlers.add([name]) })
            defer { s.stop(); _ = s.isRunning; s.queue.sync {} }
            try s.start()
            let c = try Client(port: try XCTUnwrap(s.boundPort))
            try? c.send(Data([0x08, 0, 0, 0, 0]))
            XCTAssertThrowsError(try c.frame(timeout: 5), name) { XCTAssertEqual($0 as? Client.Failure, .closed, name) }
        }
        XCTAssertEqual(handlers.all, [])
    }

    /// "Allow when Tailscale isn't answering" on: Tailscale not answering lets the peer in (the
    /// handshake is answered); another user is still closed with no frame.
    func testRelaxSettingLetsAnUnverifiedPeerIn() throws {
        let relaxed = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                       allowPeer: { _ in true },
                                       owner: Self.owner({ throw WhoisUnavailable(cause: "Tailscale isn't installed") }, relax: true),
                                       configure: { c in
                                           c.clipboard.enabled = { false }
                                           c.commands.enabled = { false }
                                       })
        defer { relaxed.stop(); _ = relaxed.isRunning; relaxed.queue.sync {} }
        try relaxed.start()
        let c = try Client(port: try XCTUnwrap(relaxed.boundPort))
        try c.send(Data([0x08, 0, 0, 0, 0]))
        XCTAssertEqual(try c.frame().0, DchFrame.machineInfoResp)

        let other = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                     allowPeer: { _ in true },
                                     owner: Self.owner({ TailscaleNode(userID: 2, name: "bob") }, relax: true))
        defer { other.stop(); _ = other.isRunning; other.queue.sync {} }
        try other.start()
        let o = try Client(port: try XCTUnwrap(other.boundPort))
        try? o.send(Data([0x08, 0, 0, 0, 0]))
        XCTAssertThrowsError(try o.frame(timeout: 5)) { XCTAssertEqual($0 as? Client.Failure, .closed) }
    }

    // MARK: - Peer gate and close (review round 2)

    /// The production peer gate, through the init's DEFAULT allowPeer: 127.0.0.1 is outside
    /// 100.64.0.0/10, so the connection is dropped before any frame is handled. Loopback only.
    func testDefaultPeerGateDropsANonTailscalePeer() throws {
        let gated = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {})
        defer { gated.stop(); _ = gated.isRunning; gated.queue.sync {} }
        try gated.start()
        let p = try XCTUnwrap(gated.boundPort)
        let c = try Client(port: p)
        try? c.send(Data([0x08, 0, 0, 0, 0]))   // may already fail: the server can reset first
        XCTAssertThrowsError(try c.frame(timeout: 2), "no 0x18 for a peer outside 100.64/10") {
            XCTAssertEqual($0 as? Client.Failure, .closed)
        }
        XCTAssertTrue(try c.closed(timeout: 2))
    }

    /// QA #625 INFO-1: the default peer gate takes IPv4 in 100.64.0.0/10 only; IPv6 fails closed,
    /// Tailscale's own fd7a:115c:a1e0::/48 and a v4-mapped CGNAT address included.
    func testPeerGateRefusesIPv6AndAddressesOutsideTheRange() throws {
        func peer(_ host: NWEndpoint.Host) -> Bool {
            DchSessionServer.isTailscalePeer(NWConnection(to: .hostPort(host: host, port: 9), using: .tcp))
        }
        XCTAssertTrue(peer(.ipv4(try XCTUnwrap(IPv4Address("100.100.1.2")))))
        XCTAssertFalse(peer(.ipv4(try XCTUnwrap(IPv4Address("100.128.0.1")))))
        XCTAssertFalse(peer(.ipv4(try XCTUnwrap(IPv4Address("127.0.0.1")))))
        XCTAssertFalse(peer(.ipv6(try XCTUnwrap(IPv6Address("fd7a:115c:a1e0::1")))))
        XCTAssertFalse(peer(.ipv6(try XCTUnwrap(IPv6Address("::ffff:100.100.1.2")))))
        XCTAssertFalse(peer(.ipv6(.loopback)))
    }

    /// QA #625 F1: a failed spawn's 0x13 reaches the wire before the close (it is the final
    /// message), with user copy, and a frame pipelined behind the attach is never answered.
    /// QA #625 INFO-R1: nor handled: close() empties the buffer, so drain() stops at the attach.
    func testFailedSpawnSendsItsErrorBeforeTheClose() throws {
        let lists = Recorder()
        let failing = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                       allowPeer: { _ in true }, owner: Self.owner(),
                                       configure: { c in
                                           c.listSessions = { lists.add(["list"]); return [] }
                                           c.spawn = { _, _, _, _, _, _ in throw PtyChild.PtyError.forkFailed }
                                       })
        defer { failing.stop(); _ = failing.isRunning; failing.queue.sync {} }
        try failing.start()
        let c = try Client(port: try XCTUnwrap(failing.boundPort))
        try c.send(DchFrame.encode(DchFrame.attach, json: ["name": "golden-776", "cols": 80, "rows": 24])
                   + DchFrame.encode(DchFrame.list, []))
        let (type, payload) = try c.frame()
        XCTAssertEqual(type, DchFrame.error)
        let message = (try JSONSerialization.jsonObject(with: payload) as? [String: Any])?["message"] as? String
        XCTAssertEqual(message, DchConnection.spawnFailed)
        XCTAssertEqual(message, "Could not start the session: the Mac could not open a terminal.")
        XCTAssertThrowsError(try c.frame(), "then the close, and no 0x11 for the pipelined list") {
            XCTAssertEqual($0 as? Client.Failure, .closed)
        }
        failing.queue.sync {}   // drain() ran before the close reached the wire; this only orders the read
        XCTAssertEqual(lists.all, [], "the list pipelined behind the failed attach is never handled")
    }

    /// QA #625 F1-R2: today's behaviour, pinned so that answering after a client's FIN is a
    /// deliberate spec change. The client sends 0x08 and shuts its write side; the reply waits
    /// for a dch probe (made slow here; 0.25 s at most), the FIN closes first, no 0x18 comes.
    func testHalfCloseDropsAPendingReply() throws {
        let slow = DchSessionServer(bindHost: { "127.0.0.1" }, port: 0, retryBase: 60, onReady: {},
                                    allowPeer: { _ in true }, owner: Self.owner(),
                                    configure: { c in
                                        c.ops.binary = { Thread.sleep(forTimeInterval: 1); return nil }
                                        // QA #625 INFO-R3-6: 0x08 reads these; never the live Preferences.
                                        c.clipboard.enabled = { false }
                                        c.commands.enabled = { false }
                                    })
        defer { slow.stop(); _ = slow.isRunning; slow.queue.sync {} }
        try slow.start()
        let c = try Client(port: try XCTUnwrap(slow.boundPort))
        try c.send(Data([0x08, 0, 0, 0, 0]))
        c.shutdownWrite()
        XCTAssertThrowsError(try c.frame(timeout: 2), "the FIN closes the connection before the 0x18") {
            XCTAssertEqual($0 as? Client.Failure, .closed)
        }
    }

    /// QA #625 INFO-R3-6: attach on a watch connection, over the wire, is refused with the
    /// spec's text, "watch connections cannot attach or create" (golden can't express it).
    func testAttachOnAWatchConnectionIsRefusedWithItsMessage() throws {
        let c = try Client(port: port)
        try c.send(DchFrame.encode(DchFrame.watch, Array("{}".utf8)))
        XCTAssertEqual(try c.frame().0, DchFrame.listResp, "the watch snapshot")
        try c.send(DchFrame.encode(DchFrame.attach, json: ["name": "golden-776-watch", "cols": 80, "rows": 24]))
        var f = try c.frame()
        while f.0 != DchFrame.error { f = try c.frame() }   // the frames before it depend on other ops
        XCTAssertEqual((try JSONSerialization.jsonObject(with: f.1) as? [String: Any])?["message"] as? String,
                       "watch connections cannot attach or create")
    }

    /// The session's program exits: 0x12 exit {"code"} reaches the wire, then the close. Golden 15
    /// pins the close only (its pty output has no fixed frame count); this pins the 0x12.
    func testSessionExitSendsExitBeforeTheClose() throws {
        let c = try Client(port: port)
        try c.send(DchFrame.encode(DchFrame.attach, json: ["name": "golden-776-exit", "cols": 80, "rows": 24]))
        XCTAssertEqual(try c.frame().0, DchFrame.data, "the repaint")
        try c.send(DchFrame.encode(DchFrame.data, Array("exit\r\u{04}".utf8)))   // the fake's cat reads the ^D: EOF
        var f = try c.frame()
        while f.0 == DchFrame.data { f = try c.frame() }
        XCTAssertEqual(f.0, DchFrame.exit)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: f.1) as? [String: Any])?["code"] as? Int, 0)
        XCTAssertTrue(try c.closed(), "then the FIN")
    }

    // MARK: - #1119: the exit frame's "why":"detach"

    /// A create whose fake child runs `command` under `name`; the 0x12 payload's literal bytes, after the close.
    private func exitPayload(_ name: String, _ command: [String]) throws -> [UInt8] {
        let c = try Client(port: port)
        try c.send(DchFrame.encode(DchFrame.create, json: ["name": name, "command": command, "cols": 80, "rows": 24]))
        var f = try c.frame()
        while f.0 == DchFrame.data { f = try c.frame() }
        XCTAssertEqual(f.0, DchFrame.exit, name)
        XCTAssertTrue(try c.closed(), "then the FIN")
        return [UInt8](f.1)
    }

    /// A unix listener at `<sockDir>/<file>` that never accepts: a connect lands in its backlog and then reads
    /// nothing, as a live dch master's socket. Closed at teardown unless `keep` is false (then the caller closes it);
    /// its file stays either way (the tempDir goes).
    @discardableResult
    private func listener(_ file: String, keep: Bool = true) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let p = Array("\(sockDir)/\(file)".utf8CString)
        guard p.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            XCTFail("\(sockDir)/\(file) does not fit sun_path")
            throw Client.Failure.connect
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in p.withUnsafeBytes { raw.copyMemory(from: $0) } }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard fd >= 0, bound == 0, listen(fd, 8) == 0 else { Darwin.close(fd); throw Client.Failure.connect }
        if keep { addTeardownBlock { Darwin.close(fd) } }
        return fd
    }

    private static let detach = Array(#"{"code":0,"why":"detach"}"#.utf8)
    private static let exit0 = Array(#"{"code":0}"#.utf8)

    /// The client exited 0 and the session's master still takes a connect: a detach (a `dch -d api` on the Mac).
    /// Parent: {"code":0} for every exit (the payload was ["code": code]).
    func testExitWithTheSessionStillThereIsADetach() throws {
        try listener("api.sock")
        XCTAssertEqual(try exitPayload("api", ["/bin/sh", "-c", "exit 0"]), Self.detach)
    }

    /// The session ended: its master unlinked the socket before its client saw the close.
    func testExitWithNoSocketIsNoDetach() throws {
        XCTAssertEqual(try exitPayload("api", ["/bin/sh", "-c", "exit 0"]), Self.exit0)
    }

    /// dch #230: a SIGKILLed master leaves its socket file and refuses the connect: an exit, not a detach (dch
    /// 1.60.0's stat said detach).
    func testKilledMasterWithItsSocketFileLeftIsNoDetach() throws {
        Darwin.close(try listener("api.sock", keep: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(sockDir)/api.sock"), "the file outlives the listener")
        XCTAssertEqual(try exitPayload("api", ["/bin/sh", "-c", "exit 0"]), Self.exit0)
    }

    /// dch #271: a dying master takes the connect and then closes it within 100 ms: no detach.
    func testMasterThatClosesTheProbeIsNoDetach() throws {
        let fd = try listener("api.sock")
        let accepted = expectation(description: "the probe was accepted and closed")
        DispatchQueue.global().async {
            var pf = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pf, 1, 10_000) > 0 else { return }
            let a = accept(fd, nil, nil)
            if a >= 0 { Darwin.close(a); accepted.fulfill() }
        }
        XCTAssertEqual(try exitPayload("api", ["/bin/sh", "-c", "exit 0"]), Self.exit0)
        wait(for: [accepted], timeout: 5)
    }

    /// The client exited non-zero (dch refused the attach, or the session's program set it): never a detach,
    /// even with the master still there.
    func testNonZeroExitIsNoDetach() throws {
        try listener("api.sock")
        XCTAssertEqual(try exitPayload("api", ["/bin/sh", "-c", "exit 3"]), Array(#"{"code":3}"#.utf8))
    }

    /// A killed child (SIGKILL: 128+9) is never a detach, even with the master still there.
    func testKilledChildIsNoDetach() throws {
        try listener("api.sock")
        XCTAssertEqual(try exitPayload("api", ["/bin/sh", "-c", "kill -9 $$"]), Array(#"{"code":137}"#.utf8))
    }

    /// A create with an empty name (dch picks one) has no socket to probe: never `<dir>/.sock`, live here.
    func testNamelessCreateIsNoDetach() throws {
        try listener(".sock")
        XCTAssertEqual(try exitPayload("", ["/bin/sh", "-c", "exit 0"]), Self.exit0)
    }

    /// A refused attach (0x13) runs no child and sends no 0x12 at all, the master being there or not.
    func testRefusedAttachSendsNoExit() throws {
        try listener("-x.sock")
        let c = try Client(port: port)
        try c.send(DchFrame.encode(DchFrame.attach, json: ["name": "-x", "cols": 80, "rows": 24]))
        XCTAssertEqual(try c.frame().0, DchFrame.error)
        XCTAssertThrowsError(try c.frame(timeout: 1), "no 0x12 follows the refusal") {
            XCTAssertEqual($0 as? Client.Failure, .timeout)
        }
    }

    /// #803: a create's command reaches dch after "--", so ["-kl"] is a command, never dch's
    /// kill-all flag; a create with no command (and an attach) gets no "--". A stand-in dch
    /// records its argv, one word per line, and exits.
    func testCreateCommandFollowsDashDash() throws {
        let script = tempDir("golden-803").appendingPathComponent("argv-dch")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"$0.argv\"\nexit 0\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        DchCommand.dchPathOverride = script.path
        let cases: [(UInt8, [String: Any], [String])] = [
            (DchFrame.create, ["name": "golden-803", "command": ["-kl"], "cols": 80, "rows": 24],
             ["-E", "-n", "golden-803", "--", "-kl"]),
            (DchFrame.create, ["name": "golden-803-bare", "cols": 80, "rows": 24], ["-E", "-n", "golden-803-bare"]),
            (DchFrame.create, ["name": "golden-803-empty", "command": [String](), "cols": 80, "rows": 24],
             ["-E", "-n", "golden-803-empty"]),
            (DchFrame.attach, ["name": "golden-803-attach", "cols": 80, "rows": 24], ["-E", "-f", "-n", "golden-803-attach"]),
        ]
        for (type, body, want) in cases {
            try? FileManager.default.removeItem(atPath: script.path + ".argv")
            let c = try Client(port: port)
            try c.send(DchFrame.encode(type, json: body))
            var f = try c.frame()
            while f.0 == DchFrame.data { f = try c.frame() }
            XCTAssertEqual(f.0, DchFrame.exit, "\(body)")
            XCTAssertTrue(try c.closed(), "\(body)")
            let argv = try String(contentsOfFile: script.path + ".argv", encoding: .utf8)
            XCTAssertEqual(argv.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init),
                           want, "\(body)")
        }
    }

    /// Once closed, a connection reads nothing more: a valid list frame ingested after close()
    /// is neither handled nor answered.
    func testNothingIsReadAfterClose() {
        let queue = DispatchQueue(label: "test.dchconn.golden")
        let conn = DchConnection(conn: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), listener: .plain, queue: queue,
                                 log: Logger(subsystem: "test", category: "dch"), onClose: { _ in })
        let sent = Recorder(), lists = Recorder()
        conn.sendOverride = { f in sent.add([f.map { String(format: "%02x", $0) }.joined()]) }
        conn.listSessions = { lists.add(["list"]); return Self.rows }
        queue.sync { conn.ingest(DchFrame.encode(DchFrame.list, [])) }
        XCTAssertEqual(lists.all.count, 1, "the seam answers a list while open")
        XCTAssertEqual(sent.all.count, 1)
        queue.sync {
            conn.close()
            conn.ingest(DchFrame.encode(DchFrame.list, []))
        }
        XCTAssertEqual(lists.all.count, 1, "no list handled after close")
        XCTAssertEqual(sent.all.count, 1, "nothing sent after close")
    }

    // MARK: - Framing

    /// The layout: type, u32 big-endian length, payload.
    func testFrameLayoutIsTypeThenBigEndianLength() {
        XCTAssertEqual([UInt8](DchFrame.encode(0x11, [1, 2, 3])), [0x11, 0, 0, 0, 3, 1, 2, 3])
        XCTAssertEqual([UInt8](DchFrame.encode(0x10, [UInt8](repeating: 7, count: 0x0102_03)).prefix(5)), [0x10, 0, 1, 2, 3])
    }

    /// Receive guard on the wire: a length of exactly 256 MiB waits for its payload, one more
    /// answers 0x13 "frame too large" and then closes. The error goes as the final message and
    /// the cancel waits for it: an immediate cancel dropped it before #776.
    func testReceiveGuardIs256MiBOnTheWire() throws {
        XCTAssertEqual(DchFrame.maxRequestFrame, 256 << 20)
        let at = try Client(port: port)
        try at.send(Data([0x10]) + Self.be32(DchFrame.maxRequestFrame))
        XCTAssertThrowsError(try at.frame(timeout: 0.5), "a length at the guard is accepted: nothing comes back") {
            XCTAssertEqual($0 as? Client.Failure, .timeout)
        }
        let past = try Client(port: port)
        try past.send(Data([0x10]) + Self.be32(DchFrame.maxRequestFrame + 1) + Data(repeating: 0x61, count: 4096))
        let (type, payload) = try past.frame()
        XCTAssertEqual(type, DchFrame.error, "Prosper's 0x13 reaches the wire before the close")
        XCTAssertEqual((try JSONSerialization.jsonObject(with: payload) as? [String: Any])?["message"] as? String, "frame too large")
        XCTAssertTrue(try past.closed(), "then the server closes, and nothing else comes")
        XCTAssertTrue(try at.closed(timeout: 0.2) == false, "the one at the guard is still open")
    }

    /// Send limit, where the code has one: 8 MiB, the phone's maxFrame. The library reply is
    /// refused past it rather than sent (DchFrame.maxFrame also bounds clipboardList).
    func testSendLimitIs8MiBWhereTheCodeChecksIt() throws {
        XCTAssertEqual(DchFrame.maxFrame, 8 << 20)
        XCTAssertEqual(DchLibraryOps.maxReply, DchFrame.maxFrame)
        let fits = DchLibraryOps.encode(["etag": "e", "pad": String(repeating: "x", count: DchFrame.maxFrame - 64)])
        XCTAssertEqual(fits.first, DchFrame.libraryResp)
        XCTAssertLessThanOrEqual(fits.count - 5, DchFrame.maxFrame)
        let over = DchLibraryOps.encode(["etag": "e", "pad": String(repeating: "x", count: DchFrame.maxFrame)])
        XCTAssertEqual(over.first, DchFrame.error)
    }

    // MARK: - run.py --tls (#3278)

    /// Another key: exit 3 and not one byte inside TLS, in main and in a fixture's own connection. The wrong hash begins
    /// with "-", as one in 64 does. The right hash against the same peer shows that the peer would have seen a frame.
    func testPythonRunnerSendsNothingToAnotherKey() throws {
        let exe = try Self.pythonWithTLS13(), (key, hash) = try Self.madeKey(), peer = try TLSPeer(key: key)
        defer { peer.stop() }
        let runPy = try goldenDir().appendingPathComponent("run.py").path, other = "-" + String(repeating: "A", count: 42)
        let (status, text) = try python([runPy, "127.0.0.1:\(peer.port)", "--tls", other, "--timeout", "15"], exe: exe)
        XCTAssertEqual(status, 3, text)
        XCTAssertEqual(text, "WRONG KEY: the server shows another key: want \(other), got \(hash). Nothing was sent to it.\n")
        XCTAssertTrue(peer.ended(1), "the connection is closed")
        XCTAssertEqual(peer.bytes, Data())

        let code = """
            import sys
            sys.path.insert(0, sys.argv[1])
            import run
            try:
                run.run({"steps": [{"send": "08 00000000"}]}, ("127.0.0.1", int(sys.argv[2])), 15, sys.argv[3])
            except run.WrongKey:
                print("WRONG")
            """
        let (_, out) = try python(["-B", "-c", code, try goldenDir().path, "\(peer.port)", other], exe: exe)
        XCTAssertEqual(out, "WRONG\n")
        XCTAssertTrue(peer.ended(2), "the connection is closed")
        XCTAssertEqual(peer.bytes, Data())

        let right = try python([runPy, "127.0.0.1:\(peer.port)", "--tls", hash, "--timeout", "5"], exe: exe)
        XCTAssertEqual(right.0, 2, right.1)
        XCTAssertEqual(right.1, "FAIL handshake: timed out waiting for a frame\n")
        XCTAssertEqual(peer.bytes, Data([0x08, 0, 0, 0, 0]))
    }

    /// The plain port behind --tls, and a peer that takes the connection and says nothing: an error, no hang.
    func testPythonRunnerFailsWithTLSOnAPlainPort() throws {
        let exe = try Self.pythonWithTLS13(), (_, hash) = try Self.madeKey(), silent = try SilentPeer()
        for port in [port, silent.port] {
            let (status, text) = try python([try goldenDir().appendingPathComponent("run.py").path, "127.0.0.1:\(port)",
                                             "--tls", hash, "--timeout", "1"], exe: exe, kill: 15)
            XCTAssertEqual(status, 2, text)
            XCTAssertTrue(text.hasPrefix("FAIL handshake: "), text)
        }
        XCTAssertEqual(ran.all, [])
    }

    func testPythonRunnerRefusesAHashOfTheWrongFormAtTheStart() throws {
        let good = try Self.madeKey().hash
        for hash in ["", String(good.dropLast()), good + "A", String(good.dropLast()) + "=", "--mutating"] {
            let (status, text) = try python([try goldenDir().appendingPathComponent("run.py").path, "127.0.0.1:\(port)", "--tls", hash])
            XCTAssertEqual(status, 2, text)
            XCTAssertTrue(text.contains("HASH is the 43 characters of `tls` in the 0x18 reply"), text)
        }
        XCTAssertEqual(asked.all, [], "it connected")
    }

    /// macOS's own python3 has an ssl module without TLS 1.3.
    func testPythonRunnerSaysWhenItsPythonHasNoTLS13() throws {
        try XCTSkipIf(Self.hasTLS13("/usr/bin/python3"), "/usr/bin/python3 has TLS 1.3 here")
        let (status, text) = try python([try goldenDir().appendingPathComponent("run.py").path, "127.0.0.1:\(port)",
                                         "--tls", try Self.madeKey().hash])
        XCTAssertEqual(status, 2, text)
        XCTAssertTrue(text.hasPrefix("FAIL --tls: this Python has no TLS 1.3"), text)
        XCTAssertEqual(asked.all, [], "it connected")
    }

    /// run.py reads the key out of Prosper's certificate, and refuses one that is cut, has a byte too many, or has any
    /// length on the way to the key one off.
    func testPythonRunnerReadsOnlyAWholeCertificate() throws {
        let (key, hash) = try Self.madeKey()
        let point = try XCTUnwrap(SecKeyCopyPublicKey(key).flatMap { SecKeyCopyExternalRepresentation($0, nil) } as Data?)
        let cert = try XCTUnwrap(MacKeyCertificate.der(point: point) { _ in Data(repeating: 7, count: 70) })
        let code = """
            import sys
            sys.path.insert(0, sys.argv[1])
            import run
            cert = bytes.fromhex(sys.argv[2])
            def read(c):
                try:
                    return run.key_hash(c)
                except run.Fail:
                    return "refused"
            def lengths(at, end, path):
                i = 0
                while at < end:
                    n, head = cert[at + 1], 2
                    if n > 127:
                        head += n & 127
                        n = int.from_bytes(cert[at + 2:at + head], "big")
                    yield from range(at + 1, at + head)
                    if path and path[0] == i:
                        yield from lengths(at + head, at + head + n, path[1:])
                    at, i = at + head + n, i + 1
            print(read(cert))
            print({read(cert[:n]) for n in range(len(cert))}, read(cert + b"\\0"))
            at = list(lengths(0, len(cert), [0, 0, 6]))
            print(len(at) > 12, {read(cert[:i] + bytes([(cert[i] + d) % 256]) + cert[i + 1:]) for i in at for d in (1, 255)})
            """
        let (status, out) = try python(["-B", "-c", code, try goldenDir().path, cert.map { String(format: "%02x", $0) }.joined()])
        XCTAssertEqual(status, 0, out)
        XCTAssertEqual(out, "\(hash)\n{'refused'} refused\nTrue {'refused'}\n")
    }

    /// An ordinary P-256 key in memory only, and its hash.
    private static func madeKey() throws -> (key: SecKey, hash: String) {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false],
        ]
        let key = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        return (key, try XCTUnwrap(MacKey.hash(of: key)).text)
    }

    /// The golden server once more, with a TLS listener on a port the system picks: that port and the key's hash.
    private func serveTLS(owner: DchOwnerCheck? = nil, signIn: DchSignIn? = nil, web: DchWeb? = nil) throws -> (port: UInt16, hash: String) {
        let (key, hash) = try Self.madeKey(), made = try XCTUnwrap(MacKey.hash(of: key))
        let answer = MacKeyAnswer.ready(key, made)
        let s = makeServer(tls: DchTLSSetup(port: 0, key: { answer }), owner: owner, signIn: signIn, web: web)
        secure = s
        try s.start()
        let end = Date() + 5
        while s.tlsHash == nil, Date() < end { usleep(5_000) }
        XCTAssertEqual(s.tlsHash, hash, "the TLS listener never came up")
        return (try XCTUnwrap(s.currentTLSListener?.port?.rawValue), hash)
    }

    private static func hasTLS13(_ exe: String) -> Bool {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["-I", "-c", "import ssl; print(ssl.HAS_TLSv1_3)"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text == "True\n"
    }

    private static let tls13Python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"].first {
        FileManager.default.isExecutableFile(atPath: $0) && hasTLS13($0)
    }

    private static func pythonWithTLS13() throws -> String {
        guard let exe = tls13Python else { throw XCTSkip("no python3 with TLS 1.3 here; macOS's own has none (brew install python)") }
        return exe
    }

    // MARK: - Fixture runner

    /// QA #625 INFO-10: the fixtures live in the repo's docs/protocol, beside app/. Missing
    /// (an app/-only copy), the tests fail saying so rather than on a file error.
    private func goldenDir() throws -> URL {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: Self.golden.path, isDirectory: &isDir), isDir.boolValue else {
            throw Mismatch(description: "docs/protocol/golden is missing at \(Self.golden.path): the golden tests read the spec's "
                + "fixtures from the repo checkout. A copy of app/ alone lacks them; copy docs/protocol beside app/.")
        }
        return Self.golden
    }

    /// `exe` -I with `args`: exit status and stdout+stderr. Killed (its own pid) after `kill` s.
    private func python(_ args: [String], exe: String = "/usr/bin/python3", kill: TimeInterval = 60) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["-I"] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let pid = p.processIdentifier
        let killer = DispatchWorkItem { if p.isRunning { Darwin.kill(pid, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + kill, execute: killer)
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        killer.cancel()
        return (p.terminationStatus, text)
    }

    /// #838: the fixtures that apply only where create is off.
    private static let createOffOnly = ["22-ctl-spawn-needs-create", "23-ctl-revive-needs-create"]
    /// #841: dch 1.42's cancel, busy and ctl-only set; each setup creates its session, so each needs create.
    private static let cancelSet = ["26-ctl-cancel-idle", "27-ctl-cancel", "28-ctl-busy", "29-ctl-only-ctl-frames"]
    /// #1562: the --xray set (--json, --clear, a refused --clear, a 0x34 cancel); each requires_op xray.
    private static let xraySet = ["44-ctl-xray-json", "45-ctl-xray-clear", "46-ctl-xray-clear-refused", "47-ctl-xray-cancel"]

    /// #3254: who is let in to 0x36, and its size.
    private static let signInSet = ["49-signin-off", "50-signin-over-64k-closes", "51-signin-confirmed-other-key"]
    /// #3516: what no device may send as 0x39.
    private static let webSet = ["52-web-no-request-closes", "53-web-over-64k-closes", "54-web-look-not-let-in", "55-web-look-bad-number", "56-web-act-two-at-once",
                                 "57-web-act-older-picture"]
    /// #3519: of these the one for a device that may look.
    private static let lookSet = ["55-web-look-bad-number", "56-web-act-two-at-once", "57-web-act-older-picture"]

    /// #838: "requires_op" is one op or an array of them.
    private static func requiredOps(_ fx: [String: Any]) -> [String] {
        (fx["requires_op"] as? [String]) ?? (fx["requires_op"] as? String).map { [$0] } ?? []
    }

    private func machineInfo(port: UInt16, tls: String?) throws -> [String: Any] {
        let c = try Client(port: port, tls: tls)
        try c.send(Data([0x08, 0, 0, 0, 0]))
        let (_, payload) = try c.frame()
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
    }

    private struct Mismatch: Error, CustomStringConvertible { let description: String }

    /// One deadline per step, `timeout` (the spec's 5 s), as run.py.
    private func run(_ fx: [String: Any], port: UInt16? = nil, tls: String? = nil, timeout: TimeInterval = 5) throws {
        for hex in fx["setup"] as? [String] ?? [] {   // #838: each on a fresh connection, one frame read
            let s = try Client(port: port ?? self.port, tls: tls)
            try s.send(Self.unhex(hex))
            _ = try s.frame(timeout: timeout)
        }
        let c = try Client(port: port ?? self.port, tls: tls)
        for step in fx["steps"] as? [[String: Any]] ?? [] {
            let end = Date() + timeout   // per step, as run.py's c.arm() (QA #627 INFO-4)
            if let hex = step["send"] as? String {
                try c.send(Self.unhex(hex))
            } else if let want = step["expect"] as? [String: Any] {
                let (type, payload) = try c.frame(until: end)
                if let why = Self.check(want, type, payload) { throw Mismatch(description: why) }
            } else if let wants = step["expect_one_of"] as? [[String: Any]] {
                let (type, payload) = try c.frame(until: end)
                let whys = wants.compactMap { Self.check($0, type, payload) }
                if whys.count == wants.count { throw Mismatch(description: whys.joined(separator: "; or ")) }
            } else if let secs = (step["expect_quiet"] as? NSNumber)?.doubleValue {
                // Nothing but 0x10 pty output for `secs`: any other frame is a reply that should not come.
                let end = Date() + secs
                while true {
                    let f: (UInt8, Data)
                    do { f = try c.frame(until: end) } catch Client.Failure.timeout { break }
                    guard f.0 == DchFrame.data else { throw Mismatch(description: "want no reply, got \(String(format: "%02x", f.0))") }
                }
            } else if step["expect_close"] as? Bool == true {
                guard try c.closed(timeout: end.timeIntervalSinceNow) else { throw Mismatch(description: "the server did not close the connection") }
            }
        }
    }

    private static func check(_ want: [String: Any], _ type: UInt8, _ payload: Data) -> String? {
        guard let t = (want["type"] as? String).flatMap({ UInt8($0, radix: 16) }), t == type else {
            return "want type \(want["type"] ?? "?"), got \(String(format: "%02x", type))"
        }
        if let hex = want["payload"] as? String, payload != unhex(hex) { return "want payload \(hex), got \(payload.count) bytes" }
        if want["nonempty"] as? Bool == true, payload.isEmpty { return "want a non-empty payload" }
        if let shape = want["json"] {
            guard let v = try? JSONSerialization.jsonObject(with: payload, options: [.fragmentsAllowed]) else {
                return "payload is not JSON"
            }
            return mismatch(shape, v)
        }
        return nil
    }

    /// run.py's shape_ok, in Swift: nil on a match, else the first mismatch.
    static func mismatch(_ shape: Any, _ v: Any, _ path: String = "$") -> String? {
        if let s = shape as? String {
            let parts = s.split(separator: "~", maxSplits: 1).map(String.init)
            let n = v as? NSNumber, isBool = n.map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
            let ok: Bool
            switch parts[0] {
            case "any": ok = true
            case "string": ok = v is String
            case "bool": ok = isBool
            case "int": ok = n != nil && !isBool && !CFNumberIsFloatType(n! as CFNumber)
            case "number": ok = n != nil && !isBool
            case "object": ok = v is [String: Any]
            case "array": ok = v is [Any]
            default: return "\(path): unknown shape \(s)"
            }
            guard ok else { return "\(path): want \(parts[0]), got \(v)" }
            // NSRegularExpression (ICU), the same on every Foundation (String.range(of:) is not): its
            // `$` also matches before a final newline, so `\z` ends the match where re.fullmatch does.
            if parts.count == 2, let str = v as? String,
               (try? NSRegularExpression(pattern: "^(?:\(parts[1]))\\z"))?
                   .firstMatch(in: str, range: NSRange(str.startIndex..., in: str)) == nil {
                return "\(path): \(str) does not match \(parts[1])"
            }
            return nil
        }
        if let shapes = shape as? [Any] {
            guard let arr = v as? [Any] else { return "\(path): want array" }
            for (i, e) in arr.enumerated() {
                for s in shapes { if let why = mismatch(s, e, "\(path)[\(i)]") { return why } }
            }
            return nil
        }
        if let keys = shape as? [String: Any] {
            guard let o = v as? [String: Any] else { return "\(path): want object" }
            for (k, s) in keys {
                let key = k.hasPrefix("?") ? String(k.dropFirst()) : k
                guard let value = o[key] else {
                    if k.hasPrefix("?") { continue }
                    return "\(path): missing key \(key)"
                }
                if let why = mismatch(s, value, "\(path).\(key)") { return why }
            }
            return nil
        }
        return "\(path): bad shape"
    }

    static func unhex(_ s: String) -> Data {
        let h = Array(s.filter { !$0.isWhitespace }.utf8)
        return Data(stride(from: 0, to: h.count - 1, by: 2).compactMap { UInt8(String(decoding: h[$0...$0 + 1], as: UTF8.self), radix: 16) })
    }

    static func be32(_ n: Int) -> Data {
        Data([UInt8(n >> 24 & 0xff), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
    }
}

/// A blocking loopback client: one socket, a receive timeout, frames reassembled.
private final class Client {
    enum Failure: Error, Equatable { case connect, closed, timeout, oversize }

    private let fd: Int32
    /// #3278: set: every byte goes through it and `fd` is -1.
    private let link: TLSLink?
    private var buf = Data()

    /// `tls`: the hash of the only key it takes; nil: plain.
    init(port: UInt16, tls: String? = nil) throws {
        link = try tls.map { try TLSLink(port: port, hash: $0) }
        guard link == nil else { fd = -1; return }
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard fd >= 0, ok else { throw Failure.connect }  // deinit closes fd
    }

    /// An accepted socket (FakeServer's side).
    init(fd: Int32) {
        self.fd = fd
        link = nil
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    /// A half-close: the server reads EOF, the socket still reads.
    func shutdownWrite() { Darwin.shutdown(fd, SHUT_WR) }

    func send(_ data: Data) throws {
        if let link { return link.send(data) }
        try data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.send(fd, raw.baseAddress! + off, raw.count - off, 0)
                guard n > 0 else { throw Failure.closed }
                off += n
            }
        }
    }

    /// False on EOF; throws on timeout. QA #625 INFO-R3-4: `end` bounds the whole wait, as run.py's
    /// per-step deadline, so a server that keeps sending cannot stretch it.
    private func fill(_ n: Int, until end: Date) throws -> Bool {
        var chunk = [UInt8](repeating: 0, count: 1 << 16)
        while buf.count < n {
            let left = end.timeIntervalSinceNow
            guard left > 0 else { throw Failure.timeout }
            if let link {
                guard let more = try link.next(until: end) else { return false }
                buf.append(more)
                continue
            }
            // at least 1 ms: a zero timeval waits forever
            var tv = timeval(tv_sec: Int(left), tv_usec: Int32(max((left - floor(left)) * 1e6, 1000)))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let got = recv(fd, &chunk, chunk.count, 0)
            if got == 0 || (got < 0 && errno == ECONNRESET) { return false }
            if got < 0 { throw Failure.timeout }
            buf.append(contentsOf: chunk[0..<got])
        }
        return true
    }

    /// The next frame; every frame must be within the server's 8 MiB send limit.
    func frame(timeout: TimeInterval = 5) throws -> (UInt8, Data) {
        try frame(until: Date() + timeout)
    }

    func frame(until end: Date) throws -> (UInt8, Data) {
        guard try fill(5, until: end) else { throw Failure.closed }
        let b = [UInt8](buf.prefix(5))
        let n = Int(b[1]) << 24 | Int(b[2]) << 16 | Int(b[3]) << 8 | Int(b[4])
        guard n <= DchFrame.maxFrame else { throw Failure.oversize }
        guard try fill(5 + n, until: end) else { throw Failure.closed }
        let payload = buf.subdata(in: buf.startIndex + 5..<buf.startIndex + 5 + n)
        buf.removeFirst(5 + n)
        return (b[0], payload)
    }

    /// #777: how the server ended the connection, with no byte ever sent to us: a reset (it closed
    /// with our bytes unread in its socket) or EOF (it had read them). nil: a byte came, or nothing within `timeout`.
    func closedByReset(timeout: TimeInterval = 5) -> Bool? {
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var b: UInt8 = 0
        let got = recv(fd, &b, 1, 0)
        if got == 0 { return false }
        return got < 0 && errno == ECONNRESET ? true : nil
    }

    /// True once the server closed (EOF or reset) within `timeout`, as run.py: bytes before the close
    /// are ignored and do not extend it.
    func closed(timeout: TimeInterval = 5) throws -> Bool {
        let end = Date() + timeout
        do {
            while try fill(buf.count + 1, until: end) {}
            return true
        } catch Failure.timeout { return false }
    }
}

/// #3278: a TLS 1.3 connection to 127.0.0.1 for the blocking Client. It takes only the key with that hash.
private final class TLSLink: @unchecked Sendable {   // `changed` guards what changes
    private let conn: NWConnection
    private let changed = NSCondition()
    private var got = Data(), ready = false, ended = false

    init(port: UInt16, hash: String) throws {
        let queue = DispatchQueue(label: "golden-tls-client"), options = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            let point = chain?.first.flatMap(SecCertificateCopyKey).flatMap { SecKeyCopyExternalRepresentation($0, nil) } as Data?
            done(point.flatMap(MacKeyHash.init(point:))?.text == hash)
        }, queue)
        conn = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: NWParameters(tls: options))
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.change { $0.ready = true }
            case .waiting, .failed, .cancelled: self?.change { $0.ended = true }
            default: break
            }
        }
        conn.start(queue: queue)
        read()
        let end = Date() + 5
        let up = changed.withLock {
            while !ready, !ended, changed.wait(until: end) {}
            return ready
        }
        guard up else { throw Client.Failure.connect }
    }

    deinit { conn.cancel() }

    private func change(_ what: (TLSLink) -> Void) {
        changed.withLock { what(self); changed.broadcast() }
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { return }
            self.change {
                if let data { $0.got.append(data) }
                if done || error != nil { $0.ended = true }
            }
            if !done, error == nil { self.read() }
        }
    }

    func send(_ data: Data) { conn.send(content: data, completion: .contentProcessed { _ in }) }

    /// What came since the last call; nil once the server closed; throws at `end`.
    func next(until end: Date) throws -> Data? {
        try changed.withLock {
            while got.isEmpty, !ended { guard changed.wait(until: end) else { throw Client.Failure.timeout } }
            defer { got = Data() }
            return got.isEmpty ? nil : got
        }
    }
}

/// #3278: a TLS 1.3 listener on 127.0.0.1 with `key` that keeps what comes inside TLS and never answers.
private final class TLSPeer: @unchecked Sendable {   // `lock` guards what changes
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    private let listener: NWListener
    private let lock = NSLock()
    private var got = Data(), conns: [NWConnection] = [], over = 0

    var bytes: Data { lock.withLock { got } }

    init(key: SecKey) throws {
        let options = try XCTUnwrap(MacKey.identity(of: key).flatMap(DchSessionServer.tlsOptions))
        listener = try NWListener(using: DchSessionServer.listenerParameters(host: "127.0.0.1", tls: options), on: .any)
        let queue = DispatchQueue(label: "golden-tls-peer"), up = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { up.signal() } }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { return conn.cancel() }
            self.lock.withLock { self.conns.append(conn) }
            conn.start(queue: queue)
            self.read(conn)
        }
        listener.start(queue: queue)
        guard up.wait(timeout: .now() + 5) == .success else { throw Client.Failure.connect }
    }

    private func read(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { return }
            let more = !done && error == nil
            self.lock.withLock {
                if let data { self.got.append(data) }
                if !more { self.over += 1 }
            }
            if more { self.read(conn) }
        }
    }

    /// Within 5 s `n` connections came to their end.
    func ended(_ n: Int) -> Bool {
        let end = Date() + 5
        while Date() < end, lock.withLock({ over < n }) { usleep(5_000) }
        return lock.withLock { over == n }
    }

    func stop() {
        listener.cancel()
        for c in lock.withLock({ conns }) { c.cancel() }
    }
}

/// #3278: a port on 127.0.0.1 where a connection is taken by the system and nobody ever reads or writes.
private final class SilentPeer {
    let port: UInt16
    private let fd: Int32

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var addr = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        port = UInt16(bigEndian: addr.sin_port)
        guard ok else { throw Client.Failure.connect }   // deinit closes fd
    }

    deinit { Darwin.close(fd) }
}

/// QA #625 INFO-R2: a loopback fake that speaks just enough of the protocol for fixture 12:
/// attach answers one 0x10, resize answers `resizeReply` (nil: nothing). One connection at a
/// time, 127.0.0.1 on a kernel-picked port, until stop().
/// QA #625 INFO-R3-4: `redrawForever` makes attach answer a 0x10 every 50 ms instead, never
/// reading or closing again, until the client goes or stop() (a session that keeps drawing).
/// QA #627 INFO-4: `pacedReplies` answers any frame with two empty 0x14s, each that many seconds after the last.
private final class FakeServer: @unchecked Sendable {
    let port: UInt16
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    /// Every frame type it read, in order (#803).
    let seen = Recorder()

    init(resizeReply: Data? = nil, redrawForever: Bool = false, pacedReplies: TimeInterval? = nil,
         machineInfo: [String: Any]? = nil) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        guard fd >= 0, ok else { Darwin.close(fd); throw Client.Failure.connect }
        port = UInt16(bigEndian: addr.sin_port)
        let stopped = stopped, seen = seen
        let info = machineInfo.map { DchFrame.encode(DchFrame.machineInfoResp, json: $0) }
        Thread.detachNewThread {
            defer { Darwin.close(fd) }
            while !stopped.withLock({ $0 }) {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, 100) > 0 else { continue }
                let s = accept(fd, nil, nil)
                guard s >= 0 else { continue }
                let peer = Client(fd: s)
                while let (type, _) = try? peer.frame() {
                    seen.add([String(format: "%02x", type)])
                    if type == DchFrame.machineInfo, let info { try? peer.send(info) }
                    if type == DchFrame.attach, redrawForever {
                        while !stopped.withLock({ $0 }), (try? peer.send(DchFrame.encode(DchFrame.data, [0x78]))) != nil {
                            usleep(50_000)
                        }
                        break
                    }
                    if type == DchFrame.attach { try? peer.send(DchFrame.encode(DchFrame.data, [0x78])) }
                    if type == DchFrame.resize, let resizeReply { try? peer.send(resizeReply) }
                    if let pacedReplies {
                        for _ in 0..<2 {
                            usleep(UInt32(pacedReplies * 1e6))
                            try? peer.send(DchFrame.encode(DchFrame.ok, []))
                        }
                    }
                }
            }
        }
    }

    func stop() { stopped.withLock { $0 = true } }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []
    func add(_ c: [String]) { lock.withLock { calls.append(c) } }
    var all: [[String]] { lock.withLock { calls } }
}
