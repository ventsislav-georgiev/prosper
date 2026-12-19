import ProsperExtensions
import AppKit
import Foundation
import ProsperEngineKernel

/// #2721 (Ext v2 8b2b): the second phase of the Marketplace native install path (docs/extension-api-v2.md section 7,
/// "Install path" steps 2, 5 and 6, "Updates" and "Removal"). NativeInstall.stage gives a verified staged bundle; this
/// moves it into the Applications folder, re-checks the moved code, registers it with LaunchServices, records the
/// install and hands the manifest's grants to the enable sheet. Update installs the newest Marketplace version the same
/// way and holds new grants for review; uninstall removes the recorded bundle only. Model and actions; the Settings rows
/// are #2722. Every live effect (the folder, LaunchServices, the removal, the sheet, the scenes, the grants) is a seam or
/// a hook, so a row touches only its own tempDir().

/// What an install leaves behind, one per extension (Marketplace) id: where the app is, its ids and version, the signed
/// manifest, and the grants the person has seen (handed to the enable sheet, or kept by an update).
struct NativeInstallRecord: Codable, Sendable, Equatable {
    /// The listing's Marketplace id (the extension id the manifest names).
    let id: String
    /// The installed bundle's path: a direct child of the Applications folder.
    let path: String
    let appBundleID: String
    let appexBundleID: String?
    let version: String
    /// The manifest decoded from the signed text, and that text as signed (nil only when the reply had none, which
    /// stage refuses).
    let manifest: MarketClient.NativeManifest
    let manifestText: String?
    /// The grants already put before the person: an update holds every manifest grant not in here (`heldGrants`).
    let grants: [String]
    let installedAt: Date
}

/// The install records as one JSON file (`[id: record]`), beside the extensions folder (~/.config/prosper). A row passes
/// a file in its own tempDir(). Thread-safe.
final class NativeInstallRecords: @unchecked Sendable {
    /// #2722 (QA q1813 n1): under XCTest a scratch home in the temp folder (as SecretPaths.home), so a test that hosts
    /// Settings > Extensions never opens the person's own records.
    static var defaultFile: URL {
        let home = NSClassFromString("XCTestCase") != nil
            ? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("prosper-xctest-native-home", isDirectory: true)
            : E2EConfig.home
        return home.appending(path: ".config/prosper/native-installs.json")
    }
    /// A file larger than this is not read (it is ours, but a stray one is not decoded whole).
    static let maxBytes = 4 << 20

    let file: URL
    private let lock = NSLock()
    private var table: [String: NativeInstallRecord]   // guarded by `lock`
    /// #2721 (QA q1810 n3): a records file that could not be read and could not be moved aside either. `set` then
    /// refuses, so the unread records are never written over.
    private let stuck: Bool
    /// Where an unreadable records file was moved (`<name>.bad-<unix time>`), nil when none was.
    let setAside: URL?

