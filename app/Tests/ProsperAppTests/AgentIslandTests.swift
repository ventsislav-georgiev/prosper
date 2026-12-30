import ProsperClipboard
import AppKit
import os
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #474 Agent Island: display mapping, the no-fork poll gate, the jump walk and
/// the island geometry. No window is ordered front, no pasteboard is written,
/// every fixture dir comes from tempDir().
final class AgentIslandTests: XCTestCase {
    private func session(_ name: String, _ state: AgentState, activity: TimeInterval = 0,
                         alias: String = "", agents: Int = 0, dir: String = "/d") -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: dir, name: name), alias: alias, activity: activity,
                     state: state, agents: agents)
    }

    // MARK: - Display

    func testSortGroupsByUrgencyThenNewestActivity() {
        let rows = [session("i", .idle, activity: 50), session("w1", .working, activity: 10),
                    session("d", .done, activity: 90), session("b", .blocked, activity: 1),
                    session("w2", .working, activity: 20), session("i2", .idle, activity: 60)]
        XCTAssertEqual(AgentIsland.sorted(rows).map(\.name), ["b", "w2", "w1", "d", "i2", "i"])
    }

    func testStateMappingIncludingOldDchEmptyState() {
        XCTAssertEqual(AgentState(dch: "working"), .working)
        XCTAssertEqual(AgentState(dch: "blocked"), .blocked)
        XCTAssertEqual(AgentState(dch: "done"), .done)
        XCTAssertEqual(AgentState(dch: "idle"), .idle)
        XCTAssertEqual(AgentState(dch: ""), .idle, "dch before 1.4 reports no state")
        XCTAssertEqual(AgentState(dch: "bogus"), .idle)
        XCTAssertEqual(AgentState.allCases.map(\.label), ["Needs input", "Working", "Done", "Idle"])
        XCTAssertEqual(AgentState.allCases.map(\.glyph), ["!", "✳", "●", "●"])
        XCTAssertEqual(AgentState.working.color, Color(red: 0.85, green: 0.47, blue: 0.34))
        XCTAssertEqual(AgentState.blocked.color, Color(red: 1.0, green: 0.7, blue: 0.0))
        XCTAssertEqual(AgentState.done.color, Color(red: 0.4, green: 0.75, blue: 0.45))
        XCTAssertEqual(AgentState.idle.color, Color.white.opacity(0.4))
    }

    func testAgeFormattingAtUnitBoundaries() {
        let cases: [(TimeInterval, String)] = [(-5, "now"), (0, "now"), (12, "now"), (59.9, "now"), (60, "1m"),
                                               (3599, "59m"), (3600, "1h"), (86399, "23h"), (86400, "1d"),
                                               (3 * 86400 + 5, "3d")]
        for (s, want) in cases { XCTAssertEqual(AgentIsland.age(s), want, "\(s)") }
        XCTAssertEqual(AgentIsland.age(of: session("x", .idle, activity: 0), now: 1000), "",
                       "no activity stamp, no age")
        XCTAssertEqual(AgentIsland.age(of: session("x", .idle, activity: 1000), now: 1240), "4m")
    }

    func testCollapsedSummaryAndLabels() {
        var s = AgentIsland.summary([session("a", .working), session("b", .working), session("c", .idle),
                                     session("d", .done), session("e", .working)])
        XCTAssertEqual(s.mostUrgent, .working)
        XCTAssertEqual(s.earCount.value, 3)
        XCTAssertEqual(s.earCount.state, .working)
        XCTAssertEqual(AgentIsland.islandAccessibilityLabel(s), "Agent Island, 3 working, 1 done, 1 idle")

        s = AgentIsland.summary([session("a", .working), session("b", .blocked), session("c", .working),
                                 session("d", .working)])
        XCTAssertEqual(s.mostUrgent, .blocked)
        XCTAssertEqual(s.working, 3)
        XCTAssertEqual(s.blocked, 1)
        XCTAssertEqual(s.earCount.value, 1, "a blocked session takes the ear")
        XCTAssertEqual(s.earCount.state, .blocked)
        XCTAssertEqual(AgentIsland.islandAccessibilityLabel(s), "Agent Island, 3 working, 1 needs input")

        s = AgentIsland.summary([session("a", .idle)])
        XCTAssertEqual(s.mostUrgent, .idle)
        XCTAssertEqual(s.earCount.value, 0)
        XCTAssertNil(AgentIsland.summary([]).mostUrgent)

        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(
            session("fix-auth", .blocked, activity: 100, alias: "fix auth bug"), now: 112),
            "fix auth bug, Needs input, just now")
    }

    // MARK: - Socket dirs and listing (G5)

    func testSocketDirSelectionForEverySourceWithIsolationOnAndOff() {
        let def = "/tmp/dch-501", iso = "/Users/u/.config/prosper/dch-isolated"
        func dirs(_ raw: String?, _ isolate: Bool) -> [String] {
            AgentIsland.socketDirs(source: AgentIslandSource(raw: raw), isolate: isolate,
                                   defaultDir: def, isolatedDir: iso)
        }
        for raw in [nil, "all", "mac", "remote", "bogus"] {
            XCTAssertEqual(dirs(raw, false), [def], "isolation off lists the one dir whatever \(raw ?? "nil") says")
        }
        XCTAssertEqual(dirs("all", true), [def, iso])
        XCTAssertEqual(dirs("mac", true), [def])
        XCTAssertEqual(dirs("remote", true), [iso])
        XCTAssertEqual(dirs(nil, true), [def, iso], "unset is all")
        XCTAssertEqual(dirs("bogus", true), [def, iso], "unknown is all")
        XCTAssertEqual(AgentIslandSource.allCases.map(\.label),
                       ["All sessions", "Mac terminal sessions", "Remote Terminal sessions"])
    }

    func testListRunsDchWithAnExplicitSocketDirPerDir() {
        var calls: [(args: [String], env: [String: String])] = []
        let json = #"[{"name":"x","alias":"","harness":"task","activity_epoch":42,"state":"working","agents":2}]"#
        let rows = AgentIsland.list(dirs: ["/tmp/dch-501", "/iso"]) { args, env in
            calls.append((args, env))
            if env["DCH_SOCKET_DIR"] == "/iso" { return args == ["-lj"] ? Data("y\tY\t7\n".utf8) : Data() }
            return Data(json.utf8)
        }
        XCTAssertEqual(calls.map(\.env["DCH_SOCKET_DIR"]), ["/tmp/dch-501", "/iso", "/iso"],
                       "the default dir is set explicitly too, never inherited from the isolation env")
        XCTAssertTrue(calls.allSatisfy { $0.env["DCH_SESSION"] == nil })
        XCTAssertEqual(calls.map(\.args), [["--ls-json"], ["--ls-json"], ["-lj"]], "old dch falls back to -lj")
        XCTAssertEqual(rows, [
            AgentSession(key: AgentSessionKey(dir: "/tmp/dch-501", name: "x"), alias: "task", activity: 42,
                         state: .working, agents: 2, harness: "task", wireState: "working"),
            AgentSession(key: AgentSessionKey(dir: "/iso", name: "y"), alias: "Y", activity: 7,
                         state: .idle, agents: 0, wireState: ""),
        ])
        XCTAssertEqual(AgentIsland.listEnv(dir: "/a", base: ["DCH_SOCKET_DIR": "/iso", "DCH_SESSION": "s",
                                                             "PATH": "/bin"]),
                       ["DCH_SOCKET_DIR": "/a", "PATH": "/bin"])
    }

    // MARK: - Copy fallback (J9, G5c)

    func testAttachCommandQuotesTheNameAndCarriesANonDefaultDir() {
        let def = "/tmp/dch-501"
        XCTAssertEqual(AgentIsland.attachCommand(AgentSessionKey(dir: def, name: "prosper-ios"), defaultDir: def),
                       "dch -n prosper-ios")
        XCTAssertEqual(AgentIsland.attachCommand(AgentSessionKey(dir: def, name: "it's $HOME x"), defaultDir: def),
                       #"dch -n 'it'\''s $HOME x'"#)
        XCTAssertEqual(AgentIsland.attachCommand(
            AgentSessionKey(dir: "/Users/a b/.config/prosper/dch-isolated", name: "p1"), defaultDir: def),
            "DCH_SOCKET_DIR='/Users/a b/.config/prosper/dch-isolated' dch -n p1")
    }

    // MARK: - Client pid files (J4, J5)

    private func touch(_ dir: URL, _ name: String, mtime: TimeInterval? = nil) {
        let path = dir.appendingPathComponent(name).path
        FileManager.default.createFile(atPath: path, contents: nil)
        if let mtime {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: mtime)],
                                                   ofItemAtPath: path)
        }
    }

    func testClientPIDFilesParseExactPrefixNewestFirst() {
        let dir = tempDir()
        touch(dir, "a.b.sock", mtime: 1)
        touch(dir, "a.b.sock.client.100", mtime: 1000)
        touch(dir, "a.b.sock.client.200", mtime: 2000)   // newest attach
        touch(dir, "a.b.sock.client.150", mtime: 1500)
        touch(dir, "a.b.sock.client.12x")
        touch(dir, "a.b.sock.client.")
        touch(dir, "a.b.sock.act")
        touch(dir, "a.sock.client.300")
        touch(dir, "a.b.c.sock.client.400")
        XCTAssertEqual(AgentIsland.clientPIDs(AgentSessionKey(dir: dir.path, name: "a.b")), [200, 150, 100])
        XCTAssertEqual(AgentIsland.clientPIDs(AgentSessionKey(dir: dir.path, name: "a")), [300],
                       "a never claims a.b's files")
        XCTAssertEqual(AgentIsland.clientPIDs(AgentSessionKey(dir: dir.path, name: "a.b.c")), [400])
        XCTAssertEqual(AgentIsland.clientPID(fileName: "a.b.sock.client.-5", name: "a.b"), nil)
        XCTAssertEqual(AgentIsland.clientPID(fileName: "a.b.sock.client.٣", name: "a.b"), nil, "ASCII digits only")
    }

    /// dch hashes a long name to its on-disk form (canon_name); the client files use
    /// that form, and the key carries it from --ls-json, never the alias.
    func testHashedLongNameMatchesByOnDiskName() {
        let dir = tempDir()
        let onDisk = "a-very-long-session-name-that-dch-shortened-3fa9c1"
        touch(dir, "\(onDisk).sock.client.77")
        XCTAssertEqual(AgentIsland.clientPIDs(AgentSessionKey(dir: dir.path, name: onDisk)), [77])
        XCTAssertEqual(AgentIsland.clientPIDs(AgentSessionKey(dir: dir.path, name: "fix auth bug")), [])
    }

    // MARK: - Jump (J1-J3, J5, J6)

    private let ours: pid_t = 9000

    private func dch(ppid: pid_t, tty: Bool = true, argv: [String] = ["dch", "-l"]) -> AgentProcInfo {
        AgentProcInfo(ppid: ppid, hasTTY: tty, path: "/opt/homebrew/Cellar/dch/1.20.0/bin/dch", argv: argv)
    }

    private func shell(_ ppid: pid_t) -> AgentProcInfo {
        AgentProcInfo(ppid: ppid, hasTTY: true, path: "/bin/zsh", argv: ["-zsh"])
    }

    func testLocalClientRules() {
        XCTAssertTrue(AgentIsland.isLocalClient(dch(ppid: 400), ourPID: ours))
        XCTAssertFalse(AgentIsland.isLocalClient(nil, ourPID: ours), "dead")
        XCTAssertFalse(AgentIsland.isLocalClient(dch(ppid: 1, tty: false), ourPID: ours), "orphan, as dch reaps it")
        XCTAssertTrue(AgentIsland.isLocalClient(dch(ppid: 1, tty: true), ourPID: ours), "reparented with a tty is live")
        XCTAssertFalse(AgentIsland.isLocalClient(AgentProcInfo(ppid: 400, hasTTY: true, path: "/Applications/Slack.app/Contents/MacOS/Slack", argv: ["Slack"]), ourPID: ours),
                       "a stale file naming a reused pid")
        XCTAssertFalse(AgentIsland.isLocalClient(dch(ppid: ours, argv: ["dch", "-E", "-f", "-n", "x"]), ourPID: ours),
                       "Prosper's own Remote Terminal client")
        XCTAssertFalse(AgentIsland.isLocalClient(dch(ppid: 1, tty: true, argv: ["dch", "-E", "-f", "-n", "x"]), ourPID: ours),
                       "Prosper's client orphaned with its tty")
        XCTAssertFalse(AgentIsland.isLocalClient(dch(ppid: ours), ourPID: ours), "any child of ours")
    }

    /// dch -l (500) -> zsh (400) -> login (300) -> Ghostty (200) -> launchd.
    private var table: [pid_t: AgentProcInfo] {
        [500: dch(ppid: 400), 400: shell(300), 300: shell(200), 200: shell(1),
         // tmux: dch (600) -> zsh (610) -> tmux server (620) -> launchd
         600: dch(ppid: 610), 610: shell(620), 620: AgentProcInfo(ppid: 1, hasTTY: false, path: "/opt/homebrew/bin/tmux", argv: ["tmux"]),
         // iTerm: dch (700) -> zsh (710) -> iTerm2 (720)
         700: dch(ppid: 710), 710: shell(720), 720: shell(1),
         // Prosper's Remote Terminal client
         800: dch(ppid: ours, argv: ["dch", "-E", "-f", "-n", "x"]),
         // a client under a shell Prosper spawned: the walk must not stop at Prosper
         900: dch(ppid: 910), 910: shell(ours), ours: shell(1)]
    }
    private let apps: Set<pid_t> = [200, 720]

    private func target(_ clients: [pid_t]) -> AgentJumpTarget {
        let t = table, a = apps, o = ours
        return AgentIsland.jumpTarget(clients: clients, info: { t[$0] }, isRegularApp: { a.contains($0) || $0 == o },
                                      ourPID: o)
    }

    func testParentWalkReachesTheTerminalApp() {
        XCTAssertEqual(target([500]), .app(200))
    }

    func testNewestLiveClientWins() {
        XCTAssertEqual(target([700, 500]), .app(720), "newest file first")
        XCTAssertEqual(target([500, 700]), .app(200))
        XCTAssertEqual(target([999, 500]), .app(200), "a dead newest pid is skipped")
    }

    func testChainWithoutAnAppIsAttachedElsewhere() {
        XCTAssertEqual(target([600]), .attachedElsewhere)
        XCTAssertEqual(target([900]), .attachedElsewhere, "Prosper itself is never the jump target")
        XCTAssertEqual(target([600, 500]), .app(200), "an older jumpable client beats a tmux one")
    }

    func testProsperOwnedOrDeadClientsMeanNotAttached() {
        XCTAssertEqual(target([800]), .notAttached)
        XCTAssertEqual(target([999]), .notAttached)
        XCTAssertEqual(target([]), .notAttached)
    }

    func testProcArgsParsingAndOwnProcessInfo() {
        var buf: [UInt8] = withUnsafeBytes(of: Int32(3)) { Array($0) }
        for (word, pad) in [("/opt/homebrew/bin/dch", 3), ("dch", 1), ("-E", 1), ("-n", 1), ("HOME=/Users/x", 1)] {
            buf += Array(word.utf8)
            buf += [UInt8](repeating: 0, count: pad)
        }
        XCTAssertEqual(AgentIsland.parseProcArgs(buf), ["dch", "-E", "-n"], "argc bounds argv; env is not argv")
        XCTAssertEqual(AgentIsland.parseProcArgs([1, 0]), [])

        let me = AgentIsland.procInfo(getpid())
        XCTAssertEqual(me?.ppid, getppid())
        XCTAssertFalse(me?.path.isEmpty ?? true)
        XCTAssertFalse(me?.argv.isEmpty ?? true)
        XCTAssertNil(AgentIsland.procInfo(-1))
    }

    // MARK: - Poll gate (G1a-c, G3, G5a, G5d)

    private final class Fake: @unchecked Sendable {
        var now: TimeInterval = 10_000
        var calls: [[String]] = []
        var rows: [AgentSession] = []
    }

    private func poller(_ dirs: [String], _ f: Fake) -> AgentIslandPoller {
        AgentIslandPoller(now: { f.now }, dirs: { dirs }, list: { d, _ in
            f.calls.append(d)
            return f.rows.filter { d.contains($0.key.dir) }
        })
    }

    func testGateFetchesOnceThenTrailingThenOnlyOnTheBackstop() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 9_000)
        f.rows = [session("s", .idle, activity: 9_000, dir: dir.path)]
        let p = poller([dir.path], f)
        XCTAssertEqual(p.tick()?.map(\.name), ["s"])
        XCTAssertEqual(f.calls.count, 1)
        f.now += 1; XCTAssertNil(p.tick()); XCTAssertEqual(f.calls.count, 1, "nothing changed")
        f.now += 1; _ = p.tick(); XCTAssertEqual(f.calls.count, 2, "one trailing fetch 2 s after a change")
        for _ in 0..<29 { f.now += 1; _ = p.tick() }
        XCTAssertEqual(f.calls.count, 2, "quiet dir: no fork for 29 s")
        f.now += 1; _ = p.tick()
        XCTAssertEqual(f.calls.count, 3, "#768: 30 s backstop")
    }

    /// #2105: a `.group` file (what `dch --group-set` writes) is no sidecar the gate stats, so the timer's tick never lists
    /// for it (the move waited for the next printing cap or backstop); a forced tick (a user's action) lists inside the
    /// floor and returns the list even unchanged. One listing per forced tick, none added to the timer's.
    func testAForcedTickListsPastTheGateAndReturnsAnUnchangedList() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 9_000)
        f.rows = [session("s", .idle, activity: 9_000, dir: dir.path)]
        let p = poller([dir.path], f)
        XCTAssertEqual(p.tick()?.map(\.name), ["s"])
        f.now += 1
        XCTAssertTrue(p.tick() == nil, "the 2 s floor: the timer's tick lists nothing")
        XCTAssertEqual(f.calls.count, 1)
        XCTAssertEqual(p.tick(force: true)?.map(\.name), ["s"], "forced: listed inside the floor, returned unchanged")
        XCTAssertEqual(f.calls.count, 2, "one listing")
        f.now += 3
        touch(dir, "s.group")
        XCTAssertTrue(p.tick() == nil, "a .group file moves nothing the gate reads")
        XCTAssertEqual(f.calls.count, 2, "no timer listing for it")
    }

    func testActBumpFetchesButNeverWithinTheTwoSecondFloor() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 9_000)
        let p = poller([dir.path], f)
        _ = p.tick()
        f.now += 2; _ = p.tick()   // trailing
        XCTAssertEqual(f.calls.count, 2)
        f.now += 1
        touch(dir, "s.sock.act", mtime: 10_003)
        _ = p.tick()
        XCTAssertEqual(f.calls.count, 2, "1 s after the last fetch: floor")
        f.now += 1; _ = p.tick()
        XCTAssertEqual(f.calls.count, 3, "the .act bump fetches once the floor passes")
    }

    /// G1a: dch's working-to-idle flip touches no file; refetch at floor(act) + 6.
    func testWorkingSessionRefetchesWhenItsOutputGoesQuiet() {
        let dir = tempDir(), f = Fake()
        f.now = 10_000.5
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 10_000.3)
        f.rows = [session("s", .working, dir: dir.path)]
        let p = poller([dir.path], f)
        _ = p.tick()                       // 10000.5
        f.now = 10_002.5; _ = p.tick()     // trailing
        XCTAssertEqual(f.calls.count, 2)
        f.now = 10_005.9; _ = p.tick()
        XCTAssertEqual(f.calls.count, 2, "still inside dch's 5 s working window")
        f.rows = [session("s", .idle, dir: dir.path)]
        f.now = 10_006.0
        XCTAssertEqual(p.tick()?.first?.state, .idle, "fetched at floor(act) + 6, well before the backstop")
        XCTAssertEqual(f.calls.count, 3)
        f.now = 10_007; _ = p.tick(); f.now = 10_015; _ = p.tick()
        XCTAssertEqual(f.calls.count, 3, "idle: nothing armed until the backstop")
    }

    /// G1b: a hook's `dch --report` writes only .sock.state; an alias rename only .sock.alias.
    func testStateOrAliasSidecarAloneTriggersAFetch() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 9_000)
        let p = poller([dir.path], f)
        _ = p.tick(); f.now += 2; _ = p.tick()
        f.now += 5; _ = p.tick()
        XCTAssertEqual(f.calls.count, 2)
        touch(dir, "s.sock.state", mtime: 10_007)
        f.now += 1; _ = p.tick()
        XCTAssertEqual(f.calls.count, 3, ".state only")
        f.now += 2; _ = p.tick()   // its trailing fetch
        XCTAssertEqual(f.calls.count, 4)
        touch(dir, "s.sock.alias", mtime: 10_010)
        f.now += 2; _ = p.tick()
        XCTAssertEqual(f.calls.count, 5, ".alias only")
    }

    func testNewAndRemovedSessionsAndAnEmptyDir() {
        let dir = tempDir(), f = Fake()
        let p = poller([dir.path], f)
        XCTAssertEqual(p.tick(), [], "no sessions: hidden")
        XCTAssertEqual(f.calls.count, 0, "and no fork")
        touch(dir, "s.sock")
        f.rows = [session("s", .working, dir: dir.path)]
        XCTAssertEqual(p.tick()?.map(\.name), ["s"])
        XCTAssertEqual(f.calls.count, 1)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("s.sock"))
        f.now += 0.5
        XCTAssertEqual(p.tick(), [], "a vanished socket drops at once, no fork")
        XCTAssertEqual(f.calls.count, 1)
    }

    // MARK: - #768: fewer forks

    /// Ticks once a second for `seconds`; `act` (if any) is touched to the tick's time first.
    private func run(_ p: AgentIslandPoller, _ f: Fake, seconds: Int, printing: (Int) -> [URL] = { _ in [] }) -> Int {
        let before = f.calls.reduce(0) { $0 + $1.count }
        for i in 0..<seconds {
            f.now += 1
            for dir in printing(i) { touch(dir, "s.sock.act", mtime: f.now - 0.2) }
            _ = p.tick()
        }
        return f.calls.reduce(0) { $0 + $1.count } - before   // one dch fork per listed dir
    }

    /// Output alone forks nothing while the session stays working: ages come from the stat.
    func testActivityOnlyChangeOfAWorkingSessionDoesNotFork() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: f.now)
        f.rows = [session("s", .working, dir: dir.path)]
        let p = poller([dir.path], f)
        _ = p.tick(); f.now += 2; _ = p.tick()   // first fetch and its trailing read
        XCTAssertEqual(f.calls.count, 2)
        for _ in 0..<3 {
            f.now += 1
            touch(dir, "s.sock.act", mtime: f.now - 0.2)
            XCTAssertEqual(p.tick()?.first?.activity, (f.now - 0.2).rounded(.down), "the age still moves every tick")
        }
        XCTAssertEqual(f.calls.count, 2, "printing, under the cap: no fork")
        f.now += 1; _ = p.tick()
        XCTAssertEqual(f.calls.count, 2, "quiet 1.2 s: not yet")
        f.now += 1; _ = p.tick()
        XCTAssertEqual(f.calls.count, 3, "one read once the output is quiet 2 s (a prompt that just rendered)")
    }

    /// Idle or blocked and printing again: its state changes, so it forks at the floor.
    func testAStateChangeStillForksPromptly() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 9_000)
        f.rows = [session("s", .idle, dir: dir.path)]
        let p = poller([dir.path], f)
        _ = p.tick(); f.now += 2; _ = p.tick()
        f.now += 5; _ = p.tick()
        XCTAssertEqual(f.calls.count, 2)
        touch(dir, "s.sock.act", mtime: f.now)
        f.rows = [session("s", .working, dir: dir.path)]
        f.now += 1
        XCTAssertEqual(p.tick()?.first?.state, .working, "an idle session printing again is re-listed at once")
        XCTAssertEqual(f.calls.count, 3)
        touch(dir, "s.sock.state", mtime: f.now)
        f.rows = [session("s", .blocked, dir: dir.path)]
        f.now += 2
        XCTAssertEqual(p.tick()?.first?.state, .blocked, "a hook's report forks at the floor")
        touch(dir, "s2.sock")
        f.rows.append(session("s2", .idle, dir: dir.path))
        f.now += 2
        XCTAssertEqual(p.tick()?.map(\.name).sorted(), ["s", "s2"], "a new session forks at the floor")
        XCTAssertEqual(f.calls.count, 5)
    }

    /// Idle, 2 dirs: 12 forks/min at the old 10 s backstop, 4 at 30 s.
    func testIdleTwoDirsForkFourTimesAMinute() {
        let a = tempDir(), b = tempDir(), f = Fake()
        for d in [a, b] { touch(d, "s.sock"); touch(d, "s.sock.act", mtime: 9_000) }
        f.rows = [session("s", .idle, dir: a.path), session("s", .idle, dir: b.path)]
        let p = poller([a.path, b.path], f)
        _ = p.tick()
        _ = run(p, f, seconds: 30)   // the trailing read, then the first backstop
        XCTAssertEqual(run(p, f, seconds: 60), 4)
    }

    /// While the display sleeps or the screen is locked: 60 s, 2 forks/min with 2 dirs.
    func testHiddenBackstopIsSixtySeconds() {
        let a = tempDir(), b = tempDir(), f = Fake()
        for d in [a, b] { touch(d, "s.sock"); touch(d, "s.sock.act", mtime: 9_000) }
        let p = poller([a.path, b.path], f)
        _ = p.tick(); f.now += 2; _ = p.tick()
        p.hidden = true
        XCTAssertEqual(run(p, f, seconds: 59), 0, "no backstop at 30 s while hidden")
        XCTAssertEqual(run(p, f, seconds: 1), 2, "60 s after the last fetch")
        XCTAssertEqual(run(p, f, seconds: 120), 4)
        p.hidden = false
        XCTAssertEqual(run(p, f, seconds: 60), 4, "back to 30 s once seen")
    }

    /// A working agent: 30 forks/min per dir while it prints (the 2 s floor), now 10
    /// (the 6 s printing cap); each pause of 6 s or more adds a quiet read and an idle flip.
    func testWorkingAgentForksOnTheCapAndPerPause() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: f.now)
        f.rows = [session("s", .working, dir: dir.path)]
        let p = poller([dir.path], f)
        _ = p.tick()
        _ = run(p, f, seconds: 30) { _ in [dir] }
        XCTAssertEqual(run(p, f, seconds: 60) { _ in [dir] }, 10, "printing all minute: the cap")
        // Prints 20 s, pauses 10 s (dch stays "working" in the fake: no idle flip lands).
        XCTAssertEqual(run(p, f, seconds: 60) { $0 % 30 < 20 ? [dir] : [] }, 11,
                       "the cap while printing, then per pause a quiet read (act + 2) and the idle flip (act + 6)")
    }

    /// QA #607 F1: a pane that repaints every second is never quiet; dch finds a
    /// prompt on its screen with no sidecar change. It is re-listed within the cap,
    /// and hidden does not stretch it.
    func testPrintingSessionForksWithinTheCapVisibleAndHidden() {
        for hidden in [false, true] {
            let dir = tempDir(), f = Fake()
            touch(dir, "s.sock")
            touch(dir, "s.sock.act", mtime: f.now)
            f.rows = [session("s", .working, dir: dir.path)]
            let p = poller([dir.path], f)
            p.hidden = hidden
            _ = p.tick()
            var at: [TimeInterval] = [f.now]
            for _ in 0..<60 {
                f.now += 1
                touch(dir, "s.sock.act", mtime: f.now - 0.2)
                let n = f.calls.count
                _ = p.tick()
                if f.calls.count > n { at.append(f.now) }
            }
            let gaps = zip(at.dropFirst(), at).map { $0 - $1 }
            XCTAssertEqual(gaps.max(), AgentPollGate.printingCap, "hidden \(hidden)")
            XCTAssertEqual(at.count - 1, 10, "hidden \(hidden): 10 forks a minute")
        }
    }

    /// QA #607 INFO-5: a blocked session printing forks at the floor (it may be
    /// answered); a done one does not (done always wins), until the backstop.
    func testBlockedPrintingForksAndDonePrintingDoesNot() {
        for (state, forks) in [(AgentState.blocked, true), (.done, false)] {
            let dir = tempDir(), f = Fake()
            touch(dir, "s.sock")
            touch(dir, "s.sock.act", mtime: 9_000)
            f.rows = [session("s", state, dir: dir.path)]
            let p = poller([dir.path], f)
            _ = p.tick(); f.now += 2; _ = p.tick()
            f.now += 2; _ = p.tick()
            XCTAssertEqual(f.calls.count, 2)
            touch(dir, "s.sock.act", mtime: f.now)
            f.now += 0.5; _ = p.tick()
            XCTAssertEqual(f.calls.count, forks ? 3 : 2, "\(state)")
        }
    }

    /// QA #607 INFO-2: `dch --restart` rewrites only .sock.ver.
    func testVerSidecarAloneTriggersAFetch() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 9_000)
        touch(dir, "s.sock.ver", mtime: 9_000)
        let p = poller([dir.path], f)
        _ = p.tick(); f.now += 2; _ = p.tick()
        f.now += 5; _ = p.tick()
        XCTAssertEqual(f.calls.count, 2)
        touch(dir, "s.sock.ver", mtime: 10_007)
        f.now += 1; _ = p.tick()
        XCTAssertEqual(f.calls.count, 3, ".ver only")
    }

    /// G5d: the isolated dir before first use is "no sessions" there, not an error.
    func testMissingDirIsNoSessions() {
        let dir = tempDir(), f = Fake()
        let missing = dir.appendingPathComponent("never-created").path
        let p = poller([missing], f)
        XCTAssertEqual(p.tick(), [])
        f.now += 1; XCTAssertNil(p.tick())
        XCTAssertEqual(f.calls.count, 0)

        touch(dir, "s.sock")
        f.rows = [session("s", .idle, dir: dir.path)]
        let both = poller([dir.path, missing], f)
        XCTAssertEqual(both.tick()?.map(\.name), ["s"])
        XCTAssertEqual(f.calls, [[dir.path]], "only dirs with sessions are listed")
    }

    /// G5a: the same name in both dirs is two sessions everywhere.
    func testSameNameInBothDirsStaysTwoSessions() {
        let a = tempDir("a"), b = tempDir("b"), f = Fake()
        for d in [a, b] { touch(d, "x.sock") }
        touch(a, "x.sock.client.11")
        touch(b, "x.sock.client.22")
        f.rows = [session("x", .working, activity: 5, dir: a.path), session("x", .idle, activity: 6, dir: b.path)]
        let rows = poller([a.path, b.path], f).tick() ?? []
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
        XCTAssertEqual(rows.map(\.key.dir), [a.path, b.path])
        XCTAssertEqual(AgentIsland.clientPIDs(rows[0].key), [11])
        XCTAssertEqual(AgentIsland.clientPIDs(rows[1].key), [22])
    }

    func testAgeTicksFromTheStatNotTheFetch() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 9_000)
        f.rows = [session("s", .idle, activity: 1, dir: dir.path)]
        let p = poller([dir.path], f)
        XCTAssertEqual(p.tick()?.first?.activity, 9_000)
        touch(dir, "s.sock.act", mtime: 9_500)
        f.now += 1
        XCTAssertEqual(p.tick()?.first?.activity, 9_500, "inside the floor: no fork, age still moves")
        XCTAssertEqual(f.calls.count, 1)
    }

    // MARK: - Poll timer off main (#478)

    /// The handler fires on the poll queue; a main-actor-inferred one traps there.
    @MainActor func testPollTimerFiresOnABackgroundQueue() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        f.rows = [session("s", .idle, dir: dir.path)]
        let got = expectation(description: "sessions")
        let label = "agentisland.test.poll"
        let t = SessionFeed.makePollTimer(poller([dir.path], f), queue: DispatchQueue(label: label, qos: .utility)) { sessions, dirs in
            XCTAssertEqual(sessions.map(\.name), ["s"])
            XCTAssertEqual(dirs, [dir.path], "the dirs the tick read")
            XCTAssertEqual(String(cString: __dispatch_queue_get_label(nil)), label, "ran on the poll queue")
            XCTAssertFalse(Thread.isMainThread)
            got.fulfill()
        }
        t.resume()
        wait(for: [got], timeout: 5)
        t.cancel()
    }

    /// #1185: the seed scan's hook gets the listed dirs on every tick, also on the ticks whose list did not change.
    @MainActor func testPollTimerCallsOnTickOnEveryTick() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        f.rows = [session("s", .idle, dir: dir.path)]
        let ticks = expectation(description: "three ticks")
        ticks.expectedFulfillmentCount = 3
        let counts = OSAllocatedUnfairLock(initialState: (ticks: 0, lists: 0))
        let queue = DispatchQueue(label: "agentisland.test.ontick", qos: .utility)
        let t = SessionFeed.makePollTimer(poller([dir.path], f), queue: queue, every: 0.01, onTick: { dirs in
            XCTAssertEqual(dirs, [dir.path], "the dirs the tick read")
            if counts.withLock({ $0.ticks += 1; return $0.ticks }) <= 3 { ticks.fulfill() }
        }) { _, _ in counts.withLock { $0.lists += 1 } }
        t.resume()
        wait(for: [ticks], timeout: 5)
        t.cancel()
        queue.sync {}
        let n = counts.withLock { $0 }
        XCTAssertEqual(n.lists, 1, "only the first tick's list changed")
        XCTAssertGreaterThanOrEqual(n.ticks, 3)
    }

    /// QA #606 INFO-6: the controller keeps the dirs of the tick it applied, though the poller's dirs flip on at once.
    @MainActor func testApplyKeepsTheDirsTheTickRead() {
        final class Dirs: @unchecked Sendable {
            let lock = NSLock(); var dirs: [String] = []
            func get() -> [String] { lock.withLock { dirs } }
            func set(_ d: [String]) { lock.withLock { dirs = d } }
        }
        let dir = tempDir(), path = dir.path, other = tempDir().path, dirs = Dirs()
        touch(dir, "s.sock")
        dirs.set([path])
        let c = AgentIslandController()
        c.showsPanel = false
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.monitorClicks = { _ in nil }
        c.currentGeometry = { self.notched }
        c.makePoller = {
            AgentIslandPoller(dirs: { dirs.get() }, list: { _, _ in
                [AgentSession(key: AgentSessionKey(dir: path, name: "s"), alias: "", activity: 0, state: .working, agents: 0)] })
        }
        var seen: [[String]] = []
        c.onSessions = { if $0 != nil { seen.append(c.listedDirs); dirs.set([other]) } }   // flips after the first tick
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        let deadline = Date().addingTimeInterval(5)
        while !seen.contains([other]), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(seen.first == [path], "the first publish: the dirs its tick read, not the flipped ones")
        XCTAssertTrue(seen.last == [other], "the next publish: its own tick's dirs")
    }

    /// The controller's own reload() and queue, so re-inlining the handler into a
    /// @MainActor method fails here too. No sessions: no panel is ever built.
    @MainActor func testReloadPollTimerTicksOnTheControllerQueue() throws {
        let c = AgentIslandController.shared
        let ticked = expectation(description: "tick")
        ticked.assertForOverFulfill = false
        c.makePoller = { AgentIslandPoller(dirs: { ticked.fulfill(); return [] }, list: { _, _ in [] }) }
        let wasLive = c.extLive
        defer { c.extLive = wasLive; c.reload(); c.makePoller = { AgentIslandPoller() } }
        c.extLive = true
        c.reload()
        try XCTSkipIf(AgentIslandGeometry.current() == nil, "no screen geometry: reload() starts no timer")
        wait(for: [ticked], timeout: 5)
    }

    /// #768 J2: while collapsed (or the display asleep) a list whose only change is
    /// activity skips the store and the layout, but still reaches onSessions; a
    /// state change applies as before, and opening the island takes the held list.
    @MainActor func testActivityOnlyListSkipsTheViewWhileCollapsedButStillPublishes() {
        final class Rows: @unchecked Sendable {
            let lock = NSLock(); var rows: [AgentSession] = []
            func get() -> [AgentSession] { lock.withLock { rows } }
            func set(_ r: [AgentSession]) { lock.withLock { rows = r } }
        }
        let dir = tempDir(), path = dir.path, rows = Rows(), key = AgentSessionKey(dir: path, name: "s")
        let t0 = Date().timeIntervalSince1970.rounded(.down)
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: t0 - 30)
        rows.set([AgentSession(key: key, alias: "", activity: 0, state: .working, agents: 0)])
        let c = AgentIslandController()
        c.showsPanel = false
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.monitorClicks = { _ in nil }
        c.currentGeometry = { self.notched }
        c.makePoller = { AgentIslandPoller(dirs: { [path] }, list: { _, _ in rows.get() }) }
        var got: [[AgentSession]] = []
        c.onSessions = { if let l = $0 { got.append(l) } }
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        func waitUntil(_ what: String, _ ok: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !ok(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertTrue(ok(), what)
        }
        func printAt(_ at: TimeInterval) {
            touch(dir, "s.sock.act", mtime: at)
            waitUntil("published at \(at)") { got.last?.first?.activity == at }
        }
        waitUntil("first list") { c.store?.sessions.first?.activity == t0 - 30 }

        printAt(t0 - 20)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 30, "collapsed: the store is not touched")
        XCTAssertEqual(c.deferred?.first?.activity, t0 - 20)
        c.setExpanded(true)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 20, "opening takes the held list")
        XCTAssertNil(c.deferred)
        printAt(t0 - 15)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 15, "open: applied as before")

        c.screenChanged(.sleep)
        printAt(t0 - 10)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 15, "open but the display asleep: not applied")
        c.screenChanged(.wake)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 10, "applied on wake")

        c.setExpanded(false)
        rows.set([AgentSession(key: key, alias: "", activity: 0, state: .blocked, agents: 0)])
        touch(dir, "s.sock.state", mtime: t0)
        waitUntil("a state change applies while collapsed") { c.store?.sessions.first?.state == .blocked }
        XCTAssertEqual(got.last?.first?.state, .blocked)
        XCTAssertNil(c.deferred)
    }

    /// #797: while the Agents window shows, an activity-only list goes into the store
    /// even with the island collapsed (the window's ages read it); turning the window
    /// on takes a held list at once; off again, lists are held back as before. A store
    /// rebuild tells the window.
    @MainActor func testAgentWindowWatchingTakesActivityOnlyListsWhileCollapsed() {
        final class Rows: @unchecked Sendable {
            let lock = NSLock(); var rows: [AgentSession] = []
            func get() -> [AgentSession] { lock.withLock { rows } }
            func set(_ r: [AgentSession]) { lock.withLock { rows = r } }
        }
        let dir = tempDir(), path = dir.path, rows = Rows(), key = AgentSessionKey(dir: path, name: "s")
        let t0 = Date().timeIntervalSince1970.rounded(.down)
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: t0 - 30)
        rows.set([AgentSession(key: key, alias: "", activity: 0, state: .working, agents: 0)])
        let c = AgentIslandController()
        c.showsPanel = false
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.monitorClicks = { _ in nil }
        c.currentGeometry = { self.notched }
        c.makePoller = { AgentIslandPoller(dirs: { [path] }, list: { _, _ in rows.get() }) }
        var got: [[AgentSession]] = []
        c.onSessions = { if let l = $0 { got.append(l) } }
        var rebuilt = 0
        c.onStoreChanged = { rebuilt += 1 }
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        XCTAssertEqual(rebuilt, 1, "the window hears of a new store")
        func waitUntil(_ what: String, _ ok: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !ok(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertTrue(ok(), what)
        }
        func printAt(_ at: TimeInterval) {
            touch(dir, "s.sock.act", mtime: at)
            waitUntil("published at \(at)") { got.last?.first?.activity == at }
        }
        waitUntil("first list") { c.store?.sessions.first?.activity == t0 - 30 }

        printAt(t0 - 20)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 30, "collapsed, no window: held back")
        c.windowWatching = true
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 20, "the window showing takes the held list")
        XCTAssertNil(c.deferred)
        printAt(t0 - 15)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 15, "collapsed but the window shows: applied")
        XCTAssertNil(c.deferred)
        c.windowWatching = false
        printAt(t0 - 10)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 15, "the window hidden: held back again")
        XCTAssertEqual(c.deferred?.first?.activity, t0 - 10)

        c.extLive = false
        c.reload()
        XCTAssertNil(c.store)
        XCTAssertEqual(rebuilt, 2, "and of the store going away")
    }

    /// #768 J2: a publish that apply does not drive (an Always allow toggle) while a
    /// list is held back sends the held rows, never the store's older ages.
    @MainActor func testPublishOutsideApplySendsTheDeferredRows() {
        let dir = tempDir(), path = dir.path, key = AgentSessionKey(dir: path, name: "s")
        let t0 = Date().timeIntervalSince1970.rounded(.down)
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: t0 - 30)
        let c = AgentIslandController()
        c.showsPanel = false
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.currentGeometry = { self.notched }
        c.makePoller = {
            AgentIslandPoller(dirs: { [path] }, list: { _, _ in
                [AgentSession(key: key, alias: "", activity: 0, state: .working, agents: 0)]
            })
        }
        var got: [[AgentSession]] = []
        c.onSessions = { if let l = $0 { got.append(l) } }
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        func waitUntil(_ what: String, _ ok: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !ok(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertTrue(ok(), what)
        }
        waitUntil("first list") { c.store?.sessions.first?.activity == t0 - 30 }
        touch(dir, "s.sock.act", mtime: t0 - 20)
        waitUntil("held back") { c.deferred?.first?.activity == t0 - 20 }
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 30)
        let before = got.count
        c.autoAllowChanged()   // publishes outside apply
        XCTAssertEqual(got.count, before + 1)
        XCTAssertEqual(got.last?.first?.activity, t0 - 20, "the held rows, not the store's")
    }

    /// QA #607 INFO-1/4/5: the screen events arrive through the `screenCenter` seam
    /// and reach the poller; a wake while collapsed keeps the held list; opening the
    /// island clears a stale hidden (a missed unlock); teardown stops observing.
    @MainActor func testScreenEventsReachThePollerAndOpeningClearsAStaleHidden() {
        final class Box: @unchecked Sendable { var poller: AgentIslandPoller? }
        let dir = tempDir(), path = dir.path, key = AgentSessionKey(dir: path, name: "s"), box = Box()
        let t0 = Date().timeIntervalSince1970.rounded(.down)
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: t0 - 30)
        let c = AgentIslandController(), center = NotificationCenter()
        c.screenCenter = { _ in center }
        c.showsPanel = false
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.monitorClicks = { _ in nil }
        c.currentGeometry = { self.notched }
        c.makePoller = {
            let p = AgentIslandPoller(dirs: { [path] }, list: { _, _ in
                [AgentSession(key: key, alias: "", activity: 0, state: .working, agents: 0)]
            })
            box.poller = p
            return p
        }
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        func waitUntil(_ what: String, _ ok: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !ok(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertTrue(ok(), what)
        }
        func pollerHidden() -> Bool? { c.queue.sync {}; return box.poller?.hidden }
        func post(_ e: ScreenGate.Event) {
            center.post(name: ScreenGate.notifications.first { $0.1 == e }!.0, object: nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        waitUntil("first list") { c.store?.sessions.first?.activity == t0 - 30 }

        post(.sleep)
        waitUntil("sleep observed") { c.screen.displayAsleep }
        XCTAssertEqual(pollerHidden(), true, "the poller takes the 60 s backstop")
        touch(dir, "s.sock.act", mtime: t0 - 20)
        waitUntil("held back") { c.deferred?.first?.activity == t0 - 20 }
        post(.wake)
        waitUntil("wake observed") { !c.screen.hidden }
        XCTAssertEqual(pollerHidden(), false)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 30, "a wake while collapsed shows nothing new")
        XCTAssertNotNil(c.deferred)

        post(.lock)
        waitUntil("lock observed") { c.screen.screenLocked }
        c.setExpanded(true)   // the unlock was missed; a click means the screen is lit
        XCTAssertFalse(c.screen.hidden)
        XCTAssertEqual(pollerHidden(), false)
        XCTAssertEqual(c.store?.sessions.first?.activity, t0 - 20, "opening takes the held list")

        c.extLive = false
        c.reload()
        post(.sleep)
        XCTAssertFalse(c.screen.displayAsleep, "torn down: no longer observed")
    }

    // MARK: - Answer lock, card generations, live IO (#475 K2, N9, N4)

    private static let bashScreen = """
    ──────────────────────────────────────────────────────────────────────────────────────────
     Bash command

       rm -rf .build
       Clean the build tree

     Do you want to proceed?
     ❯ 1. Yes
       2. No, and tell Claude what to do differently (esc)
    """

    /// Counts dch calls; the screen and status never change.
    private final class FakeIO: @unchecked Sendable {
        let lock = NSLock()
        var reads = 0, sends: [String] = []
        var io: AgentPromptIO {
            AgentPromptIO(read: { _ in self.lock.withLock { self.reads += 1 }; return AgentIslandTests.bashScreen },
                          status: { _ in "blocked" },
                          send: { _, d in self.lock.withLock { self.sends.append(d) } })
        }
    }

    /// A fresh controller with no panel, expanded over one blocked session.
    @MainActor private func cardController(_ f: FakeIO) -> (AgentIslandController, AgentSession) {
        let c = AgentIslandController(), s = session("s", .blocked, activity: 1)
        c.io = f.io
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: notched)
        c.store?.sessions = [s]
        c.store?.expanded = true
        return (c, s)
    }

    /// Runs the queued dch work, then the main hops it posted.
    @MainActor private func drain(_ c: AgentIslandController) {
        c.queue.sync {}
        let hopped = expectation(description: "main hops")
        DispatchQueue.main.async { hopped.fulfill() }
        wait(for: [hopped], timeout: 5)
    }

    @MainActor func testTwoAnswersWhileTheFirstIsInFlightSendOnce() throws {
        let f = FakeIO(), (c, s) = cardController(f)
        let p = try XCTUnwrap(AgentPrompt.parse(Self.bashScreen)), o = p.options[0]
        c.answer(s, p, o)
        c.answer(s, p, o)   // the main hop that ends the first has not run yet
        drain(c)
        XCTAssertEqual(f.sends, ["1"])
        c.answer(s, p, o)   // released on the hop
        drain(c)
        XCTAssertEqual(f.sends, ["1", "1"])
    }

    @MainActor func testInFlightAnswerBlocksReAddingTheCard() throws {
        let f = FakeIO(), (c, s) = cardController(f)
        let p = try XCTUnwrap(AgentPrompt.parse(Self.bashScreen))
        c.answer(s, p, p.options[0])
        c.store?.sessions = [session("s", .blocked, activity: 2)]   // output moved
        c.refreshCards()
        drain(c)
        XCTAssertEqual(f.reads, 1, "only the answer's guard read")
        XCTAssertNil(c.store?.cards[s.key])
    }

    @MainActor func testLateReadNeverRevivesAnAnsweredCard() throws {
        let f = FakeIO(), (c, s) = cardController(f)
        let p = try XCTUnwrap(AgentPrompt.parse(Self.bashScreen))
        c.refreshCards()                 // read queued at generation 1
        c.answer(s, p, p.options[0])     // generation 2, card removed
        drain(c)
        XCTAssertEqual(f.reads, 2)
        XCTAssertEqual(f.sends, ["1"])
        XCTAssertNil(c.store?.cards[s.key], "the generation-1 read result is dropped")
    }

    @MainActor func testLateReadNeverRevivesARemovedCard() {
        let f = FakeIO(), (c, s) = cardController(f)
        c.refreshCards()                                        // read queued
        c.store?.sessions = [session("s", .working, activity: 2)]
        c.refreshCards()                                        // no longer blocked
        drain(c)
        XCTAssertEqual(f.reads, 1)
        XCTAssertNil(c.store?.cards[s.key], "the read queued while blocked is dropped")
    }

    func testLiveIOPassesTheSessionDirAndExactArgv() {
        final class Rec: @unchecked Sendable { var calls: [([String], [String: String])] = [] }
        let r = Rec(), key = AgentSessionKey(dir: "/x/dch dir", name: "my sess")
        let io = AgentPromptIO.live(run: { args, env in r.calls.append((args, env)); return Data("out".utf8) },
                                    send: { args, env in r.calls.append((args, env)); return ("", 0) })
        XCTAssertEqual(io.read(key), "out")
        XCTAssertEqual(io.status(key), "out")
        io.send(key, "2")
        XCTAssertEqual(r.calls.map(\.0), [["--read", "my sess"], ["--status", "my sess"], ["--send", "my sess", "--", "2"]])
        for (_, env) in r.calls {
            XCTAssertEqual(env["DCH_SOCKET_DIR"], "/x/dch dir")
            XCTAssertNil(env["DCH_SESSION"])
        }
    }

    // MARK: - Lifecycle, jump, outside click (#477 L2, L4, QE2)

    /// Records what reload() did, in order; the island never gets a panel or a real screen.
    private final class Lifecycle: @unchecked Sendable {
        var log: [String] = []
        var geometry: AgentIslandGeometry?
        var fontsOnMain: [Bool] = []
    }

    @MainActor private func lifecycleController(_ l: Lifecycle) -> AgentIslandController {
        let c = AgentIslandController()
        c.showsPanel = false
        c.center = NotificationCenter()   // private: posting here reaches only this controller
        c.io = FakeIO().io
        c.touchFonts = { l.log.append("fonts"); l.fontsOnMain.append(Thread.isMainThread) }
        c.currentGeometry = { l.log.append("geometry"); return l.geometry }
        c.makePoller = { l.log.append("poller"); return AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }) }
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        return c
    }

    @MainActor private func postScreenChange(_ c: AgentIslandController) {
        c.center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let hop = expectation(description: "main")
        DispatchQueue.main.async { hop.fulfill() }
        wait(for: [hop], timeout: 5)
    }

    @MainActor func testDisablingCancelsTheTimerAndRemovesTheScreenObserver() throws {
        let l = Lifecycle(), c = lifecycleController(l)
        l.geometry = notched
        c.extLive = true
        c.reload()
        let t = try XCTUnwrap(c.timer)
        XCTAssertNotNil(c.screenObserver)
        c.extLive = false
        c.reload()
        XCTAssertTrue(t.isCancelled)
        XCTAssertNil(c.timer)
        XCTAssertNil(c.screenObserver)
        XCTAssertNil(c.store)
        let reloads = l.log.filter { $0 == "fonts" }.count
        postScreenChange(c)
        XCTAssertEqual(l.log.filter { $0 == "fonts" }.count, reloads, "the observer is gone: a screen change runs nothing")
    }

    @MainActor func testDisabledReloadBuildsNothing() {
        let l = Lifecycle(), c = lifecycleController(l)
        l.geometry = notched
        c.reload()
        XCTAssertNil(c.timer)
        XCTAssertNil(c.screenObserver)
        XCTAssertNil(c.store)
        XCTAssertEqual(l.log, ["fonts"], "no geometry read, no poller, so no dch fork")
    }

    /// L4: no screen at reload, one later: the screen-change observer builds the island.
    @MainActor func testScreenlessReloadBuildsTheIslandWhenAScreenAppears() {
        let l = Lifecycle(), c = lifecycleController(l)
        c.extLive = true
        c.reload()
        XCTAssertNil(c.timer, "no screen: nothing to poll for yet")
        XCTAssertNotNil(c.screenObserver, "but a screen change is watched")
        XCTAssertFalse(l.log.contains("poller"))
        l.geometry = notched
        postScreenChange(c)
        XCTAssertNotNil(c.timer)
        XCTAssertEqual(c.store?.geometry, notched)
        XCTAssertEqual(l.log.filter { $0 == "poller" }.count, 1)
        postScreenChange(c)
        XCTAssertEqual(l.log.filter { $0 == "poller" }.count, 1, "idempotent: one timer")
    }

    /// #486 B12: a second enable keeps the one screen observer; a change reloads once.
    @MainActor func testSecondEnableInstallsNoSecondScreenObserver() throws {
        let l = Lifecycle(), c = lifecycleController(l)
        c.extLive = true
        c.reload()
        let first = try XCTUnwrap(c.screenObserver)
        c.reload()   // still screenless: the guard returns before the timer, every time
        XCTAssertTrue(c.screenObserver === first)
        let reloads = l.log.filter { $0 == "fonts" }.count
        postScreenChange(c)
        XCTAssertEqual(l.log.filter { $0 == "fonts" }.count, reloads + 1, "one observer, one reload")
    }

    /// QE2: the fonts are built on main before the geometry read and the poller.
    @MainActor func testReloadTouchesTheCardFontsOnMainFirst() {
        let l = Lifecycle(), c = lifecycleController(l)
        l.geometry = notched
        c.extLive = true
        c.reload()
        XCTAssertEqual(l.log, ["fonts", "geometry", "poller"])
        XCTAssertEqual(l.fontsOnMain, [true])
    }

    @MainActor func testAttachedElsewhereNoticesFirstAndCopiesOnTheSecondClick() {
        let c = AgentIslandController(), s = session("s", .idle, dir: "/x/other dir")
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: notched)
        c.store?.sessions = [s]
        c.jumpTarget = { _ in .attachedElsewhere }
        c.clickAction = { .copy }
        let l = Launches()
        c.launchTerminal = { t, launch, _ in l.calls.append((t, launch)) }
        let pb = Pasteboard.general
        pb.clearContents()
        let before = pb.changeCount
        c.jump(s)
        XCTAssertEqual(c.store?.notices[s.key], "Attached in tmux/ssh, click to copy attach command")
        XCTAssertEqual(pb.changeCount, before, "the first click copies nothing")
        XCTAssertNil(pb.string(forType: .string))
        c.jump(s)
        XCTAssertEqual(pb.string(forType: .string), AgentIsland.attachCommand(s.key, defaultDir: DchCommand.defaultSocketDir))
        XCTAssertEqual(c.store?.notices[s.key], "Attach command copied")
        XCTAssertTrue(l.calls.isEmpty, "copy never opens a terminal")
    }

    // MARK: - Click setting and terminal launch (#500)

    private final class Launches: @unchecked Sendable {
        var calls: [(AgentTerminal, AgentTerminal.Launch)] = []
        var done: [@Sendable (Bool) -> Void] = []
        var focused: [pid_t] = []
        var events: [NSAppleEventDescriptor] = []
        var shown: [AgentSessionKey] = []   // #1736: the Agent Sessions window seam
    }

    /// A controller with a recording launcher (never a real terminal), Kitty picked
    /// and a fake dch path; `ok` nil leaves the launch pending.
    @MainActor private func clickController(_ target: AgentJumpTarget, _ click: AgentIslandClick,
                                            ok: Bool? = true, event: OSStatus = noErr,
                                            _ s: AgentSession) -> (AgentIslandController, Launches) {
        let c = AgentIslandController(), l = Launches()
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: notched)
        c.store?.sessions = [s]
        c.store?.expanded = true
        c.jumpTarget = { _ in target }
        c.clickAction = { click }
        c.terminal = { .kitty }
        c.focusApp = { pid, _ in l.focused.append(pid) }
        c.launchTerminal = { t, launch, done in
            l.calls.append((t, launch))
            if let ok { done(ok) } else { l.done.append(done) }
        }
        c.sendGhostty = { e, done in l.events.append(e); done(event) }
        c.showInSessions = { l.shown.append($0); return true }
        DchCommand.dchPathOverride = "/opt/fake/dch"
        addTeardownBlock { DchCommand.dchPathOverride = nil }
        Pasteboard.general.clearContents()
        return (c, l)
    }

    func testClickSettingDefaultsToAgentSessions() {
        XCTAssertEqual(AgentIslandClick(raw: nil), .sessions)
        XCTAssertEqual(AgentIslandClick(raw: "bogus"), .sessions)
        XCTAssertEqual(AgentIslandClick(raw: "sessions"), .sessions)
        XCTAssertEqual(AgentIslandClick(raw: "copy"), .copy)
        XCTAssertEqual(AgentIslandClick(raw: "open"), .open, "an explicit stored open keeps working")
    }

    /// The Settings picker lists AgentIslandClick.allCases: three options, Agent Sessions first.
    func testClickSettingListsThreeOptionsInOrder() {
        XCTAssertEqual(AgentIslandClick.allCases, [.sessions, .open, .copy])
        XCTAssertEqual(AgentIslandClick.allCases.map(\.label),
                       ["Open in Agent Sessions", "Open in terminal", "Copy attach command"])
    }

    /// #1736: the new choice opens the window on that session for every jump target (a local terminal window too),
    /// collapses, starts no terminal and copies nothing.
    @MainActor func testSessionsSettingOpensTheWindowOnTheSessionUnderEveryTarget() {
        for target in [AgentJumpTarget.app(4242), .notAttached, .attachedElsewhere] {
            let s = session("api", .idle, dir: "/x/other dir")
            let (c, l) = clickController(target, .sessions, s)
            c.jump(s)
            XCTAssertEqual(l.shown, [s.key], "\(target)")
            XCTAssertTrue(l.calls.isEmpty && l.events.isEmpty && l.focused.isEmpty, "\(target): no terminal, no focus")
            XCTAssertNil(Pasteboard.general.string(forType: .string), "\(target): nothing copied")
            XCTAssertNil(c.store?.notices[s.key], "\(target)")
            XCTAssertEqual(c.store?.expanded, false, "\(target)")
        }
    }

    /// No window model to select in: today's terminal path. The window's own Open in terminal never comes back to it.
    @MainActor func testSessionsSettingFallsBackToTheTerminalPath() {
        let s = session("api", .idle, dir: "/x/other dir")
        let (c, l) = clickController(.notAttached, .sessions, s)
        c.showInSessions = { l.shown.append($0); return false }
        c.jump(s)
        XCTAssertEqual(l.shown, [s.key])
        XCTAssertEqual(l.calls.count, 1, "the window could not show it: a terminal opens")
        let (c2, l2) = clickController(.notAttached, .sessions, s)
        c2.jump(s, fromWindow: true)
        XCTAssertTrue(l2.shown.isEmpty, "Open in terminal from the window does not loop back")
        XCTAssertEqual(l2.calls.count, 1)
    }

    /// The controller reads the app's store on every click.
    @MainActor func testControllerReadsTheClickAndTerminalPreferences() {
        let was = (Preferences.agentIslandClick, Preferences.agentIslandTerminal)
        defer { Preferences.agentIslandClick = was.0; Preferences.agentIslandTerminal = was.1 }
        let c = AgentIslandController()
        Preferences.agentIslandClick = nil
        XCTAssertEqual(c.clickAction(), .sessions)
        Preferences.agentIslandClick = "open"
        XCTAssertEqual(c.clickAction(), .open)
        Preferences.agentIslandClick = "copy"
        XCTAssertEqual(c.clickAction(), .copy)
        Preferences.agentIslandTerminal = "terminal"
        XCTAssertEqual(c.terminal(), .terminal)
        Preferences.agentIslandTerminal = nil
        XCTAssertEqual(c.terminal(), AgentTerminal.isInstalled(.ghostty) ? .ghostty : .terminal)
    }

    func testTerminalDefaultIsGhosttyWhenInstalledElseTerminal() {
        let all: (AgentTerminal) -> Bool = { _ in true }, none: (AgentTerminal) -> Bool = { _ in false }
        XCTAssertEqual(AgentTerminal.resolve(raw: nil, installed: all), .ghostty)
        XCTAssertEqual(AgentTerminal.resolve(raw: nil, installed: none), .terminal)
        XCTAssertEqual(AgentTerminal.resolve(raw: "kitty", installed: all), .kitty)
        XCTAssertEqual(AgentTerminal.resolve(raw: "kitty", installed: { $0 == .ghostty }), .ghostty,
                       "an uninstalled pick falls back")
        XCTAssertEqual(AgentTerminal.resolve(raw: "terminal", installed: all), .terminal)
        XCTAssertEqual(AgentTerminal.available(installed: none), [.terminal], "Terminal always listed")
        XCTAssertEqual(AgentTerminal.available(installed: { $0 == .wezterm }), [.terminal, .wezterm])
        XCTAssertEqual(AgentTerminal.allCases.map(\.bundleID),
                       ["com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2",
                        "com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty"])
    }

    /// A name with spaces and both quotes, in a non-default dir: argv terminals get
    /// the words unquoted, script terminals get them shell-quoted.
    func testLaunchPerTerminalForANameWithSpacesAndQuotes() {
        let key = AgentSessionKey(dir: "/x/other dir", name: #"my "odd" it's"#)
        let argv = AgentIsland.attachArgv(key, dch: "/opt/my bin/dch")
        XCTAssertEqual(argv, ["/usr/bin/env", "DCH_SOCKET_DIR=/x/other dir", "/opt/my bin/dch", "-n", #"my "odd" it's"#])
        XCTAssertEqual(AgentTerminal.alacritty.launch(argv), .arguments(["-e"] + argv))
        XCTAssertEqual(AgentTerminal.wezterm.launch(argv), .arguments(["start", "--"] + argv))
        XCTAssertEqual(AgentTerminal.kitty.launch(argv), .arguments(argv))
        let want = "#!/bin/sh\n/bin/rm -f \"$0\"\nexec /usr/bin/env 'DCH_SOCKET_DIR=/x/other dir' '/opt/my bin/dch' -n 'my \"odd\" it'\\''s'\n"
        XCTAssertEqual(AgentTerminal.terminal.launch(argv), .script(want))
        XCTAssertEqual(AgentTerminal.iterm.launch(argv), .script(want))
        XCTAssertEqual(AgentTerminal.ghostty.launch(argv), .script(want),
                       "Ghostty: a window in the running instance, not a new instance per click")
    }

    /// The script round-trips through a real /bin/sh: a stand-in "dch" prints its
    /// env dir and argv, and the script deletes itself. No terminal, no dch.
    func testTerminalScriptRunsTheExactArgvAndDeletesItself() throws {
        let dir = tempDir()
        let fake = dir.appendingPathComponent("fake dch")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$DCH_SOCKET_DIR\" \"$@\"\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let key = AgentSessionKey(dir: "/x/other dir", name: #"my "odd" it's $HOME `x`"#)
        guard case .script(let text) = AgentTerminal.terminal.launch(AgentIsland.attachArgv(key, dch: fake.path)) else {
            return XCTFail("Terminal runs a script")
        }
        let file = dir.appendingPathComponent("a.command")
        try Data(text.utf8).write(to: file)
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [file.path]
        p.standardOutput = out
        try p.run()
        p.waitUntilExit()
        let got = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(got, "/x/other dir\n-n\n\(key.name)\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the script deletes itself")
    }

    @MainActor func testAppTargetJumpsUnderEitherSetting() {
        for click in [AgentIslandClick.open, .copy] {
            let s = session("s", .idle)
            let (c, l) = clickController(.app(4242), click, s)
            c.jump(s)
            XCTAssertEqual(l.focused, [4242], "\(click)")
            XCTAssertTrue(l.calls.isEmpty, "\(click): a window to jump to opens nothing")
            XCTAssertNil(Pasteboard.general.string(forType: .string), "\(click)")
            XCTAssertEqual(c.store?.expanded, false, "\(click)")
        }
    }

    /// Not attached, or only in tmux/ssh: one click opens the chosen terminal with
    /// the attach argv, with no two-click notice and no copy, then collapses.
    @MainActor func testOpenSettingLaunchesTheTerminalForUnjumpableTargets() {
        for target in [AgentJumpTarget.notAttached, .attachedElsewhere] {
            let s = session(#"my "odd" it's"#, .idle, dir: "/x/other dir")
            let (c, l) = clickController(target, .open, s)
            c.jump(s)
            XCTAssertEqual(l.calls.count, 1, "\(target)")
            XCTAssertEqual(l.calls.first?.0, .kitty, "\(target)")
            XCTAssertEqual(l.calls.first?.1, .arguments(AgentIsland.attachArgv(s.key, dch: "/opt/fake/dch")), "\(target)")
            XCTAssertNil(c.store?.notices[s.key], "\(target): no notice")
            drain(c)
            XCTAssertEqual(c.store?.expanded, false, "\(target): collapses once open")
            XCTAssertNil(Pasteboard.general.string(forType: .string), "\(target): nothing copied")
            XCTAssertTrue(l.focused.isEmpty)
            XCTAssertTrue(l.events.isEmpty, "\(target): only Ghostty gets an Apple Event")
        }
    }

    /// #3283: a session of another Mac: no window here is its own, so none is focused or searched; the terminal the settings
    /// name attaches there, or the command is copied. A host or name dch would read as a flag opens nothing.
    @MainActor func testAFarSessionOpensOnItsMacAndFocusesNoLocalWindow() {
        let s = session("a;b", .idle, dir: "@mini")
        for click in [AgentIslandClick.sessions, .open] {
            let (c, l) = clickController(.app(4242), click, s)
            c.jump(s, fromWindow: true)
            XCTAssertEqual(l.calls.map(\.1), [.arguments(AgentIsland.attachArgv(s.key, dch: "/opt/fake/dch"))], "\(click)")
            XCTAssertTrue(l.focused.isEmpty && l.shown.isEmpty, "\(click)")
            drain(c)
        }
        let (c, l) = clickController(.app(4242), .copy, s)
        c.jump(s, fromWindow: true)
        XCTAssertTrue(l.calls.isEmpty)
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "dch --host mini -a 'a;b'")
        for (dir, name) in [("@-x", "api"), ("@mini", "-k"), ("@", "api")] {
            let bad = session(name, .idle, dir: dir)
            let (c, l) = clickController(.notAttached, .open, bad)
            c.jump(bad, fromWindow: true)
            XCTAssertTrue(l.calls.isEmpty && l.events.isEmpty, "\(dir) \(name)")
        }
    }

    @MainActor func testCopySettingCopiesANotAttachedSession() {
        let s = session("s", .idle, dir: "/x/other dir")
        let (c, l) = clickController(.notAttached, .copy, s)
        c.jump(s)
        XCTAssertTrue(l.calls.isEmpty)
        XCTAssertEqual(Pasteboard.general.string(forType: .string),
                       AgentIsland.attachCommand(s.key, defaultDir: DchCommand.defaultSocketDir))
        XCTAssertEqual(c.store?.notices[s.key], "Attach command copied")
    }

    @MainActor func testFailedOpenCopiesAndSaysSo() {
        let s = session("s", .idle, dir: "/x/other dir")
        let (c, l) = clickController(.notAttached, .open, ok: false, s)
        c.jump(s)
        XCTAssertEqual(l.calls.count, 1)
        drain(c)
        XCTAssertEqual(Pasteboard.general.string(forType: .string),
                       AgentIsland.attachCommand(s.key, defaultDir: DchCommand.defaultSocketDir))
        XCTAssertEqual(c.store?.notices[s.key], "Couldn't open kitty, attach command copied")
        XCTAssertEqual(c.store?.expanded, true, "the notice stays on screen")
    }

    @MainActor func testASecondClickWhileLaunchingOpensNothing() {
        let s = session("s", .idle)
        let (c, l) = clickController(.notAttached, .open, ok: nil, s)
        c.jump(s)
        c.jump(s)
        XCTAssertEqual(l.calls.count, 1, "one window per launch")
        l.done.first?(true)
        drain(c)
        c.jump(s)
        XCTAssertEqual(l.calls.count, 2, "the launch finished: a click opens again")
    }

    // MARK: - Ghostty Apple Event (#505)

    private func code(_ s: String) -> FourCharCode { s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }

    /// The configuration record's command, its env list, and its key count.
    private func ghosttyConfig(_ e: NSAppleEventDescriptor) -> (command: String?, env: [String], keys: Int) {
        let cfg = e.paramDescriptor(forKeyword: code(e.eventID == code("NTab") ? "GNtS" : "GNwS"))
        let env = cfg?.forKeyword(code("GScE"))
        return (cfg?.forKeyword(code("GScC"))?.stringValue,
                (0..<(env?.numberOfItems ?? 0)).compactMap { env?.atIndex($0 + 1)?.stringValue },
                cfg?.numberOfItems ?? 0)
    }

    func testGhosttyEventForAPlainName() {
        let e = AgentIsland.ghosttyNewWindow(AgentSessionKey(dir: "/d", name: "s"), dch: "/opt/fake/dch")
        XCTAssertEqual(e.eventClass, code("Ghst"))
        XCTAssertEqual(e.eventID, code("NWin"))
        let target = e.attributeDescriptor(forKeyword: keyAddressAttr)
        XCTAssertEqual(target?.descriptorType, typeApplicationBundleID)
        XCTAssertEqual(target.map { String(decoding: $0.data, as: UTF8.self) }, "com.mitchellh.ghostty")
        let cfg = ghosttyConfig(e)
        XCTAssertEqual(cfg.command, "/usr/bin/env DCH_SOCKET_DIR=/d /opt/fake/dch -n s",
                       "the env lead, no direct:/shell: prefix, no exec")
        XCTAssertEqual(cfg.keys, 1, "the command only; the dir rides in env's argument")
    }

    /// #527: new tab with the same configuration and no `in`, so Ghostty picks its
    /// main window, or makes a window when it has none.
    func testGhosttyNewTabEventCarriesTheConfigurationAndNoTargetWindow() {
        let key = AgentSessionKey(dir: "/d", name: "s")
        let e = AgentIsland.ghosttyNewTab(key, dch: "/opt/fake/dch")
        XCTAssertEqual(e.eventClass, code("Ghst"))
        XCTAssertEqual(e.eventID, code("NTab"))
        let target = e.attributeDescriptor(forKeyword: keyAddressAttr)
        XCTAssertEqual(target.map { String(decoding: $0.data, as: UTF8.self) }, "com.mitchellh.ghostty")
        XCTAssertNil(e.paramDescriptor(forKeyword: code("GNtW")), "no in: Ghostty's preferred parent, or a new window")
        XCTAssertNil(e.paramDescriptor(forKeyword: code("GNwS")), "new tab's own configuration keyword")
        XCTAssertEqual(e.numberOfItems, 1, "the configuration only")
        let cfg = ghosttyConfig(e)
        XCTAssertEqual(cfg.command, ghosttyConfig(AgentIsland.ghosttyNewWindow(key, dch: "/opt/fake/dch")).command)
        XCTAssertEqual(cfg.command, "/usr/bin/env DCH_SOCKET_DIR=/d /opt/fake/dch -n s")
        XCTAssertEqual(cfg.keys, 1)
    }

    /// Quotes, backslashes, $ and backticks in the name, the dir and the dch path
    /// reach dch as one argv word each, through the wrapper Ghostty's binary runs a
    /// shell-mode command with (bash --noprofile --norc -c "exec -l <command>"),
    /// and dch's own argv[0] carries no login "-" (it re-execs itself from it).
    func testGhosttyEventCommandRoundTripsThroughGhosttysShell() throws {
        let dir = tempDir()
        // A real binary: a #! script's $0 is its path whatever argv[0] was.
        let fake = dir.appendingPathComponent(#"fake "dch" $x"#)
        let src = dir.appendingPathComponent("fake.c")
        try Data(#"""
            #include <stdio.h>
            #include <stdlib.h>
            int main(int argc, char **argv) {
                const char *d = getenv("DCH_SOCKET_DIR");
                printf("%s\n%s\n", argv[0], d ? d : "");
                for (int i = 1; i < argc; i++) printf("%s\n", argv[i]);
                return 0;
            }
            """#.utf8).write(to: src)
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-o", fake.path, src.path]
        try cc.run()
        cc.waitUntilExit()
        XCTAssertEqual(cc.terminationStatus, 0, "the stand-in dch compiles")
        let key = AgentSessionKey(dir: #"/x/other dir "q" it's $HOME \b=c"#, name: #"my "odd" it's $HOME `x` \n \"#)
        // #529: and a dch path with "=", which env alone would read as an assignment.
        let equals = dir.appendingPathComponent(#"fake "dch" $x=y"#)
        try FileManager.default.copyItem(at: fake, to: equals)
        for dch in [fake.path, equals.path] {
            let cfg = ghosttyConfig(AgentIsland.ghosttyNewWindow(key, dch: dch))
            XCTAssertEqual(cfg.command, AgentIsland.attachArgv(key, dch: dch).map(AgentIsland.shellQuoted).joined(separator: " "))
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["--noprofile", "--norc", "-c", "exec -l \(cfg.command ?? "")"]
            var env = ["PATH": "/usr/bin:/bin"]
            for kv in cfg.env { let pair = kv.split(separator: "=", maxSplits: 1).map(String.init); env[pair[0]] = pair[1] }
            p.environment = env   // whatever list the event carries, as Ghostty would apply it
            p.standardOutput = out
            try p.run()
            p.waitUntilExit()
            let got = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let argv0 = got.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
            XCTAssertEqual(argv0, dch, "dch's argv[0] is its path, no leading -")
            XCTAssertEqual(got, "\(dch)\n\(key.dir)\n-n\n\(key.name)\n")
        }
    }

    /// Ghostty: the event goes, no script, no copy, and the island collapses.
    @MainActor func testGhosttyOpensByAppleEventAndCollapses() {
        let s = session(#"my "odd" it's"#, .idle, dir: "/x/other dir")
        let (c, l) = clickController(.notAttached, .open, s)
        c.terminal = { .ghostty }
        c.jump(s)
        XCTAssertEqual(l.events.map(\.eventID), [code("NTab")], "one event: a new tab")
        XCTAssertEqual(l.events.first.map(ghosttyConfig)?.command,
                       ghosttyConfig(AgentIsland.ghosttyNewTab(s.key, dch: "/opt/fake/dch")).command)
        drain(c)
        XCTAssertTrue(l.calls.isEmpty, "no .command script, so no Ghostty prompt")
        XCTAssertEqual(c.store?.expanded, false)
        XCTAssertNil(Pasteboard.general.string(forType: .string))
        XCTAssertNil(c.store?.notices[s.key])
        c.jump(s)
        XCTAssertEqual(l.events.count, 2, "the open finished: a click opens again")
    }

    /// Not running, no dictionary or AppleScript off: the script path, and the
    /// next click tries the event again. (#529: a timeout copies instead.)
    @MainActor func testGhosttyFallsBackToTheScriptWhenTheEventFails() {
        for status in [procNotFound, errAEEventNotHandled].map(OSStatus.init) {
            let s = session("s", .idle, dir: "/x/other dir")
            let (c, l) = clickController(.notAttached, .open, event: status, s)
            c.terminal = { .ghostty }
            c.jump(s)
            drain(c); drain(c)
            XCTAssertEqual(l.events.count, 1, "\(status)")
            XCTAssertEqual(l.calls.count, 1, "\(status)")
            XCTAssertEqual(l.calls.first?.0, .ghostty, "\(status)")
            XCTAssertEqual(l.calls.first?.1, AgentTerminal.ghostty.launch(AgentIsland.attachArgv(s.key, dch: "/opt/fake/dch")))
            XCTAssertEqual(c.store?.expanded, false, "\(status): the script opened")
            XCTAssertFalse(c.ghosttyDenied, "\(status)")
            c.jump(s)
            XCTAssertEqual(l.events.count, 2, "\(status): not a denial, so the event is tried again")
        }
    }

    /// -1743: the script this time, and no event for the rest of the run.
    @MainActor func testDeniedGhosttyStopsSendingEvents() {
        let s = session("s", .idle)
        let (c, l) = clickController(.notAttached, .open, event: OSStatus(errAEEventNotPermitted), s)
        c.terminal = { .ghostty }
        c.jump(s)
        drain(c); drain(c)
        XCTAssertEqual(l.events.map(\.eventID), [code("NTab")], "no new-window retry after a denial")
        XCTAssertEqual(l.calls.count, 1, "the denied click still opens by script")
        XCTAssertTrue(c.ghosttyDenied)
        c.jump(s)
        drain(c)
        XCTAssertEqual(l.events.count, 1, "denied: no second event")
        XCTAssertEqual(l.calls.count, 2)
    }

    /// #527: Ghostty refuses the tab (non-native fullscreen, -10000): a new window,
    /// then the script; a denial on the window still latches.
    @MainActor func testGhosttyNewTabFailureFallsBackToNewWindowThenScript() {
        let failed = OSStatus(errAEEventFailed), denied = OSStatus(errAEEventNotPermitted)
        for (statuses, script, latched) in [([failed, noErr], false, false), ([failed, failed], true, false),
                                            ([failed, denied], true, true)] {
            let s = session("s", .idle, dir: "/x/other dir")
            let (c, l) = clickController(.notAttached, .open, s)
            var queue = statuses
            c.terminal = { .ghostty }
            c.sendGhostty = { e, done in l.events.append(e); done(queue.isEmpty ? noErr : queue.removeFirst()) }
            c.jump(s)
            drain(c); drain(c); drain(c)
            XCTAssertEqual(l.events.map(\.eventID), [code("NTab"), code("NWin")], "\(statuses)")
            XCTAssertEqual(l.events.last.map(ghosttyConfig)?.command,
                           ghosttyConfig(AgentIsland.ghosttyNewTab(s.key, dch: "/opt/fake/dch")).command, "\(statuses)")
            XCTAssertEqual(l.calls.count, script ? 1 : 0, "\(statuses)")
            XCTAssertEqual(l.calls.first?.0, script ? .ghostty : nil, "\(statuses)")
            XCTAssertEqual(c.ghosttyDenied, latched, "\(statuses)")
            XCTAssertEqual(c.store?.expanded, false, "\(statuses): opened")
            XCTAssertNil(Pasteboard.general.string(forType: .string), "\(statuses)")
            queue = [noErr]
            c.jump(s)
            XCTAssertEqual(l.events.count, latched ? 2 : 3, "\(statuses): the open finished, a click opens again")
        }
    }

    /// QA F1: a failure that lands after teardown opens nothing, at either step:
    /// no further event, no script, no copy.
    @MainActor func testGhosttyFailureAfterTeardownOpensNothing() {
        let failed = OSStatus(errAEEventFailed)
        for (live, last) in [([], failed), ([], OSStatus(errAETimeout)), ([], OSStatus(errAEEventNotPermitted)),
                             ([failed], failed)] as [([OSStatus], OSStatus)] {
            let s = session("s", .idle)
            let (c, l) = clickController(.notAttached, .open, s)
            var pending: [@Sendable (OSStatus) -> Void] = []
            c.terminal = { .ghostty }
            c.sendGhostty = { e, done in l.events.append(e); pending.append(done) }
            c.jump(s)
            for status in live where !pending.isEmpty { pending.removeFirst()(status); drain(c) }
            XCTAssertEqual(l.events.count, live.count + 1, "\(live)")
            c.reload()   // extLive is false: teardown
            XCTAssertNil(c.store)
            guard !pending.isEmpty else { XCTFail("\(live): no event pending at teardown"); continue }
            pending.removeFirst()(last)
            drain(c); drain(c)
            XCTAssertEqual(l.events.count, live.count + 1, "\(live) \(last): no further event")
            XCTAssertTrue(l.calls.isEmpty, "\(live) \(last): no script")
            XCTAssertNil(Pasteboard.general.string(forType: .string), "\(live) \(last)")
        }
    }

    /// The event and then the script fail: copy with the existing notice.
    @MainActor func testGhosttyEventAndScriptBothFailCopies() {
        let s = session("s", .idle, dir: "/x/other dir")
        let (c, l) = clickController(.notAttached, .open, ok: false, event: OSStatus(procNotFound), s)
        c.terminal = { .ghostty }
        c.jump(s)
        drain(c); drain(c)
        XCTAssertEqual(l.events.count, 1)
        XCTAssertEqual(l.calls.count, 1)
        XCTAssertEqual(Pasteboard.general.string(forType: .string),
                       AgentIsland.attachCommand(s.key, defaultDir: DchCommand.defaultSocketDir))
        XCTAssertEqual(c.store?.notices[s.key], "Couldn't open Ghostty, attach command copied")
        XCTAssertEqual(c.store?.expanded, true)
    }

    /// #529 (QA L1): a timeout (-1712) may still have opened the tab or window, so
    /// nothing else opens; the attach command is copied and the notice says why.
    @MainActor func testGhosttyTimeoutCopiesAndOpensNothingMore() {
        let failed = OSStatus(errAEEventFailed), timeout = OSStatus(errAETimeout)
        for statuses in [[timeout], [failed, timeout]] {
            let s = session("s", .idle, dir: "/x/other dir")
            let (c, l) = clickController(.notAttached, .open, s)
            var queue = statuses
            c.terminal = { .ghostty }
            c.sendGhostty = { e, done in l.events.append(e); done(queue.isEmpty ? noErr : queue.removeFirst()) }
            c.jump(s)
            drain(c); drain(c); drain(c)
            XCTAssertEqual(l.events.map(\.eventID), Array([code("NTab"), code("NWin")].prefix(statuses.count)),
                           "\(statuses): no further event")
            XCTAssertTrue(l.calls.isEmpty, "\(statuses): no script")
            XCTAssertEqual(Pasteboard.general.string(forType: .string),
                           AgentIsland.attachCommand(s.key, defaultDir: DchCommand.defaultSocketDir), "\(statuses)")
            XCTAssertEqual(c.store?.notices[s.key], "Ghostty didn't answer, attach command copied", "\(statuses)")
            XCTAssertEqual(c.store?.expanded, true, "\(statuses): the notice stays on screen")
            XCTAssertFalse(c.ghosttyDenied, "\(statuses)")
            c.jump(s)
            XCTAssertEqual(l.events.count, statuses.count + 1, "\(statuses): the open finished, a click opens again")
        }
    }

    /// QA #333 L-1: a terminal launch that fails after teardown writes nothing to
    /// the pasteboard (the store guard in opened()).
    @MainActor func testLateLaunchFailureAfterTeardownCopiesNothing() {
        let s = session("s", .idle, dir: "/x/other dir")
        let (c, l) = clickController(.notAttached, .open, ok: nil, s)
        c.jump(s)
        XCTAssertEqual(l.calls.count, 1)
        c.reload()   // extLive is false: teardown
        XCTAssertNil(c.store)
        let before = Pasteboard.general.changeCount
        l.done.first?(false)
        drain(c)
        XCTAssertEqual(Pasteboard.general.changeCount, before, "no pasteboard write after teardown")
        XCTAssertNil(Pasteboard.general.string(forType: .string))
    }

    /// QA #333 L-2: a dch path with "=" reaches dch, not env's assignment list, for
    /// an argv terminal (kitty) and a script one (Terminal). A stand-in "dch".
    func testDchPathWithAnEqualsSignStillRunsDch() throws {
        let dir = tempDir().appendingPathComponent("a=b", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fake = dir.appendingPathComponent("fake=dch")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$DCH_SOCKET_DIR\" \"$@\"\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let key = AgentSessionKey(dir: "/x/other dir", name: "s=1")
        let argv = AgentIsland.attachArgv(key, dch: fake.path)
        XCTAssertEqual(AgentIsland.attachArgv(key, dch: "/opt/fake/dch"),
                       ["/usr/bin/env", "DCH_SOCKET_DIR=/x/other dir", "/opt/fake/dch", "-n", "s=1"], "no = in the path: as before")
        // No "--" after exec: /bin/dash, a valid /bin/sh, rejects `exec --`.
        XCTAssertEqual(argv, ["/usr/bin/env", "DCH_SOCKET_DIR=/x/other dir", "/bin/sh", "-c", #"exec "$0" "$@""#,
                              fake.path, "-n", "s=1"])
        guard case .arguments(let args) = AgentTerminal.kitty.launch(argv),
              case .script(let text) = AgentTerminal.terminal.launch(argv) else { return XCTFail("kitty argv, Terminal script") }
        let file = dir.appendingPathComponent("a.command")
        try Data(text.utf8).write(to: file)
        for (exe, rest) in [(args[0], Array(args.dropFirst())), ("/bin/sh", [file.path])] {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = rest
            p.standardOutput = out
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, exe)
            XCTAssertEqual(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                           "/x/other dir\n-n\ns=1\n", exe)
        }
    }

    /// QA #333 L-3: with the stored terminal gone the picker shows the fallback;
    /// picking that same one saves it (scratch Preferences domain).
    @MainActor func testPickingTheShownFallbackTerminalSavesIt() {
        let was = Preferences.agentIslandTerminal
        defer { Preferences.agentIslandTerminal = was }
        Preferences.agentIslandTerminal = "uninstalled"
        // QA #577: the pane's statics, not its State: a State read with no view installed is a runtime warning.
        let shown = AgentIslandPane.shownTerminal()
        XCTAssertEqual(shown, AgentTerminal.resolve(raw: nil, installed: AgentTerminal.isInstalled), "the fallback shows")
        AgentIslandPane.pickTerminal(shown)
        XCTAssertEqual(Preferences.agentIslandTerminal, shown.rawValue, "picking the shown fallback saves it")
    }

    /// A scripted cold start: the statuses each attempt returns, and what it did.
    private final class ColdStart: @unchecked Sendable {
        var statuses: [OSStatus]
        var attempts = 0, launches = 0, slept: [TimeInterval] = []
        init(_ s: [OSStatus]) { statuses = s }
        func deliver() -> OSStatus {
            GhosttyEventSender.deliver(
                attempt: { attempts += 1; return statuses.count > 1 ? statuses.removeFirst() : statuses[0] },
                launch: { launches += 1 }, sleep: { slept.append($0) })
        }
    }

    func testGhosttyColdStartLaunchesOnceAndRetriesUntilTheEventLands() {
        let r = ColdStart([OSStatus(procNotFound), OSStatus(procNotFound), OSStatus(procNotFound), noErr])
        XCTAssertEqual(r.deliver(), noErr)
        XCTAssertEqual(r.launches, 1, "launched once, no arguments")
        XCTAssertEqual(r.attempts, 4, "-600 while starting")
        XCTAssertEqual(r.slept, [0.5, 0.5, 0.5])
    }

    /// #545: -1708 was delivered (Ghostty opened the tab, then threw on its reply):
    /// resending opened 16 tabs, so it ends the retries.
    func testGhosttyColdStartNeverResendsADeliveredEvent() {
        let r = ColdStart([OSStatus(procNotFound), OSStatus(errAEEventNotHandled), noErr])
        XCTAssertEqual(r.deliver(), OSStatus(errAEEventNotHandled))
        XCTAssertEqual(r.launches, 1)
        XCTAssertEqual(r.attempts, 2, "one launch, one more send, no third tab")
    }

    /// #545: a minimal copy of Ghostty.sdef's two commands (tip build, 2026-10).
    private let ghosttySdef = """
        <dictionary title="Ghostty Scripting Dictionary">
          <suite name="Ghostty Suite" code="Ghst">
            <command name="new window" code="GhstNWin" description="Create a new Ghostty window.">
              <result type="window" description="The newly created window."/>
            </command>
            <command name="new tab" code="GhstNTab" description="Create a new Ghostty tab.">
              <result type="tab" description="The newly created tab."/>
            </command>
          </suite>
        </dictionary>
        """

    /// #545: the event's own class+id against the sdef, each command on its own.
    func testGhosttySdefDeclaresEachCommand() {
        let key = AgentSessionKey(dir: "/d", name: "s")
        let tab = AgentIsland.ghosttyNewTab(key, dch: "/opt/fake/dch")
        let window = AgentIsland.ghosttyNewWindow(key, dch: "/opt/fake/dch")
        let noTab = ghosttySdef.replacingOccurrences(of: "code=\"GhstNTab\"", with: "code=\"GhstXTab\"")
        let noWindow = ghosttySdef.replacingOccurrences(of: "code=\"GhstNWin\"", with: "code=\"GhstXWin\"")
        XCTAssertTrue(GhosttyEventSender.declares(ghosttySdef, tab))
        XCTAssertTrue(GhosttyEventSender.declares(ghosttySdef, window))
        XCTAssertFalse(GhosttyEventSender.declares(noTab, tab), "only new window declared")
        XCTAssertTrue(GhosttyEventSender.declares(noTab, window))
        XCTAssertFalse(GhosttyEventSender.declares(noWindow, window), "only new tab declared")
        XCTAssertTrue(GhosttyEventSender.declares(noWindow, tab))
        XCTAssertFalse(GhosttyEventSender.declares("", tab), "no dictionary")
        XCTAssertFalse(GhosttyEventSender.declares("", window))
        XCTAssertFalse(GhosttyEventSender.declares("<!-- GhstNTab was removed -->", tab), "a mention is not a code")
    }

    /// #545: a declared -1708 opened (noErr); an undeclared one stays -1708 and
    /// goes to the script; any other status passes through unread.
    func testGhosttyDeclaredUnhandledReplyCountsAsOpened() {
        let unhandled = OSStatus(errAEEventNotHandled)
        XCTAssertEqual(GhosttyEventSender.opened(unhandled, declared: { true }), noErr)
        XCTAssertEqual(GhosttyEventSender.opened(unhandled, declared: { false }), unhandled)
        for other in [noErr, OSStatus(procNotFound), OSStatus(errAETimeout), OSStatus(errAEEventFailed),
                      OSStatus(errAEEventNotPermitted)] {
            var asked = false
            XCTAssertEqual(GhosttyEventSender.opened(other, declared: { asked = true; return true }), other, "\(other)")
            XCTAssertFalse(asked, "\(other): the sdef is read only for a -1708")
        }
    }

    func testGhosttyColdStartGivesUpAfterEightSeconds() {
        let r = ColdStart([OSStatus(procNotFound)])
        XCTAssertEqual(r.deliver(), OSStatus(procNotFound))
        XCTAssertEqual(r.launches, 1)
        XCTAssertEqual(r.attempts, 17)
        XCTAssertEqual(r.slept.reduce(0, +), 8, accuracy: 0.001)
    }

    /// Running, or a status that is not "still starting": no launch, no retry.
    func testGhosttyEventOnlyRetriesAfterLaunchingIt() {
        for first in [noErr, OSStatus(errAEEventNotHandled), OSStatus(errAETimeout), OSStatus(errAEEventNotPermitted)] {
            let r = ColdStart([first, noErr])
            XCTAssertEqual(r.deliver(), first, "\(first)")
            XCTAssertEqual(r.launches, 0, "\(first): running Ghostty is never relaunched")
            XCTAssertEqual(r.attempts, 1, "\(first)")
        }
        let r = ColdStart([OSStatus(procNotFound), OSStatus(errAEEventNotPermitted), noErr])
        XCTAssertEqual(r.deliver(), OSStatus(errAEEventNotPermitted), "a denial mid-retry ends it")
        XCTAssertEqual(r.attempts, 2)
    }

    /// Through the controller: -600 then noErr opens with no script.
    @MainActor func testGhosttyColdStartOpensWithNoScript() {
        let s = session("s", .idle)
        let (c, l) = clickController(.notAttached, .open, s)
        let r = ColdStart([OSStatus(procNotFound), noErr])
        c.terminal = { .ghostty }
        c.sendGhostty = { _, done in done(r.deliver()) }
        c.jump(s)
        drain(c); drain(c)
        XCTAssertEqual(r.launches, 1)
        XCTAssertTrue(l.calls.isEmpty, "no script, so no Ghostty prompt")
        XCTAssertEqual(c.store?.expanded, false)
    }

    /// Through the controller: -600 for the whole budget opens by script; a
    /// -1743 during the retries still latches.
    @MainActor func testGhosttyColdStartFallsBackAndLatchesADenial() {
        for (statuses, denied) in [([procNotFound], false), ([procNotFound, errAEEventNotPermitted], true)] {
            let s = session("s", .idle)
            let (c, l) = clickController(.notAttached, .open, s)
            let r = ColdStart(statuses.map(OSStatus.init))
            c.terminal = { .ghostty }
            c.sendGhostty = { e, done in l.events.append(e); done(r.deliver()) }
            c.jump(s)
            drain(c); drain(c)
            XCTAssertEqual(l.calls.count, 1, "\(statuses): the script")
            XCTAssertEqual(c.ghosttyDenied, denied, "\(statuses)")
            c.jump(s)
            drain(c); drain(c)
            XCTAssertEqual(l.events.count, denied ? 1 : 2, "\(statuses)")
        }
    }

    @MainActor func testOutsideClickMonitorIsInstalledOnExpandAndRemovedOnCollapse() {
        final class Monitors: @unchecked Sendable { var installed = 0; var removed: [String] = [] }
        let m = Monitors(), c = AgentIslandController()
        c.showsPanel = false
        c.io = FakeIO().io
        c.store = AgentIslandStore(geometry: notched)
        c.store?.sessions = [session("s", .idle)]
        c.monitorClicks = { _ in m.installed += 1; return "monitor-\(m.installed)" }
        c.removeMonitor = { m.removed.append($0 as? String ?? "?") }
        c.setExpanded(true)
        XCTAssertEqual(m.installed, 1)
        XCTAssertNotNil(c.outsideClick)
        c.setExpanded(true)
        XCTAssertEqual(m.installed, 1, "already expanded: no second monitor")
        c.setExpanded(false)
        XCTAssertEqual(m.removed, ["monitor-1"])
        XCTAssertNil(c.outsideClick)
        c.setExpanded(true)
        c.reload()   // extLive is false: teardown removes the live monitor
        XCTAssertEqual(m.removed, ["monitor-1", "monitor-2"])
        XCTAssertNil(c.outsideClick)
    }

    // MARK: - Scanner and procargs (#477 L2)

    func testScannerReadsTheDirOnlyWhenItsMtimeMoves() throws {
        final class Count: @unchecked Sendable { var n = 0 }
        let dir = tempDir(), reads = Count(), fm = FileManager.default
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 100)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: dir.path)
        let scanner = AgentDirScanner(readDir: { reads.n += 1; return (try? fm.contentsOfDirectory(atPath: $0)) ?? [] })
        let key = AgentSessionKey(dir: dir.path, name: "s")
        XCTAssertEqual(scanner.scan([dir.path])[key]?.act, 100)
        XCTAssertEqual(reads.n, 1)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)],
                             ofItemAtPath: dir.appendingPathComponent("s.sock.act").path)
        XCTAssertEqual(scanner.scan([dir.path])[key]?.act, 200, "a sidecar is stat'd every tick")
        XCTAssertEqual(reads.n, 1, "the dir mtime held: no readdir")
        touch(dir, "t.sock")
        XCTAssertEqual(Set(scanner.scan([dir.path]).keys.map(\.name)), ["s", "t"])
        XCTAssertEqual(reads.n, 2, "a new entry moved the dir mtime")
        _ = scanner.scan([dir.path])
        XCTAssertEqual(reads.n, 2)
    }

    func testParseProcArgsOnTruncatedBuffersNeverTraps() {
        func words(_ argc: Int32, _ rest: String) -> [UInt8] {
            withUnsafeBytes(of: argc) { Array($0) } + Array(rest.utf8)
        }
        XCTAssertEqual(AgentIsland.parseProcArgs([]), [], "zero length")
        XCTAssertEqual(AgentIsland.parseProcArgs([3, 0, 0]), [], "shorter than the argc word")
        XCTAssertEqual(AgentIsland.parseProcArgs(words(3, "")), [], "argc alone")
        XCTAssertEqual(AgentIsland.parseProcArgs(words(3, "/opt/bin/dch")), [], "exec path with no terminator")
        XCTAssertEqual(AgentIsland.parseProcArgs(words(3, "/opt/bin/dch\0\0\0\0")), [], "padding, then nothing")
        XCTAssertEqual(AgentIsland.parseProcArgs(words(3, "/opt/bin/dch\0\0\0\0dch\0-n")), ["dch", "-n"],
                       "fewer args than argc, the last one unterminated")
        XCTAssertEqual(AgentIsland.parseProcArgs(words(.max, "/x\0\0\0\0\0\0a\0")), ["a"], "a huge argc stops at the end")
        XCTAssertEqual(AgentIsland.parseProcArgs(words(-1, "/x\0\0\0\0\0\0a\0")), [], "a negative argc is no argv")
    }

    /// #3126: the paths are 7, 8 and 9 bytes, on both sides of the multiple of 8 the arguments begin at.
    func testParseProcArgsWithAnEmptyFirstArgumentTakesNoVariable() {
        for path in ["/bin/ab", "/bin/abc", "/bin/abcd"] {
            var buf: [UInt8] = withUnsafeBytes(of: Int32(2)) { Array($0) }
            var padded = Array(path.utf8) + [0]
            while padded.count % 8 != 0 { padded.append(0) }
            buf += padded + Array("\0five\0SECRET=1\0".utf8)
            XCTAssertEqual(AgentIsland.parseProcArgs(buf), ["", "five"], path)
        }
    }

    func testShowSessionsPaneObservesTheIsolationPreferenceKey() {
        let was = Preferences.isolateRemoteSessions
        defer { Preferences.isolateRemoteSessions = was }
        Preferences.isolateRemoteSessions = !was
        XCTAssertEqual(Preferences.defaults.bool(forKey: AgentIslandPane.isolateKey), !was)
    }

    /// #486 B8: the picker reads the app's store, not .standard (the xctest domain here).
    @MainActor func testShowSessionsPaneReadsThePreferencesStore() {
        let was = Preferences.isolateRemoteSessions
        defer { Preferences.isolateRemoteSessions = was }
        let standard = UserDefaults.standard.bool(forKey: AgentIslandPane.isolateKey)
        Preferences.isolateRemoteSessions = !standard
        let isolate = AgentIslandPane().isolate
        XCTAssertEqual(isolate, !standard)
    }

    // MARK: - dch call timeout (#477)

    /// A dch call that never returns on its own: only killing its pid releases it.
    private final class Wedge: @unchecked Sendable {
        let lock = NSLock(), released = DispatchSemaphore(value: 0), timeout: TimeInterval
        var killed: [pid_t] = [], args: [[String]] = []
        init(timeout: TimeInterval) { self.timeout = timeout }
        func terminate(_ pid: pid_t) { lock.withLock { killed.append(pid) }; released.signal() }
        var io: AgentPromptIO {
            AgentPromptIO.live(run: { args, _ in
                self.lock.withLock { self.args.append(args) }
                return DchCommand.bounded(self.timeout, terminate: self.terminate) { onPid, _ in
                    onPid(4242)
                    self.released.wait()
                    return Data("late".utf8)
                } ?? Data()
            }, send: { args, _ in self.lock.withLock { self.args.append(args) }; return nil })
        }
    }

    @MainActor func testWedgedDchReadTimesOutKillsTheChildByPidAndLeavesMainFree() {
        let w = Wedge(timeout: 2), (c, s) = cardController(FakeIO())
        c.io = w.io
        let start = Date()
        c.refreshCards()   // the read wedges on the island queue for 2 s
        let hop = expectation(description: "main turns while the queue is stuck")
        DispatchQueue.main.async { hop.fulfill() }
        wait(for: [hop], timeout: 1)
        XCTAssertTrue(w.lock.withLock { w.killed.isEmpty }, "main turned before the timeout")
        drain(c)
        XCTAssertEqual(w.lock.withLock { w.killed }, [4242], "killed by its recorded pid")
        XCTAssertEqual(c.store?.cards[s.key], AgentPrompt.card(screen: ""), "a timed-out read is an empty screen")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    @MainActor func testWedgedDchAnswerTimesOutAsChangedAndFreesTheSession() throws {
        let w = Wedge(timeout: 0.3), (c, s) = cardController(FakeIO())
        c.io = w.io
        let p = try XCTUnwrap(AgentPrompt.parse(Self.bashScreen))
        c.answer(s, p, p.options[0])
        drain(c)
        XCTAssertEqual(w.lock.withLock { w.args }, [["--read", "s"]], "the guard read timed out: no status, no send")
        XCTAssertEqual(c.store?.cards[s.key], .changed)
        c.answer(s, p, p.options[0])   // no longer in flight
        drain(c)
        XCTAssertEqual(w.lock.withLock { w.args.count }, 2)
    }

    func testBoundedCallReturnsTheOutputAndNeverKillsAFinishedChild() {
        let out = DchCommand.bounded(5, terminate: { _ in XCTFail("finished in time") }) { onPid, _ in
            onPid(4242)
            return Data("ok".utf8)
        }
        XCTAssertEqual(out, Data("ok".utf8))
    }

    /// The default terminate is a real SIGKILL to the pid the body reported. 2 s
    /// leaves Process.run() room under load (#486: 0.3 s passed at 0.33 s).
    func testBoundedCallKillsARealChildByItsPid() throws {
        final class Child: @unchecked Sendable { let lock = NSLock(); var p: Process? }
        let child = Child(), start = Date()
        let out = DchCommand.bounded(2) { onPid, _ in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep")
            p.arguments = ["30"]
            guard (try? p.run()) != nil else { return Data("no child".utf8) }
            child.lock.withLock { child.p = p }
            onPid(p.processIdentifier)
            p.waitUntilExit()
            return Data("late".utf8)
        }
        XCTAssertTrue(out == nil, "timed out")
        let p = try XCTUnwrap(child.lock.withLock { child.p })
        p.waitUntilExit()
        XCTAssertEqual(p.terminationReason, .uncaughtSignal)
        XCTAssertEqual(p.terminationStatus, SIGKILL)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10, "killed, not slept out (30 s)")
    }

    // MARK: - Production routing into the bound (#486)

    /// Every dch call runs `dch` (a script that sleeps 10 s) with the island timeout
    /// at 0.3 s; both restored at teardown. Never a real dch, even under a mutant
    /// that skips runIsland: the seam is the executable itself.
    private func wedgedDch() throws {
        let dir = tempDir(), script = dir.appendingPathComponent("dch").path
        try "#!/bin/sh\nexec /bin/sleep 10\n".write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let timeout = DchCommand.islandTimeout
        DchCommand.dchPathOverride = script
        DchCommand.islandTimeout = 0.3
        addTeardownBlock { DchCommand.dchPathOverride = nil; DchCommand.islandTimeout = timeout }
    }

    /// B11.
    func testIslandTimeoutIsFourSeconds() {
        XCTAssertEqual(DchCommand.islandTimeout, 4)
    }

    /// B9: list's default runner is bounded, and a timed-out dir keeps its last sessions.
    func testListDefaultRunnerIsBoundedAndKeepsTheLastSessions() throws {
        try wedgedDch()
        let dir = tempDir(), start = Date()
        let last = [session("s", .blocked, dir: dir.path), session("t", .idle, dir: "/other")]
        var kept = last[0]
        kept.fresh = false   // #1133: kept, so not answerable by Always allow
        XCTAssertEqual(AgentIsland.list(dirs: [dir.path], keeping: last), [kept],
                       "--ls-json and -lj both timed out: this dir's last rows stand")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "two 0.3 s bounds, not two 10 s sleeps")
    }

    /// B9b: the prompt IO the controller uses by default is bounded too.
    func testLivePromptIOIsBounded() throws {
        try wedgedDch()
        let start = Date()
        XCTAssertEqual(AgentPromptIO.live.read(AgentSessionKey(dir: tempDir().path, name: "s")), "")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "one 0.3 s bound, not a 10 s sleep")
    }

    /// B14: the production launcher reports the real child pid, the one bounded kills.
    func testRunCapturingBothReportsTheChildPid() {
        DchCommand.dchPathOverride = "/bin/sh"
        defer { DchCommand.dchPathOverride = nil }
        var reported: [pid_t] = []
        let r = DchCommand.runCapturingBoth(args: ["-c", "echo $$"], env: [:], onPid: { reported.append($0) })
        let printed = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(reported.map(String.init), [printed])
    }

    /// #486 item 2: a timed-out list keeps the island up; dch answering "none" clears it.
    func testTimedOutListKeepsTheSessionsButAnEmptyAnswerClearsThem() {
        final class Dch: @unchecked Sendable { var out: Data?; var calls = 0 }
        let dir = tempDir(), f = Fake(), dch = Dch()
        touch(dir, "s.sock")
        dch.out = Data(#"[{"name":"s","alias":"","activity_epoch":1,"state":"blocked","agents":0}]"#.utf8)
        let p = AgentIslandPoller(now: { f.now }, dirs: { [dir.path] }, list: {
            AgentIsland.list(dirs: $0, keeping: $1) { _, _ in dch.calls += 1; return dch.out }
        })
        XCTAssertEqual(p.tick()?.map(\.state), [.blocked])
        dch.out = nil
        f.now += AgentPollGate.backstop
        // #1133: the first kept list differs from the last good one only in `fresh`: out once, then no change.
        XCTAssertEqual(p.tick()?.map(\.fresh), [false], "both calls timed out: the blocked row stays, marked kept")
        XCTAssertEqual(dch.calls, 3, "it did list: --ls-json, then --ls-json and -lj")
        f.now += AgentPollGate.backstop
        XCTAssertNil(p.tick(), "still timed out: no change, the blocked row stays")
        XCTAssertEqual(dch.calls, 5)
        dch.out = Data()
        f.now += AgentPollGate.backstop
        XCTAssertEqual(p.tick(), [], "dch answered with no rows: gone")
        XCTAssertEqual(dch.calls, 7)
    }

    /// #486 r2: --ls-json timing out is not the -lj answer; the -lj rows replace the kept ones.
    func testListJSONTimeoutFallsBackToTheLJRows() {
        let last = [session("s", .blocked, dir: "/d")]
        let rows = AgentIsland.list(dirs: ["/d"], keeping: last) { args, _ in
            args == ["-lj"] ? Data("t\tT\t5\n".utf8) : nil
        }
        XCTAssertEqual(rows, [AgentSession(key: AgentSessionKey(dir: "/d", name: "t"), alias: "T", activity: 5,
                                           state: .idle, agents: 0, wireState: "")])   // the -lj row: dch gave no state
    }

    // MARK: - Session meta (#506)

    private func pr(_ repo: String, _ num: Int, url: String? = nil, title: String = "") -> DchSessionMeta.PR {
        .init(url: url ?? "https://github.com/\(repo)/pull/\(num)", repo: repo, num: num, title: title)
    }

    func testListCarriesMetaIntoTheSession() {
        let json = #"[{"name":"x","state":"working","meta":{"prs":{"open":[],"merged":4}}},{"name":"y","state":"idle"}]"#
        let rows = AgentIsland.list(dirs: ["/d"]) { _, _ in Data(json.utf8) }
        XCTAssertEqual(rows.map(\.meta), [DchSessionMeta(merged: 4), nil])
    }

    /// #762: the row draws no tasks (#772: the meta no longer carries them).
    func testMergedLabelAndRowLabelWithMeta() {
        XCTAssertEqual(AgentIsland.mergedCount(DchSessionMeta(merged: 18)), 18)
        XCTAssertTrue(AgentIsland.mergedCount(DchSessionMeta(merged: 0)) == nil)
        XCTAssertTrue(AgentIsland.mergedCount(nil) == nil)
        let s = session("s", .working, activity: 100, alias: "T")
        var m = s; m.meta = DchSessionMeta(openPRs: [pr("o/r", 12)], merged: 3)
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(s, now: 112), "T, Working", "no meta: unchanged")
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(m, now: 112),
                       "T, Working, 3 merged pull requests, open pull requests o/r#12", "#525: owner kept here; no tasks")
        m.meta = DchSessionMeta(openPRs: (1...5).map { pr("o/r", $0) })
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(m, now: 112),
                       "T, Working, open pull requests o/r#1, o/r#2, o/r#3 and 2 more pending PRs", "QA #347 L-e")
        m.meta = DchSessionMeta(openPRs: (1...4).map { pr("o/r", $0) })
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(m, now: 112),
                       "T, Working, open pull requests o/r#1, o/r#2, o/r#3 and 1 more pending PR")
    }

    /// QA #347 L-d: every drawn count caps at "99999+".
    func testCountsCapAt99999() {
        XCTAssertEqual([99_999, 100_000, Int.max].map(AgentIsland.count), ["99999", "99999+", "99999+"])
        XCTAssertEqual(AgentIsland.mergedCount(DchSessionMeta(merged: 100_000)).map(AgentSidebar.Count.merged.words),
                       "99999+ merged pull requests")
        var s = session("s", .working, activity: 100, alias: "T")
        s.meta = DchSessionMeta(merged: Int.max)
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(s, now: 112), "T, Working, 99999+ merged pull requests")
        // Layout: an Int.max merged label still leaves the chips their room.
        let three = (1...3).map { pr("o/r", $0) }
        XCTAssertEqual(AgentIsland.prChips(DchSessionMeta(openPRs: three, merged: Int.max)).chips.count, 3)
    }

    /// The width of `chips` plus a "+M pending PRs" chip and the merged count,
    /// as the PR line lays them out.
    private func lineWidth(_ meta: DchSessionMeta, _ chips: [AgentIsland.PRChip], _ more: Int) -> CGFloat {
        let parts = chips.map { AgentIsland.chipWidth($0.label) } + (more > 0 ? [AgentIsland.chipWidth(AgentIsland.moreLabel(more))] : [])
        let merged = AgentIsland.mergedCount(meta).map { AgentIsland.countWidth(.merged, $0) + AgentIsland.mergedGap } ?? 0
        return parts.reduce(0, +) + CGFloat(max(parts.count - 1, 0)) * AgentIsland.chipSpacing + merged
    }

    /// QA #347 L-c, #525: the worst case (Int.max merged, 50 long PRs with
    /// 10-digit numbers) still shows one cut chip and measures within the PR
    /// line, "+M pending PRs" and merged count included.
    func testWorstCaseChipLineFitsTheBudget() {
        let meta = DchSessionMeta(openPRs: (1...50).map { pr("o/\(String(repeating: "a", count: 100))", 1_234_567_890 + $0) },
                                  merged: Int.max)
        let (chips, more) = AgentIsland.prChips(meta)
        XCTAssertEqual(chips.map(\.label), [String(repeating: "a", count: AgentIsland.maxRepoChars - 1) + "…#1234567891"],
                       "one chip, its repo cut at maxRepoChars")
        XCTAssertEqual(more, 49)
        XCTAssertLessThanOrEqual(lineWidth(meta, chips, more), AgentIsland.prChipBudget)
        XCTAssertEqual(AgentIsland.prChipBudget, AgentIslandGeometry.rowTextWidth)
        XCTAssertEqual(AgentIslandGeometry.rowTextWidth, CGFloat(392), "480 - 2 * 21 list inset - 8 - 14 - 10 - 14")
    }

    /// #525: the operator's preview, and 1, 2, 3 chips then the overflow chip.
    func testPRLineChipsAtTheLineBudget() {
        func labels(_ prs: [DchSessionMeta.PR], merged: Int? = nil) -> ([String], Int) {
            let r = AgentIsland.prChips(DchSessionMeta(openPRs: prs, merged: merged))
            return (r.chips.map(\.label), r.more)
        }
        let cde = pr("acme/payments-api", 370), sol = pr("acme/web-shop", 20399)
        let ads = pr("acme/notification-service", 13509)
        XCTAssertEqual(labels([cde]).0, ["payments-api#370"], "owner dropped")
        XCTAssertEqual(labels([cde, sol], merged: 66).0, ["payments-api#370", "web-shop#20399"])
        XCTAssertEqual(labels([ads, sol], merged: 63).0, ["notification-service#13509", "web-shop#20399"],
                       "perf-1: both fit, the long repo uncut")
        XCTAssertEqual(labels([cde, sol, pr("o/r", 1)], merged: 66).0, ["payments-api#370", "web-shop#20399", "r#1"])
        let sec = labels([cde, sol, pr("o/r", 1), pr("o/s", 2)], merged: 66)
        // #1137: the merged count is drawn as symbol plus number, narrower than "66 merged": a third chip and +1 fit
        // (332 pt of chips against 392 less the drawn count and its gap; the old words left 329).
        XCTAssertEqual(sec.0, ["payments-api#370", "web-shop#20399", "r#1"], "sec-1: a third chip and +1 fit")
        XCTAssertEqual(sec.1, 1)
        let wide = labels([cde, sol, ads], merged: 99_999)
        XCTAssertEqual(wide.0, ["payments-api#370", "web-shop#20399"], "three wide chips do not fit")
        XCTAssertEqual(wide.1, 1)
        let four = labels((1...4).map { pr("o/r", $0) }, merged: 66)
        XCTAssertEqual(four.0, ["r#1", "r#2", "r#3"], "the cap is 3 chips")
        XCTAssertEqual(four.1, 1)
        let ten = labels((1...10).map { pr("o/r", $0) })
        XCTAssertEqual(ten.0, ["r#1", "r#2", "r#3"])
        XCTAssertEqual(ten.1, 7)
        XCTAssertEqual(AgentIsland.moreLabel(1), "+1 pending PR")
        XCTAssertEqual(AgentIsland.moreLabel(2), "+2 pending PRs")
        XCTAssertEqual(AgentIsland.moreLabel(49), "+49 pending PRs")
    }

    /// #525: a long repo stays whole while it fits; cut with "…" only when the
    /// chips cannot otherwise fit, more chips before uncut names.
    func testLongReposAreCutOnlyWhenTheChipsDoNotFitOtherwise() {
        let long = String(repeating: "r", count: 40)
        let one = AgentIsland.prChips(DchSessionMeta(openPRs: [pr("o/\(long)", 1)]))
        XCTAssertEqual(one.chips.map(\.label), ["\(long)#1"], "one long chip fits whole")
        let meta = DchSessionMeta(openPRs: (1...3).map { pr("o/\(long)", $0) })
        let (chips, more) = AgentIsland.prChips(meta)
        let cut = String(repeating: "r", count: AgentIsland.maxRepoChars - 1) + "…"
        XCTAssertEqual(chips.map(\.label), ["\(cut)#1", "\(cut)#2"], "two cut chips beat one whole one")
        XCTAssertEqual(more, 1)
        XCTAssertLessThanOrEqual(lineWidth(meta, chips, more), AgentIsland.prChipBudget)
        XCTAssertEqual(chips.map(\.fullName), ["o/\(long)#1", "o/\(long)#2"])
        XCTAssertEqual(chips.first?.help, "o/\(long)#1", "no title: the full name alone")
        let titled = AgentIsland.prChips(DchSessionMeta(openPRs: [pr("acme/web-shop", 7, title: "Fix it")])).chips
        XCTAssertEqual(titled.first?.help, "acme/web-shop#7 — Fix it")
        // At exactly the cap a repo is never cut.
        let capped = String(repeating: "c", count: AgentIsland.maxRepoChars)
        let atCap = AgentIsland.prChips(DchSessionMeta(openPRs: (1...3).map { pr("o/\(capped)", 1_000_000_000 + $0) }))
        XCTAssertFalse(atCap.chips.isEmpty)
        XCTAssertTrue(atCap.chips.allSatisfy { $0.label.hasPrefix(capped + "#") }, "\(atCap.chips.map(\.label))")
        let none = AgentIsland.prChips(meta, budget: 0)
        XCTAssertEqual(none.chips, [])
        XCTAssertEqual(none.more, 3, "nothing fits: only the overflow chip")
    }

    func testPRChipsCapWithPlusMAndFitTheBudget() {
        let many = DchSessionMeta(openPRs: (1...10).map { pr("o/r", $0) })
        let (chips, more) = AgentIsland.prChips(many)
        XCTAssertEqual(chips.map(\.label), ["r#1", "r#2", "r#3"])
        XCTAssertEqual(more, 7)
        XCTAssertEqual(AgentIsland.prChips(DchSessionMeta(openPRs: [pr("o/r", 1)])).more, 0)
        XCTAssertEqual(AgentIsland.prChips(nil).chips, [])
        // The merged count takes its width and gap out of the chips' budget.
        let three = AgentIsland.prChips(many).chips
        let tight = AgentIsland.chipWidth("r#1") + AgentIsland.chipSpacing + AgentIsland.chipWidth(AgentIsland.moreLabel(9))
        XCTAssertEqual(AgentIsland.prChips(many, budget: tight).chips.count, 1)
        let mergedMeta = DchSessionMeta(openPRs: many.openPRs, merged: 999_999_999)
        let merged = AgentIsland.prChips(mergedMeta, budget: tight + AgentIsland.countWidth(.merged, 999_999_999) + AgentIsland.mergedGap)
        XCTAssertEqual(merged.chips.count, 1, "budget less merged and gap is exactly one chip")
        XCTAssertEqual(AgentIsland.prChips(mergedMeta, budget: tight).chips.count, 0)
        let short = tight + AgentIsland.countWidth(.merged, 999_999_999) + AgentIsland.mergedGap - 0.5
        XCTAssertEqual(AgentIsland.prChips(mergedMeta, budget: short).chips.count, 0, "the full gap, not a chip spacing")
        XCTAssertEqual(merged.chips.count + merged.more, 10)
        XCTAssertEqual(three.count, 3)

        // Long names and numbers: fewer chips, all measured inside the budget with the "+M".
        let wide = DchSessionMeta(openPRs: (1...50).map { pr("o/a-very-long-repository-name-\($0)", 123_456_780 + $0) })
        let w = AgentIsland.prChips(wide)
        XCTAssertLessThan(w.chips.count, AgentIsland.maxPRChips)
        XCTAssertEqual(w.chips.count + w.more, 50)
        XCTAssertEqual(w.chips.first?.label.hasPrefix("a-very-long-"), true)
        XCTAssertLessThanOrEqual(lineWidth(wide, w.chips, w.more), AgentIsland.prChipBudget)
        XCTAssertEqual(AgentIsland.prChips(wide, budget: 0).chips, [], "nothing fits: only the +M")

        let titled = AgentIsland.prChips(DchSessionMeta(openPRs: [pr("o/r", 1, title: String(repeating: "x", count: 500))]))
        XCTAssertEqual(titled.chips.first?.title.count, AgentIsland.maxTitleChars)
    }

    /// QA #347 Q1: the k-loop counts the "+M" chip. One point short of 3 chips
    /// plus "+1 pending PR": without that term 3 chips would draw past the budget.
    func testPRChipsCountThePlusMChipWidth() {
        let four = DchSessionMeta(openPRs: (1...4).map { pr("o/r", $0) })
        let three = (1...3).reduce(0) { $0 + AgentIsland.chipWidth("r#\($1)") } + 2 * AgentIsland.chipSpacing
        let budget = three + AgentIsland.chipSpacing + AgentIsland.chipWidth(AgentIsland.moreLabel(1)) - 1
        let r = AgentIsland.prChips(four, budget: budget)
        XCTAssertEqual(r.chips.map(\.label), ["r#1", "r#2"], "two chips and +2 fit, three and +1 do not")
        XCTAssertEqual(r.more, 2)
        XCTAssertLessThanOrEqual(lineWidth(four, r.chips, r.more), budget)
    }

    /// QA #363 a: the cut pass leaves a repo of exactly `maxRepoChars` whole
    /// (`>`, not `>=`), even when the cut pass is the one that fits.
    func testCutPassLeavesARepoAtTheCapWhole() {
        let c18 = String(repeating: "c", count: AgentIsland.maxRepoChars)
        let meta = DchSessionMeta(openPRs: [pr("o/" + c18, 1), pr("o/" + String(repeating: "a", count: 30), 2),
                                            pr("o/" + String(repeating: "b", count: 30), 3)])
        let chips = AgentIsland.prChips(meta).chips
        XCTAssertEqual(chips.first?.label, c18 + "#1")
        XCTAssertEqual(chips.dropFirst().first?.label, String(repeating: "a", count: AgentIsland.maxRepoChars - 1) + "…#2",
                       "the cut pass is the one that fit")
    }

    @MainActor
    func testPRClickOpensOnlyAnAllowlistedURLThroughTheSeam() {
        var opened: [URL] = []
        let saved = AgentIsland.openURL
        AgentIsland.openURL = { opened.append($0) }
        defer { AgentIsland.openURL = saved }
        let meta = DchSessionMeta(openPRs: [
            pr("o/r", 12),
            pr("o/r", 13, url: "https://github.com.evil.com/o/r/pull/13"),
            pr("o/r", 14, url: "http://github.com/o/r/pull/14"),
        ])
        let chips = AgentIsland.prChips(meta).chips
        XCTAssertEqual(chips.map(\.label), ["r#12", "r#13", "r#14"], "a rejected URL still shows, as a label")
        XCTAssertEqual(chips.map { $0.url != nil }, [true, false, false])
        // #522: owner over 39 characters.
        let long = AgentIsland.prChips(DchSessionMeta(openPRs: [pr("o/r", 15, url: "https://github.com/\(String(repeating: "o", count: 40))/r/pull/15")])).chips
        XCTAssertEqual(long.map(\.label), ["r#15"])
        XCTAssertNil(long.first?.url, "an over-long owner is a label, never opened")
        chips.forEach(AgentIsland.open)
        XCTAssertEqual(opened, [URL(string: "https://github.com/o/r/pull/12")!])
        AgentIsland.open(AgentIsland.PRChip(label: "x#1", title: "", url: nil))
        XCTAssertEqual(opened.count, 1, "a label chip opens nothing")
    }

    /// QA #347 L-f: unstubbed, the default seam opens nothing under XCTest.
    @MainActor
    func testDefaultOpenURLOpensNothingUnderXCTest() {
        var reached: [URL] = []
        let saved = AgentIsland.workspaceOpen
        AgentIsland.workspaceOpen = { reached.append($0); return true }
        defer { AgentIsland.workspaceOpen = saved }
        AgentIsland.open(AgentIsland.PRChip(label: "r#12", title: "", url: URL(string: "https://github.com/o/r/pull/12")))
        XCTAssertEqual(reached, [])
    }

    /// QA I1: `dch --meta` writes only .sock.meta; the stamp must see it or PRs
    /// and tasks wait for the 30 s backstop (#768; 10 s then).
    func testMetaSidecarAloneTriggersAFetch() {
        let dir = tempDir(), f = Fake()
        touch(dir, "s.sock")
        touch(dir, "s.sock.act", mtime: 9_000)
        touch(dir, "s.sock.meta", mtime: 9_000)
        let p = poller([dir.path], f)
        _ = p.tick(); f.now += 2; _ = p.tick()
        f.now += 5; _ = p.tick()
        XCTAssertEqual(f.calls.count, 2)
        touch(dir, "s.sock.meta", mtime: 10_007)
        f.now += 1; _ = p.tick()
        XCTAssertEqual(f.calls.count, 3, ".meta only")
        XCTAssertEqual(AgentDirScanner().scan([dir.path])[AgentSessionKey(dir: dir.path, name: "s")]?.meta, 10_007)
    }

    // MARK: - Geometry

    /// 14" MacBook Pro: 1512 x 982, notch 185 x 32 between two auxiliary areas.
    private let notched = AgentIslandGeometry.make(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
        topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32),
        safeTop: 32)

    func testNotchedScreenGeometry() {
        XCTAssertEqual(notched.notchWidth, 185)
        XCTAssertEqual(notched.barHeight, 32)
        XCTAssertEqual(notched.frame(notched.collapsedSize), CGRect(x: 632, y: 950, width: 249, height: 32),
                       "notch plus two 32 pt ears, centred, flush with the top")
        XCTAssertEqual(notched.frame(notched.expandedSize(rows: 3)),
                       CGRect(x: 516, y: 982 - (32 + 4 + 126 + 12), width: 480, height: 32 + 4 + 126 + 12))
        XCTAssertEqual(notched.expandedSize(rows: 20), notched.expandedSize(rows: 6), "scrolls after 6 rows")
    }

    func testNotchlessScreenGeometry() {
        let g = AgentIslandGeometry.make(
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415), topLeft: nil, topRight: nil, safeTop: 0)
        XCTAssertEqual(g.notchWidth, 0)
        XCTAssertEqual(g.barHeight, 25, "inside the menu bar")
        XCTAssertEqual(g.frame(g.collapsedSize), CGRect(x: 1512 + 1280 - 25, y: 1415, width: 50, height: 25))
        XCTAssertEqual(g.frame(g.expandedSize(rows: 1)).width, 480)
        XCTAssertEqual(g.frame(g.expandedSize(rows: 1)).midX, 1512 + 1280)
        let hidden = AgentIslandGeometry.make(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                              visibleFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                              topLeft: nil, topRight: nil, safeTop: 0)
        XCTAssertEqual(hidden.barHeight, 24, "auto-hidden menu bar")
        XCTAssertEqual(hidden.expandedSize(rows: 1).width, 480)
    }

    /// #525: two lines without PR meta, three with a PR line.
    func testRowHeightsPerRow() {
        var s = session("s", .working)
        // #1371: 42 and 60 at UI scale 1.0 (were 48 and 64); the merged count is on line two, so alone it adds no line.
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: .all), 42, "no meta: two lines, as before")
        s.meta = DchSessionMeta()
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: .all), 42, "an empty meta draws nothing")
        s.meta = DchSessionMeta(openPRs: [.init(url: "x", repo: "o/r", num: nil, title: "")])
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: .all), 42, "a PR with no label draws nothing")
        s.meta = DchSessionMeta(merged: 0)
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: .all), 42)
        s.meta = DchSessionMeta(merged: 3)
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: .all), AgentIslandGeometry.rowHeight, "merged alone: line two")
        s.meta = DchSessionMeta(openPRs: [pr("o/r", 1)])
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: .all), AgentIslandGeometry.prRowHeight, "one open PR")
        XCTAssertEqual(AgentIslandGeometry.prRowHeight, 60)
    }

    /// QA #363 b: a whole AgentIslandRow, laid out offscreen (ImageRenderer, no
    /// window), is 42 pt without a chip line and 60 pt with one at UI scale 1.0, as the model says (#1371: was 48 / 64;
    /// merged alone sits on line two now, no third line).
    @MainActor
    func testWholeRowMeasures48Or64Offscreen() throws {
        var s = session("s", .working, activity: 100, alias: "a title", agents: 2)
        let cases: [(DchSessionMeta?, AgentIslandRowDetails, CGFloat)] = [
            (nil, .all, 42), (DchSessionMeta(openPRs: [pr("o/r", 1)], merged: 3), .all, 60),
            (DchSessionMeta(merged: 3), .all, 42),
            (DchSessionMeta(openPRs: [pr("o/r", 1)], merged: 3), AgentIslandRowDetails(openPRs: false, merged: false), 42)]
        for (meta, show, want) in cases {
            s.meta = meta
            XCTAssertEqual(AgentIslandGeometry.height(of: s, show: show), want)
            let r = ImageRenderer(content: AgentIslandRow(session: s, now: 112, notice: nil, show: show) {}
                .frame(width: AgentIslandGeometry.rowTextWidth + 60))
            r.scale = 1
            let cg = try XCTUnwrap(r.cgImage)
            XCTAssertEqual(CGFloat(cg.height), want, "\(String(describing: meta)) \(show)")
        }
    }

    /// QA #370 F6: a preview one row over the cap draws that row in the marker's
    /// place (11 rows as 11), and two or more over end in "… N more lines". Context
    /// keeps the 10-row cap (OQ-46: an 11th row is deny-only) and says "… 1 more
    /// line". The card height counts what is drawn.
    func testOneRowOverTheCapReadsAsOneRow() throws {
        let cap = AgentPrompt.maxContext
        let eleven = (1...cap + 1).map { "line \($0)" }, twelve = (1...cap + 2).map { "line \($0)" }
        XCTAssertEqual(AgentCardLayout.previewRows(eleven).rows, eleven)
        XCTAssertEqual(AgentCardLayout.previewRows(twelve).rows, Array(twelve.prefix(cap)) + ["… 2 more lines"])
        XCTAssertEqual(AgentCardLayout.contextRows(eleven).rows, Array(eleven.prefix(cap)) + ["… 1 more line"])
        XCTAssertTrue(AgentCardLayout.contextRows(eleven).overCap)
        XCTAssertEqual(AgentCardLayout.contextRows(twelve).rows, Array(twelve.prefix(cap)) + ["… 2 more lines"])
        // 8 + (11 rows * 14 + 8 + 6) + 26 jump + 8 + 4: 11 rows drawn either way.
        let h: CGFloat = 8 + (CGFloat(cap + 1) * 14 + 8 + 6) + 26 + 8 + 4
        XCTAssertEqual(AgentIslandGeometry.cardHeight(.context(eleven)), h)
        XCTAssertEqual(AgentIslandGeometry.cardHeight(.context(twelve)), h)
        // A preview card counts its rows as drawn: 11 preview rows add 11 lines.
        let p = AgentPrompt(question: "Q?", context: [], options: [AgentPromptOption(digit: 1, label: "Yes", hint: nil)])
        var ten = p, more = p
        ten.preview = Array(eleven.prefix(cap))
        more.preview = eleven
        XCTAssertEqual(more.layout.preview, eleven)
        XCTAssertEqual(AgentIslandGeometry.cardHeight(.prompt(more)) - AgentIslandGeometry.cardHeight(.prompt(ten)),
                       more.layout.previewLine, "one more preview line, no marker")
    }

    /// #525: the list sums per-row heights; 6 rows show, then it scrolls, and
    /// a short screen scrolls on the summed height.
    @MainActor
    func testListHeightSumsMixedRows() {
        let g = notched, two = AgentIslandGeometry.rowHeight, three = AgentIslandGeometry.prRowHeight
        XCTAssertEqual(g.listHeight(rows: [two, three, two]), 2 * two + three)
        XCTAssertEqual(g.listHeight(rows: []), two, "empty: one row's room")
        XCTAssertEqual(g.listHeight(rows: [three, three], cards: 100), 2 * three + 100)
        let seven = [three, two, three, two, three, two, three]
        XCTAssertEqual(g.listHeight(rows: seven), 3 * three + 3 * two, "the first 6 rows")
        XCTAssertTrue(g.listScrolls(rows: seven))
        XCTAssertFalse(g.listScrolls(rows: Array(seven.prefix(6))))
        XCTAssertEqual(g.listHeight(rows: 3), g.listHeight(rows: [two, two, two]), "Int: two-line rows")
        XCTAssertEqual(g.expandedSize(rows: [three]).height, g.expandedSize(rows: 1).height + three - two)
        // 800 x 300, hidden bar: maxListHeight = 300 - 24 - 4 - 12 - 40 = 220.
        let short = AgentIslandGeometry.make(frame: CGRect(x: 0, y: 0, width: 800, height: 300),
                                             visibleFrame: CGRect(x: 0, y: 0, width: 800, height: 300),
                                             topLeft: nil, topRight: nil, safeTop: 0)
        XCTAssertEqual(short.maxListHeight, 220)
        XCTAssertFalse(short.listScrolls(rows: [three, three, three]), "192")
        XCTAssertFalse(short.listScrolls(rows: 4), "4 two-line rows: 192")
        XCTAssertTrue(short.listScrolls(rows: [three, three, three, two]), "240 > 220")
        XCTAssertEqual(short.listHeight(rows: [three, three, three, two]), 220, "capped")
        XCTAssertEqual(short.listHeight(rows: [three, three, three]), 3 * three, "#1371: 180 (was 192)")
        // The store hands the view and the panel the per-row heights.
        let store = AgentIslandStore(geometry: g)
        var a = session("a", .working), b = session("b", .idle)
        a.meta = DchSessionMeta(openPRs: [pr("o/r", 1)], merged: 2)   // #1371: the chips make the third line (merged is on line two)
        b.meta = DchSessionMeta()
        store.sessions = [a, b]
        store.expanded = true
        XCTAssertEqual(store.rowHeights, [three, two])
        XCTAssertEqual(store.size, g.expandedSize(rows: [three, two]))
        XCTAssertEqual(store.size.height, 32 + 4 + three + two + 12)
    }

    /// #525: the PR line as SwiftUI lays it out (chips, overflow chip, the gap
    /// and the merged count at their ideal widths) fits the text column for the
    /// preview rows and the worst case, so the right-aligned merged count is never
    /// clipped.
    @MainActor
    func testPRLineLaysOutInsideTheTextColumn() {
        let big = Int.max
        let metas = [
            DchSessionMeta(openPRs: [pr("acme/payments-api", 370), pr("acme/web-shop", 20399),
                                     pr("o/r", 1), pr("o/s", 2)], merged: 66),
            DchSessionMeta(openPRs: [pr("acme/notification-service", 13509), pr("acme/web-shop", 20399)], merged: 63),
            DchSessionMeta(openPRs: (1...50).map { pr("o/\(String(repeating: "a", count: 100))", 1_234_567_890 + $0) }, merged: big),
            DchSessionMeta(openPRs: (1...50).map { pr("o/r", 1_234_567_890 + $0) }, merged: big),
            DchSessionMeta(openPRs: (1...3).map { pr("o/\(String(repeating: "r", count: 40))", $0) }, merged: 99_999),
        ]   // #1371: merged alone draws no chip line (the merged count is on line two), so it left this list
        for meta in metas {
            var s = session("s", .working); s.meta = meta
            let row = AgentIslandRow(session: s, now: 0, notice: nil, show: .all) {}
            let host = NSHostingView(rootView: row.prLineView(AgentIsland.prChips(meta), selected: false).fixedSize())
            let w = host.fittingSize.width
            XCTAssertGreaterThan(w, 0)
            XCTAssertLessThanOrEqual(w, AgentIslandGeometry.rowTextWidth, "\(AgentIsland.prChips(meta).chips.map(\.label))")
            // #1371: the chip line has no merged count now; the model measures the chips and "+N" only.
            let model = lineWidth(DchSessionMeta(openPRs: meta.openPRs), AgentIsland.prChips(meta).chips, AgentIsland.prChips(meta).more)
            XCTAssertLessThanOrEqual(w, model + 0.01, "SwiftUI never draws wider than the model measured")
            XCTAssertLessThanOrEqual(model - w, 4, "the model is SwiftUI's width, rounded up per text")
        }
    }

    // MARK: - Render (visual evidence, no window)

    @MainActor
    func testRendersCollapsedAndExpandedOffscreen() throws {
        let now = Date().timeIntervalSince1970
        let store = AgentIslandStore(geometry: notched)
        store.sessions = AgentIsland.sorted([
            session("fix-auth", .blocked, activity: now - 12, alias: "fix auth bug"),
            session("prosper-ios", .working, activity: now - 240, agents: 3),
            session("web-app-main", .working, activity: now - 30, alias: "refactor the ledger export so every round renders"),
            session("acme-apps", .done, activity: now - 7200, alias: "ship release notes"),
            session("infra-stats-main-3", .idle, activity: now - 3 * 86400),
        ])
        // #525: the operator's preview rows, sec-1 and perf-1.
        var sec = session("sec-branch-name", .working, activity: now, alias: "sec-1", agents: 3)
        sec.meta = DchSessionMeta(openPRs: [pr("acme/payments-api", 370), pr("acme/web-shop", 20399),
                                            pr("o/r", 1), pr("o/s", 2)], merged: 66)
        var perf = session("web-shop-master-perf", .idle, activity: now - 15, alias: "perf-1")
        perf.meta = DchSessionMeta(openPRs: [pr("acme/notification-service", 13509), pr("acme/web-shop", 20399)],
                                   merged: 63)
        store.sessions[1] = sec
        store.sessions[2] = perf
        XCTAssertEqual(store.rowHeights.filter { $0 == AgentIslandGeometry.prRowHeight }.count, 2)
        store.notices[AgentSessionKey(dir: "/d", name: "acme-apps")] = "Attach command copied"
        let out = tempDir()
        let extra = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        for (name, expanded) in [("agent-island-collapsed", false), ("agent-island-expanded", true)] {
            store.expanded = expanded
            let r = ImageRenderer(content: AgentIslandView(store: store).padding(20).background(Color(white: 0.75)))
            r.scale = 2
            let cg = try XCTUnwrap(r.cgImage, name)
            XCTAssertEqual(CGFloat(cg.width), (store.size.width + 40) * 2, name)
            XCTAssertEqual(CGFloat(cg.height), (store.size.height + 40) * 2, name)
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
            try png.write(to: out.appendingPathComponent("\(name).png"))
            if let extra { try png.write(to: extra.appendingPathComponent("\(name).png")) }
        }
    }

    /// QA #626 F1: on a 185 pt notch each header group fits its half, measured
    /// offscreen (a windowless NSHostingView): the right group (every state, two-digit
    /// counts, the "⋯") right of the notch, the left ("N sessions", the Agent
    /// Sessions button) left of it. Room = (expandedWidth - notch) / 2 - headerPad.
    @MainActor
    func testHeaderGroupsFitBesideTheNotch() {
        let g = notched
        let room = (AgentIslandGeometry.expandedWidth - g.notchWidth) / 2 - AgentIslandGeometry.headerPad
        XCTAssertEqual(room, 118.5)
        for n in [1, 88] {   // monospaced digits: 88 is any two-digit count
            let store = AgentIslandStore(geometry: g)
            store.sessions = AgentState.allCases.flatMap { st in (0..<n).map { session("\(st)-\($0)", st) } }
            store.expanded = true
            let view = AgentIslandView(store: store)
            let right = NSHostingView(rootView: view.headerRight.fixedSize()).fittingSize.width
            let left = NSHostingView(rootView: view.headerLeft.fixedSize()).fittingSize.width
            FileHandle.standardError.write(Data("QA626 fit n=\(n): left \(left) right \(right) room \(room)\n".utf8))
            XCTAssertLessThanOrEqual(right, room, "\(n) per state: the right group runs under the notch")
            XCTAssertLessThanOrEqual(left, room, "\(store.summary.total) sessions: the left group runs under the notch")
        }
    }

    /// QA #626 F1: the expanded island, notched and not, at UI scale 0.7 / 0.85 / 1.0,
    /// dark and light (the island forces dark, so the pairs match), one session per
    /// state and 88 per state. Offscreen (ImageRenderer); PROSPER_RENDER_DIR keeps them.
    @MainActor
    func testRendersTheHeaderOffscreen() throws {
        let plain = AgentIslandGeometry.make(
            frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1415), topLeft: nil, topRight: nil, safeTop: 0)
        let out = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) } ?? tempDir()
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for (gname, g) in [("notched", notched), ("plain", plain)] {
            for n in [1, 88] {
                let store = AgentIslandStore(geometry: g)
                store.sessions = AgentState.allCases.flatMap { st in (0..<n).map { session("\(st)-\($0)", st) } }
                store.expanded = true
                for scale: CGFloat in [0.7, 0.85, 1.0] {
                    ThemeRuntime.scale = scale
                    for (sname, scheme) in [("dark", ColorScheme.dark), ("light", ColorScheme.light)] {
                        let r = ImageRenderer(content: AgentIslandView(store: store).padding(20)
                            .background(Color(white: 0.75)).environment(\.colorScheme, scheme))
                        r.scale = 2
                        let cg = try XCTUnwrap(r.cgImage)
                        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
                        try png.write(to: out.appendingPathComponent("island-header-\(gname)-x\(n)-\(sname)-\(scale).png"))
                    }
                }
            }
        }
    }

    /// #506 (c): rows with PR chips and merged counts, worst cases included, stay
    /// inside the island at every audited UI scale: left and right of the rows' inset nothing but the shape's black
    /// or the backdrop is ever drawn, so no row overflows its width. #1371: the session rows are the Agent Sessions
    /// row pieces now and follow ThemeRuntime.scale like them, so every other scale renders a different bitmap than 1.0
    /// (TIP pinned the same bitmap: the island's sizes were fixed then).
    @MainActor
    func testMetaRowsStayInsideTheIslandAtEveryScale() throws {
        let now = Date().timeIntervalSince1970, old = now - 50 * 86400
        func m(_ prs: [DchSessionMeta.PR], merged: Int? = nil) -> DchSessionMeta {
            DchSessionMeta(openPRs: prs, merged: merged)
        }
        let big = Int.max
        var rows = [
            session("prosper-main", .working, activity: old, alias: "prosper", agents: 2),
            session("sec-1", .blocked, activity: old, alias: "a very long session title that has to truncate somewhere", agents: 12),
            session("web-shop-master", .done, activity: old),
            session("web-app-main", .idle, activity: old, alias: "web-app"),
            session("plain", .idle, activity: old, alias: "no meta, as before"),
        ]
        rows[0].meta = m([pr("o/prosper", 12, title: "Fix the thing"), pr("o/prosper", 13)], merged: 18)
        rows[1].meta = m((1...50).map { pr("o/a-very-long-repository-name", 123_456_780 + $0) }, merged: big)
        rows[2].meta = m([pr("acme/web-shop", 12794), pr("o/r", 7, url: "http://evil.example/o/r/pull/7"),
                          pr("o/s", 8), pr("o/t", 9)])
        rows[3].meta = m([], merged: 3)
        let store = AgentIslandStore(geometry: notched)
        store.sessions = rows
        store.expanded = true
        let out = tempDir()
        let extra = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        // R-meta07 (#1375): ThemeStore's first use seeds ThemeRuntime.scale from the prefs; in a fresh process that came
        // inside the first render (the row's NeonSelectedRowFill), after the scale was set, so "0.7" drew at two scales.
        _ = ThemeStore.shared
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        var pixels: [CGFloat: [UInt8]] = [:]
        func near(_ a: Int, _ b: Int) -> Bool { abs(a - b) <= 2 }
        for scale: CGFloat in [0.7, 0.85, 1.0, 1.25] {
            ThemeRuntime.scale = scale
            let r = ImageRenderer(content: AgentIslandView(store: store).padding(20).background(Color(white: 0.75)))
            r.scale = 2
            let cg = try XCTUnwrap(r.cgImage)
            let rep = NSBitmapImageRep(cgImage: cg)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            pixels[scale] = Array(UnsafeBufferPointer(start: rep.bitmapData, count: rep.bytesPerRow * rep.pixelsHigh))
            try png.write(to: out.appendingPathComponent("agent-island-meta-\(scale).png"))
            if let extra { try png.write(to: extra.appendingPathComponent("agent-island-meta-\(scale).png")) }
            // Rows area, in pixels: below the header, above the bottom corners.
            let g = notched, px = 2.0, pad = 20.0
            let top = Int((pad + g.barHeight + AgentIslandGeometry.listTop) * px)
            let bottom = Int((pad + store.size.height - AgentIslandGeometry.openRadii.bottom) * px)
            let band = Int((pad + AgentIslandGeometry.listInset) * px)
            var bg = [Int](repeating: 0, count: 4)
            rep.getPixel(&bg, atX: 0, y: 0)
            var stray = 0
            for y in top..<bottom {
                for x in Array(0..<band) + Array((rep.pixelsWide - band)..<rep.pixelsWide) {
                    var p = [Int](repeating: 0, count: 4)
                    rep.getPixel(&p, atX: x, y: y)
                    if !zip(p, bg).allSatisfy(near) && p.prefix(3).contains(where: { $0 > 2 }) { stray += 1 }
                }
            }
            XCTAssertEqual(stray, 0, "scale \(scale): row pixels outside the rows' inset")
        }
        let base = try XCTUnwrap(pixels[1.0])
        for (scale, px) in pixels where scale != 1.0 {
            XCTAssertFalse(px.count == base.count && zip(px, base).allSatisfy { near(Int($0), Int($1)) },
                           "scale \(scale): the session rows follow the UI scale")
        }
    }

    // MARK: - Row details (#534)

    private static let rowDetailKeys = ["agentIslandShowAgents", "agentIslandShowOpenPRs", "agentIslandShowMerged"]

    /// Clears the three keys in the scratch Preferences domain for one test and
    /// puts back whatever was there.
    private func clearRowDetailKeys() {
        let saved = Self.rowDetailKeys.map { Preferences.defaults.object(forKey: $0) }
        addTeardownBlock {
            for (k, v) in zip(Self.rowDetailKeys, saved) {
                if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
            }
        }
        Self.rowDetailKeys.forEach(Preferences.defaults.removeObject(forKey:))
    }

    /// The defaults: Agents and Open PRs on, Merged off (#1913; #762: the only three).
    /// Per Mac: no key syncs.
    func testRowDetailDefaultsAndKeysAreNotSynced() {
        clearRowDetailKeys()
        let d = Preferences.agentIslandRowDetails
        XCTAssertTrue(d.agents, "Agents on")
        XCTAssertTrue(d.openPRs, "Open PRs on")
        XCTAssertFalse(d.merged, "#1913: Merged off")
        XCTAssertEqual(d, AgentIslandRowDetails())
        XCTAssertEqual(d, AgentIslandRowDetails(agents: true, openPRs: true, merged: false))
        XCTAssertNotEqual(d, .all, ".all stays all-on")
        Preferences.defaults.set(true, forKey: "agentIslandShowMerged")
        XCTAssertTrue(Preferences.agentIslandRowDetails.merged, "a stored true is kept")
        Preferences.defaults.removeObject(forKey: "agentIslandShowMerged")
        for k in Self.rowDetailKeys { XCTAssertFalse(SyncedKeys.isSynced(k), "\(k): per Mac") }
        // A set writes only what changed, so the other two keep following the default.
        var off = d; off.openPRs = false
        Preferences.agentIslandRowDetails = off
        XCTAssertEqual(Preferences.agentIslandRowDetails, off)
        XCTAssertEqual(Self.rowDetailKeys.filter { Preferences.defaults.object(forKey: $0) != nil },
                       ["agentIslandShowOpenPRs"])
        for f in [\AgentIslandRowDetails.agents, \.openPRs, \.merged] {
            var one = AgentIslandRowDetails.all; one[keyPath: f] = false
            Preferences.agentIslandRowDetails = one
            XCTAssertEqual(Preferences.agentIslandRowDetails, one, "\(f) round-trips on its own key")
        }
        Preferences.agentIslandRowDetails = AgentIslandRowDetails(agents: false, openPRs: false, merged: false)
        XCTAssertEqual(Preferences.agentIslandRowDetails,
                       AgentIslandRowDetails(agents: false, openPRs: false, merged: false))
        Preferences.agentIslandRowDetails = .all
        XCTAssertEqual(Preferences.agentIslandRowDetails, .all)
    }

    /// #762: the removed details' four keys go at reload() (launch), whatever their
    /// value; the kept three and unrelated keys stay; a second reload writes nothing.
    @MainActor
    func testReloadRemovesTheRetiredRowDetailKeysOnce() {
        let retired = ["agentIslandShowTasksDone", "agentIslandShowInProgress", "agentIslandShowQueued",
                       "agentIslandShowSessionName"]
        XCTAssertEqual(Preferences.retiredRowDetailKeys, retired)
        let all = retired + Self.rowDetailKeys + ["agentIslandSort"]
        let saved = all.map { Preferences.defaults.object(forKey: $0) }
        addTeardownBlock {
            for (k, v) in zip(all, saved) {
                if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
            }
        }
        for (i, k) in all.enumerated() { Preferences.defaults.set(i % 2 == 0, forKey: k) }
        let c = AgentIslandController()
        c.showsPanel = false
        c.reload()   // extLive off: the cleanup, then teardown
        for k in retired { XCTAssertNil(Preferences.defaults.object(forKey: k), "\(k) removed") }
        for (i, k) in all.enumerated() where !retired.contains(k) {
            XCTAssertEqual(Preferences.defaults.object(forKey: k) as? Bool, i % 2 == 0, "\(k) kept")
        }
        // QA #599 INFO-2: KVO on this row's own keys, so a write to another key anywhere in the process never counts.
        final class Count: NSObject, @unchecked Sendable {
            var n = 0
            override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?,
                                       context: UnsafeMutableRawPointer?) { n += 1 }
        }
        let writes = Count()
        for k in all { Preferences.defaults.addObserver(writes, forKeyPath: k, options: [], context: nil) }
        c.reload()
        for k in all { Preferences.defaults.removeObserver(writes, forKeyPath: k) }
        XCTAssertEqual(writes.n, 0, "already gone: nothing written")
    }

    /// #592: a History row's title is the alias, else the agent's session name,
    /// else the dch name; the dch name itself stays `name`.
    func testHistoryTitlePrecedence() {
        func rec(alias: String = "", agent: String?) -> DchHistoryRecord {
            DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "web-app-main"), alias: alias,
                             agent: agent.map { DchHistoryRecord.Agent(name: $0) })
        }
        XCTAssertEqual(rec(alias: "fix auth", agent: "web-app-qa").title, "fix auth", "alias wins")
        XCTAssertEqual(rec(agent: "web-app-qa").title, "web-app-qa", "no alias: the agent's name")
        XCTAssertEqual(rec(agent: "").title, "web-app-main", "empty agent name: the dch name")
        XCTAssertEqual(rec(agent: nil).title, "web-app-main", "no agent: the dch name")
        XCTAssertEqual(rec(alias: "fix auth", agent: "web-app-qa").name, "web-app-main")
    }

    /// #592: a History row's label reads the title, the end and the cwd (#762: never the dch name).
    func testHistoryAccessibilityLabel() {
        let agented = DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "web-app-main"), cwd: "/src", ended: 100,
                                       end: "exit 0", agent: .init(name: "web-app-qa"))
        let plain = DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "web-app-main"), cwd: "/src", ended: 100, end: "exit 0")
        let end = AgentIsland.endLabel("exit 0")
        XCTAssertEqual(AgentIsland.historyAccessibilityLabel(agented, line2: end, age: "", cwd: "/src"), "web-app-qa, \(end), /src")
        XCTAssertEqual(AgentIsland.historyAccessibilityLabel(plain, line2: end, age: "", cwd: "/src"), "web-app-main, \(end), /src")
    }

    /// #742: an enabled History row draws its Resume-with-message icon (play.fill) at
    /// the trailing end of line 1; a disabled one draws nothing there. Offscreen render.
    @MainActor
    func testHistoryRowDrawsTheResumeWithMessageIconOnlyWhenEnabled() throws {
        let r = DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "x"), cwd: "/src")   // no age text
        let width = AgentIslandGeometry.rowTextWidth + 60
        func lit(_ enabled: Bool) throws -> Int {
            let ir = ImageRenderer(content: AgentIslandHistoryRow(record: r, now: 112, status: nil, enabled: enabled) {}
                .frame(width: width).background(Color.black))
            ir.scale = 1
            let cg = try XCTUnwrap(ir.cgImage)
            let data = try XCTUnwrap(cg.dataProvider?.data) as Data, bpp = cg.bitsPerPixel / 8
            XCTAssertEqual(cg.bitsPerComponent, 8)
            let x1 = Int(width - AgentIslandGeometry.rowTrail) + 1, x0 = x1 - Int(AgentIslandHistoryRow.iconSize) - 3
            var n = 0
            for y in 0..<cg.height / 2 { for x in x0..<x1 {
                let o = y * cg.bytesPerRow + x * bpp
                if (0..<3).map({ data[o + $0] }).max()! > 25 { n += 1 }
            } }
            return n
        }
        XCTAssertGreaterThan(try lit(true), 5, "enabled: the icon is drawn")
        XCTAssertEqual(try lit(false), 0, "disabled: no icon")
    }

    /// #594 (QA #464 T6): a Resume status replaces line 2 in the VoiceOver label too.
    func testHistoryRowLabelShowsTheStatusInPlaceOfLine2() {
        let r = DchHistoryRecord(key: AgentSessionKey(dir: "/d", name: "web-app-main"), cwd: "/src", ended: 100,
                                 end: "signal 9", agent: .init(name: "web-app-qa"))
        let end = AgentIsland.endLabel("signal 9")
        XCTAssertEqual(AgentIsland.historyRowAccessibilityLabel(r, status: nil, end: end, age: "2m", cwd: "/src"),
                       "web-app-qa, \(end), 2m ago, /src")
        XCTAssertEqual(AgentIsland.historyRowAccessibilityLabel(r, status: "Starting…", end: end, age: "2m", cwd: "/src"),
                       "web-app-qa, Starting…, 2m ago, /src", "the status replaces line 2")
    }

    /// The PR line and the row height follow Open PRs and Merged; the store,
    /// listHeight and expandedSize agree with the drawn row.
    @MainActor
    func testPRLineAndRowHeightHonourRowDetails() {
        let two = AgentIslandGeometry.rowHeight, three = AgentIslandGeometry.prRowHeight
        let both = DchSessionMeta(openPRs: [pr("o/r", 1)], merged: 4)
        let prsOnly = DchSessionMeta(openPRs: [pr("o/r", 1)])
        let mergedOnly = DchSessionMeta(merged: 4)
        let noPRs = AgentIslandRowDetails(openPRs: false, merged: true), noMerged = AgentIslandRowDetails(merged: false)
        let neither = AgentIslandRowDetails(openPRs: false, merged: false)
        XCTAssertTrue(AgentIsland.hasPRLine(both, show: noPRs), "merged still draws the line")
        XCTAssertFalse(AgentIsland.hasPRLine(prsOnly, show: noPRs), "Open PRs off: no line")
        XCTAssertEqual(AgentIsland.prChips(both, show: noPRs).chips, [])
        XCTAssertEqual(AgentIsland.prChips(DchSessionMeta(openPRs: (1...9).map { pr("o/r", $0) }), show: noPRs).more, 0,
                       "no +N pending PRs either")
        XCTAssertEqual(AgentIsland.mergedCount(both, show: noPRs), 4, "only the merged count left")
        XCTAssertTrue(AgentIsland.hasPRLine(both, show: noMerged))
        XCTAssertFalse(AgentIsland.hasPRLine(mergedOnly, show: noMerged), "Merged off: no line")
        XCTAssertTrue(AgentIsland.mergedCount(both, show: noMerged) == nil)
        XCTAssertFalse(AgentIsland.hasPRLine(both, show: neither), "both off")
        var s = session("s", .working)
        s.meta = both
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: .all), three)
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: neither), two, "both off: 48 again")
        s.meta = prsOnly
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: noPRs), two)
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: noMerged), three)
        s.meta = mergedOnly
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: noMerged), two)
        XCTAssertEqual(AgentIslandGeometry.height(of: s, show: noPRs), two, "#1371: merged alone is on line two")
        // The store's rows and size follow `details`.
        let g = notched
        var a = session("a", .working), b = session("b", .idle)
        a.meta = both; b.meta = prsOnly
        let store = AgentIslandStore(geometry: g)
        store.sessions = [a, b]
        store.expanded = true
        XCTAssertEqual(store.details, .all, "a store built without details shows everything")
        XCTAssertEqual(store.rowHeights, [three, three])
        store.details = noPRs
        XCTAssertEqual(store.rowHeights, [two, two], "#1371: no chips, no third line (merged is on line two)")
        XCTAssertEqual(store.size, g.expandedSize(rows: [two, two]))
        store.details = neither
        XCTAssertEqual(store.rowHeights, [two, two])
        XCTAssertEqual(store.size, g.expandedSize(rows: 2))
        XCTAssertEqual(store.size.height, 32 + 4 + 2 * two + 12)
    }

    /// Merged off gives the chips the whole budget.
    func testPRChipsGetTheFullBudgetWithMergedOff() {
        let many = DchSessionMeta(openPRs: (1...10).map { pr("o/r", $0) }, merged: 999_999_999)
        let tight = AgentIsland.chipWidth("r#1") + AgentIsland.chipSpacing + AgentIsland.chipWidth(AgentIsland.moreLabel(9))
        XCTAssertEqual(AgentIsland.prChips(many, show: .all, budget: tight).chips.count, 0, "merged takes its room")
        XCTAssertEqual(AgentIsland.prChips(many, show: AgentIslandRowDetails(merged: false), budget: tight).chips.map(\.label),
                       ["r#1"], "Merged off: the full budget")
        let full = AgentIsland.prChips(DchSessionMeta(openPRs: many.openPRs), budget: tight)
        XCTAssertEqual(AgentIsland.prChips(many, show: AgentIslandRowDetails(merged: false), budget: tight).chips, full.chips)
    }

    /// The row's accessibility label reads what the row draws.
    func testRowAccessibilityLabelHonoursRowDetails() {
        var s = session("s", .working, activity: 100, alias: "T", agents: 2)
        s.meta = DchSessionMeta(openPRs: [pr("o/r", 12)], merged: 3)
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(s, now: 112, show: .all),
                       "T, Working, 2 agents, 3 merged pull requests, open pull requests o/r#12", "#762: no tasks, no dch name")
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(s, now: 112, show: AgentIslandRowDetails(openPRs: false, merged: true)),
                       "T, Working, 2 agents, 3 merged pull requests")
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(s, now: 112, show: AgentIslandRowDetails(merged: false)),
                       "T, Working, 2 agents, open pull requests o/r#12")
        XCTAssertEqual(AgentIsland.rowAccessibilityLabel(s, now: 112, show: AgentIslandRowDetails(agents: false, merged: true)),
                       "T, Working, 3 merged pull requests, open pull requests o/r#12", "#1137: Agents off, not read")
    }

    /// A Settings toggle reaches the open island at once: the controller reads
    /// Preferences into the store and resizes (here: the store's size; no panel).
    @MainActor
    func testRowDetailsChangedRedrawsTheOpenIsland() {
        clearRowDetailKeys()
        let c = AgentIslandController()
        c.showsPanel = false
        c.rowDetailsChanged()   // no store yet: nothing to do
        XCTAssertNil(c.store)
        c.store = AgentIslandStore(geometry: notched)
        var s = session("s", .working)
        s.meta = DchSessionMeta(openPRs: [pr("o/r", 1)], merged: 2)
        c.store?.sessions = [s]
        c.store?.expanded = true
        let before = c.store?.size
        Preferences.agentIslandRowDetails = AgentIslandRowDetails(openPRs: false, merged: false)
        c.rowDetailsChanged()
        XCTAssertEqual(c.store?.details, AgentIslandRowDetails(openPRs: false, merged: false))
        XCTAssertEqual(c.store?.rowHeights, [AgentIslandGeometry.rowHeight])
        XCTAssertEqual(c.store.map { $0.size.height }, before.map { $0.height - (AgentIslandGeometry.prRowHeight - AgentIslandGeometry.rowHeight) })
    }

    /// QA #606 INFO-7: onRowDetails (the phone's sidekick frame, #765) is told of every Settings change, once,
    /// with or without a store: the island need not be built for the pattern to reach the phone.
    @MainActor
    func testRowDetailsChangedTellsTheServerWithOrWithoutAStore() {
        clearRowDetailKeys()
        let c = AgentIslandController()
        c.showsPanel = false
        final class Told { var n = 0 }
        let told = Told()
        c.onRowDetails = { told.n += 1 }
        c.rowDetailsChanged()
        XCTAssertTrue(c.store == nil)
        XCTAssertEqual(told.n, 1, "no store: told all the same")
        c.store = AgentIslandStore(geometry: notched)
        c.rowDetailsChanged()
        XCTAssertEqual(told.n, 2, "with a store: told once more")
    }

    /// #596 (QA #465 INFO-3): each Row details toggle binds its own detail.
    @MainActor
    func testRowDetailsTogglesBindTheirOwnDetail() {
        XCTAssertEqual(AgentIslandRowDetailsSection.toggles.map(\.label),
                       ["Model", "Effort", "State", "Agents", "Shells", "Questions", "Merged", "Open PRs", "Age", "Shortcut"])
        XCTAssertEqual(AgentIslandRowDetailsSection.toggles.map(\.path),
                       [\.model, \.effort, \.state, \.agents, \.shells, \.questions, \.merged, \.openPRs, \.age, \.shortcut])
    }

    /// Visual evidence: the island with the default row details (all on) and with all off,
    /// at UI scale 0.7, 0.85 and 1.0, and the Settings section at the same scales.
    /// Offscreen only (ImageRenderer, a windowless hosting view).
    @MainActor
    func testRendersRowDetailsOffscreen() throws {
        let now = Date().timeIntervalSince1970
        var sec = session("sec-branch-name", .working, activity: now - 5, alias: "sec-1", agents: 3)
        sec.meta = DchSessionMeta(openPRs: [pr("acme/payments-api", 370), pr("acme/web-shop", 20399)], merged: 18)
        var perf = session("web-shop-master-perf", .idle, activity: now - 900, alias: "perf-1")
        perf.meta = DchSessionMeta(merged: 63)
        let plain = session("prosper-main", .done, activity: now - 7200, agents: 1)
        let store = AgentIslandStore(geometry: notched)
        store.sessions = [sec, perf, plain]
        store.expanded = true
        let out = tempDir()
        let extra = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        func write(_ png: Data, _ name: String) throws {
            try png.write(to: out.appendingPathComponent("\(name).png"))
            if let extra { try png.write(to: extra.appendingPathComponent("\(name).png")) }
        }
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for scale: CGFloat in [0.7, 0.85, 1.0] {
            ThemeRuntime.scale = scale
            for (name, d) in [("defaults", AgentIslandRowDetails.all),
                              ("none", AgentIslandRowDetails(agents: false, openPRs: false, merged: false))] {
                store.details = d
                let r = ImageRenderer(content: AgentIslandView(store: store).padding(20).background(Color(white: 0.75)))
                r.scale = 2
                let cg = try XCTUnwrap(r.cgImage)
                XCTAssertEqual(CGFloat(cg.height), (store.size.height + 40) * 2, "\(name) \(scale): drawn = sized")
                try write(try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])),
                          "agent-island-row-details-\(name)-\(scale)")
            }
            let width = sz(560)
            let h = NSHostingView(rootView: AgentIslandRowDetailsSection().frame(width: width).padding(sz(16))
                .background(Color(white: 0.1)).preferredColorScheme(.dark))
            h.frame = CGRect(origin: .zero, size: CGSize(width: width + 2 * sz(16), height: 10))
            h.frame.size = h.fittingSize
            h.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            h.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(h.bounds.height, 3 * sz(20), "scale \(scale): three toggle rows laid out")
            let rep = try XCTUnwrap(h.bitmapImageRepForCachingDisplay(in: h.bounds))
            h.cacheDisplay(in: h.bounds, to: rep)
            try write(try XCTUnwrap(rep.representation(using: .png, properties: [:])), "settings-row-details-\(scale)")
        }
        XCTAssertEqual(store.details, AgentIslandRowDetails(agents: false, openPRs: false, merged: false))
        store.details = .all
        // #571: drawn in the island's order (working, done, idle), whatever order the store was given.
        XCTAssertEqual(store.rowHeights, [AgentIslandGeometry.prRowHeight, AgentIslandGeometry.rowHeight, AgentIslandGeometry.rowHeight],
                       "#1371: the merged-only row has no third line")
    }

    // MARK: - Sort and sidekick tabs (#571)

    private static let listKeys = ["agentIslandSort", "agentIslandSidekickTabs", "agentIslandSidekickPattern"]

    /// Clears the three keys in the scratch Preferences domain for one test and
    /// puts back whatever was there.
    private func clearListKeys() {
        let saved = Self.listKeys.map { Preferences.defaults.object(forKey: $0) }
        addTeardownBlock {
            for (k, v) in zip(Self.listKeys, saved) {
                if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
            }
        }
        Self.listKeys.forEach(Preferences.defaults.removeObject(forKey:))
    }

    private func names(_ l: [AgentSession]) -> [String] { l.map(\.name) }

    /// Last activity is the order of `by: .activity` (and of a store built without a sort); the unset setting is Name (#1913).
    @MainActor
    func testActivitySortOrderUnchanged() {
        let rows = [session("i", .idle, activity: 50), session("w1", .working, activity: 10),
                    session("d", .done, activity: 90), session("b", .blocked, activity: 1),
                    session("w2", .working, activity: 20), session("i2", .idle, activity: 60)]
        XCTAssertEqual(names(AgentIsland.sorted(rows, by: .activity)), ["b", "w2", "w1", "d", "i2", "i"])
        XCTAssertEqual(names(AgentIsland.sorted(rows)), names(AgentIsland.sorted(rows, by: .activity)))
        XCTAssertEqual(AgentIslandSort(raw: nil), .name, "#1913")
        XCTAssertEqual(AgentIslandSort(raw: "bogus"), .name)
        XCTAssertEqual(AgentIslandSort(raw: "activity"), .activity, "a stored choice stays")
        XCTAssertEqual(AgentIslandSort(raw: "name"), .name)
        XCTAssertEqual(AgentIslandSort.allCases.map(\.label), ["Last activity", "Name"])
        let store = AgentIslandStore(geometry: notched)
        XCTAssertEqual(store.sort, .activity)
        XCTAssertEqual(store.sidekickPattern, "", "a store built without a pattern has no tabs")
        store.sessions = rows
        XCTAssertEqual(names(store.visible), ["b", "w2", "w1", "d", "i2", "i"])
    }

    /// Name: flat (no state groups), by the alias when set, "a2" before "a10",
    /// ties on name then dir.
    func testNameSortIsFlatByTitleNumericAwareWithTies() {
        let rows = [session("a10", .blocked, activity: 99), session("zz", .idle, alias: "a3"),
                    session("b", .working, activity: 50), session("x", .idle, alias: "a2", dir: "/e"),
                    session("a2", .done), session("x", .idle, alias: "a2", dir: "/d")]
        let sorted = AgentIsland.sorted(rows, by: .name)
        XCTAssertEqual(sorted.map { "\($0.name)\($0.key.dir)" }, ["a2/d", "x/d", "x/e", "zz/d", "a10/d", "b/d"])
        // States and ages move; the rows keep their places.
        let moved = rows.map { session($0.name, $0.name == "b" ? .blocked : .idle, activity: 1000 - $0.activity,
                                       alias: $0.alias, dir: $0.key.dir) }
        XCTAssertEqual(AgentIsland.sorted(moved, by: .name).map(\.key), sorted.map(\.key))
        XCTAssertEqual(AgentIsland.sorted(rows.reversed(), by: .name).map(\.key), sorted.map(\.key), "input order is irrelevant")
    }

    // Ported from prosper-ios SidekickSplitTests.

    func testSplitDefaultPattern() {
        let r = AgentIsland.split([session("build", .idle), session("build-qa", .idle), session("notes", .idle)],
                                  pattern: AgentIsland.sidekickDefault)
        XCTAssertEqual(AgentIsland.sidekickDefault, "-qa")
        XCTAssertEqual(names(r.primary), ["build", "notes"])
        XCTAssertEqual(names(r.firstGroup), ["build-qa"])
    }

    func testSplitCaseInsensitive() {
        let r = AgentIsland.split([session("build-QA", .idle), session("notes", .idle)], pattern: "-Qa")
        XCTAssertEqual(names(r.firstGroup), ["build-QA"])
        XCTAssertEqual(names(r.primary), ["notes"])
    }

    func testSplitEmptyPatternMeansNoSplit() {
        let list = [session("build", .idle), session("build-qa", .idle)]
        for p in ["", "   ", "\n\t"] {
            let r = AgentIsland.split(list, pattern: p)
            XCTAssertEqual(names(r.primary), ["build", "build-qa"])
            XCTAssertTrue(r.firstGroup.isEmpty)
        }
        XCTAssertEqual(names(AgentIsland.split(list, pattern: " -qa ").firstGroup), ["build-qa"], "the pattern is trimmed")
    }

    /// A renamed session counts by its alias; a matching name still counts under a plain alias.
    func testSplitAliasOrNameMatches() {
        let r = AgentIsland.split([session("build", .idle, alias: "build-qa"), session("notes-qa", .idle, alias: "notes"),
                                   session("web", .idle, alias: "site"), session("api", .idle)], pattern: "-qa")
        XCTAssertEqual(names(r.primary), ["web", "api"])
        XCTAssertEqual(names(r.firstGroup), ["build", "notes-qa"])
    }

    func testSplitAliasCaseInsensitive() {
        let r = AgentIsland.split([session("build", .idle, alias: "Build-QA"), session("notes", .idle)], pattern: "-qa")
        XCTAssertEqual(names(r.firstGroup), ["build"])
        XCTAssertEqual(names(r.primary), ["notes"])
    }

    func testSplitKeepsOrder() {
        let r = AgentIsland.split([session("z-qa", .idle), session("b", .idle), session("a-qa", .idle), session("a", .idle)],
                                  pattern: "-qa")
        XCTAssertEqual(names(r.primary), ["b", "a"])
        XCTAssertEqual(names(r.firstGroup), ["z-qa", "a-qa"])
    }

    // #759: the pattern is a case-insensitive ICU regex, searched, in the name and the alias.

    func testSplitRegexAlternation() {
        let r = AgentIsland.split([session("prosper-qa", .idle), session("infra-stats-reviewer", .idle),
                                   session("prosper-main", .idle), session("qa-notes", .idle)], pattern: "-(qa|reviewer)$")
        XCTAssertEqual(names(r.firstGroup), ["prosper-qa", "infra-stats-reviewer"])
        XCTAssertEqual(names(r.primary), ["prosper-main", "qa-notes"], "$ anchors the end; no leading dash, no match")
    }

    func testSplitRegexCaseInsensitive() {
        let r = AgentIsland.split([session("Prosper-QA", .idle), session("infra-Reviewer", .idle), session("main", .idle)],
                                  pattern: "-(qa|REVIEWER)$")
        XCTAssertEqual(names(r.firstGroup), ["Prosper-QA", "infra-Reviewer"])
        XCTAssertEqual(names(r.primary), ["main"])
    }

    func testSplitRegexMatchesAlias() {
        let r = AgentIsland.split([session("build", .idle, alias: "build-reviewer"), session("notes", .idle, alias: "notes-rev")],
                                  pattern: "-(qa|reviewer)$")
        XCTAssertEqual(names(r.firstGroup), ["build"])
        XCTAssertEqual(names(r.primary), ["notes"])
    }

    /// A leading "*" is not a valid regex: the pattern is matched as text, ignoring case.
    func testSplitInvalidRegexFallsBackToText() {
        XCTAssertNil(AgentIsland.sidekickRegex("*-qa"))
        var r = AgentIsland.split([session("build*-QA", .idle), session("build-qa", .idle)], pattern: "*-qa")
        XCTAssertEqual(names(r.firstGroup), ["build*-QA"])
        XCTAssertEqual(names(r.primary), ["build-qa"])
        r = AgentIsland.split([session("prosper-qa", .idle), session("infra-reviewer", .idle),
                               session("x", .idle, alias: "X*.?-(QA|reviewer)")], pattern: "*.?-(qa|reviewer)")
        XCTAssertEqual(names(r.firstGroup), ["x"], "only the literal text matches")
        XCTAssertEqual(names(r.primary), ["prosper-qa", "infra-reviewer"])
    }

    func testSidekickRegexValidity() {
        XCTAssertNotNil(AgentIsland.sidekickRegex("-qa"))
        XCTAssertNotNil(AgentIsland.sidekickRegex(" -(qa|reviewer)$ "))
        XCTAssertNil(AgentIsland.sidekickRegex("*.?-(qa|reviewer)"))
        XCTAssertNil(AgentIsland.sidekickRegex("-(qa"))
        XCTAssertNil(AgentIsland.sidekickRegex("  "), "empty: no regex, and no caption either")
        XCTAssertEqual(AgentIsland.sidekickRegex("-QA")?.options.contains(.caseInsensitive), true)
    }

    // QA #592: the matcher's bounds and fallbacks. The cache is process-wide, so
    // each pattern here is used by this one test only.

    /// F1: unbounded, each search took 1-7 s on main (QA's timings). The deadline is
    /// 10 ms of CPU per split call; 1 s leaves room for a loaded CI host.
    func testSplitCatastrophicPatternIsBoundedThenText() {
        let list = [session("infra-stats-weekly-report-x", .idle), session("abcdefghijklmnopqr", .idle)]
        let start = Date()
        for p in ["^(.*)*-qa$", "(.+)+x"] {
            XCTAssertEqual(AgentIsland.split(list, pattern: p).firstGroup.count, 0, p)
            XCTAssertEqual(AgentIsland.sidekickCaption(p, tabs: true, names: []), "Too slow on a session name: matched as text" + "\n" + AgentIsland.sidekickDchNote, p)
            let r = AgentIsland.split([session("z\(p)Z", .idle)] + list, pattern: p)
            XCTAssertEqual(names(r.firstGroup), ["z\(p)Z"], "\(p): matched as text from now on")
            // A tick re-splits several times a second: after the flip no call pays the deadline again
            // (400 calls at 10 ms would be 4 s).
            for _ in 0..<200 { _ = AgentIsland.split(list, pattern: p) }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    /// INFO-2: a regex that matches "" would make every session a sidekick.
    func testSplitEmptyMatchingPatternFallsBackToText() {
        let list = [session("build", .idle), session("notes-QA|x", .idle), session("a", .idle, alias: "x*y")]
        for (p, hit) in [("x*", "a"), ("-qa|", "notes-QA|x"), ("b|", "")] {
            XCTAssertEqual(AgentIsland.sidekickCaption(p, tabs: true, names: []), "Matches every session: matched as text" + "\n" + AgentIsland.sidekickDchNote, p)
            XCTAssertEqual(names(AgentIsland.split(list, pattern: p).firstGroup), hit.isEmpty ? [] : [hit], p)
        }
        // Zero-width patterns never match "" alone but match inside every name: a zero-width match is no hit.
        for p in ["\\b", "(?=build)", "(?<=a)"] {
            XCTAssertEqual(AgentIsland.sidekickCaption(p, tabs: true, names: []), AgentIsland.sidekickDchNote, p)   // #1172: not dch's
            XCTAssertEqual(names(AgentIsland.split(list, pattern: p).firstGroup), [], p)
        }
    }

    /// Point (c): a pattern always under the deadline still flips once its slow calls add up.
    /// Deterministic: the deadline is out of reach and the thresholds are set outright, never timed.
    func testSplitSlowCallTallyFlipsToText() {
        let saved = (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal)
        defer { (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal) = saved }
        let list = (0..<200).map { session("build-\($0)-tally", .idle) }   // 400 searches, far over a µs of CPU
        AgentIsland.sidekickDeadline = .max
        AgentIsland.sidekickSlowCall = .max   // no call counts toward the tally, so even a zero total holds
        AgentIsland.sidekickSlowTotal = 0
        XCTAssertEqual(AgentIsland.split(list, pattern: "-1\\d-tally$").firstGroup.count, 10)
        XCTAssertEqual(AgentIsland.sidekickCaption("-1\\d-tally$", tabs: true, names: []), AgentIsland.sidekickDchNote)
        AgentIsland.sidekickSlowCall = 0     // every call counts, and any tally is over the total
        XCTAssertEqual(AgentIsland.split(list, pattern: "-2\\d-tally$").firstGroup.count, 0, "flipped: matched as text")
        XCTAssertEqual(AgentIsland.sidekickCaption("-2\\d-tally$", tabs: true, names: []), "Too slow on a session name: matched as text" + "\n" + AgentIsland.sidekickDchNote)
    }

    /// QA #592 INFO-7: the "" probe backtracks too; unbounded, `(x?|y?){32}\b` took 1.3 s on "" alone here
    /// (QA #594: ICU's own limit stops it at 0.35-1.3 s). The caption goes first with no names, so only the probe can say slow.
    func testSplitEmptyProbeIsBoundedThenText() {
        let p = "(x?|y?){32}\\b"
        let start = Date()
        // QA #594 INFO-5: no session name was searched, so the caption names none.
        XCTAssertEqual(AgentIsland.sidekickCaption(p, tabs: true, names: []), "Too slow as a regex: matched as text" + "\n" + AgentIsland.sidekickDchNote)
        let r = AgentIsland.split([session("xy", .idle), session("z\(p)Z", .idle)], pattern: p)
        XCTAssertEqual(names(r.firstGroup), ["z\(p)Z"], "matched as text")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    /// #1063: a fake thread-CPU clock for the matcher. Each read advances it `tick` ns, so a call's cost
    /// is its count of clock reads, never the runner's speed (on a CI VM one of 9600 real timed texts
    /// measured over the bar and flipped a cheap pattern).
    private func countingCPU(tick: UInt64) -> @Sendable () -> UInt64 {
        let now = OSAllocatedUnfairLock(initialState: UInt64(0))
        return { now.withLock { $0 += tick; return $0 } }
    }

    /// QA #592 INFO-8: the slow-call bar scales with the texts searched, so many sessions
    /// under a cheap pattern never flip it. The old whole-call rule flips here.
    /// Counted, not timed (#1063), 1 µs a read: 3200 texts take 2 reads each plus one per ICU progress
    /// callback (about one per start position, under 16 here), so a call is 6.4-54 ms (over the 1 ms bar),
    /// the worst text under 16 µs and each 16 texts under 0.3 ms (both under it).
    func testSplitManySessionsCheapPatternStaysRegex() {
        let saved = (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal, AgentIsland.sidekickCPU)
        defer { (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal, AgentIsland.sidekickCPU) = saved }
        let list = (0..<1600).map { session("s\($0)-many", .idle, alias: $0 % 2 == 0 ? "a\($0)-reviewer" : "") }
        AgentIsland.sidekickDeadline = .max
        AgentIsland.sidekickSlowCall = 1_000_000
        AgentIsland.sidekickSlowTotal = 0   // any call that counts flips it
        AgentIsland.sidekickCPU = countingCPU(tick: 1_000)
        for _ in 0..<3 { XCTAssertEqual(AgentIsland.split(list, pattern: "-(qa|reviewer|many-x)$").firstGroup.count, 800) }
        XCTAssertNil(AgentIsland.sidekickCaption("-(qa|reviewer|many-x)$", tabs: true, names: []))
    }

    /// #1063, the per-16 arm on its own: no one text is over the bar, every 16 texts are, so the call
    /// counts and flips. Counted, 1 µs a read: 32 sessions "a" are 64 texts, at least 129 reads, so at
    /// least 32 µs per 16 texts; one text is 1 µs plus a read per progress callback on "a" or "", a few at most.
    func testSplitCheapTextsOverPerSixteenBarFlip() {
        let saved = (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal, AgentIsland.sidekickCPU)
        defer { (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal, AgentIsland.sidekickCPU) = saved }
        let list = (0..<32).map { _ in session("a", .idle) }
        AgentIsland.sidekickDeadline = .max
        AgentIsland.sidekickSlowCall = 16_000
        AgentIsland.sidekickSlowTotal = 0
        AgentIsland.sidekickCPU = countingCPU(tick: 1_000)
        // As a regex it takes all 32; as text, none.
        XCTAssertEqual(AgentIsland.split(list, pattern: "^a$|^per16$").firstGroup.count, 0, "flipped: matched as text")
        XCTAssertEqual(AgentIsland.sidekickCaption("^a$|^per16$", tabs: true, names: []), "Too slow on a session name: matched as text" + "\n" + AgentIsland.sidekickDchNote)
    }

    /// INFO-8, the other side: one pathological name among 1600 cheap sessions still counts the call,
    /// though spread over 3200 texts it is under the per-16 bar. A 300 µs bar on the real clock; the x{16}
    /// search measured 4.3 ms of CPU here (14x over it), the whole call per 16 texts about 40 µs.
    func testSplitOneSlowNameAmongManyStillFlips() {
        let saved = (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal)
        defer { (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal) = saved }
        let slow = String(repeating: "x", count: 16)
        // As a regex it takes "xxy"; as text, only the name holding the pattern.
        let list = (0..<1600).map { session("s\($0)-few", .idle) } + [session(slow, .idle), session("xxy", .idle), session("z(x+x+)+yZ", .idle)]
        AgentIsland.sidekickDeadline = .max
        AgentIsland.sidekickSlowCall = 300_000
        AgentIsland.sidekickSlowTotal = 0
        XCTAssertEqual(names(AgentIsland.split(list, pattern: "(x+x+)+y").firstGroup), ["z(x+x+)+yZ"], "flipped: matched as text")
        XCTAssertEqual(AgentIsland.sidekickCaption("(x+x+)+y", tabs: true, names: []), "Too slow on a session name: matched as text" + "\n" + AgentIsland.sidekickDchNote)
    }

    /// #1090: a fake clock that costs `tick` ns a read and jumps `burst` ns more on the reads numbered `reads`
    /// (counted from the first read after it is installed): CPU the kernel charges to the thread mid-search.
    private func burstCPU(tick: UInt64, burst: UInt64, reads: ClosedRange<Int>) -> @Sendable () -> UInt64 {
        let st = OSAllocatedUnfairLock(initialState: (n: 0, now: UInt64(0)))
        return { st.withLock { $0.n += 1; $0.now += tick + (reads.contains($0.n) ? burst : 0); return $0.now } }
    }

    /// #1090: runs `body` with the matcher's bars and clock put back after, and each of `ps` probed (the "" probe
    /// is its own counted call: it runs here on a cheap clock, outside what the row is about).
    private func withSidekickBars(probing ps: [String], _ body: () -> Void) {
        let saved = (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal, AgentIsland.sidekickCPU)
        defer { (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal, AgentIsland.sidekickCPU) = saved }
        (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal) = (10_000_000, 1_000_000, 50_000_000)
        AgentIsland.sidekickCPU = countingCPU(tick: 1_000)
        for p in ps { XCTAssertTrue(AgentIsland.sidekickMatch(p) == .regex, "probed: \(p)") }
        body()
    }

    /// #1090: one burst inside one call does not turn a cheap pattern into text, on either bar: past the
    /// call's deadline (20 ms jumps on reads 2 and 3, inside the first search only: it is stopped, the second is cheap)
    /// and past the slow-call bar with a total of 0 (any call that counts flips). Before the second search both flipped.
    func testSplitOneBurstOnACheapPatternDoesNotFlip() {
        let long = String(repeating: "x", count: 40)
        let list = [session("\(long)-bd1", .idle), session("api", .idle)]
        let list2 = [session("\(long)-bd2", .idle), session("api", .idle)]
        withSidekickBars(probing: ["-bd1$", "-bd2$"]) {
            AgentIsland.sidekickCPU = burstCPU(tick: 1_000, burst: 20_000_000, reads: 2...3)
            XCTAssertEqual(AgentIsland.split(list, pattern: "-bd1$").firstGroup.count, 1)
            AgentIsland.sidekickCPU = countingCPU(tick: 1_000)
            XCTAssertTrue(AgentIsland.sidekickMatch("-bd1$") == .regex, "the deadline burst did not flip it")
            AgentIsland.sidekickDeadline = .max
            AgentIsland.sidekickSlowTotal = 0
            AgentIsland.sidekickCPU = burstCPU(tick: 1_000, burst: 5_000_000, reads: 2...4)
            XCTAssertEqual(AgentIsland.split(list2, pattern: "-bd2$").firstGroup.count, 1)
            AgentIsland.sidekickCPU = countingCPU(tick: 1_000)
            XCTAssertTrue(AgentIsland.sidekickMatch("-bd2$") == .regex, "the counted burst did not flip it")
        }
    }

    /// #1090: a pattern that is slow in both searches of one call still flips in that call, past the deadline
    /// and on the tally (total 0), with every read costing 20 ms or 2 ms. A second search must not forgive it.
    func testSplitSlowTwiceStillFlipsInTheSameCall() {
        let long = String(repeating: "x", count: 40)
        withSidekickBars(probing: ["-bd3$", "-bd4$"]) {
            AgentIsland.sidekickCPU = countingCPU(tick: 20_000_000)
            let r = AgentIsland.split([session("\(long)-bd3", .idle), session("z-bd3$Z", .idle)], pattern: "-bd3$")
            XCTAssertEqual(names(r.firstGroup), ["z-bd3$Z"], "flipped at the deadline: matched as text")
            AgentIsland.sidekickDeadline = .max
            AgentIsland.sidekickSlowTotal = 0
            AgentIsland.sidekickCPU = countingCPU(tick: 2_000_000)
            let r2 = AgentIsland.split([session("\(long)-bd4", .idle), session("z-bd4$Z", .idle)], pattern: "-bd4$")
            XCTAssertEqual(names(r2.firstGroup), ["z-bd4$Z"], "flipped on the tally: matched as text")
        }
    }

    /// #1090: counted calls far apart do not add up. One counted call costs X (read off the clock: both searches
    /// of a counted call read it the same, so X is half the reads less one, times the tick); the total is 1.5 X, so
    /// two counted calls in a row flip (the control) and the same two with `sidekickForget` cheap calls
    /// between them, five times over, never do. Without the forgetting the second counted call flips.
    func testSplitCountedCallsFarApartDoNotAddUp() {
        let list = [session("api-bd5", .idle)]
        let tick: UInt64 = 2_000_000
        withSidekickBars(probing: ["-bd5$", "-bd6$", "-bd7$"]) {
            AgentIsland.sidekickDeadline = .max
            AgentIsland.sidekickSlowTotal = .max
            let reads = OSAllocatedUnfairLock(initialState: 0)
            AgentIsland.sidekickCPU = { reads.withLock { $0 += 1; return UInt64($0) * tick } }
            XCTAssertEqual(AgentIsland.split(list, pattern: "-bd5$").firstGroup.count, 1)
            let x = UInt64(max(1, reads.withLock { $0 } / 2 - 1)) * tick
            XCTAssertGreaterThan(x, AgentIsland.sidekickSlowCall, "a counted call costs more than the bar")
            AgentIsland.sidekickSlowTotal = x + x / 2
            for _ in 0..<5 {
                AgentIsland.sidekickCPU = countingCPU(tick: tick)
                _ = AgentIsland.split(list, pattern: "-bd6$")
                AgentIsland.sidekickCPU = countingCPU(tick: 1_000)
                for _ in 0..<AgentIsland.sidekickForget { _ = AgentIsland.split(list, pattern: "-bd6$") }
            }
            XCTAssertTrue(AgentIsland.sidekickMatch("-bd6$") == .regex, "far apart: still a regex")
            for _ in 0..<2 {
                AgentIsland.sidekickCPU = countingCPU(tick: tick)
                _ = AgentIsland.split(list, pattern: "-bd7$")
            }
            XCTAssertTrue(AgentIsland.sidekickMatch("-bd7$") == .slow, "back to back: the tally flips it")
        }
    }

    /// R1090-1: the titles' tally, once over the bar, does not forget. A long title runs out a 100-read deadline on the
    /// first call (late: counted), over a total of 1, so the titles are text from the second call on: the title only a
    /// regex finds ("doc") is no hit, the one holding the pattern's text ("lit") is. Then `sidekickForget` + 1 more
    /// quiet calls, and every one still matches titles as text. Round 1 reset the tally after 32 quiet calls: regex again.
    func testSplitTitlesOverTheBarStayTextAfterQuietCalls() {
        let p = ".*-bd8$"
        func titled(_ name: String, alias: String, title: String) -> AgentSession {
            AgentSession(key: AgentSessionKey(dir: "/d", name: name), alias: alias, activity: 0, state: .idle, agents: 0, harness: title)
        }
        let list = [titled("api", alias: "api-bd8", title: String(repeating: "a", count: 500) + "-bd8-x"),
                    titled("doc", alias: "Agent C", title: "doc-bd8"),
                    titled("lit", alias: "Agent D", title: "x.*-BD8$y")]
        withSidekickBars(probing: [p]) {
            (AgentIsland.sidekickDeadline, AgentIsland.sidekickSlowCall, AgentIsland.sidekickSlowTotal) = (100_000, .max, 1)
            XCTAssertEqual(AgentIsland.split(list, pattern: p).firstGroup.map(\.name), ["api", "doc"], "first call: titles a regex")
            for call in 0...AgentIsland.sidekickForget {
                XCTAssertEqual(AgentIsland.split(list, pattern: p).firstGroup.map(\.name), ["api", "lit"], "quiet call \(call): titles as text")
            }
            XCTAssertTrue(AgentIsland.sidekickMatch(p) == .regex, "names and aliases stay a regex")
        }
    }

    /// R1090-2: titles never decide which search stands. The first search stops on a 20 ms burst in a name (slow); the
    /// second's names are cheap but a 30 ms burst lands on its title, so its names-plus-titles time is the larger. The
    /// second (not slow) stands: no flip, no count (total 0: any count flips). Round 1 compared the totals and flipped.
    /// The burst's read number comes from a dry call on the same names without the title (titles are skipped in a slow
    /// first search, so both searches read the clock as the dry call does up to the second search's title).
    func testSplitTitlesNeverDecideWhichSearchStands() {
        let p = "-bd9$"
        let bare = [session(String(repeating: "x", count: 40) + "-n", .idle), session("api-bd9", .idle)]
        let titled = [AgentSession(key: AgentSessionKey(dir: "/d", name: bare[0].name), alias: "", activity: 0, state: .idle, agents: 0, harness: "doc title"),
                      bare[1]]
        withSidekickBars(probing: [p]) {
            AgentIsland.sidekickSlowTotal = 0
            let dry = burstCPU(tick: 1_000, burst: 20_000_000, reads: 2...2)
            AgentIsland.sidekickCPU = dry
            XCTAssertEqual(AgentIsland.split(bare, pattern: p).firstGroup.map(\.name), ["api-bd9"])
            let n = Int((dry() - 20_000_000) / 1_000) - 1   // the dry call's reads (the read just made is n + 1)
            AgentIsland.sidekickCPU = countingCPU(tick: 1_000)
            XCTAssertTrue(AgentIsland.sidekickMatch(p) == .regex, "dry call: the second search stood")
            XCTAssertGreaterThan(n, 4, "two searches read the clock")
            let reads = OSAllocatedUnfairLock(initialState: 0)
            // read n + 1 is the titles' start, n + 2 the title's own start: the 30 ms lands inside the second search's title.
            AgentIsland.sidekickCPU = { reads.withLock { $0 += 1; return UInt64($0) * 1_000 + ($0 >= 2 ? 20_000_000 : 0) + ($0 >= n + 2 ? 30_000_000 : 0) } }
            XCTAssertEqual(AgentIsland.split(titled, pattern: p).firstGroup.map(\.name), ["api-bd9"], "still a regex: \"-bd9$\" as text is in no name")
            XCTAssertGreaterThan(reads.withLock { $0 }, n + 2, "the second search reached the title")
            AgentIsland.sidekickCPU = countingCPU(tick: 1_000)
            XCTAssertTrue(AgentIsland.sidekickMatch(p) == .regex, "the second search stood: no flip")
        }
    }

    /// INFO-4: ranges are UTF-16, so `$` finds the end of a Cyrillic + emoji name.
    func testSplitRegexNonASCIIName() {
        let r = AgentIsland.split([session("Проспер-😀-qa", .idle), session("Проспер-😀-qa-x", .idle),
                                   session("бележки", .idle, alias: "ревю-👩‍💻-REVIEWER")], pattern: "😀-qa$|-reviewer$")
        XCTAssertEqual(names(r.firstGroup), ["Проспер-😀-qa", "бележки"])
        XCTAssertEqual(names(r.primary), ["Проспер-😀-qa-x"])
    }

    /// INFO-4/5: one caption per state, none for a usable regex, an empty pattern or the tabs off.
    func testSidekickCaptionStates() {
        let slow = "([a-z]+)*-qa$", names = [String(repeating: "a", count: 20)]
        XCTAssertNil(AgentIsland.sidekickCaption("-(qa|reviewer)$", tabs: true, names: names))
        XCTAssertNil(AgentIsland.sidekickCaption("  ", tabs: true, names: names))
        XCTAssertEqual(AgentIsland.sidekickCaption("\\b", tabs: true, names: names), AgentIsland.sidekickDchNote,
                       "zero-width: a regex, it just takes no session; #1172: not one dch reads alike")
        XCTAssertEqual(AgentIsland.sidekickCaption("*-qa", tabs: true, names: names), "Not a valid regex: matched as text" + "\n" + AgentIsland.sidekickDchNote)
        XCTAssertEqual(AgentIsland.sidekickCaption("a|", tabs: true, names: names), "Matches every session: matched as text" + "\n" + AgentIsland.sidekickDchNote)
        XCTAssertNil(AgentIsland.sidekickCaption(slow, tabs: false, names: names), "tabs off: the field is disabled, no caption")
        XCTAssertEqual(AgentIsland.sidekickCaption(slow, tabs: true, names: names), "Too slow on a session name: matched as text" + "\n" + AgentIsland.sidekickDchNote)
        XCTAssertNil(AgentIsland.sidekickCaption("*-qa", tabs: false, names: names))
    }

    func testShowsSidekicksAllThreeCases() {
        let all = AgentIsland.split([session("a-qa", .idle), session("b-qa", .idle)], pattern: "-qa")
        XCTAssertTrue((AgentIsland.shownGroup(all, tab: nil) != nil), "sidekicks are all there is")
        XCTAssertTrue((AgentIsland.shownGroup(all, tab: SessionGroup.sidekicksID) != nil))
        let both = AgentIsland.split([session("a", .idle), session("a-qa", .idle)], pattern: "-qa")
        XCTAssertFalse((AgentIsland.shownGroup(both, tab: nil) != nil), "both halves: the chosen tab")
        XCTAssertTrue((AgentIsland.shownGroup(both, tab: SessionGroup.sidekicksID) != nil))
        let none = AgentIsland.split([session("a", .idle), session("b", .idle)], pattern: "-qa")
        XCTAssertFalse((AgentIsland.shownGroup(none, tab: nil) != nil), "never without sidekicks")
        XCTAssertFalse((AgentIsland.shownGroup(none, tab: SessionGroup.sidekicksID) != nil))
        XCTAssertFalse((AgentIsland.shownGroup(AgentIsland.split([], pattern: "-qa"), tab: SessionGroup.sidekicksID) != nil))
    }

    /// The list, its row heights, cards and the size follow the shown tab; the
    /// collapsed island and the header summary count every session.
    @MainActor
    func testStoreListsTheShownTabAndSummarizesEverySession() {
        let two = AgentIslandGeometry.rowHeight, three = AgentIslandGeometry.prRowHeight, g = notched
        let main = session("main", .working, activity: 10), other = session("other", .idle, activity: 1)
        var qa = session("main-qa", .blocked, activity: 5)
        qa.meta = DchSessionMeta(openPRs: [pr("o/r", 1)])   // a three-line row
        let store = AgentIslandStore(geometry: g, sidekickPattern: "-qa")
        store.sessions = [qa, main, other]
        store.expanded = true
        XCTAssertTrue(store.showsTabs)
        XCTAssertEqual(names(store.visible), ["main", "other"])
        XCTAssertEqual(store.rowHeights, [two, two])
        XCTAssertEqual(store.size, g.expandedSize(rows: [two, two], tabs: true))
        XCTAssertEqual(store.size.height, 32 + AgentIslandGeometry.tabsHeight + 4 + 2 * two + 12)
        XCTAssertEqual(store.summary.total, 3)
        XCTAssertEqual(store.summary.blocked, 1, "the blocked sidekick under the other tab still lights the ear")
        XCTAssertEqual(store.summary.mostUrgent, .blocked)
        store.cards[qa.key] = .changed
        XCTAssertEqual(store.cardsHeight, 0, "a hidden row's card adds nothing")
        let card = AgentIslandGeometry.cardHeight(.changed)
        store.groupTab = SessionGroup.sidekicksID
        XCTAssertEqual(names(store.visible), ["main-qa"])
        XCTAssertEqual(store.rowHeights, [three])
        XCTAssertEqual(store.cardsHeight, card)
        XCTAssertEqual(store.size, g.expandedSize(rows: [three], cards: card, tabs: true))
        XCTAssertEqual(store.summary.total, 3)
        // Tabs off: no tab row, the whole list, back to Sessions.
        store.sidekickPattern = ""
        XCTAssertTrue(store.groupTab == nil, "tabs off: back to Sessions")
        XCTAssertFalse(store.showsTabs)
        XCTAssertEqual(names(store.visible), ["main-qa", "main", "other"])
        XCTAssertEqual(store.size, g.expandedSize(rows: [three, two, two], cards: card))
        XCTAssertEqual(store.size.height, 32 + 4 + three + 2 * two + card + 12, "no tab row")
        // Name sort inside a tab.
        store.sidekickPattern = "-qa"
        store.sort = .name
        XCTAssertEqual(names(store.visible), ["main", "other"])
        store.sessions = [other, main, session("b", .blocked)]
        XCTAssertEqual(names(store.visible), ["b", "main", "other"], "flat: blocked is not first")
        store.expanded = false
        XCTAssertEqual(store.size, g.collapsedSize)
    }

    /// The tab space comes out of the list's cap, so the island still ends 40 pt above the screen bottom.
    func testTabRowComesOutOfTheListCap() {
        let g = notched
        XCTAssertEqual(g.maxListHeight(tabs: true), g.maxListHeight - AgentIslandGeometry.tabsHeight)
        XCTAssertEqual(g.expandedSize(rows: [], cards: 5000, tabs: true).height, g.expandedSize(rows: [], cards: 5000).height,
                       "capped: same height with or without tabs")
        let fits = g.maxListHeight - 10   // fits without tabs, not with them
        XCTAssertFalse(g.listScrolls(rows: [fits]))
        XCTAssertTrue(g.listScrolls(rows: [fits], tabs: true))
    }

    /// The last sidekick gone sends the tab back to Sessions, so the next one to
    /// appear does not switch the list; while sidekicks stay, the tab stays.
    @MainActor
    func testLastSidekickGoneReturnsToSessions() {
        let store = AgentIslandStore(geometry: notched, sidekickPattern: "-qa")
        let a = session("a", .idle), aqa = session("a-qa", .idle), bqa = session("b-qa", .idle)
        store.sessions = [a, aqa]
        store.groupTab = SessionGroup.sidekicksID
        XCTAssertEqual(names(store.visible), ["a-qa"])
        store.sessions = [a, aqa, bqa]
        XCTAssertTrue(store.groupTab == SessionGroup.sidekicksID, "sidekicks remain: the tab stays")
        store.sessions = [a]
        XCTAssertTrue(store.groupTab == nil)
        XCTAssertFalse(store.showsTabs)
        store.sessions = [a, bqa]
        XCTAssertEqual(names(store.visible), ["a"], "a new sidekick does not switch the list")
        store.sessions = [bqa]
        XCTAssertEqual(names(store.visible), ["b-qa"], "sidekicks only: shown without a click")
        XCTAssertTrue(store.showsTabs)
    }

    /// Unset keys: Name (#1913), tabs off, pattern "-qa". Per Mac: no key syncs.
    func testListDefaultsAndKeysAreNotSynced() {
        clearListKeys()
        XCTAssertEqual(Preferences.agentIslandSort, .name)
        Preferences.defaults.set("activity", forKey: "agentIslandSort")
        XCTAssertEqual(Preferences.agentIslandSort, .activity, "a stored activity is kept")
        Preferences.defaults.removeObject(forKey: "agentIslandSort")
        XCTAssertFalse(Preferences.agentIslandSidekickTabs)
        XCTAssertEqual(Preferences.agentIslandSidekickPattern, "-qa")
        for k in Self.listKeys { XCTAssertFalse(SyncedKeys.isSynced(k), "\(k): per Mac") }
        Preferences.agentIslandSort = .name
        Preferences.agentIslandSidekickTabs = true
        Preferences.agentIslandSidekickPattern = ""
        XCTAssertEqual(Self.listKeys.map { Preferences.defaults.object(forKey: $0) as? NSObject },
                       ["name" as NSString, true as NSNumber, "" as NSString], "the keys are pinned")
        XCTAssertEqual(Preferences.agentIslandSort, .name)
        XCTAssertTrue(Preferences.agentIslandSidekickTabs)
        XCTAssertEqual(Preferences.agentIslandSidekickPattern, "", "an empty pattern stays empty: no split")
    }

    /// reload() builds the store from Preferences; tabs off means no pattern.
    @MainActor
    func testReloadBuildsTheStoreWithTheListSettings() throws {
        clearListKeys()
        let l = Lifecycle(), c = lifecycleController(l)
        l.geometry = notched
        Preferences.agentIslandSort = .name
        Preferences.agentIslandSidekickPattern = "-x"
        c.extLive = true
        c.reload()
        XCTAssertEqual(c.store?.sort, .name)
        XCTAssertEqual(c.store?.sidekickPattern, "", "tabs off: no split whatever the pattern")
        c.extLive = false
        c.reload()
        Preferences.agentIslandSidekickTabs = true
        c.extLive = true
        c.reload()
        XCTAssertEqual(c.store?.sidekickPattern, "-x")
    }

    /// A Settings change reaches the open island at once: re-sorted, re-split
    /// and resized (here: the store; no panel).
    @MainActor
    func testListSettingsChangeReSortsAndReSplitsTheOpenIsland() {
        clearListKeys()
        clearRowDetailKeys()
        let c = AgentIslandController()
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: notched)
        Preferences.agentIslandSort = .activity   // #1913: unset is Name now
        c.store?.sessions = AgentIsland.sorted([session("b", .blocked, activity: 1), session("a-qa", .working, activity: 2),
                                                session("c", .idle, activity: 3)])
        c.store?.expanded = true
        c.rowDetailsChanged()
        XCTAssertEqual(c.store.map { names($0.visible) }, ["b", "a-qa", "c"], "activity chosen, no tabs")
        Preferences.agentIslandSort = .name
        c.rowDetailsChanged()
        XCTAssertEqual(c.store.map { names($0.visible) }, ["a-qa", "b", "c"])
        Preferences.agentIslandSidekickTabs = true
        c.rowDetailsChanged()
        XCTAssertEqual(c.store?.sidekickPattern, "-qa")
        XCTAssertEqual(c.store.map { names($0.visible) }, ["b", "c"])
        XCTAssertEqual(c.store?.size, notched.expandedSize(rows: Array(repeating: AgentIslandGeometry.rowHeight, count: 2), tabs: true))
        c.showGroup(SessionGroup.sidekicksID)
        XCTAssertEqual(c.store.map { names($0.visible) }, ["a-qa"])
        XCTAssertEqual(c.store?.size, notched.expandedSize(rows: Array(repeating: AgentIslandGeometry.rowHeight, count: 1), tabs: true))
        Preferences.agentIslandSidekickPattern = "  "
        c.rowDetailsChanged()
        XCTAssertTrue(c.store != nil && c.store?.groupTab == nil, "no sidekicks: back to Sessions")
        XCTAssertEqual(c.store.map { names($0.visible) }, ["a-qa", "b", "c"])
        XCTAssertEqual(c.store?.size, notched.expandedSize(rows: 3))
        Preferences.agentIslandSidekickPattern = "-QA"
        Preferences.agentIslandSidekickTabs = false
        c.rowDetailsChanged()
        XCTAssertEqual(c.store?.sidekickPattern, "", "toggle off: no split")
    }

    /// Cards are read only for the shown tab's blocked rows; a tab click reads the other.
    @MainActor
    func testOnlyTheShownTabsBlockedRowsGetCards() {
        clearListKeys()
        let f = FakeIO(), c = AgentIslandController()
        c.io = f.io
        c.showsPanel = false
        let s = session("s", .blocked, activity: 1), qa = session("s-qa", .blocked, activity: 1)
        c.store = AgentIslandStore(geometry: notched, sidekickPattern: "-qa")
        c.store?.sessions = [s, qa]
        c.store?.expanded = true
        c.refreshCards()
        drain(c)
        XCTAssertEqual(f.reads, 1, "the sidekick under the other tab is never read")
        XCTAssertEqual(c.store.map { Set($0.cards.keys) }, [s.key])
        c.showGroup(SessionGroup.sidekicksID)
        drain(c)
        XCTAssertEqual(f.reads, 2)
        XCTAssertEqual(c.store.map { Set($0.cards.keys) }, [qa.key])
        c.showGroup(SessionGroup.sidekicksID)   // already shown: nothing new to read
        drain(c)
        XCTAssertEqual(f.reads, 2)
        // Tabs off in Settings (unset keys): both rows show and the other one is read at once.
        c.rowDetailsChanged()
        drain(c)
        XCTAssertEqual(f.reads, 3)
        XCTAssertEqual(c.store.map { Set($0.cards.keys) }, [s.key, qa.key])
    }

    /// The list draws the shown tab's rows only, and the tab row only with
    /// sidekicks: below the header (and tab row), the Sessions tab is
    /// pixel-identical to a tabless island over the same rows. No ages
    /// (activity 0), so nothing depends on the clock.
    @MainActor
    func testTabbedListDrawsOnlyTheShownRows() throws {
        let main = session("main", .working), other = session("other", .idle), qa = session("main-qa", .blocked)
        /// The list region as RGBA bytes.
        func listPixels(_ store: AgentIslandStore) throws -> [UInt8] {
            store.expanded = true
            let r = ImageRenderer(content: AgentIslandView(store: store))
            r.scale = 2
            let cg = try XCTUnwrap(r.cgImage)
            let top = Int((store.geometry.barHeight + (store.showsTabs ? AgentIslandGeometry.tabsHeight : 0)) * 2)
            let crop = try XCTUnwrap(cg.cropping(to: CGRect(x: 0, y: top, width: cg.width, height: cg.height - top)))
            var buf = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
            buf.withUnsafeMutableBytes { b in
                CGContext(data: b.baseAddress, width: crop.width, height: crop.height, bitsPerComponent: 8,
                          bytesPerRow: crop.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                    .draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            }
            return buf
        }
        /// Channel values that differ by more than antialiasing noise.
        func differing(_ a: [UInt8], _ b: [UInt8]) -> Int {
            a.count != b.count ? Int.max : zip(a, b).filter { abs(Int($0) - Int($1)) > 32 }.count
        }
        let tabbed = AgentIslandStore(geometry: notched, sidekickPattern: "-qa")
        tabbed.sessions = [qa, main, other]
        let plain = AgentIslandStore(geometry: notched)
        plain.sessions = [main, other]
        let all = AgentIslandStore(geometry: notched)
        all.sessions = [qa, main, other]
        let p = try listPixels(plain)
        XCTAssertEqual(differing(try listPixels(tabbed), p), 0, "the Sessions tab draws main and other only")
        XCTAssertGreaterThan(differing(try listPixels(all), p), 1000, "the check sees a different row set")
    }

    /// Visual evidence: the island with tabs off, tabs on (Sessions and
    /// Sidekicks), the collapsed island with a blocked sidekick, and the Settings
    /// section at UI scale 0.7, 0.85 and 1.0. Offscreen only.
    @MainActor
    func testRendersSidekickTabsOffscreen() throws {
        let now = Date().timeIntervalSince1970
        let store = AgentIslandStore(geometry: notched, details: .all)
        store.sessions = AgentIsland.sorted([
            session("prosper-qa", .blocked, activity: now - 30, alias: "QA 571"),
            session("prosper-main", .working, activity: now - 5, agents: 2),
            session("sec-branch-name", .idle, activity: now - 900, alias: "sec-1"),
            session("ios-qa", .done, activity: now - 4000)])
        store.expanded = true
        let out = tempDir()
        let extra = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        func write(_ png: Data, _ name: String) throws {
            try png.write(to: out.appendingPathComponent("\(name).png"))
            if let extra { try png.write(to: extra.appendingPathComponent("\(name).png")) }
        }
        func island(_ name: String) throws {
            let r = ImageRenderer(content: AgentIslandView(store: store).padding(20).background(Color(white: 0.75)))
            r.scale = 2
            let cg = try XCTUnwrap(r.cgImage)
            XCTAssertEqual(CGFloat(cg.height), (store.size.height + 40) * 2, "\(name): drawn = sized")
            try write(try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])), name)
        }
        try island("agent-island-tabs-off")
        store.sidekickPattern = "-qa"
        try island("agent-island-tabs-sessions")
        store.groupTab = SessionGroup.sidekicksID
        try island("agent-island-tabs-sidekicks")
        store.groupTab = nil
        store.sort = .name
        try island("agent-island-tabs-sessions-name-sort")
        store.expanded = false
        try island("agent-island-collapsed-blocked-sidekick")
        clearListKeys()
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for (scale, tabs) in [(0.7, true), (0.85, false), (1.0, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = scale
            Preferences.agentIslandSidekickTabs = tabs
            let width = sz(560)
            let h = NSHostingView(rootView: AgentIslandListSection().frame(width: width).padding(sz(16))
                .background(Color(white: 0.1)).preferredColorScheme(.dark))
            h.frame = CGRect(origin: .zero, size: CGSize(width: width + 2 * sz(16), height: 10))
            h.frame.size = h.fittingSize
            h.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            h.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(h.bounds.height, 3 * sz(20), "scale \(scale): three rows laid out")
            let rep = try XCTUnwrap(h.bitmapImageRepForCachingDisplay(in: h.bounds))
            h.cacheDisplay(in: h.bounds, to: rep)
            try write(try XCTUnwrap(rep.representation(using: .png, properties: [:])),
                      "settings-session-list-\(scale)-tabs-\(tabs ? "on" : "off")")
        }
    }

    // MARK: - Clicks resolve to the drawn session (QA #434 I1)

    /// Name sort plus a Sidekicks tab: the drawn list is [alpha, mid, zed] while
    /// the raw list is [zed, b-qa, mid, alpha] and the sorted unsplit one
    /// [alpha, b-qa, mid, zed], so index 1 is "mid" only in the drawn list. A row
    /// click, the card's Jump and an answer under "mid" must each carry "mid".
    /// SwiftUI builds no in-process accessibility tree for a hosted view, so the
    /// test presses the view's `drawn` rows, the ones `rows` draws.
    @MainActor
    func testRowCardJumpAndAnswerCarryTheDrawnSession() throws {
        let zed = session("zed", .idle), bqa = session("b-qa", .blocked), mid = session("mid", .blocked),
            alpha = session("alpha", .idle)
        let yes = AgentPromptOption(digit: 1, label: "Yes", hint: nil)
        let prompt = AgentPrompt(question: "Proceed?", context: [], options: [yes, AgentPromptOption(digit: 2, label: "No", hint: "esc")])
        let store = AgentIslandStore(geometry: notched, sort: .name, sidekickPattern: "-qa")
        store.sessions = [zed, bqa, mid, alpha]
        store.cards[mid.key] = .prompt(prompt)
        store.cards[bqa.key] = .changed
        store.expanded = true
        var rows: [String] = [], answers: [String] = []
        let view = AgentIslandView(store: store, onRow: { rows.append($0.name) },
                                   onAnswer: { s, _, o in answers.append("\(s.name) \(o.digit)") })
        let drawn = view.drawn
        XCTAssertEqual(names(drawn.map(\.session)), ["alpha", "mid", "zed"])
        XCTAssertEqual(drawn.map(\.card), [nil, .prompt(prompt), nil], "the card sits under its own row")
        for r in drawn { r.open() }
        XCTAssertEqual(rows, ["alpha", "mid", "zed"], "each row click carries its drawn session")
        rows = []
        drawn[1].answer(prompt, yes)
        XCTAssertEqual(answers, ["mid 1"], "the card's answer carries the drawn session")
        store.groupTab = SessionGroup.sidekicksID
        let qa = view.drawn
        XCTAssertEqual(names(qa.map(\.session)), ["b-qa"])
        XCTAssertEqual(qa.map(\.card), [.changed])
        qa[0].open()
        XCTAssertEqual(rows, ["b-qa"], "the Sidekicks tab's row and Jump carry the sidekick")
    }
}
