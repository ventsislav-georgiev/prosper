import Foundation
import ProsperDCH
import ProsperEngineKernel

// #3344: rename, pattern, colour, delete and add of a group of another Mac: `dch --host H --group-rename …` and
// `--group-edit …` (#3311 answers there), shown at once and taken back when that Mac refuses. No group name, pattern or
// host of it is ever logged.

extension DchGroupEdit {
    /// The words that `init?(_:)` reads, each its own argument.
    var argv: [String] {
        switch self {
        case .rename(let old, let new): ["--group-rename", old, new, "--json"]
        case .add(let n): ["--group-edit", n, "--add", "--json"]
        case .pattern(let n, let p): ["--group-edit", n, "--pattern", p, "--json"]
        case .color(let n, let c): ["--group-edit", n, "--color", c, "--json"]
        case .delete(let n): ["--group-edit", n, "--delete", "--json"]
        }
    }

    /// Every name it is about.
    var names: [String] { if case .rename(let old, let new) = self { [old, new] } else { [group] } }

    /// The group as its Mac names it before the edit.
    var group: String {
        switch self {
        case .rename(let n, _), .add(let n), .pattern(let n, _), .color(let n, _), .delete(let n): n
        }
    }
}

/// What the other Mac made of an edit; `why` in words, for after "… was not renamed: ".
enum AgentRemoteGroupEnd: Equatable, Sendable {
    case done
    case refused(reason: String, why: String)
    /// No word of it came: it may have been done all the same.
    case unknown

    init(_ r: AgentRemoteStart.Ran, _ edit: DchGroupEdit, mac: String) {
        // Its one line; a rename's has no "edit" (docs/protocol/remote-frames.md, "A group of this Mac").
        let line = r.out.split(separator: 0x0a).compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
            .last { edit.kind == "rename" ? $0["old"] is String && $0["result"] is String : $0["edit"] as? String == edit.kind }
        let reason = line?["reason"] as? String ?? ""
        if line?["result"] as? String == "ok" || !r.signalled && r.status == 0 { self = .done; return }
        let words: String? = switch reason {
        case "exists": "\(mac) has a group with this name"
        case "full": "\(mac) has all \(SessionGroup.maxCount) groups in use"
        case "bad_name": "\(mac) does not take this name"
        case "bad_pattern": "\(mac) does not take this pattern"
        case "bad_color": "\(mac) does not take this colour"
        case "no_group": "\(mac) no longer has this group"
        default: nil
        }
        if let words { self = .refused(reason: reason, why: words); return }
        if r.signalled || r.status == 7 || r.status >= 128 { self = .unknown; return }
        let why = if r.status == 6 { "update Prosper on \(mac)" }
            else if r.err.contains(DchCtl.createOff) { "sessions may not be started on \(mac)" }
            else if r.status == 4 { "\(mac) refused it" }
            else if r.status < 0 { "dch did not start on this Mac" }
            else { "\(mac) could not save it" }
        self = .refused(reason: reason, why: why)
    }
}

/// The edits sent and not yet in the other Macs' lists. One set per window model.
@MainActor
final class AgentRemoteGroups {
    typealias Group = AgentRemoteList.Group
    typealias Host = AgentRemoteList.Host
    typealias Remote = AgentSidebar.Remote

    /// Runs dch off main; `done` comes from another thread, once. The caller of #3293's group (AgentRemoteStart.call, none
    /// under XCTest) with its limit.
    var call: (_ dch: String, _ args: [String], _ done: @escaping @Sendable (AgentRemoteStart.Ran) -> Void) -> Void = { dch, args, done in
        DispatchQueue.global(qos: .userInitiated).async { done(AgentRemoteStart.IO().call(dch, args, nil, { _ in })) }
    }
    /// Seconds that only grow (tests set it).
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// An edit as it is shown over the list.
    private struct Change {
        let turn: Int, host: String, edit: DchGroupEdit
        /// The group as the list had it; nil: a new one, or one only its rows name.
        let was: Group?
        /// Set by that Mac's ok: from then on a list that still says `was` is the newer word.
        var until: TimeInterval?
        var key: String { SessionGroup.nameKey(edit.group) }
    }
    private var changes: [Change] = [] { didSet { if !(changes.isEmpty && oldValue.isEmpty) { version += 1 } } }
    /// The edits not answered yet, by turn: the host and the names it is about.
    private var running: [Int: (host: String, keys: Set<String>)] = [:]
    private var turn = 0
    /// Counts what changes in what is shown (the sidebar's build reads it).
    private(set) var version = 0
    /// The line the last failure left under the list, and the group (its nameKey) of which Mac it is about.
    var said: (text: String, host: String, key: String)?

