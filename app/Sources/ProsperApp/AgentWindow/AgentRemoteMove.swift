import Foundation
import ProsperDCH
import ProsperEngineKernel

// #3290: Restart's words and Move to group (menu and drag) of a session of another Mac.

extension AgentRemoteActions {
    /// The first dch here that sends `--restart` and `--group-set` with --host (README "Exit codes": 1.307.0).
    nonisolated static let manageMinimum = [1, 307, 0]
    /// After dch's ok a list that still says the old place wins once this has passed: a list asked before the answer has come
    /// by then (dch asks each host every 2 s, AgentRemoteSessions.remoteIdleMax is 10 s).
    nonisolated static let moveSettle: TimeInterval = 10

    /// Where a session stands by its Mac's word: its group, and the one set by hand.
    struct Place: Equatable {
        let group: Remote.InGroup, manual: Remote.InGroup
        init(group: Remote.InGroup, manual: Remote.InGroup) { (self.group, self.manual) = (group, manual) }
        init(_ r: Remote) { self.init(group: r.group, manual: r.manual) }
        /// `name`: as its Mac spells it. nil, Automatic: Sessions, since that Mac alone knows its patterns; its list says more.
        init(moved name: String?) {
            let to = name.map(Remote.InGroup.named) ?? .ungrouped
            self.init(group: to, manual: to)
        }
    }

    /// A move shown before the list says it (the island's MovedGroup).
    struct Moved: Equatable {
        let to: Place
        /// What a list from before it may still say.
        let was: [Place]
        /// Set by dch's ok: from then on a list that still says `was` is the newer word.
        var until: TimeInterval? = nil
    }

    // MARK: Words

    /// No answer, a lost link, a cut by the other end: it may have run all the same (README "Exit codes", 7, 2 and 128+N).
    nonisolated static func unanswered(_ r: DchActionResult) -> Bool {
        r.stopped || r.status == 7 || r.status >= 128 || r.text.contains { $0.contains("stopped by the host (") }
    }

    /// Why the other Mac did not take `flag`; nil: it did, or another reason. An older Prosper answers there too.
    nonisolated static func untaken(_ r: DchActionResult, _ flag: String, host: String) -> String? {
        guard r.status != 0 else { return nil }
        let h = AgentSidebar.shortHost(host)
        if r.text.contains(where: { $0.contains("--allow-create") }) { return "\(h) does not allow it: run dch serve --allow-create there" }
        if r.status == 6 || r.text.contains(where: { $0.hasSuffix("\(flag) is not allowed") }) { return "\(h) needs a newer Prosper or dch" }
        return nil
    }

    /// The end of a Restart: the local words, but for what only a call to another Mac can meet.
    nonisolated static func restartText(_ r: DchActionResult, name: String, host: String) -> String {
        if AgentIsland.killedHere(r, name) { return AgentIsland.killedText }
        if let why = untaken(r, "--restart", host: host) { return "Restart not run: " + why }
        var cut = r
        cut.stopped = true   // lastResult then leaves out a master pass that went well: the agent's part is not known
        if unanswered(r), AgentIsland.lastResult(cut, name, .restart) == nil {
            return "Restart: no answer from \(AgentSidebar.shortHost(host)), it may have run"
        }
        return AgentIsland.rowText(r, name: name, .restart)
    }

    nonisolated static let renameUnknownPrefix = "Rename: no answer from "

    /// #3360: nil: renamed; else why not, or that it is not known.
    nonisolated static func renameFailure(_ r: DchActionResult, name: String, host: String) -> String? {
        r.status != 0 && unanswered(r) || r.stopped ? renameUnknownPrefix + "\(AgentSidebar.shortHost(host)), it may have been renamed"
            : AgentIsland.renameFailure(r, name: name)
    }

    /// A word of `renameFailure`: it goes with the next rename that worked.
    nonisolated static func isRenameWord(_ t: String) -> Bool { t.hasPrefix("Couldn't rename ") || t.hasPrefix(renameUnknownPrefix) }

    nonisolated static let moveUnknownPrefix = "Move to group: no answer from "

