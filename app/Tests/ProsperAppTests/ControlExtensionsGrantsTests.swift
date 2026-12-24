@testable import ProsperExtensions
import AppKit
import ProsperControl
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

/// #2624: ctl extensions.grants / revoke / audit over a fake registry (temp dirs, scratch defaults), a scratch grant
/// store and an audit log in a tempDir(), through ControlExtensions' seams.
@MainActor
final class ControlExtensionsGrantsTests: XCTestCase {
    private var notices: [String] = []
    private var store: ExtensionGrantStore!
    private var audit: ExtensionAuditLog!
    private let revokes = GrantLists()
    private var revoked: [[String]] { revokes.all }

    private func write(_ root: URL, _ sub: String, id: String, system: Bool, grants: [String]) throws {
        let dir = root.appendingPathComponent(sub, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        [extension]
        id          = "\(id)"
        name        = "\(sub.split(separator: "/").last ?? "x")"
        title       = "Title \(sub.split(separator: "/").last ?? "x")"
        description = "Test fixture"
        version     = "1.0.0"
        author      = "example"
        system      = \(system)
        grants      = [\(grants.map { "\"\($0)\"" }.joined(separator: ", "))]

        [extension.host]
        min_version = "2.0.0"
        api_level   = 1

        [extension.entry]
        main = "init.lua"
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try "return {}".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
    }

    /// A built-in, a trusted user extension (feeds granted, act.answer answered) and an untrusted one.
    @discardableResult
    private func fixture() throws -> ExtensionRegistry {
        let root = tempDir()
        try write(root, "system/core", id: "com.example.core", system: true, grants: [])
        try write(root, "user/board", id: "com.example.board", system: false,
                  grants: ["feed.sessions", "feed.questions", "act.answer", "terminal.write"])
        try write(root, "user/stranger", id: "com.example.stranger", system: false, grants: ["feed.sessions"])
        let defaults = scratchDefaults("ctlgrants")
        defaults.set([String](), forKey: "trustedExtensionIDs")
        let reg = ExtensionRegistry(systemDir: root.appendingPathComponent("system"),
                                    userDir: root.appendingPathComponent("user"), hostVersion: "2.0.0", defaults: defaults)
        reg.discover()
        try reg.trust(id: "com.example.board")
        let center = NotificationCenter()
        let seen = revokes
        _ = center.addObserver(forName: ExtensionGrantStore.didRevoke, object: nil, queue: nil) { n in
            seen.add(n.userInfo?["grants"] as? [String] ?? [])
        }
        store = ExtensionGrantStore(defaults: scratchDefaults("ctlgrants-store"), center: center)
        audit = ExtensionAuditLog(directory: tempDir())
        if let board = reg.record(id: "com.example.board") {
            store.grantFeeds(board.grantHolder)
            store.answerFirstUse(board.grantHolder, .actAnswer, allow: true)
        }
        if let stranger = reg.record(id: "com.example.stranger") {
            // stored while it was trusted once: an untrusted record still holds nothing
            store.grantFeeds(GrantHolder(id: stranger.id, trusted: true, isSystem: false, requested: [.feedSessions]))
        }
        let s = store!, a = audit!
        // #2649: the registry's untrust and uninstall drop grants in the same store ctl reads, logged in the same log
        reg.grantStore = s
        reg.grantAudit = a
        ControlExtensions.registry = { reg }
        ControlExtensions.grantStore = { s }
        ControlExtensions.auditLog = { a }
        addTeardownBlock { @MainActor in

            ControlExtensions.registry = { (NSApp?.delegate as? AppDelegate)?.extensionRegistry }
            ControlExtensions.grantStore = { .shared }
            ControlExtensions.auditLog = { .shared }
        }
        return reg
    }

    private func registry() -> ControlRegistry {
        var r = ControlRegistry()
        ControlRegistry.registerExtensions(&r)
        let changes = ControlChanges()
        changes.present = { [weak self] text, _, _ in self?.notices.append(text.text) }
        r.changes = changes
        return r
    }

    private func call(_ reg: ControlRegistry, _ cmd: String, _ args: [String: ControlJSON] = [:]) async -> ControlReply {
        await reg.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args)))
    }

    private func grantRows(_ reply: ControlReply) -> [String: [String: ControlJSON]] {
        guard case .object(let o)? = reply.result, case .array(let list)? = o["grants"] else { return [:] }
        var out: [String: [String: ControlJSON]] = [:]
        for case .object(let g) in list { if case .string(let n)? = g["grant"] { out[n] = g } }
        return out
    }

    // MARK: extensions.grants

    /// #2663 (QA q1692 n1): a scope an older build stored for feed.ccpool (no session scope) shows as all in ctl, as it
    /// does in Settings; feed.questions' stored scope still shows.
    func testGrantsShowsAScopeStoredForCCPoolAsAll() async throws {
        try fixture()
        let d = scratchDefaults("ctlgrants-stored")
        let table: [String: [String: GrantEntry]] = ["com.example.board": [
            "feed.ccpool": GrantEntry(granted: true, scope: .groups(["web"])),
            "feed.questions": GrantEntry(granted: true, scope: .groups(["web"])),
        ]]
        d.set(try JSONEncoder().encode(table), forKey: ExtensionGrantStore.defaultsKey)
        let s = ExtensionGrantStore(defaults: d, center: NotificationCenter())
        ControlExtensions.grantStore = { s }
        let reply = await call(registry(), "extensions.grants", ["id": .string("com.example.board")])
        let rows = grantRows(reply)
        XCTAssertEqual(rows["feed.ccpool"]?["scope"], .object(["kind": .string("all"), "values": .array([])]))
        XCTAssertEqual(rows["feed.questions"]?["scope"], .object(["kind": .string("groups"), "values": .array([.string("web")])]))
    }

    func testGrantsListsTheRequestedGrantsWithStateKindScopeAndAnswer() async throws {
        try fixture()
        store.setScope(GrantHolder(id: "com.example.board", trusted: true, isSystem: false, requested: [.feedQuestions]),
                       .feedQuestions, .groups(["web"]))
        let reply = await call(registry(), "extensions.grants", ["id": .string("com.example.board")])
        XCTAssertTrue(reply.ok, "\(reply)")
        guard case .object(let o)? = reply.result else { return XCTFail("\(reply)") }
        XCTAssertEqual(o["trusted"], .bool(true))
        XCTAssertEqual(o["builtIn"], .bool(false))
        XCTAssertEqual(o["requested"], .array([.string("feed.sessions"), .string("feed.questions"), .string("act.answer"),
                                               .string("terminal.write")]))
        let rows = grantRows(reply)
        XCTAssertEqual(rows.keys.sorted(), ["act.answer", "feed.questions", "feed.sessions", "terminal.write"])
        XCTAssertEqual(rows["feed.sessions"], ["grant": .string("feed.sessions"), "kind": .string("feed"), "requested": .bool(true),
                                               "granted": .bool(true), "scope": .object(["kind": .string("all"), "values": .array([])])])
        XCTAssertEqual(rows["feed.questions"]?["scope"], .object(["kind": .string("groups"), "values": .array([.string("web")])]))
        XCTAssertEqual(rows["act.answer"]?["answer"], .string("allowed"))
        XCTAssertEqual(rows["act.answer"]?["kind"], .string("action"))
        XCTAssertEqual(rows["terminal.write"]?["granted"], .bool(false))
        XCTAssertEqual(rows["terminal.write"]?["answer"], .null, "not answered yet")
        XCTAssertTrue(notices.isEmpty, "a read changes nothing")
    }

    func testGrantsOfAnUntrustedAndABuiltInExtension() async throws {
        try fixture()
        let reg = registry()
        let stranger = await call(reg, "extensions.grants", ["id": .string("com.example.stranger")])
        XCTAssertEqual(grantRows(stranger)["feed.sessions"]?["granted"], .bool(false), "untrusted holds nothing, stored or not")
        let core = await call(reg, "extensions.grants", ["id": .string("com.example.core")])
        guard case .object(let o)? = core.result else { return XCTFail("\(core)") }
        XCTAssertEqual(o["builtIn"], .bool(true))
        XCTAssertEqual(grantRows(core).count, 0, "a built-in requests nothing here; it holds all implicitly")
        let unknown = await call(reg, "extensions.grants", ["id": .string("com.example.nope")])
        XCTAssertTrue(unknown.error?.contains("unknown extension") == true, "\(unknown)")
        let missing = await call(reg, "extensions.grants")
        XCTAssertFalse(missing.ok)
    }

    // MARK: extensions.revoke

    func testRevokeTakesTheGrantPostsLogsAndUndoPutsItBack() async throws {
        let ext = try fixture()
        let reg = registry()
        let reply = await call(reg, "extensions.revoke", ["id": .string("com.example.board"), "grant": .string("act.answer")])
        XCTAssertTrue(reply.ok, "\(reply)")
        guard let board = ext.record(id: "com.example.board") else { return XCTFail("gone") }
        XCTAssertFalse(store.isGranted(board.grantHolder, .actAnswer))
        XCTAssertTrue(store.isGranted(board.grantHolder, .feedSessions), "only that grant")
        XCTAssertEqual(grantRows(reply)["act.answer"]?["granted"], .bool(false), "the reply is the grants after")
        XCTAssertEqual(revoked, [["act.answer"]], "the revocation notification went out")
        XCTAssertEqual(audit.read(limit: 10).last?.op, "revoke")
        XCTAssertEqual(audit.read(limit: 10).last?.grant, "act.answer")
        XCTAssertEqual(audit.read(limit: 10).last?.ext, "com.example.board")
        XCTAssertEqual(reg.changes.entries.last?.command, "extensions.revoke")
        XCTAssertEqual(notices.count, 1)

        XCTAssertTrue(reg.changes.undo(reg.changes.entries.last?.id ?? -1))
        XCTAssertTrue(store.isGranted(board.grantHolder, .actAnswer), "Undo restores it")
        XCTAssertEqual(store.entry("com.example.board", .actAnswer)?.answer, true, "with its answer")
        XCTAssertEqual(audit.read(limit: 10).last?.op, "restore")
        XCTAssertEqual(revoked.count, 1, "a restore posts no revocation")
        XCTAssertEqual(notices.count, 1, "a restore that worked says nothing more")
    }

    /// Revokes act.answer from the board through ctl; returns the ctl registry and the change's id.
    private func revokeAnswer() async throws -> (ControlRegistry, Int) {
        let reg = registry()
        let reply = await call(reg, "extensions.revoke", ["id": .string("com.example.board"), "grant": .string("act.answer")])
        XCTAssertTrue(reply.ok, "\(reply)")
        return (reg, reg.changes.entries.last?.id ?? -1)
    }

    /// The board's act.answer as a revoke left it (off, unanswered), the notice saying nothing was restored, no restore line.
    private func assertNothingRestored(_ ext: ExtensionRegistry, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(store.entry("com.example.board", .actAnswer)?.granted ?? false, false, file: file, line: line)
        XCTAssertTrue(store.entry("com.example.board", .actAnswer)?.answer == nil, "no old answer back", file: file, line: line)
        if let rec = ext.record(id: "com.example.board") {
            XCTAssertFalse(store.isGranted(rec.grantHolder, .actAnswer), file: file, line: line)
        }
        XCTAssertTrue(notices.last?.contains("act.answer not restored") == true, "\(notices)", file: file, line: line)
        XCTAssertFalse(audit.read(limit: 50).contains { $0.op == "restore" }, "no restore line", file: file, line: line)
    }

    /// #2649 (QA n3): untrust then trust again between the revoke and its Undo: a re-trust starts with no grant, so the
    /// Undo puts nothing back and says so.
    func testUndoAfterUntrustAndReTrustRestoresNothing() async throws {
        let ext = try fixture()
        let (reg, change) = try await revokeAnswer()
        try ext.untrust(id: "com.example.board")
        try ext.trust(id: "com.example.board")
        XCTAssertFalse(reg.changes.undo(change))
        XCTAssertEqual(reg.changes.entries.last?.undone, false)
        assertNothingRestored(ext)
        XCTAssertEqual(store.storedGrants("com.example.board"), [], "nothing came back, feeds included")
        guard let rec = ext.record(id: "com.example.board") else { return XCTFail("gone") }
        XCTAssertTrue(store.needsFirstUse(rec.grantHolder, .actAnswer), "asked again at first use")
    }

    /// #2649 (QA n3): the record still untrusted at Undo time: nothing put back.
    func testUndoWhileUntrustedRestoresNothing() async throws {
        let ext = try fixture()
        let (reg, change) = try await revokeAnswer()
        // untrusted without the registry's untrust (no revokeAll): only the trust check stands in the way
        ext.record(id: "com.example.board")?.trusted = false
        XCTAssertFalse(reg.changes.undo(change))
        XCTAssertEqual(reg.changes.entries.last?.undone, false)
        assertNothingRestored(ext)
        XCTAssertEqual(store.storedGrants("com.example.board"), ["act.answer", "feed.questions", "feed.sessions"],
                       "the other entries untouched")
    }

    /// #2649 (QA n3): the record gone at Undo time (its folder moved away, no uninstall): nothing put back.
    func testUndoWhenTheRecordIsGoneRestoresNothing() async throws {
        let ext = try fixture()
        let (reg, change) = try await revokeAnswer()
        let off = await call(reg, "extensions.disable", ["id": .string("com.example.board")]), disabled = reg.changes.entries.last?.id ?? -1
        XCTAssertTrue(off.ok, "\(off)")
        guard let dir = ext.directory(id: "com.example.board") else { return XCTFail("no folder") }
        try FileManager.default.moveItem(at: dir, to: tempDir().appendingPathComponent("board", isDirectory: true))
        ext.discover()
        XCTAssertTrue(ext.record(id: "com.example.board") == nil, "the record is gone")
        XCTAssertFalse(reg.changes.undo(disabled), "nothing to turn on")
        XCTAssertFalse(reg.changes.undo(change))
        XCTAssertEqual(reg.changes.entries.last?.undone, false)
        assertNothingRestored(ext)
    }

    /// #2649 (QA n1): an uninstall writes one revoke line per grant it dropped, reason uninstall.
    func testUninstallLogsOneRevokeLinePerHeldGrant() async throws {
        let ext = try fixture()
        try await ext.uninstall(id: "com.example.board")
        let lines = audit.read(ext: "com.example.board", limit: 50)
        XCTAssertEqual(lines.map(\.grant), ["act.answer", "feed.questions", "feed.sessions"])
        XCTAssertEqual(lines.map(\.detail), [String?](repeating: "uninstall", count: 3))
        XCTAssertEqual(lines.map(\.op), [String](repeating: "revoke", count: 3))
        let reply = await call(registry(), "extensions.audit", ["id": .string("com.example.board")])
        guard case .object(let o)? = reply.result, case .array(let rows)? = o["entries"] else { return XCTFail("\(reply)") }
        XCTAssertEqual(rows.count, 3, "ctl extensions.audit reads them")
    }

    func testRevokeRefusalsChangeNothing() async throws {
        try fixture()
        let reg = registry()
        let cases: [([String: ControlJSON], String)] = [
            (["id": .string("com.example.board"), "grant": .string("feed.everything")], "unknown grant"),
            (["id": .string("com.example.board"), "grant": .string("terminal.write")], "does not hold terminal.write"),
            (["id": .string("com.example.board"), "grant": .string("feed.prs")], "does not hold feed.prs"),
            (["id": .string("com.example.stranger"), "grant": .string("feed.sessions")], "does not hold feed.sessions"),
            (["id": .string("com.example.core"), "grant": .string("feed.sessions")], "is built in"),
            (["id": .string("com.example.nope"), "grant": .string("feed.sessions")], "unknown extension"),
            (["id": .string("com.example.board")], "argument 'grant'"),
        ]
        for (args, want) in cases {
            let reply = await call(reg, "extensions.revoke", args)
            XCTAssertFalse(reply.ok, want)
            XCTAssertTrue(reply.error?.contains(want) == true, "\(want): \(reply)")
        }
        XCTAssertTrue(reg.changes.entries.isEmpty)
        XCTAssertTrue(notices.isEmpty)
        XCTAssertTrue(revoked.isEmpty)
        XCTAssertEqual(audit.read(limit: 10).count, 0, "a refusal is not logged as a revoke")
        XCTAssertEqual(store.entry("com.example.stranger", .feedSessions)?.granted, true, "its stored row untouched")
    }

    // MARK: extensions.audit

    func testAuditReadsTheLogFilteredAndLimited() async throws {
        try fixture()
        audit.append(ext: "com.example.board", grant: "act.answer", op: "questions.answer", session: "api", outcome: "ok",
                     detail: .text("some answer"))
        audit.append(ext: "com.example.other", grant: "feed.prs", op: "subscribe", outcome: "ok")
        audit.append(ext: "com.example.board", grant: "feed.sessions", op: "subscribe", outcome: "refused")
        let reg = registry()
        let all = await call(reg, "extensions.audit")
        guard case .object(let o)? = all.result, case .array(let rows)? = o["entries"] else { return XCTFail("\(all)") }
        XCTAssertEqual(rows.count, 3)
        guard case .object(let first)? = rows.first else { return XCTFail("\(rows)") }
        XCTAssertEqual(first["session"], .string("api"))
        XCTAssertEqual(first["detail"], .string("length 11"))
        XCTAssertEqual(first["outcome"], .string("ok"))

        let board = await call(reg, "extensions.audit", ["id": .string("com.example.board"), "limit": .number(1)])
        guard case .object(let b)? = board.result, case .array(let brows)? = b["entries"] else { return XCTFail("\(board)") }
        XCTAssertEqual(brows.count, 1)
        guard case .object(let last)? = brows.last else { return XCTFail("\(brows)") }
        XCTAssertEqual(last["grant"], .string("feed.sessions"))
        XCTAssertTrue(last["session"] == nil, "absent stays absent")
        XCTAssertTrue(notices.isEmpty)
    }

    /// #2661 (QA q1677 r3): a coalesced refused line's `dropped` count is in the reply; a line without one has no
    /// `dropped` key, nor does an edited line whose count is 0 or less.
    func testAuditCarriesDroppedWhenPresent() async throws {
        try fixture()
        let lines = [
            #"{"ts":"2026-01-01T00:00:00.000Z","ext":"com.example.board","grant":"feed.prs","op":"prs.list","outcome":"refused","detail":"not_granted","dropped":5}"#,
            #"{"ts":"2026-01-01T00:00:01.000Z","ext":"com.example.board","grant":"feed.prs","op":"prs.list","outcome":"refused","detail":"not_granted"}"#,
            #"{"ts":"2026-01-01T00:00:02.000Z","ext":"com.example.board","grant":"feed.prs","op":"prs.list","outcome":"refused","dropped":0}"#,
            #"{"ts":"2026-01-01T00:00:03.000Z","ext":"com.example.board","grant":"feed.prs","op":"prs.list","outcome":"refused","dropped":-3}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: audit.fileURL)
        let reply = await call(registry(), "extensions.audit")
        guard case .object(let o)? = reply.result, case .array(let rows)? = o["entries"] else { return XCTFail("\(reply)") }
        XCTAssertEqual(rows.count, 4)
        let dropped = rows.map { r -> ControlJSON? in
            guard case .object(let row) = r else { return .string("not an object") }
            return row["dropped"]
        }
        XCTAssertEqual(dropped, [.number(5), nil, nil, nil])
        XCTAssertTrue(registry().commands["extensions.audit"]?.summary.contains("dropped") == true, "describe names it")
    }

    func testAuditDefaultLimitIsAHundred() async throws {
        try fixture()
        for i in 0..<105 { audit.append(ext: "e", grant: "g", op: "op\(i)", outcome: "ok") }
        let reply = await call(registry(), "extensions.audit")
        guard case .object(let o)? = reply.result, case .array(let rows)? = o["entries"] else { return XCTFail("\(reply)") }
        XCTAssertEqual(rows.count, 100)
        guard case .object(let last)? = rows.last else { return XCTFail("\(rows)") }
        XCTAssertEqual(last["op"], .string("op104"))
    }

    func testAuditRefusesABadLimitAndId() async throws {
        try fixture()
        let reg = registry()
        for bad in [ControlJSON.number(0), .number(-1), .number(1.5), .number(10_001), .string("5")] {
            let reply = await call(reg, "extensions.audit", ["limit": bad])
            XCTAssertTrue(reply.error?.contains("argument 'limit'") == true, "\(bad): \(reply)")
        }
        let max = await call(reg, "extensions.audit", ["limit": .number(10_000)])
        XCTAssertTrue(max.ok, "\(max)")
        let badID = await call(reg, "extensions.audit", ["id": .number(3)])
        XCTAssertTrue(badID.error?.contains("argument 'id'") == true, "\(badID)")
    }

    func testDescribeMarksRevokeAsTheOnlyWrite() {
        let cmds = registry().commands
        XCTAssertEqual(cmds["extensions.revoke"]?.mutates, true)
        XCTAssertEqual(cmds["extensions.grants"]?.mutates, false)
        XCTAssertEqual(cmds["extensions.audit"]?.mutates, false)
        XCTAssertEqual(cmds["extensions.revoke"]?.args["grant"]?.required, true)
        XCTAssertEqual(cmds["extensions.grants"]?.args["id"]?.required, true)
        XCTAssertEqual(cmds["extensions.audit"]?.args["id"]?.required, false)
    }
}

/// The grant lists `didRevoke` carried, in order (posted on whatever thread revokes).
private final class GrantLists: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [[String]] = []
    var all: [[String]] { lock.withLock { list } }
    func add(_ g: [String]) { lock.withLock { list.append(g) } }
}
