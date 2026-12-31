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
        var id: String { Self.id(session, appID) }
        static func id(_ session: String, _ appID: String) -> String { "\(session) \(appID)" }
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
    /// nil: every one, those of `running` too. The answer is what the person has to know.
    private let takeBack: @MainActor (Kept?) async -> String?
    private let end: @MainActor (Running) -> Void
    /// nil: there is none.
    let icon: @MainActor (_ place: String?, _ bundleID: String?) async -> CGImage?

    init(read: @escaping @MainActor () async -> List, takeBack: @escaping @MainActor (Kept?) async -> String?,
         end: @escaping @MainActor (Running) -> Void, icon: @escaping @MainActor (String?, String?) async -> CGImage? = AppAskIcon.live) {
        (self.read, self.takeBack, self.end, self.icon) = (read, takeBack, end, icon)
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

    /// One app for one session. The rule tells whoever uses it now.
    func takeBack(_ leave: Running) {
        note = nil
        end(leave)
        stopped(session: leave.session, apps: [leave.appID])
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
    static let allOfThem = "Take Back All also takes back what is allowed until a session ends."

    var body: some View {
        VStack(alignment: .leading, spacing: sz(16)) {
            NeonSection("Always Allowed Apps") { kept }
            if !leaves.running.isEmpty {
                NeonSection("Allowed Until a Session Ends") {
                    ForEach(leaves.running) { leave in
                        if leave.id != leaves.running.first?.id { NeonDivider() }
                        row(leave.app, Self.words(leave), { await leaves.icon(leave.place, nil) }) {
                            Button("Take Back") { leaves.takeBack(leave) }
                                .buttonStyle(.neon)
                                .accessibilityLabel("Take Back \(AppAskWords.name(leave.app)) from session “\(leave.sessionName)”")
                        }
                    }
                }
            }
            if mayTakeAll {
                HStack(spacing: sz(12)) {
                    if !leaves.running.isEmpty { sentence(Self.allOfThem) }
                    Spacer(minLength: 0)
                    Button("Take Back All") { Task { await leaves.takeBack(nil) } }.buttonStyle(.neonDestructive)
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
                row(app.app, Self.words(app), { await leaves.icon(nil, app.bundleID) }) {
                    Button("Take Back") { Task { await leaves.takeBack(app) } }
                        .buttonStyle(.neon)
                        .accessibilityLabel("Take Back \(AppAskWords.name(app.app))")
                }
            }
        case .unreadable(let why): sentence(why)
        }
        if let note = leaves.note { sentence(note) }
    }

    private var mayTakeAll: Bool {
        switch leaves.list {
        case nil, .off: false
        case .kept(let apps): !apps.isEmpty || !leaves.running.isEmpty
        case .unreadable: true
        }
    }

    private func sentence(_ text: String) -> some View {
        Text(text).font(Neon.font(12)).foregroundStyle(Neon.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ name: String, _ words: String, _ icon: @escaping @MainActor () async -> CGImage?, @ViewBuilder _ trailing: () -> some View) -> some View {
        HStack(spacing: sz(10)) {
            AppLeafIcon(fetch: icon)
                .frame(width: sz(28), height: sz(28))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: sz(2)) {
                Text(AppAskWords.name(name)).font(Neon.font(13, weight: .medium)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                Text(words).font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(2)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: sz(12))
            trailing()
        }
    }
}

/// The general picture until the app's own has come.
private struct AppLeafIcon: View {
    let fetch: @MainActor () async -> CGImage?
    @State private var icon: CGImage?

    var body: some View {
        Group { if let icon { Image(decorative: icon, scale: 1).resizable() } else { Image(systemName: "app.dashed").resizable() } }
            .task { icon = await fetch() }
    }
}
