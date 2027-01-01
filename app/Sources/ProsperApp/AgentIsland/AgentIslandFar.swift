import ProsperDCH
import ProsperEngineKernel
import SwiftUI

/// #3300: the sessions of other Macs in the island. They are never in the store's `sessions`: they stand beside them here,
/// so nothing that acts on, publishes or answers for `sessions` ever meets one.
struct AgentIslandFar: Equatable {
    /// As the list says them (AgentRemoteSessions).
    var rows: [AgentSidebar.Remote] = []
    /// What runs now said them: kept rows are drawn, and count for nothing.
    var counted = false

    /// The rows of a host that answers.
    var counting: [AgentSidebar.Remote] { counted ? rows.filter { !$0.stale } : [] }
    var summary: AgentIsland.Summary {
        var s = AgentIsland.Summary()
        s.add(self)
        return s
    }

    /// #3285: the same but for why each one waits.
    func sameButReasons(_ other: AgentIslandFar) -> Bool {
        func flat(_ r: AgentSidebar.Remote) -> AgentSidebar.Remote { var r = r; r.stateReason = nil; return r }
        return rows.count == other.rows.count && zip(rows, other.rows).allSatisfy { flat($0) == flat($1) }
    }

    /// The collapsed island draws the same for both.
    func looksLike(_ other: AgentIslandFar) -> Bool { rows.isEmpty == other.rows.isEmpty && summary == other.summary }
}

extension AgentIsland.Summary {
    /// A session whose state its host did not say is one of the total only.
    mutating func add(_ far: AgentIslandFar) {
        for r in far.counting {
            total += 1
            if let state = r.state { counts[state, default: 0] += 1 }
        }
    }
}

/// #3300: where the other Macs' rows stand in the island's tabs, by the sidebar's own rules (`AgentSidebar.placed`,
/// `nested`). The island has no Needs you and no Other machines, and makes no tab for a group this Mac does not have: all
/// of those rows stand under Sessions.
struct AgentIslandFarPlaces {
    var primary: [AgentSidebar.Remote] = []
    /// By the place in this Mac's groups.
    var here: [Int: [AgentSidebar.Remote]] = [:]
    /// The blocks under their agent, as in the sidebar.
    var children: [AgentSessionKey: [AgentSidebar.Remote]] = [:]

    init() {}

    init(_ rows: [AgentSidebar.Remote], groups: [SessionGroup], groupTabs: Bool, blocks: Bool) {
        guard !rows.isEmpty else { return }
        let pulled = blocks ? AgentSidebar.nested(rows) : (rest: rows, children: [:])
        let p = AgentSidebar.placed(pulled.rest, groups: groups, hosts: [], groupTabs: groupTabs, needsFirst: false)
        (primary, here, children) = (p.sessions + p.other + p.groups.flatMap(\.rows), p.here, pulled.children)
    }

    var isEmpty: Bool { primary.isEmpty && here.isEmpty }
    /// The rows of the group at `i`; nil: Sessions.
    func rows(_ i: Int?) -> [AgentSidebar.Remote] { i.map { here[$0] ?? [] } ?? primary }
    /// Those and the blocks drawn under them.
    func count(_ i: Int?) -> Int { rows(i).reduce(0) { $0 + 1 + (children[AgentSidebar.key($1)]?.count ?? 0) } }
}

extension AgentIsland.Split {
    /// The groups with a session, of this Mac or another, and their places.
    func shown(_ far: AgentIslandFarPlaces) -> [(at: Int, group: SessionGroup, sessions: [AgentSession])] {
        groups.enumerated().filter { !$1.sessions.isEmpty || far.here[$0] != nil }.map { ($0, $1.group, $1.sessions) }
    }
}

extension AgentIslandStore {
    /// The place of the shown group's tab; nil: Sessions.
    func shownAt(_ s: AgentIsland.Split) -> Int? { AgentIsland.shownGroup(s, tab: groupTab, far: farPlaces)?.at }

    /// What the list draws, in order: this Mac's rows and the others' by one sort, each Mac's blocks under their agent. A
    /// row here is what sorting and measuring need; AgentIslandFarRow makes the whole one.
    var drawnRows: [AgentSidebar.Row] {
        guard !historyTab else { return [] }
        let s = split, i = shownAt(s)
        return drawn(i.map { s.groups[$0].sessions } ?? s.primary, farPlaces.rows(i))
    }

    /// Every tab's rows, Sessions first, each with its group's id.
    var everyRow: [(row: AgentSidebar.Row, group: String?)] {
        let s = split
        return drawn(s.primary, farPlaces.rows(nil)).map { ($0, nil) }
            + s.groups.enumerated().flatMap { i, g in drawn(g.sessions, farPlaces.rows(i)).map { ($0, g.group.id) } }
    }

