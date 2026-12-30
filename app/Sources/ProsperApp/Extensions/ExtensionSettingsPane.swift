import ProsperExtensions
import AppKit
import SwiftUI

/// Renders one extension settings section in the Settings window. Tier A (static)
/// builds a `SettingsUI` from the manifest controls (+ current host.prefs values);
/// Tier B (dynamic) renders the extension's `settings_render` tree and dispatches
/// interactions to `settings_action`. Both feed the same `SettingsUIView`, drawn
/// with the neon Settings vocabulary. See EXTENSION_SETTINGS_SPEC.md.
struct ExtensionSettingsPane: View {
    @ObservedObject var registry: ExtensionRegistry
    let record: ExtensionRecord
    let section: SettingsSection
    /// Optional native section rendered at the top of the pane (before the extension's
    /// own sections). Used to surface the shared AI Model picker inside the Translate
    /// extension's settings — see SettingsRootView.content.
    var header: AnyView? = nil
    /// Optional native section rendered at the BOTTOM (after the extension's own
    /// sections). Used for the window extension's drag-snap config, so the manifest's
    /// Permissions + shortcut binds read first.
    var footer: AnyView? = nil

    /// #2213: why a dynamic render gave no page: it ran and returned nil ("Nothing to show"), or it failed (the
    /// registry's fixed reason). nil while the render is in flight or not yet asked: only then the loader.
    enum RenderMiss: Equatable { case nothing, failed(String) }
    static let nothingToShow = "Nothing to show"

    @Environment(\.settingsPaneID) private var paneID
    @State private var ui: SettingsUI?
    @State private var miss: RenderMiss?
    @State private var busy = false
    /// Bumped after the user returns from System Settings, to re-read permission grants.
    @State private var permissionTick = 0

    var body: some View {
        Group {
            if let ui {
                SettingsUIView(ui: ui, section: section, busy: busy,
                               permissionTick: permissionTick, header: header,
                               footer: pageFooter, onEvent: handle)
            } else {
                NeonScroll {
                    PaneTitle(title: section.title, accent: section.accent,
                              subtitle: section.subtitle ?? "")
                    if let header { header }
                    switch miss {
                    case nil:
                        // #2206: the render is in flight (or not yet asked): the hand trace loader, not the system spinner.
                        ProsperLoadingPane(size: 32).fixedSize(horizontal: false, vertical: true).padding(.vertical, sz(24))
                    case .nothing:
                        Text(Self.nothingToShow)
                            .font(Neon.font(12)).foregroundStyle(Neon.textSecondary)
                            .padding(.vertical, sz(24))
                    case .failed(let reason):
                        HStack(spacing: sz(8)) {
                            // #2217: VoiceOver reads the reason alone, not the symbol's name first.
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Neon.magenta)
                                .accessibilityHidden(true)
                            Text(reason).font(Neon.font(12)).foregroundStyle(Neon.magenta)
                        }
                        .padding(.vertical, sz(24))
                    }
                    if let pageFooter { pageFooter }
                }
                // #3335: this column goes when the page is drawn, so until then it is no pane to the router: it took a
                // waiting request with it, and the page stayed at its top. A miss is the page: a new column, which asks.
                .environment(\.settingsPaneID, miss == nil ? "" : paneID)
                .id(miss == nil)
            }
        }
        .onAppear(perform: reload)
    }

    /// #1134: the Text Viewer's default-app control rides in natively; the TOML kinds cannot call host code.
    private var pageFooter: AnyView? { footer ?? TextViewerDefaultAppSection.footer(forExtension: record.id) }

    // MARK: Load

    private func reload() {
        if section.isDynamic {
            busy = true
            if ui == nil { miss = nil }   // asking again with nothing drawn: in flight, so the loader
            Task {
                let next = await registry.renderSettingsResult(extensionID: record.id, sectionID: section.id)
                await MainActor.run {
                    switch next {
                    case .ui(let page): ui = page; miss = nil
                    case .nothing: if ui == nil { miss = .nothing }   // a page already drawn stays
                    case .failed(let reason): if ui == nil { miss = .failed(reason) }
                    }
                    busy = false
                }
            }
        } else {
            ui = SettingsUI.fromManifest(section) { key in
                registry.prefValue(extensionID: record.id, key: key)
            }
        }
    }

    // MARK: Events

    private func handle(_ event: SettingsEvent) {
        // Native verbs run natively in both tiers.
        switch event {
        case .openURL(let s): open(url: s); return
        case .reveal(let path): reveal(path); return
        case .permissionOpen(let name):
            PermissionsManager.openSettings(forPermission: name); permissionTick += 1; return
        case .recheck:
            permissionTick += 1; if !section.isDynamic { reload() }; return
        default: break
        }

        if section.isDynamic { dispatchDynamic(event); return }

        // Tier A: persist scalar edits to host.prefs.
        switch event {
        case .setValue(let key, let value):
            registry.setSetting(extensionID: record.id, key: key, value: value)
            reload()
        default:
            break   // buttons / records have no native meaning in a static section
        }
    }

    private func dispatchDynamic(_ event: SettingsEvent) {
        let (actionID, value, form) = Self.encode(event)
        guard !actionID.isEmpty else { return }
        busy = true
        Task {
            let next = await registry.dispatchSettingsActionAsync(
                extensionID: record.id, sectionID: section.id,
                actionID: actionID, value: value, formValues: form)
            await MainActor.run { if let next { ui = next }; busy = false }
        }
    }

    private static func encode(_ event: SettingsEvent) -> (String, String?, [String: String]) {
        switch event {
        case .setValue(let key, let value): return ("set:\(key)", value, [:])
        case .button(let id): return (id, nil, [:])
        case .recordAdd(let r): return ("record.add:\(r)", nil, [:])
        case .recordDelete(let r, let id): return ("record.delete:\(r):\(id)", nil, [:])
        case .recordSave(let r, let id, let fields): return ("record.save:\(r):\(id)", nil, fields)
        default: return ("", nil, [:])
        }
    }

    private func open(url s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }
    private func reveal(_ path: String) {
        let p = (path as NSString).expandingTildeInPath
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    }
}

