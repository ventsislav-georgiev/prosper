import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #3189: one answer of `dch --ls-json --remote`, whole: the sessions of other Macs and, with `--with-hosts` (dch 1.305.0),
/// the hosts and their groups. A plain value and its one parser, for any thread. All of it is outside text: a value that
/// breaks its limit is as if it were not there and never costs the row; nothing here logs.
struct AgentRemoteList: Equatable, Sendable {
    typealias Remote = AgentSidebar.Remote

    /// A group as its host lists it.
    struct Group: Equatable, Sendable {
        /// The host's own id for it, the same through a rename; nil when it sent none of `DchGroupsOps.validID`'s form.
        let id: String?
        /// Trimmed, else as sent: for comparing, by `key`.
        let name: String
        /// "#RRGGBB" (SessionGroup.validColor); nil for none.
        let color: String?
        /// #3344: its pattern, for the field that changes it: never run here. nil: not sent, or over its limits; "": by hand only.
        var pattern: String? = nil
        /// #3191 (P3) draws it.
        var title: String { OutsideText.shown(name).trimmingCharacters(in: .whitespaces) }
        /// #3190 and #3191 (P2, P3): how names are compared, whatever the case.
        var key: String { DchGroupName.nameKey(name) }
    }

    struct Host: Equatable, Sendable {
        let host: String
        /// It did not answer; what dch last heard of it.
        let stale: Bool
        /// nil: it has not said its groups (an older Prosper or dch there, or not yet); []: it has none.
        let groups: [Group]?
        /// #3295: where dch connects to (dch 1.307.0), a name or an address as written; nil: not known. For RemoteWebLink
        /// only, drawn nowhere.
        var addr: String? = nil

        /// Without `addr`: a new one alone changes nothing that is drawn, so it asks for no build (`change(from:)`, the
        /// window model's SidebarInputs). `AgentRemoteSessions.takeRemote` takes the newest hosts whatever this says; compare `addr` by name.
        static func == (a: Host, b: Host) -> Bool { a.host == b.host && a.stale == b.stale && a.groups == b.groups }
    }

    /// #3190 (P2) fills and reads it: what stays of a host from one line to the next.
    struct KeptHost: Equatable, Sendable {
        /// The groups it said last; nil: never said.
        var groups: [Group]?
        /// An old name's `Group.key` to that group's id, for a row that still says the old one: the name to use is the one
        /// the id has now.
        var oldNames: [String: String] = [:]
    }

    /// #3190 (P2): what a new answer asks of the window: nothing, new ages (#3285: or reasons), or a build.
    enum Change: Equatable, Sendable { case none, times, content }

    var rows: [Remote]
    /// nil: the bare array, a dch asked without `--with-hosts`; [] in the other form: no other Mac is known.
    var hosts: [Host]?

    // MARK: Compared

    /// The rows are the same but for `activity`, which moves each minute and is drawn as an age only, and for the time the
    /// host last read its pull requests, which nothing draws (#3190). #3285: and for `stateReason`, a tooltip of the open island.
    /// #3294: and for `usage`, which moves with each answer and only the open agents map draws.
    static func sameButTimes(_ a: [Remote], _ b: [Remote]) -> Bool {
        func flat(_ r: Remote) -> Remote { var r = r; r.activity = nil; r.meta?.checked = nil; r.stateReason = nil; r.usage = nil; return r }
        return a.count == b.count && zip(a, b).allSatisfy { flat($0) == flat($1) }
    }

    /// #3190 (P2) asks it for each line.
    func change(from old: AgentRemoteList) -> Change {
        if self == old { return .none }
        return hosts == old.hosts && Self.sameButTimes(rows, old.rows) ? .times : .content
    }

    // MARK: Read

    /// dch's own limits (remote.c at 1.305.0).
    static let maxRows = 1_000, maxHosts = 64
    /// dch leaves out a longer title itself.
    static let maxHarnessBytes = 255
    static let maxGroups = 16
    /// The longest name DNS has.
    static let maxAddrBytes = 253

    /// Both forms, the bare array and {"sessions","hosts"}; rows with no "host" are this Mac's and the island's. nil for
    /// anything else (a call that failed or timed out, half a line): the caller keeps what it had. A row or host whose
    /// name AgentSidebar.remoteOK refuses is left out, as is a second one of the same name. `now`: for `meta`'s own times.
    static func parse(_ data: Data, now: TimeInterval = Date().timeIntervalSince1970) -> AgentRemoteList? {
        guard !data.isEmpty, let json = JSONDepth.object(data) else { return nil }
        let sessions: [[String: Any]], listed: [Any]?
        if let bare = json as? [[String: Any]] {
            (sessions, listed) = (bare, nil)
        } else if let o = json as? [String: Any], let rows = o["sessions"] as? [[String: Any]], let hosts = o["hosts"] as? [Any] {
            (sessions, listed) = (rows, hosts)
        } else {
            return nil
        }
        var known: [String: Int] = [:]   // each host taken, and its rows so far
        let hosts = listed.map { list in
            list.compactMap { v -> Host? in
                guard known.count < maxHosts, let o = v as? [String: Any], let h = o["host"] as? String,
                      AgentSidebar.remoteOK(h), known[h] == nil else { return nil }
                known[h] = 0
                return Host(host: h, stale: DchSessionMeta.PR.isTrue(o["stale"]), groups: groups(o["groups"]), addr: addr(o["addr"]))
            }
        }
        var seen = Set<[String]>(), rows: [Remote] = []
        for o in sessions {
            guard let r = row(o, now: now), known[r.host] != nil || known.count < maxHosts, known[r.host, default: 0] < maxRows,
                  seen.insert([r.host, r.name]).inserted else { continue }
            known[r.host, default: 0] += 1   // below maxRows
            rows.append(r)
        }
        return AgentRemoteList(rows: rows, hosts: hosts)
    }

