import ProsperExtensions
import AppKit
import ProsperEngineKernel
import ProsperExtensionKit
import Security
import SwiftUI
import UniformTypeIdentifiers

// #2625: the enable sheet for a mode (b) record (docs/extension-api-v2.md section 6, "The user's view"), kept minimal:
// the name, the bundle id and the team (or "Not from the Marketplace" for a side-load), and the grants it asks for
// with one line each, the write grants set apart. Read from the #2624 grant store; Enable grants the requested feeds in
// one click (ExtensionGrantStore.grantFeeds). Action grants stay off until their first use. The full Grants section is
// #2635's, not this sheet's.
// #2653: the lines are #2635's ExtensionGrantText.line, an action grant still waiting for its answer reads "asks at
// first use", and the title and bundle id are outside data (OutsideText.shown, Text(verbatim:)). ModeBAddFlow is the
// Settings > Extensions "Add an app…" flow that shows the sheet and writes the record's identity.

struct ModeBEnableSheetModel: Equatable {
    struct Line: Equatable {
        let grant: Grant
        /// ExtensionGrantText.line (#2635): the Grants section's own text.
        let text: String
        /// Held now (ExtensionGrantStore.isGranted).
        let on: Bool
        /// An action grant not answered yet (ExtensionGrantStore.needsFirstUse): shown as `firstUseNote`.
        let firstUse: Bool
    }

    static let firstUseNote = "asks at first use"
    static let titleMax = 80

    /// Cleaned and cut (OutsideText.shown): the manifest's title is outside data.
    let title: String
    /// Cleaned (OutsideText.shown): the app's own Info.plist wrote it.
    let bundleID: String
    /// sourceText: "From the Marketplace" for a Marketplace record, "Not from the Marketplace" (with its team) for a side-load.
    let source: String
    /// Feeds and the passive terminal read.
    let reads: [Line]
    /// Actions, typing and the helper: set apart.
    let writes: [Line]
    /// #2665 (QA q1699 r3): "Replaces <bundle id>" when the id already has another app's identity (replaceText); nil: none.
    let replaces: String?

    /// #2665 (review): `replacing` another app, the lines read as Enable leaves them: every grant off and unanswered
    /// except those in `keeping` (an installed Lua half's own requests, which the replace keeps).
    init(record: ModeBRecord, grants: ExtensionGrantStore, replacing: ModeBIdentity? = nil, keeping: [Grant] = []) {
        title = OutsideText.shown(record.title, max: Self.titleMax)
        bundleID = OutsideText.shown(record.identity.appBundleID, max: 255)
        source = Self.sourceText(record.identity)
        replaces = replacing.map { Self.replaceText($0, by: record.identity) }
        let h = record.holder
        let lines = h.requested.map { g in
            let fresh = replacing != nil && !keeping.contains(g)
            return Line(grant: g, text: ExtensionGrantText.line(g), on: !fresh && grants.isGranted(h, g),
                        firstUse: fresh ? (g.isAction && h.trusted && !h.isSystem) : grants.needsFirstUse(h, g))
        }
        reads = lines.filter { !Self.isWrite($0.grant) }
        writes = lines.filter { Self.isWrite($0.grant) }
    }

    /// Where the app comes from (#2653, doc sections 2 and 7): only a route 1 identity (Prosper's own team, which only
    /// a Marketplace build carries) reads as its team; a side-load reads "Not from the Marketplace", with the team of a
    /// team-signed build in parentheses.
    static func sourceText(_ identity: ModeBIdentity) -> String {
        let team = identity.teamID.map { OutsideText.shown($0, max: 20) }
        switch identity.route {
        case .marketplace: return "From the Marketplace"
        case .sideLoad: return team.map { "Not from the Marketplace (Team \($0))" } ?? "Not from the Marketplace"
        }
    }

    /// #2665: the line naming the app an Enable replaces: its bundle id, and its source when the bundle id is the same
    /// (another team or build of it).
    static func replaceText(_ old: ModeBIdentity, by new: ModeBIdentity) -> String {
        let id = OutsideText.shown(old.appBundleID, max: 255)
        return old.appBundleID == new.appBundleID ? "Replaces \(id) (\(sourceText(old)))" : "Replaces \(id)"
    }

    /// A write grant: it changes something (an action, typing into a session, running a helper).
    static func isWrite(_ g: Grant) -> Bool { g.kind == .action || g.kind == .system }

