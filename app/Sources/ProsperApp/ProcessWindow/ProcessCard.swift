import AppKit
import ProsperClipboard
import StatsCore
import SwiftUI

/// #3024: what the card says about one program, all of it from the table's last reading.
struct ProcessCardContent: Equatable {
    struct Parent: Equatable {
        let pid: Int32
        /// nil: it is not in the reading.
        let name: String?
        /// nil: no row of it is on the list now, so it cannot be selected.
        let row: ProcessIdentity?
        var text: String { name.map { "\($0) (\(pid))" } ?? String(pid) }
    }

    let id: ProcessIdentity
    let name: String
    /// As the system gives it, for Finder.
    let file: String?
    let user: String
    let parent: Parent?

    init(_ row: ProcessRow, in reading: [ProcessRow], shown: [FlatRow]) {
        id = row.id
        name = row.shownName
        file = row.path
        user = row.user.map { "\(ProcessText.shown($0)) (\(row.userID))" } ?? String(row.userID)
        guard row.parentPID != row.id.pid else {
            parent = nil
            return
        }
        // A younger process with the parent's number is another one.
        let above = reading.first {
            $0.id.pid == row.parentPID
                && ($0.id.startSeconds, $0.id.startMicroseconds) <= (row.id.startSeconds, row.id.startMicroseconds)
        }
        parent = Parent(pid: row.parentPID, name: above?.shownName,
                        row: above.flatMap { above in shown.contains { $0.id == above.id } ? above.id : nil })
    }

    var path: String { file.map(ProcessText.shown) ?? "Not known" }
    var started: String { id.started.formatted(date: .abbreviated, time: .standard) }
    var copied: String {
        ["Name: \(name)", "Path: \(path)", "User: \(user)", "PID: \(id.pid)", parent.map { "Parent: \($0.text)" }, "Started: \(started)"]
            .compactMap { $0 }.joined(separator: "\n")
    }

    /// The app's one pasteboard; a private one in tests.
    func copy() {
        Pasteboard.general.clearContents()
        Pasteboard.general.setString(copied, forType: .string)
    }
}

/// The card under the table, while it is open.
struct ProcessCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var actions: ProcessActions

    var body: some View {
        if actions.isCardOpen {
            Group {
                if let card = actions.card {
                    HStack(alignment: .top, spacing: sz(12)) {
                        details(card)
                        VStack(alignment: .trailing, spacing: sz(6)) {
                            ProcessButton(title: "Show in Finder", isOn: card.file != nil) { actions.showInFinder() }
                            ProcessButton(title: "Copy") { card.copy() }
                        }
                    }
                } else {
                    Text("Select one program to see its details.").font(Neon.font(12)).foregroundStyle(Neon.textSecondary)
                }
            }
            .padding(.horizontal, sz(12)).padding(.vertical, sz(8))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Neon.card)
            .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
        }
    }

    private func details(_ card: ProcessCardContent) -> some View {
        VStack(alignment: .leading, spacing: sz(3)) {
            Text(card.name).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                .lineLimit(1).truncationMode(.middle).help(card.name)
            line("Path") { value(card.path).truncationMode(.middle).help(card.path) }
            line("User") { value(card.user) }
            line("PID") { value(String(card.id.pid)) }
            if let parent = card.parent {
                line("Parent") {
                    if let row = parent.row {
                        Button { actions.pick?(row) } label: { value(parent.text).underline() }
                            .buttonStyle(.plain).help("Select the parent")
                            .accessibilityLabel("Select the parent, \(parent.text)")
                    } else {
                        value(parent.text)
                    }
                }
            }
            line("Started") { value(card.started) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func value(_ text: String) -> Text { Text(text).font(Neon.font(12)).foregroundStyle(Neon.textPrimary) }

    private func line(_ title: String, @ViewBuilder _ value: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
            Text(title).font(Neon.font(12)).foregroundStyle(Neon.textSecondary).frame(width: sz(54), alignment: .leading)
            value().lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}