// MARK: - Renderer

struct SettingsUIView: View {
    let ui: SettingsUI
    let section: SettingsSection
    let busy: Bool
    let permissionTick: Int
    var header: AnyView? = nil
    var footer: AnyView? = nil
    let onEvent: (SettingsEvent) -> Void

    /// A section is a "permissions" section if any of its rows is a permission
    /// grant — those float to the top and collapse once everything is granted.
    private func isPermissionSection(_ sec: SettingsUISection) -> Bool {
        sec.rows.contains { $0.kind == "permission" }
    }

    var body: some View {
        // Permission sections always render first; original order preserved within
        // each group. Stable partition keeps section identity steady across
        // re-renders so toggling an unrelated control never reshuffles the scroll.
        let perm = ui.sections.filter(isPermissionSection)
        let rest = ui.sections.filter { !isPermissionSection($0) }
        NeonScroll {
            PaneTitle(title: ui.title ?? section.title, accent: section.accent,
                      subtitle: ui.subtitle ?? section.subtitle ?? "")
            if let header { header }
            ForEach(perm) { sec in
                PermissionSectionView(sec: sec, permissionTick: permissionTick, onEvent: onEvent) {
                    rows(for: sec)
                }
            }
            ForEach(rest) { sec in
                NeonSection(sec.title, accent: sec.accent, footer: sec.footer) {
                    rows(for: sec)
                }
            }
            if let footer { footer }
        }
        // Overlay, not an inline row: a transient "Working…" row at the bottom
        // changes content height and yanks the scroll position on every toggle.
        .overlay(alignment: .bottom) {
            if busy {
                HStack { ProgressView().controlSize(.small)
                    Text("Working…").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary) }
                    .padding(sz(8))
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, sz(10))
            }
        }
    }

    @ViewBuilder private func rows(for sec: SettingsUISection) -> some View {
        // Index, not row.id: info rows with no id/key/actionID all decode
        // to the same id ("info.row"), and ForEach with duplicate ids
        // renders the first match N times (the "What's loaded" 4× dup bug).
        ForEach(Array(sec.rows.enumerated()), id: \.offset) { idx, row in
            if idx > 0, needsDivider(row) { NeonDivider() }
            SettingsRowView(row: row, permissionTick: permissionTick, onEvent: onEvent)
        }
    }

    /// Records rows manage their own internal dividers; scalar rows get one between.
    private func needsDivider(_ row: SettingsUIRow) -> Bool { row.kind != "records" }
}

