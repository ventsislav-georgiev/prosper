import ProsperDCH
import ProsperEngineKernel
import SwiftUI

// #3288: what X-ray and the header of a session of another Mac show from what the window already holds: its pull requests
// (its row's `meta`), the session a search group names, its home folder, its number of todos. No read of its own.

extension XrayTarget {
    /// The home folder of the Mac `folder` is on, read off its first parts; nil for a folder that names none.
    static func home(ofFolder folder: String) -> String? {
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
        guard !folder.unicodeScalars.contains(where: { hidden.contains($0.properties.generalCategory) }) else { return nil }
        let parts = folder.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts[0].isEmpty, !parts.contains("..") else { return nil }
        if parts[1] == "root" { return "/root" }
        guard parts.count >= 3, ["Users", "home"].contains(parts[1]), !["", ".", "Shared"].contains(parts[2]) else { return nil }
        return "/\(parts[1])/\(parts[2])"
    }
}

extension AgentWindowModel {
    /// The row of another Mac's session as its Mac lists it now, by host and name; nil for a session of this Mac too.
    func farNow(_ t: XrayTarget?) -> AgentSidebar.Remote? {
        t.flatMap { t in t.host.flatMap { farNow(AgentSessionKey(dir: "@" + $0, name: t.session)) } }
    }

    /// A search group of a session of `host`: that Mac's session to the side. False: not listed there now, nothing opens.
    func openFarGroup(_ g: XraySearch.Group, on host: String) -> Bool {
        guard let id = XraySearch.row(g, on: host, in: rows) else { return false }
        if case let .remote(h, name) = id, farNow(XrayTarget(host: h, name: name)) == nil { return false }
        openToTheSide(id)
        return true
    }
}

extension XraySearch {
    /// `row(_:in:)` among the rows of `host` alone. The list of another Mac says no session id, so a live one goes by its
    /// name; an id that is of an ended record there is that record's, never the live session that has its name now.
    static func row(_ g: Group, on host: String, in rows: [AgentSidebar.Row]) -> AgentSidebar.RowID? {
        if let id = g.sessionID, !id.isEmpty,
           let ended = rows.first(where: { $0.host == host && ($0.record?.agent?.sessionID == id || $0.record?.codex?.threadID == id) }) {
            return ended.id
        }
        return rows.first { $0.remote?.host == host && $0.remote?.name == g.session }?.id
    }
}

// MARK: Pull requests

extension XrayBottomPRs {
    /// The session is in its Mac's list no longer.
    static let gone = "Pull requests are not known: that Mac no longer lists this session."

    /// A session of another Mac: a local one's list from its row's `meta`. No Refresh: that one is this Mac's. A stale row's
    /// are what its Mac said last, so they are quiet.
    init(far r: AgentSidebar.Remote?, now: TimeInterval = Date().timeIntervalSince1970) {
        let s = r.map { r in
            var s = AgentRemoteActions.standIn(r)
            s.meta = r.meta
            return s
        }
        let local = XrayBottomPRs(s, now: now)
        (merged, status, refresh) = (local.merged, local.status, nil)
        unknownText = r == nil ? Self.gone : local.unknownText
        lines = r?.stale == true ? local.lines?.map(\.quieted) : local.lines
    }
}

extension XrayBottomLine {
    /// The sidebar's look of a stale row: its word, and no ink of now.
    var quieted: XrayBottomLine {
        var l = self
        (l.quiet, l.label) = (true, "Stale")
        return l
    }
}

/// The PRs tab of a session of another Mac, from the window's own list. The body runs at each publish of the window; the
/// list is Equatable, so one that leaves its lines alone evaluates no list body.
struct XrayFarPRs: View {
    @ObservedObject var model: AgentWindowModel
    let target: XrayTarget?
    /// The PRs tab's clock minute, as XrayBottomSession's.
    var minute = 0

    var body: some View { XrayBottomPRs(far: model.farNow(target)).equatable() }
}

/// The PRs tab's title of a session of another Mac: the number of the rows its list shows, as a local one's.
struct XrayFarPRsTitle<Content: View>: View {
    @ObservedObject var model: AgentWindowModel
    let target: XrayTarget?
    @ViewBuilder let content: (String, String, Bool) -> Content