    func busy(_ host: String, _ name: String) -> Bool {
        running.values.contains { $0.host == host && $0.keys.contains(SessionGroup.nameKey(name)) }
    }
    func busy(_ host: String, _ edit: DchGroupEdit) -> Bool { edit.names.contains { busy(host, $0) } }

    /// One edit of a group at a time: ask `busy` first. `ended` comes on main, not after `close`.
    func run(_ edit: DchGroupEdit, host: String, was: Group?, mac: String, dch: String,
             ended: @escaping @MainActor @Sendable (AgentRemoteGroupEnd) -> Void) {
        turn += 1
        let mine = turn
        running[mine] = (host, Set(edit.names.map(SessionGroup.nameKey)))
        changes.append(Change(turn: mine, host: host, edit: edit, was: was))
        call(dch, AgentRemoteStart.groupArgs(host, edit)) { [weak self] r in
            let end = AgentRemoteGroupEnd(r, edit, mac: mac)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.running.removeValue(forKey: mine) != nil else { return }
                    if end == .done {
                        if let i = self.changes.firstIndex(where: { $0.turn == mine }) {
                            self.changes[i].until = self.clock() + AgentRemoteActions.moveSettle
                        }
                    } else {
                        self.changes.removeAll { $0.turn == mine }
                    }
                    ended(end)
                }
            }
        }
    }

    /// The window closed: every answer still to come changes nothing.
    func close() { running = [:] }

    // MARK: Over the list

    /// `groups` with `c` in it; nil: the list says something else of that group by now, or has the edit, and wins.
    private static func over(_ groups: [Group]?, _ c: Change, named: Bool) -> [Group]?? {
        let at = groups?.firstIndex { g in c.was?.id.map { $0 == g.id } ?? (g.key == c.key) }
        if case .add(let name) = c.edit {
            guard let groups, at == nil else { return .none }
            return groups + [Group(id: nil, name: name.trimmingCharacters(in: .whitespaces), color: nil, pattern: "")]
        }
        guard let at, var out = groups else { return named ? .some(groups) : .none }   // its rows alone still name it
        guard out[at] == c.was else { return .none }
        let g = out[at]
        switch c.edit {
        case .add: break   // above
        case .rename(_, let new): out[at] = Group(id: g.id, name: new.trimmingCharacters(in: .whitespaces), color: g.color, pattern: g.pattern)
        case .pattern(_, let p): out[at] = Group(id: g.id, name: g.name, color: g.color, pattern: p)
        case .color(_, let hex): out[at] = Group(id: g.id, name: g.name, color: SessionGroup.validColor(hex), pattern: g.pattern)
        case .delete: out.remove(at: at)
        }
        return .some(out)
    }

    private static func names(_ rows: [Remote], _ c: Change) -> Bool { rows.contains { $0.host == c.host && $0.isIn(c.key) } }

    /// A list came, or time went on: an edit it has, or that it knows better than, is no longer shown over it.
    func took(_ hosts: [Host], _ rows: [Remote]) {
        guard !changes.isEmpty else { return }
        let t = clock()
        var groups: [String: [Group]?] = [:], left: [Change] = []
        for c in changes {
            if let until = c.until, t >= until { continue }
            guard let host = hosts.first(where: { $0.host == c.host }) else { continue }
            guard let next = Self.over(groups[c.host] ?? host.groups, c, named: Self.names(rows, c)) else { continue }
            groups[c.host] = .some(next)
            left.append(c)
        }
        if left.count != changes.count { changes = left }
    }

    func shown(_ hosts: [Host]) -> [Host] {
        changes.isEmpty ? hosts : hosts.map { h in
            var groups = h.groups
            for c in changes where c.host == h.host { if let next = Self.over(groups, c, named: true) { groups = next } }
            return Host(host: h.host, stale: h.stale, groups: groups, addr: h.addr)
        }
    }

    /// The rows under the name their group has now; those of a deleted one in none, until their Mac says where they went.
    func shown(_ rows: [Remote]) -> [Remote] {
        guard !changes.isEmpty else { return rows }
        return rows.map { r in
            var r = r
            for c in changes where c.host == r.host {
                func now(_ g: Remote.InGroup) -> Remote.InGroup {
                    guard case .named(let name) = g, SessionGroup.nameKey(name) == c.key else { return g }
                    switch c.edit {
                    case .rename(_, let new): return .named(new.trimmingCharacters(in: .whitespaces))
                    case .delete: return .ungrouped
                    case .add, .pattern, .color: return g
                    }
                }
                (r.group, r.manual) = (now(r.group), now(r.manual))
            }
            return r
        }
    }

    // MARK: Words

    static func staleText(_ mac: String) -> String { "\(mac) does not answer now" }
    static func goneText(_ name: String, _ mac: String) -> String { "\(name) is no longer on \(mac)" }
    static func busyText(_ name: String, _ mac: String) -> String { "Another change of \(name) on \(mac) is still running" }
    static let patternText = "A pattern is at most \(DchGroupEdit.maxPatternBytes) bytes, without control characters"
    static let nameText = "A name can't have control or text-direction characters"
    static let longText = "The name is too long to send to another Mac"
    static let unknownPattern = "Pattern not known"

    /// The line for an edit that was not done, or may not have been; nil: done. `name`: the group's, as shown.
    static func line(_ end: AgentRemoteGroupEnd, _ edit: DchGroupEdit, name: String, mac: String) -> String? {
        let (not, may) = switch edit {
        case .rename: ("\(name) was not renamed", "\(name) may be renamed")
        case .add: ("\(name) was not made", "\(name) may be there")
        case .pattern: ("The pattern of \(name) was not changed", "the pattern of \(name) may be changed")
        case .color: ("The colour of \(name) was not changed", "the colour of \(name) may be changed")
        case .delete: ("\(name) was not deleted", "\(name) may be deleted")
        }
        return switch end {
        case .done: nil
        case .refused(_, let why): "\(not): \(why)"
        case .unknown: "\(mac) did not answer: \(may) all the same"
        }
    }

    /// Why `name` is not sent, by the local rules and dch's; `taken`: the groups of that Mac it must not be one of.
    static func nameRefusal(_ name: String, taken: [SessionGroup]) -> String? {
        AgentWindowControls.newGroupRefusal(name, stored: taken) ?? (!DchGroupEdit.nameOK(name) ? nameText : fits(name) ? nil : longText)
    }

    /// #3379: Process hands an argument on decomposed ("й" is then two characters), and dch counts those bytes: both forms fit
    /// (as RemoteFiles).
    static func fits(_ name: String) -> Bool {
        max(name.utf8.count, name.decomposedStringWithCanonicalMapping.utf8.count) <= SessionGroup.maxNameBytes
    }

    static func deleteQuestion(_ name: String, mac: String) -> String {
        "Delete \(name) on \(mac)? Its sessions stay: \(mac) puts them in another group by pattern, or in Sessions."
    }

    // MARK: The menu

    /// The "…" of a group's header that only other Macs have, and the Macs that have it, as shown.
    struct Menu: Equatable {
        let entries: [AgentSidebarMenuEntry], macs: [String]
        var place: String { macs.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))) }
        func label(_ title: String) -> String { "\(title) on \(place) actions" }
        func help(_ title: String) -> String { "Change \(title) on \(place)" }
    }

    /// The local entries for one Mac's group; `off`: why none of them can run now, said once above them.
    static func entries(_ local: [AgentSidebarMenuEntry], host: String, off: String?) -> [AgentSidebarMenuEntry] {
        func far(_ e: AgentSidebarMenuEntry) -> AgentSidebarMenuEntry {
            switch e {
            case let .item(t, on, checked, verb): .item(t, enabled: on && off == nil, checked: checked, verb: .far(host, verb))
            case let .submenu(t, on, items): .submenu(t, enabled: on && off == nil, items.map(far))
            case .divider, .note: e
            }
        }
        return (off.map { [.note($0)] } ?? []) + local.map(far)
    }
}

