import AppKit
import Foundation
import os
import ProsperCore
import ProsperEngineKernel
import ProsperExtensionKit
import ProsperExtensions

// #2732 (engine step 14, phase 5): Prosper's side of ExtensionRegistry's ports. The core
// (ExtensionRegistry.swift) declares each port with an inert default a host can live with; AppDelegate sets the values
// below at launch, before the registry's first discover. The mode (b) records, the managed-config uninstall and the
// new-permissions alert moved here from the core unchanged.

private let xrefLog = Logger(subsystem: "com.prosper.app", category: "extensions")

extension ExtensionRegistry {
    // MARK: Prosper's values for the ports

    /// The shared mode (b) store for the app's registry (on Preferences.defaults), one on the same defaults for a
    /// registry on other defaults (a row), as `grantStore`.
    static let prosperModeBIdentity: (UserDefaults) -> any ExtensionNativeIdentities = {
        $0 === Preferences.defaults ? ModeBIdentityStore.shared : ModeBIdentityStore(store: $0)
    }
    /// The app's registry shares `ExtensionLedgerPaths.shared` with the ledger feed; a registry on other defaults gets
    /// its own on them.
    static let prosperLedgerPathStore: (UserDefaults) -> ExtensionLedgerPaths = {
        $0 === Preferences.defaults ? .shared : ExtensionLedgerPaths(defaults: $0)
    }
    /// A system extension's command result counts as one use (Analytics).
    static let prosperSystemUsage: (String) -> Void = { AnalyticsStore.bumpUsage(extensionID: $0) }
    /// #1564: the live extensions' xref rules compiled, their refusals logged, the rules kept for X-ray.
    static let prosperXrefContributions: (ExtensionRegistry, [(id: String, xrefs: XrefList?)]) -> Void = { registry, list in
        let xrefs = XrayExtensionRefs.compile(list)
        for line in xrefs.refusals { xrefLog.warning("\(line, privacy: .public)") }
        XrefRuleMemo.shared.store(registry, xrefs.rules)
    }

    /// #2658: the mode (b) store, typed (the core holds it as `nativeIdentities`). A registry whose port is not
    /// Prosper's gets one on its own defaults.
    var modeBIdentities: ModeBIdentityStore {
        nativeIdentities as? ModeBIdentityStore ?? ModeBIdentityStore(store: defaults)
    }

    /// #1564 (X7): the live extensions' `[[contributes.xrefs]]` rules, compiled for the current `rulesVersion`.
    var xrefRules: [XrayExtensionRule] { XrefRuleMemo.shared.rules(self) }

    /// #1569 (X7 c, v2.1 7.3): an xref rule's handler on its extension's lane (the core's `callXref`).
    func callXref(_ rule: XrayExtensionRule, arg: String, call: LaneCall) async -> String? {
        await callXref(extensionID: rule.extensionID, handler: rule.handler, arg: arg, call: call)
    }

    /// Bundled system-extensions directory. Lives in the app bundle's
    /// Contents/Resources (`Bundle.main`); scripts/bundle.sh copies it there.
    /// We deliberately do NOT use SwiftPM's `Bundle.module`: its generated
    /// accessor looks at the .app root, where a resource bundle can't be placed
    /// without breaking the code-signature seal (see Package.swift).
    static var bundledSystemDir: URL? {
        Bundle.main.url(forResource: "extensions", withExtension: nil)
    }

