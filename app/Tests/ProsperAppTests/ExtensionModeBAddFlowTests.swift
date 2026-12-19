@testable import ProsperExtensions
import AppKit
@testable import ProsperEngineKernel
import Foundation
import ProsperExtensionKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2653: the mode (b) enable sheet's lines, Settings > Extensions' Add an App… flow, the first-use strip and the scope
/// picker's reset (QA q1648 n1). Offscreen only: the app is a fake bundle (an Info.plist in a tempDir()), the panel and
/// the signature are fakes, the stores are on scratch defaults with their own notification center, the audit log is
/// in a tempDir(); views render in an NSHostingView never put in a window. No NSOpenPanel, no pasteboard, no event.
@MainActor
final class ExtensionModeBAddFlowTests: XCTestCase {
    private let ext = "com.example.board"
    private let appID = "io.example.Board"
    private let team = "ABCDE12345"
    private let hashA = String(repeating: "ab", count: 20)
    private let requested: [Grant] = [.feedSessions, .terminalRead, .actAnswer, .terminalWrite]
    private nonisolated static let fixed = Date(timeIntervalSince1970: 1_800_000_000)   // read from the Sendable now closure

    private func holder(trusted: Bool = true, _ requested: [Grant]? = nil) -> GrantHolder {
        GrantHolder(id: ext, trusted: trusted, isSystem: false, requested: requested ?? self.requested)
    }

    /// A fake app bundle: `<dir>/Board.app/Contents/Info.plist` with the bundle id and, unless nil, a ProsperExtension dict.
    private func app(bundleID: String? = nil, manifest: [String: Any]? = nil, plain: Bool = false) throws -> URL {
        let url = tempDir().appendingPathComponent("Board.app", isDirectory: true)
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var dict: [String: Any] = ["CFBundleIdentifier": bundleID ?? appID, "CFBundleName": "Board"]
        if !plain { dict["ProsperExtension"] = manifest ?? ["id": ext, "api_level": 2, "grants": ["feed.sessions"]] }
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }

    private final class Calls {
        var picks = 0
        var signatures: [URL] = []
    }

    private struct Fixture {
        let flow: ModeBAddFlow
        let identities: ModeBIdentityStore
        let grants: ExtensionGrantStore
        let log: ExtensionAuditLog
        let center: NotificationCenter
        let calls: Calls
    }

    private func fixture(pick: URL? = nil, signature: ModeBAppSignature?, found: GrantHolder? = nil,
                         title: String = "Board") -> Fixture {
        let center = NotificationCenter()
        let identities = ModeBIdentityStore(store: scratchDefaults("modeb-add-ids"), center: center)
        let grants = ExtensionGrantStore(defaults: scratchDefaults("modeb-add-grants"), center: center)
        let log = ExtensionAuditLog(directory: tempDir(), now: { Self.fixed })
        let calls = Calls()
        let h = found ?? holder()
        let ext = self.ext
        let flow = ModeBAddFlow(identities: identities, grants: grants, log: log,
                                pick: { calls.picks += 1; return pick },
                                signature: { calls.signatures.append($0); return signature },
                                lookup: { $0 == ext ? (title: title, holder: h) : nil })
        return Fixture(flow: flow, identities: identities, grants: grants, log: log, center: center, calls: calls)
    }

    /// Another team than Prosper's, its pin met (a local build signed with the author's own Developer ID).
    private var teamSig: ModeBAppSignature { ModeBAppSignature(identifier: appID, teamID: team, cdhashes: [hashA], teamVerified: true) }
    private var adHocSig: ModeBAppSignature { ModeBAppSignature(identifier: appID, teamID: nil, cdhashes: [hashA]) }

    // MARK: the sheet's lines

    /// One ExtensionGrantText.line per requested grant; an unanswered action grant reads "asks at first use", an answered
    /// one does not; feeds are not first-use lines.
    func testSheetLinesAreTheGrantsSectionLinesAndActionsAskAtFirstUse() {
        let store = ExtensionGrantStore(defaults: scratchDefaults("modeb-lines"), center: NotificationCenter())
        let r = ModeBRecord(id: ext, title: "Board", identity: ModeBIdentity(appBundleID: appID, route: .marketplace, teamID: team),
                            holder: holder())
        var m = ModeBEnableSheetModel(record: r, grants: store)
        XCTAssertEqual((m.reads + m.writes).map(\.text), [Grant.feedSessions, .terminalRead, .actAnswer, .terminalWrite].map(ExtensionGrantText.line))
        XCTAssertEqual(m.reads.map(\.firstUse), [false, false])
        XCTAssertEqual(m.writes.map(\.firstUse), [true, true])
        store.answerFirstUse(holder(), .actAnswer, allow: true)
        m = ModeBEnableSheetModel(record: r, grants: store)
        XCTAssertEqual(m.writes.map(\.firstUse), [false, true], "answered: no longer asks")
        XCTAssertEqual(m.writes.map(\.on), [true, false])
        XCTAssertEqual(ModeBEnableSheetModel.firstUseNote, "asks at first use")
    }