extension AgentWindowModel {
    /// A group of another Mac: where it is, how that Mac spells it, and what it said of it.
    struct FarGroup: Equatable {
        let host: String, mac: String, name: String
        /// As its Mac lists it; nil: only its rows name it.
        let listed: AgentRemoteList.Group?
        var title: String { OutsideText.shown(name).trimmingCharacters(in: .whitespaces) }
        /// The same group, whatever its Mac says of it by now.
        func same(_ o: FarGroup) -> Bool { host == o.host && (listed?.id.map { $0 == o.listed?.id } ?? (SessionGroup.nameKey(name) == SessionGroup.nameKey(o.name))) }
    }

    /// The Mac's name as its badge has it.
    func macName(_ host: String) -> String {
        AgentSidebar.hostNames(Set(remoteHosts.map(\.host) + remoteSessions.map(\.host)).union([host]))[host] ?? AgentSidebar.shortHost(host)
    }

    /// The groups of other Macs behind the header `section`, one per Mac, by the Mac's name.
    func farGroups(_ section: AgentSidebar.Section) -> [FarGroup] {
        guard AgentSidebar.isFarGroup(section.id) else { return [] }
        var found: [String: FarGroup] = [:]
        for h in remoteHosts {
            guard let g = h.groups?.first(where: { AgentSidebar.farGroupFold($0.name) == section.id }) else { continue }
            found[h.host] = FarGroup(host: h.host, mac: macName(h.host), name: g.name, listed: g)
        }
        for r in section.rows.compactMap(\.remote) where found[r.host] == nil {
            guard case .named(let name) = r.group, AgentSidebar.farGroupFold(name) == section.id else { continue }
            found[r.host] = FarGroup(host: r.host, mac: macName(r.host), name: name, listed: nil)
        }
        return found.values.sorted { ($0.mac, $0.host) < ($1.mac, $1.host) }
    }

