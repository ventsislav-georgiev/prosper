import ProsperExtensions
import AppKit
import ProsperControl
import ProsperEngineKernel
import SwiftUI

/// Settings pane for managing extensions: list installed (system + user), toggle
/// enable/disable, trust newly installed ones, reset system extensions, uninstall
/// user ones, browse + install from the marketplace, and publish your own.
/// See docs/ADR-002-extensibility.md (D8/D9) and the trust gate
/// in ExtensionRegistry (installed-but-inert until the user clicks Trust).
struct ExtensionsPane: View {
    @ObservedObject var registry: ExtensionRegistry
    // #078 round 5: the marketplace button block below sits directly inside
    // NeonScroll, outside any NeonSection — needs its own repaint trigger.
    // Round 6 dropped the `.id(theme.generation)` this used to carry (see
    // `SettingsWindow.swift`'s `PaneTitle` comment for why that was a bug —
    // this block and `PaneTitle` right above it were two direct `LazyVStack`
    // children sharing the identical id value, exactly the collision that
    // corrupted manual scroll): the HStack is written directly in this
    // type's own body, so self-observing alone is enough. The property is
    // unused elsewhere but still required — holding `@ObservedObject` is what
    // subscribes this view to `ThemeStore.objectWillChange` and forces `body`
    // to re-run on a select.
    @ObservedObject private var theme = ThemeStore.shared

    @State private var checkingUpdates = false
    @State private var showGitHubLink = false
    /// #2658: bumped on an identity store change, so the native-only rows are read again (`nativeApps`).
    @State private var identityGeneration = 0
    /// #2653: "Add an app…" (mode (b)): the app panel, the checks, the enable sheet and the identity write.
    @StateObject private var addApp: ModeBAddFlow
    /// #2722: the native apps installed from the Marketplace (Update, Uninstall, held grants); the Marketplace window
    /// shares this model, so an install running there disables the same id here.
    @ObservedObject private var native: NativeInstallModel

    init(registry: ExtensionRegistry) {
        self.registry = registry
        _addApp = StateObject(wrappedValue: ModeBAddFlow.live(registry: registry))
        native = NativeInstallModel.live(registry: registry)
    }

    // Per-section collapse state, persisted across opens (user > system > themes).
    // Themes start expanded: they are the section users browse, not manage.
    @AppStorage("ext.collapse.user", store: Preferences.defaults) private var userCollapsed = true
    @AppStorage("ext.collapse.system", store: Preferences.defaults) private var systemCollapsed = true
    @AppStorage("ext.collapse.themes", store: Preferences.defaults) private var themesCollapsed = false

    private var userRecords: [ExtensionRecord] { registry.records.filter { !$0.isSystem } }
    private var systemRecords: [ExtensionRecord] {
        registry.records.filter { $0.isSystem && ($0.manifest.contributes?.allThemes ?? []).isEmpty }
    }
    /// System extensions whose only job is contributing a color theme get their
    /// own always-visible section — they'd otherwise drown the real system list.
    private var themeRecords: [ExtensionRecord] {
        registry.records.filter { $0.isSystem && !($0.manifest.contributes?.allThemes ?? []).isEmpty }
    }

    /// #2658: the native-only records; `generation` is read so a store change renders the list again.
    private func nativeApps(_ generation: Int) -> [ExtensionRegistry.NativeAppRecord] { registry.nativeOnlyRecords() }

    /// Render a divider-separated list of extension rows, or an empty-state caption.
    @ViewBuilder
    private func installedList(_ records: [ExtensionRecord], emptyText: String) -> some View {
        if records.isEmpty {
            Text(emptyText).foregroundStyle(Neon.textSecondary).font(Neon.font(.caption))
        } else {
            ForEach(Array(records.enumerated()), id: \.element.id) { idx, record in
                if idx > 0 { NeonDivider() }
                ExtensionRow(registry: registry, record: record)
            }
        }
    }