    static var bundleVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0.0"
    }

    /// `stop` nil: nothing of `owner` that Prosper has a record of is left in the managed config; otherwise why the
    /// uninstall stops. `left`: the notice for the unrecorded blocks it leaves in the file (OQ-144), nil when none.
    /// Runs off the main actor (status and remove take the write lock, A-INFO-13); only the
    /// consent sheet hops to main.
    /// r2 (R2-1): a provider that cannot resolve (slow or fish login shell, relative
    /// CLAUDE_CONFIG_DIR) stops only an owner the state has records for.
    /// #1232: a declared block of the owner with no record (lost, edited or not) is one Remove cannot take.
    /// r2 (F1232-1): status with the declared pieces first adopts a byte-equal block (a record in Prosper's own state
    /// file, as the extension's status call does), so only the edited ones are left; at most five are named.
    /// OQ-144 (b): an edited one no longer stops the uninstall: it is left in the file untouched and named afterwards.
    nonisolated static func removeManagedPieces(owner: ManagedConfigOwner, declared: [ManagedConfigPiece] = [],
                                                provider: ManagedConfigProvider) async -> (stop: String?, left: String?) {
        let config: ManagedConfig
        switch await provider.resolve() {
        case .failure(let why):
            guard let state = provider.stateOnly() else { return (why.description, nil) }
            guard state.stateIsReadable() else { return (ManagedConfigRefusalReason.stateUnreadable.description, nil) }
            return (state.ownerIDs().contains(owner.id) ? "Its config changes cannot be removed now: \(why.description)" : nil, nil)
        case .success(let c): config = c
        }
        guard config.stateIsReadable() else { return (ManagedConfigRefusalReason.stateUnreadable.description, nil) }
        if !declared.isEmpty { _ = config.status(owner: owner, declared: declared) } // the adopt; writes state.json only
        let recorded = config.status(owner: owner) // recomputed: the adopted ones are recorded now
        var left: String?
        let blocks = declared.filter { p in p.kind == .block && !recorded.contains { $0.id == p.id } }
        if !blocks.isEmpty {
            let plan = config.plan(blocks, owner: owner) // adopt: byte-equal, drifted: edited; both on disk with no record
            let named = blocks.filter { p in
                plan.actions.contains { $0.id == p.id && $0.action == .adopt } || plan.refusals.contains { $0.pieceID == p.id && $0.reason == .drifted }
            }
            if !named.isEmpty { left = leftNotice(extensionID: owner.id, named) }
        }
        guard !recorded.isEmpty else { return (nil, left) }
        // #1244: a block with broken markers is forgotten (its file left as it is) after a sheet that says so, not refused
        let result = await config.uninstall(owner: owner)
        if result.ok { return (nil, left) }
        return (result.status == .denied ? "Remove was cancelled: the extension and its config stay" : result.message, nil)
    }

    /// OQ-144: the after-uninstall notice: one name per block (id and target, as the stop named them), at most five,
    /// then "and n more"; the extension id cleaned and cut at 80 as a refused folder's name (refusedNameMax, main-isolated).
    nonisolated static func leftNotice(extensionID: String, _ blocks: [ManagedConfigPiece]) -> String {
        let names = blocks.map { "\($0.id) in \(String(reflecting: $0.target))" }
        return "Uninstalled \(OutsideText.shown(extensionID, max: 80)). Prosper had no record of these blocks of it, "
            + "so they were left in the file as they are: "
            + names.prefix(5).joined(separator: ", ") + (names.count > 5 ? " and \(names.count - 5) more" : "")
            + ". To remove one, delete it from the file yourself; to keep its text as your own, delete only its two prosper marker lines."
    }

    /// The app's review: a modal alert naming the added permissions, only ever after a person's click (Prosper is in front
    /// then, so it does not activate itself). Under XCTest it declines without showing anything.
    static func newPermissionsAlert(title: String, added: [String]) -> Bool {
        guard NSClassFromString("XCTestCase") == nil else { return false }
        let names = added.prefix(10).map { OutsideText.shown($0, max: 64) }
        let alert = NSAlert()
        alert.messageText = "\(OutsideText.shown(title, max: 120)) asks for new permissions"
        alert.informativeText = "This update asks for: " + names.joined(separator: ", ")
            + (added.count > 10 ? " and \(added.count - 10) more" : "")
            + ". Allow them and update? If not, the installed version stays as it is."
        alert.addButton(withTitle: "Allow and Update")
        alert.addButton(withTitle: "Not Now")
        return alert.runModal() == .alertFirstButtonReturn
    }

}

/// #2732: the compiled xref rules of one registry at one `rulesVersion` (X-ray reads them on every grid pass).
@MainActor
final class XrefRuleMemo {
    static let shared = XrefRuleMemo()
    private weak var owner: ExtensionRegistry?
    private var version = 0
    private var cached: [XrayExtensionRule] = []

    func store(_ registry: ExtensionRegistry, _ rules: [XrayExtensionRule]) {
        owner = registry
        version = registry.rulesVersion
        cached = rules
    }

    /// The stored rules while they are this registry's at its version; otherwise compiled again (no refusal logged).
    func rules(_ registry: ExtensionRegistry) -> [XrayExtensionRule] {
        if owner === registry, version == registry.rulesVersion { return cached }
        let rules = XrayExtensionRefs.compile(registry.xrefContributions).rules
        store(registry, rules)
        return rules
    }
}

// MARK: - #2733: Prosper's values for the ports the core's move left