    /// QA q1649 n5: the title and bundle id are outside data: unseen scalars dropped, the title cut.
    func testSheetCleansTheTitleAndBundleID() {
        let store = ExtensionGrantStore(defaults: scratchDefaults("modeb-clean"), center: NotificationCenter())
        let raw = "Bo\u{202E}ard\n" + String(repeating: "x", count: 200)
        let r = ModeBRecord(id: ext, title: raw,
                            identity: ModeBIdentity(appBundleID: "io.example.\u{200B}Board", route: .sideLoad, cdhashes: [hashA]),
                            holder: holder())
        let m = ModeBEnableSheetModel(record: r, grants: store)
        XCTAssertEqual(m.title, OutsideText.shown(raw, max: ModeBEnableSheetModel.titleMax))
        XCTAssertFalse(m.title.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\n" }, m.title)
        XCTAssertLessThanOrEqual(m.title.count, ModeBEnableSheetModel.titleMax)
        XCTAssertEqual(m.bundleID, "io.example.Board")
        XCTAssertEqual(m.source, "Not from the Marketplace")
        let h = NSHostingView(rootView: ModeBEnableSheet(model: m, onEnable: {}, onCancel: {}))
        XCTAssertGreaterThan(h.fittingSize.height, 0)
    }

    // MARK: the add flow

    /// QA q1661 n1: an app signed by another team than Prosper's (a local build of the author's own app) is a side-load
    /// that keeps its team for the pin: the team pin of route 1, shown "Not from the Marketplace (Team <id>)". Enable
    /// writes it through the store (didChange posted), grants the feeds, and logs one grant line per feed as the Grants
    /// section does.
    func testAnotherTeamIsASideLoadThatKeepsItsTeam() throws {
        let url = try app()
        let f = fixture(pick: url, signature: teamSig)
        let changed = ChangedIDs()
        let token = f.center.addObserver(forName: ModeBIdentityStore.didChange, object: f.identities, queue: nil) {
            changed.add($0.userInfo?["id"] as? String ?? "")
        }
        defer { f.center.removeObserver(token) }
        f.flow.add()
        XCTAssertEqual(f.calls.picks, 1)
        XCTAssertEqual(f.calls.signatures.last, url)
        XCTAssertTrue(f.flow.status == nil, f.flow.status ?? "")
        let c = try XCTUnwrap(f.flow.pending)
        let side = ModeBIdentity(appBundleID: appID, route: .sideLoad, teamID: team)
        XCTAssertEqual(c.record.identity.peer, side)
        XCTAssertEqual(c.model.source, "Not from the Marketplace (Team \(team))")
        XCTAssertEqual(ExtensionPeerRequirement.text(for: side),
                       "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(appID)\"")
        let withHashes = ModeBIdentity(appBundleID: appID, route: .sideLoad, teamID: team, cdhashes: [hashA])
        XCTAssertEqual(ExtensionPeerRequirement.text(for: withHashes), ExtensionPeerRequirement.text(for: side), "the team wins")
        let badTeam = ModeBIdentity(appBundleID: appID, route: .sideLoad, teamID: "short", cdhashes: [hashA])
        XCTAssertTrue(ExtensionPeerRequirement.text(for: badTeam) == nil, "a bad team is never pinned to its cdhash instead")
        XCTAssertTrue(f.identities.identity(ext) == nil, "nothing written before Enable")
        f.flow.enable()
        XCTAssertTrue(f.flow.pending == nil)
        XCTAssertEqual(f.identities.identity(ext)?.peer, side)
        XCTAssertEqual(ModeBAppLine.text(side), "App: \(appID), Not from the Marketplace (Team \(team))")
        let dirty = ModeBIdentity(appBundleID: appID, route: .sideLoad, teamID: "ABC\u{202E}DE12345")
        XCTAssertEqual(ModeBEnableSheetModel.sourceText(dirty), "Not from the Marketplace (Team ABCDE12345)", "the team is cleaned")
        XCTAssertEqual(changed.all, [ext])
        XCTAssertTrue(f.grants.isGranted(holder(), .feedSessions))
        XCTAssertFalse(f.grants.isGranted(holder(), .actAnswer), "action grants wait for their first use")
        let lines = f.log.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.op, "grant")
        XCTAssertEqual(lines.last?.grant, "feed.sessions")
        XCTAssertEqual(lines.last?.detail, ModeBAddFlow.enableReason)
    }