    /// Enable: the requested feeds in one click. Returns the grants turned on.
    /// #2722 (QA q1813 r1): `only` narrows it to those of the requested feeds (an update's review: exactly the grants
    /// it listed), so a requested feed the person switched off in Grants stays off; nil: every requested feed.
    @discardableResult
    static func enable(_ record: ModeBRecord, grants: ExtensionGrantStore, only: [Grant]? = nil) -> [Grant] {
        let h = record.holder
        guard let only else { return grants.grantFeeds(h) }
        return grants.grantFeeds(GrantHolder(id: h.id, trusted: h.trusted, isSystem: h.isSystem,
                                             requested: h.requested.filter { only.contains($0) }))
    }
}

struct ModeBEnableSheet: View {
    let model: ModeBEnableSheetModel
    let onEnable: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: sz(12)) {
            Text(verbatim: "Enable \(model.title)?").font(Neon.font(.headline)).foregroundStyle(Neon.textPrimary)
            VStack(alignment: .leading, spacing: sz(2)) {
                Text(verbatim: model.bundleID).font(Neon.font(.caption, design: .monospaced))
                    .foregroundStyle(Neon.textPrimary)
                Text(verbatim: model.source).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                if let replaces = model.replaces {
                    Text(verbatim: replaces).font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
                }
            }
            if !model.reads.isEmpty {
                section("It asks to read", model.reads)
            }
            if !model.writes.isEmpty {
                NeonDivider()
                section("It asks to act (each is confirmed once, at its first use)", model.writes)
            }
            if model.reads.isEmpty && model.writes.isEmpty {
                Text("It asks for no grants.").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).buttonStyle(.neon).keyboardShortcut(.cancelAction)
                Button("Enable", action: onEnable).buttonStyle(.neon).keyboardShortcut(.defaultAction)
            }
        }
        .padding(sz(16))
        .frame(width: sz(380))
        .background(SettingsBackground())
    }

    private func section(_ heading: String, _ lines: [ModeBEnableSheetModel.Line]) -> some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            Text(heading).font(Neon.font(.subheadline, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            ForEach(lines, id: \.grant) { line in
                HStack(spacing: sz(6)) {
                    Image(systemName: line.on ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(line.on ? Color.accentColor : Neon.textSecondary)
                        .accessibilityHidden(true)
                    Text(verbatim: line.text).foregroundStyle(Neon.textPrimary)
                    if line.firstUse {
                        Text(verbatim: ModeBEnableSheetModel.firstUseNote).foregroundStyle(Neon.textSecondary)
                    }
                }
                .font(Neon.font(.callout))
                .accessibilityElement(children: .combine)
            }
        }
    }
}

// MARK: - #2658: the app's own manifest, kept with its identity

/// #2658: a mode (b) app's ProsperExtension dict as Add an App… read it (docs/extension-api-v2.md section 2), stored in
/// its ModeBIdentity (ModeBIdentityStore, the one store). With no installed Lua extension of the same id it is the
/// whole record (a native-only record, whose trust is `trusted`); with one, its grants join the Lua half's (the union).
struct ModeBNativeManifest: Codable, Sendable, Equatable {
    /// At most this many grant names and unknown names are kept (outside data).
    static let maxNames = 32

    /// The app's display name (CFBundleDisplayName, else CFBundleName, else the id), cleaned.
    var title: String
    /// The known grant names, in plist order, each once.
    var grants: [String]
    /// Names this Prosper does not know, cleaned; ignored, listed in the row's issues.
    var unknownGrants: [String]
    var apiLevel: Int?
    var minProsper: String?
    /// The trust of a native-only record: set by Enable, cleared by Untrust (ExtensionRegistry.setNativeTrust). With a
    /// Lua half the Lua record's trust is the record's one switch and this follows it.
    var trusted: Bool
    /// #2632: the resident helper the app names (its ProsperExtension dict's `helper`), a path relative to the app
    /// bundle, kept as written (at most `helperMax` bytes, else dropped); checked at every start (ExtensionHelperPath).
    var helper: String?
    /// #2632: where the app was when Add an App… read it (absolute). The helper is resolved inside this bundle, and the
    /// bundle's signature must still match the identity's pin at every start. nil for an identity written before #2632.
    var appPath: String?

    static let helperMax = 1024

    /// #2632: a helper path as kept: at most `helperMax` bytes, else none (the start's checks refuse the rest).
    static func kept(helper: String?) -> String? { helper.flatMap { $0.utf8.count <= helperMax ? $0 : nil } }