    /// `g` as its Mac has it now, by its id, else its name; nil: gone, or nobody asks for the list. #3379: a listed group needs no
    /// row in the sidebar.
    func farGroupNow(_ g: FarGroup) -> FarGroup? { closed ? nil : listedNow(g) ?? sections.flatMap(farGroups).first(where: g.same) }

    /// The same by its Mac's own list alone.
    private func listedNow(_ g: FarGroup) -> FarGroup? {
        groupsThere(g.host)?.lazy.map { FarGroup(host: g.host, mac: self.macName(g.host), name: $0.name, listed: $0) }.first(where: g.same)
    }

    /// Why nothing can be sent for `g`; nil: it can. Whether its Prosper knows the verbs is asked by the use itself (exit 6).
    func farGroupOff(_ host: String, _ mac: String, name: String? = nil) -> String? {
        guard let store else { return AgentWindowControls.unavailable }
        if store.shim != nil { return AgentIsland.shimRefusal }
        if let why = DchCommand.gate(store.controlDch, masters: [], minimum: AgentRemoteStart.groupMinimum).refusal { return why }
        if remotes.answers(host) == false { return AgentRemoteGroups.staleText(mac) }
        return name.flatMap {
            !AgentIsland.passable($0) ? AgentIsland.dashNameText : !DchGroupEdit.nameOK($0) ? AgentRemoteGroups.nameText
                : AgentRemoteGroups.fits($0) ? nil : AgentRemoteGroups.longText
        }
    }

    /// The menus of the headers of groups only other Macs have, by section.
    var farGroupMenus: [String: AgentRemoteGroups.Menu] {
        guard store != nil, !remotes.remoteSessions.isEmpty else { return [:] }
        var out: [String: AgentRemoteGroups.Menu] = [:]
        for s in sections where AgentSidebar.isFarGroup(s.id) {
            let each = farGroups(s).map { g in
                (g.mac, AgentRemoteGroups.entries(
                    AgentWindowControls.groupEdits(name: g.name, newHere: opensNewSession(in: g), shown: g.listed?.color, automatic: nil),
                    host: g.host, off: farGroupOff(g.host, g.mac, name: g.name)))
            }
            guard let one = each.first else { continue }
            out[s.id] = .init(entries: each.count == 1 ? one.1 : each.map { .submenu($0.0, enabled: true, $0.1) }, macs: each.map(\.0))
        }
        return out
    }