    var body: some View {
        NeonScroll {
            PaneTitle(title: "Extensions", subtitle: "Install and manage Lua extensions")

            // Discovery lives in its own window — a marketplace full of packages wants
            // room to search/sort/scroll, which would crowd this settings pane.
            HStack {
                Button {
                    MarketplaceWindow.shared.show()
                } label: {
                    Label("Browse Marketplace", systemImage: "bag")
                }
                .buttonStyle(.neon)
                .help("Open the extension marketplace in its own window")
                Spacer()
            }
            .padding(.bottom, sz(4))

            NeonSection("User Extensions", collapsed: $userCollapsed) {
                HStack {
                    if let status = registry.updateStatus {
                        Text(status).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                    }
                    Spacer()
                    Button("Add an App…") { addApp.add() }
                        .rowAction()
                        .help("Let an extension's own app connect to Prosper: pick the app, review its grants, then Enable. An app with no Lua part gets its own row")
                    Button("Install from GitHub Link…") { showGitHubLink = true }
                        .rowAction()
                        .help("Install an extension or agent kit from a https://github.com/<owner>/<repo> link; it installs untrusted")
                    if checkingUpdates {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Check for Updates", action: checkUpdates)
                            .rowAction()
                            .help("Poll GitHub- and marketplace-installed extensions for newer versions and update them")
                    }
                }
                if let status = addApp.status {   // #2653: the add flow's refusal or outcome
                    Text(verbatim: status).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                NeonDivider()
                installedList(userRecords, emptyText: "No user extensions installed yet.")
                // #2658: an added app with no Lua part, one row each (its own Trust, grants and audit)
                ForEach(nativeApps(identityGeneration), id: \.id) { n in
                    NeonDivider()
                    NativeAppRow(registry: registry, record: n)
                }
                // #2722: a native app installed from the Marketplace: Update, Uninstall and an update's held grants
                ForEach(native.installed, id: \.id) { r in
                    NeonDivider()
                    NativeInstallRow(model: native, record: r)
                }
                // #984: a folder discover() refused, as a disabled row with its plain reason; Reveal is the only action.
                ForEach(Array(registry.refused.enumerated()), id: \.offset) { _, refused in
                    NeonDivider()
                    HStack(spacing: sz(12)) {
                        Text(verbatim: Self.refusedLine(refused))
                            .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([refused.directory])
                        }.rowAction().accessibilityLabel(Self.revealLabel(refused))
                    }
                }
                // OQ-144: after an uninstall, the blocks it left in a person's file (no record of them); Dismiss only.
                ForEach(Array(registry.uninstallNotices.enumerated()), id: \.offset) { index, notice in
                    NeonDivider()
                    HStack(alignment: .top, spacing: sz(12)) {
                        Text(verbatim: notice)
                            .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Dismiss") { registry.dismissUninstallNotice(at: index) }.rowAction()
                    }
                }
            }

            NeonSection("System Extensions", collapsed: $systemCollapsed) {
                installedList(systemRecords, emptyText: "No system extensions found.")
            }

            NeonSection("System Theme Extensions", collapsed: $themesCollapsed) {
                installedList(themeRecords, emptyText: "No theme extensions found.")
            }
        }
        .sheet(isPresented: $showGitHubLink) {
            GitHubLinkSheet(registry: registry, close: { showGitHubLink = false })
        }
        .sheet(item: Binding(get: { addApp.pending }, set: { if $0 == nil { addApp.cancel() } })) { c in
            ModeBEnableSheet(model: c.model, onEnable: { addApp.enable() }, onCancel: { addApp.cancel() })
        }
        // #2658: the native-only rows come from the identity store, which the registry does not publish: re-read on a change.
        .onReceive(NotificationCenter.default.publisher(for: ModeBIdentityStore.didChange).receive(on: DispatchQueue.main)) { n in
            guard (n.object as AnyObject?) === registry.modeBIdentities else { return }
            identityGeneration &+= 1
            registry.identitiesChanged()   // the Lua feeds take the new union
        }
    }

    /// #984: one refused folder's line in the list: its name as shown and why it was not loaded.
    nonisolated static func refusedLine(_ refused: ExtensionRegistry.RefusedFolder) -> String {
        "Not loaded: \(refused.folder): \(refused.reason)"
    }

    /// R984-s1: the refused row's Reveal button names its folder for VoiceOver (already cleaned and cut at 80).
    nonisolated static func revealLabel(_ refused: ExtensionRegistry.RefusedFolder) -> String {
        "Reveal \(refused.folder) in Finder"
    }

    /// #726: the row's "Allow on iPhone" toggle shows only for a trusted user or market
    /// extension that offers phone commands, while "Run commands from iPhone" is on.
    static func showsPhoneToggle(_ record: ExtensionRecord, commandsFromPhone: Bool) -> Bool {
        commandsFromPhone && !record.isSystem && record.trusted
            && !(record.manifest.contributes?.phoneCommands ?? []).isEmpty
    }

    private func checkUpdates() {
        checkingUpdates = true
        Task {
            await registry.checkForUpdates(force: true)
            await MainActor.run { checkingUpdates = false }
        }
    }
}

/// #1911: Settings > Extensions' Install from GitHub Link… (the kits.install GitHub install without ctl). The link is
/// checked by kits.install's own parser before any network; the install is the registry's, capped as the market's, with
/// the person's own alert (review nil). No trust and no apply: the new row is untrusted like any other install.
@MainActor
enum GitHubLinkInstall {
    /// The checked link: only ControlKits.source's GitHub form; a folder path or anything else is refused.
    static func url(_ raw: String) throws -> String {
        // n2: one text for every refusal, ControlKits.source's own error included (its "absolute folder path" text is not for this sheet)
        let refusal = ControlError("not a GitHub repo link: give https://github.com/<owner>/<repo> or .../tree/<tag>")
        guard case .github(let url)? = try? ControlKits.source(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw refusal }
        return url
    }

    /// An id already installed is refused before the copy (installLocal alone would replace it and keep its trust).
    @discardableResult
    static func install(_ raw: String, into reg: ExtensionRegistry) async throws -> ExtensionRecord {
        try await reg.installRemote(url: try url(raw), maxBytes: RemoteInstaller.maxArtifactBytes, review: nil) { loaded in
            // a Cancel after the last byte (extract, checkTree, the hop to main) is seen here: installLocal would copy anyway
            try Task.checkCancellation()
            guard reg.record(id: loaded.id) == nil else {
                throw ControlError("\(OutsideText.shown(loaded.id, max: 80)) is already installed: remove it first to install it from a link")
            }
            // f1: no record does not mean no stored trust (Uninstall keeps it; a refused folder has none to show)
            reg.forgetStoredTrust(id: loaded.id)
        }
    }