    init(title: String, grantNames: [String], apiLevel: Int? = nil, minProsper: String? = nil, trusted: Bool = false,
         helper: String? = nil, appPath: String? = nil) {
        self.helper = Self.kept(helper: helper)
        self.appPath = appPath
        self.title = OutsideText.shown(title, max: ModeBEnableSheetModel.titleMax)
        var seen = Set<Grant>()
        let named = grantNames.prefix(Self.maxNames)
        grants = named.compactMap { Grant(rawValue: $0) }.filter { seen.insert($0).inserted }.map(\.rawValue)
        unknownGrants = named.filter { Grant(rawValue: $0) == nil }.map { OutsideText.shown($0, max: 64) }
        self.apiLevel = apiLevel
        self.minProsper = minProsper.map { OutsideText.shown($0, max: 32) }
        self.trusted = trusted
    }

    /// The known grants.
    var requested: [Grant] { grants.compactMap { Grant(rawValue: $0) } }

    /// The row's issues: one line per ignored name.
    var issues: [String] { unknownGrants.map { "grant \"\($0)\" is unknown; ignored" } }

    /// The union of two halves' requests: `first` in order, then what only `second` asks for.
    static func union(_ first: [Grant], _ second: [Grant]) -> [Grant] {
        first + second.filter { !first.contains($0) }
    }
}

// MARK: - #2653: Settings > Extensions, "Add an app…"

/// What the signature seam reads from an app bundle: its signing identifier, its team (nil: ad-hoc) and its cdhash
/// values as 40 lowercase hex digits (ExtensionPeerRequirement.validCDHash).
struct ModeBAppSignature: Equatable, Sendable {
    let identifier: String
    let teamID: String?
    let cdhashes: [String]
    /// #2653: the code met its own identity's team pin (ExtensionPeerRequirement.text: anchor apple generic, leaf OU =
    /// the team, identifier). A self-signed certificate can name any team, Prosper's included; only this check makes
    /// the team real. False for ad-hoc code (no team) and for a failed check.
    let teamVerified: Bool

    init(identifier: String, teamID: String?, cdhashes: [String], teamVerified: Bool = false) {
        self.identifier = identifier
        self.teamID = teamID
        self.cdhashes = cdhashes
        self.teamVerified = teamVerified
    }
}

/// #2653: the mode (b) enable flow (docs/extension-api-v2.md section 3 mode (b), section 7 route 2), kept minimal. The
/// person picks an app (a seam: rows never open a panel); its Info.plist gives the bundle id and the ProsperExtension
/// dict (section 2: a mode (b) app's manifest); its signature (a seam over SecStaticCode) gives the identity: Prosper's
/// own team makes a route marketplace identity (team plus bundle id; only a Marketplace build carries it), any other
/// team a side-load pinned to that team, an ad-hoc build a side-load pinned to its cdhash values (both "Not from the
/// Marketplace"). A team counts only when the code meets its own team pin (ModeBAppSignature.teamVerified). The record
/// is the installed, trusted extension with the manifest's id (ExtensionRegistry.modeBRecords), its grants the union of
/// both halves', or, #2658, with no such extension installed, a native-only record built from the app's own manifest
/// (its identity carries the manifest, ModeBNativeManifest); the sheet shows it,
/// Enable writes the identity through ModeBIdentityStore.set (its didChange makes the XPC lifecycle register the broker
/// on the first record) and grants the feeds; Remove clears it.
@MainActor
final class ModeBAddFlow: ObservableObject {
    /// What the sheet is shown for.
    struct Candidate: Equatable, Identifiable {
        let record: ModeBRecord
        let model: ModeBEnableSheetModel
        var id: String { record.id }
    }

    /// The installed extension an app names: its title and its grant holder (registry record, trust and requests).
    typealias Lookup = @MainActor (String) -> (title: String, holder: GrantHolder)?
    /// #2658: the installed extension's `[extension.native]` (QA q1661 n5); nil: none, or no such extension.
    typealias NativeLookup = @MainActor (String) -> NativeHalf?

    nonisolated static let manifestKey = "ProsperExtension"
    /// An Info.plist larger than this is not read (outside data).
    nonisolated static let plistMaxBytes = 1 << 20
    static let enableReason = "enable sheet in Settings"