    private func drawn(_ here: [AgentSession], _ there: [AgentSidebar.Remote]) -> [AgentSidebar.Row] {
        let own = here.map { AgentSidebar.Row(id: .live($0.key), title: $0.title, state: $0.state, detail: "", age: "", prs: [], session: $0) }
        guard !there.isEmpty else { return own }
        let light = { (r: AgentSidebar.Remote) in
            AgentSidebar.Row(id: .remote(host: r.host, name: r.name), title: OutsideText.shown(r.title), state: r.state, detail: "", age: "", prs: [], remote: r)
        }
        let all = (own + there.map(light)).sorted { AgentSidebar.inOrder($0, $1, by: sort) }
        guard !farPlaces.children.isEmpty else { return all }
        return AgentSidebar.nesting([.init(title: "", rows: all)], farPlaces.children, row: light).flatMap(\.rows)
    }

    /// It waits for an answer now: a kept row or a quiet host's says nothing of now.
    func isBlocked(_ r: AgentSidebar.Row) -> Bool { r.state == .blocked && (r.remote == nil || far.counted) }

    /// Rows of other Macs stand among those a question reaches, which are this Mac's only: it says so.
    func hasFar(global: Bool) -> Bool { global ? !far.rows.isEmpty : !farPlaces.rows(shownAt(split)).isEmpty }
}

extension AgentSidebar.Row {
    /// The key of its session on whichever Mac; nil for a History row.
    var liveKey: AgentSessionKey? { session?.key ?? remote.map(AgentSidebar.key) }
}

// MARK: - The controller's side

/// #3300: asks the poller's tick (its queue) whether the main thread has anything to do for the other Macs' list.
final class AgentIslandFarTick: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var due: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

extension AgentIslandController: AgentRemoteSessionsReader {
    var awaitsRemoteRow: Bool { false }

    /// The island wants the list while it is on, its switch is on, the screen is lit and unlocked, and another Mac was ever
    /// listed here. Said on each change of one of the four; any of them gone, it stops at once.
    func followFar() {
        farOn = store != nil && EngineSettings.current.agentIslandOtherMacs
        if store != nil, !EngineSettings.current.agentIslandOtherMacListed, !remotes.remoteHosts.isEmpty || !remotes.remoteSessions.isEmpty {
            Preferences.agentIslandOtherMacListed = true
        }
        farWanted = farOn && !screen.hidden && EngineSettings.current.agentIslandOtherMacListed
        if farWanted { remotes.want(.island) } else { remotes.unwant(.island) }
        remoteSessionsRunChanged()
        refreshFarCards()   // #3285: a dark screen ends their reads
    }