/// Wraps a permissions section in a collapsible `NeonSection`. Default state is
/// dynamic: collapsed once every permission in it is granted, expanded while any
/// is outstanding. The user can override per session; a grant-state change
/// (re-check / return from System Settings) resets to the dynamic default.
private struct PermissionSectionView<Content: View>: View {
    let sec: SettingsUISection
    let permissionTick: Int
    let onEvent: (SettingsEvent) -> Void
    @ViewBuilder let content: () -> Content
    @State private var allGranted: Bool? = nil
    @State private var manual: Bool? = nil

    private var names: [String] { sec.rows.filter { $0.kind == "permission" }.compactMap { $0.name } }
    private var collapsed: Bool { manual ?? (allGranted == true) }

    var body: some View {
        NeonSection(sec.title, accent: sec.accent, footer: sec.footer,
                    collapsed: Binding(get: { collapsed }, set: { manual = $0 })) {
            content()
        }
        .task(id: permissionTick) {
            // Seed from the instant cache to avoid a flash, then confirm off-main.
            let names = self.names   // capture on-main; the detached task is nonisolated
            allGranted = names.allSatisfy { PermissionsManager.isGranted($0) }
            let confirmed = await Task.detached {
                names.allSatisfy { PermissionsManager.refreshGranted($0) }
            }.value
            allGranted = confirmed
            manual = nil   // grant state recomputed → follow the dynamic default again
        }
    }
}

// MARK: - One row (dispatches by kind)

private struct SettingsRowView: View {
    let row: SettingsUIRow
    let permissionTick: Int
    let onEvent: (SettingsEvent) -> Void

    var body: some View {
        switch row.kind {
        case "toggle":     ToggleRow(row: row, onEvent: onEvent)
        case "enum":       EnumRow(row: row, onEvent: onEvent)
        case "number", "stepper": NumberRow(row: row, onEvent: onEvent)
        case "text", "secret":    ScalarFieldRow(row: row, onEvent: onEvent)
        case "path":       PathRow(row: row, onEvent: onEvent)
        case "info":       InfoRow(row: row)
        case "permission": PermissionRow(row: row, onEvent: onEvent).id("\(row.name ?? "")-\(permissionTick)")
        case "button":     ButtonRow(row: row, onEvent: onEvent)
        case "link":       LinkRow(row: row, onEvent: onEvent)
        case "records":    RecordsRow(row: row, onEvent: onEvent)
        // Deprecated and ignored since #119 (the recorder moved to Settings ›
        // Shortcuts for good) — a manifest still declaring it parses fine
        // (SettingsControlKind.shortcut) but renders nothing here.
        case "shortcut":   EmptyView()
        default:           InfoRow(row: row)
        }
    }
}

// MARK: - Scalar controls

private struct ToggleRow: View {
    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    var body: some View {
        NeonRow(row.title ?? row.key ?? "", subtitle: row.subtitle) {
            HStack(spacing: sz(8)) {
                if let badge = row.badge, !badge.isEmpty {
                    Text(badge)
                        .font(Neon.font(11, weight: .semibold))
                        .padding(.horizontal, sz(7)).padding(.vertical, sz(2))
                        .background(Capsule().fill(Neon.blue.opacity(0.18)))
                        .foregroundStyle(Neon.blue)
                }
                Toggle("", isOn: Binding(
                    get: { (row.value ?? "false") == "true" },
                    set: { onEvent(.setValue(key: row.key ?? "", value: $0 ? "true" : "false")) }))
                    .labelsHidden()
            }
        }
    }
}

private struct EnumRow: View {
    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    private var options: [String] { row.options ?? [] }
    private func label(_ i: Int, _ value: String) -> String {
        (row.optionLabels?[safe: i]) ?? value
    }
    var body: some View {
        NeonRow(row.title ?? row.key ?? "", subtitle: row.subtitle) {
            Picker("", selection: Binding(
                get: { row.value ?? options.first ?? "" },
                set: { onEvent(.setValue(key: row.key ?? "", value: $0)) })) {
                ForEach(Array(options.enumerated()), id: \.offset) { i, value in
                    Text(label(i, value)).tag(value)
                }
            }
            .labelsHidden()
            // Hug the menu button to its content (the selected code) so NeonRow's
            // Spacer pushes its trailing edge flush right — lining it up with the
            // other rows' controls (toggle switch, number field) instead of the
            // picker stretching and floating mid-row.
            .fixedSize()
        }
    }
}