    /// #2721 (QA q1810 n3): a file that exists but cannot be read, is over `maxBytes`, or does not decode is moved
    /// aside to `<name>.bad-<unix time>` (`moveAside`; live FileManager.moveItem) and the table starts empty, so the next
    /// `set` cannot write over records it never read. No file at all is an empty table.
    init(file: URL = NativeInstallRecords.defaultFile, now: Date = Date(),
         moveAside: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }) {
        self.file = file
        var st = stat()
        guard lstat(file.path, &st) == 0 else {
            table = [:]; stuck = false; setAside = nil
            return
        }
        // The size from lstat, not URL resource values (cached on the URL: a caller's URL could carry a stale size).
        if st.st_mode & S_IFMT == S_IFREG, st.st_size <= off_t(Self.maxBytes), let data = try? Data(contentsOf: file),
           data.count <= Self.maxBytes,
           let t = try? JSONDecoder().decode([String: NativeInstallRecord].self, from: data) {
            table = t; stuck = false; setAside = nil
            return
        }
        table = [:]
        let stamp = Int(now.timeIntervalSince1970.rounded(.down))
        let first = file.deletingLastPathComponent().appendingPathComponent("\(file.lastPathComponent).bad-\(stamp)")
        let second = file.deletingLastPathComponent()
            .appendingPathComponent("\(file.lastPathComponent).bad-\(stamp)-\(UUID().uuidString.prefix(8))")
        if (try? moveAside(file, first)) != nil {
            stuck = false; setAside = first
        } else if (try? moveAside(file, second)) != nil {
            stuck = false; setAside = second
        } else {
            stuck = true; setAside = nil
        }
    }

    struct Unreadable: LocalizedError {
        var errorDescription: String? { "the install records file cannot be read and was left as it is" }
    }

    func record(_ id: String) -> NativeInstallRecord? { lock.withLock { table[id] } }
    func all() -> [String: NativeInstallRecord] { lock.withLock { table } }

    /// Writes the whole table (atomically); on a throw the table in memory is left as it was.
    func set(_ record: NativeInstallRecord?, for id: String) throws {
        try lock.withLock {
            if stuck { throw Unreadable() }
            var next = table
            next[id] = record
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(next).write(to: file, options: .atomic)
            table = next
        }
    }

    /// #2722: an update's held grants, accepted in Settings > Extensions: the record's grants become the manifest's
    /// grants that were already recorded or are in `held`, in the manifest's order. A grant the manifest no longer
    /// declares ("no longer asked for") is not kept. Written through `set`; nil when `id` has no record.
    @discardableResult
    func acceptGrants(_ id: String, held: [String]) throws -> NativeInstallRecord? {
        guard let old = record(id) else { return nil }
        let wanted = (old.manifest.grants ?? []).filter { old.grants.contains($0) || held.contains($0) }
        let next = NativeInstallRecord(id: old.id, path: old.path, appBundleID: old.appBundleID, appexBundleID: old.appexBundleID,
                                       version: old.version, manifest: old.manifest, manifestText: old.manifestText,
                                       grants: wanted, installedAt: old.installedAt)
        try set(next, for: id)
        return next
    }
}

@MainActor
final class NativeInstaller {
    /// The I/O of this phase, each replaceable by a row.
    struct Seams: Sendable {
        var stage: NativeInstall.Seams
        /// Where stage makes its work folder.
        var tempRoot: URL
        /// The Applications folder (live: ~/Applications).
        var applications: URL
        /// LaunchServices registration (live: LSRegisterURL(url, true)); false: it failed.
        var register: @Sendable (URL) -> Bool
        /// The newest Marketplace version of a listing; nil: none (never published, yanked, or not reachable).
        var latestVersion: @Sendable (String) async -> String?
        /// Takes a bundle away (live: FileManager.trashItem, so it can be put back from the Trash): the recorded bundle on
        /// uninstall, the previous copy after an update (#2721 QA q1810 n1), and the old copy a failed rollback could not
        /// put back (r1). Returns where it went.
        var discard: @Sendable (URL) throws -> URL
        var now: @Sendable () -> Date = { Date() }
        /// #2721 (QA q1810 r1): every move of `place` and its rollback (live: FileManager.moveItem); a row fails one.
        var move: @Sendable (_ from: URL, _ to: URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }

        static var live: Seams {
            Seams(stage: .live, tempRoot: FileManager.default.temporaryDirectory,
                  // E2EConfig.home: an isolated run (PROSPER_HOME) never installs into the real ~/Applications.
                  applications: E2EConfig.home.appendingPathComponent("Applications", isDirectory: true),
                  register: { LSRegisterURL($0 as CFURL, true) == 0 },
                  latestVersion: { await MarketClient.publishedVersion(id: $0) },
                  discard: { url in
                      var went: NSURL?
                      try FileManager.default.trashItem(at: url, resultingItemURL: &went)
                      return (went as URL?) ?? url
                  })
        }
    }

