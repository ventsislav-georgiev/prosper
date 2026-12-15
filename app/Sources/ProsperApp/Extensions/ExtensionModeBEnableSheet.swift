import ProsperExtensionKit
import SwiftUI

// #2625: the enable sheet for a mode (b) record (docs/extension-api-v2.md section 6, "The user's view"), kept minimal:
// the name, the bundle id and the team (or "Not from the Marketplace" for a side-load), and the grants it asks for
// with one line each, the write grants set apart. Read from the #2624 grant store; Enable grants the requested feeds in
// one click (ExtensionGrantStore.grantFeeds). Action grants stay off until their first use. The full Grants section is
// #2635's, not this sheet's.

struct ModeBEnableSheetModel: Equatable {
    struct Line: Equatable {
        let grant: Grant
        let text: String
        /// Held now (ExtensionGrantStore.isGranted).
        let on: Bool
    }

    let title: String
    let bundleID: String
    /// "Team <id>" for a Marketplace record, "Not from the Marketplace" for a side-load.
    let source: String
    /// Feeds and the passive terminal read.
    let reads: [Line]
    /// Actions, typing and the helper: set apart.
    let writes: [Line]

    init(record: ModeBRecord, grants: ExtensionGrantStore) {
        title = record.title
        bundleID = record.identity.appBundleID
        switch record.identity.route {
        case .marketplace: source = "Team \(record.identity.teamID ?? "unknown")"
        case .sideLoad: source = "Not from the Marketplace"
        }
        let lines = record.holder.requested.map {
            Line(grant: $0, text: Self.plain($0), on: grants.isGranted(record.holder, $0))
        }
        reads = lines.filter { !Self.isWrite($0.grant) }
        writes = lines.filter { Self.isWrite($0.grant) }
    }

    /// A write grant: it changes something (an action, typing into a session, running a helper).
    static func isWrite(_ g: Grant) -> Bool { g.kind == .action || g.kind == .system }

    /// One line of plain language per grant.
    static func plain(_ g: Grant) -> String {
        switch g {
        case .feedSessions: return "can see your sessions"
        case .feedQuestions: return "can read the questions your sessions ask"
        case .feedPRs: return "can see the pull requests of your sessions"
        case .feedFiles: return "can read the files your sessions mention"
        case .feedLedger: return "can read your ledger's questions"
        case .feedCCPool: return "can see the account pool's status"
        case .terminalRead: return "can watch your sessions' terminals"
        case .actAnswer: return "can answer questions for you"
        case .actSessionsStart: return "can start sessions"
        case .actSessionsStop: return "can stop sessions (no undo)"
        case .terminalWrite: return "can type into your sessions"
        case .systemHelper: return "can run its own helper program"
        }
    }

    /// Enable: the requested feeds in one click. Returns the grants turned on.
    @discardableResult
    static func enable(_ record: ModeBRecord, grants: ExtensionGrantStore) -> [Grant] {
        grants.grantFeeds(record.holder)
    }
}

struct ModeBEnableSheet: View {
    let model: ModeBEnableSheetModel
    let onEnable: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enable \(model.title)?").font(.headline)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.bundleID).font(.system(.caption, design: .monospaced))
                Text(model.source).font(.caption).foregroundStyle(.secondary)
            }
            if !model.reads.isEmpty {
                section("It asks to read", model.reads)
            }
            if !model.writes.isEmpty {
                Divider()
                section("It asks to act (each is confirmed once, at its first use)", model.writes)
            }
            if model.reads.isEmpty && model.writes.isEmpty {
                Text("It asks for no grants.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Enable", action: onEnable).keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380)
    }

    private func section(_ heading: String, _ lines: [ModeBEnableSheetModel.Line]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading).font(.subheadline.weight(.semibold))
            ForEach(lines, id: \.grant) { line in
                HStack(spacing: 6) {
                    Image(systemName: line.on ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(line.on ? Color.accentColor : Color.secondary)
                    Text(line.text)
                }
                .font(.callout)
            }
        }
    }
}
