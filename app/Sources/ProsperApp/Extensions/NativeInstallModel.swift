import AppKit
import Foundation
import ProsperEngineKernel
import ProsperExtensionKit
import SwiftUI

/// #2722 (Ext v2 8b2c): the state behind the Marketplace's Install of a native listing and the Settings > Extensions rows
/// of the native apps installed from the Marketplace (NativeInstallRecords): Update (only when the Marketplace version
/// is newer), Uninstall (after an inline confirmation naming the Trash), and the review of an update's held grants.
/// One model for both windows (`live`), so an install running in one disables its id's buttons in the other.
///
/// NativeInstaller does not serialize two installs of one id across its stage await: this model does, by keeping the
/// ids with an install or update running (`running`) and starting no second one for them.
///
/// Every live effect is an injected closure (`Actions`): the installer's install, update, uninstall and latest version,
/// and `applyGrants`, the enable sheet's own Enable over the updated app (ModeBAddFlow.prepare then enable). A row
/// passes recorders and a records file in its own tempDir().
@MainActor
final class NativeInstallModel: ObservableObject {
    /// What the model runs; live: NativeInstaller's own actions.
    struct Actions {
        var install: @MainActor (_ id: String, _ version: String) async -> Result<NativeInstaller.Outcome, NativeInstaller.Refusal>
        var update: @MainActor (_ id: String) async -> Result<NativeInstaller.Outcome, NativeInstaller.Refusal>
        var uninstall: @MainActor (_ id: String) -> Result<NativeInstallRecord, NativeInstaller.RemoveRefusal>
        /// The newest Marketplace version of a listing; nil: none or not reachable.
        var latestVersion: @Sendable (String) async -> String?
        /// Makes the record's grants live the way the enable sheet's Enable does (live: ModeBAddFlow.prepare + enable).
        var applyGrants: @MainActor (NativeInstallRecord) -> Void
    }

    /// A line under a row: a refusal's errorDescription (shown in full, as Lua install errors are) or an outcome.
    struct Note: Equatable {
        let text: String
        let isError: Bool
    }

    /// An update's grants held for review: those the new version asks for that were never shown (`added`), and those
    /// the old record had that the new version no longer declares (`dropped`).
    struct Review: Equatable, Identifiable {
        let id: String
        let added: [String]
        let dropped: [String]
    }

    static let upToDate = "Up to date"
    static let addedHeading = "The new version also asks for"
    static let droppedHeading = "No longer asked for"

    let records: NativeInstallRecords
    private let actions: Actions
    /// The live flow (its pending enable sheet is shown by the Marketplace window); nil in a row.
    let addFlow: ModeBAddFlow?

    /// Ids with an install or update in flight: their Install and Update are off, and a second start is refused.
    @Published private(set) var running: Set<String> = []
    /// The installed native apps, sorted by id (read again after each action).
    @Published private(set) var installed: [NativeInstallRecord] = []
    @Published private(set) var notes: [String: Note] = [:]
    /// The Marketplace window's error line for a native install (where a Lua install's error shows).
    @Published var installError: String?
    @Published private(set) var reviews: [String: Review] = [:]
    /// The id whose Uninstall waits for its confirmation.
    @Published private(set) var confirmingRemoval: String?
    /// The newest Marketplace version per installed id, once read.
    @Published private(set) var latest: [String: String] = [:]

    init(records: NativeInstallRecords, actions: Actions, addFlow: ModeBAddFlow? = nil) {
        self.records = records
        self.actions = actions
        self.addFlow = addFlow
        reload()
    }

    private static var shared: (registry: ObjectIdentifier, model: NativeInstallModel)?

    /// The app's model (one per registry): the live installer, its records, and an add flow of its own whose Enable
    /// makes the grants live (the enable sheet's path).
    static func live(registry: ExtensionRegistry) -> NativeInstallModel {
        if let s = shared, s.registry == ObjectIdentifier(registry) { return s.model }
        let flow = ModeBAddFlow.live(registry: registry)
        let installer = NativeInstaller.live(registry: registry, addFlow: flow)
        let latest = installer.seams.latestVersion
        let model = NativeInstallModel(records: installer.records, actions: Actions(
            install: { [installer] in await installer.install(id: $0, version: $1) },
            update: { [installer] in await installer.update(id: $0) },
            uninstall: { [installer] in installer.uninstall(id: $0) },
            latestVersion: latest,
            applyGrants: { [weak flow] record in
                guard let flow else { return }
                flow.prepare(URL(fileURLWithPath: record.path, isDirectory: true))
                flow.enable()
            }), addFlow: flow)
        shared = (ObjectIdentifier(registry), model)
        return model
    }