    var body: some View {
        let _ = XrayBottomTitles.probe?(XrayBottomTab.prs.rawValue)
        let n = XrayBottomPRs(far: model.farNow(target)).lines?.count
        content(XrayBottomTitles.title(.prs, count: n), XrayBottomTitles.spoken(.prs, count: n), false)
    }
}

// MARK: The number of todos

/// The number of todos of each session of another Mac, as its X-ray read them last (the panel's read or the follow, which
/// run for their own sake). Told, never asked: nothing here starts a read. It publishes only when a number changes.
@MainActor
final class XrayFarTodos: ObservableObject {
    static let shared = XrayFarTodos()
    /// Off under XCTest, so no row's number is in another row's header; rows set it and restore it.
    static var on: @MainActor () -> Bool = { NSClassFromString("XCTestCase") == nil }

    struct Count: Equatable {
        let done: Int, total: Int
        var label: String { "Todos \(done)/\(total)" }

        /// A local chip's rules: no number for a list that is not whole, nor once every task is done.
        init?(_ t: XrayTasks?) {
            guard let t, t.final, t.schema == 1 else { return nil }
            let all = t.tasks.filter { $0.status != .dropped }
            (done, total) = (all.filter { $0.status == .done }.count, all.count)
            guard done < total else { return nil }
        }
    }

    /// The most sessions kept; the one told longest ago goes.
    static let limit = 32
    @Published private(set) var counts: [XrayTarget: Count] = [:]
    private var order: [XrayTarget] = []

    func took(_ t: XrayTarget, _ tasks: XrayTasks?) {
        guard t.host != nil, Self.on() else { return }
        put(t, Count(tasks))
    }

    private func put(_ t: XrayTarget, _ n: Count?) {
        order.removeAll { $0 == t }
        if n != nil { order.append(t) }
        if counts[t] != n { counts[t] = n }
        if order.count > Self.limit { counts[order.removeFirst()] = nil }
    }

    /// A list came: a session its Mac no longer lists loses its number, so a later one of that name starts without. A Mac
    /// that has not answered yet, or is stale, says nothing of its sessions.
    func listed(_ rows: [AgentSidebar.Remote], hosts: [AgentRemoteList.Host]) {
        guard !counts.isEmpty else { return }
        let speaks = Set(rows.map(\.host)).union(hosts.map(\.host)).subtracting(hosts.filter(\.stale).map(\.host))
        let there = Set(rows.compactMap { XrayTarget(host: $0.host, name: $0.name) })
        for t in order where speaks.contains(t.host ?? "") && !there.contains(t) { put(t, nil) }
    }

    /// What a header shows; nil: not read, or a stale session, whose number was of then.
    func shown(_ r: AgentSidebar.Remote) -> Count? {
        r.stale ? nil : XrayTarget(host: r.host, name: r.name).flatMap { counts[$0] }
    }
}

/// The button's face in a far header: a local chip's with a number, else the symbol alone.
struct AgentFarTodosFace: View {
    let count: XrayFarTodos.Count?

    var body: some View {
        if let count {
            HStack(spacing: sz(4)) {
                Image(systemName: "checklist")
                Text(verbatim: count.label)
            }
            .font(Neon.font(10.5, weight: .medium)).foregroundStyle(Neon.textSecondary)
            .padding(.horizontal, sz(7)).padding(.vertical, sz(2))
            .background(Capsule().fill(Neon.bgBottom.opacity(0.6)))
            .overlay(Capsule().stroke(Neon.stroke, lineWidth: 1))
            .contentShape(Capsule())
            .fixedSize()
        } else {
            Image(systemName: "checklist").font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
        }
    }
}

/// The room the button takes in the title line's hidden measure (the button itself holds an anchor and is drawn once).
struct AgentFarTodosRoom: View {
    @ObservedObject var todos = XrayFarTodos.shared
    let remote: AgentSidebar.Remote

    var body: some View {
        if let n = todos.shown(remote) { AgentFarTodosFace(count: n) } else { Color.clear.frame(width: sz(14), height: sz(18)) }
    }
}
