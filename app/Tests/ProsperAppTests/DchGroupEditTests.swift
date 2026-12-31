import Foundation
import Network
import os
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel

/// #3311: the Mac that owns a group takes a change to it from another Mac: dch's two group verbs on the ctl op, done by
/// Prosper itself. The defaults are the XCTest store's, put back after each row; "dch" is DchGroupRenameTests.FakeDch, in
/// memory over the row's own config file; no connection leaves the process and no timer runs.
final class DchGroupEditTests: XCTestCase {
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

    private static func g(_ id: String, _ name: String, _ pattern: String = "", _ color: String? = nil) -> SessionGroup {
        SessionGroup(id: id, name: name, pattern: pattern, color: color)
    }
    private var stored: [SessionGroup] { Preferences.agentIslandSessionGroups }

    // MARK: - The words

    private static let good: [([String], DchGroupEdit)] = [
        (["--group-rename", "Ops", "Night", "--json"], .rename("Ops", "Night")),
        (["--group-edit", "Ops", "--add", "--json"], .add("Ops")),
        (["--group-edit", "Ops", "--pattern", "-qa$", "--json"], .pattern("Ops", "-qa$")),
        (["--group-edit", "Ops", "--color", "#a1b2c3", "--json"], .color("Ops", "#a1b2c3")),
        (["--group-edit", "Ops", "--delete", "--json"], .delete("Ops")),
    ]

    func testTheFiveFormsAndNothingElse() {
        for (argv, edit) in Self.good {
            XCTAssertEqual(DchGroupEdit(argv), edit)
            XCTAssertNil(DchCtl.refusal(argv, create: true, stdin: nil), "\(argv): no dch is known, none is needed")
            XCTAssertEqual(DchCtl.refusal(argv, create: true, stdin: 3), "\(argv[0]) takes no stdin")
        }
        XCTAssertEqual(DchGroupEdit(["--group-edit", "A", "--pattern", "", "--json"]), .pattern("A", ""))
        XCTAssertEqual(DchGroupEdit(["--group-edit", "A", "--pattern", "--json", "--json"]), .pattern("A", "--json"), "a regex as it is")
        var bad: [[String]] = Self.good.map { Array($0.0.dropLast()) }          // no --json, one word short
        bad += Self.good.map { $0.0 + ["--json"] }   // twice, one long
        bad += Self.good.map { [$0.0[0], "--json"] + $0.0.dropFirst().dropLast() }   // not last
        bad += [["--group-rename"], ["--group-edit"], ["--group-rename", "--json"], ["--group-edit", "Ops", "--json"],
                ["--group-rename", "Ops", "--json"], ["--group-rename", "a", "b", "c", "--json"],
                ["--group-edit", "--add", "Ops", "--json"], ["--group-edit", "--pattern", "Ops", "x", "--json"],
                ["--group-edit", "Ops", "--pattern", "--json"], ["--group-edit", "Ops", "--color", "--json"],
                ["--group-edit", "Ops", "--add", "--delete", "--json"], ["--group-edit", "Ops", "--rename", "--json"],
                ["--group-edit", "Ops", "--all", "x", "--json"], ["--group-edit", "Ops", "x", "--pattern", "--json"]]
        for argv in bad {
            XCTAssertTrue(DchGroupEdit(argv) == nil, "\(argv)")
            XCTAssertEqual(DchCtl.refusal(argv, create: true), DchGroupEdit.shape(argv[0]), "\(argv)")
        }
    }

    func testEveryWordIsCheckedAgain() {
        let b32 = String(repeating: "é", count: 16), b33 = b32 + "x"
        for ok in ["Ops", "a:b", "a/b", "a b", "é", b32, "main"] {
            for e in [DchGroupEdit.rename(ok, "N"), .rename("N", ok), .add(ok), .delete(ok), .pattern(ok, ""), .color(ok, "none")] {
                XCTAssertTrue(e.badWord == nil, "\(e)")
            }
        }
        for bad in ["", " ", b33, "a=b", "=\u{301}", "-x", " -x", "a\nb", "a\u{7f}", "a\u{85}", "a\u{202e}b", "a\u{200f}", "a\u{2066}b",
                    "\u{2028}", "Sessions", "history", " HISTORY "] {
            for e in [DchGroupEdit.rename(bad, "N"), .rename("N", bad), .add(bad), .delete(bad), .pattern(bad, ""), .color(bad, "none")] {
                XCTAssertEqual(e.badWord, "bad_name", "\(e)")
            }
        }
        let b512 = String(repeating: "é", count: 256)
        for p in ["", "-x", "(", ".*", b512, "a=b", " x "] { XCTAssertTrue(DchGroupEdit.pattern("A", p).badWord == nil, p) }
        for p in [b512 + "x", "a\nb", "a\u{202e}b", "\u{0}", "a\u{2029}"] { XCTAssertEqual(DchGroupEdit.pattern("A", p).badWord, "bad_pattern") }
        for c in ["none", "#a1b2c3", "#A1B2C3"] { XCTAssertTrue(DchGroupEdit.color("A", c).badWord == nil, c) }
        for c in ["", "None", "red", "#a1b2c", "#a1b2c3d", "a1b2c3#", "#a1b2cg", "#a1b2c\u{ff13}"] { XCTAssertEqual(DchGroupEdit.color("A", c).badWord, "bad_color", c) }
    }

