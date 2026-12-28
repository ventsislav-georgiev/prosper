// The guard seam behind BOTH kill paths — the killproc extension (via
// host.process) and the stats popups' ✕ button. Every case drives the real rules
// with stubbed name and owner resolvers and a spy in place of kill(2), so no test
// ever signals a real process through them.

import LuaRuntime
import XCTest
@testable import ProsperApp
import ProsperEngineKernel
import ProsperExtensions
@testable import StatsCore

/// #3030: a host with one process, 501 "Safari", under the real rules; the signal is a spy. Used by one thread at a time.
private final class KillHost: ExtensionHostServices, @unchecked Sendable {
    var start: UInt64?
    var startAtAnswer: UInt64?
    var asked = false
    var calls: [String] = []
    var sent: [Int32] = []
    var result: String?
    init(start: UInt64?) { self.start = start }

    private func kill(_ pid: Int32, _ force: Bool, _ expected: UInt64?) -> String? {
        KillProcessSupport.kill(pid: pid, force: force, expectedStart: expected, name: { $0 == 501 ? "Safari" : nil },
                                owner: { _ in geteuid() }, own: 4242, start: { _ in self.start },
                                send: { p, _ in self.sent.append(p); return 0 })
    }
    func processKillRefusal(pid: Int32) -> String? { pid == 501 ? nil : "no such process" }
    func processStartTime(pid: Int32) -> UInt64? { pid == 501 ? start : nil }
    func processKill(pid: Int32, force: Bool) -> String? { calls.append("\(pid) \(force)"); return kill(pid, force, nil) }
    func processKill(pid: Int32, force: Bool, expectedStart: UInt64) -> String? {
        calls.append("\(pid) \(force) \(expectedStart)")
        return kill(pid, force, expectedStart)
    }
    func shellRunCapped(_ command: String) async -> (text: String, truncated: Bool, exit: ShellExit?) {
        let path = "/Applications/Safari.app/Contents/MacOS/Safari"
        return (command.hasPrefix("ps -Ao") ? "  501  12.5  524288 " + path : path, false, .exit(0))
    }
    func dialogConfirm(json: String) async -> Bool { asked = true; start = startAtAnswer; return true }
}

/// A host that writes nothing of its own.
private final class KillForwarding: ExtensionHostServicesForwarding, @unchecked Sendable {
    let base: any ExtensionHostServices
    init(base: any ExtensionHostServices) { self.base = base }
}

final class KillProcessSupportTests: XCTestCase {
    /// Fake process table: everything else "does not exist".
    private let table: [pid_t: String] = [
        0: "kernel_task",
        1: "/sbin/launchd",
        501: "/Applications/Safari.app/Contents/MacOS/Safari",
        777: "/usr/sbin/WindowServer",
        778: "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow",
        900: "Prosperity",
        950: "/usr/libexec/exampled",
        951: "helperd",
        952: "nobodyknows",
        4242: "/Applications/Prosper.app/Contents/MacOS/Prosper",
        4243: "  ",
    ]
    private let own: pid_t = 4242
    private let another = geteuid() + 1

    /// Whose the fakes are: root's, another user's, unreadable (952), else this user's.
    private func owner(_ pid: pid_t) -> uid_t? {
        switch pid {
        case 0, 1, 778, 950: return 0
        case 777, 951: return another
        case 952: return nil
        default: return geteuid()
        }
    }

    private func refusal(_ pid: pid_t) -> String? {
        KillProcessSupport.refusal(pid: pid, name: { table[$0] }, owner: owner, own: own)
    }

    /// Kills `pid` and returns (refusal, signals actually sent).
    private func kill(_ pid: pid_t, force: Bool = false) -> (String?, [(pid_t, Int32)]) {
        var sent: [(pid_t, Int32)] = []
        let why = KillProcessSupport.kill(pid: pid, force: force, name: { table[$0] }, owner: owner, own: own,
                                          send: { p, s in sent.append((p, s)); return 0 })
        return (why, sent)
    }

    // MARK: refusals

    func testSystemPIDsRefused() {
        XCTAssertEqual(refusal(0), "system pid")
        XCTAssertEqual(refusal(1), "system pid")
        XCTAssertEqual(refusal(-1), "system pid")
    }

    func testOwnPIDRefused() {
        XCTAssertEqual(refusal(own), "that's Prosper")
        XCTAssertEqual(refusal(501), nil, "a neighbouring pid is still killable")
    }