extension ExtensionRegistry {
    /// Sets every port #2733 added to Prosper's value. AppDelegate calls it at launch next to the four #2732 ports,
    /// before the registry's first discover; the test bundle's module initializer calls it too.
    static func installProsperCorePorts() {
        ExtensionInstallID.isValidKitID = { ManagedConfigPaths.isValidID($0) }
        fallbackSearchID = FallbackSearchStore.extensionID
        snippetsID = SnippetStore.extensionID
        luaFeedEvents = { ExtensionLuaFeeds.feedEvents($0) }
        removeHiddenMembers = { try RemoteInstaller.removeHiddenMembers($0) }
        viewWarnings = { $0.manifest.contributes?.viewWarnings ?? [] }
        onHelperDeclared = { $0.revokeHelperIfChanged($1, before: $2) }
        marketUpdate = { registry, id, version, wasKit, review in
            let prepared = try await registry.prepareFromMarket(id: id, version: version, listedKind: wasKit ? "kit" : nil,
                                                                installedKit: wasKit)
            defer { registry.discard(prepared) }
            _ = try registry.install(prepared, review: review)
        }
        releaseWorkFolder = { RemoteInstaller.removeWorkFolder(holding: $0) }
        liveRemoteFetch = { try await RemoteInstaller.fetch($0, maxBytes: $1) }
        liveMarketFetch = { try await RemoteInstaller.fetchFromMarket(id: $0, version: $1) }
        liveMarketDetail = { await MarketClient.packageDetail(id: $0) }
        liveMarketIndex = { await MarketClient.index() }
        remoteArtifactCap = RemoteInstaller.maxArtifactBytes
        installerRefusal = {
            switch $0 {
            case RemoteInstaller.InstallError.unsafeArchive, RemoteInstaller.InstallError.manifestNotFound: return true
            default: return false
            }
        }
    }

    /// #2663: the ledger paths, typed (the core holds them as `ledgerPathClearing`). A registry whose port is not
    /// Prosper's gets a store on its own defaults.
    var ledgerPaths: ExtensionLedgerPaths {
        ledgerPathClearing as? ExtensionLedgerPaths ?? ExtensionLedgerPaths(defaults: defaults)
    }

    /// #919 S3: the listing read, typed (the core stores it type-erased as `marketDetailLookup`; rows set fakes here).
    var marketDetail: @Sendable (_ id: String) async -> MarketClient.PackageDetail? {
        get {
            let lookup = marketDetailLookup
            return { await lookup($0) as? MarketClient.PackageDetail }
        }
        set { marketDetailLookup = { await newValue($0) } }
    }
}

extension ExtensionLedgerPaths: ExtensionLedgerPathClearing {}

extension ModeBIdentityStore: ExtensionNativeIdentities {
    func nativeRequested(_ id: String) -> [Grant]? { identity(id)?.native?.requested }
    func nativeHelper(_ id: String) -> String? { identity(id)?.native?.helper }

    /// #2658 (review 1): a Lua half arriving (install or update) over an added app with its own manifest. With an
    /// `[extension.native]` table its team and app/appex must match the identity recorded at add (as Add an App…
    /// checks, ModeBAddFlow.nativeMismatch); without one the halves join and the Trust step shows the union.
    func nativeHalfMismatch(_ loaded: LoadedExtension) -> String? {
        guard let identity = identity(loaded.id), identity.native != nil,
              let half = loaded.manifest.extension.native,
              let refusal = ModeBAddFlow.nativeMismatch(half, bundleID: identity.appBundleID, teamID: identity.teamID)
        else { return nil }
        return refusal.detail
    }

    /// #2658: the added app's manifest follows the record's trust; nothing when there is none or it already agrees.
    func syncTrust(_ id: String, _ on: Bool) {
        guard var identity = identity(id), var native = identity.native, native.trusted != on else { return }
        native.trusted = on
        identity.native = native
        set(identity, for: id)
    }

    /// QA q1711 r3: the helper path an installed version declares (ExtensionHelperPath.declaredPath).
    func declaredHelperPath(_ id: String, half: NativeHalf?) -> String? {
        ExtensionHelperPath.declaredPath(appHelper: nativeHelper(id), half: half)
    }
}

extension ManagedConfigProvider: ExtensionManagedConfig {
    func removePieces(owner: ManagedConfigOwner, extensionID: String, passDeclared: Bool) async -> (stop: String?, left: String?) {
        // #1232: the pieces the extension last declared (host.config.status), read on main while its folder is here
        // r2 (F1232-2): a disabled extension makes no status calls, so a declaration of it is stale: none is passed
        let declared = passDeclared ? (ManagedConfigRefresh.current?.declared[extensionID] ?? []) : []
        return await ExtensionRegistry.removeManagedPieces(owner: owner, declared: declared, provider: self)
    }
    func forgetDeclared(_ extensionID: String) { ManagedConfigRefresh.current?.declared[extensionID] = nil }
    func rescan() { ManagedConfigRefresh.current?.rescan() }
}