    let identities: ModeBIdentityStore
    let grants: ExtensionGrantStore
    let log: ExtensionAuditLog?
    /// #2664: the ledger paths a Remove clears (the registry's); nil: none are touched.
    let ledgerPaths: ExtensionLedgerPaths?
    private let pick: @MainActor () -> URL?
    private let signature: (URL) -> ModeBAppSignature?
    private let lookup: Lookup
    private let nativeHalf: NativeLookup
    /// #2658: the running Prosper's version, against an app's min_prosper.
    private let hostVersion: String

    @Published private(set) var pending: Candidate?
    /// The last refusal or outcome, shown under the action; nil: no line.
    @Published private(set) var status: String?

    init(identities: ModeBIdentityStore, grants: ExtensionGrantStore, log: ExtensionAuditLog?,
         pick: @escaping @MainActor () -> URL?, signature: @escaping (URL) -> ModeBAppSignature?, lookup: @escaping Lookup,
         nativeHalf: @escaping NativeLookup = { _ in nil }, hostVersion: String = ExtensionRegistry.bundleVersion,
         ledgerPaths: ExtensionLedgerPaths? = nil) {
        self.ledgerPaths = ledgerPaths
        self.identities = identities
        self.grants = grants
        self.log = log
        self.pick = pick
        self.signature = signature
        self.lookup = lookup
        self.nativeHalf = nativeHalf
        self.hostVersion = hostVersion
    }

    /// The app's flow: the registry's records, its grant store and audit log, the shared identity store, the real panel
    /// and the real signature read.
    /// #2658: rows pass their own `pick` and `signature` (no panel, no real signature) and keep the registry wiring.
    static func live(registry: ExtensionRegistry, pick: @escaping @MainActor () -> URL? = { ModeBAddFlow.openPanel() },
                     signature: @escaping (URL) -> ModeBAppSignature? = { ModeBAddFlow.readSignature($0) }) -> ModeBAddFlow {
        ModeBAddFlow(identities: registry.modeBIdentities, grants: registry.grantStore, log: registry.grantAudit,
                     pick: pick, signature: signature,
                     lookup: { [weak registry] id in
                         registry?.record(id: id).map { (title: $0.manifest.extension.title, holder: $0.grantHolder) }
                     },
                     nativeHalf: { [weak registry] id in registry?.record(id: id)?.manifest.extension.native },
                     hostVersion: registry.hostVersion, ledgerPaths: registry.ledgerPaths)
    }

    /// "Add an app…": the panel, then `prepare`. A cancelled panel changes nothing.
    func add() {
        guard let app = pick() else { return }
        prepare(app)
    }

    /// Reads and checks the app; on success the sheet is shown (`pending`), on a refusal `status` says why. Nothing is
    /// written here.
    func prepare(_ app: URL) {
        pending = nil
        switch Self.candidate(app, signature: signature, lookup: lookup, nativeHalf: nativeHalf, hostVersion: hostVersion) {
        case .success(let record):
            status = nil
            // #2665 (QA q1699 r3): the sheet names the app it replaces
            let replaced = identities.identity(record.id).flatMap { Self.sameApp($0, record.identity) ? nil : $0 }
            // #2665 (review): and shows the grants as Enable leaves them (resetGrants): a replace keeps only a Lua half's own
            let keeping = replaced == nil ? [] : (lookup(record.id)?.holder.requested ?? [])
            pending = Candidate(record: record, model: ModeBEnableSheetModel(record: record, grants: grants, replacing: replaced,
                                                                             keeping: keeping))
        case .failure(let refusal):
            status = refusal.text
        }
    }

    /// Enable: the identity through ModeBIdentityStore.set, then the requested feeds (one audit line each, as the Grants
    /// section writes a grant).
    func enable() {
        guard let c = pending else { return }
        pending = nil
        let old = identities.identity(c.record.id)   // read now: the store may have changed since the sheet opened
        identities.set(c.record.identity, for: c.record.id)
        if let old { resetGrants(c.record, over: old) }
        if let old { revokeHelperIfChanged(c.record, over: old) }   // QA q1711 r3
        for g in ModeBEnableSheetModel.enable(c.record, grants: grants) {
            log?.append(ext: c.record.id, grant: g.rawValue, op: "grant", outcome: "ok", detail: .reason(Self.enableReason))
        }
        status = "Enabled \(c.model.title): \(c.model.source)"
    }

    /// Cancel: nothing is written.
    func cancel() { pending = nil }

