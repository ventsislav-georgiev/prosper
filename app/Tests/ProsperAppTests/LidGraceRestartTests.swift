import XCTest
@testable import ProsperHelperProtocol

/// #2875: a lid helper that crashes again and again keeps a Mac on battery awake for one grace, not for one per
/// start. Fakes only: the value, the clock, the power source and the timer are this file's; the grace file is a
/// real LidGraceFile in a scratch folder. No pmset, no helper, no launchd, never /var/run.
final class LidGraceRestartTests: XCTestCase {

    /// The Mac: what outlives a helper process, and the running one, if any.
    private final class Mac {
        var system: Bool? = true
        var writeWorks = true
        var mains: Bool
        var binary = "helper-1"
        var seconds = 1000
        var checkDue: Int?
        var logs: [String] = []
        let path: String
        private(set) var core: LidHelperCore?
        private let zero = ContinuousClock.now

        init(_ dir: URL, mains: Bool = false) {
            path = dir.appendingPathComponent("grace").path
            self.mains = mains
        }

        func file(owner: uid_t = getuid()) -> LidGraceFile {
            LidGraceFile(path: path, owner: owner, binary: binary,
                         clock: { [unowned self] in UInt64(self.seconds) * 1_000_000_000 },
                         log: { [unowned self] in self.logs.append($0) })
        }

        /// A new helper process, up to and with its cold start.
        func start(owner: uid_t = getuid()) {
            let store = file(owner: owner)
            checkDue = nil
            core = LidHelperCore(
                apply: { [unowned self] on in
                    if self.writeWorks { self.system = on }
                    return self.writeWorks
                },
                read: { [unowned self] in self.system },
                now: { [unowned self] in self.zero + .seconds(self.seconds) },
                onMains: { [unowned self] in self.mains },
                graceTimer: { [unowned self] s in self.checkDue = s.map { self.seconds + $0 } },
                storedGrace: store.load, storeGrace: store.keep,
                onIdle: {})
            core?.reclaimAtStartup()
        }

        /// The process is gone, whatever it was doing: value and file stay.
        func kill() { core = nil; checkDue = nil }

        func pass(_ s: Int) {
            let end = seconds + s
            while let due = checkDue, due <= end {
                seconds = due
                checkDue = nil
                _ = core?.graceCheck()
            }
            seconds = end
        }

        /// Dies `every` seconds after each start and is back at once. Seconds until the value is 0; nil: still 1
        /// after `limit`.
        func crashLoop(every: Int, limit: Int) -> Int? {
            let began = seconds
            while seconds - began < limit {
                start()
                for _ in 0..<every {
                    if system == false { return seconds - began }
                    pass(1)
                }
                kill()
            }
            return nil
        }

