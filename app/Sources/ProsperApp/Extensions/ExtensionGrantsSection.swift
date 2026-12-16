import ProsperExtensionKit
import ProsperEngineKernel
import SwiftUI

/// #2635: the Grants section of a record in Settings > Extensions (docs/extension-api-v2.md section 6, the user's view):
/// one row per requested or stored grant with its switch, a scope picker for a feed grant, the first-use answer and its
/// reset for an action grant; then the footer: what the record can reach, Revoke All, and the last action's status in the
/// footer status style (a glyph and a short text, drawn only when there is one: no blank row is reserved); then the
/// record's audit list, behind its own disclosure. A built-in shows "holds every grant" and no switch.
struct ExtensionGrantsSection: View {
    @ObservedObject var model: ExtensionGrantsModel
    @State private var showAudit = false

    static let title = "Grants"
    static let revokeAllTitle = "Revoke All"

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            Text(Self.title).font(Neon.font(.caption, weight: .semibold)).foregroundStyle(Neon.textSecondary)
            if !model.holder.isSystem {
                ForEach(model.rows) { row in
                    GrantRowView(model: model, row: row)
                }
            }
            footer
            if let status = model.status {
                HStack(spacing: sz(6)) {
                    Image(systemName: "info.circle").accessibilityHidden(true)
                    Text(verbatim: status).lineLimit(1).truncationMode(.tail)
                }
                .font(Neon.font(.caption2)).foregroundStyle(Neon.textSecondary)
                .accessibilityElement(children: .combine)
            }
            if model.log != nil, !model.holder.isSystem {
                auditList
            }
        }
        .padding(.leading, sz(28))
    }

    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(12)) {
            Text(verbatim: model.reach)
                .font(Neon.font(.caption)).foregroundStyle(Neon.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: sz(8))
            if model.canRevokeAll {
                Button(role: .destructive) { model.revokeAll() } label: { Text(Self.revokeAllTitle) }
                    .rowAction()
                    .help("Take every grant away from this extension at once; each is logged")
            }
        }
    }

    @ViewBuilder
    private var auditList: some View {
        Button(showAudit ? "Hide Audit" : "Show Audit (\(model.audit.count))") { showAudit.toggle() }
            .rowAction()
            .help("This extension's last \(ExtensionGrantsModel.auditLimit) audit lines, newest first. Message text is never logged, only its length.")
        if showAudit {
            if model.audit.isEmpty {
                Text("No audit lines yet.").font(Neon.font(.caption2)).foregroundStyle(Neon.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: sz(2)) {
                    ForEach(model.audit) { line in
                        Text(verbatim: line.text)
                            .font(Neon.font(.caption2, design: .monospaced)).foregroundStyle(Neon.textSecondary)
                            .lineLimit(1).truncationMode(.tail)
                    }
                }
            }
        }
    }
}

/// #2632: the row footer's System Access line (docs/extension-api-v2.md section 6): shown for every extension that holds
/// system.helper, with its Revoke (system.helper only). The Grants section's switch revokes it too.
struct SystemHelperFooter: View {
    @ObservedObject var model: ExtensionGrantsModel

    var body: some View {
        if model.holdsHelper {
            HStack(alignment: .firstTextBaseline, spacing: sz(12)) {
                Text(verbatim: ExtensionGrantsModel.helperFooter)
                    .font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: sz(8))
                Button(role: .destructive) { model.revokeHelper() } label: { Text(ExtensionGrantsModel.helperRevokeTitle) }
                    .rowAction()
                    .help("Stop this extension's helper and take System Access away; no other grant changes")
            }
        }
    }
}

/// One grant: its name and plain line, the switch (or its state, when it cannot be switched), then the scope picker of a
/// feed grant or the first-use answer of an action grant.
private struct GrantRowView: View {
    @ObservedObject var model: ExtensionGrantsModel
    let row: ExtensionGrantRow

    private var subtitle: String { row.requested ? row.line : row.line + " (no longer requested)" }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            NeonRow(row.grant.rawValue, subtitle: subtitle) {
                if row.switchable {
                    Toggle("", isOn: Binding(get: { row.granted }, set: { model.setOn(row.grant, $0) }))
                        .labelsHidden()
                        .accessibilityLabel("\(row.grant.rawValue): \(row.line)")
                } else {
                    Text(row.granted ? "On" : "Off").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                }
            }
            if row.editsScope {
                GrantScopeEditor(model: model, row: row)
            }
            if row.grant == .feedLedger, model.showsLedgerFile {
                LedgerFileRow(model: model)
            }
            if let answerShown = actionAnswer {
                HStack(spacing: sz(12)) {
                    Text(verbatim: answerShown).font(Neon.font(.caption)).foregroundStyle(Neon.magenta)
                    if row.answer != nil, row.switchable {
                        Button("Reset") { model.resetAnswer(row.grant) }
                            .rowAction()
                            .help("Forget the answer: Prosper asks again the next time this extension uses it")
                    }
                }
            }
        }
    }

    /// An action grant's answer line (also for a refused or unanswered one); nil for any other kind.
    private var actionAnswer: String? { row.kind == .action ? ExtensionGrantText.answer(row.answer) : nil }
}

/// #2663: feed.ledger's file: the file set now (or none), "Ledger file…" (the model's chooser seam) and Clear.
private struct LedgerFileRow: View {
    @ObservedObject var model: ExtensionGrantsModel

    static let buttonTitle = "Ledger file…"

    var body: some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: model.ledgerPath.map { OutsideText.shown($0, max: 80) } ?? "No ledger file set")
                .font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
                .lineLimit(1).truncationMode(.middle)
            Button(Self.buttonTitle) { model.pickLedgerFile() }
                .rowAction()
                .help("Choose the agent kit's ledger file; Prosper opens it read-only for this extension")
            if model.ledgerPath != nil {
                Button("Clear") { model.clearLedgerFile() }.rowAction()
            }
            Spacer(minLength: 0)
        }
    }
}

/// A feed grant's scope: All applies at once; Groups or Names take a comma-separated list, applied on Return or Apply.
/// #2653 (QA q1648 n1): the picker and text are a GrantScopeDraft, put back on the stored scope when an Apply is refused
/// and when the editor goes away without an Apply.
private struct GrantScopeEditor: View {
    @ObservedObject var model: ExtensionGrantsModel
    let row: ExtensionGrantRow
    @State private var draft: GrantScopeDraft

    init(model: ExtensionGrantsModel, row: ExtensionGrantRow) {
        self.model = model
        self.row = row
        _draft = State(initialValue: GrantScopeDraft(row.scope))
    }

    var body: some View {
        HStack(spacing: sz(8)) {
            Text("Scope").font(Neon.font(.caption)).foregroundStyle(Neon.textSecondary)
            Picker("Scope", selection: Binding(get: { draft.kind }, set: { draft.choose($0, model, row.grant) })) {
                ForEach(ExtensionGrantsModel.ScopeKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityLabel("\(row.grant.rawValue) scope")
            if draft.kind != .all {
                TextField(draft.kind == .groups ? "web, api" : "api, api-qa", text: $draft.text)
                    .onSubmit(apply)
                    .frame(width: sz(200))
                    .accessibilityLabel(draft.kind == .groups ? "Groups, comma-separated" : "Session names, comma-separated")
                Button("Apply", action: apply).rowAction()
            }
            Spacer(minLength: 0)
        }
        .onChange(of: row.scope) { _, s in draft = GrantScopeDraft(s) }
        .onDisappear { draft.leave(stored: row.scope) }
    }

    private func apply() { draft.apply(model, row.grant) }
}
