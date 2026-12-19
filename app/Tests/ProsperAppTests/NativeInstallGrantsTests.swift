@testable import ProsperExtensions
import AppKit
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

/// #2722 (QA q1813): the grants side of NativeInstallModel over the real add flow (ModeBAddFlow.apply through
/// NativeInstallModel.grantPaths): Accept turns on exactly the reviewed feeds, applies before it records, never touches
/// the flow's sheet state; an update drops the grants no longer declared and refreshes the identity at once; a new
/// install whose hand-off is refused says why. Offscreen only: apps are fake bundles (an Info.plist in a tempDir()), the
/// signature is a fake (no real signature is read), the registry, grants and identities live on scratch defaults, the
/// records and the audit log in tempDir()s. No panel, no sheet, no window, no network, no real ~/Applications.
@MainActor
final class NativeInstallGrantsTests: XCTestCase {
    private let ext = "io.github.example.board"
    private let appID = "io.github.example.Board"
    private let cdhash = String(repeating: "ab", count: 20)
    private nonisolated static let fixed = Date(timeIntervalSince1970: 1_800_000_000)

    private var signature: ModeBAppSignature { ModeBAppSignature(identifier: appID, teamID: nil, cdhashes: [cdhash]) }

    /// Writes (or rewrites) a fake app bundle's Info.plist with a ProsperExtension dict.
    @discardableResult
    private func writeApp(_ url: URL, ext: String? = nil, bundleID: String? = nil, grants: [String],
                          minProsper: String = "1.0.0") throws -> URL {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let dict: [String: Any] = [
            "CFBundleIdentifier": bundleID ?? appID, "CFBundleName": "Board",
            "ProsperExtension": ["id": ext ?? self.ext, "api_level": 2, "min_prosper": minProsper, "grants": grants],
        ]
        try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }

    private func newApp(grants: [String]) throws -> URL {
        try writeApp(tempDir("native-grants-app").appendingPathComponent("Board.app", isDirectory: true), grants: grants)
    }