struct NumberRow: View {
    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    @State private var text: String = ""
    var body: some View {
        NeonRow(row.title ?? row.key ?? "", subtitle: row.subtitle) {
            TextField(row.placeholder ?? "", text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: sz(120))
                .onAppear { text = row.value ?? "" }
                .onSubmit { commit() }
        }
    }
    private func commit() {
        onEvent(.setValue(key: row.key ?? "", value: Self.format(text: text, min: row.min, max: row.max)))
    }
    /// Parse + clamp + format user text. Non-finite input ("inf", "nan") counts as
    /// garbage; integers outside Int's range fall back to Double formatting (no trap).
    /// A non-finite min/max (TOML `inf`/`nan`/`1e400`) counts as absent.
    static func format(text: String, min lo: Double?, max hi: Double?) -> String {
        let lo = lo.flatMap { $0.isFinite ? $0 : nil }
        let hi = hi.flatMap { $0.isFinite ? $0 : nil }
        let n = Double(text).flatMap { $0.isFinite ? $0 : nil } ?? lo ?? 0
        let clamped = min(max(n, lo ?? -.greatestFiniteMagnitude), hi ?? .greatestFiniteMagnitude)
        // Keep integers integer-formatted.
        return Int(exactly: clamped).map(String.init) ?? String(clamped)
    }
}

private struct ScalarFieldRow: View {
    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    @State private var text: String = ""
    var body: some View {
        NeonRow(row.title ?? row.key ?? "", subtitle: row.subtitle) {
            Group {
                if row.kind == "secret" {
                    SecureField(row.placeholder ?? "", text: $text).onSubmit(commit)
                } else {
                    TextField(row.placeholder ?? "", text: $text).onSubmit(commit)
                }
            }
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: sz(260))
            .onAppear { text = row.value ?? "" }
        }
    }
    private func commit() { onEvent(.setValue(key: row.key ?? "", value: text)) }
}

private struct PathRow: View {
    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    @State private var text: String = ""
    var body: some View {
        NeonRow(row.title ?? row.key ?? "", subtitle: row.subtitle) {
            HStack(spacing: sz(6)) {
                TextField(row.placeholder ?? "~/folder", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: sz(220))
                    .onAppear { text = row.value ?? "" }
                    .onSubmit { onEvent(.setValue(key: row.key ?? "", value: text)) }
                Button("Choose…", action: choose).buttonStyle(.borderless).font(Neon.font(.caption))
            }
        }
    }
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            text = url.path
            onEvent(.setValue(key: row.key ?? "", value: url.path))
        }
    }
}

private struct InfoRow: View {
    let row: SettingsUIRow
    var body: some View {
        NeonRow(row.title ?? "", subtitle: row.subtitle) {
            // `value` of "on"/"off" renders a high-contrast status pill (read-only
            // state that must stand out — a subtitle buries it); `badge` keeps the
            // older neutral count pill. Otherwise the row is label-only.
            if let v = row.value, v == "on" || v == "off" {
                StatusPill(on: v == "on")
            } else if let b = row.badge, !b.isEmpty {
                Text(b)
                    .font(Neon.font(11, weight: .semibold))
                    .padding(.horizontal, sz(7)).padding(.vertical, sz(2))
                    .background(Capsule().fill(Neon.blue.opacity(0.18)))
                    .foregroundStyle(Neon.blue)
            } else {
                EmptyView()
            }
        }
    }
}

/// Bold, accented ON / muted OFF pill for read-only status rows.
private struct StatusPill: View {
    let on: Bool
    var body: some View {
        Text(on ? "ON" : "OFF")
            .font(Neon.font(11, weight: .heavy))
            .tracking(sz(0.5))
            .padding(.horizontal, sz(9)).padding(.vertical, sz(3))
            .background(Capsule().fill(on ? Neon.blue.opacity(0.22) : Neon.textSecondary.opacity(0.12)))
            .overlay(Capsule().stroke(on ? Neon.blue.opacity(0.85) : Neon.textSecondary.opacity(0.35), lineWidth: sz(1)))
            .foregroundStyle(on ? Neon.blue : Neon.textSecondary)
            .shadow(color: on ? Neon.blue.opacity(0.5) : .clear, radius: sz(4))
    }
}

// MARK: - Permission / buttons / links