    /// The sheet's inline line: a ControlError's message as is, else the market install's text.
    nonisolated static func errorText(_ error: Error) -> String {
        (error as? ControlError)?.message ?? MarketplaceRootView.installErrorText(error)
    }
}

/// #1911: one link field, Install (off while empty or running) and Cancel; a refusal or failure shows inline.
private struct GitHubLinkSheet: View {
    let registry: ExtensionRegistry
    let close: () -> Void
    @State private var link = ""
    @State private var running = false
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: sz(14)) {
            Text("Install from GitHub Link").font(Neon.font(.headline)).foregroundStyle(Neon.textPrimary)
            TextField("https://github.com/owner/repo", text: $link)
                .frame(width: sz(380))
                .accessibilityLabel("GitHub link")
            Text("It installs untrusted: review it, then click Trust in the list.")
                .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            if let error {
                Text(verbatim: error).font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if running { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { cancel() }.buttonStyle(.neon)
                Button("Install") { install() }.buttonStyle(.neon)
                    .disabled(running || link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(sz(20))
        .background(SettingsBackground())
        .onDisappear { task?.cancel() }
    }

    /// n1: Cancel and closing stop the fetch (it has no deadline of its own: a slow drip could run for ever); installLocal is
    /// synchronous after the fetch, so a cancel either stops the fetch or comes after the install finished.
    private func cancel() {
        task?.cancel()
        close()
    }

    private func install() {
        running = true
        error = nil
        task = Task {
            do {
                try await GitHubLinkInstall.install(link, into: registry)
                close()
            } catch {
                self.error = GitHubLinkInstall.errorText(error)
            }
            running = false
        }
    }
}

/// One row in the installed-extensions list. Handles enable/reset/uninstall, the
/// trust gate (untrusted rows are inert and show Trust + a review prompt), and
/// publishing a user extension to the marketplace.
struct ExtensionRow: View {
    @ObservedObject var registry: ExtensionRegistry
    let record: ExtensionRecord
    /// #1182: the live Marketplace version for an id; a row passes a fake. Sendable, run from the row's task.
    let fetchVersion: @Sendable (String) async -> String?
    /// #1182: the Marketplace upload (manifest, blob, kind, preview); a row passes a fake. Sendable, run from publish's task.
    let publishCall: @Sendable (MarketClient.PublishManifest, String, String, MarketClient.Preview?) async throws -> Void

    init(registry: ExtensionRegistry, record: ExtensionRecord,
         fetchVersion: @escaping @Sendable (String) async -> String? = { await MarketClient.publishedVersion(id: $0) },
         publishCall: @escaping @Sendable (MarketClient.PublishManifest, String, String, MarketClient.Preview?) async throws -> Void
             = { try await MarketClient.publish(manifest: $0, blobBase64: $1, kind: $2, preview: $3) },
         workRoot: URL = FileManager.default.temporaryDirectory, identities: ModeBIdentityStore = .shared) {
        self.registry = registry
        self.record = record
        self.identities = identities
        _appIdentity = State(initialValue: identities.identity(record.id))
        self.fetchVersion = fetchVersion
        self.publishCall = publishCall
        self.workRoot = workRoot
        // #2635: the Grants section's model, over the registry's own store and audit log (ctl's on the app's registry)
        // #2658: its grant set is the union with its added app's manifest
        _grants = StateObject(wrappedValue: ExtensionGrantsModel(holder: registry.grantHolder(for: record, identities),
                                                                 store: registry.grantStore, log: registry.grantAudit))
    }
    /// #919 S2: the temp folder a kit publish unpacks its own blob in; a row passes its tempDir().
    let workRoot: URL

    @State private var publishing = false
    /// Latest version live on the marketplace for this id (nil = never published /
    /// yanked / not yet fetched). Drives the Publish vs Published-badge UX.
    @State private var publishedVersion: String?
    /// Errors from this row's own actions (trust/publish/uninstall/…) render
    /// inline here, not in the unrelated GitHub-install section below the list.
    @State private var rowError: String?
    /// #1141: what a publish would send, shown under the actions until its own action publishes.
    @StateObject private var confirmation = PublishConfirmation()
    /// #2635: the record's grants (switches, scopes, Revoke All, the audit list).
    @StateObject private var grants: ExtensionGrantsModel
    /// #2653: where the record's mode (b) app identity is kept (the shared store; a row passes its own) and the one shown.
    let identities: ModeBIdentityStore
    @State private var appIdentity: ModeBIdentity?

    private var meta: ExtensionMeta { record.manifest.extension }
    /// #1174: the row shows the Publish button; the open list closes when this turns false.
    private var offered: Bool { Self.offers(record, publishing: publishing, published: publishedVersion) }

    /// #1182: whether a row over `record` offers Publish (the body's `offered`, and publish's guard on the current record).
    static func offers(_ record: ExtensionRecord, publishing: Bool, published: String?) -> Bool {
        PublishActions.offers(system: record.isSystem, trusted: record.trusted, publishing: publishing,
                              published: published, version: record.manifest.extension.version)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            HStack(alignment: .top) {
                Image(systemName: meta.icon ?? "puzzlepiece.extension")
                    .foregroundColor(.accentColor)
                    .frame(width: sz(22))
                VStack(alignment: .leading, spacing: sz(2)) {
                    HStack(spacing: sz(6)) {
                        ExtensionRowTitle(text: ExtensionRowText.title(meta.title, id: meta.id))
                        if record.isSystem {
                            rowBadge("SYSTEM")
                        } else if !record.trusted {
                            rowBadge("UNTRUSTED")
                        }
                        if record.privileged && !record.isSystem {
                            rowBadge("PRIVILEGED")
                        }
                        Text(verbatim: ExtensionRowText.version(meta.version)).font(Neon.font(.caption)).foregroundColor(.secondary)
                    }
                    Text(verbatim: ExtensionRowText.description(meta.description)).font(Neon.font(.caption)).foregroundColor(.secondary)
                    Text(verbatim: ExtensionRowText.byLine(meta.author)).font(Neon.font(.caption2)).foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { record.enabled },
                    set: { setEnabled($0) }))
                    .labelsHidden()
                    .disabled(!record.trusted)
                    .help(record.trusted ? "" : "Trust this extension to enable it")
            }

            if !record.isSystem && !record.trusted {
                Text("Not loaded. Review the files, then Trust to load its commands.")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
            }

            if let note = registry.updateWaitingNote(id: record.id) {   // #1704
                Text(verbatim: note).font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
            }

            if record.privileged && !record.isSystem {
                Text("System access granted: this extension can run shell commands, the coding-agent, and delete files as you. Revoke if unsure.")
                    .font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
            }
            // #2632: the v2 System Access grant (system.helper, the resident helper), with its own Revoke
            SystemHelperFooter(model: grants)

            if ExtensionsPane.showsPhoneToggle(record, commandsFromPhone: Preferences.runCommandsFromPhone) {
                Toggle("Allow on iPhone", isOn: Binding(
                    get: { registry.isPhoneApproved(id: record.id) },
                    set: { registry.setPhoneApproved($0, id: record.id) }))
                    .toggleStyle(.checkbox)
                    .font(Neon.font(.caption))
                    .help("List " + ExtensionRowText.help((record.manifest.contributes?.phoneCommands ?? []).map(\.title).joined(separator: ", "))
                          + " on the iPhone's Commands screen. An update that changes these commands turns this off again.")
            }

            // #2635: only for a record that requests or holds grants (a v1 extension shows nothing new)
            // #2653: the mode (b) app that Add an App… linked to this record, and its Remove
            if let appIdentity {
                ModeBAppLine(identity: appIdentity) {
                    ModeBAddFlow.remove(record.id, identities: identities, grants: registry.grantStore, log: registry.grantAudit,
                                        luaRequested: record.grantHolder.requested)
                }
            }

            if grants.shown {
                ExtensionGrantsSection(model: grants)
            }

            HStack(spacing: sz(12)) {
                Button("Reveal in Finder") {
                    if let dir = registry.directory(id: record.id) {
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    }
                }.rowAction()

                if record.isSystem {
                    Button("Reset", action: reset)
                        .rowAction()
                        .help("Restore this system extension to its bundled version")
                } else {
                    if record.trusted {
                        Button("Untrust", action: untrust)
                            .rowAction()
                            .help("Stop loading this extension until you trust it again")
                        if record.privileged {
                            Button("Revoke System Access", action: revokePrivilege)
                                .rowAction()
                                .help("Drop back to the automation tier — no shell, coding-agent, or file deletion")
                        } else {
                            Button("Grant System Access", action: grantPrivilege)
                                .rowAction()
                                .help("Allow host.shell, the coding-agent, and destructive file ops. This extension could run any command as you — only grant configs you have read.")
                        }
                        PublishActions(publishing: publishing, published: publishedVersion, version: meta.version,
                                       dir: registry.directory(id: record.id), model: confirmation, publish: { _ = publish($0) })
                    } else {
                        Button("Trust", action: trust)
                            .rowAction(prominent: true)
                    }
                    Button(role: .destructive, action: uninstall) { Text("Uninstall") }
                        .rowAction()
                }
            }

            PublishConfirmView(model: confirmation)

            if let rowError {
                Text(rowError).font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
            }
        }
        .padding(.vertical, sz(4))
        .closesPublishList(confirmation, offered: offered)
        .task(id: record.id) { await refreshPublishedVersion() }
        .onChange(of: registry.grantHolder(for: record, identities)) { _, holder in grants.update(holder: holder) }
        // #2653: an Enable or a Remove shows at once; the store posts on the caller's thread, so the read hops to main.
        .onReceive(NotificationCenter.default.publisher(for: ModeBIdentityStore.didChange).receive(on: DispatchQueue.main)) { n in
            guard (n.object as AnyObject?) === identities, n.userInfo?["id"] as? String == record.id else { return }
            appIdentity = identities.identity(record.id)
            grants.update(holder: registry.grantHolder(for: record, identities))   // #2658: the union follows the app
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.published)) { n in
            if n.userInfo?["id"] as? String == record.id, let v = n.userInfo?["version"] as? String { publishedVersion = v }
        }
    }

    private func refreshPublishedVersion() async {
        guard !record.isSystem else { return }
        let v = await fetchVersion(record.id)
        await MainActor.run { publishedVersion = v }
    }

    /// Derive the marketplace category + look-and-feel preview from an extension's
    /// contributed themes. No themes → ("extension", nil). Reads each theme.json's
    /// flat color map straight off disk (declarative data, no VM).
    /// R1182-q3: only a theme file among `members` (the confirmed plan's), still a regular file reached through real
    /// folders, with no "." or ".." part, is read; any other gives no swatch (the publish goes on without it).
    nonisolated static func themePreview(themes: [ThemeContribution], dir: URL, members: [String])
        -> (kind: String, preview: MarketClient.ThemePreview?) {
        guard !themes.isEmpty else { return ("extension", nil) }
        var swatches: [MarketClient.ThemePreview.Swatch] = []
        for t in themes {
            let parts = t.path.split(separator: "/", omittingEmptySubsequences: false)
            guard members.contains("./" + t.path),
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  RemoteInstaller.changedMembers(["./" + t.path], in: dir) == nil,
                  let data = try? BoundedFileRead.data(dir.appendingPathComponent(t.path), maxBytes: BoundedFileRead.themeJSONMaxBytes),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let colors = obj["colors"] as? [String: String] else { continue }
            swatches.append(.init(
                title: t.title,
                appearance: t.appearance ?? (obj["appearance"] as? String) ?? "dark",
                colors: colors))
        }
        return ("theme", swatches.isEmpty ? nil : .init(themes: swatches))
    }

    /// #919 S2: a kit's listing, computed over the packed blob unpacked as an install would (the dev folder's hidden
    /// and test files are not in it). The work folder is removed on every path. Throws the refusals or a too-large preview.
    nonisolated static func kitListing(blob: String, id: String, tempRoot: URL) throws -> KitListingPreview {
        guard let data = Data(base64Encoded: blob) else { throw KitPublishRefused(text: "The packed kit could not be read.") }
        let dir = try RemoteInstaller.extract(data, workName: "prosper-market-publish-\(id)", tempRoot: tempRoot, stripTopLevel: false)
        defer { RemoteInstaller.removeWorkFolder(holding: dir, tempRoot: tempRoot) }
        // the unpacked extension.toml through the loader's guarded decode; "0.0.0" is the dev host (no min_version floor:
        // which app versions can install it is not the publisher's Mac's question)
        let manifest = try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "0.0.0").manifest
        switch KitValidator.validate(kitDir: dir, manifest: manifest, source: .market, otherKitSlugs: []) {
        case .refused(let why):
            throw KitPublishRefused(text: "This kit can't be published: " + why.map(\.description).joined(separator: "; "))
        case .ok(let v):
            let readme = (try? BoundedFileRead.data(dir.appendingPathComponent("README.md"), maxBytes: KitValidator.maxTextBytes))
                .flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let listing = KitListingPreview.make(v, readme: readme)
            // the server's cap (market.ts): the encoded preview object, in UTF-16 units
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes   // as JSON.stringify writes "/"
            let encoded = try encoder.encode(MarketClient.Preview(kit: listing))
            guard (String(data: encoded, encoding: .utf8) ?? "").utf16.count <= maxPreviewUnits else {
                throw KitPublishRefused(text: "The marketplace preview is too large to publish.")
            }
            return listing
        }
    }
    nonisolated static let maxPreviewUnits = 16384

    // MARK: Actions

    private func setEnabled(_ on: Bool) {
        rowError = nil
        do { try registry.setEnabled(on, id: record.id) }
        catch { rowError = String(describing: error) }
    }

    private func trust() {
        rowError = nil
        do { try registry.trust(id: record.id) }
        catch { rowError = String(describing: error) }
    }

    private func untrust() {
        rowError = nil
        do { try registry.untrust(id: record.id) }
        catch { rowError = String(describing: error) }
    }

    private func grantPrivilege() {
        rowError = nil
        do { try registry.grantPrivilege(id: record.id) }
        catch { rowError = String(describing: error) }
    }

    private func revokePrivilege() {
        rowError = nil
        do { try registry.revokePrivilege(id: record.id) }
        catch { rowError = String(describing: error) }
    }

    private func reset() {
        rowError = nil
        do { try registry.reset(id: record.id) }
        catch { rowError = String(describing: error) }
    }

    private func uninstall() {
        rowError = nil
        Task {
            do { try await registry.uninstall(id: record.id) }
            catch ExtensionError.managedConfigKept(_, let reason) { rowError = reason }
            catch { rowError = String(describing: error) }
        }
    }

    /// The confirmation's action (main actor) with the plan the person confirmed: exactly its members are packed.
    /// Internal so a row can call it on a row value whose record no longer offers Publish. Returns the upload's task,
    /// nil when it refused before starting one (a test seam: tests await it instead of waiting out a ceiling).
    @discardableResult
    func publish(_ plan: RemoteInstaller.PublishPlan) -> Task<Void, Never>? {
        // #1182: a list still open over a row that stopped offering (untrusted, system, publishing, live) publishes
        // nothing; judged on this row and on the registry's current record (the closure holds the row of the press).
        guard offered, let now = registry.record(id: record.id),
              Self.offers(now, publishing: publishing, published: publishedVersion) else { return nil }
        guard let dir = registry.directory(id: record.id) else { return nil }
        rowError = nil
        // R1182-e: the upload lists this record's fields; the folder's extension.toml (read by the plan) must still hold them.
        if let why = plan.uploadRefusal(record.manifest) { rowError = why; return nil }
        publishing = true
        let m = meta, listed = record.manifest, root = workRoot, call = publishCall
        return Task {
            do {
                try await Self.upload(listed, dir: dir, plan: plan, workRoot: root, publishCall: call)
                await MainActor.run { publishing = false; publishedVersion = m.version }
            } catch {
                await MainActor.run {
                    publishing = false
                    rowError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                }
            }
        }
    }
}