    func testProtectedNamesRefusedBareAndByPath() {
        XCTAssertEqual(refusal(0), "system pid")            // kernel_task also caught by pid
        XCTAssertEqual(refusal(777), "protected: WindowServer", "said before whose it is")
        XCTAssertEqual(refusal(778), "protected: loginwindow", "said before it says root")
        // The name is matched whole, never as a substring.
        XCTAssertEqual(refusal(900), nil, "Prosperity is not Prosper")
    }

    func testVanishedProcessRefused() {
        XCTAssertEqual(refusal(9001), "no such process", "unknown pid")
        XCTAssertEqual(refusal(4243), "no such process", "blank name")
    }

    /// #3011: a living process of someone else is not "no such process".
    func testAnotherUsersProcessRefusedWithItsOwner() {
        XCTAssertEqual(refusal(950), "belongs to root")
        XCTAssertEqual(refusal(951), "belongs to another user")
    }

    func testUnreadableOwnerRefused() {
        XCTAssertEqual(refusal(952), "owner unknown")
    }

    func testEveryProtectedNameIsRefused() {
        for name in KillProcessSupport.protectedNames {
            XCTAssertEqual(KillProcessSupport.refusal(pid: 9001, name: { _ in name }, own: own),
                           "protected: \(name)")
            XCTAssertEqual(KillProcessSupport.refusal(pid: 9001,
                                                      name: { _ in "/usr/libexec/\(name)" },
                                                      own: own),
                           "protected: \(name)", "matched on the base name of a full path")
        }
    }

    // MARK: the name's sources (#3011)

    private func resolve(direct: String? = nil, uid: uid_t? = 0, path: String? = nil, short: String? = nil) -> String? {
        KillProcessSupport.resolveName(950, direct: { _ in direct }, owner: { _ in uid },
                                       path: { _ in path }, short: { _ in short })
    }

    func testNameFallsBackToThePathThenTheShortRecord() {
        XCTAssertEqual(resolve(direct: "a", path: "/x/b", short: "c"), "a")
        XCTAssertEqual(resolve(path: "/x/b", short: "c"), "b", "the last part of the path")
        XCTAssertEqual(resolve(short: "c"), "c")
        XCTAssertEqual(resolve(uid: nil, path: "/x/b"), "b", "an unread owner is not this user")
        XCTAssertTrue(resolve() == nil, "gone")
    }

    /// Nothing refused before becomes allowed: this user's process without a proc_name stays nameless, so refused.
    func testThisUsersNamelessProcessIsNotNamedByTheFallback() {
        XCTAssertTrue(resolve(uid: geteuid(), path: "/x/b", short: "c") == nil)
    }

    /// The short record's name is cut at 16 letters; a longer protected name would never match it.
    func testEveryProtectedNameFitsTheShortRecord() {
        for name in KillProcessSupport.protectedNames { XCTAssertLessThan(name.utf8.count, 16, name) }
    }

    /// The real readers, read only: a process of root has a name and an owner. Nothing is signalled.
    func testRealReadersNameAProcessOfRoot() throws {
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        let roots = pids.prefix(max(0, Int(n))).filter { $0 > 1 && KillProcessSupport.processOwner($0) == 0 }.sorted()
        guard let pid = roots.first(where: { $0 != getpid() }) else { throw XCTSkip("no process of root can be read") }
        let why = KillProcessSupport.refusal(pid: pid)
        guard KillProcessSupport.processOwner(pid) == 0 else { throw XCTSkip("it ended meanwhile") }
        XCTAssertTrue(why == "belongs to root" || why?.hasPrefix("protected: ") == true, "pid \(pid): \(why ?? "allowed")")
    }