    /// QA q1661 n1: only Prosper's own team (which only a Marketplace build carries, route 1) makes a route marketplace
    /// identity, shown as from the Marketplace (#2653 sourceText).
    func testProsperTeamAppIsMarketplace() throws {
        let host = ProsperExtensionXPC.hostTeamID
        let f = fixture(pick: try app(), signature: ModeBAppSignature(identifier: appID, teamID: host, cdhashes: [hashA],
                                                                       teamVerified: true))
        f.flow.add()
        let c = try XCTUnwrap(f.flow.pending)
        let market = ModeBIdentity(appBundleID: appID, route: .marketplace, teamID: host)
        XCTAssertEqual(c.record.identity.peer, market)
        XCTAssertEqual(c.model.source, "From the Marketplace")
        f.flow.enable()
        XCTAssertEqual(f.identities.identity(ext)?.peer, market)
        XCTAssertEqual(ModeBAppLine.text(market), "App: \(appID), From the Marketplace")   // #2653: the line shows the source
    }

    /// QA q1661 n2: a team the code does not meet the pin of (a self-signed certificate naming any team, Prosper's
    /// included) is refused, after the signature is read, and nothing is written.
    func testAFakedTeamIsRefused() throws {
        let url = try app()
        for t in [team, ProsperExtensionXPC.hostTeamID] {
            let f = fixture(signature: ModeBAppSignature(identifier: appID, teamID: t, cdhashes: [hashA]))
            f.flow.prepare(url)
            XCTAssertTrue(f.flow.pending == nil, t)
            XCTAssertEqual(f.flow.status, ModeBAddFlow.Refusal.teamMismatch.text, t)
            XCTAssertEqual(f.calls.signatures.count, 1, t)
            XCTAssertTrue(f.identities.identity(ext) == nil, t)
        }
        XCTAssertEqual(ModeBAddFlow.Refusal.teamMismatch.text, "Not added: the app's signature does not match its team.")
    }

    /// An ad-hoc app (no team, nothing to verify): a side-load pinned to its cdhash, labelled "Not from the
    /// Marketplace"; Remove clears it.
    func testAdHocAppIsASideLoadAndRemoveClearsIt() throws {
        let f = fixture(pick: try app(), signature: adHocSig)
        XCTAssertFalse(adHocSig.teamVerified)
        f.flow.add()
        let c = try XCTUnwrap(f.flow.pending)
        XCTAssertEqual(c.model.source, "Not from the Marketplace")
        f.flow.enable()
        let side = ModeBIdentity(appBundleID: appID, route: .sideLoad, cdhashes: [hashA])
        XCTAssertEqual(f.identities.identity(ext)?.peer, side)
        XCTAssertEqual(ExtensionPeerRequirement.text(for: side), "identifier \"\(appID)\" and (cdhash H\"\(hashA)\")")
        XCTAssertEqual(ModeBAppLine.text(try XCTUnwrap(f.identities.identity(ext))),
                       "App: \(appID), Not from the Marketplace")
        f.flow.remove(ext)
        XCTAssertTrue(f.identities.identity(ext) == nil)
    }

    /// QA q1661 n6: a symlinked Info.plist is measured where it points: an oversize target is refused (attributesOfItem
    /// on the link would measure the link); a small target is read.
    func testASymlinkedOversizePlistIsRefused() throws {
        func linkedApp(padding: Int) throws -> URL {
            let dir = tempDir()
            var dict: [String: Any] = ["CFBundleIdentifier": appID, "ProsperExtension": ["id": ext]]
            dict["Padding"] = String(repeating: "x", count: padding)
            let target = dir.appendingPathComponent("elsewhere.plist")
            try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0).write(to: target)
            let contents = dir.appendingPathComponent("Board.app/Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: contents.appendingPathComponent("Info.plist"), withDestinationURL: target)
            return dir.appendingPathComponent("Board.app", isDirectory: true)
        }
        let big = try linkedApp(padding: ModeBAddFlow.plistMaxBytes + 1)
        XCTAssertEqual(ModeBAddFlow.manifest(big), .failure(.notAnApp))
        let small = try linkedApp(padding: 10)
        XCTAssertEqual(ModeBAddFlow.manifest(small), .success(ModeBAddFlow.AppManifest(bundleID: appID, extensionID: ext, grants: [])))
    }