        var fileExists: Bool { (try? FileManager.default.attributesOfItem(atPath: path)) != nil }
        func put(_ text: String) {
            XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data(text.utf8),
                                                         attributes: [.posixPermissions: 0o600]))
        }
    }

    private let client = NSObject()
    private var a: ObjectIdentifier { ObjectIdentifier(client) }
    private let fourHours = LidHelperCore.graceMainsSeconds

    private func claim(_ m: Mac) {
        m.core?.connectionOpened(a)
        XCTAssertEqual(m.core?.setOverride(true), true)
    }

    // MARK: - The five of a lifecycle

    func testAStopDuringAStartLeavesNoHalfFileThatCounts() {
        let m = Mac(tempDir())
        // Killed while the line was written: only the second name is there, cut short.
        XCTAssertTrue(FileManager.default.createFile(atPath: m.path + ".new", contents: Data("lid-gr".utf8)))
        XCTAssertEqual(m.file().load(), .missing)
        m.start()
        XCTAssertEqual(m.file().load(), .began(secondsAgo: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: m.path + ".new"))
        XCTAssertEqual(m.system, true)
    }

    func testOnBatteryAllCrashesTogetherShareOneGrace() {
        for every in [1, 7, 50, 119] {
            let m = Mac(tempDir())
            XCTAssertEqual(m.crashLoop(every: every, limit: 3600), 120, "a crash every \(every) s")
            XCTAssertFalse(m.fileExists)
        }
    }

    func testOnMainsEveryStartHasTheWholeGrace() {
        let m = Mac(tempDir(), mains: true)
        XCTAssertNil(m.crashLoop(every: 3600, limit: 3 * fourHours))
        m.start()
        m.pass(100)
        m.kill()
        m.start()
        XCTAssertEqual(m.file().load(), .began(secondsAgo: 0), "a start on mains counts from itself")
        m.kill()
        m.start()
        m.pass(fourHours - 1)
        XCTAssertEqual(m.system, true)
        m.pass(1)
        XCTAssertEqual(m.system, false)
        XCTAssertFalse(m.fileExists)
    }

    func testAFileThatCannotBeWrittenLeavesTheGraceAsBeforeAndSaysSoOnce() {
        let m = Mac(tempDir().appendingPathComponent("no-such-folder"), mains: true)
        m.start()
        m.pass(600)     // five more writes
        XCTAssertEqual(m.logs.count, 1)
        XCTAssertEqual(m.system, true)
        m.mains = false
        m.pass(120)
        XCTAssertEqual(m.system, false)
    }

    func testAClientGoneForGoodAfterACrashGivesOneGrace() {
        let m = Mac(tempDir())
        m.start()
        claim(m)
        XCTAssertFalse(m.fileExists)
        m.pass(5000)
        m.kill()
        XCTAssertEqual(m.crashLoop(every: 11, limit: 3600), 120)
    }

    func testAFileThatIsNotOursIsNotRead() throws {
        let m = Mac(tempDir())
        m.start()
        XCTAssertEqual(m.file().load(), .began(secondsAgo: 0))
        XCTAssertEqual(m.file(owner: getuid() + 1).load(), .unreadable)
        for mode in [0o620, 0o602] {
            XCTAssertEqual(chmod(m.path, mode_t(mode)), 0)
            XCTAssertEqual(m.file().load(), .unreadable)
        }
        XCTAssertEqual(chmod(m.path, 0o600), 0)
        XCTAssertEqual(link(m.path, m.path + "-second"), 0)
        XCTAssertEqual(m.file().load(), .unreadable, "a second name for the same file")
    }

    // MARK: - An update is not a crash

    /// The order seen on a real Mac: the old helper goes, three registrations fail, the fourth starts the new one
    /// about 1.3 s later, then the app claims.
    func testAnUpdateKeepsTheValueOnBatteryAndMains() {
        for mains in [false, true] {
            for appGone in [0, 60, 118] {
                let m = Mac(tempDir(), mains: mains)
                m.start()
                claim(m)
                _ = m.core?.connectionClosed(a)     // the old app quits
                m.pass(appGone)
                m.kill()                            // the new app unregisters the old helper
                m.binary = "helper-2"
                m.pass(2)
                m.start()
                XCTAssertEqual(m.system, true)
                m.pass(5)
                claim(m)
                m.pass(2 * fourHours)
                XCTAssertEqual(m.system, true, "mains \(mains), \(appGone) s")
                XCTAssertFalse(m.fileExists)
            }
        }
    }

    func testAHelperThatComesBackLateFromAnUpdateStillWaitsForItsClient() {
        for mains in [false, true] {
            let m = Mac(tempDir(), mains: mains)
            m.start()
            m.pass(10)
            m.kill()
            m.binary = "helper-2"
            m.pass(51 * 60)
            m.start()
            m.pass(119)
            XCTAssertEqual(m.system, true, "mains \(mains)")
            claim(m)
            m.pass(fourHours)
            XCTAssertEqual(m.system, true)
        }
    }

    func testUpdatesAndAppRestartsCloseTogetherEachHaveTheirOwnTime() {
        let m = Mac(tempDir())
        m.start()
        for round in 1...5 {
            claim(m)
            m.pass(3)
            _ = m.core?.connectionClosed(a)
            m.pass(100)
            XCTAssertEqual(m.system, true, "app restart \(round)")
            claim(m)
            _ = m.core?.connectionClosed(a)
            m.pass(100)
            m.kill()
            m.binary = "update-\(round)"
            m.start()
            m.pass(100)
            XCTAssertEqual(m.system, true, "update \(round)")
        }
    }

    func testAnUpdateAfterAnEndedGraceBeginsAnew() {
        let m = Mac(tempDir())
        m.start()
        m.pass(120)
        XCTAssertEqual(m.system, false)
        XCTAssertFalse(m.fileExists)
        m.kill()
        m.pass(300)
        m.system = true
        m.start()
        m.pass(119)
        XCTAssertEqual(m.system, true)
    }

    // MARK: - Every end removes it

    func testAClaimAfterTheEndHolds() {
        let m = Mac(tempDir())
        _ = m.crashLoop(every: 30, limit: 3600)
        XCTAssertEqual(m.system, false)
        claim(m)
        XCTAssertEqual(m.system, true)
        m.pass(5000)
        XCTAssertEqual(m.system, true)
        m.kill()
        m.start()
        m.pass(119)
        XCTAssertEqual(m.system, true, "the old grace does not count against this client")
        claim(m)
        m.pass(5000)
        XCTAssertEqual(m.system, true)
    }

    func testClaimOffAndSleepNowRemoveTheFile() {
        let ends: [(LidHelperCore) -> Void] = [{ _ = $0.setOverride(true) }, { _ = $0.setOverride(false) }, { $0.releaseAll() }]
        for end in ends {
            let m = Mac(tempDir())
            m.start()
            m.pass(100)
            m.kill()
            m.start()
            XCTAssertTrue(m.fileExists)
            if let core = m.core { end(core) }
            XCTAssertFalse(m.fileExists)
            XCTAssertNil(m.checkDue)
        }
    }

    func testAClaimForgetsTheTimeBeforeItHolds() {
        var steps: [String] = []
        let core = LidHelperCore(apply: { _ in steps.append("apply"); return true }, read: { nil },
                                 storeGrace: { steps.append($0 ? "store" : "forget") }, onIdle: {})
        core.setOverride(true)
        XCTAssertEqual(steps, ["forget", "apply"])
    }

    func testAnEndThatFailsKeepsTheTimeForTheNextStart() {
        let m = Mac(tempDir())
        m.start()
        m.writeWorks = false
        m.pass(120)
        XCTAssertTrue(m.fileExists)
        m.kill()
        m.start()
        XCTAssertEqual(m.system, true)
        XCTAssertNotNil(m.checkDue, "tried again")
        m.writeWorks = true
        m.pass(120)
        XCTAssertEqual(m.system, false)
        XCTAssertFalse(m.fileExists)
    }

    func testALeftoverFileWithTheValueAtZeroIsRemoved() {
        for value in [false, nil] as [Bool?] {
            let m = Mac(tempDir())
            m.start()
            m.kill()                // killed between its 0 and its own removal
            m.system = value
            m.start()
            XCTAssertEqual(m.system, false)
            XCTAssertFalse(m.fileExists)
            XCTAssertNil(m.checkDue)
        }
    }

    // MARK: - Mains to battery

    func testMainsToBatteryGivesOneBatteryGraceOverAllRestarts() {
        for every in [1, 50, 119] {
            let m = Mac(tempDir(), mains: true)
            m.start()
            m.pass(3600)
            m.mains = false
            m.pass(every)           // unplugged, not yet seen, then the first crash
            m.kill()
            let more = m.crashLoop(every: every, limit: 3600) ?? .max
            XCTAssertEqual(more, 120 - every, "a crash every \(every) s")
        }
    }

    func testBatteryToMainsInItGoesOnForFourHours() {
        let m = Mac(tempDir())
        m.start()
        m.pass(100)
        m.kill()
        m.mains = true
        m.start()
        m.pass(fourHours - 1)
        XCTAssertEqual(m.system, true)
        m.pass(1)
        XCTAssertEqual(m.system, false)
    }

    // MARK: - A file that says nothing usable

    /// Each puts something at the path that no helper wrote.
    private let bad: [(String, (Mac) -> Void)] = [
        ("future", { $0.put("lid-grace-1 \(UInt64($0.seconds + 1) * 1_000_000_000) helper-1\n") }),
        ("old", { $0.put("lid-grace-1 5 helper-1\n") }),
        ("too big a number", { $0.put("lid-grace-1 99999999999999999999999 helper-1\n") }),
        ("garbage", { $0.put("hello\n") }),
        ("cut short", { $0.put("lid-grace-1 1000000000000 helper-1") }),
        ("too long", { $0.put(String(repeating: "x", count: 5000) + "\n") }),
        ("empty", { $0.put("") }),
        ("a folder", { XCTAssertEqual(mkdir($0.path, 0o700), 0) }),
        ("a pipe", { XCTAssertEqual(mkfifo($0.path, 0o600), 0) }),
        ("a link", { m in
            let target = m.path + "-target"
            XCTAssertTrue(FileManager.default.createFile(atPath: target, contents: Data("lid-grace-1 1000000000000 helper-1\n".utf8)))
            XCTAssertEqual(symlink(target, m.path), 0)
        }),
    ]

    func testABadFileEndsTheGraceOnBatteryAndAClaimStillWorks() {
        for (name, put) in bad {
            let m = Mac(tempDir())
            put(m)
            m.start()
            XCTAssertEqual(m.system, false, name)
            XCTAssertFalse(m.fileExists, name)
            claim(m)
            m.pass(5000)
            XCTAssertEqual(m.system, true, name)
            XCTAssertEqual(m.logs, [], name)
        }
    }

    func testABadFileOnMainsIsReplacedAndTheGraceIsWhole() {
        for (name, put) in bad {
            let m = Mac(tempDir(), mains: true)
            put(m)
            m.start()
            XCTAssertEqual(m.file().load(), .began(secondsAgo: 0), name)
            m.pass(fourHours - 1)
            XCTAssertEqual(m.system, true, name)
            XCTAssertEqual(m.logs, [], name)
        }
    }

    func testALinkIsNeverWrittenThrough() throws {
        let m = Mac(tempDir(), mains: true)
        let target = m.path + "-target"
        for name in [m.path, m.path + ".new"] {
            XCTAssertTrue(FileManager.default.createFile(atPath: target, contents: Data("keep".utf8)))
            XCTAssertEqual(symlink(target, name), 0)
            m.start()
            XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "keep")
            m.core?.releaseAll()
            m.system = true
            XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "keep")
        }
    }

    // MARK: - The binary's name

    func testAReplacedBinaryHasAnotherNameAndTheSameOneKeepsIts() throws {
        let url = tempDir().appendingPathComponent("helper")
        try Data("one".utf8).write(to: url)
        let first = LidGraceFile.binaryName(at: url.path)
        XCTAssertEqual(LidGraceFile.binaryName(at: url.path), first)
        try Data("one".utf8).write(to: url, options: .atomic)
        XCTAssertNotEqual(LidGraceFile.binaryName(at: url.path), first)
        XCTAssertFalse(first.contains(" "))
        XCTAssertEqual(LidGraceFile.binaryName(at: url.path + "-gone"), "unknown")
        XCTAssertNotEqual(LidGraceFile.thisBinaryName(), "unknown")
    }
}