    /// What a new install hands to the enable sheet: the installed app and the grants its signed manifest asks for.
    struct Handoff: Equatable {
        let id: String
        let app: URL
        let grants: [String]
    }

    /// The app-side effects, injectable (no sheet, no scene, no grant store in a row unless it passes its own).
    struct Hooks {
        /// A new install's grants go to the enable sheet (live: ModeBAddFlow.prepare on the installed app).
        var enableSheet: @MainActor (Handoff) -> Void
        /// Closes the extension's scenes (live: ExtensionRegistry.panelCloser).
        var closeScenes: @MainActor (String) -> Void
        /// Drops the extension's grants, keeping its audit lines (live: ModeBAddFlow.remove with the registry's stores).
        var dropGrants: @MainActor (String) -> Void
    }

    enum Outcome: Equatable {
        case installed(NativeInstallRecord)
        /// The new version is in place; `held` are its grants the person has not seen, for review (not applied).
        case updated(NativeInstallRecord, held: [String])
        /// The recorded version is the newest: nothing was done.
        case upToDate(NativeInstallRecord)
    }

    enum Refusal: Error, LocalizedError, Equatable {
        /// Steps 1-4 refused, or the re-check of the moved code (NativeInstall.checkBundle) did.
        case stage(NativeInstall.Refusal)
        /// A bundle of that name is in the Applications folder and it is not this listing's recorded install.
        case nameTaken(String)
        /// An update whose app is named other than the recorded one.
        case nameChanged(old: String, new: String)
        case moveFailed(String)
        case registerFailed
        case recordFailed(String)
        case notInstalled(String)
        case noListing(String)
        /// #2721 (QA q1810 n2): `install` of a version not newer than the recorded one (a downgrade or a reinstall).
        case notNewer(installed: String, asked: String)
        /// #2721 (QA q1810 r1): a refusal after the move whose rollback did not work. `where`: the old copy, which could
        /// not be put back (in the Trash, or in the kept work folder); nil when there was no old copy and the new one
        /// could not be taken out of the Applications folder.
        case rollbackFailed(where: String?)
        /// #2721 (QA q1811 n1): a refusal after the move whose new copy could be neither moved out of the Applications
        /// folder nor sent to the Trash: it is still `at`. `old`: where the old copy is (as `rollbackFailed`), nil for a
        /// new install.
        case leftInApplications(at: String, old: String?)

        /// Where a failed rollback left the old copy, if it did.
        var oldCopy: String? {
            switch self {
            case .rollbackFailed(let place): return place
            case .leftInApplications(_, let old): return old
            default: return nil
            }
        }

        var errorDescription: String? {
            let why: String
            switch self {
            case .stage(let r): return r.errorDescription
            case .leftInApplications(let at, let old):
                let new = "Not installed: the install failed and the new app could not be taken out of the Applications "
                    + "folder or moved to the Trash. It is still at \(OutsideText.shown(at, max: 400)); Prosper has not "
                    + "recorded it."
                guard let old else { return new }
                return new + " The previous version is at \(OutsideText.shown(old, max: 400)); move it back to the "
                    + "Applications folder to use it."
            case .rollbackFailed(let place):
                guard let place else {
                    return "Not installed: the install failed and the new app could not be taken out of the Applications "
                        + "folder. Prosper has not recorded it."
                }
                return "Not updated: the update failed and the previous version could not be put back in the Applications "
                    + "folder. It is at \(OutsideText.shown(place, max: 400)); move it back to the Applications folder to use it."
            case .notNewer(let installed, let asked):
                why = "version \(OutsideText.shown(asked, max: 32)) is not newer than the installed "
                    + "\(OutsideText.shown(installed, max: 32))."
            case .nameTaken(let n):
                why = "another app named \"\(OutsideText.shown(n, max: 128))\" is already in the Applications folder."
            case .nameChanged(let old, let new):
                why = "the new version is named \"\(OutsideText.shown(new, max: 128))\", not \"\(OutsideText.shown(old, max: 128))\"."
            case .moveFailed(let m): why = "the app could not be moved into the Applications folder: \(m)."
            case .registerFailed: why = "the app could not be registered with the system."
            case .recordFailed(let m): why = "the install could not be recorded: \(m)."
            case .notInstalled(let id): why = "\(OutsideText.shown(id, max: 128)) is not installed from the Marketplace."
            case .noListing(let id): why = "the Marketplace has no version of \(OutsideText.shown(id, max: 128))."
            }
            return "Not installed: " + why + " Nothing was changed."
        }
    }

