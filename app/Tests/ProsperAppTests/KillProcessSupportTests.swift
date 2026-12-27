// The guard seam behind BOTH kill paths — the killproc extension (via
// host.process) and the stats popups' ✕ button. Every case drives the real rules
// with stubbed name and owner resolvers and a spy in place of kill(2), so no test
// ever signals a real process through them.

import XCTest
@testable import ProsperApp
import ProsperEngineKernel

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
}