private struct PermissionRow: View {
    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    private var name: String { row.name ?? "" }
    // nil = not yet checked. The status probe (e.g. lid-helper's SMAppService.status)
    // does synchronous IPC that can stall for seconds, so it must NOT run in `body`
    // on the main thread — it froze the whole settings section. Fetch it off-main in
    // `.task` and publish via @State. The parent's `.id(name-permissionTick)` recreates
    // this row on Re-check, which re-runs the task.
    @State private var granted: Bool?
    // True while the authoritative off-main re-read is in flight. The cached value
    // (lid-helper's persisted status) is shown INSTANTLY; this drives a small inline
    // spinner so a stale cache that's being verified reads as "verifying", not final.
    @State private var verifying = false
    var body: some View {
        NeonRow(row.title ?? PermissionsManager.label(forPermission: name),
                subtitle: row.subtitle ?? PermissionsManager.reason(forPermission: name)) {
            HStack(spacing: sz(10)) {
                switch granted {
                case .some(true):
                    Label("Granted", systemImage: "checkmark.seal.fill")
                        .font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.blue)
                    // Keep "Open" available even when granted, so the user can jump to
                    // the System Settings pane to review/revoke — matches the native
                    // permission rows (which always offer Open).
                    Button("Open") { onEvent(.permissionOpen(name: name)) }.buttonStyle(.neon)
                case .some(false):
                    Label("Not granted", systemImage: "exclamationmark.triangle.fill")
                        .font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.magenta)
                    Button("Open") { onEvent(.permissionOpen(name: name)) }.buttonStyle(.neon)
                case .none:
                    Label("Checking…", systemImage: "ellipsis.circle")
                        .font(Neon.font(12, weight: .semibold)).foregroundStyle(Neon.textSecondary)
                }
                if verifying && granted != nil {
                    ProgressView().controlSize(.small).help("Verifying…")
                }
                Button("Re-check") { onEvent(.recheck) }.buttonStyle(.neon)
            }
        }
        .task {
            let n = name
            // 1. Instant: cached / fast check — no spinner-of-doom on open.
            granted = await Task.detached { PermissionsManager.isGranted(n) }.value
            // 2. Authoritative: force a fresh off-main probe and flip if it differs,
            //    so the row self-heals a stale cache without needing Re-check.
            verifying = true
            let fresh = await Task.detached { PermissionsManager.refreshGranted(n) }.value
            verifying = false
            if fresh != granted { granted = fresh }
        }
    }
}

private struct ButtonRow: View {
    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    @State private var showHelp = false
    var body: some View {
        HStack {
            Button(row.title ?? "Run", action: { if row.help != nil { showHelp.toggle() } else { fire() } })
                .buttonStyle(row.controlStyle == "destructive" ? .neonDestructive : .neon)
                .popover(isPresented: $showHelp, arrowEdge: .bottom) {
                    if let help = row.help {
                        ScrollView {
                            Text(help)
                                .font(Neon.font(.caption))
                                .foregroundStyle(Neon.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(sz(16))
                        }
                        .frame(width: sz(340))
                        .frame(maxHeight: sz(420))
                    }
                }
            if let subtitle = row.subtitle {
                Text(subtitle).font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            }
            Spacer()
        }
    }
    private func fire() {
        switch row.action {
        case "reveal": if let f = row.file { onEvent(.reveal(path: f)) }
        case "open-url": if let u = row.url { onEvent(.openURL(u)) }
        default: onEvent(.button(actionID: row.actionID ?? row.id))
        }
    }
}

private struct LinkRow: View {
    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    var body: some View {
        NeonRow(row.title ?? "", subtitle: row.subtitle) {
            Button("Open") {
                if let u = row.url { onEvent(.openURL(u)) }
                else if let f = row.file { onEvent(.reveal(path: f)) }
            }.buttonStyle(.borderless).font(Neon.font(.caption))
        }
    }
}

// MARK: - Editable record collection (Tier B `records`)

private struct RecordsRow: View {
    /// Sentinel `editingID` for the inline "add new" editor (no server record yet).
    private static let newID = "__new__"

    let row: SettingsUIRow
    let onEvent: (SettingsEvent) -> Void
    @State private var editingID: String?
    @State private var working: [String: String] = [:]

    private var records: [SettingsUIRecord] { row.records ?? [] }
    private var recordsID: String { row.id }
    /// Field schema for a brand-new record (Tier-B `fields` template).
    private var template: [SettingsUIField] { row.fields ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(12)) {
            if records.isEmpty, editingID != Self.newID {
                Text(row.emptyText ?? "Nothing here yet. Add one below.")
                    .font(Neon.font(12)).foregroundStyle(Neon.textSecondary)
            } else {
                ForEach(Array(records.enumerated()), id: \.element.id) { idx, rec in
                    if idx > 0 { NeonDivider() }
                    recordView(rec)
                }
            }
            if editingID == Self.newID {
                if !records.isEmpty { NeonDivider() }
                editor(fields: template, onSave: { saveNew() })
            }
            NeonDivider()
            HStack {
                Button(action: addTapped) {
                    Label(row.addLabel ?? "Add", systemImage: "plus")
                }.buttonStyle(.neon).disabled(editingID == Self.newID)
                Spacer()
                if let file = row.revealFile {
                    Button { onEvent(.reveal(path: file)) } label: {
                        Label(row.revealLabel ?? "Reveal file", systemImage: "folder")
                    }.buttonStyle(.borderless).foregroundStyle(Neon.textSecondary)
                }
            }
        }
    }