extension ExtensionRow {
    /// #1903: a published id and version; every row over that id shows it live (ctl extensions.publish posts it too).
    nonisolated static let published = Notification.Name("ExtensionRow.published")

    /// #1903: a publish once its checks passed, shared by the row's confirmation and ctl extensions.publish: pack exactly
    /// `plan`'s members, list `listed`'s fields with the kit listing or theme swatches, upload, then post `published`.
    /// Throws a pack or listing refusal (nothing uploaded) or the upload's error.
    nonisolated static func upload(_ listed: ExtensionManifest, dir: URL, plan: RemoteInstaller.PublishPlan, workRoot: URL,
                                   publishCall: @Sendable (MarketClient.PublishManifest, String, String, MarketClient.Preview?) async throws -> Void,
                                   packer: @escaping @Sendable (URL, RemoteInstaller.PublishPlan?) throws -> String
                                       = { try RemoteInstaller.packageForPublish($0, plan: $1) }) async throws {
        let m = listed.extension
        let blob = try await PublishActions.pack(dir, plan, packer: packer)
        let manifest = MarketClient.PublishManifest(
            id: m.id, name: m.name, title: m.title, description: m.description,
            version: m.version, author: m.author, icon: m.icon, license: m.license)
        let kind: String
        let preview: MarketClient.Preview?
        if listed.contributes?.kit != nil {
            // the listing is computed over the packed blob, unpacked as an install would; refused: nothing is uploaded
            kind = "kit"
            let listing = try await Task.detached { try kitListing(blob: blob, id: m.id, tempRoot: workRoot) }.value
            preview = MarketClient.Preview(kit: listing)
        } else {
            let t = themePreview(themes: listed.contributes?.allThemes ?? [], dir: dir, members: plan.members)
            kind = t.kind
            preview = t.preview.map { MarketClient.Preview(themes: $0.themes) }
        }
        try await publishCall(manifest, blob, kind, preview)
        let id = m.id, version = m.version
        await MainActor.run { NotificationCenter.default.post(name: published, object: nil, userInfo: ["id": id, "version": version]) }
    }
}

