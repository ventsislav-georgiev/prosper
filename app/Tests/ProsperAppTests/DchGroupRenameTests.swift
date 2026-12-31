import Foundation
@testable import ProsperEngineKernel
import ProsperControl
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3312: a renamed session group keeps the sessions placed in it by hand: `dch --group-rename` runs once per rename, before
/// Prosper's own write of the config. No real dch: `FakeDch` follows the verb's contract on the row's own config file and
/// on by-hand choices kept in memory. The defaults are the XCTest store's, put back after each row.
final class DchGroupRenameTests: XCTestCase {
    /// `dch --group-rename` as its contract says: the config's lines, then the files of its socket dir.
    final class FakeDch: @unchecked Sendable {
        struct Call: Equatable { let args: [String], dir: String, live: Bool, config: String }
        let lock = NSLock()
        let live: String
        var calls: [Call] = []
        /// Socket dir -> session or record -> the group in its `.group` file.
        var placed: [String: [String: String]]
        /// "<old>" -> what that call prints instead of renaming (nil: it timed out).
        var says: [String: String?] = [:]
        /// #3360: how one call goes wrong: refused; its config rewritten and no session moved; done, or not, with no answer.
        enum Fault { case refuses, half, lost, silent }
        var fault: ((_ old: String, _ dir: String) -> Fault?)?
        /// Runs inside every call, before anything is changed.
        var during: (@Sendable () -> Void)?

        init(_ live: String, _ placed: [String: [String: String]] = [:]) { (self.live, self.placed) = (live, placed) }

        /// The argvs of the rename calls, in order, "<old> <new>" (each argv is exactly the verb, two names, --json).
        var renames: [String] { lock.withLock { calls }.map { $0.args.count == 4 ? "\($0.args[1])>\($0.args[2])" : "\($0.args)" } }
        func groups(_ dir: String = DchCommand.defaultSocketDir) -> [String: String] { lock.withLock { placed[dir] ?? [:] } }