    enum RemoveRefusal: Error, LocalizedError, Equatable {
        case notInstalled(String)
        /// The recorded path is not a bundle directly inside the Applications folder.
        case outsideApplications(String)
        /// Something is at the recorded path, but it is not the recorded app (another bundle id, a link, a file).
        case notTheRecordedBundle(String)
        case discardFailed(String)

        var errorDescription: String? {
            let why: String
            switch self {
            case .notInstalled(let id): why = "\(OutsideText.shown(id, max: 128)) is not installed from the Marketplace."
            case .outsideApplications(let p): why = "the recorded app \(OutsideText.shown(p, max: 160)) is not in the Applications folder."
            case .notTheRecordedBundle(let p): why = "\(OutsideText.shown(p, max: 160)) is not the app Prosper installed."
            case .discardFailed(let m): why = "the app could not be moved to the Trash: \(m)."
            }
            return "Not removed: " + why + " Nothing was changed."
        }
    }

    let seams: Seams
    let records: NativeInstallRecords
    private let hooks: Hooks

    init(seams: Seams = .live, records: NativeInstallRecords = NativeInstallRecords(), hooks: Hooks) {
        self.seams = seams
        self.records = records
        self.hooks = hooks
    }

    /// The app's installer: the registry's scenes and grant stores, and the Add an app… flow's enable sheet.
    static func live(registry: ExtensionRegistry, addFlow: ModeBAddFlow) -> NativeInstaller {
        NativeInstaller(hooks: Hooks(
            enableSheet: { [weak addFlow] handoff in addFlow?.prepare(handoff.app) },
            closeScenes: { [weak registry] id in registry?.panelCloser?(id) },
            dropGrants: { [weak registry] id in
                guard let registry else { return }
                ModeBAddFlow.remove(id, identities: registry.modeBIdentities, grants: registry.grantStore, log: registry.grantAudit,
                                    luaRequested: registry.record(id: id)?.grantHolder.requested, ledgerPaths: registry.ledgerPaths)
            }))
    }

    // MARK: - install and update

    /// Stages `id`@`version` (NativeInstall.stage), then places it (`place`). The work folder goes afterwards, except when
    /// a failed rollback left the old copy in it (`rollbackFailed` naming a path inside it). #2721 (QA q1810 n2): a
    /// recorded id is installed only at a version newer than the record (SemanticVersion), never a downgrade.
    func install(id: String, version: String) async -> Result<Outcome, Refusal> {
        if let old = records.record(id), !(SemanticVersion(old.version) < SemanticVersion(version)) {
            return .failure(.notNewer(installed: old.version, asked: version))
        }
        let staged: NativeInstall.Staged
        switch await NativeInstall.stage(id: id, version: version, tempRoot: seams.tempRoot, seams: seams.stage) {
        case .failure(let r): return .failure(.stage(r))
        case .success(let s): staged = s
        }
        let result = place(staged)
        if case .failure(let r) = result, let place = r.oldCopy, NativeInstall.isUnder(place, root: staged.work.path) {
            return result   // the old copy is only in the work folder: it stays
        }
        RemoteInstaller.removeWorkFolder(staged.work, tempRoot: seams.tempRoot)
        return result
    }