// #2625: where a mode (b) record is read. A record serves an own-window app only while it is enabled and trusted and
// has a mode (b) identity (ModeBIdentityStore); the XPC host matches peers against exactly this list.
// #2658: an added app whose identity carries its own manifest (ModeBNativeManifest) and whose id has no installed Lua
// extension is a native-only record: listed while its own trust is on, its grants the manifest's. With a Lua half the
// record is the Lua record, its grants the union of both halves'.
extension ExtensionRegistry {
    func modeBRecords(_ identities: ModeBIdentityStore) -> [ModeBRecord] {
        let lua: [ModeBRecord] = records.compactMap { r in
            guard r.isLive, let identity = identities.identity(r.id) else { return nil }
            return ModeBRecord(id: r.id, title: r.manifest.`extension`.title, identity: identity,
                               holder: grantHolder(for: r, identities))
        }
        let native: [ModeBRecord] = nativeOnlyRecords(identities).compactMap { n in
            guard n.holder.trusted else { return nil }
            return ModeBRecord(id: n.id, title: n.native.title, identity: n.identity, holder: n.holder)
        }
        return lua + native
    }

    /// #2658: a record's one grant set: its manifest's requests, then those only its added app's manifest makes.
    func grantHolder(for r: ExtensionRecord, _ identities: ModeBIdentityStore?) -> GrantHolder {   // #2733: the one-argument form is the core's
        let h = r.grantHolder
        guard let native = (identities ?? modeBIdentities).identity(r.id)?.native else { return h }
        return GrantHolder(id: h.id, trusted: h.trusted, isSystem: h.isSystem,
                           requested: ModeBNativeManifest.union(h.requested, native.requested))
    }

    /// #2658: one native-only record (no Lua half): the app's identity, the manifest it carries and its grant holder.
    struct NativeAppRecord: Equatable {
        let id: String
        let identity: ModeBIdentity
        let native: ModeBNativeManifest
        var holder: GrantHolder {
            GrantHolder(id: id, trusted: native.trusted, isSystem: false, requested: native.requested)
        }
    }

    /// #2658: every added app with its own manifest and no installed extension of its id, trusted or not, by id.
    func nativeOnlyRecords(_ identities: ModeBIdentityStore? = nil) -> [NativeAppRecord] {
        (identities ?? modeBIdentities).all().compactMap { id, identity in
            guard record(id: id) == nil, let native = identity.native else { return nil }
            return NativeAppRecord(id: id, identity: identity, native: native)
        }.sorted { $0.id < $1.id }
    }

    /// #2658: the Trust switch of a native-only record. Off takes every grant (one audit line each, as untrust).
    /// Nothing for an id with a Lua half (its own trust/untrust is the switch) or with no added manifest.
    func setNativeTrust(id: String, _ on: Bool) {
        guard record(id: id) == nil, let identity = modeBIdentities.identity(id), identity.native != nil else { return }
        syncNativeTrust(id, on)
        if !on {
            let taken = grantStore.revokeAll(id)
            auditDroppedGrants(id, taken, reason: "untrust")
            ledgerPaths.clearUnlessHeld(id, grants: grantStore)   // #2664
        }
        objectWillChange.send()
    }

    /// #2658: an added app was enabled or removed (Settings > Extensions hears the store): the Lua feeds take the new
    /// union of grants.
    func identitiesChanged() { reconcileLuaFeeds() }

    /// #2658 (review 1): a Lua half arriving (install or update) over an added app with its own manifest. With an
    /// `[extension.native]` table its team and app/appex must match the identity recorded at add (as Add an App…
    /// checks, ModeBAddFlow.nativeMismatch); without one the halves join and the Trust step shows the union.
    /// #2733: the body is the identities port's (ModeBIdentityStore.nativeHalfMismatch, above); the core throws it.
    func nativeHalfRefusal(_ loaded: LoadedExtension) -> ExtensionError? {
        modeBIdentities.nativeHalfMismatch(loaded).map { .nativeHalfMismatch(id: OutsideText.shown(loaded.id, max: 80), detail: $0) }
    }

    /// #2658: the added app's manifest follows the record's trust (#2733: the body is the identities port's, syncTrust).
    func syncNativeTrust(_ id: String, _ on: Bool) { modeBIdentities.syncTrust(id, on) }
}