        func run(_ args: [String], _ env: [String: String]) -> Data? {
            guard args.first == "--group-rename" else {
                return args == ["--build"] ? Data("full\n".utf8) : args == ["--ls-json"] ? Data("[]".utf8) : nil
            }
            let path = env["DCH_CONFIG"] ?? "", dir = env["DCH_SOCKET_DIR"] ?? ""
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            lock.withLock { calls.append(Call(args: args, dir: dir, live: path == live, config: text)) }
            lock.withLock { during }?()
            guard args.count == 4, args[3] == "--json" else { return Data() }
            let old = args[1], new = args[2], key = SessionGroup.nameKey
            if let said = lock.withLock({ says[old] }) { return said.map { Data($0.utf8) } }
            func line(_ moved: Int, _ reason: String) -> Data {
                Data((#"{"old":"\#(old)","new":"\#(new)","moved":\#(moved),"result":"\#(reason.isEmpty ? "ok" : "failed")","reason":"\#(reason)"}"# + "\n").utf8)
            }
            let fault = lock.withLock { self.fault }?(old, dir)
            if fault == .refuses { return line(0, "io_error") }
            if fault == .silent { return nil }
            func name(_ value: String) -> String { String(value.prefix { $0 != "=" }).trimmingCharacters(in: .whitespaces) }
            let names = DchConfigWriter.fileGroupValues(path: path).map(name)
            guard names.contains(where: { key($0) == key(old) }) else { return line(0, "no_group") }
            guard key(old) == key(new) || !names.contains(where: { key($0) == key(new) }) else { return line(0, "exists") }
            let rewritten = text.components(separatedBy: "\n").map { l -> String in
                for k in ["group = ", "group_color = "] where l.hasPrefix(k) && key(name(String(l.dropFirst(k.count)))) == key(old) {
                    return k + new + " " + l.dropFirst(k.count).drop { $0 != "=" }
                }
                return l
            }.joined(separator: "\n")
            try? rewritten.write(toFile: path, atomically: true, encoding: .utf8)
            if fault == .half { return line(0, "io_error") }
            return lock.withLock {
                let hit = (placed[dir] ?? [:]).filter { key($0.value) == key(old) }.keys
                for s in hit { placed[dir]?[s] = new }
                return fault == .lost ? nil : line(hit.count, "")
            }
        }
    }

    private static let keys = ["agentIslandSidekickTabs", "agentIslandSessionGroups", "agentIslandSessionGroupsUpdated",
                               "agentIslandSidekickPattern", "agentIslandSidekickPatternUpdated", "agentIslandDchGroupsAdoptChecked",
                               "agentIslandSessionGroupAutoColors", "agentIslandDchGroupNames", "agentIslandDchGroupTried"]
    private static let home = DchCommand.defaultSocketDir

    override func setUp() {
        super.setUp()
        XCTAssertTrue(Preferences.defaults is XCTestDefaults, "the scratch in-memory suite, never the app's")
        let saved = Self.keys.map { Preferences.defaults.object(forKey: $0) }
        addTeardownBlock {
            for (k, v) in zip(Self.keys, saved) {
                if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
            }
        }
        Self.keys.forEach(Preferences.defaults.removeObject(forKey:))
        Preferences.agentIslandSidekickTabs = true
    }

    private static func g(_ id: String, _ name: String, _ pattern: String = "") -> SessionGroup {
        SessionGroup(id: id, name: name, pattern: pattern)
    }

    private func save(_ list: SessionGroup...) { Preferences.editSessionGroups(list) }
    private var names: [String: String] { Preferences.agentIslandDchGroupNames }

    private func file(_ label: String = "groupRename") -> String { tempDir(label).appendingPathComponent("config").path }
    private func groupLines(_ dch: FakeDch) -> [String] { DchConfigWriter.fileGroupValues(path: dch.live) }

    /// A panel-less controller on the row's config file; the settle timer never fires (`after`), rows call syncDchConfig.
    @MainActor private func controller(_ dch: FakeDch, version: [Int]? = [1, 196, 0], on: Bool = false,
                                       dirs: [String] = [home], sessions: [AgentSession] = []) -> AgentIslandController {
        let c = AgentIslandController()
        c.showsPanel = false
        c.store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        c.store?.sessions = sessions
        c.store?.sessionGroups = Preferences.agentIslandSessionGroups
        c.autoAllowOn = { on }
        c.after = { _, _ in }
        c.dchConfigPath = { dch.live }
        c.controlDch = { version.map { DchCommand.Binary(path: "/Users/example/bin/dch", version: $0) } }
        c.seedDirs = { dirs }
        c.runDch = { _, args, env in dch.run(args, env) }
        return c
    }

    @MainActor private func drain(_ c: AgentIslandController) {
        for _ in 0..<2 {
            c.queue.sync {}
            let hopped = expectation(description: "main hops")
            DispatchQueue.main.async { hopped.fulfill() }
            wait(for: [hopped], timeout: 5)
        }
    }

    @MainActor private func sync(_ c: AgentIslandController) {
        c.syncDchConfig()
        drain(c)
    }

    /// The start of most rows: `list` stored and in the config, nothing renamed yet.
    @MainActor private func started(_ list: SessionGroup..., placed: [String: String], version: [Int]? = [1, 196, 0], on: Bool = false)
        -> (AgentIslandController, FakeDch) {
        Preferences.editSessionGroups(list)
        let dch = FakeDch(file(), [Self.home: placed]), c = controller(dch, version: version, on: on)
        sync(c)
        XCTAssertEqual(dch.renames, [], "a first run with nothing remembered renames nothing")
        return (c, dch)
    }

    // MARK: - The four ways

    /// The sidebar's Rename…, Settings, ctl and a phone's 0x2f: each one call, exact argv, while the config still has the
    /// old name; then the write, the by-hand session along.
    @MainActor func testEachWayToRenameRunsTheVerbOnceBeforeTheWrite() throws {
        let rig = AgentWindowSidebarMenuTests(), shared = AgentIslandController.shared
        let seams = (shared.dchConfigPath, shared.controlDch, shared.runDch, shared.autoAllowOn, shared.after, shared.seedDirs, shared.store)
        defer { (shared.dchConfigPath, shared.controlDch, shared.runDch, shared.autoAllowOn, shared.after, shared.seedDirs, shared.store) = seams }
        for way in ["sidebar", "settings", "ctl", "phone"] {
            Self.keys.forEach(Preferences.defaults.removeObject(forKey:))
            Preferences.agentIslandSidekickTabs = true
            let (c, dch) = started(Self.g("o1", "Ops"), Self.g("w1", "Work", "-w$"), placed: ["api": "Ops", "web": "Work"])
            c.after = { _, fire in fire() }
            (shared.dchConfigPath, shared.controlDch, shared.runDch, shared.autoAllowOn, shared.after, shared.seedDirs, shared.store) =
                (c.dchConfigPath, c.controlDch, c.runDch, c.autoAllowOn, c.after, c.seedDirs, nil)
            switch way {
            case "sidebar":
                let st = try XCTUnwrap(c.store), m = rig.model(st, c)
                defer { m.close() }
                m.beginGroupEdit(.rename, name: "Ops")
                m.answerGroupEdit(try XCTUnwrap(m.groupEdit), "Night")
            case "settings":
                var e = SessionGroupsEditor(Preferences.agentIslandSessionGroups)
                let i = try XCTUnwrap(e.rows.firstIndex { $0.id == "o1" })
                e.rows[i].name = "Night"
                SessionGroupsEditor.save(e)
            case "ctl":
                _ = try ControlSessionGroups.set(["groups": .array([
                    .object(["id": .string("o1"), "name": .string("Night"), "pattern": .string("")]),
                    .object(["id": .string("w1"), "name": .string("Work"), "pattern": .string("-w$")])])])
            default:
                let replied = expectation(description: "the phone's reply")
                DchGroupsOps().handle(Data(#"{"groups":[{"id":"o1","name":"Night","pattern":""},{"id":"w1","name":"Work","pattern":"-w$"}],"updated":4102444800000}"#.utf8)) { _ in replied.fulfill() }
                wait(for: [replied], timeout: 5)
            }
            drain(c); drain(shared)
            let calls = dch.lock.withLock { dch.calls }
            XCTAssertEqual(calls.map(\.args), [["--group-rename", "Ops", "Night", "--json"]], way)
            XCTAssertEqual(calls.first?.live, true, "\(way): the file Prosper writes")
            XCTAssertEqual(calls.first?.dir, Self.home, way)
            XCTAssertTrue(calls.first?.config.contains("group = Ops =\n") == true && calls.first?.config.contains("Night") == false,
                          "\(way): called before the config has the new name")
            XCTAssertEqual(groupLines(dch), ["Night =", "Work = -w$"], way)
            XCTAssertEqual(dch.groups(), ["api": "Night", "web": "Work"], "\(way): the by-hand session went along")
            XCTAssertEqual(names, ["o1": "Night", "w1": "Work"], way)
            sync(c)
            XCTAssertEqual(dch.renames.count, 1, "\(way): nothing changed since, no call")
        }
    }

    /// With Always allow on the config is written in the other branch: the same order.
    @MainActor func testWithAlwaysAllowOnTheRenameIsBeforeTheWriteToo() {
        let (c, dch) = started(Self.g("o1", "Ops"), placed: ["api": "Ops"], version: [1, 307, 0], on: true)
        save(Self.g("o1", "Night"))
        sync(c)
        XCTAssertEqual(dch.renames, ["Ops>Night"])
        XCTAssertEqual(dch.groups(), ["api": "Night"])
        XCTAssertEqual(groupLines(dch), ["Night ="])
        XCTAssertEqual(names, ["o1": "Night"])
    }

    // MARK: - Several renames in one sync

    @MainActor func testTwoRenamesInsideTheSettleTimeAreOneCall() {
        let (c, dch) = started(Self.g("o1", "A"), placed: ["api": "A"])
        save(Self.g("o1", "B"))
        c.rowDetailsChanged()   // its timer never fires here: the last one's does
        save(Self.g("o1", "C"))
        c.rowDetailsChanged()
        sync(c)
        XCTAssertEqual(dch.renames, ["A>C"])
        XCTAssertEqual(dch.groups(), ["api": "C"])
    }

    @MainActor func testAChainRunsFromItsFreeEnd() {
        let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B"), Self.g("3", "C"), placed: ["a": "A", "b": "B", "c": "C"])
        save(Self.g("1", "B"), Self.g("2", "C"), Self.g("3", "D"))
        sync(c)
        XCTAssertEqual(dch.renames, ["C>D", "B>C", "A>B"])
        XCTAssertEqual(dch.groups(), ["a": "B", "b": "C", "c": "D"])
    }

    @MainActor func testASwapGoesByANameNoGroupHas() {
        let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B"), placed: ["a": "A", "b": "b"])
        save(Self.g("1", "B"), Self.g("2", "A"))
        sync(c)
        let calls = dch.lock.withLock { dch.calls.map(\.args) }
        XCTAssertEqual(calls.count, 3)
        let spare = calls.first?.dropFirst(2).first ?? ""
        XCTAssertTrue(SessionGroup.validName(spare) && AgentIsland.passable(spare), "dch takes it: \(spare)")
        XCTAssertEqual(dch.renames, ["A>\(spare)", "B>A", "\(spare)>B"])
        XCTAssertEqual(dch.groups(), ["a": "B", "b": "A"])
        XCTAssertEqual(groupLines(dch), ["B =", "A ="], "no line of the spare name stays")
    }

    /// The plan alone: a spare name a group has is not used, a swap with a new case, two swaps, names equal in Swift but not
    /// in bytes, and a chain into a swap's way.
    func testThePlansOrder() {
        func plan(_ had: [String: String], _ now: SessionGroup..., spares: [String] = ["s1", "s2"]) -> [String] {
            var left = spares
            return DchGroupRename.plan(had, now, spare: { _, _ in left.isEmpty ? UUID().uuidString : left.removeFirst() }).map { "\($0.old)>\($0.new)" }
        }
        XCTAssertEqual(plan(["1": "A", "2": "B"], Self.g("1", "B"), Self.g("2", "A"), Self.g("3", "S1")), ["A>s2", "B>A", "s2>B"])
        XCTAssertEqual(plan(["1": "A", "2": "B"], Self.g("1", "b"), Self.g("2", "a")), ["A>s1", "B>a", "s1>b"])
        XCTAssertEqual(plan(["1": "A", "2": "B", "3": "C", "4": "D"], Self.g("1", "B"), Self.g("2", "A"), Self.g("3", "D"), Self.g("4", "C")),
                       ["A>s1", "B>A", "s1>B", "C>s2", "D>C", "s2>D"])
        XCTAssertEqual(plan(["1": "caf\u{e9}"], Self.g("1", "cafe\u{301}")).count, 1, "dch compares bytes")
        XCTAssertEqual(plan(["1": "A"], Self.g("1", "A"), Self.g("2", "B")), [])
        XCTAssertEqual(plan([:], Self.g("1", "A")), [])
    }

    @MainActor func testOnlyTheCaseIsOneCall() {
        let (c, dch) = started(Self.g("o1", "ops"), placed: ["api": "ops"])
        save(Self.g("o1", "Ops"))
        sync(c)
        XCTAssertEqual(dch.renames, ["ops>Ops"])
        XCTAssertEqual(dch.groups(), ["api": "Ops"])
    }

    // MARK: - No rename made up

    /// A deleted group whose name a new one takes; the tabs off and on; an adopted list; nothing changed.
    @MainActor func testNoRenameIsMadeUp() {
        let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B", "-b$"), placed: ["a": "A"])
        save(Self.g("9", "A"), Self.g("2", "B", "-bb$"))
        sync(c)
        XCTAssertEqual(names, ["9": "A", "2": "B"])
        Preferences.agentIslandSidekickTabs = false
        sync(c)
        XCTAssertEqual(groupLines(dch), [])
        XCTAssertEqual(names, [:], "off: the config has no group")
        Preferences.agentIslandSidekickTabs = true
        sync(c)
        XCTAssertEqual(groupLines(dch), ["A =", "B = -bb$"])
        sync(c)
        XCTAssertEqual(dch.renames, [])
    }

    @MainActor func testAnAdoptedListRenamesNothing() {
        let dch = FakeDch(file())
        XCTAssertTrue(FileManager.default.createFile(atPath: dch.live, contents: Data("group = Rev = -rev$\n".utf8)))
        Preferences.agentIslandDchGroupNames = [SessionGroup.sidekicksID: "Old"]   // from a list that is stored no more
        let c = controller(dch)
        sync(c)
        XCTAssertEqual(Preferences.agentIslandSessionGroups.map(\.name), ["Rev"], "adopted")
        sync(c)
        XCTAssertEqual(dch.renames, [])
        XCTAssertEqual(Array(names.values), ["Rev"])
    }

    /// A is deleted and B takes its name at once: A's line is in the way, so it goes aside first, and what was in A by hand
    /// is in no group, never in the new A.
    @MainActor func testARenameToADeletedGroupsName() {
        let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B"), placed: ["a": "A", "b": "B"])
        save(Self.g("2", "A"))
        sync(c)
        XCTAssertEqual(dch.renames.count, 2)
        XCTAssertEqual(dch.renames.last, "B>A")
        XCTAssertEqual(dch.groups()["b"], "A")
        XCTAssertNotEqual(dch.groups()["a"], "A")
        XCTAssertEqual(groupLines(dch), ["A ="])
    }

    // MARK: - dch refuses, or is not there

    /// Each failure: the other rename still runs, the config is written, the names are remembered (no second try), and one
    /// line without a name is logged.
    @MainActor func testAFailedRenameChangesNothingElse() {
        func failed(_ reason: String) -> String { #"{"old":"A","new":"X","moved":0,"result":"failed","reason":"\#(reason)"}"# + "\n" }
        let cases: [(String, String?, String)] = [
            ("no_group", failed("no_group"), "no_group"), ("exists", failed("exists"), "exists"), ("io_error", failed("io_error"), "io_error"),
            ("exit 2", "", "no_answer"), ("no answer", nil, "no_answer"), ("another word", failed("A is busy"), "other"),
        ]
        for (name, said, word) in cases {
            Preferences.agentIslandDchGroupNames = [:]
            let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B"), placed: ["a": "A", "b": "B"]), logged = Lines()
            c.groupRenamesFailed = { logged.add($0) }
            dch.lock.withLock { dch.says["A"] = .some(said) }
            save(Self.g("1", "X"), Self.g("2", "Y"))
            sync(c)
            XCTAssertEqual(dch.renames, ["A>X", "B>Y"], name)
            XCTAssertEqual(dch.groups(), ["a": "A", "b": "Y"], name)
            XCTAssertEqual(groupLines(dch), ["X =", "Y ="], "\(name): written as before")
            XCTAssertEqual(names, ["1": "X", "2": "Y"], name)
            XCTAssertEqual(logged.all, ["1 of 2 group rename(s) failed: \(word)"], name)
            sync(c)
            XCTAssertEqual(dch.renames.count, 2, "\(name): not tried again")
        }
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ s: String) { lock.withLock { lines.append(s) } }
        var all: [String] { lock.withLock { lines } }
    }

    /// A dch before 1.196.0: the write alone. No dch (missing, or its probe is held): nothing, and the rename runs at the
    /// first sync that finds one.
    @MainActor func testAnOlderDchAndNoDch() {
        let (old, dch) = started(Self.g("1", "A"), placed: ["a": "A"], version: [1, 195, 9])
        save(Self.g("1", "B"))
        sync(old)
        XCTAssertEqual(dch.renames, [])
        XCTAssertEqual(groupLines(dch), ["B ="])
        XCTAssertEqual(names, ["1": "B"])

        let (c, late) = started(Self.g("1", "B"), placed: ["a": "B"])
        save(Self.g("1", "C"))
        let found = c.controlDch
        c.controlDch = { nil }
        sync(c)
        XCTAssertEqual(late.renames, [])
        XCTAssertEqual(names, ["1": "B"], "still to be told")
        c.controlDch = found
        sync(c)
        XCTAssertEqual(late.renames, ["B>C"])
        XCTAssertEqual(late.groups(), ["a": "C"])
    }

    @MainActor func testADchShimGetsNoRenameAndTheNamesStay() {
        let (c, dch) = started(Self.g("1", "A"), placed: ["a": "A"])
        let shim = DchShimBackend(path: "/Users/example/shim", handshake: SessionBackendTests.info([]))
        c.actionShim = { shim }
        save(Self.g("1", "B"))
        sync(c)
        XCTAssertEqual(dch.renames, [])
        XCTAssertEqual(groupLines(dch), ["A ="], "dch's file is not written")
        XCTAssertEqual(names, ["1": "A"])
        c.actionShim = { nil }
        sync(c)
        XCTAssertEqual(dch.renames, ["A>B"], "back on dch: its files still have the old name")
    }

    /// Not the session owner: nothing. The owner lost between the sync and its work: no call, dch's group lines and the
    /// names as they were; the next owner's sync renames.
    @MainActor func testOnlyTheOwnerRenames() {
        let (c, dch) = started(Self.g("1", "A"), placed: ["a": "A"])
        save(Self.g("1", "B"))
        c.engineOwner = { _ in false }
        sync(c)
        XCTAssertEqual(groupLines(dch), ["A ="])
        c.engineOwner = { _ in Thread.isMainThread }   // owner when asked on main, gone on the queue
        sync(c)
        XCTAssertEqual(dch.renames, [])
        XCTAssertEqual(groupLines(dch), ["A ="])
        XCTAssertEqual(names, ["1": "A"])
        c.engineOwner = { _ in true }
        sync(c)
        XCTAssertEqual(dch.renames, ["A>B"])
        XCTAssertEqual(dch.groups(), ["a": "B"])
    }

    // MARK: - Lifecycle

    /// Prosper quits inside the settle time: the next start's sync tells dch.
    @MainActor func testAQuitBetweenTheSaveAndTheWriteLosesNothing() {
        let (c, dch) = started(Self.g("1", "A"), placed: ["a": "A"])
        save(Self.g("1", "B"))
        c.rowDetailsChanged()   // its timer never fires
        XCTAssertEqual(dch.renames, [])
        sync(controller(dch))
        XCTAssertEqual(dch.renames, ["A>B"])
        XCTAssertEqual(dch.groups(), ["a": "B"])
    }

    /// The island is dropped while dch works: the config is still written and the names are stored.
    @MainActor func testTheIslandGoesWhileDchRenames() {
        let (c, dch) = started(Self.g("1", "A"), placed: ["a": "A"])
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        dch.lock.withLock { dch.during = { entered.signal(); _ = release.wait(timeout: .now() + 5) } }
        save(Self.g("1", "B"))
        c.syncDchConfig()
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        c.store = nil
        release.signal()
        drain(c)
        XCTAssertEqual(groupLines(dch), ["B ="])
        XCTAssertEqual(names, ["1": "B"])
    }

    /// A second rename and its sync while the first one's call runs: each step from the name the config then has.
    @MainActor func testASecondSyncWhileOneRuns() {
        let (c, dch) = started(Self.g("1", "A"), placed: ["a": "A"])
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        dch.lock.withLock { dch.during = { entered.signal(); _ = release.wait(timeout: .now() + 5) } }
        save(Self.g("1", "B"))
        c.syncDchConfig()
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        save(Self.g("1", "C"))
        c.syncDchConfig()
        release.signal(); release.signal()
        drain(c)
        XCTAssertEqual(dch.renames, ["A>B", "B>C"])
        XCTAssertEqual(dch.groups(), ["a": "C"])
        XCTAssertEqual(groupLines(dch), ["C ="])
    }

    // MARK: - A swap that fails half way (#3360)

    /// A and B change names; one step fails in one socket dir, in each way it can, two syncs long. The two groups' sessions are
    /// never under one name, a sync that tries again makes at most one call for each dir, and the first one whose calls work,
    /// after a restart, finishes the swap.
    @MainActor func testASwapThatFailsAtAnyStepIsFinishedLater() {
        let two = [Self.home, "/tmp/dch-test-two"], placed = ["a": "A", "b": "B"]
        for dirs in [[Self.home], two] {
            for step in 0..<3 {
                for bad in dirs {
                    for how in [FakeDch.Fault.refuses, .half, .lost, .silent] {
                        let name = "\(dirs.count) dir(s), step \(step), \(bad == Self.home ? "first" : "second"), \(how)"
                        Self.keys.forEach(Preferences.defaults.removeObject(forKey:))
                        Preferences.agentIslandSidekickTabs = true
                        save(Self.g("1", "A"), Self.g("2", "B"))
                        let dch = FakeDch(file(), Dictionary(uniqueKeysWithValues: dirs.map { ($0, placed) })), c = controller(dch, dirs: dirs)
                        sync(c)
                        dch.lock.withLock {
                            dch.fault = { old, dir in
                                dir == bad && (step == 2 ? DchGroupRename.isSpare(old) : old == ["A", "B"][step]) ? how : nil
                            }
                        }
                        save(Self.g("1", "B"), Self.g("2", "A"))
                        for turn in 0..<3 {
                            let before = dch.renames.count
                            if turn == 2 { dch.lock.withLock { dch.fault = nil } }
                            sync(turn == 0 ? c : controller(dch, dirs: dirs))
                            for d in dirs {
                                let g = dch.groups(d)
                                XCTAssertNotEqual(g["a"], g["b"], "\(name), sync \(turn): \(dch.renames)")
                            }
                            XCTAssertEqual(groupLines(dch), ["B =", "A ="], "\(name), sync \(turn)")
                            if turn == 1 { XCTAssertLessThanOrEqual(dch.renames.count - before, dirs.count, "\(name): \(dch.renames)") }
                        }
                        for d in dirs { XCTAssertEqual(dch.groups(d), ["a": "B", "b": "A"], "\(name): \(dch.renames)") }
                        XCTAssertEqual(names, ["1": "B", "2": "A"], name)
                        let calls = dch.renames.count
                        sync(c)
                        XCTAssertEqual(dch.renames.count, calls, "\(name): over")
                    }
                }
            }
        }
    }

    /// A dch that hangs: one call in each sync, two dirs or not; the person sees the wanted names.
    @MainActor func testAHangingDchIsWaitedForOnceInASync() {
        let two = [Self.home, "/tmp/dch-test-two"]
        save(Self.g("1", "A"), Self.g("2", "B"))
        let dch = FakeDch(file(), [two[0]: ["a": "A"], two[1]: ["b": "B"]]), c = controller(dch, dirs: two)
        sync(c)
        save(Self.g("1", "B"), Self.g("2", "A"))
        c.rowDetailsChanged()
        dch.lock.withLock { dch.fault = { old, _ in DchGroupRename.isSpare(old) ? .silent : nil } }
        sync(c)
        XCTAssertEqual(dch.renames.count, 5, "two steps in both dirs, then the one that hangs")
        XCTAssertTrue(names["1"].map(DchGroupRename.isSpare) == true && names["2"] == "A", "\(names)")
        XCTAssertEqual(c.store?.sessionGroups.map(\.name), ["B", "A"])
        XCTAssertTrue(c.feed.movedGroups.isEmpty)
        for n in 1...3 {
            sync(c)
            XCTAssertEqual(dch.renames.count, 5 + n)
        }
        XCTAssertEqual(groupLines(dch), ["B =", "A ="], "never the spare name")
        dch.lock.withLock { dch.fault = { _, _ in .silent } }
        save(Self.g("1", "B"), Self.g("2", "A"), Self.g("3", "C"))
        sync(c)
        XCTAssertEqual(dch.renames.count, 9, "a new group beside it is no rename")
    }

    /// Another group renamed while the swap still fails: not run after the failure, and not forgotten.
    @MainActor func testARenameBesideAFailingSwapWaitsForIt() {
        let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B"), Self.g("3", "D"), placed: ["a": "A", "b": "B", "d": "D"])
        dch.lock.withLock { dch.fault = { old, _ in DchGroupRename.isSpare(old) ? .refuses : nil } }
        save(Self.g("1", "B"), Self.g("2", "A"), Self.g("3", "D"))
        sync(c)
        save(Self.g("1", "B"), Self.g("2", "A"), Self.g("3", "E"))
        sync(c)
        XCTAssertEqual(dch.groups()["d"], "D")
        XCTAssertEqual(names["3"], "D")
        dch.lock.withLock { dch.fault = nil }
        sync(c)
        XCTAssertEqual(dch.groups(), ["a": "B", "b": "A", "d": "E"])
        XCTAssertEqual(names, ["1": "B", "2": "A", "3": "E"])
    }

    /// Nothing to rename: no call, and what is remembered stays as it is.
    @MainActor func testASyncWithNothingToRenameAsksNothing() {
        let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B"), placed: ["a": "A"])
        final class Writes: NSObject {
            var n = 0
            override func observeValue(forKeyPath: String?, of: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) { n += 1 }
        }
        let writes = Writes(), before = names
        Preferences.defaults.addObserver(writes, forKeyPath: "agentIslandDchGroupNames", options: [], context: nil)
        defer { Preferences.defaults.removeObserver(writes, forKeyPath: "agentIslandDchGroupNames") }
        sync(c)
        sync(c)
        XCTAssertEqual(dch.lock.withLock { dch.calls.count }, 0)
        XCTAssertEqual(writes.n, 0)
        XCTAssertEqual(names, before)
        Preferences.agentIslandDchGroupNames = ["zz": "control"]
        XCTAssertGreaterThan(writes.n, 0, "control: a write is seen")
    }

    func testTheSpareNameIsTheGroupsOwn() {
        XCTAssertEqual(DchGroupRename.spareName("1", 0), DchGroupRename.spareName("1", 0))
        XCTAssertEqual(Set([("1", 0), ("1", 1), ("2", 0)].map { DchGroupRename.spareName($0.0, $0.1) }).count, 3)
        for id in ["1", "", "gone x", "\u{e9}"] {
            let s = DchGroupRename.spareName(id, 0)
            XCTAssertTrue(DchGroupRename.isSpare(s) && SessionGroup.validName(s) && AgentIsland.passable(s), s)
        }
        for name in ["prosper-notes", "prosper-0123456G", "prosper-0123456", "prosper-012345678", "Prosper-01234567", ""] {
            XCTAssertFalse(DchGroupRename.isSpare(name), name)
        }
    }

    // MARK: - A swap that is cut short (#3384)

    private var places: DchGroupRename.Places { Preferences.agentIslandDchGroupPlaces }
    private static let faults: [FakeDch.Fault] = [.refuses, .half, .lost, .silent]

    /// 1 "A" and 2 "B" change names, and step `step` goes wrong as `how` in the socket dir `bad`. The fault is over afterwards.
    @MainActor private func halfSwapped(_ step: Int, _ how: FakeDch.Fault, dirs: [String] = [home], bad: String = home) -> (AgentIslandController, FakeDch) {
        Self.keys.forEach(Preferences.defaults.removeObject(forKey:))
        Preferences.agentIslandSidekickTabs = true
        save(Self.g("1", "A"), Self.g("2", "B"))
        let dch = FakeDch(file(), Dictionary(uniqueKeysWithValues: dirs.map { ($0, ["a": "A", "b": "B"]) })), c = controller(dch, dirs: dirs)
        sync(c)
        dch.lock.withLock {
            dch.fault = { old, dir in dir == bad && (step == 2 ? DchGroupRename.isSpare(old) : old == ["A", "B"][step]) ? how : nil }
        }
        save(Self.g("1", "B"), Self.g("2", "A"))
        sync(c)
        XCTAssertTrue(places.isOpen, "control: step \(step), \(how): half way")
        dch.lock.withLock { dch.fault = nil }
        return (c, dch)
    }

    private static let two = [home, "/tmp/dch-test-two"]

    /// Prosper ends before or right after any call of the swap (dch did it, nobody took the answer): the next start has what was
    /// stored by then, dch's config and the sessions as they stood, and its first sync ends the swap; the one after asks nothing.
    @MainActor func testASwapProsperEndsInIsFinishedAtTheNextStart() {
        struct Stood { let at: DchGroupRename.Places, config: String, placed: [String: [String: String]] }
        final class Moments: @unchecked Sendable { let lock = NSLock(); var all: [Stood] = [] }
        for dirs in [[Self.home], Self.two] {
            Self.keys.forEach(Preferences.defaults.removeObject(forKey:))
            Preferences.agentIslandSidekickTabs = true
            save(Self.g("1", "A"), Self.g("2", "B"))
            let dch = FakeDch(file(), Dictionary(uniqueKeysWithValues: dirs.map { ($0, ["a": "A", "b": "B"]) }))
            let c = controller(dch, dirs: dirs), moments = Moments(), run = c.runDch
            sync(c)
            c.runDch = { p, args, env in
                func note() {
                    let s = Stood(at: Preferences.agentIslandDchGroupPlaces, config: (try? String(contentsOfFile: dch.live, encoding: .utf8)) ?? "",
                                  placed: dch.lock.withLock { dch.placed })
                    moments.lock.withLock { moments.all.append(s) }
                }
                guard args.first == "--group-rename" else { return run(p, args, env) }
                note()
                let out = run(p, args, env)
                note()
                return out
            }
            save(Self.g("1", "B"), Self.g("2", "A"))
            sync(c)
            let all = moments.lock.withLock { moments.all }
            XCTAssertEqual(all.count, 6 * dirs.count, "before and after each of the three steps in each dir")
            for (i, m) in all.enumerated() {
                Preferences.agentIslandDchGroupPlaces = m.at
                XCTAssertTrue((try? m.config.write(toFile: dch.live, atomically: true, encoding: .utf8)) != nil)
                dch.lock.withLock { dch.placed = m.placed }
                let name = "\(dirs.count) dir(s), ended at \(i), \(m.at)", next = controller(dch, dirs: dirs)
                sync(next)
                for d in dirs { XCTAssertEqual(dch.groups(d), ["a": "B", "b": "A"], name) }
                XCTAssertEqual(groupLines(dch), ["B =", "A ="], name)
                XCTAssertEqual(places, .init(names: ["1": "B", "2": "A"]), name)
                let calls = dch.renames.count
                sync(next)
                XCTAssertEqual(dch.renames.count, calls, "\(name): over")
            }
        }
    }

    /// The person renames the groups again after any step went wrong in any way, also done with no answer: back, one to a third
    /// name, both to new ones. The next sync brings each group's session under the name its group has now.
    @MainActor func testARenameAfterAFailedStepWins() {
        for dirs in [[Self.home], Self.two] {
            for step in 0..<3 {
                for how in Self.faults {
                    for (one, other) in [("A", "B"), ("C", "A"), ("B", "C"), ("C", "D")] {
                        let name = "\(dirs.count) dir(s), step \(step), \(how), now \(one) and \(other)"
                        let (_, dch) = halfSwapped(step, how, dirs: dirs, bad: dirs.last ?? Self.home)
                        save(Self.g("1", one), Self.g("2", other))
                        sync(controller(dch, dirs: dirs))
                        for d in dirs { XCTAssertEqual(dch.groups(d), ["a": one, "b": other], "\(name): \(dch.renames)") }
                        XCTAssertEqual(groupLines(dch), ["\(one) =", "\(other) ="], name)
                        XCTAssertEqual(places, .init(names: ["1": one, "2": other]), name)
                    }
                }
            }
        }
    }

    /// One of the two groups is deleted while the swap is half way, and dch fails once more: the other group ends with its own
    /// session alone, and the deleted one's is in none.
    @MainActor func testADeletedGroupsSessionsDoNotComeIntoTheOther() {
        for again in [false, true] {
            for step in 0..<3 {
                for how in Self.faults {
                    for (left, session, name, gone) in [("1", "a", "B", "b"), ("2", "b", "A", "a")] {
                        let what = "step \(step), \(how), \(left) is left, again: \(again)", (c, dch) = halfSwapped(step, how)
                        save(Self.g(left, name))
                        if again {
                            dch.lock.withLock { dch.fault = { _, _ in .refuses } }
                            sync(c)
                            XCTAssertNotEqual(dch.groups()["a"], dch.groups()["b"], what)
                            dch.lock.withLock { dch.fault = nil }
                        }
                        sync(c)
                        XCTAssertEqual(dch.groups()[session], name, "\(what): \(dch.renames)")
                        XCTAssertNotEqual(dch.groups()[gone], name, "\(what): \(dch.renames)")
                        XCTAssertEqual(groupLines(dch), ["\(name) ="], what)
                        XCTAssertEqual(places, .init(names: [left: name]), what)
                    }
                }
            }
        }
    }

    /// The same from the start: A is deleted, B takes its name at once, and dch refuses the first step.
    @MainActor func testADeletedGroupsNameTakenAtOnceIsTriedAgain() {
        let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B"), placed: ["a": "A", "b": "B"])
        dch.lock.withLock { dch.fault = { _, _ in .refuses } }
        save(Self.g("2", "A"))
        sync(c)
        XCTAssertEqual(dch.groups(), ["a": "A", "b": "B"], "control: refused")
        dch.lock.withLock { dch.fault = nil }
        sync(c)
        XCTAssertEqual(dch.groups()["b"], "A", "\(dch.renames)")
        XCTAssertNotEqual(dch.groups()["a"], "A", "in no group")
        XCTAssertEqual(places, .init(names: ["2": "A"]))
    }

    /// `c` with a runner that gives each job to the fake: `--group-set` and `--spawn --group` put the session there.
    @MainActor private func byHand(_ c: AgentIslandController, _ dch: FakeDch, _ args: Lines) {
        c.controlEnv = { ["DCH_SOCKET_DIR": $0] }
        c.listSessions = { _ in [] }
        c.readHistory = { _, _ in [] }
        c.historyDirs = { ["/tmp/dch-test"] }   // where a new one starts: no dir of a real dch is read
        c.readLiveRecords = { _ in [] }
        c.runner = DchActionRunner(bound: 60, launch: { _, argv, _, _, onPid, _ in
            onPid(4242)
            args.add(argv.joined(separator: " "))
            let group = argv.first == "--group-set" ? argv.dropFirst(2).first : argv.firstIndex(of: "--group").flatMap { argv.dropFirst($0 + 1).first }
            if let name = argv.dropFirst().first { dch.lock.withLock { dch.placed[Self.home]?[name] = group } }
            return (0, Data())
        }, signal: { _ in })
    }

    @MainActor private func until(_ what: String, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(30)
        while !done(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(done(), what)
    }

    /// After a failed step the person puts sessions where they belong. The swap is ended first, and what dch still refuses is
    /// forgotten: no later sync takes a session out of the group it was put into, nor one that was started there.
    @MainActor func testASessionPlacedByHandAfterAFailedStepStays() {
        for still in [false, true] {
            for step in 0..<3 {
                for way in ["moved", "started"] {
                    let what = "step \(step), still failing: \(still), \(way)", (c, dch) = halfSwapped(step, .refuses), args = Lines()
                    byHand(c, dch, args)
                    c.store?.controlDch = c.controlDch()
                    c.store?.sessions = way == "moved" ? [row("a", "", "")] : []
                    c.store?.sessionGroups = Preferences.agentIslandSessionGroups
                    if still { dch.lock.withLock { dch.fault = { _, _ in .refuses } } }
                    if way == "moved" {
                        XCTAssertTrue(c.setGroup(row("a", "", ""), group: "A"), what)
                    } else {
                        XCTAssertTrue(c.spawn(in: "/Users/example", command: ["claude"], name: "a", group: "A") != nil, what)
                    }
                    until(what) { args.all.count == 1 && [Self.home, "/tmp/dch-test"].allSatisfy { !c.runner.isBusy(AgentSessionKey(dir: $0, name: "a")) } }
                    drain(c)
                    XCTAssertFalse(places.isOpen, what)
                    XCTAssertEqual(places.names, ["1": "B", "2": "A"], what)
                    XCTAssertEqual(dch.groups()["a"], "A", "\(what): where the person put it")
                    if !still { XCTAssertEqual(dch.groups()["b"], "A", "\(what): the swap was ended first") }
                    dch.lock.withLock { dch.fault = nil }
                    let calls = dch.renames.count
                    sync(controller(dch))
                    XCTAssertEqual(dch.renames.count, calls, "\(what): nothing goes on")
                    XCTAssertEqual(dch.groups()["a"], "A", "\(what): and it stays there")
                }
            }
        }
    }

    /// Another device puts a session into a group here: the same, before its dch runs.
    @MainActor func testAnotherDevicesMoveEndsTheSwapFirst() {
        let (c, dch) = halfSwapped(1, .refuses), shared = AgentIslandController.shared
        let seams = (shared.dchConfigPath, shared.controlDch, shared.runDch, shared.autoAllowOn, shared.after, shared.seedDirs, shared.store)
        defer { (shared.dchConfigPath, shared.controlDch, shared.runDch, shared.autoAllowOn, shared.after, shared.seedDirs, shared.store) = seams }
        (shared.dchConfigPath, shared.controlDch, shared.runDch, shared.autoAllowOn, shared.after, shared.seedDirs, shared.store) =
            (c.dchConfigPath, c.controlDch, c.runDch, c.autoAllowOn, c.after, c.seedDirs, nil)
        for _ in 0..<2 {   // the second finds nothing half way
            let byHand = DchGroupEdit.Host().byHand, back = expectation(description: "the swap was ended")
            DispatchQueue.global().async { byHand(); back.fulfill() }
            wait(for: [back], timeout: 30)
            XCTAssertEqual(dch.groups(), ["a": "B", "b": "A"])
            XCTAssertEqual(places, .init(names: ["1": "B", "2": "A"]))
        }
        drain(shared)
        for argv in [["--group-set", "api", "Work", "--json"], ["--spawn", "api", "--group", "Work", "--", "claude"]] {
            XCTAssertTrue(DchGroupEdit.placesByHand(argv), "\(argv)")
        }
        for argv in [["--spawn", "api", "--", "claude", "--group"], ["--spawn", "--group"], ["--restart", "api", "--group"], []] {
            XCTAssertFalse(DchGroupEdit.placesByHand(argv), "\(argv)")
        }
    }

    /// Nothing half way: a move by hand asks for no sync and waits for none.
    @MainActor func testWithNothingHalfWayAMoveByHandWritesNoConfig() {
        let (c, dch) = started(Self.g("1", "A"), Self.g("2", "B"), placed: ["a": "A"])
        XCTAssertTrue(c.endOpenGroupSwap() == nil)
        save(Self.g("1", "C"), Self.g("2", "B"))
        XCTAssertTrue(c.endOpenGroupSwap() == nil, "a rename no sync began is none")
        drain(c)
        XCTAssertEqual(dch.renames, [])
    }

    /// A name dch does not take moved nothing: only the group's old name is remembered of that step.
    func testARefusedNameIsNoSecondPlace() {
        var at = DchGroupRename.Places(names: ["1": "A"])
        at.begin(.init(old: "A", new: "B"))
        XCTAssertEqual(at, .init(names: ["1": "A"], tried: ["1": "B"]))
        at.end(.init(old: "A", new: "B"), .failed("bad_name"))
        XCTAssertEqual(at, .init(names: ["1": "A"]))
    }

    // MARK: - One rename

    /// Two socket dirs: the second call would find only the new name in the config, so it gets one of its own with the old
    /// name; both dirs' files move, `moved` is their sum, and that small config is gone afterwards.
    @MainActor func testEverySocketDirsFilesMove() {
        save(Self.g("1", "A"), Self.g("2", "B"))
        let two = [Self.home, "/tmp/dch-test-two"]
        let dch = FakeDch(file(), [two[0]: ["a": "A", "b": "B"], two[1]: ["x": "a", "y": "A", "z": "B"]])
        let c = controller(dch, dirs: two), paths = Lines(), run = c.runDch
        c.runDch = { p, args, env in paths.add(env["DCH_CONFIG"] ?? ""); return run(p, args, env) }
        sync(c)
        save(Self.g("1", "N"), Self.g("2", "B"))
        sync(c)
        XCTAssertEqual(dch.lock.withLock { dch.calls.map(\.dir) }, two)
        XCTAssertEqual(dch.lock.withLock { dch.calls.map(\.live) }, [true, false])
        XCTAssertEqual(dch.groups(two[0]), ["a": "N", "b": "B"])
        XCTAssertEqual(dch.groups(two[1]), ["x": "N", "y": "N", "z": "B"])
        XCTAssertEqual(groupLines(dch), ["N =", "B ="])
        XCTAssertEqual(paths.all.filter { $0 != dch.live && !$0.isEmpty }.count, 1)
        XCTAssertTrue(paths.all.filter { $0 != dch.live && !$0.isEmpty }.allSatisfy { !FileManager.default.fileExists(atPath: $0) })

        let answer = DchGroupRename.run(.init(old: "N", new: "M"), dch: "/Users/example/bin/dch", config: dch.live, dirs: two) { dch.run($1, $2) }
        XCTAssertEqual(answer, .init(moved: 3, result: "ok", reason: ""))
    }

    /// The answer over two dirs: a reason of the name or the group ends it at the first; anything else still asks the other
    /// dir and keeps the first failure; a name dch would read as a flag runs nothing.
    func testTheAnswerOfOneRename() {
        func ask(_ said: [String?], old: String = "A") -> (DchGroupRename.Answer, Int) {
            var left = said, n = 0
            let a = DchGroupRename.run(.init(old: old, new: "B"), dch: "/Users/example/bin/dch", config: "/Users/example/config", dirs: ["/a", "/b"]) { _, _, _ in
                n += 1
                return (left.isEmpty ? nil : left.removeFirst()).map { Data($0.utf8) }
            }
            return (a, n)
        }
        let ok = #"{"old":"A","new":"B","moved":2,"result":"ok","reason":""}"#
        func no(_ r: String) -> String { #"{"old":"A","new":"B","moved":0,"result":"failed","reason":"\#(r)"}"# }
        XCTAssertTrue(ask([ok, ok]) == (.init(moved: 4, result: "ok", reason: ""), 2))
        for r in ["no_group", "exists", "bad_name"] { XCTAssertTrue(ask([no(r), ok]) == (.failed(r), 1), r) }
        XCTAssertTrue(ask([no("io_error"), ok]) == (.init(moved: 2, result: "failed", reason: "io_error"), 2))
        XCTAssertTrue(ask([ok, nil]) == (.init(moved: 2, result: "failed", reason: "no_answer"), 2))
        XCTAssertTrue(ask([ok], old: "-A") == (.failed("bad_name"), 0))
        XCTAssertEqual(DchGroupRename.answer(Data(#"{"moved":-3,"result":"ok"}"#.utf8)).moved, 0)
        XCTAssertEqual(DchGroupRename.answer(Data(#"{"moved":9223372036854775807,"result":"ok"}"#.utf8)).moved, 1_000_000)
        XCTAssertEqual(DchGroupRename.answer(Data(#"{"moved":1e40,"result":"ok"}"#.utf8)), .failed("no_answer"))
        XCTAssertTrue(DchGroupRename.failureLine([.init(moved: 1, result: "ok", reason: "")]) == nil)
    }

    // MARK: - The rows on screen

    private func row(_ name: String, _ group: String, _ manual: String) -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: Self.home, name: name), alias: "", activity: 0, state: .idle, agents: 0,
                     group: group, groupManual: manual)
    }

    @MainActor private func shown(_ c: AgentIslandController, _ list: [AgentSession]) -> [String] {
        let rows = AgentIsland.overlayMoved(list, c.feed.movedGroups).sessions
        return AgentIsland.split(rows, groups: c.store?.sessionGroups ?? []).groups.map { g in
            g.group.name + ":" + g.sessions.map(\.name).joined(separator: ",") }
    }

    /// dch names each row's group, so until its config has the new name a renamed group's rows would stand in the main list:
    /// they go along at the save, a list from before the write keeps them, and the overlay ends with the write.
    @MainActor func testTheRowsStayInTheirGroupUntilDchHasTheNewName() {
        let before = [row("api", "A", "A"), row("p", "A", ""), row("web", "B", "B"), row("main", "", "")]
        save(Self.g("1", "A", "^p$"), Self.g("2", "B"))
        let dch = FakeDch(file()), c = controller(dch, sessions: before)
        sync(c)
        save(Self.g("1", "B", "^p$"), Self.g("2", "A"))   // a swap
        c.rowDetailsChanged()
        XCTAssertEqual(shown(c, c.store?.sessions ?? []), ["B:api,p", "A:web"], "at the save")
        XCTAssertEqual(shown(c, before), ["B:api,p", "A:web"], "a list dch wrote before the rename")
        save(Self.g("1", "C", "^p$"), Self.g("2", "A"))
        c.rowDetailsChanged()
        XCTAssertEqual(shown(c, c.store?.sessions ?? []), ["C:api,p", "A:web"], "renamed again")
        XCTAssertEqual(shown(c, before), ["C:api,p", "A:web"])
        sync(c)
        XCTAssertTrue(c.feed.movedGroups.isEmpty, "dch has the names: its list is shown as it is")
        XCTAssertEqual(shown(c, c.store?.sessions ?? []), ["C:api,p", "A:web"])
    }

    /// Renamed again while the first rename's call runs: dch then lists the first new name until the second sync.
    @MainActor func testARenameDuringTheCallKeepsTheRowsPlaced() {
        save(Self.g("1", "A"))
        let dch = FakeDch(file()), c = controller(dch, sessions: [row("api", "A", "A")])
        sync(c)
        save(Self.g("1", "B"))
        c.rowDetailsChanged()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        dch.lock.withLock { dch.during = { entered.signal(); _ = release.wait(timeout: .now() + 5) } }
        c.syncDchConfig()
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        save(Self.g("1", "C"))
        c.rowDetailsChanged()
        release.signal()
        drain(c)
        XCTAssertEqual(shown(c, [row("api", "B", "B")]), ["C:api"])
        release.signal()
        sync(c)
        XCTAssertTrue(c.feed.movedGroups.isEmpty)
    }

    /// Only the case of a name: the rows are matched in any case, so there is no overlay.
    @MainActor func testOnlyTheCasePlacesNoRow() {
        save(Self.g("1", "ops"))
        let c = controller(FakeDch(file()), sessions: [row("api", "ops", "ops")])
        save(Self.g("1", "Ops"))
        c.rowDetailsChanged()
        XCTAssertTrue(c.feed.movedGroups.isEmpty)
        XCTAssertEqual(shown(c, c.store?.sessions ?? []), ["Ops:api"])
    }
}