    /// #2722 (QA q1813 r1, r2): the Settings review's Accept and an update's own step, with no sheet: `pending` and
    /// `status` are not touched, so an enable sheet open for another app stays as it is. The app is read and checked as
    /// `prepare` does; a refusal writes nothing and returns its text. Otherwise the identity is set (its manifest
    /// refreshed), the grants the app no longer asks for go (resetGrants, one revoke line each), a changed helper is
    /// revoked, and of `only` exactly the feeds are turned on (one grant line each): a requested feed outside `only`
    /// is left as the person set it. `ifEnabled`: an app with no identity yet (its enable sheet was cancelled) is left
    /// alone (nil).
    func apply(_ app: URL, only: [Grant], ifEnabled: Bool = false) -> String? {
        let record: ModeBRecord
        switch Self.candidate(app, signature: signature, lookup: lookup, nativeHalf: nativeHalf, hostVersion: hostVersion) {
        case .failure(let refusal): return refusal.text
        case .success(let r): record = r
        }
        let old = identities.identity(record.id)
        if ifEnabled, old == nil { return nil }
        // #2722 (QA q1814 n1): another app (team, bundle id or ad-hoc code) is trusted only through its own sheet.
        if let old, !Self.sameApp(old, record.identity) { return Self.differentApp }
        identities.set(record.identity, for: record.id)
        if let old { resetGrants(record, over: old) }
        if let old { revokeHelperIfChanged(record, over: old) }
        for g in ModeBEnableSheetModel.enable(record, grants: grants, only: only) {
            log?.append(ext: record.id, grant: g.rawValue, op: "grant", outcome: "ok", detail: .reason(Self.updateReason))
        }
        return nil
    }

    static let replaceReason = "app replaced"
    static let updateReason = "app updated"
    static let differentApp = "This is a different app than the one you enabled; use Add an App… to enable it."

    /// #2665 (QA q1699 r3): the same app (sameApp) keeps only the grants its new manifest asks for (the record's, the
    /// union with a Lua half); another app starts as a fresh add: every grant goes, or with a Lua half installed every
    /// grant its own manifest does not request (as Remove). One `revoke` audit line per held grant taken; the ledger
    /// path goes unless feed.ledger is still held.
    private func resetGrants(_ record: ModeBRecord, over old: ModeBIdentity) {
        let id = record.id
        let same = Self.sameApp(old, record.identity)
        let taken: [String]
        if same {
            taken = grants.dropUnrequested(id, requested: record.holder.requested)
        } else {
            taken = lookup(id).map { grants.dropUnrequested(id, requested: $0.holder.requested) } ?? grants.revokeAll(id)
        }
        for g in taken {
            log?.append(ext: id, grant: g, op: "revoke", outcome: "ok", detail: .reason(same ? Self.updateReason : Self.replaceReason))
        }
        ledgerPaths?.clearUnlessHeld(id, grants: grants)
    }

    /// #2665: two identities are the same app when the bundle id and the team match and, for an ad-hoc build (no team,
    /// pinned to its code hashes), the code hashes do too.
    nonisolated static func sameApp(_ a: ModeBIdentity, _ b: ModeBIdentity) -> Bool {
        a.appBundleID == b.appBundleID && a.teamID == b.teamID && (a.teamID != nil || a.cdhashes == b.cdhashes)
    }

    /// QA q1711 r3: a re-add whose app manifest changes the declared helper path (the app's own, else the Lua half's) takes
    /// a held system.helper with one `revoke` line ("the helper changed"), so the person switches it on again.
    private func revokeHelperIfChanged(_ record: ModeBRecord, over old: ModeBIdentity) {
        let half = nativeHalf(record.id)
        let before = ExtensionHelperPath.declaredPath(appHelper: old.native?.helper, half: half)
        let after = ExtensionHelperPath.declaredPath(appHelper: record.identity.native?.helper, half: half)
        guard before != after, grants.entry(record.id, .systemHelper)?.granted == true,
              grants.revoke(record.id, .systemHelper) else { return }
        log?.append(ext: record.id, grant: Grant.systemHelper.rawValue, op: "revoke", outcome: "ok",
                    detail: .reason(ExtensionHelperPath.changedReason))
    }

    /// Remove: the record's identity is cleared. #2658: a Lua half that is installed stays, with the grants its own
    /// manifest requests; a native-only record goes with every grant.
    func remove(_ id: String) {
        Self.remove(id, identities: identities, grants: grants, log: log, luaRequested: lookup(id)?.holder.requested, ledgerPaths: ledgerPaths)
        status = "Removed the app of \(OutsideText.shown(id, max: 80))"
    }

    static let removeReason = "app removed"