    // MARK: - The list

    private func reason(_ e: DchGroupEdit, _ list: [SessionGroup]) -> String? {
        if case .failure(let f) = e.change(list) { return f.reason }
        return nil
    }
    private func after(_ e: DchGroupEdit, _ list: [SessionGroup]) -> DchGroupEdit.Change? { try? e.change(list).get() }

    @MainActor func testEachReasonOverTheList() {
        let two = [Self.g("o", "Ops"), Self.g("w", "Work", "-w$")], off = Self.g(SessionGroup.sidekicksID, "Sidekicks", "")
        let on = Self.g(SessionGroup.sidekicksID, "Sidekicks", "-s$"), eight = (1...8).map { Self.g("\($0)", "G\($0)") }
        for e in [DchGroupEdit.rename("X", "Y"), .pattern("X", "a"), .color("X", "none"), .delete("X")] { XCTAssertEqual(reason(e, two), "no_group", "\(e)") }
        for e in [DchGroupEdit.delete("Sidekicks"), .rename("Sidekicks", "S")] { XCTAssertEqual(reason(e, two + [off]), "no_group", "off: no tab anywhere") }
        XCTAssertEqual(reason(.rename("ops", "WORK"), two), "exists")
        XCTAssertEqual(reason(.add("oPS"), two), "exists")
        XCTAssertEqual(reason(.add("g1"), eight), "exists")
        XCTAssertEqual(reason(.add("New"), eight), "full")
        XCTAssertEqual(reason(.pattern("Sidekicks", " "), [on]), "bad_pattern", "blank it would be gone, as the sidebar refuses it")
        // What is changed, and only that.
        XCTAssertEqual(after(.rename("oPS", " Night "), two), DchGroupEdit.Change(list: [Self.g("o", "Night"), two[1]], id: "o", name: "Ops"))
        XCTAssertEqual(after(.rename("Ops", "Sidekicks"), [off] + two)?.list, [Self.g("o", "Sidekicks"), two[1]], "never dropped as the second of a name")
        XCTAssertEqual(after(.pattern("work", "("), two)?.list, [two[0], Self.g("w", "Work", "(")], "one that does not compile is stored")
        XCTAssertEqual(after(.pattern("Work", ""), two)?.list, [two[0], Self.g("w", "Work", "")])
        XCTAssertEqual(after(.color("Work", "#a1b2c3"), two)?.list, [two[0], Self.g("w", "Work", "-w$", "#A1B2C3")])
        XCTAssertEqual(after(.color("Work", "none"), [Self.g("w", "Work", "", "#A1B2C3")])?.list, [Self.g("w", "Work")])
        XCTAssertEqual(after(.delete("OPS"), two), DchGroupEdit.Change(list: [two[1]], id: "o", name: "Ops"))
        let added = after(.add(" New "), two)
        XCTAssertEqual(added?.name, "New")
        XCTAssertEqual(added?.list.dropLast(), two[...])
        XCTAssertEqual(added?.list.last.map { [$0.name, $0.pattern, $0.color ?? "-"] }, ["New", "", "-"], "last, empty pattern")
    }