/// #919 S2: a kit publish refused before anything is uploaded; the row shows `text`.
struct KitPublishRefused: Error, LocalizedError, Equatable {
    let text: String
    var errorDescription: String? { text }
}

/// #1141: a publish waits here between the Publish button and the upload. Main actor: SwiftUI bodies
/// and button actions are its only callers.
@MainActor final class PublishConfirmation: ObservableObject {
    @Published private(set) var plan: RemoteInstaller.PublishPlan?
    private var dir: URL?
    private var publish: (@MainActor (RemoteInstaller.PublishPlan) -> Void)?

    /// Opens the confirmation with what a publish of `dir` would send; publishes nothing. `publish` runs on
    /// the main actor with the confirmed plan, whose members are all a publish may pack (#1160).
    func ask(_ dir: URL, publish: @escaping @MainActor (RemoteInstaller.PublishPlan) -> Void) {
        // shortcut: walks the folder on the main actor, slow only for a linked development folder with a large published tree; move it off main if that is reported.
        plan = RemoteInstaller.publishPlan(dir)
        self.dir = dir
        self.publish = publish
    }

    /// The confirmation's own action. It reads the folder again: unchanged, it closes and publishes; changed,
    /// it shows the new plan (or its refusal) and publishes nothing, so only what was on screen is confirmed.
    func confirm() {
        guard let plan, plan.refusal == nil, let dir, let run = publish else { return }
        let now = RemoteInstaller.publishPlan(dir)
        guard now == plan else { self.plan = now; return }
        cancel()
        run(plan)
    }