    /// The New session form can start in `g`: the form's own hosts, groups and gate.
    private func opensNewSession(in g: FarGroup) -> Bool {
        guard let store, g.listed != nil, store.verbGate("create").isOK, newSessionHosts.contains(g.host), AgentIsland.passable(g.name),
              let v = store.controlDch?.version else { return false }
        return DchCommand.isAtLeast(v, AgentIsland.groupRemoteMinimum)
    }

    /// An item of a group's header that is about another Mac; false: this Mac's.
    func runFarGroup(_ v: AgentSidebarVerb, section id: String) -> Bool {
        guard case let .far(host, verb) = v else { return false }
        guard let s = sections.first(where: { $0.id == id }), let g = farGroups(s).first(where: { $0.host == host }) else { return true }
        if let why = farGroupOff(host, g.mac, name: g.name) { sayFar(why, host, g.name); return true }
        defer { dropHeldHeader() }
        switch verb {
        case .newSessionInGroup:
            openNewSession()
            setNewSessionHost(host)
            setNewSessionGroup(g.name)
        case .renameGroup: groupEdit = GroupEdit(id: id, kind: .rename, name: g.title, text: g.title, far: g)
        case .groupPattern:
            groupEdit = GroupEdit(id: id, kind: .pattern, name: g.title,
                                  text: OutsideText.shown(g.listed?.pattern ?? "", max: DchGroupEdit.maxPatternBytes), far: g)
        case .deleteGroup: groupEdit = GroupEdit(id: id, kind: .delete, name: g.title, text: g.title, far: g)
        case .groupColor(let hex):
            if hex == nil || hex != g.listed?.color, let why = sendFar(.color(g.name, hex ?? "none"), g) { sayFar(why, host, g.name) }
        default: break
        }
        return true
    }

    /// The field's or the question's answer for a group of another Mac, everything checked anew.
    func answerFarEdit(_ ask: GroupEdit, _ far: FarGroup, _ text: String?) {
        defer { dropHeldHeader() }
        guard let text, ask.kind == .delete || text != ask.text else { groupEdit = nil; return }   // as it was: nothing to send
        // Renamed there meanwhile: a delete was asked for under another name.
        guard let g = farGroupNow(far), ask.kind != .delete || g.name == far.name else {
            groupEdit = nil
            return sayFar(AgentRemoteGroups.goneText(far.title, far.mac), far.host, far.name)
        }
        let edit: DchGroupEdit
        var why: String?
        switch ask.kind {
        case .rename:
            let name = text.trimmingCharacters(in: .whitespaces), key = SessionGroup.nameKey(name)
            // Its own name in another case is no other group's; how many there are does not matter to a rename.
            let taken = (sessionGroupsThere(g.host) ?? []).filter { $0.id == key && key != SessionGroup.nameKey(g.name) }
            why = AgentRemoteGroups.nameRefusal(name, taken: taken)
            edit = .rename(g.name, name)
        case .pattern:
            why = DchGroupEdit.patternOK(text) ? nil : AgentRemoteGroups.patternText   // whether it compiles its Mac says
            edit = .pattern(g.name, text)
        case .delete: edit = .delete(g.name)
        }
        if let why = why ?? sendFar(edit, g) {
            if ask.kind != .delete { groupEdit?.refused = why } else { groupEdit = nil; sayFar(why, g.host, g.name) }
        } else {
            groupEdit = nil
        }
    }

    /// Move to group's New group… of a session of another Mac: made there, then the session is moved into it. nil: sent.
    func addFarGroup(_ typed: String, for r: AgentSidebar.Remote) -> String? {
        let name = typed.trimmingCharacters(in: .whitespaces), mac = macName(r.host)
        if let why = AgentRemoteGroups.nameRefusal(name, taken: sessionGroupsThere(r.host) ?? []) { return why }
        return sendFar(.add(name), FarGroup(host: r.host, mac: mac, name: name, listed: nil)) { [weak self] in
            guard let self, let why = self.moveFar(name, r, then: { [weak self] res, shown in
                // #3379: an older Prosper there (AgentRemoteStart.groupWait). Once: this one has no `then`.
                guard shown, AgentRemoteActions.moveFailure(res, host: r.host) == AgentIsland.noGroupText else { return }
                self?.remoteAfter(AgentRemoteStart.groupWait) {
                    // Its word is gone or another: the person did something else with the session meanwhile.
                    guard let self, !self.closed, self.farActions.words[AgentSidebar.key(r)] == AgentIsland.noGroupText else { return }
                    _ = self.moveFar(name, r)   // not sent: that word stays
                }
            }) else { return }
            self.sayFar(why, r.host, name)
        }
    }

