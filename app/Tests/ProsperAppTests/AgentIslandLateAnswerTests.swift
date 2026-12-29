import XCTest
@testable import ProsperApp
import ProsperEngineKernel
@testable import ProsperDCH

/// #3279: a dch shim (or dch) that gave no answer answers later: the island controller sends the values the failure
/// skipped and reads the history once, with no restart. The handshake is the probe seam; the shim that then gets
/// `config-set` and `history` is a /bin/sh script in a tempDir() that writes its argv down. No dch runs.
final class AgentIslandLateAnswerTests: XCTestCase {
    /// What the shim's `info` gives now; nil: no answer.
    private final class Now: @unchecked Sendable {
        private let lock = NSLock()
        private var info: BackendInfo?
        init(_ info: BackendInfo?) { self.info = info }
        var value: BackendInfo? { get { lock.withLock { info } } set { lock.withLock { info = newValue } } }
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var value: Int { lock.withLock { n } }
        func add() { lock.withLock { n += 1 } }
    }

    private static let good = SessionBackendTests.info(["history", "config-set"], keys: ["auto_allow", "sidekick_pattern"])
    private static let sync = ["config-set auto_allow -- true", "config-set sidekick_pattern -- -qa"]

    override func setUp() {
        super.setUp()
        let ttl = DchCommand.probeTimeoutTTL
        addTeardownBlock { DchCommand.probeTimeoutTTL = ttl; SessionBackends.resetCache() }
        DchCommand.probeTimeoutTTL = 0   // a kept failure is past its time at once
        let keys = ["agentIslandSidekickTabs", "agentIslandSidekickPattern", "agentIslandSidekickPatternUpdated",
                    "agentIslandSessionGroups", "agentIslandSessionGroupsUpdated", "agentIslandDchGroupsAdoptChecked"]
        let saved = keys.map { Preferences.defaults.object(forKey: $0) }
        addTeardownBlock {
            for (k, v) in zip(keys, saved) {
                if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
            }
        }
        Preferences.defaults.removeObject(forKey: "agentIslandSessionGroups")
        Preferences.agentIslandSidekickTabs = true
        Preferences.agentIslandSidekickPattern = "-qa"
    }