    /// Add-then-edit inline when a field template exists (native parity); otherwise
    /// fall back to a server `record.add` round-trip.
    private func addTapped() {
        if template.isEmpty { onEvent(.recordAdd(recordsID: recordsID)); return }
        working = [:]
        for f in template { working[f.id] = f.value ?? "" }
        editingID = Self.newID
    }

    private func saveNew() {
        var fields = working
        for f in template where fields[f.id] == nil { fields[f.id] = f.value ?? "" }
        // Empty recordID → the extension treats this as a create.
        onEvent(.recordSave(recordsID: recordsID, recordID: "", fields: fields))
        editingID = nil; working = [:]
    }

    @ViewBuilder
    private func editor(fields: [SettingsUIField], onSave: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            ForEach(fields) { field in fieldEditor(field) }
            HStack(spacing: sz(8)) {
                Button("Save", action: onSave).buttonStyle(.neon)
                Button("Cancel") { editingID = nil; working = [:] }
                    .buttonStyle(.borderless).foregroundStyle(Neon.textSecondary)
                Spacer()
            }
        }
        .padding(.vertical, sz(4))
    }

    @ViewBuilder
    private func recordView(_ rec: SettingsUIRecord) -> some View {
        if editingID == rec.id {
            editor(fields: rec.fields ?? [], onSave: { save(rec) })
        } else {
            HStack(spacing: sz(10)) {
                Image(systemName: rec.icon ?? "circle.fill")
                    .foregroundStyle(Neon.blue).frame(width: sz(16))
                VStack(alignment: .leading, spacing: sz(2)) {
                    Text(rec.title ?? "(unnamed)")
                        .font(Neon.font(13, weight: .medium)).foregroundStyle(Neon.textPrimary)
                    if let sub = rec.subtitle {
                        Text(sub).font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
                Button { beginEdit(rec) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                Button(role: .destructive) {
                    onEvent(.recordDelete(recordsID: recordsID, recordID: rec.id))
                } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
            }
            .padding(.vertical, sz(4))
        }
    }

    @ViewBuilder
    private func fieldEditor(_ field: SettingsUIField) -> some View {
        let binding = Binding(
            get: { working[field.id] ?? field.value ?? "" },
            set: { working[field.id] = $0 })
        switch field.kind {
        case "secret":
            SecureField(field.label ?? field.id, text: binding).textFieldStyle(.roundedBorder)
        case "enum":
            Picker(field.label ?? field.id, selection: binding) {
                ForEach(field.options ?? [], id: \.self) { Text($0).tag($0) }
            }
        case "toggle":
            Toggle(field.label ?? field.id, isOn: Binding(
                get: { (working[field.id] ?? field.value ?? "false") == "true" },
                set: { working[field.id] = $0 ? "true" : "false" }))
        case "textarea":
            NeonTextEditor(text: binding, minHeight: sz(84))
        case "richtext":
            // RTF editor, unless a sibling toggle says this body is plain text.
            if let tk = field.toggleKey, (working[tk] ?? "false") != "true" {
                NeonTextEditor(text: binding, minHeight: sz(84))
            } else {
                NeonRichTextEditor(rtf: binding, minHeight: sz(84))
            }
        default:
            TextField(field.placeholder ?? field.label ?? field.id, text: binding)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func beginEdit(_ rec: SettingsUIRecord) {
        working = [:]
        for f in rec.fields ?? [] { working[f.id] = f.value ?? "" }
        editingID = rec.id
    }

    private func save(_ rec: SettingsUIRecord) {
        var fields = working
        // Ensure every declared field is present (so blanks persist as blanks).
        for f in rec.fields ?? [] where fields[f.id] == nil { fields[f.id] = f.value ?? "" }
        onEvent(.recordSave(recordsID: recordsID, recordID: rec.id, fields: fields))
        editingID = nil; working = [:]
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