    /// The poller's tick: `seedTick`, then for an older dch, whose calls are spaced by who asks, the ask again. A follow child
    /// lists by itself: no main thread work.
    func ticks() -> @Sendable ([String]) -> Void {
        let seed = seedTick(), far = farTick
        return { [weak self] listed in
            seed(listed)
            guard far.due else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.wantFarAgain() } }
        }
    }

    func wantFarAgain() { if farWanted { remotes.want(.island) } }

    // MARK: #3364: the group tabs

    /// Group tabs: as the person set it. Never set: on while another Mac's sessions are in groups.
    var groupTabsOn: Bool {
        let s = EngineSettings.current
        return s.agentIslandSidekickTabsStored ? s.agentIslandSidekickTabs : remotes.hasGroups
    }

    /// The tabs are on by another Mac's groups alone and dch here was given none: it names none of its own sessions' groups.
    private var groupsOnlyShown: Bool {
        !EngineSettings.current.agentIslandSidekickTabsStored && !dchHasGroups && groupTabsOn
    }

    /// Never set: dch's config gets this Mac's groups once the person puts a session into one here, not before. The names of
    /// the last write say so after a restart.
    var dchHasGroups: Bool { dchGroupsGiven || !EngineSettings.current.agentIslandDchGroupNames.isEmpty }

    /// Before a session goes into a group here: true when dch's config has yet to get the groups.
    func givesDchGroups(for group: String?) -> Bool {
        guard group != nil, groupsOnlyShown else { return false }
        dchGroupsGiven = true
        return true
    }

    /// While dch knows no groups, its sessions stand where their patterns put them, as they would with the switch on. One
    /// that was put into a group by hand keeps dch's word.
    func byPatterns(_ sessions: [AgentSession]) -> [AgentSession] {
        guard groupsOnlyShown else { return sessions }
        let bare = sessions.map { s in
            s.group != nil && (s.groupManual ?? "").isEmpty ? AgentIsland.placed(s, (nil, s.groupManual)) : s
        }
        var names: [AgentSessionKey: String] = [:]
        for g in AgentIsland.split(bare, groups: shownGroups).groups { for s in g.sessions { names[s.key] = g.group.name } }
        return sessions.map { s in
            guard s.group != nil, (s.groupManual ?? "").isEmpty else { return s }
            return AgentIsland.placed(s, (names[s.key] ?? "", s.groupManual))
        }
    }

    /// The other Macs' list came: the groups show or go, with nothing stored and no config written.
    private func farGroupsChanged() {
        guard let store, store.groupTabs != groupTabsOn else { return }
        store.groupTabs = groupTabsOn   // before the groups, whose publish the window reads it on
        placeByPatterns()
        store.sessionGroups = shownGroups
        refreshCards()
        layout()
    }

    /// #3491: "Sessions of other Macs" was turned off: the tabs that they alone turned on go at once.
    func dropFarGroups() {
        remotes.dropGroups()
        farGroupsChanged()
    }

    func remoteSessionsChanged(_ change: AgentRemoteList.Change) {
        if change == .content { farGroupsChanged() }
        if change == .content, !EngineSettings.current.agentIslandOtherMacListed { return followFar() }
        if change == .times, store?.expanded != true { return }   // an age: the collapsed island draws none
        takeFar()
    }

    func remoteSessionsRunChanged() {
        farTick.due = farWanted && remotes.remoteFollows != true
        takeFar()
    }

    /// The list as it is now, into the store, if the island draws it differently. Read anew at each opening and when the
    /// screen is back, so what was passed over meanwhile (a list emptied for a new window too) is never missed.
    func takeFar(laysOut: Bool = true) {
        guard let store, !screen.hidden else { return }
        var now = AgentIslandFar()
        if farOn, !remotes.remoteSessions.isEmpty {
            now.rows = remotes.remoteSessions.map { var r = $0; r.meta?.checked = nil; return r }   // nothing draws when it was read
            now.counted = remotes.speaks
        }
        guard now != store.far, store.expanded || !now.looksLike(store.far) else { return }
        let op = Perf.begin("island.far")
        defer { Perf.end("island.far", op) }
        // #3285: a reason is a tooltip: a redraw, no layout.
        let sized = now.counted != store.far.counted || !now.sameButReasons(store.far)
        store.far = now
        refreshFarCards()
        if laysOut, sized { layout() }
    }

    /// A click on a row of another Mac: the window, as a click on its notice opens it, whatever a click on a local row does.
    func jump(far r: AgentSidebar.Remote) {
        AgentRemoteOpen.open(host: r.host, name: r.name)
        setExpanded(false)
    }
}

// MARK: - The row

extension AgentIslandView {
    /// One row of another Mac and the one thing it does.
    struct FarDrawn {
        let row: AgentSidebar.Row
        let key: AgentSessionKey
        let open: () -> Void
        /// #3285: its question, how the last answer ended, why it waits (and is not answered here).
        var card: AgentIslandFarAnswers.Card? = nil
        var notice: String? = nil
        var why: [String] = []
        var answer: (AgentPrompt, AgentPromptOption) -> Void = { _, _ in }
        /// #3360: its failed read once more.
        var again: () -> Void = {}
    }

    enum Line: Identifiable {
        case here(Drawn), far(FarDrawn)
        var id: AgentSessionKey {
            switch self {
            case .here(let r): r.id
            case .far(let r): r.key
            }
        }
    }

    /// `drawn` and the other Macs' rows, as the list shows them.
    var lines: [Line] {
        let here = drawn
        guard !store.farPlaces.isEmpty else { return here.map(Line.here) }
        let own = Dictionary(here.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return store.drawnRows.compactMap { r in
            if let s = r.session { return own[s.key].map(Line.here) }
            return r.remote.map { x in
                let key = AgentSidebar.key(x)
                return .far(FarDrawn(row: r, key: key, open: { onFar(x) }, card: store.farCard(for: r), notice: store.farAnswers.words[key],
                                     why: store.farWhy(r), answer: { onFarAnswer(x, $0, $1) }, again: { onFarAgain(x) }))
            }
        }
    }

    static let farMenuID = "agentIsland.far"
    static let farMenu = [MenuLine(title: AgentIslandClick.sessions.label)]

    func farRow(_ r: FarDrawn, now: TimeInterval) -> some View {
        AgentIslandFarRow(light: r.row, now: now, show: store.details, focused: store.focusKey == r.key, notice: r.notice, why: r.why, action: r.open)
            .id(r.key)
            .stableContextMenu(Self.farMenuID, entries: Self.farMenu, run: { (i: Int) in if i == 0 { r.open() } },
                               items: { Self.menuLines($0, $1) })
    }
}

/// #3300: a session of another Mac, drawn as AgentIslandRow draws a local one, with its Mac's symbol at the end of line one.
/// All its text is outside text, shown by the sidebar's own row (OutsideText.shown). A stale one is quiet.
struct AgentIslandFarRow: View {
    let row: AgentSidebar.Row
    let show: AgentIslandRowDetails
    var focused = false
    /// #3285: in the tooltip and VoiceOver's words.
    let why: [String]
    let action: () -> Void
    @State private var hover = false
    @ObservedObject private var theme = ThemeStore.shared