    /// nil: moved; else why not, or that it is not known.
    nonisolated static func moveFailure(_ r: DchActionResult, host: String) -> String? {
        let last = r.json.last { $0.isFinal }
        if last?.result == "ok", r.status == 0 || unanswered(r) { return nil }
        if last == nil {
            if let why = untaken(r, "--group-set", host: host) { return AgentIsland.groupSetFailedPrefix + why }
            if unanswered(r) { return moveUnknownPrefix + "\(AgentSidebar.shortHost(host)), it may have moved" }
            if let line = r.dchLine { return AgentIsland.groupSetFailedPrefix + String(line.prefix(120)) }
        }
        return AgentIsland.groupSetFailure(r)
    }

    /// A word of `moveFailure`: it goes with the next move that worked.
    nonisolated static func isMoveWord(_ t: String) -> Bool { AgentIsland.isGroupSetFailure(t) || t.hasPrefix(moveUnknownPrefix) }

    // MARK: The menu

    /// Why no move of `r` can be sent; nil: it can.
    static func moveOff(_ r: Remote, store: AgentIslandStore) -> String? {
        r.name.contains(":") ? colonReason : store.shim != nil ? AgentIsland.shimRefusal
            : DchCommand.gate(store.controlDch, masters: [], minimum: manageMinimum).refusal
    }

    /// "Move to group" with the groups of its own Mac, the one it stands in checked. Automatic only while a group is set by
    /// hand; chosen again, that group is Automatic too, as here. `newGroup`: #3344: New group…, made there. Empty: its Mac says
    /// no groups, or a dch shim.
    static func moveMenu(_ r: Remote, groups: [AgentRemoteList.Group]?, store: AgentIslandStore,
                         newGroup: AgentSidebarMenuEntry? = nil) -> [AgentSidebarMenuEntry] {
        guard store.shim == nil, r.group != .notSaid, let groups, AgentIsland.passable(r.name) else { return [] }
        if let why = moveOff(r, store: store) {
            return [.item(AgentIsland.label(AgentIsland.moveToGroupLabel, needs: why), enabled: false, checked: nil, verb: .moveToGroup(nil))]
        }
        let byHand = r.byHand
        var items: [AgentSidebarMenuEntry] = groups.map { g in
            let ok = AgentIsland.passable(g.name), on = r.isIn(g.key)
            return .item(ok ? g.title : "\(g.title) (\(AgentIsland.dashNameText))", enabled: ok, checked: on,
                         verb: .moveToGroup(on && byHand ? nil : g.name))
        }
        if byHand {
            if !items.isEmpty { items.append(.divider) }
            items.append(.item(AgentIsland.automaticGroupLabel, enabled: true, checked: false, verb: .moveToGroup(nil)))
        }
        if let newGroup {
            if !items.isEmpty, !byHand { items.append(.divider) }
            items.append(newGroup)
        }
        return items.isEmpty ? [] : [.submenu(AgentIsland.moveToGroupLabel, enabled: true, items)]
    }
}

extension AgentSidebar.Remote {
    /// A group was set for it by hand, by its Mac's word.
    var byHand: Bool { if case .named = manual { true } else { false } }

    /// It stands in the group of this `SessionGroup.nameKey`.
    func isIn(_ key: String) -> Bool {
        if case let .named(name) = group { SessionGroup.nameKey(name) == key } else { false }
    }
}

extension AgentWindowModel {
    /// The groups `host` says it has; nil: it has not said.
    func groupsThere(_ host: String) -> [AgentRemoteList.Group]? { remoteHosts.first { $0.host == host }?.groups }

    func farMoveMenu(_ row: AgentSidebar.Row) -> [AgentSidebarMenuEntry] {
        guard let store, let r = row.remote, row.block == nil else { return [] }   // #2811: a block's place comes from its agent
        return AgentRemoteActions.moveMenu(r, groups: groupsThere(r.host), store: store, newGroup: farNewGroupItem(r.host, store))
    }

    /// #3344: New group… for another Mac: the local item, off with its reason; none while dch here is too old for it.
    private func farNewGroupItem(_ host: String, _ store: AgentIslandStore) -> AgentSidebarMenuEntry? {
        guard DchCommand.gate(store.controlDch, masters: [], minimum: AgentRemoteStart.groupMinimum).isOK else { return nil }
        if (groupsThere(host)?.count ?? 0) >= SessionGroup.maxCount {
            return .item(AgentIsland.groupsFullText, enabled: false, checked: nil, verb: .newGroup)
        }
        let off = farGroupOff(host, macName(host))
        return .item(off == nil ? AgentIsland.newGroupLabel : AgentIsland.label("New group", needs: off), enabled: off == nil, checked: nil, verb: .newGroup)
    }