    func reload() {
        installed = records.all().values.sorted { $0.id < $1.id }
    }

    func record(_ id: String) -> NativeInstallRecord? { records.record(id) }

    func isRunning(_ id: String) -> Bool { running.contains(id) }

    /// Update is offered when the Marketplace version read for `id` is newer than the record's.
    func updateOffered(_ id: String) -> Bool {
        guard let rec = records.record(id), let newest = latest[id] else { return false }
        return SemanticVersion(rec.version) < SemanticVersion(newest)
    }

    /// Reads the newest Marketplace version of `id` (the row's task).
    func refreshLatest(_ id: String) async {
        let read = actions.latestVersion
        let v = await read(id)
        latest[id] = v
    }

    // MARK: - install and update

    /// The Marketplace's Install: `id`@`version` through NativeInstaller.install. Nil (nothing started) while an
    /// install or update of `id` runs.
    @discardableResult
    func install(id: String, version: String) -> Task<Void, Never>? {
        guard !running.contains(id) else { return nil }
        running.insert(id)
        installError = nil
        notes[id] = nil
        let run = actions.install
        return Task { [weak self] in
            let result = await run(id, version)
            self?.finishInstall(id, result)
        }
    }

    private func finishInstall(_ id: String, _ result: Result<NativeInstaller.Outcome, NativeInstaller.Refusal>) {
        running.remove(id)
        reload()
        if case .failure(let refusal) = result {
            let text = Self.text(refusal)
            installError = text
            notes[id] = Note(text: text, isError: true)
        }
    }

    /// Settings' Update: NativeInstaller.update. Nil (nothing started) while an install or update of `id` runs.
    @discardableResult
    func update(id: String) -> Task<Void, Never>? {
        guard !running.contains(id) else { return nil }
        running.insert(id)
        notes[id] = nil
        reviews[id] = nil
        let before = records.record(id)
        let run = actions.update
        return Task { [weak self] in
            let result = await run(id)
            self?.finishUpdate(id, before: before, result)
        }
    }

    private func finishUpdate(_ id: String, before: NativeInstallRecord?,
                              _ result: Result<NativeInstaller.Outcome, NativeInstaller.Refusal>) {
        running.remove(id)
        reload()
        switch result {
        case .success(.upToDate):
            upToDate(id)
        case .failure(.notNewer):
            // #2722 (QA q1811 n2): the newest version was yanked, leaving the latest below the record: nothing to do.
            upToDate(id)
        case .success(.updated(let rec, let held)):
            let dropped = before.map { old in old.grants.filter { !(rec.manifest.grants ?? []).contains($0) } } ?? []
            latest[id] = nil
            notes[id] = Note(text: "Updated to " + ExtensionRowText.version(rec.version), isError: false)
            if !held.isEmpty || !dropped.isEmpty { reviews[id] = Review(id: id, added: held, dropped: dropped) }
        case .success(.installed):
            notes[id] = nil
        case .failure(let refusal):
            notes[id] = Note(text: Self.text(refusal), isError: true)
        }
    }

    private func upToDate(_ id: String) {
        latest[id] = nil   // Update stays hidden until the row reads the Marketplace again
        notes[id] = Note(text: Self.upToDate, isError: false)
    }

    /// The refusal's own sentence, whole: nameChanged, rollbackFailed and leftInApplications name paths the person needs.
    nonisolated static func text(_ refusal: NativeInstaller.Refusal) -> String {
        refusal.errorDescription ?? String(describing: refusal)
    }

    // MARK: - held grants

    /// Accept: the held grants join the record's (NativeInstallRecords.acceptGrants, which also leaves out the ones no
    /// longer asked for), then the grants go live through the enable sheet's own Enable (`applyGrants`).
    func accept(_ id: String) {
        guard let review = reviews[id] else { return }
        reviews[id] = nil
        do {
            guard let rec = try records.acceptGrants(id, held: review.added) else { return }
            reload()
            actions.applyGrants(rec)
        } catch {
            notes[id] = Note(text: "The grants could not be recorded: "
                + OutsideText.shown((error as? LocalizedError)?.errorDescription ?? "\(error)", max: 160), isError: true)
        }
    }

    /// Not now: the review closes; the record and the live grants stay as they are.
    func notNow(_ id: String) {
        reviews[id] = nil
    }

    // MARK: - uninstall

    /// The confirmation under the row: the app goes to the Trash.
    nonisolated static func removalText(_ record: NativeInstallRecord) -> String {
        let name = URL(fileURLWithPath: record.path).lastPathComponent
        return "Move \(OutsideText.shown(name, max: 128)) to the Trash? It leaves the Applications folder and Prosper "
            + "forgets it and its grants. You can put it back from the Trash."
    }