    /// QA q1661 n3 and n4: sessions.stop says it has no undo (doc section 4), on the sheet and on the first-use strip;
    /// every write line reads "can …", the helper's included.
    func testGrantLinesSayNoUndoAndCan() {
        XCTAssertEqual(ExtensionGrantText.line(.actSessionsStop), "can stop sessions (no undo)")
        XCTAssertEqual(ExtensionFirstUseModel.text(title: "Board", .actSessionsStop), "Allow Board to stop sessions (no undo)?")
        XCTAssertEqual(ExtensionGrantText.line(.systemHelper), "can run its helper, which acts with Prosper's own macOS "
                       + "permissions (Accessibility, Screen Recording, automation and more)")   // QA q1711 n2
        for g in Grant.allCases where ModeBEnableSheetModel.isWrite(g) {
            XCTAssertTrue(ExtensionGrantText.line(g).hasPrefix("can "), g.rawValue)
        }
    }

    /// Cancel and a cancelled panel write nothing.
    func testCancelWritesNothing() throws {
        let none = fixture(pick: nil, signature: teamSig)
        none.flow.add()
        XCTAssertTrue(none.flow.pending == nil)
        XCTAssertTrue(none.calls.signatures.isEmpty, "no panel answer: nothing read")
        let f = fixture(pick: try app(), signature: teamSig)
        f.flow.add()
        XCTAssertTrue(f.flow.pending != nil)
        f.flow.cancel()
        XCTAssertTrue(f.flow.pending == nil)
        XCTAssertTrue(f.identities.identity(ext) == nil)
        XCTAssertFalse(f.grants.isGranted(holder(), .feedSessions))
    }

    /// An app with no ProsperExtension manifest (or one without an id) is refused, before its signature is read.
    func testAppWithNoManifestIsRefused() throws {
        let f = fixture(signature: teamSig)
        f.flow.prepare(try app(plain: true))
        XCTAssertTrue(f.flow.pending == nil)
        XCTAssertEqual(f.flow.status, ModeBAddFlow.Refusal.noManifest.text)
        f.flow.prepare(try app(manifest: ["api_level": 2]))
        XCTAssertEqual(f.flow.status, ModeBAddFlow.Refusal.noManifest.text)
        XCTAssertTrue(f.calls.signatures.isEmpty)
        f.flow.prepare(tempDir().appendingPathComponent("Missing.app"))
        XCTAssertEqual(f.flow.status, ModeBAddFlow.Refusal.notAnApp.text)
    }

    /// Prosper's own id or one under it (eu.illegible.prosper.*) is refused, before the signature is read.
    func testAnIdUnderProspersNamespaceIsRefused() throws {
        for id in ["eu.illegible.prosper", "eu.illegible.prosper.extensions.board"] {
            let sig = ModeBAppSignature(identifier: id, teamID: team, cdhashes: [])
            let f = fixture(signature: sig)
            f.flow.prepare(try app(bundleID: id))
            XCTAssertTrue(f.flow.pending == nil, id)
            XCTAssertEqual(f.flow.status, ModeBAddFlow.Refusal.bundleID(id).text)
            XCTAssertTrue(f.calls.signatures.isEmpty, id)
        }
    }

    /// The signature checks: unreadable, another identifier, a team or hash that cannot be pinned.
    func testSignatureRefusals() throws {
        let url = try app()
        let cases: [(ModeBAppSignature?, ModeBAddFlow.Refusal)] = [
            (nil, .unsigned),
            (ModeBAppSignature(identifier: "io.example.Other", teamID: team, cdhashes: []), .identifierMismatch),
            (ModeBAppSignature(identifier: appID, teamID: "short", cdhashes: [], teamVerified: true), .notPinnable),
            (ModeBAppSignature(identifier: appID, teamID: nil, cdhashes: []), .notPinnable),
        ]
        for (sig, refusal) in cases {
            let f = fixture(signature: sig)
            f.flow.prepare(url)
            XCTAssertTrue(f.flow.pending == nil, "\(refusal)")
            XCTAssertEqual(f.flow.status, refusal.text)
        }
    }