    init(light: AgentSidebar.Row, now: TimeInterval, show: AgentIslandRowDetails, focused: Bool = false, notice: String? = nil, why: [String] = [],
         action: @escaping () -> Void) {
        var whole = Self.whole(light, now: now, show: show)
        if let notice { whole.detail = notice }   // #3285: in place of the state, as on a local row
        self.why = notice.map { [$0] + why } ?? why
        (row, self.show, self.focused, self.action) = (whole, show, focused, action)
    }

    static func whole(_ light: AgentSidebar.Row, now: TimeInterval, show: AgentIslandRowDetails) -> AgentSidebar.Row {
        guard let x = light.remote else { return light }
        let r = AgentSidebar.row(x, details: show, now: now)
        return light.block.map { AgentSidebar.child(r, ofFar: $0.agent) } ?? r
    }

    /// The island opens no page of another Mac's session: chips to read, with no link.
    static func chips(_ row: AgentSidebar.Row, show: AgentIslandRowDetails) -> (chips: [AgentIsland.PRChip], more: Int) {
        guard hasChipLine(row, show: show) else { return ([], 0) }
        let all = AgentIsland.prChips(row.remote?.meta, show: show)
        return (all.chips.map { .init(label: $0.label, title: $0.title, url: nil, fullName: $0.fullName) }, all.more)
    }

    static func hasChipLine(_ row: AgentSidebar.Row, show: AgentIslandRowDetails) -> Bool {
        row.block == nil && AgentIslandGeometry.hasChipLine(row.remote?.meta, show: show)
    }

    func side(lit: Bool) -> AgentSidebarRowView {
        AgentSidebarRowView(row: row, selected: lit, inks: AgentIslandRow.inks, show: show)
    }

    /// The sidebar's words for it, its Mac last.
    var words: String { ([side(lit: false).accessibilityWords] + why.filter { $0 != row.detail }).joined(separator: ", ") }
    /// The whole title and the folder, as the window's header says them.
    var help: String { row.remote.map { ([AgentFarHeader(row: row, remote: $0).help] + why).joined(separator: "\n") } ?? "" }

    var body: some View {
        let lit = hover || focused, side = side(lit: lit)
        let chipLine = Self.hasChipLine(row, show: show)
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: AgentIslandGeometry.glyphGap) {
                side.stateMark
                    .frame(width: AgentIslandGeometry.glyphWidth)
                    .modifier(AgentSidebarRowProbe(kind: "mark", title: row.title))
                VStack(alignment: .leading, spacing: sz(3)) {
                    ViewThatFits(in: .horizontal) {   // a local row's steps; the Mac's symbol is on each, its name on none
                        side.titleLine(badges: true, hostName: false)
                        side.titleLine(badges: true, effortOnly: true, hostName: false)
                        side.titleLine(badges: false, hostName: false)
                    }
                    ViewThatFits(in: .horizontal) {
                        side.detailLine([], open: row.prCount)
                        side.detailLine([])
                    }
                    if chipLine {
                        AgentIslandRow.prLine(Self.chips(row, show: show), selected: lit, quiet: side.stale)
                            .modifier(AgentSidebarRowProbe(kind: "chips", title: row.title))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, AgentIslandGeometry.rowLead + (row.block == nil ? 0 : sz(AgentSidebarRowView.blockIndent)))
            .padding(.trailing, AgentIslandGeometry.rowTrail)
            .frame(height: AgentIslandGeometry.height(of: row, show: show) - AgentIslandGeometry.rowGap)
            .coordinateSpace(.named(agentSidebarRowSpace))
            .background(NeonSelectedRowFill(selected: lit && AgentIslandInk.follows))
            .background(RoundedRectangle(cornerRadius: sz(9), style: .continuous).fill(AgentIslandRow.card(hover: lit)))
            .contentShape(Rectangle())
            .modifier(AgentSidebarRowProbe(kind: "card", title: row.title))
            .padding(.vertical, AgentIslandGeometry.rowGap / 2)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(Text(verbatim: help))
        .accessibilityLabel(Text(verbatim: words))
    }
}

extension AgentIslandGeometry {
    /// A drawn row's height, of this Mac or another.
    static func height(of r: AgentSidebar.Row, show d: AgentIslandRowDetails) -> CGFloat {
        if let s = r.session { return height(of: s, show: d) }
        return AgentIslandFarRow.hasChipLine(r, show: d) ? prRowHeight : rowHeight
    }
}