    /// nil: dch was started and the change is shown; else why not.
    private func sendFar(_ edit: DchGroupEdit, _ g: FarGroup, done: @escaping @MainActor @Sendable () -> Void = {}) -> String? {
        if let why = farGroupOff(g.host, g.mac, name: g.name) { return why }
        guard edit.badWord == nil, AgentSidebar.remoteOK(g.host), let dch = store?.controlDch?.path else { return AgentWindowControls.unavailable }
        let title = OutsideText.shown(g.name)
        guard !farGroupEdits.busy(g.host, edit) else { return AgentRemoteGroups.busyText(title, g.mac) }
        var undo: (@MainActor @Sendable () -> Void)?
        if case .rename(let old, let new) = edit { undo = renamedFar(old, new, host: g.host) }
        let back = undo
        farGroupEdits.run(edit, host: g.host, was: g.listed, mac: g.mac, dch: dch) { [weak self] end in
            guard let self, !self.closed else { return }
            if let s = self.farGroupEdits.said, s.host == g.host, edit.names.contains(where: { SessionGroup.nameKey($0) == s.key }),
               self.dirLine?.text == s.text { self.clearDirLine() }
            if end != .done { back?() }
            if let why = AgentRemoteGroups.line(end, edit, name: title, mac: g.mac) { self.sayFar(why, g.host, g.name) }
            self.remotes.askAgain()
            self.refresh()
            if end == .done { done() }
        }
        refresh()
        return nil
    }

    /// The fold and the open form's choice go along with a rename; what is returned takes them back.
    private func renamedFar(_ old: String, _ new: String, host: String) -> @MainActor @Sendable () -> Void {
        let (from, to) = (AgentSidebar.farGroupFold(old), AgentSidebar.farGroupFold(new))
        let others = remoteHosts.contains { $0.host != host && $0.groups?.contains { AgentSidebar.farGroupFold($0.name) == from } == true }
        let folded = from != to && carryFold(from, to: to, keep: others)
        let picked = carryChoice(old, to: new, host: host)
        return { [weak self] in
            if folded, others { self?.setCollapsed(to, false) } else if folded { _ = self?.carryFold(to, to: from, keep: false) }
            if picked { _ = self?.carryChoice(new, to: old, host: host) }
        }
    }

    /// `name`: the group of `host` it is about.
    private func sayFar(_ text: String, _ host: String, _ name: String) {
        farGroupEdits.said = (text, host, SessionGroup.nameKey(name))
        sayOnDirLine(text)
    }

    /// The group of the open field is no longer listed: the field goes, so the keys come back.
    func dropGoneFarEdit() {
        if let far = groupEdit?.far, farGroupNow(far) == nil { groupEdit = nil }
    }

    /// #3379: `built` with the header of the open field's group, in its place, while its Mac lists the group and no row stands in
    /// it: its last session may go to Needs you while the person types.
    func holdingFarEdit(_ built: [AgentSidebar.Section]) -> [AgentSidebar.Section] {
        guard let ask = groupEdit, let far = ask.far, let g = listedNow(far),
              !built.contains(where: { $0.id == ask.id || $0.id == AgentSidebar.farGroupFold(g.name) }) else { return built }
        let below = Set(sections.drop { $0.id != ask.id }.dropFirst().map(\.id))
        let at = built.firstIndex { below.contains($0.id) } ?? built.firstIndex { $0.id == "History" } ?? built.endIndex
        return built[..<at] + [AgentSidebar.Section(title: g.title, rows: [], id: ask.id, farColor: g.listed?.color)] + built[at...]
    }

    /// The field closed or went to another group: an empty header held for it goes.
    private func dropHeldHeader() {
        if sections.contains(where: { AgentSidebar.isFarGroup($0.id) && $0.rows.isEmpty && $0.id != groupEdit?.section }) { refresh() }
    }
}