    /// The record: an app whose manifest id names an untrusted installed extension is refused. #2658: one that names no
    /// installed extension is a native-only record (ExtensionModeBNativeTests).
    func testAnInstalledExtensionMustBeTrusted() throws {
        let other = fixture(signature: teamSig)
        other.flow.prepare(try app(manifest: ["id": "com.example.other"]))
        XCTAssertTrue(other.flow.status == nil, other.flow.status ?? "")
        XCTAssertEqual(other.flow.pending?.record.id, "com.example.other")
        let untrusted = fixture(signature: teamSig, found: holder(trusted: false))
        untrusted.flow.prepare(try app())
        XCTAssertTrue(untrusted.flow.pending == nil)
        XCTAssertEqual(untrusted.flow.status, ModeBAddFlow.Refusal.untrusted("Board").text)
    }

    /// The Remove the row uses: clears a held identity; with none, nothing is posted.
    func testStaticRemovePostsOnlyWhenThereIsAnIdentity() {
        let center = NotificationCenter()
        let ids = ModeBIdentityStore(store: scratchDefaults("modeb-remove"), center: center)
        let posts = ChangedIDs()
        let token = center.addObserver(forName: ModeBIdentityStore.didChange, object: ids, queue: nil) { _ in posts.add("") }
        defer { center.removeObserver(token) }
        ModeBAddFlow.remove(ext, identities: ids)
        XCTAssertEqual(posts.all.count, 0)
        ids.set(ModeBIdentity(appBundleID: appID, route: .sideLoad, cdhashes: [hashA]), for: ext)
        ModeBAddFlow.remove(ext, identities: ids)
        XCTAssertTrue(ids.identity(ext) == nil)
        XCTAssertEqual(posts.all.count, 2)
    }

    // MARK: the first-use strip

    private func strip() -> (ExtensionFirstUseModel, ExtensionGrantStore, ExtensionAuditLog) {
        let store = ExtensionGrantStore(defaults: scratchDefaults("modeb-strip"), center: NotificationCenter())
        let log = ExtensionAuditLog(directory: tempDir(), now: { Self.fixed })
        let m = ExtensionFirstUseModel(store: store, log: log)
        m.titleFor = { $0 == "com.example.board" ? "Board" : nil }
        return (m, store, log)
    }

    /// Lets the main queue run what is queued so far (the asking task's first step).
    private func drainMain() async {
        for _ in 0..<3 {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
        }
    }

    /// A second ask after the answer: no strip (asked once per extension). A strip shown anyway (a failure) is answered
    /// with Don't Allow so the asking task never waits for ever.
    private func askAgain(_ m: ExtensionFirstUseModel, _ grant: Grant,
                          file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let task = Task { await m.requestFirstUse(holder: holder(), grant: grant) }
        await drainMain()
        XCTAssertTrue(m.current == nil, "asked once per extension", file: file, line: line)
        while m.current != nil { m.answer(allow: false) }
        return await task.value
    }