    func cancel() { plan = nil; dir = nil; publish = nil }

    /// The confirmation's text, top to bottom: the refusal alone, or the count, the first
    /// `shown` names and the count left out.
    static func lines(_ plan: RemoteInstaller.PublishPlan, shown: Int = 10) -> [String] {
        if let why = plan.refusal { return [why] }
        let n = plan.members.count
        var out = ["\(n) file\(n == 1 ? "" : "s") will be published:"]
        out += plan.members.prefix(shown).map { String($0.dropFirst(2)) }
        if n > shown { out.append("and \(n - shown) more") }
        if plan.leftOut > 0 {
            out.append("\(plan.leftOut) hidden or test item\(plan.leftOut == 1 ? "" : "s") left out")
        }
        return out
    }

    static func actionTitle(_ plan: RemoteInstaller.PublishPlan) -> String {
        "Publish \(plan.members.count) file\(plan.members.count == 1 ? "" : "s")"
    }
}

/// A Publish button: opens the confirmation; only the confirmation's action publishes.
struct PublishButton: View {
    let title: String
    var prominent = false
    let help: String
    let dir: URL?
    @ObservedObject var model: PublishConfirmation
    let publish: @MainActor (RemoteInstaller.PublishPlan) -> Void

    /// The button's action (main actor), a property so a row can run it without a window.
    var tap: @MainActor () -> Void {
        { [dir, model, publish] in if let dir { model.ask(dir, publish: publish) } }
    }