    /// The newest Marketplace version of a recorded install, through `install`; the recorded version already newest is
    /// `upToDate` and changes nothing.
    func update(id: String) async -> Result<Outcome, Refusal> {
        guard let old = records.record(id) else { return .failure(.notInstalled(id)) }
        guard let latest = await seams.latestVersion(id) else { return .failure(.noListing(id)) }
        guard latest != old.version else { return .success(.upToDate(old)) }
        return await install(id: id, version: latest)
    }

    /// The grants of `manifest` the person has not seen: not in the recorded set. Order as the manifest lists them.
    nonisolated static func heldGrants(_ manifest: [String], recorded: [String]) -> [String] {
        manifest.filter { !recorded.contains($0) }
    }

    /// Steps 2, 5 and 6 over a staged bundle: the clash check, the move (an update moves the recorded copy aside into
    /// the work folder first), the re-check of the moved code, LaunchServices, the record, then the enable sheet (a new
    /// install) or the held grants (an update). A refusal after the move rolls back: the new copy goes back into the
    /// work folder and the old one returns to its place.
    private func place(_ staged: NativeInstall.Staged) -> Result<Outcome, Refusal> {
        let fm = FileManager.default
        let m = staged.manifest
        let name = staged.app.lastPathComponent
        let dest = seams.applications.appendingPathComponent(name, isDirectory: true)
        let old = records.record(m.id)
        if let old, old.path != dest.path {
            return .failure(.nameChanged(old: URL(fileURLWithPath: old.path).lastPathComponent, new: name))
        }
        let occupied = Self.exists(dest)
        if occupied, !Self.isRecordedBundle(dest, old) { return .failure(.nameTaken(name)) }

        var aside: URL?
        do {
            try fm.createDirectory(at: seams.applications, withIntermediateDirectories: true)
            if occupied {
                let folder = staged.work.appendingPathComponent("previous", isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appendingPathComponent(name, isDirectory: true)
                try seams.move(dest, target)
                aside = target
            }
        } catch {
            return .failure(.moveFailed(Self.describe(error)))
        }
        do {
            try seams.move(staged.app, dest)
        } catch {
            if !restore(aside, to: dest) { return .failure(keptOld(aside)) }
            return .failure(.moveFailed(Self.describe(error)))
        }
        // The code is checked again where it now lives: a move is not where a swap may happen.
        if let refusal = NativeInstall.checkBundle(dest, manifest: m, seams: seams.stage) {
            if let r = rollBack(dest, aside: aside, work: staged.work) { return .failure(r) }
            return .failure(.stage(refusal))
        }
        guard seams.register(dest) else {
            if let r = rollBack(dest, aside: aside, work: staged.work) { return .failure(r) }
            return .failure(.registerFailed)
        }
        let wanted = m.grants ?? []
        let held = old.map { Self.heldGrants(wanted, recorded: $0.grants) } ?? []
        let record = NativeInstallRecord(id: m.id, path: dest.path, appBundleID: m.app_bundle_id, appexBundleID: m.appex_bundle_id,
                                         version: m.version, manifest: m, manifestText: staged.signedText,
                                         grants: wanted.filter { !held.contains($0) }, installedAt: seams.now())
        do {
            try records.set(record, for: m.id)
        } catch {
            if let r = rollBack(dest, aside: aside, work: staged.work) { return .failure(r) }
            return .failure(.recordFailed(Self.describe(error)))
        }
        if old == nil {
            hooks.enableSheet(Handoff(id: m.id, app: dest, grants: wanted))
            return .success(.installed(record))
        }
        // #2721 (QA q1810 n1): the previous copy goes to the Trash, as uninstall's does, not out with the work folder.
        if let aside { _ = try? seams.discard(aside) }
        return .success(.updated(record, held: held))
    }

    /// The new copy at `dest` goes back into the work folder (removed with it), and the old copy, if one was moved
    /// aside, returns to `dest`. #2721 (QA q1810 r1): nil only when both worked (with no old copy, the first); else the
    /// refusal that says where each copy is.
    private func rollBack(_ dest: URL, aside: URL?, work: URL) -> Refusal? {
        let rejected = work.appendingPathComponent("rejected", isDirectory: true)
        try? FileManager.default.createDirectory(at: rejected, withIntermediateDirectories: true)
        let out = (try? seams.move(dest, rejected.appendingPathComponent(dest.lastPathComponent, isDirectory: true))) != nil
        // #2721 (QA q1811 n1): a new copy that cannot be moved out goes to the Trash (Seams.discard) before giving up;
        // if that fails too it is left at `dest`, and the refusal names it.
        if !out, (try? seams.discard(dest)) == nil {
            return .leftInApplications(at: dest.path, old: aside.map(keptOldPath))
        }
        return restore(aside, to: dest) ? nil : keptOld(aside)
    }

    /// The old copy back at `dest`; true when there is none or the move worked.
    private func restore(_ aside: URL?, to dest: URL) -> Bool {
        guard let aside else { return true }
        return (try? seams.move(aside, dest)) != nil
    }

    /// #2721 (QA q1810 r1): a rollback did not work. The old copy (when there is one) goes to the Trash (Seams.discard),
    /// where the person can find it and the system's clearing of the temp folder does not reach it; if that fails too
    /// it stays in the work folder, which `install` then keeps. The refusal names where it is.
    private func keptOld(_ aside: URL?) -> Refusal {
        .rollbackFailed(where: aside.map(keptOldPath))
    }

    /// Where the old copy ends up: the Trash (Seams.discard), else the work folder.
    private func keptOldPath(_ aside: URL) -> String {
        (try? seams.discard(aside))?.path ?? aside.path
    }

    // MARK: - uninstall

    /// Removes the recorded bundle (Seams.discard on that exact URL) when it is directly inside the Applications folder
    /// and is the recorded app; then closes the scenes, drops the grants (the audit lines stay) and forgets the record.
    /// A recorded path where nothing is any more is only forgotten. Never touches any other path.
    func uninstall(id: String) -> Result<NativeInstallRecord, RemoveRefusal> {
        guard let record = records.record(id) else { return .failure(.notInstalled(id)) }
        let url = URL(fileURLWithPath: record.path, isDirectory: true)
        guard Self.inside(record.path, folder: seams.applications) else { return .failure(.outsideApplications(record.path)) }
        if Self.exists(url) {
            guard Self.isRecordedBundle(url, record) else { return .failure(.notTheRecordedBundle(record.path)) }
            do { _ = try seams.discard(url) } catch { return .failure(.discardFailed(Self.describe(error))) }
        }
        hooks.closeScenes(id)
        hooks.dropGrants(id)
        try? records.set(nil, for: id)
        return .success(record)
    }

    /// True when the absolute `path` is a `.app` directly inside `folder`, read as text: no empty, `.` or `..` component,
    /// its parent the folder's path exactly, and the same folder by realpath (a link on the way cannot lead elsewhere).
    nonisolated static func inside(_ path: String, folder: URL) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), let name = parts.last, name.count > 4, name.hasSuffix(".app"),
              !parts.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        let parent = String(path.dropLast(name.count + 1))
        guard parent == folder.path,
              let realParent = NativeInstall.resolved(parent), let realFolder = NativeInstall.resolved(folder.path) else {
            return false
        }
        return realParent == realFolder
    }

    /// True when `url` is the recorded install: the record's path, a real folder (not a link), whose Info.plist names the
    /// recorded app bundle id.
    nonisolated static func isRecordedBundle(_ url: URL, _ record: NativeInstallRecord?) -> Bool {
        guard let record, record.path == url.path else { return false }
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, let root = NativeInstall.resolved(url.path) else { return false }
        return NativeInstall.plist(url, app: url, root: root)?["CFBundleIdentifier"] as? String == record.appBundleID
    }

    /// Anything at `url`, a dangling link included (lstat).
    nonisolated static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    private nonisolated static func describe(_ error: any Error) -> String {
        OutsideText.shown((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, max: 160)
    }
}
