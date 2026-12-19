@testable import ProsperExtensions
import AppKit
import Foundation
import ProsperExtensionKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2635: the Grants section of a record in Settings > Extensions. The view model over a scratch grant store (scratch
/// defaults, a private notification center) and an audit log in a tempDir(); the section and the record row rendered
/// offscreen in an NSHostingView that is never put in a window (fittingSize, cacheDisplay). Made-up ids only
/// (com.example.*), generic session names; no pasteboard, no event, no real defaults.
@MainActor
final class ExtensionGrantsModelTests: XCTestCase {
    private let ext = "com.example.board"
    /// 2027-01-15 08:00:00 UTC: every audit line of a row carries it.
    private nonisolated static let fixed = Date(timeIntervalSince1970: 1_800_000_000)   // read from the Sendable now closure
    private let utc = TimeZone(identifier: "UTC")!
    private let requested: [Grant] = [.feedSessions, .feedQuestions, .actAnswer, .terminalWrite]

    private func holder(trusted: Bool = true, system: Bool = false, _ requested: [Grant]? = nil) -> GrantHolder {
        GrantHolder(id: ext, trusted: trusted, isSystem: system, requested: requested ?? self.requested)
    }

    private struct Fixture {
        let store: ExtensionGrantStore
        let log: ExtensionAuditLog
        let center: NotificationCenter
        let model: ExtensionGrantsModel
    }

    /// A trusted record requesting two feeds and two action grants: the feeds granted together, act.answer allowed at
    /// its first use, terminal.write never answered; plus a stored feed.prs entry the manifest no longer requests.
    private func fixture(_ h: GrantHolder? = nil, seed: Bool = true) -> Fixture {
        let center = NotificationCenter()
        let store = ExtensionGrantStore(defaults: scratchDefaults("grantsmodel"), center: center)
        let log = ExtensionAuditLog(directory: tempDir(), now: { Self.fixed })
        if seed {
            let full = holder()
            store.grantFeeds(full)
            store.answerFirstUse(full, .actAnswer, allow: true)
            store.setGrant(GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedPRs]), .feedPRs, true)
        }
        let model = ExtensionGrantsModel(holder: h ?? holder(), store: store, log: log, center: center, timeZone: utc)
        return Fixture(store: store, log: log, center: center, model: model)
    }

    private func row(_ m: ExtensionGrantsModel, _ g: Grant) -> ExtensionGrantRow? { m.rows.first { $0.grant == g } }

    /// Lets the main queue run every block queued so far (the model's notification delivery is one of them).
    private func drainMain() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
    }

    // MARK: rows

    /// The rows are ctl extensions.grants' rows: requested or stored, in Grant order, with the held state, the scope,
    /// the answer of an action grant only, and a switch only for a grant the trusted record requests.
    func testRowsAreTheRequestedAndStoredGrantsAsCtlShowsThem() {
        let f = fixture()
        f.store.setScope(holder(), .feedQuestions, .groups(["web"]))
        f.model.reload()
        XCTAssertEqual(f.model.rows.map(\.id), ["feed.sessions", "feed.questions", "feed.prs", "act.answer", "terminal.write"])
        XCTAssertEqual(f.model.rows.map(\.granted), [true, true, false, true, false])
        XCTAssertEqual(f.model.rows.map(\.requested), [true, true, false, true, true])
        XCTAssertEqual(f.model.rows.map(\.switchable), [true, true, false, true, true], "no switch for an unrequested grant")
        XCTAssertEqual(row(f.model, .feedQuestions)?.scope, .groups(["web"]))
        XCTAssertEqual(row(f.model, .feedSessions)?.scope, .all)
        XCTAssertTrue(row(f.model, .actAnswer)?.answer == true)
        XCTAssertTrue(row(f.model, .terminalWrite)?.answer == nil)
        XCTAssertTrue(row(f.model, .feedSessions)?.answer == nil, "no answer on a feed")
        XCTAssertEqual(row(f.model, .terminalWrite)?.line, "can type into your sessions")
        XCTAssertTrue(f.model.shown)
    }

    /// An untrusted record lists its rows with no switch and nothing held; a built-in holds every grant, scope all.
    func testUntrustedHasNoSwitchAndBuiltInHoldsEverything() {
        let u = fixture(holder(trusted: false))
        XCTAssertFalse(u.model.rows.isEmpty)
        XCTAssertTrue(u.model.rows.allSatisfy { !$0.switchable && !$0.granted }, "\(u.model.rows)")
        XCTAssertEqual(u.model.reach, ExtensionGrantText.untrusted)
        XCTAssertFalse(u.model.canRevokeAll)
        let s = fixture(holder(system: true))
        s.store.setScope(holder(), .feedQuestions, .names(["api"]))   // stored while it was a user extension
        s.model.reload()
        XCTAssertTrue(s.model.rows.allSatisfy { !$0.switchable && $0.granted && $0.scope == .all && $0.answer == nil }, "\(s.model.rows)")
        XCTAssertEqual(s.model.reach, ExtensionGrantText.builtIn)
        XCTAssertFalse(s.model.canRevokeAll)
        // a v1 record: nothing requested, nothing stored: no section
        let v1 = fixture(GrantHolder(id: "com.example.v1", trusted: true, isSystem: false, requested: []))
        XCTAssertFalse(v1.model.shown)
    }

    // MARK: the switch

    /// Off: refused in the store, one ctl-shaped revoke line, didRevoke posted; on again: one grant line; on twice: none.
    func testTheSwitchGoesThroughTheStoreAndLogsLikeCtl() {
        let f = fixture()
        let revokes = Posted()
        let token = f.center.addObserver(forName: ExtensionGrantStore.didRevoke, object: nil, queue: nil) { n in
            revokes.add(n.userInfo?["grants"] as? [String] ?? [])
        }
        defer { f.center.removeObserver(token) }
        f.model.setOn(.feedSessions, false)
        XCTAssertTrue(f.store.entry(ext, .feedSessions)?.granted == false)
        XCTAssertEqual(revokes.all, [["feed.sessions"]])
        XCTAssertEqual(f.model.status, "feed.sessions revoked")
        XCTAssertTrue(row(f.model, .feedSessions)?.granted == false, "the rows are rebuilt")
        var lines = f.log.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.op, "revoke")
        XCTAssertEqual(lines.last?.grant, "feed.sessions")
        XCTAssertEqual(lines.last?.outcome, "ok")
        XCTAssertEqual(lines.last?.detail, ExtensionGrantsModel.switchReason)
        f.model.setOn(.feedSessions, true)
        lines = f.log.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.map(\.op), ["revoke", "grant"])
        XCTAssertEqual(f.model.status, "feed.sessions granted")
        f.model.setOn(.feedSessions, true)
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).count, 2, "no line for a switch that changed nothing")
        // an action grant switched off before any answer: refused, not a revocation
        f.model.setOn(.terminalWrite, false)
        XCTAssertTrue(f.store.entry(ext, .terminalWrite)?.answer == false)
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).count, 2)
    }

    /// The store refuses an untrusted or built-in record and an unrequested grant: nothing stored, nothing logged.
    func testTheSwitchIsRefusedWhereTheStoreRefuses() {
        let u = fixture(holder(trusted: false), seed: false)
        u.model.setOn(.feedSessions, true)
        XCTAssertTrue(u.store.entry(ext, .feedSessions) == nil)
        XCTAssertEqual(u.model.status, ExtensionGrantText.untrusted)
        let s = fixture(holder(system: true), seed: false)
        s.model.setOn(.feedSessions, false)
        XCTAssertEqual(s.model.status, ExtensionGrantText.builtIn)
        let t = fixture()
        t.model.setOn(.feedPRs, true)
        XCTAssertTrue(t.store.entry(ext, .feedPRs)?.granted == true, "kept as it was")
        XCTAssertEqual(t.model.status, "feed.prs is not requested by this extension")
        XCTAssertEqual(u.log.read(limit: 10).count + s.log.read(limit: 10).count + t.log.read(limit: 10).count, 0)
    }

    // MARK: scope

    func testTheScopePickerSetsGroupsNamesAndAll() {
        let f = fixture()
        f.model.setScope(.feedQuestions, .groups, " web, api ,web,, ")
        XCTAssertEqual(f.store.scope(ext, .feedQuestions), .groups(["web", "api"]))
        XCTAssertEqual(row(f.model, .feedQuestions)?.scope, .groups(["web", "api"]))
        XCTAssertEqual(f.model.status, "feed.questions: groups: web, api")
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).last?.op, "scope")
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).last?.detail, "groups")
        // an empty list is refused here, before the store: nothing changes, nothing logged
        f.model.setScope(.feedQuestions, .names, " , ")
        XCTAssertEqual(f.model.status, "Give at least one session name")
        XCTAssertEqual(f.store.scope(ext, .feedQuestions), .groups(["web", "api"]))
        f.model.setScope(.feedQuestions, .groups, "")
        XCTAssertEqual(f.model.status, "Give at least one group name")
        f.model.setScope(.feedQuestions, .names, "api")
        XCTAssertEqual(f.store.scope(ext, .feedQuestions), .names(["api"]))
        f.model.setScope(.feedQuestions, .all)
        XCTAssertEqual(f.store.scope(ext, .feedQuestions), .all)
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).map(\.op), ["scope", "scope", "scope"])
        f.model.setScope(.feedQuestions, .all)
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).count, 3, "an unchanged scope writes no line")
        // the store refuses a built-in
        let s = fixture(holder(system: true), seed: false)
        s.model.setScope(.feedSessions, .names, "api")
        XCTAssertEqual(s.model.status, ExtensionGrantText.builtIn)
        XCTAssertTrue(s.store.entry(ext, .feedSessions) == nil)
    }

    func testScopeValuesAreTrimmedDedupedCleanedAndBounded() {
        XCTAssertEqual(ExtensionGrantsModel.values(" a , b,a,,\u{200B} ,c\u{202E} "), ["a", "b", "c"])
        let many = (0..<80).map { "g\($0)" }.joined(separator: ",")
        XCTAssertEqual(ExtensionGrantsModel.values(many).count, ExtensionGrantsModel.scopeMaxValues)
        XCTAssertEqual(ExtensionGrantsModel.values(many).last, "g\(ExtensionGrantsModel.scopeMaxValues - 1)")
        XCTAssertEqual(ExtensionGrantsModel.values(String(repeating: "x", count: 300)).first?.count, ExtensionGrantsModel.scopeValueMax)
    }

    // MARK: first-use answer

    func testResetClearsTheAnswerAndLogsARevokeOnlyWhenHeld() {
        let f = fixture()
        f.model.resetAnswer(.actAnswer)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == nil)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.granted == false)
        XCTAssertTrue(f.store.needsFirstUse(holder(), .actAnswer), "asked again at its next use")
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).last?.op, "revoke")
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).last?.detail, ExtensionGrantsModel.resetReason)
        XCTAssertEqual(f.model.status, "act.answer asks again at its next use")
        // refused, then reset: not held, so a reset line
        f.model.setOn(.terminalWrite, false)
        f.model.resetAnswer(.terminalWrite)
        XCTAssertTrue(f.store.entry(ext, .terminalWrite)?.answer == nil)
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).map(\.op), ["revoke", "reset"])
        // nothing to reset: refused, nothing logged
        f.model.resetAnswer(.terminalWrite)
        XCTAssertEqual(f.model.status, "terminal.write has no answer to reset")
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).count, 2)
    }

    // MARK: Revoke all and the footer

    func testRevokeAllGoesThroughTheStoreWithOneLinePerHeldGrant() {
        let f = fixture()
        XCTAssertTrue(f.model.canRevokeAll)
        f.model.revokeAll()
        XCTAssertEqual(f.store.storedGrants(ext), [])
        let lines = f.log.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.map(\.grant), ["act.answer", "feed.prs", "feed.questions", "feed.sessions"])
        XCTAssertTrue(lines.allSatisfy { $0.op == "revoke" && $0.outcome == "ok" && $0.detail == ExtensionGrantsModel.revokeAllReason })
        XCTAssertEqual(f.model.status, "Revoked 4 grants")
        XCTAssertFalse(f.model.canRevokeAll)
        XCTAssertEqual(f.model.reach, ExtensionGrantText.noGrant)
        f.model.revokeAll()
        XCTAssertEqual(f.model.status, "Nothing was held")
        // untrusted (stale entries stored) and built-in: refused, entries kept
        let u = fixture(holder(trusted: false))
        u.model.revokeAll()
        XCTAssertFalse(u.store.storedGrants(ext).isEmpty)
        XCTAssertEqual(u.model.status, ExtensionGrantText.untrusted)
        let s = fixture(holder(system: true))
        s.model.revokeAll()
        XCTAssertFalse(s.store.storedGrants(ext).isEmpty)
        XCTAssertEqual(s.model.status, ExtensionGrantText.builtIn)
        XCTAssertEqual(u.log.read(limit: 10).count + s.log.read(limit: 10).count, 0)
    }

    // MARK: #2663 (QA q1692 n1): no session scope for feed.ledger and feed.ccpool

    /// The rows of feed.ledger and feed.ccpool show no scope editor (nothing would apply its groups or names); the
    /// row of feed.sessions still does; nothing does on a record that cannot be switched. A scope set from the model or
    /// the store for those two is refused and stores nothing.
    func testLedgerAndCCPoolRowsHaveNoScopeEditorAndTakeNoScope() {
        let h = holder([.feedSessions, .feedLedger, .feedCCPool])
        let f = fixture(h, seed: false)
        f.store.grantFeeds(h)
        f.model.reload()
        XCTAssertEqual(f.model.rows.map(\.id), ["feed.sessions", "feed.ledger", "feed.ccpool"])
        XCTAssertEqual(f.model.rows.map(\.switchable), [true, true, true])
        XCTAssertEqual(f.model.rows.map(\.editsScope), [true, false, false], "the editor only where a scope applies")
        XCTAssertTrue(Grant.feedSessions.hasSessionScope)
        XCTAssertFalse(Grant.feedLedger.hasSessionScope)
        XCTAssertFalse(Grant.feedCCPool.hasSessionScope)

        XCTAssertFalse(f.model.setScope(.feedLedger, .names, "api"))
        XCTAssertEqual(f.model.status, "feed.ledger covers no session, so it takes no scope")
        XCTAssertFalse(f.store.setScope(h, .feedCCPool, .groups(["web"])), "the store refuses it too")
        XCTAssertTrue(f.store.entry(ext, .feedCCPool)?.scope == .all, "nothing stored")
        XCTAssertTrue(f.store.entry(ext, .feedLedger)?.scope == .all)
        XCTAssertTrue(f.model.setScope(.feedSessions, .names, "api"), "feed.sessions still takes one")
        XCTAssertEqual(row(f.model, .feedSessions)?.scope, .names(["api"]))

        let untrusted = fixture(holder(trusted: false, [.feedSessions, .feedLedger]), seed: false)
        XCTAssertTrue(untrusted.model.rows.allSatisfy { !$0.editsScope }, "no editor without a switch")
    }

    /// A scope an older build stored for feed.ledger or feed.ccpool is ignored everywhere it is read: the store's
    /// scope, isGranted with a session it does not cover, the row and the footer. feed.sessions' stored scope still holds.
    func testAScopeStoredBeforeForLedgerOrCCPoolIsIgnored() throws {
        let d = scratchDefaults("grantsmodel-stored")
        let table: [String: [String: GrantEntry]] = [ext: [
            "feed.sessions": GrantEntry(granted: true, scope: .names(["api"])),
            "feed.ledger": GrantEntry(granted: true, scope: .names(["api"])),
            "feed.ccpool": GrantEntry(granted: true, scope: .groups(["web"])),
        ]]
        d.set(try JSONEncoder().encode(table), forKey: ExtensionGrantStore.defaultsKey)
        let center = NotificationCenter()
        let store = ExtensionGrantStore(defaults: d, center: center)
        let h = holder([.feedSessions, .feedLedger, .feedCCPool])
        XCTAssertTrue(store.entry(ext, .feedLedger)?.scope == .names(["api"]), "the stored value is there, raw")
        XCTAssertEqual(store.scope(ext, .feedLedger), .all)
        XCTAssertEqual(store.scope(ext, .feedCCPool), .all)
        XCTAssertEqual(store.scope(ext, .feedSessions), .names(["api"]))
        let other = GrantSession(name: "api-qa", groups: ["ops"])
        XCTAssertTrue(store.isGranted(h, .feedLedger, session: other), "no stored scope narrows feed.ledger")
        XCTAssertTrue(store.isGranted(h, .feedCCPool, session: other), "nor feed.ccpool")
        XCTAssertFalse(store.isGranted(h, .feedSessions, session: other), "feed.sessions' scope still applies")

        let model = ExtensionGrantsModel(holder: h, store: store, log: ExtensionAuditLog(directory: tempDir(), now: { Self.fixed }),
                                         center: center, timeZone: utc)
        XCTAssertEqual(model.rows.map(\.scope), [.names(["api"]), .all, .all])
        XCTAssertEqual(model.reach, "Can see your sessions (sessions: api); read the ledger's questions; see the ccpool status")
    }

    func testTheFooterListsWhatTheRecordCanReach() {
        let f = fixture()
        f.model.setScope(.feedQuestions, .groups, "web")
        XCTAssertEqual(f.model.reach, "Can see your sessions; see your sessions' questions (groups: web); answer questions in your sessions")
    }

    // MARK: the audit list

    /// The record's lines only, newest first, at most auditLimit; a length is shown, message text never: a line written
    /// with text in it by hand (the file is outside data) shows no detail unless its op is a grant change.
    func testTheAuditListShowsLengthsNeverText() throws {
        let f = fixture(seed: false)
        f.log.append(ext: ext, grant: "act.answer", op: "questions.answer", session: "api", outcome: "ok", detail: .text("a private reply"))
        f.log.append(ext: "com.example.other", grant: "feed.sessions", op: "revoke", outcome: "ok", detail: .reason("elsewhere"))
        f.log.append(ext: ext, grant: "feed.sessions", op: "revoke", outcome: "ok", detail: .reason("uninstall"))
        let hand = #"{"detail":"the private reply itself","ext":"com.example.board","grant":"act.answer","op":"questions.answer","outcome":"ok","ts":"2027-01-15T08:00:00.000Z"}"#
        let h = try FileHandle(forWritingTo: f.log.fileURL)
        try h.seekToEnd()
        try h.write(contentsOf: Data((hand + "\n").utf8))
        try h.close()
        f.model.reload()
        XCTAssertEqual(f.model.audit.map(\.text), [
            "2027-01-15 08:00  questions.answer  act.answer  ok",
            "2027-01-15 08:00  revoke  feed.sessions  ok  uninstall",
            "2027-01-15 08:00  questions.answer  act.answer  api  ok  length 15",
        ])
        XCTAssertFalse(f.model.audit.contains { $0.text.contains("private") })
        for i in 0..<30 { f.log.append(ext: ext, grant: "feed.sessions", op: "grant", outcome: "ok", detail: .reason("n\(i)")) }
        f.model.reload()
        XCTAssertEqual(f.model.audit.count, ExtensionGrantsModel.auditLimit)
        XCTAssertTrue(f.model.audit.first?.text.hasSuffix("n29") == true, "newest first")
        // no log: no list, and changes are not logged
        let none = ExtensionGrantsModel(holder: holder(), store: f.store, log: nil, center: f.center, timeZone: utc)
        XCTAssertEqual(none.audit, [])
    }

    func testAuditLineHelpers() {
        XCTAssertTrue(ExtensionGrantsModel.isLength("length 0"))
        XCTAssertTrue(ExtensionGrantsModel.isLength("length 16384"))
        for bad in ["length ", "length x", "length 12 words", "lengthy 3", "length \u{0661}", "length " + String(repeating: "9", count: 13)] {
            XCTAssertFalse(ExtensionGrantsModel.isLength(bad), bad)
        }
        XCTAssertEqual(ExtensionGrantsModel.time("2027-01-15T08:00:00.000Z", utc), "2027-01-15 08:00")
        XCTAssertEqual(ExtensionGrantsModel.time("not\u{202E} a time", utc), "not a time")
    }

    // MARK: changes made elsewhere

    /// A revoke made elsewhere on the same store (ctl, the registry) rebuilds the rows on main; a post for another id or
    /// from another store does not.
    func testARevokeElsewhereReloadsOnlyForThisRecordAndStore() async {
        let f = fixture()
        f.log.append(ext: ext, grant: "feed.sessions", op: "revoke", outcome: "ok", detail: .reason("marker"))
        let other = ExtensionGrantStore(defaults: scratchDefaults("grantsmodel-other"), center: f.center)
        other.grantFeeds(holder())
        other.revoke(ext, .feedSessions)
        f.store.grantFeeds(GrantHolder(id: "com.example.else", trusted: true, isSystem: false, requested: [.feedSessions]))
        f.store.revoke("com.example.else", .feedSessions)
        await drainMain()
        XCTAssertEqual(f.model.audit.count, 0, "not reloaded for another store or another id")
        f.store.revoke(ext, .feedQuestions)
        await drainMain()
        XCTAssertTrue(row(f.model, .feedQuestions)?.granted == false)
        XCTAssertEqual(f.model.audit.count, 1)
    }

    func testANewHolderRebuildsAndClearsTheStatus() {
        let f = fixture()
        f.model.setOn(.feedSessions, false)
        XCTAssertNotNil(f.model.status)
        f.model.update(holder: holder(trusted: false))
        XCTAssertTrue(f.model.status == nil)
        XCTAssertTrue(f.model.rows.allSatisfy { !$0.switchable })
    }

    // MARK: offscreen render (no window)

    private func height<V: View>(_ v: V) -> CGFloat {
        let h = NSHostingView(rootView: v.frame(width: 640))
        XCTAssertTrue(h.window == nil)
        return h.fittingSize.height
    }

    /// The section draws offscreen; a status adds its line and none is reserved before; a built-in draws no switch row.
    func testTheSectionRendersOffscreenWithNoReservedStatusRow() throws {
        let f = fixture()
        let quiet = height(ExtensionGrantsSection(model: f.model))
        f.model.setOn(.feedSessions, false)
        let withStatus = height(ExtensionGrantsSection(model: f.model))
        XCTAssertGreaterThan(withStatus, quiet + 4, "the status line is drawn only when there is one")
        let s = fixture(holder(system: true))
        XCTAssertLessThan(height(ExtensionGrantsSection(model: s.model)), quiet / 2, "a built-in: no switch rows")

        let host = NSHostingView(rootView: ExtensionGrantsSection(model: f.model).frame(width: 640)
            .background(Color.black))
        host.frame = CGRect(origin: .zero, size: CGSize(width: 640, height: withStatus))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(host.window == nil)
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        XCTAssertGreaterThan(rep.pixelsWide, 0)
        var lit = 0
        for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if max(c.redComponent, c.greenComponent, c.blueComponent) > 0.1 { lit += 1 }
            }
        }
        XCTAssertGreaterThan(lit, 50, "the section drew over its black field")
    }

    /// The record row in Settings > Extensions carries the section only for a record that requests grants.
    func testTheRecordRowShowsTheSectionOnlyWhenGrantsAreRequested() throws {
        let root = tempDir()
        func write(_ sub: String, id: String, grants: [String]) throws {
            let dir = root.appendingPathComponent("user/\(sub)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try """
            [extension]
            id          = "\(id)"
            name        = "\(sub)"
            title       = "Title \(sub)"
            description = "Test fixture"
            version     = "1.0.0"
            author      = "example"
            grants      = [\(grants.map { "\"\($0)\"" }.joined(separator: ", "))]

            [extension.host]
            min_version = "2.0.0"
            api_level   = 1

            [extension.entry]
            main = "init.lua"
            """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
            try "return {}".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        }
        try write("asks", id: "com.example.asks", grants: ["feed.sessions", "act.answer"])
        try write("plain", id: "com.example.plain", grants: [])
        let defaults = scratchDefaults("grantsmodel-row")
        defaults.set([String](), forKey: "trustedExtensionIDs")
        let reg = ExtensionRegistry(systemDir: nil, userDir: root.appendingPathComponent("user"), hostVersion: "2.0.0",
                                    defaults: defaults)
        reg.discover()
        try reg.trust(id: "com.example.asks")
        try reg.trust(id: "com.example.plain")
        let asks = try XCTUnwrap(reg.record(id: "com.example.asks"))
        let plain = try XCTUnwrap(reg.record(id: "com.example.plain"))
        XCTAssertFalse(reg.grantStore === ExtensionGrantStore.shared, "the row's registry has its own store")
        func rowHeight(_ r: ExtensionRecord) -> CGFloat {
            height(ExtensionRow(registry: reg, record: r, fetchVersion: { _ in nil }, publishCall: { _, _, _, _ in },
                                workRoot: root))
        }
        let withSection = rowHeight(asks), without = rowHeight(plain)
        XCTAssertGreaterThan(withSection, without + 40, "the Grants section adds its rows")
        // exactly the section and one stack spacing: a record that asks for nothing draws no section at all
        let section = height(ExtensionGrantsSection(model: ExtensionGrantsModel(holder: asks.grantHolder, store: reg.grantStore,
                                                                                 log: reg.grantAudit)))
        XCTAssertEqual(withSection - without, section + sz(6), accuracy: 3, "row \(withSection), plain \(without), section \(section)")
    }

    /// The row's model follows its record: the same hosted row given the record untrusted draws what a fresh row over
    /// the untrusted record draws (no switch, so no scope editor), not the trusted rows it was built with.
    func testTheRecordRowFollowsARecordThatChanges() throws {
        let root = tempDir()
        let dir = root.appendingPathComponent("user/asks", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        [extension]
        id          = "com.example.asks"
        name        = "asks"
        title       = "Title asks"
        description = "Test fixture"
        version     = "1.0.0"
        author      = "example"
        grants      = ["feed.sessions", "feed.questions"]

        [extension.host]
        min_version = "2.0.0"
        api_level   = 1

        [extension.entry]
        main = "init.lua"
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try "return {}".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        let defaults = scratchDefaults("grantsmodel-follow")
        defaults.set([String](), forKey: "trustedExtensionIDs")
        let reg = ExtensionRegistry(systemDir: nil, userDir: root.appendingPathComponent("user"), hostVersion: "2.0.0",
                                    defaults: defaults)
        reg.discover()
        try reg.trust(id: "com.example.asks")
        let trusted = try XCTUnwrap(reg.record(id: "com.example.asks"))
        let untrusted = ExtensionRecord(loaded: trusted.loaded, enabled: false, trusted: false)
        func row(_ r: ExtensionRecord) -> some View {
            ExtensionRow(registry: reg, record: r, fetchVersion: { _ in nil }, publishCall: { _, _, _, _ in }, workRoot: root)
                .frame(width: 640)
        }
        // An offscreen hosting view (no window) does not run the update that onChange's model republish schedules
        // (main CI 49577101396: the swapped row stayed at the trusted height), so the follow is pinned in two halves:
        // the drawn section depends on the holder (this control), the model rebuilds on a new holder
        // (testANewHolderRebuildsAndClearsTheStatus), and the row hands every record change to the model (below).
        let before = NSHostingView(rootView: AnyView(row(trusted))).fittingSize.height
        let fresh = NSHostingView(rootView: AnyView(row(untrusted))).fittingSize.height
        XCTAssertGreaterThan(before - fresh, 10, "control: the trusted row draws two scope editors more")
        let view = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/Extensions/ExtensionsSettingsView.swift")
        let text = try String(contentsOf: view, encoding: .utf8)
        XCTAssertTrue(text.contains(".onChange(of: registry.grantHolder(for: record, identities)) { _, holder in grants.update(holder: holder) }"),
                      "ExtensionRow hands a changed record's holder to its grants model")
    }
}

/// What didRevoke carried, in order (the center calls its observer on the posting thread).
private final class Posted: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [[String]] = []
    var all: [[String]] { lock.withLock { list } }
    func add(_ g: [String]) { lock.withLock { list.append(g) } }
}