    /// The shim script; each call it gets is a line of `<dir>/calls`.
    private func shim() -> String {
        let dir = tempDir(), path = dir.appendingPathComponent("shim").path
        let text = "#!/bin/sh\necho \"$*\" >> '\(dir.path)/calls'\ncase \"$1\" in history) echo '[]' ;; *) echo '{}' ;; esac\n"
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o755]))
        return path
    }

    private func calls(_ path: String) -> [String] {
        let file = (path as NSString).deletingLastPathComponent + "/calls"
        return ((try? String(contentsOfFile: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func setMtime(_ path: String, _ t: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: t)], ofItemAtPath: path)
    }

    /// A caller that asks the shim off main, as the list poll does.
    private func ask(_ path: String, _ now: Now) {
        let done = expectation(description: "asked")
        DispatchQueue.global().async {
            _ = SessionBackends.backend(at: path, probe: { _ in now.value })
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
    }

    /// A built island with no panel, no sessions and no dch; its shim is `path`, asked through the probe seam.
    @MainActor private func island(_ path: String, _ now: Now) -> AgentIslandController {
        let c = AgentIslandController(), g = AgentWindowD1Tests.geometry
        let dir = (path as NSString).deletingLastPathComponent
        c.showsPanel = false
        c.touchFonts = {}
        c.center = NotificationCenter()
        c.monitorClicks = { _ in nil }
        c.currentGeometry = { g }
        c.pollEvery = 3600
        c.makePoller = { Self.emptyPoller(dir) }
        c.historyDirs = { [dir] }
        c.controlDch = { nil }
        c.readHistory = { _, _ in [] }
        c.after = { _, _ in }
        c.autoAllowOn = { true }
        c.dchConfigPath = { dir + "/config" }
        c.actionShim = { SessionBackends.backend(at: path, probe: { _ in now.value }) as? DchShimBackend }
        c.extLive = true
        c.reload()
        return c
    }

    nonisolated private static func emptyPoller(_ dir: String) -> AgentIslandPoller {
        AgentIslandPoller(dirs: { [dir] }, list: { _, _ in [] })
    }

    @MainActor private func off(_ c: AgentIslandController) {
        c.extLive = false
        c.reload()
    }

    /// Runs the queue and main until `done`, then a little on, so a run too many shows.
    @MainActor private func settle(_ c: AgentIslandController, until done: () -> Bool = { true }) {
        let end = Date().addingTimeInterval(20)
        while !done(), Date() < end { turn(c) }
        for _ in 0..<5 { turn(c) }
    }

    @MainActor private func turn(_ c: AgentIslandController) {
        c.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    @MainActor func testALateAnswerSendsWhatWasSkippedAndReadsTheHistoryOnce() {
        let path = shim(), now = Now(nil), c = island(path, now)
        defer { off(c) }
        settle(c) { c.store?.shim != nil }
        XCTAssertEqual(calls(path), [], "no answer: nothing can be sent or read")
        XCTAssertEqual(c.store?.shim?.offers("history"), false)
        now.value = Self.good
        ask(path, now)
        settle(c) { calls(path).count >= 3 }
        XCTAssertEqual(calls(path), Self.sync + ["history"])
        XCTAssertEqual(c.store?.shim?.offers("history"), true, "the row menus' shim is the one that answered")
        ask(path, now)
        settle(c)
        XCTAssertEqual(calls(path).count, 3, "an answer after an answer runs nothing")
    }

    @MainActor func testAnAnswerAtTheStartRunsNothingMore() {
        let path = shim(), now = Now(Self.good), c = island(path, now)
        defer { off(c) }
        settle(c) { calls(path).count >= 3 }
        ask(path, now)
        settle(c)
        XCTAssertEqual(calls(path).sorted(), Self.sync + ["history"], "the build's own sync and read only")
    }

    @MainActor func testAFailureAfterAFailureRunsNothing() {
        let path = shim(), now = Now(nil), c = island(path, now), syncs = Count()
        defer { off(c) }
        settle(c) { c.store?.shim != nil }
        c.engineOwner = { if $0 == .dchConfig { syncs.add() }; return true }   // syncDchConfig's first question
        for _ in 0..<3 { ask(path, now) }
        settle(c)
        XCTAssertEqual(syncs.value, 0)
        XCTAssertEqual(calls(path), [])
    }

    /// Both probes are out at the same time and both come back with the answer.
    @MainActor func testTwoCallersAtOnceCauseOneRun() {
        let path = shim(), now = Now(nil), c = island(path, now)
        defer { off(c) }
        settle(c) { c.store?.shim != nil }
        now.value = Self.good
        let done = expectation(description: "both asked"), inside = Count()
        done.expectedFulfillmentCount = 2
        for _ in 0..<2 {
            DispatchQueue.global().async {
                _ = SessionBackends.backend(at: path, probe: { _ in
                    inside.add()
                    let end = Date().addingTimeInterval(10)
                    while inside.value < 2, Date() < end { Thread.sleep(forTimeInterval: 0.002) }
                    return now.value
                })
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 20)
        XCTAssertEqual(inside.value, 2, "both asked")
        settle(c) { calls(path).count >= 3 }
        XCTAssertEqual(calls(path), Self.sync + ["history"])
    }

    /// The settle of a change made during the failure is still waiting when the answer comes: the late run sends the
    /// newest value and the settle sends nothing more.
    @MainActor func testASettingChangedDuringTheFailureGoesOutOnceWithTheNewestValue() {
        let path = shim(), now = Now(nil), c = island(path, now)
        defer { off(c) }
        settle(c) { c.store?.shim != nil }
        var timers: [@MainActor @Sendable () -> Void] = []
        c.after = { _, fire in timers.append(fire) }
        for p in ["-old", "-new"] {
            Preferences.agentIslandSidekickPattern = p
            c.rowDetailsChanged()
        }
        XCTAssertEqual(timers.count, 2)
        now.value = Self.good
        ask(path, now)
        settle(c) { calls(path).count >= 3 }
        for t in timers { t() }
        settle(c)
        XCTAssertEqual(calls(path), ["config-set auto_allow -- true", "config-set sidekick_pattern -- -new", "history"])
    }

    /// Answers that come while a run's work is still on the queue make one more run after it, not one each beside it.
    @MainActor func testNoRunStartsWhileOneGoesAndLaterAnswersShareOne() throws {
        let path = shim(), now = Now(nil), c = island(path, now), syncs = Count(), gate = DispatchSemaphore(value: 0)
        defer { off(c) }
        settle(c) { c.store?.shim != nil }
        c.engineOwner = { if $0 == .dchConfig { syncs.add() }; return true }
        c.queue.async { _ = gate.wait(timeout: .now() + 20) }
        for t in 1...3 {   // back and forth; a new mtime, since an answer stays for its own
            try setMtime(path, Double(t) * 1_000)
            now.value = nil
            ask(path, now)
            now.value = Self.good
            ask(path, now)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(syncs.value, 1, "the first run still goes")
        gate.signal()
        settle(c) { calls(path).count >= 6 }
        XCTAssertEqual(syncs.value, 2)
        XCTAssertEqual(calls(path), Self.sync + ["history"] + Self.sync + ["history"])
        try setMtime(path, 9_000)
        now.value = nil
        ask(path, now)
        now.value = Self.good
        ask(path, now)
        settle(c) { calls(path).count >= 9 }
        XCTAssertEqual(syncs.value, 3, "a later answer after a failure has a run of its own")
    }

    @MainActor func testAnIslandTurnedOffOrGoneRunsNothing() {
        let path = shim(), now = Now(nil)
        var c: AgentIslandController? = island(path, now)
        if let c { settle(c) { c.store?.shim != nil } }
        let syncs = Count()
        c?.engineOwner = { if $0 == .dchConfig { syncs.add() }; return true }
        if let c { off(c) }
        now.value = Self.good
        ask(path, now)
        if let c { settle(c) }
        XCTAssertEqual(syncs.value, 0, "turned off")
        weak let gone = c
        c = nil
        let end = Date().addingTimeInterval(10)
        while gone != nil, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(gone == nil, "the listener does not keep the controller")
        SessionBackends.resetCache()
        now.value = nil
        ask(path, now)
        now.value = Self.good
        ask(path, now)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(calls(path), [])
    }

    /// The same for dch itself (#3276's kept failure): whoever asks its version next, its config is written and the
    /// history read once. A fake dch: a script whose interpreter is missing at first.
    @MainActor func testALateAnswerOfDchWritesItsConfigAndReadsTheHistoryOnce() throws {
        let timeout = DchCommand.islandTimeout
        DchCommand.islandTimeout = 30
        addTeardownBlock { DchCommand.islandTimeout = timeout }
        let dch = tempDir().appendingPathComponent("dch").path
        func install(_ text: String) throws {
            try text.write(toFile: dch, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755, .modificationDate: Date(timeIntervalSince1970: 5_000)],
                                                  ofItemAtPath: dch)
        }
        try install("#!\(dch)-no-such-interpreter\n")
        let path = shim(), config = (path as NSString).deletingLastPathComponent + "/config", reads = Count()
        let c = island(path, Now(nil))
        defer { off(c) }
        settle(c) { c.store?.shim != nil }
        c.actionShim = { nil }
        c.controlDch = { DchCommand.probedVersion(dch).map { DchCommand.Binary(path: dch, version: $0) } }
        c.readHistory = { _, _ in reads.add(); return [] }
        c.runDch = { _, args, _ in args == ["--build"] ? Data("full\n".utf8) : nil }
        c.syncDchConfig()
        c.refreshHistory()
        settle(c)
        XCTAssertFalse(FileManager.default.fileExists(atPath: config), "no version: nothing is written")
        XCTAssertEqual(reads.value, 0)
        try install("#!/bin/sh\necho 'dch 1.71.0'\n")
        for _ in 0..<2 {
            let done = expectation(description: "asked")
            DispatchQueue.global().async { _ = DchCommand.probedVersion(dch); done.fulfill() }
            wait(for: [done], timeout: 40)
        }
        settle(c) { reads.value >= 1 }
        XCTAssertEqual(try String(contentsOfFile: config, encoding: .utf8), "auto_allow = true\nsidekick_pattern = -qa\n")
        XCTAssertEqual(reads.value, 1)
        XCTAssertEqual(c.store?.controlDch?.version, [1, 71, 0])
    }
}
