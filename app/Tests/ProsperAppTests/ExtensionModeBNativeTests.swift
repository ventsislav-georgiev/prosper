@testable import ProsperExtensions
import AppKit
import ProsperControl
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

/// #2658: native-only mode (b) records (an added app with no Lua half, built from its own Info.plist ProsperExtension
/// dict) and the union of grants when the same id has both halves (docs/extension-api-v2.md sections 2 and 6), plus QA
/// q1661 n5 (the Lua half's [extension.native] must match the app). Offscreen only: apps are fake bundles (an Info.plist
/// in a tempDir()), the panel and the signature are fakes (no real signature is read), the registry, grants and
/// identities live on scratch defaults, the audit log in a tempDir(). No panel, no pasteboard, no event, no window.
@MainActor
final class ExtensionModeBNativeTests: XCTestCase {
    private let ext = "com.example.board"
    private let appID = "io.example.Board"
    private let team = "ABCDE12345"
    private let hashA = String(repeating: "ab", count: 20)
    private nonisolated static let fixed = Date(timeIntervalSince1970: 1_800_000_000)

    private var teamSig: ModeBAppSignature { ModeBAppSignature(identifier: appID, teamID: team, cdhashes: [hashA], teamVerified: true) }
    private var adHocSig: ModeBAppSignature { ModeBAppSignature(identifier: appID, teamID: nil, cdhashes: [hashA]) }

    /// A fake app bundle with a ProsperExtension dict (section 2: id, api_level, min_prosper, grants).
    private func app(grants: [Any] = ["feed.sessions", "feed.prs", "act.answer", "bogus.grant", 7],
                     bundleID: String? = nil, apiLevel: Int = 2, minProsper: String = "1.0.0",
                     helper: String? = nil) throws -> URL {
        let url = tempDir().appendingPathComponent("Board.app", isDirectory: true)
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var manifest: [String: Any] = ["id": ext, "api_level": apiLevel, "min_prosper": minProsper, "grants": grants]
        if let helper { manifest["helper"] = helper }   // QA q1711 r3
        let dict: [String: Any] = [
            "CFBundleIdentifier": bundleID ?? appID, "CFBundleName": "Board App",
            "ProsperExtension": manifest,
        ]
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }

    /// A Lua extension folder with the same id: its own grants and, unless nil, an [extension.native] table.
    private func luaSource(grants: [String] = ["feed.questions", "feed.sessions"], native: String? = nil) throws -> URL {
        let dir = tempDir().appendingPathComponent(ext, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let list = grants.map { "\"\($0)\"" }.joined(separator: ", ")
        try """
        [extension]
        id = "\(ext)"
        name = "board"
        title = "Board"
        description = "Test fixture"
        version = "1.0.0"
        author = "example"
        grants = [\(list)]

        [extension.host]
        min_version = "2.0.0"
        api_level = 1
        \(native.map { "\n[extension.native]\n\($0)\n" } ?? "")
        [extension.entry]
        main = "init.lua"
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try "return {}".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        return dir
    }

    private struct Fixture {
        let reg: ExtensionRegistry
        let defaults: UserDefaults
        let root: URL
        let log: ExtensionAuditLog
    }

    /// A registry with no extension installed, on scratch defaults (its grant and identity stores on them too).
    private func registry(defaults: UserDefaults? = nil, root: URL? = nil) throws -> Fixture {
        let root = root ?? tempDir()
        let d = defaults ?? scratchDefaults("modeb-native")
        if defaults == nil { d.set([String](), forKey: "trustedExtensionIDs") }
        for sub in ["system", "user"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let reg = ExtensionRegistry(systemDir: root.appendingPathComponent("system"), userDir: root.appendingPathComponent("user"),
                                    hostVersion: "2.0.0", defaults: d)
        reg.discover()
        let log = ExtensionAuditLog(directory: tempDir(), now: { Self.fixed })
        reg.grantAudit = log
        return Fixture(reg: reg, defaults: d, root: root, log: log)
    }

    /// The app's own flow over the registry (ModeBAddFlow.live), with a fake panel and signature.
    private func flow(_ f: Fixture, pick: URL?, signature: ModeBAppSignature?) -> ModeBAddFlow {
        ModeBAddFlow.live(registry: f.reg, pick: { pick }, signature: { _ in signature })
    }

    private func held(_ f: Fixture, _ g: Grant) -> Bool {
        f.reg.grantStore.isGranted(GrantHolder(id: ext, trusted: true, isSystem: false, requested: [g]), g)
    }

    /// Adds the default app as a native-only record (ad-hoc: pinned to its cdhash).
    @discardableResult
    private func addNative(_ f: Fixture, signature: ModeBAppSignature? = nil) throws -> ModeBAddFlow.Candidate {
        let fl = flow(f, pick: try app(), signature: signature ?? adHocSig)
        fl.add()
        let c = try XCTUnwrap(fl.pending, fl.status ?? "")
        fl.enable()
        return c
    }

    // MARK: native-only

    /// An app with no Lua half: the sheet shows its own manifest's known grants; Enable makes one trusted record whose
    /// grants are the plist's, its unknown names in the row's issues, its identity the recorded cdhash (ad-hoc).
    func testANativeOnlyAppGetsARecordWithThePlistsGrants() throws {
        let f = try registry()
        let c = try addNative(f)
        XCTAssertEqual(c.record.title, "Board App")
        XCTAssertEqual(c.record.holder.requested, [.feedSessions, .feedPRs, .actAnswer])
        XCTAssertEqual(c.model.reads.map(\.grant), [.feedSessions, .feedPRs])
        XCTAssertEqual(c.model.writes.map(\.grant), [.actAnswer])
        let recs = f.reg.modeBRecords(f.reg.modeBIdentities)
        XCTAssertEqual(recs.count, 1)
        let r = try XCTUnwrap(recs.first)
        XCTAssertEqual(r.id, ext)
        XCTAssertTrue(r.holder.trusted)
        XCTAssertEqual(r.holder.requested, [.feedSessions, .feedPRs, .actAnswer])
        XCTAssertEqual(r.identity.peer, ModeBIdentity(appBundleID: appID, route: .sideLoad, cdhashes: [hashA]))
        let native = try XCTUnwrap(r.identity.native)
        XCTAssertEqual(native.apiLevel, 2)
        XCTAssertEqual(native.minProsper, "1.0.0")
        XCTAssertEqual(native.unknownGrants, ["bogus.grant"], "a non-string entry is skipped, an unknown name listed")
        let row = try XCTUnwrap(f.reg.nativeOnlyRecords().first)
        XCTAssertEqual(row.native.issues, ["grant \"bogus.grant\" is unknown; ignored"])
        XCTAssertTrue(held(f, .feedSessions))
        XCTAssertTrue(held(f, .feedPRs))
        XCTAssertFalse(held(f, .actAnswer), "action grants wait for their first use")
    }

    /// The record and its grants survive a relaunch: a new registry and stores over the same defaults read them back.
    func testANativeOnlyRecordSurvivesARelaunch() throws {
        let f = try registry()
        try addNative(f)
        let again = try registry(defaults: f.defaults, root: f.root)
        XCTAssertFalse(again.reg.modeBIdentities === f.reg.modeBIdentities)
        let recs = again.reg.modeBRecords(again.reg.modeBIdentities)
        XCTAssertEqual(recs.count, 1)
        XCTAssertEqual(recs.first?.holder.requested, [.feedSessions, .feedPRs, .actAnswer])
        XCTAssertEqual(again.reg.nativeOnlyRecords().count, 1)
        XCTAssertTrue(held(again, .feedPRs))
    }

    /// The row's Trust switch: Untrust takes the record off the peer list and every grant (one audit line each); Trust
    /// brings the record back with no grant.
    func testUntrustingANativeOnlyRecordTakesItsGrants() throws {
        let f = try registry()
        try addNative(f)
        f.reg.setNativeTrust(id: ext, false)
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 0)
        XCTAssertEqual(f.reg.nativeOnlyRecords().count, 1, "the row stays, untrusted")
        XCTAssertEqual(f.reg.nativeOnlyRecords().first?.holder.trusted, false)
        XCTAssertFalse(held(f, .feedSessions))
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).filter { $0.op == "revoke" }.count, 2)
        f.reg.setNativeTrust(id: ext, true)
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 1)
        XCTAssertFalse(held(f, .feedSessions))
    }

    /// Remove drops the record, its identity and its grants.
    func testRemovingANativeOnlyAppDropsTheRecordIdentityAndGrants() throws {
        let f = try registry()
        try addNative(f)
        flow(f, pick: nil, signature: nil).remove(ext)
        XCTAssertTrue(f.reg.modeBIdentities.identity(ext) == nil)
        XCTAssertEqual(f.reg.nativeOnlyRecords().count, 0)
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 0)
        XCTAssertFalse(held(f, .feedSessions))
        XCTAssertFalse(held(f, .feedPRs))
        let revokes = f.log.read(ext: ext, limit: 10).filter { $0.op == "revoke" }
        XCTAssertEqual(revokes.count, 2)
        XCTAssertEqual(revokes.last?.detail, ModeBAddFlow.removeReason)
    }

    /// forgetStoredTrust (before a link install of the same id) keeps the app's own grants, as uninstall does.
    func testForgettingStoredTrustKeepsTheAppsGrants() throws {
        let f = try registry()
        try addNative(f)
        f.reg.forgetStoredTrust(id: ext)
        XCTAssertTrue(held(f, .feedPRs))
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 1)
    }

    // MARK: the union

    /// One Trust switch: with a Lua half, its untrust and trust carry the app's trust along, so an uninstall later
    /// leaves the native-only record as the person last set it.
    func testTheLuaHalfsTrustSwitchCarriesTheApps() throws {
        let f = try registry()
        try addNative(f)
        _ = try f.reg.installLocal(from: try luaSource())
        try f.reg.trust(id: ext)
        try f.reg.untrust(id: ext)
        XCTAssertEqual(f.reg.modeBIdentities.identity(ext)?.native?.trusted, false)
        f.reg.setNativeTrust(id: ext, true)
        XCTAssertEqual(f.reg.modeBIdentities.identity(ext)?.native?.trusted, false, "a Lua half's own switch rules")
        try f.reg.trust(id: ext)
        XCTAssertEqual(f.reg.modeBIdentities.identity(ext)?.native?.trusted, true)
    }

    /// A Lua extension of the same id installed later forms ONE record: the Lua record, one Trust switch (it lands
    /// untrusted, so the record waits for Trust), one grant set holding the union; #2665: the first join resets the
    /// app's grants. Uninstalling the Lua half then leaves the native-only record with the app's grants.
    func testALaterLuaInstallFormsOneRecordAndItsUninstallLeavesTheNativeOne() async throws {
        let f = try registry()
        try addNative(f)
        let rec = try f.reg.installLocal(from: try luaSource(native: "app = \"\(appID)\""))
        XCTAssertEqual(rec.manifest.extension.native, NativeHalf(app: appID), "[extension.native] is read")
        XCTAssertEqual(f.reg.nativeOnlyRecords().count, 0, "one record: the Lua row")
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 0, "the Lua half is not trusted yet")
        XCTAssertFalse(held(f, .feedPRs), "#2665: the first join resets the app's grants")
        try f.reg.trust(id: ext)
        let recs = f.reg.modeBRecords(f.reg.modeBIdentities)
        XCTAssertEqual(recs.count, 1)
        XCTAssertEqual(recs.first?.title, "Board")
        XCTAssertEqual(recs.first?.holder.requested, [.feedQuestions, .feedSessions, .feedPRs, .actAnswer])
        XCTAssertEqual(f.reg.grantHolder(for: rec).requested, [.feedQuestions, .feedSessions, .feedPRs, .actAnswer])
        _ = f.reg.grantStore.grantFeeds(f.reg.grantHolder(for: rec))
        XCTAssertTrue(held(f, .feedQuestions))
        try await f.reg.uninstall(id: ext)
        XCTAssertTrue(f.reg.record(id: ext) == nil)
        let left = f.reg.modeBRecords(f.reg.modeBIdentities)
        XCTAssertEqual(left.count, 1, "the native-only record stays")
        XCTAssertEqual(left.first?.holder.requested, [.feedSessions, .feedPRs, .actAnswer])
        XCTAssertTrue(held(f, .feedPRs), "the app's grants stay")
        XCTAssertFalse(held(f, .feedQuestions), "the Lua half's own grant goes")
    }

    /// The enable sheet lists the union: the Lua half's requests, then those only the app asks for. Removing the app
    /// leaves the Lua record with its own grants.
    func testTheSheetListsTheUnionAndRemovingTheAppLeavesTheLuaRecord() throws {
        let f = try registry()
        _ = try f.reg.installLocal(from: try luaSource())
        try f.reg.trust(id: ext)
        let fl = flow(f, pick: try app(), signature: teamSig)
        fl.add()
        let c = try XCTUnwrap(fl.pending, fl.status ?? "")
        XCTAssertEqual(c.record.title, "Board")
        XCTAssertEqual(c.record.holder.requested, [.feedQuestions, .feedSessions, .feedPRs, .actAnswer])
        XCTAssertEqual(c.model.reads.map(\.grant), [.feedQuestions, .feedSessions, .feedPRs])
        fl.enable()
        XCTAssertTrue(held(f, .feedQuestions))
        XCTAssertTrue(held(f, .feedPRs))
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 1)
        fl.remove(ext)
        XCTAssertTrue(f.reg.record(id: ext) != nil, "the Lua record stays")
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 0)
        XCTAssertEqual(f.reg.nativeOnlyRecords().count, 0)
        XCTAssertTrue(held(f, .feedQuestions), "the Lua half's grants stay")
        XCTAssertFalse(held(f, .feedPRs), "the app's own grant goes")
        XCTAssertEqual(f.reg.grantHolder(for: try XCTUnwrap(f.reg.record(id: ext))).requested, [.feedQuestions, .feedSessions])
    }

    // MARK: QA q1661 n5: [extension.native] must match the app

    private func n5(_ native: String?, signature: ModeBAppSignature) throws -> ModeBAddFlow {
        let f = try registry()
        _ = try f.reg.installLocal(from: try luaSource(native: native))
        try f.reg.trust(id: ext)
        let fl = flow(f, pick: nil, signature: signature)
        fl.prepare(try app())
        return fl
    }

    func testAnAppSignedByAnotherTeamThanTheManifestNamesIsRefused() throws {
        let other = try n5("team_id = \"ZZZZZ99999\"", signature: teamSig)
        XCTAssertTrue(other.pending == nil)
        XCTAssertEqual(other.status, ModeBAddFlow.Refusal.nativeTeam(manifest: "ZZZZZ99999", app: team).text)
        XCTAssertEqual(other.status, "Not added: the extension names team ZZZZZ99999 for its app, but the app is signed by team ABCDE12345.")
        let adHoc = try n5("team_id = \"\(team)\"", signature: adHocSig)
        XCTAssertTrue(adHoc.pending == nil)
        XCTAssertEqual(adHoc.status, "Not added: the extension names team ABCDE12345 for its app, but the app is signed by no team (ad-hoc).")
    }

    func testAnAppWithAnotherBundleIDThanTheManifestNamesIsRefused() throws {
        let fl = try n5("app = \"io.example.Other\"\nteam_id = \"\(team)\"", signature: teamSig)
        XCTAssertTrue(fl.pending == nil)
        XCTAssertEqual(fl.status, "Not added: the extension names the app io.example.Other, but this app's bundle id is io.example.Board.")
        let appex = try n5("appex = \"io.example.Board.ProsperUI\"", signature: teamSig)
        XCTAssertEqual(appex.status, ModeBAddFlow.Refusal.nativeBundle(manifest: ["io.example.Board.ProsperUI"], app: appID).text)
    }

    func testAMatchingOrAbsentNativeTableIsAccepted() throws {
        let none = try n5(nil, signature: adHocSig)
        XCTAssertTrue(none.status == nil, none.status ?? "")
        XCTAssertEqual(none.pending?.record.id, ext)
        let match = try n5("app = \"\(appID)\"\nteam_id = \"\(team)\"", signature: teamSig)
        XCTAssertTrue(match.status == nil, match.status ?? "")
        XCTAssertEqual(match.pending?.record.identity.peer, ModeBIdentity(appBundleID: appID, route: .sideLoad, teamID: team))
    }

    /// A malformed [extension.native] never fails the manifest: it reads as absent.
    func testAMalformedNativeTableReadsAsAbsent() throws {
        let f = try registry()
        let rec = try f.reg.installLocal(from: try luaSource(native: "team_id = 5"))
        XCTAssertEqual(rec.manifest.extension.native, NativeHalf())
        XCTAssertEqual(NativeHalf().bundleIDs, [])
    }

    // MARK: a later Lua install (review 1: n5 at install)

    /// A Lua install over an added app whose [extension.native] names another team or app is refused with the Add an
    /// App… words, and nothing is copied: it would hold the app's grants once trusted. Both an install and an update.
    func testALaterLuaInstallNamingAnotherTeamOrAppIsRefused() throws {
        let f = try registry()
        try addNative(f, signature: teamSig)
        let team = ModeBAddFlow.Refusal.nativeTeam(manifest: "ZZZZZ99999", app: self.team).detail
        XCTAssertThrowsError(try f.reg.installLocal(from: try luaSource(native: "team_id = \"ZZZZZ99999\""))) { e in
            XCTAssertEqual(e.localizedDescription, "Not installed: \(ext): \(team) Nothing was changed.")
        }
        XCTAssertTrue(f.reg.record(id: ext) == nil, "nothing installed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("user/\(ext)").path))
        let bundle = ModeBAddFlow.Refusal.nativeBundle(manifest: ["io.example.Other"], app: appID).detail
        XCTAssertThrowsError(try f.reg.installLocal(from: try luaSource(native: "app = \"io.example.Other\""))) { e in
            XCTAssertEqual(e.localizedDescription, "Not installed: \(ext): \(bundle) Nothing was changed.")
        }
        // an update: the installed half (no table) stays when the new version names another app
        let joined = try f.reg.installLocal(from: try luaSource())
        try f.reg.trust(id: ext)
        _ = f.reg.grantStore.grantFeeds(f.reg.grantHolder(for: joined))   // #2665: the join reset the app's; on again
        XCTAssertThrowsError(try f.reg.installLocal(from: try luaSource(grants: ["feed.ccpool"], native: "app = \"io.example.Other\"")))
        XCTAssertEqual(f.reg.record(id: ext)?.manifest.requestedGrants, [.feedQuestions, .feedSessions])
        XCTAssertTrue(held(f, .feedPRs), "the app keeps its grants")
    }

    /// An ad-hoc app (no team): a table naming a team is refused, one naming the app joins.
    func testALaterLuaInstallMatchingTheAppJoinsIt() throws {
        let f = try registry()
        try addNative(f)
        XCTAssertThrowsError(try f.reg.installLocal(from: try luaSource(native: "team_id = \"\(team)\"")))
        let rec = try f.reg.installLocal(from: try luaSource(native: "app = \"\(appID)\""))
        XCTAssertEqual(f.reg.nativeOnlyRecords().count, 0, "one record")
        XCTAssertEqual(f.reg.grantHolder(for: rec).requested, [.feedQuestions, .feedSessions, .feedPRs, .actAnswer])
    }

    /// No [extension.native]: the halves join, and the Trust step (the row's grants section, built from the union
    /// holder as ExtensionRow does) lists the app's grants too.
    func testALaterLuaInstallWithNoNativeTableJoinsAndTheTrustStepShowsTheUnion() throws {
        let f = try registry()
        try addNative(f)
        let rec = try f.reg.installLocal(from: try luaSource())
        XCTAssertFalse(rec.trusted, "it waits for Trust")
        let model = ExtensionGrantsModel(holder: f.reg.grantHolder(for: rec, f.reg.modeBIdentities), store: f.reg.grantStore,
                                         log: f.log, center: NotificationCenter())
        XCTAssertEqual(model.rows.filter(\.requested).map(\.grant).sorted { $0.rawValue < $1.rawValue },
                       [.actAnswer, .feedPRs, .feedQuestions, .feedSessions])
    }

    // MARK: api_level and min_prosper (review 3)

    func testAnAppNeedingANewerAPILevelIsRefused() throws {
        let f = try registry()
        let fl = flow(f, pick: try app(apiLevel: ExtensionLoader.supportedNativeAPILevel + 1), signature: adHocSig)
        fl.add()
        XCTAssertTrue(fl.pending == nil)
        XCTAssertEqual(fl.status, "Not added: " + (ExtensionLoadError.unsupportedAPILevel(
            need: ExtensionLoader.supportedNativeAPILevel + 1, max: ExtensionLoader.supportedNativeAPILevel).errorDescription ?? "-"))
        let ok = flow(f, pick: try app(apiLevel: ExtensionLoader.supportedNativeAPILevel), signature: adHocSig)
        ok.add()
        XCTAssertTrue(ok.pending != nil, ok.status ?? "")
    }

    func testAnAppNeedingANewerProsperIsRefused() throws {
        let f = try registry()   // the registry's host is 2.0.0
        let fl = flow(f, pick: try app(minProsper: "2.0.1"), signature: adHocSig)
        fl.add()
        XCTAssertTrue(fl.pending == nil)
        XCTAssertEqual(fl.status, "Not added: " + (ExtensionLoadError.incompatibleHost(need: "2.0.1", have: "2.0.0").errorDescription ?? "-"))
        let ok = flow(f, pick: try app(minProsper: "2.0.0"), signature: adHocSig)
        ok.add()
        XCTAssertTrue(ok.pending != nil, ok.status ?? "")
        XCTAssertTrue(ExtensionLoader.hostMeets("9.0.0", hostVersion: "0.0.0"), "a dev host meets any floor")
    }

    // MARK: the native-only row's buttons (review 4)

    func testTheNativeRowsTrustButtonsSetTheRecordsTrust() throws {
        let f = try registry()
        try addNative(f)
        let row = try XCTUnwrap(f.reg.nativeOnlyRecords().first)
        NativeAppRow.setTrust(false, row, in: f.reg)
        XCTAssertEqual(f.reg.modeBIdentities.identity(ext)?.native?.trusted, false)
        XCTAssertFalse(held(f, .feedSessions))
        NativeAppRow.setTrust(true, row, in: f.reg)
        XCTAssertEqual(f.reg.modeBIdentities.identity(ext)?.native?.trusted, true)
    }

    func testTheNativeRowsRemoveButtonDropsTheRecordAndGrants() throws {
        let f = try registry()
        try addNative(f)
        NativeAppRow.remove(try XCTUnwrap(f.reg.nativeOnlyRecords().first), in: f.reg)
        XCTAssertTrue(f.reg.modeBIdentities.identity(ext) == nil)
        XCTAssertFalse(held(f, .feedPRs))
        XCTAssertEqual(f.log.read(ext: ext, limit: 10).filter { $0.op == "revoke" }.last?.detail, ModeBAddFlow.removeReason)
    }

    // MARK: #2664 (QA q1692 r3): the ledger path goes where the grants go

    private final class StopWatcher: ExtensionLedgerWatcher, @unchecked Sendable {
        private let lock = NSLock()
        private var _stops: [String] = []
        var stops: [String] { lock.withLock { _stops } }
        func watch(key: String, target: ExtensionLedgerWatchTarget, onChange: @escaping @Sendable () -> Void) {}
        func stop(key: String) { lock.withLock { _stops.append(key) } }
    }

    /// A ledger file in a tempDir(), set as `id`'s path in the registry's own path store, with a ledger watching it
    /// (a fake watcher that records stops). Returns the watcher.
    @discardableResult
    private func setLedgerPath(_ f: Fixture, id: String? = nil) throws -> StopWatcher {
        let id = id ?? ext
        let file = tempDir().appendingPathComponent("ledger.sqlite3")
        try Data().write(to: file)
        let watcher = StopWatcher()
        let ledger = ExtensionLedger(paths: f.reg.ledgerPaths, watcher: watcher, audit: nil)
        XCTAssertTrue(f.reg.ledgerPaths.set(id, file.path))
        ledger.watch(record: id, onChange: {})
        XCTAssertTrue(f.reg.ledgerPaths.path(id) != nil)
        ledgerHolders.append(ledger)
        return watcher
    }

    func testUninstallClearsTheLedgerPathAndStopsItsWatch() async throws {
        let f = try registry()
        _ = try f.reg.installLocal(from: try luaSource(grants: ["feed.ledger"]))
        try f.reg.trust(id: ext)
        let w = try setLedgerPath(f)
        try await f.reg.uninstall(id: ext)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil)
        XCTAssertEqual(w.stops, [ext])
    }

    func testUntrustClearsTheLedgerPathAndStopsItsWatch() throws {
        let f = try registry()
        _ = try f.reg.installLocal(from: try luaSource(grants: ["feed.ledger"]))
        try f.reg.trust(id: ext)
        let w = try setLedgerPath(f)
        try f.reg.untrust(id: ext)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil)
        XCTAssertEqual(w.stops, [ext])
        try f.reg.trust(id: ext)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil, "a re-trust does not regain the file")
    }

    func testForgettingStoredTrustClearsTheLedgerPath() throws {
        let f = try registry()
        let gone = "com.example.gone"
        let w = try setLedgerPath(f, id: gone)
        let file = tempDir().appendingPathComponent("other.sqlite3")
        try Data().write(to: file)
        XCTAssertTrue(f.reg.ledgerPaths.set("com.example.other", file.path))
        f.reg.forgetStoredTrust(id: gone)
        XCTAssertTrue(f.reg.ledgerPaths.path(gone) == nil)
        XCTAssertEqual(w.stops, [gone])
        XCTAssertTrue(f.reg.ledgerPaths.path("com.example.other") != nil, "another record keeps its file")
    }

    func testRemovingANativeOnlyAppClearsItsLedgerPath() throws {
        let f = try registry()
        try addNative(f)
        let w = try setLedgerPath(f)
        NativeAppRow.remove(try XCTUnwrap(f.reg.nativeOnlyRecords().first), in: f.reg)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil)
        XCTAssertEqual(w.stops, [ext])
    }

    func testTheAddFlowsRemoveClearsTheLedgerPath() throws {
        let f = try registry()
        try addNative(f)
        try setLedgerPath(f)
        flow(f, pick: nil, signature: nil).remove(ext)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil)
    }

    func testUntrustingANativeOnlyRecordClearsItsLedgerPath() throws {
        let f = try registry()
        try addNative(f)
        let w = try setLedgerPath(f)
        f.reg.setNativeTrust(id: ext, false)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil)
        XCTAssertEqual(w.stops, [ext])
        f.reg.setNativeTrust(id: ext, true)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil, "a re-trust does not regain the file")
    }

    /// #2665 (QA q1706 r1): a Lua half that joins an added app cuts the app's trust off too; uninstalling that half
    /// before it is trusted leaves the native-only record untrusted, off the peer list.
    func testUninstallingAnUntrustedJoinedLuaHalfLeavesTheNativeRecordUntrusted() async throws {
        let f = try registry()
        try addNative(f)
        XCTAssertTrue(f.reg.nativeOnlyRecords().first?.holder.trusted == true)
        _ = try f.reg.installLocal(from: try luaSource(grants: ["feed.ledger"]))
        try await f.reg.uninstall(id: ext)
        XCTAssertEqual(f.reg.nativeOnlyRecords().count, 1)
        XCTAssertTrue(f.reg.nativeOnlyRecords().first?.holder.trusted == false)
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 0)
    }

    /// The native-only record the uninstall keeps holds feed.ledger: its path stays, and its watch runs on.
    func testAnUninstallThatKeepsANativeRecordHoldingFeedLedgerKeepsThePath() async throws {
        let f = try registry()
        let fl = flow(f, pick: try app(grants: ["feed.ledger"]), signature: adHocSig)
        fl.add()
        _ = try XCTUnwrap(fl.pending, fl.status ?? "")
        fl.enable()
        let rec = try f.reg.installLocal(from: try luaSource(grants: ["feed.ledger"]))
        try f.reg.trust(id: ext)
        _ = f.reg.grantStore.grantFeeds(f.reg.grantHolder(for: rec))   // #2665: the join reset the app's; on again
        XCTAssertTrue(held(f, .feedLedger))
        let w = try setLedgerPath(f)
        try await f.reg.uninstall(id: ext)
        XCTAssertEqual(f.reg.nativeOnlyRecords().count, 1, "the native-only record stays")
        XCTAssertTrue(held(f, .feedLedger))
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) != nil)
        XCTAssertEqual(w.stops, [])
        // forget keeps it too (a record with no Lua half is not forgotten of its grants)
        f.reg.forgetStoredTrust(id: ext)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) != nil)
    }

    /// The kept native-only record does not hold feed.ledger (its manifest asks for none): the path goes.
    func testAnUninstallThatKeepsANativeRecordWithoutFeedLedgerClearsThePath() async throws {
        let f = try registry()
        try addNative(f)
        _ = try f.reg.installLocal(from: try luaSource(grants: ["feed.ledger"]))
        try f.reg.trust(id: ext)
        let w = try setLedgerPath(f)
        try await f.reg.uninstall(id: ext)
        XCTAssertEqual(f.reg.nativeOnlyRecords().count, 1)
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil)
        XCTAssertEqual(w.stops, [ext])
    }

    // MARK: ctl and feeds (review 2)

    /// The ctl registry of the last `ctl` call (its change log, for Undo).
    private var lastCtl: ControlRegistry?
    /// #2664: the ledgers a row made (their listener on the path store stays alive).
    private var ledgerHolders: [ExtensionLedger] = []

    private func ctl(_ f: Fixture, _ cmd: String, _ args: [String: ControlJSON]) async -> ControlReply {
        ControlExtensions.registry = { f.reg }
        ControlExtensions.grantStore = { f.reg.grantStore }
        ControlExtensions.auditLog = { f.log }
        addTeardownBlock { @MainActor in
            ControlExtensions.registry = { (NSApp?.delegate as? AppDelegate)?.extensionRegistry }
            ControlExtensions.grantStore = { .shared }
            ControlExtensions.auditLog = { .shared }
        }
        var r = ControlRegistry()
        ControlRegistry.registerExtensions(&r)
        r.changes = ControlChanges()
        r.changes.present = { _, _, _ in }
        lastCtl = r
        return await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args)))
    }

    private func requested(_ reply: ControlReply) -> [ControlJSON] {
        guard case .object(let o)? = reply.result, case .array(let a)? = o["requested"] else { return [] }
        return a
    }

    /// A native-only record: ctl lists it, shows its grants and revokes one.
    func testCtlListsGrantsAndRevokesANativeOnlyRecord() async throws {
        let f = try registry()
        try addNative(f)
        let list = await ctl(f, "extensions.list", [:])
        guard case .object(let o)? = list.result, case .array(let rows)? = o["extensions"],
              case .object(let row)? = rows.first else { return XCTFail("\(list)") }
        XCTAssertEqual(row["id"], .string(ext))
        XCTAssertEqual(row["native"], .bool(true))
        let grants = await ctl(f, "extensions.grants", ["id": .string(ext)])
        XCTAssertTrue(grants.ok, "\(grants)")
        XCTAssertEqual(requested(grants), [.string("feed.sessions"), .string("feed.prs"), .string("act.answer")])
        let revoke = await ctl(f, "extensions.revoke", ["id": .string(ext), "grant": .string("feed.prs")])
        XCTAssertTrue(revoke.ok, "\(revoke)")
        XCTAssertFalse(held(f, .feedPRs))
        XCTAssertTrue(held(f, .feedSessions))
        XCTAssertTrue(lastCtl?.changes.undo(lastCtl?.changes.entries.last?.id ?? -1) ?? false)
        XCTAssertTrue(held(f, .feedPRs), "Undo puts it back while the app is trusted")
    }

    /// A combined record: ctl shows the union and revokes a grant only the app asks for; the Lua feeds take the union.
    func testCtlAndTheLuaFeedsUseTheUnionOfACombinedRecord() async throws {
        let f = try registry()
        try addNative(f)
        let rec = try f.reg.installLocal(from: try luaSource())
        try f.reg.trust(id: ext)
        XCTAssertEqual(f.reg.grantHolder(for: rec).requested, [.feedQuestions, .feedSessions, .feedPRs, .actAnswer])
        _ = f.reg.grantStore.grantFeeds(f.reg.grantHolder(for: rec))   // #2665: the join reset the app's; on again
        let grants = await ctl(f, "extensions.grants", ["id": .string(ext)])
        XCTAssertEqual(requested(grants), [.string("feed.questions"), .string("feed.sessions"), .string("feed.prs"),
                                           .string("act.answer")])
        let revoke = await ctl(f, "extensions.revoke", ["id": .string(ext), "grant": .string("feed.prs")])
        XCTAssertTrue(revoke.ok, "\(revoke)")
        XCTAssertFalse(held(f, .feedPRs))
        let list = await ctl(f, "extensions.list", [:])
        guard case .object(let o)? = list.result, case .array(let rows)? = o["extensions"] else { return XCTFail("\(list)") }
        XCTAssertEqual(rows.count, 1, "one record")
    }

    // MARK: #2665 (QA q1699 r1-r3): a later Lua half inherits nothing; replacing an added app

    private let otherID = "io.example.Other"
    private let hashB = String(repeating: "cd", count: 20)
    private var appHolder: GrantHolder {
        GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedSessions, .feedPRs, .terminalRead])
    }

    /// An added app (ad-hoc) holding feed.sessions (scoped) and terminal.read, plus a ledger path. Returns its watcher.
    @discardableResult
    private func addHoldingApp(_ f: Fixture, grants: [Any] = ["feed.sessions", "terminal.read"],
                               signature: ModeBAppSignature? = nil) throws -> StopWatcher {
        let fl = flow(f, pick: try app(grants: grants), signature: signature ?? adHocSig)
        fl.add()
        _ = try XCTUnwrap(fl.pending, fl.status ?? "")
        fl.enable()
        XCTAssertTrue(f.reg.grantStore.setGrant(appHolder, .terminalRead, true))
        XCTAssertTrue(f.reg.grantStore.setScope(appHolder, .feedSessions, .names(["api"])))
        XCTAssertTrue(held(f, .feedSessions))
        XCTAssertTrue(held(f, .terminalRead))
        return try setLedgerPath(f)
    }

    private func revokes(_ f: Fixture, _ reason: String) -> [String] {
        f.log.read(ext: ext, limit: 50).filter { $0.op == "revoke" && $0.detail == reason }.map(\.grant).sorted()
    }

    /// r1, r2: a Lua extension of the app's id with no [extension.native] installed after the app: nothing is granted
    /// after the install nor after Trust (one "joined" audit line per grant, scopes gone), the ledger path goes, and
    /// Settings > Extensions says why the app's row went.
    func testALuaHalfJoiningAnAppStartsWithNoGrant() throws {
        let f = try registry()
        let w = try addHoldingApp(f)
        let rec = try f.reg.installLocal(from: try luaSource())
        XCTAssertFalse(rec.trusted, "it waits for Trust")
        XCTAssertFalse(held(f, .feedSessions), "the install takes the app's grants")
        XCTAssertFalse(held(f, .terminalRead))
        XCTAssertEqual(f.reg.grantStore.storedGrants(ext), [], "their scopes go too")
        XCTAssertEqual(revokes(f, ExtensionRegistry.joinedReason), ["feed.sessions", "terminal.read"])
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil)
        XCTAssertEqual(w.stops, [ext])
        XCTAssertEqual(f.reg.uninstallNotices, ["Board's app was connected on its own; it now belongs to the extension and its "
                                                + "grants were reset: it works again once the extension is trusted and its "
                                                + "grants are switched on."])
        XCTAssertEqual(ExtensionRegistry.joinedAppNotice("Bo\u{202E}ard"), ExtensionRegistry.joinedAppNotice("Board"),
                       "the title is outside data")
        XCTAssertEqual(f.reg.joinNotice(installed: ext), f.reg.uninstallNotices.last, "the install result carries it")
        XCTAssertTrue(f.reg.joinNotice(installed: "com.example.other") == nil)
        try f.reg.trust(id: ext)
        let union = f.reg.grantHolder(for: rec)
        XCTAssertFalse(f.reg.grantStore.isGranted(union, .feedSessions), "Trust grants nothing")
        XCTAssertFalse(f.reg.grantStore.isGranted(union, .terminalRead))
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 1)
    }

    /// r1: an Uninstall keeps the stored trust; a Lua install that joins the app again does not take it.
    func testALuaHalfRejoiningAfterAnUninstallWaitsForTrust() async throws {
        let f = try registry()
        try addNative(f)
        _ = try f.reg.installLocal(from: try luaSource())
        try f.reg.trust(id: ext)
        try await f.reg.uninstall(id: ext)
        let native = try XCTUnwrap(f.reg.nativeOnlyRecords().first)
        _ = f.reg.grantStore.grantFeeds(native.holder)
        XCTAssertTrue(held(f, .feedPRs))
        let rec = try f.reg.installLocal(from: try luaSource())
        XCTAssertFalse(rec.trusted, "the trust stored before the uninstall is not taken")
        XCTAssertFalse(held(f, .feedPRs))
        XCTAssertEqual(f.reg.modeBRecords(f.reg.modeBIdentities).count, 0)
    }

    /// r1: an update of an already joined Lua half keeps the record's grants and trust, and says nothing.
    func testALuaUpdateOfAJoinedHalfKeepsTheGrants() throws {
        let f = try registry()
        try addHoldingApp(f)
        let rec = try f.reg.installLocal(from: try luaSource())
        try f.reg.trust(id: ext)
        XCTAssertTrue(f.reg.grantStore.setGrant(f.reg.grantHolder(for: rec), .terminalRead, true))
        _ = f.reg.grantStore.grantFeeds(f.reg.grantHolder(for: rec))
        let notices = f.reg.uninstallNotices.count
        let joined = revokes(f, ExtensionRegistry.joinedReason).count
        let again = try f.reg.installLocal(from: try luaSource())
        XCTAssertTrue(again.trusted)
        XCTAssertTrue(held(f, .feedQuestions))
        XCTAssertTrue(held(f, .feedSessions))
        XCTAssertTrue(held(f, .terminalRead))
        XCTAssertEqual(f.reg.uninstallNotices.count, notices, "no notice for an update")
        XCTAssertTrue(f.reg.joinNotice(installed: ext) == nil, "nor in the install result")
        XCTAssertEqual(revokes(f, ExtensionRegistry.joinedReason).count, joined)
    }

    /// r3 (a, b): Add an App… with another app carrying the same id: the sheet names the app it replaces; Enable takes
    /// every grant the old app held (scopes too, one "app replaced" line each) and the ledger path, then grants the new
    /// app's feeds as a fresh add.
    func testAddingAnotherAppOverAnAddedOneNamesItAndResetsTheGrants() throws {
        let f = try registry()
        let w = try addHoldingApp(f, grants: ["feed.sessions", "terminal.read", "act.answer"])
        let withAction = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.actAnswer])
        XCTAssertTrue(f.reg.grantStore.answerFirstUse(withAction, .actAnswer, allow: true))
        let other = flow(f, pick: try app(grants: ["feed.sessions", "terminal.read", "act.answer"], bundleID: otherID),
                         signature: ModeBAppSignature(identifier: otherID, teamID: nil, cdhashes: [hashB]))
        other.add()
        let c = try XCTUnwrap(other.pending, other.status ?? "")
        XCTAssertEqual(c.model.replaces, "Replaces \(appID)")
        // review (5): the lines read as Enable leaves them: nothing on, the action grant asks again
        XCTAssertEqual(c.model.reads.map(\.grant), [.feedSessions, .terminalRead])
        XCTAssertEqual(c.model.reads.map(\.on), [false, false], "the old app's grants are not shown as on")
        XCTAssertEqual(c.model.writes.map(\.on), [false])
        XCTAssertEqual(c.model.writes.map(\.firstUse), [true])
        other.enable()
        XCTAssertEqual(f.reg.modeBIdentities.identity(ext)?.appBundleID, otherID)
        XCTAssertFalse(held(f, .terminalRead), "the old app's grant goes")
        XCTAssertFalse(held(f, .actAnswer))
        XCTAssertEqual(f.reg.grantStore.scope(ext, .feedSessions), .all, "its scope too")
        XCTAssertEqual(revokes(f, ModeBAddFlow.replaceReason), ["act.answer", "feed.sessions", "terminal.read"])
        XCTAssertTrue(f.reg.ledgerPaths.path(ext) == nil)
        XCTAssertEqual(w.stops, [ext])
        XCTAssertTrue(held(f, .feedSessions), "Enable grants the new app's feeds")
    }

    /// r3 (b): the same bundle id signed by another team replaces the app too; the line names its old source.
    func testAnotherTeamsBuildOfTheSameBundleIDReplacesTheApp() throws {
        let f = try registry()
        try addHoldingApp(f)   // ad-hoc
        let fl = flow(f, pick: try app(grants: ["feed.sessions", "terminal.read"]), signature: teamSig)
        fl.add()
        let c = try XCTUnwrap(fl.pending, fl.status ?? "")
        XCTAssertEqual(c.model.replaces, "Replaces \(appID) (Not from the Marketplace)")
        fl.enable()
        XCTAssertFalse(held(f, .terminalRead))
        XCTAssertEqual(revokes(f, ModeBAddFlow.replaceReason), ["feed.sessions", "terminal.read"])
        let sig = ModeBIdentity(appBundleID: appID, route: .sideLoad, teamID: team, cdhashes: [hashA])
        XCTAssertTrue(ModeBAddFlow.sameApp(sig, ModeBIdentity(appBundleID: appID, route: .sideLoad, teamID: team, cdhashes: [hashB])),
                      "a team build: the team is the pin, not the hash")
        XCTAssertFalse(ModeBAddFlow.sameApp(ModeBIdentity(appBundleID: appID, route: .sideLoad, cdhashes: [hashA]),
                                            ModeBIdentity(appBundleID: appID, route: .sideLoad, cdhashes: [hashB])),
                       "an ad-hoc build: the hash is the pin")
        XCTAssertFalse(ModeBAddFlow.sameApp(sig, ModeBIdentity(appBundleID: otherID, route: .sideLoad, teamID: team, cdhashes: [hashA])))
    }

    /// r3 (c): the same app (bundle id and team) added again with a narrower manifest: the sheet replaces nothing; the
    /// grants the new manifest does not ask for go (one "app updated" line each), the kept one keeps its scope.
    func testReaddingTheSameAppWithANarrowerManifestDropsTheExtraGrants() throws {
        let f = try registry()
        try addHoldingApp(f, grants: ["feed.sessions", "feed.prs", "terminal.read"], signature: teamSig)
        XCTAssertTrue(held(f, .feedPRs))
        let rebuilt = ModeBAppSignature(identifier: appID, teamID: team, cdhashes: [hashB], teamVerified: true)
        let fl = flow(f, pick: try app(grants: ["feed.sessions"]), signature: rebuilt)
        fl.add()
        let c = try XCTUnwrap(fl.pending, fl.status ?? "")
        XCTAssertTrue(c.model.replaces == nil, "the same app replaces nothing")
        XCTAssertEqual(c.model.reads.map(\.grant), [.feedSessions], "review (5): only the grant it keeps")
        XCTAssertEqual(c.model.reads.map(\.on), [true])
        fl.enable()
        XCTAssertFalse(held(f, .feedPRs), "no longer asked for")
        XCTAssertFalse(held(f, .terminalRead))
        XCTAssertTrue(f.reg.grantStore.entry(ext, .feedPRs) == nil)
        XCTAssertTrue(held(f, .feedSessions))
        XCTAssertEqual(f.reg.grantStore.scope(ext, .feedSessions), .names(["api"]), "a kept grant keeps its scope")
        XCTAssertEqual(revokes(f, ModeBAddFlow.updateReason), ["feed.prs", "terminal.read"])
    }

    /// r3 (b) with a Lua half installed: another app takes only the grants the Lua half does not request (as Remove).
    func testAnotherAppOverAJoinedRecordKeepsTheLuaHalfsGrants() throws {
        let f = try registry()
        let rec = try f.reg.installLocal(from: try luaSource())
        XCTAssertEqual(f.reg.uninstallNotices, [], "no app to join: no notice")
        try f.reg.trust(id: ext)
        let fl = flow(f, pick: try app(), signature: adHocSig)
        fl.add()
        fl.enable()
        _ = f.reg.grantStore.grantFeeds(f.reg.grantHolder(for: rec))
        XCTAssertTrue(held(f, .feedQuestions))
        XCTAssertTrue(held(f, .feedPRs))
        let other = flow(f, pick: try app(grants: ["feed.sessions"], bundleID: otherID),
                         signature: ModeBAppSignature(identifier: otherID, teamID: nil, cdhashes: [hashB]))
        other.add()
        XCTAssertEqual(other.pending?.model.replaces, "Replaces \(appID)")
        XCTAssertEqual(other.pending?.model.reads.map(\.on), [true, true], "review (5): the Lua half's own grants stay on")
        other.enable()
        XCTAssertTrue(held(f, .feedQuestions), "the Lua half's own grant stays")
        XCTAssertTrue(held(f, .feedSessions))
        XCTAssertFalse(held(f, .feedPRs), "only the old app asked for it")
        XCTAssertEqual(revokes(f, ModeBAddFlow.replaceReason), ["feed.prs"])
    }

    // MARK: QA q1711 r3: a Lua half's helper only for its named app; a changed helper path revokes system.helper

    private func luaHelper(_ rel: String, app named: String? = nil) throws -> URL {
        try luaSource(grants: ["feed.sessions", "system.helper"],
                      native: (named.map { "app = \"\($0)\"\n" } ?? "") + "helper = \"\(rel)\"")
    }

    /// The app added (no helper of its own), the Lua half installed and trusted, system.helper granted.
    private func joinedWithHelper(_ f: Fixture, _ rel: String, app named: String?) throws {
        let fl = flow(f, pick: try app(grants: ["feed.sessions", "system.helper"]), signature: teamSig)
        fl.add()
        XCTAssertTrue(fl.pending != nil, fl.status ?? "")
        fl.enable()
        _ = try f.reg.installLocal(from: try luaHelper(rel, app: named))
        try f.reg.trust(id: ext)
        let rec = try XCTUnwrap(f.reg.record(id: ext))
        XCTAssertTrue(f.reg.grantStore.setGrant(f.reg.grantHolder(for: rec), .systemHelper, true))
        XCTAssertTrue(held(f, .systemHelper))
    }

    /// The half names the app: its helper runs; it names no app: the spec carries the refusal that says so.
    func testALuaHalfsHelperRunsOnlyWhenItsTableNamesTheApp() throws {
        let f = try registry()
        try joinedWithHelper(f, "Contents/Helpers/A", app: appID)
        let spec = try XCTUnwrap(f.reg.helperSpecs(f.reg.modeBIdentities).first)
        XCTAssertEqual(spec.helper, "Contents/Helpers/A")
        XCTAssertTrue(spec.refusal == nil)
        let g = try registry()
        try joinedWithHelper(g, "Contents/Helpers/A", app: nil)
        let refused = try XCTUnwrap(g.reg.helperSpecs(g.reg.modeBIdentities).first)
        XCTAssertEqual(refused.refusal, .halfNamesNoApp)
    }

    /// An update of the Lua half: the same helper path keeps system.helper; a changed one revokes it with one line.
    func testALuaUpdateThatChangesTheHelperRevokesSystemHelper() throws {
        let f = try registry()
        try joinedWithHelper(f, "Contents/Helpers/A", app: appID)
        _ = try f.reg.installLocal(from: try luaHelper("Contents/Helpers/A", app: appID))
        XCTAssertTrue(held(f, .systemHelper), "the same helper: kept")
        XCTAssertTrue(revokes(f, ExtensionHelperPath.changedReason).isEmpty)
        _ = try f.reg.installLocal(from: try luaHelper("Contents/Helpers/B", app: appID))
        XCTAssertFalse(held(f, .systemHelper), "a changed helper: revoked")
        XCTAssertEqual(revokes(f, ExtensionHelperPath.changedReason), ["system.helper"])
        XCTAssertEqual(ExtensionHelperPath.changedReason, "the helper changed")
        XCTAssertTrue(f.reg.helperSpecs(f.reg.modeBIdentities).isEmpty, "nothing runs until it is switched on again")
    }

    /// A re-add of the app whose manifest names another helper path revokes system.helper; the same path keeps it.
    func testAReAddThatChangesTheAppsHelperRevokesSystemHelper() throws {
        let f = try registry()
        func add(_ rel: String) throws {
            let fl = flow(f, pick: try app(grants: ["feed.sessions", "system.helper"], helper: rel), signature: teamSig)
            fl.add()
            XCTAssertTrue(fl.pending != nil, fl.status ?? "")
            fl.enable()
        }
        try add("Contents/Helpers/A")
        let holder = try XCTUnwrap(f.reg.nativeOnlyRecords(f.reg.modeBIdentities).first?.holder)
        XCTAssertTrue(f.reg.grantStore.setGrant(holder, .systemHelper, true))
        try add("Contents/Helpers/A")
        XCTAssertTrue(held(f, .systemHelper), "the same helper: kept")
        try add("Contents/Helpers/B")
        XCTAssertFalse(held(f, .systemHelper), "a changed helper: revoked")
        XCTAssertEqual(revokes(f, ExtensionHelperPath.changedReason), ["system.helper"])
    }
}
