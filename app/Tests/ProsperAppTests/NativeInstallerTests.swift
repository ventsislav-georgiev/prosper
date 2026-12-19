@testable import ProsperExtensions
import Foundation
import ProsperEngineKernel
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

/// #2721 (Ext v2 8b2b): the native install core (NativeInstaller): the move into the Applications folder, the re-check
/// of the moved code, LaunchServices, the install record, the enable sheet handoff, update and uninstall. The archives
/// and seams are NativeInstallFixture's; the Applications folder, the temp root and the record file are the row's own
/// tempDir()s; LaunchServices, the removal, the sheet, the scenes and the grants are recorders. No real ~/Applications,
/// no LaunchServices, no real code signature, no network, no real defaults, no sheet.
@MainActor
final class NativeInstallerTests: XCTestCase {
    private typealias Entry = NativeInstallFixture.Entry
    private let fx = NativeInstallFixture()
    private let id = NativeInstallFixture.id
    private nonisolated static let fixed = Date(timeIntervalSince1970: 1_800_000_000)

    /// Thread-safe recorder of the live effects (the seams are @Sendable).
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _registered: [URL] = [], _discarded: [URL] = []
        private var _failInApps = false
        var registered: [URL] { lock.withLock { _registered } }
        var discarded: [URL] { lock.withLock { _discarded } }
        /// The code check fails for code inside the Applications folder (a swap during the move).
        var failInApps: Bool {
            get { lock.withLock { _failInApps } }
            set { lock.withLock { _failInApps = newValue } }
        }
        func register(_ url: URL) { lock.withLock { _registered.append(url) } }
        func discard(_ url: URL) { lock.withLock { _discarded.append(url) } }
        /// #2721 (QA q1810 r1): a move whose destination path holds this text fails (the Seams.move seam).
        private var _failMoveInto: String?
        var failMoveInto: String? {
            get { lock.withLock { _failMoveInto } }
            set { lock.withLock { _failMoveInto = newValue } }
        }
        /// A move whose source path holds this text fails.
        private var _failMoveFrom: String?
        var failMoveFrom: String? {
            get { lock.withLock { _failMoveFrom } }
            set { lock.withLock { _failMoveFrom = newValue } }
        }
        /// The discard seam fails (nothing is moved).
        private var _failDiscard = false
        var failDiscard: Bool {
            get { lock.withLock { _failDiscard } }
            set { lock.withLock { _failDiscard = newValue } }
        }
        var handoffs: [NativeInstaller.Handoff] = []
        var closed: [String] = []
        var dropped: [String] = []
    }

    private struct Release {
        let version: String
        let archive: Data
        let dl: MarketClient.NativeDownload
    }

    /// A version of the listing whose app carries `marker` in Contents/Resources/marker.
    private func release(_ version: String, grants: [String], marker: String) -> Release {
        let archive = NativeInstallFixture.zip(NativeInstallFixture.bundle(grants: grants, extra: [
            .dir("Board.app/Contents/Resources/"),
            Entry(name: "Board.app/Contents/Resources/marker", data: Data(marker.utf8)),
        ]))
        return Release(version: version, archive: archive, dl: fx.reply(for: archive, version: version, grants: grants))
    }

    private struct Env {
        let tempRoot: URL
        let apps: URL
        let recordsFile: URL
        /// The stand-in Trash the discard seam moves into.
        let bin: URL
        let installer: NativeInstaller
        let calls: Calls
        let rec: NativeInstallFixture.Recorder
        var board: URL { apps.appendingPathComponent("Board.app", isDirectory: true) }
    }

    private func env(_ releases: [Release], latest: String? = nil, register: Bool = true,
                     dropGrants: (@MainActor (String) -> Void)? = nil) -> Env {
        let tempRoot = tempDir("native-installer-tmp"), apps = tempDir("native-installer-apps")
        let recordsFile = tempDir("native-installer-records").appendingPathComponent("native-installs.json")
        let bin = tempDir("native-installer-bin")
        let calls = Calls(), rec = NativeInstallFixture.Recorder()
        let byVersion = Dictionary(releases.map { ($0.version, $0) }, uniquingKeysWith: { a, _ in a })
        let first = releases.first ?? release("1.4.0", grants: [], marker: "none")
        let appsPath = apps.path
        var stage = fx.seams(first.dl, serve: first.archive, recorder: rec, code: { url, _ in
            calls.failInApps && url.path.hasPrefix(appsPath + "/") ? .fail("swapped") : .pass
        })
        stage.download = { _, v in
            guard let r = byVersion[v] else { throw MarketClient.MarketError.http(404, nil) }
            return r.dl
        }
        stage.archive = { _, v, _ in
            rec.archived()
            guard let r = byVersion[v] else { throw MarketClient.MarketError.http(404, nil) }
            return r.archive
        }
        let seams = NativeInstaller.Seams(
            stage: stage, tempRoot: tempRoot, applications: apps,
            register: { calls.register($0); return register },
            latestVersion: { _ in latest },
            // A stand-in Trash: the bundle moves into the row's own folder, under a fresh name, and that is returned.
            discard: { url in
                calls.discard(url)
                if calls.failDiscard { throw CocoaError(.fileWriteNoPermission) }
                let slot = bin.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
                let went = slot.appendingPathComponent(url.lastPathComponent, isDirectory: true)
                try FileManager.default.moveItem(at: url, to: went)
                return went
            },
            now: { Self.fixed },
            move: { from, to in
                if let text = calls.failMoveInto, to.path.contains(text) { throw CocoaError(.fileWriteNoPermission) }
                if let text = calls.failMoveFrom, from.path.contains(text) { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.moveItem(at: from, to: to)
            })
        let hooks = NativeInstaller.Hooks(
            enableSheet: { calls.handoffs.append($0) },
            closeScenes: { calls.closed.append($0) },
            dropGrants: { id in calls.dropped.append(id); dropGrants?(id) })
        let installer = NativeInstaller(seams: seams, records: NativeInstallRecords(file: recordsFile), hooks: hooks)
        return Env(tempRoot: tempRoot, apps: apps, recordsFile: recordsFile, bin: bin, installer: installer, calls: calls, rec: rec)
    }

    /// Every path below `dir` with its file bytes (folders and links by kind), sorted: the folder "as it was".
    private func snapshot(_ dir: URL) -> [String] {
        let fm = FileManager.default
        guard let walk = fm.enumerator(atPath: dir.path) else { return [] }
        var out: [String] = []
        while let rel = walk.nextObject() as? String {
            let url = dir.appendingPathComponent(rel)
            if let target = try? fm.destinationOfSymbolicLink(atPath: url.path) {
                out.append("\(rel) -> \(target)")
            } else if let data = fm.contents(atPath: url.path) {
                out.append("\(rel) = \(data.base64EncodedString())")
            } else {
                out.append("\(rel)/")
            }
        }
        return out.sorted()
    }

    private func marker(_ app: URL) -> String? {
        FileManager.default.contents(atPath: app.appendingPathComponent("Contents/Resources/marker").path)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func leftInTemp(_ e: Env) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: e.tempRoot.path)) ?? []
    }

    /// A foreign app bundle named `name` in `dir`, with `bundleID`.
    @discardableResult
    private func foreign(_ dir: URL, name: String = "Board.app", bundleID: String) throws -> URL {
        let app = dir.appendingPathComponent(name, isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try NativeInstallFixture.plist(["CFBundleIdentifier": bundleID]).write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    private func record(path: String, version: String = NativeInstallFixture.version) -> NativeInstallRecord {
        let m = fx.reply(for: Data("x".utf8), version: version).manifest
        return NativeInstallRecord(id: id, path: path, appBundleID: NativeInstallFixture.appID,
                                   appexBundleID: NativeInstallFixture.appexID, version: version, manifest: m,
                                   manifestText: nil, grants: m.grants ?? [], installedAt: Self.fixed)
    }

    // MARK: install

    /// The happy install: the app is moved into the Applications folder, its code and its appex's are checked again
    /// there, it is registered once, the install is recorded (on disk), and the manifest's grants go to the enable sheet.
    func testHappyInstallMovesRechecksRegistersRecordsAndHandsTheGrantsOn() async throws {
        let v1 = release("1.4.0", grants: ["feed.sessions", "terminal.read"], marker: "one")
        let e = env([v1])
        let result = await e.installer.install(id: id, version: "1.4.0")
        guard case .success(.installed(let rec)) = result else { return XCTFail("not installed: \(result)") }
        XCTAssertEqual(marker(e.board), "one")
        XCTAssertEqual(leftInTemp(e), [])
        let inApps = e.rec.checked.filter { $0.path.hasPrefix(e.apps.path + "/") }.map(\.lastPathComponent)
        XCTAssertEqual(inApps, ["Board.app", "BoardUI.appex"])
        XCTAssertEqual(e.calls.registered, [e.board])
        XCTAssertEqual(rec.path, e.board.path)
        XCTAssertEqual(rec.appBundleID, NativeInstallFixture.appID)
        XCTAssertEqual(rec.appexBundleID, NativeInstallFixture.appexID)
        XCTAssertEqual(rec.version, "1.4.0")
        XCTAssertEqual(rec.manifest, v1.dl.manifest)
        XCTAssertEqual(rec.manifestText, v1.dl.manifest_text)
        XCTAssertEqual(rec.grants, ["feed.sessions", "terminal.read"])
        XCTAssertEqual(rec.installedAt, Self.fixed)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).record(id) == rec)
        XCTAssertEqual(e.calls.handoffs, [NativeInstaller.Handoff(id: id, app: e.board, grants: ["feed.sessions", "terminal.read"])])
    }

    /// A bundle of the same name that is not this listing's recorded install is refused, and nothing changes: the
    /// foreign app stays byte for byte, nothing is registered, recorded or handed on, and the work folder is gone.
    func testNameClashWithAForeignBundleIsRefusedAndNothingChanges() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one")])
        try foreign(e.apps, bundleID: "com.example.Other")
        let before = snapshot(e.apps)
        let result = await e.installer.install(id: id, version: "1.4.0")
        XCTAssertEqual(result, .failure(.nameTaken("Board.app")))
        XCTAssertEqual(snapshot(e.apps), before)
        XCTAssertEqual(leftInTemp(e), [])
        XCTAssertEqual(e.calls.registered.count, 0)
        XCTAssertEqual(e.calls.handoffs.count, 0)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).all().isEmpty)
        XCTAssertTrue(result.failureText?.hasPrefix("Not installed: ") == true)
        XCTAssertTrue(result.failureText?.hasSuffix(" Nothing was changed.") == true)
    }

    /// A fresh install whose moved code fails the re-check is refused and the Applications folder is left as it was.
    func testInstallWhoseRecheckFailsLeavesTheFolderAsItWas() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one")])
        e.calls.failInApps = true
        let result = await e.installer.install(id: id, version: "1.4.0")
        XCTAssertEqual(result, .failure(.stage(.codeRequirement("swapped"))))
        XCTAssertEqual(snapshot(e.apps), [])
        XCTAssertEqual(leftInTemp(e), [])
        XCTAssertEqual(e.calls.registered.count, 0)
        XCTAssertEqual(e.calls.handoffs.count, 0)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).all().isEmpty)
    }

    /// LaunchServices refusing the app rolls the move back: the folder is as it was and nothing is recorded.
    func testRegisterFailureRollsTheMoveBack() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one")], register: false)
        let result = await e.installer.install(id: id, version: "1.4.0")
        XCTAssertEqual(result, .failure(.registerFailed))
        XCTAssertEqual(snapshot(e.apps), [])
        XCTAssertEqual(leftInTemp(e), [])
        XCTAssertEqual(e.calls.handoffs.count, 0)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).all().isEmpty)
    }

    /// A stage refusal (here a bad archive hash) changes nothing in the Applications folder.
    func testStageRefusalLeavesTheFolderAsItWas() async throws {
        let good = release("1.4.0", grants: ["feed.sessions"], marker: "one")
        let bad = Release(version: "1.4.0", archive: good.archive,
                          dl: fx.reply(for: good.archive, sha: String(repeating: "0", count: 64)))
        let e = env([bad])
        let result = await e.installer.install(id: id, version: "1.4.0")
        guard case .failure(.stage) = result else { return XCTFail("not a stage refusal: \(result)") }
        XCTAssertEqual(snapshot(e.apps), [])
        XCTAssertEqual(leftInTemp(e), [])
        XCTAssertEqual(e.calls.registered.count, 0)
    }

    // MARK: update

    /// An update replaces the recorded copy with the newest version, registers it, and holds the grant the person has
    /// not seen (returned, kept out of the record, no enable sheet).
    func testUpdateReplacesTheOldCopyAndHoldsNewGrants() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one"),
                     release("1.5.0", grants: ["feed.sessions", "terminal.read"], marker: "two")], latest: "1.5.0")
        guard case .success(.installed) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        let result = await e.installer.update(id: id)
        guard case .success(.updated(let rec, let held)) = result else { return XCTFail("not updated: \(result)") }
        XCTAssertEqual(held, ["terminal.read"])
        XCTAssertEqual(rec.grants, ["feed.sessions"])
        XCTAssertEqual(rec.version, "1.5.0")
        XCTAssertEqual(marker(e.board), "two")
        XCTAssertEqual(snapshot(e.apps).filter { !$0.hasPrefix("Board.app") }, [])
        XCTAssertEqual(leftInTemp(e), [])
        XCTAssertEqual(e.calls.registered.count, 2)
        XCTAssertEqual(e.calls.handoffs.count, 1)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).record(id) == rec)
    }

    /// An update whose moved code fails the re-check restores the old copy, keeps the old record and registers nothing.
    func testUpdateWhoseRecheckFailsRestoresTheOldCopy() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one"),
                     release("1.5.0", grants: ["feed.sessions"], marker: "two")], latest: "1.5.0")
        guard case .success(.installed(let v1)) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        let before = snapshot(e.apps)
        e.calls.failInApps = true
        let result = await e.installer.update(id: id)
        XCTAssertEqual(result, .failure(.stage(.codeRequirement("swapped"))))
        XCTAssertEqual(snapshot(e.apps), before)
        XCTAssertEqual(marker(e.board), "one")
        XCTAssertEqual(leftInTemp(e), [])
        XCTAssertEqual(e.calls.registered.count, 1)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).record(id) == v1)
    }

    /// The pure diff: every manifest grant the record has not seen, in manifest order.
    func testHeldGrantsAreTheOnesNotRecorded() {
        XCTAssertEqual(NativeInstaller.heldGrants(["a", "b", "c"], recorded: ["b"]), ["a", "c"])
        XCTAssertEqual(NativeInstaller.heldGrants(["a"], recorded: ["a", "z"]), [])
    }

    /// The newest version already installed is up to date and changes nothing; an id never installed is refused.
    func testUpdateWithNothingNewerChangesNothing() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one")], latest: "1.4.0")
        let none = await e.installer.update(id: id)
        XCTAssertEqual(none, .failure(.notInstalled(id)))
        guard case .success(.installed(let v1)) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        let before = snapshot(e.apps)
        let result = await e.installer.update(id: id)
        XCTAssertEqual(result, .success(.upToDate(v1)))
        XCTAssertEqual(snapshot(e.apps), before)
        XCTAssertEqual(e.calls.registered.count, 1)
    }

    // MARK: #2721 (QA q1810)

    /// r1 / QA q1811 n1: an update whose moved code fails the re-check, and whose new copy cannot be moved out to
    /// work/rejected (the move seam refuses): the new copy goes to the discard seam (the Trash) instead, the old copy is
    /// put back whole, the refusal is the re-check's, and the record is the old one.
    func testUpdateWhoseNewCopyCannotMoveOutSendsItToTheTrashAndRestoresTheOld() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one"),
                     release("1.5.0", grants: ["feed.sessions"], marker: "two")], latest: "1.5.0")
        guard case .success(.installed(let v1)) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        e.calls.failInApps = true
        e.calls.failMoveInto = "/rejected/"
        let result = await e.installer.update(id: id)
        guard case .failure(.stage) = result else { return XCTFail("not the re-check's refusal: \(result)") }
        let dest = e.apps.appendingPathComponent("Board.app", isDirectory: true)
        XCTAssertTrue(e.calls.discarded.contains(dest), "\(e.calls.discarded)")
        XCTAssertEqual(marker(dest), "one")
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).record(id) == v1)
        XCTAssertEqual(e.calls.registered.count, 1)
    }

    /// r1: the new copy moves out to work/rejected, but the old copy cannot be moved back from work/previous: the
    /// refusal is rollbackFailed and the old copy is in the stand-in Trash, whole; the record is the old one.
    func testUpdateWhoseRestoreFailsKeepsTheOldCopy() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one"),
                     release("1.5.0", grants: ["feed.sessions"], marker: "two")], latest: "1.5.0")
        guard case .success(.installed(let v1)) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        e.calls.failInApps = true
        e.calls.failMoveFrom = "/previous/"
        let result = await e.installer.update(id: id)
        guard case .failure(.rollbackFailed(let place?)) = result else { return XCTFail("not rollbackFailed: \(result)") }
        XCTAssertTrue(place.hasPrefix(e.bin.path + "/"), place)
        XCTAssertEqual(marker(URL(fileURLWithPath: place, isDirectory: true)), "one")
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).record(id) == v1)
    }

    /// r1 / QA q1811 n1: the new copy can be neither moved out nor sent to the Trash, so the old one cannot go back
    /// either: it stays in the work folder, which is kept, and the text names both places.
    func testRollbackFailureWithNoTrashKeepsTheWorkFolder() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one"),
                     release("1.5.0", grants: ["feed.sessions"], marker: "two")], latest: "1.5.0")
        guard case .success(.installed(let v1)) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        e.calls.failInApps = true
        e.calls.failMoveInto = "/rejected/"
        e.calls.failDiscard = true
        let result = await e.installer.update(id: id)
        guard case .failure(.leftInApplications(let at, let old?)) = result else { return XCTFail("not left: \(result)") }
        let dest = e.apps.appendingPathComponent("Board.app", isDirectory: true)
        XCTAssertEqual(at, dest.path)
        XCTAssertEqual(marker(dest), "two")
        XCTAssertTrue(old.hasPrefix(e.tempRoot.path + "/"), old)
        XCTAssertTrue(old.hasSuffix("/previous/Board.app"), old)
        XCTAssertEqual(marker(URL(fileURLWithPath: old, isDirectory: true)), "one")
        let text = result.failureText ?? ""
        XCTAssertTrue(text.contains(old) && text.contains(dest.path), text)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).record(id) == v1)
    }

    /// QA q1811 n1: a new install whose new copy can be neither moved back out nor sent to the Trash names where it
    /// is, not "Nothing was changed"; nothing is recorded.
    func testInstallWhoseRollbackFailsSaysWhereTheAppWasLeft() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one")])
        e.calls.failInApps = true
        e.calls.failMoveInto = "/rejected/"
        e.calls.failDiscard = true
        let result = await e.installer.install(id: id, version: "1.4.0")
        let dest = e.apps.appendingPathComponent("Board.app", isDirectory: true)
        XCTAssertEqual(result, .failure(.leftInApplications(at: dest.path, old: nil)))
        let text = result.failureText ?? ""
        XCTAssertTrue(text.contains(dest.path), text)
        XCTAssertFalse(text.contains("Nothing was changed"), text)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).all().isEmpty)
    }

    /// QA q1811 n1: the same new install with a working Trash: the new copy goes there and the re-check's refusal
    /// stands; the Applications folder is empty again.
    func testInstallWhoseNewCopyCannotMoveOutSendsItToTheTrash() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one")])
        e.calls.failInApps = true
        e.calls.failMoveInto = "/rejected/"
        let result = await e.installer.install(id: id, version: "1.4.0")
        guard case .failure(.stage) = result else { return XCTFail("not the re-check's refusal: \(result)") }
        let dest = e.apps.appendingPathComponent("Board.app", isDirectory: true)
        XCTAssertTrue(e.calls.discarded.contains(dest), "\(e.calls.discarded)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).all().isEmpty)
    }

    /// n1: a successful update hands the previous copy (work/previous/Board.app) to the discard seam (the Trash).
    func testUpdateSendsThePreviousCopyToTheDiscardSeam() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one"),
                     release("1.5.0", grants: ["feed.sessions"], marker: "two")], latest: "1.5.0")
        guard case .success(.installed) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        guard case .success(.updated) = await e.installer.update(id: id) else { return XCTFail("not updated") }
        XCTAssertEqual(e.calls.discarded.count, 1)
        let sent = e.calls.discarded.last?.path ?? ""
        XCTAssertTrue(sent.hasPrefix(e.tempRoot.path + "/") && sent.hasSuffix("/previous/Board.app"), sent)
        let inBin = (try? FileManager.default.contentsOfDirectory(atPath: e.bin.path)) ?? []
        XCTAssertEqual(inBin.count, 1)
        XCTAssertEqual(inBin.first.flatMap { marker(e.bin.appendingPathComponent($0).appendingPathComponent("Board.app")) }, "one")
        XCTAssertEqual(marker(e.board), "two")
    }

    /// n2: install of a version not newer than the record (older, or the same) is refused before anything is fetched:
    /// nothing moves and the record stays.
    func testInstallOfAVersionNotNewerThanTheRecordIsRefused() async throws {
        let e = env([release("1.2.0", grants: ["feed.sessions"], marker: "one"),
                     release("1.1.0", grants: ["feed.sessions"], marker: "old")])
        guard case .success(.installed(let v1)) = await e.installer.install(id: id, version: "1.2.0") else { return XCTFail("v1") }
        let before = snapshot(e.apps), fetched = e.rec.archiveCalls
        let older = await e.installer.install(id: id, version: "1.1.0")
        XCTAssertEqual(older, .failure(.notNewer(installed: "1.2.0", asked: "1.1.0")))
        let same = await e.installer.install(id: id, version: "1.2.0")
        XCTAssertEqual(same, .failure(.notNewer(installed: "1.2.0", asked: "1.2.0")))
        XCTAssertEqual(snapshot(e.apps), before)
        XCTAssertEqual(marker(e.board), "one")
        XCTAssertEqual(e.rec.archiveCalls, fetched)
        XCTAssertEqual(e.calls.registered.count, 1)
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).record(id) == v1)
    }

    /// n3: a records file that does not decode, or is over the cap, is moved aside to `<name>.bad-<unix time>` and the
    /// table starts empty; a set afterwards writes a new file and leaves the moved-aside bytes as they were.
    func testAnUnreadableRecordsFileIsMovedAsideAndKept() throws {
        let garbage = Data("{not json".utf8), big = Data(count: NativeInstallRecords.maxBytes + 1)
        for bytes in [garbage, big] {
            let file = tempDir("native-installer-records").appendingPathComponent("native-installs.json")
            try bytes.write(to: file)
            let records = NativeInstallRecords(file: file, now: Self.fixed)
            XCTAssertTrue(records.all().isEmpty)
            let aside = file.deletingLastPathComponent().appendingPathComponent("native-installs.json.bad-1800000000")
            XCTAssertEqual(records.setAside, aside)
            try records.set(record(path: "/Users/example/Applications/Board.app"), for: id)
            XCTAssertEqual(FileManager.default.contents(atPath: aside.path), bytes)
            XCTAssertEqual(NativeInstallRecords(file: file).all().count, 1)
        }
    }

    /// n3: when the bad file cannot be moved aside either, set refuses and the file stays byte for byte.
    func testARecordsFileThatCannotBeMovedAsideIsNeverWrittenOver() throws {
        let file = tempDir("native-installer-records").appendingPathComponent("native-installs.json")
        let garbage = Data("{not json".utf8)
        try garbage.write(to: file)
        let records = NativeInstallRecords(file: file, now: Self.fixed, moveAside: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertTrue(records.setAside == nil)
        XCTAssertThrowsError(try records.set(record(path: "/Users/example/Applications/Board.app"), for: id))
        XCTAssertEqual(FileManager.default.contents(atPath: file.path), garbage)
    }

    // MARK: uninstall

    /// Uninstall takes away the recorded bundle only (its exact URL), then closes the scenes, drops the grants and
    /// forgets the record; every other entry of the folder stays.
    func testUninstallRemovesOnlyTheRecordedPath() async throws {
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one")])
        guard case .success(.installed) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        try foreign(e.apps, name: "Other.app", bundleID: "com.example.Other")
        try Data("notes".utf8).write(to: e.apps.appendingPathComponent("notes.txt"))
        let others = snapshot(e.apps).filter { !$0.hasPrefix("Board.app") }
        let result = e.installer.uninstall(id: id)
        guard case .success = result else { return XCTFail("not removed: \(result)") }
        XCTAssertEqual(e.calls.discarded, [e.board])
        XCTAssertEqual(snapshot(e.apps), others)
        XCTAssertEqual(e.calls.closed, [id])
        XCTAssertEqual(e.calls.dropped, [id])
        XCTAssertTrue(NativeInstallRecords(file: e.recordsFile).record(id) == nil)
    }

    /// The live drop (ModeBAddFlow.remove on the registry's stores), here on scratch stores: the grants go, the audit
    /// lines stay and gain one revoke line.
    func testUninstallDropsTheGrantsAndKeepsTheAuditLines() async throws {
        let center = NotificationCenter()
        let identities = ModeBIdentityStore(store: scratchDefaults("native-installer-ids"), center: center)
        let grants = ExtensionGrantStore(defaults: scratchDefaults("native-installer-grants"), center: center)
        let log = ExtensionAuditLog(directory: tempDir("native-installer-audit"), now: { Self.fixed })
        let holder = GrantHolder(id: id, trusted: true, isSystem: false, requested: [.feedSessions])
        identities.set(ModeBIdentity(appBundleID: NativeInstallFixture.appID, route: .marketplace, teamID: "ABCDE12345"), for: id)
        XCTAssertEqual(grants.grantFeeds(holder), [.feedSessions])
        log.append(ext: id, grant: Grant.feedSessions.rawValue, op: "grant", outcome: "ok", detail: .reason("enable sheet in Settings"))
        let e = env([release("1.4.0", grants: ["feed.sessions"], marker: "one")], dropGrants: { ext in
            ModeBAddFlow.remove(ext, identities: identities, grants: grants, log: log)
        })
        guard case .success(.installed) = await e.installer.install(id: id, version: "1.4.0") else { return XCTFail("v1") }
        guard case .success = e.installer.uninstall(id: id) else { return XCTFail("not removed") }
        XCTAssertFalse(grants.isGranted(holder, .feedSessions))
        XCTAssertTrue(identities.identity(id) == nil)
        XCTAssertEqual(log.read(ext: id, limit: 10).map(\.op).sorted(), ["grant", "revoke"])
    }

    /// A record whose path is outside the Applications folder (another folder, a `..` that climbs out, a subfolder) is
    /// refused: nothing is taken away, no scene closed, no grant dropped, the record kept.
    func testUninstallRefusesARecordWhosePathPointsOutsideTheSeamFolder() async throws {
        let e = env([])
        let elsewhere = tempDir("native-installer-elsewhere")
        let outside = try foreign(elsewhere, bundleID: NativeInstallFixture.appID)
        try FileManager.default.createDirectory(at: e.apps.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let nested = try foreign(e.apps.appendingPathComponent("sub"), bundleID: NativeInstallFixture.appID)
        let climb = e.apps.path + "/../" + elsewhere.lastPathComponent + "/Board.app"
        for path in [outside.path, climb, nested.path] {
            let rec = record(path: path)
            try e.installer.records.set(rec, for: id)
            let before = snapshot(e.apps) + snapshot(elsewhere)
            XCTAssertEqual(e.installer.uninstall(id: id), .failure(.outsideApplications(path)), path)
            XCTAssertEqual(snapshot(e.apps) + snapshot(elsewhere), before, path)
            XCTAssertTrue(e.installer.records.record(id) == rec, path)
        }
        XCTAssertEqual(e.calls.discarded.count, 0)
        XCTAssertEqual(e.calls.closed.count, 0)
        XCTAssertEqual(e.calls.dropped.count, 0)
    }

    /// A record whose path in the folder now holds another app is refused, and that app stays.
    func testUninstallRefusesABundleThatIsNotTheRecordedOne() async throws {
        let e = env([])
        try foreign(e.apps, bundleID: "com.example.Other")
        try e.installer.records.set(record(path: e.board.path), for: id)
        let before = snapshot(e.apps)
        XCTAssertEqual(e.installer.uninstall(id: id), .failure(.notTheRecordedBundle(e.board.path)))
        XCTAssertEqual(snapshot(e.apps), before)
        XCTAssertEqual(e.calls.discarded.count, 0)
        XCTAssertEqual(e.calls.dropped.count, 0)
    }

    /// `inside`: a `.app` directly in the folder; a subfolder, `..`, `.`, a non-app name, or a path through a link
    /// that leads to the folder from elsewhere is not.
    func testInsideIsADirectAppChildOfTheFolderOnly() throws {
        let base = tempDir("native-installer-inside")
        let apps = base.appendingPathComponent("apps", isDirectory: true)
        try FileManager.default.createDirectory(at: apps.appendingPathComponent("sub"), withIntermediateDirectories: true)
        XCTAssertTrue(NativeInstaller.inside(apps.path + "/X.app", folder: apps))
        XCTAssertFalse(NativeInstaller.inside(apps.path + "/sub/X.app", folder: apps))
        XCTAssertFalse(NativeInstaller.inside(apps.path + "/sub/../X.app", folder: apps))
        XCTAssertFalse(NativeInstaller.inside(apps.path + "/./X.app", folder: apps))
        XCTAssertFalse(NativeInstaller.inside(apps.path + "/X", folder: apps))
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: apps)
        XCTAssertFalse(NativeInstaller.inside(link.path + "/X.app", folder: apps))
    }
}

private extension Result where Failure: LocalizedError {
    var failureText: String? {
        if case .failure(let e) = self { return e.errorDescription }
        return nil
    }
}