    /// A registry with no extension installed, on scratch defaults, its audit log in a tempDir().
    private func registry() throws -> ExtensionRegistry {
        let root = tempDir("native-grants-reg")
        let d = scratchDefaults("native-grants")
        d.set([String](), forKey: "trustedExtensionIDs")
        for sub in ["system", "user"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let reg = ExtensionRegistry(systemDir: root.appendingPathComponent("system"), userDir: root.appendingPathComponent("user"),
                                    hostVersion: "2.0.0", defaults: d)
        reg.discover()
        reg.grantAudit = ExtensionAuditLog(directory: tempDir("native-grants-log"), now: { Self.fixed })
        return reg
    }

    private func flow(_ reg: ExtensionRegistry) -> ModeBAddFlow {
        let sig = signature
        return ModeBAddFlow.live(registry: reg, pick: { nil }, signature: { _ in sig })
    }

    /// Enables `app` the way a new install's sheet does (prepare, then the sheet's Enable).
    private func enable(_ fl: ModeBAddFlow, _ app: URL) throws {
        fl.prepare(app)
        XCTAssertTrue(fl.pending != nil, fl.status ?? "no candidate")
        fl.enable()
    }

    private func held(_ reg: ExtensionRegistry, _ g: Grant) -> Bool {
        reg.grantStore.isGranted(GrantHolder(id: ext, trusted: true, isSystem: false, requested: [g]), g)
    }

    private func record(_ app: URL, version: String, manifestGrants: [String], grants: [String]) -> NativeInstallRecord {
        let m = MarketClient.NativeManifest(kind: "native", id: ext, title: "Board", version: version, app_bundle_id: appID,
                                            grants: manifestGrants,
                                            archive: .init(sha256: String(repeating: "0f", count: 32), bytes: 1024))
        return NativeInstallRecord(id: ext, path: app.path, appBundleID: appID, appexBundleID: nil, version: version,
                                   manifest: m, manifestText: nil, grants: grants, installedAt: Self.fixed)
    }

    private func records() -> NativeInstallRecords {
        NativeInstallRecords(file: tempDir("native-grants-records").appendingPathComponent("native-installs.json"))
    }

    /// The model over the flow's live grant paths; `update` stands for NativeInstaller.update (it records the new
    /// version as place does), `install` for NativeInstaller.install (it runs the hand-off as the live hook does).
    private func model(_ store: NativeInstallRecords, _ fl: ModeBAddFlow,
                       install: @escaping @MainActor (String) -> Result<NativeInstaller.Outcome, NativeInstaller.Refusal>
                           = { .failure(.noListing($0)) },
                       update: @escaping @MainActor () -> Result<NativeInstaller.Outcome, NativeInstaller.Refusal>
                           = { .failure(.noListing("x")) }) -> NativeInstallModel {
        let paths = NativeInstallModel.grantPaths(fl)
        return NativeInstallModel(records: store, actions: .init(
            install: { id, _ in install(id) },
            update: { _ in update() },
            uninstall: { .failure(.notInstalled($0)) },
            latestVersion: { _ in nil },
            applyGrants: paths.apply,
            refreshGrants: paths.refresh), addFlow: fl)
    }

    /// An update from 1.4.0 (`old` grants, all recorded) to 1.5.0 (`new` grants; the new ones held), with the app's
    /// Info.plist rewritten to the new version's grants first, as the new bundle would carry them.
    private func update(_ store: NativeInstallRecords, _ fl: ModeBAddFlow, app: URL, old: [String], new: [String],
                        minProsper: String = "1.0.0") async throws -> NativeInstallModel {
        try store.set(record(app, version: "1.4.0", manifestGrants: old, grants: old), for: ext)
        let held = new.filter { !old.contains($0) }
        let updated = record(app, version: "1.5.0", manifestGrants: new, grants: new.filter { !held.contains($0) })
        let m = model(store, fl, update: { [self] in
            do { try writeApp(app, grants: new, minProsper: minProsper) } catch { XCTFail("\(error)") }
            try? store.set(updated, for: ext)
            return .success(.updated(updated, held: held))
        })
        await m.update(id: ext)?.value
        return m
    }

    // MARK: r1: Accept turns on what the review shows

    /// A feed the person switched off in Grants before an update stays off after Accept: Accept turns on exactly the
    /// review's added feeds, not every requested feed (the enable sheet's blanket grantFeeds).
    func testAFeedSwitchedOffBeforeAnUpdateStaysOffAfterAccept() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions", "feed.prs"])
        try enable(fl, app)
        XCTAssertTrue(held(reg, .feedPRs))
        reg.grantStore.setGrant(GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedPRs]), .feedPRs, false)
        XCTAssertFalse(held(reg, .feedPRs))

        let m = try await update(store, fl, app: app, old: ["feed.sessions", "feed.prs"],
                                 new: ["feed.sessions", "feed.prs", "feed.questions"])
        XCTAssertEqual(m.reviews[ext]?.added, ["feed.questions"])
        XCTAssertFalse(held(reg, .feedQuestions), "nothing new goes live before Accept")
        m.accept(ext)
        XCTAssertTrue(held(reg, .feedQuestions), "the reviewed feed is on")
        XCTAssertFalse(held(reg, .feedPRs), "the feed switched off in Grants came back on")
        XCTAssertTrue(held(reg, .feedSessions))
        XCTAssertEqual(store.record(ext)?.grants, ["feed.sessions", "feed.prs", "feed.questions"])
        XCTAssertTrue(m.reviews[ext] == nil)
    }

    /// The review says what Accept leaves off: a grant that is not a feed is turned on in Grants.
    func testReviewSaysOtherGrantsAreTurnedOnInGrants() {
        XCTAssertTrue(NativeInstallModel.reviewNote(["feed.questions"]) == nil)
        XCTAssertEqual(NativeInstallModel.reviewNote(["feed.questions", "act.answer"]), NativeInstallModel.othersInGrants)
        XCTAssertTrue(NativeInstallModel.othersInGrants.contains("in Grants"))
    }

    // MARK: r2: Accept applies first, and never through the sheet

    /// A refused apply (here the app's Info.plist is gone) writes nothing: the record and its file stay as the update
    /// left them, the row's note is the refusal's own text, and the review stays for a later Accept.
    func testARefusedAcceptLeavesTheRecordAndShowsWhy() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions"])
        try enable(fl, app)
        let m = try await update(store, fl, app: app, old: ["feed.sessions"], new: ["feed.sessions", "feed.questions"])
        XCTAssertEqual(m.reviews[ext]?.added, ["feed.questions"])
        try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/Info.plist"))
        let before = store.record(ext)
        let bytes = try Data(contentsOf: store.file)

        m.accept(ext)
        XCTAssertEqual(m.notes[ext], .init(text: ModeBAddFlow.Refusal.notAnApp.text, isError: true))
        XCTAssertTrue(store.record(ext) == before, "the record was rewritten although the grants were refused")
        XCTAssertEqual(try Data(contentsOf: store.file), bytes)
        XCTAssertFalse(held(reg, .feedQuestions))
        XCTAssertEqual(m.reviews[ext]?.added, ["feed.questions"], "the review stays")
    }

    /// Accept uses no sheet state: an enable sheet open for another app (the Marketplace's new install) stays open,
    /// and the flow's status line is not touched.
    func testAcceptLeavesAnotherAppsOpenSheetAlone() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions"])
        try enable(fl, app)
        let m = try await update(store, fl, app: app, old: ["feed.sessions"], new: ["feed.sessions", "feed.questions"])

        let other = try writeApp(tempDir("native-grants-other").appendingPathComponent("Other.app", isDirectory: true),
                                 ext: "io.github.example.other", bundleID: appID, grants: ["feed.prs"])
        fl.prepare(other)
        let open = fl.pending
        XCTAssertEqual(open?.id, "io.github.example.other")
        let status = fl.status

        m.accept(ext)
        XCTAssertTrue(held(reg, .feedQuestions), "Accept applied")
        XCTAssertTrue(fl.pending == open, "Accept changed another app's open enable sheet")
        XCTAssertEqual(fl.status, status)
    }

    // MARK: r3: a refused hand-off is not silent

    /// A new install whose hand-off prepare refuses (no sheet opens) shows the refusal in the Marketplace's error line
    /// and the row's note.
    func testAHandOffRefusalAfterInstallShowsItsText() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = tempDir("native-grants-noplist").appendingPathComponent("Board.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let rec = record(app, version: "1.4.0", manifestGrants: ["feed.sessions"], grants: ["feed.sessions"])
        let m = model(store, fl, install: { _ in
            fl.prepare(app)   // the live enableSheet hook
            return .success(.installed(rec))
        })
        await m.install(id: ext, version: "1.4.0")?.value
        XCTAssertTrue(fl.pending == nil)
        XCTAssertEqual(m.installError, ModeBAddFlow.Refusal.notAnApp.text)
        XCTAssertEqual(m.notes[ext], .init(text: ModeBAddFlow.Refusal.notAnApp.text, isError: true))
    }

    /// A hand-off that opens its sheet puts no error up.
    func testAHandOffThatOpensItsSheetShowsNoError() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions"])
        let rec = record(app, version: "1.4.0", manifestGrants: ["feed.sessions"], grants: ["feed.sessions"])
        let m = model(store, fl, install: { _ in
            fl.prepare(app)
            return .success(.installed(rec))
        })
        await m.install(id: ext, version: "1.4.0")?.value
        XCTAssertEqual(fl.pending?.id, ext)
        XCTAssertTrue(m.installError == nil)
        XCTAssertTrue(m.notes[ext] == nil)
    }

    // MARK: update time: drops and the identity

    /// A grant the new version no longer declares is revoked at update, with no review (nothing new to consent to);
    /// the identity's manifest follows the new version.
    func testADroppedGrantIsRevokedAtUpdateWithoutAReview() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions", "feed.prs"])
        try enable(fl, app)
        XCTAssertTrue(held(reg, .feedPRs))
        let m = try await update(store, fl, app: app, old: ["feed.sessions", "feed.prs"], new: ["feed.sessions"])
        XCTAssertTrue(m.reviews[ext] == nil, "a review opened with nothing to accept")
        XCTAssertFalse(held(reg, .feedPRs), "the dropped grant is still held")
        XCTAssertTrue(held(reg, .feedSessions))
        XCTAssertEqual(reg.modeBIdentities.identity(ext)?.native?.grants, ["feed.sessions"])
        XCTAssertEqual(m.notes[ext], .init(text: "Updated to " + ExtensionRowText.version("1.5.0"), isError: false))
    }

    /// With new grants as well, the dropped one is already off when the review opens; the review lists both.
    func testADroppedGrantIsOffBeforeTheReviewOfAnAddedOne() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions", "feed.prs"])
        try enable(fl, app)
        let m = try await update(store, fl, app: app, old: ["feed.sessions", "feed.prs"],
                                 new: ["feed.sessions", "feed.questions"])
        XCTAssertEqual(m.reviews[ext], .init(id: ext, added: ["feed.questions"], dropped: ["feed.prs"]))
        XCTAssertFalse(held(reg, .feedPRs), "the dropped grant waits for the review")
        XCTAssertFalse(held(reg, .feedQuestions))
    }

    /// An update with no grant change still refreshes the identity's manifest (here min_prosper), and opens no review.
    func testAnUpdateWithNoGrantChangeRefreshesTheIdentity() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions"])
        try enable(fl, app)
        XCTAssertEqual(reg.modeBIdentities.identity(ext)?.native?.minProsper, "1.0.0")
        let m = try await update(store, fl, app: app, old: ["feed.sessions"], new: ["feed.sessions"], minProsper: "1.5.0")
        XCTAssertEqual(reg.modeBIdentities.identity(ext)?.native?.minProsper, "1.5.0")
        XCTAssertTrue(m.reviews[ext] == nil)
        XCTAssertTrue(held(reg, .feedSessions))
    }

    /// An app whose enable sheet was cancelled has no identity: the update step does not enable it behind the person.
    func testAnUpdateLeavesANeverEnabledAppAlone() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions"])
        _ = try await update(store, fl, app: app, old: ["feed.sessions"], new: ["feed.sessions"])
        XCTAssertTrue(reg.modeBIdentities.identity(ext) == nil, "the update enabled an app the person never enabled")
        XCTAssertFalse(held(reg, .feedSessions))
    }

    // MARK: records

    /// acceptGrants keeps the manifest's grants that were recorded or held, and leaves out one no longer declared.
    func testAcceptGrantsLeavesOutAGrantNoLongerDeclared() throws {
        let store = records()
        let app = URL(fileURLWithPath: "/Users/example/Applications/Board.app")
        try store.set(record(app, version: "1.5.0", manifestGrants: ["feed.sessions", "feed.questions"],
                             grants: ["feed.sessions", "feed.prs"]), for: ext)
        let next = try store.acceptGrants(ext, held: ["feed.questions"])
        XCTAssertEqual(next?.grants, ["feed.sessions", "feed.questions"])
        XCTAssertEqual(NativeInstallRecords(file: store.file).record(ext)?.grants, ["feed.sessions", "feed.questions"])
    }

    /// Under XCTest the default records file is in a scratch home, never under the person's home.
    func testDefaultRecordsFileIsAScratchHomeUnderXCTest() {
        let path = NativeInstallRecords.defaultFile.path
        XCTAssertFalse(path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path + "/"), path)
        XCTAssertTrue(path.contains("prosper-xctest-native-home"), path)
    }

    // MARK: QA q1814

    /// r1: an app whose enable sheet was cancelled (no identity) is not enabled by Accept: nothing goes live and no
    /// identity is set, and the acceptance is still recorded.
    func testAcceptOnACancelledAppRecordsOnly() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        let app = try newApp(grants: ["feed.sessions"])
        let m = try await update(store, fl, app: app, old: ["feed.sessions"], new: ["feed.sessions", "feed.questions"])
        XCTAssertEqual(m.reviews[ext]?.added, ["feed.questions"])
        m.accept(ext)
        XCTAssertTrue(reg.modeBIdentities.identity(ext) == nil, "Accept enabled an app whose sheet was cancelled")
        XCTAssertFalse(held(reg, .feedQuestions))
        XCTAssertFalse(held(reg, .feedSessions))
        XCTAssertEqual(store.record(ext)?.grants, ["feed.sessions", "feed.questions"])
        XCTAssertTrue(m.reviews[ext] == nil)
    }

    /// n1: apply over a different app (another team, or another ad-hoc build) is refused and writes nothing.
    func testApplyRefusesADifferentApp() throws {
        for (first, second) in [
            (ModeBAppSignature(identifier: appID, teamID: "TEAMAAAAAA", cdhashes: [cdhash], teamVerified: true),
             ModeBAppSignature(identifier: appID, teamID: "TEAMBBBBBB", cdhashes: [cdhash], teamVerified: true)),
            (ModeBAppSignature(identifier: appID, teamID: nil, cdhashes: [cdhash]),
             ModeBAppSignature(identifier: appID, teamID: nil, cdhashes: [String(repeating: "cd", count: 20)])),
        ] {
            let reg = try registry()
            let app = try newApp(grants: ["feed.sessions", "feed.prs"])
            try enable(ModeBAddFlow.live(registry: reg, pick: { nil }, signature: { _ in first }), app)
            let before = reg.modeBIdentities.identity(ext)
            XCTAssertTrue(before != nil)
            let other = ModeBAddFlow.live(registry: reg, pick: { nil }, signature: { _ in second })
            XCTAssertEqual(other.apply(app, only: [.feedSessions]), ModeBAddFlow.differentApp)
            XCTAssertTrue(reg.modeBIdentities.identity(ext) == before, "the identity changed")
            XCTAssertTrue(held(reg, .feedPRs), "a grant was taken")
        }
    }

    /// n2: while an enable sheet is open, an install of another id starts nothing.
    func testNoInstallStartsWhileAnEnableSheetIsOpen() async throws {
        let reg = try registry(), fl = flow(reg), store = records()
        fl.prepare(try newApp(grants: ["feed.sessions"]))
        XCTAssertEqual(fl.pending?.id, ext)
        var started = 0
        let m = model(store, fl, install: { started += 1; return .failure(.noListing($0)) })
        XCTAssertTrue(m.sheetOpen)
        XCTAssertTrue(m.install(id: "io.github.example.other", version: "1.0.0") == nil)
        XCTAssertEqual(started, 0)
        XCTAssertFalse(m.isRunning("io.github.example.other"))
        XCTAssertEqual(fl.pending?.id, ext, "the open sheet was replaced")
    }

    // MARK: the shared model

    /// One model per registry, by identity: another registry gets its own.
    func testLiveModelIsOnePerRegistry() throws {
        let a = try registry(), b = try registry()
        let ma = NativeInstallModel.live(registry: a)
        XCTAssertTrue(NativeInstallModel.live(registry: a) === ma)
        let mb = NativeInstallModel.live(registry: b)
        XCTAssertFalse(mb === ma, "another registry got the first registry's model")
        XCTAssertTrue(NativeInstallModel.live(registry: b) === mb)
    }
}