    /// Clears `id`'s identity (nothing when it has none). #2658: with `grants`, the grants go too: the ones the Lua
    /// half does not request (`luaRequested`, its manifest's) when it is installed, every one when it is not (nil); one
    /// `revoke` audit line per held grant taken.
    static func remove(_ id: String, identities: ModeBIdentityStore, grants: ExtensionGrantStore? = nil,
                       log: ExtensionAuditLog? = nil, luaRequested: [Grant]? = nil, ledgerPaths: ExtensionLedgerPaths? = nil) {
        guard identities.identity(id) != nil else { return }
        identities.set(nil, for: id)
        guard let grants else { return }
        let taken = luaRequested.map { grants.dropUnrequested(id, requested: $0) } ?? grants.revokeAll(id)
        for g in taken { log?.append(ext: id, grant: g, op: "revoke", outcome: "ok", detail: .reason(removeReason)) }
        ledgerPaths?.clearUnlessHeld(id, grants: grants)   // #2664: the ledger file goes unless the Lua half still holds feed.ledger
    }

    // MARK: checks (pure over the seams)

    enum Refusal: Error, Equatable {
        case notAnApp
        case noManifest
        case bundleID(String)
        case unsigned
        case identifierMismatch
        case notPinnable
        case teamMismatch
        case untrusted(String)
        /// #2658 (QA q1661 n5): the Lua half's `[extension.native]` names another team than the app's signature.
        case nativeTeam(manifest: String, app: String?)
        /// #2658 (QA q1661 n5): the Lua half's `[extension.native]` names other bundle ids than the app's.
        case nativeBundle(manifest: [String], app: String)
        /// #2658 (review 3): the app's api_level or min_prosper is beyond this Prosper (the loader's words).
        case host(String)

        var text: String {
            switch self {
            case .notAnApp: return "Not added: that is not an app with a readable Info.plist."
            case .noManifest: return "Not added: the app has no ProsperExtension entry with an id in its Info.plist."
            case .bundleID(let id):
                return "Not added: the bundle id \(OutsideText.shown(id, max: 80)) cannot be used (Prosper's own ids are refused)."
            case .unsigned: return "Not added: the app's signature could not be read or is not valid."
            case .identifierMismatch: return "Not added: the app's signature names another identifier than its bundle id."
            case .notPinnable: return "Not added: the app's team id or code hash cannot be pinned."
            case .teamMismatch: return "Not added: the app's signature does not match its team."
            case .untrusted(let title): return "Not added: trust \(OutsideText.shown(title, max: 80)) first."
            case .nativeTeam, .nativeBundle, .host: return "Not added: " + detail
            }
        }

        /// The words after "Not added: " (#2658: a Lua install refused for the same mismatch says them too).
        var detail: String {
            switch self {
            case let .nativeTeam(manifest, app):
                let signed = app.map { "team \(OutsideText.shown($0, max: 20))" } ?? "no team (ad-hoc)"
                return "the extension names team \(OutsideText.shown(manifest, max: 20)) for its app, "
                    + "but the app is signed by \(signed)."
            case let .nativeBundle(manifest, app):
                let named = manifest.map { OutsideText.shown($0, max: 80) }.joined(separator: " or ")
                return "the extension names the app \(named), but this app's bundle id is "
                    + "\(OutsideText.shown(app, max: 80))."
            case .host(let why): return why
            default: return String(text.dropFirst("Not added: ".count))
            }
        }
    }

    /// #2658 (QA q1661 n5): a Lua half's `[extension.native]` against an app's bundle id and team (nil: ad-hoc, pinned
    /// to its cdhash): the team first, then app/appex; only the fields given are checked. nil: they match.
    nonisolated static func nativeMismatch(_ half: NativeHalf, bundleID: String, teamID: String?) -> Refusal? {
        if let team = half.team_id, team != teamID { return .nativeTeam(manifest: team, app: teamID) }
        let ids = half.bundleIDs
        if !ids.isEmpty, !ids.contains(bundleID) { return .nativeBundle(manifest: ids, app: bundleID) }
        return nil
    }

