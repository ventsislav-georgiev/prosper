import AppKit
import SwiftUI

/// #3449: what Settings shows of the apps agents may use. It reads only while it is on screen, and keeps nothing itself.
@MainActor final class AppLeaves: ObservableObject {
    /// One Always Allow.
    struct Kept: Identifiable, Equatable {
        let bundleID: String, maker: String, app: String, since: Date
        var id: String { "\(maker) \(bundleID)" }
    }
    /// One app that one running session may use until it ends.
    struct Running: Identifiable, Equatable {
        /// `appID` tells two apps of one name apart, `session` two sessions of one name.
        let session: String, appID: String, app: String, place: String, maker: String?, sessionName: String
        var id: String { "\(session) \(appID)" }
    }
    enum List: Equatable {
        case off, kept([Kept])
        /// Why the list does not count. Take Back All may still help.
        case unreadable(String)
    }

    /// nil: not read yet.
    @Published private(set) var list: List?
    @Published private(set) var running: [Running] = []
    /// What the last Take Back came to, when it is not what was pressed.
    @Published private(set) var note: String?
    private(set) var isShown = false
    /// The read that counts: an older one that comes later does not.
    private var reads = 0

    private let read: @MainActor () async -> List
    /// nil: every one. The answer is what the person has to know.
    private let takeBack: @MainActor (Kept?) async -> String?
    let icon: @MainActor (_ place: String?, _ bundleID: String?) -> NSImage?

    init(read: @escaping @MainActor () async -> List, takeBack: @escaping @MainActor (Kept?) async -> String?,
         icon: @escaping @MainActor (String?, String?) -> NSImage? = AppLeaves.icon) {
        (self.read, self.takeBack, self.icon) = (read, takeBack, icon)
    }

    static func icon(_ place: String?, _ bundleID: String?) -> NSImage? {
        (place ?? bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path }).map { NSWorkspace.shared.icon(forFile: $0) }
    }

    func appeared() async {
        isShown = true
        await changed()
    }
    func disappeared() {
        (isShown, note) = (false, nil)
        reads += 1
    }

    /// Something of the kept ones may be different.
    func changed() async {
        guard isShown else { return }
        reads += 1
        let mine = reads, new = await read()
        if mine == reads { list = new }
    }

    /// nil: every one. A session that works with a kept app is told by the rule, and loses it with it.
    func takeBack(_ app: Kept?) async {
        note = nil
        let why = await takeBack(app)
        if isShown { note = why }
        await changed()
    }

    func allowed(_ leave: Running) {
        running.removeAll { $0.id == leave.id }
        running.append(leave)
    }
    /// Taken back, or the session is over.
    func stopped(session: String, apps: Set<String>) {
        running.removeAll { $0.session == session && apps.contains($0.appID) }
    }
}

/// #3449: the list for Settings. Nothing shows it yet: #3064 puts it there, together with the switch.
struct AppLeavesView: View {
    @ObservedObject var leaves: AppLeaves
    @ObservedObject private var theme = ThemeStore.shared

    static let empty = "No app is allowed. An agent asks you before it uses one."
    static let off = "Agents may not use apps, so nothing is allowed."

    var body: some View {
        VStack(alignment: .leading, spacing: sz(16)) {
            NeonSection("Always Allowed Apps") { kept }
            if !leaves.running.isEmpty {
                NeonSection("Allowed Until a Session Ends") {
                    ForEach(leaves.running) { leave in
                        if leave.id != leaves.running.first?.id { NeonDivider() }
                        row(leave.app, Self.words(leave), leaves.icon(leave.place, nil)) { EmptyView() }
                    }
                }
            }
        }
        .task { await leaves.appeared() }
        .onDisappear { leaves.disappeared() }
    }

    static func words(_ app: AppLeaves.Kept) -> String {
        "\(AppAskWords.maker(app.maker)) · since \(app.since.formatted(date: .abbreviated, time: .omitted))"
    }
    static func words(_ leave: AppLeaves.Running) -> String { "\(AppAskWords.maker(leave.maker)) · session “\(leave.sessionName)”" }

    @ViewBuilder private var kept: some View {
        switch leaves.list {
        case nil: EmptyView()
        case .off: sentence(Self.off)
        case .kept(let apps) where apps.isEmpty:
            if leaves.running.isEmpty { sentence(Self.empty) } else { sentence("No app is always allowed.") }
        case .kept(let apps):
            ForEach(apps) { app in
                if app.id != apps.first?.id { NeonDivider() }
                row(app.app, Self.words(app), leaves.icon(nil, app.bundleID)) {
                    Button("Take Back") { Task { await leaves.takeBack(app) } }
                        .buttonStyle(.neon)
                        .accessibilityLabel("Take Back \(app.app)")
                }
            }
            all
        case .unreadable(let why):
            sentence(why)
            all
        }
        if let note = leaves.note { sentence(note) }
    }

    private var all: some View {
        HStack {
            Spacer()
            Button("Take Back All") { Task { await leaves.takeBack(nil) } }.buttonStyle(.neonDestructive)
        }
    }

    private func sentence(_ text: String) -> some View {
        Text(text).font(Neon.font(12)).foregroundStyle(Neon.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ name: String, _ words: String, _ icon: NSImage?, @ViewBuilder _ trailing: () -> some View) -> some View {
        HStack(spacing: sz(10)) {
            Group { if let icon { Image(nsImage: icon).resizable() } else { Image(systemName: "app").resizable() } }
                .frame(width: sz(28), height: sz(28))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: sz(2)) {
                Text(name).font(Neon.font(13, weight: .medium)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                Text(words).font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(2)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: sz(12))
            trailing()
        }
    }
}