    var body: some View {
        // No onDisappear close (#1174): a lazy list sends it for a row scrolled far out; the row closes the list.
        Button(title, action: tap).rowAction(prominent: prominent).help(help)
    }
}

/// A row's publish state among its actions: a spinner while publishing, the live version's badge, and the
/// Publish button while the local version is not live. One `if` holds the button whatever its title, so
/// "Publish" becoming "Publish v<x>" when the live version arrives keeps it (and its open list) (#1160).
struct PublishActions: View {
    let publishing: Bool
    let published: String?      // latest live version; nil = never published, yanked or not fetched yet
    let version: String         // the local version
    let dir: URL?
    let model: PublishConfirmation
    let publish: @MainActor (RemoteInstaller.PublishPlan) -> Void

    /// A row's packing step with the confirmed plan (#1160, #1168: a row passes a recording `packer`).
    /// packageForPublish spawns tar + gzip + base64 (sync), so `packer` runs in a detached task on the global
    /// executor, off the main actor; it takes only Sendable values (URL, PublishPlan).
    nonisolated static func pack(_ dir: URL, _ plan: RemoteInstaller.PublishPlan,
                                 packer: @escaping @Sendable (URL, RemoteInstaller.PublishPlan?) throws -> String
                                     = { try RemoteInstaller.packageForPublish($0, plan: $1) }) async throws -> String {
        try await Task.detached { try packer(dir, plan) }.value
    }

    /// nil: nothing live (never published, yanked or not fetched yet); else whether the local version is newer.
    static func ahead(_ published: String?, _ version: String) -> Bool? {
        published.map { SemanticVersion(version) > SemanticVersion($0) }
    }

    /// Whether a row shows the Publish button (#1174): a trusted user extension, not publishing, its local version
    /// not live yet or ahead of the live one. The body below draws the button under exactly this condition.
    static func offers(system: Bool, trusted: Bool, publishing: Bool, published: String?, version: String) -> Bool {
        !system && trusted && !publishing && ahead(published, version) != false
    }

    var body: some View {
        let ahead = Self.ahead(published, version)
        if publishing {
            ProgressView().controlSize(.small)
        } else {
            if let pv = published {
                // Ahead: what is live, next to the version bump; else up to date (or behind): nothing to push.
                rowBadge(ahead == true ? "v\(pv) published" : "Published v\(pv)")
                    .help(ahead == true ? "Version \(pv) is live on the marketplace" : "This version is live on the marketplace")
            }
            if ahead != false {
                PublishButton(title: ahead == true ? "Publish v\(version)" : "Publish", prominent: ahead == true,
                              help: ahead == true ? "Push the newer local version (\(version)) to the marketplace"
                                  : "Publish this extension to the marketplace",
                              dir: dir, model: model, publish: publish)
            }
        }
    }
}

extension View {
    /// #1174: closes `model`'s list when the row stops offering Publish (untrusted, publishing, already live).
    /// Not on disappear: a lazy list sends that for a row scrolled far out. The action runs on the main actor.
    @MainActor func closesPublishList(_ model: PublishConfirmation, offered: Bool) -> some View {
        onChange(of: offered) { _, now in if !now { model.cancel() } }
    }
}

/// Not named `badge`: inside a view body that name is SwiftUI's View.badge modifier on `self`, which recurses.
/// #1251: an extension's own texts (manifest or Marketplace package) as the extension list and the Marketplace rows draw
/// them: through OutsideText.shown (unseen scalars dropped, at most three marks per base scalar, OutsideText.maxMarks) with a bound per field, drawn
/// verbatim (no Markdown, no localization lookup). Display only: ids and versions used in logic stay the decoded values.
enum ExtensionRowText {
    static let titleMax = 80, versionMax = 24, authorMax = 80, descriptionMax = 300, helpMax = 160

    /// The title; one with nothing visible left (empty, spaces or marks only) falls back to the id, then to "Extension".
    static func title(_ title: String, id: String) -> String {
        for s in [title, id] {
            let shown = OutsideText.shown(s, max: titleMax)
            if shown.unicodeScalars.contains(where: { $0 != " " && !isMark($0) }) { return shown }
        }
        return "Extension"
    }

    static func version(_ v: String) -> String { "v" + OutsideText.shown(v, max: versionMax) }
    static func description(_ d: String) -> String { OutsideText.shown(d, max: descriptionMax) }
    /// An empty author reads "by " as before.
    static func byLine(_ author: String) -> String { "by " + OutsideText.shown(author, max: authorMax) }
    static func help(_ s: String) -> String { OutsideText.shown(s, max: helpMax) }

    private static func isMark(_ u: Unicode.Scalar) -> Bool {
        let c = u.properties.generalCategory
        return c == .nonspacingMark || c == .enclosingMark
    }
}