    /// The real readers allow this user's own process: a child this row started, and only a spy is asked to signal it.
    func testRealReadersAllowAChildOfOurs() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        var sent: [pid_t] = []
        let why = KillProcessSupport.kill(pid: child.processIdentifier, force: false,
                                          send: { p, _ in sent.append(p); return 0 })
        XCTAssertEqual(why, nil)
        XCTAssertEqual(sent, [child.processIdentifier])
    }

    // MARK: the process that was meant (#3019)

    /// As `kill`, meaning the process that started at `expected`, while the one with this pid started at `now`.
    private func kill(_ pid: pid_t, expected: UInt64?, now: UInt64?) -> (String?, [pid_t]) {
        var sent: [pid_t] = []
        let why = KillProcessSupport.kill(pid: pid, force: false, expectedStart: expected, name: { table[$0] }, owner: owner,
                                          own: own, start: { $0 == pid ? now : nil },
                                          send: { p, _ in sent.append(p); return 0 })
        return (why, sent)
    }

    func testTheSameStartTimeIsSignalled() {
        let (why, sent) = kill(501, expected: 1_700_000_000_000_001, now: 1_700_000_000_000_001)
        XCTAssertEqual(why, nil)
        XCTAssertEqual(sent, [501])
    }

    func testAnotherStartTimeIsRefusedAndSendsNothing() {
        // Another second, then only another microsecond of the same second.
        for now in [UInt64(1_700_000_009_000_001), 1_700_000_000_000_002] {
            let (why, sent) = kill(501, expected: 1_700_000_000_000_001, now: now)
            XCTAssertEqual(why, "it has ended", "\(now)")
            XCTAssertEqual(sent, [], "\(now)")
        }
    }

    func testAStartTimeThatIsGoneIsRefusedAndSendsNothing() {
        let (why, sent) = kill(501, expected: 1_700_000_000_000_001, now: nil)
        XCTAssertEqual(why, "it has ended")
        XCTAssertEqual(sent, [])
    }

    func testNoExpectedStartTimeAsksForNoCheck() {
        for now in [UInt64?.none, 7] {
            let (why, sent) = kill(501, expected: nil, now: now)
            XCTAssertEqual(why, nil)
            XCTAssertEqual(sent, [501])
        }
    }

    func testTheOlderRefusalsWinOverTheStartTime() {
        let rows: [(pid_t, String)] = [(1, "system pid"), (own, "that's Prosper"), (777, "protected: WindowServer"),
                                       (950, "belongs to root"), (951, "belongs to another user"), (9001, "no such process")]
        for (pid, want) in rows {
            let (why, sent) = kill(pid, expected: 1, now: 2)
            XCTAssertEqual(why, want, "pid \(pid)")
            XCTAssertEqual(sent, [], "pid \(pid)")
        }
    }

    func testTheStartTimeOfThisProcessReadsTheSameTwice() throws {
        let first = try XCTUnwrap(KillProcessSupport.startTime(getpid()))
        XCTAssertEqual(KillProcessSupport.startTime(getpid()), first)
        XCTAssertGreaterThan(first, 0)
    }

    private func identity(_ pid: pid_t, _ microseconds: Int32) -> ProcessIdentity {
        ProcessIdentity(pid: pid, startSeconds: 1_700_000_000, startMicroseconds: microseconds)
    }

    /// The popup's row: taken from the sample, compared at the ✕, so a pid that changed hands before the click (#3029)
    /// and one that did after it are the same to it. One it could not read is refused, with an older reason first.
    func testThePopupsRowEndsOnlyTheProcessThatWasClicked() {
        let base: UInt64 = 1_700_000_000_000_000
        let rows: [(pid: pid_t, sampled: Int32?, now: UInt64?, why: String?)] = [
            (501, 5, base + 5, nil), (501, 5, base + 6, "it has ended"), (501, 5, nil, "it has ended"),
            (501, nil, base + 6, "it has ended"), (501, nil, nil, "it has ended"), (950, nil, nil, "belongs to root"),
        ]
        for row in rows {
            var sent: [pid_t] = []
            var selection = ProcessSelection()
            selection.click(PickedProcess(pid: row.pid, name: "Example",
                                          identity: row.sampled.map { identity(row.pid, $0) }), in: [row.pid])
            let why = selection.picked?.quit(kill: { pid, start in
                let (why, signalled) = kill(pid, expected: start, now: row.now)
                sent = signalled
                return why
            })
            XCTAssertEqual(why, row.why, "\(row)")
            XCTAssertEqual(sent, row.why == nil ? [row.pid] : [], "\(row)")
        }
    }

    /// The production route of the ✕ passes the start time on: a child this row started, clicked with another one, lives.
    func testThePopupsOwnRoutePassesTheStartTimeOn() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        XCTAssertEqual(PickedProcess(pid: child.processIdentifier, name: "sleep",
                                     identity: identity(child.processIdentifier, 1)).quit(), "it has ended")
        // What a sample reads and what the ✕ compares with are the same number.
        let sampled = StartReader.live.identity(child.processIdentifier, began: mach_absolute_time())
        XCTAssertEqual(PickedProcess(pid: child.processIdentifier, name: "sleep", identity: sampled).start,
                       KillProcessSupport.startTime(child.processIdentifier))
    }

    /// #3029: later samples of the same process, and samples that could not read the start time, keep the row selected
    /// and the table pinned; another process with the pid ends the selection.
    func testTheSelectionLivesAsLongAsItsProcess() {
        var selection = ProcessSelection()
        XCTAssertFalse(selection.isReplaced(in: [identity(501, 6)]), "nothing is selected")
        selection.click(PickedProcess(pid: 501, name: "Example", identity: identity(501, 5)), in: [777, 501])
        XCTAssertEqual(selection.pinnedPIDs, [777, 501])
        let later: [[ProcessIdentity?]] = [[identity(501, 5)], [identity(777, 9), identity(501, 5)], [nil], [identity(777, 9)], []]
        for rows in later {
            XCTAssertFalse(selection.isReplaced(in: rows), "\(rows)")
        }
        XCTAssertTrue(selection.isReplaced(in: [identity(777, 9), identity(501, 6)]))

        var unread = ProcessSelection()
        unread.click(PickedProcess(pid: 501, name: "Example", identity: nil), in: [501])
        XCTAssertFalse(unread.isReplaced(in: [identity(501, 6)]))
    }

    func testAClickSelectsAndASecondClickUnselects() {
        let first = PickedProcess(pid: 501, name: "Example", identity: identity(501, 5))
        var selection = ProcessSelection()
        selection.click(first, in: [501, 777])
        selection.click(PickedProcess(pid: 777, name: "Other", identity: nil), in: [777, 501])
        XCTAssertEqual(selection.picked?.pid, 777)
        XCTAssertEqual(selection.pinnedPIDs, [501, 777], "the order of the first click stays")
        selection.click(PickedProcess(pid: 777, name: "Other", identity: nil), in: [777, 501])
        XCTAssertTrue(selection.picked == nil)
        XCTAssertEqual(selection.pinnedPIDs, nil)
    }

    /// Each popup compares with its own list, and the popup asks at every snapshot.
    func testEachPopupComparesWithItsOwnRows() throws {
        func row(_ pid: Int32) -> ProcInfo {
            ProcInfo(pid: pid, name: "Example", cpu: 0, memory: 0, identity: identity(pid, 5))
        }
        var net = NetProcInfo(pid: 5, name: "Example", downBytesPerSec: 1, upBytesPerSec: 1)
        net.identity = identity(5, 5)
        var snapshot = StatsSnapshot()
        XCTAssertTrue(StatsModule.allCases.allSatisfy { snapshot.listedProcesses($0).isEmpty })
        snapshot.topByCPU = [row(1)]
        snapshot.topByMemory = [row(2)]
        snapshot.topByPower = [row(3)]
        snapshot.topByDisk = [row(4)]
        snapshot.topByNetwork = [net]
        let want: [StatsModule: Int32] = [.cpu: 1, .memory: 2, .battery: 3, .disk: 4, .network: 5]
        for module in StatsModule.allCases {
            XCTAssertEqual(snapshot.listedProcesses(module), want[module].map { [identity($0, 5)] } ?? [], "\(module)")
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/ProsperApp/SystemStats/StatsPopupView.swift")
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains(
            "if selection.isReplaced(in: snapshot.listedProcesses(module)) { selection = ProcessSelection() }"))
    }

    // MARK: host.process and the Kill Process extension (#3030)

    /// The Lua call hands the start time over with every digit; without a third argument it is the call it was.
    func testTheLuaKillPassesTheStartTimeOnAndRefusesAMalformedOne() throws {
        let host = KillHost(start: .max)
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test.kill", services: host, privileged: true).install(into: lua)
        try lua.run("""
        function same() return tostring(host.process.kill(501, false, host.process.start_time(501))) end
        function missing() return tostring(host.process.kill(501, true)) end
        function bad()
            local out = {}
            for _, v in ipairs({ "", "abc", "-1", "1.7e+15", 1.5, "18446744073709551616", true, {} }) do
                out[#out + 1] = host.process.kill(501, false, v) or "sent"
            end
            out[#out + 1] = host.process.kill(501, false, nil) or "sent"
            return table.concat(out, ",")
        end
        """)
        XCTAssertEqual(try lua.callGlobal("same"), "nil")
        XCTAssertEqual(host.calls, ["501 false 18446744073709551615"])
        XCTAssertEqual(try lua.callGlobal("missing"), "nil")
        XCTAssertEqual(host.calls, ["501 false 18446744073709551615", "501 true"], "missing: the call without a check")
        XCTAssertEqual(try lua.callGlobal("bad"), Array(repeating: "not a start time", count: 9).joined(separator: ","))
        XCTAssertEqual(host.calls.count, 2, "a malformed start time reaches no kill")
        XCTAssertEqual(host.sent, [501, 501])
    }

    /// Below the system tier there is no start time and no kill, with or without the new argument.
    func testTheStartTimeNeedsTheSystemTier() throws {
        let host = KillHost(start: 5)
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test.kill", services: host, privileged: false).install(into: lua)
        try lua.run("""
        function go() return tostring(host.process.start_time(501)) .. "|" .. host.process.kill(501, false, "5") end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "nil|host.process is restricted to system extensions")
        XCTAssertEqual(host.calls, [])
    }

    /// The bundled init.lua over the real bridge and the real rules, with a fake process and a spy for the signal.
    func testTheExtensionEndsOnlyTheProcessThatWasListed() throws {
        let rows: [(name: String, list: Bool, atPick: UInt64?, atAnswer: UInt64?, asked: Bool, sent: Bool)] = [
            ("not reused", true, 1_790_000_000_123_457, 1_790_000_000_123_457, true, true),
            ("typed without a list", false, 1_790_000_000_123_457, 1_790_000_000_123_457, true, true),
            ("reused between list and pick", true, 1_790_000_000_123_458, 1_790_000_000_123_458, false, false),
            ("reused between pick and answer", true, 1_790_000_000_123_457, 1_790_000_000_123_458, true, false),
            ("gone between pick and answer", true, 1_790_000_000_123_457, nil, true, false),
        ]
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions/killproc/init.lua"), encoding: .utf8)
        for row in rows {
            let host = KillHost(start: 1_790_000_000_123_457)
            host.startAtAnswer = row.atAnswer
            let list = row.list, atPick = row.atPick
            let done = expectation(description: row.name)
            DispatchQueue.global().async {   // the dialog call blocks its thread
                do {
                    let lua = try LuaRuntime()
                    try ExtensionHost(extensionID: "com.test.kill", services: host, privileged: true).install(into: lua)
                    try lua.run(source)
                    if list { _ = try lua.callGlobal("killproc_run", ["kill "]) }
                    host.start = atPick
                    host.result = try lua.callGlobal("killproc_run", ["kill 501!"])
                } catch { host.result = "threw: \(error)" }
                done.fulfill()
            }
            wait(for: [done], timeout: 20)
            XCTAssertEqual(host.result, row.sent ? "Sent -TERM to Safari (pid 501)" : "Refused (501): it has ended", row.name)
            XCTAssertEqual(host.asked, row.asked, row.name)
            XCTAssertEqual(host.sent, row.sent ? [501] : [], row.name)
        }
    }

    /// The engine's services and a forwarding host both keep the check: a child this row started, meant with another
    /// start time, lives.
    func testTheEnginesServicesCheckTheStartTime() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        let pid = child.processIdentifier
        let engine = EngineExtensionHostServices(defaults: scratchDefaults("kill3030"))
        for host in [engine, KillForwarding(base: engine)] as [any ExtensionHostServices] {
            XCTAssertEqual(host.processStartTime(pid: pid), KillProcessSupport.startTime(pid))
            XCTAssertTrue(host.processStartTime(pid: pid) != nil)
            XCTAssertEqual(host.processKill(pid: pid, force: false, expectedStart: 1), "it has ended")
            XCTAssertEqual(host.processKill(pid: 1, force: false, expectedStart: 1), "system pid")
        }
        XCTAssertTrue(child.isRunning)
    }

    // MARK: the kill call itself

    func testRefusedKillsNeverReachTheSyscall() {
        for pid in [pid_t(0), 1, own, 777, 778, 950, 951, 952, 9001, 4243] {
            let (why, sent) = kill(pid)
            XCTAssertNotNil(why, "pid \(pid) must be refused")
            XCTAssertTrue(sent.isEmpty, "pid \(pid) must not be signalled")
        }
    }

    func testNormalProcessIsSignalled() {
        let (why, sent) = kill(501)
        XCTAssertNil(why)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.0, 501)
        XCTAssertEqual(sent.first?.1, SIGTERM, "default signal is a polite terminate")
    }

    func testForceSendsSIGKILL() {
        let (why, sent) = kill(501, force: true)
        XCTAssertNil(why)
        XCTAssertEqual(sent.first?.1, SIGKILL)
    }

    func testFailedSyscallIsReported() {
        let why = KillProcessSupport.kill(pid: 501, force: false, name: { table[$0] }, owner: owner, own: own,
                                          send: { _, _ in -1 })
        XCTAssertEqual(why, "kill failed")
    }

    /// Prosper's real pid is refused by the production defaults, not just by the
    /// injected `own` — the argument is a test seam, never a way around the rule.
    func testProductionDefaultsRefuseOurOwnProcess() {
        XCTAssertEqual(KillProcessSupport.refusal(pid: getpid()), "that's Prosper")
        var sent = 0
        let why = KillProcessSupport.kill(pid: getpid(), force: true, send: { _, _ in sent += 1; return 0 })
        XCTAssertEqual(why, "that's Prosper")
        XCTAssertEqual(sent, 0)
    }

    // MARK: suspend and resume (#3093)

    private func suspend(_ on: Bool, _ pid: pid_t, name: String = "Safari", now: UInt64? = 7, parents: [pid_t: pid_t] = [:],
                         responsible: pid_t? = nil, result: Int32 = 0) -> (why: String?, sent: [Int32]) {
        var sent: [Int32] = []
        let why = KillProcessSupport.setSuspended(on, pid: pid, expectedStart: 7, responsible: { _ in responsible }, parent: { parents[$0] },
                                                  name: { _ in name }, owner: owner, own: own, start: { _ in now },
                                                  send: { _, signal in sent.append(signal); return result })
        return (why, sent)
    }

    func testSuspendAndResumeSendTheirSignal() {
        XCTAssertEqual(suspend(true, 501).sent, [SIGSTOP])
        XCTAssertEqual(suspend(false, 501).sent, [SIGCONT])
        XCTAssertTrue(suspend(true, 501).why == nil)
        XCTAssertEqual(suspend(true, 501, result: -1).why, "macOS did not allow it")
    }

    func testSuspendAndResumeKeepTheRulesOfKill() {
        for on in [true, false] {
            for (pid, why) in [(pid_t(0), "system pid"), (1, "system pid"), (own, "that's Prosper"), (778, "belongs to root"),
                               (777, "belongs to another user"), (952, "owner unknown")] {
                XCTAssertEqual(suspend(on, pid).why, why, "\(pid)")
                XCTAssertEqual(suspend(on, pid).sent, [], "\(pid)")
            }
            for name in KillProcessSupport.protectedNames { XCTAssertEqual(suspend(on, 501, name: name).why, "protected: \(name)") }
            for now in [nil, UInt64(8)] {
                let changed = suspend(on, 501, now: now)
                XCTAssertEqual(changed.why, "it has ended")
                XCTAssertEqual(changed.sent, [])
            }
        }
    }

    /// Refused only for a suspend: each can be resumed, and Finder and the Dock can be ended.
    func testWhatIsNeededToResumeIsNotSuspended() {
        for name in ["Dock", "Finder", "SystemUIServer", "ControlCenter", "WindowManager", "VoiceOver", "TextInputMenuAgent", "cfprefsd", "lsd", "tccd", "pboard", "distnoted", "fontd"] {
            let stop = suspend(true, 501, name: "/System/Example/" + name)
            XCTAssertEqual(stop.why, KillProcessSupport.neededToResume[name], name)
            XCTAssertTrue(stop.why != nil, name)
            XCTAssertEqual(stop.sent, [], name)
            XCTAssertEqual(suspend(false, 501, name: name).sent, [SIGCONT], name)
            XCTAssertTrue(KillProcessSupport.refusal(pid: 501, name: { _ in name }, owner: owner, own: own) == nil, name)
        }
    }

    func testProsperIsNotCutOffFromWhatItRunsOrWhatRunsIt() {
        let rows: [(parents: [pid_t: pid_t], responsible: pid_t?, why: String?)] = [
            ([501: 60, 60: own, own: 1], nil, "Prosper runs it"),
            ([501: 1], own, "Prosper runs it"),
            ([own: 60, 60: 501, 501: 1], nil, "Prosper was started by it"),
            ([501: 60, 60: 1, own: 1], 60, nil),
            ([501: 60, 60: 501, own: own], nil, nil),            // loops end
        ]
        for (n, row) in rows.enumerated() {
            let stop = suspend(true, 501, parents: row.parents, responsible: row.responsible)
            XCTAssertEqual(stop.why, row.why, "\(n)")
            XCTAssertEqual(stop.sent, row.why == nil ? [SIGSTOP] : [], "\(n)")
            XCTAssertEqual(suspend(false, 501, parents: row.parents, responsible: row.responsible).sent, [SIGCONT], "\(n)")
        }
    }

    /// The real signals, only to a child this row started. The rules say that Prosper runs it, so here nobody is its parent.
    func testARealChildStopsAndGoesOn() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        let pid = child.processIdentifier
        defer {
            Darwin.kill(pid, SIGCONT)
            child.terminate()
            child.waitUntilExit()
        }
        let start = try XCTUnwrap(KillProcessSupport.startTime(pid))
        func isSuspended(_ wanted: Bool) -> Bool {
            let end = Date().addingTimeInterval(5)
            while KillProcessSupport.isSuspended(pid) != wanted, Date() < end { Thread.sleep(forTimeInterval: 0.005) }
            return KillProcessSupport.isSuspended(pid) == wanted
        }
        XCTAssertEqual(KillProcessSupport.processParent(pid), getpid())
        XCTAssertEqual(ProcessSignals().suspendRefusal(pid), "Prosper runs it")
        XCTAssertEqual(ProcessSignals().setSuspended(true, pid, start), "Prosper runs it")
        XCTAssertEqual(KillProcessSupport.setSuspended(true, pid: pid, expectedStart: start - 1, responsible: { _ in nil }, parent: { _ in nil }), "it has ended")
        XCTAssertEqual(KillProcessSupport.isSuspended(pid), false)
        XCTAssertTrue(KillProcessSupport.setSuspended(true, pid: pid, expectedStart: start, responsible: { _ in nil }, parent: { _ in nil }) == nil)
        XCTAssertTrue(isSuspended(true), "stopped")
        var table = ProcessTable()
        XCTAssertEqual(table.read()?.first { $0.id.pid == pid }?.state, .stopped, "and the list says so")
        XCTAssertTrue(ProcessSignals().setSuspended(false, pid, start) == nil)
        XCTAssertTrue(isSuspended(false), "goes on")
        XCTAssertTrue(child.isRunning)
    }

    // MARK: quit, priority, background (#3136)

    func testQuitKeepsTheRulesOfKillAndSendsNoSignal() {
        var asked: [pid_t] = []
        func quit(_ pid: pid_t, start: UInt64 = 7, takes: Bool = true, name: String? = "Browser", uid: uid_t = geteuid()) -> String? {
            KillProcessSupport.quit(pid: pid, expectedStart: start, ask: { asked.append($0); return takes }, name: { _ in name }, owner: { _ in uid },
                                    own: 4242, start: { _ in 7 })
        }
        XCTAssertEqual(quit(1), "system pid")
        XCTAssertEqual(quit(4242), "that's Prosper")
        XCTAssertEqual(quit(300, name: nil), "no such process")
        XCTAssertEqual(quit(300, name: "loginwindow"), "protected: loginwindow")
        XCTAssertEqual(quit(300, uid: 0), "belongs to root")
        XCTAssertEqual(quit(300, start: 8), "it has ended")
        XCTAssertEqual(asked, [])
        XCTAssertEqual(quit(300, takes: false), KillProcessSupport.quitNotTaken)
        XCTAssertTrue(quit(300) == nil)
        XCTAssertEqual(asked, [300, 300])
    }

    func testPriorityAndBackgroundKeepTheRulesOfSuspend() {
        var set: [[Int32]] = []
        func both(_ pid: pid_t = 300, start: UInt64 = 7, name: String = "tool", uid: uid_t = geteuid(), responsible: pid_t? = nil, parent: pid_t? = nil,
                  on: Bool = true, answer: Int32 = 0) -> [String?] {
            [KillProcessSupport.setNice(10, pid: pid, expectedStart: start, responsible: { _ in responsible }, parent: { $0 == pid ? parent : nil },
                                        name: { _ in name }, owner: { _ in uid }, own: 4242, start: { _ in 7 }, now: { _ in 0 },
                                        set: { set.append([$0, $1, $2]); return answer }),
             KillProcessSupport.setBackground(on, pid: pid, expectedStart: start, responsible: { _ in responsible }, parent: { $0 == pid ? parent : nil },
                                              name: { _ in name }, owner: { _ in uid }, own: 4242, start: { _ in 7 },
                                              set: { set.append([$0, $1, $2]); return answer })]
        }
        XCTAssertEqual(both(1), ["system pid", "system pid"])
        XCTAssertEqual(both(4242), ["that's Prosper", "that's Prosper"])
        XCTAssertEqual(both(uid: 0), ["belongs to root", "belongs to root"])
        XCTAssertEqual(both(name: "WindowServer"), ["protected: WindowServer", "protected: WindowServer"])
        for name in KillProcessSupport.neededToResume.keys {
            XCTAssertEqual(both(name: name), ["this Mac needs it at full speed", "this Mac needs it at full speed"], name)
        }
        XCTAssertEqual(both(responsible: 4242), ["Prosper runs it", "Prosper runs it"])
        XCTAssertEqual(both(parent: 4242), ["Prosper runs it", "Prosper runs it"])
        XCTAssertEqual(both(start: 8), ["it has ended", "it has ended"])
        XCTAssertEqual(set, [])
        XCTAssertEqual(both(), [nil, nil])
        XCTAssertEqual(set, [[PRIO_PROCESS, 300, 10], [PRIO_DARWIN_PROCESS, 300, PRIO_DARWIN_BG]])
        XCTAssertEqual(both(answer: -1), ["macOS did not allow it", "macOS did not allow it"])
        XCTAssertTrue(both(responsible: 4242, on: false).last == .some(nil), "off can be reached for all that may be ended")
        XCTAssertEqual(set.last, [PRIO_DARWIN_PROCESS, 300, 0])
        XCTAssertEqual(both(start: 8, on: false).last, "it has ended")
        let raise = KillProcessSupport.setNice(0, pid: 300, expectedStart: 7, responsible: { _ in nil }, parent: { _ in nil }, name: { _ in "tool" },
                                               owner: { _ in geteuid() }, own: 4242, start: { _ in 7 }, now: { _ in 10 },
                                               set: { _, _, _ in XCTFail("asked macOS"); return 0 })
        XCTAssertEqual(raise, KillProcessSupport.cannotRaise)
    }

    /// The only real calls, on a child of this test.
    func testARealChildGoesToTheBackgroundAndBackAndGivesWay() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        let pid = child.processIdentifier
        defer {
            child.terminate()
            child.waitUntilExit()
        }
        let start = try XCTUnwrap(KillProcessSupport.startTime(pid))
        func background(_ on: Bool) -> String? {
            KillProcessSupport.setBackground(on, pid: pid, expectedStart: start, responsible: { _ in nil }, parent: { _ in nil })
        }
        func nice(_ value: Int32) -> String? {
            KillProcessSupport.setNice(value, pid: pid, expectedStart: start, responsible: { _ in nil }, parent: { _ in nil })
        }
        XCTAssertEqual(ProcessSignals().setBackground(true, pid, start), "Prosper runs it")
        XCTAssertEqual(ProcessSignals().setNice(10, pid, start), "Prosper runs it")
        XCTAssertEqual(KillProcessSupport.isInBackground(pid), false)
        XCTAssertTrue(background(true) == nil)
        XCTAssertEqual(KillProcessSupport.isInBackground(pid), true)
        XCTAssertTrue(background(false) == nil)
        XCTAssertEqual(KillProcessSupport.isInBackground(pid), false)
        let before = try XCTUnwrap(KillProcessSupport.niceValue(pid))
        guard before < 10 else { throw XCTSkip("these tests run at nice \(before)") }
        XCTAssertTrue(nice(10) == nil)
        XCTAssertEqual(KillProcessSupport.niceValue(pid), 10)
        var table = ProcessTable()
        XCTAssertEqual(table.read()?.first { $0.id.pid == pid }?.nice, 10, "and the list says so")
        XCTAssertEqual(nice(0), KillProcessSupport.cannotRaise)
        XCTAssertTrue(child.isRunning)
    }
}