    /// Its Move to group item. A refusal is its row's, or the line under the list once the row is gone.
    func runMove(_ v: AgentSidebarVerb, far r: AgentSidebar.Remote) {
        if v == .newGroup { newGroup = NewGroupAsk(far: r); return }   // #3344
        guard case let .moveToGroup(group) = v, let why = moveFar(group, r) else { return }
        let id = Self.liveRow(AgentSidebar.key(r))
        if row(id) == nil { sayOnDirLine(why) } else { refusal = AgentWindowRefusal(id: id, text: why) }
    }

    /// `--group-set` on its own Mac, everything checked anew; `group` nil: --auto. nil: it started, or there is nothing set by
    /// hand to clear any more; else why not. `then`: the started move's end.
    func moveFar(_ group: String?, _ r: AgentSidebar.Remote, then: AgentRemoteActions.Ended? = nil) -> String? {
        let key = AgentSidebar.key(r)
        guard let store, let now = farNow(key) else { return AgentRemoteActions.goneText(key) }
        if let why = AgentRemoteActions.moveOff(now, store: store) { return "Not run: " + why }
        var name: String?
        if let group {   // that Mac's own spelling
            guard let g = groupsThere(now.host)?.first(where: { $0.key == SessionGroup.nameKey(group) }) else { return AgentIsland.noGroupText }
            name = g.name
        } else if !now.byHand {
            return nil
        }
        guard AgentSidebar.remoteOK(now.host), AgentSidebar.remoteOK(now.name), let dch = store.controlDch?.path,
              let args = AgentIsland.groupSetArgs(now.name, name) else { return "Not run: " + AgentWindowControls.unavailable }
        return farActions.run(.move, now, dch: dch, args: args, says: nil, to: AgentRemoteActions.Place(moved: name), then: then) ? nil : AgentIsland.groupSetBusyText
    }

    // MARK: The drag

    /// What a drop of a session of another Mac asks for: a group as its Mac spells it; nil, Automatic.
    struct FarDrop: Equatable { let remote: AgentSidebar.Remote, group: String? }

    /// The drop of `token` on sidebar section `section`, by the local rules (groupDrop); nil: it takes none. Only a group its own
    /// Mac has, by name whatever the case, whether the section is of this Mac's group or of one only others have.
    func farDrop(_ token: String, onto section: String) -> FarDrop? {
        guard !closed, let store, Self.isRemoteToken(token), let row = rows.first(where: { Self.dragToken($0.id) == token }),
              let r = row.remote.flatMap({ farNow(AgentSidebar.key($0)) }), !farMoveMenu(row).isEmpty,
              AgentRemoteActions.moveOff(r, store: store) == nil,
              let target = sections.first(where: { $0.id == section }), Self.farDropTarget(target) != nil else { return nil }
        if target.id == "Sessions" { return r.byHand ? FarDrop(remote: r, group: nil) : nil }
        guard let g = groupsThere(r.host)?.first(where: {
            AgentSidebar.isFarGroup(target.id) ? AgentSidebar.farGroupFold($0.name) == target.id : $0.key == SessionGroup.nameKey(target.title)
        }), AgentIsland.passable(g.name), !r.isIn(g.key) else { return nil }
        return FarDrop(remote: r, group: g.name)
    }

    /// `groupDropTarget`, and the sections of groups only other Macs have: those take their own sessions alone.
    static func farDropTarget(_ section: AgentSidebar.Section) -> String? {
        AgentSidebar.isFarGroup(section.id) ? section.id : groupDropTarget(section)
    }

    /// The drag in flight may drop on `section`. A session of this Mac: as before, and never on another Mac's group.
    func groupTakes(_ section: String) -> Bool {
        guard let token = dragHints.token, Self.isRemoteToken(token) else { return !AgentSidebar.isFarGroup(section) }
        return farDrop(token, onto: section) != nil
    }

    /// The sections that take the drag of `token`; nil: a session of this Mac, asked the old way.
    func farTakers(_ token: String) -> Set<String>? {
        Self.isRemoteToken(token) ? Set(sections.map(\.id).filter { farDrop(token, onto: $0) != nil }) : nil
    }

    /// groupDrop for a session of another Mac: looked up anew here. False: nothing moves and nothing is said.
    func farGroupDrop(_ token: String, onto section: String) -> Bool {
        guard let d = farDrop(token, onto: section) else { return false }
        runMove(.moveToGroup(d.group), far: d.remote)
        return true
    }
}