    /// #2658 (review 3): the app's api_level and min_prosper against this Prosper, with the Lua manifest's own checks
    /// (ExtensionLoader.unsupportedAPILevel's limit for native halves, ExtensionLoader.hostMeets and its words).
    nonisolated static func hostRefusal(_ m: AppManifest, hostVersion: String) -> Refusal? {
        if let level = m.apiLevel, level > ExtensionLoader.supportedNativeAPILevel {
            let e = ExtensionLoadError.unsupportedAPILevel(need: level, max: ExtensionLoader.supportedNativeAPILevel)
            return .host(e.errorDescription ?? "")
        }
        if let min = m.minProsper, !ExtensionLoader.hostMeets(min, hostVersion: hostVersion) {
            return .host(ExtensionLoadError.incompatibleHost(need: min, have: hostVersion).errorDescription ?? "")
        }
        return nil
    }

    /// The app as read: its bundle id and the ProsperExtension dict's id and grants (section 2). #2658: and the rest of
    /// the dict a native-only record keeps (ModeBNativeManifest): the app's name, api_level and min_prosper.
    struct AppManifest: Equatable {
        let bundleID: String
        let extensionID: String
        let grants: [String]
        var title: String = ""
        var apiLevel: Int?
        var minProsper: String?
        /// #2632: the dict's `helper` (a path relative to the app bundle), as written.
        var helper: String?

        /// The manifest kept with the identity; Enable trusts the record it makes.
        var native: ModeBNativeManifest {
            var m = ModeBNativeManifest(title: title.isEmpty ? extensionID : title, grantNames: grants, apiLevel: apiLevel,
                                        minProsper: minProsper, trusted: true)
            m.helper = ModeBNativeManifest.kept(helper: helper)   // #2632
            return m
        }
    }

    /// Reads `<app>/Contents/Info.plist` (at most `plistMaxBytes`). Symlinks are resolved first, so the size checked is
    /// the size of the file read (attributesOfItem does not follow a final symlink, Data(contentsOf:) does).
    nonisolated static func manifest(_ app: URL) -> Result<AppManifest, Refusal> {
        let plist = app.appendingPathComponent("Contents/Info.plist").resolvingSymlinksInPath()
        guard let size = (try? FileManager.default.attributesOfItem(atPath: plist.path))?[.size] as? Int,
              size <= plistMaxBytes, let data = try? Data(contentsOf: plist),
              let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let bundleID = dict["CFBundleIdentifier"] as? String else { return .failure(.notAnApp) }
        guard let ext = dict[manifestKey] as? [String: Any], let id = ext["id"] as? String,
              !id.trimmingCharacters(in: .whitespaces).isEmpty else { return .failure(.noManifest) }
        // #2658: an entry that is not a string is skipped (not the whole list); the name is the app's own.
        let names = ((ext["grants"] as? [Any]) ?? []).compactMap { $0 as? String }
        let title = (dict["CFBundleDisplayName"] as? String) ?? (dict["CFBundleName"] as? String) ?? ""
        return .success(AppManifest(bundleID: bundleID, extensionID: id, grants: names, title: title,
                                    apiLevel: ext["api_level"] as? Int, minProsper: ext["min_prosper"] as? String,
                                    helper: ext["helper"] as? String))
    }

    /// The identity a signature gives: Prosper's own team (ProsperExtensionXPC.hostTeamID: route 1 signs every
    /// Marketplace build under it) makes a route marketplace identity; any other team a side-load that keeps the team
    /// for its pin (a local build of the author's own app, section 7 route 2); none a side-load on its cdhashes.
    nonisolated static func identity(bundleID: String, _ sig: ModeBAppSignature) -> ModeBIdentity {
        if let team = sig.teamID, !team.isEmpty {
            let route: ModeBIdentity.Route = team == ProsperExtensionXPC.hostTeamID ? .marketplace : .sideLoad
            return ModeBIdentity(appBundleID: bundleID, route: route, teamID: team)
        }
        return ModeBIdentity(appBundleID: bundleID, route: .sideLoad, cdhashes: sig.cdhashes)
    }