    func askRemoval(_ id: String) {
        guard !running.contains(id), records.record(id) != nil else { return }
        confirmingRemoval = id
    }

    func cancelRemoval() { confirmingRemoval = nil }

    /// The confirmation's Move to Trash: NativeInstaller.uninstall of the id it was shown for.
    func confirmRemoval() {
        guard let id = confirmingRemoval else { return }
        confirmingRemoval = nil
        guard !running.contains(id) else { return }
        switch actions.uninstall(id) {
        case .success:
            notes[id] = nil
            reviews[id] = nil
            latest[id] = nil
        case .failure(let refusal):
            notes[id] = Note(text: refusal.errorDescription ?? String(describing: refusal), isError: true)
        }
        reload()
    }
}

/// #2722: an installed native app's row in Settings > Extensions, in the Lua rows' shapes (title, version, the
/// row actions, a magenta error line).
struct NativeInstallRow: View {
    @ObservedObject var model: NativeInstallModel
    let record: NativeInstallRecord

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            HStack(alignment: .top) {
                Image(systemName: "macwindow").foregroundColor(.accentColor).frame(width: sz(22))
                VStack(alignment: .leading, spacing: sz(2)) {
                    HStack(spacing: sz(6)) {
                        ExtensionRowTitle(text: ExtensionRowText.title(record.manifest.title, id: record.id))
                        Text(verbatim: ExtensionRowText.version(record.version)).font(Neon.font(.caption)).foregroundColor(.secondary)
                    }
                    Text(verbatim: OutsideText.shown(record.path, max: 400)).font(Neon.font(.caption2)).foregroundColor(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
            }
            if let review = model.reviews[record.id] {
                VStack(alignment: .leading, spacing: sz(2)) {
                    if !review.added.isEmpty {
                        Text(NativeInstallModel.addedHeading).font(Neon.font(.caption)).bold()
                        ForEach(review.added, id: \.self) { g in
                            Text(verbatim: Self.grantLine(g)).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                        }
                    }
                    if !review.dropped.isEmpty {
                        Text(NativeInstallModel.droppedHeading).font(Neon.font(.caption)).bold()
                        ForEach(review.dropped, id: \.self) { g in
                            Text(verbatim: Self.grantLine(g)).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                        }
                    }
                    HStack(spacing: sz(12)) {
                        Button("Accept") { model.accept(record.id) }.rowAction(prominent: true)
                        Button("Not now") { model.notNow(record.id) }.rowAction()
                    }
                    .padding(.top, sz(2))
                }
            }
            if model.confirmingRemoval == record.id {
                VStack(alignment: .leading, spacing: sz(2)) {
                    Text(verbatim: NativeInstallModel.removalText(record)).font(Neon.font(.caption))
                        .foregroundStyle(Neon.textSecondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: sz(12)) {
                        Button(role: .destructive) { model.confirmRemoval() } label: { Text("Move to Trash") }.rowAction()
                        Button("Cancel") { model.cancelRemoval() }.rowAction()
                    }
                    .padding(.top, sz(2))
                }
            }
            HStack(spacing: sz(12)) {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.path)])
                }.rowAction()
                if model.isRunning(record.id) {
                    ProgressView().controlSize(.small)
                } else if model.updateOffered(record.id) {
                    Button("Update") { model.update(id: record.id) }.rowAction(prominent: true)
                }
                Button(role: .destructive) { model.askRemoval(record.id) } label: { Text("Uninstall") }
                    .rowAction().disabled(model.isRunning(record.id))
            }
            if let note = model.notes[record.id] {
                Text(verbatim: note.text).font(Neon.font(.caption))
                    .foregroundStyle(note.isError ? Neon.magenta : Neon.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, sz(4))
        .task(id: record.version) { await model.refreshLatest(record.id) }
    }

    /// A grant's line: the Grants section's own text for a known grant, else its name as outside text.
    static func grantLine(_ name: String) -> String {
        Grant(rawValue: name).map { ExtensionGrantText.line($0) } ?? OutsideText.shown(name, max: 64)
    }
}

/// #2722: shows the live model's add flow's enable sheet (a new install's grants) in the window that started the install,
/// with the sheet's own Enable and Cancel.
struct NativeEnableSheetHost: View {
    @ObservedObject var flow: ModeBAddFlow

    var body: some View {
        Color.clear
            .sheet(item: Binding(get: { flow.pending }, set: { if $0 == nil { flow.cancel() } })) { c in
                ModeBEnableSheet(model: c.model, onEnable: { flow.enable() }, onCancel: { flow.cancel() })
            }
    }
}