/// #1251: the row's title line: one line, truncated, clipped to its own bounds so no mark it draws reaches the badges
/// beside it or the lines under it; it gives way first when the row is narrow (the badges and the version keep their size).
struct ExtensionRowTitle: View {
    let text: String

    var body: some View {
        Text(verbatim: text).font(Neon.font(.body)).bold()
            .lineLimit(1)
            .clipped()
            .layoutPriority(-1)
    }
}

/// #2658: the row of a native-only record (an added app with no Lua part): its name and a "native app" kind label,
/// Trust or Untrust (ExtensionRegistry.setNativeTrust), the manifest's issues, the app line with Remove App, and the
/// Grants section (switches, scopes and the audit list) over the registry's store, as a Lua record's row has.
struct NativeAppRow: View {
    @ObservedObject var registry: ExtensionRegistry
    let record: ExtensionRegistry.NativeAppRecord
    @StateObject private var grants: ExtensionGrantsModel

    static let kindLabel = "NATIVE APP"
    static let untrustedNote = "Not connected. Trust it to let the app reach Prosper with the grants below."

    /// The Trust / Untrust buttons.
    static func setTrust(_ on: Bool, _ record: ExtensionRegistry.NativeAppRecord, in registry: ExtensionRegistry) {
        registry.setNativeTrust(id: record.id, on)
    }

    /// Remove App: the identity, the record and every grant (no Lua half keeps any).
    static func remove(_ record: ExtensionRegistry.NativeAppRecord, in registry: ExtensionRegistry) {
        ModeBAddFlow.remove(record.id, identities: registry.modeBIdentities, grants: registry.grantStore,
                            log: registry.grantAudit, luaRequested: nil, ledgerPaths: registry.ledgerPaths)
    }

    init(registry: ExtensionRegistry, record: ExtensionRegistry.NativeAppRecord) {
        self.registry = registry
        self.record = record
        _grants = StateObject(wrappedValue: ExtensionGrantsModel(holder: record.holder, store: registry.grantStore,
                                                                 log: registry.grantAudit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            HStack(alignment: .top) {
                Image(systemName: "macwindow").foregroundColor(.accentColor).frame(width: sz(22))
                HStack(spacing: sz(6)) {
                    ExtensionRowTitle(text: ExtensionRowText.title(record.native.title, id: record.id))
                    rowBadge(Self.kindLabel)
                    if !record.native.trusted { rowBadge("UNTRUSTED") }
                }
                Spacer()
            }
            if !record.native.trusted {
                Text(verbatim: Self.untrustedNote).font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
            }
            ForEach(record.native.issues, id: \.self) { issue in
                Text(verbatim: issue).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            }
            ModeBAppLine(identity: record.identity) { Self.remove(record, in: registry) }
            SystemHelperFooter(model: grants)   // #2632
            if grants.shown { ExtensionGrantsSection(model: grants) }
            HStack(spacing: sz(12)) {
                if record.native.trusted {
                    Button("Untrust") { Self.setTrust(false, record, in: registry) }
                        .rowAction()
                        .help("Stop this app from reaching Prosper until you trust it again; its grants are taken")
                } else {
                    Button("Trust") { Self.setTrust(true, record, in: registry) }
                        .rowAction(prominent: true)
                }
            }
        }
        .padding(.vertical, sz(4))
        .onChange(of: record.holder) { _, holder in grants.update(holder: holder) }
    }
}

@MainActor private func rowBadge(_ text: String) -> some View {
    Text(text).font(Neon.font(.caption2)).bold()
        .padding(.horizontal, sz(5)).padding(.vertical, sz(1))
        .background(Color.secondary.opacity(0.2))
        .clipShape(Capsule())
}

/// The list under a row's actions while a publish waits for its confirmation.
struct PublishConfirmView: View {
    @ObservedObject var model: PublishConfirmation

    var body: some View {
        if let plan = model.plan {
            VStack(alignment: .leading, spacing: sz(2)) {
                ForEach(Array(PublishConfirmation.lines(plan).enumerated()), id: \.offset) { _, line in
                    Text(line).font(Neon.font(.caption))
                        .foregroundStyle(plan.refusal == nil ? Neon.textSecondary : Neon.magenta)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: sz(12)) {
                    if plan.refusal == nil {
                        Button(PublishConfirmation.actionTitle(plan)) { model.confirm() }.rowAction(prominent: true)
                    }
                    Button("Cancel") { model.cancel() }.rowAction()
                }
                .padding(.top, sz(2))
            }
        }
    }
}

/// Borderless text actions read as labels, not buttons (no cursor change, no
/// affordance). This styles them accent-colored with pressed feedback, and the
/// `.rowAction` modifier adds a pointing-hand cursor on hover.
private struct RowActionStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Neon.font(.caption))
            .fontWeight(prominent ? .bold : .regular)
            .foregroundStyle(configuration.role == .destructive ? Neon.magenta : Color.accentColor)
            .opacity(configuration.isPressed ? 0.5 : 1)
            .contentShape(Rectangle())
    }
}

// #2635: internal, so the record's Grants section (ExtensionGrantsSection.swift) uses the same row actions.
extension View {
    func rowAction(prominent: Bool = false) -> some View {
        buttonStyle(RowActionStyle(prominent: prominent))
            .onHover { inside in
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
    }
}