    /// Every check, in order; the record the sheet is shown for. #2658: with no installed extension of the manifest's id
    /// the record is native-only (title, grants and trust from the app's manifest); with one, it must be trusted, the
    /// app must match its `[extension.native]` (team, then bundle id; QA q1661 n5), and the record's grants are the union
    /// of both halves'. The identity carries the app's manifest either way.
    static func candidate(_ app: URL, signature: (URL) -> ModeBAppSignature?, lookup: Lookup,
                          nativeHalf: NativeLookup = { _ in nil },
                          hostVersion: String = ExtensionRegistry.bundleVersion) -> Result<ModeBRecord, Refusal> {
        let m: AppManifest
        switch manifest(app) {
        case .success(let v): m = v
        case .failure(let r): return .failure(r)
        }
        guard ExtensionPeerRequirement.validBundleID(m.bundleID) else { return .failure(.bundleID(m.bundleID)) }
        if let refusal = hostRefusal(m, hostVersion: hostVersion) { return .failure(refusal) }
        guard let sig = signature(app) else { return .failure(.unsigned) }
        guard sig.identifier == m.bundleID else { return .failure(.identifierMismatch) }
        var identity = identity(bundleID: m.bundleID, sig)
        guard ExtensionPeerRequirement.text(for: identity) != nil else { return .failure(.notPinnable) }
        guard identity.teamID == nil || sig.teamVerified else { return .failure(.teamMismatch) }
        var native = m.native
        native.appPath = app.standardizedFileURL.path   // #2632: the bundle its helper is resolved in
        identity.native = native
        guard let found = lookup(m.extensionID) else {
            let holder = GrantHolder(id: m.extensionID, trusted: true, isSystem: false, requested: native.requested)
            return .success(ModeBRecord(id: m.extensionID, title: native.title, identity: identity, holder: holder))
        }
        guard found.holder.trusted else { return .failure(.untrusted(found.title)) }
        if let half = nativeHalf(m.extensionID),
           let refusal = nativeMismatch(half, bundleID: m.bundleID, teamID: identity.teamID) {
            return .failure(refusal)
        }
        let h = found.holder
        let union = GrantHolder(id: h.id, trusted: h.trusted, isSystem: h.isSystem,
                                requested: ModeBNativeManifest.union(h.requested, native.requested))
        return .success(ModeBRecord(id: m.extensionID, title: found.title, identity: identity, holder: union))
    }

    // MARK: the live seams (never run by a row)

    /// The real panel over /Applications, apps only. Under XCTest nothing is shown.
    static func openPanel() -> URL? {
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = "Add"
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// The app's signature through SecStaticCode: checked valid (strict, every architecture, nested code), then its
    /// identifier, team and cdhash (kSecCodeInfoUnique: the primary code directory's hash, 20 bytes). nil: unsigned or
    /// invalid. #2653: a team is only what the signing certificate claims, so with a team the code is checked again
    /// against its identity's own pin (`meetsPin`); `teamVerified` carries the result and `candidate` refuses a false.
    nonisolated static func readSignature(_ app: URL) -> ModeBAppSignature? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(code, strict, nil) == errSecSuccess else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let d = info as? [String: Any], let identifier = d[kSecCodeInfoIdentifier as String] as? String else { return nil }
        let team = d[kSecCodeInfoTeamIdentifier as String] as? String
        let unique = (d[kSecCodeInfoUnique as String] as? Data).map { [$0] } ?? []
        let hashes = unique.map { $0.prefix(20).map { String(format: "%02x", $0) }.joined() }
        let read = ModeBAppSignature(identifier: identifier, teamID: team, cdhashes: hashes)
        guard let team, !team.isEmpty else { return read }
        return ModeBAppSignature(identifier: identifier, teamID: team, cdhashes: hashes,
                                 teamVerified: meetsPin(code, identity(bundleID: identifier, read), strict))
    }

    /// SecStaticCodeCheckValidity against the identity's own requirement (ExtensionPeerRequirement.text), with the same
    /// flags. false: no usable pin, the requirement does not compile, or the code does not meet it.
    nonisolated static func meetsPin(_ code: SecStaticCode, _ identity: ModeBIdentity, _ flags: SecCSFlags) -> Bool {
        var requirement: SecRequirement?
        guard let text = ExtensionPeerRequirement.text(for: identity),
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }
}

/// #2653: the app of a record, under its row in Settings > Extensions: the bundle id and the source, and Remove.
struct ModeBAppLine: View {
    let identity: ModeBIdentity
    let onRemove: () -> Void

    /// "App: <bundle id>, <source>" (ModeBEnableSheetModel.sourceText, #2653: a team outside the Marketplace reads "Not from
    /// the Marketplace (Team <id>)").
    static func text(_ identity: ModeBIdentity) -> String {
        "App: \(OutsideText.shown(identity.appBundleID, max: 255)), \(ModeBEnableSheetModel.sourceText(identity))"
    }

    var body: some View {
        HStack(spacing: sz(12)) {
            Text(verbatim: Self.text(identity)).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Remove App", action: onRemove).rowAction()
                .help("Forget this app: it can no longer connect to Prosper. A Lua extension of the same id stays, with its own grants.")
        }
    }
}