    /// The test trigger: an action asks, the strip shows "Allow Board to …?", Allow stores the answer (granted, asked
    /// once), writes one grant line, and the caller gets true; a second ask is answered by the store with no strip.
    func testAllowIsStoredOnceWithItsAuditLine() async {
        let (m, store, log) = strip()
        let task = Task { await m.requestFirstUse(holder: holder(), grant: .terminalWrite) }
        await drainMain()
        XCTAssertEqual(m.current?.text, "Allow Board to type into your sessions?")
        let host = NSHostingView(rootView: ExtensionFirstUseStrip(model: m).frame(width: 480))
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        m.answer(allow: true)
        let got = await task.value
        XCTAssertTrue(got)
        XCTAssertTrue(m.current == nil)
        XCTAssertTrue(store.entry(ext, .terminalWrite)?.answer == true)
        XCTAssertTrue(store.isGranted(holder(), .terminalWrite))
        let lines = log.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.op, "grant")
        XCTAssertEqual(lines.last?.outcome, "ok")
        XCTAssertEqual(lines.last?.detail, ExtensionFirstUseModel.allowReason)
        let again = await askAgain(m, .terminalWrite)
        XCTAssertTrue(again)
        XCTAssertEqual(log.read(ext: ext, limit: 10).count, 1)
    }

    /// Don't Allow: the refusal is the stored answer, logged; both callers waiting on the same grant get false.
    func testDontAllowIsStoredAndAnswersEveryWaitingCaller() async {
        let (m, store, log) = strip()
        let first = Task { await m.requestFirstUse(holder: holder(), grant: .actAnswer) }
        let second = Task { await m.requestFirstUse(holder: holder(), grant: .actAnswer) }
        await drainMain()
        XCTAssertEqual(m.current?.text, "Allow Board to answer questions in your sessions?")
        m.answer(allow: false)
        XCTAssertTrue(m.current == nil, "one strip for both callers")
        while m.current != nil { m.answer(allow: false) }   // a second strip (a failure above) is answered, never left waiting
        let a = await first.value, b = await second.value
        XCTAssertFalse(a)
        XCTAssertFalse(b)
        XCTAssertTrue(store.entry(ext, .actAnswer)?.answer == false)
        let lines = log.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.outcome, "refused")
        XCTAssertEqual(lines.last?.detail, ExtensionFirstUseModel.refuseReason)
        let again = await askAgain(m, .actAnswer)
        XCTAssertFalse(again)
    }

    /// No strip where the store answers: a feed, an untrusted record, a grant not requested.
    func testNoStripWhereTheStoreAnswers() async {
        let (m, _, log) = strip()
        let feed = await m.requestFirstUse(holder: holder(), grant: .feedSessions)
        let untrusted = await m.requestFirstUse(holder: holder(trusted: false), grant: .actAnswer)
        let unrequested = await m.requestFirstUse(holder: holder([.feedSessions]), grant: .actSessionsStop)
        XCTAssertFalse(feed)
        XCTAssertFalse(untrusted)
        XCTAssertFalse(unrequested)
        XCTAssertTrue(m.current == nil)
        XCTAssertEqual(log.read(ext: ext, limit: 10).count, 0)
        XCTAssertEqual(ExtensionFirstUseModel.text(title: "Bo\u{202E}ard", .actSessionsStop), "Allow Board to stop sessions (no undo)?")
    }

    // MARK: QA q1648 n1: the scope picker

    /// The picker shows Groups before Apply; an Apply refused for an empty list puts it back on the stored All, and
    /// leaving the editor unapplied does too; an Apply that is stored keeps it.
    func testScopePickerResetsOnARefusedApplyAndOnLeave() {
        let center = NotificationCenter()
        let store = ExtensionGrantStore(defaults: scratchDefaults("modeb-scope"), center: center)
        store.grantFeeds(holder())
        let model = ExtensionGrantsModel(holder: holder(), store: store, log: nil, center: center)
        var d = GrantScopeDraft(.all)
        d.choose(.groups, model, .feedSessions)
        XCTAssertEqual(d.kind, .groups, "shown before Apply")
        XCTAssertEqual(store.scope(ext, .feedSessions), .all)
        d.text = " , "
        d.apply(model, .feedSessions)
        XCTAssertEqual(d, GrantScopeDraft(.all), "refused: back on the stored scope")
        d.choose(.names, model, .feedSessions)
        d.text = "api"
        d.leave(stored: store.scope(ext, .feedSessions))
        XCTAssertEqual(d.kind, .all, "left unapplied")
        d.choose(.names, model, .feedSessions)
        d.text = "api, api-qa"
        d.apply(model, .feedSessions)
        XCTAssertEqual(store.scope(ext, .feedSessions), .names(["api", "api-qa"]))
        XCTAssertEqual(d.kind, .names, "applied: kept")
        d.choose(.all, model, .feedSessions)
        XCTAssertEqual(store.scope(ext, .feedSessions), .all, "All applies at once")
        // a store refusal (an untrusted record) resets too
        let untrusted = ExtensionGrantsModel(holder: holder(trusted: false), store: store, log: nil, center: center)
        var u = GrantScopeDraft(.all)
        u.choose(.groups, untrusted, .feedSessions)
        u.text = "web"
        u.apply(untrusted, .feedSessions)
        XCTAssertEqual(u.kind, .all)
    }
}

/// What a didChange observer saw (the store posts on the caller's thread; the block is @Sendable).
private final class ChangedIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    var all: [String] { lock.withLock { list } }
    func add(_ id: String) { lock.withLock { list.append(id) } }
}