    func testTheAnswerIsTheContractsLine() {
        XCTAssertEqual(DchGroupEdit.rename("ops", " Night ").answer(host: "Ops", moved: 2),
                       .init(line: #"{"old":"Ops","new":"Night","moved":2,"result":"ok","reason":""}"# + "\n", ok: true))
        XCTAssertEqual(DchGroupEdit.rename("ops", "a/\"b").answer(reason: "exists"),
                       .init(line: #"{"old":"ops","new":"a/\"b","moved":0,"result":"failed","reason":"exists"}"# + "\n", ok: false))
        for (e, kind) in [(DchGroupEdit.add("x"), "add"), (.pattern("x", "p"), "pattern"), (.color("x", "none"), "color"), (.delete("x"), "delete")] {
            XCTAssertEqual(e.answer(host: "X").line, #"{"name":"X","edit":"\#(kind)","result":"ok","reason":""}"# + "\n")
        }
        XCTAssertEqual(DchGroupEdit.add(String(repeating: "x", count: 256)).answer(reason: "bad_name").line,
                       #"{"name":"","edit":"add","result":"failed","reason":"bad_name"}"# + "\n", "a long word is not sent back")
    }

    func testTheCountIsOfThatGroupsLastStep() {
        let steps: [DchGroupRename.Step] = [.init(old: "A", new: "s"), .init(old: "B", new: "A"), .init(old: "s", new: "B")]
        let answers = [3, 5, 4].map { DchGroupRename.Answer(moved: $0, result: "ok", reason: "") }
        XCTAssertEqual(DchGroupRename.moved(steps, answers, of: "A"), 4)
        XCTAssertEqual(DchGroupRename.moved(steps, answers, of: "B"), 5)
        XCTAssertEqual(DchGroupRename.moved(steps, answers, of: "C"), 0)
        XCTAssertEqual(DchGroupRename.moved(steps, answers, of: nil), 0)
    }

    // MARK: - On a connection

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = [], n = 0, timers: [(TimeInterval, @Sendable () -> Void)] = [], gate = true
        func add(_ f: Data) { lock.withLock { frames.append(f) } }
        func close() { lock.withLock { n += 1 } }
        func arm(_ d: TimeInterval, _ f: @escaping @Sendable () -> Void) { lock.withLock { timers.append((d, f)) } }
        func fire() { for t in lock.withLock({ defer { timers = [] }; return timers }) { t.1() } }
        var all: [Data] { lock.withLock { frames } }
        var closes: Int { lock.withLock { n } }
        var waits: [TimeInterval] { lock.withLock { timers.map(\.0) } }
        var create: Bool { get { lock.withLock { gate } } set { lock.withLock { gate = newValue } } }
        /// Each answer so far: the line, "exit N why", or a refusal's message.
        var said: [String] {
            all.map { f in
                let body = Data(f.dropFirst(5)), o = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                switch f.first {
                case DchFrame.ctlExit?: return "exit \(o["exit"] as? Int ?? -1)" + ((o["why"] as? String).map { " \($0)" } ?? "")
                case DchFrame.error?: return "no: \(o["message"] as? String ?? "")"
                default: return String(decoding: body, as: UTF8.self)
                }
            }
        }
    }

    @MainActor private final class Settle { var fires: [@MainActor @Sendable () -> Void] = [] }

    /// This Mac: a panel-less controller on the row's config file; its settle time ends when the row says so.
    @MainActor private struct Mac {
        let c: AgentIslandController, dch: DchGroupRenameTests.FakeDch, settle: Settle
        func settled() { let f = settle.fires; settle.fires = []; f.forEach { $0() } }
    }

    @MainActor private func mac(_ list: [SessionGroup], placed: [String: String] = [:], version: [Int]? = [1, 313, 0], config: String? = nil) -> Mac {
        Preferences.agentIslandDchGroupNames = [:]
        Preferences.editSessionGroups(list)
        let path = config ?? tempDir("groupEdit").appendingPathComponent("config").path
        let dch = DchGroupRenameTests.FakeDch(path, [Self.home: placed]), settle = Settle(), c = AgentIslandController(), home = Self.home
        c.showsPanel = false
        c.autoAllowOn = { false }
        c.after = { _, fire in settle.fires.append(fire) }
        c.dchConfigPath = { path }
        c.controlDch = { version.map { DchCommand.Binary(path: "/Users/example/bin/dch", version: $0) } }
        c.seedDirs = { [home] }
        c.runDch = { _, args, env in dch.run(args, env) }
        c.syncDchConfig()
        drain(c)
        XCTAssertEqual(dch.renames, [])
        return Mac(c: c, dch: dch, settle: settle)
    }

    @MainActor private func drain(_ c: AgentIslandController) {
        for _ in 0..<2 {
            c.queue.sync {}
            let hopped = expectation(description: "main hops")
            DispatchQueue.main.async { hopped.fulfill() }
            wait(for: [hopped], timeout: 5)
        }
    }

    /// Another Mac's ctl connection to `mac`. No dch path: an edit that looked for one would be refused.
    @MainActor private func peer(_ mac: Mac) -> (conn: DchConnection, queue: DispatchQueue, box: Box) {
        let queue = DispatchQueue(label: "test.dchconn.groups"), box = Box(), c = mac.c
        let conn = DchConnection(conn: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), listener: .plain, queue: queue,
                                 log: Logger(subsystem: "test", category: "dch"), onClose: { @Sendable _ in box.close() })
        conn.sendOverride = { box.add($0) }
        conn.createAllowed = { box.create }
        conn.ctl.path = { nil }
        conn.ctl.dch = { _ in nil }
        conn.ctl.after = { box.arm($0, $1) }
        conn.clipboard.enabled = { false }
        conn.commands.enabled = { false }
        conn.groupHost.save = { Preferences.editSessionGroups($0); c.rowDetailsChanged() }
        conn.groupHost.renamed = { c.whenGroupRenamed($0, $1) }
        conn.groupHost.written = { c.whenDchConfigWritten($0) }
        addTeardownBlock { queue.sync { conn.close() } }
        return (conn, queue, box)
    }

    private typealias Peer = (conn: DchConnection, queue: DispatchQueue, box: Box)
    private func ask(_ p: Peer, _ argv: [String]) {
        p.queue.sync { p.conn.ingest(DchFrame.encode(DchFrame.ctl, json: ["argv": argv])) }
    }

    /// Main runs meanwhile: the edits are made there.
    @MainActor private func until(_ cond: () -> Bool) -> Bool {
        let end = Date() + 20
        while Date() < end { if cond() { return true }; RunLoop.main.run(until: Date() + 0.005) }
        return cond()
    }

    /// Everything main and the connection's queue have now is done.
    @MainActor private func quiet(_ p: Peer) {
        for _ in 0..<2 {
            p.queue.sync {}
            let hopped = expectation(description: "main hops")
            DispatchQueue.main.async { hopped.fulfill() }
            wait(for: [hopped], timeout: 5)
        }
        p.queue.sync {}
    }

    private static func renamed(_ old: String, _ new: String, _ moved: Int) -> String {
        #"{"old":"\#(old)","new":"\#(new)","moved":\#(moved),"result":"ok","reason":""}"# + "\n"
    }

    func testTheHelloListsTheOpOnlyBehindTheCreateGate() {
        func ops(_ create: Bool, ctl: Bool = true) -> [String] {
            DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, create: create, ctl: ctl)["ops"] as? [String] ?? []
        }
        XCTAssertTrue(ops(true).contains("ctl-groups"), "no dch version is asked")
        XCTAssertFalse(ops(false).contains("ctl-groups"))
        XCTAssertTrue(ops(false).contains("groups"), "reading them stays open")
        XCTAssertFalse(ops(true, ctl: false).contains("ctl-groups"), "a verb of ctl: nothing without it")
    }

    @MainActor func testTheCreateGateIsAskedAtEachRequest() {
        let m = mac([Self.g("o", "Ops")]), p = peer(m)
        ask(p, ["--group-edit", "Ops", "--pattern", "a", "--json"])
        XCTAssertTrue(until { p.box.all.count == 2 })
        XCTAssertEqual(stored.map(\.pattern), ["a"])
        p.box.create = false
        ask(p, ["--group-edit", "Ops", "--pattern", "b", "--json"])
        XCTAssertTrue(until { p.box.closes == 1 }, "a refusal, then the FIN")
        XCTAssertEqual(p.box.said.last, "no: \(DchCtl.createOff)")
        XCTAssertEqual(stored.map(\.pattern), ["a"], "the same connection, a later request")
        for (argv, _) in Self.good { XCTAssertEqual(DchCtl.refusal(argv, create: false), DchCtl.createOff) }
        XCTAssertEqual(DchCtl.refusal(["--group-edit"], create: false), DchCtl.createOff, "before its form")
    }

    @MainActor func testAnotherFormChangesNothing() {
        let m = mac([Self.g("o", "Ops")]), p = peer(m)
        ask(p, ["--group-edit", "Ops", "--delete"])
        XCTAssertTrue(until { p.box.closes == 1 })
        XCTAssertEqual(p.box.said, ["no: \(DchGroupEdit.shape("--group-edit"))"])
        let q = peer(m)
        q.queue.sync { q.conn.ingest(DchFrame.encode(DchFrame.ctl, json: ["argv": ["--group-edit", "Ops", "--delete", "--json"], "cwd": "/"])) }
        XCTAssertTrue(until { q.box.closes == 1 })
        XCTAssertEqual(q.box.said, ["no: cwd is only for --spawn"])
        quiet(q)
        XCTAssertEqual(stored.map(\.name), ["Ops"])
    }

    /// Add, pattern, colour and delete: the stamps, dch's config and the phone's 0x2f follow as after a local edit.
    @MainActor func testAnEditIsALocalOne() throws {
        let m = mac([Self.g("w", "Work", "-w$")], placed: ["api": "Work"]), p = peer(m)
        var stamp = Preferences.agentIslandSessionGroupsUpdated
        func edit(_ argv: [String], _ answer: String, _ exit: Int = 0) {
            let had = p.box.all.count
            ask(p, ["--group-edit"] + argv + ["--json"])
            XCTAssertTrue(until { p.box.all.count == had + 2 }, "\(argv)")
            XCTAssertEqual(Array(p.box.said.suffix(2)), [answer + "\n", "exit \(exit)"])
            let now = Preferences.agentIslandSessionGroupsUpdated
            if exit == 0 { XCTAssertGreaterThan(now, stamp, "\(argv)") } else { XCTAssertEqual(now, stamp, "\(argv)") }
            stamp = now
        }
        edit(["ops", "--add"], #"{"name":"ops","edit":"add","result":"ok","reason":""}"#)
        edit(["OPS", "--add"], #"{"name":"OPS","edit":"add","result":"failed","reason":"exists"}"#, 1)
        edit(["OPS", "--pattern", "-o$"], #"{"name":"ops","edit":"pattern","result":"ok","reason":""}"#)
        edit(["Ops", "--color", "#a1b2c3"], #"{"name":"ops","edit":"color","result":"ok","reason":""}"#)
        edit(["Ops", "--color", "red"], #"{"name":"Ops","edit":"color","result":"failed","reason":"bad_color"}"#, 1)
        edit(["Sessions", "--add"], #"{"name":"Sessions","edit":"add","result":"failed","reason":"bad_name"}"#, 1)
        XCTAssertEqual(stored.map { [$0.name, $0.pattern, $0.color ?? ""] }, [["Work", "-w$", ""], ["ops", "-o$", "#A1B2C3"]])
        edit(["Work", "--delete"], #"{"name":"Work","edit":"delete","result":"ok","reason":""}"#)
        m.settled()
        drain(m.c)
        XCTAssertEqual(DchConfigWriter.fileGroupValues(path: m.dch.live), ["ops = -o$"])
        XCTAssertEqual(m.dch.groups(), ["api": "Work"], "the by-hand place stays, as with a local delete")
        XCTAssertEqual(m.dch.renames, [], "no dch for an edit")
        let read = expectation(description: "the phone's 0x2f"), last = stamp
        DchGroupsOps().handle(Data("{}".utf8)) { f in
            let o = (try? JSONSerialization.jsonObject(with: f.dropFirst(5))) as? [String: Any]
            XCTAssertEqual((o?["groups"] as? [[String: String]])?.map { $0["name"] }, ["ops"])
            XCTAssertEqual(o?["updated"] as? Int64, last)
            read.fulfill()
        }
        wait(for: [read], timeout: 5)
        XCTAssertEqual(p.box.closes, 0, "warm")
    }

    @MainActor func testARenameWaitsForDchsCount() {
        let m = mac([Self.g("o", "Ops"), Self.g("w", "Work")], placed: ["api": "Ops", "web": "Ops", "db": "Work"]), p = peer(m)
        ask(p, ["--group-rename", "oPS", "Night", "--json"])
        XCTAssertTrue(until { stored.first?.name == "Night" })
        quiet(p)
        XCTAssertEqual(p.box.all, [], "nothing is told before dch's count")
        XCTAssertEqual(p.box.waits, [60])
        m.settled()
        XCTAssertTrue(until { p.box.all.count == 2 })
        XCTAssertEqual(p.box.said, [Self.renamed("Ops", "Night", 2), "exit 0"])
        XCTAssertEqual(m.dch.renames, ["Ops>Night"], "one run, the old name in this Mac's spelling")
        p.box.fire()
        quiet(p)
        XCTAssertEqual(p.box.all.count, 2, "the timer finds it answered")
        // Its own other case, then the same again.
        ask(p, ["--group-rename", "night", "NIGHT", "--json"])
        XCTAssertTrue(until { stored.first?.name == "NIGHT" })
        m.settled()
        XCTAssertTrue(until { p.box.all.count == 4 })
        XCTAssertEqual(p.box.said.suffix(2), [Self.renamed("Night", "NIGHT", 2), "exit 0"])
        ask(p, ["--group-rename", "night", "NIGHT", "--json"])
        XCTAssertTrue(until { p.box.all.count == 6 })
        XCTAssertEqual(p.box.said.suffix(2), [Self.renamed("NIGHT", "NIGHT", 0), "exit 0"], "already so: no wait")
        ask(p, ["--group-rename", "Ops", "Night", "--json"])
        XCTAssertTrue(until { p.box.all.count == 8 })
        XCTAssertEqual(p.box.said.last, "exit 1", "the same rename twice: no such group any more")
        XCTAssertTrue(p.box.said.suffix(2).first?.contains(#""moved":0,"result":"failed","reason":"no_group""#) == true)
        XCTAssertEqual(m.dch.renames.count, 2)
    }

    /// Prosper's list has the new name, so each of these is ok with 0; none waits for the timer but the last.
    @MainActor func testNoCountIsZeroAndOk() {
        func moved(_ what: String, version: [Int]? = [1, 313, 0], settles: Bool = true, _ change: (Mac) -> Void = { _ in }) {
            let m = mac([Self.g("o", "Ops")], placed: ["api": "Ops"], version: version), p = peer(m)
            change(m)
            ask(p, ["--group-rename", "Ops", "Night", "--json"])
            XCTAssertTrue(until { stored.first?.name == "Night" }, what)
            if settles { m.settled() } else { p.box.fire() }
            XCTAssertTrue(until { p.box.all.count == 2 }, what)
            XCTAssertEqual(p.box.said, [Self.renamed("Ops", "Night", 0), "exit 0"], what)
        }
        moved("no dch", version: nil)
        moved("a dch before the verb", version: [1, 195, 0])
        moved("another Prosper has the config") { $0.c.engineOwner = { _ in false } }
        moved("the owner went meanwhile") { $0.c.engineOwner = { _ in Thread.isMainThread } }
        moved("no config file") { $0.c.dchConfigPath = { nil } }
        moved("a dch shim") { $0.c.actionShim = { DchShimBackend(path: "/x/shim", handshake: nil) } }
        moved("dch timed out") { m in m.dch.lock.withLock { m.dch.says["Ops"] = .some(nil) } }
        moved("the group tabs are off") { _ in Preferences.agentIslandSidekickTabs = false }
        Preferences.agentIslandSidekickTabs = true
        moved("no answer in 60 s", settles: false)
    }

    /// The migrated Sidekicks group of a list never stored: the edit stores it, as a local one does.
    @MainActor func testAListNeverStored() {
        let m = mac([]), p = peer(m)
        Preferences.defaults.removeObject(forKey: "agentIslandSessionGroups")
        Preferences.defaults.set("-qa$", forKey: "agentIslandSidekickPattern")
        ask(p, ["--group-edit", "sidekicks", "--color", "#a1b2c3", "--json"])
        XCTAssertTrue(until { p.box.all.count == 2 })
        XCTAssertEqual(p.box.said, [#"{"name":"Sidekicks","edit":"color","result":"ok","reason":""}"# + "\n", "exit 0"])
        XCTAssertTrue(EngineSettings.current.agentIslandSessionGroupsStored)
        XCTAssertEqual(stored, [Self.g(SessionGroup.sidekicksID, "Sidekicks", "-qa$", "#A1B2C3")])
    }

    /// Main is this row's until `until`: the person's edits come between the request and the change.
    @MainActor func testThePersonEditsTheListMeanwhile() {
        let m = mac([Self.g("o", "Ops"), Self.g("w", "Work")]), p = peer(m)
        ask(p, ["--group-edit", "Ops", "--pattern", "-o$", "--json"])
        Preferences.editSessionGroups([Self.g("w", "Work", "-w$"), Self.g("n", "New"), Self.g("o", "Ops")])
        XCTAssertTrue(until { p.box.all.count == 2 })
        XCTAssertEqual(stored, [Self.g("w", "Work", "-w$"), Self.g("n", "New"), Self.g("o", "Ops", "-o$")], "both edits")
        ask(p, ["--group-edit", "Ops", "--delete", "--json"])
        Preferences.editSessionGroups([Self.g("w", "Work")])
        XCTAssertTrue(until { p.box.all.count == 4 })
        XCTAssertEqual(p.box.said.last, "exit 1", "gone meanwhile")
        XCTAssertEqual(stored, [Self.g("w", "Work")])
    }

    @MainActor func testTwoPeersAtOnce() {
        let m = mac([Self.g("o", "Ops"), Self.g("w", "Work")], placed: ["api": "Ops", "web": "Work", "db": "Work"])
        let a = peer(m), b = peer(m), c = peer(m)
        ask(a, ["--group-rename", "Ops", "Night", "--json"])
        ask(b, ["--group-rename", "Work", "Day", "--json"])
        ask(c, ["--group-rename", "Ops", "Other", "--json"])
        XCTAssertTrue(until { c.box.all.count == 2 && stored.map(\.name) == ["Night", "Day"] })
        XCTAssertEqual(c.box.said.last, "exit 1", "the first won")
        m.settled()
        XCTAssertTrue(until { a.box.all.count == 2 && b.box.all.count == 2 })
        XCTAssertEqual(a.box.said.first, Self.renamed("Ops", "Night", 1), "one sync, each its own count")
        XCTAssertEqual(b.box.said.first, Self.renamed("Work", "Day", 2))
        XCTAssertEqual(m.dch.renames.count, 2)
    }

    // MARK: - #3379: an add

    /// The controller's queue stands still until `open`.
    @MainActor private func held(_ m: Mac) -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        m.c.queue.async { gate.wait() }
        return gate
    }
    private static func added(_ name: String, _ reason: String = "") -> [String] {
        [#"{"name":"\#(name)","edit":"add","result":"\#(reason.isEmpty ? "ok" : "failed")","reason":"\#(reason)"}"# + "\n", "exit \(reason.isEmpty ? 0 : 1)"]
    }

    /// The peer's dch asks for the group right after the answer, so dch's config has it by then; the settle time is not waited for.
    @MainActor func testAnAddIsAnsweredOnceDchsConfigHasIt() {
        let m = mac([Self.g("o", "Ops")]), p = peer(m), gate = held(m)
        defer { gate.signal() }
        ask(p, ["--group-edit", "Night", "--add", "--json"])
        XCTAssertTrue(until { stored.map(\.name) == ["Ops", "Night"] })
        quiet(p)
        XCTAssertEqual(p.box.all, [], "nothing is told before the config is written")
        XCTAssertEqual(p.box.waits, [60], "a rename's limit")
        gate.signal()
        XCTAssertTrue(until { p.box.all.count == 2 })
        XCTAssertEqual(DchConfigWriter.fileGroupValues(path: m.dch.live), ["Ops =", "Night ="], "with no settle time over")
        XCTAssertEqual(p.box.said, Self.added("Night"))
        // The settle that waited stands down, and the limit finds it answered.
        XCTAssertNoThrow(try FileManager.default.removeItem(atPath: m.dch.live))
        m.settled()
        drain(m.c)
        XCTAssertFalse(FileManager.default.fileExists(atPath: m.dch.live), "written once")
        p.box.fire()
        quiet(p)
        XCTAssertEqual(p.box.all.count, 2)
    }

    @MainActor func testAnAddsLimit() {
        let m = mac([Self.g("o", "Ops")]), p = peer(m), gate = held(m)
        defer { gate.signal() }
        ask(p, ["--group-edit", "Night", "--add", "--json"])
        XCTAssertTrue(until { stored.count == 2 })
        quiet(p)
        p.box.fire()
        XCTAssertTrue(until { p.box.all.count == 2 })
        XCTAssertEqual(p.box.said, Self.added("Night"), "the list has it")
        gate.signal()
        drain(m.c)
        quiet(p)
        XCTAssertEqual(p.box.all.count, 2, "the late word changes nothing")
        XCTAssertEqual(DchConfigWriter.fileGroupValues(path: m.dch.live), ["Ops =", "Night ="])
    }

    /// Two names, and the same name twice: "exists" says to a start that it can go on, so it waits too.
    @MainActor func testTwoAddsAtOnce() {
        let m = mac([Self.g("o", "Ops")]), a = peer(m), b = peer(m), c = peer(m), gate = held(m)
        defer { gate.signal() }
        ask(a, ["--group-edit", "Night", "--add", "--json"])
        ask(b, ["--group-edit", "Day", "--add", "--json"])
        ask(c, ["--group-edit", "night", "--add", "--json"])
        XCTAssertTrue(until { stored.count == 3 && c.box.waits == [60] })
        for p in [a, b, c] {
            quiet(p)
            XCTAssertEqual(p.box.all, [])
        }
        gate.signal()
        XCTAssertTrue(until { [a, b, c].allSatisfy { $0.box.all.count == 2 } })
        XCTAssertEqual(DchConfigWriter.fileGroupValues(path: m.dch.live), ["Ops =", "Night =", "Day ="])
        XCTAssertEqual([a, b, c].map(\.box.said), [Self.added("Night"), Self.added("Day"), Self.added("night", "exists")])
    }

    /// No line can be written: ok all the same and without the limit, as a rename; the list has the group.
    @MainActor func testAnAddWhoseConfigIsNotWritten() {
        func added(_ what: String, version: [Int]? = [1, 313, 0], _ change: (Mac) -> Void = { _ in }) {
            let m = mac([Self.g("o", "Ops")], version: version), p = peer(m)
            change(m)
            ask(p, ["--group-edit", "Night", "--add", "--json"])
            XCTAssertTrue(until { p.box.all.count == 2 }, what)
            XCTAssertEqual(p.box.said, Self.added("Night"), what)
            XCTAssertEqual(stored.count, 2, what)
        }
        added("no dch", version: nil)
        added("another Prosper has the config") { $0.c.engineOwner = { _ in false } }
        added("no config file") { $0.c.dchConfigPath = { nil } }
        added("a dch shim") { $0.c.actionShim = { DchShimBackend(path: "/x/shim", handshake: nil) } }
    }

    // MARK: - The end of a connection

    @MainActor func testADroppedConnection() {
        let m = mac([Self.g("o", "Ops")], placed: ["api": "Ops"])
        for stop in [false, true] {
            let p = peer(m), was = stored.first?.name ?? "", new = "Night \(stop)", runs = m.dch.renames.count
            ask(p, ["--group-rename", was, new, "--json"])
            XCTAssertTrue(until { stored.first?.name == new })
            p.queue.sync { if stop { p.conn.serverStop() } else { p.conn.close() } }
            m.settled()
            drain(m.c)
            p.box.fire()
            quiet(p)
            XCTAssertEqual(p.box.all, [], "nobody is told")
            XCTAssertEqual(stored.first?.name, new, "the edit stays")
            XCTAssertEqual(m.dch.renames.count, runs + 1, "and dch's rename ran")
            XCTAssertEqual(m.dch.groups(), ["api": new])
        }
        let p = peer(m)
        ask(p, ["--group-edit", "Night true", "--delete", "--json"])
        p.queue.sync { p.conn.close() }   // before main came to it
        quiet(p)
        XCTAssertEqual(stored.map(\.name), ["Night true"], "nobody asks for it any more")
    }

    @MainActor func testACancelAnswersAtOnceAndTheEditStays() {
        let m = mac([Self.g("o", "Ops")]), p = peer(m)
        ask(p, ["--group-rename", "Ops", "Night", "--json"])
        XCTAssertTrue(until { stored.first?.name == "Night" })
        ask(p, ["--group-edit", "Night", "--delete", "--json"])
        XCTAssertEqual(p.box.all, [DchCtl.busy], "one at a time on a connection")
        p.queue.sync { p.conn.ingest(DchFrame.encode(DchFrame.ctlCancel, [])) }
        XCTAssertTrue(until { p.box.all.count == 2 })
        XCTAssertEqual(p.box.said.last, "exit 2 cancel")
        m.settled()
        drain(m.c)
        quiet(p)
        XCTAssertEqual(p.box.all.count, 2, "one end")
        XCTAssertEqual(stored.map(\.name), ["Night"])
        // Before main came to it: not made. The connection is free for the next each time.
        ask(p, ["--group-edit", "Night", "--delete", "--json"])
        p.queue.sync { p.conn.ingest(DchFrame.encode(DchFrame.ctlCancel, [])) }
        XCTAssertTrue(until { p.box.all.count == 3 })
        XCTAssertEqual(p.box.said.last, "exit 2 cancel")
        quiet(p)
        XCTAssertEqual(stored.map(\.name), ["Night"])
        ask(p, ["--group-edit", "Night", "--delete", "--json"])
        p.queue.sync { p.conn.ingest(DchFrame.encode(DchFrame.ctlStdin, [0x61])) }
        XCTAssertTrue(until { p.box.all.count == 4 })
        XCTAssertEqual(p.box.said.last, "exit 2 input", "bytes nobody asked for")
        ask(p, ["--group-edit", "Night", "--delete", "--json"])
        XCTAssertTrue(until { p.box.all.count == 6 })
        XCTAssertEqual(stored, [])
    }

    /// The new name is stored and dch was not told yet: the next start's sync does the rename.
    @MainActor func testAQuitDuringIt() {
        let m = mac([Self.g("o", "Ops")], placed: ["api": "Ops"]), p = peer(m)
        ask(p, ["--group-rename", "Ops", "Night", "--json"])
        XCTAssertTrue(until { stored.first?.name == "Night" })
        let next = AgentIslandController(), dch = m.dch, path = m.dch.live
        next.showsPanel = false
        next.autoAllowOn = { false }
        next.after = { _, _ in }
        next.dchConfigPath = { path }
        next.controlDch = { DchCommand.Binary(path: "/Users/example/bin/dch", version: [1, 313, 0]) }
        next.seedDirs = { [DchCommand.defaultSocketDir] }
        next.runDch = { _, args, env in dch.run(args, env) }
        next.syncDchConfig()
        drain(next)
        XCTAssertEqual(dch.renames, ["Ops>Night"])
        XCTAssertEqual(dch.groups(), ["api": "Night"])
        XCTAssertEqual(DchConfigWriter.fileGroupValues(path: path), ["Night ="])
    }
}