    /// One row of another Mac; nil for a row with no usable host or name. A stale one has no state: what it was is not what
    /// it is; its counts stay as sent (#3192 draws none of them).
    private static func row(_ o: [String: Any], now: TimeInterval) -> Remote? {
        guard let host = o["host"] as? String, let name = o["name"] as? String,
              AgentSidebar.remoteOK(host), AgentSidebar.remoteOK(name) else { return nil }
        let alias = (o["alias"] as? String).flatMap { AgentSidebar.remoteOK($0) ? $0 : nil } ?? ""
        let stale = DchSessionMeta.PR.isTrue(o["stale"])
        return Remote(host: host, name: name, alias: alias, stale: stale, cwd: o["cwd"] as? String,
                      state: stale ? nil : Remote.state(o["state"] as? String), agent: AgentSidebar.AgentKind.of(word: o["agent"] as? String),
                      harness: text(o["harness"], maxBytes: maxHarnessBytes),
                      activity: DchListRow.wholeNumber(o["activity"]).flatMap { $0 > 0 ? TimeInterval($0) : nil },
                      agents: DchListRow.questionsCount(o["agents"]), shells: DchListRow.questionsCount(o["shells"]),
                      questions: DchListRow.questionsCount(o["questions"]), meta: DchSessionMeta(json: o["meta"], now: now),
                      model: text(o["model"], maxBytes: DchModelLimits.maxModelLength).map(AgentModelEffort.shortName),
                      effort: (o["effort"] as? String).flatMap { AgentModelEffort.levels.contains($0) ? $0 : nil },
                      block: DchListRow.Block(json: o["block"]), group: group(o["group"], of: name), manual: group(o["group_manual"], of: name),
                      claudeForeground: stale ? nil : DchSubagent.jsonBool(o["claude_foreground"]),
                      stateReason: stale ? nil : DchListRow.line(o["state_reason"]), usage: DchListRow.Usage(json: o["usage"]))
    }

    /// #3295: a host name, an IPv4 or an IPv6 address and nothing else; nil for any other value.
    private static func addr(_ v: Any?) -> String? {
        guard let s = v as? String, (1...maxAddrBytes).contains(s.utf8.count) else { return nil }
        let plain = s.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: ":"): true
            default: false
            }
        }
        return plain ? s : nil
    }

    /// Outside text as it is drawn; nil for another JSON type, a longer one, or one with nothing to see.
    private static func text(_ v: Any?, maxBytes: Int) -> String? {
        guard let s = v as? String, s.utf8.count <= maxBytes else { return nil }
        let t = OutsideText.shown(s).trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    /// A group name Prosper takes, trimmed; nil for any other and for one with nothing to see.
    private static func groupName(_ s: String) -> String? {
        guard DchGroupName.validName(s), text(s, maxBytes: .max) != nil else { return nil }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// null and a name Prosper would not take are "in no group"; no key or another JSON type is "not said". #1109 R9's rule
    /// here too: a Text Viewer's edit session is in no group, whoever names one.
    private static func group(_ v: Any?, of name: String) -> Remote.InGroup {
        if v is NSNull { return .ungrouped }
        guard let s = v as? String else { return .notSaid }
        guard !TerminalEditor.isEditSession(name), let group = groupName(s) else { return .ungrouped }
        return .named(group)
    }

    /// nil when `v` is not an array. The first `maxGroups` that can be used, each id and each name once; `groups_updated`
    /// is not read.
    private static func groups(_ v: Any?) -> [Group]? {
        guard let list = v as? [Any] else { return nil }
        var ids = Set<String>(), names = Set<String>(), out: [Group] = []
        for case let o as [String: Any] in list {
            if out.count == maxGroups { break }
            guard let name = (o["name"] as? String).flatMap(groupName) else { continue }
            let id = (o["id"] as? String).flatMap { DchGroupsOps.validID($0) ? $0 : nil }
            guard !names.contains(DchGroupName.nameKey(name)), !(id.map(ids.contains) ?? false) else { continue }
            names.insert(DchGroupName.nameKey(name))
            if let id { ids.insert(id) }
            out.append(Group(id: id, name: name, color: (o["color"] as? String).flatMap(SessionGroup.validColor),
                             pattern: (o["pattern"] as? String).flatMap { DchGroupEdit.patternOK($0) ? $0 : nil }))
        }
        return out
    }
}
